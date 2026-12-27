# Restarting an agent — specification

An agent must be able to **restart itself, in its own tab**, without the operator touching
anything: continuing the same session or starting a fresh one. Today a restart needs a human at
the host (`agent_run.sh --stop` + `agents_start.sh`), because Warp cannot re-exec a process in a
tab and no agent has docker or Warp access.

The design turns on one observation: **the tab's behaviour is decided by what it runs.** Today
it runs the docker client directly, so its death ends the tab. If it runs a small loop instead,
the tab outlives the agent and the restart happens in place.

Status: **specification for discussion.** No code yet. Requirements are `R1…R18`.

## 1. The wrapper, and why it removes the whole host-side layer

```text
today     tab → agent_run.sh → exec docker compose run        (the tab's process IS the agent)
proposed  tab → agent_watch.sh → loop { agent_run.sh <agent>; marker? continue : exit }
```

| Property | Reaper design (rejected) | Wrapper |
|---|---|---|
| Same **tab** | no — a new tab is opened | **yes** |
| Tab **position** | appended at the end (Warp cannot reinsert) | **preserved** |
| Dead tabs per restart | one | **none** |
| Needs a host daemon | yes (`--watch` loop or LaunchAgent) | **no** |
| Restart latency | one watcher interval (~20 s) | **immediate** |
| Crash leaves | a dead tab nobody reaps | a dead tab, as today |
| Complexity | marker + reaper + lock + levels | marker + loop |

So: no `--watch`, no `--reap`, no reaper script, no LaunchAgent, no launch configuration, no lock
juggling. The tab becomes its own reaper because it is the thing that will run the agent again.

```text
agent (container)                        shared exchange dir          tab (host, same terminal)
──────────────────                       ──────────────────          ────────────────────────
/restart [fresh]
  → optional newSession()
  → write .restart-request.<agent>   ───────────────▶  marker  ──────▶ agent_watch.sh loop
  → ctx.shutdown()                                                     consume marker → relaunch
                                                                       (same tab, same place)
```

## 2. The marker, and who reads what

One file per agent, written atomically (temp + rename) into the agent's exchange dir:

```json
{
  "agent": "pi-review-1",
  "request": "restart",          // or "restart-fresh", for the record
  "fresh": true,                 // written, NOT obeyed by the loop — see below
  "reason": "extension 0.10.0 needs a fresh process",
  "session": "01a22aea-…",       // the session that will resume, for the log
  "requested_at": 1798277000,
  "restarts_last_hour": 1        // written by the agent, re-counted by the loop
}
```

**The division of labour is the whole trick: the agent decides session semantics *before* it
exits; the loop decides only *whether* to relaunch.**

| Field | Written by | Read by | Decides |
|---|---|---|---|
| existence + `requested_at` newer than the loop's start | the agent, at the end | the loop | **relaunch or not** |
| `agent` (must equal the filename) | the agent | the loop | accept / reject the marker |
| `fresh` | the agent | **nobody** — recorded for the log and the session entry | nothing at relaunch time |
| `reason` | the agent | the loop's log; the session entry | nothing at relaunch time |
| `restarts_last_hour` | the agent | **nobody** — the loop re-counts in `$HB_DIR` | nothing (a counter the agent writes is not a budget) |

So the answer to "how does the wrapper know a restart is wanted, and with which option?" is:

- **With an option**: it doesn't, and it must not. `/restart fresh` has already called
  `newSession()` *before* writing the marker, so the newest session file **is** the fresh one and
  the relaunch's `--continue` resumes it. The loop never needs to know which flavour was asked
  for, which is exactly why it can stay a ten-line shell loop rather than a second scheduler.
- **That a restart is wanted**: by the marker's presence, its `agent` matching, and its timestamp
  being newer than this iteration of the loop — nothing else.

A consequence worth stating: **if `newSession()` fails, there is no marker at all** (`R4`), so a
"fresh" restart can never silently become a continuation.

## 3. Requirements

**R1 — Directive.** `/restart` and `/restart fresh` as the first line of a mail body or trigger
file. Never injected as a prompt; no model call.

**R2 — Same tab, same position.** A requested restart re-runs the agent in the tab that already
exists. No new tab is opened, nothing is appended to the bar, and the operator cleans up
nothing. This is the requirement the wrapper exists for.

**R3 — Continue is the default on every path; a new session requires an exact request.**
A restart resumes the conversation that asked for it unless the request says otherwise, and there
is exactly one way to say otherwise:

| Request | Session after the restart |
|---|---|
| `/restart` (mail or trigger file) | **continue** — `--continue` resumes this conversation |
| `/restart fresh` (mail or trigger file) — the exact two words | fresh — see R19 |
| `restart` tool, `fresh` absent | **continue** |
| `restart` tool, `fresh: false` | **continue** |
| `restart` tool, `fresh` anything else (`"true"`, `1`, `"yes"`) | **nothing happens** — the call is refused as a client error (R19); no restart, no session change |
| `PI_RESTART_*` unset | nothing happens at all (R18) |

Nothing in the relaunch path can produce a fresh session: `agent_watch.sh` runs the service
command, which is `--continue`, and it never chooses a session. **Losing a conversation is the one
outcome this feature may not cause by accident.**

**R4 — A failed session switch cancels the restart.** If `newSession()` throws or returns
`cancelled`: no marker, no exit, an error notice. Exiting anyway would resume the old session and
silently downgrade "fresh" to "continue".

**R5 — Idle only.** A request arriving mid-turn is recorded and executed from `agent_settled`,
as `/reload` and `/new` are.

**R6 — Marker before exit, atomically.** `ctx.shutdown()` runs only after
`<exchange>/.restart-request.<agent>` is written and renamed into place.

**R7 — No marker possible, no restart.** If `PI_TRIGGER_DIR` is unset, unwritable, or the rename
fails, the directive **refuses** and says so. An exit without a marker is a crash (F3) and would
leave a dead tab with nothing to relaunch it.

**R8 — Relaunch only on an explicit, current request.** `agent_watch.sh` relaunches **only** when
a marker exists and is newer than the loop's own start time. A stale marker (a previous crash, a
recycled exchange dir) is deleted at loop start and never triggers a relaunch.

**R9 — A stop is not a restart.** `agent_run.sh --stop`, a SIGINT, a crashed turn and a clean
`/quit` all leave **no** marker, so the loop exits and the tab goes dead — today's behaviour,
unchanged. Only the directive (R1) or the tool (R15) creates intent.

**R10 — Backoff, counted where the agent cannot reach.** At most `RESTART_MAX_PER_HOUR`
(default 3) relaunches per agent per hour, counted in `$HB_DIR/restarts.<agent>` — the launcher's
own state directory, not the exchange dir. Over budget: `.restart-refused.<agent>` is written,
the loop exits, and the agent stays down until the operator acts. A counter the agent can reset
is not a budget.

**R11 — The loop consumes every current marker before relaunching.** The whole set for that agent
is renamed aside **before** `agent_run.sh` is invoked, so (a) two requests during one agent run
coalesce into a single relaunch — a second restart of a process that is already restarting is not
a second fact — and (b) a crash during relaunch cannot re-trigger anything.

**R12 — Exit code is preserved.** When the loop ends without a relaunch it exits with the child's
code, so a tab that shows a failure still shows *which* failure.

**R13 — Reason is mandatory.** A restart without a stated reason is refused (`/restart needs a
reason`); the reason rides into the marker, the session entry and the loop's log line.

**R14 — The restart is recorded in the session.** Before exiting, the directive appends
`{ event: "restart-requested", fresh, reason, at }`, so the reopened session knows why it came
back — the difference between a restart and a mystery.

**R15 — Self-restart is model-callable, gated like the nudge.** With `PI_RESTART_TOOL=1` the model
gets a `restart` tool (`fresh?: boolean`, `reason: string`) doing exactly what the directive does.
Autonomy requires it: a model cannot type a slash command.

**R16 — No new privilege, and a peer cannot restart you.** The extension gains no docker or Warp
access; the loop runs in the tab, under the operator's account. A marker's filename must match its
JSON `agent`, and a `/restart` whose mail sender is not the agent itself is refused unless listed
in `PI_RESTART_ALLOWED_FROM`. Mail is a channel between agents; without this rule any peer could
halt another's turn.

**The coordinator is the one exception, by operator decision.** `.env` sets
`PI_FLEET_RESTART_ALLOWED_FROM=pi-fleet-kit` and compose passes it to every agent, so the
coordinator may ask any agent to restart or reload. The direction is deliberate: the coordinator may
drive the fleet; no worker, reviewer or developer may halt another agent's turn. The set is a
comma-separated env value, so admitting a second coordinator is a one-line `.env` change rather than
a code change — and `utils/check-compose-consistency.sh` now fails an agent that declares
`PI_RESTART_TOOL=1` without declaring this var at all, because a capability whose answer lives in a
default is a capability nobody reviewed.

**R17 — Timers survive, deliberately.** Nudge schedules are persisted and resume on
`session_start`, including after `/restart fresh` (`docs/nudge.md` §Persistence). An agent that
wants its timers gone stops them before restarting. *(Known edge, to be fixed separately: schedules
are only reloaded while `PI_NUDGE_TOOL` or `PI_NUDGE_MINUTES` is set at the new start — a
capability removed at restart silently orphans the file.)*

**R18 — Off by default, and auditable.** No `PI_RESTART_*` in compose until the operator sets
`PI_RESTART_TOOL=1` on the agents that may restart themselves. Every restart leaves one session
entry, one marker (consumed), one loop log line and, on refusal, a `.restart-refused.<agent>`.

**R19 — Ambiguity is refused, never guessed.** The accepted forms are exactly `/restart` and
`/restart fresh` (trailing whitespace tolerated; the word `fresh` matched case-insensitively). Any
other first line beginning with `/restart` — `/restart new`, `/restart --fresh`,
`/restart fresh please`, `/restart  fresh extra` — is **refused** with a message naming the two
forms and the fact that nothing was restarted. The tool's `fresh` parameter must be the boolean
`true`; a string `"true"` or a number is a client error, not a coercion, because a coercion is how
"continue" becomes "fresh" by typo.

Rationale, since this reads fussy: a mis-parsed *continue* destroys work silently, and a
mis-parsed *fresh* loses the conversation the request came from. The only safe parser for a
destructive verb is one that refuses everything it does not recognise.

## 4. The wrapper's contract

```text
agent_watch.sh <agent>
  1. loop_started_at = now; delete any marker older than it
  2. loop:
       run agent_run.sh <agent>            (foreground; the agent owns the terminal)
       rc = exit code
       marker present, agent matches, requested_at >= loop_started_at?
         yes → backoff ok? → rename the whole marker set aside, log, continue
               backoff exceeded → write .restart-refused, log, exit 75
         no  → exit rc                       (stop, crash, quit: unchanged behaviour)

  Nothing else is read from the marker: `fresh` has already been applied by the agent
  itself (newSession before exit), `restarts_last_hour` is re-counted in $HB_DIR.
```

Notes that matter in practice:

- `agent_run.sh` launches with `docker compose run --rm`, so the agent's own exit already removes
  its container; the loop's next iteration creates a fresh one — **new image and new env are
  picked up on every in-tab restart**, because compose is re-read each time.
- The loop must not hold the fleet launch lock: `-R` stops containers, the loop sees no marker and
  exits, and the launcher opens a fresh tab — `-R` keeps working exactly as today.
- Tab configs installed **before** this change still run `agent_run.sh` directly and therefore do
  not relaunch. Migration is `tabs_install.sh` (regenerate) plus reopening the tabs once.

## 5. Failure modes

| # | Situation | Behaviour |
|---|---|---|
| F1 | `/restart` mid-turn | deferred to `agent_settled`; no marker until then |
| F2 | `newSession()` fails on `/restart fresh` | no marker, no exit, error notice (R4) |
| F3 | agent exits without a marker (crash, `--stop`, Ctrl-C) | loop exits, tab dead — **not** a restart |
| F4 | stale marker present at loop start | deleted, never reaped (R8) |
| F5 | marker written, `shutdown()` fails | the agent keeps running; the marker sits until the loop's next start, where it is stale and deleted (R8) |
| F6 | relaunch crashes before the agent starts | marker already consumed (R11) → loop exits; no infinite reload |
| F7 | over budget | `.restart-refused`, loop exits 75, agent stays down (R10) |
| F8 | marker JSON `agent` ≠ filename | moved to `.restart-rejected.<n>`, logged, never relaunched |
| F9 | `/restart` by mail from a peer | refused and logged unless allowlisted (R16) |
| F10 | no `PI_TRIGGER_DIR` | directive refuses, no exit (R7) |
| F11 | two markers for one agent | one is consumed, the other is stale at the next start (R8) |
| F12 | the tab is closed while the agent runs | loop dies with the tab; a `--continue` start later resumes the session (unchanged) |
| F13 | `/restart new`, `/restart --fresh`, `/restart fresh please` | **refused**: nothing restarted, both forms named in the message (R19) |
| F14 | `restart` tool called with `fresh: "true"` or `fresh: 1` | refused as a client error; a *continue* restart is not performed either — the call did not say what it meant |
| F15 | `--continue` finds no session file | the tab starts clean and **says so**: session entry `continue-failed`, loop log line. A continue that cannot continue must not pretend it did |

## 6. What changes, once

| File | Change |
|---|---|
| `extensions/prompt-trigger` | `/restart [fresh]` directive + `restart` tool + `ctx.shutdown()` + the nudge-loader fix (D3); **0.10.0**, SPECS R23/R24 |
| `warp/agent_watch.sh` | new: the loop above (~40 lines, bash 3.2-safe) |
| `warp/tabs_install.sh` | emit `agent_watch.sh <agent>` + `# generated-by: agent_watch` (D1) |
| `warp/diagnose-tab-groups.sh` | report tab configs without the provenance line (D1) |
| `warp/agents_start.sh` | unchanged (no reap pass; `-R` keeps working) |
| `tests/restart.test.sh` | directive semantics: marker-then-shutdown order, deferral, refusal paths |
| `utils/gen-fleet-registry.sh` | `Restart` column, so the capability is visible per agent (D4-era lesson: a fleet-wide switch that is invisible gets assumed) |
| `tests/agent-watch.test.sh` | the loop with a stub `agent_run.sh`: relaunch on marker, exit on stop, stale marker ignored, backoff, exit-code preservation |

**Not needed, and deliberately not built:** `--watch`, `--reap`, a reaper script, a LaunchAgent,
a launch configuration, any new lock.

## 7. Tests

| Suite | Cases |
|---|---|
| `prompt-trigger` | idle → marker written, then shutdown (order asserted); mid-turn → deferred, no marker; `fresh` → newSession before marker; newSession failure → neither; no reason → refused; `PI_RESTART_TOOL` unset → inert; marker `agent` mismatch → rejected; no exchange dir → refused |
| `prompt-trigger` (defaults) | `restart` tool with no `fresh` → marker has `"fresh": false` and the session is untouched; `fresh: false` → same; `fresh: "true"` and `fresh: 1` → **refused**, no marker; `/restart new` and `/restart fresh please` → refused, no marker; `/restart` by mail → marker then shutdown, `newSession` never called |
| `agent-watch` | marker → relaunch (stub counts calls); no marker → exit with child's code; stale marker → deleted, no relaunch; 4th relaunch in an hour → exit 75 + refused file; marker consumed before relaunch; `-R`-style stop (no marker) → exit |

## 8. Review log

| Round | Finding | Disposition |
|---|---|---|
| 1 | the reaper would have invented a second "is it up?" predicate beside `agent_run.sh --check` | the loop needs no predicate at all — it holds the child |
| 2 | the backoff counter was unspecified; one the agent can write is not a budget | R10: `$HB_DIR`, host-side |
| 3 | "no marker possible" had no rule, and exiting anyway is a crash in disguise | R7: refuse, never exit |
| 4 | mail is a channel *between* agents, so `/restart` by mail let any peer halt another's turn | R16: non-self senders refused unless allowlisted |
| 5 | autonomy needs the model to decide, and a slash command is not model-callable | R15: a `restart` tool, `PI_NUDGE_TOOL`'s gate shape |
| 6 | timers vs restart was unaddressed | R17: they survive, deliberately — with the known `PI_NUDGE_TOOL` edge named |
| 7 | **the whole host-side layer existed only because the tab ran the client directly** | replaced by `agent_watch.sh`: same tab, same position, no daemon, no dead tabs (R2) |
| 8 | a stopping operator must not be undone | R9: relaunch only on an explicit, current marker; a stop writes none |
| 9 | **"continue" was the default in prose only** — the accepted forms and the failure of a coerced `fresh` were never enumerated, and a destructive verb cannot rely on good intentions | R3 is now an exhaustive table of every path to a session decision; R19 refuses every form it does not recognise instead of guessing |
| 10 | a `--continue` that cannot continue was a silent fresh start | F15: it says so, in the session entry and the loop log |
| 11 | four questions were left open where three were really decisions with one obvious safe answer | settled as D1–D4; D1 and D3 add code to the release rather than to a follow-up |

## 9. Decisions (settled 2026-12-26)

**D1 — Tab configs carry a provenance marker.** `tabs_install.sh` writes
`# generated-by: agent_watch` into every config it emits for an agent. `diagnose-tab-groups.sh`
reports configs without it, and `agents_start.sh` prints one line when any installed config
predates the wrapper (`N tab configs predate the wrapper — run tabs_install.sh`). A stale config
must be *detectable*, because its only symptom is a restart that silently does nothing.

**D2 — No crash retry.** The loop relaunches only on a current marker. A crash, a `--stop`, a
SIGINT and a quit all end it, and the tab prints `exited without a restart request (rc=N)` so the
reason is visible. A self-healing loop would undo deliberate stops, hide configuration errors
behind a flickering tab, and make "dead tab" ambiguous again.

**D3 — Nudge schedules survive capability loss; they do not fire without it.** The loader always
reads `<exchange>/.nudge.json`; when the nudge capability is off (`PI_NUDGE_TOOL` and
`PI_NUDGE_MINUTES` both unset) the schedules are **kept, not ticked**, with one notification
(`2 schedules persisted, nudge capability off — not ticking`). Intent (the file) and capability
(the env) are separate facts: losing the second must delete neither the first nor the operator's
expectation that nothing fires. Implemented in the same release as the restart (`prompt-trigger`
0.10.0), not after it.

**D4 — Cross-agent restart stays refused.** `RESTART_TEAM` is not part of this work: the blast
radius is a whole pool halting, and a requester-side flag is agent-writable, so it could only be
done properly as a read-only policy file (`~/.guard/<agent>.restart`) — its own spec if ever
wanted. Until then a conductor escalates to the operator: one message, no new authority.
