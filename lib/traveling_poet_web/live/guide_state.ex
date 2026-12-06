defmodule TravelingPoetWeb.GuideState do
  @moduledoc """
  The trip guide's state, shared by the owner's `/guide` and the public
  `/p/:slug/guide`.

  Both views read the same data, honour the same query params and answer the
  same events; they differ only in how they resolve the poet and where they
  push_patch to. Keeping this out of the LiveViews is what stops the two
  drifting apart -- and a drift here would mean the public guide quietly
  showing something the owner's does not.
  """

  use Gettext, backend: TravelingPoetWeb.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3]

  alias TravelingPoet.{Bookmarks, Guide, Journal, Poets, Topics}
  alias TravelingPoet.Guide.{Place, TripPlan}
  alias TravelingPoet.Topics.Find

  @views ~w(map list itinerary)
  # A topic's finds are links, not addresses: nothing to put on a map. The
  # route drawing takes its place.
  @topic_views ~w(route list itinerary)
  # List, not map, is the default: coordinates arrive asynchronously and are
  # allowed to fail, so list is the view that always has something in it.
  @default_view "list"
  # What the reader saved (card-70) has no stays or days: map and list only.
  @saved_views ~w(map list)

  def views, do: @views

  @doc """
  Applies view/filter/stay from the URL, then loads the places.

  Ends by pushing the pins to the map. That is not optional: the map div is
  `phx-update="ignore"` (Leaflet owns its DOM), so a changed `data-places`
  attribute does NOT re-render it. Without this push, switching city or filter
  while the map is open left the previous stay's pins sitting there -- the
  list and itinerary updated correctly and only the map lied.
  """
  def apply_params(socket, params) do
    # Saved is the reader's own, like topics: only the owner's guide opts in.
    saved? = socket.assigns[:show_topics] == true and params["saved"] == "1"

    socket =
      socket
      |> assign_journeys()
      |> assign(:saved_view, saved?)
      |> assign_topic(if(saved?, do: nil, else: params["topic"]))
      |> assign_trip_view(params)

    # A topic opens on its route: the drawing stands where the map does for
    # places, and a map asked for by URL lands there too.
    {views, filters, default_view} =
      cond do
        saved? -> {@saved_views, Guide.filter_groups(), @default_view}
        socket.assigns.topic -> {@topic_views, Find.filter_groups(), "route"}
        true -> {@views, Guide.filter_groups(), @default_view}
      end

    socket
    |> assign(:view, param(params, "view", views, default_view))
    |> assign(:filter, param(params, "filter", filters, "all"))
    |> assign_stay(params["stay"])
    |> assign(:excursion_param, params["excursion"])
    |> assign_places()
    |> select_from_param(params["place"])
    |> push_map()
  end

  # `?place=` opens the guide on one place's card (Discover links here, with
  # the place's stay). A place not among those shown is simply not selected.
  defp select_from_param(socket, id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} -> select_place(socket, n)
      _ -> socket
    end
  end

  defp select_from_param(socket, _), do: socket

  # Topics are the owner's: the LiveView opts in with `show_topics`. The
  # public guide never does, so a crafted ?topic= there is simply ignored and
  # a public page never lists what its poet's companion follows.
  defp assign_journeys(socket) do
    {journeys, saved_count} =
      if socket.assigns[:show_topics],
        do:
          {Topics.list_guide_topics(socket.assigns.poet.id),
           Bookmarks.count(socket.assigns.current_user.id)},
        else: {[], 0}

    socket |> assign(:journeys, journeys) |> assign(:saved_count, saved_count)
  end

  defp assign_topic(socket, requested) do
    topic =
      Enum.find_value(socket.assigns.journeys, fn {t, _count} ->
        to_string(t.id) == requested && t
      end)

    assign(socket, :topic, topic)
  end

  # Whitelisted, never String.to_atom on user input.
  defp param(params, key, allowed, default) do
    case params[key] do
      value when is_binary(value) -> if value in allowed, do: value, else: default
      _ -> default
    end
  end

  defp assign_stay(socket, requested) do
    poet = socket.assigns.poet
    stays = Guide.list_stays(poet.id)

    stay =
      Enum.find(stays, fn s -> to_string(s.id) == requested end) || default_stay(stays, poet)

    socket |> assign(:stays, stays) |> assign(:stay, stay)
  end

  # Prefer the stay the poet is on now, but fall back to the most recent one
  # that actually has places. A poet who arrived somewhere yesterday would
  # otherwise open the guide to an empty page while its whole trip sits one
  # click away.
  defp default_stay(stays, poet) do
    current = Poets.current_path_point(poet.id)
    Enum.find(stays, &(current && &1.id == current.id)) || List.first(stays)
  end

  @doc """
  Reloads the places for the current stay and filter.

  `published_only` is left at its default, so a draft entry's places are
  unreachable from BOTH views -- the owner does not get an early look at what
  the poet has not published yet, and the public view cannot leak one.
  """
  def assign_places(socket),
    do: socket |> load_places() |> TravelingPoetWeb.GoogleMapsSaving.assign_ids()

  defp load_places(%{assigns: %{saved_view: true}} = socket),
    do: socket |> assign(:trip, nil) |> assign_saved()

  defp load_places(%{assigns: %{trip_view: true}} = socket), do: assign_trip(socket)
  defp load_places(%{assigns: %{topic: %{} = _topic}} = socket), do: assign_finds(socket)

  defp load_places(socket) do
    %{poet: poet, stay: stay, filter: filter} = socket.assigns
    socket = assign(socket, :trip, nil)

    all =
      poet.id
      |> Guide.list_places(path_point_id: stay_id(stay))
      # Logged again on a later day before the poet knew better: shown once,
      # as first logged. The data keeps both; the guide lists the place once.
      |> Guide.dedupe_by_name()
      |> sort_ended_last()

    shown = if filter == "all", do: all, else: Enum.filter(all, &in_group?(&1, filter))

    socket
    |> assign(:counts, Guide.counts_by_group(all))
    |> assign(:places, shown)
    |> assign(:days, Guide.group_by_day(shown))
    |> assign(:map_places, Guide.map_payload(shown, poet.name))
    |> assign(:unmapped, Guide.unmapped_count(shown))
    |> assign(:media, media_for(shown))
    |> assign(:excursions, [])
    |> assign(:excursion, nil)
    |> assign(:route, nil)
    |> assign(:finds, [])
    |> assign(:find_days, [])
    |> keep_selection()
  end

  @doc """
  A topic's side of the guide: its published excursions (the destination pills),
  the one picked or all of them, and their finds under the kind filter.
  Place assigns are emptied so the map hook is told there is nothing to pin.
  """
  def assign_finds(socket) do
    %{poet: poet, topic: topic, filter: filter} = socket.assigns
    excursions = Topics.list_published_excursions(poet.id, topic.id)

    excursion =
      Enum.find(excursions, &(to_string(&1.id) == socket.assigns[:excursion_param]))

    # The drawing shows the whole journey, whichever destination or chip is picked.
    all_by_entry =
      excursions |> Enum.map(& &1.journal_entry_id) |> Topics.list_finds_for_entries()

    picked = if excursion, do: [excursion], else: excursions
    by_entry = picked |> Enum.map(& &1.journal_entry_id) |> Topics.list_finds_for_entries()
    all = Enum.flat_map(picked, &Map.get(by_entry, &1.journal_entry_id, []))

    shown =
      if filter == "all", do: all, else: Enum.filter(all, &(Find.group_for(&1.kind) == filter))

    socket
    |> assign(:trip, nil)
    |> assign(:excursions, excursions)
    |> assign(:excursion, excursion)
    |> assign(:route, Topics.guide_diagram(topic, excursions, all_by_entry))
    |> assign(:finds, shown)
    |> assign(:find_days, find_days(picked, shown))
    |> assign(:counts, find_counts(all))
    |> assign(:media, media_for(shown))
    |> assign(:places, [])
    |> assign(:days, [])
    |> assign(:map_places, [])
    |> assign(:unmapped, 0)
    |> assign(:selected, nil)
  end

  @doc """
  The reader's saved places and finds, from any poet (`Bookmarks.list/1`).
  Places go on the map and list under the usual filters; finds sit below
  the list. Each item links back to the page it came from.
  """
  def assign_saved(socket) do
    %{current_user: user, poet: own, filter: filter} = socket.assigns
    saved = Bookmarks.list(user.id)

    places = for %{item: %TravelingPoet.Guide.Place{} = p} <- saved, do: p
    finds = for %{item: %Find{} = f} <- saved, do: f
    shown = if filter == "all", do: places, else: Enum.filter(places, &in_group?(&1, filter))

    poets = for %{poet: %{} = poet} <- saved, into: %{}, do: {poet.id, poet}

    sources =
      for %{item: item, poet: poet} <- saved, into: %{}, do: {item.id, source(poet, own, item)}

    map_places =
      shown
      |> Enum.flat_map(fn p -> Guide.map_payload([p], (poets[p.poet_id] || own).name) end)
      |> Enum.with_index(1)
      |> Enum.map(fn {pin, n} -> %{pin | n: n} end)

    socket
    |> assign(:counts, Guide.counts_by_group(places))
    |> assign(:places, shown)
    |> assign(:days, [])
    |> assign(:plan_days, plan_days(socket))
    |> assign(:day_plan, TravelingPoet.Guide.DayPlan.plan(shown, plan_days(socket)))
    |> assign(:map_places, map_places)
    |> assign(:unmapped, Guide.unmapped_count(shown))
    |> assign(:media, media_for(shown ++ finds))
    |> assign(:saved_finds, finds)
    |> assign(:saved_poets, poets)
    |> assign(:saved_sources, sources)
    |> assign(:excursions, [])
    |> assign(:excursion, nil)
    |> assign(:route, nil)
    |> assign(:finds, [])
    |> assign(:find_days, [])
    |> keep_selection()
  end

  ## My trip (card-102)

  # The route is the owner's plan, like topics and Saved: a public guide
  # never shows it. With two stops or more it is where the guide opens,
  # because a reader with a route came to ask "what do I do in each city";
  # `?trip=0`, a topic, Saved, or a link to one place all step past it.
  defp assign_trip_view(socket, params) do
    stops =
      if socket.assigns[:show_topics], do: Poets.route_stops(socket.assigns.poet), else: []

    stops = if length(stops) >= 2, do: stops, else: []

    on? =
      stops != [] and not socket.assigns.saved_view and is_nil(socket.assigns.topic) and
        params["trip"] != "0" and is_nil(params["place"])

    socket
    |> assign(:trip_stops, stops)
    |> assign(:trip_view, on?)
    |> assign(:trip_params, Map.take(params, ~w(stop days way)))
  end

  # One row per place, and of a place logged on two days the log that has
  # the drawing: the poet draws one of them (`Guide.PlaceDrawings`).
  defp drawn_first(places) do
    drawn = for p <- places, p.media_id, into: %{}, do: {TripPlan.key(p), p}
    places |> Guide.dedupe_by_name() |> Enum.map(&Map.get(drawn, TripPlan.key(&1), &1))
  end

  @doc """
  The route, one stop picked: its ready days and its full list
  (`Guide.TripPlan`), out of the places the poet published from the stays
  that stop led to. Saved places go in first and passed ones are left out,
  so the reader's two verdicts are the whole of the plan's state.
  """
  def assign_trip(socket) do
    %{poet: poet, trip_stops: stops, trip_params: params, bookmarks: bookmarks} = socket.assigns

    stays = Poets.list_path_points(poet.id)
    by_stop = TripPlan.stays_by_stop(stops, stays)
    current = Poets.current_path_point(poet.id)

    places_by_stay =
      poet.id |> Guide.list_places() |> Enum.group_by(& &1.path_point_id)

    places_of = fn stop ->
      by_stop
      |> Map.get(stop.id, [])
      |> Enum.flat_map(&Map.get(places_by_stay, &1.id, []))
      |> drawn_first()
      |> TripPlan.candidates()
    end

    next = Enum.find(stops, &is_nil(&1.visited_at))

    rows =
      stops
      |> Enum.with_index(1)
      |> Enum.map(fn {stop, n} ->
        here? =
          current != nil and Enum.any?(Map.get(by_stop, stop.id, []), &(&1.id == current.id))

        state =
          cond do
            here? -> :here
            stop.visited_at -> :visited
            next && next.id == stop.id -> :next
            true -> :later
          end

        %{n: n, stop: stop, name: stop_name(stop), state: state, places: places_of.(stop)}
      end)

    picked =
      Enum.find(rows, &(to_string(&1.stop.id) == params["stop"])) ||
        Enum.find(rows, &(&1.state == :here and &1.places != [])) ||
        rows |> Enum.filter(&(&1.places != [])) |> List.last() ||
        List.first(rows)

    saved? = fn p -> bookmarks != nil and Bookmarks.saved?(bookmarks, p) end
    passed? = fn p -> bookmarks != nil and Bookmarks.passed?(bookmarks, p) end

    {passed, open} = Enum.split_with(picked.places, passed?)
    ranked = TripPlan.ranked(open, saved?)
    days = trip_days(params["days"])
    plan = TripPlan.days(ranked, days, saved?)

    trip = %{
      rows: rows,
      row: picked,
      days: days,
      way: if(params["way"] == "note", do: "note", else: "days"),
      plan: plan,
      placed: TripPlan.placed(plan),
      note: TripPlan.note(ranked),
      passed: passed,
      count: length(open)
    }

    socket
    |> assign(:trip, trip)
    |> assign(:media, media_for(picked.places))
    |> assign(:counts, %{})
    |> assign(:places, [])
    |> assign(:days, [])
    |> assign(:map_places, [])
    |> assign(:unmapped, 0)
    |> assign(:excursions, [])
    |> assign(:excursion, nil)
    |> assign(:route, nil)
    |> assign(:finds, [])
    |> assign(:find_days, [])
    |> assign(:selected, nil)
  end

  defp trip_days(value) do
    case Integer.parse(to_string(value)) do
      {n, ""} -> n |> max(1) |> min(TripPlan.max_days())
      _ -> 1
    end
  end

  # "Krabi Province, Thailand" is "Krabi Province" on a button.
  defp stop_name(stop),
    do: stop.place_name |> String.split(",") |> List.first() |> String.trim()

  # How many days the reader asked Plan my days for; three until they say.
  defp plan_days(socket), do: Map.get(socket.assigns, :plan_days, 3)

  # The reader's own pages open in their journal, anyone else's in public.
  defp source(nil, _own, _item), do: nil

  # A pick near home kept from its week (card-71): no page, its list instead
  defp source(_poet, _own, %TravelingPoet.Guide.Place{journal_entry_id: nil, entry_date: nil}),
    do: {dgettext("guide", "From Near you"), "/guide/near"}

  defp source(poet, own, %{entry_date: %Date{} = date}) do
    day = Date.to_iso8601(date)

    if poet.id == own.id,
      do: {dgettext("guide", "From your journal"), "/journal/#{day}"},
      else:
        {dgettext("guide", "From %{poet}'s journal", poet: poet.name), "/p/#{poet.slug}/#{day}"}
  end

  defp source(_poet, _own, _item), do: nil

  # One stop per excursion, numbered in the order they happened, each with
  # the finds that survived the filter. An excursion the filter emptied
  # stays, so "Excursion 2" never becomes "Excursion 1" under a chip.
  defp find_days(excursions, finds) do
    by_entry = Enum.group_by(finds, & &1.journal_entry_id)

    excursions
    |> Enum.with_index(1)
    |> Enum.map(fn {x, n} ->
      %{n: n, excursion: x, finds: Map.get(by_entry, x.journal_entry_id, [])}
    end)
  end

  defp find_counts(finds) do
    finds
    |> Enum.frequencies_by(&Find.group_for(&1.kind))
    |> Map.put("all", length(finds))
  end

  # An events tab whose first cards are exhibitions that closed weeks ago is
  # worse than an empty one. They stay visible -- the poet did write about
  # them, and hiding them silently would be its own small lie -- but they sink
  # below everything a reader could still act on.
  defp sort_ended_last(places) do
    today = Date.utc_today()
    Enum.sort_by(places, &Place.ended?(&1, today))
  end

  defp stay_id(nil), do: :any
  defp stay_id(stay), do: stay.id

  defp in_group?(place, group), do: Place.group_for(place.category) == group

  defp media_for(places) do
    places
    |> Enum.map(& &1.media_id)
    |> Enum.reject(&is_nil/1)
    |> Map.new(&{&1, Journal.get_media(&1)})
  end

  # A selected pin that the new filter excludes must not keep its detail card
  # open beside a map that no longer shows it.
  defp keep_selection(socket) do
    selected = socket.assigns[:selected]
    still_shown = selected && Enum.find(socket.assigns.places, &(&1.id == selected.id))
    assign(socket, :selected, still_shown)
  end

  @doc "Selects a place by id, ignoring one that is not currently shown."
  def select_place(socket, id) do
    assign(socket, :selected, Enum.find(socket.assigns.places, &(&1.id == id)))
  end

  @doc """
  Pushes the current pins to the map hook.

  `phx-update="ignore"` means a changed data attribute never re-renders the
  map, so filter and geocode changes have to arrive as an event.
  """
  def push_map(socket) do
    # Only meaningful once the client is connected; on the dead render the
    # hook has not mounted and reads data-places itself.
    if Phoenix.LiveView.connected?(socket) do
      push_event(socket, "map:update", %{places: socket.assigns.map_places})
    else
      socket
    end
  end

  @doc "The query string shared by both guides' push_patch targets."
  def query(socket, overrides) do
    %{view: view, filter: filter, stay: stay} = socket.assigns
    topic = socket.assigns[:topic]
    excursion = socket.assigns[:excursion]
    trip = socket.assigns[:trip]

    trip_query =
      cond do
        trip ->
          %{
            "trip" => "1",
            "stop" => to_string(trip.row.stop.id),
            "days" => to_string(trip.days),
            "way" => trip.way
          }

        socket.assigns[:trip_stops] not in [nil, []] ->
          %{"trip" => "0"}

        true ->
          %{}
      end

    %{
      "view" => view,
      "filter" => filter,
      "stay" => stay && to_string(stay.id),
      "topic" => topic && to_string(topic.id),
      "saved" => socket.assigns[:saved_view] && "1",
      "excursion" => excursion && to_string(excursion.id)
    }
    |> Map.merge(trip_query)
    |> Map.merge(Map.new(overrides, fn {k, v} -> {to_string(k), to_string(v)} end))
    |> then(fn query ->
      # A guide with no route has no trip to step past: its URLs stay as
      # they were.
      if socket.assigns[:trip_stops] in [nil, []],
        do: Map.drop(query, ~w(trip stop days way)),
        else: query
    end)
    |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
  end
end
