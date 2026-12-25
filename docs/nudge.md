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

### 2. Lane: always `followUp` — and no knob for it

The proposal uses `steer` because `sendUserMessage()` without `deliverAs` is rejected
while streaming. True, but it does not apply here: **a tick only fires when the agent
is idle** (see *Behaviour*), and the fleet reserves `steer` for priority — "one
outstanding priority, for stop/blocker/decision". A check-in is none of those.

So the delivery is `followUp` unconditionally, and there is **no lane setting**: with
the busy-skip unconditional, a lane knob would have nothing to choose between. The
`followUp` is not for queueing — it is for the race where the agent becomes busy
between the idle check and the send: the message is then queued instead of rejected.

### 3. The schedule is persisted, not in-memory

The proposal keeps the schedule in a closure. In this fleet a session can be
recreated at any time (`compose run`, a restart, an image change), and a cadence that
silently disappears is a trap: the agent believes it is polling and nothing fires.

So the schedule lives in the agent's exchange dir, next to the mailbox state:

```text
<exchange>/<agent>/.nudge.json     [ { id, by, minutes, text, maxTicks, ticks, missed, startedAt, nextAt }, … ]
```

Loaded at `session_start`, written on every start/stop/tick. A restart resumes the
cadence with its counters intact — and the file is the audit record.

**Persistence needs the exchange dir.** With `PI_MAILBOX` unset the extension still
loads but has no directory to write to; a schedule then runs **in memory** and says so
once (`nudge: not persisted — no exchange dir`). The cadence works, the survival does
not, and the difference is visible rather than silent.

### 4. The tool is gated by env at load time — and it is a SEPARATE decision

Their open question: gating a tool on a **flag** does not work, because
`getFlag()` returns the declared default in the factory, before CLI values are known.
The fleet configures by **env**, which is read at load time — so the gate is clean:

```text
PI_NUDGE_TOOL=1   → register the `nudge` tool (the model may schedule itself)
unset / 0         → no tool: only the operator's /pi-trigger command can schedule
```

Default off. A model that can schedule its own future turns is a self-continuation
capability, and it should be a decision per agent, not a default.

**The capability and the default cadence are independent.** `PI_NUDGE_TOOL=1` alone
registers the tool with **no schedule**: the operator grants the *ability*, and the
agent decides whether and when to use it. The first implementation entangled the two —
the tool was registered only when an interval was also configured — which made the
capability unreachable for exactly the operator who wanted it without a cadence.

How an agent calls it: once registered, `nudge` is an ordinary tool in the model's
tool list, so the model invokes it like any other — no slash command is involved, and
none can be (commands are not model-callable).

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
| `PI_NUDGE_TOOL` | register the model-callable `nudge` tool | `0` |

## Behaviour

- **Skip while busy, with no opt-out**: a tick that lands mid-turn is counted as
  *missed*, not queued. A 2-minute interval against a 10-minute turn would otherwise
  produce a burst of nudges at settle time, and there is no legitimate schedule that
  wants that — so the knob the proposal offered (`--nudge-when-busy`) is **not**
  carried over. One fewer way to misconfigure.
- **Hard tick budget**: at `max_ticks` the schedule stops itself and records why. Every
  tick is a paid model call; an unbounded self-scheduled loop is a bill.
- **Several schedules coexist** (up to `NUDGE_MAX_SCHEDULES = 4`), each with its own
  cadence, text, budget and id (`n1`, `n2`, …). One 1 s ticker compares every
  schedule's `nextAt` to the clock — N timers would be N things to cancel on shutdown,
  and the granularity is irrelevant next to the 6 s floor. A new `start` **adds** a
  schedule; it never replaces one. The cap is what keeps "piling up" from becoming an
  unbounded bill: every tick is a paid model call.
- **`unref()` the timer** so a headless `pi -p` run still exits promptly, and
  `clearInterval` on `session_shutdown` — which **keeps** `.nudge.json`, because the
  next session resumes from it. Only `/pi-trigger nudge off` (or the tool's
  `action=stop`) removes it: stopping and shutting down are different events.
- **Delivery is `followUp`, always** — never `steer`, so a nudge cannot occupy the
  priority lane or interleave into a turn.
- **A nudge never preempts a delivered request.** A request already handed to the turn
  is ahead of any nudge in the same lane; a nudge queued as `followUp` waits behind it.
  Ordering is the harness's, and the design does not try to outrank it.
- **Visible state**: the footer widget gains `nudge: N` (active schedules; the per-schedule ticks, budget and missed count are in `/pi-trigger nudge`), and
  each tick is a `prompt-trigger-nudge` custom message in the transcript.

## How a nudge appears — and why it is not a user prompt

A nudge is injected with `pi.sendMessage({ customType: "prompt-trigger-nudge", … },
{ deliverAs: "followUp", triggerTurn: true })`. That makes it a **custom message**,
not a user message, and the difference is visible in three places:

| Source | Mechanism | Looks like | `agent_start.messageType` |
|---|---|---|---|
| a human typing | user message | a typed prompt | `"user"` |
| **a mailbox delivery** | `pi.sendUserMessage` | a typed prompt, with a `[mailbox …]` header | `"user"` |
| **a nudge** | `pi.sendMessage` + `customType` | an **extension message**, `display: true` | `"custom"` |

So: **it shows up as a prompt from prompt-trigger, not as a user prompt.** The
transcript carries the bracketed header (`[prompt-trigger nudge n1 #3/20 · every 5m ·
since 12:00Z · 13:30:04Z] …`), and with `triggerTurn: true` it starts a turn when the
agent is idle.

Three consequences, all intended:

- **Hooks keyed on user input do not fire** for a nudge, and prompt templates are not
  expanded — a nudge cannot accidentally run a `/command` that happens to appear in its
  text.
- **It cannot masquerade as a human instruction.** The fleet's attribution rule is that
  every message says who sent it; a nudge says *prompt-trigger*, and a mailbox message
  says `[mailbox …]`.
- **The model still receives the content** as conversation context, which is what
  `triggerTurn` acts on.

The alternative — `pi.sendUserMessage` — would make a nudge look *typed*, which reads
as a stronger instruction but destroys exactly the distinction above. It is not used.

## What the agent sees — and what it can remember

A tick is self-identifying, like the mailbox header:

```text
[prompt-trigger nudge n2 by=agent #3/20 · every 30m · since 12:00Z · 13:30:04Z] <text>
```

**The id is a handle, not a reason.** `n2` says which schedule fired; it cannot say
why it exists. Three things carry the reason, in order of durability:

| Carrier | Survives | Holds |
|---|---|---|
| the `text` in every tick | always — it is in the prompt | the instruction itself, which *is* the reason |
| `since HH:MM` in every tick (with the date, `since 12-24 23:50Z`, when the schedule crossed midnight — otherwise a `23:50` start beside a `00:10` fire reads backwards), `missed=N`, `by=`, and `last` on the final tick | always | when the schedule started, so a compacted context can place it |
| the `started` session entry | the transcript | `{ started, minutes, maxTicks, reason, at }` — the full record, written once |

The `started` entry exists because the first version recorded only *stops*: after a
context compaction the model would see a nudge firing with no memory of having
scheduled it, and nothing in the session to look up. A schedule that cannot explain
itself is a schedule the agent will eventually cancel out of confusion.

The default text is a check-in: *"Check-in: report anything that needs the operator's
attention, then continue."* — deliberately short, because it is paid for on every tick.

## The tool (when `PI_NUDGE_TOOL=1`)

```text
nudge(action: "now" | "start" | "stop" | "status",
      minutes?: number,     # >= 0.1, for start
      text?: string,        # the reason, for start
      max_ticks?: number,   # 1..500, for start
      id?: string)          # which schedule, for stop / now (all / first when omitted)
```

### Stopping a schedule when the result is achieved

An agent stops its own schedule with `nudge(action: "stop", id: "n2")` — **only when
`PI_NUDGE_TOOL=1`**, because a slash command is not model-callable. Two things must
therefore be true for self-stopping to work:

1. **the operator granted the capability** (`PI_NUDGE_TOOL=1`), and
2. **the nudge text tells the agent to stop it** — e.g. *"poll until target-1 answers,
   then `nudge stop n2`"*. Nothing else triggers the stop: the scheduler has no notion
   of "the goal was reached", and giving it one would mean the timer deciding what
   success means.

The id is in every tick, so the agent never has to remember it — it reads the prompt it
is answering.

### The argument contract (0.9.1)

Validation lives in `execute()`, not in the schema: TypeBox refinements are not applied to
tool arguments. Two rules came from a live self-test, not from reasoning:

- **Unknown parameters are refused**, and the error names the accepted set. A test call put
  the reason in `text_placeholder` instead of `text`; the key was silently dropped and the
  schedule ran with the built-in generic text — a nudge whose stated reason was not the one
  the caller meant.
- **`start` requires `text`** (unless the operator set `PI_NUDGE_TEXT`). The text is the
  reason *and* the memory; a generic "check in" fallback is the bill with a heartbeat.

Every start and stop appends a session entry with the reason, so a model-started schedule is
auditable.

### Who may stop what (0.9.2)

Every schedule records its origin: `by=agent` (a tool call) or `by=operator` (`PI_NUDGE_MINUTES`
or `/pi-trigger nudge on`). **`nudge(stop)` refuses an `by=operator` schedule**, and says so —
an agent tidying up its own schedules must not silently disable a check-in the operator
relies on. `/pi-trigger nudge off` stops anything. Without this the "three independent
stops" were a convention, not a rule.

## When a schedule ends, it says so

Budget exhaustion raises a **notification**, not only a session entry. From inside, a schedule
that finished was previously indistinguishable from one that stopped arriving — and the
difference matters: one means "the check is done", the other means "nobody is checking".

## Operator surface

```text
/pi-trigger nudge status              # every schedule: id, cadence, ticks/budget, missed
/pi-trigger nudge on [minutes] [text] # ADD a schedule (defaults from env), prints its id
/pi-trigger nudge off [id]            # stop one (or all), recorded with the reason
/pi-trigger nudge now [id]            # fire one tick immediately (first schedule by default)
```

The model-callable tool (when enabled) exposes the same actions with validation in
`execute()` — `minutes ≥ 0.1`, `1 ≤ max_ticks ≤ 500` — because TypeBox refinements are
not applied to tool arguments.

## Tests

| Case | Assertion |
|---|---|
| interval fires | with an injected clock, N ticks produce N messages |
| several schedules | two schedules with different cadences fire independently, each with its own id |
| the cap | a fifth `start` is refused, naming the running ids |
| migration | the single-object file written by 0.8.0 loads as one schedule |
| miss while busy | a tick during a turn increments *missed*, delivers nothing — and the next delivered tick says how many |
| tick budget | at `max_ticks` the schedule stops and records the reason |
| persistence | a new session loads `.nudge.json` and resumes with its counters |
| delivery | every tick is sent as `followUp`, never `steer` |
| tool gating | the tool is registered only with `PI_NUDGE_TOOL=1` |
| no envelope | a tick writes no inbox file and expects no reply |
| priority lane untouched | a `followUp` nudge leaves the priority lane free |
| off removes the file | `nudge off` deletes `.nudge.json`; a shutdown does not |
| floor | `minutes < 0.1` is refused, not clamped silently |

## Fleet wiring: the capability on every agent, no cadence anywhere

`PI_NUDGE_TOOL=1` is set on **all 15 agents** (compose), and `PI_NUDGE_MINUTES` on
**none**. That is the deliberate split the design argues for:

- every agent may **schedule and stop its own** prompts — the capability;
- no agent gets a **default cadence** — a fleet-wide interval would fire in every
  session, including unrelated work, and every tick is a paid model call.

So a nudge exists only when an agent decides it needs one, and stops when the agent
decides it is done (or the budget runs out, or the operator stops it).

**The consequence, stated plainly:** 15 agents can now continue working after their
order is done. The brakes are `max_ticks` (default 20, hard cap 500), the 4-schedule
cap, the idle-only rule, and `/pi-trigger nudge off` from the operator. An agent that
schedules itself without a stop condition is a bill with a heartbeat — the nudge text
should always say what ends it.

The capability is visible per agent in the generated registry (`Nudge` column), so
"what can this agent do" stays answerable without reading compose.

## Where this lands

- `prompt-trigger` **0.8.0** (new feature, minor bump), with **R17** in
  `extensions/prompt-trigger/docs/SPECS.md`: *a self-triggered prompt on an interval —
  persisted, capped, idle-only, delivered as `followUp`, never an envelope.*
- One new module (`src/nudge.ts`) so the scheduler is testable without the Pi runtime,
  the same shape as `src/reply-dedupe.ts`.
- No compose change: the feature is off unless an agent's env sets `PI_NUDGE_MINUTES`.

## Open questions for review

1. **Should the schedule survive a *different* agent?** `.nudge.json` is per exchange
   dir, so it is per agent by construction. If a work order moves between workers, the
   cadence does not follow — correct, or should the order carry it?
2. ~~Should a nudge be able to *stop itself*?~~ **Answered by the tool gate**: an agent
   can stop its own schedule only when `PI_NUDGE_TOOL=1`, because a slash command is
   not model-callable. So "stop if nothing changed" is available exactly where the
   operator enabled self-scheduling — the two capabilities are the same decision, and
   that is the right coupling.
3. ~~Keep `PI_NUDGE_WHEN_BUSY` as an escape hatch?~~ **Refused as a footgun** (see
   *Behaviour*): the only thing it enables is the burst the proposal itself warns
   about. Removing it also removed the reason for a lane setting — a tick that fires
   mid-turn is the only case where `steer` would mean anything, so both knobs went
   together.
