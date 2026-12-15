defmodule TravelingPoetWeb.MetricsPlugTest do
  use TravelingPoetWeb.ConnCase, async: false

  setup do
    on_exit(fn -> Application.delete_env(:traveling_poet, :metrics_token) end)
  end

  test "no /metrics at all until a token is configured", %{conn: conn} do
    assert conn |> get("/metrics") |> response(404)
  end

  test "a scrape without the token is refused", %{conn: conn} do
    Application.put_env(:traveling_poet, :metrics_token, "s3cret")
    assert conn |> get("/metrics") |> response(401)

    assert conn
           |> put_req_header("authorization", "Bearer wrong")
           |> get("/metrics")
           |> response(401)
  end

  test "with the token, Grafana gets the Prometheus text", %{conn: conn} do
    Application.put_env(:traveling_poet, :metrics_token, "s3cret")
    config = Application.get_env(:traveling_poet, TravelingPoet.PromEx)

    Application.put_env(
      :traveling_poet,
      TravelingPoet.PromEx,
      Keyword.put(config, :disabled, false)
    )

    on_exit(fn -> Application.put_env(:traveling_poet, TravelingPoet.PromEx, config) end)
    start_supervised!(TravelingPoet.PromEx)

    body =
      conn
      |> put_req_header("authorization", "Bearer s3cret")
      |> get("/metrics")
      |> response(200)

    assert body =~ "# TYPE traveling_poet_prom_ex_beam_"
  end
end
