defmodule TravelingPoet.DailyJourneyScheduler do
  @moduledoc """
  App-side driver for each poet's daily Travel/Process/Discover run. Sprites
  suspend ~20s after activity and cannot wake themselves, so the app must
  wake each sprite and fire the `/travel-and-journal` trigger (same pattern
  as alice-in-goals' TpmSyncScheduler).

  Tick interval: `:journey_check_interval_minutes` (env
  JOURNEY_CHECK_INTERVAL_MINUTES, 0/absent = disabled). Each tick selects
  poets that are due — active, provisioned, no successful run in ~22h, past
  their assigned publish hour — gates each on the user's daily budget, and
  runs them staggered so the fleet doesn't stampede.

  Retry semantics: max 3 attempts per day (attempt events in the usage
  ledger); a missed day is simply missed — the skill tells the poet to
  acknowledge gaps gracefully.

  A run counts as successful only when the poet actually PUBLISHED during it
  (see `finish_run/6`). An agent that narrates the ritual and never calls
  `journal_publish` leaves the reader with nothing, so it is refunded and
  retried rather than billed and closed out.
  """

  use GenServer
  require Logger

  import Ecto.Query

  alias TravelingPoet.{
    Credits,
    Accounts,
    AgentSession,
    Books,
    Journal,
    PoetTurn,
    Poets,
    Provisioner,
    Repo,
    Usage
  }

  alias TravelingPoet.Poets.Poet
  alias TravelingPoet.Usage.UsageEvent

  @trigger "/travel-and-journal"
  @stagger_ms 20_000
  @reply_timeout_ms 10 * 60 * 1000
  @max_attempts_per_day 3
  # The first tick comes shortly after boot, not a full interval later.
  # Scheduling it an interval out means a deploy postpones every pending run by
  # the whole interval, so a day of frequent deploys can starve the fleet
  # indefinitely — and nothing alerts, because the poets only look "late".
  # Happened on 2026-08-31: three deploys inside 35 minutes pushed three poets'
  # runs back an hour and a half.
  @startup_delay_ms 60_000
  # a run "counts" for ~22h so drift doesn't skip days
  @min_hours_between_runs 22
  # How long an attempt may still be going on the sprite after it started: the
  # reply timeout plus room for the turn to finish publishing after the app
  # stopped listening. A deploy kills the Task that was waiting on the run,
  # but not the run itself; Hilma, 2026-09-16: a deploy two minutes into her
  # run, and the restarted scheduler sent a second /travel-and-journal into
  # the turn still in progress. No new attempt starts inside this window, and
  # attempts older than it with no recorded outcome are settled (see
  # settle_interrupted/1).
  @in_flight_minutes 20

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    case interval_ms() do
      0 ->
        Logger.info("DailyJourneyScheduler: disabled")

      interval ->
        Logger.info("DailyJourneyScheduler: checking every #{div(interval, 60_000)}m")
        Process.send_after(self(), :tick, min(@startup_delay_ms, interval))
    end

    {:ok, %{}}
  end

  @impl true
  def handle_info(:tick, state) do
    settle_interrupted()
    state = announce_roster(state)
    state = announce_users(state)
    poets = due_poets()

    if poets != [] do
      Logger.info("DailyJourneyScheduler: tick — #{length(poets)} poet(s) due")
    end

    poets
    |> Enum.with_index()
    |> Enum.each(fn {poet, i} ->
      Task.start(fn ->
        Process.sleep(i * @stagger_ms)
        run_poet(poet)
      end)
    end)

    Process.send_after(self(), :tick, interval_ms())
    {:noreply, state}
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  # Alice-in-Context is told who is expected today (AiC.Roster), so a poet
  # that then does nothing shows as missing. Never in the way of the runs.
  defp announce_roster(state) do
    Map.put(state, :roster, TravelingPoet.AiC.Roster.announce(Map.get(state, :roster, %{})))
  rescue
    e ->
      Logger.debug("DailyJourneyScheduler: roster not announced: #{inspect(e)}")
      state
  end

  # And where each reader stands with the app (AiC.Users): their facts when
  # they change, and the visitor counts. Never in the way of the runs either.
  defp announce_users(state) do
    Map.put(state, :users, TravelingPoet.AiC.Users.announce(Map.get(state, :users, %{})))
  rescue
    e ->
      Logger.debug("DailyJourneyScheduler: users not announced: #{inspect(e)}")
      state
  end

  @doc "How many times a poet's day may be attempted before it's a missed day."
  def max_attempts_per_day, do: @max_attempts_per_day

  @doc "Poets due for their daily run right now. Public for testability."
  def due_poets(now \\ DateTime.utc_now()) do
    Poet
    |> where(status: "active")
    |> Repo.all()
    |> Enum.filter(fn poet ->
      user = Accounts.get_user(poet.user_id)

      PoetTurn.ready?(user, poet) and
        set_out?(poet) and
        past_publish_hour?(poet, now) and
        not published_today?(poet, now) and
        not ran_recently?(user.id, now) and
        not revising?(user.id, now) and
        not attempt_in_flight?(user.id, now) and
        attempts_today(user.id, now) < @max_attempts_per_day
    end)
  end

  @doc """
  Runs one poet's day right now, ignoring the per-day attempt cap and the
  daily-run cap — for catching up after an outage that wasn't the poet's
  fault. Those caps exist to stop a broken agent burning money in a loop, not
  to block a deliberate retry, but credits are still checked: no run happens
  on an empty balance.

  Synchronous, and a full ritual takes minutes — call it from a Task (see
  `TravelingPoet.FleetHealth.catch_up/1`) rather than blocking a console on it.
  """
  def run_now(%Poet{} = poet) do
    case Accounts.get_user(poet.user_id) do
      nil ->
        {:error, :no_user}

      user ->
        if Credits.can_run?(user, poet, scouting: Poets.scouting?(poet)) do
          do_run(user, poet)
          :ok
        else
          {:error, :out_of_credits}
        end
    end
  end

  def run_now(poet_id) when is_integer(poet_id), do: run_now(Repo.get!(Poet, poet_id))

  defp run_poet(poet) do
    user = Accounts.get_user(poet.user_id)

    case eligible(user, poet) do
      :ok ->
        do_run(user, poet)

      {:skip, reason} ->
        Logger.info("DailyJourneyScheduler: user #{user.id} #{reason} — skipping")
    end
  end

  @doc "Whether a daily run may start now: daily caps, then credits (at the trip rate on a trip day)."
  def eligible(user, poet) do
    cond do
      not Usage.within_budget?(user, "daily_run") ->
        {:skip, "over budget"}

      not Credits.can_run?(user, poet, scouting: Poets.scouting?(poet)) ->
        {:skip, "out of credits"}

      # the poet is writing its book in a long turn; two turns interleave
      Books.composing?(poet) ->
        {:skip, "composing its book"}

      true ->
        :ok
    end
  end

  defp do_run(user, poet) do
    Logger.info("DailyJourneyScheduler: running poet #{poet.id} (user #{user.id})")
    retry? = attempts_today(user.id, DateTime.utc_now()) > 0
    {:ok, attempt} = Usage.record(user.id, "daily_run_attempt")
    # A live loop run starts fresh every time; there is no sprite session.
    unless TravelingPoet.AppLoop.Live.enabled?(poet), do: before_attempt(user, retry?)
    if retry?, do: set_aside_failed_drawings(poet)

    started_at = DateTime.utc_now() |> DateTime.truncate(:second)

    # A planned trip whose day has come starts (and a finished one closes)
    # before the day is decided and priced.
    TravelingPoet.Trips.activate(poet)

    # Charge up front so a half-day balance can't buy a free run; refund
    # below when the run demonstrably failed. The day's kind goes on the
    # ledger row so admin can tell an excursion run from a travel run, and a
    # trip day is priced as a scout's.
    plan = Poets.travel_plan(poet)

    # A quiz day is held by a row, so the retry and the publish reply both
    # know the page is a quiz (Quizzes.hold_day/2 is idempotent).
    if plan.day == "quiz", do: TravelingPoet.Quizzes.hold_day(poet, Date.utc_today())

    case Credits.debit_daily_run(user, poet, attempt.id, day: plan.day, scouting: plan.scouting) do
      {:ok, _} ->
        outcome =
          if TravelingPoet.AppLoop.Live.enabled?(poet) do
            # The app-side loop writes the day; no sprite turn (card-146).
            TravelingPoet.AppLoop.Live.run(user, poet, plan)
          else
            AgentSession.run(user, trigger_for(poet, plan),
              channel: "system",
              reply_timeout_ms: @reply_timeout_ms
            )
          end

        finish_run(user, poet, attempt, started_at, outcome, retry?)

      {:error, reason} ->
        Logger.warning(
          "DailyJourneyScheduler: poet #{poet.id} not charged (#{inspect(reason)}) — skipping"
        )
    end
  end

  @doc false
  # A retry never continues the conversation that failed: an overflowed or
  # derailed session only fails again (Provisioner.fresh_start/1).
  def before_attempt(user, retry?) do
    if retry?, do: Provisioner.fresh_start(user), else: :first
  end

  # The fresh conversation draws its own; what the failed attempt drew would
  # otherwise show on the retry's page (Journal.set_aside_draft_media/1).
  defp set_aside_failed_drawings(poet) do
    case Journal.set_aside_draft_media(poet.id) do
      0 ->
        :ok

      n ->
        Logger.info(
          "DailyJourneyScheduler: poet #{poet.id} retry set aside #{n} drawing(s) from the failed attempt"
        )
    end
  end

  @doc """
  The message that starts the day: `/travel-and-journal`, plus a line naming
  each day file the poet must read today. The daily skill hands excursion,
  scouting and asking to their own files (so a normal day reads less); the
  app already knows which apply, so it says so up front instead of hoping
  the poet notices a pointer. Stays out of the reader's chat (system channel).
  """
  def trigger_for(poet, plan) do
    dir = "skills/travel-and-journal"

    reads =
      [
        plan.day == "excursion" &&
          "Today is an excursion day: after SKILL.md, read #{dir}/excursion.md once and follow it.",
        plan.day == "quiz" &&
          "Today is a quiz day: after SKILL.md, read #{dir}/quiz.md once and follow it instead of steps 2 to 5.",
        plan.scouting &&
          "Today you scout your companion's route: after SKILL.md, read #{dir}/scout.md once and follow it.",
        plan[:stay_guide] &&
          "Today you help your companion choose where to stay: after SKILL.md, read #{dir}/stay.md once and follow it.",
        TravelingPoet.Asks.due(poet) != nil &&
          "Today you also ask your companion one question: after publishing, read #{dir}/asking.md once and follow it."
      ]
      |> Enum.filter(& &1)

    Enum.join([@trigger | reads], "\n")
  end

  # The run's outcome is what reached the reader, not what the agent said.
  # An agent can move the poet, draw an illustration, narrate the whole ritual
  # and still never call journal_publish — that is a failed day, and billing it
  # as a success also suppresses the retry that would have saved it.
  @doc false
  def finish_run(user, poet, attempt, started_at, outcome, retry?) do
    published? = Journal.published_since?(poet.id, started_at)

    # Alice-in-Context hears the same verdict: a turn that ended well with
    # nothing published is reported as the failure it is.
    TravelingPoet.AiC.daily_run(user.id, poet, outcome,
      published: published?,
      attempt: attempt.id,
      retry: retry?
    )

    # Publication settles the day, whatever the turn did afterwards. An error
    # branch that ignored this is what stranded Hilma on 2026-08-31: her entry
    # published at 21:16, her gateway socket dropped moments later, the run was
    # written off as failed, and the scheduler then retried a day that was
    # already done — the third retry moved her to a new city for nothing.
    if published? do
      log_published_outcome(poet, outcome)
      record_daily_run(user.id, attempt.id)
      report_page(poet)
      # The week's look near home (card-71) follows a published page.
      TravelingPoet.NearHome.after_publish(user, poet)
      # And a local who lives where the poet now is may be asked for tips
      # (card-10).
      TravelingPoet.LocalVoices.after_publish(poet)
      # The day's new places get their drawings, for a reader who uses the
      # guide (Guide.PlaceDrawings). After Near you: one turn at a time.
      TravelingPoet.Guide.PlaceDrawings.after_publish(user, poet)
      # A poet in shadow mode has the same day written again by the app-side
      # loop, for comparison only (dec-024).
      TravelingPoet.AppLoop.Shadow.after_publish(user, poet)
    else
      log_unpublished_outcome(poet, outcome)
      Credits.refund_daily_run(user, attempt.id)
    end
  end

  # The page as it stands when the run ends: places and the drawing are put
  # after the publish call, so what was reported then may be short of them.
  defp report_page(poet) do
    case Journal.latest_published_entry(poet.id) do
      nil -> :ok
      entry -> TravelingPoet.AiC.journal_published(entry)
    end
  end

  # The outcome row names its attempt, so an attempt without one can be told
  # apart later (settle_interrupted/1).
  defp record_daily_run(user_id, attempt_id, extra \\ %{}),
    do: Usage.record(user_id, "daily_run", %{metadata: Map.put(extra, "attempt_id", attempt_id)})

  @doc """
  Settles attempts whose Task died before finish_run (a deploy or crash mid
  run). Every attempt normally ends in exactly one of: a `daily_run` usage row
  (published) or a refund (not). An attempt past the in-flight window with
  neither is settled the same way finish_run would have: published since it
  started counts the day; otherwise the debit is refunded. Idempotent.
  Returns the number settled. Public so a test, or a console, can run one pass.
  """
  def settle_interrupted(now \\ DateTime.utc_now()) do
    in_flight_cutoff = DateTime.add(now, -@in_flight_minutes, :minute)
    oldest = DateTime.add(now, -1, :day)

    UsageEvent
    |> where(kind: "daily_run_attempt")
    |> where([e], e.occurred_at >= ^oldest and e.occurred_at < ^in_flight_cutoff)
    |> Repo.all()
    |> Enum.filter(&unsettled?/1)
    |> Enum.map(&settle/1)
    |> Enum.count(&(&1 != :skipped))
  end

  defp unsettled?(attempt) do
    window_end = DateTime.add(attempt.occurred_at, @in_flight_minutes, :minute)

    outcomes =
      UsageEvent
      |> where(user_id: ^attempt.user_id, kind: "daily_run")
      |> where([e], e.occurred_at >= ^attempt.occurred_at)
      |> Repo.all()

    # Settled by attempt id, or (rows from before ids were recorded) by a
    # daily_run inside the attempt's own window.
    by_id? = Enum.any?(outcomes, &(&1.metadata["attempt_id"] == attempt.id))

    by_window? =
      Enum.any?(outcomes, fn e ->
        is_nil(e.metadata["attempt_id"]) and DateTime.compare(e.occurred_at, window_end) != :gt
      end)

    not by_id? and not by_window? and not Credits.refunded_daily_run?(attempt.user_id, attempt.id)
  end

  defp settle(attempt) do
    with %{} = user <- Accounts.get_user(attempt.user_id),
         %Poet{} = poet <- Repo.get_by(Poet, user_id: user.id) do
      if Journal.published_since?(poet.id, attempt.occurred_at) do
        Logger.warning(
          "DailyJourneyScheduler: attempt #{attempt.id} for poet #{poet.id} was interrupted " <>
            "but published; counting the day"
        )

        record_daily_run(user.id, attempt.id, %{"settled" => true})
        report_interrupted(user, poet, attempt, true)
        :counted
      else
        # An exempt account was never charged: nothing to give back, and
        # nothing to log on every tick until the attempt ages out.
        case Credits.refund_daily_run(user, attempt.id) do
          {:ok, :nothing_to_refund} ->
            :skipped

          _ ->
            Logger.warning(
              "DailyJourneyScheduler: attempt #{attempt.id} for poet #{poet.id} was " <>
                "interrupted with nothing published; refunded"
            )

            report_interrupted(user, poet, attempt, false)
            :refunded
        end
      end
    else
      _ -> :skipped
    end
  end

  # finish_run never ran for this attempt, so neither did its report. (An
  # exempt account's unpublished attempt is passed over above on every tick,
  # reported or not; its missing page shows through the roster instead.)
  defp report_interrupted(user, poet, attempt, published?) do
    TravelingPoet.AiC.daily_run(user.id, poet, :interrupted,
      published: published?,
      attempt: attempt.id
    )
  end

  defp log_published_outcome(_poet, {:ok, _reply}), do: :ok

  defp log_published_outcome(poet, {:timeout, partial}) do
    # Stalled after publishing: the reader got their entry, so the day counts.
    # Only the chat sign-off was lost.
    Logger.warning(
      "DailyJourneyScheduler: poet #{poet.id} published then stalled " <>
        "(#{String.length(partial)} chars partial) — counting the day"
    )
  end

  defp log_published_outcome(poet, {:error, reason}) do
    Logger.warning(
      "DailyJourneyScheduler: poet #{poet.id} published, then the turn failed " <>
        "(#{inspect(reason)}) — counting the day anyway"
    )
  end

  defp log_unpublished_outcome(poet, {:ok, _reply}) do
    Logger.warning(
      "DailyJourneyScheduler: poet #{poet.id} finished its turn without publishing — " <>
        "refunding and leaving the day open for a retry"
    )
  end

  defp log_unpublished_outcome(poet, {:timeout, _partial}) do
    Logger.warning("DailyJourneyScheduler: poet #{poet.id} run timed out with nothing published")
  end

  defp log_unpublished_outcome(poet, {:error, reason}) do
    Logger.warning("DailyJourneyScheduler: poet #{poet.id} run failed: #{inspect(reason)}")
  end

  # Each poet gets a stable pseudo-random publish hour (6:00–21:00 UTC by
  # default, or settings["journal_hour_utc"]) so the fleet spreads across the
  # day instead of stampeding at midnight.
  @doc "The UTC hour this poet is expected to publish at. Public for FleetHealth."
  def publish_hour(poet) do
    case Map.get(poet.settings || %{}, "journal_hour_utc") do
      h when is_integer(h) and h in 0..23 -> h
      _ -> 6 + rem(poet.id * 7, 16)
    end
  end

  defp past_publish_hour?(poet, now), do: now.hour >= publish_hour(poet)

  @doc """
  When this poet's run may start on `now`'s day: its publish hour, or later
  when yesterday's run ended less than #{@min_hours_between_runs}h before it
  (a day saved by a late retry pushes the next one back). For the roster.
  """
  def due_at(poet, now \\ DateTime.utc_now()) do
    start_of_day = now |> DateTime.to_date() |> DateTime.new!(~T[00:00:00], "Etc/UTC")
    hour = DateTime.add(start_of_day, publish_hour(poet), :hour)

    last_run =
      UsageEvent
      |> where(user_id: ^poet.user_id, kind: "daily_run")
      |> where([e], e.occurred_at < ^start_of_day)
      |> select([e], max(e.occurred_at))
      |> Repo.one()

    case last_run && DateTime.add(last_run, @min_hours_between_runs, :hour) do
      %DateTime{} = free_at -> Enum.max([hour, DateTime.truncate(free_at, :second)], DateTime)
      nil -> hour
    end
  end

  # Entry #0 is FirstEntry.Watchdog's, not the daily run's: a poet whose
  # reader signed up after its publish hour was sent /travel-and-journal 85s
  # into its /onboard turn (user 25, 2026-09-29), two turns on one sprite.
  defp set_out?(poet), do: Journal.latest_published_entry(poet.id) != nil

  # The reader having today's entry is the goal, so it is also the stopping
  # condition — independent of whether the usage ledger managed to record the
  # run. Re-running a published day doesn't just waste a run: the ritual starts
  # by travelling, so it moves the poet to a new city, and if it then wrote an
  # entry it would overwrite the one already published for that date.
  defp published_today?(poet, now) do
    case Journal.latest_published_entry(poet.id) do
      nil -> false
      entry -> entry.entry_date == DateTime.to_date(now)
    end
  end

  defp ran_recently?(user_id, now) do
    cutoff = DateTime.add(now, -@min_hours_between_runs, :hour)

    UsageEvent
    |> where(user_id: ^user_id, kind: "daily_run")
    |> where([e], e.occurred_at >= ^cutoff)
    |> Repo.exists?()
  end

  # A feedback revision holds the sprite in a turn for minutes; stacking the
  # daily run on top would interleave the two streams and burn an attempt.
  @revision_window_minutes 15

  defp revising?(user_id, now) do
    cutoff = DateTime.add(now, -@revision_window_minutes, :minute)

    UsageEvent
    |> where(user_id: ^user_id, kind: "marker_revision_attempt")
    |> where([e], e.occurred_at >= ^cutoff)
    |> Repo.exists?()
  end

  # A run started inside the in-flight window may still be going on the
  # sprite, even when the app lost track of it.
  defp attempt_in_flight?(user_id, now) do
    cutoff = DateTime.add(now, -@in_flight_minutes, :minute)

    UsageEvent
    |> where(user_id: ^user_id, kind: "daily_run_attempt")
    |> where([e], e.occurred_at > ^cutoff)
    |> Repo.exists?()
  end

  defp attempts_today(user_id, now) do
    start_of_day = now |> DateTime.to_date() |> DateTime.new!(~T[00:00:00], "Etc/UTC")

    UsageEvent
    |> where(user_id: ^user_id, kind: "daily_run_attempt")
    |> where([e], e.occurred_at >= ^start_of_day)
    |> select([e], count(e.id))
    |> Repo.one()
  end

  defp interval_ms do
    Application.get_env(:traveling_poet, :journey_check_interval_minutes, 0) * 60_000
  end
end
