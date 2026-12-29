---
name: message-agent
description: >
  Send messages, delegated tasks or files to another fleet agent over the
  prompt-trigger mailbox. Use when the agent (or user) says "send a message
  to pi-coding-2", "ask another agent", "delegate this to pi-developer-1",
  "have pi-review-1 look at this", "send these files to a peer", or when a
  peer-to-peer request over /exchange is needed. Covers the send path only:
  replies are delivered automatically by the receiving agent's extension.
---

# Mailbox: message a peer agent

Skill version: 1.11.0 (semver — matches tag skill-message-agent-1.11.0)
Author: Didier Durand
Date: 2026-11-30

## Choosing the recipient

If the user named the recipient, use that id (and verify it exists in the
pre-flight below). When the USER did not say who — or the task says what,
not whom — choose the recipient by role, in this order:

1. **Match the task to a profile.** Read the fleet registry
   (`/fleet/agent-registry.md`): every agent carries a **Profile** — what it
   is best at (e.g. `Coding: ...`, `Review: ...`, `Research: ...`). Send the
   message to the peer whose profile matches the work.
2. **Prefer a peer on a DIFFERENT model than yours.** Same-model peers
   share blind spots; cross-model review is house policy (GLM authoring
   ↔ DeepSeek reviewing). The registry's `Model` column shows each
   agent's model slot. When step 1 leaves several candidates, pick one
   whose model differs from yours — fall back to a same-model peer only
   when no different-model candidate matches the profile.
3. **Filter by reachability.** The registry's `Prompt trigger` column tells
   you whether the peer can actually receive mail (`active`) or is dormant
   (`dormant` — its extension never polls). A dormant peer cannot receive a
   message: pick an active one with a matching profile.
4. **Break ties inside a pool.** Several peers may share the same profile
   and model (e.g. the coding pool twins). They are interchangeable:
   pick any one — prefer a peer already working on the task
   (continuation beats cold start), otherwise the first match.
5. **Ambiguous or no match?** If no active profile matches the task — or
   two very different candidates seem plausible — do not guess: say so and
   ask the user to pick.

The choice happens BEFORE the pre-flight below; the pre-flight then
verifies the chosen id exists and is reachable on the wire.

## Team boundaries (who may exchange WORK with whom)

Agents are grouped into **teams** by the suffix on their name: `pi-developer-1`,
`pi-coding-1`, `pi-review-1` and `pi-testing-1` are team **1**; the `-2` agents
are team **2**. Agents with **no suffix** — `pi-fleet-kit`, `pi-research`,
`pi-personal` — are cross-cutting roles and **exempt** from the boundary.

The rule, in both directions — note the condition: it applies only when **both
names carry a suffix**:

- **Never ask for work when both suffixes are present and differ.** Team 1 may
  not send a work order to team 2. If either name has no suffix, there is no
  boundary to cross.
- **Never accept work under the same test**: a request from a sender whose
  suffix differs from yours, *both present*, is refused — decline it and say
  so; never silently drop it. A suffix-less sender is not a violation.
- **Exempt agents work with anyone, in both directions.** No suffix means no
  boundary: teams may ask them for work, and they may ask any team. That is
  what makes research, the fleet manager and the personal agent useful to
  every team.
- **Work, not words**: a plain question, a status note or a clarification is
  not work and may cross teams freely. A message is work when it carries a
  `Deliverable` (prompt-agent's contract) — that is the line to check.

The matrix, so there is nothing to infer:

| From ↓ / To → | team N | team M (M ≠ N) | no suffix (exempt) |
|---|---|---|---|
| **team N** | ✅ allowed | ❌ refuse — route via your conductor | ✅ allowed |
| **no suffix (exempt)** | ✅ allowed | ✅ allowed | ✅ allowed |

**The worker pool is the exception**: `pi-worker-<letter>` agents exist to run
**long tasks for any team**, so they accept work orders from every team and may
reply to every team. Their names carry no numeric team suffix, so the table above
makes them exempt in both directions — that is deliberate, not an oversight. Each
worker does have a **home team**, the one that owns its capacity and reports on
it, but that is stated in its profile (`x-profile`), never in its name: the name
says *usable by all*, the profile says *whose it is*. Everything else in this
section applies unchanged — a worker does not initiate cross-team work, it only
answers it.

**When a task seems to need another team, do not mail the peer.** Route it
through your team's conductor (`pi-developer-1` for team 1,
`pi-developer-2` for team 2), which owns the cross-pool conversation and
answers for its team. One accountable owner per team keeps the work graph from
turning into a mesh.

**Team membership is read from the agent name, nothing else** — no attribute,
no config key. A name without a suffix is exempt by definition, which is why
the fleet keeps the suffix convention intact.

## Pre-flight

| Check | Status | Action |
|---|---|---|
| `PI_TRIGGER_DIR` set and contains `.sender` | missing | The mailbox bridge is NOT active on this agent — tell the user "mailbox not wired for this agent (dormant: `compose.yml` activates every agent with `PI_MAILBOX=1`; this agent's line was removed)"; stop |
| `bash /repo-extensions/prompt-trigger/send.sh` exists | missing | Extension not mounted — same conclusion as above; stop |
| Recipient exchange dir exists: `"$PI_TRIGGER_DIR/../<to>"` | missing | Unknown or unwired recipient — list peers with `ls "$PI_TRIGGER_DIR/.."` and confirm the exact id with the user; stop |

The full fleet roster: `pi-fleet-kit` `pi-developer-1` `pi-developer-2` `pi-coding-1`
`pi-coding-2` `pi-review-1` `pi-review-2` `pi-research` `pi-personal` `pi-testing-1` `pi-testing-2`
`pi-worker-a` `pi-worker-b` `pi-worker-c` `pi-worker-d` (the recipient id is the
exchange dir name, nothing else).

## Procedure

**1. Write the body.** One request per envelope — the body is the complete task
or question. Write it to a file under `/tmp` or pipe it via stdin.

**Two body shapes — pick one before writing:**

| Shape | When | Contract |
|---|---|---|
| **Structured work order** | the message delegates work, asks for a review, or hands over a deliverable — anything the recipient must *do* | **MANDATORY fields**, see below |
| **Plain message** | a question, a clarification, a status note, a reply | free prose, one topic |

A structured work order is **not optional for delegated work**: fill in the
skeleton at `/repo-skills/prompt-agent/templates/work-order.md` and send that
file as the body. Its headings are the contract on both sides (the
prompt-agent skill defines the field rules and the DONE/BLOCKED result
format); this skill only carries the envelope.

**Pre-send check for a work order** — every one of these must be present, or
the message is not ready:

```text
/task <one-line imperative summary>
Requester:        — who consumes the result (an anonymous order is invalid)
Workspace:        — repo URL; the worker clones it, it never sees your disk
Branch:           — exact ref, or owner/repo#PR (never "the current one")
Worktree state:   — clean | dirty, CI status if known
Scope:            — the paths in play
Inputs:           — versioned (pushed to Branch) vs transient (--attach)
Task:             — numbered, verifiable, priority order
Context:          — why it exists, decisions already made, known traps
Deliverable:      — what must exist at the end, and how you will check it
Constraints:      — skills to apply, forbidden actions, bars not to lower
Report back via:  — exactly one channel
```

Fields that are genuinely not applicable get `none` — a missing heading is
indistinguishable from an oversight, and the recipient cannot ask you to
re-send cheaply. Free-form prose for a work order is a defect: the recipient
answers the wrong question well, or asks four clarifying questions.

```bash
cat > /tmp/peer-msg.txt <<'EOF'
Question from pi-fleet-kit: what branch protections exist on main in the
pi-sandbox repo? Answer in one paragraph.
EOF
```

(The example is deliberately a plain *question* — the other shape. Delegated
work uses the structured form above: copy the template file, do not type the
headings from memory.)

**2. Send the request** (via the bash tool — agents never hand-craft envelope JSON):

```bash
bash /repo-extensions/prompt-trigger/send.sh pi-coding-1 /tmp/peer-request.txt
```

With files (repeatable `--attach`; caps: ≤ 10 files, ≤ 20 MiB total; names must
match `[A-Za-z0-9][A-Za-z0-9._-]*` — the send fails loudly and sends NOTHING
when exceeded):

```bash
bash /repo-extensions/prompt-trigger/send.sh pi-coding-1 /tmp/peer-request.txt \
  --attach=/tmp/data.csv --attach=/tmp/report.pdf
```

Expect the success line `sent: .../inbox/msg-<id>.json (from=... to=... type=request id=...)` —
remember that `msg-<id>`; it is the correlation id of the reply.

**3. Let the reply come to you — do NOT poll.** The receiving agent's turn runs
asynchronously; its extension writes a `reply` envelope (echoing your `msg-<id>`
as `correlation_id`) into YOUR inbox, and your own extension delivers it as the
next user prompt in this conversation. Never read other agents' `inbox/`,
`working/` or `processed/` dirs, and never wait/sleep for the reply — just end
the turn normally after the send.

**4. Handle the outcomes.**

| Outcome | What you see | Action |
|---|---|---|
| Reply arrives | `type: reply`, your correlation id, answer in the prompt body | Continue the task with the answer |
| Error reply | `type: error` — delivery failed after 3 attempts or a malformed request | Read the reason, fix the request, resend (step 2) |
| Send fails (exit 1) | recipient missing / no sender identity | Follow the pre-flight table; do not retry blindly |
| Send fails (exit 2) | usage error (bad `--type`, empty body) | Fix the arguments, resend |

## Priority messages (urgent traffic)

A message can jump ahead of older traffic, without cancelling anything:
`send.sh … --priority` (or `--priority=2`) sets the envelope's `priority`
field, and a **first line** of `PRIORITY:`, `PRIORITY: 2` or `[P2]` is
accepted as a text marker (stripped before delivery — the model never sees
it; the structured field wins when both are present).

How it works, and why it is safe to use: a priority envelope is delivered on
Pi's **`steer` lane** (after the current turn's tool calls, before the next
model call) instead of `followUp` (end of run). Both lanes belong to Pi, so
both stay visible in the TUI — there is no private queue that could hide a
waiting prompt.

**Use it for exactly three things:**

- a **stop** — the recipient must not continue the work in flight (a deploy,
  a merge, a destructive migration);
- a **blocker** — further work is pointless until they answer;
- a **decision** that unblocks *you* and cannot wait one turn.

**Never use it for**: ordinary requests, review asks, status, FYI, or
anything that can wait one turn. A steer message **interjects into a running
turn** and spends its context — overuse is not "being responsive", it is
paying tokens to interrupt someone who was already working.

**Frugality rules**: at most one priority message outstanding per
conversation; if you already have one unanswered, wait. Priority is
**self-declared**, so receivers may discount it — the conductor's priority
is the one that carries weight, yours signals "look at this next", not "drop
everything".

The ledger records the lane (`delivered: request (priority 2, steer lane)`),
so priority use is auditable after the fact.

## Multi-turn tasks: the final report

When the answer cannot fit in one turn (e.g. a review loop with a peer):

- The extension auto-replies to the requester at the END of the FIRST turn —
  that reply is a STATUS report (the turn's final text). Treat it as such:
  end the first turn with a clear one-line status.
- The final completion report is sent deliberately, correlated back to the
  original order (the delivered prompt's header line carries both):

  ```bash
  bash /repo-extensions/prompt-trigger/send.sh pi-developer-1 /tmp/final.txt \
    --type=reply --correlation-id=<id from the mailbox header line>
  ```

  A \`reply\`-typed envelope is delivered to the requester WITHOUT scheduling
  a reply-of-reply — no loop, no noise. Never send the final report as a
  plain request: it would arrive uncorrelated and force a courtesy reply.

## Attachments — send and receive

**Sending** (step 2): each `--attach` file is COPIED into
`$PI_TRIGGER_DIR/../<to>/attachments/<msg-id>/` BEFORE the envelope is written
(the envelope is the commit point — the recipient never sees a message whose
files are missing). The header stores one `{name, bytes, sha256}` entry per
file. On success send.sh also prints
`attachments: N file(s), M byte(s) staged`.

**Backpressure** — a peer can be too congested to take new work. `send.sh` exits
**3** when the recipient's queue (`inbox + working + pending`) is at or above
`PI_MAIL_QUEUE_LIMIT` (default 10):

```
send.sh: REFUSED — pi-worker-a has 12 queued message(s) (limit 10): inbox=10 working=2 …
```

That is not a failure to retry in a tight loop and not a reason to route around it.
**Slow down**: finish your own work, then retry later; or check the depth first with
`send.sh --queue=<agent>`, which also prints the age of the oldest waiting message —
a queue of 12 that drains in seconds is a burst, a queue of 3 with a 20-minute-old
head is a stalled recipient, and only the age tells them apart. **Replies and errors
are never throttled**: they close outstanding work, so answer what you owe before
sending anything new. Every successful request reports `queue=<n>`, which is your
signal to back off *before* the gate refuses you.

**Receiving** (when your delivered prompt ends with a manifest line):

```
[mailbox attachments: /exchange/<you>/attachments/<msg-id>/<name>, ...]
```

1. The listed paths are exact and immediately readable — the files already sit
   in YOUR exchange dir when the prompt reaches you. No scanning, no waiting.
2. Verify fidelity when it matters: `sha256sum <path>` and compare against the
   header entry inside your own `processed/<msg-id>.json` (or `failed/`),
   which also records each file's `bytes`.
3. COPY what you need into your workspace before heavy use (editing, running);
   treat the staging dir as scratch, not a home.
4. The staging dir is yours — removing it after copying is safe and keeps the
   tree lean; the sender never references it again (their copy is the source
   they staged from).
5. Never write into another agent's `attachments/` or any other agent's
   exchange subtree — same discipline as for `inbox/`.

## Conventions (non-negotiable)

- NEVER hand-craft or edit an envelope JSON file — `send.sh` is the only writer.
- NEVER drop a file directly into any `inbox/` (a non-envelope there is consumed
  as a legacy raw prompt or moved to `failed/` — both corrupt the protocol); use
  `--attach`, never hand-staged files.
- One request per envelope; one attachment list per envelope; no chat sessions.
- Never address yourself (`to` = own id is pointless) and never guess recipient
  ids — check with `ls "$PI_TRIGGER_DIR/.."`.
- `session_id` identity is automatic (extension publishes it) — do not fabricate it.
- `--priority` is for stop/blocker/decision only — one outstanding at a time;
  it interjects into the recipient's running turn and costs them context.

## Quick reference

1. Choose the recipient by registry profile (peers whose bridge is dormant are excluded — the `/pi-trigger list` reachability column shows it); ambiguous → ask the user.
2. Pre-flight: `PI_TRIGGER_DIR` + `.sender` + `send.sh` present, recipient id confirmed.
3. Send: `bash /repo-extensions/prompt-trigger/send.sh <to> <body|-> [--attach=<file>]... [--priority]` — remember the printed `msg-<id>`. `--priority` = stop/blocker/decision only (steer lane), one outstanding at a time.
4. Files: sent via `--attach` only; received paths arrive in the manifest line — verify, copy, clean up.
5. Reply: automatic, arrives as the next prompt — no polling, no cross-dir reads.
6. Failure: fix per the outcome table, resend; never hand-write envelopes.

## Depends on

- *(none)*

## Used by

- `drive-fleet-status`
- `prompt-agent`
- `write-pull-request`
