defmodule TravelingPoet.AppLoop.WebChat do
  @moduledoc """
  A reader's web chat message to a poet in the app loop (card-148).

  On a sprite, the journal page sends the message down the gateway socket,
  the chat panel shows the reply as it streams, and `ChatTurn` sees the
  turn through on the server: it saves the reply and, when no page is open,
  tells the notifiers.

  Here the turn is an `AppLoop.Turn` in chat mode, run in a task, so
  leaving the page loses nothing. The page that sent it gets the events a
  gateway socket sends (`{:gateway_event, {:text_replace, text}}`, then
  `{:done, id}`, or `{:error, reason}`), so the chat panel works as it is.
  The loop does not stream: the reply arrives whole. The reply is saved
  here; the panel saves the same text on `:done`, and
  `Chat.create_agent_message_once/1` keeps one. A reader with no page open
  is told through `{:poet_replied, user_id, message_id}` on "chat", as
  `ChatTurn` does.
  """

  require Logger

  alias TravelingPoet.{Chat, ChatTurn}
  alias TravelingPoet.AppLoop.Turn

  @response_id "app-loop"

  @doc """
  Starts the turn. `message` is what the poet gets (with an Asks note,
  say); `:record_as` is the reader's own words, already saved by the
  panel. `:reply_to` is the page's pid.
  """
  def send_message(user, poet, message, opts \\ []) do
    Task.start(fn -> run(user, poet, message, opts) end)
  end

  @doc false
  def run(user, poet, message, opts) do
    reply_to = opts[:reply_to]

    result =
      Turn.run(user, poet, message,
        channel: "web",
        chat: true,
        persist: false,
        record_as: Keyword.get(opts, :record_as, message),
        reply_timeout_ms: ChatTurn.max_turn_ms()
      )

    case result do
      {:ok, reply} when reply != "" ->
        save(user, reply)
        tell(reply_to, {:text_replace, reply})
        tell(reply_to, {:done, @response_id})

      {:timeout, reply} when reply != "" ->
        save(user, reply)
        tell(reply_to, {:text_replace, reply})
        tell(reply_to, {:done, @response_id})

      {:error, reason} ->
        Logger.warning("AppLoop.WebChat: user #{user.id} turn failed: #{inspect(reason)}")
        tell(reply_to, {:error, "The poet could not answer just now. Please try again."})

      _empty ->
        tell(reply_to, {:done, @response_id})
    end

    result
  end

  defp save(user, reply) do
    case Chat.create_agent_message_once(%{
           user_id: user.id,
           content: reply,
           response_id: @response_id,
           channel: "web"
         }) do
      {:ok, %Chat.ChatMessage{} = message} ->
        unless ChatTurn.reader_present?(user.id) do
          Phoenix.PubSub.broadcast(
            TravelingPoet.PubSub,
            "chat",
            {:poet_replied, user.id, message.id}
          )
        end

      _ ->
        :ok
    end
  end

  defp tell(pid, event) when is_pid(pid), do: send(pid, {:gateway_event, event})
  defp tell(_pid, _event), do: :ok
end
