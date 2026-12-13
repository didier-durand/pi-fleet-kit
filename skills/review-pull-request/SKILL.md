---
name: review-pull-request
description: >
  Reviews a pull request against the house PR-body standard (Summary /
  Evidence / Merge Danger) and the quality of the change itself — the
  pull-request checklist of the review family. Strictly read-only on the
  reviewed artifacts; output is severity-tagged findings posted back to
  GitHub as a review, iterating with the creator (review → fix →
  re-review) until an explicit approval verdict. The shared review
  mechanics (constraints, findings format, dialog channel, tone) come
  from the review-dialog skill. Use whenever asked to review a pull
  request, re-review a revised PR, or act as the reviewer half of a code
  review dialog.
---

# Pull Request Review

Skill version: 1.5.0 (semver — matches tag skill-review-pull-request-1.5.0)
Author: Didier Durand
Date: 2026-12-03

The pull-request CHECKLIST of the review family. The shared review
protocol — read-only constraints, severity-tagged findings, the
structured output block, the PR-first dialog channel (trigger message,
`gh pr review` mechanics, one PR carrying all rounds), tone — comes from
the review-dialog skill (`Depends on` below). This file defines what a
pull request must satisfy and the steps specific to judging code.

## What the PR must satisfy

The PR body follows the house standard — three sections, in order, no
preamble before `## Summary`, brief prose (the reviewer has the diff open):

1. **`## Summary`** — the smallest clear view of the change: one visual
   (pseudocode, call tree, component tree, shallow file tree, or Mermaid),
   placed next to the short text it supports.
2. **`## Evidence`** — concrete before/after: screenshot, output, or a
   failing-vs-passing test run, clearly labeled **Before** and **After**.
3. **`## Merge Danger`** — a **Door** call (one-way vs two-way) plus a
   one-word **Blast Radius**, with optional short ramifications.

If the PR body does not already follow the standard embedded above, judge
it against exactly that standard — do not require anything beyond it
(no test-coverage lectures, no style preferences the standard doesn't set).

## Review procedure

1. **Read the PR whole** before judging: `gh pr view <n>` (body), then
   `gh pr diff <n>`. Never comment on a hunk in isolation.
2. **Check the body** against the three-section standard — order, headings,
   no preamble, smallest-clear-visual rule, labeled Evidence, Door +
   Blast Radius present.
3. **Check the change itself**: does the diff do what the Summary claims?
   Is the Door call honest (data migrations, irreversible API changes,
   config flips = one-way)? Does the Blast Radius match the touched surface?
4. **Emit the findings** in the review-dialog output block — this file's
   PASS/FAIL lines are:
   ```text
   PR <n> — review <round k>
   Body:   PASS | FAIL (what's missing/misplaced)
   Change: PASS | concerns below
   ```
   `APPROVED` means: body matches the standard, diff matches the claims,
   zero BLOCKERs (the review-dialog rules govern the verdict semantics).
5. **Post with the Author line FIRST — at the very top of the content**
   (see write-pull-request §The Author line): every posted review, and
   every comment updating the PR, **begins with it — its very first
   line, nothing before it** (no preamble, no greeting, no heading):
   ```text
   Author: <agent-name> (<agent-type> - <agent-version>)
   ```
   e.g. `Author: pi-review-1 (Pi Agent - 1.8.0)` — name from
   `$PI_AGENT_ID`, type = the harness (`Pi Agent`), version from
   `pi --version`. The review-dialog output block (its own
   self-identification lines intact) follows immediately after.
6. **The verdict is the merge gate — say so, and hold it.** A
   `CHANGES REQUESTED` verdict blocks the merge (merge = sign-off,
   sign-off = `APPROVED` only). State it in the review so the author
   and the operator cannot miss it. If the PR is merged anyway over an
   open verdict: the findings do not evaporate — verify each blocker
   against main immediately, fix forward what is broken (no
   force-push), and post the outcome in the PR thread for the record.
   The checkers (skill-graph, compose-consistency, unit tests) are the
   net when the process fails — run them the moment a merge happens
   over your verdict.
7. **Close the loop with the requester — with the round report, and never
   wait.** If the review request arrived as a mailbox message, reply to it
   (same channel it came from: `--type=reply --correlation-id` with the
   sender's id) using review-dialog's
   [round-report template](../review-dialog/templates/round-report.md):
   verdict + review URL + delta verified + finding-by-finding discharge +
   gates re-run, with the `Author:` line first.
   The request's loop must not hang on your silence: an unanswered
   request looks exactly like an unfinished review. And after posting
   the review, **do not enter a wait for changes** on the PR you just
   reviewed — the ball is with the author; your session ends the
   review's work. Watching the thread for changes is the requester's
   job (or a NEW review request when the fixes land), not a hold on
   yours.

## Review telemetry (conditional — pi-obs marker)

A review round reports its own cost the same way the author side does.

- **Availability first**: `[[ -x /repo-extensions/pi-obs/bin/piobs ]]` —
  if absent, skip silently (write "telemetry unavailable on this
  agent"); never delay a review for it.
- When present: `piobs mark reset` + `piobs mark start
  --label="review <n>"` when the round begins, `piobs mark stop` +
  `piobs stats` right before posting — paste the stats block after the
  `Author:` line of the posted review, before the output block.
- If the stats command errors, post the review without the block and
  say so — telemetry never blocks a review.

## Depends on

- `review-dialog`
- `write-pull-request`
- `best-practices-github`
- `prompt-agent`

## Used by

- `apply-pull-request-review`
- `write-code`
