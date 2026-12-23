---
name: write-ticket
description: >
  The shape of a GitHub issue (ticket): search before filing, the section
  skeleton that makes a ticket actionable, the Author identity line that
  every opening AND every update must carry, and the update/close
  discipline. Use when opening an issue, filing a bug or a feature
  request, updating or commenting on an existing ticket, or closing one —
  alone, from a peer's report, or when the user says "write a ticket",
  "open an issue", "file a bug", "update #N".
---

# Ticket writing

Skill version: 1.1.0 (semver — matches tag skill-write-ticket-1.1.0)
Author: Didier Durand
Date: 2026-12-13

A ticket is a **durable claim about the world** that outlives the session
that wrote it: someone will read it months later, with no access to the
conversation that produced it. Write for that reader.

## The Author line — mandatory, first, on every write

**Every ticket body and every comment starts with the Author line, as its
very first line, before anything else** — no preamble, no heading, no
greeting. This holds for the **opening** and for **every subsequent
update, by any actor**: another agent, the operator, a human contributor.
The format is the fleet-wide identity line (the same one the PR skills use):

```text
Author: <agent-name> (<agent-type> - <agent-version>)
```

Examples: `Author: pi-coding-1 (Pi Agent - 1.10.0)`,
`Author: ddurand (human)` — a human states the harness position as
`human`; an agent reads `pi --version` **at write time**, never from
memory.

Why it is non-negotiable here: GitHub shows one shared login for the
whole fleet, so the *comment stream* is the only record of who said what.
An update without the line is unattributable, and a ticket whose history
cannot be attributed cannot be trusted in a post-mortem.

## Pre-flight

| Check | How | If failing |
|---|---|---|
| `gh` authenticated | `gh auth status` | `GITHUB_TOKEN` fallback; else stop |
| Right repo | `git remote -v` in the workspace | state the target repo explicitly; never assume |
| Existing ticket | `gh issue list --search "<keywords>" --state all` | **comment on the existing ticket instead of filing a duplicate** |
| Duplicate of a PR | `gh pr list --search "<keywords>"` | a ticket and a PR for the same thing is noise — link, don't duplicate |

## The skeleton

```markdown
Author: <agent-name> (<agent-type> - <agent-version>)

## Context
<what the reader needs to understand the ticket without the conversation:
 the component, the environment, the trigger, the history that matters>

## Problem
<the claim, in one paragraph — observable, not speculative. For a bug: what
 happens vs what should happen. For a feature: what is impossible today and
 who it hurts>

## Evidence
<the reproduction that proves it: exact commands, versions, logs trimmed to
 the relevant lines, a link to the CI run or the failing test. "It broke"
 is not evidence>

## Expected
<the observable end state that closes this ticket — the acceptance criterion
 the closer will check>

## Scope / Non-goals
<what this ticket deliberately does NOT cover — the sentence that stops the
 next reader from widening it>

## Related
<links: the PR that fixes it (`Fixes #N` in the PR body), the ticket this
 duplicates, the docs section that is now wrong>
```

Bugs add `## Environment` (OS, versions, commit sha) after `## Problem`.
A tiny ticket may collapse `Context` + `Problem` — never `Evidence` or
`Expected`.

## Title

`<type>: <the observable defect or the requested capability>` — same
`<type>` vocabulary as commits (`fix:`, `feat:`, `docs:`, `chore:`), ≤ 72
characters, no trailing period, no ticket-id prefix unless the repo's own
convention demands it (house conventions win — check recent titles first).

## Updates — additive, attributed, never silent

- **Comment, don't rewrite.** History is the ticket's value: a reader must
  be able to see that the estimate changed and why. Editing the body is
  reserved for corrections (typos, stale links, added evidence) — and the
  edit is **announced in a comment** carrying the Author line: *"body
  edited: added the second reproduction; the original claim is unchanged"*.
- **Every comment starts with the Author line**, including short ones
  ("confirmed on arm64", "closing as fixed by #123").
- **State the delta**: what changed since the last comment — a new
  reproduction, a narrowed scope, a failed fix attempt.
- **Close with the evidence**: `closed by #<PR>` / `fixed in <sha>`, plus
  the verification that proves it. A ticket closed on "should be fine now"
  reopens in a month with less context than it started with.
- **Never close someone else's ticket** without a comment stating why and
  the evidence — the Author line makes that visible.

## Labels and triage

- Labels describe the ticket, not the author's mood: one type label, one
  area label, a priority only where the repo defines a scale.
- Assign only when someone is actually working it; an unassigned ticket is
  an honest ticket.
- Milestones/boards: follow the repo's existing convention (read two
  neighbouring tickets before inventing a scheme).

## Quick reference

```text
Author line FIRST — opening, every comment, every body edit (any actor)
Search before filing (issues AND PRs)
Context · Problem · Evidence · Expected · Scope/Non-goals · Related
Title: <type>: <observable claim> ≤ 72 chars
Comment, don't rewrite; announce every body edit
Close with evidence, never with optimism
```

## Depends on

- *(none — self-contained: the identity line is stated in this skill, and the
  `Fixes #N` linkage is the repository's convention, not another skill's
  procedure. That is deliberate: any agent that may file a defect can carry
  this skill without pulling the authoring stack in.)*

## Used by

- `run-live-tests`
- `run-task`
