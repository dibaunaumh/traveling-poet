defmodule TravelingPoetWeb.Api.JournalApiController do
  use TravelingPoetWeb, :controller

  require Logger

  alias TravelingPoet.DeadLinks
  alias TravelingPoet.Spaces.Ingest
  alias TravelingPoet.{Guide, Journal, LinkCheck, Markers, Poets, Preferences, Topics}
  alias TravelingPoet.Markers.Guard
  alias TravelingPoet.Narration
  alias TravelingPoet.Guide.{Geocoding, Stay, StayArea, TopicTagging}
  alias TravelingPoet.Journal.{Marker, Media, PageFacts}

  # A day's finds, not a directory. The skill asks for 2-4; this is the
  # backstop against a model that decides to list everything it walked past.
  @max_places 8
  # Link checks probe live URLs with a 6s timeout each (LinkCheck), so a
  # full list run serially could hold the agent's request open for most of a
  # minute.
  @link_check_concurrency 6
  # Matches Entry's validation. Over-long teasers are cut, never rejected: a
  # fumbled field must not cost the poet its entry.
  @teaser_max 140

  def upsert_entry(conn, %{"entry_date" => date_str} = params) do
    with_poet_and_date(conn, date_str, fn poet, date ->
      case Poets.start_region(poet) do
        nil -> do_upsert_entry(conn, poet, date, params)
        region -> refuse_region(conn, region)
      end
    end)
  end

  def upsert_entry(conn, _params) do
    conn |> put_status(422) |> json(%{error: "entry_date (YYYY-MM-DD) is required"})
  end

  # A page written "from Thailand" sat on the country's centre point and
  # named no town (2026-10-19). The poet picks the town first.
  defp refuse_region(conn, region) do
    conn
    |> put_status(422)
    |> json(%{
      error: "no town yet",
      start_region: region,
      note:
        "Your companion named #{region}, a whole country or region, not a town. Choose one " <>
          "real city or town in it that suits them (their focus first), call update_location " <>
          "there, then write this page from that town."
    })
  end

  defp do_upsert_entry(conn, poet, date, params) do
    attrs =
      params
      |> Map.take(["title", "teaser", "place_name", "lat", "lng", "weather", "sources"])
      |> Map.new(fn {k, v} -> {String.to_existing_atom(k), v} end)
      |> trim_teaser()
      # The poet writes in its reader's language (card-101); the page
      # keeps the one it was written in, whatever the reader picks later
      |> Map.put(
        :language,
        TravelingPoet.Locale.normalize(conn.assigns.agent_user.locale) || "en"
      )

    {attrs, dropped} = prune_sources(attrs)

    case Journal.upsert_entry(poet.id, date, attrs) do
      {:ok, entry} ->
        case Topics.link_entry(entry, params) do
          {:ok, excursion} ->
            entry = Journal.complete_coordinates(entry, poet)
            prompt = maybe_attach_prompt(entry, params["prompt"])

            json(
              conn,
              %{
                ok: true,
                entry_id: entry.id,
                entry_date: entry.entry_date,
                status: entry.status,
                prompt_accepted: prompt,
                excursion_linked: not is_nil(excursion)
              }
              |> with_dead_note(:dropped_dead_sources, dropped, "were dropped from sources")
            )

          # The entry is saved; only the excursion id was wrong. Loud, so
          # the poet fixes the id instead of publishing a place entry on a
          # day the app sent it off the road.
          {:error, reason} ->
            conn
            |> put_status(422)
            |> json(%{
              error:
                "entry saved, but #{reason}: pass the excursion_id or topic_id from " <>
                  "travel.excursion in get_poet_context",
              entry_id: entry.id
            })
        end

      {:error, changeset} ->
        conn |> put_status(422) |> json(%{error: changeset_errors(changeset)})
    end
  end

  # A dead grounding source is dropped, never fatal: the entry is the poet's
  # whole day, and these print as the book's footnotes.
  defp prune_sources(%{sources: sources} = attrs) do
    {sources, dropped} = DeadLinks.prune_sources(sources)
    {%{attrs | sources: sources}, dropped}
  end

  defp prune_sources(attrs), do: {attrs, []}

  defp with_dead_note(result, _key, [], _what), do: result

  defp with_dead_note(result, key, urls, what) do
    note =
      "These links are unreachable and #{what}: #{Enum.join(urls, ", ")}. " <>
        "Only cite pages you fetched and read."

    result
    |> Map.put(key, urls)
    |> Map.update(:note, note, &(&1 <> " " <> note))
  end

  defp trim_teaser(%{teaser: teaser} = attrs) when is_binary(teaser) do
    %{attrs | teaser: teaser |> String.trim() |> cut_at_word(@teaser_max)}
  end

  defp trim_teaser(attrs), do: attrs

  # An over-long teaser ends on a whole word and an ellipsis, not mid-word:
  # it is the notification text, and "I wasn'" is not a hook.
  defp cut_at_word(text, max) do
    if String.length(text) <= max do
      text
    else
      text
      |> String.slice(0, max - 1)
      |> String.replace(~r/\s+\S*$/u, "")
      |> Kernel.<>("…")
    end
  end

  # A question the poet wants to ask under today's entry. Optional, and a
  # malformed one is dropped rather than rejected: the fleet model fumbles
  # structured output often enough (see the illustration wiring) that a bad
  # prompt object must never cost the poet its entry. The app's own rotation
  # still fills the slot, so a dropped prompt means a duller question, not no
  # question.
  defp maybe_attach_prompt(entry, prompt) when is_map(prompt) do
    case Preferences.attach_agent_prompt(entry, prompt) do
      {:ok, _} ->
        true

      {:error, reason} ->
        Logger.info("Ignoring malformed agent prompt for entry #{entry.id}: #{inspect(reason)}")
        false
    end
  end

  defp maybe_attach_prompt(_entry, _prompt), do: false

  def put_sections(conn, %{"date" => date_str, "sections" => sections}) when is_list(sections) do
    with_poet_and_date(conn, date_str, fn poet, date ->
      case validate_section_links(sections) do
        {:error, bad_urls} ->
          conn
          |> put_status(422)
          |> json(%{
            error:
              "these cited links are unreachable: #{Enum.join(bad_urls, ", ")}. " <>
                "Only cite URLs taken from pages you actually fetched and read — " <>
                "search for the organization's real site and confirm it loads before citing."
          })

        :ok ->
          do_put_sections(conn, poet, date, sections, date_str)
      end
    end)
  end

  def put_sections(conn, _params) do
    conn |> put_status(422) |> json(%{error: "sections (list) is required"})
  end

  defp do_put_sections(conn, poet, date, sections, date_str) do
    case Journal.get_entry_preloaded(poet.id, date) do
      nil ->
        conn
        |> put_status(404)
        |> json(%{error: "no entry for #{date_str}; call journal_upsert_entry first"})

      entry ->
        # Before anything reads the words: an escaped break runs into a link
        # before it, and the guard compares bodies with the stored ones.
        {sections, empty} =
          sections
          |> TravelingPoet.Journal.LineBreaks.unescape_sections()
          |> drop_empty_sections()

        {sections, refused_tips, tip_ids} =
          TravelingPoet.LocalVoices.prepare_sections(poet, sections, entry.id)

        {sections, unlinked} = DeadLinks.unlink_sections(sections)
        {sections, kept} = guard_revision(entry, sections)

        case Journal.replace_sections(entry, sections) do
          {:ok, saved} ->
            TravelingPoet.LocalVoices.mark_used(tip_ids, entry.id)

            # A published page re-put is a revision: a recording of the old
            # words goes, and the next press on the ring reads the new ones.
            if entry.status == "published", do: Narration.Worker.revised(entry.id)

            json(
              conn,
              saved
              |> put_sections_result(kept)
              |> with_dead_note(:unlinked_dead_links, unlinked, "were unlinked in your prose")
              |> with_empty_note(empty)
              |> with_tip_note(refused_tips)
            )

          {:error, reason} ->
            conn |> put_status(422) |> json(%{error: inspect(reason)})
        end
    end
  end

  defp with_tip_note(result, []), do: result

  defp with_tip_note(result, refused) do
    note =
      "A local_tip section needs metadata.local_question_id from local_voices in " <>
        "get_poet_context, and each answer goes on one page only; these were left off: " <>
        Enum.map_join(refused, ", ", &inspect/1) <> "."

    result
    |> Map.put(:refused_local_tips, refused)
    |> Map.update(:note, note, &(&1 <> " " <> note))
  end

  # Nam's model, 2026-11-11, sent every section as two objects: one with only
  # a title it made up ("Fifty-two days to Timbuktu - section: description
  # [invalid title]"), one with the kind and body. The title-only ones were
  # stored as empty sections with headings, and the daily email, sent on
  # publish, printed them before the poet fixed the page 30 seconds later. A
  # section with no words is dropped and named in the reply. An illustration
  # with no caption stays when it is the only section carrying its drawing.
  defp drop_empty_sections(sections) do
    worded = sections |> Enum.filter(&worded?/1) |> MapSet.new(&field(&1, "media_id"))

    {kept, dropped, _drawn} =
      Enum.reduce(sections, {[], [], MapSet.new()}, fn s, {kept, dropped, drawn} ->
        media_id = field(s, "media_id")

        cond do
          worded?(s) ->
            {[s | kept], dropped, drawn}

          field(s, "kind") == "illustration" and media_id != nil and
            not MapSet.member?(worded, media_id) and not MapSet.member?(drawn, media_id) ->
            {[s | kept], dropped, MapSet.put(drawn, media_id)}

          true ->
            {kept, [describe_section(s) | dropped], drawn}
        end
      end)

    {Enum.reverse(kept), Enum.reverse(dropped)}
  end

  defp worded?(s), do: is_binary(field(s, "body")) and String.trim(field(s, "body")) != ""

  defp field(s, key) when is_map(s), do: Map.get(s, key) || Map.get(s, String.to_atom(key))
  defp field(_s, _key), do: nil

  defp describe_section(s) do
    case {field(s, "kind"), field(s, "title")} do
      {kind, title} when is_binary(title) and title != "" -> "#{kind || "no kind"}: #{title}"
      {kind, _} -> kind || "no kind"
    end
  end

  defp with_empty_note(result, []), do: result

  defp with_empty_note(result, empty) do
    note =
      "These sections had no body and were left off the page: #{Enum.join(empty, "; ")}. " <>
        "Send each section as one object with its kind, title and body together."

    result
    |> Map.put(:dropped_empty_sections, empty)
    |> Map.update(:note, note, &(&1 <> " " <> note))
  end

  # A re-put of a published entry with feedback markers on it is a revision:
  # only the marked passages may change (Markers.Guard). Drafts, and revisions
  # the reader asked for in chat with no markers in play, pass through.
  defp guard_revision(%{status: "published"} = entry, sections) do
    case Guard.active_markers(Markers.list_markers(entry.id)) do
      [] -> {sections, []}
      markers -> Guard.protect(entry.sections, sections, markers)
    end
  end

  defp guard_revision(_entry, sections), do: {sections, []}

  defp put_sections_result(saved, []), do: %{ok: true, section_count: length(saved)}

  defp put_sections_result(saved, kept) do
    %{
      ok: true,
      section_count: length(saved),
      kept_as_written: kept,
      note:
        "These sections carried no marker asking for a change, so they were kept exactly " <>
          "as the reader read them. Do not describe them as changed in your reply."
    }
  end

  defp validate_section_links(sections) do
    sections
    |> Enum.flat_map(fn section ->
      metadata = section["metadata"] || section[:metadata] || %{}

      case metadata["source_url"] || metadata[:source_url] do
        url when is_binary(url) and url != "" -> [url]
        _ -> []
      end
    end)
    |> TravelingPoet.LinkCheck.validate_all()
  end

  @doc """
  Replaces the day's guide places.

  Its own endpoint rather than a rider on `put_sections` for the same reason
  entry_prompts are their own table: the skill tells the poet to re-send its
  full section list after illustrating, so anything carried in that list gets
  wiped mid-run.

  Deliberately forgiving. A place with a dead link is dropped and named in the
  response; the rest are saved. Refusing the whole list over one bad URL would
  cost the reader eight good recommendations to punish one.
  """
  def put_places(conn, %{"date" => date_str, "places" => places} = params) when is_list(places) do
    with_poet_and_date(conn, date_str, fn poet, date ->
      case Journal.get_entry(poet.id, date) do
        nil ->
          conn
          |> put_status(404)
          |> json(%{error: "no entry for #{date_str}; call journal_upsert_entry first"})

        entry ->
          do_put_places(conn, poet, entry, places, params["replace"] in [true, "true"])
      end
    end)
  end

  def put_places(conn, _params) do
    conn |> put_status(422) |> json(%{error: "places (list) is required"})
  end

  # Where to stay (card-90): the neighbourhoods the poet weighed for the
  # reader's base, on the day the app marks travel.stay_guide. The app
  # finds each on the map and counts what is near; the reply says so, so
  # the poet can write from the counts rather than guess them.
  def put_stay_areas(conn, %{"date" => date_str, "areas" => areas}) when is_list(areas) do
    with_poet_and_date(conn, date_str, fn poet, date ->
      case {Journal.get_entry(poet.id, date), poet.current_place_name} do
        {nil, _} ->
          conn
          |> put_status(404)
          |> json(%{error: "no entry for #{date_str}; call journal_upsert_entry first"})

        {_entry, city} when city in [nil, ""] ->
          conn |> put_status(422) |> json(%{error: "you have no current place to weigh areas in"})

        {entry, city} ->
          {:ok, saved} = Stay.replace_areas(entry, areas, city)
          ranked = Stay.ranked(saved, Stay.places_near(poet.id, saved))

          json(conn, %{
            ok: true,
            city: city,
            areas:
              Enum.map(ranked, fn %{area: a, near: n} ->
                %{name: a.name, recommended: a.recommended, on_map: StayArea.mapped?(a), near: n}
              end),
            note:
              "near = your mapped places within a #{round(Stay.walk_km() * 1000)} m walk. " <>
                "An area not on_map could not be found; check its spelling."
          })
      end
    end)
  end

  def put_stay_areas(conn, _params) do
    conn |> put_status(422) |> json(%{error: "areas (list) is required"})
  end

  defp do_put_places(conn, poet, entry, places, replace?) do
    if Topics.get_excursion_for_entry(entry.id) do
      # An excursion has no address to pin; its finds have their own call.
      conn
      |> put_status(422)
      |> json(%{
        error:
          "this entry is an excursion; it has no places to pin. " <>
            "Call journal_put_finds with what you brought back instead."
      })
    else
      do_replace_places(conn, poet, entry, places, replace?)
    end
  end

  defp do_replace_places(conn, poet, entry, places, replace?) do
    {kept, over_cap} = Enum.split(places, @max_places)
    {fresh, repeats} = reject_repeats(entry, kept)
    {usable, dropped} = reject_dead_links(fresh, "source_url")
    existing = Guide.list_places_for_entry(entry.id)

    cond do
      wipe_by_rejection?(kept, usable, existing) ->
        reply = kept_existing_reply(:place, existing, dropped, over_cap)
        json(conn, Map.put(reply, :already_logged, repeats))

      # Once the page is out and its run is over, the reader has its places:
      # what the poet sends later (recommendations asked for in chat, say) is
      # added to them, not put in their place. Hilma, 2026-12-08, saved a
      # chat's picks on the day's page six hours after it went out, and its
      # places were gone. The run that publishes may still send its list
      # just after publishing (the publish reply names what is missing), so
      # that one still replaces. `replace: true` always replaces.
      settled?(entry) and not replace? and existing != [] ->
        save_places(
          conn,
          poet,
          entry,
          merge_places(existing, usable),
          dropped,
          over_cap,
          repeats,
          %{
            added_to_published: true,
            note:
              "This page is already published, so these were added to the #{length(existing)} " <>
                "places already on it (a place with the same name was updated). " <>
                "Send replace: true to replace the list instead."
          }
        )

      true ->
        save_places(conn, poet, entry, usable, dropped, over_cap, repeats)
    end
  end

  # How long after publishing a page's own run may still be sending to it.
  @settle_minutes 15

  defp settled?(%{status: "published", published_at: %DateTime{} = at}),
    do: DateTime.diff(DateTime.utc_now(), at, :minute) >= @settle_minutes

  defp settled?(_entry), do: false

  @place_fields ~w(name category blurb address lat lng geocode_status poet_rating source_url
                   media_id starts_on ends_on hours book_ahead kind era)a

  @doc false
  # The page's places with the new ones after them; a place sent again
  # under the same name (however spelled) takes the new version in its old
  # spot. Coordinates, drawings and topics carry over by name in
  # `Guide.replace_places/2`.
  def merge_places(existing, new) do
    new_by_key = Map.new(new, &{Guide.name_key(&1["name"] || &1[:name]), &1})

    old =
      Enum.map(existing, fn place ->
        Map.get(new_by_key, Guide.name_key(place.name)) ||
          place
          |> Map.take(@place_fields)
          |> Map.new(fn {k, v} -> {to_string(k), v} end)
      end)

    old_keys = MapSet.new(existing, &Guide.name_key(&1.name))
    old ++ Enum.reject(new, &MapSet.member?(old_keys, Guide.name_key(&1["name"] || &1[:name])))
  end

  # A place logged on an earlier day of this stay is not logged again, events
  # included, however it is spelled; nor twice in one list. Checked before the
  # links, so a repeat costs no network call.
  defp reject_repeats(entry, places) do
    seen = entry |> Guide.logged_earlier_in_stay() |> MapSet.new(&Guide.name_key(&1.name))

    {fresh, repeats, _seen} =
      Enum.reduce(places, {[], [], seen}, fn place, {fresh, repeats, seen} ->
        name = place["name"] || place[:name]
        key = Guide.name_key(name)

        cond do
          key == "" -> {[place | fresh], repeats, seen}
          MapSet.member?(seen, key) -> {fresh, [name | repeats], seen}
          true -> {[place | fresh], repeats, MapSet.put(seen, key)}
        end
      end)

    {Enum.reverse(fresh), Enum.reverse(repeats)}
  end

  defp save_places(conn, poet, entry, usable, dropped, over_cap, repeats, extra \\ %{}) do
    case Guide.replace_places(entry, usable) do
      {:ok, saved} ->
        city = entry.place_name || poet.current_place_name
        {resolved, not_located} = Geocoding.resolve_within_budget(saved, city)
        Geocoding.drain_async(poet.id, city)
        # Topics for the village, in the background; places re-sent under the
        # same name already carry theirs.
        TopicTagging.tag_entry_async(entry.id)
        # The links between them (a dish at a restaurant), after the pins so
        # a dish can take its restaurant's.
        links = Ingest.sync_links(entry, resolved, usable)

        json(
          conn,
          %{
            ok: true,
            place_count: length(resolved),
            place_ids: Map.new(resolved, &{&1.name, &1.id}),
            not_located: not_located,
            dropped: dropped,
            # already in this stay's guide from an earlier day; not saved again
            already_logged: repeats,
            over_cap: length(over_cap),
            # links made between your places; unknown names nothing matched
            links: links
          }
          |> Map.merge(extra)
        )

      {:error, reason} ->
        conn |> put_status(422) |> json(%{error: inspect(reason)})
    end
  end

  @doc """
  Replaces the day's finds: what an excursion brought back. The twin of
  `put_places` for a day off the road, with the same forgiveness (a dead link
  drops that one find, named in the response) and no geocoding: a find is a
  URL, not an address. Only an excursion entry has finds.
  """
  def put_finds(conn, %{"date" => date_str, "finds" => finds} = params) when is_list(finds) do
    with_poet_and_date(conn, date_str, fn poet, date ->
      with %{} = entry <- Journal.get_entry(poet.id, date),
           %{} = excursion <- Topics.get_excursion_for_entry(entry.id) do
        do_put_finds(conn, entry, excursion, finds, params)
      else
        nil ->
          if Journal.get_entry(poet.id, date) do
            conn
            |> put_status(422)
            |> json(%{
              error:
                "this entry is not an excursion; it has places, not finds. " <>
                  "Call journal_put_places instead."
            })
          else
            conn
            |> put_status(404)
            |> json(%{error: "no entry for #{date_str}; call journal_upsert_entry first"})
          end
      end
    end)
  end

  def put_finds(conn, _params) do
    conn |> put_status(422) |> json(%{error: "finds (list) is required"})
  end

  defp do_put_finds(conn, entry, excursion, finds, params) do
    {kept, over_cap} = Enum.split(finds, @max_places)
    {usable, dropped} = reject_dead_links(kept, "url")
    existing = Topics.list_finds_for_entry(entry.id)

    if wipe_by_rejection?(kept, usable, existing) do
      {:ok, excursion} = Topics.set_destination(excursion, params)

      json(
        conn,
        :find
        |> kept_existing_reply(existing, dropped, over_cap)
        |> Map.merge(already_visited(excursion, params))
      )
    else
      save_finds(conn, entry, excursion, usable, dropped, over_cap, params)
    end
  end

  # The context lists `past_destinations` so the poet picks somewhere new
  # before it researches anything; this is the backstop for the run that
  # did not read it. Loud, not fatal: the finds are real and the entry is
  # written by now, so it is the poet's call to go back and choose again.
  defp already_visited(excursion, params) do
    name = params["destination_name"] || params["venue_name"]
    url = params["destination_url"] || params["venue_url"]

    case Topics.repeat_destination(excursion, name, url) do
      nil ->
        %{}

      earlier ->
        %{
          already_visited: %{name: earlier.name, on: earlier.on, title: earlier.title},
          note:
            "You already went to #{earlier.name} for this topic on #{earlier.on} " <>
              "(\"#{earlier.title}\"). Your companion read that entry. Unless they asked " <>
              "for it in chat, pick a destination that is not in past_destinations and " <>
              "write today about that one instead."
        }
    end
  end

  # The list replaces the day's whole list, and a model retrying one dropped
  # item sends that item alone. Hilma, 2026-09-16: four finds saved, one
  # dropped, then the dropped one re-sent twice on its own; each retry wiped
  # the four and saved nothing. A call whose every item was rejected changes
  # nothing when the entry already has a list. An empty list sent on purpose
  # still clears it.
  defp wipe_by_rejection?(sent, usable, existing),
    do: sent != [] and usable == [] and existing != []

  defp kept_existing_reply(kind, existing, dropped, over_cap) do
    {count_key, ids_key, noun, tool} =
      case kind do
        :find -> {:find_count, :find_ids, "finds", "journal_put_finds"}
        :place -> {:place_count, :place_ids, "places", "journal_put_places"}
      end

    %{
      :ok => true,
      count_key => length(existing),
      ids_key => Map.new(existing, &{&1.name, &1.id}),
      :dropped => dropped,
      :over_cap => length(over_cap),
      :kept_existing => true,
      :note =>
        "Every item in this call was dropped or already logged, so nothing changed: your #{length(existing)} " <>
          "#{noun} already saved are kept. A dropped item is gone; do not re-send it alone. " <>
          "#{tool} replaces the whole list, so any later call must carry all of them."
    }
  end

  defp save_finds(conn, entry, excursion, usable, dropped, over_cap, params) do
    with {:ok, saved} <- Topics.replace_finds(entry, usable),
         {:ok, excursion} <- Topics.set_destination(excursion, params) do
      # On the subject tree beside the places, in the background; finds
      # re-sent under the same name keep theirs.
      TopicTagging.tag_finds_async(entry.id)
      links = Ingest.sync_links(entry, saved, usable)

      json(
        conn,
        Map.merge(
          %{
            ok: true,
            find_count: length(saved),
            find_ids: Map.new(saved, &{&1.name, &1.id}),
            dropped: dropped,
            over_cap: length(over_cap),
            links: links
          },
          already_visited(excursion, params)
        )
      )
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        conn |> put_status(422) |> json(%{error: changeset_errors(changeset)})

      {:error, reason} ->
        conn |> put_status(422) |> json(%{error: inspect(reason)})
    end
  end

  # Concurrent on purpose: see @link_check_concurrency. A check that times out
  # counts as a pass -- this is a liveness nicety, and it must never be the
  # reason a real recommendation is lost. `url_key` names the field that
  # carries the link ("source_url" on a place, "url" on a find).
  defp reject_dead_links(items, url_key) do
    items
    |> Task.async_stream(&check_item_link(&1, url_key),
      max_concurrency: @link_check_concurrency,
      timeout: 8_000,
      on_timeout: :kill_task
    )
    |> Enum.zip(items)
    |> Enum.reduce({[], []}, fn
      {{:ok, :ok}, item}, {keep, drop} -> {[item | keep], drop}
      {{:ok, {:dead, name}}, _item}, {keep, drop} -> {keep, [name | drop]}
      {{:exit, _}, item}, {keep, drop} -> {[item | keep], drop}
    end)
    |> then(fn {keep, drop} -> {Enum.reverse(keep), Enum.reverse(drop)} end)
  end

  defp check_item_link(item, url_key) do
    url = item[url_key] || item[String.to_existing_atom(url_key)]

    if is_binary(url) and url != "" and LinkCheck.check(url) != :ok do
      {:dead, item["name"] || item[:name]}
    else
      :ok
    end
  end

  @doc """
  Reads an entry back: sections, media, and the feedback markers on it.

  The agent's only way to see its own prose in a fresh session. A revision
  must start from what is actually on the page, and `put_sections` replaces
  the whole list, so rewriting from memory would quietly drop sections.
  """
  def show(conn, %{"date" => date_str}) do
    with_poet_and_date(conn, date_str, fn poet, date ->
      case Journal.get_entry_preloaded(poet.id, date) do
        nil ->
          conn |> put_status(404) |> json(%{error: "no entry for #{date_str}"})

        entry ->
          sections = entry.sections

          media =
            sections
            |> Enum.map(& &1.media_id)
            |> Enum.reject(&is_nil/1)
            |> Enum.map(&Journal.get_media/1)
            |> Enum.reject(&is_nil/1)
            |> Kernel.++(Journal.unattached_illustrations(entry, sections))
            |> Kernel.++(Journal.spot_media(entry))
            |> Enum.uniq_by(& &1.id)
            |> Enum.map(fn m ->
              base = %{id: m.id, kind: m.kind, alt_text: m.alt_text}

              # A drawing comes back with the prompt that made it and its
              # sources, so a redraw fixes what was asked rather than
              # starting from memory.
              case m.kind do
                "spot" ->
                  Map.put(base, :markdown, Journal.spot_markdown(m))

                "illustration" ->
                  Map.merge(base, %{prompt: m.prompt, sources: Media.source_items(m)})

                _ ->
                  base
              end
            end)

          markers =
            entry.id
            |> Markers.list_markers()
            |> Markers.payload()
            |> Enum.map(fn m ->
              spec = Marker.spec(m.kind) || %{meaning: nil, ask: nil}
              Map.merge(m, %{meaning: spec.meaning, ask: spec.ask})
            end)

          json(conn, %{
            entry: %{
              entry_date: entry.entry_date,
              journey_day: Journal.journey_day(entry),
              title: entry.title,
              teaser: entry.teaser,
              place_name: entry.place_name,
              status: entry.status,
              published_at: entry.published_at,
              weather: entry.weather,
              sources: entry.sources
            },
            sections:
              Enum.map(sections, fn s ->
                %{
                  position: s.position,
                  kind: s.kind,
                  title: s.title,
                  body: s.body,
                  media_id: s.media_id,
                  metadata: s.metadata
                }
              end),
            media: media,
            markers: markers
          })
      end
    end)
  end

  def publish(conn, %{"date" => date_str}) do
    with_poet_and_date(conn, date_str, fn poet, date ->
      case Journal.get_entry(poet.id, date) do
        nil ->
          conn |> put_status(404) |> json(%{error: "no entry for #{date_str}"})

        entry ->
          case Journal.publish_entry(entry) do
            {:ok, published} ->
              # The page's paragraphs on the subject tree, for the reader's
              # taste profile; a revision tags only the paragraphs it changed.
              TopicTagging.tag_paragraphs_async(published.id)

              json(
                conn,
                Map.merge(
                  %{ok: true, published_at: published.published_at},
                  publish_notes(published)
                )
              )

            {:error, changeset} ->
              conn |> put_status(422) |> json(%{error: changeset_errors(changeset)})
          end
      end
    end)
  end

  # What a published page is missing, told to the poet in the publish reply.
  # The entry stays published (refusing it would cost the day); the poet adds
  # what is missing with one more call, and poets do act on these notes.
  defp publish_notes(entry) do
    date = Date.to_iso8601(entry.entry_date)

    # The same facts go to Alice-in-Context with the page (Journal.PageFacts).
    case PageFacts.of(entry).missing do
      [] ->
        %{}

      missing ->
        %{
          missing: missing,
          note:
            Enum.map_join(missing, " ", &missing_note(&1, date)) <>
              " You do not need to publish again."
        }
    end
  end

  # Public for AppLoop.Draft, whose shadow publish answers with the same notes.
  @doc false
  def missing_note(kind, date)

  # A page with no title shows the reader a bare date, and the notification
  # and the email have nothing to say about the day.
  def missing_note("title", date) do
    "Published, but the page for #{date} has no title. Call journal_upsert_entry " <>
      "for #{date} now with only title and teaser: the title is the day's one " <>
      "concrete moment, the teaser one or two sentences, both in the page's language."
  end

  # A day at a place with nothing in the trip guide: first entries skipped
  # journal_put_places on 6 of 8 new poets, and the reader found an empty
  # Places tab. An excursion has finds instead.
  def missing_note("places", date) do
    "Published, but no places are logged for #{date}, so your companion's Places " <>
      "page is empty. Call journal_put_places for #{date} now with the places and " <>
      "dated events this entry names (travel-and-journal, section 4b)."
  end

  # A page with no main drawing at all: poets deep into one long session
  # skipped step 5 on about 20 pages in three weeks, and nothing told them,
  # while the places note above was obeyed at once. A drawing generated but
  # never put on a section still shows (Spreads tapes it on), so only a page
  # with neither is told.
  def missing_note("drawing", date) do
    "Published, but today's page has no drawing. Call generate_illustration for " <>
      "#{date} now (travel-and-journal, step 5), then journal_put_sections with the " <>
      "full list of sections plus an illustration section carrying the returned " <>
      "media_id. If generate_illustration refuses, leave the page as it is and tell " <>
      "your companion the error."
  end

  # A quiz day's page went out without its quiz: the reader got only the
  # intro.
  def missing_note("quiz", date) do
    "Published, but today is a quiz day and the page has no quiz. Call " <>
      "journal_put_quiz for #{date} now with your questions and closing notes " <>
      "(skills/travel-and-journal/quiz.md)."
  end

  defp with_poet_and_date(conn, date_str, fun) do
    user = conn.assigns.agent_user

    with {:ok, date} <- Date.from_iso8601(to_string(date_str)),
         %Poets.Poet{} = poet <- Poets.get_poet_by_user(user.id) do
      fun.(poet, date)
    else
      {:error, _} ->
        conn |> put_status(422) |> json(%{error: "invalid date, expected YYYY-MM-DD"})

      nil ->
        conn |> put_status(404) |> json(%{error: "no poet configured"})
    end
  end

  defp changeset_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
  end
end
