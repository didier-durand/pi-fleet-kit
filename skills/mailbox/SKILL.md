---
name: mailbox
description: >
  Send messages, delegated tasks or files to another fleet agent over the
  prompt-trigger mailbox. Use when the agent (or user) says "send a message
  to pi-coding-2", "ask another agent", "delegate this to pi-developer",
  "have pi-review-1 look at this", "send these files to a peer", or when a
  peer-to-peer request over /exchange is needed. Covers the send path only:
  replies are delivered automatically by the receiving agent's extension.
---

# Mailbox: message a peer agent

Skill version: 1.0.0 (semver — matches tag skill-mailbox-1.0.0)
Author: Didier Durand
Date: 2026-11-30

## Pre-flight

| Check | Status | Action |
|---|---|---|
| `PI_TRIGGER_DIR` set and contains `.sender` | missing | The mailbox bridge is NOT active on this agent — tell the user "mailbox not wired for this agent (needs the `compose.mailbox.yml` override)"; stop |
| `bash /repo-extensions/prompt-trigger/send.sh` exists | missing | Extension not mounted — same conclusion as above; stop |
| Recipient exchange dir exists: `"$PI_TRIGGER_DIR/../<to>"` | missing | Unknown or unwired recipient — list peers with `ls "$PI_TRIGGER_DIR/.."` and confirm the exact id with the user; stop |

The full fleet roster: `pi-fleet-kit` `pi-developer` `pi-coding-1` `pi-coding-2`
`pi-review-1` `pi-review-2` `pi-research` `pi-personal` (the recipient id is the
exchange dir name, nothing else).

## Procedure

**1. Write the body.** One request per envelope — the body is the complete task
or question. Write it to a file under `/tmp` or pipe it via stdin:

```bash
cat > /tmp/peer-request.txt <<'EOF'
Please review the auth module at /workspace/src/auth.ts and flag any
token-lifetime issues. Your answer will be relayed back to me.
EOF
```

**2. Send the request** (via the bash tool — agents never hand-craft envelope JSON):

```bash
bash /repo-extensions/prompt-trigger/send.sh pi-coding-1 /tmp/peer-request.txt
```

With files (repeatable `--attach`; caps: ≤ 10 files, ≤ 20 MiB total — the send
fails loudly and sends NOTHING when exceeded):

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

## Conventions (non-negotiable)

- NEVER hand-craft or edit an envelope JSON file — `send.sh` is the only writer.
- NEVER drop a file directly into any `inbox/` (a non-envelope there is consumed
  as a legacy raw prompt or moved to `failed/` — both corrupt the protocol).
- One request per envelope; one attachment list per envelope; no chat sessions.
- Never address yourself (`to` = own id is pointless) and never guess recipient
  ids — check with `ls "$PI_TRIGGER_DIR/.."`.
- `session_id` identity is automatic (extension publishes it) — do not fabricate it.

## Quick reference

1. Pre-flight: `PI_TRIGGER_DIR` + `.sender` + `send.sh` present, recipient id confirmed.
2. Send: `bash /repo-extensions/prompt-trigger/send.sh <to> <body|-> [--attach=<file>]...` — remember the printed `msg-<id>`.
3. Reply: automatic, arrives as the next prompt — no polling, no cross-dir reads.
4. Failure: fix per the outcome table, resend; never hand-write envelopes.
