defmodule TravelingPoet.ChatAttachments do
  @moduledoc """
  A file the reader attaches in chat, as the poet receives it.

  A file used to be copied into the sprite's workspace (the removed `SpriteUploads`),
  and the message only named its path, for OpenClaw's `read` tool to open.
  A poet in the app loop (dec-024) has no workspace, so the file would
  have gone nowhere (card-145). And the fleet's model reads text only, so
  the one file ever attached (a PNG, 2026-08-26) was never readable anyway.

  So the file never leaves the app. A text file (notes, an itinerary, a
  CSV, a calendar file) goes to the poet inside the message, cut at
  #{60_000} characters. Any other kind is named, with a note that the poet
  cannot open it. This reads the same to a sprite poet and to a loop poet.
  The bytes are not kept: the chat shows only the name and size, as
  before.
  """

  @max_chars 60_000

  # Extensions read as text even when the browser names no text type.
  @text_ext ~w(.txt .md .markdown .csv .tsv .json .ics .xml .html .htm .yaml .yml .gpx .kml .srt .log)

  @doc """
  Reads the uploaded file at `path`: `%{filename, size, text}`, where
  `text` is nil when it is not text.
  """
  def read(path, client_name, client_type \\ nil) do
    filename = client_name |> to_string() |> Path.basename() |> String.slice(0, 200)

    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, bytes} <- File.read(path) do
      {:ok, %{filename: filename, size: size, text: text(bytes, filename, client_type)}}
    end
  end

  defp text(bytes, filename, type) do
    texty? =
      String.downcase(Path.extname(filename)) in @text_ext or
        (is_binary(type) and String.starts_with?(type, "text/"))

    if texty? and String.valid?(bytes), do: bytes
  end

  @doc """
  The reader's message as the poet gets it, with the attachment after it.
  """
  def for_poet(message, %{filename: name, size: size, text: text}) do
    attachment =
      case text do
        nil ->
          "[Your companion attached #{name} (#{format_size(size)}). " <>
            "You cannot open this kind of file; if they ask about it, say so " <>
            "and ask them to paste what matters as text.]"

        text ->
          {body, cut?} =
            if String.length(text) > @max_chars,
              do: {String.slice(text, 0, @max_chars), true},
              else: {text, false}

          "[Your companion attached #{name} (#{format_size(size)})" <>
            if(cut?, do: ", cut to its first #{@max_chars} characters", else: "") <>
            ". Its text follows between the lines.]\n" <>
            "-----\n" <> body <> "\n-----"
      end

    case String.trim(message || "") do
      "" -> attachment
      text -> text <> "\n\n" <> attachment
    end
  end

  @doc "What the chat keeps of the file: its name and size."
  def chip(%{filename: name, size: size}), do: %{"filename" => name, "size" => size}

  @doc false
  def format_size(bytes) when bytes < 1024, do: "#{bytes} B"
  def format_size(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 1)} KB"
  def format_size(bytes), do: "#{Float.round(bytes / (1024 * 1024), 1)} MB"
end
