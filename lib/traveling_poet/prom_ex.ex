defmodule TravelingPoet.PromEx do
  @moduledoc """
  Prometheus metrics for Grafana (docs/observability/grafana.md): the stock
  PromEx plugins (application, BEAM, Phoenix, Ecto, LiveView) and the poet's
  own (`PromEx.PoetPlugin`). Served at `/metrics` behind `METRICS_TOKEN`
  (`TravelingPoetWeb.Plugs.Metrics`) for Grafana to scrape.

  With `GRAFANA_URL` and `GRAFANA_TOKEN` set, every boot uploads the stock
  dashboards and the poet's own (`priv/grafana_dashboards/`) into a
  "Traveling Poet" folder, so the dashboards in Grafana are the ones in git.
  """

  use PromEx, otp_app: :traveling_poet

  alias PromEx.Plugins

  @impl true
  def plugins do
    [
      Plugins.Application,
      Plugins.Beam,
      {Plugins.Phoenix, router: TravelingPoetWeb.Router, endpoint: TravelingPoetWeb.Endpoint},
      {Plugins.Ecto, repos: [TravelingPoet.Repo]},
      Plugins.PhoenixLiveView,
      {TravelingPoet.PromEx.PoetPlugin, poll_rate: 120_000}
    ]
  end

  @impl true
  def dashboard_assigns do
    [
      datasource_id:
        Application.get_env(:traveling_poet, :grafana_prometheus_uid, "grafanacloud-prom"),
      default_selected_interval: "30s"
    ]
  end

  @impl true
  def dashboards do
    [
      {:prom_ex, "application.json"},
      {:prom_ex, "beam.json"},
      {:prom_ex, "phoenix.json"},
      {:prom_ex, "ecto.json"},
      {:prom_ex, "phoenix_live_view.json"},
      {:traveling_poet, "/grafana_dashboards/fleet.json"},
      {:traveling_poet, "/grafana_dashboards/readers.json"},
      {:traveling_poet, "/grafana_dashboards/costs.json"},
      {:traveling_poet, "/grafana_dashboards/feed.json"},
      {:traveling_poet, "/grafana_dashboards/fly.json"}
    ]
  end
end
