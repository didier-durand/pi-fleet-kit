---
name: run-live-tests
description: >
  How a testing agent runs a verification campaign: map the risk, measure
  coverage, target the uncovered branches and error paths, exercise the
  system live (restarts, concurrency, resource limits, injected failures),
  and report every defect as a reproducible ticket. Use when asked to test
  a change, a branch, a PR or a whole service; to raise coverage; to hunt
  flaky or unfixed issues; to reproduce a reported bug; or when the user
  says "test this", "verify the PR", "run the test campaign", "find what
  breaks".
---

# Run live tests

Skill version: 1.4.0 (semver — matches tag skill-run-live-tests-1.4.0)
Author: Didier Durand
Date: 2026-12-14

A test that confirms the happy path proves the author already ran it. The
job is to find **what is broken before a user does**, and to prove it in a
form someone else can act on. Coverage is a map of where you have not
looked — not a score to report.

## Pre-flight

| Check | How | If failing |
|---|---|---|
| Target identified | the PR/commit/branch, or the service + version under test | **Stop.** "Test the system" is not a target — ask |
| Own workspace | work in your own clone; never in the author's tree | clone it: `git clone <url> <dir> && cd <dir> && git switch <branch>` |
| Baseline green | the existing suite passes BEFORE you change anything | a red baseline is **finding #1** — report it, then test around it |
| Tooling present | `.venv` + `pytest` (+ `pytest-cov`, `mypy`, `pylint` per best-practices-python) | create it; never test against system Python |
| Runtime reachable | the live system starts (`docker run`, `make run`, …) and its logs/traces are visible — note that `docker compose` is refused in DinD | if it does not start, that IS the finding — capture the failure |
| Isolation | your own containers/ports/dirs; no shared state with other agents | pick distinct ports and a scratch dir; never touch another agent's workspace |

## Phase 1 — Map the risk before writing a test

Read, in this order: the diff, the spec/plan it implements, the existing
tests, then the code paths the diff touches.

Write down the **risk list** — the places where a defect would hurt and
where authors are least likely to have tested:

- **one-way doors**: migrations, deletions, config flips, published APIs;
- **error paths**: every `except`, every `if not ok`, every timeout;
- **boundaries**: empty, one, maximum, one-past-maximum, unicode, huge;
- **state**: persistence across restart, partial writes, re-entrancy;
- **concurrency**: two writers, two requests, a restart mid-operation;
- **resources**: disk full, memory cap, connection exhaustion, slow
  dependency;
- **configuration**: missing env var, wrong value, defaults;
- **auth**: unauthenticated, expired, wrong scope, wrong tenant.

That list drives the campaign. A campaign without a risk list is a random
walk through the codebase.

## Phase 2 — Measure, then aim

```bash
uv run pytest --cov=<pkg> --cov-branch --cov-report=term-missing
```

- **Branch coverage, not line coverage.** A line can execute without its
  `else` ever running; `--cov-branch` names the branch that never fired.
- **List the uncovered branches and the untested error paths** — that is
  the backlog, in the risk order from Phase 1.
- **Assertion strength**: coverage proves a line *ran*, not that anything
  was *checked*. Where mutation tooling is available (`mutmut`,
  `cosmic-ray`), a surviving mutant is a test that asserts nothing —
  worth more than ten new happy-path tests.
- Record the **before number**; you will report the delta, never a bare
  percentage.

## Phase 3 — Close gaps with tests that can fail

For each uncovered branch, in risk order:

1. Write the test **by behavior**, named for the rule it protects
   (`test_rejects_expired_token`), not the function it calls.
2. **Assert something observable**: return value, exit code, log line,
   side effect. A test with no assertion is a smoke test pretending.
3. **Make it fail first**: run it against the unfixed code. A new test
   that passes immediately is either redundant or wrong.
4. **Deterministic**: no wall clock, no network, no ambient env — inject
   them. A test that needs a fixed clock gets a fixed clock injected.
5. **One reason to fail**: a test asserting five things tells you nothing
   when it breaks.

## Containers run in YOUR daemon (DinD)

The testing agents are wired to a **private Docker daemon** for their team
(`DOCKER_HOST=tcp://pi-dind-<team>:2375`, `PI_DIND=1`), not to the host's. What
that means when you run `docker …`:

- **You are not on the host daemon.** `docker ps` shows only what your team's
  daemon runs; the fleet's own containers are invisible — and unreachable.
- **Names are prefixed for you.** A shim in the image injects `pi-<agent>-` into
  build tags, container names and compose projects, so two agents on one daemon
  cannot collide. Type the plain name; the guard prefixes it.
- **Existing objects are yours only.** `rm`, `exec`, `logs`, `stop`, `restart`
  and `inspect` accept only `pi-<agent>-*`: a peer's container is refused, even
  inside your team. That is deliberate — you cannot read another agent's
  mounted workspace through its container.
- **Paths are the daemon's.** `-v /pi-agents/<agent>:/src` — the daemon sees
  `/pi-agents`, not your `/workspace`. A bind source must be **your own**
  workspace: a peer's path (or a `..` that walks to it) is refused.
- **Named volumes are prefixed** `pi-<agent>-` for you, because volume names
  are daemon-global: `-v data:/x` becomes your own `pi-<agent>-data`. Anonymous
  volumes (`-v /x`) are fine. Bind sources must be your own workspace.
- **`docker compose` is not available** through the guard yet — it refuses the
  verb, because a compose file could declare privileges or host mounts the
  guard cannot check. Start multi-container systems with explicit `run`, or ask
  the operator to bring the stack up.
- **Clean up after a campaign**: `--rm` for one-shot runs, and
  `docker system prune -af` for images you built — the daemon's disk is the
  host's disk.

If a `docker` call refuses with `this agent is not wired to a daemon`, that is
the truth about your container, not a fault: report it, do not look for a
socket.

## Phase 4 — Exercise the system live

Unit tests cover branches; the live run covers **integration and
operations** — where most unfixed issues actually live:

- **End-to-end flows** on the real stack, not just the unit seams.
- **Restart and idempotency**: run the operation, kill the process
  mid-way, restart, re-run. Duplicates? Lost work? Partial state?
- **Concurrency**: two clients at once; a second run before the first
  finishes; a lock held across a restart.
- **Failure injection**: stop the dependency, give a wrong credential,
  send malformed input, fill the disk, add latency. The system must fail
  **loudly and safely**, not silently or partially.
- **Resource and leak checks**: repeated runs growing memory, file
  descriptors, temp files, spans, maildirs.
- **Observability is evidence**: capture the OTLP/Jaeger trace, the
  logs, the exit codes. A finding with a trace is actionable; a finding
  with a feeling is not.

## Capturing evidence: complete, bounded, never through `tee`

Every test run's output is evidence for a defect report, so capture the **whole**
stream of every command to a file — and capture it by **redirect**, not with
`tee`. `cmd | tee log` hands you *tee's* exit code instead of the command's,
merges the streams, and keeps writing past `ENOSPC` into a silently partial file;
for a campaign whose whole purpose is to prove something, that is a forged
record. Redirect (`cmd >log 2>err`, or a helper that does), and *watch* with
`tail -f`.

Bound the volume, never the evidence: keep the file, add head/tail extracts, and
record `wc -c` + `sha256sum` when it is large. And read the log like an
investigator — `grep -n -m5`, `tail -n 100`, `sed -n 'a,bp'` — not with `cat`: a
2 GB dump into the context costs you the window you need to analyse it. This
skill must stand alone: never point at another skill's reference file, because
the agent carrying you may not mount that skill (the testers do not carry
`run-task`).

## Capturing a container's log: chronology is not free

A measured trap, worth knowing before you write a gate:

```bash
docker run --rm alpine sh -c 'echo out 1; echo err 1 >&2; …' > log 2>&1   # ✗ NOT chronological
```

Without a TTY, `docker run` carries stdout and stderr as **two multiplexed
streams** (each frame has an 8-byte header), and the client demultiplexes them
back into separate file descriptors. A client-side `2>&1` then concatenates two
streams that were reordered by that demultiplexing — so a failure line can sit
far from the line that caused it. Measured: `err 1..8` arrived as a block before
any `out` line, and the group order varied between runs.

Two fixes, both measured stable:

```bash
docker run -t …                        # a pty: one raw stream, true order (needs a TTY-capable context)
docker run … sh -c '<cmd> 2>&1'        # merge INSIDE the container: single stream leaves it  ← preferred for logs
```

The same applies to `docker compose run`: `-T` (no pty) means the same
demultiplexing. Our own fleet test uses `compose run -T … 2>&1 | tail -N` for
**diagnostics only** — its assertions read session files and OTLP spans, never
the interleaved log — which is the right split: never assert on a stream whose
order is not guaranteed.

**Rule**: a gate whose evidence is a container's log must merge inside the
container (or run with a pty); a gate that only *shows* the log for a human may
accept the client-side `2>&1`, and must not parse it.

## Phase 5 — Reproduce, then report

Every defect gets, before anything else, a **minimal reproduction**:
exact commands, inputs, versions, expected vs actual, and the evidence
(log excerpt, trace, stack). If you cannot reproduce it twice, it is an
observation — say so and keep digging.

- **One ticket per distinct defect**, filed with `write-ticket` (its
  skeleton, its Author line, severity, the reproduction as Evidence).
- **Report, do not fix.** You are the independent check: fixing what you
  found collapses the separation that makes the finding trustworthy. The
  author fixes; you re-test.
- **Flaky is a defect**, not noise: file it with the run-to-run evidence.
  Never "retry until green" — that deletes the signal.

## The campaign report

```text
Target: <repo>#<PR|branch> @ <sha>
Baseline: <pass/fail counts before>
Coverage: <pkg> lines A% → B%, branches C% → D% (uncovered after: <list>)
Live exercise: <flows run · restarts · concurrency · injections>
Findings: <n> filed — <id, severity, one-line each>
Not covered, and why: <area — reason (no environment, out of scope, blocked)>
Verdict: <sound | issues filed | blocked>
```

The "not covered, and why" line is mandatory: an unreported gap is worse
than a known one, because the next reader assumes coverage means
completeness.

## Non-negotiables

- **Never weaken a test to make it pass** — no skipped asserts, no
  relaxed matchers, no deleted cases. A red test is a finding.
- **Never report a coverage number without the command that produced it.**
- **Never test against shared state** — your own workspace, ports, dirs.
- **Never put secrets or real credentials in fixtures**; use stubs and
  say so.
- **A check that cannot distinguish "no" from "cannot check" must emit
  neither.** Three outcomes, never two: *pass*, *fail*, *unknown* — and
  `unknown` is never reported as `pass`. Four instances of this class surfaced in
  one fleet task: an exec path with no container exit code (the verdict became a
  guess), a policy file that could not be read reported as "grant revoked", a
  volume probe returning `rc=0` with an empty listing while the real data sat in
  another namespace, and a findings total never cross-checked against the JSON it
  summarised. Each looked like success. When you write a check, ask what it prints
  when it *cannot* run — if the answer is the same as when it passes, the check is
  decoration.
- **Never close your own findings** — the author closes after fixing; you
  verify the fix and say whether it holds.

## Quick reference

```text
Map risk → measure branch coverage → target uncovered/error paths →
make each new test FAIL first → exercise live (restart, concurrency,
injection, leaks) → minimal repro → one ticket per defect → report-only
Coverage: branches, before→after, with the command
Flaky = defect. No assertion = no test. Not covered = say so.
```

## Depends on

- `best-practices-python`
- `write-ticket`

`best-practices-python` supplies the runner, the coverage floor and the
deterministic-test rules the campaign relies on; `write-ticket` supplies
the shape every finding leaves the campaign in (skeleton, Author line,
reproduction as Evidence).

## Used by

- *(none)*
