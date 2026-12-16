defmodule TravelingPoet.GrafanaDashboardsTest do
  # The dashboards uploaded to Grafana at boot are the ones in git: each must
  # render and decode as the upload renders it, and every poet metric a
  # panel queries must be one the app exports (a renamed metric would
  # otherwise leave an empty panel nobody notices).
  use ExUnit.Case, async: true

  alias TravelingPoet.Observability.GrafanaDashboards
  alias TravelingPoet.PromEx.PoetPlugin

  @own for {:traveling_poet, path} <- TravelingPoet.PromEx.dashboards(), do: path

  # rendered once, exactly as the boot upload renders them
  setup_all do
    %{rendered: GrafanaDashboards.render_all()}
  end

  test "every dashboard, stock or ours, renders and decodes", %{rendered: all} do
    for {path, rendered} <- all do
      assert %{valid_json?: true, decoded_dashboard: %{"panels" => [_ | _]}} = rendered,
             "#{path} did not render"
    end
  end

  test "our dashboards query only metrics the app exports", %{rendered: all} do
    exported =
      ((PoetPlugin.event_metrics([]) |> List.wrap()) ++
         (PoetPlugin.polling_metrics([]) |> List.wrap()))
      |> Enum.flat_map(& &1.metrics)
      |> MapSet.new(&Enum.join(&1.name, "_"))

    for path <- @own do
      %{rendered_file: json} = Map.new(all)[path]

      for [name] <- Regex.scan(~r/\btpoet_[a-z_]+/, json) |> Enum.uniq() do
        assert name in exported, "#{path} queries #{name}, which the app does not export"
      end
    end
  end

  test "each of our dashboards links across to Alice-in-Context", %{rendered: all} do
    for path <- @own do
      %{decoded_dashboard: d} = Map.new(all)[path]
      assert Enum.any?(d["links"], &String.contains?(&1["url"] || "", "alice-in-context")), path
      assert "traveling-poet" in d["tags"]
    end
  end
end
