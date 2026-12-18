defmodule TravelingPoet.ObservabilityTest do
  # Grafana gets the same facts as Alice-in-Context: every event the tap emits
  # becomes Prometheus metrics and a Loki line, and the roster and readers are
  # polled into gauges. These tests read what Grafana would scrape and receive.
  use TravelingPoet.DataCase, async: false

  import TravelingPoet.Fixtures

  alias TravelingPoet.{AiC, Journal, Repo}
  alias TravelingPoet.Observability.Loki
  alias TravelingPoet.PromEx.PoetPlugin

  setup do
    TravelingPoet.AiCStub.start()
  end

  defp set_out do
    user = user_fixture(%{sprite_provisioned: true, credits: 10})

    poet =
      poet_fixture(user, %{status: "active", settings: %{"journal_hour_utc" => 0}})

    entry = published_entry_fixture(poet, %{entry_date: Date.add(Date.utc_today(), -1)})
    yesterday = DateTime.add(DateTime.utc_now(:second), -1, :day)
    entry |> Ecto.Changeset.change(published_at: yesterday) |> Repo.update!()
    {user, poet}
  end

  describe "Prometheus metrics from the tap's events" do
    setup do
      config = Application.get_env(:traveling_poet, TravelingPoet.PromEx)

      Application.put_env(
        :traveling_poet,
        TravelingPoet.PromEx,
        Keyword.put(config, :disabled, false)
      )

      on_exit(fn -> Application.put_env(:traveling_poet, TravelingPoet.PromEx, config) end)
      start_supervised!(TravelingPoet.PromEx)
      :ok
    end

    test "daily runs, tool calls, drawings and deliveries are counted per poet, model and channel" do
      {user, poet} = set_out()
      id = "poet-#{poet.id}"

      AiC.daily_run(user.id, poet, {:ok, "done"})
      # a published run also writes its usage row, which reaches the tap as a
      # `metric` event with the same verb: it is not a second run
      TravelingPoet.Usage.record(user.id, "daily_run", %{metadata: %{"attempt_id" => 1}})
      AiC.daily_run(user.id, poet, {:error, :boom})
      AiC.tool_event(user.id, %{"name" => "web_search", "phase" => "result"})
      AiC.tool_event(user.id, %{"name" => "web_search", "phase" => "error"})
      AiC.illustration(user.id, "google/gemini-image", {:ok, %{cost: 0.04, ms: 900}})
      AiC.illustration(user.id, "google/gemini-image", {:ok, %{cost: 0.03, ms: 800}})

      entry = published_entry_fixture(poet, %{entry_date: Date.utc_today()})
      AiC.delivered(user, entry, "telegram")
      AiC.delivery_failed(user, entry, "email", {:http, 500})

      metrics = PromEx.get_metrics(TravelingPoet.PromEx)

      assert metrics =~ ~s(tpoet_daily_runs_total{poet="#{id}",status="published"} 1)
      assert metrics =~ ~s(tpoet_daily_runs_total{poet="#{id}",status="failed"} 1)
      assert metrics =~ ~s(tpoet_tool_calls_total{phase="error",tool="web_search"} 1)
      assert metrics =~ ~s(tpoet_poet_tool_calls_total{poet="#{id}",type="error"} 1)
      assert metrics =~ ~s(tpoet_drawings_total{model="google/gemini-image",type="activity"} 2)
      assert metrics =~ ~s(tpoet_drawing_cost_microdollars{model="google/gemini-image"} 70000)
      assert metrics =~ ~s(tpoet_deliveries_total{channel="telegram",status="sent"} 1)
      assert metrics =~ ~s(tpoet_deliveries_total{channel="email",status="failed"} 1)
      assert metrics =~ ~s(tpoet_errors_total{verb="deliver"} 1)
      # the stock BEAM metrics are there too
      assert metrics =~ "traveling_poet_prom_ex_beam_"
    end
  end

  describe "the roster and readers, polled" do
    setup do
      test = self()
      ref = make_ref()

      :telemetry.attach_many(
        ref,
        [[:tpoet, :poll, :poet], [:tpoet, :poll, :roster], [:tpoet, :poll, :recency]],
        fn event, measurements, meta, _ -> send(test, {event, measurements, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(ref) end)
    end

    test "a poet past its hour with nothing out is overdue, and stops being so once it publishes" do
      {_user, poet} = set_out()
      id = "poet-#{poet.id}"

      PoetPlugin.poll()
      assert_receive {[:tpoet, :poll, :poet], m, %{poet: ^id, name: name}}
      assert name == poet.name
      assert %{due: 1, published_today: 0, overdue: 1, info: 1} = m
      assert_receive {[:tpoet, :poll, :roster], %{count: 1}, %{status: "due"}}

      {:ok, entry} = Journal.upsert_entry(poet.id, Date.utc_today(), %{title: "A day"})
      {:ok, _} = Journal.publish_entry(entry)

      PoetPlugin.poll()
      assert_receive {[:tpoet, :poll, :poet], m, %{poet: ^id}}
      assert %{published_today: 1, overdue: 0} = m
      assert m.last_published >= DateTime.to_unix(DateTime.utc_now()) - 60
    end

    test "readers fall into the stairs' recency bands" do
      now = ~U[2026-12-15 12:00:00Z]
      assert PoetPlugin.band(~U[2026-12-15 01:00:00Z], now) == "today"
      assert PoetPlugin.band(~U[2026-12-09 23:00:00Z], now) == "this_week"
      assert PoetPlugin.band(~U[2026-11-16 10:00:00Z], now) == "this_month"
      assert PoetPlugin.band(~U[2026-11-15 10:00:00Z], now) == "older"
      assert PoetPlugin.band(nil, now) == "never"
    end
  end

  describe "the events stream in Loki" do
    setup do
      config = Application.get_env(:traveling_poet, :loki)

      Application.put_env(:traveling_poet, :loki,
        url: "http://loki.test",
        user: "123",
        token: "tok",
        env: "test",
        req_options: [plug: {Req.Test, Loki}]
      )

      test = self()

      Req.Test.stub(Loki, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:loki, Plug.Conn.get_req_header(conn, "authorization"), Jason.decode!(body)})
        Plug.Conn.send_resp(conn, 204, "")
      end)

      Req.Test.allow(Loki, self(), Process.whereis(Loki))

      on_exit(fn ->
        Loki.flush()
        Application.put_env(:traveling_poet, :loki, config)
      end)
    end

    test "each event is one JSON line, labelled by type, without what a reader wrote" do
      {user, poet} = set_out()

      AiC.feedback_message(user.id, "my private complaint", kind: "broken")
      AiC.daily_run(user.id, poet, {:ok, "done"})
      Loki.flush()

      assert_receive {:loki, [auth], %{"streams" => streams}}
      assert auth == "Basic " <> Base.encode64("123:tok")

      feedback = Enum.find(streams, &(&1["stream"]["type"] == "feedback"))

      assert feedback["stream"] == %{
               "service_name" => "traveling-poet",
               "deployment_environment" => "test",
               "stream" => "events",
               "type" => "feedback"
             }

      [[ts, line]] = feedback["values"]
      assert String.to_integer(ts) > 0
      line = Jason.decode!(line)
      assert line["verb"] == "feedback"
      assert line["poet"] == "poet-#{poet.id}"
      assert line["metadata"]["sentiment"] == "negative"
      refute Map.has_key?(line, "body")
      refute Jason.encode!(streams) =~ "private complaint"

      run = Enum.find(streams, &(&1["stream"]["type"] == "activity"))
      [[_, line]] = run["values"]
      assert %{"verb" => "daily_run", "body" => "published"} = Jason.decode!(line)
    end
  end
end
