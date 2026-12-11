defmodule TravelingPoet.AppLoop.TextCalls do
  @moduledoc """
  Tool calls a model wrote into its reply's text instead of sending them.

  Beatrix, 2026-12-11 (live run 74): DeepSeek answered with its own DSML
  markup as prose (`<｜DSML｜ invoke name="journal_put_finds">` and its
  parameters), twice more after the app's nudges, so the run ended
  unpublished and the markup was posted to her reader's chat. `extract/1`
  reads that markup back into ordinary tool calls (the OpenAI shape the
  loop already runs) and returns the text around it.
  """

  # DeepSeek's delimiter is a fullwidth bar (U+FF5C); an ASCII one is the
  # same slip typed differently. Spacing inside the tags varies.
  @tag "<\\/?[｜|]\\s*DSML\\s*[｜|]\\s*"
  @any ~r/<\/?[｜|]\s*DSML\s*[｜|]/u
  @invoke ~r/<[｜|]\s*DSML\s*[｜|]\s*invoke\s+name\s*=\s*"([^"]+)"\s*>/u
  @param Regex.compile!(
           "<[｜|]\\s*DSML\\s*[｜|]\\s*parameter\\s+name\\s*=\\s*\"([^\"]+)\"" <>
             "(?:\\s+string\\s*=\\s*\"(true|false)\")?\\s*>(.*?)" <> @tag <> "parameter\\s*>",
           "us"
         )

  @doc "Whether `text` carries tool-call markup."
  def markup?(text) when is_binary(text), do: Regex.match?(@any, text)
  def markup?(_), do: false

  @doc """
  `{calls, text}`: the calls written in `text`, each
  `%{"id", "type" => "function", "function" => %{"name", "arguments"}}`
  with the arguments as a JSON string, and the text with the markup taken
  out (trimmed). `prefix` makes the ids unique within a run.
  """
  def extract(text, prefix \\ "text") when is_binary(text) do
    calls =
      text
      |> String.split(@invoke, include_captures: true, trim: true)
      |> pair_invokes()
      |> Enum.with_index()
      |> Enum.map(fn {{name, body}, i} ->
        %{
          "id" => "#{prefix}-#{i}",
          "type" => "function",
          "function" => %{"name" => name, "arguments" => Jason.encode!(params(body))}
        }
      end)

    {calls, strip(text)}
  end

  defp pair_invokes([]), do: []

  defp pair_invokes([chunk | rest]) do
    case Regex.run(@invoke, chunk) do
      [_, name] ->
        {body, rest} =
          case rest do
            [next | tail] -> if invoke?(next), do: {"", rest}, else: {next, tail}
            [] -> {"", []}
          end

        [{name, body} | pair_invokes(rest)]

      _ ->
        pair_invokes(rest)
    end
  end

  defp invoke?(chunk), do: Regex.match?(~r/\A#{Regex.source(@invoke)}\z/u, chunk)

  defp params(body) do
    @param
    |> Regex.scan(body)
    |> Map.new(fn [_, name, string, value] -> {name, value(string, value)} end)
  end

  defp value("true", value), do: value

  defp value(_, value) do
    with {:error, _} <- Jason.decode(String.trim(value)),
         {:error, _} <- Jason.decode(TravelingPoet.AppLoop.Runner.repair_json(value)) do
      value
    else
      {:ok, decoded} -> decoded
    end
  end

  # Everything from the first DSML tag to the end of the last one goes; a
  # reply that was nothing but markup is left empty.
  defp strip(text) do
    case Regex.run(~r/\A(.*?)<\/?[｜|]\s*DSML\s*[｜|].*<\/?[｜|]\s*DSML\s*[｜|][^>]*>(.*)\z/us, text) do
      [_, before, after_] -> String.trim(before <> after_)
      _ -> text |> String.split(@any, parts: 2) |> hd() |> String.trim()
    end
  end
end
