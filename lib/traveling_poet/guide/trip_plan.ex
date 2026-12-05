defmodule TravelingPoet.Guide.TripPlan do
  @moduledoc """
  My trip (card-102): for each stop of a reader's route, ready-made days out
  of the places the poet logged there. Pure.

  A reader planning a real trip asked what to do in each city and got the
  guide: the poet's days in the order it lived them, every stop it ever
  made, most of them off her route. This turns the same places around. One
  stop at a time, a day is a morning, a midday and an evening, filled with
  the poet's best-rated places that fit that part of the day.

  The reader steers with the two verdicts the guide already has. A saved
  place goes in first; a passed place ("Not for me") leaves the plan and the
  next best takes its slot. Nothing else is stored.
  """
  alias TravelingPoet.Geo
  alias TravelingPoet.Guide.Place

  @times [:morning, :midday, :evening]
  @max_days 3
  # A day stays in one part of town when it can: a place this far from the
  # day's first place waits behind the nearer ones.
  @near_km 8
  # A stay the route never led to (the poet wandered there before the route
  # existed) still belongs to a stop this close to it.
  @same_city_km 25

  def times, do: @times
  def max_days, do: @max_days

  @doc """
  Which stays belong to which stop: `%{stop.id => [stay]}`.

  A stop is often a province or a district ("Krabi Province"), and its
  geocoded centre can be 40 km from the beach the poet slept at, so distance
  alone would miss. Time does not: `visited_at` is stamped in the request
  that opens the stay, so every stay opened from one arrival until the next
  stop's arrival is that stop's. A stay left over is matched by name or by
  distance.
  """
  def stays_by_stop(stops, stays) do
    visited =
      stops |> Enum.filter(& &1.visited_at) |> Enum.sort_by(& &1.visited_at, DateTime)

    windows =
      visited
      |> Enum.zip(Enum.drop(visited, 1) ++ [nil])
      |> Enum.map(fn {stop, next} -> {stop, stop.visited_at, next && next.visited_at} end)

    Enum.reduce(stays, Map.new(stops, &{&1.id, []}), fn stay, acc ->
      case by_time(stay, windows) || by_place(stay, stops) do
        nil -> acc
        stop -> Map.update!(acc, stop.id, &[stay | &1])
      end
    end)
    |> Map.new(fn {id, list} -> {id, Enum.reverse(list)} end)
  end

  # A minute of slack: the stay opens a moment before the stop is stamped.
  defp by_time(%{arrived_at: %DateTime{} = at}, windows) do
    Enum.find_value(windows, fn {stop, from, until} ->
      after_from? = DateTime.diff(at, from) >= -60
      before_until? = is_nil(until) or DateTime.diff(at, until) < -60
      after_from? and before_until? and stop
    end)
  end

  defp by_time(_stay, _windows), do: nil

  defp by_place(stay, stops) do
    Enum.find(stops, &same_name?(&1.place_name, stay.place_name)) ||
      stops
      |> Enum.filter(&(located?(&1) and located?(stay)))
      |> Enum.map(&{Geo.distance_km(&1.lat, &1.lng, stay.lat, stay.lng), &1})
      |> Enum.filter(fn {km, _} -> km <= @same_city_km end)
      |> Enum.min_by(&elem(&1, 0), fn -> nil end)
      |> then(&(&1 && elem(&1, 1)))
  end

  defp same_name?(a, b) when is_binary(a) and is_binary(b),
    do: city(a) != "" and city(a) == city(b)

  defp same_name?(_, _), do: false

  defp city(name),
    do: name |> String.split(",") |> List.first() |> String.trim() |> String.downcase()

  defp located?(%{lat: lat, lng: lng}), do: is_number(lat) and is_number(lng)

  @doc """
  The places a plan can use: somewhere to go (not a dish, a person or an
  artwork logged for the record), not an event that has ended.
  """
  def candidates(places, today \\ Date.utc_today()) do
    Enum.filter(places, fn p ->
      is_nil(Map.get(p, :kind)) and not ended?(p, today)
    end)
  end

  defp ended?(%Place{} = p, today), do: Place.ended?(p, today)
  defp ended?(_p, _today), do: false

  @doc """
  The parts of the day a place fits, best first.

  The poet does not say when to go, so this reads what it did say: the
  category, the subject the app filed the place under, and the opening
  hours as the poet copied them. A place that opens at five in the
  afternoon is an evening, whatever else it is.
  """
  def fits(place) do
    opens = opening_hour(Map.get(place, :hours))
    night? = night?(place)

    cond do
      night? or (opens && opens >= 16) -> [:evening]
      place.category == "cafe" -> [:morning, :midday]
      (place.category == "restaurant" and opens) && opens <= 8 -> [:morning, :midday]
      place.category == "restaurant" and lunch?(place) -> [:midday]
      place.category == "restaurant" -> [:midday, :evening]
      place.category == "viewpoint" -> [:evening, :morning]
      place.category == "event" -> [:evening, :midday]
      market?(place) -> [:morning, :midday]
      true -> [:morning, :midday]
    end
  end

  defp night?(place) do
    topics = "#{Map.get(place, :topic)} #{Map.get(place, :second_topic)}"

    Map.get(place, :place_type) == "bar_or_brewery" or
      String.contains?(topics, ["night-", "bars-and-cocktail"])
  end

  defp market?(place) do
    Map.get(place, :place_type) == "market" or
      String.contains?("#{Map.get(place, :topic)}", "markets")
  end

  defp lunch?(place),
    do: String.match?("#{Map.get(place, :hours)}", ~r/lunch/i)

  # The first clock time in the hours line: "Daily 17:00–01:30" is 17.
  defp opening_hour(hours) when is_binary(hours) do
    # Not `\\b`: the dash after "17:00" is a letter to a bytewise regex.
    case Regex.run(~r/(?<!\d)(\d{1,2})[:.](\d{2})(?!\d)/, hours) do
      [_, h, _m] -> String.to_integer(h)
      _ -> nil
    end
  end

  defp opening_hour(_), do: nil

  @doc "Whether the place is somewhere to eat, for the note's sections."
  def food?(place), do: place.category in ~w(restaurant cafe) or market?(place)

  @doc """
  The places in the order a plan takes them: the reader's saved ones, then
  by the poet's rating, then as logged. `saved?` is a 1-arity function.
  """
  def ranked(places, saved?) do
    places
    |> Enum.with_index()
    |> Enum.sort_by(fn {p, i} -> {not saved?.(p), -(Map.get(p, :poet_rating) || 0), i} end)
    |> Enum.map(&elem(&1, 0))
  end

  @doc """
  `[%{day: 1, slots: [%{time: :morning, place: place}, ...]}]` for up to
  `days` days. `ranked` is `ranked/2`'s list with the passed places already
  taken out. A slot nothing fits is left out, and so is a day with none.
  """
  def days(ranked, days, saved? \\ fn _ -> false end) when is_integer(days) do
    n = days |> max(1) |> min(@max_days)

    # Places of one standing (saved or not, same rating) share a tier, so
    # what breaks a tie below never outranks the reader or the poet.
    tiered =
      ranked
      |> Enum.with_index()
      |> Enum.map(fn {p, i} -> {p, {not saved?.(p), -(Map.get(p, :poet_rating) || 0)}, i} end)

    {plan, _used} =
      Enum.reduce(1..n, {[], MapSet.new()}, fn day, {plan, used} ->
        {slots, used} = fill_day(tiered, used)
        {[%{day: day, slots: slots} | plan], used}
      end)

    plan |> Enum.reverse() |> Enum.reject(&(&1.slots == []))
  end

  defp fill_day(ranked, used) do
    {slots, used, _anchor} =
      Enum.reduce(@times, {[], used, nil}, fn time, {slots, used, anchor} ->
        case pick(ranked, used, time, anchor, Enum.any?(slots, &food?(&1.place))) do
          nil ->
            {slots, used, anchor}

          place ->
            {[%{time: time, place: place} | slots], MapSet.put(used, key(place)), anchor || place}
        end
      end)

    {Enum.reverse(slots), used}
  end

  # The best place for this part of the day: one whose first choice it is
  # before one that merely can, a near one before a far one, then by
  # standing. Between equals, a day that has eaten takes the sunset over a
  # second table.
  defp pick(tiered, used, time, anchor, ate?) do
    tiered
    |> Enum.filter(fn {p, _tier, _i} ->
      not MapSet.member?(used, key(p)) and time in fits(p)
    end)
    |> Enum.min_by(
      fn {p, tier, i} ->
        {hd(fits(p)) != time, far?(p, anchor), tier, ate? and food?(p), i}
      end,
      fn -> nil end
    )
    |> then(&(&1 && elem(&1, 0)))
  end

  defp far?(_place, nil), do: false

  defp far?(place, anchor) do
    located?(place) and located?(anchor) and
      Geo.distance_km(place.lat, place.lng, anchor.lat, anchor.lng) > @near_km
  end

  @doc "What a plan knows a place by. Two logs of one place are one place."
  def key(place), do: place.name |> String.trim() |> String.downcase()

  @doc """
  Where each planned place sits: `%{key => {day, time}}`, so the full list
  can say "In your plan" beside it.
  """
  def placed(plan) do
    for %{day: day, slots: slots} <- plan, %{time: time, place: place} <- slots, into: %{} do
      {key(place), {day, time}}
    end
  end

  @doc """
  The full list of a stop, as a friend would hand it over: the one thing,
  what not to miss, where to eat, and the rest. `ranked` as for `days/2`.
  """
  def note(ranked) do
    {food, sights} = Enum.split_with(ranked, &food?/1)
    one = List.first(sights) || List.first(food)
    rest = Enum.reject(sights, &(one && key(&1) == key(one)))
    {must, more} = Enum.split_with(rest, &((Map.get(&1, :poet_rating) || 0) >= 4))

    %{
      one: one,
      must: must,
      eat: Enum.reject(food, &(one && key(&1) == key(one))),
      more: more
    }
  end
end
