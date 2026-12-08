defmodule TravelingPoet.Journal.LineBreaksTest do
  use TravelingPoet.DataCase, async: false

  import TravelingPoet.Fixtures
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias TravelingPoet.Journal
  alias TravelingPoet.Journal.{LineBreaks, Section}
  alias TravelingPoetWeb.NotebookComponents

  @escaped "The wall is a door,\\nnot a line —\\n\\nThe neighbourhood chooses you"
  @real "The wall is a door,\nnot a line —\n\nThe neighbourhood chooses you"

  defp render_section(kind, body) do
    render_component(&NotebookComponents.section/1,
      section: %{kind: kind, title: nil, body: body, position: 0, media_id: nil, metadata: %{}},
      media: nil
    )
  end

  test "a body escaped whole gets its line breaks; one with real breaks is left alone" do
    assert LineBreaks.unescape(@escaped) == @real
    assert LineBreaks.unescape("one\\r\\ntwo\n") == "one\ntwo\n"
    assert LineBreaks.unescape(@real) == @real

    mentions = "In C, `\\n` ends a line.\n\nThe museum prints one on its door."
    assert LineBreaks.unescape(mentions) == mentions
    assert LineBreaks.unescape(nil) == nil
  end

  test "sections are stored with real line breaks" do
    entry = entry_fixture(poet_fixture(user_fixture()))

    {:ok, [poem, prose]} =
      Journal.replace_sections(entry, [
        %{kind: "poem", body: @escaped},
        %{"kind" => "description", "body" => "First paragraph.\\n\\nSecond paragraph."}
      ])

    assert poem.body == @real
    assert prose.body == "First paragraph.\n\nSecond paragraph."
  end

  test "repair fixes stored rows, and only on commit" do
    entry = entry_fixture(poet_fixture(user_fixture()))

    {:ok, [poem, fine]} =
      Journal.replace_sections(entry, [
        %{kind: "poem", body: "x"},
        %{kind: "description", body: "Says `\\n` here.\n\nAnd goes on."}
      ])

    Repo.update_all(from(s in Section, where: s.id == ^poem.id), set: [body: @escaped])

    assert %{sections: [{_, id, "poem"}], committed: false} = LineBreaks.repair()
    assert id == poem.id
    assert Repo.get!(Section, poem.id).body == @escaped

    assert %{committed: true} = LineBreaks.repair(commit: true)
    assert Repo.get!(Section, poem.id).body == @real
    assert Repo.get!(Section, fine.id).body == fine.body
    assert %{sections: []} = LineBreaks.repair()
  end

  test "a poem keeps its lines on the page; prose still flows" do
    assert render_section("poem", @real) =~ ~r/a door,<br>\nnot a line/
    refute render_section("description", @real) =~ "<br>"
  end

  test "a poem's breaks add nothing to the text the markers count" do
    text = fn html -> String.replace(html, ~r/<[^>]*>/, "") end

    for body <- [@real, "Two spaces,  \nthen a plain\nbreak"] do
      {:safe, flowed} = NotebookComponents.raw_markdown(body)
      {:safe, broken} = NotebookComponents.raw_markdown(body, [], [], hard_breaks: true)
      assert text.(broken) == text.(flowed)
      refute broken =~ ~r/<br>\s*<br>/
    end
  end

  # A poet set its poem in from the margin by four spaces. To markdown that
  # is a code block: every stanza after the first came out in a monospace
  # box that ran off the page (2026-12-07).
  test "a poem whose lines are indented is still a poem, not a code block" do
    body =
      "I have not been to where the spirit houses stand,\n" <>
        "    nor seen the *Chao Phraya* at dusk.\n\n" <>
        "    An angel lies on a museum floor,\n" <>
        "    its wings too small.\n\n" <>
        "\tPerhaps the distance\n" <>
        "\tis the whole point."

    html = render_section("poem", body)

    refute html =~ "<pre"
    refute html =~ "<code"
    # three stanzas, each line kept, and the emphasis read
    assert length(String.split(html, "<p>")) == 4
    assert html =~ ~r{An angel lies on a museum floor,<br\s*/?>\s*its wings too small\.}
    assert html =~ ~r{Perhaps the distance<br\s*/?>\s*is the whole point\.}
    assert html =~ "<em>Chao Phraya</em>"
  end

  test "prose indented after a blank line is prose; a fenced block stays as written" do
    html = render_section("description", "First.\n\n    Second, set in.\n\n```\nkept\n```\n")

    assert html =~ "<p>Second, set in.</p>"
    assert html =~ ~r{<pre[^>]*><code[^>]*>kept}
  end
end
