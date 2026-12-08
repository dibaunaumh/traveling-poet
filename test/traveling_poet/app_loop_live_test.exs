defmodule TravelingPoet.AppLoopLiveTest do
  use TravelingPoet.DataCase, async: false

  import Ecto.Query
  import TravelingPoet.Fixtures

  alias TravelingPoet.{Chat, Credits, DailyJourneyScheduler, Journal, Poets, Provisioner, Repo}
  alias TravelingPoet.AppLoop.{Inputs, Live, Run}

  setup do
    Application.put_env(:traveling_poet, :openrouter_api_key, "test-key")
    Application.put_env(:traveling_poet, :sprites_client, TravelingPoet.SpritesClientRecorder)
    Application.put_env(:traveling_poet, :sprites_client_listener, self())

    on_exit(fn ->
      for key <- ~w(openrouter_api_key sprites_client sprites_client_listener)a,
          do: Application.delete_env(:traveling_poet, key)
    end)

    user = agent_user_fixture(%{credits: 10})
    poet = poet_fixture(user, %{name: "Wren", settings: %{"app_loop" => "live"}})
    {:ok, _} = Poets.move_to(poet, %{lat: 38.72, lng: -9.13, place_name: "Lisbon, Portugal"})

    %{user: user, poet: Repo.reload!(poet)}
  end

  test "the app builds the files a sprite is given", %{user: user, poet: poet} do
    files = Inputs.files(user, poet)
    written = Provisioner.workspace_files(user.agent_name || "poet", user, poet)

    for path <- ~w(instructions.md IDENTITY.md USER.md AGENTS.md),
        do: assert(files[path] == written[path])

    assert files["IDENTITY.md"] =~ "Name: Wren"
    assert files["skills/travel-and-journal/SKILL.md"] =~ "travel"
    assert files["skills/travel-and-journal/quiz.md"]

    inputs = Inputs.live(user, poet, Poets.travel_plan(poet), Date.utc_today())
    assert inputs.context == nil
    assert inputs.trigger =~ "/travel-and-journal"
    assert inputs.system =~ "=== IDENTITY.md ===\n# Poet Identity\nName: Wren"
    assert inputs.system =~ "=== skills/travel-and-journal/SKILL.md ==="
  end

  test "a live run writes the real page and publishes it, with no sprite", %{
    user: user,
    poet: poet
  } do
    agent = script_model(a_live_day())

    assert {:ok, "Published, see you tomorrow."} =
             Live.run(user, poet, Poets.travel_plan(poet))

    entry = Journal.get_entry(poet.id, Date.utc_today()) |> Journal.preload_entry()
    assert entry.status == "published"
    assert entry.title == "Trams"
    assert [%{body: "The 28 climbs past the cathedral."}] = entry.sections

    run = Repo.one!(from r in Run, where: r.poet_id == ^poet.id)
    assert run.mode == "live" and run.status == "published"
    # the prose reply before the publish got an app note, as in shadow mode
    assert run.steps["nudges"] == 1
    assert run.page == nil

    # trigger and reply in the chat, on the system channel, as a sprite turn
    messages = Chat.list_recent_messages(user.id)
    assert Enum.any?(messages, &(&1.role == "user" and &1.content =~ "/travel-and-journal"))
    assert Enum.any?(messages, &(&1.role == "agent" and &1.content =~ "see you tomorrow"))

    # the live context was read, not a frozen one
    {_, requests} = Agent.get(agent, & &1)
    context_reply = tool_reply(requests, "c1")
    assert context_reply =~ "Lisbon"

    refute_received {:sprites_exec, _, _}
  end

  test "the scheduler hands a live poet's day to the loop and settles it as a sprite's", %{
    user: user,
    poet: poet
  } do
    script_model(a_live_day())
    before = Credits.balance(user)

    assert :ok = DailyJourneyScheduler.run_now(poet)

    assert %{status: "published"} = Journal.get_entry(poet.id, Date.utc_today())
    # charged for the day and not refunded: it published
    assert Credits.balance(TravelingPoet.Accounts.get_user!(user.id)) < before
    assert TravelingPoet.Usage.today_count(user.id, "daily_run") == 1

    # no sprite was woken, held or sent anything
    refute_received {:sprites_exec, _, _}
  end

  test "a live run that never publishes is refunded, as a sprite's would be", %{
    user: user,
    poet: poet
  } do
    script_model([
      %{"content" => "I will write later."},
      %{"content" => "Still thinking."},
      %{"content" => "Tomorrow."}
    ])

    before = Credits.balance(user)
    assert :ok = DailyJourneyScheduler.run_now(poet)

    assert Journal.get_entry(poet.id, Date.utc_today()) == nil
    assert Credits.balance(TravelingPoet.Accounts.get_user!(user.id)) == before
    assert %{status: "unpublished"} = Repo.one!(from r in Run, where: r.poet_id == ^poet.id)
  end

  test "a poet not in live mode still runs on its sprite" do
    refute Live.enabled?(%{settings: %{"app_loop" => "shadow"}})
    refute Live.enabled?(%{settings: nil})
    assert Live.enabled?(%{settings: %{"app_loop" => "live"}})
  end

  defp a_live_day do
    today = Date.to_iso8601(Date.utc_today())

    [
      tools([call("c1", "get_poet_context", %{})]),
      tools([
        call("c2", "journal_upsert_entry", %{
          "entry_date" => today,
          "title" => "Trams",
          "teaser" => "Up the hill on the 28."
        })
      ]),
      tools([
        call("c3", "journal_put_sections", %{
          "entry_date" => today,
          "sections" => [
            %{"kind" => "description", "body" => "The 28 climbs past the cathedral."}
          ]
        })
      ]),
      %{"content" => "I will publish it now."},
      tools([call("c4", "journal_publish", %{"entry_date" => today})]),
      %{"content" => "Published, see you tomorrow."}
    ]
  end

  # A scripted model: each reply in turn, and every request it was sent.
  defp script_model(replies) do
    {:ok, agent} = Agent.start_link(fn -> {replies, []} end)

    Req.Test.stub(TravelingPoet.AppLoop, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      reply =
        Agent.get_and_update(agent, fn {[next | rest], seen} ->
          {next, {rest, seen ++ [request]}}
        end)

      Req.Test.json(conn, %{
        "choices" => [%{"message" => Map.put(reply, "role", "assistant")}],
        "usage" => %{"prompt_tokens" => 100, "completion_tokens" => 10, "cost" => 0.001}
      })
    end)

    agent
  end

  defp tool_reply(requests, id) do
    requests
    |> List.last()
    |> Map.fetch!("messages")
    |> Enum.find(&(&1["tool_call_id"] == id))
    |> Map.fetch!("content")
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
