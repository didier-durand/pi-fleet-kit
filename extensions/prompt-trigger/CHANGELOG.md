# Changelog

## [0.12.3] - 2026-12-31 — the nudge accepts what a model actually sends

Reported by the operator:

```
nudge action="start" id="inc3-watch"   →   minutes must be a number >= 0.1
```

Two defects in one sentence. It answered a call that sent **no** minutes as if something unusable had been
sent, and it never said what a usable value looks like. `Number(undefined)` is `NaN`, and `NaN` fell into the
same branch as `"soon"`.

Now absent and wrong are different answers:
- **absent** falls back to the operator's configured cadence when there is one, and otherwise refuses with
  what to send: *"start needs `minutes` — the interval between ticks … e.g. nudge(action="start", minutes=5,
  text=…)"*;
- **wrong** refuses naming what arrived: *"minutes must be a number, got "soon""*, *"must be >= 0.1, got
  0.05"*.

And the accepted forms are the ones models actually write: `5`, `"5"`, `" 2.5 "`, `"5m"`, `"10 minutes"`.
`max_ticks` gets the same tolerance (`"10"` accepted, `"lots"` and `10 000` named in the refusal), and
`/pi-trigger nudge on` uses the same parser instead of its own copy.

Tests 171 → 174.

## [0.12.2] - 2026-12-30 — one request per turn, and the queue picks it

pi-developer-1 reported replies whose CONTENT belonged to a different order. The envelopes were fine —
checked against pi-coding-1's own maildir, all three ids were present, processed, and carried their
correct bodies — but the reply path was not:

```js
pi.on("agent_end", …) {
  const answer = finalAssistantText(ctx);          // the turn's final assistant text
  for (const [claimed, env] of workingReplies)     // EVERY pending request
    settleReply(…, env, answer);                   // … gets that SAME text
}
```

With the mailbox claiming every envelope it found, two requests could be pending in one turn, and the
second reply would carry the first order's answer — a crossing that no maildir inspection can reveal,
because the envelopes were never wrong.

Now the mailbox claims **at most one request per turn**, and when several are queued it admits the
**highest priority first, then the oldest id** — a steer-lane order must not wait behind a queued rename.
The remainder stays in `inbox/`, so queue depth keeps meaning "work not yet started".

Tests 169 → 171: a queued request is NOT answered with the first one's text (asserted from the replies,
not from the prompts), and priority wins over age at admission.

## [0.12.1] - 2026-12-30 — envelope ids were not unique fleet-wide

pi-developer-1 reported three symptoms under queue pressure — an old order delivered AFTER newer ones, a
reply that carried another order's content, and an order that never arrived — and asked whether the ledger
append raced the file write. It does not. The cause is one line:

```sh
ID="msg-$(date +%s%3N)-$$"
```

`$$` is the pid **inside the sender's own container**, and every container's pid namespace starts at 1, so
different agents routinely share pid values while sharing one clock. Two senders writing to one recipient in
the same millisecond produced the **same filename**, and the atomic `mv` **replaced** the first envelope with
the second:

    surviving body: CI compliance   ← the PR-31 order that was there a moment earlier is gone

One collision explains all three symptoms: an overwritten envelope is a lost order (mode 3); the survivor's
body under an id the sender correlates with a different order is the content mismatch (mode 2); and an id
already in the ledger makes a later legitimate message look "already handled" (a late/absent delivery,
mode 1).

Now `msg-<ms>-<pid>-<6 hex>`, in both `send.sh` and `newEnvelopeId`; `send.sh` also refuses to overwrite an
existing envelope and re-rolls up to five times. Tests 167 → 169, including the id shape on disk and a
five-send burst landing five envelopes.

## [0.12.0] - 2026-12-29 — one directive vocabulary: the directive is the command
## [0.12.0] - 2026-12-29 — one directive vocabulary: the directive is the command

The operator spotted the collision: `/reload` is Pi's own command AND our mail directive, and `/new`
collides the same way. So the identical word meant different things depending on whether it was typed
into the TUI or mailed, and worse — a message whose FIRST LINE merely *documented* the directive fired
it. (The author nearly reloaded an agent by explaining how to reload agents.)

Now the directive is the command it dispatches:

  /pi-trigger reload
  /pi-trigger new [kickoff]
  /pi-trigger restart [fresh]     ← reason on the following lines

No shadowing (Pi has no `/pi-trigger`), no translation table between the text and the command, and one
word for agents to learn. The bare `/reload`, `/new`, `/restart` still work as **deprecated aliases**
for one release: the reply leads with the OUTCOME and appends "the canonical directive is …", the ledger
records `legacy directive form`, and the trigger-file path notifies the operator too. An unknown
`/pi-trigger <sub>` is refused with the accepted list rather than guessed.

The parser is now one function for both channels (mail and trigger file), which is why the four
directives stopped being four copies of the same dispatch: a difference in one copy was invisible in the
others.

Tests 164 → 167: the canonical trio dispatches · a legacy form still runs AND reports the canonical one ·
an unknown sub is refused.

## [0.11.0] - 2026-12-28 — backpressure: new work waits, closing work does not

A flooded recipient cannot process faster than senders add work, and the mailbox had no way to say so —
an agent could be handed 40 messages while still working on the first. `send.sh` now measures the
recipient's queue before it writes:

```
send.sh: REFUSED — pi-worker-a has 12 queued message(s) (limit 10): inbox=10 working=2 pending=0 total=12
          Slow down rather than adding work: the recipient drains its queue as it processes.
          Replies and errors are never throttled; only new requests are. Retry later, or check with: send.sh --queue=pi-worker-a
```

Exit code **3**, distinct from usage (2) and failure (1), so a caller can tell "slow down" from "you typed
it wrong". `PI_MAIL_QUEUE_LIMIT` defaults to 10; `0` disables; a malformed value is a configuration error
rather than a silent default.

Three deliberate asymmetries:
- **replies and errors always pass** — they CLOSE work, so throttling them turns congestion into deadlock
  (the same reason duplicate-suppression is fail-open);
- **`processed/` is not counted** — it is history, and counting it would make any long-lived peer look
  saturated forever;
- **a count is a snapshot** — messages move between inbox and working as they are claimed, so the report
  says so instead of implying a stable queue length.

`--queue[=<agent>]` answers the question without sending: depth per directory, plus the age of the oldest
waiting message — because a queue of 12 that drains in seconds is a burst, while a queue of 3 with a
20-minute-old head is a stalled recipient, and no threshold can tell those apart.

The success line carries `queue=<n>` for requests, so a sender sees the pressure it is adding to and can
slow down before the gate refuses it.

Tests 159 → 164.

## [0.10.6] - 2026-12-28 — the same stale-context crash, one extension over

The operator reported pi exiting on `/new` with `ctx is stale after session replacement` from
git-status. Auditing our own timers for the same shape found it: the mailbox poller and the nudge ticker
capture a context at `session_start`, and after `/new` (or `fork`, `switchSession`, `reload`) that context
throws on **every** access — including `ctx.ui.notify` and the footer render.

Both timers now run through one guard: if a tick throws a staleness error, the timers **stop** (rather
than retrying into the same wall), the event is counted, and the next `session_start` resumes them and
says how many ticks were lost. Any other error is re-thrown, because a real defect must stay visible.

This is the third time today the same contract bit us — first the restart command using its own replaced
ctx, now the timers — so the rule is stated where the guard lives: a captured ctx/pi dies at replacement,
and long-lived callbacks must never hold one.

Tests 158 → 159.

## [0.10.5] - 2026-12-28 — a fresh restart crashed on the context it replaced

Reported by the operator as a crash banner:

```
pi crashed — This extension ctx is stale after session replacement or reload.
Do not use a captured pi or command ctx after ctx.newSession() …
```

That is Pi stating a contract we were breaking. The restart command did exactly this:

```js
await ctx.newSession({});        // the session (and every captured ctx/pi) is now dead
…
pi.appendEntry(…);               // stale
ctx.shutdown();                  // stale → crash
```

So a **fresh** restart replaced the session and then died on the way out — the agent stopped without a
restart, which is the one outcome the marker order exists to prevent (R3/R6: decide the session, write
the marker, then exit).

Now the post-replacement work runs inside `withSession`, on the ctx Pi hands over, and the audit line is
written **before** the replacement (a dead handle cannot record why it died). The `cancelled` branch is
the only place that still uses the original ctx — correct, because nothing was replaced in that case.

Tests 157 → 158, and the harness now **models the contract**: after `newSession` the old handles throw,
as the runtime's do. Negative-tested by reinstating the old shape, which fails with the same message the
operator saw (`stale use of ctx.shutdown after session replacement`). A mock that tolerates stale use
cannot see this bug — which is why the earlier suite was green while the fleet crashed.

## [0.10.4] - 2026-12-27 — the coordinator may drive the fleet

Operator decision: `pi-fleet-kit` may ask any agent to restart or reload, including itself (which it
could already do as itself). No extension code changed — the refusal was a configuration default:

```
PI_RESTART_ALLOWED_FROM  (default empty)  →  every peer refused, including the coordinator
```

`.env` now carries `PI_FLEET_RESTART_ALLOWED_FROM=pi-fleet-kit` and compose passes it to all fifteen
agents, so the answer lives in one line instead of sixteen.

The direction stays one-way and is now pinned by a test: the coordinator's request is dispatched, and
a **worker's** request is still refused — an allowance that is not transitive. `activate()` scrubs the
fleet's env on purpose, so the case declares the world after activation rather than inheriting it,
which is the ordering a fixture should always have.

`utils/check-compose-consistency.sh` gained the matching invariant: an agent declaring
`PI_RESTART_TOOL=1` must also declare exactly one `PI_RESTART_ALLOWED_FROM`. A capability whose
answer lives in a default is a capability nobody reviewed.

## [0.10.3] - 2026-12-27 — the sender side gets the same discriminator

0.10.2 fixed the receiver and left the other half of the same rule timed-only. Found by
reading my own change against its neighbour (the review pass, not a live incident):

```
shouldSuppressReply(…)  →  suppress iff a marker for this request is younger than
                           the window — WHATEVER THE BODY
```

So an agent replying through the extension could not send a second message in a dialog
either: the ack, then the proofs, was suppressed as a "duplicate" by the sender before
the receiver ever mattered. The doc has said "identical body" since 0.7.0.

Now the marker records the body digest and the envelope check compares the body:
same request + same body inside the window is a duplicate; a different body is a
follow-up and always leaves. A marker written by an older version carries no digest,
and an unknown body fails **open** (send) — the same direction every other doubtful
case in this file takes.

Tests 150 → 156: different body not suppressed · same body suppressed · digest-less
marker sends · a different body already in the sender's inbox is not evidence ·
same words with **different attachments** are not duplicates · an **undatable**
previous reply fails open.

Two of those came from pi-review-1's pass over 0.10.2, which found that the
discriminator I had just added was still incomplete:

- the attachment manifest is added at injection, not carried in the body, so two
  replies saying "PROOFS: attached" with different evidence sets compared equal —
  and the second run's evidence never reached the model;
- `if (Number.isFinite(at) && nowMs - at > windowMs) continue;` fell THROUGH to
  `return true` when `created` was unparsable, so an undatable reply suppressed
  forever — the exact opposite of "outside the window we inject".

## [0.10.2] - 2026-12-27 — a follow-up is not a duplicate

Found live, by a peer reporting a message it had to recover from `processed/`:

```
09:27:04  pi-testing-1 → pi-developer-1  corr msg-…-25198  "interim report: order dispatched"   4548 B
09:28:22  pi-testing-1 → pi-developer-1  corr msg-…-25198  "ESCALATION: worker replied BLOCKED"  4239 B
                                                        ↑ skipped as a "duplicate"
```

R12b compared `(sender, correlation)` and nothing else, so the second message of a
dialog was discarded — and the second message is the one that matters: the house
protocol is one message to acknowledge, a second to deliver proof.

The rule now matches what `docs/duplicate-replies.md` always said a duplicate is:
**same sender, same correlation, identical body, inside the window.** A different
body is a follow-up and is injected. An identical body outside the window is
injected too — at that distance it is a retry after a lost turn, not a
re-transmission.

Tests 148 → 150: the follow-up case (both injected, no skip notice, the escalation
reaches the model) and the identical-body case (still one prompt, still notified),
so the discriminator is pinned from both sides.

## [0.10.1] - 2026-12-26 — a refused restart is not answered as a request

Found live, in the fleet, by reading a reply against its ledger:

```
reply  : restart continue requested — the tab relaunches this agent continuing this session
ledger : restart continue: refused: pi-fleet-kit is not allowed to restart pi-developer-1
```

The directive's reply was hard-coded to the successful sentence, so **every** refusal — wrong
sender, capability off, already pending, no reason — came back describing a restart that had not
been requested. The ledger was right and the reply was wrong, which is the worst way round.

- The reply now carries the **outcome**: `refused: …` verbatim, or the `requested —` sentence only
  when a request was actually recorded.
- The `restart-tool` session entry now carries `reason`, so it can explain itself without being
  paired with the `restart-requested` line (pi-research's finding).
- The `race-scenario` harness now declares its environment and accepts tool registration: with
  `PI_RESTART_TOOL=1` in every fleet agent's shell it registered a tool the mock lacked and two
  race scenarios failed with `pi.registerTool is not a function` — the same trap as the nudge
  gate, one extension later.
- 148 tests, one new: a refused restart must answer `refused:`, never `requested —`.


## [0.10.0] - 2026-12-26 — restart from a message, in the same tab (`docs/restart.md`)

An agent can end its own process and have it relaunched **in its own Warp tab** by the loop the
tab runs — no host daemon, no dead tabs, no position drift.

- **`/restart` and `/restart fresh`** as a mail or trigger-file directive, and a `restart` tool
  when `PI_RESTART_TOOL=1`. The directive records intent; our own command `/pi-trigger restart`
  performs the session decision, the marker and `ctx.shutdown()`, because `newSession()` exists
  only in a command context.
- **Continue is the default on every path**; `fresh` requires the exact word or the boolean
  `true`. `fresh: "true"` and `1` are refused as client errors, never coerced — a coercion is how
  a continue becomes a fresh by typo. An unrecognised form (`/restart new`) is refused, not
  guessed.
- **Marker before exit, atomically** (`.restart-request.<agent>`); if it cannot be written the
  restart is refused, because exiting without it is a crash. `fresh` runs `newSession()` first,
  so the newest session is the one `--continue` resumes.
- **Idle only**: a request arriving mid-turn is dispatched from `agent_settled`.
- **A peer cannot restart an agent** unless listed in `PI_RESTART_ALLOWED_FROM`; a reason is
  mandatory and rides into the marker.
- **D3 fix (docs/restart.md)**: persisted nudge schedules are now loaded even when the nudge
  capability is off — kept, not ticked, and reported once. Losing a capability no longer silently
  orphans the intent file.
- 147 tests, 7 new: default-continue, exact-fresh, ambiguous refused, peer refused, marker then
  shutdown (order), fresh-before-marker, non-boolean `fresh` refused.


## [0.9.4] - 2026-12-26 — every nudge refusal says what ARRIVED (#35)

Three refusals in a row, identical text, and no way to tell whether the caller never sent
`text` or the transport dropped it. One of those is a defect worth chasing; a tool result
that says only "needs text" cannot distinguish them.

- Every refusal now appends a session entry — `{ refused, received, ... }` — where
  `received` is the sorted list of argument keys that reached `execute()`. The missing-text
  refusal adds `has_text`, so "no key at all" and "a key with an empty value" also separate.
- All four refusal paths covered: unknown parameter (with the offending keys), invalid
  `minutes`, invalid `max_ticks`, missing `text`.
- **The contract is unchanged**: `start` still requires a stated reason, unknown parameters
  are still refused. This only makes the next occurrence self-diagnosing.
- This file was itself repaired in the same change: the 0.9.x sections had been appended
  BELOW 0.8.0 (newest-first broken, header lost). check-extension now asserts that the first
  heading is the package version, which is what would have caught it.
- 140 tests, two new: the received set for a missing text, and for an unknown parameter.

## [0.9.3] - 2026-12-24 — `/new` by mail actually works

Field report: `Error: [prompt-trigger] /new failed: TypeError: ctx.newSession is not a
function`. The directive was calling `newSession()` on the **event** context, and that method
exists only on `ExtensionCommandContext` — a command handler. The 0.1.0 code predates that
distinction, and the tests passed because the mock ctx was richer than reality: it had
`newSession` on the tick's context.

- **The directive now dispatches `/pi-trigger new [kickoff]`** — our own command, the only
  place `newSession()` exists — exactly as `/reload` does for `ctx.reload()`. A command sent
  by a handler is checked for extension commands, so `expandPromptTemplates: true` is what
  makes it run rather than arrive as text.
- **Deferred when the agent is busy** (a session switch mid-turn is how a turn is lost),
  coalesced like `/reload`, and the kickoff goes through `newSession({ withSession })` so it
  lands in the NEW session rather than the one that just ended.
- **A `request` is answered by the extension** ("new session requested…"), because the
  directive produces no turn of its own.
- The mock `ctx` now returns `{ cancelled: false }` like the real API, and the six tests that
  asserted the broken behaviour assert the dispatch instead.

Operational consequence, now in the README: **a turn that never completes cannot be reset by
mail.** No `/new`, no directive, no message lands; `delivery failed after max attempts` is
what that looks like from the sender's side, and only a process restart clears it.

## [0.9.2] - 2026-12-24 — the nudge prompt says what a model needs to act once

Answering "is the format enough for you to remember what to do?": the instruction was,
the context was not. Four additions, all visible in every tick:

```text
[prompt-trigger nudge n1 by=agent #3/5 · every 1m · since 12:00Z · 2 missed · 12:03:04Z] <text>
[prompt-trigger nudge n1 by=agent #5/5 last · every 1m · since 12:00Z · 12:05:04Z] <text>
```

- **`missed=N`** — separates "act once" from "you were busy N times before this"; two
  identical prompts that call for different behaviour if the count is hidden.
- **`last`** — the final tick is marked, so no arithmetic under pressure and no waiting for
  a tick that is not coming.
- **`by=agent | by=operator`** — provenance, recorded on the schedule: an env cadence and
  `/pi-trigger nudge on` are the operator's, a tool call is the agent's.
- **The end is an event** — budget exhaustion now emits a notification, not only a session
  entry: from inside, a schedule that finished was indistinguishable from one that broke.
- **`since` carries a date when the schedule crossed midnight** — `since 12-24 23:50Z` before
  a `00:20:00Z` fire, instead of a time of day that read backwards.

**And the stop rule that provenance makes enforceable:** `nudge(stop)` **refuses to stop an
`by=operator` schedule** — an agent tidying up its own schedules must not silently disable a
check-in the operator relies on. The operator's `/pi-trigger nudge off` can stop anything.

136 tests.

## [0.9.1] - 2026-12-24 — the nudge tool's argument contract

Found by a **live self-test**: an agent scheduled a nudge with its reason in a
mistyped parameter (`text_placeholder`), and the tool silently ignored it, so the
schedule ran with the built-in generic text. Both halves of that are fixed.

- **Unknown parameters are refused**, and the error names the accepted set. A
  silently ignored argument is how a schedule ends up with a reason nobody wrote.
- **`start` requires `text`.** The text is the schedule's reason *and* its memory
  (it rides in every tick), so the generic "check-in" fallback is not a default — it
  is the bill with a heartbeat that `docs/nudge.md` warns about. `PI_NUDGE_TEXT` set
  by the operator still counts as a stated reason.
- The harness now deletes `PI_NUDGE_TEXT` too, and a test that starts a schedule
  must mock timers and stop it — the first version hung the suite on a live interval.

131 tests.

## [0.9.0] - 2026-12-24 — `/reload` as a mail directive

A fleet-wide refresh channel, which the API allows but does not make obvious.

- **`/reload` directive** (mail body, or a trigger file): consumed, **never injected as a
  prompt**, zero model calls. Reloads extensions, skills, prompts, themes and context files —
  the way to pick up an edited skill's new `description` without reopening the tab.
- **A `request` is answered by the extension itself**, immediately: waiting for a turn that
  will never happen is how a request turns into a false timeout. `reply`/`error`-typed
  envelopes fire the reload without a reply.
- **Deferred while running** — Pi cannot reload mid-turn — and **coalesced**: a second
  request while one is pending is dropped with a notice, not queued.
- **`/pi-trigger reload`** command: the reload itself. Terminal by contract (`ctx.reload()`
  tears the runtime down; code after the `await` would run from the pre-reload version).
- Dispatch uses `pi.sendUserMessage("/pi-trigger reload", { expandPromptTemplates: true })`
  because only *extension* commands are dispatched from an injected message — the built-in
  `/reload` cannot be reached that way.
- 129 tests, 4 of them new: the directive is not a prompt, the request is answered without a
  model call, the reload waits for `agent_settled` and coalesces, and the command reloads
  once and returns.

## [0.8.1] - 2026-12-24

- **Footer carries `nudge: N`** — the number of ACTIVE schedules, always shown, so a
  glance answers "is anything scheduled?". The per-schedule counters (ticks/budget) are
  one command away in `/pi-trigger nudge`; the footer is not a table.
- **The test harnesses declare their environment.** They inherited the shell's, and every
  fleet agent now carries `PI_NUDGE_TOOL=1`: that registered a tool the older mock did not
  define, so 64 tests failed locally while CI stayed green. Env is now explicit, the mock
  accepts tool/flag registration, and the gate is asserted in both directions.

## [0.7.1] - 2026-12-24 — dedupe notices no longer corrupt the TUI input line

The 0.7.0 dedupe notices were written with `console.error`, which in the TUI lands
on the message entry line and leaves garbage there (reported on the worker pool).
A raw stderr write is never the right channel for an extension:

- **interactive** → `ctx.ui.notify(...)`, the same channel the `/new` messages use;
- **headless/CI** → `pi.appendEntry("mailbox", { notice })`, recorded in the session
  and invisible on the terminal;
- the footer widget gains `· dupes: N` when a suppression has happened, so the
  count is visible without a notification per event.

A test now asserts both halves: the notice reaches `ui.notify`, and `console.error`
is never called during a duplicate skip.

## [0.7.0] - 2026-12-23 — one request, one reply (fail-open)

Fixes the defect documented in `docs/duplicate-replies.md`: the mailbox delivered
**two replies for one request** (identical body, same correlation, same session,
distinct ids, 2 s apart, `attempts: 0`). Observed on 2 of 4 agents across two
rounds — a sighting, not a scope: the reply path is the extension's, so the fix
applies to every agent that answers a request (all 15 carry the mailbox and this
extension); the leading hypothesis (extension loaded twice) was falsified by a
diagnostic — the Pi homes are identical — so the fix is at the send point and
holds whatever the mechanism is.

The rule is **fail-open by construction**: a duplicate wastes a turn, a suppressed
reply breaks a dialog. Every doubtful case sends.

- `src/reply-dedupe.ts` (new): `shouldSuppressReply` suppresses only when a
  previous reply for the same request is **provably present** (our marker, or the
  envelope in the sender's `inbox/`/`processed/`) **and** younger than
  `PI_REPLY_DEDUPE_WINDOW` (default 120 s). `markReplySent` writes the marker
  **after** the envelope lands, so a failed send leaves no memory and the retry
  goes through. `pruneMarkers` never removes a marker younger than the window.
- `writeReply`: consults it for `type: reply` only, logs
  `duplicate reply suppressed (request …)` to the session (never into the exchange
  dir — which may be the thing failing), and returns success so a caller cannot
  enter a retry loop.
- Receiver side: a duplicate **reply** is not injected twice into the turn, but it
  is still moved to `processed/` and still ledgered (`duplicate reply skipped …`),
  because untruthful bookkeeping makes the sender retry. **Requests are never
  deduped** — a re-sent order is legitimate and swallowing it stops work. The
  schema already forbids a request carrying a `correlation_id` (R9), so a
  correlation cannot be reused to smuggle work past the check.
- `error` replies are never suppressed: an error is information.

17 unit tests (`tests/reply-dedupe.test.ts`) with an injected clock, five marked
**LIVENESS** — they fail if someone later tightens dedupe: marker older than the
window, failed send retried, empty correlation, older evidence, re-sent request —
plus two end-to-end cases in `tests/mailbox.test.ts`.

## [0.6.0] - 2026-12-18 — priority messages (Pi's lane, no private queue)

- **A message can declare itself urgent** and reach the agent ahead of older
  traffic: `send.sh --priority[=1..9]` sets the envelope's `priority` field,
  and a first line of `PRIORITY:`, `PRIORITY: 2` or `[P2]` is accepted as a
  text marker (stripped before delivery; the structured field wins).
- **Delivered on Pi's `steer` lane** instead of `followUp`: a later priority
  message overtakes earlier normal ones without aborting the run — Pi
  delivers steer messages after the current turn's tool calls, before the
  next LLM call. Both lanes are Pi-owned, so **both stay visible in the TUI**;
  the extension deliberately keeps no private queue (a queued prompt the user
  cannot see is one they cannot trust).
- The ledger records the lane (`delivered: request (priority 2, steer lane)`),
  and an invalid `priority` is rejected fail-closed like every other field.

## [0.5.0] - 2026-12-13 — delivery is always queued (streaming-safe)

- **Fixed: "Agent is already processing. Specify streamingBehavior ('steer' or
  'followUp') to queue the message."** — the extension delivered from an
  "idle" branch without `deliverAs`, trusting its own `busy` flag. That flag
  can lag Pi's real state by a tick, so a prompt landing mid-turn was rejected
  by Pi and surfaced as an **extension error** — and, worse, the prompt file
  was left in a state the next tick re-processed, so the error repeated.
- Every delivery now carries `deliverAs: "followUp"` (harmless when idle: Pi
  delivers immediately and starts a turn).
- A rejected delivery no longer throws out of the tick: mailbox envelopes take
  the R10 requeue path (attempts+1 → `failed/` after MAX_ATTEMPTS), legacy
  file prompts retry on the next stable tick (bounded) and then land in
  `failed/` — nothing is lost silently, and no error loop is possible.
- Regression test replays the exact rejection (87 tests).

## [0.4.5] - 2026-12-01

- Delivered prompts are self-identifying: every mailbox delivery now begins
  with a header line — \`[mailbox <id>: request from <from> — reply via:
  send.sh <from> <body> --type=reply --correlation-id=<id>]\` for requests,
  \`[mailbox <id>: reply|error from <from> · correlation <id>]\` for
  replies/errors. The receiving LLM always knows the message id and the
  correlated-reply recipe without memory or lookup.
- Why: in multi-turn cascades (e.g. coding → review rounds), the automatic
  reply fires at the FIRST turn settle — it is a status report, and the
  reply obligation is consumed. The final completion report must then be a
  deliberately-sent \`--type=reply --correlation-id=<id>\` envelope:
  correlated, delivered, and free of reply-of-reply side effects.

## [0.4.4] - 2026-11-30

- Branch-coverage hardening: tests added for the reply-write failure path
  (unwritable sender inbox → failed/ + ledger note), the unreadable claimed
  envelope (safeRead degrades to an empty string → malformed), and the
  /pi-trigger command edges (unknown subcommand, dormant agent, print-mode
  output, empty ledger state, only-id/corrupt ledger lines). Branch coverage
  back above the 95% gate (94.5% → 95.4%).
- Cosmetic: an empty ledger timestamp renders as an em dash instead of a
  stray 'Z' in /pi-trigger list.

## [0.4.3] - 2026-11-30

- `/pi-trigger list`: a detailed mail log — every message sent, received and
  failed with origin (peer agent), type, message id, date and the ledger
  note. Sends are parsed from send.sh's `sent:' lines (session-scoped);
  receives/failures come from the persisted ledger, with origin/type
  re-read from the envelope copy when one survives in working/, processed/
  or failed/ (`?` fallback after retention prunes it).

## [0.4.2] - 2026-11-30

- Footer status: the extension renders its own `pi-trigger` widget once the
  mailbox bridge is active — `pi-trigger: sent: N · received: N · failed: N`.
  `sent` is observed on bash tool results (the only writer of send.sh's
  ``sent:'' line), `received` on every delivery (requests and replies),
  `failed` when THIS receiver moves an envelope to failed/ (malformed,
  max attempts, sender unreachable, no answer). Per agent, zeroed at
  session start.

## [0.4.1] - 2026-11-30

- Envelope protocol identity: every header now starts with `protocol`
  (`"pi-fleet-kit"`) and `version` (`"0.1.0"`), with `type` right
  after — `send.sh` and `buildReply` emit the same identity
  (`ENVELOPE_PROTOCOL` / `ENVELOPE_VERSION` in `src/envelope.ts`, kept
  in sync by a parity test). The receiver validates fail-closed when
  the identity is present; legacy (0.2–0.4) envelopes without it
  remain valid (additive change).

## [0.4.0] - 2026-11-27

- R14 — attachments: the envelope carries an optional `attachments`
  field (`[{name, bytes, sha256}]`, sorted by name, fail-closed
  validation: safe names, positive integer sizes, 64-hex sha256, max 10
  entries, strictly ascending). `send.sh --attach=<path>` (repeatable)
  stages files under the recipient's `attachments/<msg-id>/` BEFORE the
  envelope is written (copy-before-commit; the envelope is the commit
  point; a failed send cleans the staged dir; caps: 10 files / 20 MiB
  total). On delivery the extension appends ONE manifest line to the
  prompt so the receiving LLM knows where the files are; the body is
  never modified; orphaned staged dirs are inert. Additive: 0.3.x
  envelopes remain valid.

## [0.3.0] - 2026-11-26

- R13 — trace identity: envelopes carry a required `session_id` (the
  sending session's pi session id). The extension publishes its identity
  as `<exchange-dir>/.sender` at session start; `send.sh` reads it and
  fails closed without it. On delivery the extension appends a `mailbox`
  session entry, which pi-obs turns into an OTLP span link on the
  receiver's session span — distributed traces across agents.

# Changelog

## [0.12.3] - 2026-12-31 — the nudge accepts what a model actually sends

Reported by the operator:

```
nudge action="start" id="inc3-watch"   →   minutes must be a number >= 0.1
```

Two defects in one sentence. It answered a call that sent **no** minutes as if something unusable had been
sent, and it never said what a usable value looks like. `Number(undefined)` is `NaN`, and `NaN` fell into the
same branch as `"soon"`.

Now absent and wrong are different answers:
- **absent** falls back to the operator's configured cadence when there is one, and otherwise refuses with
  what to send: *"start needs `minutes` — the interval between ticks … e.g. nudge(action="start", minutes=5,
  text=…)"*;
- **wrong** refuses naming what arrived: *"minutes must be a number, got "soon""*, *"must be >= 0.1, got
  0.05"*.

And the accepted forms are the ones models actually write: `5`, `"5"`, `" 2.5 "`, `"5m"`, `"10 minutes"`.
`max_ticks` gets the same tolerance (`"10"` accepted, `"lots"` and `10 000` named in the refusal), and
`/pi-trigger nudge on` uses the same parser instead of its own copy.

Tests 171 → 174.

## [0.12.2] - 2026-12-30 — one request per turn, and the queue picks it

pi-developer-1 reported replies whose CONTENT belonged to a different order. The envelopes were fine —
checked against pi-coding-1's own maildir, all three ids were present, processed, and carried their
correct bodies — but the reply path was not:

```js
pi.on("agent_end", …) {
  const answer = finalAssistantText(ctx);          // the turn's final assistant text
  for (const [claimed, env] of workingReplies)     // EVERY pending request
    settleReply(…, env, answer);                   // … gets that SAME text
}
```

With the mailbox claiming every envelope it found, two requests could be pending in one turn, and the
second reply would carry the first order's answer — a crossing that no maildir inspection can reveal,
because the envelopes were never wrong.

Now the mailbox claims **at most one request per turn**, and when several are queued it admits the
**highest priority first, then the oldest id** — a steer-lane order must not wait behind a queued rename.
The remainder stays in `inbox/`, so queue depth keeps meaning "work not yet started".

Tests 169 → 171: a queued request is NOT answered with the first one's text (asserted from the replies,
not from the prompts), and priority wins over age at admission.

## [0.12.1] - 2026-12-30 — envelope ids were not unique fleet-wide

pi-developer-1 reported three symptoms under queue pressure — an old order delivered AFTER newer ones, a
reply that carried another order's content, and an order that never arrived — and asked whether the ledger
append raced the file write. It does not. The cause is one line:

```sh
ID="msg-$(date +%s%3N)-$$"
```

`$$` is the pid **inside the sender's own container**, and every container's pid namespace starts at 1, so
different agents routinely share pid values while sharing one clock. Two senders writing to one recipient in
the same millisecond produced the **same filename**, and the atomic `mv` **replaced** the first envelope with
the second:

    surviving body: CI compliance   ← the PR-31 order that was there a moment earlier is gone

One collision explains all three symptoms: an overwritten envelope is a lost order (mode 3); the survivor's
body under an id the sender correlates with a different order is the content mismatch (mode 2); and an id
already in the ledger makes a later legitimate message look "already handled" (a late/absent delivery,
mode 1).

Now `msg-<ms>-<pid>-<6 hex>`, in both `send.sh` and `newEnvelopeId`; `send.sh` also refuses to overwrite an
existing envelope and re-rolls up to five times. Tests 167 → 169, including the id shape on disk and a
five-send burst landing five envelopes.

## [0.12.0] - 2026-12-29 — one directive vocabulary: the directive is the command
## [0.12.0] - 2026-12-29 — one directive vocabulary: the directive is the command

The operator spotted the collision: `/reload` is Pi's own command AND our mail directive, and `/new`
collides the same way. So the identical word meant different things depending on whether it was typed
into the TUI or mailed, and worse — a message whose FIRST LINE merely *documented* the directive fired
it. (The author nearly reloaded an agent by explaining how to reload agents.)

Now the directive is the command it dispatches:

  /pi-trigger reload
  /pi-trigger new [kickoff]
  /pi-trigger restart [fresh]     ← reason on the following lines

No shadowing (Pi has no `/pi-trigger`), no translation table between the text and the command, and one
word for agents to learn. The bare `/reload`, `/new`, `/restart` still work as **deprecated aliases**
for one release: the reply leads with the OUTCOME and appends "the canonical directive is …", the ledger
records `legacy directive form`, and the trigger-file path notifies the operator too. An unknown
`/pi-trigger <sub>` is refused with the accepted list rather than guessed.

The parser is now one function for both channels (mail and trigger file), which is why the four
directives stopped being four copies of the same dispatch: a difference in one copy was invisible in the
others.

Tests 164 → 167: the canonical trio dispatches · a legacy form still runs AND reports the canonical one ·
an unknown sub is refused.

## [0.11.0] - 2026-12-28 — backpressure: new work waits, closing work does not

A flooded recipient cannot process faster than senders add work, and the mailbox had no way to say so —
an agent could be handed 40 messages while still working on the first. `send.sh` now measures the
recipient's queue before it writes:

```
send.sh: REFUSED — pi-worker-a has 12 queued message(s) (limit 10): inbox=10 working=2 pending=0 total=12
          Slow down rather than adding work: the recipient drains its queue as it processes.
          Replies and errors are never throttled; only new requests are. Retry later, or check with: send.sh --queue=pi-worker-a
```

Exit code **3**, distinct from usage (2) and failure (1), so a caller can tell "slow down" from "you typed
it wrong". `PI_MAIL_QUEUE_LIMIT` defaults to 10; `0` disables; a malformed value is a configuration error
rather than a silent default.

Three deliberate asymmetries:
- **replies and errors always pass** — they CLOSE work, so throttling them turns congestion into deadlock
  (the same reason duplicate-suppression is fail-open);
- **`processed/` is not counted** — it is history, and counting it would make any long-lived peer look
  saturated forever;
- **a count is a snapshot** — messages move between inbox and working as they are claimed, so the report
  says so instead of implying a stable queue length.

`--queue[=<agent>]` answers the question without sending: depth per directory, plus the age of the oldest
waiting message — because a queue of 12 that drains in seconds is a burst, while a queue of 3 with a
20-minute-old head is a stalled recipient, and no threshold can tell those apart.

The success line carries `queue=<n>` for requests, so a sender sees the pressure it is adding to and can
slow down before the gate refuses it.

Tests 159 → 164.

## [0.10.6] - 2026-12-28 — the same stale-context crash, one extension over

The operator reported pi exiting on `/new` with `ctx is stale after session replacement` from
git-status. Auditing our own timers for the same shape found it: the mailbox poller and the nudge ticker
capture a context at `session_start`, and after `/new` (or `fork`, `switchSession`, `reload`) that context
throws on **every** access — including `ctx.ui.notify` and the footer render.

Both timers now run through one guard: if a tick throws a staleness error, the timers **stop** (rather
than retrying into the same wall), the event is counted, and the next `session_start` resumes them and
says how many ticks were lost. Any other error is re-thrown, because a real defect must stay visible.

This is the third time today the same contract bit us — first the restart command using its own replaced
ctx, now the timers — so the rule is stated where the guard lives: a captured ctx/pi dies at replacement,
and long-lived callbacks must never hold one.

Tests 158 → 159.

## [0.2.0] - 2026-11-26

The mailbox protocol (SPECS v1.1.0, R9–R12): the prompt bridge becomes
the agent-to-agent mailbox from the fleet's mailbox architecture —
task delegation with answers.

- **Envelope (R9)**: messages in `inbox/` are JSON envelopes (id, from,
  to, type request|reply|error, correlation_id, created, body,
  attempts), built by the new `send.sh` helper — agents never
  hand-craft JSON. Fail-closed: malformed envelopes → `failed/` with
  the parse error recorded. Backward compatible: raw (non-JSON) files
  in the exchange root remain legacy prompts.
- **Maildir (R10)**: the exchange dir gains
  `inbox/working/pending/processed/failed`; claim = atomic
  `mv inbox → working`; completion = `working → processed` after the
  reply; `MAX_ATTEMPTS` (3) escalation; crash recovery replays
  `working/` at startup; `processed/` retention (last 100).
- **Ledger (R11)**: append-only `ledger.ndjson` of handled message ids
  — at-most-once work across restarts and delete failures (replaces
  the v1.0.0 duplicate-delivery risk).
- **Replies (R12)**: after a request's turn settles, a reply envelope
  (type reply, correlation_id echoed, body = the turn's final
  assistant text) is written to the sender's inbox; error replies
  after max attempts or interruption; dedupe by correlation_id;
  unreachable sender → failed/ + ledger note.
- 63 unit tests (22 legacy + 15 envelope + 26 mailbox lifecycle),
  all hermetic; coverage 98.9% statements / 96.2% branches / 100%
  functions — the house ≥95% bar met on every reported metric.

## [0.1.0] - 2026-11-23

First public release.

- **Unit tests + coverage CI**: 22 tests (real temp dirs, mocked poll
  interval, fs-race scenarios in a child process with mocked node:fs)
  covering dormancy, stability windows, rewrites, directives, followUp
  queuing and shutdown; `prompt-trigger-unit-tests` workflow reports
  coverage in the job summary (100% statements/branches/functions).
  Package metadata gains `"type": "module"` and a `test` script.

- Watches `PI_TRIGGER_DIR`; any regular file appearing there is injected
  into the session as if typed by the user, then deleted (one file = one
  prompt).
- `/new [kickoff]` directive on the first line starts a fresh session,
  optionally with a kickoff message.
- Stability check: only files unchanged across two consecutive polls and
  older than the stability window are consumed (atomic-write friendly).
- Zero token cost while idle; caps consumption at 5 files per tick.
- Unset `PI_TRIGGER_DIR` leaves the extension dormant.
- `/new` directive: session-control typing aligned with the host `ExtensionCommandContext` (runtime behavior unchanged).
