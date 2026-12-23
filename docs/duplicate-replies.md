# Duplicate replies: one request, two answers

**Status:** **implemented** in `prompt-trigger` 0.7.0 (SPECS R16), tests in
`extensions/prompt-trigger/tests/reply-dedupe.test.ts` and `mailbox.test.ts`.
**Found:** 2026-12-23, while verifying that the worker pool had picked up the
`run-task` skill (fleet PR #15).
**Severity:** medium for questions (a wasted turn), **high for work orders** —
one `Deliverable` answered twice invites a double action.

**Scope:** the defect was *observed* on the worker pool, but it is **not a
worker defect and the fix is not worker-scoped** — the reply path lives in the
`prompt-trigger` extension, which all **15 agents** load (every service carries
`PI_MAILBOX=1` and the extension, with no per-agent override). Any agent that
answers a request gets the same suppression, and any agent that receives replies
gets the same injection skip. The workers are simply where a rich enough message
volume made it visible.

**Direction of the fix:** the cure must never outweigh the disease. Suppressing a
reply breaks a dialog; duplicating one wastes a turn. Every proposal below is
therefore fail-open — see *Principle* below.

## What was observed

Eight requests were sent to the four `pi-worker-*` agents over two rounds. Four
of the eight deliveries produced **two reply envelopes** for a single request:

```text
round 1  worker-b  → 2 replies     round 2  worker-b  → 2 replies
round 1  worker-d  → 2 replies     round 2  worker-d  → 2 replies
worker-a, pi-worker-c: 1 reply each, every round
```

The two envelopes of a pair are indistinguishable in content and provenance:

| Field | Reply #1 | Reply #2 |
|---|---|---|
| `id` | `msg-1798033826866-15839` | `msg-1798033828084-1` (different) |
| `correlation_id` | `msg-1798033817729-2899991` | **same** |
| `session_id` | `01a2a1be…` | **same** |
| `created` | `13:50:26` | `13:50:28` (2 s later) |
| `attempts` | `0` | **`0`** |
| `body` | identical | identical |

`attempts: 0` on both is the important one: this is **not a retry**. A retry
re-sends the same envelope (same `id`); these are two independent send calls.

Both were delivered to the requester's session — the receive path has no reason
to reject the second, because it is a well-formed reply it has never seen.

## What the code guarantees today

`extensions/prompt-trigger/prompt-trigger.ts`, the reply path:

```ts
const workingReplies = new Map<string, Envelope>();   // in-memory, per process
// on settle:
for (const [claimed, env] of [...workingReplies]) {
    workingReplies.delete(claimed);                   // deleted BEFORE sending
    settleReply(pi, dir, selfId, claimed, env, answer);
}
```

Two facts follow:

1. **Within one process, one request cannot produce two replies** — the entry is
   removed before the write, and a second settle finds an empty map.
2. **Delivery and processing are at-most-once per envelope `id`** (the ledger
   check). `correlation_id` is echoed end to end, but it is **never used as a
   dedupe key anywhere**.

So the duplicate does not come from the loop above. It comes from something
*outside* it producing a second send, in the same session, two seconds later.

## Hypotheses, ranked, each with its own falsification

| # | Hypothesis | Why it fits b/d only | How to falsify |
|---|---|---|---|
| 1 | **The extension is loaded twice** in those sessions — a copy installed in the Pi home *plus* the `/repo-extensions` mount. Two instances, two independent `workingReplies` maps, two writes. | b/d hold the oldest Pi-home volumes: they ran DeepSeek before the pool moved to Mistral, a/c did not | `ls -R /home/pi/.pi/agent` on b vs a — a stale `prompt-trigger` copy is decisive. **Prediction if true:** pi-obs must be emitting *doubled tool spans* for b/d as well |
| 2 | The settle hook runs twice for a multi-turn answer (tool turn + answer turn) | would hit all four, so it does not explain a/c | correlate duplicates with turn count in the session files |
| 3 | The request is claimed twice, under two different working files | ruled out: one delivery, one ledger entry | already checked |

Hypothesis 1 was the one worth spending on first, because if it held the reply
would be a **symptom** (duplicate instances would also double telemetry, polling
and token accounting). **It was falsified on 2026-12-23** by the diagnostic below:
the two agents' Pi homes are byte-for-byte the same shape —

```text
pi-worker-a and pi-worker-b: auth.json bin models-store.json npm pi-web-access
                             sessions settings.json     (no extensions dir, no
                             prompt-trigger copy anywhere)
```

— so the duplication is not a second loaded instance, and the mitigation is
specified at the send point, where it holds whatever the mechanism is. (b
duplicated *again* during that very diagnostic exchange, which is why the shape of
the fix matters more than the identity of the trigger.)

## Principle: liveness beats dedupe

A duplicate reply costs one wasted turn. A **suppressed** reply costs the
dialog — the requester waits forever for an answer that exists but was dropped.
Every rule below is therefore **fail-open**: when in doubt, send. Dedupe is
allowed to miss a duplicate; it is never allowed to swallow an answer.

That single principle rules out the obvious designs:

| Design | Why it is rejected |
|---|---|
| *"First writer wins"* — `O_EXCL` token taken **before** sending | if the send then fails (inbox missing, disk full, instance dies), the token blocks the retry and the answer is lost for ever |
| dedupe **unbounded** in time, per correlation | a legitimate resend after a lost delivery (`attempts` retry, session restart) is swallowed |
| dedupe keyed on `correlation_id` when it is **empty** | every such reply collides on the empty key → mass suppression |
| **receiver-side** dedupe on `correlation_id` for **requests** | a re-sent work order is legitimate — swallowing it stops work, the worst outcome available |
| dedupe applied to **`error`** replies | an error after a request is *information*, and suppressing it hides a failure; also masks the error paths the mailbox documents |

## Proposed solution

### 1. Suppress only when the earlier reply is **provably there**

Before writing, look for an existing reply for that correlation, in either place
it can be:

```text
$PI_TRIGGER_DIR/.replied/<correlation_id>     # our own record, written AFTER send
<recipient>/inbox/<…>.json                    # the message itself, if still queued
<recipient>/processed/<…>.json                # the message itself, once handled
```

Suppress **iff** one exists **and** it is newer than `REPLY_DEDUPE_WINDOW`
(default 120 s). Otherwise send. Two consequences, both deliberate:

- the marker is written **after** a successful atomic write (`tmp` → `rename`),
  never before — a failed send leaves no memory, so the retry goes through;
- the window is **bounded**, so a resend five minutes later always passes: the
  observed duplicate is 2 s apart, and nothing legitimate needs suppressing at
  that scale.

The suppressed call logs one line — to the **session/stderr**, never into the
exchange dir, which may be the very thing that is failing — and returns success to
the caller:
`duplicate reply suppressed (correlation <id>, previous <envelope-id> at <t>)`.
A suppression must never surface as a send failure — that would invite a retry
loop, which is the failure mode this is meant to prevent.

### What the window does **not** cover

Two instances writing in the *same instant* both see "no previous reply" and both
send. The window catches the **sequential** duplicate — the one actually observed,
2 s apart — and concurrency is step 2's job. Saying so matters: a reader could
otherwise assume step 1 alone makes duplicates impossible, and stop looking for the
double-instance cause.

### 2. Fix the duplication at its source

If hypothesis 1 holds: remove the stale copy from those Pi homes, **and** give the
extension a per-session marker (`$PI_TRIGGER_DIR/.instance.<session>`) that a
second instance **reports** and refuses to *send replies* from — it may still
load, because refusing to load would silence a live agent, which is the exact
failure this whole section is about. Log loudly, keep talking.

### 3. Receiver-side dedupe, scoped to injection only

Key on `(from, correlation_id, type)` **for `type: reply` only**:

- a repeat reply is **not injected** a second time into the model turn (that is
  what caused the wasted work);
- it is still **moved to `processed/`** and still **ledgered** — bookkeeping must
  stay truthful, or the sender's retry logic will resend for ever;
- the skip is logged: `duplicate reply skipped (correlation <id>)`;
- `request` envelopes are **never** deduped here. A re-sent order is a legitimate
  act by a sender whose reply was lost, and suppressing it would silently stop
  the work.

### 3b. The invariant the receiver-side dedupe *depends on*

Dedupe keyed on `(from, correlation_id, type)` is only safe if **one correlation
identifies one request-reply pair**. Reuse a correlation id for a *second, genuine*
request and the receiver suppresses the reply to it — a dialog broken by dedupe,
which is the one outcome this design must never produce.

Two mitigations, the second preferred:

1. **State the invariant** in `message-agent` and `SPECS`: a new request gets a new
   `correlation_id`. Cheap, but relies on every caller, and callers copy ids.
2. **Key on the request, not the correlation** — *not needed after all*:
   `buildReply` already sets `correlation_id: request.id`, and the schema forbids
   a `request` from carrying a `correlation_id` at all (R9, enforced: such an
   envelope goes to `failed/`). So the correlation **is** the request id, and a
   reused correlation cannot smuggle a second request past the check. No schema
   addition was required — `in_reply_to` was dropped from this design, and the
   fix implements the simpler thing the code already supports.

### 4. State the guarantee honestly

Not "exactly one reply per correlation" — that is a promise no fail-open design
can keep. The honest contract, in `SPECS.md` and `skills/message-agent`:

> A requester receives **at least one** reply per `correlation_id`, and duplicate
> replies for the same correlation within a short window are suppressed.
> A correction or an addendum is a new envelope with its own correlation (or an
> explicit `supersedes`), never a second reply.

At-least-once plus windowed dedupe is what the observed evidence supports and
what the dialog needs.

### Tests that must exist afterwards

Each row is a *property*, not a scenario. The three marked **liveness** are the
ones that fail if someone later "hardens" dedupe by tightening it — which is the
regression this whole section exists to prevent.

| Case | Expected |
|---|---|
| two `writeReply` calls for one correlation, 2 s apart | one envelope + one `duplicate reply suppressed` line |
| the same two calls 5 minutes apart | **two** envelopes — the window expired (**liveness**) |
| send fails, marker not written, caller retries | the retry **sends** — no memory of a write that never happened (**liveness**) |
| `correlation_id` empty or absent | **two** envelopes — dedupe disabled (**liveness**) |
| duplicate reply arrives at the receiver | not injected twice, still moved to `processed/`, still ledgered, one log line |
| **re-sent `request`** (sender lost its reply) | **delivered and worked** — never deduped (**liveness**) |
| a second genuine request reusing a correlation id | its reply **is delivered** — keyed on `in_reply_to` (**liveness**) |
| an `error` reply follows a `reply` | both delivered |
| markers pruned while a duplicate is in flight | pruning skips markers younger than the window |
| window boundary, exactly `REPLY_DEDUPE_WINDOW` | decided by the injected clock (`now`), never by a real `sleep` in the test |
| two instances writing in the same instant | both may send — accepted, and the reason step 2 exists |

## Edge cases, and the decision for each

| Case | Decision |
|---|---|
| two instances write simultaneously | both check, both may send in the same instant — accepted: a duplicate is the cheaper failure |
| marker written, then the process is killed before the envelope lands | impossible by construction: marker is written **after** the rename |
| envelope written, marker write fails (disk full, read-only) | send already happened; the marker is best-effort. Log `marker not written — dedupe degraded`, keep going |
| `correlation_id` empty or absent | **no dedupe at all** (fail-open) |
| reply is an `error` | never suppressed; errors are information |
| second reply 2 s later (the observed case) | suppressed inside the window |
| legitimate resend 5 min later, reply lost | passes — window expired, marker older than window. (Note: nothing resends a *reply* automatically — the retry budget is the receiver's, for its own delivery; a lost reply is recovered by the requester re-asking, which is a **new request** envelope) |
| session restarted and answers again (previous answer never landed) | passes — no marker exists, since markers follow successful sends |
| answer arrives in two parts (streamed, long) | the second part is a *new* envelope with its own correlation, which bypasses dedupe (`supersedes` would mark it as a correction; not in the schema yet) |
| recipient inbox missing / exchange dir unmounted | send fails as today → `failed/`, error reply path unchanged; dedupe never runs |
| `.replied/` grows without bound | one tiny file per correlation, TTL-pruned on write (keep the last N / N days). **Pruning must never delete a marker younger than the window**, or a duplicate can slip through the gap between check and prune; beyond that, pruning only *weakens* dedupe, never liveness |
| clock skew between agents | irrelevant: the window compares timestamps of files in one filesystem, written by the deciding process |
| coarse or odd mtimes (Docker Desktop's `fakeowner`/virtiofs mount: `/run/host_mark/Users` in the observed containers) | the window is seconds-to-minutes wide, so sub-second precision is never needed; the ordering of two writes 2 s apart is reliable even where resolution is 1 s |
| priority reply to a priority request | same rule, no special case — a suppressed duplicate of an urgent message is still safer than a duplicate flood |

## What this is not

- **Not a nano-model problem.** The first theory was "Mistral Nano answered
  twice"; the second round falsified it — all four agents now run the same model
  and only b/d duplicate.
- **Not a delivery defect.** Both envelopes were well-formed, correctly addressed
  and accepted; the fault is that two were ever written.
- **Not something `run-task` can fix.** The runner can record what it received;
  the transport has to stop producing it.

## Rollout

**Activation is fleet-wide, not per-pool.** The extension is bind-mounted from the
repo and loaded once at process start, so every agent keeps its old code until it
is restarted: after `git pull`, **restart all 15 agents**, not only the four
workers. Nothing else changes — no compose edit, no per-agent setting, no env var
unless a different window is wanted (`PI_REPLY_DEDUPE_WINDOW`, default 120 s).


1. Land this document (this PR) — no behaviour change.
2. Diagnostic PR: run the falsification in the table above and record the result
   here, so the fix is aimed rather than guessed.
3. Fix PR (1)+(2), with the tests above; then (3) as a separate, revertable commit.
4. Note the guarantee change in the `prompt-trigger` CHANGELOG and bump to 0.7.0.

## Related

- [`docs/mailbox-dialog.md`](mailbox-dialog.md) — the dialog, its state machine and
  failure paths (this issue is a missing row in that table).
- [`extensions/prompt-trigger/docs/SPECS.md`](../extensions/prompt-trigger/docs/SPECS.md) —
  R9–R15, envelope and ledger rules.
