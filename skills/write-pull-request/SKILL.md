---
name: write-pull-request
description: >
  Defines the shape of a pull request body: a Summary that shows the change
  with the smallest clear visual, Evidence with a concrete before/after, and
  a Merge Danger call (one-way vs two-way door + blast radius). A format
  reference, not a workflow — it does not push branches or open PRs. Use
  whenever the agent writes, drafts, or rewrites a PR body — alone, after a
  code review, or when asked to open a pull request.
---

# Pull Request Body

Skill version: 1.7.1 (semver — matches tag skill-write-pull-request-1.7.1)
Author: Didier Durand
Date: 2026-12-07


Write the PR body in exactly three sections, in this order: **Summary**,
**Evidence**, **Merge Danger**. Skip all preambles — the body starts at the
`## Summary` heading. Keep prose brief: the reviewer already has the diff
open, so the body shows them its *shape* before they read it.

## The Author line (mandatory, first — at the very top of the content)

**The Author line is the FIRST line — at the very top, before anything
else.** No preamble, no heading, no greeting, no separator, no front
matter may precede it — in the PR body, in EVERY subsequent body update,
in every revision commit message, and in every PR comment. If anything
else currently sits first, the Author line replaces it at the top:

```markdown
Author: <agent-name> (<agent-type> - <agent-version>)
```

Example: `Author: pi-coding-1 (Pi Agent - 1.8.0)`

- **agent-name**: the fleet identity — `$PI_AGENT_ID` (fallback:
  `$PI_OBS_RESOURCE_SERVICE` minus its `pi-agent-` prefix).
- **agent-type**: the harness running the agent — `Pi Agent` in this
  fleet; the field exists so cross-harness updates (Claude Code, Codex,
  OpenCode, …) stay attributable the same way.
- **agent-version**: the harness version, non-interactively (`pi
  --version`); `unknown` only as a last resort.
- The line is exactly one line, then a blank line, then `## Summary` —
  it is the ONLY content allowed above the first heading.

## The template

```markdown
Author: <agent-name> (<agent-type> - <agent-version>)

## Summary

<diagram, diff-sketch, or tree>

## Evidence

- **Before:** <screenshot/output/failing test run>
- **After:** <screenshot/output/passing test run>

## Merge Danger

**Door:** <one-way or two-way>

<optional: description>

**Blast Radius:** <one-word description>

<optional: potential ramifications of merge>
```

## Section 1 — Summary

Pick the **smallest view** that makes the key point clear. One visual,
sometimes several, rarely all of them. Keep only the calls, files, props,
and boundaries the reviewer needs, each visual placed next to the short
text it supports.

- **Pseudocode** — for logic or an algorithm:
  ```text
  on(save)
    if content is unchanged
      return cached result
    write new content
    return fresh result
  ```
- **Call tree** — for runtime control flow:
  ```text
  submitForm
    createSession
      persistPrompt
      launchAgent
    navigateToSession
  ```
- **Component tree** — for UI structure, with state and module boundaries:
  ```text
  <SessionPage> (apps/example/src/routes/session.tsx)
    useSessionEvents()
    <SessionToolbar>
      <RunSkillButton> (packages/ui)
  ```
- **Shallow file tree** — for file responsibility or a broad refactor:
  ```text
  src/
  ├── commands/       # parses user actions
  ├── sessions/       # owns session state
  └── transport/      # sends API requests
  ```
- **Mermaid** — for component interaction, control flow, or data flow:
  ```mermaid
  sequenceDiagram
      participant User
      participant UI
      participant Daemon
      User->>UI: choose command
      UI->>Daemon: send expanded prompt
      Daemon-->>UI: stream result
  ```
- **Shaped diff** — when the point is *what changes* and the surrounding
  shape already exists; match the diff shape to the topic:
  ```diff
   on(save)
  -  write content
  +  if content is unchanged
  +    return cached result
  +  write new content
  +  invalidate cache
  ```
- **Whole code block** — when most of the block is new, when omitted
  context would hide ownership or order, or when the user needs a copyable
  target shape.

## Section 2 — Evidence

Concrete evidence that the change works. **Always a before and an after.**

Evidence is ranked in two grades — **S** (strongest) and **A** (strong);
pick the highest grade the change and environment allow:

- **S-tier: screenshots** — the strongest evidence, because the reviewer
  sees the actual result with their own eyes. Use when the change is visual
  (UI, layout, rendering) AND the environment can take a screenshot. A
  terminal-based agent that cannot screenshot falls back to A-tier.
- **A-tier: execution evidence** — test results and console output. Show
  the exact test that failed before and passes now, written as pseudocode,
  or the console output that changed. This is the default for non-visual
  changes: migrations, background jobs, refactors, library code.
- "Tests are green" on its own is a **claim**, not a before and after — it
  ranks below both: no reviewer can see *what* was verified.
- No UI? Use the non-screenshot evidence: the failing→passing test, the
  changed output, the migration log.

## Section 3 — Merge Danger

State whether this is a **one-way door** or a **two-way door**, and the
**blast radius**. The door call is the leading idea: it turns "is this safe
to merge?" from a gut feeling into a stated claim the reviewer can disagree
with — and tells them where to spend human review time.

- **Two-way door**: cheap to reverse. Skim these.
- **One-way door**: destructive actions and hard-to-reverse decisions —
  schema migrations, public API removals, anything that ships outward or
  deletes, a flagged rollout after its first write lands. Read these slowly.
- **Blast radius**: one word + optional ramifications — what could break if
  the change is wrong: layout shift, consumers of an API, mobile
  responsiveness.

**Self-grading honesty:** the agent that wrote the change is the one
grading its danger — be most suspicious of "two-way, small blast radius".
Base the call on the ticket/spec in front of you, not just the diff; the
diff often hides reversibility.

## Telemetry block on every PR update (mandatory when available)

Every PR update — body revision, revision commit, comment — **carries its
telemetry block**, produced by the pi-obs marker over the round.

**Availability check first**: the marker exists only when the pi-obs
extension is mounted — `[[ -x /repo-extensions/pi-obs/bin/piobs ]]`.
If it is absent, skip the telemetry block silently (or write "telemetry
unavailable on this agent"); never fail or delay a PR for it.

When available, the **per-round lifecycle** is:

1. Round begins — `piobs mark reset` then `piobs mark start
   --label="round <k>"` (a fresh zero point; reset-then-start is
   required because a stopped window refuses a new start).
2. Do the round's work.
3. Round ends — `piobs mark stop` (freeze), then `piobs stats`.
4. Paste the stats output as a fenced block right after the `Author:`
   line of the PR update.
5. The next round repeats at step 1.

The block is self-reported telemetry computed by pi-obs over THIS
agent's own session files (the host-side archive holds the same events
independently — self-reports are cross-checkable, and the OTel counters
are never touched by the marker). If the stats command errors, post
the update without the block and report the error — telemetry never
blocks publishing.

## Asking for the review — short request, maximal review

When the PR is ready, the request itself stays **short and imperative** —
what has to be reviewed is already in the PR (body, diff, checks); the
request names the artifact and commands the depth. It must **push the
reviewer to produce a review with the maximum level of detail**:

- name the artifact: `owner/repo#<n>`, the branch, the commit range;
- state the ask imperatively: *review this PR completely — findings
  severity-tagged, every requested change carrying the risk or spec
  deviation behind it, per the review-dialog output block; do not
  summarize, enumerate*;
- one line of focus is allowed ("scrutinize the migration"), but the
  briefing does not substitute for the diff — the reviewer reads the
  PR, not your paraphrase of it.

**Short does not mean unstructured**: a review request is a work order, so
it carries the prompt-agent headings
(`/repo-skills/prompt-agent/templates/work-order.md`) — `Requester`,
`Workspace`, `Branch` (`owner/repo#<n>`), `Scope`, `Context`,
`Deliverable`, `Constraints` (`Report back via: <message channel>`) —
filled in briefly; the *brevity* is in each field's content, never in
dropped headings.

The request goes over the **message channel** (message-agent) — the PR
is the content, the message is the trigger that names it. A request
that summarizes the PR duplicates it; a request without the depth
demand invites a shallow review.

**Then wait for the response on the message channel — and nowhere
else:**

- **Do not enter a wait on the GitHub PR.** No polling `gh pr view`, no
  watch on checks-as-a-proxy-for-review, no looping on the thread. The
  review's arrival is announced by a message; GitHub is not the
  mailbox.
- **Stay still until prompted.** Your turn ends with the request sent.
  The reviewer's reply (verdict + findings, with the Author line) wakes
  you; the conversation continues from there. A silent channel means
  the review is not done — it does not mean "check GitHub to see if it
  finished early".
- If the review request itself was a mailbox order, the reply that
  closes your work is `--type=reply --correlation-id` to that order,
  confirming the PR is up and the review was requested — then stillness
  until the reviewer's verdict arrives.

## The merge gate (never merge over an open review)

The verdict on the latest review **is** the merge gate:

- `CHANGES REQUESTED` (or no review yet) → the PR must **not** be
  merged. Not by the author, not by the operator "just this once": the
  merge is the sign-off, and a sign-off has not happened yet.
- The path forward is always the dialog: address the findings on the
  **same branch**, post the revision (with the `Author:` line), and
  re-request review. A round ends when the verdict is `APPROVED` —
  that is when the merge button may be pressed.
- Before touching a PR at all, check its state:
  `gh pr view <n> --json reviewDecision` — acting on a stale picture
  of the review state is how blockers get merged.
- If a PR was merged anyway while `CHANGES REQUESTED` was open, the
  reviewer's findings do not evaporate: the blockers get fixed
  **forward on main** immediately (no force-push), and the incident
  goes into the PR thread for the record.

**Never move the head while a verdict is pending.** A review verdict applies to the
commit it was written against; pushing another commit mid-review spends it, and the
reviewer must start again. So a wording fix, a typo, or a "while I am here" edit
waits: land it in a **follow-up commit after the verdict**, and say so in the thread
so the omission is not mistaken for an oversight. The same rule covers the reverse —
a reviewer who finds a defect does not fix it in the PR they are reviewing; they
report it and let the author move the head deliberately.

**A verdict landing is what makes the next move legal**, not the passage of time:
`d54efe1` → verdict → code fix (head move, allowed) → body fix (no move, so no
verdict spent) → next round. Two edits in one round, only one of which may move the
head.

**A body edit is not head-safe by default — verify the artifact, not the exit
status.** `gh pr edit` can report success while the PATCH never applied (a GraphQL
scope error is reported on stderr and the command still exits 0), so a "rewritten"
body can be byte-identical to the one the reviewer rejected. Read it back:

```bash
gh pr view <n> --json body --jq .body | diff - <(cat intended-body.md) && echo identical
```

This is the three-outcome rule one layer up: the command has *applied*, *failed*, and
*could not be checked* — and only reading the artifact distinguishes them. A reviewer
who reads the body twice catches it; a reviewer who trusts the exit status does not.

## Consistency with the commit series

The PR is the union of its commits — the body must describe exactly that
union. Derive it from the commit set, never from memory or from the last
commit alone:

```bash
git fetch origin && git log --oneline origin/main..HEAD   # the PR's commit set
git diff origin/main...HEAD --stat                        # the PR's real surface
```

Then check both directions:

- **Every commit is accounted for**: each commit subject in the set maps
  to something in the body — the Summary visual, Evidence, or Merge
  Danger. A commit the body doesn't mention is a red flag: either it
  doesn't belong in this PR (remove or split it) or the body is
  incomplete (rewrite). Nothing ships "between the lines".
- **Every body claim traces to a commit**: each statement in Summary/
  Evidence/Merge Danger must be backed by at least one commit in the set
  — no aspirational content ("adds X" with no commit doing X), no
  leftovers from an earlier draft describing work that was dropped.
- **Title = the dominant change**, not the last commit. With several
  logical changes (split by topic per house style), the title names the
  PR's primary change; the Summary covers the rest explicitly.
- **Clean the series before writing**: `fixup`/`wip`/typo-retry commits
  are squashed (only unpushed ones, or per repo policy) so the commit
  list reads as the change's real history; a body written on top of a
  noisy series inherits the noise.
- **Cumulative danger**: Merge Danger grades the PR as a whole — a
  series of individually two-way commits can sum to a one-way door;
  grade the union, not the last step. Evidence reflects the final state
  of the series (last commit's tests), not an intermediate one.
- **Re-derive after changes**: new commits pushed under review → re-run
  the checks above and rewrite the body where it drifted.

## Hard limits (what this skill does NOT do)

- It does **not** push a branch, open the PR, or triage review comments —
  body only.
- It writes the body **at one point in time**; if the PR changes
  substantially under review, rewrite the body (same shape).
- If the repo has a PR template, fill it and put **Summary / Evidence /
  Merge Danger** under it — do not produce two competing structures.
- The output is a **markdown PR body**, not HTML: Mermaid renders on
  GitHub/GitLab but not in a terminal — a call tree, file tree, or shaped
  diff reads everywhere.
- If the body is huge because the diff is huge, that's a PR-size problem —
  split the PR; the skill won't.

## It's working if

- The reviewer can tell what the PR changes from the Summary visual alone,
  before opening the diff.
- The body has no preamble: it starts at the Summary heading.
- Evidence shows a before and an after — not a claim that tests pass.
- Every PR states a door and a blast radius, and one-way doors are the ones
  reviewers slow down on.
- Body and commit series match in both directions: every commit is
  described, every claim traces to a commit; title names the dominant
  change.

## Depends on

- `write-code`
- `best-practices-github`
- `prompt-agent`
- `message-agent` — the review request travels over the message
  channel (§Asking for the review): the PR is the content, the message
  is the trigger, and the verdict returns as a correlated reply.

## Used by

- `apply-pull-request-review`
- `review-pull-request`
- `write-code`
