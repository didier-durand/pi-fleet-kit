---
name: run-task
description: >
  How an agent carries out an assigned task end to end — a work order, a
  migration, a deployment step, a data job, a scripted procedure — while
  recording enough evidence to prove what happened and to file a ticket if
  it did not work. Faithful execution plus maximum observation, not
  adversarial testing. Use when asked to run or execute a task, to carry
  out a work order, to apply a procedure, to run a job or a command
  sequence "as specified", to complete an operation and report back, or
  when an order arrives over the mailbox with a Deliverable to produce.
---

# Run a task

Skill version: 1.0.0 (semver — matches tag skill-run-task-1.0.0)
Author: Didier Durand
Date: 2026-12-23

Running a task is not the same as succeeding at it, and neither is the same
as being able to **prove** what happened. The deliverable of this skill is
the result **plus the observation record that justifies it** — because the
moment something goes wrong, that record is the difference between a
ticket somebody can act on and "it did not work".

Do not hunt for defects (that is `run-live-tests`): execute the mandate
faithfully, watch everything, and report. Two different jobs, two
different postures.

## Pre-flight — the mandate must be complete before you run anything

| Check | How | If missing |
|---|---|---|
| **What** | the steps or the command sequence, verbatim | **Stop and ask** the requester. Never invent steps to fill a gap in an order |
| **Done** | the observable end state: which artifact, which exit code, which row, which URL | ask for it; "run it" without a done condition cannot be reported on |
| **Constraints** | environment, versions, credentials source, what must not be touched, time/cost budget | infer only what the environment forces, and **record the inference** |
| **Isolation** | your own workspace, ports, containers, output dir | use yours; never another agent's tree or a shared directory |
| **Reversibility** | does this destroy or overwrite anything? | snapshot or export first (`cp -a`, `git stash`, `pg_dump`, `docker commit`), and say where the backup lives |
| **Reporting path** | who asked, and where the report goes (reply over the mailbox, a PR comment, a ticket) | the order's sender is the default recipient |

Restate the mandate in one paragraph **before** running it, and keep it in the
run directory as `00-mandate.md`: what you were asked, done-criteria,
constraints, your inferences. If your restatement contradicts the order, you
have found the cheapest possible failure — one message, zero damage.

## The run directory — capture first, interpret later

Create one directory per run, before the first command:

```text
runs/YYYY-MM-DD-<task-slug>/
├── 00-mandate.md        # what was asked, done-criteria, inferences
├── 01-commands.log      # every command, verbatim, with timestamps
├── 02-output/           # raw stdout and stderr per step, unmodified
├── 03-artifacts/        # produced files, samples, screenshots, DB dumps
├── 04-observations.md   # what you noticed, in the order you noticed it
└── 05-report.md         # the report you send back (last file written)
```

Rules that make the record usable by someone else:

- **Copy commands, never retype them.** Retyping loses the flag that mattered.
- **Keep the streams apart.** `cmd >out 2>err` captures both and preserves
  order per stream; `cmd 2>&1` merges them and destroys chronology. Neither
  is optional: save raw, filter on a copy.
- **Never let a pipe eat the evidence.** `cmd | head` truncates silently and
  the exit code you see is `head`'s. Capture to a file, then read the file.
- **Record the environment that could change the result**: agent name and
  version (`pi --version`, read fresh), image and digest, tool versions,
  host/container, working directory, env vars that matter (names, not values
  of secrets).
- **Redact secrets at capture time**, not later: never write a token, key or
  password into the run directory. If a command prints one, mask it in the
  copy you keep and note that you did.

`01-commands.log` is append-only. One entry per step: timestamp, purpose,
exact command, exit code, where the output went. That file alone answers most
of the questions a reviewer will ask.

## Execute — step by step, with stop conditions

Run the mandated steps **in order**, one at a time, each one recorded before
the next starts. A step is not finished until its output is saved and its
exit code written down.

Classify every surprise the moment it appears — the classification decides
what you do next:

| Kind | Example | Action |
|---|---|---|
| **Deviation** | the order assumes X that is not true here | **Stop.** A deviation means the mandate does not apply; report and ask. Do not "adapt" silently |
| **Failure** | a step errors, an artifact is wrong, the system says no | **Stop by default.** Record everything, then decide: continue only if the remaining steps are independent and still meaningful |
| **Observation** | slower than expected, a warning, an odd-but-harmless value | **Continue**, and write it in `04-observations.md` with a timestamp |

Do not quietly route around a failure. "It worked after I changed the flag"
is not the mandated task — it is a different task, and the requester needs
to know which one ran. If a workaround is obviously required to reach the
done state, apply it **only after recording the failure**, and list it as a
deviation in the report.

**Re-runs**: rerunning is legitimate to confirm a result; it is not legitimate
to make a red result green. Keep both runs (`02-output/step-3.run1`,
`.run2`) and report the difference. A result that only appears on the second
run is a finding, not a success.

**Ordering traps** (they cost hours when they bite): without a TTY, `docker
run` multiplexes stdout/stderr and the client demultiplexes them, so a
client-side `2>&1` is not chronological — use `-t`, or merge inside the
container (`sh -c '<cmd> 2>&1'`). Same for any buffered tool: if order
matters to your conclusions, do not infer it from a merged stream.

## Verify the end state — exit code zero is not "done"

Check the done-criteria against the world, not against your hope:

- the artifact exists **and opens/parses** (a 0-byte file is not a result);
- the row/record the task was supposed to produce is there, with plausible
  values;
- the service answers (a `curl` that succeeds is not a health check — read
  the body);
- the side effects happened where they were supposed to, and nowhere else;
- nothing that should have stayed untouched was touched (`git status`,
  checksums, row counts).

If you cannot verify a done-criterion because you have no access, say so
explicitly in the report — an unverified claim reported as verified is the
one thing this skill must never produce.

## Report back — the return path

`05-report.md`, written last, in the requester's language of facts:

```text
Task: <one line — what was asked>
Result: DONE | PARTIAL | BLOCKED
Ran: <n> steps; <start> → <end> (<duration>); agent <name> on <version>
Done-check: <criterion> → <met | not met, evidence pointer>
Deviations: <none | what changed and why, and who must approve it>
Observations: <none | the notable ones, one line each>
Evidence: <run directory path or attachment> (+ the 3 most useful excerpts inline)
Not attempted / not verified: <and why>
Follow-ups: <ticket ids | none>
```

`PARTIAL` and `BLOCKED` are respectable outcomes; a fake `DONE` is not. The
report carries the **path** to the run directory so the reviewer can go
deeper; inline only what changes the decision.

## When it failed — turn the record into a ticket

If any step failed or a done-criterion is unmet, the observation record is
already most of a ticket. File it (`write-ticket`) with:

- the **exact command** and the **exact output** (the first divergence, not
  the last line of the log);
- the environment: agent + `pi --version`, image/digest, tool versions;
- what was expected vs what happened, in one sentence each;
- a **minimal reproduction**: the shortest sequence that still fails, which
  you derived from the record — not a guess;
- what you did **not** try, so the author does not repeat it;
- a pointer to the run directory as Evidence.

One ticket per distinct defect. Do not close it yourself: the author fixes,
you re-run and confirm.

## Boundaries with the neighbouring skills

| Skill | Different because |
|---|---|
| `run-live-tests` | adversarial: maps risk, measures coverage, hunts hidden defects. `run-task` executes one mandate and reports |
| `prompt-agent` | composes the order you received; `run-task` is the receiving side |
| `write-ticket` | the shape a failure leaves in; `run-task` decides *when* one is warranted |

If, while running, you notice something suspicious that is outside the
mandate: **record it as an observation and file a ticket if it matters** — do
not pivot into a test campaign. The campaign is a different order; offer it as
a follow-up.

## Non-negotiables

- **Never invent or reorder the mandated steps.** Deviate loudly, not quietly.
- **Never run a destructive step without a recorded backup.**
- **Never lose raw output** — no truncating pipes, no merged streams where
  order matters, no `rm` of the run directory before the report is sent.
- **Never write a secret into the run directory.**
- **Never report DONE without the end-state check**, and never report a
  criterion you could not verify as verified.
- **Never fix and call it done** — record, report, escalate; the author owns
  the fix.
- **Never re-run to make a red result green.**

## Quick reference

```text
Restate mandate → pre-flight (what/done/constraints/isolation/reversibility)
→ run dir (mandate, commands.log, raw output, artifacts, observations)
→ execute one step at a time, classify deviation/failure/observation
→ verify end state against done-criteria → 05-report.md → ticket if failed
Capture before interpreting. Same command, not a paraphrase.
DONE | PARTIAL | BLOCKED — never a fake DONE.
```

## Depends on

- `write-ticket`

`write-ticket` supplies the shape a failure leaves in (skeleton, identity
line, reproduction as Evidence) — without it a failed run has an observation
record but nowhere to put it, and the requester gets prose instead of a ticket.

## Used by

- *(none)*
