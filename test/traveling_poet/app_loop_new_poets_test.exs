defmodule TravelingPoet.AppLoopNewPoetsTest do
  use TravelingPoetWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import TravelingPoet.Fixtures

  alias TravelingPoet.{
    Accounts,
    DailyJourneyScheduler,
    FirstEntry,
    FleetHealth,
    PoetTurn,
    Poets,
    Repo
  }

  alias TravelingPoet.AppLoop.NewPoets

  setup do
    Application.put_env(:traveling_poet, :openrouter_api_key, "test-key")
    Application.put_env(:traveling_poet, :sprites_client, TravelingPoet.SpritesClientRecorder)
    Application.put_env(:traveling_poet, :sprites_client_listener, self())

    on_exit(fn ->
      for key <-
            ~w(openrouter_api_key sprites_client sprites_client_listener app_loop_new_poets)a,
          do: Application.delete_env(:traveling_poet, key)
    end)

    :ok
  end

  # A reader who never had a sprite, with a poet in the app loop.
  defp loop_only(attrs \\ %{}) do
    user = user_fixture(Map.merge(%{credits: 10, onboarding_completed: true}, attrs))
    {:ok, user} = Accounts.ensure_agent_api_token(user)

    poet =
      poet_fixture(user, %{
        name: "Wren",
        status: "active",
        settings: %{"app_loop" => "live", "journal_hour_utc" => 0}
      })

    {user, poet}
  end

  describe "a poet that never had a sprite" do
    test "can take a turn once it is in the loop with its token" do
      {user, poet} = loop_only()
      refute user.sprite_provisioned
      assert PoetTurn.ready?(user, poet)
      assert PoetTurn.ready?(user)

      # without the token its tools could not call the app
      refute PoetTurn.ready?(%{user | agent_api_token: nil}, poet)
      # a sprite poet still waits for its sprite
      refute PoetTurn.ready?(user, %{poet | settings: %{}})
      refute PoetTurn.ready?(nil, poet)
    end

    test "the minted token lets its tools call the app, and is minted once", %{conn: conn} do
      {user, _poet} = loop_only()
      assert {:ok, ^user} = Accounts.ensure_agent_api_token(user)

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> user.agent_api_token)
        |> get(~p"/api/agent/context")

      assert json_response(conn, 200)
    end

    test "its first page is due, and the watchdog would start it" do
      {user, poet} = loop_only()
      assert FirstEntry.status(user, poet) == :starting
      assert poet.id in Enum.map(FirstEntry.pending(), fn {_u, p} -> p.id end)
    end

    test "its daily page is due like any poet's, and fleet health watches it" do
      {user, poet} = loop_only()
      entry = published_entry_fixture(poet, %{entry_date: Date.add(Date.utc_today(), -1)})
      yesterday = DateTime.add(DateTime.utc_now(:second), -1, :day)
      entry |> Ecto.Changeset.change(published_at: yesterday) |> Repo.update!()

      now = Date.utc_today() |> DateTime.new!(~T[22:00:00], "Etc/UTC")
      assert "Wren" in Enum.map(DailyJourneyScheduler.due_poets(now), & &1.name)

      assert %{status: status} = Enum.find(FleetHealth.report(now), &(&1.poet.id == poet.id))
      refute status == :inactive

      assert user.agent_api_token
    end
  end

  describe "where a new poet starts" do
    test "the switch: off by default, admins, all" do
      reader = user_fixture()
      admin = user_fixture(%{is_admin: true})

      refute NewPoets.loop?(reader)
      refute NewPoets.loop?(admin)

      Application.put_env(:traveling_poet, :app_loop_new_poets, "admins")
      refute NewPoets.loop?(reader)
      assert NewPoets.loop?(admin)

      Application.put_env(:traveling_poet, :app_loop_new_poets, "all")
      assert NewPoets.loop?(reader)
    end

    test "in the loop: no sprite built, its token minted, its first page started" do
      Application.put_env(:traveling_poet, :app_loop_new_poets, "all")
      user = user_fixture(%{credits: 10})
      poet = poet_fixture(user, %{name: "Wren"})
      assert poet.status == "provisioning"
      test = self()

      assert {:loop, user} =
               NewPoets.start(user, poet, kickoff: fn u, p -> send(test, {:kickoff, u, p}) end)

      assert is_binary(user.agent_api_token)
      assert_received {:kickoff, ^user, kicked}
      assert kicked.settings["app_loop"] == "live"

      poet = Poets.get_poet_by_user(user.id)
      assert poet.status == "active"
      assert poet.settings["app_loop"] == "live"
      refute Accounts.get_user!(user.id).sprite_provisioned
      refute_received {:sprites_exec, _, _}
    end

    test "with the switch off a new poet gets a sprite, as before" do
      user = user_fixture(%{credits: 10})
      poet = poet_fixture(user, %{name: "Wren"})

      assert {:sprite, _} = NewPoets.start(user, poet, kickoff: fn _, _ -> flunk("started") end)
      refute Poets.get_poet_by_user(user.id).settings["app_loop"]
    end
  end

  test "sign-up with the switch on: straight from Send off to the first page, no setup card",
       %{conn: conn} do
    Application.put_env(:traveling_poet, :app_loop_new_poets, "all")
    # the first page's model: it answers and never publishes, so the attempt
    # ends quickly without a page
    Req.Test.stub(TravelingPoet.AppLoop, fn conn ->
      Req.Test.json(conn, %{
        "choices" => [%{"message" => %{"role" => "assistant", "content" => "Setting out."}}],
        "usage" => %{"prompt_tokens" => 100, "completion_tokens" => 10, "cost" => 0.001}
      })
    end)

    user = user_fixture(%{credits: 10})
    conn = Plug.Test.init_test_session(conn, %{user_id: user.id})
    {:ok, view, _html} = live(conn, ~p"/onboarding")
    render_click(view, "next", %{})
    render_click(view, "next", %{})
    render_click(view, "create_poet", %{})
    assert_redirect(view, ~p"/journal")

    poet = Poets.get_poet_by_user(user.id)
    assert poet.settings["app_loop"] == "live"
    user = Accounts.get_user!(user.id)
    refute user.sprite_provisioned
    # the first page started at Send off, before any journal page opened
    assert FirstEntry.status(user, poet) in [:in_flight, :retry_pending]
    assert eventually(fn -> FirstEntry.status(user, poet) == :retry_pending end)

    {:ok, _view, html} = live(conn, ~p"/journal")
    refute html =~ ~s(id="setup-card")
    assert html =~ ~s(id="first-entry-placeholder")
    refute html =~ "Setting up"
    refute_received {:sprites_exec, _, _}
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(fun, tries - 1)
    end
  end
end
