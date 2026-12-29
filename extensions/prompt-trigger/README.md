# `prompt-trigger` extension

Shared loading info (channels, Pi Package vs `--extension`): [pi-fleet-kit extensions README](https://github.com/didier-durand/pi-fleet-kit/blob/main/extensions/README.md).

## Purpose

Lets an **external watchdog** drive a *running, visible* agent: the watchdog
monitors a directory and drops a prompt file; the extension injects its
content into the session **as if typed by the user** — visible in the TUI,
turn started (or queued) — and consumes the file. The bridge between your
automation and the interactive session you are watching.

## How it is configured

| Piece | Where | Value |
|---|---|---|
| Watched directory (container view) | `PI_TRIGGER_DIR` env per agent | `/exchange` |
| Watched directory (host view) | compose mount per agent | `$PI_FLEET_KIT_HOME/pi-exchange/<agent>` — per-agent exchange dir, so no agent sees another agent's files |
| Dormant when | env unset or directory missing | extension polls nothing |
| Mailbox bridge | `PI_MAILBOX=1` env per agent | on; footer counters and `/pi-trigger list` |
| Nudge capability | `PI_NUDGE_TOOL=1` env per agent | the agent may schedule/stop its own prompts (below) |
| Nudge cadence | `PI_NUDGE_MINUTES` (default off), `PI_NUDGE_MAX_TICKS` (default 20, cap 500) | an automatic interval; explicit opt-in |

The extension announces itself in the TUI at startup:
`[prompt-trigger] watching /exchange (poll 1500ms)`.

## The watchdog contract (producer protocol)

- **One file = one prompt.** Content is UTF-8 text; the whole file is the
  prompt, except directives (below).
- **Write atomically**: write to a temp name, then rename into the watched
  directory — never write the final file in place across multiple `write()`
  calls.
- The extension only consumes files that are **stable**: unchanged across
  two consecutive polls AND at least 0.5s old. Anything still being written
  is picked up on a later poll.
- **The file is deleted by the extension** after consumption — one file
  never fires twice, and the watchdog gets implicit acknowledgment by the
  file disappearing.
- Multiple files dropped at once are consumed **sequentially** (max 5 per
  poll tick), each producing one user message.

## Directives

The first line of the file may be a control directive:

| First line | Effect | Token cost |
|---|---|---|
| `/pi-trigger reload` | Reload extensions, skills, prompts, themes, context files — the way to pick up an edited skill's new description without reopening a tab | zero |
| `/pi-trigger new` | Start a **fresh session** (empty context, no model call) | zero |
| `/pi-trigger new <kickoff>` | Fresh session, then `<kickoff>` sent as the first message | kickoff only |
| anything else | Whole content injected as a user prompt | the prompt |

**The directive IS the command it dispatches** — `/pi-trigger reload`, `/pi-trigger new [kickoff]`,
`/pi-trigger restart [fresh]`. The bare `/reload`, `/new` and `/restart` vocabulary is **deprecated**
and still honoured for one release: it collided with Pi's own `/reload` and `/new`, so the same word
meant different things typed or mailed, and a message that merely *documented* the directive fired it.
A legacy form still runs and replies with the canonical one. Dispatch is still ours to perform: `newSession()` and `reload()` exist only on the **command** context,
never on the event context a mailbox tick runs in, and a message from a handler is checked for
*extension* commands only — so a built-in name would not run.

**A turn that never completes cannot be reset by mail.** Every directive needs the agent to
reach a tick; a wedged turn reads nothing, and the sender sees `delivery failed after N
attempts`. Only a process restart (`agent_run.sh --stop <agent>`, then `agents_start.sh
<agent>`) clears that state. Any unknown `/xxx` first line is
treated as regular prompt text, not a command.

## Nudge — the agent prompting itself

A second, independent delivery path: the **agent** schedules a repeated prompt for
itself, instead of a watchdog dropping a file. Off by default — no timer exists until an
agent starts one or the operator sets a cadence.

```text
/pi-trigger nudge                          status: schedules, cadence, next tick, budget
/pi-trigger nudge on 5m poll the lab       start one (id n1, at most 4 at a time)
/pi-trigger nudge off [id]                 stop one, or all
/pi-trigger nudge now [id]                 fire immediately, outside the cadence
```

With `PI_NUDGE_TOOL=1` the model gets the same surface as a `nudge` tool
(`action: start|stop|status|now`, `minutes`, `text`, `max_ticks`, `id`), so an agent can
schedule a check-in **and stop it when the goal is reached**.

Two contract rules, both learned the hard way:

- **`start` requires `text`.** The text is the schedule's reason *and* its memory — it rides
  in every tick. The built-in "check in" fallback is not a default: it is a bill with a
  heartbeat. `PI_NUDGE_TEXT` set by the operator counts as a stated reason.
- **Unknown parameters are refused**, naming the accepted set. A silently ignored argument is
  how a schedule ends up with a reason nobody wrote (`text_placeholder` instead of `text`
  did exactly that, live).
- **Every refusal is diagnosable**: it appends a session entry carrying the argument keys that
  actually arrived, so "the caller never sent it" and "the transport dropped it" can be told
  apart afterwards (`/pi-trigger list` shows the transcript's entries).

| Property | Behaviour |
|---|---|
| Idle only | a tick never fires mid-turn; it is **missed**, not queued (and the next tick says how many were) |
| Delivery | `followUp` — never `steer`, so it cannot cut into running work |
| Message kind | a **custom** message (`customType: prompt-trigger-nudge`), not a user prompt: hooks on user input do not fire, prompt templates do not expand |
| Identity | every tick carries its id, **provenance**, tick/budget, cadence, start time and missed count: `[prompt-trigger nudge n1 by=agent #3/20 · every 5m · since 12:00Z · 2 missed · 13:30:04Z] …`, with `last` on the final tick and `since 12-24 23:50Z` (date added) when the schedule crossed midnight |
| End is an event | budget exhaustion raises a notification, not just a session entry — "finished" must not look like "stopped arriving" |
| **Three independent stops** | the **agent** (`nudge stop`, its own schedules only), the **budget** (`max_ticks`), the **operator** (`/pi-trigger nudge off`, anything) |
| Provenance | `by=agent` for a model's own schedule, `by=operator` for `PI_NUDGE_MINUTES` / `/pi-trigger nudge on`. **The agent's `nudge stop` refuses an `by=operator` schedule** — an agent tidying up must not silently disable a check-in the operator relies on |
| Persistence | `<exchange>/.nudge.json`, resumed at session start; survives a restart, not a session end |
| Cost | one model call per tick — the budget is the brake, and `max_ticks` is capped |

Full design, including why `WHEN_BUSY` was refused and what a nudge can and cannot
remember: [`docs/nudge.md`](../../docs/nudge.md).

### `/reload`: refreshing skills fleet-wide

`/reload` as a mail body reloads the runtime — extensions, skills, prompts, themes and
context files. It is a **directive**: it is never injected as a prompt and costs no model
call.

```bash
for a in $(utils/list-agents.sh); do
  extensions/prompt-trigger/send.sh "$a" "/reload" --type=request
done
```

Three behaviours worth knowing:

- **A request is answered by the extension immediately** with a fixed reply. The agent
  produces no turn, so the normal reply path would have timed out into a false failure.
- **It waits for the agent to settle.** Pi cannot reload while a turn is running, so a
  request arriving mid-turn is dispatched from `agent_settled`.
- **It is coalesced.** A second `/reload` while one is pending is dropped with a notice —
  not queued. Reloads re-read every mounted resource; a queue across 15 agents is a storm.

Cost: the extension restarts itself, so mail counters and dedupe markers reset. Nudge
schedules survive because they are persisted in `<exchange>/.nudge.json`.

## What the agent sees

The injected prompt appears in the TUI **as if typed by the user** — same
styling, same placement in the transcript, stored as a genuine user message
in the session file (so `/export`, `/resume`, `/fork` and compaction treat
it like any other exchange).

- **Idle agent**: the turn starts immediately.
- **Busy agent** (mid-run): the prompt is **queued** as a follow-up
  (`deliverAs: "followUp"`) — it never interrupts running work; it runs
  after the current turn settles.

## The status line

The extension renders its own footer widget (`pi-trigger`, permanent, the same
dim grey as the core footer) once the mailbox bridge is active:

```
pi-trigger: sent: 3 · received: 5 · failed: 1 · nudge: 1
```

- `sent` — outgoing envelopes confirmed by `send.sh` output (observed on the
  bash tool results; only bash results count — one per `sent:` line)
- `received` — envelopes delivered as prompts (requests AND replies)
- `failed` — envelopes THIS receiver moved to `failed/` (malformed envelope,
  delivery failed after max attempts, sender unreachable, no answer produced)
- `nudge` — how many nudge schedules are **active** right now (`0` when none);
  ticks and budget per schedule are in `/pi-trigger nudge`
- `dupes` — replies suppressed as duplicates, shown only once non-zero

The counters are per agent and per session (zeroed at session start).

## The /pi-trigger command

```
/pi-trigger list                 the mail log (below)
/pi-trigger nudge [subcommand]   the nudge scheduler (see above)
/pi-trigger reload               reload extensions, skills, prompts, themes, context files
                                 (this is what an injected `/reload` directive dispatches)
```

A detailed mail log — one row per message, newest first:

```
pi-trigger mail log — agent pi-b (ledger: 2 handled · sent this session: 1)
SENT
  2026-11-30 07:30:12Z · to pi-a · msg-1796...
RECEIVED
  2026-11-30 07:30:15Z · from pi-a · request · msg-1796... · delivered: awaiting reply
  2026-11-30 07:30:10Z · from ? · ? · msg-1794... · malformed envelope: not JSON
```

- **SENT** rows come from send.sh's `sent:` lines (recipient + message id) —
  session-scoped, they vanish with the session.
- **RECEIVED** rows come from the persisted ledger (survives restarts); the
  origin agent and type are re-read from the envelope copy while one survives
  in `working/`, `processed/` or `failed/` (`?` once retention prunes it).
- At most 20 rows per section, "… and N earlier" beyond that.

## Cost and performance

| Aspect | Detail |
|---|---|
| Idle cost | a `readdir`/`stat` every 1.5s — **zero tokens** until a file delivers a prompt |
| Poll interval | 1500ms, plus a 500ms stability window (two unchanged sightings) |
| Latency | a dropped prompt is typically consumed within ~1.5–3s |
| Throughput | up to 5 prompts per poll tick, processed in sequence |
| Failure mode | directory missing → dormant; unreadable file → retried next tick; `/new` or `/reload` unavailable in the runtime → an error notice, never a silent nothing |

## Deliberate design choices

- **Polling over `fs.watch`**: inotify events are unreliable across
  bind-mounted volumes — the exact setup here. Polling costs nothing in
  tokens and is dependable.
- **Directive allowlist stays small**: only `/new` is emulated. Other
  built-in TUI commands are deliberately not replicated; realistic
  watchdog needs are "run this task" and "start fresh".
- **Deletion instead of marker files**: no state file, no cursor — the
  directory IS the queue.
- **Nudge is off by default and has no "wake up when busy" mode**: a timer
  that fires into a running turn is a way to corrupt work, not to resume it.
  Idle-only is the whole safety property.
- **A nudge is not a user prompt**: it is a custom message with its own
  `customType`, so it cannot masquerade as a human instruction, does not
  trigger user-input hooks, and does not expand prompt templates.
