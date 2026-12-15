defmodule TravelingPoet.Observability.Loki do
  @moduledoc """
  Pushes log lines to Loki (Grafana Cloud Logs or a self-hosted Loki) over
  its HTTP push API, in batches, the way the AiC outbox sends events.

  Two streams, both labelled `service_name="traveling-poet"`:

    * `stream="events"`: every AiC event as one JSON line (`Observability.event/1`);
    * `stream="app"`: the app's own log lines at `LOKI_APP_LOG_LEVEL` and
      above (`LokiLogHandler`).

  Idle unless `LOKI_URL` is set. Fire-and-forget: a push is a cast, the
  buffer is bounded (the oldest lines go first), a failed batch is retried
  once and then dropped. Nothing in the app waits on Loki.
  """

  use GenServer

  require Logger

  @max_buffer 5_000
  @batch 500

  # -- client --------------------------------------------------------------

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def enabled?, do: is_binary(config()[:url]) and config()[:url] != ""

  @doc "Queues `line` (a map, sent as JSON) on `stream` with extra `labels`."
  def push(stream, labels, line) do
    with true <- enabled?(),
         pid when is_pid(pid) <- GenServer.whereis(__MODULE__),
         false <- pid == self() do
      GenServer.cast(pid, {:push, stream, labels, System.os_time(:nanosecond), line})
    else
      _ -> :skipped
    end
  end

  @doc "Sends what is buffered now (tests, shutdown)."
  def flush, do: GenServer.call(__MODULE__, :flush, 15_000)

  # -- server --------------------------------------------------------------

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    Logger.metadata(loki: false)
    schedule()
    {:ok, %{buffer: [], size: 0}}
  end

  @impl true
  def handle_cast({:push, stream, labels, ts, line}, state) do
    state = %{state | buffer: [{stream, labels, ts, line} | state.buffer], size: state.size + 1}
    state = if state.size > @max_buffer, do: trim(state), else: state
    {:noreply, if(state.size >= @batch, do: send_batch(state), else: state)}
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, :ok, send_batch(state)}

  @impl true
  def handle_info(:tick, state) do
    schedule()
    {:noreply, send_batch(state)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: send_batch(state)

  defp schedule, do: Process.send_after(self(), :tick, config()[:flush_ms] || 5_000)

  defp trim(state) do
    %{state | buffer: Enum.take(state.buffer, @max_buffer), size: @max_buffer}
  end

  defp send_batch(%{size: 0} = state), do: state

  defp send_batch(state) do
    body = %{streams: streams(Enum.reverse(state.buffer))}

    with error when error != :ok <- post(body),
         error when error != :ok <- post(body) do
      Logger.warning("Loki push dropped #{state.size} lines: #{inspect(error)}", loki: false)
    end

    %{state | buffer: [], size: 0}
  end

  # Loki takes one entry per stream (a label set) with its lines in order.
  def streams(entries) do
    base = %{service_name: "traveling-poet", deployment_environment: config()[:env] || "dev"}

    entries
    |> Enum.group_by(fn {stream, labels, _ts, _line} ->
      Map.merge(base, Map.put(labels, :stream, stream))
    end)
    |> Enum.map(fn {labels, lines} ->
      %{
        stream: Map.new(labels, fn {k, v} -> {to_string(k), to_string(v)} end),
        values:
          Enum.map(lines, fn {_s, _l, ts, line} ->
            [Integer.to_string(ts), Jason.encode!(line)]
          end)
      }
    end)
  end

  defp post(body) do
    cfg = config()

    req =
      Req.new(
        [
          url: String.trim_trailing(cfg[:url], "/") <> "/loki/api/v1/push",
          json: body,
          retry: false,
          receive_timeout: 10_000
        ] ++ auth(cfg) ++ (cfg[:req_options] || [])
      )

    case Req.post(req) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status}} -> {:http, status}
      {:error, e} -> {:error, Exception.message(e)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp auth(cfg) do
    case {cfg[:user], cfg[:token]} do
      {user, token} when is_binary(user) and is_binary(token) ->
        [auth: {:basic, "#{user}:#{token}"}]

      {nil, token} when is_binary(token) ->
        [auth: {:bearer, token}]

      _ ->
        []
    end
  end

  defp config, do: Application.get_env(:traveling_poet, :loki, [])
end
