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
        EB->>LLM_B: deliver — mailbox header line + body + attachments manifest
    else Agent B mid-turn
        EB->>LLM_B: queue as followUp — never interrupts running work
    end
    Note over EB,LLM_B: the header line names the msg-id and the reply recipe —<br/>send.sh pi-a BODY --type=reply --correlation-id=MSG-ID
    Note over LLM_B: the turn runs — the final assistant text IS the answer

    Note over EB: agent_end — the turn settles<br/>the reply is the extension's job, not the LLM's
    EB->>EB: buildReply — echoes correlation_id, flips from/to
    EB->>EX: atomic write — reply envelope into pi-a/inbox/
    EB->>EX: working/msg-ID.json renamed into processed/

    EA->>EX: poll, claim, validate, ledger — same machinery
    EA->>LLM_A: inject reply — header line + answer, correlated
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

## Urgent traffic: priority without a hidden queue

Most messages wait their turn. A few must not: a stop, a blocker, a decision
the sender needs to continue. Those carry `--priority` (or a `PRIORITY:` first
line) and are delivered on Pi's **`steer` lane** — after the current turn's
tool calls, before the next model call — while everything else keeps the
`followUp` lane (end of run).

The design point worth keeping: **the priority queue is Pi's, not ours.**
A private queue would be invisible in the TUI, and a prompt the operator
cannot see is a prompt they cannot trust. Riding Pi's own lanes keeps every
waiting message on screen, and a steer message interjects into the run
instead of cancelling it — nothing is aborted, one thing simply goes next.

Priority is self-declared and auditable: the ledger records the lane it rode
(`delivered: request (priority 2, steer lane)`), so a pattern of abusing it
is visible after the fact.

## Cascades: the dialog composes

The two-way dialog above is the atom — chains of agents are built from it,
never around it. The canonical cascade: `pi-developer-1` delegates a coding
task to `pi-coding-1`, which runs its own review loop with `pi-review-1`
and only then closes the loop with the origin.

```mermaid
sequenceDiagram
    autonumber
    participant DEV as pi-developer-1
    participant COD as pi-coding-1
    participant REV as pi-review-1
    participant EX as exchange tree

    DEV->>EX: work order for pi-coding-1 — via send.sh
    Note over COD: claim → validate → ledger → delivered as prompt

    COD->>EX: review request to pi-review-1 — original constraints quoted verbatim
    Note over REV: claim → prompt → review turn

    loop each review round — an ordinary pairwise order
        REV->>EX: reply to pi-coding-1 — verdict + findings
        COD->>EX: fixes pushed — fresh review request, fresh msg-id
    end

    Note over COD: verdict = accepted — cleanup and final polish happen NOW<br/>knowing the code is complete
    COD->>EX: final report — send.sh --type=reply --correlation-id=ORDER-ID<br/>DONE + reviewer verdict verbatim
    Note over DEV: the origin consumes one final result<br/>intermediate hops are the worker's business
```

Two rules make this safe — both codified in the
[prompt-agent skill](../skills/prompt-agent/SKILL.md) cascades section:

1. **Report only after acceptance** — the worker closes the loop; cleanup
   happens knowing the verdict, which is why the review reply goes to the
   worker, never around it.
2. **Peer verdicts travel verbatim** — the final report relays the
   reviewer's verdict (quote or attachment), never a paraphrase; combined
   with the PR on GitHub and CI as the authority layer, the origin stays
   auditable despite not watching the review rounds.

One mechanism note the diagram compresses: the review loop spans turns (a
verdict arriving mid-turn queues as followUp), and the extension fires the
automatic reply at the FIRST turn settle — that reply is a **status report**,
and the obligation is consumed. That is why the final report above is sent
deliberately with `--type=reply --correlation-id=<order id>` — correlated,
delivered, free of reply-of-reply side effects. The recipe travels inside
every delivered prompt's header line, so the worker never needs memory or
lookup.

Why `pi-review-1` does not reply directly to `pi-developer-1`: it would break
the pairwise correlation chain (a reply to a request the developer never
made), inject mid-flight prompts into the originator's session, and take
away the worker's knowledge that the task is accepted — the cleanup step
would become the developer's job.

## What the agent sees, at each moment

| Moment | Agent A (requester) | Agent B (receiver) |
|---|---|---|
| Sending | Types nothing special: calls `send.sh` via bash; sees one `sent:` line with the `msg-<id>` | — |
| Waiting | Advised to **just end the turn** — no polling, no sleeping | — |
| Receiving | — | The message appears as a user prompt: a header line (msg-id, sender, reply recipe), the body, then the attachments manifest |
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
| **Two replies for one request** | both are delivered: the ledger is per envelope id, and `correlation_id` is echoed but not used to dedupe | requester sees two answers for one correlation — **[open issue](duplicate-replies.md)** |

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
