---
name: run-task
description: >
  How an agent carries out an assigned task end to end — a work order, a
  migration, a deploy step, a backfill, a data job, a scripted procedure —
  recording enough evidence to prove what happened and to file a ticket if it
  did not work. Faithful execution plus maximum observation, not adversarial
  testing. Use when asked to run or execute a task, to carry out or apply a
  work order, to run a job, migration or command sequence "as specified", to
  run something end to end and report back, to re-run after a failure, or when
  an order arrives over the mailbox with a Deliverable to produce.
---

# Run a task

Skill version: 1.4.0 (semver — matches tag skill-run-task-1.4.0)
Author: Didier Durand
Date: 2026-12-23

Running a task is not the same as succeeding at it, and neither is the same as
**proving** what happened. The deliverable is the result **plus the record that
justifies it** — when something goes wrong, that record is the difference
between a ticket somebody can act on and "it did not work". Do not hunt for
defects (that is `run-live-tests`): execute the mandate faithfully, watch
everything, report.

## Pre-flight — the mandate must be complete before you run anything

| Check | How | If missing |
|---|---|---|
| **What** | the steps or the command sequence, verbatim | **Stop and ask** the requester. Never invent steps to fill a gap in an order |
| **Done** | the observable end state: which artifact, which exit code, which row, which URL | ask for it; "run it" without a done condition cannot be reported on |
| **Constraints** | environment, versions, credentials source, what must not be touched | infer only what the environment forces, and **record the inference** |
| **Budget** | deadline and/or cost ceiling | turn the deadline into a per-step timeout (below); on exceeding it, stop and report `PARTIAL` with what remains |
| **Isolation** | your own workspace, ports, containers, output dir | use yours; never another agent's tree or a shared directory |
| **Reversibility** | does this destroy or overwrite anything? | snapshot or export first (`cp -a`, `git stash`, `pg_dump`), and say in the run dir where the backup lives |
| **Reporting path** | who asked, and where the report goes (reply over the mailbox, a PR comment, a ticket) | the order's sender is the default recipient |

Restate the mandate in one paragraph **before** running it, in
`00-mandate.md`. If your restatement contradicts the order you have found the
cheapest possible failure — one message, zero damage.

## The run directory — capture first, interpret later

Create it **in your own workspace** (never inside the target repository: a run
directory committed to a PR is noise the author has to delete), before the
first command:

```text
<your-workspace>/runs/YYYY-MM-DD-<task-slug>/
├── 00-mandate.md        # what was asked, done-criteria, inferences, backups
├── 01-commands.log      # append-only: time, step, exit, duration, bytes, command
├── 02-output/           # raw stdout and stderr per step, 00-env.txt, unmodified
├── 03-artifacts/        # produced files, samples, screenshots + MANIFEST.txt
├── 04-observations.md   # what you noticed, in the order you noticed it
└── 05-report.md         # the report you send back (last file written)
```

**Let the helper write the record.** `scripts/run-step.sh` wraps one command and
does the boring part identically every time:

```bash
PI_RUN_DIR=$RUN scripts/run-step.sh migrate-users -- uv run migrate --users
# → 02-output/01-migrate-users.out|.err, one line in 01-commands.log
#   (time, exit, duration, bytes, cwd, verbatim command), the command's own
#   exit code returned
```

Its behaviour is regression-tested (`tests/run-step.test.sh`, run in CI), because
the helper is only worth trusting if it keeps the record when things go wrong.
It covers the three ways a hand-kept record silently loses its evidence:
an **interrupted** step is logged with `exit signal TERM` instead of vanishing,
**parallel** steps get unique numbers through an atomic reservation, and every
line carries the **cwd** it ran in.

Rules that make the record usable by someone else:

- **Copy commands, never retype them** — retyping loses the flag that mattered.
- **Keep the streams apart.** `cmd >out 2>err` preserves order per stream;
  `cmd 2>&1` merges and destroys chronology. Save both raw, filter a copy.
- **Never let a pipe eat the evidence.** `cmd | head` truncates silently and
  returns *head's* exit code. Capture to a file, then read the file.
- **Record the environment that could change the result** — names only, so no
  secret value is ever written:

  ```bash
  { date -u; uname -a; pi --version; git rev-parse --short HEAD 2>/dev/null;
    docker version --format '{{.Server.Version}}' 2>/dev/null;
    env | cut -d= -f1 | sort; } >02-output/00-env.txt
  ```

  `pi --version` is read **now**, not remembered — the container may be on a
  newer image mid-session.
- **Redact secrets at capture time, not later.** Pass a credentials allowlist to
  the child (`env -i PATH="$PATH" TOKEN="$TOKEN" cmd`), never `set -x` in a shell
  whose trace you keep, and mask any leaked value in the copy you keep
  (`sed 's/sk-[A-Za-z0-9]*/***/g'`), noting that you did. **Artifacts too**: a
  dump, a config copy or a screenshot can carry a token that never appeared in a
  log line — check `03-artifacts/` before attaching it to anything.
- **Bound the size, not the evidence.** Large output: keep head and tail
  (`head -c 2M` / `tail -c 2M` into separate files), record `wc -c` and
  `sha256sum` of the original, and say what was cut. Never truncate silently —
  the first divergence is usually near the top.

### Capture in full — by redirect, never by `tee`

Capture **every step's complete streams**: the decisive line (the first
divergence) is usually mid-log, and a failed destructive task cannot be re-run to
get it. But `cmd | tee log` is the wrong instrument — it hands you **tee's** exit
code instead of the command's, merges the streams, and keeps writing past
`ENOSPC` into a silently partial file. Redirect to files (`run-step.sh` does) and
*watch* with `tail -f 02-output/03-step.out`.

Two limits protect the run rather than the record: volume is bounded while
evidence is not (keep the whole file, *add* head/tail extracts, record
`wc -c`+`sha256sum`, say what was cut), and the record is for the filesystem and
the ticket — never `cat` a large log into the context you need to diagnose it.
Why `tee` fails, the extract commands and the telemetry net
(`PI_OBS_CAPTURE_TOOL_IO=1`) are in `references/capture.md`.

`01-commands.log` is append-only, and each line carries its **working
directory** — a relative path without it is not reproducible. Test the record
the cheap way before you close the run: *could another agent re-run these lines
and reach my result?* If a line needs a variable that is not in `00-env.txt` or a
path that is not recorded, the record is incomplete.

## Execute — one step at a time, no unbounded step

Run the mandated steps **in order**, one at a time, each recorded before the next
starts: a step is finished only when its output is saved and its exit logged.

**Every step gets a timeout.** A hang is otherwise silent — the worst failure
mode for an agent: nothing to report, no ticket, just an idle session. Use
`timeout` (Linux) / `gtimeout` (macOS, `brew install coreutils`) / `perl
-e 'alarm shift; exec @ARGV' <secs> cmd` as the last resort. The *status* differs
by tool — check all three before blaming the task:

| Tool | Hung | Note |
|---|---|---|
| `timeout` / `gtimeout` | `124` (`137` if it had to `KILL`) | the normal case |
| `perl -e 'alarm …'` | `142` (128 + SIGALRM) | last resort, no coreutils |
| any, child killed by signal | `128 + N` | `143` = SIGTERM, `130` = Ctrl-C |

```bash
timeout 600 <cmd>      # gtimeout on macOS
```

A timeout status means **the step hung — a finding, not a success**: record it,
then either retry with a longer bound (observation) or report it (failure).

Classify every surprise the moment it appears — the classification decides what
you do next:

| Kind | Example | Action |
|---|---|---|
| **Deviation** | the order assumes X that is not true here | **Stop.** The mandate does not apply; report and ask. Never "adapt" silently |
| **Failure** | a step errors, an artifact is wrong, the system says no | **Stop by default.** Continue only if (a) the remaining steps do not depend on the failed one **and** (b) finishing them still produces something the requester can use. Otherwise stop and report |
| **Observation** | slower than expected, a warning, an odd-but-harmless value | **Continue**, and log it in `04-observations.md` with a timestamp |

**Irreversible steps need a recorded approval.** A migration, a delete, a force
push, a production flip: the order must carry the go-ahead, and the line goes in
`00-mandate.md` with who gave it and when. Absent that, it is a deviation — ask;
urgency is not consent. Reversibility was the pre-flight question, this is the
answer when it was *no*.

Do not route quietly around a failure: "it worked after I changed the flag" is a
different task, and the requester must know which one ran. If a workaround is
plainly required to reach the done state, record the failure **first**, then
apply it and list it as a deviation.

**Re-runs** confirm a result; they never make a red result green. Keep both runs
(`02-output/03-step.run1`, `.run2`) and report the difference — a result that
appears only on the second run is a finding, not a success.

**Long tasks** (minutes to hours): start them detached, output into the run
directory, then poll — never hold a session hostage to a `sleep`:

```bash
nohup <cmd> >02-output/05-longrun.out 2>02-output/05-longrun.err &
echo "$!" >02-output/05-longrun.pid
```

Poll at a stated cadence (`kill -0 $(cat …pid)` for liveness, `tail -c 2K` for
progress) and let the run directory be the state: after an interruption,
`01-commands.log` says which step ran last. **Record the interruption itself** —
a lost session is an observation, not a non-event.

**A new order arriving mid-run** (a priority message, a changed mandate): stop at
a step boundary, record where you are, handle the new order, report both — never
blend two mandates into one narrative.

**Parallel steps** only when independent, one output file per step; the shared log
stays ordered by start time and you note the overlap.

**Ordering traps**: without a TTY, `docker run` multiplexes stdout/stderr and the
client demultiplexes them, so a client-side `2>&1` is not chronological — use
`-t`, or merge inside the container (`sh -c '<cmd> 2>&1'`). If order matters to
your conclusion, never infer it from a merged stream.

## Verify the end state — exit code zero is not "done"

Check the done-criteria against the world:

- the artifact exists **and opens/parses** (a 0-byte file is not a result);
- the row/record is there with plausible values;
- the service answers — and the body was read, not just the status;
- the side effects happened where they were meant to, and nowhere else;
- nothing that should have stayed untouched was touched (`git status`,
  checksums, row counts).

**Run the verification as a step, not as prose** (`scripts/run-step.sh
verify-<what> -- …`): the evidence lands in `01-commands.log`, and a done-check
the reviewer cannot re-execute is an opinion.

Quote the **evidence line** for each criterion — `file:line`, or the log step
number — not your judgement of it. If you cannot verify a criterion because you
lack access, say so: an unverified claim reported as verified is the one thing
this skill must never produce.

**Record what you produced.** After collecting artifacts:

```bash
( cd 03-artifacts && { for f in *; do [ -f "$f" ] && sha256sum "$f"; done; } \
    > MANIFEST.txt )
```

`sha256sum` is GNU; on macOS use `shasum -a 256`. The manifest is what lets a
reviewer tell the artifact you produced from a later rebuild.

## Report back — the return path

`05-report.md`, written last, in the requester's language of facts:

```text
Task: <one line — what was asked>
Result: DONE | PARTIAL | BLOCKED
Ran: <n> steps; <start> → <end> (<duration>); agent <name> on <pi version>
Done-check: <criterion> → <met|not met> — step <nn> / file:line>
Deviations: <none | what changed, why, and who must approve>
Observations: <none | the notable ones, one line each>
Interrupted: <none | when, where, and what the record shows>
Evidence: <run directory path> (01-commands.log, artifacts MANIFEST.txt)
          (+ the 3 excerpts that change the decision)
Not attempted / not verified: <and why>
Follow-ups: <ticket ids | none>
```

`PARTIAL` and `BLOCKED` are respectable; a fake `DONE` is not. Point at the run
directory; inline only what changes the decision.

## When it failed — turn the record into a ticket

A failure or unmet done-criterion is already most of a ticket — file it
(`write-ticket`) with:

- the **exact command** and the **exact output around the first divergence** —
  not the last line of the log;
- the environment: agent + `pi --version`, image/digest, tool versions (the
  captured `00-env.txt`);
- expected vs actual, one sentence each;
- a **minimal reproduction** derived from the record, not guessed;
- what you did **not** try, so the author does not repeat it;
- the run directory as Evidence.

One ticket per distinct defect. Do not close it yourself: the author fixes, you
re-run and confirm.

## Boundaries with the neighbouring skills

| Skill | Different because |
|---|---|
| `run-live-tests` | adversarial: maps risk, measures coverage, hunts hidden defects. `run-task` executes one mandate and reports |
| `prompt-agent` | composes the order you received; `run-task` is the receiving side |
| `write-ticket` | the shape a failure leaves in; `run-task` decides *when* one is warranted |
| `review-dialog` | the reviewer's round report to a PR author. `run-task` reports to a *requester*, so the shape stays here — one audience, one format |

Suspicious but outside the mandate: **record it, file a ticket if it matters** —
never pivot into a test campaign; offer one as a new order.

## Non-negotiables

- **Never invent or reorder the mandated steps**; deviate loudly, not quietly.
- **Never run a destructive step without a recorded backup.**
- **Never run a step without a timeout.**
- **Never put the run directory inside the target repository.**
- **Never lose raw output** — no truncating pipes, no merged streams where order
  matters, no `rm` of the run directory before the report is sent.
- **Never write a secret into the run directory.**
- **Never report DONE without the end-state check**, nor an unverified
  criterion as verified.
- **Never fix and call it done** — record, report, escalate; the author owns the
  fix.
- **Never re-run to make a red result green.**

## Quick reference

```text
Restate mandate → pre-flight (what/done/constraints/budget/isolation/reversibility)
→ run dir in YOUR workspace → per step: timeout + run-step.sh + classify
  (deviation stops, failure stops unless independent+useful, observation proceeds)
→ verify end state AS A RECORDED STEP, quote the evidence line, manifest artifacts
→ 05-report.md (DONE | PARTIAL | BLOCKED) → ticket if failed
Capture before interpreting. Same command, not a paraphrase.
Long task → detached + poll. Irreversible step → approval in 00-mandate.md, or no run.
```

## Depends on

- `write-ticket`

`write-ticket` supplies the shape a failure leaves in (skeleton, identity line,
reproduction as Evidence) — without it a failed run has a record but nowhere to
put it, and the requester gets prose instead of a ticket.

## Used by

- *(none)*
