# Duplicate replies: one request, two answers

**Status:** issue documented, solution proposed — no code change yet.
**Found:** 2026-12-23, while verifying that the worker pool had picked up the
`run-task` skill (fleet PR #15).
**Severity:** medium for questions (a wasted turn), **high for work orders** —
one `Deliverable` answered twice invites a double action.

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

Hypothesis 1 is the one worth spending on first, because if it holds the reply is
a **symptom**: duplicate extension instances would also double telemetry, double
mailbox polling and double token accounting — all silently.

## Proposed solution

Four changes, in the order they should be made. (1) is the mitigation, (2) is the
root cause, (3)+(4) make the guarantee real.

### 1. A reply is at-most-once **per correlation**, enforced on disk

`writeReply` takes a persistent token before sending, created with `O_EXCL`:

```text
$PI_TRIGGER_DIR/.replied/<correlation_id>      # sender's own exchange dir
```

Present → the send is **refused and logged** (`duplicate reply suppressed:
<correlation>`), never silently dropped, never silently sent. Filesystem state,
not a Map, because the threat model is *two processes* — the very thing an
in-memory guard cannot see.

### 2. Fix the duplication at its source

If hypothesis 1 holds: remove the stale copy from those Pi homes, **and** make the
extension take a per-session lock (`$PI_TRIGGER_DIR/.instance.<session>`,
`O_EXCL`) so a second instance refuses to load and says so, instead of quietly
doubling every side effect.

### 3. Receiver-side dedupe, as defence in depth — loudly

Key `(from, correlation_id, type)`; a repeat is skipped with a **logged** line.
This must never be the only fix: it hides a real defect, and the human-facing
mailbox would still show both messages.

### 4. State the guarantee in the contract

`extensions/prompt-trigger/docs/SPECS.md` and `skills/message-agent/SKILL.md`
currently promise at-most-once **per envelope id** — a random string, which
guarantees nothing a requester can rely on. Change it to:

> A request receives **at most one `reply` per `correlation_id`**. A correction is
> a new envelope with its own correlation (or an explicit `supersedes`), never a
> second reply.

### Tests that must exist afterwards

| Case | Expected |
|---|---|
| two `writeReply` calls for one correlation, same process | one envelope + one suppression log line |
| two processes racing on the same correlation | one envelope (the `O_EXCL` token decides) |
| duplicate envelope arrives at the receiver | one action, one logged skip |
| a legitimate second message about the same work | allowed — because it carries a new correlation |

## What this is not

- **Not a nano-model problem.** The first theory was "Mistral Nano answered
  twice"; the second round falsified it — all four agents now run the same model
  and only b/d duplicate.
- **Not a delivery defect.** Both envelopes were well-formed, correctly addressed
  and accepted; the fault is that two were ever written.
- **Not something `run-task` can fix.** The runner can record what it received;
  the transport has to stop producing it.

## Rollout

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
