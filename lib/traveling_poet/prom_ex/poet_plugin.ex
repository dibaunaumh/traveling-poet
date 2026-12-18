defmodule TravelingPoet.PromEx.PoetPlugin do
  @moduledoc """
  Traveling Poet's own metrics for Grafana, from the same facts the AiC tap
  sends (`TravelingPoet.Observability`). The founders' questions AiC answers
  with the forest, the stairs and the suppliers are answered here the way a
  Grafana-native team would: counters per event, and gauges polled from the
  database for what is true right now.

  Event metrics (`tpoet_*_total`, sums of cost and tokens) count the
  `[:traveling_poet, :aic, :event]` telemetry event. Polled every
  `poll_rate` ms: the day's roster per poet (due, published, overdue), each
  poet's last published page, the readers by segment and by how recently they
  were here, and the visitor counts.

  Labels stay small: a poet id, a tool, a channel, a model. A reader is never
  a label (they are rows on the Loki `events` stream).
  """

  use PromEx.Plugin

  alias TravelingPoet.Journal
  alias TravelingPoet.AiC.{Roster, Users}

  @event [:traveling_poet, :aic, :event]
  @poll [:tpoet, :poll]

  @impl true
  def event_metrics(_opts) do
    Event.build(:tpoet_event_metrics, [
      counter([:tpoet, :events, :total],
        event_name: @event,
        description: "Events the app told AiC, by type and verb.",
        tags: [:type, :verb],
        tag_values: &clean/1
      ),
      counter([:tpoet, :errors, :total],
        event_name: @event,
        description: "Error events, by verb.",
        keep: &(&1.type == "error"),
        tags: [:verb],
        tag_values: &clean/1
      ),
      counter([:tpoet, :daily_runs, :total],
        event_name: @event,
        description: "Daily runs settled, per poet: published or failed.",
        # The run's outcome is an `activity` (published) or `error` (failed)
        # event. Its usage row reaches the tap too, as a `metric` event with
        # the same verb and no outcome: counting it made every published run
        # also count as failed.
        keep: &(&1.verb == "daily_run" and &1.type != "metric"),
        tags: [:poet, :status],
        tag_values: &clean/1
      ),
      counter([:tpoet, :tool_calls, :total],
        event_name: @event,
        description: "The poets' tool calls, by tool and phase.",
        keep: &tool?/1,
        tags: [:tool, :phase],
        tag_values: &clean/1
      ),
      counter([:tpoet, :poet_tool_calls, :total],
        event_name: @event,
        description: "Tool calls per poet, ok or error.",
        keep: &tool?/1,
        tags: [:poet, :type],
        tag_values: &clean/1
      ),
      counter([:tpoet, :publishes, :total],
        event_name: @event,
        description: "Pages published or changed after publishing, per poet.",
        keep: &(&1.verb == "journal_published"),
        tags: [:poet],
        tag_values: &clean/1
      ),
      counter([:tpoet, :deliveries, :total],
        event_name: @event,
        description: "Pages sent to readers, by channel and status (sent, failed, skipped).",
        keep: &(&1.verb == "deliver"),
        tags: [:channel, :status],
        tag_values: &clean/1
      ),
      counter([:tpoet, :reads, :total],
        event_name: @event,
        description: "Pages read by a signed-in reader, by channel.",
        keep: &(&1.verb == "read"),
        tags: [:channel],
        tag_values: &clean/1
      ),
      counter([:tpoet, :feedback, :total],
        event_name: @event,
        description: "Markers, reactions, feedback notes and NPS answers.",
        keep: &(&1.type == "feedback"),
        tags: [:verb, :kind, :sentiment],
        tag_values: &clean/1
      ),
      counter([:tpoet, :conversations, :total],
        event_name: @event,
        description: "Chat turns asked, poet replies and questions the poet asked.",
        keep: &(&1.verb in ~w(chat trigger reply ask)),
        tags: [:verb, :channel],
        tag_values: &clean/1
      ),
      counter([:tpoet, :drawings, :total],
        event_name: @event,
        description: "Illustrations drawn, by model, ok or error.",
        keep: &(&1.verb == "generate_drawing"),
        tags: [:model, :type],
        tag_values: &clean/1
      ),
      # Sums are integers in Prometheus' ETS counters (a float detaches the
      # handler for good), so money is counted in micro-dollars.
      sum([:tpoet, :drawing, :cost, :microdollars],
        event_name: @event,
        measurement: &int(&1, :cost_usd, 1_000_000),
        description: "What the drawings cost at OpenRouter, in millionths of a USD.",
        keep: &(&1.verb == "generate_drawing"),
        tags: [:model],
        tag_values: &clean/1
      ),
      sum([:tpoet, :llm, :tokens_in, :total],
        event_name: @event,
        measurement: &int(&1, :tokens_in, 1),
        description: "Model input tokens, by usage kind.",
        keep: &(&1.type == "metric"),
        tags: [:verb],
        tag_values: &clean/1
      ),
      sum([:tpoet, :llm, :tokens_out, :total],
        event_name: @event,
        measurement: &int(&1, :tokens_out, 1),
        description: "Model output tokens, by usage kind.",
        keep: &(&1.type == "metric"),
        tags: [:verb],
        tag_values: &clean/1
      ),
      sum([:tpoet, :llm, :cost, :cents],
        event_name: @event,
        measurement: &int(&1, :cost_cents_est, 1),
        description: "Estimated model cost from the usage ledger, in cents.",
        keep: &(&1.type == "metric"),
        tags: [:verb],
        tag_values: &clean/1
      )
    ])
  end

  @impl true
  def polling_metrics(opts) do
    rate = Keyword.get(opts, :poll_rate, 60_000)

    Polling.build(:tpoet_polling_metrics, rate, {__MODULE__, :poll, []}, [
      last_value([:tpoet, :poet, :info],
        event_name: @poll ++ [:poet],
        measurement: :info,
        description: "1 per poet on today's roster; carries its name.",
        tags: [:poet, :name]
      ),
      last_value([:tpoet, :poet, :due],
        event_name: @poll ++ [:poet],
        measurement: :due,
        description: "1 when the poet is due to publish today, 0 when paused or out of credits.",
        tags: [:poet]
      ),
      last_value([:tpoet, :poet, :published_today],
        event_name: @poll ++ [:poet],
        measurement: :published_today,
        description: "1 when the poet has published today's page.",
        tags: [:poet]
      ),
      last_value([:tpoet, :poet, :overdue],
        event_name: @poll ++ [:poet],
        measurement: :overdue,
        description: "1 when the poet was due, its hour has passed and nothing is published.",
        tags: [:poet]
      ),
      last_value([:tpoet, :poet, :last_published, :timestamp, :seconds],
        event_name: @poll ++ [:poet],
        measurement: :last_published,
        description: "When the poet's latest page was published (unix seconds).",
        tags: [:poet]
      ),
      last_value([:tpoet, :poet, :credits],
        event_name: @poll ++ [:poet],
        measurement: :credits,
        description: "The reader's credit balance (absent for an exempt account).",
        tags: [:poet]
      ),
      last_value([:tpoet, :poets],
        event_name: @poll ++ [:roster],
        measurement: :count,
        description: "Poets on today's roster, by status (due, paused, no_credits).",
        tags: [:status]
      ),
      last_value([:tpoet, :users],
        event_name: @poll ++ [:users],
        measurement: :count,
        description: "Readers by segment (all, onboarded, paid, telegram, push, email).",
        tags: [:segment]
      ),
      last_value([:tpoet, :users, :by_recency],
        event_name: @poll ++ [:recency],
        measurement: :count,
        description:
          "Readers by when they were last here (today, this_week, this_month, older, never).",
        tags: [:band]
      ),
      last_value([:tpoet, :visitors],
        event_name: @poll ++ [:visitors],
        measurement: :count,
        description: "Anonymous visitors today, and visitor-days over the last 7 days.",
        tags: [:window]
      )
    ])
  end

  @doc false
  def poll(now \\ DateTime.utc_now()) do
    poll_roster(now)
    poll_users(now)
    :ok
  rescue
    _ -> :error
  end

  defp poll_roster(now) do
    roster = Roster.entries(now)
    today = DateTime.to_date(now)

    for {poet, entry} <- roster do
      latest = Journal.latest_published_entry(poet.id)
      published? = latest != nil and latest.entry_date == today
      due? = entry.status == "due"

      measurements =
        %{
          info: 1,
          due: flag(due?),
          published_today: flag(published?),
          overdue: flag(due? and not published? and DateTime.compare(now, entry.due_at) == :gt),
          last_published: latest && unix(latest.published_at),
          credits: entry.credits
        }
        |> Map.reject(fn {_k, v} -> is_nil(v) end)

      :telemetry.execute(@poll ++ [:poet], measurements, %{
        poet: "poet-#{poet.id}",
        name: Map.get(poet, :name) || "poet-#{poet.id}"
      })
    end

    counts = Enum.frequencies_by(roster, fn {_poet, entry} -> entry.status end)

    for status <- ~w(due paused no_credits),
        do:
          :telemetry.execute(@poll ++ [:roster], %{count: Map.get(counts, status, 0)}, %{
            status: status
          })
  end

  defp poll_users(now) do
    users = Users.all()
    attrs = Enum.map(users, &elem(&1, 1))

    segments = %{
      "all" => length(attrs),
      "onboarded" => Enum.count(attrs, & &1["onboarded"]),
      "paid" => Enum.count(attrs, &((&1["paid_cents"] || 0) > 0)),
      "telegram" => Enum.count(attrs, &("telegram" in (&1["notifications"] || []))),
      "push" => Enum.count(attrs, &("push" in (&1["notifications"] || []))),
      "email" => Enum.count(attrs, & &1["email_notify"])
    }

    for {segment, n} <- segments,
        do: :telemetry.execute(@poll ++ [:users], %{count: n}, %{segment: segment})

    bands = Enum.frequencies_by(users, fn {user, _} -> band(user.last_seen_at, now) end)

    for band <- ~w(today this_week this_month older never),
        do:
          :telemetry.execute(@poll ++ [:recency], %{count: Map.get(bands, band, 0)}, %{band: band})

    {today, week} = Users.visitors(now)
    :telemetry.execute(@poll ++ [:visitors], %{count: today}, %{window: "today"})
    :telemetry.execute(@poll ++ [:visitors], %{count: week}, %{window: "7d"})
  end

  # The same bands as AiC's stairs (dec-005): today, this week, this month.
  @doc false
  def band(nil, _now), do: "never"

  def band(%NaiveDateTime{} = at, now), do: band(DateTime.from_naive!(at, "Etc/UTC"), now)

  def band(%DateTime{} = at, now) do
    case Date.diff(DateTime.to_date(now), DateTime.to_date(at)) do
      d when d <= 0 -> "today"
      d when d <= 6 -> "this_week"
      d when d <= 29 -> "this_month"
      _ -> "older"
    end
  end

  defp int(measurements, key, scale) do
    case Map.get(measurements, key) do
      n when is_number(n) -> round(n * scale)
      _ -> 0
    end
  end

  defp tool?(%{verb: "tool_" <> _}), do: true
  defp tool?(_), do: false

  defp flag(true), do: 1
  defp flag(_), do: 0

  defp unix(nil), do: nil
  defp unix(%DateTime{} = at), do: DateTime.to_unix(at)

  defp unix(%NaiveDateTime{} = at),
    do: at |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()

  # Prometheus labels are strings; an absent one is "none", not a dropped event.
  defp clean(meta),
    do: Map.new(meta, fn {k, v} -> {k, if(v in [nil, ""], do: "none", else: to_string(v))} end)
end
