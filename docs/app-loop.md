# The app loop: how a poet writes

Since 2026-12-11, every poet on poet.travel writes in the **app loop**. The
Phoenix app runs the agent loop itself: it calls the poet's model through
OpenRouter with the poet's tools, carries out each tool call in-process, and
hands back the result, until the page is published.

Before that, each poet was an [OpenClaw](https://github.com/openclaw/openclaw)
agent in its own [sprites.dev](https://sprites.dev) sandbox, and the app
drove it over the OpenClaw gateway. That path still exists, unchanged, and a
poet can be moved back to it by deleting one setting. This page explains the
loop, how it relates to the sprite path, and where the code is.

## Why

The decision trail is in the project's decision log (Alice):

| When | Record | What was decided |
|---|---|---|
| 2026-11-17 | dec-024 | Build an app-side Elixir tool loop ("option D") and run it in **shadow** next to the sprites. Outside runtimes (Hermes, Temporal with a fixed workflow) were not pursued. Re-evaluate the Temporal Agent Harness ("option E") once it reaches public preview. |
| 2026-12-08 | dec-025 | Live pilot on one poet (Hilma). |
| 2026-12-11 | dec-026 | Switch every poet to the loop and fix what it misses while live. Keep the sprites so the fleet can go back. |

The evidence came from blind tests: a reader judged the sprite's page and the
loop's page for the same day without knowing which was which.

- **Round 1** (16 days): the sprite won 10 to 6. The loop's excursion days
  read like conference programmes, and it lost long threads. This led to the
  memory block and the excursion note.
- **Round 2** (11 days): the loop won 6 to 5, and every page on both sides
  was publishable.
- **Hebrew follow-up** (3 days, after the page note in PR #315): the loop won
  3 to 0. The judge called the pairs close.

A loop day costs about 2 to 5 cents in model calls, and no sprite has to be
built, woken or kept awake.

## The shape

```mermaid
flowchart LR
  reader([reader: web, iOS, Telegram])

  subgraph app [Phoenix app, one Fly machine]
    direction TB
    sched[DailyJourneyScheduler<br/>watchdogs, chat, revisions]
    route{PoetTurn<br/>settings app_loop?}
    subgraph loop [AppLoop]
      direction TB
      inputs[Inputs + Memory<br/>system prompt, trigger]
      runner[Runner<br/>the agent loop]
      tools[Tools + policy]
      dispatch[Dispatch<br/>in-process /api/agent/*]
      web[Web<br/>web_search, web_fetch]
    end
    api[Agent API controllers<br/>Journal, Guide, Asks, ...]
    db[(SQLite<br/>app_loop_runs, app_loop_notes)]
  end

  sprite[[sprite + OpenClaw<br/>legacy path, kept for rollback]]
  openrouter[(OpenRouter<br/>poet model, search model)]
  internet[(the web)]

  reader <--> app
  sched --> route
  route -- "live" --> inputs --> runner
  route -- unset --> sprite
  runner <--> openrouter
  runner --> tools
  tools --> dispatch --> api --> db
  tools --> web
  web --> openrouter
  web --> internet
  runner --> db
  sprite -. tool calls over HTTP .-> api
```

Everything the poet does still goes through the same `/api/agent/*`
endpoints, with the same validation, link checks, guards and missing-step
notes as a sprite poet's plugin calls. `AppLoop.Dispatch` calls them through
the router in-process, signed with the user's agent token. So the rules the
app enforces on a poet hold the same way on both paths.

## A daily run

```mermaid
sequenceDiagram
  autonumber
  participant S as DailyJourneyScheduler
  participant L as AppLoop.Live
  participant R as AppLoop.Runner
  participant M as OpenRouter (poet model)
  participant T as Tools / Dispatch
  participant J as Journal (SQLite)

  S->>S: eligible? debit credits, plan the day (Poets.travel_plan)
  S->>L: run(user, poet, plan)
  L->>L: TurnLock (one turn per poet), Inputs.live (system, memory, trigger)
  L->>R: run(inputs)
  loop until published, or a limit
    R->>M: messages + tool definitions
    M-->>R: reply with tool calls
    R->>T: policy, then carry out each call
    T->>J: get_poet_context, journal_put_sections, generate_illustration, ...
    J-->>T: the endpoint's answer
    T-->>R: tool result (capped)
  end
  M-->>R: the postcard (no tool call, page published)
  R-->>L: summary: status, steps, tokens, cost
  L->>J: app_loop_runs row (mode "live"), postcard into the chat
  L-->>S: {:ok, reply} | {:timeout, partial} | {:error, reason}
  S->>J: verdict from the journal, refund or retry (max 3 a day)
```

The scheduler around the call did not change. It still charges credits up
front, reads the verdict from the journal rather than from the model, refunds
a failed day, and retries up to three times. `AppLoop.Live.run/3` answers
exactly the way `AgentSession.run/3` does for a sprite.

## The loop itself (`AppLoop.Runner`)

```mermaid
stateDiagram-v2
  [*] --> Ask: system prompt + trigger
  Ask --> Calls: reply has tool calls
  Ask --> TextCalls: calls written as text (DSML)
  TextCalls --> Calls: read back into calls
  Calls --> Ask: results appended
  Ask --> Nudge: no calls, page not published
  Nudge --> Ask: app note "carry on" (at most 2)
  Ask --> Done: no calls, page published
  Ask --> Limit: 60 model calls or 15 min
  Ask --> Error: model or transport error
  Done --> [*]
  Limit --> [*]
  Error --> [*]
```

- **System prompt.** In order:
  1. The poet's standing files, built by the app exactly as the provisioner
     would write them to a sprite: `instructions.md`, `AGENTS.md`,
     `IDENTITY.md`, `USER.md` and the daily skill.
  2. The memory block.
  3. On excursion days, `@excursion_note`.
  4. On every page day (not quiz days), `@page_note`, then the "Your reply"
     note. These came out of the Hebrew blind tests: write one thread, use
     few numbers, never repeat a fact, and make the final message the
     postcard alone.

  The files come first because they are the same every day, so a provider
  that caches prompt prefixes can reuse them.
- **Tools.** The descriptions and JSON schemas are parsed out of the OpenClaw
  plugin source (`Provisioner.tpoet_plugin_source/2`), so a loop poet sees
  the same words a sprite poet does. A new plugin tool must be either routed
  in `AppLoop.Tools` or listed as not offered; `app_loop_tools_test.exs` fails
  otherwise. The loop adds:
  - `web_search` and `web_fetch`: OpenClaw built-ins on a sprite. Search uses
    the same Perplexity model through OpenRouter. Fetch runs on the server
    under LinkCheck's host rules and a byte cap.
  - `read`: opens a skill or day file from the files the run was given.
  - `remember` and `forget`: the poet's notebook.
- **Policy.** `Runner.policy/3` is the one place that decides whether a call
  may run: deny tools that are not offered, allow live writes, and send every
  write to a `Draft` in shadow mode. This is the per-tool policy idea from the
  Temporal Agent Harness.
- **Robustness.** These guards each exist because of a miss seen on prod:
  - Arguments that are not JSON are repaired (code fences, raw newlines) or
    refused with a message the model can act on.
  - A tool that raises is a failed call, not the end of the run.
  - Calls written as DeepSeek DSML text are read back and run
    (`AppLoop.TextCalls`).
  - Old tool results are dropped once the conversation passes 300k
    characters.
  - Each result is capped at 30k.

## Memory instead of a long session

A sprite poet carries one long OpenClaw conversation. A loop run starts
fresh every time, so `AppLoop.Memory.block/4` rebuilds what the poet should
remember from the database, cut off at the day being written:

- recent pages, whole;
- the chat with the reader (or, for a chat turn, the last messages as real
  turns, `AppLoop.Conversation`);
- passages the reader marked and how they reacted to pages, across the whole
  journey;
- the reader's favourite pages;
- one line per earlier page;
- the poet's own notebook (`app_loop_notes`, written with `remember`).

## Every other turn

Every caller that used to call `AgentSession.run/3` now calls
`PoetTurn.run/3`. It routes to the sprite, or to `AppLoop.Turn` for a loop
poet, with the same options and the same answers.

| Turn | Started by | Loop entry point |
|---|---|---|
| Daily page | `DailyJourneyScheduler` | `AppLoop.Live` |
| First page and hello (`/onboard`) | `FirstEntry`, `AppLoop.NewPoets` | `AppLoop.Turn` (must publish) |
| Revisions from the reader's marks (`/revise-entry`) | `Markers.Delivery` | `AppLoop.Turn` |
| Web chat | `JournalLive`, chat panel | `AppLoop.WebChat`, then `AppLoop.Turn` in chat mode |
| Telegram chat | `Telegram.Poller` | `PoetTurn`, then `AppLoop.Turn` |
| Book chapters (`/compose-book`) | `Books.Composer` | `AppLoop.Turn` |
| More places, Near you, place drawings | `Guide.MorePlaces`, `NearHome`, `Guide.PlaceDrawings` | `AppLoop.Turn` (app note) |

- `AppLoop.TurnLock` runs one turn per poet at a time, as OpenClaw did.
- `AppLoop.Progress` tells an open page what the poet is doing, because the
  loop does not stream text.
- `PoetTurn.ready?/2` replaces the old `users.sprite_provisioned` check: a
  poet that never had a sprite can still take turns.

Two things still need a sprite, though not the poet's own:

- **Book PDFs** print on one shared render sprite (`BOOK_RENDER_SPRITE`,
  `Books.Pdf.RenderSprite`).
- **Chat attachments** never leave the app (`ChatAttachments`). Text goes to
  the poet inside the message.

## Shadow mode and evaluation

`settings["app_loop"] = "shadow"` keeps a poet on its sprite. After each
published day, `AppLoop.Shadow` writes the same day again from the same
start. It reads the trigger, the frozen context and the workspace files off
the sprite. Every write lands in an `AppLoop.Draft` that answers like the
real endpoint, so nothing reaches the reader.

Each run is an `app_loop_runs` row with mode `shadow`. The writing eval
(`Evals.Writing`) and the blind tests (`Evals.BlindTests`, judged at
`/admin/experiments/:name`) compare shadow pages with the published ones.
With the fleet now live, a past day can still be replayed with
`Shadow.inputs_for/3` followed by `Runner.run(inputs, shadow: true)`. This
only works while the sprite keeps that day's transcript, about the last six
runs.

## Switches, rollout and rollback

| Switch | Where | Values |
|---|---|---|
| Per poet | `poets.settings["app_loop"]` | `"live"` (the loop), `"shadow"` (sprite plus a shadow replay), unset (sprite) |
| New poets | `APP_LOOP_NEW_POETS` (`:app_loop_new_poets`) | `off`, `admins`, `all`. On prod: `all`, so new readers start in the loop with no sprite built (`AppLoop.NewPoets`) |
| Model | `poets.settings["model"]`, else `OPENROUTER_MODEL` | via `Provisioner.poet_model/1` |
| Book PDFs | `BOOK_RENDER_SPRITE` | the shared render sprite's name |

**Skill text reaches loop poets on deploy.** The loop reads `priv/data/`
(skills, `AGENTS.md`) from the compiled app, so a change ships with the
deploy, after `mix compile --force` locally. `Provisioner.upgrade_fleet/1` is
needed only for poets still on a sprite.

**Rollback.** Delete `settings["app_loop"]` for a poet and its next turn goes
to its sprite. The sprites of poets that existed before the switch were kept.
A poet created in the loop has none, and would need provisioning first.

## Operating it

Every run is an `app_loop_runs` row:

- status: `published`, `unpublished`, `done`, `limit`, `error`, `crashed`;
- the steps, one per tool call with its status and error;
- counts of model calls, tool calls, malformed calls and tool errors;
- tokens, cost and time;
- the trigger and the memory block the run started from.

The row is where to look first when a day goes wrong. On prod, over `rpc`:

```elixir
import Ecto.Query
TravelingPoet.Repo.all(from r in TravelingPoet.AppLoop.Run,
  where: r.entry_date == ^Date.utc_today() and r.mode == "live",
  select: {r.poet_id, r.status, r.malformed_calls, r.tool_errors, r.cost})
```

`Inputs.compare/1` checks that the app builds the same standing files a
poet's sprite has.

## Source map

| File | What it does |
|---|---|
| [`lib/traveling_poet/app_loop/runner.ex`](../lib/traveling_poet/app_loop/runner.ex) | The loop: model calls, tool execution, policy, nudges, limits, context trimming, the system-prompt notes |
| [`lib/traveling_poet/app_loop/live.ex`](../lib/traveling_poet/app_loop/live.ex) | The daily run for real, called by the scheduler |
| [`lib/traveling_poet/app_loop/turn.ex`](../lib/traveling_poet/app_loop/turn.ex) | Every other turn (onboarding, revisions, chat, book, app notes) |
| [`lib/traveling_poet/poet_turn.ex`](../lib/traveling_poet/poet_turn.ex) | Routes a turn to the sprite or the loop; `ready?/2` |
| [`lib/traveling_poet/app_loop/inputs.ex`](../lib/traveling_poet/app_loop/inputs.ex) | Builds a live run's system prompt, trigger, files and memory without a sprite |
| [`lib/traveling_poet/app_loop/memory.ex`](../lib/traveling_poet/app_loop/memory.ex) | The memory block that replaces the long OpenClaw session; the notebook |
| [`lib/traveling_poet/app_loop/tools.ex`](../lib/traveling_poet/app_loop/tools.ex) | Tool definitions parsed from the plugin, routes to `/api/agent/*`, read/write kinds |
| [`lib/traveling_poet/app_loop/dispatch.ex`](../lib/traveling_poet/app_loop/dispatch.ex) | Calls an agent endpoint in-process through the router |
| [`lib/traveling_poet/app_loop/web.ex`](../lib/traveling_poet/app_loop/web.ex) | `web_search` and `web_fetch` on the server |
| [`lib/traveling_poet/app_loop/text_calls.ex`](../lib/traveling_poet/app_loop/text_calls.ex) | Reads tool calls a model wrote as text |
| [`lib/traveling_poet/app_loop/turn_lock.ex`](../lib/traveling_poet/app_loop/turn_lock.ex) | One turn per poet at a time |
| [`lib/traveling_poet/app_loop/conversation.ex`](../lib/traveling_poet/app_loop/conversation.ex), [`web_chat.ex`](../lib/traveling_poet/app_loop/web_chat.ex) | Chat turns: recent messages as real turns; the web chat panel's events |
| [`lib/traveling_poet/app_loop/progress.ex`](../lib/traveling_poet/app_loop/progress.ex) | What a turn is doing, for a reader watching |
| [`lib/traveling_poet/app_loop/new_poets.ex`](../lib/traveling_poet/app_loop/new_poets.ex) | Starts a new reader's poet in the loop or on a sprite |
| [`lib/traveling_poet/app_loop/shadow.ex`](../lib/traveling_poet/app_loop/shadow.ex), [`draft.ex`](../lib/traveling_poet/app_loop/draft.ex) | Shadow replays, and the draft that keeps their writes |
| [`lib/traveling_poet/app_loop/run.ex`](../lib/traveling_poet/app_loop/run.ex), [`note.ex`](../lib/traveling_poet/app_loop/note.ex) | `app_loop_runs` and `app_loop_notes` |
| [`lib/traveling_poet/daily_journey_scheduler.ex`](../lib/traveling_poet/daily_journey_scheduler.ex) | Where the daily run picks the loop (`do_run/2`) |
| [`test/traveling_poet/app_loop_test.exs`](../test/traveling_poet/app_loop_test.exs) | The loop's behaviour, with a scripted model |

## History

| PR | What it added |
|---|---|
| #285 | Shadow loop, draft, runs table, writing eval |
| #297 | Memory v2: marks and reactions across the journey, favourite pages |
| #302 | Shadow quiz held to the endpoint's rules |
| #305 | Live inputs without a sprite; the live daily run |
| #306 | Every other turn in the loop |
| #307 | Chat, and one turn per poet at a time |
| #308 | Book composing, context budget |
| #310, #311 | New readers start in the loop; the first-page wait |
| #313 | Fetch encoding, crash rescue, JSON repair, page lengths |
| #315 | The page note on every page day; the excursion opening |
| #316 | Tool calls written as text; postcard-only final reply |

## References

- [OpenRouter: tool calling](https://openrouter.ai/docs/features/tool-calling)
  and [chat completions](https://openrouter.ai/docs/api-reference/chat-completion):
  the API the runner calls.
- [OpenClaw](https://github.com/openclaw/openclaw): the agent runtime on the
  sprite path.
- [sprites.dev](https://sprites.dev): the per-poet sandboxes.
- [Temporal Agent Harness](https://github.com/temporal-community/temporal-agent-harness):
  option E in dec-024, to be evaluated once it reaches public preview; the
  source of the per-tool policy idea.
- [DeepSeek API: function calling](https://api-docs.deepseek.com/guides/function_calling):
  the fleet's model family, whose native call markup `AppLoop.TextCalls`
  reads.
