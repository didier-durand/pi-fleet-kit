---
name: use-strix
description: >
  Run Strix (the open-source AI pentest agent, usestrix/strix) from an agent
  without ever blocking on it: launch a scan detached in its own Docker
  sandbox with output going to a log, poll its run directory for progress, and
  export the finished run's results into the agent's own workspace. Use when
  asked to run a security scan, pentest, vulnerability assessment or DAST pass
  with Strix, to scan a URL/API/repo/app with strix, to check on a run ("is the
  strix run done", "how is the scan going"), or to export its findings.
---

# Using Strix

Skill version: 1.0.1 (semver — matches tag skill-use-strix-1.0.1)
Author: Didier Durand
Date: 2026-12-22
Reference: <https://docs.strix.ai/usage/cli> · <https://github.com/usestrix/strix>
Verified against `usestrix/strix` @ `cd443ce` (2026-12-22).

Strix runs an LLM-driven pentest inside a **Docker sandbox container**: it is
long-running, streams a panel or TUI, and writes results to disk *as it runs*.
Those three facts dictate this skill's shape:

> **launch detached → poll the run directory → export at the end.**
> Never run Strix in the foreground. Never `tail -f` its output.

## Pre-flight

| Check | Command | If it fails |
|---|---|---|
| Strix installed | `command -v strix` | `curl -sSL https://strix.ai/install \| bash`, `uv tool install strix-agent` or `pipx install strix-agent` — stop until `strix --version` works |
| `python3` present | `command -v python3` | every reader here is `python3` |
| Docker reachable | `docker info >/dev/null` | start the daemon and stop: there is no scan without a sandbox |
| LLM configured | `[ -n "$STRIX_LLM" ] && [ -n "$LLM_API_KEY" ]` | set both (`STRIX_LLM` is required even when sub-agents are routed elsewhere); `LLM_API_BASE` for a gateway |
| Sandbox image pullable | `docker image inspect "${STRIX_IMAGE:?unset}"` (or trust the default) | pull it once. The default is pinned in the package (`ghcr.io/usestrix/strix-sandbox:1.4.2` on the verified build) and moves per release: read it from `STRIX_IMAGE` or the release notes |
| Target reachable **from a container** | `docker run --rm curlimages/curl -sS -o /dev/null -w '%{http_code}' <target>` | the sandbox is a container: `localhost` there is the sandbox. Use `host.docker.internal` or `STRIX_DOCKER_SANDBOX_NETWORK=<net>` |
| Budget cap chosen | `--max-budget <USD>` | always pass one: a capped scan ends `stopped` — a finished run, not a failure |

Never put credentials in argv — `--instruction-file` (0600) or the environment;
argv is world-readable in `ps`.

## The run directory is the source of truth

Every run writes into `./strix_runs/<run-name>/`, **relative to the working
directory Strix was started in** (`core/paths.py`: `cwd / "strix_runs" / name`):

```
strix_runs/<run-name>/
  run.json               status, start_time, end_time, scan_results, targets_info  ← poll this
  vulnerabilities.json   findings (a JSON list), written as confirmed               ← count this
  vulnerabilities.csv · findings.sarif (SARIF 2.1.0)
  events.jsonl           telemetry, only on builds that write it                    ← optional
  <finding>/…            one Markdown file per finding, as it lands
  .state/                agent topology; presence marks the run resumable
```

`events.jsonl` is documented but **not written by every build** (the verified
HEAD has no local writer): optional, never the only progress signal.

**Run names are generated** — no `--run-name` flag on the verified build
(`run_name = args.resume or generate_run_name(...)`; `--resume [RUN_NAME]` only
*continues*). Older/newer builds may differ, so check:

```bash
strix --help 2>&1 | grep -q -- --run-name && echo "this build can pin the name"
```

Find the run by newest `run.json` mtime, with `list_run_summaries()`' own
tie-break — one `python3` call, so a path with a space cannot split it:

```bash
newest_run() {                      # newest run dir under a run root; exit 1 if none
  python3 - "$1" <<'PY'
import pathlib, sys
base = pathlib.Path(sys.argv[1]) / "strix_runs"
rows = []
if base.is_dir():
    for child in base.iterdir():
        record = child / "run.json"
        try:
            if record.is_file():
                rows.append((record.stat().st_mtime, child.name, child))
        except OSError:
            continue
rows.sort(key=lambda row: (row[0], row[1]), reverse=True)
if not rows:
    sys.exit(1)
print(rows[0][2])
PY
}
```

## Phase 1 — launch detached (fresh container per run)

One directory per scan: concurrent runs cannot collide and the run root exports
as a unit:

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

sleep 3                                            # a bad flag dies in <1 s, silently otherwise
if [ ! -d strix_runs ] || grep -qE '^(Traceback|Usage:|Error)' strix.log; then
  echo "launch failed — log tail:"; tail -n 20 strix.log; exit 1
fi
```

Why each piece:

- **`nohup … &` + `strix.pid`** — the prompt returns immediately; the pid is how
  you tell "running" from "gone".
- **the 3-second check** — `&` succeeds even when Strix dies at once on a bad
  flag; without it the next poll says "not created yet" forever.
- **`> strix.log 2>&1`** — the progress panel and tracebacks go to a file, not
  into your context; read it in *slices*.
- **`-n`** — headless: exits on completion and is the only mode that exits
  non-zero on findings (no terminal switches to headless anyway; be explicit).
- **`--scan-mode quick|standard|deep`** — `quick` for a loop, `standard` for a
  sweep, `deep` (default) as a release gate: 1–4 hours.
- **`--max-turns` defaults to 500** per agent; pin it when cost matters.
- **fresh container per run is the default** — Strix creates the sandbox, labels
  it `strix-run-id=<run_id>` (and `strix-run-type`), kills it at cleanup. Never
  start Strix inside your own container: the CLI owns that lifecycle.

Confirm the sandbox exists, and is this run's:

```bash
docker ps --format '{{.ID}}  {{.Image}}  {{.Label "strix-run-id"}}' \
  | grep -i strix || echo "no sandbox yet (still starting)"
```

Reap only when none of **your** runs is alive. `pgrep -x strix` does not work
here — the command line is the launcher's, so it reports "nothing running"
during a live scan. Read the pid files you wrote, and verify the pid is still
Strix:

```bash
pid_is_strix() {                    # <pid>: live AND still Strix (kill -0 trusts a reused pid)
  [ -n "${1:-}" ] || return 1
  kill -0 "$1" 2>/dev/null || return 1
  command -v ps >/dev/null 2>&1 || return 0   # no ps: trust the pid, never reap a live scan
  ps -o args= -p "$1" 2>/dev/null | grep -q strix
}

run_alive() {                       # any of this workspace's run roots is still scanning
  for f in "$WS"/strix-runs/*/strix.pid; do
    [ -f "$f" ] || continue
    p=$(cat "$f" 2>/dev/null || true)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null && pid_is_strix "$p"; then return 0; fi
  done
  return 1
}

if ! run_alive; then
  for id in $(docker ps -aq --filter "label=strix-run-id"); do docker rm -f "$id"; done
fi
```

A crashed CLI leaves its sandbox behind ("container may need manual reaping");
a live scan owns its container.

## Phase 2 — poll, do not wait

Poll every 30–60 s and do other work between polls. One poll is one cheap
`python3` call; it must never sleep on a stream:

```bash
poll() {                            # poll <run-root>; prints one status line
  run=$(newest_run "$1") || { echo "run: not created yet"; return 0; }
  pid=$(cat "$1/strix.pid" 2>/dev/null || true)
  alive=no
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && pid_is_strix "$pid"; then alive=yes; fi
  python3 - "$run" "$pid" "$alive" <<'PY'
import json, pathlib, sys
run, pid, alive = pathlib.Path(sys.argv[1]), sys.argv[2] or "-", sys.argv[3]

def load(name, default):
    try:
        return json.loads((run / name).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default        # a torn read mid-write is normal: the next poll sees it whole

record = load("run.json", {})
vulns = load("vulnerabilities.json", [])
findings = len(vulns) if isinstance(vulns, list) else 0
print(f"run={run.name} status={record.get('status') or 'unreadable'} "
      f"end={record.get('end_time') or '-'} findings={findings} pid={pid} alive={alive}")
PY
}
```

Read progress **without** loading the log into context:

```bash
tail -n 20 "$RUN_ROOT/strix.log"                 # last lines only
ls -1 "$RUN_ROOT"/strix_runs/*/ | wc -l           # finding files appearing
r=$(newest_run "$RUN_ROOT") && [ -f "$r/events.jsonl" ] && wc -l "$r/events.jsonl"
```

`strix view [RUN]` serves a browser dashboard over the same files — for a human:
it **blocks**, its tokenised link authorises steering a live scan, and with no
built frontend it exits 1. Never call it; suggest it.

## Phase 3 — decide it is finished

The process exit is the primary signal; `run.json` is the record.

```bash
pid=$(cat "$RUN_ROOT/strix.pid" 2>/dev/null || true)
if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && pid_is_strix "$pid"; then
  echo running
else
  echo exited; poll "$RUN_ROOT"
fi
```

`wait "$pid"` gives the real exit code only in the shell that launched the run;
otherwise infer from the record:

| `status` | Meaning |
|---|---|
| `running` | still going (or the process was killed hard: see below) |
| `completed` | the agent finished and wrote `scan_results` — the report is complete |
| `stopped` | the process ended **without** the agent's own finish: budget cap, turn cap, or a self-stop. Ended, but incomplete — say so when reporting |
| `failed` | a fatal error inside the run (unhandled exception, LLM/Docker failure) |
| `interrupted` | SIGINT/SIGTERM |

Two traps this table exists to stop:

- **A fatal error still writes `end_time`** (the exit path saves `status:
  failed` with a timestamp), so "pid gone, `end_time` empty" means a hard kill
  (`SIGKILL`, OOM) and a `run.json` frozen mid-run — a crash, not a failure.
- **`stopped` is not "capped and complete"**: it means "ended without
  finishing". Check `scan_results` before calling a run finished.

Exit codes (headless `-n`): `0` = no findings at/above `--fail-on`; `1` = fatal
error; `2` = a finding at/above `--fail-on` — **and also** a `--resume`
selection/load error, so read the log before calling exit 2 "findings".
`--fail-on` is rejected only when a terminal is attached without `-n`.
**Interactive mode always exits 0.**

Guard: pid gone and `run.json` still `running` → wait one poll cycle and re-read
(the record lags the exit); still `running` after that means a hard kill.

## Phase 4 — export the results into your workspace

The run root is scratch; the workspace artefact is the deliverable:

```bash
RUN=$(newest_run "$RUN_ROOT") || { echo "no run to export" >&2; exit 1; }
DEST="$WS/strix-artifacts/$(basename "$RUN")"
mkdir -p "$DEST"

# the whole run, minus runtime state (agent topology is not a result)
cp -R "$RUN"/. "$DEST"/ && rm -rf "$DEST/.state"
# the instruction is NOT in the run dir: copy it, and scrub the secrets first
grep -v '^Credentials:' "$RUN_ROOT/instruction.md" > "$DEST/instruction.md"

# a compact index to read later
python3 - "$DEST" <<'PY'
import json, pathlib, sys
dest = pathlib.Path(sys.argv[1])
v = dest / "vulnerabilities.json"
try:
    data = json.loads(v.read_text(encoding="utf-8")) if v.is_file() else []
except ValueError:
    data = []
data = data if isinstance(data, list) else []
rank = {"critical": 0, "high": 1, "medium": 2, "low": 3, "info": 4}
rows = sorted(data, key=lambda f: rank.get(str(f.get("severity", "")).lower(), 9))
out = [f"# Strix findings — {dest.name}", "", f"total: {len(rows)}", "",
       "| sev | title | where |", "|---|---|---|"]
for f in rows:
    where = f.get("endpoint") or f.get("target") or f.get("host") or f.get("file") or ""
    out.append(f"| {f.get('severity', '?')} | {f.get('title', '(untitled)')} | {where} |")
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

Then confirm:

```bash
du -sh "$DEST"; ls -1 "$DEST"
run_alive && echo "a strix run is still alive — do not delete $RUN_ROOT"
docker ps -aq --filter "label=strix-run-id" | wc -l     # expect 0
```

Only after the export and a zero-container check delete the run root
(`rm -rf "$RUN_ROOT"`), and only if it is outside version control.

## Hard rules

1. **Never run `strix` in the foreground, never `tail -f` its output**: the log
   is evidence you read in slices.
2. **Always pass `--max-budget`** (usually `--max-turns` too): an uncapped run
   is unbounded spend.
3. **Verify the launch** (the 3-second check): a command that died on a bad flag
   must not look like "still starting".
4. **One run root per scan**, with its own `strix.log` and `strix.pid`: two
   concurrent scans in one directory produce run dirs nobody can attribute.
5. **Do not point `--target` at a working tree you care about**: a local
   directory mounts **writable** and the agent edits real files. Hand it a copy.
6. **Credentials go in `--instruction-file`, never argv** — the file is 0600 and
   lives in the run root, *outside* the run directory: copy and scrub it
   yourself if the artefact is to keep it.
7. **The sandbox is a container**: `host.docker.internal` (Docker Desktop) or
   `STRIX_DOCKER_SANDBOX_NETWORK=<net>` is how it reaches a service here. Check
   reachability from a container *before* the scan.
8. **Export before you report, and report the export path**: results left in
   `strix_runs/` are results the next agent cannot use.
9. **Say which ending you got** (`completed` / `stopped` / `failed` / hard
   kill): "the scan finished" is a claim about `scan_results`, not an exit code.

## Failure modes and what they mean

| Symptom | Cause | Action |
|---|---|---|
| exit 1, `LLM CONNECTION FAILED` | wrong `STRIX_LLM`/`LLM_API_KEY`, unreachable gateway | fix env; the scan never started |
| exit 1, Docker error | daemon down or socket permission | start Docker or fix `DOCKER_HOST` |
| exit 1, all target requests failing | sandbox cannot route to the target (rule 7) | fix networking, re-run |
| `status: stopped`, `end_time` set | ended without the finish tool: budget/turn cap or self-stop | incomplete: export it and say what bound it |
| `status: failed` | fatal error inside the run | read the log tail; export whatever landed |
| pid gone, `status: running`, no `end_time` | hard kill (SIGKILL/OOM): no exit path ran | crash: keep the log, reap the container |
| `no run created yet` after 3 s | launch died on a flag/config | log names it |
| container still listed after the run | cleanup could not delete it | `docker rm -f` it, note it |

## Our context (this fleet)

```bash
TARGET="http://host.docker.internal:8787"     # e.g. the local ARTEX instance
SCAN_MODE=quick MAX_BUDGET_USD=5              # a cheap contract-level sweep first
```

- **quick** against an API surface is the cheap first pass; `deep` costs hours
  and is a release gate;
- keep it **read-only in spirit** — the instruction says "report only, do not
  modify host configuration or data", and the sandbox is privileged enough to
  try otherwise;
- the target's credentials go in `instruction.md` (0600), never argv, and get
  scrubbed before the artefact leaves the workspace.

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

- *(none)*

## Used by

- *(none)*
