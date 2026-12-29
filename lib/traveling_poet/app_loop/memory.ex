defmodule TravelingPoet.AppLoop.Memory do
  @moduledoc """
  What an app-side poet remembers (dec-024, option D).

  A sprite poet remembers three ways: the app's context (`get_poet_context`:
  who the reader is, what they asked for, where the journey has been), the
  recent chat (`get_conversation_memory`), and its one long OpenClaw
  conversation, which holds the pages it wrote and what was said around
  them until it is compacted or set aside before a retry. An app-side run
  starts fresh, so the first two stay as they are and the third is replaced
  by this block, read from the database at the start of every run and put
  after the workspace files in the system prompt:

    * **Recent pages.** The text of the last `@pages` published pages, newest
      first, so a callback to an earlier day rests on what was published.
    * **The chat.** The reader's conversation with the poet, longer than
      `get_conversation_memory` gives (the app's own triggers left out).
    * **What the companion marked.** The passages the reader marked
      (Beautiful, Interesting; Boring, Not creative enough) and how they
      reacted to whole pages, newest first, across the whole journey. A
      sprite poet carries these in its long conversation: the 2026-11 blind
      test (evt-597) found Nam's sprite still drawing on a poem line the
      reader marked Beautiful two months earlier, a thread the loop lost
      because it saw only the last week.
    * **The companion's favourite pages.** The best-liked older pages (by
      reactions and marks), whole, as the poet's own voice at its best.
    * **The journey so far.** One line per earlier page (day, place, title),
      so a thread from long ago is still in reach.
    * **The notebook.** What the poet chose to keep with its `remember`
      tool, until it calls `forget`. Notes live in `app_loop_notes`; only an
      app-side run reads or writes them, so a shadow run keeps its notebook
      for real without touching anything a reader sees.

  Everything is cut off at the day being written (`entry_date`) and at
  `:before` (the moment the run starts; a shadow run passes the moment the
  sprite's run started), so a run never sees its own day.
  """

  import Ecto.Query

  alias TravelingPoet.AppLoop.Note
  alias TravelingPoet.Chat.ChatMessage
  alias TravelingPoet.Journal
  alias TravelingPoet.Journal.{Entry, Marker, Reaction}
  alias TravelingPoet.Repo

  @pages 7
  @page_chars 1_800
  @chat_messages 60
  @message_chars 600
  @chat_chars 16_000
  @max_notes 60
  @loved_marks 30
  @lost_marks 10
  @quote_chars 400
  @favourites 2
  @favourite_chars 3_000
  @log_lines 150

  # how much a reaction or a mark says about a whole page
  @page_score %{
    "love" => 3,
    "inspiring" => 2,
    "want_more" => 1,
    "not_for_me" => -3,
    "beautiful" => 1,
    "interesting" => 1,
    "boring" => -1,
    "not_creative" => -1
  }

  @reaction_words %{
    "love" => "loved this page",
    "inspiring" => "found this page inspiring",
    "want_more" => "wanted more like this page",
    "not_for_me" => "said this page was not for them"
  }

  @doc "The memory block, as text for the system prompt."
  def block(poet, user, entry_date, opts \\ []) do
    before = Keyword.get(opts, :before) || DateTime.utc_now()
    start = Journal.first_published_date(poet.id)
    recent = recent_pages(poet, entry_date)
    recent_ids = MapSet.new(recent, & &1.id)
    marks = marks(poet, user, entry_date, before)
    reactions = reactions(poet, user, entry_date, before)

    [
      header(),
      pages(recent, start),
      marked(marks, reactions, start),
      favourites(marks, reactions, recent_ids, start),
      journey(poet, entry_date, recent_ids, start),
      # a chat turn has the chat as real messages instead (Conversation)
      if(Keyword.get(opts, :chat, true), do: chat(user, before)),
      notebook(poet, entry_date)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp header do
    """
    # Your memory

    Each run starts fresh: nothing carries over from earlier days except what \
    is below and what get_poet_context returns. It holds your recent pages, \
    what your companion marked and loved across the whole journey, their \
    favourite older pages, and one line for every page before. Threads you \
    started long ago, and lines your companion loved, are yours to pick up \
    again when they fit the day. When you learn something worth keeping \
    beyond today (about your companion, your journey, a promise you made), \
    save it with `remember`, one fact per note. When a note stops being true, \
    `forget` it.\
    """
  end

  ## Recent pages

  defp recent_pages(poet, date) do
    Repo.all(
      from e in Entry,
        where: e.poet_id == ^poet.id and e.status == "published" and e.entry_date < ^date,
        order_by: [desc: e.entry_date],
        limit: @pages,
        preload: [:sections]
    )
  end

  defp pages(entries, start) do
    body =
      case entries do
        [] -> "(none yet)"
        list -> Enum.map_join(list, "\n\n", &page(&1, start, @page_chars))
      end

    "## Your recent pages (newest first)\n\n" <> body
  end

  ## What the companion marked

  # The owner's own marks on this poet's published pages before the day.
  # Ratings of drawings are left out: they are about pictures, not words.
  defp marks(poet, user, date, before) do
    Repo.all(
      from m in Marker,
        join: e in Entry,
        on: e.id == m.journal_entry_id,
        where: e.poet_id == ^poet.id and e.status == "published" and e.entry_date < ^date,
        where: m.user_id == ^user.id and m.target in ["text", "section"],
        where: m.kind in ^Map.keys(@page_score),
        where: m.inserted_at <= ^to_naive(before),
        order_by: [desc: m.inserted_at, desc: m.id],
        preload: [journal_entry: e]
    )
  end

  defp reactions(poet, user, date, before) do
    Repo.all(
      from r in Reaction,
        join: e in Entry,
        on: e.id == r.journal_entry_id,
        where: e.poet_id == ^poet.id and e.status == "published" and e.entry_date < ^date,
        where: r.user_id == ^user.id and r.inserted_at <= ^to_naive(before),
        order_by: [desc: r.inserted_at, desc: r.id],
        preload: [journal_entry: e]
    )
  end

  defp marked(marks, reactions, start) do
    {praise, other} = Enum.split_with(marks, &(&1.kind in Marker.praise_kinds()))

    loved =
      Enum.map(Enum.take(praise, @loved_marks), &{&1.inserted_at, mark_line(&1, start)}) ++
        Enum.map(reactions, &{&1.inserted_at, reaction_line(&1, start)})

    lost = Enum.map(Enum.take(other, @lost_marks), &mark_line(&1, start))

    loved_body =
      case loved do
        [] ->
          "(nothing marked yet)"

        lines ->
          lines
          |> Enum.sort_by(&elem(&1, 0), {:desc, NaiveDateTime})
          |> Enum.map_join("\n", &elem(&1, 1))
      end

    lost_part =
      if lost == [],
        do: "",
        else: "\n\nWhat lost them (do less of this):\n" <> Enum.join(lost, "\n")

    "## What your companion marked and loved (newest first)\n\n" <> loved_body <> lost_part
  end

  defp mark_line(m, start) do
    what =
      case m.quote do
        q when is_binary(q) and q != "" -> "“#{clip(plain(q), @quote_chars)}”"
        _ -> "the whole #{m.section_kind || "section"} section"
      end

    note = if blank?(m.note), do: "", else: " (their note: #{clip(plain(m.note), 200)})"
    "- #{day_label(m.journal_entry, start)}: #{Marker.label(m.kind)}: #{what}#{note}"
  end

  defp reaction_line(r, start) do
    note = if blank?(r.note), do: "", else: " (their note: #{clip(plain(r.note), 200)})"

    "- #{day_label(r.journal_entry, start)}: they #{Map.get(@reaction_words, r.kind, r.kind)}#{note}"
  end

  defp day_label(entry, start) do
    title = if blank?(entry.title), do: "", else: ~s( "#{entry.title}")
    "Day #{Journal.journey_day(entry.entry_date, start)}#{title}"
  end

  ## Favourite pages

  # The best-liked pages outside the recent week, whole: the poet's own
  # voice at its best, as its companion heard it.
  defp favourites(marks, reactions, recent_ids, start) do
    scores =
      (marks ++ reactions)
      |> Enum.reject(&MapSet.member?(recent_ids, &1.journal_entry_id))
      |> Enum.group_by(& &1.journal_entry_id)
      |> Enum.map(fn {id, items} ->
        {id, Enum.sum(Enum.map(items, &Map.get(@page_score, &1.kind, 0)))}
      end)
      |> Enum.filter(fn {_id, score} -> score > 0 end)

    ids =
      scores
      |> Enum.sort_by(fn {id, score} -> {score, id} end, :desc)
      |> Enum.take(@favourites)
      |> Enum.map(&elem(&1, 0))

    body =
      case ids do
        [] ->
          "(none yet)"

        ids ->
          from(e in Entry, where: e.id in ^ids, preload: [:sections])
          |> Repo.all()
          |> Enum.sort_by(&Enum.find_index(ids, fn id -> id == &1.id end))
          |> Enum.map_join("\n\n", &page(&1, start, @favourite_chars))
      end

    "## Your companion's favourite older pages (your voice at its best)\n\n" <> body
  end

  ## The journey so far

  defp journey(poet, date, recent_ids, start) do
    exclude = MapSet.to_list(recent_ids)

    lines =
      Repo.all(
        from e in Entry,
          where: e.poet_id == ^poet.id and e.status == "published" and e.entry_date < ^date,
          where: e.id not in ^exclude,
          order_by: [desc: e.entry_date],
          limit: @log_lines,
          select: {e.entry_date, e.place_name, e.title}
      )
      |> Enum.map(fn {d, place, title} ->
        ["- Day #{Journal.journey_day(d, start)}", Date.to_iso8601(d)]
        |> Kernel.++(Enum.reject([place, title && "\"#{title}\""], &blank?/1))
        |> Enum.join(" · ")
      end)

    body = if lines == [], do: "(nothing before the recent pages)", else: Enum.join(lines, "\n")
    "## Your journey before the recent pages (newest first)\n\n" <> body
  end

  defp page(entry, start, max_chars) do
    heading =
      ["Day #{Journal.journey_day(entry.entry_date, start)}", Date.to_iso8601(entry.entry_date)]
      |> Kernel.++(
        Enum.reject([entry.place_name, entry.title && "\"#{entry.title}\""], &blank?/1)
      )
      |> Enum.join(" · ")

    text =
      entry.sections
      |> Enum.sort_by(& &1.position)
      |> Enum.reject(&blank?(&1.body))
      |> Enum.map_join("\n\n", fn s ->
        if blank?(s.title), do: plain(s.body), else: "#{s.title}: #{plain(s.body)}"
      end)

    ["### " <> heading, entry.teaser, clip(text, max_chars)]
    |> Enum.reject(&blank?/1)
    |> Enum.join("\n")
  end

  ## Chat

  defp chat(user, before) do
    messages =
      Repo.all(
        from m in ChatMessage,
          where: m.user_id == ^user.id and m.inserted_at < ^to_naive(before),
          where: not (m.role == "user" and m.channel == "system"),
          order_by: [desc: m.inserted_at],
          limit: @chat_messages
      )

    # newest kept first when the whole is too long, then shown in order
    lines =
      messages
      |> Enum.map(fn m ->
        who = if m.role == "user", do: "Companion", else: "You"

        "#{who} (#{m.inserted_at |> NaiveDateTime.to_date() |> Date.to_iso8601()}): " <>
          clip(plain(m.content), @message_chars)
      end)
      |> Enum.reduce_while({[], 0}, fn line, {kept, size} ->
        size = size + String.length(line) + 1
        if size > @chat_chars, do: {:halt, {kept, size}}, else: {:cont, {[line | kept], size}}
      end)
      |> elem(0)

    body = if lines == [], do: "(no chat yet)", else: Enum.join(lines, "\n")
    "## Your chat with your companion (oldest first)\n\n" <> body
  end

  defp to_naive(%DateTime{} = dt), do: DateTime.to_naive(dt)
  defp to_naive(%NaiveDateTime{} = dt), do: dt

  ## Notebook

  defp notebook(poet, date) do
    body =
      case notes(poet.id, date) do
        [] ->
          "(empty)"

        notes ->
          Enum.map_join(notes, "\n", fn n ->
            "- [#{n.id}] #{Date.to_iso8601(n.entry_date)}: #{n.body}"
          end)
      end

    "## Your notebook (note id, the day you wrote it)\n\n" <> body
  end

  @doc "A poet's notes in force for a run on `date`, oldest first."
  def notes(poet_id, date) do
    Repo.all(
      from n in Note,
        where: n.poet_id == ^poet_id and n.entry_date < ^date,
        where: is_nil(n.forgotten_on) or n.forgotten_on >= ^date,
        order_by: [asc: n.entry_date, asc: n.id]
    )
  end

  @doc """
  The `remember` tool: `{status, reply}`. A full notebook refuses, so the
  poet chooses what to forget instead of the app dropping the oldest.
  """
  def remember(poet_id, date, note) when is_binary(note) do
    in_force = poet_id |> notes(Date.add(date, 1)) |> length()

    if in_force >= @max_notes do
      {409,
       %{
         "error" =>
           "Your notebook is full (#{@max_notes} notes). Forget one that no longer matters, then try again."
       }}
    else
      case %Note{}
           |> Note.changeset(%{poet_id: poet_id, entry_date: date, body: note})
           |> Repo.insert() do
        {:ok, n} ->
          {200, %{"ok" => true, "note_id" => n.id}}

        {:error, cs} ->
          {422, %{"error" => not_kept(cs, note)}}
      end
    end
  end

  def remember(_poet_id, _date, _note), do: {422, %{"error" => "note is required"}}

  # 2026-12-26: two poets were told "should be at most %{count} character(s)"
  # with the number never filled in, so they could not tell how far to cut.
  defp not_kept(cs, note) do
    if Keyword.has_key?(cs.errors, :body) and String.length(note) > Note.max_length() do
      "Not kept: a note holds at most #{Note.max_length()} characters and this one has " <>
        "#{String.length(note)}. Keep only the one thing worth remembering and try again."
    else
      errors =
        Ecto.Changeset.traverse_errors(cs, fn {msg, opts} ->
          Enum.reduce(opts, msg, fn {k, v}, acc ->
            String.replace(acc, "%{#{k}}", to_string(v))
          end)
        end)

      "Not kept: " <>
        Enum.map_join(errors, "; ", fn {field, msgs} -> "#{field} #{Enum.join(msgs, ", ")}" end)
    end
  end

  @doc "The `forget` tool: marks one of this poet's notes forgotten from `date` on."
  def forget(poet_id, date, id) do
    with {id, ""} <- Integer.parse(to_string(id)),
         %Note{poet_id: ^poet_id, forgotten_on: nil} = note <- Repo.get(Note, id) do
      note |> Note.changeset(%{forgotten_on: date}) |> Repo.update!()
      {200, %{"ok" => true}}
    else
      _ -> {404, %{"error" => "There is no note #{id} in your notebook."}}
    end
  end

  ## Text

  # Markdown to plain prose: images go, links keep their words.
  defp plain(nil), do: ""

  defp plain(text) do
    text
    |> String.replace(~r/!\[[^\]]*\]\([^)]*\)/, "")
    |> String.replace(~r/\[([^\]]*)\]\([^)]*\)/, "\\1")
    |> String.replace(~r/[ \t]+/, " ")
    |> String.replace(~r/\n{3,}/, "\n\n")
    |> String.trim()
  end

  defp clip(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max) <> "…", else: text
  end

  defp blank?(nil), do: true
  defp blank?(s) when is_binary(s), do: String.trim(s) == ""
  defp blank?(_), do: false
end
