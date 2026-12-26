---
name: check-fleet-config
description: >
  Verify that every fleet agent runs the versions the repository says it should:
  the Pi binary, each loaded extension, and each mounted skill, compared against
  the repo headers and against the per-service assignment in compose.yml. Use
  when validating a rollout, after a restart or image pull, when an agent behaves
  inconsistently with the rest, when a skill or extension version is in doubt, or
  when the operator asks whether the fleet is up to date.
---

# Check the fleet's configuration

Skill version: 1.0.0 (semver — matches tag skill-check-fleet-config-1.0.0)
Author: Didier Durand
Date: 2026-12-26

## Purpose

Answer "is every agent on the version the repo says?" with evidence, and answer it
per-agent instead of by consensus. Three things are checked, against two authorities:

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

### 3. Broadcast one request per agent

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
