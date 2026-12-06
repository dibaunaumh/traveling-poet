defmodule TravelingPoetWeb.GuideLiveTest do
  use TravelingPoetWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import TravelingPoet.Fixtures

  alias TravelingPoet.{Guide, Poets}

  defp signed_in(conn, user), do: Plug.Test.init_test_session(conn, %{user_id: user.id})

  defp guide_poet do
    user = agent_user_fixture(%{onboarding_completed: true, sprite_url: nil})
    poet = poet_fixture(user)
    {:ok, _} = Poets.move_to(poet, %{lat: 38.72, lng: -9.13, place_name: "Lisbon, Portugal"})
    {user, poet}
  end

  defp seed_places(poet, places, opts \\ []) do
    entry = published_entry_fixture(poet, Map.new(Keyword.take(opts, [:entry_date])))
    {:ok, saved} = Guide.replace_places(entry, places)
    saved
  end

  defp place(name, extra \\ %{}) do
    Map.merge(%{"name" => name, "category" => "restaurant"}, extra)
  end

  test "the guide is reachable from the nav for a signed-in user", %{conn: conn} do
    {user, _poet} = guide_poet()

    {:ok, _view, html} = live(signed_in(conn, user), ~p"/journal")
    assert html =~ ~s|href="/guide"|
  end

  # The mock's empty state: a new poet has nothing to guide with yet, and that
  # should read as "not yet", not as a broken page.
  test "an empty guide says it is still filling in", %{conn: conn} do
    {user, poet} = guide_poet()

    {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")

    assert has_element?(view, "#guide-empty")
    assert render(view) =~ poet.name
  end

  test "places render as cards in the list view", %{conn: conn} do
    {user, poet} = guide_poet()
    seed_places(poet, [place("Tasca do Chico"), place("Miradouro", %{"category" => "viewpoint"})])

    {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")

    assert has_element?(view, "#guide-list")
    refute has_element?(view, "#guide-empty")
    assert render(view) =~ "Tasca do Chico"
    assert render(view) =~ "Miradouro"
  end

  test "the view switcher moves between map, list and itinerary", %{conn: conn} do
    {user, poet} = guide_poet()
    seed_places(poet, [place("Tasca do Chico")])

    {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")
    assert has_element?(view, "#guide-list")

    view |> element("#guide-view-itinerary") |> render_click()
    assert has_element?(view, "#guide-itinerary")
    assert has_element?(view, "#guide-day-1")

    view |> element("#guide-view-map") |> render_click()
    assert has_element?(view, "#guide-map")
  end

  test "filter chips narrow the list and carry their counts", %{conn: conn} do
    {user, poet} = guide_poet()

    seed_places(poet, [
      place("Ramiro"),
      place("Fado ao Castelo", %{"category" => "event"}),
      place("Miradouro", %{"category" => "viewpoint"})
    ])

    {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")

    view |> element("#guide-filter-food") |> render_click()
    html = render(view)
    assert html =~ "Ramiro"
    refute html =~ "Fado ao Castelo"

    view |> element("#guide-filter-events") |> render_click()
    html = render(view)
    assert html =~ "Fado ao Castelo"
    refute html =~ "Ramiro"
  end

  test "the chosen view and filter survive in the URL", %{conn: conn} do
    {user, poet} = guide_poet()
    seed_places(poet, [place("Ramiro")])

    {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide?view=itinerary&filter=food")

    assert has_element?(view, "#guide-itinerary")
    assert has_element?(view, "#guide-filter-food.btn-primary")
  end

  test "a nonsense view or filter falls back instead of crashing", %{conn: conn} do
    {user, poet} = guide_poet()
    seed_places(poet, [place("Ramiro")])

    {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide?view=wat&filter=nope")

    assert has_element?(view, "#guide-list")
    assert has_element?(view, "#guide-filter-all.btn-primary")
  end

  # A bare "★★★★" beside a restaurant reads as a sourced review score. It is
  # the poet's own opinion and the UI has to say whose it is.
  test "a rating is always labelled as the poet's own pick", %{conn: conn} do
    {user, poet} = guide_poet()
    seed_places(poet, [place("Ramiro", %{"poet_rating" => 4})])

    {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")

    assert has_element?(view, "[data-testid=poet-pick]")
    # Escaped in the rendered HTML, hence &#39; rather than a bare apostrophe.
    assert render(view) =~ "#{poet.name}&#39;s pick"
  end

  test "a place with no rating shows no stars at all", %{conn: conn} do
    {user, poet} = guide_poet()
    seed_places(poet, [place("Ramiro")])

    {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")

    refute has_element?(view, "[data-testid=poet-pick]")
  end

  # Coordinates arrive asynchronously and are allowed to fail. A place with no
  # pin must still be a recommendation, and the map has to say how many it is
  # not showing.
  test "an unmapped place is still listed, and the map view says so", %{conn: conn} do
    {user, poet} = guide_poet()
    [saved] = seed_places(poet, [place("Nameless viewpoint", %{"category" => "viewpoint"})])
    {:ok, _} = Guide.mark_geocode_failed(saved)

    {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide?view=map")

    assert render(view) =~ "couldn&#39;t be put on the map"
    view |> element("#guide-view-list") |> render_click()
    assert render(view) =~ "Nameless viewpoint"
  end

  # A detail card left open beside a map that no longer shows its pin is a
  # small lie about what you are looking at.
  test "a selected place is dropped when the filter stops showing it", %{conn: conn} do
    {user, poet} = guide_poet()

    [ramiro, _fado] =
      seed_places(poet, [
        place("Ramiro"),
        place("Fado ao Castelo", %{"category" => "event"})
      ])

    {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide?view=map")

    render_hook(view, "select_place", %{"id" => ramiro.id})
    assert render(view) =~ "Ramiro"

    # Ramiro is a restaurant, so the events filter excludes it: the detail card
    # must go back to the placeholder rather than keep showing a place the map
    # no longer has a pin for.
    view |> element("#guide-filter-events") |> render_click()
    html = render(view)
    assert html =~ "Pick a pin"
    refute html =~ "Ramiro"
  end

  describe "the map is told when the data changes" do
    # The map div is phx-update="ignore" because Leaflet owns its DOM, so a
    # changed data-places attribute does NOT re-render it. Switching city used
    # to leave the previous stay's pins sitting on the map while the list and
    # itinerary updated correctly -- only the map lied.
    defp two_stays(user) do
      poet = poet_fixture(user)
      today = Date.utc_today()

      {:ok, _} = Poets.move_to(poet, %{lat: 38.72, lng: -9.13, place_name: "Lisbon, Portugal"})
      first = published_entry_fixture(poet, %{entry_date: today})
      {:ok, [lisbon]} = Guide.replace_places(first, [place("Tasca do Chico")])

      {:ok, _} = Poets.move_to(poet, %{lat: 48.2, lng: 16.37, place_name: "Vienna, Austria"})
      second = published_entry_fixture(poet, %{entry_date: Date.add(today, 1)})

      {:ok, [vienna]} =
        Guide.replace_places(second, [place("Cafe Museum", %{"category" => "cafe"})])

      for p <- [lisbon, vienna], do: {:ok, _} = Guide.update_geocode(p, %{lat: 1.0, lng: 2.0})

      {poet, lisbon, vienna}
    end

    test "switching city pushes the new pins to the map", %{conn: conn} do
      user = agent_user_fixture(%{onboarding_completed: true, sprite_url: nil})
      {poet, lisbon, _vienna} = two_stays(user)

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide?view=map")

      stay = Enum.find(Guide.list_stays(poet.id), &(&1.place_name == "Lisbon, Portugal"))
      view |> element("#guide-stay-#{stay.id}") |> render_click()

      assert_push_event(view, "map:update", %{places: [%{id: id, name: "Tasca do Chico"}]})
      assert id == lisbon.id
    end

    test "changing the filter pushes the narrowed pins to the map", %{conn: conn} do
      user = agent_user_fixture(%{onboarding_completed: true, sprite_url: nil})
      {_poet, _lisbon, _vienna} = two_stays(user)

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide?view=map")

      view |> element("#guide-filter-events") |> render_click()
      assert_push_event(view, "map:update", %{places: []})
    end
  end

  describe "events" do
    test "an event shows its dates and answers the Events filter", %{conn: conn} do
      {user, poet} = guide_poet()
      today = Date.utc_today()

      seed_places(poet, [
        place("Vermeer at Nakanoshima", %{
          "category" => "event",
          "starts_on" => Date.add(today, -2),
          "ends_on" => Date.add(today, 20)
        }),
        place("Cafe Museum", %{"category" => "cafe"})
      ])

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")

      assert has_element?(view, "[data-testid=event-dates]")

      view |> element("#guide-filter-events") |> render_click()
      html = render(view)
      assert html =~ "Vermeer at Nakanoshima"
      refute html =~ "Cafe Museum"
    end

    # The failure mode this guards is a reader travelling for a closed
    # exhibition. An event that is over stays visible -- the poet did write
    # about it -- but it must say so and it must not lead.
    test "an event that has ended is marked, and sinks below live ones", %{conn: conn} do
      {user, poet} = guide_poet()
      today = Date.utc_today()

      seed_places(poet, [
        place("Closed Show", %{"category" => "event", "ends_on" => Date.add(today, -10)}),
        place("Still Running", %{"category" => "event", "ends_on" => Date.add(today, 10)})
      ])

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide?filter=events")

      html = render(view)
      assert html =~ "ended"

      # Live event first, ended one after it.
      assert :binary.match(html, "Still Running") < :binary.match(html, "Closed Show")
    end

    test "a venue is never marked ended, however old the entry", %{conn: conn} do
      {user, poet} = guide_poet()
      seed_places(poet, [place("Cafe Museum", %{"category" => "cafe"})])

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")

      refute has_element?(view, "[data-testid=event-dates]")
      refute render(view) =~ "ended"
    end
  end

  test "a draft entry's places never appear", %{conn: conn} do
    {user, poet} = guide_poet()
    draft = entry_fixture(poet)
    {:ok, _} = Guide.replace_places(draft, [place("Secret Bar")])

    {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")

    assert has_element?(view, "#guide-empty")
    refute render(view) =~ "Secret Bar"
  end

  test "one poet's guide never shows another's places", %{conn: conn} do
    {user, _poet} = guide_poet()
    {_other_user, other_poet} = guide_poet()
    seed_places(other_poet, [place("Not yours")])

    {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")

    refute render(view) =~ "Not yours"
  end

  test "a place logged on two days of a stay is listed once, as first logged", %{conn: conn} do
    {user, poet} = guide_poet()

    seed_places(poet, [place("Dylan's Cafe", %{"category" => "cafe"})],
      entry_date: ~D[2026-09-15]
    )

    seed_places(poet, [place("Dylan's Café", %{"category" => "cafe"})],
      entry_date: ~D[2026-09-16]
    )

    {:ok, view, html} = live(signed_in(conn, user), ~p"/guide?view=itinerary")
    assert html =~ "Dylan&#39;s Cafe"
    refute html =~ "Dylan&#39;s Café"
    assert has_element?(view, "#guide-filter-food", "1")
  end

  describe "topics" do
    alias TravelingPoet.Topics

    # An excursion into `topic` on `date`, published, with its finds.
    defp excursion(poet, topic, date, venue, finds) do
      entry = published_entry_fixture(poet, %{entry_date: date, title: "Off the road"})
      x = excursion_fixture(poet, topic, entry)
      {:ok, x} = Topics.set_destination(x, %{destination_name: venue})

      for {name, kind} <- finds,
          do: find_fixture(poet, entry, %{name: name, kind: kind, poet_rating: 4})

      x
    end

    defp with_two_excursions(poet) do
      topic = topic_fixture(poet, %{label: "Embodied minds"})

      first =
        excursion(poet, topic, ~D[2026-09-10], "ECogS 2026", [
          {"Shanahan keynote", "talk"},
          {"Robot kit", "product"}
        ])

      second =
        excursion(poet, topic, ~D[2026-09-14], "Machine Consciousness 0001", [
          {"Froese reflection", "session"}
        ])

      {topic, first, second}
    end

    test "places stay the default; a topic is one tap away with its excursion count",
         %{conn: conn} do
      {user, poet} = guide_poet()
      seed_places(poet, [place("Tasca do Chico")])
      {topic, _, _} = with_two_excursions(poet)

      {:ok, view, html} = live(signed_in(conn, user), ~p"/guide")
      assert has_element?(view, "#guide-journeys")
      assert has_element?(view, "#guide-journey-places.btn-neutral")
      assert has_element?(view, "#guide-journey-topic-#{topic.id}", "Embodied minds")
      assert html =~ "Tasca do Chico"
      refute html =~ "Shanahan keynote"

      view |> element("#guide-journey-topic-#{topic.id}") |> render_click()

      assert_patch(
        view,
        ~p"/guide?#{[filter: "all", stay: poet_stay(poet), topic: topic.id, view: "list"]}"
      )

      html = render(view)
      assert html =~ "What #{poet.name} brought back from excursions into Embodied minds"
      assert html =~ "Shanahan keynote"
      assert html =~ "Froese reflection"
      refute html =~ "Tasca do Chico"
      # finds are links, not addresses: no map for a topic
      refute has_element?(view, "#guide-view-map")
      assert has_element?(view, "#guide-filter-ideas", "Talks and papers")

      view |> element("#guide-journey-places") |> render_click()
      assert render(view) =~ "Tasca do Chico"
    end

    test "destination pills and kind chips narrow the finds", %{conn: conn} do
      {user, poet} = guide_poet()
      {topic, first, _second} = with_two_excursions(poet)

      # a topic opens on its route; this is about the lists
      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide?topic=#{topic.id}&view=list")
      assert has_element?(view, "#guide-destination-all.btn-secondary")
      assert has_element?(view, "#guide-destination-#{first.id}", "ECogS 2026")

      view |> element("#guide-destination-#{first.id}") |> render_click()
      html = render(view)
      assert html =~ "Shanahan keynote"
      refute html =~ "Froese reflection"

      view |> element("#guide-filter-things") |> render_click()
      html = render(view)
      assert html =~ "Robot kit"
      refute html =~ "Shanahan keynote"

      view |> element("#guide-filter-happenings") |> render_click()
      assert has_element?(view, "#guide-finds-empty")
    end

    test "the itinerary numbers the excursions and links back to each entry", %{conn: conn} do
      {user, poet} = guide_poet()
      {topic, first, second} = with_two_excursions(poet)

      {:ok, view, html} = live(signed_in(conn, user), ~p"/guide?topic=#{topic.id}&view=itinerary")
      assert has_element?(view, "#guide-excursion-#{first.id}", "Excursion 1 into Embodied minds")

      assert has_element?(
               view,
               "#guide-excursion-#{second.id}",
               "Excursion 2 into Embodied minds"
             )

      assert html =~ ~s|href="/journal/2026-09-10?spread=finds"|

      # a filter that empties one excursion keeps its number
      view |> element("#guide-filter-things") |> render_click()

      assert has_element?(
               view,
               "#guide-excursion-#{second.id}",
               "Excursion 2 into Embodied minds"
             )

      assert has_element?(view, "#guide-excursion-#{second.id}", "Nothing under this filter.")
    end

    test "a topic has no map: the route drawing takes its place", %{conn: conn} do
      {user, poet} = guide_poet()
      seed_places(poet, [place("Tasca do Chico")])
      {topic, first, second} = with_two_excursions(poet)

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide?view=map")
      view |> element("#guide-journey-topic-#{topic.id}") |> render_click()
      html = render(view)
      refute has_element?(view, "#guide-map")
      assert html =~ "route-svg"
      # the whole journey: the topic, both destinations, and the finds hanging off them
      assert html =~ "Embodied minds"
      assert html =~ "ECogS 2026"
      assert html =~ "Machine Consciousness 0001"
      assert html =~ "Shanahan keynote"
      assert html =~ "Froese reflection"
      assert has_element?(view, "#guide-view-route.btn-primary")
      refute has_element?(view, "#guide-view-map")

      # the drawing stays whole when a destination or a chip narrows the lists
      view |> element("#guide-destination-#{first.id}") |> render_click()
      assert render(view) =~ "Froese reflection"
      assert second.id > 0

      {:ok, _view, html} = live(signed_in(conn, user), ~p"/guide?topic=#{topic.id}&view=map")
      assert html =~ "route-svg"
    end

    test "no row at all without a topic that has a published excursion", %{conn: conn} do
      {user, poet} = guide_poet()
      seed_places(poet, [place("Tasca do Chico")])
      topic = topic_fixture(poet, %{label: "Kit airplanes"})

      # a draft excursion does not count
      draft = entry_fixture(poet, %{entry_date: ~D[2026-09-12]})
      excursion_fixture(poet, topic, draft)
      find_fixture(poet, draft, %{name: "Not yet out"})

      {:ok, view, html} = live(signed_in(conn, user), ~p"/guide?topic=#{topic.id}")
      refute has_element?(view, "#guide-journeys")
      refute html =~ "Not yet out"
      assert html =~ "Tasca do Chico"
    end

    test "a poet with excursions and no places yet can still reach them", %{conn: conn} do
      {user, poet} = guide_poet()
      {topic, _, _} = with_two_excursions(poet)

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")
      assert has_element?(view, "#guide-empty")
      assert has_element?(view, "#guide-journey-topic-#{topic.id}")
    end
  end

  defp poet_stay(poet) do
    case TravelingPoet.Poets.current_path_point(poet.id) do
      nil -> nil
      point -> point.id
    end
  end

  test "a user with no poet is sent to onboarding", %{conn: conn} do
    user = user_fixture(%{onboarding_completed: true})

    assert {:error, {:live_redirect, %{to: "/onboarding"}}} =
             live(signed_in(conn, user), ~p"/guide")
  end

  # card-121: "would love to be able to say or click, show me more - I only
  # got 2 recommendations". The press runs one poet turn off the page.
  describe "more places" do
    # Reports the call, then waits for the test to let the poet "answer", so
    # the page's pending state can be seen with the turn still out.
    defmodule FakeSession do
      def run(user, note, opts) do
        send(:more_places_test, {:session_run, self(), user.id, note, opts})

        receive do
          :answer -> {:ok, "Three more, all within a walk of the bridge.\nMore tomorrow."}
        after
          5000 -> {:error, :no_answer}
        end
      end
    end

    setup do
      Process.register(self(), :more_places_test)
      Application.put_env(:traveling_poet, :agent_session, FakeSession)
      on_exit(fn -> Application.delete_env(:traveling_poet, :agent_session) end)
      :ok
    end

    # Gated like a chat turn, so the poet needs credits to be asked.
    defp funded_guide_poet do
      user = agent_user_fixture(%{onboarding_completed: true, sprite_url: nil, credits: 10})
      poet = poet_fixture(user)
      {:ok, _} = Poets.move_to(poet, %{lat: 38.72, lng: -9.13, place_name: "Lisbon, Portugal"})
      {user, poet}
    end

    test "the owner asks, the poet is briefed on the stop and the page, and the reply lands",
         %{conn: conn} do
      {user, poet} = funded_guide_poet()
      seed_places(poet, [place("Tasca do Chico"), place("Miradouro")], entry_date: ~D[2026-10-14])

      {:ok, view, html} = live(signed_in(conn, user), ~p"/guide")
      assert html =~ ~s(id="guide-more-places")
      assert html =~ "More places"

      html = view |> element("#guide-more-places") |> render_click()
      assert html =~ "Asking #{poet.name}"
      assert html =~ ~r/id="guide-more-places"[^>]*disabled/

      assert_receive {:session_run, turn, user_id, note, opts}, 2000
      assert user_id == user.id
      assert opts[:channel] == "system"
      assert note =~ "Lisbon, Portugal"
      assert note =~ "page of 2026-10-14"
      assert note =~ "more than the 2 you have logged"
      assert note =~ "journal_put_places"
      assert TravelingPoet.Usage.today_count(user.id, "chat_turn") == 1

      # A second press while the turn is out does nothing: the button is
      # disabled, and the event itself is ignored too.
      render_click(view, "more_places", %{})
      refute_receive {:session_run, _, _, _, _}, 200

      # The poet answers: the page gets its first line, and the button is back.
      send(turn, :answer)
      Process.sleep(150)
      html = render(view)
      assert html =~ "#{poet.name}: Three more, all within a walk of the bridge."
      refute html =~ "More tomorrow"
      refute html =~ "Asking #{poet.name}"

      # And it can be asked again.
      view |> element("#guide-more-places") |> render_click()
      assert_receive {:session_run, turn, _, _, _}, 2000
      send(turn, :answer)
    end

    test "a busy poet, or a stop without a page, is said instead of asked", %{conn: conn} do
      {user, poet} = funded_guide_poet()
      seed_places(poet, [place("Tasca do Chico")])
      TravelingPoet.Usage.record(user.id, "daily_run_attempt")

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")
      html = view |> element("#guide-more-places") |> render_click()
      assert html =~ "#{poet.name} is in the middle of something"
      refute_receive {:session_run, _, _, _, _}, 200
    end

    test "there is no button on the Saved view or on a public guide", %{conn: conn} do
      {user, poet} = funded_guide_poet()
      seed_places(poet, [place("Tasca do Chico")])
      {:ok, _} = Poets.update_poet(poet, %{is_public: true})

      {:ok, _view, html} = live(signed_in(conn, user), ~p"/guide?saved=1")
      refute html =~ ~s(id="guide-more-places")

      {:ok, _view, html} = live(build_conn(), ~p"/p/#{poet.slug}/guide")
      refute html =~ ~s(id="guide-more-places")
    end
  end

  # card-102: a reader with a route for a real trip said the guide and the
  # journal "don't help her understand what she should visit and do in every
  # city". My trip is the guide turned to her route: ready days per stop.
  describe "my trip" do
    defp trip_poet do
      user = agent_user_fixture(%{onboarding_completed: true, sprite_url: nil})
      poet = poet_fixture(user, %{settings: %{"mode" => "scout"}})
      {:ok, _} = Poets.move_to(poet, %{lat: 38.72, lng: -9.13, place_name: "Lisbon, Portugal"})
      poet = Poets.get_poet!(poet.id)

      [{:ok, lisbon}, {:ok, porto}] =
        Poets.start_itinerary(poet, [
          %{place_name: "Lisbon, Portugal", lat: 38.72, lng: -9.13},
          %{place_name: "Porto, Portugal", lat: 41.15, lng: -8.61}
        ])

      {user, poet, lisbon, porto}
    end

    defp lisbon_places(poet) do
      seed_places(poet, [
        place("Tasca do Chico", %{"poet_rating" => 5, "hours" => "Daily 19:00–02:00"}),
        place("Time Out Market", %{"poet_rating" => 4, "hours" => "Lunch"}),
        place("Castelo", %{"category" => "landmark", "poet_rating" => 5}),
        place("Gulbenkian", %{"category" => "attraction", "poet_rating" => 4})
      ])
    end

    # Opening the guide is the signal that this reader wants its places
    # drawn (Guide.PlaceDrawings); a public reader's visit says nothing.
    test "opening their own guide is remembered", %{conn: conn} do
      {user, poet, _lisbon, _porto} = trip_poet()
      lisbon_places(poet)
      assert is_nil(user.guide_seen_at)

      {:ok, _view, _html} = live(signed_in(conn, user), ~p"/guide")

      assert TravelingPoet.Repo.reload!(user).guide_seen_at
    end

    test "a place logged on two days shows the drawing either log has", %{conn: conn} do
      {user, poet, _lisbon, _porto} = trip_poet()

      seed_places(poet, [place("Castelo", %{"category" => "landmark", "poet_rating" => 5})],
        entry_date: Date.add(Date.utc_today(), -1)
      )

      [again] = seed_places(poet, [place("Castelo", %{"category" => "landmark"})])
      media = media_fixture(poet)
      {:ok, _} = Guide.attach_media(again, media.id)

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")

      assert has_element?(view, ~s|#trip-slot-1-morning img[src="/media/#{media.id}"]|)
    end

    test "a route owner's guide opens on the stop the poet is at, as a ready day", %{conn: conn} do
      {user, poet, lisbon, porto} = trip_poet()
      lisbon_places(poet)

      {:ok, view, html} = live(signed_in(conn, user), ~p"/guide")

      assert html =~ ~s(id="guide-journey-trip")
      assert has_element?(view, "#trip-stop-#{lisbon.id}[aria-pressed=true]")
      assert has_element?(view, "#trip-stop-#{porto.id}[aria-pressed=false]")
      assert has_element?(view, "#trip-slot-1-morning", "Castelo")
      assert has_element?(view, "#trip-slot-1-midday", "Time Out Market")
      assert has_element?(view, "#trip-slot-1-evening", "Tasca do Chico")
      refute has_element?(view, "#trip-day-2")
      # The places list, its filters and More places belong to the other tab.
      refute has_element?(view, "#guide-filters")
      refute has_element?(view, "#guide-more-places")

      # Two days use what is left, and say when the places have run out.
      html = view |> element("#trip-days-3") |> render_click()
      assert has_element?(view, "#trip-slot-2-morning", "Gulbenkian")
      refute has_element?(view, "#trip-day-3")
      assert html =~ ~s(id="trip-short")
    end

    test "a stop the poet has not reached says so instead of showing an empty plan",
         %{conn: conn} do
      {user, poet, _lisbon, porto} = trip_poet()
      lisbon_places(poet)

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")
      html = view |> element("#trip-stop-#{porto.id}") |> render_click()

      assert html =~ ~s(id="trip-waiting")
      assert html =~ "It is the next stop"
      refute html =~ ~s(id="trip-days")
    end

    test "Not for me swaps the slot, and the place can be brought back", %{conn: conn} do
      {user, poet, _lisbon, _porto} = trip_poet()
      places = lisbon_places(poet)
      castelo = Enum.find(places, &(&1.name == "Castelo"))

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")
      view |> element("#trip-swap-#{castelo.id}") |> render_click()

      assert has_element?(view, "#trip-slot-1-morning", "Gulbenkian")
      refute has_element?(view, "#trip-days", "Castelo")

      view |> element("#trip-more") |> render_click()
      assert has_element?(view, "#trip-passed", "Castelo")

      view |> element("#pass-place-#{castelo.id}") |> render_click()
      view |> element("#trip-back") |> render_click()
      assert has_element?(view, "#trip-slot-1-morning", "Castelo")
    end

    test "the full list marks what is planned and puts a place into the days", %{conn: conn} do
      {user, poet, _lisbon, _porto} = trip_poet()
      places = lisbon_places(poet)
      castelo = Enum.find(places, &(&1.name == "Castelo"))
      gulbenkian = Enum.find(places, &(&1.name == "Gulbenkian"))

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide?way=note")

      assert has_element?(view, "#trip-note-one", "Castelo")
      assert has_element?(view, "#trip-in-#{castelo.id}", "Morning")
      assert has_element?(view, "#trip-note-eat", "Tasca do Chico")
      refute has_element?(view, "#trip-in-#{gulbenkian.id}")

      view |> element("#trip-put-#{gulbenkian.id}") |> render_click()
      assert has_element?(view, "#trip-in-#{gulbenkian.id}", "Morning")
      refute has_element?(view, "#trip-in-#{castelo.id}")

      view |> element("#trip-back") |> render_click()
      assert has_element?(view, "#trip-slot-1-morning", "Gulbenkian")
    end

    test "Places is one tap away, and stays picked", %{conn: conn} do
      {user, poet, _lisbon, _porto} = trip_poet()
      lisbon_places(poet)

      {:ok, view, _html} = live(signed_in(conn, user), ~p"/guide")
      html = view |> element("#guide-journey-places") |> render_click()

      refute html =~ ~s(id="guide-trip")
      assert html =~ ~s(id="guide-filters")
      assert html =~ "Castelo"

      # A filter keeps the reader in Places: the URL carries the choice.
      html = view |> element("#guide-filter-food") |> render_click()
      refute html =~ ~s(id="guide-trip")

      html = view |> element("#guide-journey-trip") |> render_click()
      assert html =~ ~s(id="guide-trip")
    end

    test "no route, no tab; and a public guide never shows the owner's plan", %{conn: conn} do
      {user, poet} = guide_poet()
      seed_places(poet, [place("Tasca do Chico")])

      {:ok, _view, html} = live(signed_in(conn, user), ~p"/guide")
      refute html =~ ~s(id="guide-journey-trip")
      refute html =~ ~s(id="guide-trip")

      {_user, scout, _lisbon, _porto} = trip_poet()
      lisbon_places(scout)
      {:ok, _} = Poets.update_poet(scout, %{is_public: true})

      {:ok, _view, html} = live(build_conn(), ~p"/p/#{scout.slug}/guide")
      refute html =~ ~s(id="guide-trip")
      refute html =~ ~s(id="guide-journey-trip")
      assert html =~ "Castelo"
    end
  end
end
