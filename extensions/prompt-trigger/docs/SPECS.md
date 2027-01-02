# prompt-trigger — file-triggered prompts for a running pi TUI

Specification version: 1.11.0 (semver — matches the tag `specs-prompt-trigger-1.11.0`)
Author: Didier Durand
Date: 2026-11-25

> **Status:** partially implemented — v0.1.0 ships R1–R8 (the
> prompt-dropper layer, live in the fleet). This revision adds
> **R9–R12: the mailbox protocol** (envelope, maildir state machine,
> ledger, replies), aligning the extension with the fleet's
> agent-to-agent mailbox architecture (summarized normatively in
> §Context and grounding, item 4) — specified ahead of implementation,
> so coding agents can execute it against this contract.

## Objective

`prompt-trigger` is a **pi coding agent extension** that bridges
automation to a running pi TUI: when a file appears in a watched
directory, its content is injected into the session **as if typed by the
user** (visible in the TUI, turn started or queued), and the file is
deleted. One file = one prompt.

It is the watchdog-to-agent bridge: an external process (cron, hook,
another agent, a script) drops a prompt file; the running agent picks it
up without the operator typing.

## Context and grounding

1. **Pi extension standard.** A TypeScript module (jiti-loaded, no build
   step) exporting a default factory over `ExtensionAPI`; loaded via
   repo-local `--extension /repo-extensions/prompt-trigger/prompt-trigger.ts`.
   Runs inside the pi process.
2. **Zero-token idle.** The poll loop (`readdirSync` + `statSync` per
   file) costs zero tokens. Tokens are consumed only when a prompt is
   actually delivered.
3. **Fleet context.** Each agent has its own exchange dir
   (`$PI_FLEET_KIT_HOME/pi-exchange/<agent>`, mounted as `/exchange`),
   so no agent sees another agent's files.
4. **The fleet mailbox (architecture summary, inlined).** The fleet
   exchanges work through per-agent maildirs under
   `pi-exchange/<agent>/`. Levels, as implemented:

   - **Level 1 — the message.** Agent-to-agent messages are JSON
     envelopes (`msg-<ts>-<pid>` id, `from`, `to`, `session_id`, `type`
     request|reply|error, `correlation_id`, `created`, `body`,
     `attempts`, optional attachments). REQUEST envelopes are built
     exclusively by `send.sh` and dropped atomically into the
     RECIPIENT's `inbox/`; REPLY and ERROR envelopes are built by the
     receiving extension itself (R12 — `buildReply`, never `send.sh`).
     The sending session's identity rides in the envelope (R13) so
     telemetry can tie the two agents' traces together.
   - **Level 2 — the work ledger.** The recipient's extension claims
     envelopes (atomic rename inbox → working), records handled ids in
     an append-only `ledger.ndjson` (at-most-once), delivers the body
     as a prompt, and auto-replies: a `reply` envelope echoing
     `correlation_id` lands in the ORIGINAL sender's inbox when the
     turn settles — task delegation with answers.
   - **Cross-cutting.** The maildir IS the state machine (inbox →
     working → processed/failed, plus pending); dotfiles are never
     consumed as prompts; per-agent dirs are pairwise-isolated (R8);
     the trace-identity chain (R13) makes every exchange a distributed
     trace; attachments (R14, planned) ride alongside the envelope
     under `attachments/<msg-id>/`.

   (The original architecture document, `pi-mailbox-arch.json`, was
   removed from the repository — this summary is normative now.)

## Artifact structure

```text
prompt-trigger/
├── prompt-trigger.ts          # the entire extension (single file, ~196 lines)
├── prompt-trigger.test.ts     # 22 tests (real temp dirs, mocked interval, fs-race scenarios)
├── scripts/
│   └── race-scenario.mjs      # child-process fs-race scenarios (mocked node:fs)
├── package.json               # pi package manifest
├── README.md · CHANGELOG.md
└── docs/
    ├── SPECS.md               # this document
    └── DEV_PLAN.md            # implementation plan
```

Single-file by design: the extension's entire logic (watching, stability
checks, directives, queuing) fits in one readable file.

## Glossary

- **Exchange dir** — `PI_TRIGGER_DIR`; the watched directory where prompt
  files are dropped. Mounted as `/exchange` inside the container.
- **Stability window** — a file must be unchanged across two consecutive
  polls AND have an mtime older than `STABILITY_MS` (500ms) before it is
  consumed. Atomic-write friendly: the producer writes to a temp name
  then renames into place, so the file is fully written before the
  extension sees it.
- **Consumed** — the file's content was sent to the agent, and the file
  was deleted.
- **`/new [kickoff]`** — the first line of the file: starts a FRESH
  session (token-free), optionally with a kickoff message as the first
  prompt of the new session.

## The dialog, end to end (normative walkthrough)

One agent asks another a question; the answer comes back. Two agents,
one exchange tree, two writers — and the writer role is the whole design.

**1. Send (agent A → agent B).** A's LLM invokes `send.sh` through its
   bash tool. The script stages attachments first (R14), then writes
   the request envelope atomically into B's `inbox/` — the envelope is
   the commit point. It prints one `sent:` line per envelope; that
   line is a wire contract (the tests parse it).

**2. Observe (A's extension).** The running extension never touches the
   outgoing envelope. It only parses `sent:` lines from bash tool
   results — ticking the footer counter and the `/pi-trigger list`
   log. A send outside the bash tool is invisible to A's extension.

**3. Catch (B's extension, every POLL_MS).** Poll B's own dir →
   stability window → **atomic claim** (`inbox/` → `working/`, one
   consumer wins) → fail-closed envelope validation (protocol identity,
   required fields) → ledger check (R11, at-most-once) → the body is
   injected as A-style user prompt (queued as `followUp` when B is
   mid-turn — never interrupting running work). Attachments ride
   alongside; the delivered prompt ends with the manifest line naming
   the exact paths (R14).

**4. Settle (B's extension, at `agent_end`).** The reply is NOT the
   agent's job. The extension takes the turn's final assistant text,
   `buildReply` echoes `correlation_id` and flips from/to, and writes
   the reply envelope atomically into **A's** `inbox/`. A turn that
   produces nothing usable yields an `error` envelope instead — the
   sender is never left waiting blind. The handled request moves to
   `processed/` (or `failed/` when the sender is unreachable).

**5. Re-catch (A's extension).** Symmetric to step 3: the reply is
   claimed, validated, ledgered, and delivered as A's next prompt —
   correlated on one traceId end to end (R13).

**Who writes what (the design's load-bearing asymmetry):**

| Envelope | Written by | Trusted because |
|---|---|---|
| outgoing request | `send.sh` (agent's bash tool) | fail-closed validation of what an LLM might get wrong |
| incoming delivery | the extension (claim → prompt) | correctness by construction |
| outgoing reply/error | the extension (`buildReply`) | correlation, addressing and identity computed from the parsed request — never re-typed by a model |

**Why replies bypass `send.sh`:** if the agent had to remember to reply,
a forgotten or mis-addressed reply would strand the requester (polling
sender, nothing coming). Automatic settle removes that failure surface:
replies are guaranteed, correlated by construction, and free of agent
choice. `send.sh` opens the conversation; the plumbing closes it.

## Requirements

| ID | Name | Summary | Priority | Status |
|---|---|---|---|---|
| R1 | Safety | Never harms or alters the agent; failures are silent (dormant) | 1 | shipped 0.1.0 |
| R2 | Zero-harm idle | Zero token cost while idle; tokens only on actual delivery | 2 | shipped 0.1.0 |
| R3 | Atomic-write safety | Only stable files are consumed; partial writes never reach the agent | 3 | shipped 0.1.0 |
| R4 | One file = one prompt | Each file is consumed (deleted) exactly once | 4 | shipped 0.1.0 |
| R5 | Directives | `/new [kickoff]` starts a fresh session; plain content is a prompt | 5 | shipped 0.1.0 |
| R6 | Queuing | Mid-run prompts queue as followUp instead of interrupting | 6 | shipped 0.1.0 |
| R7 | Dormancy | Unset `PI_TRIGGER_DIR` leaves the extension dormant | 7 | shipped 0.1.0 |
| R8 | Privacy | Dotfiles are never consumed; no agent can see another agent's files | 8 | shipped 0.1.0 |
| R9 | Envelope | Mailbox messages carry the standard envelope; `send.sh` builds them | 9 | shipped 0.2.0 |
| R10 | Maildir | inbox/working/pending/processed/failed + atomic claim | 10 | shipped 0.2.0 |
| R11 | Ledger | append-only handled-ids: at-most-once work; startup replay | 11 | shipped 0.2.0 |
| R12 | Replies | auto-reply envelope echoing correlation_id to the sender's inbox | 12 | shipped 0.2.0 |
| R13 | Trace identity | envelopes carry the sender session id; deliveries become session entries the receiver's telemetry links to the sender's trace (distributed traces) | 13 | shipped 0.3.0 |
| R14 | Attachments | messages carry files in `attachments/<msg-id>/`, listed in the header; send.sh copies them before the envelope commit | 14 | shipped 0.4.0 |
| R15 | Status surfaces | footer widget (sent/received/failed) + `/pi-trigger list` mail log: origin, type, id, date, ledger note; envelope copy consulted while it survives | 15 | shipped 0.4.2/0.4.3 |

### R1 — Never harms the agent

All filesystem failures (missing dir, unreadable file, delete failure)
are silently absorbed: the extension stays dormant or retries on the
next tick. No unhandled exceptions, no error dialogs.

### R2 — Zero-token idle

The poll loop runs every `POLL_MS` (1500ms) and does only filesystem
operations. No LLM calls, no network, no token cost.

### R3 — Atomic-write safety

A file is consumed only when:
- its size and mtime are unchanged across two consecutive poll ticks;
- its mtime is at least `STABILITY_MS` (500ms) old.

A file being rewritten between ticks is re-observed (size/mtime changed)
— never consumed mid-write. The re-observed version is consumed on a
later tick once stable.

### R4 — One file = one prompt

After consumption, the file is deleted (`tryDelete`). A delete failure
(prompt delivered but file kept) is silently retried on the next tick.
A file that vanishes between scan and read is skipped.

### R5 — Directives

- `content === "/new"` or `content.startsWith("/new ")`: a fresh session. This USED to call
  `(ctx as ExtensionCommandContext).newSession({})` from the tick — which throws, because the
  tick's context is an `ExtensionContext` and `newSession` is declared on
  `ExtensionCommandContext`. It now dispatches `/pi-trigger new [kickoff]`, and the command
  handler makes the call (SPECS R21).
  With a kickoff (`"/new review the PR"`), the kickoff text is sent as
  the first message of the new session.
- Any other content: delivered as a user message via
  `pi.sendUserMessage(content)`.

### R6 — Queuing

When the agent is streaming (`agent_start` → `agent_end`), prompts are
sent with `{ deliverAs: "followUp" }` — queued after the current work,
never interrupting. When idle, prompts are sent directly.

### R7 — Dormancy

`PI_TRIGGER_DIR` unset → no timer, no notification, no consumption.
The directory disappearing at tick time → silent tick (readdirSync
catches and returns).

### R8 — Privacy and isolation

- Files whose name starts with `.` are never consumed (dotfiles are
  never prompts).
- Non-regular entries (directories, symlinks) are skipped.
- Per-agent exchange dirs: each agent mounts its own
  `$PI_FLEET_KIT_HOME/pi-exchange/<agent>` as `/exchange` — no agent
  sees another agent's files.

### R9a — Envelope ids carry entropy: `pid` is per-container

An envelope id is `msg-<epoch-ms>-<pid>-<6 hex>`. The tail is not decoration: `pid` is the pid
**inside the sender's own container**, so every agent's shell has the same small values while the
clock is shared. Two senders writing to one recipient in the same millisecond produced the **same
filename**, and the atomic `mv` then replaced the first envelope with the second — one lost order and
one body/correlation mismatch. Reported as three separate symptoms by pi-developer-1 (2026-12-30);
`send.sh` additionally refuses to overwrite an existing envelope, and re-rolls the id up to five times.

### R9 — Envelope protocol (mailbox level 1)

Aligned with the fleet's agent-to-agent mailbox architecture
(§Context and grounding, item 4), the flat prompt-file format evolves
into the standard envelope:

- Every mailbox message is a JSON object with exactly these fields:
  `protocol` (fixed label: `pi-fleet-kit`), `version` (envelope schema
  version: `0.1.0`), `type` (`request` | `reply` | `error`), `id` (unique:
  `msg-<ts>-<pid>`), `from` (sender agent id), `to`
  (recipient agent id),
  `session_id` (the SENDING session's pi session id — the receiver's telemetry links its spans to the sender's trace, R13), `correlation_id` (echoes the request `id` on replies), `created`
  (ISO timestamp), `body` (the prompt text), `attempts` (retry counter,
  maintained by the extension) — plus the optional `attachments` field (file metadata list, R14).
  The protocol identity arrives with the schema 0.1.0 envelopes: legacy
  (0.2–0.4) envelopes without it remain valid (additive change); when
  present, the receiver validates fail-closed (a foreign protocol name or
  a malformed version moves the envelope to `failed/`). `send.sh` and
  `buildReply` emit the same identity — keep `ENVELOPE_PROTOCOL` /
  `ENVELOPE_VERSION` in `src/envelope.ts` and the shell header in sync.
- A `send.sh` helper (in the extension dir) builds and drops envelopes —
  **agents never hand-craft JSON**; malformed messages are impossible
  through the helper.
- **Backward compatibility (transition rule)**: a file in the exchange
  dir whose content is NOT a valid envelope JSON is treated as a legacy
  raw prompt (R5 behavior, consumed as today). Files in `inbox/` MUST be
  envelopes; a malformed envelope there is moved to `failed/` with the
  parse error recorded — never consumed, never silently dropped.

### R10 — Maildir state machine (mailbox level 1)

The exchange dir evolves from a flat drop zone into the maildir layout
(same root, subdirs added — the compose mount does not change):

```text
/exchange/
├── <legacy raw prompt files>   # backward compat: consumed as R4/R5
├── inbox/                      # envelopes awaiting consumption
├── working/                    # claimed, being processed
├── pending/                    # (reserved) scheduled/deferred messages
├── processed/                  # handled, reply written (bounded retention)
└── failed/                     # MAX_ATTEMPTS exhausted or malformed
```

- **Claim is atomic**: `mv inbox/<msg> working/<msg>` — same filesystem,
  atomic rename; exactly one consumer per inbox.
- **Completion**: after the reply is written, `mv working/<msg>
  processed/<msg>`.
- **Failure**: a processing error (or malformed envelope) moves the
  message to `failed/` — with the error recorded; after
  `MAX_ATTEMPTS` (3) failed delivery attempts, it stays in `failed/`
  and an error reply is sent to the sender (R12).
- **Crash recovery**: on session start, files found in `working/` are
  replayed (claimed but unfinished) — back to the head of processing.

### R11 — Ledger: at-most-once work (mailbox level 2)

- An append-only ledger file (`ledger.ndjson` in the exchange root)
  records every consumed message id.
- Before claiming a message, the extension checks the ledger: an
  already-handled id is moved straight to `processed/` (never
  re-executed) — at-most-once work, even across restarts and delete
  failures. The ledger replaces the delete-failure duplicate-delivery
  risk documented in v1.0.0's Risks section.

### R12 — Replies: task delegation (the architecture's key insight)

Prompting becomes asynchronous task delegation — every request gets a
reply, and replies are matchable:

- After a `request`-type envelope is handled (the agent's turn
  settles), the extension writes a **reply envelope** to the SENDER's
  inbox: `type: "reply"`, `correlation_id` = the request's `id`,
  `body` = the agent's answer (the turn's final assistant text).
- Replies are themselves mailbox messages — consumed by the sender's
  own prompt-trigger instance and injected as user messages (resume
  prompts).
- `error`-type replies carry the failure reason (after MAX_ATTEMPTS or
  a malformed body). A reply whose `correlation_id` is already in the
  sender's ledger is dropped (dedupe).
- - Delivered prompts are **self-identifying** (v0.4.5): every delivery
  begins with a header line naming the envelope —
  `[mailbox <id>: request from <from> — reply via: send.sh <from> <body>
  --type=reply --correlation-id=<id>]` for requests; for reply/error
  deliveries the line names type + correlation and carries NO reply
  recipe (no reply-of-reply by construction: only `request` deliveries
  schedule a settle reply).
- **Multi-turn tasks** (review loops, staged work): the automatic reply
  fires at the FIRST turn settle — it is a STATUS report, and the
  reply obligation is consumed. The final completion report is then a
  deliberately-sent `--type=reply --correlation-id=<id>` envelope
  (built by `send.sh`, which requires the correlation id for
  reply/error types): correlated in ledger and trace, delivered to the
  origin, free of reply-of-reply side effects.
- Reply path: the exchange dirs share a common parent
  (`$PI_FLEET_KIT_HOME/pi-exchange/`), so a reply to agent `from` is
  written to `/exchange/../<from>/inbox/` — resolved against the fleet
  layout. A request whose sender's inbox is unreachable is moved to
  `failed/` with a ledger note (an error reply has nowhere to go).

### R13 — Trace identity (distributed traces)

Every envelope carries `session_id` — the SENDING session's pi session
id (required, fail-closed). Chain of custody:

- the prompt-trigger extension publishes its identity as
  `<exchange-dir>/.sender` at session start (a dotfile: never consumed
  as a legacy prompt, R8-adjacent);
- `send.sh` reads it and fails closed without it — an untraceable
  message is refused, not sent;
- on delivery the extension appends a `mailbox` session entry
  (`pi.appendEntry`, custom entries are not LLM-visible);
- pi-obs derives live trace ids deterministically from the session id
  (`deriveTraceId`, R3b parity) and turns the branch's mailbox entries
  into OTLP span links on the receiver's session span
  (`traceId = deriveTraceId(sender session_id)` + the
  `pi.mailbox.session_id` link attribute) — Jaeger connects the two
  agents' traces. Replies carry the replier's session id, so the chain
  is traceable in both directions.

### R14 — Attachments

A message may carry files. They live in a per-recipient subdirectory
keyed by message id — `pi-exchange/<agent>/attachments/<msg-id>/` — and
are LISTED in the header:

- the envelope gains an OPTIONAL `attachments` field: an array of
  `{ name, bytes, sha256 }` (sorted by name); absent or empty means no
  attachments — 0.3.x envelopes remain valid (additive change);
- the path of each file is DERIVABLE (never stored):
  `attachments/<msg-id>/<name>` relative to the recipient's exchange
  dir (`/exchange/<agent>/attachments/<msg-id>/<name>` in-container);
- name safety (fail-closed): `[A-Za-z0-9][A-Za-z0-9._-]*`, ≤ 255 chars,
  no path separators, no leading dot (R8 adjacency: dotfiles are never
  prompts and never listed);
- caps at send (fail-closed in `send.sh`): ≤ 10 attachments and ≤ 20 MiB
  total per message — exceeding is a loud send error, NOTHING is sent;
- commit discipline: `send.sh --attach=<path>` (repeatable) COPIES each
  source into `attachments/<msg-id>/` BEFORE writing the envelope — the
  envelope is the commit point. An orphaned attachments dir (crash
  before the envelope) is inert: the receiver never scans
  `attachments/` without an envelope referencing it;
- the state machine moves ONLY the envelope (inbox → working →
  processed/failed): attachments stay in place, keyed by id — the
  receiver reads them after processing too; retention/cleanup is
  deferred to a later housekeeping step (non-goal for 0.4.0);
- delivery: when the envelope lists attachments, the extension appends
  ONE manifest line to the delivered prompt (so the receiving LLM knows
  where the files are): `\n[mailbox attachments: /exchange/<to>/attachments/<id>/<name> …]` —
  the body itself is never modified;
- replies may carry attachments by the same mechanism (e.g. a generated
  artifact flowing back);
- integrity: `send.sh` records sha256 per file; verification before use
  is the CONSUMER's responsibility (the mailbox is a transport, not a
  validator);
- telemetry: no new OTLP fields — the manifest line rides in the
  delivered text, captured by the existing prompt machinery.

### R16 — At most one reply per request (fail-open dedupe)

A request receives **at least one** reply, and duplicate replies for the same
correlation are suppressed inside a short window. The guarantee is deliberately
not "exactly one": a suppressed reply breaks a dialog, a duplicate only wastes a
turn, so every doubtful case sends. (Defect and rationale:
`docs/duplicate-replies.md`.)

- **Suppression rule (sender).** Before writing a `reply`, the extension looks for
  a previous reply for the same request — its own marker
  (`<self>/.replied/<request-id>`, which records the body digest) or the envelope
  itself in the sender's `inbox/` or `processed/`. Suppress **iff** one exists
  **and** it is younger than `PI_REPLY_DEDUPE_WINDOW` (default 120 s, `0`
  disables) **and** it carried the **same body**. Time alone cannot tell a
  transport duplicate from the second half of a dialog, so a different body
  always leaves; a marker written before digests existed fails open (send). A suppression logs
  `duplicate reply suppressed (request <id>)` to the session and returns success —
  never a send failure, which would invite a retry loop.
- **Marker ordering.** The marker is written **after** the envelope lands (atomic
  rename). A failed send therefore leaves no memory, and the retry goes through.
- **Never suppressed.** `error` replies (an error is information), replies with an
  empty request id (fail-open), and anything the check cannot read (fail-open).
- **Requests are never deduped.** A re-sent order is legitimate — a sender whose
  reply was lost re-asks. The schema already forbids a request carrying a
  `correlation_id` (R9), so a correlation cannot be reused to smuggle a second
  request past the reply check.
- **Receiver side.** A duplicate `reply` is not injected into the turn a second
  time, but it is still moved to `processed/` and still recorded in the ledger
  (`duplicate reply skipped …`): bookkeeping that lies makes the sender retry.
  A duplicate here means **same sender, same correlation, identical body AND
  identical attachment manifest, inside the window** — the content is the
  discriminator. The manifest is compared separately because it is added at
  injection rather than carried in the body, so two replies with the same words
  and different PROOFS are a dialog, not a duplicate. Matching on `(sender,
  correlation)` alone cannot distinguish a transport duplicate from the second
  half of a dialog, and a dialog is the house protocol: one message to
  acknowledge, one to deliver proof. Found live 2026-12-27 — an interim report
  and then an ESCALATION from the same agent for the same request, 78 s and 300
  bytes apart, and the escalation was skipped. A different body is a follow-up
  and is always injected, and a previous reply whose `created` cannot be parsed
  **fails open**: an envelope we cannot date is one we cannot prove is inside the
  window, so the cheap failure (a duplicate turn) is chosen over the expensive one
  (a swallowed answer).
- **Pruning.** Markers are pruned above a retention floor, but never while
  younger than the window — pruning a young marker opens the gap between the
  check and the write that the window exists to close.

### R23 — Restart: continue by default, fresh only on an exact request

`/restart` and `/restart fresh` (mail or trigger file) plus a `restart` tool, all three behind the
one capability switch `PI_RESTART_TOOL=1` — the name says *tool* but it gates the mail directive
too, because a capability that is half-off is worse than one that is off. The directive **records** intent; `/pi-trigger restart` performs it, because
`newSession()` exists only in a command context and the marker must precede `ctx.shutdown()`.

- **Continue is the default on every path** — absent `fresh`, `fresh: false`, and anything that is
  not the boolean `true` (`"true"`, `1`) which is a refused client error, not a coercion.
- The accepted directive forms are exactly `/restart` and `/restart fresh`; every other
  `/restart …` is refused with both forms named. A destructive verb may not guess.
- Session decision → marker (atomic) → shutdown, in that order; no marker means no restart.
- Idle only (deferred to `agent_settled`), a reason is mandatory, and a peer may not restart an
  agent unless listed in `PI_RESTART_ALLOWED_FROM`.
- **The reply carries the outcome, never the intent**: `refused: …` when anything declined, the
  `requested —` sentence only when a request was recorded. A hard-coded success sentence made
  every refusal read as a request (fixed in 0.10.1).
- The marker is the only signal the tab's `agent_watch.sh` loop reads; `fresh` is applied by the
  agent beforehand and is never re-interpreted at relaunch.

### R24 — Persisted nudge schedules survive capability loss

The loader reads `<exchange>/.nudge.json` regardless of `PI_NUDGE_*`. With the capability off the
schedules are **kept, not ticked**, and reported once. The file is intent, the env is capability:
losing the second must delete neither the first nor the operator's expectation that nothing fires.
(`docs/restart.md` D3.)

### R26 — One directive vocabulary: the directive IS the command

`/pi-trigger reload`, `/pi-trigger new [kickoff]`, `/pi-trigger restart [fresh]` are the directives —
the same words the command takes, in mail or in a trigger file.

The bare `/reload`, `/new` and `/restart` are **deprecated aliases**, honoured for one release. They
shadowed Pi's own `/reload` and `/new`: the identical token meant something different depending on
whether it was typed or mailed, and a message whose first line merely *documented* the directive fired
it. A legacy directive still runs and the reply carries the canonical form; the ledger records
`legacy directive form (canonical: …)` so the migration is visible rather than assumed.

An unknown `/pi-trigger <sub>` is **refused with the accepted list**, never guessed.

### R21 — Directives that need a command context dispatch one

`newSession()` and `reload()` are declared on `ExtensionCommandContext` only; a mailbox tick
has `ExtensionContext`. A directive therefore cannot call them and must dispatch an extension
command instead:

- `/new [kickoff]` → `pi.sendUserMessage("/pi-trigger new [kickoff]", { expandPromptTemplates: true })`
- `/reload` → `… "/pi-trigger reload" …`

`expandPromptTemplates: true` is load-bearing: without it the text reaches the model as a plain
user message (and a built-in name would not dispatch at all — only *extension* commands do).
Both are deferred to `agent_settled` when the agent is busy, and the kickoff is sent through
`newSession({ withSession })` so it lands in the replacement session.

Guarded by tests that assert the tick **never** calls `newSession` itself — the mock that used
to allow it hid this bug for three versions.

### R20 — The nudge prompt carries context, not just mechanics

Every tick states: `id`, **`by=`** origin, `#tick/budget`, **`last`** on the final tick,
cadence, `since` (**with the date** — `since 12-24 23:50Z` — when the schedule crossed
midnight, so the start can never read as later than the fire), **`missed=N`** when non-zero, fire time — then the text.

- `missed` distinguishes a repeated attempt from a first check. The word is the
  consequence — a check did not happen — not the mechanism (the scheduler did not choose to
  skip; the agent was mid-turn). The state field is `missed` too; a legacy `skipped` key is
  still read.
- `last` means no further tick is coming; nothing is left to infer.
- `by=` decides whether the agent may stop the schedule at all: **`nudge(stop)` refuses an
  `by=operator` schedule** (an env cadence or `/pi-trigger nudge on`). The agent stops its
  own; the operator's `/pi-trigger nudge off` stops anything. Without this the "three
  independent stops" were a convention, not a rule.
- A schedule's **end** is an event: budget exhaustion notifies, so "finished" is never
  confused with "stopped arriving".

### R19 — The nudge tool's argument contract

`minutes` accepts what a model actually writes — a number, a numeric string, `"5m"`, `"10 minutes"` — and
**absent is not the same as wrong**: an absent cadence falls back to the operator's configured one when it
exists, and otherwise refuses with the shape to send; a wrong value is refused naming the value that
arrived. `max_ticks` gets the same tolerance. (Defect and rationale: CHANGELOG 0.12.3.)

- **Unknown parameters are refused**, naming the accepted set (`action`, `minutes`,
  `text`, `max_ticks`, `id`). TypeBox does not validate tool arguments strictly, so this
  lives in `execute()`; a silently dropped argument is how a schedule acquires a reason
  nobody wrote (observed live: `text_placeholder` instead of `text`).
- **`start` requires a reason.** `text` must be non-empty unless the operator set
  `PI_NUDGE_TEXT`. The built-in fallback text is not a reason: it says "check in", which is
  the bill-with-a-heartbeat case the design refuses.
- Tests that start a schedule mock the timers and stop it; a live interval otherwise keeps
  the test process alive (the suite hung once while this was written).
- **Every refusal records what ARRIVED**: a session entry `{ refused, received, ... }` where
  `received` is the sorted argument keys that reached `execute()` (plus `has_text` for the
  missing-reason refusal, and the offending keys for an unknown parameter). Without it, "the
  caller never sent the reason" and "the transport dropped it" are indistinguishable — and
  one of them is a defect worth chasing (#35, 0.9.4).

### R18 — `/pi-trigger reload` is a directive: a fleet-wide refresh channel

`/pi-trigger reload` as a mail body (or the whole content of a trigger file) reloads extensions, skills,
prompts, themes and context files. This is the channel for "I edited a skill, refresh the
agents" without reopening a tab.

- **Directive, not a prompt.** The body is consumed and never injected; no model call is
  made, and the memo is moved to `processed/` with a ledger note.
- **A `request` is answered by the extension**, immediately and with fixed text. The agent
  produces no turn, so a request left to the normal reply path would time out into a false
  failure. `reply`/`error`-typed envelopes fire the reload with no reply.
- **Deferred**: Pi cannot reload while the agent is running. A request arriving mid-turn is
  recorded and dispatched from `agent_settled`.
- **Coalesced**: while one is pending, a further `/reload` is dropped with a notification and
  a `reload-coalesced` entry — never queued. Repeated reloads across 15 agents re-read every
  watched mount; a queue is how that becomes a storm.
- **The dispatch must be an extension command.** `pi.sendUserMessage(text, {
  expandPromptTemplates: true })` dispatches *registered extension commands*; the built-in
  `/reload` is not reachable from a handler. Hence `/pi-trigger reload`.
- **The command is terminal.** `ctx.reload()` emits `session_shutdown` and rebuilds the
  runtime; code after the `await` runs from the pre-reload version, so the handler returns
  immediately.
- **Costs, stated:** the extension restarts itself — mail counters and dedupe markers reset;
  nudge schedules survive only because they are persisted in `<exchange>/.nudge.json`. A
  reload requested by the operator is never lost silently: `reload-requested`, `reload` and
  `reload-coalesced` are session entries.

### R17 — Nudge: a self-triggered prompt on an interval

A session may prompt **itself** on a schedule, without occupying a turn. Design and
rationale: `docs/nudge.md`.

- **Off by default.** `PI_NUDGE_MINUTES` unset ⇒ no schedule. A sub-floor interval
  (`< 0.1` min) is **refused**, never clamped.
- **Idle-only, no opt-out.** A tick that lands mid-turn increments *missed* and
  delivers nothing: a short interval against a long turn would otherwise burst at
  settle time.
- **Delivery is `followUp`, never `steer`.** `steer` is reserved for priority; a tick
  only fires when idle, so there is no lane setting.
- **Hard tick budget** (`PI_NUDGE_MAX_TICKS`, default 20, cap 500). At the budget the
  schedule stops itself and records why: every tick is a paid model call.
- **Persisted** in `<exchange>/.nudge.json` with its counters, loaded at
  `session_start`. Without an exchange dir the cadence runs in memory and says so once.
  `session_shutdown` clears the timer and **keeps** the file; only `nudge off` removes
  it.
- **Not a mailbox message**: no envelope, no `correlation_id`, no reply expected. The
  tick is a `prompt-trigger-nudge` custom message that identifies itself
  (`[prompt-trigger nudge #n/N · every Xm · HH:MM:SSZ] <text>`).
- **Model-callable tool** (`nudge`) registered only when `PI_NUDGE_TOOL=1`; arguments
  validated in `execute()`, because TypeBox refinements are not applied to tool args.
  `action: stop` takes `id` to stop ONE schedule (all when omitted) — the id is a
  parameter, never overloaded onto `text`.
- **Operator surface**: `/pi-trigger nudge [status|on <minutes> [text]|off|now]` and a
  footer widget line.

## Explicit non-goals

- **Watching (inotify/FSEvents)** — the extension polls on a timer, not
  with filesystem events. Polling is portable, zero-dependency, and
  sufficient for the 1.5s latency budget.
- **Multiple files per prompt** — one file = one prompt; no batching.
- **Priority ordering** — files are consumed in sorted-name order.
- **File content validation** — the content is delivered as-is; no
  syntax or format checking.

## Deliverable specification

- Ships as a Pi Package (`pi-prompt-trigger` on npm).
- Published tarball: exactly `prompt-trigger.ts`, `README.md`,
  `CHANGELOG.md`.
- Test suite: 22 tests (real temp dirs, mocked poll interval via
  `mock.timers`, fs-race scenarios in a child process with mocked
  `node:fs`), coverage 100% statements / 100% branches / 100% functions.

## General constraints

- Zero external dependencies at runtime (only `node:fs`, `node:path`).
- `POLL_MS` = 1500ms; `STABILITY_MS` = 500ms; `MAX_FILES_PER_TICK` = 5
  (observation cap — the cap gates the observe loop, not consumption).
- The extension clears its timer on `session_shutdown`.

### R15 — Status surfaces

- The footer widget (v0.4.2): `pi-trigger: sent: N · received: N · failed: N` —
  `sent` observed on bash tool results, `received`/`failed` ticked by the
  extension itself.
- The `/pi-trigger list` command (v0.4.3): a detailed mail log —
  SENT rows parsed from send.sh's `sent:' lines (session-scoped),
  RECEIVED/FAILED rows from the persisted ledger with origin/type resolved
  from the surviving envelope copy (`?` after retention prunes it),
  newest-first, at most 20 rows per section.
### R25 — Backpressure: new work waits, closing work does not

A flooded recipient cannot process faster than senders add work, and the mailbox had no way to say so.
`send.sh` now measures the recipient's queue before writing and **refuses a REQUEST** at or above
`PI_MAIL_QUEUE_LIMIT` (default 10; `0` disables), exit code **3** — distinct from usage (2) and failure (1)
so a caller can tell "slow down" from "you typed it wrong".

- **Depth is inbox + working + pending**: what still has to be processed. `processed/` is history; counting
  it would make a busy peer look permanently saturated.
- **Replies and errors are never throttled.** They close outstanding work and therefore reduce pressure,
  and the same principle that keeps duplicate-suppression fail-open applies: a suppressed reply breaks a
  dialog, a slow-down only costs time.
- **`--queue[=<agent>]`** prints `inbox=N working=N pending=N total=N` plus the age of the oldest waiting
  message, and says it is a snapshot: counts move as the recipient claims and completes messages.
- **A malformed limit is a configuration error**, not a silent default — the fleet should not discover its
  threshold by accident.
- The success line carries `queue=<n>` for requests, so a sender sees the pressure it is adding to and can
  slow down *before* the gate refuses it.

## Open questions

- **inotify-based watching**: could reduce latency from 1.5–3s to
  <100ms. Deferred: platform-specific (inotify/FSEvents/ReadDirectoryChangesW)
  and the 1.5s budget is sufficient for the watchdog use case.
- **Prompt priority**: a high-priority flag (filename prefix) that
  consumes before lower-priority files. Deferred: no current need.

## Revision history

| Version | Date | Author | Change |
|---|---|---|---|
| 1.0.0 | 2026-11-25 | Didier Durand | retroactive spec from shipped v0.1.0; versioned per house convention |
| 1.1.0 | 2026-11-25 | Didier Durand | mailbox protocol: R9 envelope + send.sh, R10 maildir state machine, R11 ledger (at-most-once), R12 replies with correlation — aligned with pi-mailbox-arch.json levels 1–2; per-requirement status column added |
| 1.1.1 | 2026-11-26 | Didier Durand | R9–R12 implemented and shipped in v0.2.0; statuses updated |
| 1.2.0 | 2026-11-27 | Didier Durand | R13 trace identity specified and shipped in v0.3.0 (session_id in envelopes, .sender identity file, mailbox session entries, pi-obs span links); the fleet mailbox architecture summary inlined (normative) after pi-mailbox-arch.json was removed |
| 1.2.1 | 2026-11-27 | Didier Durand | step-4 divergence references repointed to the inlined architecture summary |
| 1.3.0 | 2026-11-27 | Didier Durand | R14 attachments specified and shipped in v0.4.0: optional header field (name/bytes/sha256, fail-closed validation), attachments/<msg-id>/ staging with copy-before-commit, delivery manifest line, orphan discipline |
| 1.4.0 | 2026-11-30 | Didier Durand | R15 status surfaces: footer widget (shipped v0.4.2) and /pi-trigger list mail log (shipped v0.4.3) specified |
| 1.4.1 | 2026-11-30 | Didier Durand | the dialog end to end: normative walkthrough of the round trip (send → catch → settle → re-catch) with the writer/asymmetry table; level-1 summary corrected — reply/error envelopes are built by the extension (R12), not `send.sh` |
| 1.5.0 | 2026-12-01 | Didier Durand | self-identifying deliveries: the delivered prompt carries a mailbox header line (id, sender, correlated-reply recipe); multi-turn tasks specified — first-turn auto-reply is a status, the final report is a --type=reply correlated envelope (shipped v0.4.5) |
| 1.6.0 | 2026-12-23 | Didier Durand | R16 specified and shipped in v0.7.0: fail-open duplicate-reply suppression (marker written after the send, bounded `PI_REPLY_DEDUPE_WINDOW`, errors and requests never deduped, receiver skips the *injection* but keeps the bookkeeping) — fixes the defect in `docs/duplicate-replies.md` |
| 1.12.0 | 2026-12-26 | R23 (restart: continue by default, exact-fresh only) and R24 (nudge schedules survive capability loss) specified and shipped in v0.10.0 |
| 1.11.0 | 2026-12-24 | R21 specified and shipped in v0.9.3: a directive that needs a command context dispatches an extension command — `/new` by mail threw `ctx.newSession is not a function` for three versions because the mock ctx was richer than reality |
| 1.10.0 | 2026-12-24 | R20 specified and shipped in v0.9.2: `missed`, `last`, `by=` provenance, a notified end, and the stop rule that provenance makes enforceable (the agent may not cancel an operator schedule) |
| 1.9.0 | 2026-12-24 | R19 specified and shipped in v0.9.1: the nudge tool refuses unknown parameters and requires a stated reason for `start` — found by a live self-test in a real session |
| 1.8.0 | 2026-12-24 | R18 specified and shipped in v0.9.0: `/reload` as a mail directive — directive-only (no model call), request answered by the extension, deferred to `agent_settled`, coalesced, dispatched as `/pi-trigger reload` because only extension commands dispatch from an injected message |
| 1.7.0 | 2026-12-24 | Didier Durand | R17 specified and shipped in v0.8.0: nudge — a self-triggered prompt on an interval, persisted, capped, idle-only, delivered as followUp, never an envelope (integrates pi-personal's interval-nudge proposal as a feature of this extension rather than a second one) |
| 1.10.0 | 2026-12-28 | Didier Durand | R25 backpressure specified and shipped in v0.11.0: `send.sh` refuses a REQUEST at/above `PI_MAIL_QUEUE_LIMIT` (exit 3, distinct from usage 2 and failure 1), depth = inbox+working+pending (`processed/` is history), replies and errors never throttled, `--queue[=<agent>]` reports depth plus the oldest head's age and says a count is a snapshot |
| 1.11.0 | 2026-12-29 | Didier Durand | R26 one directive vocabulary specified and shipped in v0.12.0: the directive is the command it dispatches (`/pi-trigger reload`, `new [kickoff]`, `restart [fresh]`); the bare `/reload`, `/new`, `/restart` are deprecated aliases honoured for one release because they shadow Pi's own commands and fire on a message that only documents them |
