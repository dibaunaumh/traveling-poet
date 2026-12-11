defmodule TravelingPoet.AppLoop.TextCallsTest do
  use ExUnit.Case, async: true

  alias TravelingPoet.AppLoop.TextCalls

  # As Beatrix's run 74 wrote it on 2026-12-11 (finds shortened).
  @seen """
  <｜DSML｜ calls>
  <｜DSML｜ invoke name="journal_put_finds">
  <｜DSML｜ parameter name="entry_date" string="true">2026-12-11</｜DSML｜ parameter>
  <｜DSML｜ parameter name="destination_name" string="true">Design Museum Gent</｜DSML｜ parameter>
  <｜DSML｜ parameter name="finds" string="false">[{"name": "DING", "kind": "object"}]</｜DSML｜ parameter>
  </｜DSML｜ invoke>
  </｜DSML｜ calls>
  """

  test "reads the markup seen on prod into a tool call" do
    assert TextCalls.markup?("\n\n" <> @seen)
    assert {[call], ""} = TextCalls.extract("\n\n" <> @seen, "text-3")

    assert %{
             "id" => "text-3-0",
             "type" => "function",
             "function" => %{"name" => "journal_put_finds"}
           } = call

    assert Jason.decode!(call["function"]["arguments"]) == %{
             "entry_date" => "2026-12-11",
             "destination_name" => "Design Museum Gent",
             "finds" => [%{"name" => "DING", "kind" => "object"}]
           }
  end

  test "several calls, ASCII bars, tight spacing, and the text around them" do
    text = """
    Writing it now.
    <|DSML|function_calls>
    <|DSML|invoke name="remember"><|DSML|parameter name="fact" string="true">The tiles are blue.</|DSML|parameter></|DSML|invoke>
    <|DSML|invoke name="journal_publish"><|DSML|parameter name="entry_date">"2026-12-11"</|DSML|parameter></|DSML|invoke>
    </|DSML|function_calls>
    """

    assert {[a, b], "Writing it now."} = TextCalls.extract(text)
    assert a["function"]["name"] == "remember"
    assert Jason.decode!(a["function"]["arguments"]) == %{"fact" => "The tiles are blue."}
    assert b["function"]["name"] == "journal_publish"
    assert Jason.decode!(b["function"]["arguments"]) == %{"entry_date" => "2026-12-11"}
    assert a["id"] != b["id"]
  end

  test "a non-string value that is not JSON stays text; plain prose has no markup" do
    text =
      ~s(<｜DSML｜ invoke name="x"><｜DSML｜ parameter name="n" string="false">not json</｜DSML｜ parameter></｜DSML｜ invoke>)

    assert {[call], ""} = TextCalls.extract(text)
    assert Jason.decode!(call["function"]["arguments"]) == %{"n" => "not json"}

    refute TextCalls.markup?("Day 56, Brussels. A table | with a bar.")
    refute TextCalls.markup?(nil)
  end
end
