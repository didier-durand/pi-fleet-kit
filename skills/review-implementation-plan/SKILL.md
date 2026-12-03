---
name: review-implementation-plan
description: >
  Reviewer-side check that an implementation plan matches the house
  standard before execution starts: requirement traceability, task
  granularity (one verifiable outcome, session-sized), verification
  written before execution, the wave schedule (parallel vs dependent),
  critical path, phase proofs, risks and rollback, header/tag alignment.
  Severity-tagged findings, read-only on the reviewed document. Use when
  a plan (draft or revision) must be reviewed before tasks are delegated.
---

# Implementation Plan Review

Skill version: 1.1.1 (semver — matches tag skill-review-implementation-plan-1.1.1)
Author: Didier Durand
Date: 2026-12-03

## Hard constraints — never violated

- **Do not modify the plan under review.** No edits, no commits, no
  "quick reorders while you're here". The creator applies changes; you
  report findings.
- **Stay read-only** on the document and its repo (`cat`, `git log`,
  `git diff`, `git tag -l`). **Posting a review on the plan-revision PR is
  the dialog channel, not a modification** — what remains forbidden in
  every case: merging, closing/reopening, editing the PR body or title,
  and any commit/push.
- **Judge against exactly the house standard** — the
  write-implementation-plan skill
  (`/repo-skills/write-implementation-plan/SKILL.md`) is the normative
  reference. Do not demand anything beyond it (no methodology imports,
  no ceremony the standard doesn't define).
- The plan must trace to its **specification**: keep the spec at hand —
  a plan task with no requirement behind it is scope creep; a spec
  requirement with no task is a silent drop.

## What the plan must satisfy — the emphasis areas

The standard defines ten sections. The review concentrates on the four
where plans actually fail:

1. **Traceability**: every task carries the requirement ID(s) it serves;
   every spec requirement is either covered or explicitly called out as
   uncovered. A task with no `REQ-n` → BLOCKER (scope creep); a
   requirement silently missing → BLOCKER (a silent drop).
2. **Granularity**: one task = one verifiable outcome, sized to a single
   session/agent.
   - `"work on X"` / `"implement and test X"` → BLOCKER (not one
     verifiable outcome — split it).
   - Multi-week tasks → BLOCKER (session-sized means hours).
   - Over-split tasks (trivial one-liners as separate tasks) →
     SUGGESTION (merge them).
3. **Verification before execution**: every task names its verification
   method (test command, review check, demo) and the plan states it was
   written before execution. A task with no verification → BLOCKER.
4. **Scheduling — parallel vs dependent**: the execution graph is the
   heart of the plan.
   - **Wave table present** and every task appears in exactly one wave.
     A task in no wave → BLOCKER (unscheduled scope or missing edge).
   - **Edges are true dependencies**: an edge `T1 → T2` means T2 needs
     T1's *verified output*. If T2 merely benefits from T1, there must be
     NO edge — an invented sequential order → SUGGESTION (remove it,
     parallelize); a missing edge (T2 clearly consumes T1 and no edge is
     drawn) → BLOCKER.
   - **Wave discipline**: no parallelism crosses a wave boundary — wave k
     starts only when every wave k-1 task is verified. A plan that
     starts tasks while their dependencies are unverified → BLOCKER.
   - **Critical path named**: the longest dependency chain sets the
     minimum duration. Not named → SUGGESTION; parallelism claimed to
     shorten a long *thin* chain → SUGGESTION (it cannot help).

Also checkable in the same pass:

5. **Phase proofs**: every phase boundary names what is proven and how,
   mapped to the house test bar. A phase that cannot name its proof is
   a wish → BLOCKER.
6. **Risks, mitigations, rollback**: material risks carry a mitigation
   and a way back; **one-way-door decisions flagged** and deferred to
   explicit operator sign-off. An unflagged one-way door → BLOCKER.
7. **Definition of done per milestone**: checkable, aligned with the
   spec's acceptance criteria; the final milestone's done-state is
   exactly the spec's, nothing less — or BLOCKER.
8. **Header ↔ tag alignment**: the plan version MUST equal the
   `impl-plan-*` tag on the same commit (`git tag -l "impl-plan-*"`)
   — disagreement → BLOCKER.
9. **Revision history** present and current → SUGGESTION otherwise.

## Review procedure

1. **Read the plan whole**, then read the spec it serves — the plan is
   judged against both (the standard for form, the spec for coverage).
2. **Structure pass** (ten sections), then the **emphasis pass** (the
   four areas above), then **coverage** (every REQ-n accounted for).
3. **Verdict per finding, severity-tagged**:
   - `BLOCKER` — violates the standard, breaks traceability, or would
     let unverified/unscheduled work execute.
   - `SUGGESTION` — would improve precision, parallelism or honesty;
     creator's choice.
4. **Output format** (delivered per the dialog channel below):
   ```text
   Plan <title>, v<version> — review <round k>
   Structure: PASS | FAIL (what's missing)
   Schedule:  PASS | concerns below (waves, edges, critical path)
   Findings:
     [BLOCKER] <section/task> — <what + concrete suggestion>
     [SUGGESTION] <section/task> — <what + concrete suggestion>
   Verdict: CHANGES REQUESTED | APPROVED
   ```
5. **`APPROVED` means execution may start**: zero BLOCKERs, graph
   complete, every task verifiable. SUGGESTIONs never block.

## Dialog channel — where the review goes

**Preferred: a GitHub PR on the plan revision** — the PR is the review
record: every round (findings, verdict, who approved what and when) lives
in GitHub history, and merging the approved revision IS the sign-off.

The division of labor between requester and reviewer:

- **The requester** proposes the plan revision as a PR (branch + PR even
  for single-file edits) and then asks for the review with a MINIMAL
  trigger message — mailbox or direct — that names the PR
  (`owner/repo#<n>`). **The message is only the trigger**; the CONTENT
  (the plan, its revision, its diff) lives in GitHub, on the PR. Never
  paste the plan into the request: the PR is the artifact under review
  and its history is the audit trail.
- **The reviewer** posts the structured output above as the review on
  that PR:
  - `CHANGES REQUESTED` → `gh pr review <n> --request-changes --body "<output>"`
  - `APPROVED` → `gh pr review <n> --approve --body "<output>"`
  - Unresolved SUGGESTIONs alongside an approval: `--approve --body ...`
    mentioning them as non-blocking follow-ups (never downgrade to a
    blocking state just because suggestions exist).

Fallbacks, in order of preference:

- **Mailbox-origin request without a PR**: reply through the transport,
  correlated to the request — the delivered prompt's header line carries
  the recipe (`send.sh <from> <body> --type=reply --correlation-id=<id>`) —
  and state ONCE that the next revision should arrive as a PR (the
  history stays in the mailbox only as long as the exchange dirs do).
- **Direct / local request** (the user or a colleague asks in chat or
  hands you the file): deliver the same structured output directly to
  the requester — never post anywhere.

The creator's revised plan comes back **on the SAME PR branch** — a new
revision (new header version + `impl-plan-*` tag on the new commit)
triggers your re-review. One PR carries all rounds; it stays open until
`APPROVED` and merged. The rounds follow the house review-round rules
(best-practices-github §5): every round states what changed since the
last one and why — from both sides.

## Tone

- Review the document, never the author. Every finding cites the
  standard clause it rests on.
- The best plan finding is a *better wave table*: when scheduling is
  wrong, propose the corrected graph, not just the complaint.

## Depends on

- `write-implementation-plan`
- `review-pull-request`
- `prompt-agent`

## Used by

- *(none)*
