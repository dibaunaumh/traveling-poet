defmodule TravelingPoetWeb.RouteComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias TravelingPoet.Topics.Route
  alias TravelingPoetWeb.RouteComponents

  # On a Hebrew page the drawing's labels ran off the left of the paper: the
  # SVG inherited rtl, which turns a start-anchored label around its anchor.
  # The stylesheet now draws the route left to right, so every label has to
  # carry its own direction or a Hebrew date reads backwards.
  test "every label carries its own direction" do
    diagram =
      Route.build("בטבע", [
        %{id: 1, label: "Kōkeʻe State Park", date: ~D[2026-11-12], url: "https://example.com"},
        %{id: 2, label: "שביל קנה סוכר", date: ~D[2026-12-03], url: nil, current?: true}
      ])

    html = render_component(&RouteComponents.excursion_route/1, diagram: diagram)

    for label <- ["בטבע", "Kōkeʻe State Park", "שביל קנה סוכר"] do
      assert html =~ "\u2068#{label}\u2069"
    end

    dates = Regex.scan(~r/class="route-destination-date"[^>]*>\s*([^<]*?)\s*</u, html)
    assert length(dates) == 2

    assert Enum.all?(dates, fn [_, d] ->
             String.starts_with?(d, "\u2068") and String.ends_with?(d, "\u2069")
           end)
  end

  test "a missing label stays missing" do
    assert RouteComponents.isolate(nil) == nil
  end
end
