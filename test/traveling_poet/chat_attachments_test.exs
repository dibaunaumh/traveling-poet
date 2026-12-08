defmodule TravelingPoet.ChatAttachmentsTest do
  use ExUnit.Case, async: true

  alias TravelingPoet.ChatAttachments

  @moduletag :tmp_dir

  test "a text file reaches the poet inside the message", %{tmp_dir: dir} do
    path = Path.join(dir, "upload")
    File.write!(path, "Day 1: Lisbon\nDay 2: Sintra")

    assert {:ok, file} = ChatAttachments.read(path, "../../plan.txt", "text/plain")
    assert file.filename == "plan.txt"
    assert file.size == 27

    poet = ChatAttachments.for_poet("Here is my plan", file)
    assert poet =~ ~r/^Here is my plan\n\n\[Your companion attached plan.txt \(27 B\)/
    assert poet =~ "-----\nDay 1: Lisbon\nDay 2: Sintra\n-----"
    assert ChatAttachments.chip(file) == %{"filename" => "plan.txt", "size" => 27}
  end

  test "a long text is cut, and says so", %{tmp_dir: dir} do
    path = Path.join(dir, "upload")
    File.write!(path, String.duplicate("a", 70_000))

    {:ok, file} = ChatAttachments.read(path, "notes.md")
    poet = ChatAttachments.for_poet("", file)
    assert poet =~ "cut to its first 60000 characters"
    assert String.length(poet) < 61_000
  end

  test "an image is named, never sent as bytes", %{tmp_dir: dir} do
    path = Path.join(dir, "upload")
    File.write!(path, <<137, 80, 78, 71, 13, 10, 26, 10, 0, 255>>)

    {:ok, file} = ChatAttachments.read(path, "photo.png", "image/png")
    assert file.text == nil

    poet = ChatAttachments.for_poet("", file)
    assert poet =~ "attached photo.png (10 B). You cannot open this kind of file"
    refute poet =~ "PNG"
  end
end
