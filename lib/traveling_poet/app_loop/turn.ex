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
  `:reply_timeout_ms` and `:session_key`. Every turn is an `app_loop_runs`
  row with mode "live" and `steps["turn"]` naming its kind.
  """

  require Logger

  alias TravelingPoet.{Chat, Provisioner}
  alias TravelingPoet.AppLoop.{Inputs, Memory, Run, Runner}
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

  def run(user, poet, message, opts \\ []) do
    channel = Keyword.get(opts, :channel, "system")
    persist? = Keyword.get(opts, :persist, true)
    shape = shape(message)
    date = Keyword.get(opts, :date, Date.utc_today())
    files = Inputs.files(user, poet)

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
          else: Memory.block(poet, user, date, before: DateTime.utc_now())
        ),
      until_published: shape.publish?,
      nudge: if(shape.kind == "onboard", do: @onboard_nudge)
    }

    TravelingPoet.AiC.turn_requested(user, channel, Keyword.get(opts, :record_as, message))

    if persist? do
      Chat.create_message(%{
        user_id: user.id,
        role: "user",
        content: Keyword.get(opts, :record_as, message),
        channel: channel
      })
    end

    runner_opts =
      [shadow: false]
      |> then(&if t = opts[:reply_timeout_ms], do: [{:deadline_ms, t} | &1], else: &1)
      |> Keyword.merge(Keyword.get(opts, :runner, []))

    result = Runner.run(inputs, runner_opts)
    Logger.info("AppLoop.Turn: poet #{poet.id} #{shape.kind} #{result.status}")

    {:ok, _} =
      Run.record(poet.id, date, "live", inputs, result, %{
        "version" => TravelingPoet.AppLoop.Shadow.version(),
        "turn" => shape.kind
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
