defmodule TravelingPoet.Journal.LineBreaks do
  @moduledoc """
  Section bodies a model escaped twice.

  Saoirse's model, 2026-11-29 to 12-01, sent three poems whose line breaks
  were the two characters `\\n`, and the page printed them: "The wall is a
  door,\\nnot a line". 16 of the fleet's 7,689 sections had it, three of
  them prose that had lost its paragraphs.

  All 16 had no real line break anywhere: the whole body was escaped. That
  is the rule here, so a body laid out properly that happens to mention
  `\\n` keeps it. Section bodies are cleaned on write; `repair/1` fixes the
  rows stored before that.
  """

  import Ecto.Query

  alias TravelingPoet.Journal.Section
  alias TravelingPoet.{Narration, Repo}

  @doc "The body with its escaped line breaks made real, when it has no real ones."
  def unescape(body) when is_binary(body) do
    if String.contains?(String.trim(body), "\n"),
      do: body,
      else: String.replace(body, ["\\r\\n", "\\n"], "\n")
  end

  def unescape(other), do: other

  @doc "`unescape/1` over the sections an agent sent (string or atom keys)."
  def unescape_sections(sections) when is_list(sections) do
    Enum.map(sections, fn
      %{"body" => body} = s -> %{s | "body" => unescape(body)}
      %{body: body} = s -> %{s | body: unescape(body)}
      s -> s
    end)
  end

  @doc """
  Repairs the sections stored before bodies were cleaned on write, and drops
  a recording that read the old text. Dry run unless `commit: true`. Returns
  the `{entry_id, section_id, kind}` of each.

      TravelingPoet.Journal.LineBreaks.repair(commit: true)
  """
  def repair(opts \\ []) do
    commit? = Keyword.get(opts, :commit, false)

    # Pinned: a literal here reaches SQLite with its backslash doubled and
    # matches nothing
    escaped = "\\n"

    broken =
      from(s in Section, where: fragment("instr(?, ?) > 0", s.body, ^escaped), order_by: s.id)
      |> Repo.all()
      |> Enum.filter(&(unescape(&1.body) != &1.body))

    if commit? do
      Enum.each(broken, fn s ->
        s |> Ecto.Changeset.change(body: unescape(s.body)) |> Repo.update!()
      end)

      broken
      |> Enum.map(& &1.journal_entry_id)
      |> Enum.uniq()
      |> Enum.each(&Narration.Worker.revised/1)
    end

    %{
      sections: Enum.map(broken, &{&1.journal_entry_id, &1.id, &1.kind}),
      committed: commit?
    }
  end
end
