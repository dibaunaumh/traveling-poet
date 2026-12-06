defmodule TravelingPoet.Guide.PlaceDrawings do
  @moduledoc """
  A drawing for every place on a reader's route.

  A reader planning a real trip opened My trip (`Guide.TripPlan`) and found
  her first stop's eighteen places without a single picture: the travel
  skill has the poet draw its one best place a day, optional and last. A
  list of names does not tell her what a place is like.

  So the poet draws the rest in a turn of its own, off the daily run, the
  way `NearHome` looks near home: one headless turn in its own short
  session, with an app note that lists the places and what to do. It runs
  after a published page and when the reader opens their guide, which is
  also how the places logged before this existed get their drawings.

  Only for a reader who will see them. The turn runs when the poet has a
  route, and the reader opened their own guide in the last
  14 days (`users.guide_seen_at`): a reader who never looks at the guide,
  or stopped coming, costs nothing, and picks up again on their next visit.

  What bounds the spend is the app, not the note: a place's drawing has its
  own daily count (`place_drawing`, 8 a day), a turn lists at most as many
  places as that count has left, there are at most two turns a day, and a
  place is asked for once (`places.drawing_tried_at`), drawn or not, so one
  with no photo to draw from does not come back every day. The drawings
  themselves go through `generate_illustration` as always: real sources or
  no drawing.
  """

  require Logger

  import Ecto.Query

  alias TravelingPoet.{Credits, Guide, Markers, Poets, Repo, Usage}
  alias TravelingPoet.Accounts.User
  alias TravelingPoet.Guide.{Place, TripPlan}
  alias TravelingPoet.Usage.UsageEvent

  @active_days 14
  @per_turn 8
  @seen_debounce_seconds 3600
  @reply_timeout_ms 10 * 60 * 1000
  @attempt_kind "place_drawings_attempt"
  @drawing_kind "place_drawing"

  def active_days, do: @active_days

  @doc """
  The owner opened their own guide: remembers it, and has the poet catch up
  on the route's undrawn places when there are any. Returns the user.
  """
  def guide_opened(%User{} = user, poet, now \\ DateTime.utc_now()) do
    user = touch_seen(user, now)

    if enabled?() do
      case request(user, poet) do
        {:ok, places} -> Logger.info("PlaceDrawings: poet #{poet.id} draws #{length(places)}")
        {:error, _reason} -> :ok
      end
    end

    user
  end

  @doc """
  Called once a daily page is published: the day's new places get their
  drawings while the page is being read. `after_run: true` because the run
  that makes the sprite look busy is the one that just finished; a Near you
  turn started a moment ago is still respected.
  """
  def after_publish(%User{} = user, poet) do
    if enabled?() do
      case request(user, poet, after_run: true) do
        {:ok, places} -> Logger.info("PlaceDrawings: poet #{poet.id} draws #{length(places)}")
        {:error, reason} -> Logger.info("PlaceDrawings: poet #{poet.id} not asked: #{reason}")
      end
    end

    :ok
  end

  defp enabled?, do: Application.get_env(:traveling_poet, :place_drawings_enabled, true)

  defp touch_seen(%User{} = user, now) do
    now = DateTime.truncate(now, :second)

    if user.guide_seen_at && DateTime.diff(now, user.guide_seen_at) < @seen_debounce_seconds do
      user
    else
      from(u in User, where: u.id == ^user.id) |> Repo.update_all(set: [guide_seen_at: now])
      %{user | guide_seen_at: now}
    end
  end

  @doc "Whether the reader looked at their guide recently enough to be drawn for."
  def wanted?(%User{guide_seen_at: nil}, _now), do: false

  def wanted?(%User{guide_seen_at: at}, now),
    do: DateTime.diff(now, at, :second) < @active_days * 86_400

  @doc """
  The route's places still to draw, the stop the poet is at first, then by
  the poet's rating: what My trip shows first gets its picture first. A
  place counts once however often it was logged, and not at all when any
  log of it has a drawing or was already asked for.
  """
  def pending(poet) do
    case Poets.route_stops(poet) do
      [] ->
        []

      stops ->
        by_stop = TripPlan.stays_by_stop(stops, Poets.list_path_points(poet.id))
        current = Poets.current_path_point(poet.id)
        here = fn stay_id -> current != nil and stay_id == current.id end
        stay_ids = by_stop |> Map.values() |> List.flatten() |> MapSet.new(& &1.id)

        poet.id
        |> Guide.list_places()
        |> Enum.filter(&MapSet.member?(stay_ids, &1.path_point_id))
        |> TripPlan.candidates()
        |> Enum.group_by(&TripPlan.key/1)
        |> Map.values()
        |> Enum.reject(fn logs -> Enum.any?(logs, &(&1.media_id || &1.drawing_tried_at)) end)
        |> Enum.map(fn logs -> Enum.max_by(logs, & &1.entry_date, Date) end)
        |> Enum.sort_by(&{not here.(&1.path_point_id), -(&1.poet_rating || 0), &1.id})
    end
  end

  @doc """
  Has the poet draw the route's undrawn places, in a turn of its own.
  Returns `{:ok, places}` (the ones it was asked for) or `{:error, reason}`,
  reason one of `:not_wanted`, `:nothing`, `:credits`, `:cap`, `:busy`.
  Options: `:after_run`, `:reply_to` (a pid told `{:place_drawings, result}`
  when the turn ends).
  """
  def request(%User{} = user, poet, opts \\ []) do
    now = DateTime.utc_now()

    with :ok <- gate(user, poet, now, Keyword.get(opts, :after_run, false)),
         [_ | _] = places <- poet |> pending() |> Enum.take(room(user)) do
      # The cap and the busy window both read this row: it must be written.
      {:ok, _} = Usage.record(user.id, @attempt_kind, %{metadata: %{"places" => length(places)}})
      mark_tried(places, now)
      note = note(places)
      session = Application.get_env(:traveling_poet, :agent_session, TravelingPoet.AgentSession)
      reply_to = Keyword.get(opts, :reply_to)

      Task.start(fn ->
        # Nothing of this turn belongs in the chat: the reader asked for
        # nothing, and the drawings speak for themselves in the guide.
        result =
          session.run(user, note,
            channel: "system",
            persist: false,
            reply_timeout_ms: @reply_timeout_ms,
            session_key: session_key(now)
          )

        case result do
          {:ok, _} -> :ok
          other -> Logger.warning("PlaceDrawings: poet #{poet.id}: #{inspect(other, limit: 200)}")
        end

        # An open guide shows the drawings without a reload.
        Phoenix.PubSub.broadcast(
          TravelingPoet.PubSub,
          "poet:#{poet.id}",
          {:place_drawings, poet.id}
        )

        if reply_to, do: send(reply_to, {:place_drawings, result})
      end)

      {:ok, places}
    else
      [] -> {:error, :nothing}
      {:error, reason} -> {:error, reason}
    end
  end

  defp gate(user, poet, now, after_run?) do
    cond do
      not wanted?(user, now) -> {:error, :not_wanted}
      Credits.exhausted?(user, poet) -> {:error, :credits}
      not Usage.within_budget?(user, @attempt_kind) -> {:error, :cap}
      not Usage.within_budget?(user, @drawing_kind) -> {:error, :cap}
      busy?(user, now, after_run?) -> {:error, :busy}
      true -> :ok
    end
  end

  # After a run, the run's own attempt row is what `Delivery.busy?/3` would
  # see; what still counts is a turn started since (Near you follows a
  # published page too) and one of our own.
  defp busy?(user, now, false), do: Markers.Delivery.busy?(user.id, now)

  defp busy?(user, now, true) do
    cutoff = DateTime.add(now, -15, :minute)

    UsageEvent
    |> where(user_id: ^user.id)
    |> where([e], e.kind in ["near_home", ^@attempt_kind] and e.occurred_at >= ^cutoff)
    |> Repo.exists?()
  end

  # How many drawings today's count still allows, at most a turn's worth.
  defp room(%User{quota_exempt: true}), do: @per_turn

  defp room(user) do
    cap = Application.get_env(:traveling_poet, :daily_place_drawings_cap, 8)
    (cap - Usage.today_count(user.id, @drawing_kind)) |> min(@per_turn) |> max(0)
  end

  defp mark_tried(places, now) do
    ids = Enum.map(places, & &1.id)
    at = DateTime.truncate(now, :second)
    from(p in Place, where: p.id in ^ids) |> Repo.update_all(set: [drawing_tried_at: at])
  end

  @doc "The session the turn runs in: its own, like a Near you turn."
  def session_key(%DateTime{} = now) do
    day = now |> DateTime.to_date() |> Date.to_iso8601(:basic)
    "agent:main:place-drawings-#{day}-#{System.unique_integer([:positive])}"
  end

  @doc "What the poet is sent: an app note listing the places to draw."
  def note(places) do
    lines =
      Enum.map_join(places, "\n", fn p ->
        where =
          [p.address, p.lat && p.lng && "lat #{p.lat}, lng #{p.lng}", p.source_url]
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.join(" | ")

        "- place_id #{p.id}: #{p.name} (#{p.category})" <>
          if(where == "", do: "", else: " | " <> where)
      end)

    "[From the app: your companion is using your trip guide to plan a real trip and wants " <>
      "to see what each place looks like. Draw these #{length(places)} places from your " <>
      "guide, one small drawing each, in your consistent style (IDENTITY.md). For each " <>
      "place: (1) find real photos of that exact place with find_reference_photos (its " <>
      "name and city, or its lat/lng), or with web_search when that finds nothing; (2) " <>
      "call generate_illustration with the place's place_id, a prompt that describes what " <>
      "the photos show, alt_text, and the photos you drew from as sources. Do not send " <>
      "entry_date or kind. Go down the list in order. If you find no photo of a place, " <>
      "skip it: never draw a place from imagination, and never reuse another place's " <>
      "photos. If a call answers that the daily quota is reached, stop there. Do not " <>
      "write or change any journal page, do not log places, do not travel, and do not " <>
      "message your companion. When you are done, reply with one line: how many you drew.]\n" <>
      lines
  end
end
