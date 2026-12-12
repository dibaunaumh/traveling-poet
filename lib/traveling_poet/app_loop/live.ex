defmodule TravelingPoet.AppLoop.Live do
  @moduledoc """
  The daily run written by the app-side loop for real (card-146): no sprite
  and no OpenClaw, and every write goes to the real endpoints.

  It is switched on per poet with `settings["app_loop"] = "live"`; since
  2026-12-11 every poet has it (dec-026). `DailyJourneyScheduler` calls
  `run/3` in place of `AgentSession.run/3`. Everything around the call is
  the scheduler's, unchanged: the debit, the verdict read from the journal
  (`finish_run/6`), the refund, the retries and what follows a publish.
  Every other turn of a live poet runs in `AppLoop.Turn` (through
  `PoetTurn`). The whole design is in `docs/app-loop.md`.

  The run keeps the shape a sprite turn has. The trigger and the reply go
  into the chat on the system channel, as `AgentSession` puts them, and the
  outcome is `{:ok, reply}`, `{:timeout, partial}` or `{:error, reason}`.
  Each run is an `app_loop_runs` row with `mode` "live".
  """

  require Logger

  alias TravelingPoet.Chat
  alias TravelingPoet.AppLoop.{Inputs, Run, Runner}

  def enabled?(poet), do: get_in(poet.settings || %{}, ["app_loop"]) == "live"

  @doc """
  Runs today's page for `poet` with the day's `plan`. `opts` go to
  `Runner.run/2`; `:date` and `:now` pin the day in tests.
  """
  def run(user, poet, plan, opts \\ []) do
    TravelingPoet.AppLoop.TurnLock.run(poet.id, fn -> locked_run(user, poet, plan, opts) end)
  end

  defp locked_run(user, poet, plan, opts) do
    date = Keyword.get(opts, :date, Date.utc_today())
    inputs = Inputs.live(user, poet, plan, date, Keyword.take(opts, [:now]))

    Chat.create_message(%{
      user_id: user.id,
      role: "user",
      content: inputs.trigger,
      channel: "system"
    })

    result = Runner.run(inputs, Keyword.put(opts, :shadow, false))
    Logger.info("AppLoop.Live: poet #{poet.id} #{date} #{result.status}")

    {:ok, _} = Run.record(poet.id, date, "live", inputs, result, %{"version" => version()})

    reply = result.final_text || ""

    if reply != "" do
      Chat.create_agent_message_once(%{user_id: user.id, content: reply, channel: "system"})
    end

    case result.status do
      "error" -> {:error, result.error}
      "limit" -> {:timeout, reply}
      _published_or_not -> {:ok, reply}
    end
  rescue
    e ->
      Logger.error("AppLoop.Live: poet #{poet.id} crashed: #{Exception.message(e)}")
      {:error, {:crashed, Exception.message(e)}}
  end

  defp version, do: TravelingPoet.AppLoop.Shadow.version()
end
