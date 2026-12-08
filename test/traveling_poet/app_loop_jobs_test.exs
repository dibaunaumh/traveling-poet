defmodule TravelingPoet.AppLoopJobsTest do
  use TravelingPoet.DataCase, async: false

  import TravelingPoet.Fixtures

  alias TravelingPoet.{Books, Journal, PoetTurn, Poets, Repo}
  alias TravelingPoet.AppLoop.{Runner, Tools}
  alias TravelingPoet.Books.{Composer, Edition}

  setup do
    Application.put_env(:traveling_poet, :openrouter_api_key, "test-key")
    Application.put_env(:traveling_poet, :sprites_client, TravelingPoet.SpritesClientRecorder)
    Application.put_env(:traveling_poet, :sprites_client_listener, self())

    on_exit(fn ->
      for key <- ~w(openrouter_api_key sprites_client sprites_client_listener)a,
          do: Application.delete_env(:traveling_poet, key)
    end)

    user = agent_user_fixture(%{credits: 50})
    poet = poet_fixture(user, %{name: "Hilma", settings: %{"app_loop" => "live"}})
    {:ok, _} = Poets.move_to(poet, %{lat: 38.72, lng: -9.13, place_name: "Lisbon, Portugal"})

    for {date, body} <- [{-3, "The trams climb like goats."}, {-2, "Fado in a cellar."}] do
      entry = published_entry_fixture(poet, %{entry_date: Date.add(Date.utc_today(), date)})
      {:ok, _} = Journal.replace_sections(entry, [%{kind: "description", body: body}])
    end

    %{user: user, poet: Repo.reload!(poet)}
  end

  test "the book's words are a tool the loop offers" do
    assert "book_put_matter" in Enum.map(Tools.definitions(), & &1.function.name)

    assert {:put, "/api/agent/book/matter", %{"foreword" => "F"}} =
             Tools.route("book_put_matter", %{"foreword" => "F", "stray" => 1})
  end

  test "a poet in the app loop composes its book, and the edition settles ready", %{
    user: user,
    poet: poet
  } do
    assert {:ok, %Edition{status: "composing"} = edition} = Books.request_composition(user, poet)

    script_model([
      tools([call("c1", "get_book_context", %{})]),
      tools([
        call("c2", "book_put_matter", %{
          "dedication" => "For the one at home.",
          "foreword" => "Lisbon taught me to climb.",
          "epilogue" => "The road goes on."
        })
      ]),
      %{"content" => "The words are in the book."}
    ])

    outcome = PoetTurn.run(user, Composer.trigger(), channel: "system")
    assert {:ok, "The words are in the book."} = outcome

    assert %Edition{status: "ready"} = edition = Composer.finish(edition.id, outcome)
    assert edition.matter["foreword"] == "Lisbon taught me to climb."
    refute_received {:sprites_exec, _, _}
  end

  test "a poet in the app loop may compose without a sprite; a sprite poet may not" do
    loop_user = user_fixture(%{credits: 50})
    loop_poet = poet_fixture(loop_user, %{settings: %{"app_loop" => "live"}})
    published_entry_fixture(loop_poet)
    assert {:ok, _} = Books.request_composition(loop_user, loop_poet)

    sprite_user = user_fixture(%{credits: 50})
    sprite_poet = poet_fixture(sprite_user)
    published_entry_fixture(sprite_poet)
    assert {:blocked, :no_sprite} = Books.request_composition(sprite_user, sprite_poet)
  end

  test "a long turn drops its oldest tool results to stay within its context", %{
    user: user,
    poet: poet
  } do
    # nine chapter-sized reads of about 3,000 characters each
    reads = for i <- 1..9, do: tools([call("r#{i}", "read", %{"path" => "chapter.md"})])
    agent = script_model(reads ++ [%{"content" => "Done."}])

    inputs = %{
      user: user,
      poet: poet,
      model: "test/model",
      system: "You are a poet.",
      trigger: "/compose-book",
      entry_date: Date.utc_today(),
      context: nil,
      files: %{"chapter.md" => String.duplicate("A day in Lisbon. ", 180)},
      until_published: false
    }

    result = Runner.run(inputs, shadow: false, context_chars: 20_000)
    assert result.status == "done"

    {_, requests} = Agent.get(agent, & &1)

    tool_contents =
      requests
      |> List.last()
      |> Map.fetch!("messages")
      |> Enum.filter(&(&1["role"] == "tool"))
      |> Enum.map(& &1["content"])

    assert length(tool_contents) == 9
    {old, recent} = Enum.split(tool_contents, 3)
    assert Enum.all?(old, &(&1 =~ "was dropped to keep the turn within its context"))
    # the latest results are always kept whole
    refute Enum.any?(Enum.take(recent, -6), &(&1 =~ "was dropped"))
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
