defmodule TravelingPoet.Observability do
  @moduledoc """
  Traveling Poet as Grafana sees it (docs/observability/grafana.md).

  Alice-in-Context and Grafana are fed from the same facts, so a founder can
  flip between the two and compare what each makes of them. Every event the
  AiC tap emits (`TravelingPoet.AiC.emit/1`) also comes through `event/1`,
  which turns it into what a Grafana-native team would collect:

    * a `[:traveling_poet, :aic, :event]` telemetry event, which
      `TravelingPoet.PromEx.PoetPlugin` counts into Prometheus metrics;
    * a JSON line on the `events` stream in Loki (`Observability.Loki`), the
      same feed AiC shows beside its twin;
    * an event on the current trace span, so a request's trace says what it
      told AiC.

  Traces (Phoenix, Bandit, Ecto) go out over OTLP (`setup/0`). Each part is
  idle until it is configured, and none of them can fail or slow the app.

  Privacy follows the AiC tap: a body marked `human_authored` or `private`
  never leaves the app; identities are `poet-<id>` / `user-<id>` with the
  display name, never an email.
  """

  require Logger
  require OpenTelemetry.Tracer, as: Tracer

  alias TravelingPoet.Observability.Loki

  @event [:traveling_poet, :aic, :event]
  # The measurements an event may carry (its `metrics`), as Prometheus sees them.
  @measures ~w(cost_usd cost_cents_est tokens_in tokens_out duration_ms credits)
  @private_bodies ~w(human_authored private)

  def telemetry_event, do: @event

  @doc """
  Attaches the OpenTelemetry instrumentation. Called once at boot; spans are
  dropped unless an OTLP endpoint is configured (config/runtime.exs).
  """
  def setup do
    if tracing?() do
      OpentelemetryBandit.setup()
      OpentelemetryPhoenix.setup(adapter: :bandit)
      OpentelemetryEcto.setup([:traveling_poet, :repo], db_statement: :disabled)
    end

    :ok
  rescue
    e ->
      Logger.warning("tracing setup failed: #{Exception.message(e)}")
      :error
  end

  def tracing?, do: Application.get_env(:traveling_poet, :otel_tracing, false)

  @doc "Mirrors one AiC event (the map `AiC.emit/1` is about to send). Never raises."
  def event(event) when is_map(event) do
    meta = tags(event)
    :telemetry.execute(@event, measurements(event), meta)
    Loki.push("events", %{type: meta.type}, line(event, meta))
    span_event(meta)
    :ok
  rescue
    e ->
      Logger.debug("observability mirror failed: #{inspect(e)}")
      :error
  end

  @doc """
  The labels Prometheus counts an event by. Few values each (a poet id, a
  tool, a channel), never a reader: readers are rows in Loki, not series.
  """
  def tags(event) do
    metadata = Map.get(event, :metadata) || %{}

    %{
      type: str(event[:type]) || "activity",
      verb: str(event[:verb]) || "unknown",
      poet: poet_id(event),
      channel: str(get(metadata, :channel)),
      status: status(event, metadata),
      tool: str(get(metadata, :tool)),
      phase: str(get(metadata, :phase)),
      model: model(event),
      kind: str(get(metadata, :kind)),
      sentiment: str(get(metadata, :sentiment)),
      published: get(metadata, :published)
    }
  end

  defp measurements(event) do
    metrics = Map.get(event, :metrics) || %{}

    Enum.reduce(@measures, %{count: 1}, fn key, acc ->
      case get(metrics, key) do
        n when is_number(n) -> Map.put(acc, String.to_atom(key), n)
        _ -> acc
      end
    end)
  end

  # The line Loki keeps: the whole event as AiC receives it, minus a body a
  # reader wrote.
  defp line(event, meta) do
    body =
      if str(event[:privacy]) in @private_bodies, do: nil, else: str(event[:body])

    %{
      id: event[:id],
      type: meta.type,
      verb: meta.verb,
      poet: meta.poet,
      actor: party(event[:actor]),
      recipient: party(event[:recipient]),
      subjects: event[:subjects],
      address: get(event[:hints] || %{}, :address),
      body: body && String.slice(body, 0, 500),
      privacy: str(event[:privacy]),
      metadata: event[:metadata],
      metrics: event[:metrics]
    }
    |> Map.reject(fn {_k, v} -> v in [nil, [], %{}] end)
  end

  defp span_event(meta) do
    if tracing?() do
      attrs =
        meta
        |> Map.take([:type, :verb, :poet, :tool, :channel, :status])
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Enum.map(fn {k, v} -> {"tpoet.#{k}", v} end)

      Tracer.add_event("aic.#{meta.verb}", attrs)
    end
  end

  # The poet the event is about: its actor, or the poet a scheduler run was for.
  defp poet_id(event) do
    Enum.find_value([event[:actor], event[:recipient]], fn
      %{kind: "agent", id: "poet-" <> _ = id} -> id
      _ -> nil
    end)
  end

  defp status(event, metadata) do
    cond do
      s = get(metadata, :status) -> str(s)
      event[:verb] == "daily_run" -> if get(metadata, :published), do: "published", else: "failed"
      event[:type] == "error" -> "error"
      true -> nil
    end
  end

  defp model(event) do
    Enum.find_value(event[:subjects] || [], fn
      %{kind: "model", id: id} -> str(id)
      _ -> nil
    end)
  end

  defp party(%{} = p),
    do: p |> Map.take([:kind, :id, :name]) |> Map.reject(fn {_, v} -> is_nil(v) end)

  defp party(_), do: nil

  defp get(map, key) when is_map(map) and is_atom(key),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp get(map, key) when is_map(map) and is_binary(key) do
    Map.get(map, key) ||
      Enum.find_value(map, fn {k, v} -> is_atom(k) and Atom.to_string(k) == key and v end)
  end

  defp get(_, _), do: nil

  defp str(nil), do: nil
  defp str(v) when is_binary(v), do: v
  defp str(v) when is_atom(v), do: Atom.to_string(v)
  defp str(v) when is_number(v), do: to_string(v)
  defp str(_), do: nil
end
