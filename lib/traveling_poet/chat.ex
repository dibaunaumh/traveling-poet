defmodule TravelingPoet.Chat do
  @moduledoc """
  Context module for chat message persistence.
  """

  import Ecto.Query
  alias TravelingPoet.Repo
  alias TravelingPoet.Chat.ChatMessage

  @doc """
  The conversation as the user should see it.

  Triggers the app sends on the user's behalf — `/travel-and-journal`,
  `/onboard` — are persisted on the "system" channel so the agent keeps its
  context, but showing them back reads as if the user typed a command they
  never typed. The poet's replies on that channel are real content and stay.
  """
  def list_messages(user_id) do
    ChatMessage
    |> where(user_id: ^user_id)
    |> where([m], not (m.role == "user" and m.channel == "system"))
    |> order_by(asc: :inserted_at)
    |> Repo.all()
  end

  def list_recent_messages(user_id, limit \\ 100) do
    ChatMessage
    |> where(user_id: ^user_id)
    |> order_by(desc: :inserted_at)
    |> limit(^limit)
    |> Repo.all()
    |> Enum.reverse()
  end

  @doc """
  Saves a message. A reader's own message (web or Telegram, not the app's
  triggers) also counts as their reply to an open ask (`Asks`).
  """
  def create_message(attrs) do
    result =
      %ChatMessage{}
      |> ChatMessage.changeset(attrs)
      |> Repo.insert()

    with {:ok, %ChatMessage{role: "user", channel: channel} = msg} when channel != "system" <-
           result do
      TravelingPoet.Asks.note_reader_message(msg.user_id)
    end

    with {:ok, %ChatMessage{role: "agent"} = msg} <- result do
      TravelingPoet.AiC.poet_replied(msg.user_id, msg.content, msg.channel)
    end

    result
  end

  @doc """
  Saves a poet's reply once. The same reply reaches two savers when a reader
  has the journal open during a turn the app drives (the browser's stream
  and `AgentSession`); each checked `recent_agent_message_exists?/2` before
  the other had inserted, and the reader saw the poet's hello twice (3 of 4
  onboardings, Sept 2026). The check and the insert now run under one lock
  per reader. Returns `{:ok, message}`, or `{:ok, :duplicate}` when this
  reply is already saved.
  """
  def create_agent_message_once(%{user_id: user_id, content: content} = attrs) do
    content = clean_reply(content)

    :global.trans({{__MODULE__, :agent_reply, user_id}, self()}, fn ->
      if recent_agent_message_exists?(user_id, content),
        do: {:ok, :duplicate},
        else: create_message(attrs |> Map.put(:role, "agent") |> Map.put(:content, content))
    end)
  end

  # a paragraph about the turn itself
  @narration ~r/\b(published|postcard|sign-?off|is live)\b|\b(the|now)\W+hello\b/i
  # the line that hands over to the real message
  @handover ~r/\A(published|done|entry is live|(the|your)( first)? (entry|page) is (live|published))\b|\bpostcard\b|\bsign-?off\b|\b(the|now)\W+hello\b/i

  @doc """
  A poet's reply without the line where it talks to itself about its turn.

  After publishing, poets often open the reply to an app-driven turn with
  their own step narration and a divider ("Published! Now the final step,
  the hello." then `---`, then the real message): 68 of 242 such replies in
  the two weeks to 2026-12-10, across 10 readers and both the sprite and the
  loop, some naming skill files or the reader's settings. That opening is
  dropped when it is short, comes before a divider, every paragraph of it
  talks about the turn, and its last line hands over ("Published.", "Now
  the postcard", "the hello", "the sign-off"). Anything else, a greeting
  that mentions publishing, and a divider deeper in a reply, is left alone. Both savers of one reply (an open
  chat panel and `AgentSession`) clean it the same way, so the dedup holds.
  """
  def clean_reply(content) when is_binary(content) do
    case Regex.run(~r/\A(.{0,240}?)\n[ \t]*(?:-{3,}|\*{3,}|_{3,})[ \t]*\n\s*(.*)\z/s, content) do
      [_, opening, rest] ->
        if narration?(opening) and String.trim(rest) != "", do: rest, else: content

      _ ->
        content
    end
  end

  def clean_reply(content), do: content

  defp narration?(opening) do
    paragraphs =
      opening |> String.split(~r/\n\s*\n/) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    paragraphs != [] and not String.starts_with?(hd(paragraphs), ["#", "**"]) and
      Enum.all?(paragraphs, &Regex.match?(@narration, &1)) and
      Regex.match?(@handover, List.last(paragraphs))
  end

  @doc """
  Whether an identical agent message was persisted in the last `minutes` —
  the scheduler's dedup guard: when the journal page is open during a
  scheduled run, the ChatSidebarComponent persists the streamed reply too.
  Content+recency (NOT response_id: the gateway's chat-history path emits the
  CONSTANT id "chat-history", which would dedup every future reply forever).
  """
  def recent_agent_message_exists?(user_id, content, minutes \\ 10) do
    cutoff = NaiveDateTime.add(NaiveDateTime.utc_now(), -minutes * 60, :second)

    ChatMessage
    |> where(user_id: ^user_id, role: "agent", content: ^content)
    |> where([m], m.inserted_at >= ^cutoff)
    |> Repo.exists?()
  end

  @doc """
  Removes the poet messages that were OpenClaw housekeeping, not replies
  (`AgentSession.housekeeping_reply?/1`): the dreaming reports saved to 22
  readers' chats from 2026-10-17. A dry run unless `commit: true`; returns
  `%{found: n, deleted: n, users: [user_id]}`.
  """
  def purge_housekeeping(opts \\ []) do
    found =
      ChatMessage
      |> where(role: "agent")
      |> where([m], like(m.content, "%ream%"))
      |> Repo.all()
      |> Enum.filter(&TravelingPoet.AgentSession.housekeeping_reply?(String.trim(&1.content)))

    deleted =
      if Keyword.get(opts, :commit, false) do
        ids = Enum.map(found, & &1.id)
        {n, _} = ChatMessage |> where([m], m.id in ^ids) |> Repo.delete_all()
        n
      else
        0
      end

    %{
      found: length(found),
      deleted: deleted,
      users: found |> Enum.map(& &1.user_id) |> Enum.uniq()
    }
  end

  @doc "The saved copy of a reply `create_agent_message_once/1` called a duplicate."
  def recent_agent_message(user_id, content, minutes \\ 10) do
    content = clean_reply(content)
    cutoff = NaiveDateTime.add(NaiveDateTime.utc_now(), -minutes * 60, :second)

    ChatMessage
    |> where(user_id: ^user_id, role: "agent", content: ^content)
    |> where([m], m.inserted_at >= ^cutoff)
    |> order_by(desc: :id)
    |> limit(1)
    |> Repo.one()
  end

  def get_last_response_id(user_id) do
    ChatMessage
    |> where(user_id: ^user_id)
    |> where([m], not is_nil(m.response_id))
    |> order_by(desc: :inserted_at)
    |> limit(1)
    |> select([m], m.response_id)
    |> Repo.one()
  end
end
