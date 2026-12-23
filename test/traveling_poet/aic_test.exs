defmodule TravelingPoet.AiCTest do
  use TravelingPoet.DataCase, async: false

  import TravelingPoet.Fixtures

  alias TravelingPoet.AiC
  alias AliceInContext.Outbox

  setup do
    Application.put_env(:alice_in_context, :endpoint, "http://aic.test")
    Application.put_env(:alice_in_context, :token, "tok")
    Application.put_env(:alice_in_context, :source, "traveling-poet")
    test_pid = self()

    Req.Test.stub(AliceInContext, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:aic_batch, Jason.decode!(body)})
      Req.Test.json(%Plug.Conn{conn | status: 202}, %{status: "accepted"})
    end)

    Req.Test.allow(AliceInContext, self(), Process.whereis(Outbox))

    on_exit(fn ->
      Application.delete_env(:alice_in_context, :endpoint)
      Application.delete_env(:alice_in_context, :token)
    end)

    user = user_fixture()
    poet = poet_fixture(user)
    %{user: user, poet: poet}
  end

  defp sent do
    Outbox.flush()
    assert_receive {:aic_batch, %{"events" => events}}, 2_000
    events
  end

  test "a tool event frame becomes an activity at the poet's tool place", %{
    user: user,
    poet: poet
  } do
    AiC.tool_event(user.id, %{
      "name" => "web_search",
      "phase" => "result",
      "toolCallId" => "c1",
      "result" => "3 hits"
    })

    [ev] = sent()
    assert ev["type"] == "activity" and ev["verb"] == "tool_result"

    assert ev["actor"] == %{
             "kind" => "agent",
             "id" => "poet-#{poet.id}",
             "source" => "traveling-poet",
             "name" => poet.name
           }

    assert ev["hints"]["address"] == "Operate/inner/Fleet/poet-#{poet.id}/web_search"
    assert ev["body"] == %{"text" => "3 hits"} and ev["privacy"] == "internal"
    assert String.starts_with?(ev["id"], "evt_")
  end

  test "usage rows become metrics and turn errors become errors", %{user: user, poet: poet} do
    {:ok, _} = TravelingPoet.Usage.record(user.id, "image_gen", %{tokens_in: 12})

    {:ok, _} =
      TravelingPoet.Usage.record(user.id, "turn_error", %{
        metadata: %{"message" => "boom", "channel" => "chat"}
      })

    events = sent()
    kinds = Enum.map(events, &{&1["type"], &1["verb"]})
    assert {"metric", "image_gen"} in kinds and {"error", "turn_error"} in kinds
    metric = Enum.find(events, &(&1["verb"] == "image_gen"))
    assert metric["metrics"]["tokens_in"] == 12
    assert metric["hints"]["address"] == "Operate/inner/Fleet/poet-#{poet.id}/image_gen"
    err = Enum.find(events, &(&1["verb"] == "turn_error"))
    assert err["body"] == %{"text" => "boom"}
  end

  @drawing_supply %{
    "account" => "openrouter-main",
    "component" => "illustrations",
    "units" => 1,
    "unit" => "image"
  }

  test "a drawing carries OpenRouter's cost and its supply; the subjects stay the model alone", %{
    user: user
  } do
    AiC.illustration(user.id, "test/spot-image-model", {:ok, %{cost: 0.0197, ms: 840}})

    [ev] = sent()
    assert ev["verb"] == "generate_drawing" and ev["type"] == "activity"
    assert ev["metrics"] == %{"cost_usd" => 0.0197, "duration_ms" => 840}
    assert ev["metadata"]["supply"] == @drawing_supply

    # the forest reads the first subject that is not a tool or a model as the
    # drawing's subject, so the supplier account must not be one
    assert ev["subjects"] == [
             %{"kind" => "model", "id" => "test/spot-image-model", "source" => "openrouter"}
           ]
  end

  test "a drawing OpenRouter put no cost on still names its supply, with no cost at all", %{
    user: user
  } do
    AiC.illustration(user.id, "google/gemini-2.5-flash-image", {:ok, %{cost: nil, ms: nil}})

    [ev] = sent()
    assert ev["verb"] == "generate_drawing"
    assert ev["metadata"]["supply"] == @drawing_supply
    refute Map.has_key?(ev["metrics"] || %{}, "cost_usd")
  end

  test "a failed drawing is an error with no supply", %{user: user} do
    AiC.illustration(user.id, "test/spot-image-model", {:error, "image API returned 502"})

    [ev] = sent()
    assert ev["type"] == "error" and ev["verb"] == "generate_drawing"
    refute Map.has_key?(ev["metadata"] || %{}, "supply")
  end

  # Tagging runs after the poet's tool call succeeded, so its failure must be
  # an event of its own: in 2026-12 it failed for three weeks as log lines only.
  test "a Guide tagging failure is an error on the poet's branch, with only a short reason", %{
    poet: poet
  } do
    AiC.guide_failed(poet.id, "places", 3, {:http, 404})

    [ev] = sent()
    assert ev["type"] == "error" and ev["verb"] == "tag_places"
    assert ev["actor"]["kind"] == "agent" and ev["actor"]["id"] == "poet-#{poet.id}"
    assert ev["recipient"]["id"] == "guide"
    assert ev["body"]["text"] == "3 places not tagged: http 404"
    assert ev["metadata"] == %{"count" => 3, "reason" => "http 404"}
  end

  test "a tagging failure with no poet is still told, as the Guide's own" do
    AiC.guide_failed(nil, "topics", 1, "no usable answer")

    [ev] = sent()
    assert ev["type"] == "error" and ev["actor"]["kind"] == "service"
  end

  # The usage row a stored drawing leaves (MediaApiController): the drawing is
  # counted on generate_drawing, so this one names no supply, and Usage's
  # per-kind estimate stays in the app's own ledger.
  test "a drawing's image_gen usage row carries no supply and no estimated cost", %{user: user} do
    {:ok, row} =
      TravelingPoet.Usage.record(user.id, "image_gen", %{metadata: %{"media_id" => 7}})

    assert row.cost_cents_est > 0

    [ev] = sent()
    assert ev["verb"] == "image_gen"
    refute Map.has_key?(ev["metadata"], "supply")
    refute Map.has_key?(ev["metrics"] || %{}, "cost_cents_est")
    refute Map.has_key?(ev["metrics"] || %{}, "cost_usd")
  end

  test "reader text is human_authored, app triggers are internal", %{user: user, poet: poet} do
    AiC.turn_requested(user, "web", "Where to tomorrow?")
    AiC.turn_requested(user, "system", "/travel-and-journal")
    [chat, trigger] = sent()
    assert chat["type"] == "message" and chat["privacy"] == "human_authored"

    assert chat["actor"]["id"] == "user-#{user.id}" and
             chat["recipient"]["id"] == "poet-#{poet.id}"

    assert trigger["type"] == "activity" and trigger["privacy"] == "internal" and
             trigger["actor"]["kind"] == "system"
  end

  test "a marker is feedback from the reader", %{user: user, poet: poet} do
    entry = entry_fixture(poet)

    {:ok, _} =
      TravelingPoet.Markers.add_marker(user, entry, %{
        "kind" => "more_details",
        "target" => "text",
        "quote" => "the old bridge",
        "note" => "tell me more"
      })

    [ev] = sent()
    assert ev["type"] == "feedback" and ev["privacy"] == "human_authored"
    assert ev["subjects"] == [%{"kind" => "entry", "id" => to_string(entry.id)}]
  end

  test "opening a page is the reader's read of the entry, one per reader and day", %{
    user: user,
    poet: poet
  } do
    entry = entry_fixture(poet)
    AiC.entry_read(user, entry, "owner")
    AiC.entry_read(user.id, entry, "owner")
    [first, again] = sent()
    assert first["type"] == "activity" and first["verb"] == "read"
    assert first["actor"]["kind"] == "human" and first["actor"]["id"] == "user-#{user.id}"
    # the reader's display name rides along when the caller has the user; a bare id sends none
    assert first["actor"]["name"] == user.name and not Map.has_key?(again["actor"], "name")
    assert first["recipient"]["id"] == "poet-#{poet.id}"
    assert first["subjects"] == [%{"kind" => "entry", "id" => to_string(entry.id)}]
    assert first["metadata"]["channel"] == "owner"
    # the same id on a reload: the server keeps the first
    assert first["id"] == "evt_read_user-#{user.id}_entry-#{entry.id}_#{Date.utc_today()}"
    assert again["id"] == first["id"]
  end

  test "the page email is the poet's delivery of the entry to its reader", %{
    user: reader,
    poet: poet
  } do
    entry = published_entry_fixture(poet)
    Application.put_env(:traveling_poet, :resend_api_key, "re_test")
    on_exit(fn -> Application.delete_env(:traveling_poet, :resend_api_key) end)
    Req.Test.stub(TravelingPoet.Email, fn conn -> Req.Test.json(conn, %{"id" => "email-1"}) end)

    TravelingPoet.Email.Notifier.send_entry(poet.id, entry.id)
    events = sent()
    assert ev = Enum.find(events, &(&1["verb"] == "deliver"))
    assert ev["actor"]["id"] == "poet-#{poet.id}" and ev["recipient"]["id"] == "user-#{reader.id}"
    assert ev["subjects"] == [%{"kind" => "entry", "id" => to_string(entry.id)}]
    assert ev["metadata"]["channel"] == "email"
  end

  test "nothing is emitted when AiC is not configured", %{user: user} do
    Application.delete_env(:alice_in_context, :endpoint)
    assert AiC.tool_event(user.id, %{"name" => "x"}) == :disabled
  end
end
