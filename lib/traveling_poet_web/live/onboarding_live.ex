defmodule TravelingPoetWeb.OnboardingLive do
  @moduledoc """
  Three-step setup that can be finished without typing: every screen arrives
  pre-filled (a random poet, a random starting city, Wanderer mission) and
  Continue is always enabled on the default path. Anything picked here can be
  changed later in Settings, and each step change is recorded in
  `users.onboarding_step` so drop-off is visible.
  """
  use TravelingPoetWeb, :live_view

  import TravelingPoetWeb.PoetComponents

  alias TravelingPoet.{Accounts, Geocoder, Poets}
  alias TravelingPoet.AppLoop.NewPoets
  alias TravelingPoet.Geocoder.Destinations
  alias TravelingPoet.Poets.Presets
  alias TravelingPoet.Topics
  alias TravelingPoet.Topics.Topic

  require Logger

  # The scout itinerary lives inside :journey, so the list is the same for
  # both missions.
  @steps [:poet, :journey, :send_off]

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user

    if user.onboarding_completed and Poets.get_poet_by_user(user.id) do
      {:ok, push_navigate(socket, to: ~p"/journal")}
    else
      # The static render and the connected mount are different processes;
      # seeding per user keeps the pre-picked name/city identical across the
      # two (no visible flicker on connect) and makes tests deterministic.
      :rand.seed(:exsss, {user.id, user.id * 7 + 1, user.id * 13 + 5})

      reading_list = Geocoder.reading_list()

      socket =
        socket
        |> assign(:page_title, dgettext("onboarding", "Set up your poet"))
        |> assign(:step, :poet)
        |> assign(:user_name, user.name || "")
        |> assign(:taken_names, Poets.taken_names())
        |> then(
          &assign(
            &1,
            :poet_name,
            Presets.random_name(nil, &1.assigns.taken_names, &1.assigns.locale)
          )
        )
        |> assign(:personalities, Presets.personalities(socket.assigns.locale))
        |> assign(:personality_idx, Presets.random_personality_index(socket.assigns.locale))
        |> assign(:personality_custom, "")
        |> assign(:personality_mode, :preset)
        |> assign(:verbosity, "balanced")
        |> assign(:more_open, false)
        |> assign(:reading_list, reading_list)
        |> assign(:selected_reading, MapSet.new([Enum.random(0..(length(reading_list) - 1))]))
        |> assign(:custom_reading, "")
        |> assign(:mode, "wander")
        |> assign(:stops, [])
        |> assign(:location, start_location(Geocoder.random_start_location()))
        |> assign(:location_query, "")
        |> assign(:location_results, [])
        |> assign(:location_error, nil)
        |> assign(:location_busy, nil)
        |> assign(:route_notice, nil)
        |> assign(:show_location_search, false)
        |> assign(:passions, [])
        |> assign(:passion_words, %{})
        |> assign(:interest_options, Presets.interests(socket.assigns.locale))
        |> assign(:selected_interests, MapSet.new())
        |> assign(:custom_interests, "")
        |> assign(:is_public, true)
        |> assign(:home, nil)
        |> assign(:home_results, [])
        |> assign(:home_error, nil)
        |> assign(:local_voice, false)
        |> assign(:local_voice_credit, "anonymous")

      socket = if connected?(socket), do: track_step(socket, :poet), else: socket

      {:ok, socket}
    end
  end

  # `?place=Lisbon` comes from the home page's destination box. Look it up
  # once on the connected mount (the dead render keeps the pre-picked city
  # for a moment), off the LiveView because a route is one geocoder call per
  # city; if nothing matches, keep the default and open the search box with
  # the visitor's words in it, so nothing they typed is lost.
  @impl true
  def handle_params(%{"place" => place}, _uri, socket) when is_binary(place) do
    place = String.trim(place)

    if place == "" or not connected?(socket) do
      {:noreply, socket}
    else
      {:noreply, look_up(socket, place, :home)}
    end
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # One lookup at a time: `Destinations.resolve/1` reads "Paris, Texas" as a
  # place and "Lisbon, Porto" as a route (card-97: the home page's own
  # placeholder is a list, and a list sent whole to the geocoder found
  # nothing). `from` is :home for the ?place= box, :search for the wizard's.
  defp home_attrs(nil), do: %{}

  defp home_attrs(home),
    do: %{
      home_place_name: home.place_name,
      home_lat: home.lat,
      home_lng: home.lng,
      home_country_code: home.country_code
    }

  # Asked where the home city is given (card-10, dec-020): off unless they tick it
  defp local_voice_attrs(attrs, %{home: nil}), do: attrs

  defp local_voice_attrs(attrs, assigns),
    do:
      Map.merge(attrs, %{
        local_voice: assigns.local_voice,
        local_voice_credit: assigns.local_voice_credit
      })

  defp look_up(socket, query, from) do
    socket
    |> assign(:location_query, query)
    |> assign(:location_busy, query)
    |> assign(:location_error, nil)
    |> assign(:location_results, [])
    |> start_async(:destination, fn -> {from, query, Destinations.resolve(query)} end)
  end

  @impl true
  def handle_async(:destination, {:ok, {from, query, result}}, socket) do
    {:noreply, socket |> assign(:location_busy, nil) |> adopt_destination(from, query, result)}
  end

  def handle_async(:destination, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(:location_busy, nil)
     |> assign(:show_location_search, true)
     |> assign(:location_error, lookup_failed(socket.assigns.location_query))}
  end

  defp adopt_destination(socket, :home, _query, {:place, [top | _]}) do
    socket
    |> assign(:location, top)
    |> assign(:show_location_search, false)
  end

  # Wander mode auto-selects the top hit: beta testing showed people type a
  # place, press Search, and expect Continue to work without also clicking a
  # result (they can still click a different one to switch). Scout mode
  # adds stops explicitly, so it only lists.
  defp adopt_destination(socket, :search, _query, {:place, results}) do
    socket
    |> assign(:location_results, results)
    |> maybe_autoselect(results)
  end

  # Several places are a route, and a route is the scout's mission: the
  # stops land in the itinerary in the order typed, and a wanderer becomes a
  # scout (said on the page, undone with one tap on Wanderer). In the
  # scout's own box the stops are appended, like adding them one by one.
  defp adopt_destination(socket, from, _query, {:route, stops, missing}) do
    was = socket.assigns.mode
    existing = if(was == "scout" and from == :search, do: socket.assigns.stops, else: [])

    socket
    |> assign(:mode, "scout")
    |> assign(:stops, existing ++ stops)
    |> assign(:location_query, "")
    |> assign(:route_notice, if(was != "scout", do: route_notice(stops)))
    |> assign(:location_error, if(missing != [], do: missing_stops(missing)))
  end

  defp adopt_destination(socket, :home, query, {:none, _}) do
    socket
    |> assign(:show_location_search, true)
    |> assign(
      :location_error,
      dgettext(
        "onboarding",
        "Couldn’t find “%{query}” — try another spelling or pick a nearby city.",
        query: query
      )
    )
  end

  defp adopt_destination(socket, :search, _query, {:none, _}),
    do:
      assign(
        socket,
        :location_error,
        dgettext("onboarding", "No places found — try a broader name.")
      )

  defp adopt_destination(socket, :home, query, {:error, _reason}) do
    socket
    |> assign(:show_location_search, true)
    |> assign(:location_error, lookup_failed(query))
  end

  defp adopt_destination(socket, :search, _query, {:error, reason}),
    do:
      assign(
        socket,
        :location_error,
        dgettext("onboarding", "Search failed: %{reason}", reason: reason)
      )

  # A reader who types a country ("Thailand") gets a poet that chooses its
  # own town there on its first page (Poets.start_region/1); until then the
  # app refuses that page.
  defp region_start(location) do
    if Destinations.region?(location),
      do: %{"start_region" => location.place_name},
      else: %{}
  end

  defp lookup_failed(query),
    do:
      dgettext(
        "onboarding",
        "Couldn’t look up “%{query}” right now — search again or pick a city.",
        query: query
      )

  defp route_notice(stops) do
    names = stops |> Enum.map(&short_name/1) |> Enum.join(", ")

    dgettext(
      "onboarding",
      "Several places make a route, so your poet will scout them in this order: %{names}.",
      names: names
    )
  end

  defp missing_stops(missing) do
    dgettext("onboarding", "Couldn’t find %{names} — search below to add it.",
      names: Enum.map_join(missing, ", ", &"“#{&1}”")
    )
  end

  defp short_name(%{city: city}) when is_binary(city) and city != "", do: city
  defp short_name(%{place_name: name}), do: name |> String.split(",") |> hd() |> String.trim()

  ## Step navigation

  # A language switch reloads the page: lang and dir sit on <html>.
  @impl true
  def handle_event("set_locale", %{"locale" => locale}, socket) do
    case Accounts.set_locale(socket.assigns.current_user, locale) do
      {:ok, _} -> {:noreply, redirect(socket, to: ~p"/onboarding")}
      {:error, _} -> {:noreply, socket}
    end
  end

  # Keep the server's copy of the step's inputs current on every keystroke.
  # Without this the answers live only in the browser until "Continue", and
  # any re-render in between — picking a chip, a flash landing — repaints the
  # fields from assigns that are still empty, silently wiping what was typed.
  @impl true
  def handle_event("capture", params, socket) do
    {:noreply, capture_step(socket, params)}
  end

  @impl true
  def handle_event("next", params, socket) do
    socket = capture_step(socket, params)

    case socket.assigns.step do
      :poet ->
        case validate_poet_name(socket.assigns.poet_name) do
          {:ok, _} -> {:noreply, go_to(socket, next_step(:poet))}
          {:error, msg} -> {:noreply, put_flash(socket, :error, msg)}
        end

      step ->
        {:noreply, go_to(socket, next_step(step))}
    end
  end

  @impl true
  def handle_event("back", _params, socket) do
    {:noreply, go_to(socket, prev_step(socket.assigns.step))}
  end

  ## Step 1: the poet

  @impl true
  def handle_event("shuffle_name", _params, socket) do
    %{poet_name: shown, taken_names: taken} = socket.assigns

    {:noreply,
     assign(socket, :poet_name, Presets.random_name(shown, taken, socket.assigns.locale))}
  end

  @impl true
  def handle_event("pick_personality", %{"idx" => idx}, socket) do
    {:noreply,
     socket
     |> assign(:personality_idx, String.to_integer(idx))
     |> assign(:personality_mode, :preset)}
  end

  @impl true
  def handle_event("custom_personality", _params, socket) do
    {:noreply, assign(socket, :personality_mode, :custom)}
  end

  @impl true
  def handle_event("toggle_more", _params, socket) do
    {:noreply, assign(socket, :more_open, !socket.assigns.more_open)}
  end

  @impl true
  def handle_event("toggle_reading", %{"idx" => idx}, socket) do
    idx = String.to_integer(idx)

    selected =
      if MapSet.member?(socket.assigns.selected_reading, idx),
        do: MapSet.delete(socket.assigns.selected_reading, idx),
        else: MapSet.put(socket.assigns.selected_reading, idx)

    {:noreply, assign(socket, :selected_reading, selected)}
  end

  ## Step 2: the journey

  @impl true
  def handle_event("choose_mode", %{"mode" => mode}, socket) when mode in ["wander", "scout"] do
    {:noreply,
     socket
     |> assign(:mode, mode)
     |> assign(:location_results, [])
     |> assign(:location_error, nil)
     |> assign(:route_notice, nil)}
  end

  # "Where do you live?" (card-71), optional on the last step: the home the
  # weekly picks near home are looked for around (NearHome). Searched like
  # the Settings home city; nothing is saved until the poet is created.
  @impl true
  def handle_event("search_home", %{"home_query" => query}, socket) do
    case String.trim(query) do
      "" ->
        {:noreply, socket}

      q ->
        case Destinations.search(q) do
          {:ok, [_ | _] = results} ->
            {:noreply, socket |> assign(:home_results, results) |> assign(:home_error, nil)}

          _ ->
            {:noreply,
             socket
             |> assign(:home_results, [])
             |> assign(:home_error, dgettext("onboarding", "No places found."))}
        end
    end
  end

  @impl true
  def handle_event("pick_home", %{"idx" => idx}, socket) do
    case Enum.at(socket.assigns.home_results, String.to_integer(idx)) do
      nil -> {:noreply, socket}
      home -> {:noreply, socket |> assign(:home, home) |> assign(:home_results, [])}
    end
  end

  @impl true
  def handle_event("toggle_local_voice", _params, socket),
    do: {:noreply, update(socket, :local_voice, &(!&1))}

  def handle_event("set_local_voice_credit", %{"credit" => credit}, socket)
      when credit in ~w(name poet anonymous),
      do: {:noreply, assign(socket, :local_voice_credit, credit)}

  def handle_event("set_local_voice_credit", _params, socket), do: {:noreply, socket}

  def handle_event("clear_home", _params, socket),
    do: {:noreply, assign(socket, :home, nil)}

  @impl true
  def handle_event("toggle_location_search", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_location_search, !socket.assigns.show_location_search)
     |> assign(:location_results, [])
     |> assign(:location_error, nil)}
  end

  @impl true
  def handle_event("search_location", %{"query" => query}, socket) do
    query = String.trim(query)

    if query == "" or socket.assigns.location_busy,
      do: {:noreply, socket},
      else: {:noreply, look_up(socket, query, :search)}
  end

  @impl true
  def handle_event("pick_location", %{"idx" => idx}, socket) do
    case Enum.at(socket.assigns.location_results, String.to_integer(idx)) do
      nil ->
        {:noreply, socket}

      location ->
        {:noreply,
         socket
         |> assign(:location, location)
         |> assign(:location_results, [])
         |> assign(:show_location_search, false)}
    end
  end

  @impl true
  def handle_event("surprise_location", _params, socket) do
    current = socket.assigns.location && socket.assigns.location.place_name

    loc =
      Stream.repeatedly(&Geocoder.random_start_location/0)
      |> Enum.find(&(&1["place_name"] != current))

    {:noreply,
     socket
     |> assign(:location, start_location(loc))
     |> assign(:location_results, [])
     |> assign(:show_location_search, false)}
  end

  @impl true
  def handle_event("add_stop", %{"idx" => idx}, socket) do
    case Enum.at(socket.assigns.location_results, String.to_integer(idx)) do
      nil ->
        {:noreply, socket}

      result ->
        {:noreply,
         socket
         |> assign(:stops, socket.assigns.stops ++ [result])
         |> assign(:location_results, [])
         |> assign(:location_query, "")}
    end
  end

  @impl true
  def handle_event("remove_stop", %{"idx" => idx}, socket) do
    {:noreply,
     assign(socket, :stops, List.delete_at(socket.assigns.stops, String.to_integer(idx)))}
  end

  # Up to three passions, in the order picked (the first is the strongest).
  @max_passions 3

  @impl true
  def handle_event("toggle_passion", %{"domain" => domain}, socket) do
    passions = socket.assigns.passions

    passions =
      cond do
        domain in passions -> List.delete(passions, domain)
        domain not in Topic.domains() -> passions
        length(passions) >= @max_passions -> passions
        true -> passions ++ [domain]
      end

    {:noreply, assign(socket, :passions, passions)}
  end

  @impl true
  def handle_event("toggle_interest", %{"label" => label}, socket) do
    selected =
      if MapSet.member?(socket.assigns.selected_interests, label),
        do: MapSet.delete(socket.assigns.selected_interests, label),
        else: MapSet.put(socket.assigns.selected_interests, label)

    {:noreply, assign(socket, :selected_interests, selected)}
  end

  ## Step 3: send them off

  @impl true
  def handle_event("create_poet", params, socket) do
    socket = capture_step(socket, params)
    user = socket.assigns.current_user
    assigns = socket.assigns

    reading_items =
      assigns.selected_reading
      |> Enum.sort()
      |> Enum.map(&Enum.at(assigns.reading_list, &1))
      |> Enum.reject(&is_nil/1)
      |> maybe_add_custom_reading(assigns.custom_reading)

    location =
      case assigns.mode do
        "scout" -> List.first(assigns.stops)
        _ -> assigns.location
      end

    interests = effective_interests(assigns)

    attrs = %{
      user_id: user.id,
      name: assigns.poet_name,
      personality: effective_personality(assigns),
      interests: interests,
      currently_reading: %{"items" => reading_items},
      is_public: assigns.is_public,
      current_lat: location && location.lat,
      current_lng: location && location.lng,
      current_place_name: location && location.place_name,
      current_country_code: location && location.country_code,
      arrived_at: DateTime.utc_now() |> DateTime.truncate(:second),
      settings:
        %{
          "stay_duration_days" => 3,
          "mode" => assigns.mode,
          "verbosity" => assigns.verbosity,
          "user_interests" => interests
        }
        |> Map.merge(region_start(location))
    }

    with {:ok, name_ok} <- validate_poet_name(assigns.poet_name),
         :ok <- validate_mode_inputs(assigns),
         {:ok, poet} <- Poets.create_poet(%{attrs | name: name_ok}) do
      # Record the starting point as path point zero
      if location, do: Poets.move_to(poet, location)

      # The first stop is where the poet starts: visited on arrival.
      if assigns.mode == "scout", do: Poets.start_itinerary(poet, assigns.stops)

      # Each passion is a taste from day one: it steers every day's places
      # (Topics.focus/1) and gets its own days off the road.
      for {domain, label} <- passion_tastes(assigns) do
        Topics.create(poet.id, %{
          label: label,
          domain: domain,
          kind: "personal",
          source: "onboarding"
        })
      end

      user_name =
        case String.trim(assigns.user_name) do
          "" -> user.name
          trimmed -> trimmed
        end

      {:ok, updated_user} =
        Accounts.update_user(
          user,
          Map.merge(
            %{name: user_name, onboarding_completed: true, onboarding_step: "done"},
            home_attrs(assigns.home)
            |> local_voice_attrs(assigns)
          )
        )

      # A sprite built in the background (JournalLive picks up
      # :sprite_provisioned), or the app loop with the first page started now
      NewPoets.start(updated_user, poet)

      {:noreply,
       socket
       |> put_flash(
         :info,
         dgettext("onboarding", "%{poet} is packing their bags!", poet: poet.name)
       )
       |> push_navigate(to: ~p"/journal")}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("onboarding", "Could not create your poet: %{errors}",
             errors: inspect(changeset.errors)
           )
         )}

      {:error, msg} when is_binary(msg) ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  ## Helpers

  defp capture_step(socket, params) do
    case socket.assigns.step do
      :poet ->
        socket
        |> assign(:poet_name, Map.get(params, "poet_name", socket.assigns.poet_name))
        |> assign(
          :personality_custom,
          Map.get(params, "personality_custom", socket.assigns.personality_custom)
        )
        |> assign(
          :custom_reading,
          Map.get(params, "custom_reading", socket.assigns.custom_reading)
        )
        |> assign(:verbosity, parse_verbosity(params["verbosity"], socket.assigns.verbosity))

      :journey ->
        words =
          case params["passion_words"] do
            %{} = typed -> Map.merge(socket.assigns.passion_words, typed)
            _ -> socket.assigns.passion_words
          end

        socket
        |> assign(:passion_words, words)
        |> assign(
          :custom_interests,
          Map.get(params, "custom_interests", socket.assigns.custom_interests)
        )

      :send_off ->
        # A checkbox is absent from the params when unchecked, so only read it
        # when this form actually sent the change (it always carries "name").
        socket
        |> assign(:user_name, Map.get(params, "name", socket.assigns.user_name))
        |> then(fn s ->
          if Map.has_key?(params, "name"),
            do: assign(s, :is_public, params["is_public"] == "on"),
            else: s
        end)
    end
  end

  defp maybe_autoselect(%{assigns: %{mode: "wander"}} = socket, [top | _]),
    do: assign(socket, :location, top)

  defp maybe_autoselect(socket, _results), do: socket

  defp parse_verbosity(v, _default) when v in ["brief", "balanced", "expansive"], do: v
  defp parse_verbosity(_, default), do: default

  defp go_to(socket, step) do
    socket
    |> assign(:step, step)
    |> track_step(step)
  end

  # Funnel data: where do people stop? Best effort — a failed write must never
  # block the wizard.
  defp track_step(socket, step) do
    case Accounts.update_user(socket.assigns.current_user, %{
           onboarding_step: Atom.to_string(step)
         }) do
      {:ok, user} -> assign(socket, :current_user, user)
      {:error, _} -> socket
    end
  end

  defp next_step(step) do
    idx = Enum.find_index(@steps, &(&1 == step))
    Enum.at(@steps, min(idx + 1, length(@steps) - 1))
  end

  defp prev_step(step) do
    idx = Enum.find_index(@steps, &(&1 == step))
    Enum.at(@steps, max(idx - 1, 0))
  end

  defp step_number(step), do: Enum.find_index(@steps, &(&1 == step)) + 1
  defp step_count, do: length(@steps)

  defp start_location(loc) do
    %{
      place_name: loc["place_name"],
      lat: loc["lat"],
      lng: loc["lng"],
      country_code: loc["country_code"]
    }
  end

  defp effective_personality(%{personality_mode: :custom, personality_custom: custom}),
    do: String.trim(custom)

  defp effective_personality(%{personality_idx: idx} = assigns) do
    case Presets.personality_at(idx, assigns.locale) do
      %{"text" => text} -> text
      _ -> ""
    end
  end

  # The same scene in every voice, so a reader compares voices, not places
  # (card-61: a reader found their poet too lyrical and wanted something drier).
  defp personality_sample(idx, locale) do
    case Presets.personality_at(idx, locale) do
      %{"sample" => sample} -> sample
      _ -> nil
    end
  end

  defp personality_summary(%{personality_mode: :custom} = assigns),
    do: effective_personality(assigns)

  defp personality_summary(%{personality_idx: idx} = assigns) do
    case Presets.personality_at(idx, assigns.locale) do
      %{"label" => label} -> label
      _ -> ""
    end
  end

  defp effective_interests(assigns) do
    passions = Enum.map(passion_tastes(assigns), fn {d, label} -> passion_line(d, label) end)

    (passions ++
       Enum.to_list(assigns.selected_interests) ++
       Presets.split_interests(assigns.custom_interests))
    |> Enum.uniq()
  end

  # What the send-off summary shows: the same list, with each domain named in
  # the reader's language. The list the poet is given stays in English.
  defp shown_interests(assigns) do
    passions =
      Enum.map(assigns.passions, fn domain ->
        name = Topic.domain_label(domain)

        case String.trim(Map.get(assigns.passion_words, domain) || "") do
          "" -> name
          words -> "#{name}: #{String.slice(words, 0, 120)}"
        end
      end)

    (passions ++
       Enum.to_list(assigns.selected_interests) ++
       Presets.split_interests(assigns.custom_interests))
    |> Enum.uniq()
  end

  # Arrows follow the reading direction.
  defp route_arrow(locale), do: if(TravelingPoet.Locale.rtl?(locale), do: " ← ", else: " → ")

  defp disclosure(true, _locale), do: "▾"
  defp disclosure(false, locale), do: if(TravelingPoet.Locale.rtl?(locale), do: "◂", else: "▸")

  # `[{domain, label}]`: the reader's words, or the domain's own name in
  # their language (a taste's label is theirs to read in Settings).
  defp passion_tastes(assigns) do
    Enum.map(assigns.passions, fn domain ->
      case String.trim(Map.get(assigns.passion_words, domain) || "") do
        "" -> {domain, Topic.domain_label(domain)}
        words -> {domain, String.slice(words, 0, 120)}
      end
    end)
  end

  # Three names from the reader's own presets, so the example matches the
  # names the shuffle offers
  defp name_examples(locale),
    do: (locale |> Presets.names() |> Enum.take(3) |> Enum.join(", ")) <> "…"

  defp passion_line(domain, label) do
    name = Topic.domain_name(domain)
    if label in [name, Topic.domain_label(domain)], do: name, else: "#{name}: #{label}"
  end

  defp validate_mode_inputs(%{mode: "scout", stops: []}),
    do:
      {:error,
       dgettext(
         "onboarding",
         "A Trip Scout needs at least one planned stop — go back and add one."
       )}

  defp validate_mode_inputs(_), do: :ok

  defp validate_poet_name(name) do
    trimmed = String.trim(name)

    cond do
      trimmed == "" ->
        {:error, dgettext("onboarding", "Your poet needs a name — type one or press Shuffle.")}

      String.length(trimmed) > TravelingPoet.Poets.Poet.name_max() ->
        {:error,
         dgettext("onboarding", "Keep the name under %{max} characters.",
           max: TravelingPoet.Poets.Poet.name_max()
         )}

      String.contains?(trimmed, ["<", ">"]) ->
        {:error, dgettext("onboarding", "A name can't contain < or >.")}

      true ->
        {:ok, trimmed}
    end
  end

  defp maybe_add_custom_reading(items, custom) do
    case String.trim(custom) do
      "" -> items
      text -> items ++ [%{"title" => text, "author" => ""}]
    end
  end

  defp selected_titles(assigns) do
    assigns.selected_reading
    |> Enum.sort()
    |> Enum.map(&Enum.at(assigns.reading_list, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.map(& &1["title"])
    |> Kernel.++(
      if(String.trim(assigns.custom_reading) == "", do: [], else: [assigns.custom_reading])
    )
  end

  ## Render

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={assigns[:current_user]}
      credits_low={assigns[:credits_low]}
    >
      <div class="mx-auto max-w-xl py-8">
        <div class="mb-6">
          <div class="flex items-center justify-between gap-3 mb-1">
            <div class="text-sm opacity-60">
              {dgettext("onboarding", "Step %{n} of %{total}",
                n: step_number(@step),
                total: step_count()
              )}
            </div>
            <%!-- Sets the interface and the poet's language at once (dec-008);
                  only on the first step, since a switch reloads the page --%>
            <div :if={@step == :poet} id="onboarding-locale" class="flex gap-1 text-sm">
              <button
                :for={locale <- TravelingPoet.Locale.supported()}
                type="button"
                phx-click="set_locale"
                phx-value-locale={locale}
                lang={locale}
                aria-pressed={to_string(@locale == locale)}
                class={["btn btn-ghost btn-xs", @locale == locale && "btn-active"]}
              >
                {TravelingPoet.Locale.native_name(locale)}
              </button>
            </div>
          </div>
          <progress
            class="progress progress-primary w-full"
            value={step_number(@step)}
            max={step_count()}
          />
        </div>

        <div :if={@step == :poet}>
          <h1 class="text-2xl font-semibold mb-2">{dgettext("onboarding", "Meet your poet")}</h1>
          <p class="opacity-70 mb-4">
            {dgettext(
              "onboarding",
              "We picked one for you — shuffle or tweak anything. You can change all of this later in Settings."
            )}
          </p>
          <form id="onboarding-poet" phx-submit="next" phx-change="capture" class="space-y-4">
            <label class="block">
              <span class="text-sm font-medium">{dgettext("onboarding", "Poet's name")}</span>
              <div class="flex gap-2 mt-1">
                <input
                  type="text"
                  name="poet_name"
                  value={@poet_name}
                  class="input input-bordered flex-1"
                  placeholder={name_examples(@locale)}
                />
                <button
                  type="button"
                  id="shuffle-name"
                  phx-click="shuffle_name"
                  class="btn btn-secondary"
                  title={dgettext("onboarding", "Pick another name")}
                >
                  🎲 {dgettext("onboarding", "Shuffle")}
                </button>
              </div>
            </label>

            <div>
              <span class="text-sm font-medium">{dgettext("onboarding", "Personality")}</span>
              <div class="mt-2">
                <.personality_chips
                  personalities={@personalities}
                  selected_idx={@personality_idx}
                  custom={@personality_mode == :custom}
                />
              </div>
              <p
                :if={@personality_mode == :preset}
                id="personality-preview"
                class="text-sm opacity-60 mt-2 italic"
              >
                {effective_personality(assigns)}
              </p>
              <figure
                :if={@personality_mode == :preset and personality_sample(@personality_idx, @locale)}
                id="personality-sample"
                class="mt-3 rounded-box bg-base-200 px-4 py-3"
              >
                <figcaption class="text-xs opacity-60 mb-1">
                  {dgettext("onboarding", "How this poet might write about a fish market at dawn")}
                </figcaption>
                <blockquote class="text-sm leading-relaxed">
                  {personality_sample(@personality_idx, @locale)}
                </blockquote>
              </figure>
              <textarea
                :if={@personality_mode == :custom}
                name="personality_custom"
                class="textarea textarea-bordered w-full mt-2"
                placeholder={
                  dgettext("onboarding", "melancholy but funny; talks to cats; obsessed with bridges")
                }
              >{@personality_custom}</textarea>
            </div>

            <button
              type="button"
              id="toggle-more"
              phx-click="toggle_more"
              class="btn btn-ghost btn-sm px-0"
            >
              {disclosure(@more_open, @locale)} {dgettext("onboarding", "More options")}
              <span class="opacity-50 font-normal">
                {dgettext("onboarding", "— chattiness, books for the road")}
              </span>
            </button>

            <div :if={@more_open} id="more-options" class="space-y-4 ps-1">
              <div>
                <span class="text-sm font-medium">
                  {dgettext("onboarding", "How chatty should the journal be?")}
                </span>
                <div class="mt-2 space-y-1">
                  <label class="flex items-center gap-2 text-sm cursor-pointer">
                    <input
                      type="radio"
                      name="verbosity"
                      value="brief"
                      class="radio radio-sm"
                      checked={@verbosity == "brief"}
                    />
                    <.rich text={
                      dgettext("onboarding", "%{name} — short postcards, a few lines and a poem",
                        name: marker(:name)
                      )
                    }>
                      <:part name="name"><b>{dgettext("onboarding", "Brief")}</b></:part>
                    </.rich>
                  </label>
                  <label class="flex items-center gap-2 text-sm cursor-pointer">
                    <input
                      type="radio"
                      name="verbosity"
                      value="balanced"
                      class="radio radio-sm"
                      checked={@verbosity == "balanced"}
                    />
                    <.rich text={
                      dgettext("onboarding", "%{name} — a solid paragraph or two per section",
                        name: marker(:name)
                      )
                    }>
                      <:part name="name"><b>{dgettext("onboarding", "Balanced")}</b></:part>
                    </.rich>
                  </label>
                  <label class="flex items-center gap-2 text-sm cursor-pointer">
                    <input
                      type="radio"
                      name="verbosity"
                      value="expansive"
                      class="radio radio-sm"
                      checked={@verbosity == "expansive"}
                    />
                    <.rich text={
                      dgettext("onboarding", "%{name} — full travel-journal essays",
                        name: marker(:name)
                      )
                    }>
                      <:part name="name"><b>{dgettext("onboarding", "Expansive")}</b></:part>
                    </.rich>
                  </label>
                </div>
              </div>
              <div>
                <span class="text-sm font-medium">
                  {dgettext("onboarding", "Currently reading (pick any)")}
                </span>
                <div class="mt-2">
                  <.book_chips books={@reading_list} selected={@selected_reading} />
                </div>
                <input
                  type="text"
                  name="custom_reading"
                  value={@custom_reading}
                  class="input input-bordered input-sm w-full mt-2"
                  placeholder={dgettext("onboarding", "…or any other book (free text)")}
                />
              </div>
            </div>

            <button type="submit" class="btn btn-primary w-full">
              {dgettext("onboarding", "Continue")}
            </button>
          </form>
        </div>

        <div :if={@step == :journey}>
          <h1 class="text-2xl font-semibold mb-2">
            {dgettext("onboarding", "Where are they headed?")}
          </h1>
          <p class="opacity-70 mb-4">
            {dgettext(
              "onboarding",
              "A wanderer with a random starting city is ready to go — or plan a real trip."
            )}
          </p>
          <div class="space-y-3 mb-4">
            <button
              type="button"
              id="mode-wander"
              phx-click="choose_mode"
              phx-value-mode="wander"
              class={[
                "w-full text-start p-4 rounded-xl border-2",
                if(@mode == "wander", do: "border-primary bg-base-200", else: "border-base-300")
              ]}
            >
              <div class="text-lg font-semibold">
                {if @mode == "wander", do: "🔘", else: "⚪"} 🧭 {dgettext("onboarding", "Wanderer")}
              </div>
              <div class="text-sm opacity-70">
                {dgettext(
                  "onboarding",
                  "Let your poet wander the world freely — a new nearby place every few days, discoveries you never asked for."
                )}
              </div>
            </button>
            <button
              type="button"
              id="mode-scout"
              phx-click="choose_mode"
              phx-value-mode="scout"
              class={[
                "w-full text-start p-4 rounded-xl border-2",
                if(@mode == "scout", do: "border-primary bg-base-200", else: "border-base-300")
              ]}
            >
              <div class="text-lg font-semibold">
                {if @mode == "scout", do: "🔘", else: "⚪"} 🗺️ {dgettext("onboarding", "Trip Scout")}
              </div>
              <div class="text-sm opacity-70">
                {dgettext(
                  "onboarding",
                  "Planning a real trip? Your poet pre-visits the places on your route, in order, and reports what will interest you when you get there."
                )}
              </div>
            </button>
          </div>

          <div :if={@mode == "wander"} class="mb-5">
            <div class="flex flex-wrap items-center gap-2 p-3 rounded-lg bg-base-200">
              <span id="start-location" class="text-sm">
                <.rich text={
                  dgettext("onboarding", "Setting out from %{place}", place: marker(:place))
                }>
                  <:part name="place"><b>{@location && @location.place_name}</b></:part>
                </.rich>
              </span>
              <span
                :if={Destinations.region?(@location)}
                id="region-start-note"
                class="basis-full text-xs opacity-70"
              >
                {dgettext("onboarding", "Your poet will choose a town there to start from.")}
              </span>
              <button
                type="button"
                id="surprise-location"
                phx-click="surprise_location"
                class="btn btn-secondary btn-xs"
              >
                🎲 {dgettext("onboarding", "Another")}
              </button>
              <button
                type="button"
                id="toggle-location-search"
                phx-click="toggle_location_search"
                class="btn btn-ghost btn-xs"
              >
                {if @show_location_search,
                  do: dgettext("onboarding", "Never mind"),
                  else: dgettext("onboarding", "Choose a city")}
              </button>
            </div>
            <div :if={@show_location_search} class="mt-3">
              <form phx-submit="search_location" class="flex gap-2 mb-2">
                <input
                  type="text"
                  name="query"
                  value={@location_query}
                  class="input input-bordered input-sm flex-1"
                  placeholder={dgettext("onboarding", "A city or town, or a route: Lisbon, Porto…")}
                />
                <button type="submit" class="btn btn-sm" disabled={@location_busy != nil}>
                  {dgettext("onboarding", "Search")}
                </button>
              </form>
              <p :if={@location_busy} class="text-sm opacity-60 mb-2">
                {dgettext("onboarding", "Looking up “%{query}”…", query: @location_busy)}
              </p>
              <p :if={@location_error} class="text-error text-sm mb-2">{@location_error}</p>
              <div :if={@location_results != []} class="space-y-1">
                <button
                  :for={{result, idx} <- Enum.with_index(@location_results)}
                  type="button"
                  phx-click="pick_location"
                  phx-value-idx={idx}
                  class="btn btn-outline btn-sm w-full justify-start text-start normal-case"
                >
                  {result.place_name}
                </button>
              </div>
            </div>
          </div>

          <div :if={@mode == "scout"} class="mb-5">
            <p :if={@route_notice} id="route-notice" class="text-sm mb-2">
              {@route_notice}
            </p>
            <p class="text-sm opacity-70 mb-2">
              {dgettext(
                "onboarding",
                "Add the places in the order you'll visit them, one at a time or as a list. Your poet starts scouting at the first one."
              )}
            </p>
            <form phx-submit="search_location" class="flex gap-2 mb-2">
              <input
                type="text"
                name="query"
                value={@location_query}
                class="input input-bordered input-sm flex-1"
                placeholder={dgettext("onboarding", "A city or town, or a route: Lisbon, Porto…")}
              />
              <button type="submit" class="btn btn-sm" disabled={@location_busy != nil}>
                {dgettext("onboarding", "Search")}
              </button>
            </form>
            <p :if={@location_busy} class="text-sm opacity-60 mb-2">
              {dgettext("onboarding", "Looking up “%{query}”…", query: @location_busy)}
            </p>
            <p :if={@location_error} class="text-error text-sm mb-2">{@location_error}</p>
            <div :if={@location_results != []} class="space-y-1 mb-3">
              <button
                :for={{result, idx} <- Enum.with_index(@location_results)}
                type="button"
                phx-click="add_stop"
                phx-value-idx={idx}
                class="btn btn-outline btn-sm w-full justify-start text-start normal-case"
              >
                + {result.place_name}
              </button>
            </div>
            <ol :if={@stops != []} class="space-y-1">
              <li
                :for={{stop, idx} <- Enum.with_index(@stops)}
                class="flex items-center gap-2 text-sm p-2 rounded-lg bg-base-200"
              >
                <span class="font-semibold">{idx + 1}.</span>
                <span class="flex-1">{stop.place_name}</span>
                <button
                  type="button"
                  phx-click="remove_stop"
                  phx-value-idx={idx}
                  class="btn btn-ghost btn-xs"
                >
                  ✕
                </button>
              </li>
            </ol>
          </div>

          <div class="mb-6" id="passions">
            <span class="text-sm font-medium">
              {dgettext("onboarding", "What do you travel for?")}
            </span>
            <span class="block text-xs opacity-60">
              {dgettext(
                "onboarding",
                "Pick up to three. %{poet} will look for them in every place it visits.",
                poet: @poet_name
              )}
            </span>
            <div class="grid grid-cols-2 sm:grid-cols-3 gap-2 mt-2">
              <button
                :for={domain <- Topic.domains()}
                type="button"
                id={"passion-#{domain}"}
                phx-click="toggle_passion"
                phx-value-domain={domain}
                aria-pressed={to_string(domain in @passions)}
                disabled={domain not in @passions and length(@passions) >= 3}
                class={[
                  "btn btn-sm justify-start",
                  if(domain in @passions, do: "btn-primary", else: "btn-outline")
                ]}
              >
                {Topic.domain_label(domain)}
              </button>
            </div>
            <form
              :if={@passions != []}
              id="onboarding-passions"
              phx-change="capture"
              phx-submit="next"
              class="mt-3 space-y-2"
            >
              <label :for={domain <- @passions} class="block">
                <span class="text-xs opacity-70">
                  {Topic.domain_label(domain)}: {domain
                  |> Topic.hint()
                  |> elem(0)
                  |> String.downcase()}
                  <span class="opacity-60">{dgettext("onboarding", "(optional)")}</span>
                </span>
                <input
                  type="text"
                  name={"passion_words[#{domain}]"}
                  id={"passion-words-#{domain}"}
                  value={Map.get(@passion_words, domain, "")}
                  maxlength="120"
                  phx-debounce="300"
                  class="input input-bordered input-sm w-full"
                  placeholder={
                    dgettext("onboarding", "e.g. %{example}",
                      example: domain |> Topic.hint() |> elem(1)
                    )
                  }
                />
              </label>
            </form>
          </div>

          <div class="mb-6">
            <span class="text-sm font-medium">
              {dgettext("onboarding", "Anything else you'd love postcards about?")}
              <span class="opacity-50">{dgettext("onboarding", "(optional)")}</span>
            </span>
            <div class="mt-2">
              <.interest_chips interests={@interest_options} selected={@selected_interests} />
            </div>
            <form id="onboarding-interests" phx-change="capture" phx-submit="next">
              <input
                type="text"
                name="custom_interests"
                value={@custom_interests}
                class="input input-bordered input-sm w-full mt-2"
                placeholder={dgettext("onboarding", "…or anything else, comma-separated")}
              />
            </form>
          </div>

          <div class="flex gap-2">
            <button type="button" phx-click="back" class="btn btn-ghost">
              {dgettext("onboarding", "Back")}
            </button>
            <button
              type="button"
              id="journey-continue"
              phx-click="next"
              class="btn btn-primary flex-1"
              disabled={@mode == "scout" and @stops == []}
            >
              {dgettext("onboarding", "Continue")}
            </button>
          </div>
        </div>

        <div :if={@step == :send_off}>
          <h1 class="text-2xl font-semibold mb-2">{dgettext("onboarding", "Ready to set out")}</h1>
          <ul class="space-y-2 mb-6 text-sm">
            <li><b>{dgettext("onboarding", "Poet:")}</b> {@poet_name}</li>
            <li :if={personality_summary(assigns) != ""}>
              <b>{dgettext("onboarding", "Personality:")}</b> {personality_summary(assigns)}
            </li>
            <li>
              <b>{dgettext("onboarding", "Mission:")}</b> {if @mode == "scout",
                do: dgettext("onboarding", "Trip Scout"),
                else: dgettext("onboarding", "Wanderer")}
            </li>
            <li :if={@mode == "wander"}>
              <b>{dgettext("onboarding", "Starting from:")}</b> {(@location && @location.place_name) ||
                "—"}
            </li>
            <li :if={@mode == "scout"}>
              <b>{dgettext("onboarding", "Route:")}</b> {Enum.map_join(
                @stops,
                route_arrow(@locale),
                & &1.place_name
              )}
            </li>
            <li :if={selected_titles(assigns) != []}>
              <b>{dgettext("onboarding", "Reading:")}</b> {Enum.join(selected_titles(assigns), ", ")}
            </li>
            <li :if={shown_interests(assigns) != []}>
              <b>{dgettext("onboarding", "Postcards about:")}</b> {Enum.join(
                shown_interests(assigns),
                ", "
              )}
            </li>
          </ul>

          <section id="onboarding-home" class="mb-6 rounded-box border border-base-300 p-4 text-sm">
            <h2 class="font-semibold">
              {dgettext("onboarding", "Where do you live?")}
              <span class="font-normal opacity-60">{dgettext("onboarding", "(optional)")}</span>
            </h2>
            <p class="opacity-70 mt-1">
              {dgettext(
                "onboarding",
                "Once a week %{poet} also looks for events, exhibitions and outings near your home that fit what you like. Only you see it.",
                poet: @poet_name
              )}
            </p>
            <div :if={@home} class="flex items-center gap-2 flex-wrap mt-3">
              <span id="onboarding-home-picked" class="font-medium">{@home.place_name}</span>
              <button type="button" phx-click="clear_home" class="link text-xs opacity-60">
                {dgettext("onboarding", "Change")}
              </button>
            </div>
            <div :if={@home} id="onboarding-local-voice" class="mt-3">
              <label class="flex items-start gap-2">
                <input
                  id="onboarding-local-voice-toggle"
                  type="checkbox"
                  class="checkbox checkbox-sm mt-0.5"
                  checked={@local_voice}
                  phx-click="toggle_local_voice"
                />
                <span>
                  {dgettext(
                    "onboarding",
                    "Other readers' poets visiting %{place} may ask me for tips. What I send goes on their public page.",
                    place: TravelingPoet.LocalVoices.short_place(@home.place_name)
                  )}
                </span>
              </label>
              <form
                :if={@local_voice}
                id="onboarding-local-voice-credit"
                phx-change="set_local_voice_credit"
                class="ms-6 mt-2 space-y-1"
              >
                <p class="opacity-70">{dgettext("onboarding", "Under my tips, name me:")}</p>
                <label
                  :for={{value, label} <- local_voice_credits(@user_name, @poet_name)}
                  class="flex items-center gap-2"
                >
                  <input
                    type="radio"
                    name="credit"
                    value={value}
                    class="radio radio-xs"
                    checked={@local_voice_credit == value}
                  />
                  <span>{label}</span>
                </label>
              </form>
            </div>
            <form
              :if={is_nil(@home)}
              id="onboarding-home-search"
              phx-submit="search_home"
              class="flex gap-2 mt-3"
            >
              <input
                type="text"
                name="home_query"
                class="input input-bordered input-sm flex-1"
                placeholder={dgettext("onboarding", "Your home city")}
              />
              <button type="submit" class="btn btn-sm">{dgettext("onboarding", "Search")}</button>
            </form>
            <p :if={@home_error} class="text-error text-xs mt-1">{@home_error}</p>
            <div :if={is_nil(@home) and @home_results != []} class="space-y-1 mt-2">
              <button
                :for={{result, idx} <- Enum.with_index(@home_results)}
                id={"onboarding-home-#{idx}"}
                type="button"
                phx-click="pick_home"
                phx-value-idx={idx}
                class="btn btn-outline btn-xs w-full justify-start text-start normal-case"
              >
                {result.place_name}
              </button>
            </div>
          </section>

          <form
            id="onboarding-send-off"
            phx-change="capture"
            phx-submit="create_poet"
            class="space-y-4"
          >
            <label class="block">
              <span class="text-sm font-medium">
                {dgettext("onboarding", "Postcards addressed to")}
              </span>
              <input
                type="text"
                name="name"
                value={@user_name}
                class="input input-bordered w-full mt-1"
                placeholder={dgettext("onboarding", "Your name")}
              />
            </label>

            <label class="flex items-start gap-3 cursor-pointer">
              <input
                type="checkbox"
                name="is_public"
                class="toggle toggle-primary mt-1"
                checked={@is_public}
              />
              <span>
                <b>{dgettext("onboarding", "Public journal")}</b>
                <span class="block text-sm opacity-60">
                  {dgettext(
                    "onboarding",
                    "Join the world map on our landing page so anyone can read along. Turn this off to keep the journal to yourself. Your chat with the poet stays private either way."
                  )}
                </span>
              </span>
            </label>

            <p class="text-xs opacity-60">
              {dgettext(
                "onboarding",
                "You can pair Telegram, rename your poet, and change any of this later in Settings."
              )}
            </p>

            <div class="flex gap-2">
              <button type="button" phx-click="back" class="btn btn-ghost">
                {dgettext("onboarding", "Back")}
              </button>
              <button
                type="submit"
                id="send-them-off"
                class="btn btn-primary flex-1"
                phx-disable-with={dgettext("onboarding", "Packing bags…")}
              >
                {dgettext("onboarding", "Send them off")} 🧳
              </button>
            </div>
          </form>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp local_voice_credits(user_name, poet_name) do
    first = user_name |> to_string() |> String.split() |> List.first()

    [
      first && {"name", dgettext("onboarding", "By my first name, %{name}", name: first)},
      poet_name not in [nil, ""] &&
        {"poet", dgettext("onboarding", "As %{poet}'s companion", poet: poet_name)},
      {"anonymous", dgettext("onboarding", "Not at all: a reader who lives here")}
    ]
    |> Enum.filter(& &1)
  end
end
