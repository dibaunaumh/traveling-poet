defmodule TravelingPoet.Evals.Writing.QuizSection do
  @moduledoc """
  A quiz day's quiz as one markdown section, so a blind judging page can
  show it beside the intro.

  A quiz page's questions live in the quiz tables, not in its sections
  (`Quizzes`), so a judging page built from sections showed a quiz day as
  one intro paragraph on both sides: Nam's 2026-12-07, the first quiz day
  in the shadow trial. Both sides go through this one function, the
  sprite's stored quiz and the shadow draft's, so neither looks better for
  how it is drawn.

  Takes a `%Quizzes.Quiz{}` with its questions loaded, or a map with
  `"questions"` and `"notes"`: a shadow draft's quiz as checked
  (`answer_id`, options with ids) or, from runs before it was checked, as
  the model sent it (`answer` a letter, options without ids). A drawing
  question names that it shows a drawing; the drawing itself is left out,
  as it is from every page on the judging page.
  """

  alias TravelingPoet.Quizzes.Quiz

  @letters ~w(a b c d e f)

  @kinds %{
    "choice" => "Which is true?",
    "fib" => "Two truths and a fib",
    "drawing" => "Where did I draw this?",
    "first" => "Which came first?"
  }

  @tiers [{"high", "A high score"}, {"mid", "A middling score"}, {"low", "A low score"}]

  @doc "The quiz as `%{\"kind\" => \"quiz\", \"title\", \"body\"}`, or nil for no quiz."
  def section(nil), do: nil

  def section(%Quiz{questions: questions, notes: notes}) when is_list(questions) do
    questions
    |> Enum.sort_by(& &1.position)
    |> Enum.map(&Map.from_struct/1)
    |> build(notes)
  end

  def section(%{"questions" => questions} = quiz) when is_list(questions),
    do: build(questions, quiz["notes"])

  def section(_), do: nil

  defp build([], _notes), do: nil

  defp build(questions, notes) do
    body =
      questions
      |> Enum.with_index(1)
      |> Enum.map(fn {q, n} -> question(q, n) end)
      |> Kernel.++([closing(notes || %{})])
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    %{"kind" => "quiz", "title" => "The quiz", "body" => body}
  end

  defp question(q, n) do
    kind = get(q, :kind)
    options = q |> get(:options) |> List.wrap() |> with_ids()
    answer = get(q, :answer_id) || get(q, :answer)
    answer = answer && answer |> to_string() |> String.trim() |> String.downcase()

    head = "**#{n}. #{Map.get(@kinds, kind, kind)}** #{get(q, :prompt)}"
    drawing = if kind == "drawing", do: ["*(shows one of the poet's past drawings)*"], else: []

    lines =
      Enum.map(options, fn {id, text} ->
        if id == answer, do: "- **#{id}. #{text}** (right)", else: "- #{id}. #{text}"
      end)

    aside = get(q, :aside)
    aside = if is_binary(aside) and aside != "", do: ["*Then:* #{aside}"], else: []

    Enum.join([head | drawing] ++ [Enum.join(lines, "\n")] ++ aside, "\n\n")
  end

  defp closing(notes) do
    lines =
      Enum.flat_map(@tiers, fn {tier, label} ->
        case get(notes, tier) do
          text when is_binary(text) and text != "" -> ["- *#{label}:* #{text}"]
          _ -> []
        end
      end)

    if lines == [], do: "", else: Enum.join(["**Closing notes**" | lines], "\n")
  end

  # An option is `%{"id", "text"}` once stored, a bare string or
  # `%{"text"}` as a model sends it; ids follow the letters.
  defp with_ids(options) do
    options
    |> Enum.zip(@letters)
    |> Enum.map(fn
      {%{} = o, letter} -> {to_string(get(o, :id) || letter), get(o, :text)}
      {text, letter} -> {letter, text}
    end)
  end

  defp get(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, to_string(key))

  defp get(_map, _key), do: nil
end
