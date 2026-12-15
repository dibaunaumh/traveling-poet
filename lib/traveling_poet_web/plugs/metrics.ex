defmodule TravelingPoetWeb.Plugs.Metrics do
  @moduledoc """
  `GET /metrics`: the Prometheus text Grafana scrapes (`TravelingPoet.PromEx`).
  Answers only with `Authorization: Bearer <METRICS_TOKEN>`; without a token
  configured the route does not exist (404), so nothing leaks by default.
  Sits before the request logger and `Plug.Telemetry`, so a scrape is neither
  a log line nor a request in the Phoenix metrics.
  """

  import Plug.Conn

  def init(opts), do: opts

  def call(%Plug.Conn{request_path: "/metrics"} = conn, _opts) do
    token = Application.get_env(:traveling_poet, :metrics_token)

    cond do
      not is_binary(token) or token == "" ->
        conn |> send_resp(404, "Not Found") |> halt()

      authorized?(conn, token) ->
        PromEx.Plug.call(conn, PromEx.Plug.init(prom_ex_module: TravelingPoet.PromEx))

      true ->
        conn |> send_resp(401, "Unauthorized") |> halt()
    end
  end

  def call(conn, _opts), do: conn

  defp authorized?(conn, token) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> given] -> Plug.Crypto.secure_compare(given, token)
      _ -> false
    end
  end
end
