# Capture policy — complete, bounded, and not via `tee`

Loaded from `SKILL.md` §*Capture in full*. The rule is one line: **capture every
step's complete streams by redirect; watch with `tail -f`; never record through a
pipe.** This file holds the reasons, so they are available when the choice is
contested — and not paid for on every run.

## Why `cmd | tee log` is the wrong instrument for a record

| Trap | Why it bites |
|---|---|
| `$?` becomes **tee's** status | the command's exit code is *the* evidence for a step; `set -o pipefail` gives the rightmost failure, not the command's |
| `cmd 2>&1 \| tee log` merges streams | chronology is destroyed at capture time for buffered or multiplexed tools — measured in this fleet: `docker run` without a `-t` frames stdout and stderr and the client demultiplexes them, so a client-side merge is not chronological |
| `tee` keeps writing past `ENOSPC` | you get a silently **partial** record; a redirect fails at the command, where the failure belongs |
| no bound | a runaway command fills the disk and breaks the task it was recording |

`tee` is for a **human watching a long job**, not for the record. If you use it:

```bash
set -o pipefail                      # at least surface a failure
cmd 2> >(tee step.err >&2) > >(tee step.out)   # keep the streams apart
# and never take the exit code from the pipeline — read it in the step wrapper
```

## Volume is bounded, evidence is not

Keep the whole file on disk. When a stream is large, *add* extracts rather than
replacing it:

```bash
wc -c  02-output/03-build.out            # how big it really was
sha256sum 02-output/03-build.out         # shasum -a 256 on macOS
head -c 2M 02-output/03-build.out >02-output/03-build.head
tail -c 2M 02-output/03-build.out >02-output/03-build.tail
```

and say in the report that the head/tail are extracts of a larger file. Silent
truncation is worse than a huge file: it looks complete.

## The record is for the filesystem, not for your context

Never `cat` a large log into the conversation. Read it as an investigator:

```bash
grep -n -m5 -iE 'error|fail|traceback' 02-output/03-build.out   # the divergence
tail -n 100 02-output/03-build.out                              # how it ended
sed -n '4120,4180p' 02-output/03-build.out                      # around a line number
```

Dumping 2 GB into the context burns the window you need to diagnose — maximum
evidence means the *file* is complete, not that the agent reads it all.

## Telemetry is the net, not the record

With `PI_OBS_CAPTURE_TOOL_IO=1` every tool call and result body is captured in
the OTel traces (Jaeger, filter by agent service + `gen_ai.request.model`). That
is the audit trail: it recovers what an agent forgot to record, and it survives
the agent's own process dying.

It is not a substitute for the run record: traces say **what ran**, never *why*,
what was expected, or what "done" was. A run directory is the only place those
live.
