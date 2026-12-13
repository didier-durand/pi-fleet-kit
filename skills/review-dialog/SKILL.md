---
name: review-dialog
description: >
  The shared review protocol for artifact reviews: strictly read-only
  constraints, severity-tagged findings (BLOCKER / SUGGESTION), the
  structured output block, the PR-first dialog channel (the requester's
  trigger message, gh pr review mechanics, one PR carrying all rounds,
  merge as sign-off), and tone. Use together with the artifact-specific
  review skill — review-pull-request, review-specifications or
  review-implementation-plan — which supplies the checklist this skill
  does not.
---

# The Review Dialog

Skill version: 1.3.0 (semver — matches tag skill-review-dialog-1.3.0)
Author: Didier Durand
Date: 2026-12-03

The review protocol shared by every artifact review. The artifact-specific
review skill (the one that depends on this one) supplies the CHECKLIST —
what the artifact must satisfy and the pass/fail lines of the output. This
skill supplies everything else.

## Hard constraints — never violated

- **Do not modify the artifact under review.** No edits, no commits, no
  rebases, no pushes, no `gh pr merge`, no closing/reopening.
- **Stay read-only on the worktree and document**: `cat`, `git log`,
  `git diff`, `git tag -l`, `gh pr view`, `gh pr diff` — nothing that
  mutates state.
- **Posting a review on the artifact-revision PR is the dialog channel,
  not a modification** — it is how the creator receives the dialog. What
  remains forbidden in every case: merging, closing/reopening, editing
  the PR body or title, replying to or resolving threads on the
  creator's behalf, and any commit/push.
- If a fix seems obvious and small, the temptation to "just do it" is
  exactly what this skill forbids — write it down as a finding instead.
- Exception requiring explicit instruction: only the creator applies
  changes; only the operator may override these constraints.

## Findings and output format

- **Verdict per finding, severity-tagged**:
  - `BLOCKER` — violates the artifact's standard (missing section,
    unverifiable requirement, dishonest claim). Must be fixed before
    approval.
  - `SUGGESTION` — would improve clarity, precision or evidence;
    creator's choice.
- **Output block** (the artifact review skill defines its own PASS/FAIL
  lines; findings and verdict are always this shape). The FIRST line is
  the **Author identity line** (write-pull-request §The Author line):
  every posted review — like every PR update — begins with it; the LAST
  line repeats the agent for verbatim quoting by the requester:
  ```text
  Author: <agent-name> (<agent-type> - <agent-version>)
  <artifact> <title>, v<version> — review <round k>
  <artifact-specific PASS | FAIL lines here>
  Findings:
    [BLOCKER] <section/file> — <what + concrete suggestion>
    [SUGGESTION] <section/file> — <what + concrete suggestion>
  Verdict: CHANGES REQUESTED | APPROVED
  — <agent-name>
  ```
  Example first line: `Author: pi-review-1 (Pi Agent - 1.8.0)` — name
  from `$PI_AGENT_ID`, type = the harness (`Pi Agent` here; the field
  also carries Claude Code, Codex, OpenCode, …), version from
  `pi --version`. A review whose block lacks the Author line and the
  footer is not a valid review: GitHub collapses all agents into one
  login, so the identity must travel in the text itself.
- **`APPROVED` means every check passed**: zero BLOCKERs. Unresolved
  SUGGESTIONs do not block approval — note them as non-blocking
  follow-ups (never downgrade to a blocking state just because
  suggestions exist).

## The round report — what the requester receives

The posted review is the artifact; the **round report** is what the
requester reads in the reply message. Copy
[templates/round-report.md](templates/round-report.md) — same headings,
same order, brief content. Non-negotiables:

- **Author line first** (write-pull-request §The Author line), then the
  one-line verdict summary.
- **Pointers, not repetition**: the review URL and the verdict carry the
  detail; the report does not re-paste the review.
- **`Delta verified`**: what changed since the last round — files, lines,
  commits, signed/DCO/amend-free — and the claim it is *supposed* to
  address. A round that cannot state its delta is a round that did not
  re-read the branch.
- **Finding-by-finding discharge with MEASUREMENTS**: "discharged:
  re-measured true element by element, 26 resource classes over 25
  attributes, the false figures gone from BOTH places" — never
  "addressed". The requester must be able to verify your claim without
  re-reviewing.
- **`Carried over unchanged`**: the parts you re-checked and found
  untouched. This is what stops the author from "improving" them next
  round.
- **`Gates re-run`** with numbers, at the exact reported sha.
- Close with the merge instruction and the no-polling statement: *"No
  polling on my side — your follow-up arrives as my next prompt."*

A report that asserts without measuring, or omits the delta, is an
incomplete round — repeat it before sending.

## Dialog channel — where the review goes

**Preferred: a GitHub PR on the artifact revision** — the PR is the
review record: every round (findings, verdict, who approved what and
when) lives in GitHub history, and merging the approved revision IS the
sign-off. Every revision commit names the review that produced it, so the
PR reconstructs the whole dialog: `review: v<k+1> after round <k> from
pi-review-1 (verdict: APPROVED)`.

The division of labor between requester and reviewer:

- **The requester** proposes the revision as a PR (branch + PR even for
  single-file edits) and then asks for the review with a MINIMAL trigger
  message — mailbox or direct — that names the PR (`owner/repo#<n>`).
  **The message is only the trigger**; the CONTENT (the artifact, its
  revision, its diff) lives in GitHub, on the PR. Never paste the
  artifact into the request: the PR is the artifact under review and its
  history is the audit trail.
- **The reviewer** posts the structured output above as the review on
  that PR:
  - `CHANGES REQUESTED` → `gh pr review <n> --request-changes --body "<output>"`
  - `APPROVED` → `gh pr review <n> --approve --body "<output>"`
  - Unresolved SUGGESTIONs alongside an approval: `--approve --body ...`
    mentioning them as non-blocking follow-ups.

Fallbacks, in order of preference:

- **Mailbox-origin request without a PR**: reply through the transport,
  correlated to the request — the delivered prompt's header line carries
  the recipe (`send.sh <from> <body> --type=reply --correlation-id=<id>`)
  — and state ONCE that the next revision should arrive as a PR (the
  history stays in the mailbox only as long as the exchange dirs do).
- **Direct / local request** (the user or a colleague asks in chat or
  hands you the file): deliver the same structured output directly to
  the requester — never post anywhere.

### The wrapper composes with the content

When the artifact revision rides a PR, **two checklists apply to the same
review**: the artifact checklist (spec sections, plan waves, PR-body
standard — whichever the artifact review skill defines) AND the PR
wrapper itself: the body sections (Summary / Evidence / Merge Danger) and
claim-vs-diff honesty are the domain of `review-pull-request`. Post
wrapper findings in the same review — one dialog, both checklists. A
reviewed outside a PR (mailbox, direct) has no wrapper: the artifact
checklist alone applies.

## The iterative dialog — one PR, all rounds

- **Round 1**: full review per the artifact checklist, verdict
  `CHANGES REQUESTED` (or `APPROVED` if clean on first sight — say so
  and stop).
- **Creator's turn**: they apply fixes and come back **on the SAME PR
  branch** — a new revision (new header version + artifact tag on the
  new commit) — never a new PR per round.
- **Round k+1**: re-review **only the delta** since the last round, plus
  a quick regression glance at previously-flagged findings: each BLOCKER
  is either fixed (say so) or still open (re-flag it).
- **Convergence**: stop when `APPROVED`. If the dialog stalls (same
  findings ignored for two rounds, or scope growing instead of
  shrinking), state the stall plainly and hand the decision back to the
  operator — do not keep looping silently, and do not lower the bar to
  end it.
- The rounds follow the house review-round rules
  (best-practices-github §5): every round states what changed since the
  last one and why — from both sides.

## Tone

Review the artifact, not the author. Concrete over general: every finding
names the section/file it concerns and a suggestion the creator can act
on directly, citing the standard clause it rests on. Approve generously
once the artifact's standard is met — the bar is the standard, not
perfection.

## Depends on

- *(none)*

## Used by

- `review-pull-request`
- `review-specifications`
- `review-implementation-plan`
- `apply-pull-request-review`
- `write-specifications`
- `write-implementation-plan`
