"""Generates Traveling Poet's Grafana dashboards into priv/grafana_dashboards/."""
import json, sys, os

OUT = sys.argv[1]
AIC = "https://alice-in-context-dev.fly.dev/feed?org=tpoet"
PROM = {"type": "prometheus", "uid": "${prometheus}"}
LOKI = {"type": "loki", "uid": "${loki}"}
SEL = 'service_name="traveling-poet"'

_id = [0]


def nid():
    _id[0] += 1
    return _id[0]


def links():
    return [
        {"title": "Traveling Poet", "type": "dashboards", "tags": ["traveling-poet"], "asDropdown": False,
         "includeVars": False, "keepTime": True},
        {"title": "Same data in Alice-in-Context", "type": "link", "url": AIC, "targetBlank": True,
         "icon": "external link", "tooltip": "The forest, the stairs and the feed, from the same events"},
    ]


def ds_vars(loki=False):
    v = [{"name": "prometheus", "label": "Metrics", "type": "datasource", "query": "prometheus",
          "current": {}, "hide": 0, "refresh": 1, "regex": "", "includeAll": False, "multi": False}]
    if loki:
        v.append({"name": "loki", "label": "Logs", "type": "datasource", "query": "loki",
                  "current": {}, "hide": 0, "refresh": 1, "regex": "", "includeAll": False, "multi": False})
    return v


def prom(expr, legend="", instant=False, fmt="time_series", interval=None, ref="A"):
    t = {"datasource": PROM, "expr": expr, "legendFormat": legend, "refId": ref, "range": not instant,
         "instant": instant, "format": fmt}
    if interval:
        t["interval"] = interval
    return t


def loki(expr, legend="", ref="A", qtype="range"):
    return {"datasource": LOKI, "expr": expr, "legendFormat": legend, "refId": ref, "queryType": qtype}


def grid(x, y, w, h):
    return {"x": x, "y": y, "w": w, "h": h}


def stat(title, expr, x, y, w=4, h=4, unit="none", red_above=None, today=True, desc="", decimals=None,
         color="blue"):
    steps = [{"color": color, "value": None}]
    if red_above is not None:
        steps = [{"color": "green", "value": None}, {"color": "red", "value": red_above}]
    p = {"id": nid(), "type": "stat", "title": title, "description": desc, "datasource": PROM,
         "gridPos": grid(x, y, w, h), "targets": [prom(expr, instant=True)],
         "fieldConfig": {"defaults": {"unit": unit, "thresholds": {"mode": "absolute", "steps": steps},
                                      "color": {"mode": "thresholds"}}, "overrides": []},
         "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                     "colorMode": "background" if red_above is not None else "value", "graphMode": "none",
                     "textMode": "value", "justifyMode": "center", "orientation": "auto"}}
    if decimals is not None:
        p["fieldConfig"]["defaults"]["decimals"] = decimals
    if today:
        p["timeFrom"] = "now/d"
        p["hideTimeOverride"] = False
    return p


def ts(title, targets, x, y, w=12, h=8, unit="none", bars=False, stack=False, desc="", ds=PROM):
    custom = {"drawStyle": "bars" if bars else "line", "fillOpacity": 80 if bars else 10, "lineWidth": 1,
              "showPoints": "never", "stacking": {"mode": "normal" if stack else "none", "group": "A"},
              "spanNulls": True}
    return {"id": nid(), "type": "timeseries", "title": title, "description": desc, "datasource": ds,
            "gridPos": grid(x, y, w, h), "targets": targets,
            "fieldConfig": {"defaults": {"unit": unit, "custom": custom, "color": {"mode": "palette-classic"}},
                            "overrides": []},
            "options": {"legend": {"displayMode": "list", "placement": "bottom", "showLegend": True},
                        "tooltip": {"mode": "multi", "sort": "desc"}}}


def logs(title, expr, x, y, w=24, h=10, desc=""):
    return {"id": nid(), "type": "logs", "title": title, "description": desc, "datasource": LOKI,
            "gridPos": grid(x, y, w, h), "targets": [loki(expr)],
            "options": {"showTime": True, "wrapLogMessage": True, "sortOrder": "Descending",
                        "enableLogDetails": True, "prettifyLogMessage": False, "dedupStrategy": "none"}}


def row(title, y):
    return {"id": nid(), "type": "row", "title": title, "collapsed": False, "gridPos": grid(0, y, 24, 1),
            "panels": []}


def text(title, content, x, y, w=24, h=4):
    return {"id": nid(), "type": "text", "title": title, "gridPos": grid(x, y, w, h),
            "options": {"mode": "markdown", "content": content}}


def dashboard(uid, title, desc, panels, loki=False, time_from="now-7d", extra_vars=()):
    return {"uid": uid, "title": title, "description": desc, "tags": ["traveling-poet"], "timezone": "utc",
            "editable": True, "graphTooltip": 1, "schemaVersion": 39, "version": 1, "refresh": "1m",
            "time": {"from": time_from, "to": "now"}, "links": links(),
            "templating": {"list": ds_vars(loki) + list(extra_vars)}, "annotations": {"list": []},
            "panels": panels}


# --------------------------------------------------------------- fleet ----
def fleet():
    _id[0] = 0
    p = [row("Today", 0),
         stat("Poets due", "sum(max by (poet) (tpoet_poet_due))", 0, 1, today=False,
              desc="Poets on today's roster that can run (not paused, not out of credits)."),
         stat("Published today", "sum(max by (poet) (tpoet_poet_published_today))", 4, 1, today=False,
              color="green"),
         stat("Overdue now", "sum(max by (poet) (tpoet_poet_overdue))", 8, 1, today=False, red_above=1,
              desc="Due, past their hour, and nothing published yet."),
         stat("Failed daily runs", 'sum(increase(tpoet_daily_runs_total{status="failed"}[$__range])) or vector(0)',
              12, 1, red_above=1, decimals=0),
         stat("Tool errors", 'sum(increase(tpoet_poet_tool_calls_total{type="error"}[$__range])) or vector(0)',
              16, 1, red_above=1, decimals=0),
         stat("Failed deliveries", 'sum(increase(tpoet_deliveries_total{status="failed"}[$__range])) or vector(0)',
              20, 1, red_above=1, decimals=0)]

    table = {"id": nid(), "type": "table", "title": "Poets today", "datasource": PROM,
             "description": "One row per poet on today's roster. Hours since its last page; tool calls and errors over the last 24 h.",
             "gridPos": grid(0, 5, 24, 10),
             "targets": [
                 prom("max by (poet, name) (tpoet_poet_info)", instant=True, fmt="table", ref="A"),
                 prom("max by (poet) (tpoet_poet_due)", instant=True, fmt="table", ref="B"),
                 prom("max by (poet) (tpoet_poet_published_today)", instant=True, fmt="table", ref="C"),
                 prom("max by (poet) (tpoet_poet_overdue)", instant=True, fmt="table", ref="D"),
                 prom("(time() - max by (poet) (tpoet_poet_last_published_timestamp_seconds)) / 3600",
                      instant=True, fmt="table", ref="E"),
                 prom("max by (poet) (tpoet_poet_credits)", instant=True, fmt="table", ref="F"),
                 prom("sum by (poet) (increase(tpoet_poet_tool_calls_total[1d]))", instant=True, fmt="table",
                      ref="G"),
                 prom('sum by (poet) (increase(tpoet_poet_tool_calls_total{type="error"}[1d]))', instant=True,
                      fmt="table", ref="H")],
             "transformations": [
                 {"id": "merge", "options": {}},
                 {"id": "organize", "options": {
                     "excludeByName": {"Time": True, "Value #A": True},
                     "indexByName": {"name": 0, "poet": 1, "Value #B": 2, "Value #C": 3, "Value #D": 4,
                                     "Value #E": 5, "Value #F": 6, "Value #G": 7, "Value #H": 8},
                     "renameByName": {"name": "Poet", "poet": "Id", "Value #B": "Due", "Value #C": "Published",
                                      "Value #D": "Overdue", "Value #E": "Hours since last page",
                                      "Value #F": "Credits", "Value #G": "Tool calls (24h)",
                                      "Value #H": "Tool errors (24h)"}}},
                 {"id": "sortBy", "options": {"sort": [{"field": "Overdue", "desc": True}]}}],
             "fieldConfig": {"defaults": {"custom": {"align": "auto", "cellOptions": {"type": "auto"}}},
                             "overrides": [
                                 {"matcher": {"id": "byName", "options": "Overdue"},
                                  "properties": [{"id": "custom.cellOptions", "value": {"type": "color-background"}},
                                                 {"id": "thresholds", "value": {"mode": "absolute", "steps": [
                                                     {"color": "transparent", "value": None},
                                                     {"color": "red", "value": 1}]}}]},
                                 {"matcher": {"id": "byName", "options": "Hours since last page"},
                                  "properties": [{"id": "decimals", "value": 1},
                                                 {"id": "custom.cellOptions", "value": {"type": "color-text"}},
                                                 {"id": "thresholds", "value": {"mode": "absolute", "steps": [
                                                     {"color": "green", "value": None},
                                                     {"color": "orange", "value": 26},
                                                     {"color": "red", "value": 48}]}}]},
                                 {"matcher": {"id": "byName", "options": "Tool errors (24h)"},
                                  "properties": [{"id": "decimals", "value": 0},
                                                 {"id": "custom.cellOptions", "value": {"type": "color-text"}},
                                                 {"id": "thresholds", "value": {"mode": "absolute", "steps": [
                                                     {"color": "text", "value": None},
                                                     {"color": "red", "value": 1}]}}]},
                                 {"matcher": {"id": "byName", "options": "Tool calls (24h)"},
                                  "properties": [{"id": "decimals", "value": 0}]}]},
             "options": {"showHeader": True, "cellHeight": "sm"}}
    p.append(table)

    p += [row("Over time", 15),
          ts("Daily runs per day", [prom("sum by (status) (increase(tpoet_daily_runs_total[1d]))", "{{status}}",
                                         interval="1d")], 0, 16, bars=True, stack=True),
          ts("Tool calls by tool", [prom("sum by (tool) (increase(tpoet_tool_calls_total[$__interval]))", "{{tool}}",
                                         interval="1h")], 12, 16, bars=True, stack=True),
          ts("Errors by kind", [prom("sum by (verb) (increase(tpoet_errors_total[$__interval]))", "{{verb}}",
                                     interval="1h")], 0, 24, bars=True, stack=True),
          ts("Deliveries per day", [prom("sum by (channel, status) (increase(tpoet_deliveries_total[1d]))",
                                         "{{channel}} {{status}}", interval="1d")], 12, 24, bars=True, stack=True),
          ts("Pages read per day", [prom("sum by (channel) (increase(tpoet_reads_total[1d]))", "{{channel}}",
                                         interval="1d")], 0, 32, bars=True, stack=True),
          ts("Feedback per day", [prom("sum by (verb, sentiment) (increase(tpoet_feedback_total[1d]))",
                                       "{{verb}} {{sentiment}}", interval="1d")], 12, 32, bars=True, stack=True),
          row("What went wrong", 40),
          logs("Error events", '{%s, stream="events", type="error"} | json | line_format "{{.verb}} · {{.poet}} — {{.body}}"' % SEL,
               0, 41, h=10)]
    return dashboard("tpoet-fleet", "Traveling Poet · Fleet health",
                     "Is the service healthy? The same question AiC answers with the forest.", p, loki=True)


# ------------------------------------------------------------- readers ----
def readers():
    _id[0] = 0
    seg = lambda s: 'max(tpoet_users{segment="%s"})' % s
    p = [row("Now", 0),
         stat("Visitors today", 'max(tpoet_visitors{window="today"})', 0, 1, today=False),
         stat("Visitor-days, 7 days", 'max(tpoet_visitors{window="7d"})', 4, 1, today=False),
         stat("Readers", seg("all"), 8, 1, today=False),
         stat("Onboarded", seg("onboarded"), 12, 1, today=False),
         stat("Paid", seg("paid"), 16, 1, today=False, color="green"),
         stat("Here today", 'max(tpoet_users_by_recency{band="today"})', 20, 1, today=False, color="green")]
    funnel = {"id": nid(), "type": "bargauge", "title": "From visitor to paying reader", "datasource": PROM,
              "gridPos": grid(0, 5, 12, 8),
              "targets": [prom('max(tpoet_visitors{window="7d"})', "visitor-days (7d)", instant=True, ref="A"),
                          prom(seg("all"), "signed in", instant=True, ref="B"),
                          prom(seg("onboarded"), "onboarded", instant=True, ref="C"),
                          prom('max(tpoet_users{segment=~"telegram|push"})', "set up notifications", instant=True, ref="D"),
                          prom(seg("paid"), "paid", instant=True, ref="E")],
              "fieldConfig": {"defaults": {"color": {"mode": "continuous-BlYlRd"}, "min": 0}, "overrides": []},
              "options": {"orientation": "horizontal", "displayMode": "gradient", "showUnfilled": True,
                          "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}}
    recency = {"id": nid(), "type": "piechart", "title": "When readers were last here", "datasource": PROM,
               "gridPos": grid(12, 5, 12, 8),
               "targets": [prom("max by (band) (tpoet_users_by_recency)", "{{band}}", instant=True)],
               "fieldConfig": {"defaults": {"color": {"mode": "palette-classic"}}, "overrides": [
                   {"matcher": {"id": "byName", "options": n}, "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]}
                   for n, c in [("today", "green"), ("this_week", "yellow"), ("this_month", "orange"),
                                ("older", "gray"), ("never", "dark-gray")]]},
               "options": {"pieType": "donut", "legend": {"displayMode": "table", "placement": "right",
                                                          "values": ["value"]},
                           "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}}
    p += [funnel, recency]
    active = {"id": nid(), "type": "table", "title": "Readers: days active in the time range", "datasource": LOKI,
              "description": "Distinct days each reader opened the app, counted from the `seen` events in Loki. Limited to Loki's retention: AiC keeps each reader's whole history instead.",
              "gridPos": grid(0, 13, 12, 10),
              "targets": [loki('sum by (actor_name, actor_id) (count_over_time({%s, stream="events", type="activity"} | json | verb="seen" [$__range]))' % SEL,
                               qtype="instant")],
              "transformations": [{"id": "organize", "options": {"excludeByName": {"Time": True},
                                                                  "renameByName": {"actor_name": "Reader", "actor_id": "Id", "Value #A": "Days active"}}},
                                  {"id": "sortBy", "options": {"sort": [{"field": "Days active", "desc": True}]}}],
              "options": {"showHeader": True, "cellHeight": "sm"}}
    p += [active,
          ts("Readers over time", [prom("max by (segment) (tpoet_users)", "{{segment}}")], 12, 13, h=10),
          row("Activity", 23),
          ts("Readers here today", [prom('max(tpoet_users_by_recency{band="today"})', "today"),
                                    prom('max(tpoet_users_by_recency{band="this_week"})', "this week", ref="B")],
             0, 24),
          ts("Reads, chats and interactions per day",
             [prom('sum by (verb) (increase(tpoet_events_total{verb=~"read|interact|chat|seen"}[1d]))', "{{verb}}",
                   interval="1d")], 12, 24, bars=True, stack=True)]
    return dashboard("tpoet-readers", "Traveling Poet · Readers",
                     "Where each reader stands. The same question AiC answers with the stairs.", p, loki=True,
                     time_from="now-30d")


# --------------------------------------------------------------- costs ----
def costs():
    _id[0] = 0
    usd = "sum(increase(tpoet_drawing_cost_microdollars[$__range])) / 1e6"
    llm = "sum(increase(tpoet_llm_cost_cents[$__range])) / 100"
    p = [row("Spend", 0),
         stat("Drawings today", usd, 0, 1, unit="currencyUSD", decimals=2),
         stat("Drawings, range", usd, 4, 1, unit="currencyUSD", today=False, decimals=2),
         stat("Model use today (est.)", llm, 8, 1, unit="currencyUSD", decimals=2),
         stat("Model use, range (est.)", llm, 12, 1, unit="currencyUSD", today=False, decimals=2),
         stat("Drawings made, range", "sum(increase(tpoet_drawings_total[$__range]))", 16, 1, today=False, decimals=0),
         stat("Drawing failures, range", 'sum(increase(tpoet_drawings_total{type="error"}[$__range])) or vector(0)',
              20, 1, today=False, red_above=1, decimals=0),
         ts("Drawing spend per day, by model",
            [prom("sum by (model) (increase(tpoet_drawing_cost_microdollars[1d])) / 1e6", "{{model}}", interval="1d")],
            0, 5, unit="currencyUSD", bars=True, stack=True),
         ts("Model spend per day, by use (estimate)",
            [prom("sum by (verb) (increase(tpoet_llm_cost_cents[1d])) / 100", "{{verb}}", interval="1d")],
            12, 5, unit="currencyUSD", bars=True, stack=True),
         ts("Tokens per day", [prom("sum(increase(tpoet_llm_tokens_in_total[1d]))", "in", interval="1d"),
                               prom("sum(increase(tpoet_llm_tokens_out_total[1d]))", "out", interval="1d", ref="B")],
            0, 13, bars=True),
         ts("Credits left per poet", [prom("max by (poet) (tpoet_poet_credits)", "{{poet}}")], 12, 13),
         text("Supplier balances",
              "AiC shows OpenRouter's prepaid balance as a battery and Apple's membership as a renewal (dec-018, dec-019). "
              "In Grafana the native way is the **Infinity** data source calling `https://openrouter.ai/api/v1/credits` "
              "with the key; it is not set up here, so this dashboard shows spend only.", 0, 21, h=3)]
    return dashboard("tpoet-costs", "Traveling Poet · Costs", "What the poets cost to run. AiC's suppliers view.",
                     p, time_from="now-30d")


# ---------------------------------------------------------------- feed ----
def feed():
    _id[0] = 0
    types = ["activity", "error", "feedback", "task", "message", "state", "metric"]
    tvar = {"name": "type", "label": "Type", "type": "custom", "multi": True, "includeAll": True,
            "allValue": ".+", "query": ",".join(types),
            "current": {"selected": True, "text": ["All"], "value": ["$__all"]},
            "options": [{"selected": False, "text": t, "value": t} for t in types], "hide": 0}
    vvar = {"name": "verb", "label": "Verb (regex)", "type": "textbox", "query": ".*",
            "current": {"text": ".*", "value": ".*"}, "hide": 0}
    pvar = {"name": "poet", "label": "Poet id (regex)", "type": "textbox", "query": ".*",
            "current": {"text": ".*", "value": ".*"}, "hide": 0}
    base = '{%s, stream="events", type=~"$type"} | json | verb=~"$verb" | poet=~"$poet"' % SEL
    p = [ts("Events by type", [loki('sum by (type) (count_over_time(%s [$__auto]))' % base, "{{type}}")], 0, 0,
            w=24, h=7, bars=True, stack=True, ds=LOKI),
         logs("Events", base + ' | line_format "{{.type}} · {{.verb}} · {{.poet}}{{.actor_name}} → {{.recipient_id}} — {{.body}}"',
              0, 7, h=16, desc="Every event the app told Alice-in-Context, as it told it (bodies a reader wrote are left out)."),
         logs("App log (warnings and errors)", '{%s, stream="app"}' % SEL, 0, 23, h=8)]
    return dashboard("tpoet-feed", "Traveling Poet · Event feed",
                     "The events Alice-in-Context receives, as a log. AiC's feed beside the twin.", p, loki=True,
                     time_from="now-24h", extra_vars=[tvar, vvar, pvar])



# ----------------------------------------------------------------- fly ----
# Fly.io's own metrics for the app's machines, proxy and volumes (from the
# per-org Prometheus at api.fly.io/prometheus/<org>, added in Grafana as a
# data source named "Fly <org>"), with the app's database metrics and log
# beside them. The Fly data source is picked by name, so another org's is
# one more "Fly ..." data source away.
FLY = {"type": "prometheus", "uid": "${fly}"}
APPM = {"type": "prometheus", "uid": "${metrics}"}
F = 'app=~"$app", instance=~"$instance"'
RI = "$__rate_interval"


def fly():
    _id[0] = 0
    panels = []

    def row(title, y):
        panels.append({"type": "row", "title": title, "id": nid(), "collapsed": False,
                       "gridPos": grid(0, y, 24, 1), "panels": []})

    def tgt(expr, legend="", ds=FLY, ref="A", instant=False, table=False):
        t = {"refId": ref, "datasource": ds, "expr": expr, "legendFormat": legend or "__auto"}
        if instant:
            t["instant"] = True
            t["range"] = False
        if table:
            t["format"] = "table"
        return t

    def stat(title, expr, unit, x, y, w=3, h=4, desc="", thresholds=None, decimals=None, ds=FLY):
        p = {"type": "stat", "title": title, "id": nid(), "datasource": ds, "description": desc,
             "gridPos": grid(x, y, w, h), "targets": [tgt(expr, ds=ds)],
             "options": {"reduceOptions": {"calcs": ["lastNotNull"], "values": False},
                         "colorMode": "value", "graphMode": "area", "textMode": "auto"},
             "fieldConfig": {"defaults": {"unit": unit,
                                          "thresholds": {"mode": "absolute",
                                                         "steps": thresholds or [{"color": "green", "value": None}]}},
                             "overrides": []}}
        if decimals is not None:
            p["fieldConfig"]["defaults"]["decimals"] = decimals
        panels.append(p)

    def ts(title, targets, unit, x, y, w=12, h=8, desc="", stack=False, overrides=None, minv=None, ds=FLY):
        d = {"unit": unit, "custom": {"fillOpacity": 25 if stack else 8, "lineWidth": 1,
                                      "stacking": {"mode": "normal" if stack else "none"},
                                      "showPoints": "never"}}
        if minv is not None:
            d["min"] = minv
        panels.append({"type": "timeseries", "title": title, "id": nid(), "datasource": ds,
                       "description": desc, "gridPos": grid(x, y, w, h), "targets": targets,
                       "options": {"legend": {"displayMode": "list", "placement": "bottom"},
                                   "tooltip": {"mode": "multi", "sort": "desc"}},
                       "fieldConfig": {"defaults": d, "overrides": overrides or []}})

    def right_axis(name, unit):
        return {"matcher": {"id": "byName", "options": name},
                "properties": [{"id": "custom.axisPlacement", "value": "right"},
                               {"id": "unit", "value": unit},
                               {"id": "custom.fillOpacity", "value": 0}]}

    def line_only(name):
        return {"matcher": {"id": "byName", "options": name},
                "properties": [{"id": "custom.fillOpacity", "value": 0},
                               {"id": "custom.lineStyle", "value": {"fill": "dash", "dash": [6, 4]}},
                               {"id": "custom.stacking", "value": {"mode": "none"}},
                               {"id": "color", "value": {"mode": "fixed", "fixedColor": "text"}}]}

    def named(e):
        return f'label_replace({e}, "mount", "machine disk", "mount", "/.fly-upper-layer")'

    CPU_BUSY = f'sum(rate(fly_instance_cpu{{{F}, mode!~"idle|guest|guest_nice"}}[{RI}]))'
    NCPU = f'count(fly_instance_cpu{{{F}, mode="idle"}})'
    VOL = 'mount!="/.fly-upper-layer"'

    def named(e):
        return f'label_replace({e}, "mount", "machine disk", "mount", "/.fly-upper-layer")'

    # ---------------- Servers ----------------
    y = 0
    row("Servers", y); y += 1
    stat("Machines running", f"sum(fly_instance_up{{{F}}})", "none", 0, y,
         thresholds=[{"color": "red", "value": None}, {"color": "green", "value": 1}])
    stat("CPUs", f"count(count by (instance, cpu_id) (fly_instance_cpu{{{F}}}))", "none", 3, y,
         desc="Virtual CPUs across the selected machines.")
    stat("CPU baseline", f"max(fly_instance_cpu_baseline{{{F}}}) * 100", "percent", 6, y,
         desc="A shared CPU may run at this share of a core indefinitely; above it, the machine spends burst credits and is throttled when they run out.")
    stat("Memory", f"sum(fly_instance_memory_mem_total{{{F}}})", "bytes", 9, y)
    stat("CPU busy", f"{CPU_BUSY} / {NCPU}", "percent", 12, y,
         desc="Share of all cores busy (user, system, steal, iowait...) over the last few minutes.",
         thresholds=[{"color": "green", "value": None}, {"color": "orange", "value": 50}, {"color": "red", "value": 85}],
         decimals=1)
    stat("Burst credits left", f"min(fly_instance_cpu_balance{{{F}}}) / 100", "s", 15, y,
         desc="Seconds of a full core the machine may still burst above its baseline. At 0 it is throttled to the baseline.",
         thresholds=[{"color": "red", "value": None}, {"color": "orange", "value": 60}, {"color": "green", "value": 300}])
    stat("Memory used", f"100 * (1 - sum(fly_instance_memory_mem_available{{{F}}}) / sum(fly_instance_memory_mem_total{{{F}}}))",
         "percent", 18, y,
         thresholds=[{"color": "green", "value": None}, {"color": "orange", "value": 75}, {"color": "red", "value": 90}],
         decimals=1)
    stat("Uptime", f"min(fly_instance_uptime_seconds{{{F}}})", "s", 21, y,
         desc="Time since the most recent machine (re)start: a deploy or a crash resets it.")
    y += 4

    ts("CPU by mode (% of all cores)",
       [tgt(f'sum by (mode) (rate(fly_instance_cpu{{{F}, mode!~"idle|guest|guest_nice"}}[{RI}])) / scalar({NCPU})', "{{mode}}"),
        tgt(f"max(fly_instance_cpu_baseline{{{F}}}) * 100", "baseline", ref="B")],
       "percent", 0, y, stack=True, minv=0, overrides=[line_only("baseline")],
       desc="steal = time the host gave to other machines; iowait = waiting on disk.")
    ts("Burst credits and throttling",
       [tgt(f"fly_instance_cpu_balance{{{F}}} / 100", "credits left {{instance}}"),
        tgt(f"rate(fly_instance_cpu_throttle{{{F}}}[{RI}])", "throttled {{instance}}", ref="B")],
       "s", 12, y, minv=0, overrides=[right_axis("throttled {{instance}}", "short")],
       desc="Credits fall while the CPU runs above its baseline. Throttling starts when they reach zero.")
    y += 8
    ts("Load average",
       [tgt(f"max by (minutes) (fly_instance_load_average{{{F}}})", "{{minutes}} min")],
       "short", 0, y, minv=0, desc="Runnable tasks; above the CPU count, work is queuing.")
    ts("Memory",
       [tgt(f"sum(fly_instance_memory_mem_total{{{F}}} - fly_instance_memory_mem_available{{{F}}})", "used"),
        tgt(f"sum(fly_instance_memory_cached{{{F}}} + fly_instance_memory_buffers{{{F}}})", "cache and buffers", ref="B"),
        tgt(f"sum(fly_instance_memory_mem_free{{{F}}})", "free", ref="C"),
        tgt(f"sum(fly_instance_memory_mem_total{{{F}}})", "total", ref="D")],
       "bytes", 12, y, minv=0, overrides=[line_only("total")])
    y += 8
    ts("Swap and memory pressure",
       [tgt(f"sum(fly_instance_memory_swap_total{{{F}}} - fly_instance_memory_swap_free{{{F}}})", "swap used"),
        tgt(f'max(fly_instance_memory_pressure_some{{{F}, pressure_duration="avg60"}})', "stalled on memory (some)", ref="B"),
        tgt(f'max(fly_instance_memory_pressure_full{{{F}, pressure_duration="avg60"}})', "stalled on memory (full)", ref="C")],
       "bytes", 0, y, minv=0,
       overrides=[right_axis("stalled on memory (some)", "percent"), right_axis("stalled on memory (full)", "percent")],
       desc="Memory pressure is the share of time tasks waited for memory (last minute). Machines with no swap configured show 0 swap.")
    ts("Network",
       [tgt(f'sum(rate(fly_instance_net_recv_bytes{{{F}, device="eth0"}}[{RI}]))', "in"),
        tgt(f'-sum(rate(fly_instance_net_sent_bytes{{{F}, device="eth0"}}[{RI}]))', "out", ref="B")],
       "Bps", 12, y, desc="Out is drawn below the axis.")
    y += 8
    ts("Disk I/O",
       [tgt(f"sum by (device) (rate(fly_instance_disk_reads_completed{{{F}}}[{RI}]))", "reads {{device}}"),
        tgt(f"-sum by (device) (rate(fly_instance_disk_writes_completed{{{F}}}[{RI}]))", "writes {{device}}", ref="B")],
       "iops", 0, y, desc="Operations per second by disk; writes below the axis. The volume is one of the vd* devices.")
    ts("Open files",
       [tgt(f"sum(fly_instance_filefd_allocated{{{F}}})", "open"),
        tgt(f"sum(fly_instance_filefd_maximum{{{F}}})", "limit", ref="B")],
       "short", 12, y, minv=0, overrides=[line_only("limit")])
    y += 8

    # ---------------- Traffic & errors ----------------
    row("Traffic and errors", y); y += 1
    ts("Requests by status (Fly proxy)",
       [tgt(f'sum by (status) (rate(fly_edge_http_responses_count{{app=~"$app"}}[{RI}]))', "{{status}}")],
       "reqps", 0, y, stack=True, minv=0, desc="Everything Fly's proxy answered for the app, by HTTP status.",
       overrides=[{"matcher": {"id": "byRegexp", "options": f"^{c}..$"},
                   "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": col}}]}
                  for c, col in [("1", "#B877D9"), ("2", "#73BF69"), ("3", "#5794F2"), ("4", "#FF9830"), ("5", "#F2495C")]])
    ts("Response time (Fly proxy)",
       [tgt(f'histogram_quantile(0.5, sum by (le) (rate(fly_edge_http_response_time_seconds_bucket{{app=~"$app"}}[{RI}])))', "p50"),
        tgt(f'histogram_quantile(0.95, sum by (le) (rate(fly_edge_http_response_time_seconds_bucket{{app=~"$app"}}[{RI}])))', "p95", ref="B"),
        tgt(f'histogram_quantile(0.99, sum by (le) (rate(fly_edge_http_response_time_seconds_bucket{{app=~"$app"}}[{RI}])))', "p99", ref="C")],
       "s", 12, y, minv=0)
    y += 8
    ts("Data through the proxy",
       [tgt(f'sum(rate(fly_edge_data_in{{app=~"$app"}}[{RI}])) or vector(0)', "in"),
        tgt(f'-sum(rate(fly_edge_data_out{{app=~"$app"}}[{RI}])) or vector(0)', "out", ref="B")],
       "Bps", 0, y, w=8, desc="Out is drawn below the axis.")
    ts("Concurrent requests",
       [tgt(f'sum(max_over_time(fly_app_concurrency{{app=~"$app"}}[{RI}])) or vector(0)', "in flight")],
       "short", 8, y, w=8, minv=0, desc="Requests the app was handling at once (peak per interval), against the soft and hard limits in fly.toml.")
    p_overr = [{"matcher": {"id": "byName", "options": n},
                "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]}
               for n, c in [("proxy errors", "red"), ("TLS handshake errors", "orange"), ("hard limit reached", "purple"), ("soft limit reached", "yellow")]]
    ts("Proxy errors and connection limits",
       [tgt(f'sum(increase(fly_edge_error_count{{app=~"$app"}}[{RI}])) or vector(0)', "proxy errors"),
        tgt(f'sum(increase(fly_edge_tls_handshake_errors{{app=~"$app"}}[{RI}])) or vector(0)', "TLS handshake errors", ref="B"),
        tgt(f'sum(increase(fly_app_hard_limit_reached_count{{app=~"$app"}}[{RI}])) or vector(0)', "hard limit reached", ref="C"),
        tgt(f'sum(increase(fly_app_soft_limit_reached_count{{app=~"$app"}}[{RI}])) or vector(0)', "soft limit reached", ref="D")],
       "short", 16, y, w=8, minv=0, overrides=p_overr,
       desc="Counts per interval. Proxy errors include the app refusing connections (for example while it restarts); hard limit reached means requests were queued or refused.")
    panels[-1]["fieldConfig"]["defaults"]["custom"]["axisSoftMax"] = 1
    y += 8
    ts("App log: errors and warnings per minute",
       [tgt('sum by (level) (count_over_time({service_name="traveling-poet", stream="app"} [1m]))', "{{level}}", ds=LOKI)],
       "short", 0, y, stack=True, minv=0, ds=LOKI,
       desc="Traveling Poet's own log lines at warning and above, from Loki.")
    panels.append({"type": "logs", "title": "App log: latest errors and warnings", "id": nid(), "datasource": LOKI,
                   "gridPos": {"h": 8, "w": 12, "x": 12, "y": y},
                   "targets": [{"refId": "A", "datasource": LOKI,
                                "expr": '{service_name="traveling-poet", stream="app"} | json | line_format "{{.module}}  {{.msg}}"'}],
                   "options": {"showTime": True, "wrapLogMessage": True, "sortOrder": "Descending",
                               "enableLogDetails": True}})
    y += 8

    # ---------------- Volumes ----------------
    row("Volumes and disks", y); y += 1
    panels.append({"type": "bargauge", "title": "How full", "id": nid(), "datasource": FLY,
                   "description": "machine disk is the machine's own root disk (wiped on redeploy); the other mounts are volumes, which persist.",
                   "gridPos": {"h": 7, "w": 8, "x": 0, "y": y},
                   "targets": [tgt(named(f"100 * (1 - fly_instance_filesystem_blocks_avail{{{F}}} / fly_instance_filesystem_blocks{{{F}}})"),
                                   "{{mount}}", instant=True)],
                   "options": {"orientation": "horizontal", "displayMode": "gradient", "showUnfilled": True,
                               "reduceOptions": {"calcs": ["lastNotNull"], "values": False}},
                   "fieldConfig": {"defaults": {"unit": "percent", "min": 0, "max": 100,
                                                "thresholds": {"mode": "absolute", "steps": [
                                                    {"color": "green", "value": None}, {"color": "orange", "value": 70},
                                                    {"color": "red", "value": 85}]}}, "overrides": []}})
    panels.append({"type": "table", "title": "Size and use", "id": nid(), "datasource": FLY,
                   "gridPos": {"h": 7, "w": 16, "x": 8, "y": y},
                   "targets": [
                       tgt(named(f"fly_instance_filesystem_blocks{{{F}}} * fly_instance_filesystem_block_size{{{F}}}"), ref="A", instant=True, table=True),
                       tgt(named(f"(fly_instance_filesystem_blocks{{{F}}} - fly_instance_filesystem_blocks_free{{{F}}}) * fly_instance_filesystem_block_size{{{F}}}"), ref="B", instant=True, table=True),
                       tgt(named(f"fly_instance_filesystem_blocks_avail{{{F}}} * fly_instance_filesystem_block_size{{{F}}}"), ref="C", instant=True, table=True)],
                   "transformations": [
                       {"id": "merge", "options": {}},
                       {"id": "organize", "options": {
                           "excludeByName": {"Time": True, "host": True, "region": True, "__name__": True},
                           "renameByName": {"Value #A": "size", "Value #B": "used", "Value #C": "available",
                                            "mount": "mount", "instance": "machine", "app": "app"},
                           "indexByName": {"app": 0, "instance": 1, "mount": 2, "Value #A": 3, "Value #B": 4, "Value #C": 5}}}],
                   "fieldConfig": {"defaults": {"unit": "bytes"}, "overrides": []}})
    y += 7
    ts("Space used over time",
       [tgt(named(f"(fly_instance_filesystem_blocks{{{F}}} - fly_instance_filesystem_blocks_free{{{F}}}) * fly_instance_filesystem_block_size{{{F}}}"), "{{mount}}")],
       "bytes", 0, y, w=24, h=7, minv=0)
    y += 7

    # ---------------- Database ----------------
    row("Database (SQLite on the volume)", y); y += 1
    Q = "traveling_poet_prom_ex_ecto_repo_query"
    ts("Queries per second, by table",
       [tgt(f"sum by (source) (rate({Q}_total_time_milliseconds_count[{RI}]))", "{{source}}", ds=APPM)],
       "qps", 0, y, stack=True, minv=0, ds=APPM,
       desc="Every query the app made (SQLite has no separate transaction counter here). From the app's own metrics.")
    ts("Query time",
       [tgt(f"sum(rate({Q}_total_time_milliseconds_sum[{RI}])) / sum(rate({Q}_total_time_milliseconds_count[{RI}]))", "mean", ds=APPM),
        tgt(f'100 * (1 - sum(rate({Q}_total_time_milliseconds_bucket{{le="50.0"}}[{RI}])) / sum(rate({Q}_total_time_milliseconds_count[{RI}])))', "slower than 50 ms", ds=APPM, ref="B"),
        tgt(f'100 * (1 - sum(rate({Q}_total_time_milliseconds_bucket{{le="250.0"}}[{RI}])) / sum(rate({Q}_total_time_milliseconds_count[{RI}])))', "slower than 250 ms", ds=APPM, ref="C")],
       "ms", 12, y, minv=0, ds=APPM,
       overrides=[right_axis("slower than 50 ms", "percent"), right_axis("slower than 250 ms", "percent")],
       desc="Mean time per query, and the share of queries over 50 ms and 250 ms (right axis). The app's histogram buckets are 10/50/250/2500 ms, too coarse for honest percentiles.")
    y += 8
    ts("Waiting for a connection",
       [tgt(f"sum(rate({Q}_queue_time_milliseconds_sum[{RI}])) / sum(rate({Q}_queue_time_milliseconds_count[{RI}]))", "mean wait", ds=APPM),
        tgt(f'100 * (1 - sum(rate({Q}_queue_time_milliseconds_bucket{{le="10.0"}}[{RI}])) / sum(rate({Q}_queue_time_milliseconds_count[{RI}])))', "waited over 10 ms", ds=APPM, ref="B")],
       "ms", 0, y, minv=0, ds=APPM, overrides=[right_axis("waited over 10 ms", "percent")],
       desc="Time a query waited for one of the pool's 5 connections, and the share that waited over 10 ms (right axis). Rising wait means the pool, or SQLite's single writer, is the bottleneck.")
    ts("Database errors in the app log",
       [tgt('sum by (level) (count_over_time({service_name="traveling-poet", stream="app"} |~ "(?i)sqlite|exqlite|database is locked|DBConnection|Ecto" [5m]))', "{{level}}", ds=LOKI)],
       "short", 12, y, minv=0, ds=LOKI, stack=True,
       desc="App log lines that mention the database (locked database, connection or Ecto errors), per 5 minutes.")
    y += 8

    fly_vars = [
        {"name": "fly", "label": "Fly org", "type": "datasource", "query": "prometheus", "regex": "/^Fly /",
         "current": {}, "hide": 0},
        {"name": "metrics", "label": "App metrics", "type": "datasource", "query": "prometheus",
         "regex": "/^grafanacloud-.*-prom$/", "hide": 2, "current": {}},
        {"name": "loki", "label": "Logs", "type": "datasource", "query": "loki",
         "regex": "/^grafanacloud-.*-logs$/", "hide": 2, "current": {}},
        {"name": "app", "label": "App", "type": "query", "datasource": FLY,
         "query": {"query": "label_values(fly_instance_up, app)", "refId": "app"},
         "definition": "label_values(fly_instance_up, app)", "refresh": 2, "includeAll": True, "multi": True,
         "current": {"text": "All", "value": "$__all"}, "allValue": ".*", "sort": 1},
        {"name": "instance", "label": "Machine", "type": "query", "datasource": FLY,
         "query": {"query": 'label_values(fly_instance_up{app=~"$app"}, instance)', "refId": "instance"},
         "definition": 'label_values(fly_instance_up{app=~"$app"}, instance)', "refresh": 2, "includeAll": True,
         "multi": True, "current": {"text": "All", "value": "$__all"}, "allValue": ".*", "sort": 1},
    ]
    d = dashboard("tpoet-fly", "Traveling Poet · Fly resources",
                  "The app's Fly machines, proxy, volumes and SQLite database, as Fly measures them.",
                  panels, time_from="now-24h")
    d["templating"]["list"] = fly_vars
    d["links"].append({"title": "Fly's own dashboard", "type": "link",
                       "url": "https://fly.io/apps/traveling-poet-dev/monitoring", "targetBlank": True})
    return d


os.makedirs(OUT, exist_ok=True)
for name, fn in [("fleet", fleet), ("readers", readers), ("costs", costs), ("feed", feed), ("fly", fly)]:
    with open(os.path.join(OUT, f"{name}.json"), "w") as f:
        json.dump(fn(), f, indent=2)
        f.write("\n")
print("ok")
