---
name: use-strix
description: >
  Run Strix (the open-source AI pentest agent, usestrix/strix) from an agent
  without ever blocking on it: launch a scan detached in its own Docker
  sandbox with output going to a log, poll its run directory for progress, and
  export the finished run's results into the agent's own workspace. Use when
  asked to run a security scan, a pentest or a vulnerability assessment with
  Strix, to check on or collect a Strix run that is already in flight, or when
  the user says "scan this with strix", "pentest this app", "is the strix run
  done", "export the strix findings".
---

# Using Strix

Skill version: 1.0.0 (semver — matches tag skill-use-strix-1.0.0)
Author: Didier Durand
Date: 2026-12-21
Reference: <https://docs.strix.ai/usage/cli> · <https://github.com/usestrix/strix>

Strix runs an LLM-driven pentest inside a **Docker sandbox container**. It is
long-running (minutes to hours), it streams a progress panel or TUI, and it
writes every result to disk *as it runs*. Those three facts dictate the shape of
this skill:

> **launch detached → poll the run directory → export at the end.**
> Never run Strix in the foreground. Never `tail -f` its output.

## Pre-flight

| Check | Command | If it fails |
|---|---|---|
| Strix installed | `command -v strix` | `curl -sSL https://strix.ai/install \| bash`, or `uv tool install strix-agent`, or `pipx install strix-agent` — stop until `strix --version` works |
| Docker reachable | `docker info >/dev/null` | start the daemon and stop: there is no scan without a sandbox |
| LLM configured | `[ -n "$STRIX_LLM" ] && [ -n "$LLM_API_KEY" ]` | set both (`STRIX_LLM` is required even when sub-agents are routed elsewhere); `LLM_API_BASE` for a gateway |
| Sandbox image pullable | `docker image inspect "$STRIX_IMAGE"` (when set) | pull it once. The default tag moves per release (`ghcr.io/usestrix/strix-sandbox:<version>`): read it from `STRIX_IMAGE` or the release notes, never hard-code it |
| Target reachable **from a container** | `docker run --rm curlimages/curl -sS -o /dev/null -w '%{http_code}' <target>` | the sandbox is a container, not your shell — `localhost` inside it is the sandbox. Use `host.docker.internal` (Docker Desktop) or `STRIX_DOCKER_SANDBOX_NETWORK=<net>` |
| Budget cap chosen | `--max-budget <USD>` | always pass one: a capped scan stops cleanly with status `stopped`, which is a completed run, not a failure |

Never put credentials in argv — use `--instruction-file` (mode 0600) or the
environment; argv is world-readable in `ps`.

## The run directory is the source of truth

Every run writes into `./strix_runs/<run-name>/`, **relative to the working
directory Strix was started in**:

```
strix_runs/<run-name>/
  run.json               status, start_time, end_time, targets_info   ← poll this
  vulnerabilities.json   findings, written as they are confirmed       ← count this
  vulnerabilities.csv
  findings.sarif         SARIF 2.1.0
  events.jsonl           telemetry, appended continuously              ← tail this (not -f)
  <finding>/…            one Markdown file per finding, as it lands
  .state/                agent topology; its presence marks the run resumable
```

**Run names are generated on current `main`** — there is no `--run-name` flag
(`run_name = args.resume or generate_run_name(...)`; `--resume [RUN_NAME]` only
*continues* a run). Check the build before relying on that:

```bash
strix --help | grep -q -- --run-name && echo "this build can pin the name"
```

Either way, do not guess: discover the run by the newest `run.json` mtime,
exactly as Strix's own `list_run_summaries()` does.

```bash
newest_run() {                      # newest run dir under a chosen run root
  for d in $(ls -1dt "$1"/strix_runs/*/ 2>/dev/null); do
    [ -f "$d/run.json" ] && { printf '%s\n' "${d%/}"; return 0; }
  done
  return 1
}
```

## Phase 1 — launch detached (fresh container per run)

One directory per scan, so concurrent runs cannot collide and the run root can
be exported as a unit:

```bash
WS=${WS:-$PWD}                                     # the agent's own workspace
RUN_ROOT="$WS/strix-runs/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$RUN_ROOT" && cd "$RUN_ROOT" || exit 1

cat > instruction.md <<'INSTRUCTION'
Scope: <hosts/paths in scope>. Out of scope: <...>.
Focus: <authz/IDOR/injection/…>. Credentials: <user:pass> (rotating test account).
Do not modify host configuration or data; report only.
INSTRUCTION
chmod 600 instruction.md

nohup strix -n \
  --target "${TARGET:?}" \
  --scan-mode "${SCAN_MODE:-quick}" \
  --max-budget "${MAX_BUDGET_USD:-10}" \
  --max-turns "${MAX_TURNS:-300}" \
  --instruction-file ./instruction.md \
  > strix.log 2>&1 &
echo $! > strix.pid
```

Why each piece:

- **`nohup … &` + `strix.pid`** — the agent gets its prompt back immediately;
  the pid is the only reliable way to tell "running" from "gone".
- **`> strix.log 2>&1`** — the headless progress panel and tracebacks go to a
  file, not into your context. Read it in *slices* when something looks wrong.
- **`-n`** — headless: no TUI, exits on completion. Without a terminal Strix
  switches to headless anyway, but pass `-n` so `--fail-on` is legal and the
  intent is explicit.
- **`--scan-mode quick|standard|deep`** — `quick` for a loop, `standard` for a
  routine sweep, `deep` (the default) for a release gate: 1–4 hours.
- **a fresh container per run is the default** — Strix creates its own sandbox
  from `${STRIX_IMAGE:-…/strix-sandbox:<tag>}`, labels it
  `strix-run-id=<run_id>`, and kills it during cleanup. Do not start Strix in a
  container of your own: the CLI owns that lifecycle.

Confirm the sandbox exists, and that it is *this* run's:

```bash
docker ps --format '{{.ID}}  {{.Image}}  {{.Label "strix-run-id"}}' \
  | grep "${STRIX_IMAGE:-strix-sandbox}" || echo "no sandbox yet (still starting)"
```

Reap only when no Strix process is alive anywhere: a crashed CLI leaves its
sandbox behind (the library itself warns "container may need manual reaping"),
but a live scan owns its container.

```bash
if ! pgrep -x strix >/dev/null 2>&1; then
  for id in $(docker ps -aq --filter "label=strix-run-id"); do docker rm -f "$id"; done
fi
```

## Phase 2 — poll, do not wait

Poll on a bounded schedule and do other work between polls. One poll is cheap
and must never sleep on a stream:

```bash
poll() {                            # poll <run-root>; prints one status line
  run=$(newest_run "$1") || { echo "run: not created yet"; return 0; }
  status=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("status") or "unknown")' "$run/run.json" 2>/dev/null || echo unreadable)
  end=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("end_time") or "")' "$run/run.json" 2>/dev/null || echo "")
  findings=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(len(d) if isinstance(d,list) else 0)' "$run/vulnerabilities.json" 2>/dev/null || echo 0)
  alive=no; pid=$(cat "$1/strix.pid" 2>/dev/null || true)
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && alive=yes
  printf 'run=%s status=%s end=%s findings=%s pid=%s alive=%s\n' \
    "$(basename "$run")" "$status" "${end:-–}" "$findings" "${pid:-–}" "$alive"
}
```

Read progress **without** loading the log into context:

```bash
tail -n 20 "$RUN_ROOT/strix.log"                 # last lines only
wc -l < "$RUN_ROOT"/strix_runs/*/events.jsonl    # growth = progress
ls -1  "$RUN_ROOT"/strix_runs/*/ | wc -l         # finding files appearing
```

`strix view <run-name>` (run from the run root) serves a local dashboard over
the same files — for a human, not for the agent's context.

## Phase 3 — decide it is finished

A run is finished when **the pid is gone**. `run.json` gains `end_time` and a
terminal status at the same moment; trust the pid first, then read the code:

```bash
pid=$(cat "$RUN_ROOT/strix.pid")
if kill -0 "$pid" 2>/dev/null; then echo running
else wait "$pid" 2>/dev/null; echo "exit=$?"      # same shell as the launch only
fi
```

If the launching shell is gone, infer from the record and the log tail:

| Evidence | Meaning |
|---|---|
| `run.json` `status: stopped`, `end_time` set | budget or turn cap reached — a **completed, valid run**, not a failure |
| log ends normally, no `Traceback` | completed |
| pid gone, `end_time` empty, log has `Traceback` | fatal (exit 1): Docker lost, LLM unreachable, bad config |

Exit codes (headless `-n`): `0` = no findings, or none at/above `--fail-on`;
`1` = fatal error before or during the scan; `2` = at least one finding (with
`--fail-on high`, only high/critical — lower ones are still in the reports).
**Interactive mode always exits 0**, one more reason to always pass `-n`.

Guard: if the pid is gone and `run.json` has neither `end_time` nor a
`Traceback`, wait one poll cycle (30 s) and re-read — `run.json` is rewritten at
the end and can lag the process exit by a moment.

## Phase 4 — export the results into your workspace

The run root is scratch; the workspace artefact is the deliverable.

```bash
RUN=$(newest_run "$RUN_ROOT")
DEST="$WS/strix-artifacts/$(basename "$RUN")"
mkdir -p "$DEST"

# the whole run, minus runtime state (agent topology is not a result)
cp -R "$RUN"/. "$DEST"/ && rm -rf "$DEST/.state"

# a compact index for your own later reading
python3 - "$DEST" <<'PY'
import json, pathlib, sys
dest = pathlib.Path(sys.argv[1])
v = dest / "vulnerabilities.json"
data = json.loads(v.read_text()) if v.is_file() else []
rank = {"critical": 0, "high": 1, "medium": 2, "low": 3, "info": 4}
rows = sorted(data, key=lambda f: rank.get(str(f.get("severity", "")).lower(), 9))
out = [f"# Strix findings — {dest.name}", "", f"total: {len(rows)}", "",
       "| sev | title | where |", "|---|---|---|"]
for f in rows:
    where = f.get("endpoint") or f.get("host") or f.get("file") or ""
    out.append(f"| {f.get('severity','?')} | {f.get('title','(untitled)')} | {where} |")
(dest / "SUMMARY.md").write_text("\n".join(out) + "\n")
print(f"exported {len(rows)} findings to {dest}")
PY

# the evidence an agent owes: what ran, where, and how it ended
{
  echo "run_root: $RUN_ROOT"
  echo "run: $(basename "$RUN")"
  echo "exported: $DEST"
  echo "strix: $(strix --version 2>/dev/null || echo unknown)"
  echo "mode: ${SCAN_MODE:-quick}  budget: ${MAX_BUDGET_USD:-10}  turns: ${MAX_TURNS:-300}"
  echo "log_tail:"; tail -n 5 "$RUN_ROOT/strix.log"
} > "$DEST/EVIDENCE.txt"
```

Then confirm and clean up:

```bash
du -sh "$DEST"; ls -1 "$DEST"
pgrep -x strix >/dev/null 2>&1 && echo "a strix process is still alive — do not delete $RUN_ROOT"
docker ps -aq --filter "label=strix-run-id" | wc -l     # expect 0
```

Only after the export and a zero-container check may the run root be deleted
(`rm -rf "$RUN_ROOT"`), and only if it is outside version control.

## Hard rules

1. **Never run `strix` in the foreground, and never `tail -f` its output.** The
   agent stays responsive; the log is evidence you read in slices.
2. **Always pass `--max-budget`** (usually `--max-turns` too). An uncapped run
   is unbounded spend; a capped one ends cleanly with `status: stopped`.
3. **One run root per scan**, with its own `strix.log` and `strix.pid`. Two
   concurrent scans in one directory produce two run dirs nobody can attribute.
4. **Do not point `--target` at a working tree you care about**: a local
   directory is mounted **writable** into the sandbox and the agent edits real
   files. Hand it a copy (or a clean `git status`) and say so.
5. **Credentials go in `--instruction-file`, never argv** — the file is 0600
   and part of the export, so scrub secrets before keeping the artefact.
6. **The sandbox is a container**: `localhost` there is the sandbox, not your
   host. `host.docker.internal` (Docker Desktop) or
   `STRIX_DOCKER_SANDBOX_NETWORK=<net>` is how it reaches a service on this
   machine. Check reachability from a container *before* the scan.
7. **Export before you report, and report the export path.** A run whose
   results stayed in `strix_runs/` is a run the next agent cannot use.

## Failure modes and what they mean

| Symptom | Cause | Action |
|---|---|---|
| exit 1, `LLM CONNECTION FAILED` | wrong `STRIX_LLM`/`LLM_API_KEY`, or unreachable gateway | fix env; the scan never started |
| exit 1, Docker error | daemon down or socket permission | start Docker or fix `DOCKER_HOST` |
| exit 1, all target requests failing | the sandbox cannot route to the target (hard rule 6) | fix networking, re-run |
| `status: stopped` | budget or turn cap reached | valid partial run: export it and say the budget bound it |
| pid gone, no `run.json` update, no traceback | CLI killed (OOM, `kill`) | treat as failure, reap the container, keep the log |
| container still listed after the run | cleanup could not delete it | `docker rm -f` it and note it in the report |

## Our context (this fleet)

When the target is a service on this machine (for example the local ARTEX
instance at `http://host.docker.internal:8787`):

```bash
TARGET="http://host.docker.internal:8787"
SCAN_MODE=quick MAX_BUDGET_USD=5      # a cheap contract-level sweep first
```

- a **quick** scan against an API surface is the cheap first pass; `deep` is a
  release gate and costs hours;
- keep the scan **read-only in spirit**: the instruction file says "report only,
  do not modify host configuration or data" — the sandbox is privileged enough
  to try otherwise;
- the target's own credentials are secrets: write them into `instruction.md`
  (0600), never the command line, and scrub that file from the exported
  artefact before it is committed anywhere.

## Quick reference

```bash
# launch (detached, logged, capped)     # poll
nohup strix -n -t "$TARGET" \           poll "$RUN_ROOT"
  -m quick --max-budget 10 \            tail -n 20 "$RUN_ROOT/strix.log"
  --instruction-file ./instruction.md \
  > strix.log 2>&1 & echo $! > strix.pid

# export                                # clean
cp -R "$RUN"/. "$DEST"/                 rm -rf "$RUN_ROOT"
```

## Depends on

- `(none)`

## Used by

- `(none)`
