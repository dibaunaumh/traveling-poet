# Traveling Poet in Grafana

Traveling Poet reports to two observability systems from the **same facts**:
Alice-in-Context (AiC) and Grafana. The point is to compare them side by side:
a founder can open the same question in each and see what each makes of it.
The Grafana side is built the way a Grafana-native team would build it, not
as a straw man: PromEx metrics and its stock dashboards, OpenTelemetry traces,
logs in Loki, and dashboards kept in git.

## Where the data comes from

Every event the AiC tap sends goes through one function, `TravelingPoet.AiC.emit/1`.
It now also calls `TravelingPoet.Observability.event/1`, which turns the same
event into:

| Grafana signal | What it holds | Code |
| --- | --- | --- |
| Prometheus counters and sums (`tpoet_*_total`, `tpoet_drawing_cost_microdollars`, `tpoet_llm_*`) | each event counted by type and verb, and per poet, tool, channel and model | `lib/traveling_poet/prom_ex/poet_plugin.ex` |
| Loki, stream `events` | each event as one JSON line, labelled by `type` (a body a reader wrote is left out, as AiC drops it) | `lib/traveling_poet/observability.ex`, `observability/loki.ex` |
| a span event on the current trace | which AiC event a request produced | `lib/traveling_poet/observability.ex` |

On top of that, what a Grafana team would add anyway:

* **gauges polled from the database** every 2 minutes: today's roster per poet
  (due, published today, overdue, hours since its last page, credits), readers
  by segment and by how recently they were here, visitor counts;
* **the stock PromEx metrics and dashboards**: application, BEAM, Phoenix,
  Ecto, LiveView;
* **traces** of every request, LiveView event and query (OpenTelemetry Phoenix,
  Bandit, Ecto) over OTLP;
* **app logs** at warning and above, on the Loki stream `app`.

## The same question in each

| Founder question | AiC | Grafana |
| --- | --- | --- |
| Is the service healthy? | the forest: a tree a day, a branch per poet, leaves per tool call, fruit per page, a crown coloured by health | **Traveling Poet · Fleet health**: due / published / overdue stats, a table of poets today, runs, tool calls, errors, deliveries and reads over time, the error events |
| Where does each reader stand? | the stairs: a step per stage, columns per progress, a recency stand under each reader | **Traveling Poet · Readers**: visitor to paying funnel, recency donut, days active per reader (from Loki), readers over time |
| What does it cost to run? | suppliers: power plants wired to what they feed, OpenRouter's balance as a battery | **Traveling Poet · Costs**: drawing spend per model, estimated model spend, tokens, credits left per poet |
| What just happened? | the feed beside the twin | **Traveling Poet · Event feed**: the events as a log, filterable by type, verb and poet, and the app log |

Each dashboard links across to AiC ("Same data in Alice-in-Context").

Known differences, worth knowing before the comparison:

* **Stages.** AiC works out each reader's stage from their whole history (days
  active, first interactions). The Poet does not store that, so Grafana gets
  segments (signed in, onboarded, paid, notifications) and recency bands, and
  counts days active from the `seen` events in Loki, only as far back as Loki
  keeps logs. Reproducing AiC's stages in Grafana would mean writing that
  derivation into the app.
* **Missed poets.** AiC sees a poet that was due and did nothing because the
  roster arrives ahead of the hour. Grafana gets the same answer from the
  `tpoet_poet_overdue` gauge, which the app had to compute for it.
* **Balances.** AiC reads OpenRouter's prepaid balance with a capture plugin.
  The Grafana way is the Infinity data source calling
  `https://openrouter.ai/api/v1/credits`; it is not set up, so the Costs
  dashboard shows spend only.
* **Counters reset on deploy.** The app runs on one machine; `increase()` copes
  with the reset, but a deploy loses the events between the last scrape and the
  restart.

## Setting it up (Grafana Cloud)

Nothing is sent until these are set; each part works without the others.

1. **Create a Grafana Cloud stack** (the free tier is enough for this volume).
2. **Traces.** In the stack's *OpenTelemetry* tile, generate a token. It gives
   the OTLP endpoint and an `Authorization=Basic%20...` header. Write that
   `%20` as a plain space: the Erlang exporter splits the variable on `,` and
   `=` and does not percent-decode it, so a `%20` makes every export a 401.
3. **Logs.** From the stack's *Loki* tile: the URL, the user (a number) and a
   token with `logs:write`.
4. **Dashboards.** In Grafana, *Administration → Service accounts*: an account
   with the Editor role and a token for it (`glsa_…`; an access-policy token,
   `glc_…`, gets 401 "Invalid API key"). Grafana may take a few minutes to
   apply a new role: a boot in that window gets 403 `folders:create`, and a
   restart afterwards uploads.
5. **Metrics.** Pick a long random `METRICS_TOKEN`. In Grafana,
   *Connections → Add new connection → Metrics Endpoint*: scrape
   `https://poet.travel/metrics` every 60 s with *Bearer* auth and that token
   (paste the token without the `Bearer ` prefix). Its connection test first
   checks that the URL answers 401 without credentials, which it does.
6. Set the secrets on the app (they restart it). `fly secrets import` from a
   file keeps them out of the shell history:

   ```sh
   cat > /tmp/poet-grafana.env <<'EOF'
   OTEL_EXPORTER_OTLP_ENDPOINT=https://otlp-gateway-<zone>.grafana.net/otlp
   OTEL_EXPORTER_OTLP_HEADERS=Authorization=Basic <base64 of instance:token>
   LOKI_URL=https://logs-<zone>.grafana.net
   LOKI_USER=<loki user>
   LOKI_TOKEN=<token with logs:write>
   GRAFANA_URL=https://<stack>.grafana.net
   GRAFANA_TOKEN=<service account token>
   METRICS_TOKEN=<random>
   EOF
   fly secrets import -a traveling-poet-dev < /tmp/poet-grafana.env && rm /tmp/poet-grafana.env
   ```

   If the stack's Prometheus data source is not called `grafanacloud-prom`,
   also set `GRAFANA_PROMETHEUS_UID` to its UID, so the stock PromEx dashboards
   point at it.

On the next boot the app uploads every dashboard into a **Traveling Poet**
folder (`TravelingPoet.Observability.GrafanaDashboards`; PromEx's own uploader
named the folder by a numeric id current Grafana ignores, so it filed them at
the top level) and PromEx marks each deploy as an annotation. The dashboards in Grafana are
the ones in `priv/grafana_dashboards/`: change them by editing
`scripts/grafana_dashboards.py`, running
`python3 scripts/grafana_dashboards.py priv/grafana_dashboards`, and deploying
(an edit made in Grafana's UI is overwritten at the next boot).
`test/traveling_poet/grafana_dashboards_test.exs` fails if a panel queries a
metric the app does not export.

Self-hosted Grafana, Loki, Tempo and Prometheus work the same way: point the
same variables at them, and have Prometheus scrape `/metrics` with the bearer
token.

## Optional settings

| Variable | Default | Meaning |
| --- | --- | --- |
| `OTEL_SERVICE_NAME` | `traveling-poet` | service name on traces |
| `DEPLOY_ENV` | `prod` | `deployment_environment` label on logs and traces |
| `LOKI_APP_LOG_LEVEL` | `warning` | lowest app log level copied to Loki. Kept high because app logs can quote what a reader sent, and Grafana Cloud is a third party |

## Fly resources

**Traveling Poet · Fly resources** shows what Fly measures, not the app:
machines (CPU by mode against the shared-CPU baseline, burst credits and
throttling, load, memory, swap, network, disk, open files), the proxy
(requests by status, response time, concurrency, proxy errors), how full each
volume is, and the SQLite database beside them (queries per table, query time,
pool wait, from the app's Ecto metrics, and database errors from Loki).

Fly serves these from a Prometheus endpoint per organization. Add it in
Grafana as a Prometheus data source whose name starts with `Fly ` (the
dashboard picks it by that name, so another org is one more data source):
URL `https://api.fly.io/prometheus/<org>` and a custom header
`Authorization: FlyV1 <token>`, from `fly tokens create readonly <org>`.
Until then that dashboard is empty and the others are unaffected.

Not on it: the Tigris bucket (Tigris has no metrics endpoint) and the SQLite
file's own size (the volume's use is the nearest measure).
