defmodule TravelingPoet.Observability.LokiLogHandler do
  @moduledoc """
  An Erlang `:logger` handler that copies the app's log lines to Loki's `app`
  stream (`Observability.Loki`), at `LOKI_APP_LOG_LEVEL` (default `warning`)
  and above. The default is high on purpose: app logs can quote what a
  reader sent, and Grafana Cloud is a third party; errors are what a
  dashboard needs.

  Lines Loki's own pusher writes carry `loki: false` and are skipped, so a
  failing push cannot feed itself.
  """

  alias TravelingPoet.Observability.Loki

  @handler :loki

  def install(level) do
    :logger.remove_handler(@handler)
    :logger.add_handler(@handler, __MODULE__, %{level: level})
  end

  # :logger handler callback; runs in the process that logged.
  def log(%{level: level, msg: _, meta: meta} = event, _config) do
    unless Map.get(meta, :loki) == false do
      Loki.push("app", %{level: level}, %{
        level: level,
        msg: message(event),
        module: meta[:mfa] && inspect(elem(meta.mfa, 0)),
        request_id: meta[:request_id]
      })
    end

    :ok
  rescue
    _ -> :ok
  end

  defp message(event) do
    event
    |> :logger_formatter.format(%{single_line: true, template: [:msg]})
    |> IO.chardata_to_string()
    |> String.slice(0, 2_000)
  end
end
