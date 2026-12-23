---
name: run-task
description: >
  How an agent carries out an assigned task end to end — a work order, a
  migration, a deploy step, a backfill, a data job, a scripted procedure —
  recording enough evidence to prove what happened, filing a ticket if it did
  not work, and handing the deliverables over as one archive. Faithful
  execution, not adversarial testing. Use when asked to run or execute a task,
  to carry out or apply a work order, to run a job, migration or command
  sequence "as specified", to run something end to end and report back, to
  re-run after a failure, or when an order arrives with a Deliverable to
  produce.
---

# Run a task

Skill version: 1.5.0 (semver — matches tag skill-run-task-1.5.0)
Author: Didier Durand
Date: 2026-12-23

Running a task is not the same as succeeding at it, and neither is the same as
**proving** what happened: the deliverable is the result **plus the record that
justifies it**. When something goes wrong, that record is the difference between
a ticket somebody can act on and "it did not work". Do not hunt for defects (that
is `run-live-tests`): execute the mandate, watch everything, report.

## Pre-flight — the mandate must be complete before you run anything

| Check | How | If missing |
|---|---|---|
| **What** | the steps or the command sequence, verbatim | **Stop and ask** the requester. Never invent steps to fill a gap in an order |
| **Done** | the observable end state: which artifact, which exit code, which row, which URL | ask for it; "run it" without a done condition cannot be reported on |
| **Constraints** | environment, versions, credentials source, what must not be touched, deadline/cost ceiling | infer only what the environment forces and **record the inference**; turn a deadline into a per-step timeout, and on exceeding it report `PARTIAL` with what remains |
| **Isolation** | your own workspace, ports, containers, output dir | use yours; never another agent's tree or a shared directory |
| **Reversibility** | does this destroy or overwrite anything? | snapshot or export first (`cp -a`, `git stash`, `pg_dump`), and say in the run dir where the backup lives |
| **Reporting path** | who asked, and where the report goes (reply over the mailbox, a PR comment, a ticket) | the order's sender is the default recipient |

Restate the mandate in one paragraph **before** running it, in
`00-mandate.md`. If your restatement contradicts the order you have found the
cheapest possible failure — one message, zero damage.

## The run directory — capture first, interpret later

Create it **in your own workspace** — never inside the target repository, where a
run directory becomes noise in the author's PR — before the first command:

```text
<your-workspace>/runs/YYYY-MM-DD-<task-slug>/
├── 00-mandate.md        # what was asked, done-criteria, inferences, backups
├── 01-commands.log      # append-only: time, step, exit, duration, bytes, command
├── 02-output/           # raw stdout and stderr per step, 00-env.txt, unmodified
├── 03-artifacts/        # THE DELIVERABLES + evidence samples + MANIFEST.txt
├── 04-observations.md   # what you noticed, in the order you noticed it
├── 05-report.md         # the report you send back (last file written)
└── 06-bundle/           # <slug>-<date>.tar.gz + .sha256 — the hand-off
```

**Let the helper write the record.** `scripts/run-step.sh` wraps one command and
does the boring part identically every time:

```bash
PI_RUN_DIR=$RUN scripts/run-step.sh migrate-users -- uv run migrate --users
PI_RUN_DIR=$RUN scripts/run-step.sh --step 07 verify-rows -- psql -c 'select count(*)…'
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

Capture **every step's complete streams**: the decisive line is usually mid-log,
and a failed destructive task cannot be re-run to get it. But **redirect, never
`tee`** — `tee` hands you its own exit code instead of the command's, merges the
streams and keeps writing past `ENOSPC` into a silently partial file. Watch with
`tail -f 02-output/03-step.out` instead.

Two limits protect the run rather than the record: volume is bounded while
evidence is not (keep the whole file, *add* head/tail extracts, say what was
cut), and never `cat` a large log into the context you need to diagnose it. The
traps, the extract commands and the telemetry net are in
`references/capture.md`.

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

Classify every surprise the moment it appears — the class decides what you do:

| Kind | Example | Action |
|---|---|---|
| **Deviation** | the order assumes X that is not true here | **Stop.** The mandate does not apply; report and ask. Never "adapt" silently |
| **Failure** | a step errors, an artifact is wrong, the system says no | **Stop by default.** Continue only if (a) the rest do not depend on the failed step **and** (b) finishing them still yields something usable |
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

**Re-runs** confirm a result, never make a red one green: keep both
(`02-output/03-step.run1`, `.run2`) and report the difference — a result that
appears only the second time is a finding.

**Long tasks** (minutes to hours): start them detached and poll — never hold a
session hostage to a `sleep`:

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

**Parallel steps** only when independent, one output file per step, and you number
them yourself (`run-step.sh --step NN`): a cross-process allocator cannot be
trusted to hand out numbers, and the caller is the only one that knows its order.

**Ordering traps**: without a TTY, `docker run` multiplexes stdout/stderr and the
client demultiplexes them, so a client-side `2>&1` is not chronological — use
`-t`, or merge inside the container (`sh -c '<cmd> 2>&1'`). If order matters to
your conclusion, never infer it from a merged stream.

## Deliverables — one place, one archive

Everything the requester asked for goes into **`03-artifacts/`**, named the way
they asked (no shape named? ask before producing one). `02-output/` is the
*proof of how* it was made — the two never mix: whoever opens the deliverable
directory must see what they asked for, not a log dump beside it. Hand it over as
**one archive**, never a list of paths that forces them to reconstruct your run:

```bash
PI_RUN_DIR=$RUN scripts/bundle.sh migrate-users
# → 06-bundle/migrate-users-2026-12-23.tar.gz + .sha256 (report and extracts inside)
```

It requires the report, excludes raw logs, withholds credential-shaped files
loudly, and replaces rather than duplicates. Deliver **by path**
(`/exchange/<agent>/`) and cite size + sha256; never inline the content. Reasons
and the "the deliverable is a PR, not a file" case: `references/bundle.md`.

## Verify the end state — exit code zero is not "done"

Check the done-criteria against the world:

- the artifact exists **and opens/parses** (a 0-byte file is not a result), and
  the row/record is there with plausible values;
- the service answers — the body was read, not just the status;
- the side effects happened where they were meant to, and nowhere else — nothing
  that should have stayed untouched was (`git status`, checksums, row counts).

**Run the verification as a step, not as prose** (`scripts/run-step.sh
verify-<what> -- …`): the evidence lands in `01-commands.log`, and a done-check
the reviewer cannot re-execute is an opinion.

Quote the **evidence line** for each criterion — `file:line`, or the log step
number — not your judgement of it. If you cannot verify a criterion because you
lack access, say so: an unverified claim reported as verified is the one thing
this skill must never produce.

**Manifest what you produced** (`03-artifacts/MANIFEST.txt`, checksums) so a
reviewer can tell your artifact from a later rebuild — the command is in
`references/bundle.md`.

## Report back — the return path

`05-report.md` is the return path, written last and in the requester's language
of facts — copy the shape from `templates/report.md` rather than inventing one:

`Result:` takes `DONE`, `PARTIAL` or `BLOCKED` — never a fake `DONE`; `Done-check:`
quotes evidence (step number, `file:line`), not judgement; `Not attempted / not
verified` states the gap the next reader would assume covered; `Bundle` /
`Not delivered` record the hand-off and what was withheld; `Follow-ups` point at
the tickets.

## When it failed — turn the record into a ticket

A failure or unmet done-criterion is already most of a ticket — file it
(`write-ticket`) with: the exact command and the output **around the first
divergence** (not the last line of the log); the environment from `00-env.txt`;
expected vs actual, one sentence each; a **minimal reproduction derived from the
record**, not guessed; what you did **not** try; and the run directory as
Evidence. One ticket per distinct defect — and never close your own: the author
fixes, you re-run and confirm.

## Boundaries with the neighbouring skills

| Skill | Different because |
|---|---|
| `run-live-tests` | adversarial — maps risk and hunts hidden defects; `run-task` executes one mandate |
| `prompt-agent` | composes the order; `run-task` is its receiving side |
| `write-ticket` | the shape a failure leaves in; `run-task` decides *when* one is warranted |

The report shape stays here rather than in `review-dialog`: the audience is a
**requester**, not a PR author — one audience, one format.

Suspicious but outside the mandate: **record it, file a ticket if it matters** —
never pivot into a test campaign; offer one as a new order.

## Non-negotiables

- **Never invent or reorder the mandated steps** — deviate loudly, not quietly;
  never run a destructive step without a recorded backup, nor any step without a
  timeout.
- **Never put the run directory inside the target repository**, and never hand
  over a scattered list of files: one place, one archive, report inside.
- **Never lose raw output** (no truncating pipes, no merged streams where order
  matters, no `rm` before the report is sent) and **never write a secret** into
  the run directory.
- **Never report DONE without the end-state check**, nor an unverified criterion
  as verified — and never re-run to make a red result green.
- **Never fix and call it done** — record, report, escalate; the author owns the
  fix.

## Quick reference

```text
Restate mandate → pre-flight (what/done/constraints/budget/isolation/reversibility)
→ run dir in YOUR workspace → per step: timeout + run-step.sh + classify
  (deviation stops, failure stops unless independent+useful, observation proceeds)
→ verify end state AS A RECORDED STEP, quote the evidence line, manifest artifacts
→ 05-report.md (DONE | PARTIAL | BLOCKED) → bundle.sh (one archive) → ticket if failed
Capture before interpreting. Same command, not a paraphrase. Long task → detached
+ poll. Irreversible step → approval in 00-mandate.md, or no run.
```

## Depends on

- `write-ticket`

`write-ticket` supplies the shape a failure leaves in (skeleton, identity line,
reproduction as Evidence) — without it a failed run has a record but nowhere to
put it, and the requester gets prose instead of a ticket.

## Used by

- *(none)*
