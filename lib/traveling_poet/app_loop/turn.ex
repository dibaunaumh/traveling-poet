defmodule TravelingPoet.AppLoop.Turn do
  @moduledoc """
  Any poet turn other than the daily page, written by the app-side loop
  (card-147). It has the same call and the same answers as
  `AgentSession.run/3`, so `PoetTurn` can send a turn to either.

  The daily page has its own entry point (`AppLoop.Live`), which needs the
  day's plan. Every other turn the app starts is a message: a command such
  as `/onboard`, `/revise-entry` or `/compose-book`, or an app note
  (More places, Near you, place drawings). A turn takes its shape from
  that message:

    * **Skill.** A command's skill goes into the system prompt beside the
      poet's standing files, as `instructions.md` tells a sprite poet to
      read it first. An app note carries its own instructions; the skills
      stay readable with the `read` tool.
    * **End.** A turn that must leave a published page (`/onboard`'s entry
      #0) gets the loop's app note when it stops early, as the daily run
      does. Any other turn ends when the poet replies without a tool call.
    * **Memory.** The memory block (recent pages, chat, notebook) stands in
      for the poet's long conversation. A turn in a `:session_key` of its
      own was a fresh, short conversation on the sprite, so it gets no
      memory block; the poet can still call `get_conversation_memory`.

  Options are `AgentSession.run/3`'s: `:channel`, `:persist`, `:record_as`,
  `:reply_timeout_ms` and `:session_key`; and `:chat` (a reader's message:
  the recent chat as real messages, `AppLoop.Conversation`, instead of the
  chat section of the memory) and `:record_user` (false when the caller
  saved the reader's message already).

  A poet's turns run one at a time (`AppLoop.TurnLock`), as on a sprite. Every turn is an `app_loop_runs`
  row with mode "live" and `steps["turn"]` naming its kind.
  """

  require Logger

  alias TravelingPoet.{Chat, Provisioner}
  alias TravelingPoet.AppLoop.{Conversation, Inputs, Memory, Progress, Run, Runner, TurnLock}
  alias TravelingPoet.Evals.Writing

  @standing ~w(instructions.md AGENTS.md IDENTITY.md USER.md)

  # command => {kind, skill, must publish?}
  @commands [
    {"/onboard", "onboard", "skills/onboard/SKILL.md", true},
    {"/revise-entry", "revise", "skills/revise-entry/SKILL.md", false},
    {"/compose-book", "compose_book", "skills/compose-book/SKILL.md", false},
    {"/travel-and-journal", "daily", "skills/travel-and-journal/SKILL.md", true}
  ]

  @onboard_nudge """
  (App note) Your first page (entry #0) is not published yet. Carry on with \
  your tools until journal_publish has gone out; then say hello.\
  """

  @doc "The turn's kind, skill and whether it must publish, read off the message."
  def shape(message) do
    text = String.trim_leading(message || "")

    case Enum.find(@commands, fn {cmd, _, _, _} -> String.starts_with?(text, cmd) end) do
      {_cmd, kind, skill, publish?} -> %{kind: kind, skill: skill, publish?: publish?}
      nil -> %{kind: "note", skill: nil, publish?: false}
    end
  end

  # Composing a book reads the journey chapter by chapter: more model calls
  # than a day, and longer than a sprite's 15 minutes, though under the 30
  # after which `Books` reaps an open edition.
  defp limits("compose_book"), do: [max_model_calls: 150, deadline_ms: 25 * 60 * 1000]
  defp limits(_kind), do: []

  def run(user, poet, message, opts \\ []) do
    TurnLock.run(poet.id, fn -> locked_run(user, poet, message, opts) end)
  end

  defp locked_run(user, poet, message, opts) do
    channel = Keyword.get(opts, :channel, "system")
    persist? = Keyword.get(opts, :persist, true)
    chat? = Keyword.get(opts, :chat, false)
    record = Keyword.get(opts, :record_as, message)
    shape = shape(message)
    date = Keyword.get(opts, :date, Date.utc_today())
    files = Inputs.files(user, poet)
    now = DateTime.utc_now()

    inputs = %{
      user: user,
      poet: poet,
      model: Provisioner.poet_model(poet),
      system: Writing.system_prompt(files, only: @standing ++ List.wrap(shape.skill)),
      trigger: message,
      entry_date: date,
      context: nil,
      day: nil,
      files: files,
      memory:
        if(opts[:session_key],
          do: nil,
          else: Memory.block(poet, user, date, before: now, chat: not chat?)
        ),
      # a chat turn sees the recent exchange as it happened (Conversation)
      history: if(chat?, do: Conversation.history(user.id, now, drop_last: record), else: []),
      until_published: shape.publish?,
      nudge: if(shape.kind == "onboard", do: @onboard_nudge)
    }

    TravelingPoet.AiC.turn_requested(user, channel, record)

    # The web chat saves the reader's message itself, before the turn.
    if persist? and Keyword.get(opts, :record_user, true) do
      Chat.create_message(%{user_id: user.id, role: "user", content: record, channel: channel})
    end

    runner_opts =
      [shadow: false, on_step: &Progress.step(user.id, &1, &2)]
      |> then(&if t = opts[:reply_timeout_ms], do: [{:deadline_ms, t} | &1], else: &1)
      |> Keyword.merge(limits(shape.kind))
      |> Keyword.merge(Keyword.get(opts, :runner, []))

    # a reader watching (the first page, say) sees what the poet is doing
    result = Progress.track(user.id, shape.kind, fn -> Runner.run(inputs, runner_opts) end)
    Logger.info("AppLoop.Turn: poet #{poet.id} #{shape.kind} #{result.status}")

    {:ok, _} =
      Run.record(poet.id, date, "live", inputs, result, %{
        "version" => TravelingPoet.AppLoop.Shadow.version(),
        "turn" => if(chat?, do: "chat", else: shape.kind)
      })

    reply = result.final_text || ""

    if persist? and reply != "" do
      Chat.create_agent_message_once(%{user_id: user.id, content: reply, channel: channel})
    end

    case result.status do
      "error" -> {:error, result.error}
      "limit" -> {:timeout, reply}
      _ -> {:ok, reply}
    end
  rescue
    e ->
      Logger.error("AppLoop.Turn: poet #{poet.id} crashed: #{Exception.message(e)}")
      {:error, {:crashed, Exception.message(e)}}
  end
end
