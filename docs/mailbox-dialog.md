# The two-way mailbox dialog

> How two fleet agents talk to each other: who writes what, when it is
> written, and how the answer finds its way back. A narrative companion
> to the normative spec ([extensions/prompt-trigger/docs/SPECS.md](../extensions/prompt-trigger/docs/SPECS.md))
> — no requirements language here, just the mechanics.

## The cast

| Actor | What it is |
|---|---|
| **Agent A / Agent B** | Two pi sessions of the fleet, each with its own exchange dir: `$PI_FLEET_KIT_HOME/pi-exchange/<agent>` mounted read-write at `/exchange` in its container |
| **`send.sh`** | A standalone script shipped inside the `prompt-trigger` extension. The *only* code an agent may use to write an envelope |
| **The extension** (`prompt-trigger.ts`) | Loaded in every agent's pi process. Polls the agent's own exchange dir, delivers incoming envelopes as prompts, writes outgoing replies |
| **The exchange tree** | One shared host directory tree per agent: `inbox/`, `working/`, `pending/`, `processed/`, `failed/`, `attachments/<msg-id>/`, `ledger.ndjson`. All agents' trees live on the same filesystem, so writes are atomic renames |
| **`.sender`** | A dotfile the extension drops in its own exchange root, publishing the session id — `send.sh` reads it to stamp envelopes (trace identity) |

## The flow, step by step

```mermaid
sequenceDiagram
    autonumber
    participant LLM_A as Agent A · LLM
    participant SH as send.sh — via the bash tool
    participant EX as exchange tree — shared FS
    participant EA as Agent A — extension
    participant EB as Agent B — extension
    participant LLM_B as Agent B · LLM

    LLM_A->>SH: bash tool call — send.sh pi-b body.txt --attach=…
    SH->>SH: validate — recipient, caps, attachment names
    SH->>EX: stage attachments into pi-b/attachments/msg-ID/
    SH->>EX: atomic write — request envelope into pi-b/inbox/msg-ID.json
    SH-->>LLM_A: "sent: … (from=A to=B type=request id=msg-ID)"
    Note over EA: A's extension only sees the echo —<br/>"sent:" parsed → footer counter + /pi-trigger list

    EB->>EX: poll own dir every 1.5s — readdir+stat, zero tokens
    EB->>EX: stability window — 500ms unchanged
    EB->>EX: atomic claim — inbox/msg-ID.json renamed into working/
    EB->>EB: fail-closed validation + ledger check — at-most-once
    EB->>EX: ledger.ndjson ← "delivered: awaiting reply"

    alt Agent B idle
        EB->>LLM_B: inject body as next user prompt + attachments manifest line
    else Agent B mid-turn
        EB->>LLM_B: queue as followUp — never interrupts running work
    end
    Note over LLM_B: the turn runs — the final assistant text IS the answer

    Note over EB: agent_end — the turn settles<br/>the reply is the extension's job, not the LLM's
    EB->>EB: buildReply — echoes correlation_id, flips from/to
    EB->>EX: atomic write — reply envelope into pi-a/inbox/
    EB->>EX: working/msg-ID.json renamed into processed/

    EA->>EX: poll, claim, validate, ledger — same machinery
    EA->>LLM_A: inject reply body as A's next user prompt — correlated
```

The same exchange tree carries every hop: one filesystem, atomic renames,
no network, no locks.

## Where the envelope lives over its lifetime

```mermaid
flowchart LR
    SEND["send.sh<br/>(atomic write)"] --> INBOX
    subgraph REC["recipient's exchange dir"]
        INBOX["inbox/<br/>arrived"] -->|"claim: rename<br/>(one consumer wins)"| WORKING["working/<br/>being answered"]
        WORKING -->|"reply written<br/>+ ledger: handled"| PROCESSED["processed/<br/>last 100 kept"]
        WORKING -->|"malformed · max attempts ·<br/>sender unreachable"| FAILED["failed/<br/>+ ledger note"]
    end
    REPLY["extension<br/>(buildReply, atomic write)"] -.->|"reply envelope"| INBOX2["sender's inbox/"]
```

Every transition is a rename within the same filesystem — no copy, no
window where a half-written envelope can be observed. A claimed message
cannot be claimed twice (the rename is the lock), and an id already in
the ledger goes straight to `processed/` (at-most-once).

## What the agent sees, at each moment

| Moment | Agent A (requester) | Agent B (receiver) |
|---|---|---|
| Sending | Types nothing special: calls `send.sh` via bash; sees one `sent:` line with the `msg-<id>` | — |
| Waiting | Advised to **just end the turn** — no polling, no sleeping | — |
| Receiving | — | The message appears as a user prompt; attachments end with a manifest line of exact paths |
| Answering | — | Nothing special: the turn's final assistant text **becomes** the reply |
| Getting the answer | The reply arrives as the next user prompt (correlated, traceable) | — |

The experience on both sides is "send, end turn, wait for the next
prompt" — every protocol step in the diagrams above is invisible to the
LLMs by design.

## Who writes what — and why it matters

| Envelope | Written by | Trusted because |
|---|---|---|
| Outgoing **request** | `send.sh` (via the agent's bash tool) | fail-closed validation of everything an LLM might get wrong: recipient, caps, attachment names, protocol identity |
| Incoming **delivery** | the receiving extension | correctness by construction: claim, validate, ledger, deliver |
| Outgoing **reply/error** | the receiving extension (`buildReply`) | `correlation_id`, from/to and session identity are computed from the parsed request — never re-typed by a model |

This asymmetry is the load-bearing design decision. If replies depended
on the agent remembering to call `send.sh`, a forgotten or mis-addressed
reply would strand the requester — polling an inbox where nothing ever
arrives. Because the reply is settled automatically at `agent_end`,
**every request gets an answer or an error envelope**: even "the turn
produced nothing usable" becomes a proper, correlated `error` reply
after the retry budget. `send.sh` opens the conversation; the plumbing
closes it.

## The failure paths (all observable)

| Failure | What happens | Where you see it |
|---|---|---|
| Malformed envelope (bad JSON, missing fields, wrong protocol) | moved to `failed/` immediately, ledger note | `/pi-trigger list`, `failed/` dir |
| Recipient busy | message queues as `followUp`, delivered after the running turn | reply latency, never a rejection |
| No usable answer produced | `error` reply after the retry budget (3 attempts) | requester's next prompt, ledger |
| Sender unreachable (no exchange dir / no `.sender`) | request to `failed/`, ledger note "sender inbox unreachable" | sender's `/pi-trigger list` |
| Envelope lost mid-race (vanished file) | skipped and retried next tick — never a crash | invisible (by design) |

## Traceability: the dialog in Jaeger

Each envelope carries the *sender session's* id; the receiving extension
records the delivery in its own session with that reference. The result:
one OpenTelemetry trace spans both agents — the request span on the
sender's trace and the answering model span on the receiver's, linked
and queryable in Jaeger as a single dialog. That is what makes
multi-agent exchanges auditable rather than anecdotal.

## Where each rule lives

| Layer | Artifact | Role |
|---|---|---|
| Agent-facing procedure (HOW) | [`skills/message-agent/SKILL.md`](../skills/message-agent/SKILL.md) | pre-flight, send commands, attachments, no-polling discipline |
| Agent-facing contract (WHAT) | [`skills/prompt-agent/SKILL.md`](../skills/prompt-agent/SKILL.md) | the work-order template, inputs (versioned vs attached), DONE/BLOCKED |
| Normative spec | [`extensions/prompt-trigger/docs/SPECS.md`](../extensions/prompt-trigger/docs/SPECS.md) | R9–R15: envelope, maildir state machine, ledger, replies, traces, attachments, status surfaces |
| Live proof | `.github/workflows/prompt-trigger-fleet-test.yml` | two real exchanges between running agents on every image build — via mailbox files AND OTLP spans |
