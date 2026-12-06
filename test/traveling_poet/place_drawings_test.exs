defmodule TravelingPoet.PlaceDrawingsTest do
  use TravelingPoet.DataCase, async: false

  import TravelingPoet.Fixtures

  alias TravelingPoet.{Guide, Poets, Repo, Usage}
  alias TravelingPoet.Guide.PlaceDrawings

  # Reports the call to the test and answers as a poet that drew.
  defmodule FakeSession do
    def run(user, note, opts) do
      # The turn runs in a task that can outlive the test that started it.
      if pid = Process.whereis(:place_drawings_test),
        do: send(pid, {:session_run, user.id, note, opts})

      {:ok, "Drew 3."}
    end
  end

  setup do
    Process.register(self(), :place_drawings_test)
    Application.put_env(:traveling_poet, :agent_session, FakeSession)
    on_exit(fn -> Application.delete_env(:traveling_poet, :agent_session) end)
    :ok
  end

  defp place(name, extra \\ %{}),
    do: Map.merge(%{"name" => name, "category" => "restaurant"}, extra)

  # A scout on a two-stop route, standing at the first stop.
  defp route_poet(user_attrs \\ %{}) do
    user =
      agent_user_fixture(
        Map.merge(%{onboarding_completed: true, sprite_url: nil, credits: 10}, user_attrs)
      )

    poet = poet_fixture(user, %{settings: %{"mode" => "scout"}})
    {:ok, _} = Poets.move_to(poet, %{lat: 38.72, lng: -9.13, place_name: "Lisbon, Portugal"})
    poet = Poets.get_poet!(poet.id)

    Poets.start_itinerary(poet, [
      %{place_name: "Lisbon, Portugal", lat: 38.72, lng: -9.13},
      %{place_name: "Porto, Portugal", lat: 41.15, lng: -8.61}
    ])

    {user, poet}
  end

  defp seed(poet, places, date \\ Date.utc_today()) do
    entry = published_entry_fixture(poet, %{entry_date: date})
    {:ok, saved} = Guide.replace_places(entry, places)
    {entry, saved}
  end

  defp lisbon(poet) do
    seed(poet, [
      place("Tasca do Chico", %{"poet_rating" => 4}),
      place("Castelo", %{"category" => "landmark", "poet_rating" => 5}),
      place("Gulbenkian", %{"category" => "attraction", "poet_rating" => 3})
    ])
  end

  defp seen(user, days_ago \\ 0) do
    at = DateTime.utc_now() |> DateTime.add(-days_ago, :day) |> DateTime.truncate(:second)
    user |> Ecto.Changeset.change(guide_seen_at: at) |> Repo.update!()
  end

  defp names(places), do: Enum.map(places, & &1.name)

  describe "who is drawn for" do
    test "a reader who never opened their guide costs nothing" do
      {user, poet} = route_poet()
      lisbon(poet)

      assert PlaceDrawings.request(user, poet) == {:error, :not_wanted}
      refute_received {:session_run, _, _, _}
      assert Usage.today_count(user.id, "place_drawings_attempt") == 0
    end

    test "nor one who stopped coming two weeks ago" do
      {user, poet} = route_poet()
      lisbon(poet)

      assert PlaceDrawings.request(seen(user, 15), poet) == {:error, :not_wanted}
      assert {:ok, _} = PlaceDrawings.request(seen(user, 13), poet)
    end

    test "a poet with no route has nothing to draw" do
      user = agent_user_fixture(%{onboarding_completed: true, sprite_url: nil, credits: 10})
      poet = poet_fixture(user)
      {:ok, _} = Poets.move_to(poet, %{lat: 38.72, lng: -9.13, place_name: "Lisbon, Portugal"})
      seed(poet, [place("Tasca do Chico")])

      assert PlaceDrawings.request(seen(user), Poets.get_poet!(poet.id)) == {:error, :nothing}
    end

    test "opening the guide is remembered, and starts the catch-up" do
      Application.put_env(:traveling_poet, :place_drawings_enabled, true)
      on_exit(fn -> Application.put_env(:traveling_poet, :place_drawings_enabled, false) end)

      {user, poet} = route_poet()
      lisbon(poet)

      user = PlaceDrawings.guide_opened(user, poet)

      assert user.guide_seen_at
      assert Repo.reload!(user).guide_seen_at
      assert_receive {:session_run, _, note, _}
      assert note =~ "Castelo"
    end
  end

  describe "the turn" do
    test "lists the undrawn places best first, in a quiet session of its own" do
      {user, poet} = route_poet()
      {_entry, saved} = lisbon(poet)
      user = seen(user)

      assert {:ok, places} = PlaceDrawings.request(user, poet)
      assert names(places) == ["Castelo", "Tasca do Chico", "Gulbenkian"]

      assert_receive {:session_run, uid, note, opts}
      assert uid == user.id
      assert opts[:persist] == false
      assert opts[:session_key] =~ "agent:main:place-drawings-"

      for p <- saved, do: assert(note =~ "place_id #{p.id}: #{p.name}")
      assert note =~ "generate_illustration"
      assert note =~ "never draw a place from imagination"
    end

    test "a place is asked for once, drawn or not, and a re-put does not bring it back" do
      {user, poet} = route_poet()
      {entry, _} = lisbon(poet)
      user = seen(user)

      assert {:ok, [_, _, _]} = PlaceDrawings.request(user, poet)
      assert PlaceDrawings.pending(poet) == []

      # The poet re-sends the day's list with one new place.
      {:ok, _} =
        Guide.replace_places(entry, [
          place("Tasca do Chico"),
          place("Castelo", %{"category" => "landmark"}),
          place("Gulbenkian", %{"category" => "attraction"}),
          place("Miradouro", %{"category" => "viewpoint"})
        ])

      assert names(PlaceDrawings.pending(poet)) == ["Miradouro"]
    end

    test "a place with a drawing is left alone, under any day it was logged" do
      {user, poet} = route_poet()
      {_entry, saved} = lisbon(poet)
      castelo = Enum.find(saved, &(&1.name == "Castelo"))
      {:ok, _} = Guide.attach_media(castelo, media_fixture(poet).id)
      seed(poet, [place("Castelo", %{"category" => "landmark"})], Date.add(Date.utc_today(), -1))

      assert {:ok, places} = PlaceDrawings.request(seen(user), poet)
      assert names(places) == ["Tasca do Chico", "Gulbenkian"]
    end

    test "dishes and people are not drawn" do
      {user, poet} = route_poet()
      seed(poet, [place("Pastel de nata", %{"kind" => "dish"}), place("Castelo")])

      assert {:ok, places} = PlaceDrawings.request(seen(user), poet)
      assert names(places) == ["Castelo"]
    end
  end

  describe "what bounds it" do
    test "a turn lists no more places than the day's count of drawings has left" do
      {user, poet} = route_poet()
      seed(poet, for(n <- 1..10, do: place("Place #{n}", %{"poet_rating" => 5})))
      user = seen(user)
      for _ <- 1..5, do: Usage.record(user.id, "place_drawing")

      assert {:ok, places} = PlaceDrawings.request(user, poet)
      assert length(places) == 3
      # The rest wait for another day.
      assert length(PlaceDrawings.pending(poet)) == 7
    end

    test "a full day's count, or a second turn within minutes, is refused" do
      {user, poet} = route_poet()
      seed(poet, for(n <- 1..10, do: place("Place #{n}")))
      user = seen(user)

      assert {:ok, _} = PlaceDrawings.request(user, poet)
      assert PlaceDrawings.request(user, poet) == {:error, :busy}

      for _ <- 1..8, do: Usage.record(user.id, "place_drawing")
      assert PlaceDrawings.request(user, poet, after_run: true) in [error: :busy, error: :cap]
    end

    test "after a run, the run itself is not what keeps the poet busy" do
      {user, poet} = route_poet()
      lisbon(poet)
      user = seen(user)
      Usage.record(user.id, "daily_run_attempt")

      assert PlaceDrawings.request(user, poet) == {:error, :busy}
      assert {:ok, _} = PlaceDrawings.request(user, poet, after_run: true)
    end

    test "a Near you turn started after the page is respected" do
      {user, poet} = route_poet()
      lisbon(poet)
      user = seen(user)
      Usage.record(user.id, "near_home")

      assert PlaceDrawings.request(user, poet, after_run: true) == {:error, :busy}
    end

    test "a poet out of credits is not asked" do
      {user, poet} = route_poet(%{credits: 0})
      lisbon(poet)

      assert PlaceDrawings.request(seen(user), poet) == {:error, :credits}
    end
  end
end
