---
name: drive-fleet-status
description: >
  Drive the fleet's status and prove it: broadcast a request to every agent (a
  restart, a version report, a proof collection), collect the answers from the
  exchange directory, and verify the result against artefacts rather than against
  consensus — the Pi binary, each extension, each mounted skill and each service's
  assignment in compose.yml. Use when validating a rollout, rolling out a new
  extension or image, restarting agents from a message, when an agent behaves
  inconsistently with the rest, or when the operator asks whether the fleet is up
  to date.
---

# Drive and verify the fleet's status

Skill version: 2.1.0 (semver — matches tag skill-drive-fleet-status-2.1.0)
Author: Didier Durand
Date: 2026-12-26

## Purpose

Answer, per agent and with evidence: *is this agent running what the repository
declares, and is it alive in the state I think?* — and, when the answer requires
action, drive the fleet to that state (restart, reload) instead of asking the
operator to do it by hand.

The authority is always the **repository** and the **artefact on disk**, never the
fleet's own average and never an agent's inference about itself.

| What | Compared against |
|---|---|
| `pi` binary | the version that agent's image should carry (one value, asked once) |
| extensions | `/repo-extensions/*/package.json` in each container vs the repo's `package.json` |
| skills | each mounted `SKILL.md`'s `Skill version:` line vs the repo's header **and** the mount set declared in `compose.yml` |

The authority is always **the repository**, never the fleet's own average: a uniform
wrong version passes "they all agree" and fails "it matches what the service declares".

## Pre-flight

| Check | How | If failing |
|---|---|---|
| You are in the fleet repo | `test -f compose.yml` | stop — this skill verifies *this* repo's services |
| The exchange dir is usable | `test -d /exchange` | broadcast impossible: run **self-check only** and say so |
| Mailbox extension present | `test -x /repo-extensions/prompt-trigger/send.sh` | broadcast impossible; self-check only |
| The operator wants a fleet-wide answer | ask if unclear | self-check is cheap and may already answer it (a stale container shows up locally) |
| Agents likely idle | a busy agent queues the request — that is a **could-not-check**, never a failure | proceed, and classify rather than retry-loop |

## Procedure

### 1. Build the expected maps from the repo — never from the agents

```bash
# skills → version, from the repo headers
for s in skills/*/SKILL.md; do
  n=$(basename "$(dirname "$s")")
  v=$(grep -m1 '^Skill version:' "$s" | sed 's/^Skill version: *//; s/[^0-9.].*//')
  printf '%s %s\n' "$n" "$v"
done

# extensions → version, from each package.json
for p in extensions/*/package.json; do
  printf '%s %s\n' "$(basename "$(dirname "$p")")" "$(grep -m1 '"version"' "$p" | sed 's/[^0-9.]//g')"
done

# per-service assignment, from compose.yml (--skill and --extension flags)
awk '/^  [a-z0-9-]+:$/{svc=$1; sub(/^ +/,"",svc); sub(/:$/,"",svc)}
     svc!="" && /"--skill"/{ s=$0; sub(/.*\/repo-skills\//,"",s); sub(/".*/,"",s); print svc" skill "s }
     svc!="" && /"--extension"/{ e=$0; sub(/.*\/repo-extensions\//,"",e); sub(/".*\/.*/,"",e); print svc" extension "e }' compose.yml
```

*Outcome:* three lists in hand, none of them from an agent.

### 2. Self-check first — it is free and catches the common case

Your own container's mounts are visible: `ls /repo-skills /repo-extensions` and the
`Skill version:` line of each. Compare with your own entry in the assignment map.
A mismatch here means **your container predates the last recreate**, and the fleet
answer will be misleading until it is fixed — report that before broadcasting.

### 2b. Version gate — do this BEFORE asking for behaviour

A missing behaviour on an agent whose component predates the feature is **not a
defect and not a finding**: it is an old container. Read the component's version first
and compare it with the repo header and the merge date of the feature:

```bash
grep -m1 '"version"' /repo-extensions/<ext>/package.json      # what the agent runs
grep -m1 '^Skill version:' skills/<skill>/SKILL.md            # what it should run
git log -1 --format=%cI <the commit that added the feature>   # when it landed
```

A container older than that commit **cannot** implement the feature. Say so, name the
fix (`agent_run.sh --stop <agent>` then `agents_start.sh <agent>`), and stop
diagnosing the mechanism — two agents produced plausible mechanism theories where the
answer was a version field they had themselves reported an hour earlier.

### 2c. Identity audit — an agent can be version-current and still misattributed

Every commit carries a `Signed-By`, and it is set from the keyring's **primary uid**, not from
`git config user.email`. Ask each agent for both and compare:

```bash
git config user.email
gpg --with-colons --list-keys | awk -F: '$1=="uid" {print $10; exit}'
```

A mismatch means every commit that agent makes is attributed to whoever owns that uid — a
correctness problem that no version check catches, because the signature is *valid* and the
version is current. It is the same class as a reply that reports intent instead of outcome:
the artefact says one thing and the label says another.

### 3. Broadcast one request per agent — two rounds, never one

**Round 1 asks for the action and an immediate acknowledgement.** It must be quick to
judge, so every reply carries two things the sender needs to decide what to do next:

```text
STATUS: <RESTARTING | DONE | NOT-ENABLED | ERROR>
EXT: <component name> <version it is running>
```

`STATUS` tells you the request landed; `EXT` tells you whether it *could* land. An
`NOT-ENABLED` or a version older than the feature ends that agent's thread in one
round-trip instead of two.

**Round 2 asks only for proofs, only from agents that acknowledged**, and only after
their relaunch. A proof requested in round 1 always returns "not yet" — honestly,
and uselessly (see the traps below).

Message shape that survives both parsers:

```text
/restart <the reason>            ← line 1: the directive is only parsed here
Author: <agent> (<type> - <version>)   ← line 2: attribution, never first for a directive
```

Putting the Author line first — as every other artefact requires — makes the memo
arrive as ordinary prose, and a capable model will then act on it its own way. That is
not a failure of the model; it is a failure of the message.

### 3b. Broadcast one request per agent

Ask for values that can be compared without knowing the sender:

```bash
# extensions: pair the NAME with the version — a bare list order is not
# reproducible, and the reader cannot check a number without its label
for p in /repo-extensions/*/package.json; do
  printf '%s %s\n' "$(basename "$(dirname "$p")")" \
    "$(grep -m1 '"version"' "$p" | sed 's/[^0-9.]//g')"
done

# skills, same shape
for s in /repo-skills/*/SKILL.md; do
  printf '%s %s\n' "$(basename "$(dirname "$s")")" \
    "$(grep -m1 '^Skill version:' "$s" | sed 's/^Skill version: *//; s/[^0-9.].*//')"
done

pi --version
```

Send each agent the **absolute** reply command and its own correlation id:

```bash
/repo-extensions/prompt-trigger/send.sh <sender> - --type=reply --correlation-id=<request id>
```

A relative path is a guess about someone else's working directory — agents run in
their own workspace, not in the repo, so `extensions/prompt-trigger/send.sh` does
not resolve for them. Tell them explicitly: **report what you see, do not repair,
do not restart**.

### 4. Collect from the exchange directory, and count each envelope once

```bash
for d in inbox processed; do
  for f in /exchange/<you>/$d/*.json; do
    [ -f "$f" ] || continue
    grep -q "<request id>" "$f" && echo "$f"
  done
done
```

Read the files rather than waiting for prompts: a mailbox delivery of an envelope
you already read looks like a duplicate and is not one. **One envelope, one count.**

### 5. Classify — three outcomes, never two

| Outcome | Evidence |
|---|---|
| **VERIFIED** | reply parsed, every version and assignment matches |
| **MISMATCH** | reply parsed, and names what differs: `<item> got <x>, wants <y>` |
| **COULD-NOT-CHECK** | no reply, with the reason from the receiver's ledger: `delivered: awaiting reply` (alive, queued — a busy agent, not a fault) or `delivery failed after N attempts` (the tab is wedged) |

Never report the third as either of the first two. A missing answer is not "fine".

### 6. Report, do not repair

A table of agents × (pi, extensions, skills, assignment) with each cell `ok`,
`MISMATCH(got→want)`, or `—` for could-not-check, then a short list of deltas. Fix
nothing: a repair hides the fact that the rollout was uneven, which is the thing the
operator wanted to know.

## Measuring a restart — three proofs, and two traps

An agent that has been restarted cannot testify to it from the outside; these are
the three artefacts that can be checked, in increasing specificity:

| Proof | Command | Proves | Cannot prove |
|---|---|---|---|
| sandbox age | `echo $(( $(date +%s) - $(stat -c %Y /proc/1) ))` | *a* restart happened, recently | which mechanism, or that *this* request caused it |
| session entry | `grep -o '"customType":"prompt-trigger","data":{"event":"restart[^}]*}' "$PI_SESSION_FILE"` | intent was recorded, with reason and `fresh` | that anything happened |
| consumed marker | `ls -t /exchange/"$PI_AGENT_ID"/.restart-consumed.* \| head -1` | **the wrapper relaunched it in place** | why (session entry) |

**Trap 1 — `/proc/uptime` is the machine, not the sandbox.** The kernel is shared;
`/proc/uptime` reports the host's uptime and can never show a container restart.
`pid 1`'s start time is the per-sandbox fact. (Learned by being told so by four
agents who ran the command I gave them and reported that it could not mean what I
said it meant.)

**Trap 2 — never compare your pending state with another agent's completed one.**
Five agents reported `NO CONSUMED MARKER` truthfully from a snapshot taken seconds
before their own relaunch, one of them strengthened by observing that *other*
agents' markers existed — which is not a comparison at different lifecycle points,
it is two different moments.

**Trap 3 — theorise last.** When a behaviour is missing, read the component's version
before proposing a mechanism. Two agents explained the mailbox as the wrong channel
when their extension simply predated the feature.

**Therefore the protocol is two messages, never one:**

```text
message 1   /restart <reason>          ← the directive MUST be line 1 (see below)
message 2   (after the relaunch) prove it
```

A proof asked in the same message as the request will always answer "not yet" and be
honest and useless.

**Directive lines vs the Author line.** Every skill in this fleet requires the Author
line first; a `/restart` directive must be the *first* line to be parsed. They cannot
both be first. Put the directive on line 1 and the Author line immediately after —
otherwise the memo arrives as ordinary prose and the model may act on it its own way
(which is how a tool call, not a directive, produced twelve correct restarts).

## Bars

- Expected values come from the repo; the fleet's consensus is not evidence.
- Names are always paired with versions in what you ask for and what you print.
- Absolute paths in every instruction you send another agent.
- One envelope counted once, however many times it is delivered.
- Three outcomes, printed as three; a queue is not a failure and a failure is not a queue.
- Report, never repair — the check's value is the discrepancy, not its disappearance.

## Quick reference — the non-negotiables

1. Repo is the authority: skills from `Skill version:` headers, extensions from `package.json`, assignment from `compose.yml`.
2. Self-check first; a stale container invalidates the fleet answer.
3. Ask for `name version` pairs, and give the absolute `send.sh` path.
4. Collect from the exchange dir; count each envelope once.
5. VERIFIED / MISMATCH / COULD-NOT-CHECK — reason included for the third.
6. Report deltas; change nothing.

## Depends on

- `message-agent`

## Used by

- *(none)*
