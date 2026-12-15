defmodule TravelingPoet.GrafanaDashboardsTest do
  # The dashboards PromEx uploads to Grafana are the ones in git: each must
  # render and decode as PromEx's uploader does, and every poet metric a
  # panel queries must be one the app exports (a renamed metric would
  # otherwise leave an empty panel nobody notices).
  use ExUnit.Case, async: true

  alias PromEx.DashboardRenderer
  alias TravelingPoet.PromEx.PoetPlugin

  @own for {:traveling_poet, path} <- TravelingPoet.PromEx.dashboards(), do: path

  defp render(otp_app, path) do
    otp_app
    |> DashboardRenderer.build(path, :traveling_poet)
    |> DashboardRenderer.merge_assigns(otp_app: :traveling_poet)
    |> DashboardRenderer.merge_assigns(TravelingPoet.PromEx.dashboard_assigns())
    # as the uploader names a stock dashboard
    |> DashboardRenderer.merge_assigns(title: "TravelingPoet - PromEx #{Path.basename(path)}")
    |> DashboardRenderer.render_dashboard(TravelingPoet.PromEx)
    |> DashboardRenderer.decode_dashboard()
  end

  test "every dashboard, stock or ours, renders and decodes" do
    for {otp_app, path} <- TravelingPoet.PromEx.dashboards() do
      assert %{valid_json?: true, decoded_dashboard: %{"panels" => [_ | _]}} =
               render(otp_app, path),
             "#{otp_app}#{path} did not render"
    end
  end

  test "our dashboards query only metrics the app exports" do
    exported =
      ((PoetPlugin.event_metrics([]) |> List.wrap()) ++
         (PoetPlugin.polling_metrics([]) |> List.wrap()))
      |> Enum.flat_map(& &1.metrics)
      |> MapSet.new(&Enum.join(&1.name, "_"))

    for path <- @own do
      %{rendered_file: json} = render(:traveling_poet, path)

      for [name] <- Regex.scan(~r/\btpoet_[a-z_]+/, json) |> Enum.uniq() do
        assert name in exported, "#{path} queries #{name}, which the app does not export"
      end
    end
  end

  test "each of our dashboards links across to Alice-in-Context" do
    for path <- @own do
      %{decoded_dashboard: d} = render(:traveling_poet, path)
      assert Enum.any?(d["links"], &String.contains?(&1["url"] || "", "alice-in-context")), path
      assert "traveling-poet" in d["tags"]
    end
  end
end
