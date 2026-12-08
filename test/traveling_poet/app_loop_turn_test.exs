defmodule TravelingPoet.AppLoopTurnTest do
  use TravelingPoet.DataCase, async: false

  import Ecto.Query
  import TravelingPoet.Fixtures

  alias TravelingPoet.{Chat, Journal, PoetTurn, Poets, Repo}
  alias TravelingPoet.AppLoop.{Run, Turn}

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

  test "a turn takes its kind, skill and end from the message" do
    assert %{kind: "onboard", skill: "skills/onboard/SKILL.md", publish?: true} =
             Turn.shape("/onboard")

    assert %{kind: "revise", skill: "skills/revise-entry/SKILL.md", publish?: false} =
             Turn.shape("/revise-entry\n\nWren's companion marked these passages.")

    assert %{kind: "compose_book", publish?: false} = Turn.shape("/compose-book")
    assert %{kind: "note", skill: nil, publish?: false} = Turn.shape("(App note) More places")
  end

  test "a revision runs in the app: the real page changes, the turn ends on its reply", %{
    user: user,
    poet: poet
  } do
    entry = published_entry_fixture(poet, %{entry_date: Date.add(Date.utc_today(), -1)})
    {:ok, _} = Journal.replace_sections(entry, [%{kind: "description", body: "Grey hills."}])
    date = Date.to_iso8601(entry.entry_date)

    agent =
      script_model([
        tools([
          call("c1", "journal_put_sections", %{
            "entry_date" => date,
            "sections" => [%{"kind" => "description", "body" => "Hills the colour of pewter."}]
          })
        ]),
        %{"content" => "I sharpened the hills, as you asked."}
      ])

    assert {:ok, "I sharpened the hills, as you asked."} =
             PoetTurn.run(user, "/revise-entry\n\nWren's companion marked these passages.",
               channel: "system"
             )

    assert [%{body: "Hills the colour of pewter."}] =
             Journal.get_entry(poet.id, entry.entry_date)
             |> Journal.preload_entry()
             |> Map.get(:sections)

    run = Repo.one!(from r in Run, where: r.poet_id == ^poet.id)
    assert run.mode == "live" and run.status == "done"
    assert run.steps["turn"] == "revise" and run.steps["nudges"] == 0

    # the revise skill is in the system prompt; the reader's chat has the reply
    {_, [first | _]} = Agent.get(agent, & &1)
    assert hd(first["messages"])["content"] =~ "=== skills/revise-entry/SKILL.md ==="
    assert Enum.any?(Chat.list_recent_messages(user.id), &(&1.content =~ "sharpened"))

    refute_received {:sprites_exec, _, _}
  end

  test "onboarding must publish entry #0: a reply before it gets the onboard note", %{
    user: user,
    poet: poet
  } do
    today = Date.to_iso8601(Date.utc_today())

    agent =
      script_model([
        %{"content" => "Hello! I am setting out."},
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
    assert %{status: "published"} = Journal.get_entry(poet.id, Date.utc_today())

    run = Repo.one!(from r in Run, where: r.poet_id == ^poet.id)
    assert run.status == "published" and run.steps["nudges"] == 1

    {_, requests} = Agent.get(agent, & &1)
    note = requests |> Enum.at(1) |> Map.fetch!("messages") |> List.last()
    assert note["content"] =~ "first page (entry #0) is not published"
  end

  test "an app job in its own session gets no memory block and leaves no chat", %{
    user: user,
    poet: poet
  } do
    script_model([%{"content" => "Nothing to draw today."}])

    assert {:ok, _} =
             PoetTurn.run(user, "(App note) Draw these places.",
               channel: "system",
               persist: false,
               session_key: "place-drawings-1"
             )

    run = Repo.one!(from r in Run, where: r.poet_id == ^poet.id)
    assert run.memory == nil and run.steps["turn"] == "note" and run.status == "done"
    assert Chat.list_recent_messages(user.id) == []
  end

  test "a sprite poet's turn still goes to its sprite" do
    user = agent_user_fixture()
    poet_fixture(user)

    # AgentSession tries the sprite's gateway; there is none in test
    assert {:error, _} = PoetTurn.run(user, "/revise-entry", channel: "system")
    assert Repo.aggregate(Run, :count) == 0
  end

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

  defp call(id, name, args) do
    %{
      "id" => id,
      "type" => "function",
      "function" => %{"name" => name, "arguments" => Jason.encode!(args)}
    }
  end

  defp tools(calls), do: %{"content" => "", "tool_calls" => calls}
end
