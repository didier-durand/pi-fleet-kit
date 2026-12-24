# Nudge: a self-triggered prompt on an interval

**Status:** design — implementation follows in this PR.
**Proposed by:** `pi-personal` (`interval-nudge`, a standalone extension, 245 lines,
tested live). This document integrates the idea into `prompt-trigger` instead of
shipping a second extension.

## The problem it solves

*"Have Pi do something every N minutes without sleeping on it."* A `sleep` inside a
bash tool call is the wrong primitive: it occupies the turn, so the session is busy
for the whole interval and nothing else can be interleaved. A timer **outside** the
agent loop injects a message when it fires, and the editor stays live throughout.

## Why inside `prompt-trigger`, not beside it

`prompt-trigger` already owns everything a nudge needs, and a second extension would
duplicate all of it and add a second timer to the same session:

| Need | Already in `prompt-trigger` |
|---|---|
| session lifecycle hooks | `session_start` / `agent_start` / `agent_settled` / `session_shutdown` |
| a poller and its cancellation | the mailbox tick, `clearInterval` on shutdown |
| operator surface | `/pi-trigger …` command, footer widget |
| configuration | env-only, per agent, from compose |
| audit | session entries + `pi-obs` spans |
| busy state | tracked for delivery decisions |

One extension, one timer, one place to look.

## What changes from the proposal — six decisions

The proposal is sound; these are the places where the fleet's constraints change it.

### 1. Default OFF, not 2 minutes

The proposal defaults to a 2-minute interval. Fleet-wide that would fire in **every**
agent session, including unrelated work — the proposal's own reason for not
auto-discovering it. Here: `PI_NUDGE_MINUTES` unset means **no schedule**, and the
feature costs nothing until an agent or an order asks for it.

### 2. Lane: `followUp` by default, `steer` only on request

The proposal uses `steer` because `sendUserMessage()` without `deliverAs` is rejected
while streaming. True — but the fleet reserves **`steer` for priority** ("one
outstanding priority, for stop/blocker/decision"). A nudge is none of those, so it
must not compete with an order for that lane:

| `PI_NUDGE_LANE` | Delivery | When |
|---|---|---|
| `followUp` (default) | queued, runs after the current turn | a check-in, a poll, a reminder |
| `steer` | interleaved into the running turn | a schedule that must not wait |

Both are accepted while streaming; only the *urgency* differs.

### 3. The schedule is persisted, not in-memory

The proposal keeps the schedule in a closure. In this fleet a session can be
recreated at any time (`compose run`, a restart, an image change), and a cadence that
silently disappears is a trap: the agent believes it is polling and nothing fires.

So the schedule lives in the agent's exchange dir, next to the mailbox state:

```text
<exchange>/<agent>/.nudge.json     { minutes, text, max_ticks, ticks, skipped, lane, started_at }
```

Loaded at `session_start`, written on every start/stop/tick. A restart resumes the
cadence with its counters intact — and the file is the audit record.

### 4. The tool is gated by env at load time

Their open question: gating a tool on a **flag** does not work, because
`getFlag()` returns the declared default in the factory, before CLI values are known.
The fleet configures by **env**, which is read at load time — so the gate is clean:

```text
PI_NUDGE_TOOL=1   → register the `nudge` tool (the model may schedule itself)
unset / 0         → no tool: only the operator's /pi-trigger command can schedule
```

Default off. A model that can schedule its own future turns is a self-continuation
capability, and it should be a decision per agent, not a default.

### 5. Namespaced `customType`

`prompt-trigger-nudge` rather than `interval-nudge`, so a renderer collision with any
other extension is impossible by construction (their open question 3).

### 6. A nudge is not a mailbox message

No envelope, no correlation id, no reply expected. It is a prompt the agent sends
itself, and it must never look like a request — otherwise the dedupe, the ledger and
the reply path would all have to learn about a fourth message kind for no reason.

## Configuration

Env only, per agent, from compose — the fleet's convention.

| Variable | Meaning | Default |
|---|---|---|
| `PI_NUDGE_MINUTES` | interval in minutes (≥ 0.1 = 6 s) | **unset = off** |
| `PI_NUDGE_TEXT` | the prompt text | a built-in check-in |
| `PI_NUDGE_MAX_TICKS` | hard cap per schedule (1–500) | 20 |
| `PI_NUDGE_LANE` | `followUp` \| `steer` | `followUp` |
| `PI_NUDGE_WHEN_BUSY` | fire mid-turn instead of skipping | `0` |
| `PI_NUDGE_TOOL` | register the model-callable `nudge` tool | `0` |

## Behaviour

- **Skip while busy** (default): a tick that lands mid-turn is counted as *skipped*,
  not queued — otherwise a 2-minute interval against a 10-minute turn produces a burst
  of nudges at settle time. `agent_start` / `agent_settled` maintain the state.
- **Hard tick budget**: at `max_ticks` the schedule stops itself and records why. Every
  tick is a paid model call; an unbounded self-scheduled loop is a bill.
- **One schedule per session**: starting a second replaces the first (and says so).
- **`unref()` the timer** so a headless `pi -p` run still exits promptly, and
  `clearInterval` on `session_shutdown`.
- **Visible state**: the footer widget gains `nudge: every 2m 3/20 · 1 skipped`, and
  each tick is a `prompt-trigger-nudge` custom message in the transcript.

## Operator surface

```text
/pi-trigger nudge status              # on/off, interval, ticks, skipped, next in Ns
/pi-trigger nudge on [minutes] [text] # start (defaults from env)
/pi-trigger nudge off                 # stop, recorded with the reason
/pi-trigger nudge now                 # fire one tick immediately, no schedule
```

The model-callable tool (when enabled) exposes the same actions with validation in
`execute()` — `minutes ≥ 0.1`, `1 ≤ max_ticks ≤ 500` — because TypeBox refinements are
not applied to tool arguments.

## Tests

| Case | Assertion |
|---|---|
| interval fires | with an injected clock, N ticks produce N messages |
| skip while busy | a tick during a turn increments *skipped*, delivers nothing |
| tick budget | at `max_ticks` the schedule stops and records the reason |
| persistence | a new session loads `.nudge.json` and resumes with its counters |
| lane | `followUp` by default; `steer` when configured |
| tool gating | the tool is registered only with `PI_NUDGE_TOOL=1` |
| no envelope | a tick writes no inbox file and expects no reply |
| floor | `minutes < 0.1` is refused, not clamped silently |

## Open questions for review

1. **Should the schedule survive a *different* agent?** `.nudge.json` is per exchange
   dir, so it is per agent by construction. If a work order moves between workers, the
   cadence does not follow — correct, or should the order carry it?
2. **Should a nudge be able to *stop itself*?** The tool can (`action=stop`), but a
   prompt that says "stop if nothing changed" has no mechanism to act on it. Out of
   scope, or the missing half of the feature?
3. **`PI_NUDGE_WHEN_BUSY=1`** makes the burst the proposal warns about *possible*. Keep
   it as an escape hatch, or refuse it as a footgun?
