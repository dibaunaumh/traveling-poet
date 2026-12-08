defmodule TravelingPoet.AppLoopChatTest do
  use TravelingPoetWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import TravelingPoet.Fixtures

  alias TravelingPoet.{Chat, PoetTurn, Poets, Repo}
  alias TravelingPoet.AppLoop.{Conversation, Run, TurnLock, WebChat}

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

  describe "conversation" do
    test "the recent chat as turns: the app's triggers out, one side's run joined", %{
      user: user
    } do
      say(user, "user", "system", "/travel-and-journal")
      say(user, "agent", "system", "Published today's page.")
      say(user, "user", "web", "Lovely trams!")
      say(user, "user", "web", "Where next?")
      say(user, "agent", "web", "Sintra, I think.")
      say(user, "user", "telegram", "Go!")

      assert [
               %{role: "user", content: "Lovely trams!\n\nWhere next?"},
               %{role: "assistant", content: "Sintra, I think."}
             ] = Conversation.history(user.id, DateTime.utc_now(), drop_last: "Go!")
    end
  end

  test "a poet's turns run one at a time", %{poet: poet} do
    test = self()

    first =
      Task.async(fn ->
        TurnLock.run(poet.id, fn ->
          send(test, :first_in)
          receive do: (:go -> :first_done)
        end)
      end)

    assert_receive :first_in
    second = Task.async(fn -> TurnLock.run(poet.id, fn -> :second_done end) end)

    refute Task.yield(second, 300)
    send(first.pid, :go)
    assert Task.await(first) == :first_done
    assert Task.await(second) == :second_done
  end

  test "a web chat message is answered in the app, from the recent exchange", %{
    user: user,
    poet: poet
  } do
    say(user, "user", "web", "Lovely trams!")
    say(user, "agent", "web", "They climb like goats.")
    say(user, "user", "web", "Can we go to Sintra?")

    agent =
      script_model([
        tools([
          call("c1", "insert_stop", %{
            "place_name" => "Sintra, Portugal",
            "lat" => 38.8,
            "lng" => -9.39
          })
        ]),
        %{"content" => "Sintra it is, tomorrow."}
      ])

    WebChat.run(user, poet, "Can we go to Sintra?",
      record_as: "Can we go to Sintra?",
      reply_to: self()
    )

    assert_received {:gateway_event, {:text_replace, "Sintra it is, tomorrow."}}
    assert_received {:gateway_event, {:done, "app-loop"}}

    {_, [first | _]} = Agent.get(agent, & &1)

    assert [system, %{"role" => "user"}, %{"role" => "assistant"}, trigger] =
             first["messages"]

    assert trigger == %{"role" => "user", "content" => "Can we go to Sintra?"}
    # the chat is in the messages, not repeated in the memory block
    refute system["content"] =~ "Your chat with your companion"

    assert %{role: "agent", channel: "web"} =
             Repo.one!(from m in Chat.ChatMessage, where: m.content == "Sintra it is, tomorrow.")

    # the stop was asked for for real
    assert [%{place_name: "Sintra, Portugal"}] = Poets.list_stops(poet.id)

    assert %{status: "done"} = run = Repo.one!(from r in Run, where: r.poet_id == ^poet.id)
    assert run.steps["turn"] == "chat"

    refute_received {:sprites_exec, _, _}
  end

  test "a Telegram message is answered in the app and kept on the telegram channel", %{
    user: user
  } do
    script_model([%{"content" => "Good morning from Lisbon."}])

    assert {:ok, "Good morning from Lisbon."} =
             PoetTurn.run(user, "Morning!",
               channel: "telegram",
               record_as: "Morning!",
               chat: true
             )

    channels =
      Repo.all(
        from m in Chat.ChatMessage, where: m.user_id == ^user.id, select: {m.role, m.channel}
      )

    assert {"user", "telegram"} in channels and {"agent", "telegram"} in channels
  end

  test "the journal page sends a loop poet's chat to the app, never the sprite", %{
    conn: conn,
    user: user,
    poet: poet
  } do
    script_model([%{"content" => "The river is silver tonight."}])
    # past the first page, so the message is not held for entry #0
    published_entry_fixture(poet, %{title: "Trams"})
    conn = Plug.Test.init_test_session(conn, %{user_id: user.id})
    {:ok, view, _html} = live(conn, ~p"/journal")

    view
    |> element("form[phx-submit=send]")
    |> render_submit(%{"message" => "How is it?"})

    # the reply comes back as a gateway socket's would, and is saved
    assert eventually(fn -> render(view) =~ "The river is silver tonight." end)
    refute_received {:sprites_exec, _, _}
  end

  defp eventually(fun, tries \\ 40) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(fun, tries - 1)
    end
  end

  defp say(user, role, channel, content) do
    {:ok, m} =
      Chat.create_message(%{user_id: user.id, role: role, channel: channel, content: content})

    m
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
