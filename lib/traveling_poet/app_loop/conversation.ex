defmodule TravelingPoet.AppLoop.Conversation do
  @moduledoc """
  The recent chat as a real back-and-forth, for a chat turn in the app
  loop (card-148).

  A sprite poet chats in one long OpenClaw conversation. The loop has no
  conversation of its own; its other turns read the chat as a block of
  text in the memory (`AppLoop.Memory`). A reply in chat reads better,
  and costs less, from the last exchanges as they happened: the
  companion's messages as user turns and the poet's as its own. So a chat
  turn gets the last `@messages` messages that way, and a memory block
  without its chat section.

  The app's own triggers (the system channel's user messages) are left
  out, as the chat leaves them out for the reader. The poet's replies on
  every channel stay, so a chat can follow on from today's page.
  """

  import Ecto.Query

  alias TravelingPoet.Chat.ChatMessage
  alias TravelingPoet.Repo

  @messages 24
  @message_chars 4_000

  @doc """
  The last messages before `before`, oldest first, as
  `%{role: "user" | "assistant", content: text}`, with consecutive
  messages of one side joined. `drop_last` leaves out a trailing reader
  message with that text (the one this turn answers, already saved).
  """
  def history(user_id, before \\ DateTime.utc_now(), opts \\ []) do
    from(m in ChatMessage,
      where: m.user_id == ^user_id and m.inserted_at <= ^DateTime.to_naive(before),
      where: not (m.role == "user" and m.channel == "system"),
      order_by: [desc: m.inserted_at, desc: m.id],
      limit: ^Keyword.get(opts, :limit, @messages)
    )
    |> Repo.all()
    |> Enum.reverse()
    |> drop_last(opts[:drop_last])
    |> Enum.map(fn m ->
      %{role: if(m.role == "user", do: "user", else: "assistant"), content: clip(m.content)}
    end)
    |> Enum.chunk_by(& &1.role)
    |> Enum.map(fn [first | _] = same ->
      %{role: first.role, content: Enum.map_join(same, "\n\n", & &1.content)}
    end)
    # a history opens with the companion, as a conversation does
    |> Enum.drop_while(&(&1.role == "assistant"))
  end

  defp drop_last(messages, nil), do: messages

  defp drop_last(messages, text) do
    case List.last(messages) do
      %{role: "user", content: content} = last ->
        if String.trim(content) == String.trim(text), do: messages -- [last], else: messages

      _ ->
        messages
    end
  end

  defp clip(text) when is_binary(text) do
    if String.length(text) > @message_chars,
      do: String.slice(text, 0, @message_chars) <> " (…)",
      else: text
  end

  defp clip(_), do: ""
end
