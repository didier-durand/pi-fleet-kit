---
name: prompt-agent
description: >
  Defines the shape of an inter-agent work order: how to describe the
  collaboration workspace (GitHub repo URL, branch, expected state), what a
  request must contain to be actionable (task, deliverable, constraints),
  and the report-back channels a worker agent must use when results are
  ready (GitHub review, prompt channel, session reply) with a mandatory
  DONE/BLOCKED status signal. Use when composing a prompt to send work to
  another agent, or when receiving one and needing to parse what is
  expected — the same format is the contract on both sides.
---

# Prompting Another Agent

Skill version: 1.8.0 (semver — matches tag skill-prompt-agent-1.8.0)
Author: Didier Durand
Date: 2026-11-30


A work order between agents is a plain-text prompt. It must be **self-sufficient**:
the worker has no access to your session, your workspace, or your memory.
Everything it needs is in the prompt — anything missing becomes a
BLOCKED round-trip.

**Transport on this fleet:** the work order travels as the **body** of a
mailbox envelope — send it with `send.sh`; the message-agent skill
(`/repo-skills/message-agent/SKILL.md`) owns the mechanics (pre-flight,
attachments, automatic correlated reply, no polling). Never drop the order
as a bare file into an exchange dir — that bypasses the envelope protocol.

## The template

```text
/task <one-line imperative summary>

Requester: <agent-name or operator>
Workspace: <GitHub repo URL>
Branch: <branch name, ref, or owner/repo#PR>
Worktree state: <clean | dirty — what to expect>
Scope: <paths or directories in focus>
Priority: <normal | urgent — urgent only for stop/blocker/decision>

Inputs:
<the files this task works on, and where each lives — versioned ones
 ride on Workspace+Branch (push first!); transient ones ride as mailbox
 attachments, listed by name>

Task:
<numbered requirements — precise, verifiable, in priority order>

Context:
<why this exists: the problem, the design decisions already made, and the
 traps you already know about — so the worker does not re-litigate them or
 "fix" something deliberate>

Deliverable:
<what must exist when done: code, PR, review, file, answer —
 how the requester will check it, and WHERE it is handed over
 (one archive path, a PR URL, an answer in the reply)>

Constraints:
<hard rules: skills to apply, test bar, forbidden actions
 (e.g. do not push to main), deadline or budget if any>

Report back via: <channel from the list below>
```

**Copy the skeleton, do not re-derive it**: [templates/work-order.md](templates/work-order.md)
is the same template as a fill-in file (relative to this skill directory).
Agents that type the fields from memory reliably drop two of them.

## Field rules

- **Requester** — mandatory: the worker must know who consumes the result
  and which channel listens for it. Anonymous orders are invalid.
- **Workspace** — the exact GitHub repo URL the work happens in. The worker
  clones it fresh (or reuses its own checkout for the same repo+branch) — it
  must **never** assume access to the requester's local state. Uncommitted
  requester-side changes are invisible: if they matter, commit and push
  first, then say so in `Worktree state`.
- **Branch** — the exact ref **or PR** to build on. `main` must be named
  explicitly; "the current one" is not a ref. When the work builds on a
  pull request, name it as `owner/repo#<n>` (and, when helpful, its
  head branch after the `#`) — a PR is a ref like any other: the worker
  checks out its head, builds on it, and pushes revisions to the same
  branch per the one-PR-all-rounds rule (review-dialog). "the open PR"
  is not a ref — name it.
- **Priority** — `urgent` means the order must reach the worker ahead of
  older traffic (a stop, a blocker, a decision they need). It maps to the
  message channel's `--priority` (Pi's `steer` lane), so it interjects into
  whatever they are running: use it when waiting one turn would waste real
  work, never to sound important. Omit the line or write `normal` otherwise.
- **Inputs** — every file the task touches is either **versioned** or
  **transient**, and the worker must be able to tell which is which:
  - *Versioned* (code, docs, anything under version control): they ride on
    `Workspace` + `Branch` — the worker uses its own clone; you must have
    **pushed** what the task needs (uncommitted local state is invisible),
    and `Worktree state` says what to expect.
  - *Transient* (scratch scripts, local data, generated artifacts — anything
    not in a repo): they ride as **mailbox attachments** (`--attach`, ≤ 10
    files / ≤ 20 MiB — mechanics in the mailbox skill); list each attached
    name under `Inputs` so the worker can match it against the manifest
    line it receives with the delivered prompt.
  - Rule of thumb: if it cannot be pushed, it must be attached. Never
    reference "my local file X" — the worker has no such file.
- **Task** — numbered, each item independently verifiable, ordered by
  priority. One task per prompt; batching related steps is fine, bundling
  unrelated work is not.
- **Deliverable** — the definition of done, in the requester's terms: what
  artifact, where it must land, how it will be checked (e.g. "tests green
  on the branch", "PR open with a house-standard body"). **Name the shape and
  the hand-over**: "one `tar.gz` of the three PDFs plus a manifest, at
  `/exchange/<me>/`" or "the PR URL, nothing else". Left vague, the runner
  either asks you back — a wasted round trip — or invents a shape you then
  have to accept, and `run-task` bundles what the order names.
- **Constraints** — what the worker must not have to guess: skills to apply
  (coding, review, research standards as applicable), off-limits actions,
  how far it may go (open a PR? push a branch? read-only only?).
- **Context** — the *why*, plus the decisions already made. One or two
  sentences of history save a round of review: a worker without it re-opens
  settled questions or "improves" something deliberate. If a choice looks
  wrong on purpose, say so here explicitly.
- **Report back via** — exactly one channel from the list below, and it
  must be a channel the requester actually monitors.

## Report-back channels

| Channel | When to use | What the worker does |
|---|---|---|
| `github-review <repo>#<PR>` | The deliverable is (or includes) a PR the requester will consume as a review dialog | Open/update the PR, then post the result as a review or comment on it; the requester continues the dialog there |
| `github-pr <repo>` | The deliverable is a PR that will be reviewed by someone else | Open the PR with a house-standard body (Summary / Evidence / Merge Danger); report the PR URL back through the requester's channel |
| `prompt-channel <path>` | Legacy/watchdog setups only — NOT for fleet peers (bare files in an exchange dir bypass the mailbox protocol and corrupt it) | Drop one result file there (atomic write), content shaped as the Result format below |
| `session-reply` | The order travels in a mailbox envelope — the default on this fleet | Write the Result format below as the reply body — the requester's extension delivers it as their next prompt; no file, no repo write needed |

Only use the channel named in the prompt; delivering results anywhere else
is a lost result.

## Cascades (delegation chains)

**Team boundary first**: a work order may only go to an agent in the SAME
team (same name suffix `-N`); agents with no suffix are exempt on both sides
(message-agent §Team boundaries). A cross-team order is invalid — route it
through that team's conductor instead of mailing the peer directly.

Work orders compose: a worker may delegate sub-work to another agent under
the same contract, and may run review/verify check-loops with peers (each
an ordinary pairwise order) before reporting back.

Principles that keep a cascade from collapsing into confusion:

- **Pairwise contracts only** — each hop is one self-sufficient order between
  two agents; no group chats, no broadcasts; each agent knows only its
  requester and (optionally) its own delegates.
- **The origin sees only the end** — it consumes one final report from its
  direct worker; intermediate hops are that worker's business.
- **Report only after acceptance** — the worker closes the loop: cleanup,
  final polish and the report all happen knowing the verdict, never before.
- **Peer verdicts travel verbatim** — the final report relays the reviewer's
  verdict (quote or attachment), never a paraphrase; the authority layer
  (the GitHub PR, CI) stays auditable by the origin.
- **Identity stays honest** — the `Requester` of each hop is the agent that
  issued it; never forge an upstream name.
- **Pick peers by profile** — `/fleet/agent-registry.md` lists every agent
  and what it is best at; match the sub-task to the profile.
- **Costs compound** — every hop is a full agent turn; prefer one
  well-formed order to a relay of fragments.

## Result format (every report, any channel)

```text
/result
Status: DONE | BLOCKED
Summary: <one line>
Artifacts: <PR URL, branch, file paths — as applicable>
Notes: <deviations from the task, open questions, follow-ups>
```

- `DONE` means every numbered Task item is verifiably satisfied — tests
  run and green when the deliverable includes code (say what was run).
- `BLOCKED` is a first-class outcome, not a failure: state precisely what
  is missing (credentials, unclear requirement, conflicting state) and
  what would unblock it. Never report DONE with open doubts; never go
  silent — a worker that cannot proceed reports BLOCKED immediately.

## Depends on

- `message-agent`

## Used by

- `apply-pull-request-review`
- `review-specifications`
- `review-implementation-plan`
- `best-practices-substack`
- `review-pull-request`
- `write-code`
- `write-implementation-plan`
- `write-pull-request`
- `write-specifications`
