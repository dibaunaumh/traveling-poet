defmodule TravelingPoet.TripPlanTest do
  use ExUnit.Case, async: true

  alias TravelingPoet.Guide.TripPlan

  defp place(name, category, rating, extra \\ %{}) do
    Map.merge(
      %{name: name, category: category, poet_rating: rating, hours: nil, lat: nil, lng: nil},
      Map.new(extra)
    )
  end

  # What the poet had logged in Phuket when the reader asked for a plan.
  defp phuket,
    do: [
      place("One Chun", "restaurant", 5, hours: "Opens 10:00 for lunch"),
      place("Go Benz Rice Porridge", "restaurant", 5, hours: "Daily 17:00–01:30"),
      place("Tu Kab Khao", "restaurant", 4, hours: "Until 20:30"),
      place("Promthep Cape", "viewpoint", 5),
      place("Nai Harn Beach", "attraction", 5),
      place("Old Town", "landmark", 4)
    ]

  defp nobody_saved, do: fn _ -> false end

  defp plan(places, days, saved? \\ nobody_saved()),
    do: places |> TripPlan.ranked(saved?) |> TripPlan.days(days, saved?)

  defp names(day), do: Enum.map(day.slots, &{&1.time, &1.place.name})

  describe "fits/1" do
    test "a place that opens in the late afternoon is an evening" do
      assert TripPlan.fits(place("Go Benz", "restaurant", 5, hours: "Daily 17:00–01:30")) ==
               [:evening]
    end

    test "a lunch room is a midday, a breakfast room a morning" do
      assert TripPlan.fits(place("One Chun", "restaurant", 5, hours: "Opens 10:00 for lunch")) ==
               [:midday]

      assert hd(TripPlan.fits(place("Nai Ek", "restaurant", 5, hours: "Daily 07:30–00:30"))) ==
               :morning
    end

    test "a viewpoint is first a sunset; a night market is only an evening" do
      assert hd(TripPlan.fits(place("Cape", "viewpoint", 5))) == :evening

      market =
        place("Walking Street", "shop", 4,
          topic: "markets-and-shopping/markets/night-and-walking-street-markets"
        )

      assert TripPlan.fits(market) == [:evening]
    end
  end

  describe "days/2" do
    test "one day is a morning out, lunch, and the sunset" do
      assert [day] = plan(phuket(), 1)

      assert names(day) == [
               morning: "Nai Harn Beach",
               midday: "One Chun",
               evening: "Promthep Cape"
             ]
    end

    test "more days never repeat a place, and stop when the places run out" do
      days = plan(phuket(), 3)
      used = Enum.flat_map(days, fn d -> Enum.map(d.slots, & &1.place.name) end)

      assert used == Enum.uniq(used)
      assert length(used) == 6
      assert length(days) <= 3
      assert Enum.all?(days, &(&1.slots != []))
    end

    test "a saved place goes in first" do
      saved? = &(&1.name == "Old Town")
      assert [day] = plan(phuket(), 1, saved?)
      assert {:morning, "Old Town"} in names(day)
    end

    test "a passed place leaves and the next best takes its slot" do
      left = Enum.reject(phuket(), &(&1.name == "Nai Harn Beach"))
      assert [day] = plan(left, 1)
      assert {:morning, "Old Town"} in names(day)
    end

    test "a day stays in one part of the island when it can" do
      # Two equally rated lunches: the one beside the morning's beach wins,
      # though the far one was logged first.
      places = [
        place("Far Lunch", "restaurant", 5, lat: 8.10, lng: 98.30, hours: "Lunch"),
        place("Near Lunch", "restaurant", 5, lat: 7.78, lng: 98.31, hours: "Lunch"),
        place("Beach", "attraction", 5, lat: 7.776, lng: 98.305)
      ]

      assert [day | _] = plan(places, 1)
      assert names(day) == [morning: "Beach", midday: "Near Lunch"]
    end

    test "nothing logged is no plan" do
      assert plan([], 2) == []
    end
  end

  test "candidates/2 leaves out dishes and events that have ended" do
    dish = place("Mee Hokkien", "restaurant", 5, kind: "dish")
    assert TripPlan.candidates([dish | phuket()]) == phuket()
  end

  test "note/1 names the one thing, then what not to miss, food apart" do
    note = phuket() |> TripPlan.ranked(nobody_saved()) |> TripPlan.note()

    assert note.one.name == "Promthep Cape"
    assert Enum.map(note.must, & &1.name) == ["Nai Harn Beach", "Old Town"]
    assert Enum.map(note.eat, & &1.name) == ["One Chun", "Go Benz Rice Porridge", "Tu Kab Khao"]
    assert note.more == []
  end

  test "placed/1 says where each planned place sits" do
    placed = phuket() |> plan(1) |> TripPlan.placed()
    assert placed["one chun"] == {1, :midday}
    refute Map.has_key?(placed, "old town")
  end

  describe "stays_by_stop/2" do
    defp at(iso), do: iso |> DateTime.from_iso8601() |> elem(1)

    defp stop(id, name, lat, lng, visited),
      do: %{id: id, place_name: name, lat: lat, lng: lng, visited_at: visited && at(visited)}

    defp stay(id, name, lat, lng, arrived),
      do: %{id: id, place_name: name, lat: lat, lng: lng, arrived_at: at(arrived)}

    test "a stay belongs to the stop whose arrival opened it, however far its centre" do
      stops = [
        stop(1, "Phuket Province, Thailand", 7.93, 98.35, "2026-12-01T21:18:16Z"),
        stop(2, "Krabi Province, Thailand", 8.11, 99.10, "2026-12-05T21:00:10Z"),
        stop(3, "Bangkok, Thailand", 13.75, 100.49, nil)
      ]

      stays = [
        stay(10, "Hua Hin", 12.57, 99.95, "2026-11-27T21:11:55Z"),
        stay(11, "Phuket Province, Thailand", 7.93, 98.35, "2026-12-01T21:18:16Z"),
        # Named for the beach, 40 km from the province's centre.
        stay(12, "Ao Nang", 8.03, 98.82, "2026-12-05T21:00:09Z")
      ]

      by_stop = TripPlan.stays_by_stop(stops, stays)

      assert Enum.map(by_stop[1], & &1.id) == [11]
      assert Enum.map(by_stop[2], & &1.id) == [12]
      assert by_stop[3] == []
    end

    test "a city the poet saw before the route existed still counts, by name or nearness" do
      stops = [
        stop(1, "Phuket Province, Thailand", 7.93, 98.35, "2026-12-01T21:18:16Z"),
        stop(2, "Bangkok, Thailand", 13.75, 100.49, nil)
      ]

      stays = [
        stay(20, "Bangkok", 13.74, 100.50, "2026-10-20T21:00:00Z"),
        stay(21, "Nonthaburi", 13.86, 100.51, "2026-10-23T21:00:00Z"),
        stay(22, "Hua Hin", 12.57, 99.95, "2026-11-27T21:11:55Z")
      ]

      by_stop = TripPlan.stays_by_stop(stops, stays)
      assert Enum.map(by_stop[2], & &1.id) == [20, 21]
      assert by_stop[1] == []
    end
  end
end
