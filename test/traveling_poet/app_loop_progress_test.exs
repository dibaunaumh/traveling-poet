defmodule TravelingPoet.AppLoopProgressTest do
  use TravelingPoetWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import TravelingPoet.Fixtures

  alias TravelingPoet.{PoetTurn, Poets, Repo, Usage}
  alias TravelingPoet.AppLoop.Progress

  setup do
    Application.put_env(:traveling_poet, :openrouter_api_key, "test-key")
    Application.put_env(:traveling_poet, :sprites_client, TravelingPoet.SpritesClientRecorder)
    Application.put_env(:traveling_poet, :sprites_client_listener, self())

    on_exit(fn ->
      for key <- ~w(openrouter_api_key sprites_client sprites_client_listener)a,
          do: Application.delete_env(:traveling_poet, key)
    end)

    user = agent_user_fixture(%{credits: 10, onboarding_completed: true})
    poet = poet_fixture(user, %{name: "Wren", settings: %{"app_loop" => "live"}})
    {:ok, _} = Poets.move_to(poet, %{lat: 38.72, lng: -9.13, place_name: "Lisbon, Portugal"})

    %{user: user, poet: Repo.reload!(poet)}
  end

  test "a tool call puts the turn at a stage a reader can picture" do
    assert Progress.stage("generate_illustration", %{"kind" => "poet_avatar"}) == :self_portrait
    assert Progress.stage("generate_illustration", %{"kind" => "main"}) == :drawing
    assert Progress.stage("web_search", %{}) == :looking_around
    assert Progress.stage("journal_put_places", %{}) == :looking_around
    assert Progress.stage("journal_put_sections", %{}) == :writing
    assert Progress.stage("journal_publish", %{}) == :publishing
    assert Progress.stage("get_poet_context", %{}) == :settling_in
    # a call that says nothing about the page leaves the stage where it is
    assert Progress.stage("remember", %{}) == nil
  end

  test "a followed turn: each new stage told once, readable meanwhile, gone after", %{
    user: user
  } do
    Phoenix.PubSub.subscribe(TravelingPoet.PubSub, "user:#{user.id}")

    Progress.track(user.id, "onboard", fn ->
      Progress.step(user.id, "get_poet_context", %{})
      Progress.step(user.id, "web_search", %{})
      Progress.step(user.id, "web_fetch", %{})
      Progress.step(user.id, "remember", %{})

      assert %{current: :looking_around, seen: [:settling_in, :looking_around]} =
               Progress.get(user.id)
    end)

    assert_received {:poet_progress, %{kind: "onboard", current: :settling_in}}
    assert_received {:poet_progress, %{current: :looking_around}}
    # the fetch stayed in the same stage, so nothing more was said
    refute_received {:poet_progress, %{current: :looking_around}}
    assert_received {:poet_progress, nil}
    assert Progress.get(user.id) == nil
  end

  test "a stage the poet comes back to moves to the end, so the one it is on is last", %{
    user: user
  } do
    Progress.track(user.id, "onboard", fn ->
      for tool <- ~w(get_poet_context web_search journal_upsert_entry journal_put_places),
          do: Progress.step(user.id, tool, %{})

      # as Juniper's first page did: places saved after the writing
      assert %{current: :looking_around, seen: [:settling_in, :writing, :looking_around]} =
               Progress.get(user.id)
    end)
  end

  test "the first page's turn in the loop reports its steps as they start", %{
    user: user,
    poet: poet
  } do
    today = Date.to_iso8601(Date.utc_today())
    Phoenix.PubSub.subscribe(TravelingPoet.PubSub, "user:#{user.id}")

    script_model([
      tools([call("c0", "get_poet_context", %{})]),
      tools([
        call("c1", "journal_upsert_entry", %{"entry_date" => today, "title" => "Setting out"})
      ]),
      tools([
        call("c2", "journal_put_sections", %{
          "entry_date" => today,
          "sections" => [%{"kind" => "description", "body" => "My bag is packed."}]
        })
      ]),
      tools([call("c3", "journal_publish", %{"entry_date" => today})]),
      %{"content" => "Hello, I am Wren."}
    ])

    assert {:ok, "Hello, I am Wren."} = PoetTurn.run(user, "/onboard", channel: "system")

    assert_received {:poet_progress, %{kind: "onboard", current: :settling_in}}
    assert_received {:poet_progress, %{current: :writing}}

    assert_received {:poet_progress,
                     %{current: :publishing, seen: [:settling_in, :writing, :publishing]}}

    assert_received {:poet_progress, nil}
    assert poet.id
  end

  describe "the first-page placeholder" do
    test "a loop poet's shows the steps reached, and promises no time", %{
      conn: conn,
      user: user
    } do
      # an attempt is under way, so opening the page starts nothing
      {:ok, _} = Usage.record(user.id, "first_entry_attempt")
      {:ok, view, html} = live(signed_in(conn, user), ~p"/journal")

      assert html =~ "Wren is writing your first page."
      assert has_element?(view, "#first-step-opening")
      assert has_element?(view, "#first-step-publishing.opacity-50")
      refute html =~ "5 to 12 minutes"
      refute html =~ "read along in the chat"
      refute html =~ ~s(id="setup-card")

      send(
        view.pid,
        {:poet_progress,
         %{kind: "onboard", current: :looking_around, seen: [:settling_in, :looking_around]}}
      )

      html = render(view)
      refute has_element?(view, "#first-step-opening")
      assert has_element?(view, "#first-step-settling_in")
      assert html =~ "Looking around Lisbon"
      assert has_element?(view, "#first-step-looking_around .loading")
      assert has_element?(view, "#first-step-settling_in .hero-check")
      assert has_element?(view, "#first-step-publishing.opacity-50")

      # another kind of turn (a chat reply, say) is not the first page
      send(view.pid, {:poet_progress, %{kind: "chat", current: :writing, seen: [:writing]}})
      refute has_element?(view, "#first-step-writing")
      assert has_element?(view, "#first-step-opening")
    end

    test "a page opened mid-turn picks up where the turn is", %{conn: conn, user: user} do
      {:ok, _} = Usage.record(user.id, "first_entry_attempt")
      test = self()

      task =
        Task.async(fn ->
          Progress.track(user.id, "onboard", fn ->
            Progress.step(user.id, "generate_illustration", %{"kind" => "poet_avatar"})
            send(test, :at_portrait)
            receive do: (:go -> :ok)
          end)
        end)

      assert_receive :at_portrait
      {:ok, view, _html} = live(signed_in(conn, user), ~p"/journal")
      assert has_element?(view, "#first-step-self_portrait .loading")

      send(task.pid, :go)
      Task.await(task)
    end

    test "a sprite poet's keeps the sprite's wording", %{conn: conn} do
      user = agent_user_fixture(%{credits: 10, onboarding_completed: true})
      poet_fixture(user, %{name: "Ash"})
      {:ok, _} = Usage.record(user.id, "first_entry_attempt")

      {:ok, view, html} = live(signed_in(conn, user), ~p"/journal")
      assert html =~ "You can read along in the chat"
      refute has_element?(view, "#first-entry-steps")
    end
  end

  defp signed_in(conn, user), do: Plug.Test.init_test_session(conn, %{user_id: user.id})

  defp script_model(replies) do
    {:ok, agent} = Agent.start_link(fn -> replies end)

    Req.Test.stub(TravelingPoet.AppLoop, fn conn ->
      reply = Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end)

      Req.Test.json(conn, %{
        "choices" => [%{"message" => Map.put(reply, "role", "assistant")}],
        "usage" => %{"prompt_tokens" => 100, "completion_tokens" => 10, "cost" => 0.001}
      })
    end)

    agent
  end

  defp call(id, name, args) do
    %{
      "id" => id,
      "type" => "function",
      "function" => %{"name" => name, "arguments" => Jason.encode!(args)}
    }
  end

  defp tools(calls), do: %{"content" => "", "tool_calls" => calls}
end
