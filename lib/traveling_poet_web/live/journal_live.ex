defmodule TravelingPoetWeb.JournalLive do
  use TravelingPoetWeb, :live_view

  import TravelingPoetWeb.NotebookComponents
  import TravelingPoetWeb.RouteComponents

  import TravelingPoetWeb.MarkerComponents,
    only: [marker_menu: 1, drawing_feedback: 1, icons_json: 0]

  import TravelingPoetWeb.ShareComponents, only: [share_menu: 1, invite_actions: 1]
  alias TravelingPoetWeb.ShareComponents

  import TravelingPoetWeb.PushNotifications, only: [assign_push: 1, push_nudge: 1, push_tip: 1]
  import TravelingPoetWeb.TelegramPairing, only: [assign_telegram: 1, telegram_tip: 1]
  import TravelingPoetWeb.TripSuggestions, only: [assign_trips: 1, trip_nudge: 1]
  import TravelingPoetWeb.NearHomeComponents, only: [near_home_card: 1, near_home_invite: 1]
  import TravelingPoetWeb.ProductTour, only: [product_tour: 1]

  alias TravelingPoet.{
    Accounts,
    Chat,
    Credits,
    Feedback,
    FirstEntry,
    GatewaySocket,
    GatewaySocketSupervisor,
    Journal,
    Markers,
    Poets
  }

  alias TravelingPoet.Journal.Marker
  alias TravelingPoet.{ChatAttachments, ChatTurn, PoetTurn, Preferences, SpriteHold}
  alias TravelingPoet.{SpritesClient, Usage}
  alias TravelingPoet.AppLoop.{Live, Progress, WebChat}
  alias TravelingPoet.{Guide, Topics}
  alias TravelingPoet.Journal.{EntryBundle, Paragraphs, Spreads}
  alias TravelingPoet.Reading
  alias TravelingPoetWeb.ChatSidebarComponent

  require Logger

  # While the reader is active the sprite is held awake with a Sprites task:
  # a 5 min expiry refreshed every minute (the docs' heartbeat pattern), and
  # deleted once the reader has been quiet for the active window.
  @keepalive_interval_ms 60_000
  @keepalive_task_expire "5m"
  @keepalive_active_window_ms 5 * 60 * 1000
  @wake_timeout_ms 30_000
  @wake_poll_ms 2_000
  @chat_attachment_max_bytes 25_000_000
  @setup_refresh_ms 10_000

  # How long a page waits for an on-demand reading before giving up.

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    socket = TravelingPoetWeb.Bookmarking.assign_bookmarks(socket)

    cond do
      not user.onboarding_completed ->
        {:ok, push_navigate(socket, to: ~p"/onboarding")}

      is_nil(Poets.get_poet_by_user(user.id)) ->
        {:ok, push_navigate(socket, to: ~p"/onboarding")}

      true ->
        poet = Poets.get_poet_by_user(user.id)

        gateway_socket_pid =
          if connected?(socket) do
            Phoenix.PubSub.subscribe(TravelingPoet.PubSub, "user:#{user.id}")
            Phoenix.PubSub.subscribe(TravelingPoet.PubSub, "poet:#{poet.id}")
            # A reply that lands while this page is open needs no notification
            ChatTurn.reader_present(user.id)

            # A poet in the app loop has no sprite to hold awake (card-148).
            if user.sprite_provisioned and not Live.enabled?(poet) do
              Process.send_after(self(), :keepalive, @keepalive_interval_ms)
            end

            # Belt-and-braces for the setting-up screen: PubSub updates the
            # checklist live, but a dropped websocket (backgrounded tab,
            # proxy blip) silently loses broadcasts — beta users refreshed
            # manually to see progress. Poll the DB while setting up.
            Process.send_after(self(), :setup_refresh, @setup_refresh_ms)

            if user.sprite_provisioned && user.sprite_url && user.gateway_token &&
                 user.device_public_key && not Live.enabled?(poet) do
              connect_gateway_socket(user)
            end
          end

        initial_sprite_status = sprite_status(user, poet)

        socket =
          socket
          |> assign(:page_title, dgettext("journal", "%{poet}'s Journal", poet: poet.name))
          |> assign(:user, user)
          |> assign(:poet, poet)
          # The owner's invite code rides on every link they share (card-126)
          |> assign(:invite_code, TravelingPoet.Referrals.code_for(user))
          # The recommend question's answer in progress, and the page it was done on
          |> assign(:nps_response, nil)
          |> assign(:nps_done_on, nil)
          # Drawing ratings whose "what is wrong" box the reader skipped
          |> assign(:drawing_note_skipped, MapSet.new())
          |> assign_push()
          |> assign(:sidebar_open, true)
          |> assign(:keepalive_task, SpriteHold.task_name("chat"))
          |> assign(:hold_live, false)
          |> assign(:last_activity_at, nil)
          |> assign(:sprite_status, initial_sprite_status)
          |> assign(:provision_step, nil)
          |> assign(:first_entry, FirstEntry.status(user, poet))
          |> assign(:first_progress, first_progress(Progress.get(user.id)))
          |> assign(:held_message, nil)
          |> assign(:last_sent, nil)
          |> assign_telegram()
          |> assign_trips()
          |> assign(:near_home_picks, TravelingPoet.NearHome.this_week(user.id))
          |> assign(:mobile_chat_open, false)
          |> assign(:gateway_socket_pid, gateway_socket_pid)
          |> assign(:active_marker, nil)
          |> assign(:hotels, nil)
          |> assign(:hotel_query, %{"adults" => "2"})
          |> assign_journal(poet, nil)
          |> then(&assign(&1, :tour_open, &1.assigns.entries == []))
          |> assign(:tour_ready, false)
          |> allow_upload(:chat_attachment,
            accept: :any,
            max_entries: 1,
            max_file_size: @chat_attachment_max_bytes,
            auto_upload: true
          )
          |> start_loop_first_entry()

        {:ok, socket}
    end
  end

  # A sprite poet's first page starts when its gateway connects. A poet in
  # the app loop has no gateway to wait for: start it as the page opens
  # (FirstEntry decides whether one is due, and the watchdog covers a tab
  # that never opened).
  defp start_loop_first_entry(socket) do
    %{user: user, poet: poet} = socket.assigns

    if connected?(socket) and socket.assigns.entries == [] and
         PoetTurn.loop_ready?(user, poet) do
      socket |> maybe_fire_agent_onboard() |> refresh_first_entry()
    else
      socket
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    case socket.assigns[:poet] do
      nil ->
        {:noreply, socket}

      poet ->
        date =
          with %{"date" => date_str} <- params,
               {:ok, date} <- Date.from_iso8601(date_str) do
            date
          else
            _ -> nil
          end

        # Turning to another spread of the same entry is a patch on the same
        # date: reloading would re-query everything and re-record the view.
        socket =
          if same_entry?(socket, date),
            do: socket,
            else: assign_journal(socket, poet, date)

        {:noreply,
         socket
         |> assign_spread(params["spread"])
         |> via_read(params)
         |> open_chat(params)
         |> open_tour(params)
         |> push_map()}
    end
  end

  # The page was opened from the link in a notification (`?via=email`). The
  # owner's read says so: that is how Alice-in-Context knows the notification
  # was opened, since nothing in a mail or a push is tracked.
  defp via_read(socket, %{"via" => via}) do
    if owner_here?(socket) and via in TravelingPoet.AiC.via_channels(),
      do:
        TravelingPoet.AiC.entry_read(
          socket.assigns.current_user,
          socket.assigns.entry,
          "owner",
          via
        )

    socket
  end

  defp via_read(socket, _params), do: socket

  # The owner, on a live page that shows an entry: the only reader whose
  # doings on the page are reported.
  defp owner_here?(%{assigns: %{entry: %{}, poet: poet, current_user: %{id: id}}} = socket),
    do: id == poet.user_id and connected?(socket)

  defp owner_here?(_socket), do: false

  # The spreads that are a part of the page in their own right.
  @spread_parts ~w(places finds stay)

  # What the owner did on the page, for Alice-in-Context: a deliberate press,
  # so it is told whatever the reading-signals switch says.
  defp interacted(socket, action, part \\ nil, extra \\ %{}) do
    if owner_here?(socket),
      do:
        TravelingPoet.AiC.interacted(
          socket.assigns.current_user,
          socket.assigns.entry,
          action,
          part,
          extra
        )

    socket
  end

  # A Save or a Not for me that was added (not one taken back) is told, on the
  # part of the page the item belongs to.
  defp bookmarking(event, set, action, %{"kind" => kind} = params, socket) do
    before = socket.assigns.bookmarks
    {:noreply, socket} = TravelingPoetWeb.Bookmarking.handle_event(event, params, socket)

    added? =
      is_map(before) and is_map(socket.assigns.bookmarks) and
        MapSet.size(Map.fetch!(socket.assigns.bookmarks, set)) >
          MapSet.size(Map.fetch!(before, set))

    part = %{"place" => "places", "find" => "finds"}[kind]
    {:noreply, if(added?, do: interacted(socket, action, part), else: socket)}
  end

  defp bookmarking(event, _set, _action, params, socket),
    do: TravelingPoetWeb.Bookmarking.handle_event(event, params, socket)

  # `?chat=1` arrives with the chat already open: the app's Chat tab on the
  # guide or settings has no chat of its own to open, so it comes here.
  defp open_chat(socket, %{"chat" => "1"}),
    do: socket |> assign(:mobile_chat_open, true) |> assign(:sidebar_open, true)

  defp open_chat(socket, _params), do: socket

  # `?tour=1` (Settings links it) opens the product tour above the journal.
  defp open_tour(socket, %{"tour" => "1"}), do: assign(socket, :tour_open, true)
  defp open_tour(socket, _params), do: socket

  defp same_entry?(%{assigns: %{entry: %{entry_date: shown}}}, %Date{} = date), do: shown == date
  defp same_entry?(_socket, _date), do: false

  # Keeps the reader's current spread across reloads (a revision, a publish)
  # when it still exists; otherwise the first.
  defp assign_spread(socket, requested) do
    requested = requested || (socket.assigns[:spread] && socket.assigns.spread.key)
    assign(socket, :spread, Spreads.pick(socket.assigns.spreads, requested))
  end

  defp spread_path(entry, key),
    do: ~p"/journal/#{Date.to_iso8601(entry.entry_date)}?spread=#{key}"

  # The map div is phx-update="ignore" (Leaflet owns its DOM), so a changed
  # data-points attribute does NOT re-render it. Paging between entries has to
  # tell the hook directly or the map silently keeps the previous day's view.
  # The where-to-stay spread rings its areas; every other view shows the
  # journey (and, on the Places spread, the day's stops).
  defp map_payload(%{assigns: %{spread: %{key: "stay"} = spread, poet: poet}}),
    do: stay_map_data(spread, poet.name)

  defp map_payload(socket) do
    map_points(
      socket.assigns.path_points,
      socket.assigns.poet,
      socket.assigns.entry,
      map_places(socket)
    )
  end

  defp push_map(socket) do
    if connected?(socket) and socket.assigns.entries != [] do
      push_event(
        socket,
        "map:update",
        map_payload(socket)
      )
    else
      socket
    end
  end

  defp assign_journal(socket, poet, date) do
    entries = Journal.list_entries(poet.id, status: "published")

    entry =
      cond do
        date -> Journal.get_entry_preloaded(poet.id, date)
        entries != [] -> Journal.preload_entry(hd(entries))
        true -> nil
      end

    entry = record_view(socket, poet, entry)
    bundle = EntryBundle.load(entry)
    entry = bundle.entry

    socket
    |> assign(:entries, entries)
    |> assign(:entry, entry)
    # Under the latest page only: when the next one comes, and from where.
    |> assign(
      :next_page,
      if(entry && entries != [] && hd(entries).id == entry.id,
        do: TravelingPoet.NextPage.for(poet)
      )
    )
    |> assign(:journey_start, Journal.first_published_date(poet.id))
    |> assign(:entry_media, bundle.media)
    |> assign(:extra_media, bundle.extra_media)
    |> assign(:places, bundle.places)
    |> assign(:place_media, bundle.place_media)
    |> assign(:find_media, bundle.find_media)
    |> assign(:spot_media, bundle.spot_media)
    |> TravelingPoetWeb.Listening.assign_narration(entry, bundle.narration)
    |> TravelingPoetWeb.QuizPlay.assign_quiz(bundle.quiz, quiz_owner(socket, poet))
    |> assign_stay(poet, bundle.stay_id)
    |> assign_route(poet, entry)
    |> assign(:spreads, bundle.spreads)
    |> assign(:my_reactions, my_reactions(entry, socket.assigns.current_user))
    |> assign(:path_points, Poets.list_path_points(poet.id))
    |> assign_markers(entry)
    |> assign_prompt(poet, entry)
    |> assign_nps(poet, entry)
    |> assign_spread(nil)
  end

  # The poet's own reader, whose quiz answers are kept; an admin looking on
  # plays without keeping anything.
  defp quiz_owner(socket, poet) do
    case socket.assigns.current_user do
      %{id: id} = user when id == poet.user_id -> user
      _ -> nil
    end
  end

  # Whether the recommend question is due under this page (card-137): the
  # owner's, on the page's journey day. The page rules are nps_prompt?/1.
  defp assign_nps(socket, poet, entry) do
    user = socket.assigns.current_user

    due =
      entry && entry.published_at && user.id == poet.user_id &&
        Feedback.nps_due?(user, Journal.journey_day(entry, socket.assigns.journey_start))

    assign(socket, :nps_due, due == true)
  end

  # Feedback markers on the entry, and their JSON for the Markers hook. Runs on
  # every reload path so a revision or a date change never shows stale marks.
  defp assign_markers(socket, nil) do
    socket |> assign(:markers, []) |> assign(:markers_json, "[]")
  end

  defp assign_markers(socket, entry) do
    markers = Markers.list_markers(entry.id)

    socket
    |> assign(:markers, markers)
    |> assign(:markers_json, Jason.encode!(markers_for_reader(markers)))
  end

  # Only the owner, and only on the live mount — the dead render would double
  # count every page load. The same view is the owner's read of the page for
  # Alice-in-Context.
  defp record_view(socket, poet, entry) do
    if connected?(socket) and entry && socket.assigns.current_user.id == poet.user_id do
      TravelingPoet.AiC.entry_read(socket.assigns.current_user, entry, "owner")

      case Journal.mark_owner_viewed(entry) do
        {:ok, updated} -> %{entry | owner_viewed_at: updated.owner_viewed_at}
        _ -> entry
      end
    else
      entry
    end
  end

  # The question under the entry, if the cadence says there should be one.
  # One waved off with "not now" stays off: it came back on every reload,
  # and an open question holds back the invite and the recommend question.
  defp assign_prompt(socket, poet, entry) do
    prompt =
      if entry && socket.assigns.current_user.id == poet.user_id do
        case Preferences.prompt_for_entry(poet, entry) do
          %{dismissed_at: %DateTime{}} -> nil
          prompt -> prompt
        end
      end

    socket
    |> assign(:prompt, prompt)
    |> assign(:prompt_answer, Preferences.EntryPrompt.answered_option(prompt))
  end

  defp assign_stay(socket, _poet, nil), do: assign(socket, stay_id: nil, stay_count: 0)

  defp assign_stay(socket, poet, stay_id) do
    count = poet.id |> Guide.list_places(path_point_id: stay_id) |> length()
    assign(socket, stay_id: stay_id, stay_count: count)
  end

  defp guide_url(nil), do: ~p"/guide"
  defp guide_url(stay_id), do: ~p"/guide?#{[stay: stay_id, view: "itinerary"]}"

  # Places pins only when the reader is on the Places spread; on Today the
  # map shows the journey, and the two would fight for the viewport.
  defp map_places(%{assigns: %{spread: %{key: "places"}, places: places}}), do: places
  defp map_places(_socket), do: []

  defp places_spread?(%{spread: %{key: "places"}}), do: true
  defp places_spread?(_assigns), do: false

  defp finds_spread?(%{spread: %{key: "finds"}}), do: true
  defp finds_spread?(_assigns), do: false

  defp stay_spread?(%{spread: %{key: "stay"}}), do: true
  defp stay_spread?(_assigns), do: false

  # An excursion has no coordinates to pin; its journey is a drawing, and it
  # takes the map's place at the top of the page.
  defp assign_route(socket, poet, entry) do
    case entry && Topics.excursion_of(entry) do
      %{topic_id: id} = excursion when is_integer(id) ->
        assign(socket, :route, Topics.journey_diagram(poet.id, excursion))

      _ ->
        assign(socket, :route, nil)
    end
  end

  defp finds_guide_url(entry) do
    case Topics.excursion_of(entry) do
      %{topic_id: topic_id} when is_integer(topic_id) -> ~p"/guide?#{[topic: topic_id]}"
      _ -> nil
    end
  end

  defp my_reactions(nil, _user), do: MapSet.new()

  defp my_reactions(entry, user) do
    entry.reactions
    |> Enum.filter(&(&1.user_id == user.id and &1.visibility == "private"))
    |> Enum.map(& &1.kind)
    |> MapSet.new()
  rescue
    # reactions not preloaded
    _ ->
      Journal.list_reactions(entry.id, "private")
      |> Enum.filter(&(&1.user_id == user.id))
      |> Enum.map(& &1.kind)
      |> MapSet.new()
  end

  ## Events

  @impl true
  def handle_event("push_" <> _ = event, params, socket),
    do: TravelingPoetWeb.PushNotifications.handle_event(event, params, socket)

  @impl true
  def handle_event("toggle_bookmark", params, socket),
    do: bookmarking("toggle_bookmark", :saved, "saved", params, socket)

  def handle_event("toggle_pass", params, socket),
    do: bookmarking("toggle_pass", :passed, "not for me", params, socket)

  # An outside link on the page was followed (the LinkClicks hook, mounted for
  # an owner with reading signals on). Only the host is kept, never the link.
  def handle_event("link_click", %{"entry_id" => id} = params, socket) do
    entry = socket.assigns[:entry]

    if entry && to_string(entry.id) == to_string(id) && socket.assigns.user.reading_signals do
      part =
        if params["spread"] in @spread_parts,
          do: params["spread"],
          else: TravelingPoet.Journal.PageFacts.part_of(params["kind"])

      host = if is_binary(params["host"]), do: String.slice(params["host"], 0, 80)
      {:noreply, interacted(socket, "link", part, %{host: host})}
    else
      {:noreply, socket}
    end
  end

  # Hotels for the reader's dates on a where-to-stay page (card-92): one
  # search around the area the poet picked, ranked against its places. The
  # partner call can take seconds, so it runs off the LiveView process.
  def handle_event("find_hotels", params, socket) do
    query = Map.take(params, ["checkin", "checkout", "adults"])

    with %{key: "stay", left: [{:map, %{areas: areas, places: places}}]} <- socket.assigns.spread,
         {:ok, checkin} <- Date.from_iso8601(query["checkin"] || ""),
         {:ok, checkout} <- Date.from_iso8601(query["checkout"] || ""),
         true <- Date.compare(checkout, checkin) == :gt,
         %{} = centre <- hotel_centre(areas, socket.assigns.poet) do
      adults = parse_adults(query["adults"])

      {:noreply,
       socket
       |> interacted("hotels", "stay")
       |> assign(hotels: :loading, hotel_query: query)
       |> start_async(:hotels, fn ->
         with {:ok, found} <- TravelingPoet.Hotels.search(centre, checkin, checkout, adults) do
           ranked =
             found
             |> TravelingPoet.Hotels.Rank.rank(places, areas)
             |> Enum.take(6)
             |> Enum.map(fn h ->
               Map.put(
                 h,
                 :book_url,
                 TravelingPoet.Hotels.booking_url(h, checkin, checkout, adults)
               )
             end)

           {:ok, ranked}
         end
       end)}
    else
      _ -> {:noreply, assign(socket, hotels: {:error, :bad_dates}, hotel_query: query)}
    end
  end

  def handle_event("close_tour", _params, socket) do
    {:noreply, socket |> assign(:tour_open, false) |> assign(:tour_ready, false)}
  end

  # A quiz day's quiz (card-140): the owner's answers are kept.
  def handle_event(event, params, socket) when event in ["quiz_answer", "quiz_next"],
    do: TravelingPoetWeb.QuizPlay.handle_event(event, params, socket)

  # A page without a recording, read because the reader pressed play
  # (TravelingPoetWeb.Listening).
  def handle_event("narration_request", _params, socket) do
    {:noreply, asked} = TravelingPoetWeb.Listening.request(socket)
    new? = asked.assigns.narration_pending == true and socket.assigns.narration_pending != true
    {:noreply, if(new?, do: interacted(asked, "listen"), else: asked)}
  end

  def handle_event("toggle_chat", _params, socket) do
    {:noreply, assign(socket, :sidebar_open, !socket.assigns.sidebar_open)}
  end

  @impl true
  def handle_event("trip_" <> _ = event, params, socket),
    do: TravelingPoetWeb.TripSuggestions.handle_event(event, params, socket)

  @impl true
  def handle_event("telegram_" <> _ = event, params, socket),
    do: TravelingPoetWeb.TelegramPairing.handle_event(event, params, socket)

  @impl true
  def handle_event("toggle_mobile_chat", _params, socket) do
    {:noreply, assign(socket, :mobile_chat_open, !socket.assigns.mobile_chat_open)}
  end

  @impl true
  def handle_event("validate_attachment", _params, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("cancel_attachment", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :chat_attachment, ref)}
  end

  @impl true
  def handle_event("prompt_answer", %{"option" => option_id}, socket) do
    %{prompt: prompt, poet: poet, entry: entry} = socket.assigns

    case Preferences.answer_prompt(prompt, option_id, poet.id, entry) do
      {:ok, {prompt, _preference}} ->
        {:noreply,
         socket
         |> assign(:prompt, prompt)
         |> assign(:prompt_answer, Preferences.EntryPrompt.answered_option(prompt))}

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("prompt_undo", _params, socket) do
    %{prompt: prompt, poet: poet} = socket.assigns

    case Preferences.undo_answer(prompt, poet.id) do
      {:ok, prompt} ->
        {:noreply, socket |> assign(:prompt, prompt) |> assign(:prompt_answer, nil)}

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("invite_dismiss", _params, socket) do
    {:ok, user} =
      Accounts.update_user(socket.assigns.user, %{
        invite_prompt_dismissed_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    {:noreply, assign(socket, :user, user)}
  end

  # The recommend question (card-137): the score is kept the moment it is
  # tapped; the words after it, or a skip, finish the answer.
  @impl true
  def handle_event("nps_score", %{"score" => score}, socket) do
    with {score, ""} when score in 0..10 <- Integer.parse(to_string(score)),
         {:ok, response} <-
           Feedback.record_score(socket.assigns.user, score, socket.assigns.entry.id) do
      {:noreply, assign(socket, nps_response: response, nps_due: false)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("nps_comment", %{"comment" => comment}, socket),
    do: finish_nps(socket, comment)

  def handle_event("nps_skip", _params, socket), do: finish_nps(socket, nil)

  def handle_event("nps_dismiss", _params, socket) do
    {:ok, user} = Feedback.dismiss_nps(socket.assigns.user)
    {:noreply, assign(socket, user: user, nps_due: false)}
  end

  # The week's Near you card, closed until the next week's picks (card-71)
  @impl true
  def handle_event("hide_near_home_card", _params, socket) do
    case socket.assigns.near_home_picks do
      [%{week_of: week} | _] ->
        {:ok, user} =
          Accounts.update_user(socket.assigns.user, %{near_home_card_hidden_week: week})

        {:noreply, assign(socket, :user, user)}

      [] ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("prompt_dismiss", _params, socket) do
    {:ok, _} = Preferences.dismiss_prompt(socket.assigns.prompt)
    {:noreply, assign(socket, :prompt, nil)}
  end

  @impl true
  def handle_event("react", %{"kind" => kind}, socket) do
    if entry = socket.assigns.entry do
      # A reaction given (not one taken back) is feedback on the page.
      with {:ok, %{__meta__: %{state: :loaded}}} <-
             Journal.toggle_reaction(entry.id, socket.assigns.user.id, kind, "private"),
           true <- owner_here?(socket) do
        TravelingPoet.AiC.reaction(socket.assigns.current_user, entry, kind)
      end

      entry = Journal.preload_entry(Journal.get_entry!(entry.id))

      {:noreply,
       socket
       |> assign(:entry, entry)
       |> assign(:my_reactions, my_reactions(entry, socket.assigns.user))}
    else
      {:noreply, socket}
    end
  end

  ## Feedback markers

  @impl true
  def handle_event("pick_marker", %{"kind" => kind}, socket) do
    active =
      if kind != socket.assigns.active_marker and kind in Marker.tray_kinds(),
        do: kind,
        else: nil

    {:noreply, assign(socket, :active_marker, active)}
  end

  # The hook's payload is whatever the browser sent; a malformed one is
  # dropped, never a crash. The marker stays in hand so several can be
  # dropped in a row.
  @impl true
  def handle_event("marker_add", params, socket) do
    with %{} = entry <- socket.assigns.entry,
         {:ok, marker} <- Markers.add_marker(socket.assigns.user, entry, params) do
      # The id goes back so the hook can open the note box on an "Other
      # feedback" marker it just placed.
      {:reply, %{id: marker.id}, assign_markers(socket, entry)}
    else
      _ -> {:noreply, socket}
    end
  end

  # The buttons under the main drawing. Only a drawing on this page can be
  # rated; anything else the browser sends is dropped.
  @impl true
  def handle_event("rate_drawing", %{"kind" => kind, "media" => media_id}, socket) do
    with %{} = entry <- socket.assigns.entry,
         %{} = drawing <- page_drawing(socket.assigns, media_id),
         {:ok, _marker} <- Markers.rate_drawing(socket.assigns.user, entry, drawing.id, kind) do
      {:noreply, assign_markers(socket, entry)}
    else
      _ -> {:noreply, socket}
    end
  end

  @impl true
  def handle_event("drawing_note", %{"drawing_note" => %{"id" => id, "note" => note}}, socket) do
    if String.trim(note) == "" do
      {:noreply, update(socket, :drawing_note_skipped, &MapSet.put(&1, to_int(id)))}
    else
      Markers.update_note(socket.assigns.user.id, id, note)
      {:noreply, assign_markers(socket, socket.assigns.entry)}
    end
  end

  @impl true
  def handle_event("drawing_note_skip", %{"id" => id}, socket) do
    {:noreply, update(socket, :drawing_note_skipped, &MapSet.put(&1, to_int(id)))}
  end

  @impl true
  def handle_event("marker_note", %{"id" => id, "note" => note}, socket) do
    Markers.update_note(socket.assigns.user.id, id, note)
    {:noreply, assign_markers(socket, socket.assigns.entry)}
  end

  @impl true
  # The ReadingTime hook's report: time per paragraph key on the entry being
  # read. Reading.record/3 checks the owner, the switch and the keys.
  def handle_event("paragraph_reads", %{"entry_id" => id, "reads" => reads}, socket) do
    entry = socket.assigns[:entry]

    if entry && to_string(entry.id) == to_string(id) && is_map(reads) do
      Reading.record(socket.assigns.user, entry, reads)
    end

    {:noreply, socket}
  end

  def handle_event("marker_remove", %{"id" => id}, socket) do
    Markers.remove_marker(socket.assigns.user.id, id)
    {:noreply, assign_markers(socket, socket.assigns.entry)}
  end

  ## Chat wiring (ported from alice-in-goals DashboardLive)

  @impl true
  def handle_async(:hotels, {:ok, result}, socket),
    do: {:noreply, assign(socket, :hotels, result)}

  def handle_async(:hotels, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, :hotels, {:error, :failed})}

  defp parse_adults(value) do
    case Integer.parse(to_string(value || "2")) do
      {n, _} -> n |> max(1) |> min(6)
      :error -> 2
    end
  end

  # The area the poet picked, else the first one found on the map, else
  # wherever the poet is.
  defp hotel_centre(areas, poet) do
    mapped = Enum.filter(areas, &TravelingPoet.Guide.StayArea.mapped?/1)

    case Enum.find(mapped, & &1.recommended) || List.first(mapped) do
      %{lat: lat, lng: lng} -> %{lat: lat, lng: lng}
      nil when is_number(poet.current_lat) -> %{lat: poet.current_lat, lng: poet.current_lng}
      nil -> nil
    end
  end

  @impl true
  def handle_info({:chat_send, message}, socket) do
    handle_info({:chat_send, message, false}, socket)
  end

  @impl true
  def handle_info({:chat_send, message, has_attachment?}, socket) do
    user = socket.assigns.user
    socket = socket |> mark_activity() |> assign(:last_sent, message)

    cond do
      # a poet in the app loop needs no sprite to answer
      not loop_poet?(socket) and !(user.sprite_url && user.gateway_token) ->
        send_update(ChatSidebarComponent,
          id: "chat-sidebar",
          stream_error: dgettext("journal", "Your poet isn't ready yet.")
        )

        {:noreply, socket}

      Credits.exhausted?(user, socket.assigns.poet) ->
        send_update(ChatSidebarComponent,
          id: "chat-sidebar",
          stream_error: dgettext("journal", "Your poet is out of credits — top up in Settings.")
        )

        {:noreply, socket}

      not Usage.within_budget?(user, "chat_turn") ->
        send_update(ChatSidebarComponent,
          id: "chat-sidebar",
          stream_error:
            dgettext(
              "journal",
              "Your poet is resting until tomorrow (daily limit reached)."
            )
        )

        {:noreply, socket}

      has_attachment? ->
        Usage.record(user.id, "chat_turn")
        consume_and_dispatch_attachment(socket, message)

      # The first entry is being written: a message sent into that turn does
      # not wait, it derails it. Kenji Driftwood's reader asked a question 18
      # seconds into /onboard (2026-09-30); the poet answered it and never
      # drew or wrote entry #0. Hold it; it goes out once the page is up.
      socket.assigns.first_entry == :in_flight ->
        send_update(ChatSidebarComponent, id: "chat-sidebar", stream_held: true)
        {:noreply, hold(socket, message)}

      true ->
        Usage.record(user.id, "chat_turn")
        dispatch_to_gateway(socket, message)
    end
  end

  @impl true
  def handle_info({:retry_chat_send, message}, socket) do
    socket = ensure_gateway_connected(socket)
    pid = socket.assigns.gateway_socket_pid

    if pid do
      ChatTurn.watch(socket.assigns.user, socket: pid)

      GatewaySocket.send_message(
        pid,
        TravelingPoet.Asks.frame_reply(socket.assigns.user.id, message)
      )
    else
      send_update(ChatSidebarComponent,
        id: "chat-sidebar",
        stream_error: dgettext("journal", "Could not reach your poet. Please try again.")
      )
    end

    {:noreply, socket}
  end

  @impl true
  def handle_info({:gateway_event, {:text_delta, delta}}, socket) do
    send_update(ChatSidebarComponent, id: "chat-sidebar", stream_delta: delta)
    {:noreply, socket}
  end

  @impl true
  def handle_info({:gateway_event, {:text_replace, text}}, socket) do
    send_update(ChatSidebarComponent, id: "chat-sidebar", stream_replace: text)
    {:noreply, socket}
  end

  @impl true
  def handle_info({:gateway_event, {:done, response_id}}, socket) do
    send_update(ChatSidebarComponent, id: "chat-sidebar", stream_done: response_id)
    {:noreply, socket |> mark_activity() |> resend_held()}
  end

  @impl true
  def handle_info({:gateway_event, {:error, reason}}, socket) do
    if holdable?(reason, socket) do
      send_update(ChatSidebarComponent, id: "chat-sidebar", stream_held: true)
      {:noreply, assign(socket, :held_message, socket.assigns.last_sent)}
    else
      send_update(ChatSidebarComponent,
        id: "chat-sidebar",
        stream_error: friendly_error(reason, socket)
      )

      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:gateway_event, :connected}, socket) do
    send_update(ChatSidebarComponent, id: "chat-sidebar", connection_status: :connected)

    socket =
      socket
      |> assign(:sprite_status, :running)
      |> maybe_fire_agent_onboard()
      |> refresh_first_entry()

    {:noreply, socket}
  end

  # What a loop poet's turn is doing (AppLoop.Progress). Only the first
  # page's turn is shown; nil means the turn is over, and the next refresh
  # or the publish says how it went.
  @impl true
  def handle_info({:poet_progress, progress}, socket) do
    socket = assign(socket, :first_progress, first_progress(progress))
    {:noreply, if(progress, do: socket, else: refresh_first_entry(socket))}
  end

  @impl true
  def handle_info({:provision_step, step}, socket) do
    {:noreply, assign(socket, :provision_step, step)}
  end

  @impl true
  def handle_info({:telegram_paired, _} = msg, socket),
    do: TravelingPoetWeb.TelegramPairing.handle_info(msg, socket)

  # The poet asked something (Asks) while the reader has the journal open.
  @impl true
  def handle_info({:poet_asked, message}, socket) do
    send_update(ChatSidebarComponent, id: "chat-sidebar", append_agent_message: message)
    {:noreply, socket}
  end

  @impl true
  def handle_info({:trips_updated} = msg, socket),
    do: TravelingPoetWeb.TripSuggestions.handle_info(msg, socket)

  @impl true
  def handle_info({:gateway_event, :disconnected}, socket) do
    send_update(ChatSidebarComponent, id: "chat-sidebar", connection_status: :reconnecting)
    {:noreply, assign(socket, sprite_status: :reconnecting)}
  end

  @impl true
  def handle_info({:gateway_event, _}, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:sprite_waking, waking}, socket) do
    send_update(ChatSidebarComponent, id: "chat-sidebar", sprite_waking: waking)
    status = if waking, do: :waking, else: :running
    {:noreply, assign(socket, :sprite_status, status)}
  end

  @impl true
  def handle_info({:sprite_provisioned, result}, socket) do
    user = Accounts.get_user!(socket.assigns.user.id)
    poet = Poets.get_poet_by_user(user.id)

    send_update(ChatSidebarComponent, id: "chat-sidebar", sprite_provisioned: result)
    Process.send_after(self(), :keepalive, @keepalive_interval_ms)

    if user.sprite_url && user.gateway_token do
      connect_gateway_socket(user)
    end

    {:noreply,
     socket
     |> assign(:user, user)
     |> assign(:poet, poet)
     |> assign(:provision_step, nil)
     |> assign(:sprite_status, :running)
     |> refresh_first_entry()}
  end

  @impl true
  def handle_info({:credits_updated, _balance}, socket) do
    user = Accounts.get_user!(socket.assigns.user.id)

    {:noreply,
     socket
     |> assign(:user, user)
     |> assign(:current_user, user)
     |> assign(:credits_low, Credits.low?(user, socket.assigns.poet))}
  end

  @impl true
  def handle_info({:journal_published, entry_id}, socket) do
    poet = Poets.get_poet_by_user(socket.assigns.user.id)
    current = socket.assigns.entry

    if current && current.id == entry_id do
      {:noreply,
       socket
       |> assign(:poet, poet)
       |> assign_journal(poet, current.entry_date)
       |> put_flash(:info, dgettext("journal", "%{poet} revised this entry.", poet: poet.name))}
    else
      {:noreply,
       socket
       |> assign(:poet, poet)
       |> assign_journal(poet, nil)
       |> assign(:first_entry, :done)
       |> assign(:tour_ready, socket.assigns.tour_open)
       |> resend_held()
       |> put_flash(
         :info,
         dgettext("journal", "%{poet} published a new journal entry!", poet: poet.name)
       )}
    end
  end

  # The page's reading: it landed, it failed, or it never came back.
  @impl true
  def handle_info({:narration_timeout, _} = msg, socket),
    do: TravelingPoetWeb.Listening.handle_info(msg, socket)

  def handle_info({:narration_failed, _} = msg, socket),
    do: TravelingPoetWeb.Listening.handle_info(msg, socket)

  def handle_info({:narration_ready, _} = msg, socket),
    do: TravelingPoetWeb.Listening.handle_info(msg, socket)

  # The poet re-put an entry after feedback. Stay on the page being read.
  @impl true
  def handle_info({:journal_revised, entry_id}, socket) do
    poet = Poets.get_poet_by_user(socket.assigns.user.id)
    current = socket.assigns.entry
    socket = assign(socket, :poet, poet)

    if current && current.id == entry_id do
      {:noreply,
       socket
       |> assign_journal(poet, current.entry_date)
       |> put_flash(:info, dgettext("journal", "%{poet} revised this entry.", poet: poet.name))}
    else
      {:noreply, assign_journal(socket, poet, current && current.entry_date)}
    end
  end

  @impl true
  def handle_info(:keepalive, socket) do
    socket =
      if recently_active?(socket), do: refresh_hold(socket), else: release_hold(socket)

    Process.send_after(self(), :keepalive, @keepalive_interval_ms)
    {:noreply, socket}
  end

  @impl true
  def handle_info(:setup_refresh, socket) do
    if awaiting_first_entry?(socket.assigns) do
      user = Accounts.get_user!(socket.assigns.user.id)
      poet = Poets.get_poet_by_user(user.id) || socket.assigns.poet

      sprite_status =
        if socket.assigns.sprite_status in [:running, :waking, :reconnecting],
          # don't downgrade a live status the gateway already reported
          do: socket.assigns.sprite_status,
          else: sprite_status(user, poet)

      Process.send_after(self(), :setup_refresh, @setup_refresh_ms)

      socket =
        socket
        |> assign(:user, user)
        |> assign(:poet, poet)
        |> assign(:sprite_status, sprite_status)
        |> assign_journal(poet, nil)
        |> refresh_first_entry()

      # A step broadcast that never arrived (dropped socket) would otherwise
      # leave the card pointing at a stage that finished long ago.
      socket =
        if user.sprite_provisioned, do: assign(socket, :provision_step, nil), else: socket

      # The turn that turned our message away may have ended without a :done
      # reaching this tab; once the attempt window is over, let it go out.
      socket =
        if socket.assigns.first_entry == :in_flight, do: socket, else: resend_held(socket)

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  # The week's picks near home landed (card-71)
  def handle_info({:near_home, _date}, socket),
    do:
      {:noreply,
       assign(socket, :near_home_picks, TravelingPoet.NearHome.this_week(socket.assigns.user.id))}

  @impl true
  def handle_info(msg, socket) do
    Logger.debug("JournalLive received unexpected message: #{inspect(msg)}")
    {:noreply, socket}
  end

  ## Render

  # Two waits, two gates. Before the sprite exists there is nothing to talk
  # to, so the chat stays out and the column shows the setup card. Once the
  # sprite is reachable the real page renders with a placeholder where the
  # first entry will land, and the chat opens so a hello can go in early.
  # Beta feedback on the old single screen: people gave up before anything
  # appeared. The gateway wiring runs underneath so /onboard still auto-fires.
  defp awaiting_first_entry?(assigns), do: assigns.entries == []
  defp provisioning?(assigns), do: assigns.sprite_status == :not_provisioned

  # The wait, in one line above the tour, so watching it never hides it.
  defp tour_status(assigns) do
    %{poet: poet, first_entry: first_entry} = assigns
    so_far = minutes_so_far(setup_minutes(poet))

    cond do
      !awaiting_first_entry?(assigns) ->
        nil

      provisioning?(assigns) ->
        dgettext("journal", "Setting up %{poet}'s room. %{so_far}",
          poet: poet.name,
          so_far: so_far
        )

      first_entry == :in_flight ->
        dgettext("journal", "%{poet} is writing your first page. %{so_far}",
          poet: poet.name,
          so_far: so_far
        )

      first_entry == :retry_pending ->
        dgettext("journal", "%{poet} is starting the first page again.", poet: poet.name)

      first_entry == :exhausted ->
        nil

      true ->
        dgettext("journal", "%{poet} is about to open the notebook. %{so_far}",
          poet: poet.name,
          so_far: so_far
        )
    end
  end

  defp minutes_so_far(0), do: dgettext("journal", "Just started.")

  defp minutes_so_far(n),
    do: dngettext("journal", "%{count} minute so far.", "%{count} minutes so far.", n)

  # Whole minutes since the poet was created. The waiting cards re-render every
  # @setup_refresh_ms, so this ticks along on its own and the wait shows its own
  # length instead of a promise the app can't keep: measured across the fleet,
  # setup ran 1.7–20 minutes and the first entry landed anywhere from 4 minutes
  # to (twice) the following day's scheduled run.
  defp setup_minutes(nil), do: 0

  defp setup_minutes(poet) do
    poet.inserted_at
    |> NaiveDateTime.diff(NaiveDateTime.utc_now())
    |> abs()
    |> div(60)
  end

  # The provisioning chain as four things a reader can picture. Each stage
  # covers a run of `Provisioner.steps/0`, in order.
  # A function, not a module attribute, so each label is translated for the
  # reader looking at it.
  defp setup_stages do
    [
      {dgettext("journal", "Renting a room"), [:create_sprite, :make_public]},
      {dgettext("journal", "Installing the writing desk"), [:install_openclaw]},
      {dgettext("journal", "Packing notebook, pens and maps"),
       [:write_config, :prepare_state, :write_env, :write_workspace, :write_tpoet_plugin]},
      {dgettext("journal", "Opening the door"),
       [:ensure_gateway_service, :pair_device, :get_sprite_url]}
    ]
  end

  # `nil` means no step broadcast has reached this tab (fresh mount, dropped
  # socket): every stage shows as pending under one "working" row rather than
  # pointing at a stage that may be long finished.
  defp stage_states(nil), do: Enum.map(setup_stages(), fn {label, _} -> {label, :pending} end)

  defp stage_states(step) do
    steps = TravelingPoet.Provisioner.steps()
    at = Enum.find_index(steps, &(&1 == step)) || 0

    Enum.map(setup_stages(), fn {label, stage_steps} ->
      first = Enum.find_index(steps, &(&1 == hd(stage_steps)))
      last = Enum.find_index(steps, &(&1 == List.last(stage_steps)))

      state =
        cond do
          at > last -> :done
          at >= first -> :active
          true -> :pending
        end

      {label, state}
    end)
  end

  attr :poet, :any, required: true
  attr :provision_step, :atom, default: nil

  defp setup_card(assigns) do
    assigns = assign(assigns, :stages, stage_states(assigns.provision_step))

    ~H"""
    <article id="setup-card" class="notebook-page mt-6">
      <h2 class="notebook-title">
        {dgettext("journal", "Setting up %{poet}'s travel desk", poet: @poet.name)}
      </h2>
      <ol class="mt-4 space-y-2 text-sm">
        <li
          :for={{label, state} <- @stages}
          class={["flex items-center gap-3", state == :pending && "opacity-50"]}
        >
          <.stage_mark state={state} />
          <span>{label}</span>
        </li>
        <li :if={is_nil(@provision_step)} class="flex items-center gap-3">
          <.stage_mark state={:active} />
          <span>{dgettext("journal", "Working on it")}</span>
        </li>
      </ol>
      <p class="text-sm opacity-70 mt-4">
        {dgettext(
          "journal",
          "This usually takes 2 to 20 minutes. You can close this page; %{poet} keeps working and this page updates on its own.",
          poet: @poet.name
        )}
      </p>
      <.elapsed_note poet={@poet} />
    </article>
    """
  end

  attr :state, :atom, required: true

  defp stage_mark(assigns) do
    ~H"""
    <span :if={@state == :done} class="text-success inline-flex w-5 justify-center">
      <.icon name="hero-check" class="size-4" />
    </span>
    <span :if={@state == :active} class="loading loading-dots loading-sm opacity-50 w-5"></span>
    <span :if={@state == :pending} class="inline-block w-5 text-center opacity-40">-</span>
    """
  end

  attr :poet, :any, required: true

  defp elapsed_note(assigns) do
    assigns = assign(assigns, :minutes, setup_minutes(assigns.poet))

    ~H"""
    <p :if={@minutes >= 1} class="text-sm opacity-60 mt-2">
      {dngettext(
        "journal",
        "Yours started %{count} minute ago.",
        "Yours started %{count} minutes ago.",
        @minutes
      )}
      <span :if={@minutes >= 20}>
        {dgettext(
          "journal",
          "This one is taking longer than usual. Nothing is lost; the poet is still at it."
        )}
      </span>
    </p>
    """
  end

  attr :poet, :any, required: true
  attr :first_entry, :atom, required: true
  attr :loop, :boolean, default: false
  attr :progress, :map, default: nil

  # Where the first entry will land, in the notebook's own clothes, so the
  # reader sees the shape of what is coming rather than an empty column.
  #
  # A poet in the app loop does not stream its text into the chat, but the
  # app hears each step as it starts (AppLoop.Progress), so the page shows
  # them as a list that grows: only steps the poet has reached, never a
  # guess at the next. It promises no time either; the elapsed note counts.
  defp first_entry_placeholder(assigns) do
    ~H"""
    <article id="first-entry-placeholder" class="notebook-page mt-6">
      <h2 class="notebook-title">
        {dgettext("journal", "The first entry")}
        <span class="notebook-date ms-2">
          {TravelingPoet.Locale.format_date(Date.utc_today(), :long)}
        </span>
      </h2>
      <div class="mt-3 text-sm space-y-2">
        <%= if @loop do %>
          <p :if={@first_entry in [:starting, :waiting_for_sprite, :done]}>
            {dgettext("journal", "%{poet} is about to open the notebook.", poet: @poet.name)}
          </p>
          <div :if={@first_entry == :in_flight}>
            <p>{dgettext("journal", "%{poet} is writing your first page.", poet: @poet.name)}</p>
            <ol id="first-entry-steps" class="mt-3 space-y-2">
              <li
                :for={{stage, state} <- first_steps(@progress)}
                id={"first-step-#{stage}"}
                class={["flex items-center gap-3", state == :pending && "opacity-50"]}
              >
                <.stage_mark state={state} />
                <span>{first_step_label(stage, @poet)}</span>
              </li>
            </ol>
          </div>
        <% else %>
          <p :if={@first_entry in [:starting, :waiting_for_sprite, :done]}>
            {dgettext(
              "journal",
              "%{poet} is awake and about to open the notebook. The first page usually takes 5 to 12 minutes.",
              poet: @poet.name
            )}
          </p>
          <p :if={@first_entry == :in_flight} class="flex items-start gap-2">
            <span class="loading loading-dots loading-sm opacity-50 mt-1"></span>
            <span>
              {dgettext(
                "journal",
                "%{poet} is writing the first entry. This usually takes 5 to 12 minutes; the drawing comes last. You can read along in the chat.",
                poet: @poet.name
              )}
            </span>
          </p>
        <% end %>
        <p :if={@first_entry == :retry_pending}>
          {dgettext(
            "journal",
            "The first attempt did not produce a page. %{poet} will try again within %{minutes} minutes. Nothing is lost.",
            poet: @poet.name,
            minutes: FirstEntry.retry_after_minutes()
          )}
        </p>
        <p :if={@first_entry == :exhausted}>
          {dgettext(
            "journal",
            "%{poet} could not finish the first entry after %{tries} tries. The daily run will try again tomorrow.",
            poet: @poet.name,
            tries: FirstEntry.max_attempts()
          )}
        </p>
        <p class="opacity-70">
          {dgettext(
            "journal",
            "You can close this page; %{poet} keeps working and this page updates on its own.",
            poet: @poet.name
          )}
        </p>
      </div>
      <.elapsed_note poet={@poet} />
    </article>
    """
  end

  # The steps reached, each at its latest visit, so the one the poet is on
  # is the last and active, the rest done above it. Putting the page in the notebook is always
  # the last row, so the list says where it ends. Before the first step
  # arrives (or on a page opened before this turn reported any), one row.
  defp first_steps(nil), do: [{:opening, :active}, {:publishing, :pending}]
  defp first_steps(%{seen: []}), do: first_steps(nil)

  defp first_steps(%{seen: seen, current: current}) do
    reached = Enum.map(seen, &{&1, if(&1 == current, do: :active, else: :done)})
    if :publishing in seen, do: reached, else: reached ++ [{:publishing, :pending}]
  end

  defp first_step_label(:opening, _poet), do: dgettext("journal", "Opening the notebook")

  defp first_step_label(:settling_in, _poet),
    do: dgettext("journal", "Unpacking, and reading about you")

  defp first_step_label(:self_portrait, _poet), do: dgettext("journal", "Drawing a self-portrait")

  defp first_step_label(:looking_around, poet) do
    case town(poet) do
      nil -> dgettext("journal", "Looking around")
      town -> dgettext("journal", "Looking around %{place}", place: town)
    end
  end

  defp first_step_label(:writing, _poet), do: dgettext("journal", "Writing the page")
  defp first_step_label(:drawing, _poet), do: dgettext("journal", "Drawing the place")

  defp first_step_label(:publishing, _poet),
    do: dgettext("journal", "Putting the page in your notebook")

  defp town(%{current_place_name: name}) when is_binary(name) and name != "",
    do: name |> String.split(",") |> hd() |> String.trim()

  defp town(_poet), do: nil

  attr :poet, :any, required: true
  attr :user, :any, required: true
  attr :push, :map, required: true
  attr :telegram, :map, required: true

  defp waiting_tips(assigns) do
    ~H"""
    <section id="waiting-tips" class="mt-6 rounded-xl border border-base-300 p-4 space-y-4">
      <h3 class="font-semibold">{dgettext("journal", "While you wait")}</h3>
      <.telegram_tip telegram={@telegram} user={@user} poet={@poet} />
      <.push_tip push={@push} poet={@poet} />
    </section>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={assigns[:current_user]}
      credits_low={assigns[:credits_low]}
      active_tab={:journal}
      wide
    >
      <div class="journal-desk">
        <div class="journal-column flex-1 min-w-0">
          <div
            :if={Credits.exhausted?(@user, @poet)}
            class="alert alert-warning text-sm mb-3"
            id="credits-exhausted-banner"
          >
            <.icon name="hero-moon" class="size-5" />
            <.rich text={
              dgettext("journal", "%{poet} is resting — out of credits. %{top_up}",
                poet: @poet.name,
                top_up: marker(:top_up)
              )
            }>
              <:part name="top_up">
                <.link navigate={~p"/settings"} class="link font-semibold">
                  {dgettext("journal", "Top up")}
                </.link>
              </:part>
            </.rich>
          </div>
          <div class="flex items-center gap-3 mb-3">
            <img
              :if={@poet.avatar_url}
              src={@poet.avatar_url}
              class="w-12 h-12 rounded-full object-cover"
              alt={@poet.name}
            />
            <div>
              <h1 class="text-xl font-semibold">{@poet.name}</h1>
              <p class="text-sm opacity-70">
                <span :if={@poet.current_place_name}>
                  <.icon name="hero-map-pin-mini" class="size-4 -mt-0.5" />
                  {@poet.current_place_name}
                </span>
                <span :if={@sprite_status == :not_provisioned} class="text-warning">
                  {dgettext("journal", "preparing to set out")}
                </span>
              </p>
            </div>
            <a
              :if={@entries != []}
              href={~p"/journal/book"}
              target="_blank"
              class="ms-auto btn btn-ghost btn-sm"
              title={dgettext("journal", "The whole journal as a printable book")}
            >
              <.icon name="hero-book-open" class="size-4" /> {dgettext("journal", "Book")}
            </a>
            <button
              :if={!provisioning?(assigns)}
              phx-click="toggle_chat"
              class={[
                "hidden xl:inline-flex btn btn-ghost btn-sm",
                @entries == [] && "ms-auto"
              ]}
              aria-label={dgettext("journal", "Toggle chat")}
            >
              <.icon name="hero-chat-bubble-left-right" class="size-4" />
              {if @sidebar_open,
                do: dgettext("journal", "Hide chat"),
                else: dgettext("journal", "Chat")}
            </button>
          </div>

          <.product_tour
            :if={@tour_open}
            status={tour_status(assigns)}
            ready={@tour_ready}
            closable={!awaiting_first_entry?(assigns)}
          />

          <.excursion_route
            :if={!awaiting_first_entry?(assigns) and not is_nil(@route) and !finds_spread?(assigns)}
            diagram={@route}
            title={dgettext("journal", "%{poet}'s journey through this topic", poet: @poet.name)}
          />

          <div
            :if={
              !awaiting_first_entry?(assigns) and !places_spread?(assigns) and !stay_spread?(assigns) and
                is_nil(@route)
            }
            id="poet-map"
            phx-hook="PoetMap"
            phx-update="ignore"
            class="w-full h-64 rounded-xl border border-base-300 z-0"
            data-points={Jason.encode!(map_points(@path_points, @poet, @entry, []))}
          >
          </div>

          <.trip_nudge trips={@trips} poet={@poet} />
          <.near_home_card
            :if={!awaiting_first_entry?(assigns)}
            picks={@near_home_picks}
            poet={@poet}
            hidden_week={@user.near_home_card_hidden_week}
          />

          <.setup_card :if={provisioning?(assigns)} poet={@poet} provision_step={@provision_step} />
          <.first_entry_placeholder
            :if={awaiting_first_entry?(assigns) and !provisioning?(assigns)}
            poet={@poet}
            first_entry={@first_entry}
            loop={Live.enabled?(@poet)}
            progress={@first_progress}
          />
          <.waiting_tips
            :if={awaiting_first_entry?(assigns)}
            poet={@poet}
            user={@user}
            push={@push}
            telegram={@telegram}
          />

          <%!-- The fleet while the first entry is written: the same Discover
                the home page and /discover show, with this reader's poet as the
                red dot. A nested LiveView, so it follows publishes on its own. --%>
          <section :if={awaiting_first_entry?(assigns)} id="meanwhile" class="mt-8">
            <h3 class="font-semibold">{dgettext("journal", "In the meantime")}</h3>
            <p class="text-sm opacity-70 mb-3">
              {dgettext(
                "journal",
                "Other poets are already out on the road. Here are their newest pages and the places they found. Yours, %{poet}, is the red dot.",
                poet: @poet.name
              )}
            </p>
            {live_render(@socket, TravelingPoetWeb.DiscoverLive,
              id: "meanwhile-discover",
              session: %{"compact" => true, "me_poet_id" => @poet.id}
            )}
          </section>

          <div :if={@entry} class="spread-wrap">
            <.spread_tabs
              spreads={@spreads}
              active={@spread.key}
              patch={&spread_path(@entry, &1)}
              chat={!provisioning?(assigns)}
              chat_open={@sidebar_open}
            />
            <.places_spread
              :if={places_spread?(assigns)}
              id={"places-#{@entry.id}"}
              entry={@entry}
              day={Journal.journey_day(@entry, @journey_start)}
              spread={@spread}
              poet={@poet}
              place_media={@place_media}
              guide_url={guide_url(@stay_id)}
              stay_count={@stay_count}
              bookmarks={@bookmarks}
            >
              <:map>
                <div
                  id="poet-map"
                  phx-hook="PoetMap"
                  phx-update="ignore"
                  class="taped-map-canvas z-0"
                  data-points={Jason.encode!(map_points(@path_points, @poet, @entry, @places))}
                >
                </div>
              </:map>
              <:controls>
                <.share_menu
                  id="share-menu"
                  url={ShareComponents.invite_url(@poet, @entry, @invite_code)}
                  title={share_title(@poet, @entry)}
                  text={@entry.teaser}
                  public?={@poet.is_public}
                />
                <.link
                  :for={{label, date} <- entry_nav(@entries, @entry)}
                  navigate={~p"/journal/#{date}"}
                  class="btn btn-ghost btn-xs"
                >
                  {label}
                </.link>
              </:controls>
            </.places_spread>
            <.finds_spread
              :if={finds_spread?(assigns)}
              id={"finds-#{@entry.id}"}
              entry={@entry}
              day={Journal.journey_day(@entry, @journey_start)}
              spread={@spread}
              poet={@poet}
              find_media={@find_media}
              bookmarks={@bookmarks}
              guide_url={finds_guide_url(@entry)}
            >
              <:controls>
                <.share_menu
                  id="share-menu"
                  url={ShareComponents.invite_url(@poet, @entry, @invite_code)}
                  title={share_title(@poet, @entry)}
                  text={@entry.teaser}
                  public?={@poet.is_public}
                />
                <.link
                  :for={{label, date} <- entry_nav(@entries, @entry)}
                  navigate={~p"/journal/#{date}"}
                  class="btn btn-ghost btn-xs"
                >
                  {label}
                </.link>
              </:controls>
            </.finds_spread>
            <.stay_spread
              :if={stay_spread?(assigns)}
              id={"stay-#{@entry.id}"}
              entry={@entry}
              day={Journal.journey_day(@entry, @journey_start)}
              spread={@spread}
              poet={@poet}
            >
              <:map>
                <div
                  id="poet-map"
                  phx-hook="PoetMap"
                  phx-update="ignore"
                  class="taped-map-canvas z-0"
                  data-points={Jason.encode!(stay_map_data(@spread, @poet.name))}
                >
                </div>
              </:map>
              <:controls>
                <.share_menu
                  id="share-menu"
                  url={ShareComponents.invite_url(@poet, @entry, @invite_code)}
                  title={share_title(@poet, @entry)}
                  text={@entry.teaser}
                  public?={@poet.is_public}
                />
                <.link
                  :for={{label, date} <- entry_nav(@entries, @entry)}
                  navigate={~p"/journal/#{date}"}
                  class="btn btn-ghost btn-xs"
                >
                  {label}
                </.link>
              </:controls>
              <:hotels :if={TravelingPoet.Hotels.configured?()}>
                <.hotel_search hotels={@hotels} query={@hotel_query} poet={@poet} />
              </:hotels>
            </.stay_spread>
            <%!-- a quiz's "Read it again" opens the page at its paragraph (?p=) --%>
            <div
              id={"para-focus-#{@entry.id}"}
              phx-hook="ParagraphFocus"
              data-target={"entry-#{@entry.id}"}
              hidden
            >
            </div>
            <%!-- reading time per paragraph, for the taste profile: the
                  owner's own journal only, and only with the switch on --%>
            <div
              :if={
                @user.reading_signals and !places_spread?(assigns) and !finds_spread?(assigns) and
                  !stay_spread?(assigns)
              }
              id={"reading-#{@entry.id}"}
              phx-hook="ReadingTime"
              data-entry-id={@entry.id}
              data-target={"entry-#{@entry.id}"}
              data-kinds={Enum.join(Paragraphs.prose_kinds(), " ")}
              hidden
            >
            </div>
            <%!-- outside links followed from the page (only which site, and from
                  which part of the page): same owner, same switch --%>
            <div
              :if={@user.reading_signals}
              id={"links-#{@entry.id}"}
              phx-hook="LinkClicks"
              data-entry-id={@entry.id}
              data-spread={@spread && @spread.key}
              hidden
            >
            </div>
            <.entry_spread
              :if={!places_spread?(assigns) and !finds_spread?(assigns) and !stay_spread?(assigns)}
              id={"entry-#{@entry.id}"}
              entry={@entry}
              day={Journal.journey_day(@entry, @journey_start)}
              spread={@spread}
              media={@entry_media}
              place_links={place_links(@places, ~p"/journal/#{Date.to_iso8601(@entry.entry_date)}")}
              spot_media={@spot_media}
              narration={@narration}
              narration_on_demand={@narration_on_demand}
              narration_pending={@narration_pending}
              narration_estimate={@narration_estimate}
              phx-hook="Markers"
              data-active-marker={@active_marker}
              data-markers={@markers_json}
              data-marker-icons={icons_json()}
            >
              <:controls>
                <.marker_menu active={@active_marker} />
                <.share_menu
                  id="share-menu"
                  url={ShareComponents.invite_url(@poet, @entry, @invite_code)}
                  title={share_title(@poet, @entry)}
                  text={@entry.teaser}
                  public?={@poet.is_public}
                />
                <.link
                  :for={{label, date} <- entry_nav(@entries, @entry)}
                  navigate={~p"/journal/#{date}"}
                  class="btn btn-ghost btn-xs"
                >
                  {label}
                </.link>
              </:controls>
              <:right_header :if={@quiz}>
                <TravelingPoetWeb.QuizComponents.quiz_card
                  quiz={@quiz}
                  answers={@quiz_answers}
                  reveal={@quiz_reveal}
                  poet={@poet}
                  saves={@quiz_owner != nil}
                  page_path={&~p"/journal/#{Date.to_iso8601(&1)}"}
                />
              </:right_header>
              <:under_drawing :let={drawing}>
                <.drawing_feedback
                  media={drawing}
                  markers={@markers}
                  poet={@poet}
                  latest={@entries != [] and hd(@entries).id == @entry.id}
                  skipped={@drawing_note_skipped}
                />
              </:under_drawing>
              <:right_footer>
                <.push_nudge push={@push} poet={@poet} entry={@entry} next={@next_page} />
                <div :if={@prompt && !@quiz} class="border-t border-base-300 pt-3 mt-4">
                  <div :if={is_nil(@prompt_answer)}>
                    <p class="text-sm font-medium mb-2">{@prompt.question}</p>
                    <div class="flex flex-wrap items-center gap-2">
                      <button
                        :for={option <- Preferences.EntryPrompt.items(@prompt)}
                        phx-click="prompt_answer"
                        phx-value-option={option["id"]}
                        class="btn btn-sm btn-outline"
                      >
                        {option["label"]}
                      </button>
                      <button phx-click="prompt_dismiss" class="btn btn-ghost btn-xs opacity-50">
                        {dgettext("journal", "not now")}
                      </button>
                    </div>
                  </div>
                  <div :if={@prompt_answer} class="flex items-center gap-2 text-sm">
                    <span>
                      {dgettext("journal", "Got it — %{poet} will keep that in mind.",
                        poet: @poet.name
                      )}
                    </span>
                    <button phx-click="prompt_undo" class="btn btn-ghost btn-xs">
                      {dgettext("journal", "undo")}
                    </button>
                    <.link navigate={~p"/settings"} class="link text-xs opacity-60">
                      {dgettext("journal", "what your poet has learned")}
                    </.link>
                  </div>
                </div>

                <div class="border-t border-base-300 pt-3 mt-4">
                  <div class="flex flex-wrap items-center gap-2">
                    <%!-- A line of its own: beside the buttons it pushed the last
                          one onto a second row on a narrow page --%>
                    <span class="text-sm opacity-60 basis-full">
                      {dgettext("journal", "Tell your poet:")}
                    </span>
                    <button
                      :for={{kind, emoji} <- reaction_kinds()}
                      phx-click="react"
                      phx-value-kind={kind}
                      class={[
                        "btn btn-sm",
                        if(MapSet.member?(@my_reactions, kind), do: "btn-primary", else: "btn-ghost")
                      ]}
                      title={reaction_title(kind)}
                    >
                      {emoji}
                    </button>
                  </div>
                  <p class="text-xs opacity-40 mt-1">
                    {dgettext("journal", "private feedback — shapes what your poet seeks out next")}
                  </p>
                </div>

                <.nps_prompt
                  :if={nps_prompt?(assigns)}
                  response={@nps_response}
                  done={@nps_done_on == @entry.id}
                />

                <.invite_prompt
                  :if={invite_prompt?(assigns)}
                  poet={@poet}
                  entry={@entry}
                  code={@invite_code}
                />
              </:right_footer>
            </.entry_spread>
          </div>

          <%!-- Below the page: on a phone, above it, the question took most
                of the first screen --%>
          <.near_home_invite
            :if={!awaiting_first_entry?(assigns)}
            trips={@trips}
            user={@user}
            poet={@poet}
          />
        </div>

        <.live_component
          :if={!provisioning?(assigns)}
          module={TravelingPoetWeb.ChatSidebarComponent}
          id="chat-sidebar"
          user={@user}
          poet_name={@poet && @poet.name}
          sidebar_open={@sidebar_open}
          mobile_chat_open={@mobile_chat_open}
          first_entry={@first_entry}
          chat_attachment_upload={@uploads.chat_attachment}
        />

        <%!-- A tablet gets the chat as a drawer over the page rather than a
              column beside it (a docked column starved the two-page spread),
              and this is what dims the page behind it. --%>
        <div
          :if={!provisioning?(assigns) and @mobile_chat_open}
          id="chat-scrim"
          class="hidden md:block xl:hidden fixed inset-0 z-40 bg-black/30"
          phx-click="toggle_mobile_chat"
          aria-hidden="true"
        >
        </div>

        <button
          :if={!provisioning?(assigns) and !@mobile_chat_open}
          id="chat-fab"
          phx-click="toggle_mobile_chat"
          class="chat-fab xl:hidden fixed end-5 z-40 btn btn-primary btn-circle btn-lg shadow-lg"
          aria-label={dgettext("journal", "Open chat")}
        >
          <.icon name="hero-chat-bubble-left-right" class="size-6" />
        </button>
      </div>
    </Layouts.app>
    """
  end

  defp reaction_kinds do
    [{"love", "❤️"}, {"inspiring", "✨"}, {"want_more", "➕"}, {"not_for_me", "🤷"}]
  end

  # The tooltip on each reaction: the kind as the English page has always
  # shown it, in the reader's language.
  defp reaction_title("love"), do: dgettext("journal", "love")
  defp reaction_title("inspiring"), do: dgettext("journal", "inspiring")
  defp reaction_title("want_more"), do: dgettext("journal", "want_more")
  defp reaction_title("not_for_me"), do: dgettext("journal", "not_for_me")

  # `entry` focuses the map on the day you are actually reading. Without it the
  # map only ever knew the poet's path and where it is NOW, so paging back
  # through the journal left it sitting on the current city while the page
  # talked about somewhere else entirely.
  defp map_points(path_points, poet, entry, places) do
    points =
      Enum.map(path_points, fn p ->
        %{lat: p.lat, lng: p.lng, name: p.place_name}
      end)

    current =
      if poet.current_lat do
        %{lat: poet.current_lat, lng: poet.current_lng, name: poet.current_place_name}
      end

    planned =
      if TravelingPoet.Poets.Poet.mode(poet) == "scout" do
        Poets.list_stops(poet.id)
        |> Enum.filter(&is_nil(&1.visited_at))
        |> Enum.map(fn s -> %{lat: s.lat, lng: s.lng, name: s.place_name} end)
      else
        []
      end

    %{
      path: points,
      current: current,
      planned: planned,
      poet: poet.name,
      focus: focus_point(entry),
      places: Guide.map_payload(places, poet.name)
    }
  end

  defp focus_point(%{lat: lat, lng: lng} = entry) when is_number(lat) and is_number(lng) do
    %{lat: lat, lng: lng, name: entry.place_name, date: Date.to_iso8601(entry.entry_date)}
  end

  defp focus_point(_), do: nil

  # Closing the tab releases the sprite within seconds instead of leaving the
  # task to run out its expiry.
  @impl true
  def terminate(_reason, socket) do
    release_hold(socket)
    :ok
  end

  ## Chat helpers (ported from alice-in DashboardLive)

  # Activity starts the hold right away rather than waiting for the next
  # keepalive tick; the tick then keeps it refreshed for the active window.
  defp mark_activity(socket) do
    socket = assign(socket, :last_activity_at, System.monotonic_time(:millisecond))
    if socket.assigns.hold_live, do: socket, else: refresh_hold(socket)
  end

  defp refresh_hold(%{assigns: %{user: %{sprite_name: name}, keepalive_task: task}} = socket)
       when is_binary(name) and name != "" do
    if loop_poet?(socket), do: socket, else: put_hold(socket, name, task)
  end

  defp refresh_hold(socket), do: socket

  defp put_hold(socket, name, task) do
    Task.start(fn -> SpriteHold.put(name, task, @keepalive_task_expire) end)
    assign(socket, :hold_live, true)
  end

  defp release_hold(%{assigns: %{hold_live: true, user: user, keepalive_task: task}} = socket) do
    Task.start(fn -> SpriteHold.delete(user.sprite_name, task) end)
    assign(socket, :hold_live, false)
  end

  defp release_hold(socket), do: socket

  # The gateway rejects a chat.send while another turn is running (e.g. the
  # auto-fired /onboard right after provisioning) with a bare "Chat error".
  # Translate it into something a user can act on.
  defp friendly_error(reason, socket) when is_binary(reason) do
    poet_name =
      (socket.assigns[:poet] && socket.assigns.poet.name) || dgettext("journal", "Your poet")

    if busy_rejection?(reason) do
      dgettext(
        "journal",
        "%{poet} is mid-thought, probably writing to you right now. Give it a moment and resend.",
        poet: poet_name
      )
    else
      reason
    end
  end

  defp friendly_error(reason, _socket), do: reason

  defp busy_rejection?(reason), do: is_binary(reason) and String.contains?(reason, "Chat error")

  # While the first entry is being written the gateway is busy for minutes,
  # and a hello sent into that is worth keeping rather than bouncing back at
  # the reader. One message at a time; it goes out when the turn ends.
  defp holdable?(reason, socket) do
    busy_rejection?(reason) and socket.assigns.first_entry == :in_flight and
      is_nil(socket.assigns.held_message) and is_binary(socket.assigns.last_sent)
  end

  # One held message; a second sent while waiting joins the first.
  defp hold(%{assigns: %{held_message: nil}} = socket, message),
    do: assign(socket, :held_message, message)

  defp hold(%{assigns: %{held_message: held}} = socket, message),
    do: assign(socket, :held_message, held <> "\n\n" <> message)

  defp resend_held(%{assigns: %{held_message: nil}} = socket), do: socket

  defp resend_held(%{assigns: %{held_message: message, user: user}} = socket) do
    socket = assign(socket, :held_message, nil)

    if user.sprite_url && user.gateway_token do
      send_update(ChatSidebarComponent, id: "chat-sidebar", stream_resent: true)
      {:noreply, socket} = dispatch_to_gateway(socket, message)
      socket
    else
      send_update(ChatSidebarComponent,
        id: "chat-sidebar",
        stream_error: dgettext("journal", "Your poet isn't ready yet.")
      )

      socket
    end
  end

  defp first_progress(%{kind: "onboard"} = progress), do: progress
  defp first_progress(_progress), do: nil

  defp refresh_first_entry(socket) do
    assign(socket, :first_entry, FirstEntry.status(socket.assigns.user, socket.assigns.poet))
  end

  defp recently_active?(socket) do
    case socket.assigns[:last_activity_at] do
      nil -> false
      t -> System.monotonic_time(:millisecond) - t < @keepalive_active_window_ms
    end
  end

  # The fast path for someone watching the setting-up screen: kick the first
  # entry off the moment the gateway connects. FirstEntry owns the decision
  # (already published? already in flight? out of attempts?) and the outcome
  # accounting, and its watchdog covers everyone who closed the tab — which
  # this screen explicitly invites them to do.
  defp maybe_fire_agent_onboard(socket) do
    user = socket.assigns.user

    case FirstEntry.ensure_started(user, socket.assigns.poet) do
      :started ->
        Logger.info("Auto-fired /onboard for user #{user.id}")
        socket

      _ ->
        socket
    end
  end

  defp dispatch_to_gateway(socket, message) do
    if loop_poet?(socket),
      do: dispatch_to_loop(socket, message),
      else: dispatch_to_sprite(socket, message)
  end

  defp loop_poet?(socket), do: Live.enabled?(socket.assigns[:poet] || %{settings: nil})

  # A poet in the app loop is ready once it has its token, with or without a
  # sprite (card-154): there is nothing to set up and no gateway to wait for.
  defp sprite_status(user, poet) do
    cond do
      PoetTurn.loop_ready?(user, poet) -> :running
      user.sprite_provisioned && user.sprite_url -> :running
      user.sprite_provisioned -> :provisioned
      true -> :not_provisioned
    end
  end

  # A poet in the app loop answers in the app, with no sprite (card-148).
  defp dispatch_to_loop(socket, message) do
    user = socket.assigns.user

    WebChat.send_message(
      user,
      socket.assigns.poet,
      TravelingPoet.Asks.frame_reply(user.id, message),
      record_as: message,
      reply_to: self()
    )

    {:noreply, socket |> assign(:last_sent, message) |> mark_activity()}
  end

  defp dispatch_to_sprite(socket, message) do
    user = socket.assigns.user
    socket = socket |> assign(:last_sent, message) |> ensure_gateway_connected()
    pid = socket.assigns.gateway_socket_pid

    if pid do
      # The reply is seen through on the server, so leaving the page does not lose it
      ChatTurn.watch(user, socket: pid)
      # A reply to the poet's question goes with a note naming it (Asks).
      GatewaySocket.send_message(pid, TravelingPoet.Asks.frame_reply(user.id, message))
    else
      lv = self()
      sprite_name = user.sprite_name

      Task.start(fn ->
        send(lv, {:sprite_waking, true})

        case wake_sprite(sprite_name) do
          :ok -> send(lv, {:sprite_waking, false})
          {:error, _} -> send(lv, {:sprite_waking, false})
        end

        send(lv, {:retry_chat_send, message})
      end)
    end

    {:noreply, socket}
  end

  defp consume_and_dispatch_attachment(socket, message) do
    entries = socket.assigns.uploads.chat_attachment.entries

    cond do
      entries == [] ->
        send_update(ChatSidebarComponent,
          id: "chat-sidebar",
          stream_error: dgettext("journal", "Attachment is missing — please pick a file again.")
        )

        {:noreply, socket}

      Enum.any?(entries, &(not &1.done?)) ->
        send_update(ChatSidebarComponent,
          id: "chat-sidebar",
          stream_error:
            dgettext(
              "journal",
              "Upload still in progress — please wait a moment and try again."
            )
        )

        {:noreply, socket}

      true ->
        do_consume_and_dispatch(socket, message)
    end
  end

  # The file stays in the app: its text goes to the poet inside the message
  # (ChatAttachments), so it reads the same whether the poet has a sprite.
  defp do_consume_and_dispatch(socket, message) do
    user = socket.assigns.user

    [result | _] =
      consume_uploaded_entries(socket, :chat_attachment, fn %{path: path}, entry ->
        case ChatAttachments.read(path, entry.client_name, entry.client_type) do
          {:ok, file} -> {:ok, file}
          {:error, reason} -> {:postpone, reason}
        end
      end) ++ [nil]

    case result do
      %{filename: filename} = file ->
        {:ok, msg} =
          Chat.create_message(%{
            user_id: user.id,
            role: "user",
            content: message_or_marker(message, filename),
            attachments: %{"files" => [ChatAttachments.chip(file)]}
          })

        send_update(ChatSidebarComponent, id: "chat-sidebar", append_user_message: msg)

        dispatch_to_gateway(socket, ChatAttachments.for_poet(message, file))

      nil ->
        send_update(ChatSidebarComponent,
          id: "chat-sidebar",
          stream_error: dgettext("journal", "Upload failed: no file consumed")
        )

        {:noreply, socket}
    end
  end

  defp message_or_marker("", filename), do: "[Attached file: #{filename}]"
  defp message_or_marker(text, _filename), do: text

  defp connect_gateway_socket(user) do
    case GatewaySocketSupervisor.ensure_connected(user) do
      {:ok, pid} ->
        GatewaySocket.subscribe(pid)
        pid

      {:error, reason} ->
        Logger.warning("Failed to connect gateway socket: #{inspect(reason)}")
        nil
    end
  end

  defp ensure_gateway_connected(socket) do
    pid = socket.assigns.gateway_socket_pid

    if pid && Process.alive?(pid) do
      socket
    else
      user = socket.assigns.user
      new_pid = connect_gateway_socket(user)
      assign(socket, :gateway_socket_pid, new_pid)
    end
  end

  defp wake_sprite(sprite_name) do
    deadline = System.monotonic_time(:millisecond) + @wake_timeout_ms
    do_wake_sprite(sprite_name, deadline)
  end

  defp do_wake_sprite(sprite_name, deadline) do
    if System.monotonic_time(:millisecond) > deadline do
      {:error, :wake_timeout}
    else
      case SpritesClient.exec(sprite_name, "true") do
        {:ok, _} ->
          :ok

        {:error, _} ->
          Process.sleep(@wake_poll_ms)
          do_wake_sprite(sprite_name, deadline)
      end
    end
  end

  # The page as a friend receives it: the public address with the owner's
  # invite code (ShareComponents.invite_url/3), and the title with the
  # poet's name, since the link lands on a journal they may not know.
  defp share_title(poet, entry),
    do: dgettext("journal", "%{title}, by %{poet}", title: entry_title(entry), poet: poet.name)

  # The payload's labels are the poet's English (Marker.label/1); the margin
  # pins and popovers show the reader's
  defp page_drawing(assigns, media_id) do
    id = to_int(media_id)
    assigns.entry_media[id] || Enum.find(assigns.extra_media, &(&1.id == id))
  end

  defp to_int(id) when is_integer(id), do: id

  defp to_int(id) do
    case Integer.parse(to_string(id)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp markers_for_reader(markers) do
    markers
    |> Markers.payload()
    |> Enum.map(&Map.put(&1, :label, TravelingPoetWeb.MarkerComponents.kind_label(&1.kind)))
  end

  # -- the invite under a fresh page (card-126) --

  @invite_from_day 3
  @invite_fresh_hours 48
  @invite_rest_days 30

  # Under the latest page only, once the reader has a few pages to show, while
  # the page is fresh (the moment they are most delighted, says the plan),
  # never beside an open question from the poet, and resting a month after
  # "Not now".
  # It also gives way to the recommend question, which comes once a quarter.
  defp invite_prompt?(%{next_page: next, entry: %{published_at: %DateTime{} = at}} = assigns)
       when not is_nil(next) do
    not question_open?(assigns) and
      not nps_prompt?(assigns) and
      Journal.journey_day(assigns.entry, assigns.journey_start) >= @invite_from_day and
      DateTime.diff(DateTime.utc_now(), at, :hour) < @invite_fresh_hours and
      invite_rested?(assigns.user.invite_prompt_dismissed_at)
  end

  defp invite_prompt?(_), do: false

  # As the footer shows it: the question stays on the page until answered
  defp question_open?(%{prompt: nil}), do: false
  defp question_open?(%{prompt_answer: answer}), do: is_nil(answer)

  defp invite_rested?(nil), do: true

  defp invite_rested?(%DateTime{} = at),
    do: DateTime.diff(DateTime.utc_now(), at, :day) >= @invite_rest_days

  # -- the recommend question under a fresh page (card-137) --

  # Once answering it starts, it stays through the words and the thanks.
  # Otherwise the invite's page rules: the latest page, still fresh, never
  # beside an open question from the poet; and the cadence says it is due.
  defp nps_prompt?(%{entry: %{id: id}, nps_response: %{journal_entry_id: id}}), do: true
  defp nps_prompt?(%{entry: %{id: id}, nps_done_on: id}), do: true

  defp nps_prompt?(
         %{nps_due: true, next_page: next, entry: %{published_at: %DateTime{} = at}} = assigns
       )
       when not is_nil(next) do
    not question_open?(assigns) and
      DateTime.diff(DateTime.utc_now(), at, :hour) < @invite_fresh_hours
  end

  defp nps_prompt?(_), do: false

  defp finish_nps(%{assigns: %{nps_response: %{} = response}} = socket, comment) do
    {:ok, _} = Feedback.finish_response(response, comment)
    {:noreply, assign(socket, nps_response: nil, nps_done_on: response.journal_entry_id)}
  end

  defp finish_nps(socket, _comment), do: {:noreply, socket}

  attr :response, :any, required: true
  attr :done, :boolean, required: true

  defp nps_prompt(assigns) do
    ~H"""
    <div id="nps-prompt" class="border-t border-base-300 pt-3 mt-4 text-sm">
      <%= cond do %>
        <% @done -> %>
          <p class="font-medium" id="nps-thanks">
            {dgettext("journal", "Thank you. That helps a lot.")}
          </p>
        <% @response -> %>
          <form id="nps-comment-form" phx-submit="nps_comment" class="space-y-2">
            <label for="nps-comment" class="font-medium block">
              {if @response.score >= 9,
                do: dgettext("journal", "What do you love most about it?"),
                else: dgettext("journal", "What would make it better?")}
            </label>
            <textarea
              id="nps-comment"
              name="comment"
              rows="3"
              maxlength="4000"
              class="page-note-input"
              placeholder={dgettext("journal", "Optional, a line or two is plenty")}
            ></textarea>
            <div class="flex items-center gap-2">
              <button type="submit" class="btn btn-primary btn-xs">
                {dgettext("journal", "Send")}
              </button>
              <button type="button" phx-click="nps_skip" class="btn btn-ghost btn-xs opacity-60">
                {dgettext("journal", "Skip")}
              </button>
            </div>
          </form>
        <% true -> %>
          <p class="font-medium">
            {dgettext("journal", "How likely are you to recommend Traveling Poet to a friend?")}
          </p>
          <%!-- One row of eleven at any width: wrapped, 10 sat alone --%>
          <div class="grid grid-cols-11 gap-1 mt-2 max-w-sm" role="group">
            <button
              :for={score <- 0..10}
              phx-click="nps_score"
              phx-value-score={score}
              class="btn btn-xs btn-outline border-base-300 px-0"
              aria-label={dgettext("journal", "%{score} out of 10", score: score)}
            >
              {score}
            </button>
          </div>
          <div class="flex justify-between text-xs opacity-50 mt-1 max-w-sm">
            <span>{dgettext("journal", "Not likely")}</span>
            <span>{dgettext("journal", "Very likely")}</span>
          </div>
          <button phx-click="nps_dismiss" class="btn btn-ghost btn-xs opacity-50 mt-1">
            {dgettext("journal", "Not now")}
          </button>
      <% end %>
    </div>
    """
  end

  attr :poet, :any, required: true
  attr :entry, :any, required: true
  attr :code, :string, required: true

  defp invite_prompt(assigns) do
    ~H"""
    <div id="invite-prompt" class="border-t border-base-300 pt-3 mt-4 text-sm">
      <p class="font-medium">
        {dgettext("journal", "Know someone who would love a poet of their own?")}
      </p>
      <p class="opacity-70 mt-1 mb-2">
        {dgettext(
          "journal",
          "Send them this page. If they start a poet, they get %{credits} extra credits, and you get %{credits} when its first page arrives.",
          credits: TravelingPoet.Referrals.referral_credits()
        )}
      </p>
      <div class="flex flex-wrap items-center gap-2">
        <.invite_actions
          id="invite-prompt-share"
          url={ShareComponents.invite_url(@poet, @entry, @code)}
          title={share_title(@poet, @entry)}
          text={ShareComponents.invite_text(@poet.name)}
        />
        <button phx-click="invite_dismiss" class="btn btn-ghost btn-xs opacity-50">
          {dgettext("journal", "Not now")}
        </button>
      </div>
    </div>
    """
  end
end
