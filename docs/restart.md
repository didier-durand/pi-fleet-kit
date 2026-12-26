# Restarting an agent — specification

An agent must be able to **restart its own process**, and the fleet must bring it back
without the operator touching anything: continuing the same session or starting a fresh
one. Today a restart needs a human at the host (`agent_run.sh --stop` + `agents_start.sh`),
because Warp cannot re-exec a process in a tab and no agent has docker or Warp access.

Status: **specification for discussion.** No code yet. Requirements are `R1…R19`.

## 1. Why this is possible at all

Two facts decide the whole design:

| Fact | Consequence |
|---|---|
| `ctx.shutdown()` exists on **every** extension context — "gracefully shutdown pi and exit" | an agent can end its **own** process cleanly, from a mailbox tick |
| Warp can only **open** tabs: no re-exec, no close, no move | the *tab* can only be recreated by a host-side actor with `open` |

So a restart is **two halves that must both happen**: the agent exits (inside), and the host
reopens its tab (outside). This spec makes each half autonomous and makes the seam between
them a file, so no part depends on a human being present.

In the normal case the reaper has nothing to kill: `ctx.shutdown()` ends `pi`, the attached
`docker compose run --rm` client exits, and the container is removed with it. The reaper's
`--stop` is there for the abnormal case (a client killed with SIGKILL leaves the container
behind) and is idempotent, so one code path covers both.

```text
agent (container)                 shared exchange dir              host (launcher)
──────────────────                ──────────────────              ────────────────
/restart directive
  → optional new session
  → write .restart-request.<a>  ──────────────▶  marker
  → ctx.shutdown()                                 └──▶ reaper: --stop, delete, open tab
                                                          (launcher run or --watch loop)
```

## 2. Autonomy levels — pick one, all three use the same marker

| Level | Who reaps | Latency | Needs |
|---|---|---|---|
| **L0 — rendezvous** | the next `agents_start.sh` run (any reason) | minutes to hours | nothing beyond this spec |
| **L1 — watcher tab** *(recommended default)* | `agents_start.sh --watch`, a dedicated Warp tab with a launch configuration | ~20 s | Warp running |
| **L2 — login agent** | the same `--watch` under a macOS LaunchAgent | ~20 s, also after a reboot or a Warp crash | one-time install |

The marker is identical at every level, so an operator can start at L0 and add L1/L2 later
without changing any agent's behaviour. **No level requires the operator to be watching.**

## 3. Requirements

**R1 — Directive.** `/restart` and `/restart fresh` as the first line of a mail body (and of
a trigger file). Never injected as a prompt; no model call.

**R2 — Fresh vs continue.** `/restart` keeps the session: the reopened tab runs `--continue`
and resumes exactly the conversation that asked to restart. `/restart fresh` calls
`ctx.newSession({})` **first**, then exits, so the newest session file is the new one and
`--continue` resumes *that*.

**R3 — Refuse to restart a session switch that failed.** If `newSession()` throws or returns
`cancelled`, the restart is abandoned: no marker, no shutdown, an error notice. Exiting would
otherwise resume the old session and silently convert "fresh" into "continue".

**R4 — Idle only.** The directive fires when the agent is idle; a request arriving mid-turn is
recorded and executed from `agent_settled`, exactly as `/reload` and `/new` are. A restart
never interrupts a turn it could have waited for.

**R5 — No marker possible, no restart.** If `PI_TRIGGER_DIR` is unset, unwritable, or the
rename fails, the directive **refuses** and says so. Exiting without a marker would be
indistinguishable from a crash (F4) and would leave the tab dead with nobody to reap it.

**R6 — Marker before exit, atomically.** `ctx.shutdown()` is called only after
`<exchange>/.restart-request.<agent>` has been written and renamed into place. A marker that
was not written is a restart that did not happen; an exit without a marker is a crash.

**R7 — The marker is the whole protocol.** JSON:
`{ agent, request, session, fresh, requested_at, reason, restarts_last_hour }`. No agent ever
needs to know which level is reaping it.

**R8 — The reaper acts only on a gone agent, and asks the launcher's own predicate.**
`agent_run.sh --check <agent>` is the existing, tested answer to "is this agent up" (container
plus heartbeat plus claim). Live → do nothing (it is about to exit). Not running →
`agent_run.sh --stop <agent>` (idempotent; usually a no-op because `--rm` already removed the
container when the process exited), delete the marker, open the tab. The marker expresses
intent, `--check` expresses state, and **state wins**: a stale marker therefore cannot kill a
running agent. No new predicate is invented for this feature.

**R9 — Marker older than `RESTART_STALE_SECS` (default 300) with the agent still alive** is a
failed shutdown: notify, delete the marker, do not kill.

**R10 — Backoff, fail-closed, counted where the agent cannot reach.** At most
`RESTART_MAX_PER_HOUR` (default 3) restarts per agent per hour. The counter lives **host-side**
in `$HB_DIR/restarts.<agent>` (the launcher's own state directory), not in the exchange dir:
an agent that can reset its own counter has no budget. Exceeding it does not restart —
`.restart-refused.<agent>` is written and logged — so a loop cannot boot itself forever, the
same reasoning as the nudge budget.

**R11 — `--reap` is part of every normal run.** `agents_start.sh` reaps before it opens
anything, so a marker written while no watcher was running is honoured at the next launch,
even one triggered by a Dock click.

**R12 — `--watch` is opt-in and visible.** `agents_start.sh --watch [--interval N]` (default
20 s) loops: acquire the launch lock, reap, release, sleep. It never opens tabs it was not
asked to (reaping is marker-driven only), never reorders, and prints one line per action.

**R13 — One reaper at a time.** The existing launch lock serialises the watcher against any
concurrent launcher run; a second watcher exits rather than double-reaping.

**R14 — Order drift is stated, not hidden.** A reopened tab appends at the end of the bar
(Warp cannot reinsert). The reaper prints that; a later `-R` restores canonical order.

**R15 — The restart is recorded in the session.** Before exiting, the extension appends
`{ event: "restart-requested", fresh, reason, at }`; the reopened session therefore knows why
it came back, which is the difference between a restart and a mystery.

**R16 — Reason is mandatory.** Like the nudge, a restart without a stated reason is refused
(`/restart needs a reason`). The reason rides into the marker and the session entry.

**R17 — No privilege is added — and a peer cannot restart you.** The extension gains no docker or Warp access; the reaper runs
in the launcher, on the host, under the operator's account. An agent restarts **itself** only, and the rule has three parts:

- the marker's filename is the writing agent, and its JSON `agent` must match — a mismatch is
  moved aside and logged (F7);
- **a `/restart` mail whose sender is not the agent itself is refused** unless the sender is
  listed in `PI_RESTART_ALLOWED_FROM` (default: empty = operator/self only). Mail is a
  first-class channel *between* agents, so without this an agent could halt a peer's turn —
  the same reason `host-exec` is unassigned;
- the reaper runs on the host under the operator's account and reaps only markers.

**R18 — L2 install is one command and reversible.** `warp/install_restart_agent.sh` writes a
LaunchAgent plist running `agents_start.sh --watch`, `launchctl load`s it, and
`--uninstall` removes it. The plist carries no secrets and logs to `~/Library/Logs/pi-fleet-kit-restart.log`.

**R19 — Everything is auditable.** One session entry per request, one marker per restart, one
log line per reap, and `.restart-refused.<agent>` on backoff. A restart that cannot be
explained afterwards did not follow this spec.

**R20 — Off by default at the fleet level.** No `PI_RESTART_*` variable is set by compose. The
directive is inert until the operator sets `PI_RESTART_TOOL=1` on the agents that may restart
themselves, and the marker is only reaped when a watcher or launcher run exists. Two switches,
each with an obvious off state.

**R21 — Self-restart is model-callable, gated like the nudge.** With `PI_RESTART_TOOL=1` the
model gets a `restart` tool (`fresh?: boolean`, `reason: string`), which does exactly what the
directive does. Autonomy requires it: a model cannot type a slash command, and "the agent
decides to restart" is the case this spec exists for. Same gate shape as `PI_NUDGE_TOOL`:
separate from the reaper's existence, off by default.

**R22 — Timers survive, and the answer is deliberate.** Nudge schedules are persisted in
`<exchange>/.nudge.json` and resume on `session_start`, so a restart does not lose them —
including `/restart fresh`. That is `docs/nudge.md` §Persistence working as designed, and this
spec does not weaken it: a "clean" restart that silently cancelled a check-in would be the
worse surprise. An agent that wants its timers gone stops them (`nudge off`) before restarting.

## 4. Failure modes

| # | Situation | Behaviour |
|---|---|---|
| F1 | `/restart` while a turn is running | deferred to `agent_settled`; the marker is written then, not before |
| F2 | `newSession()` fails or is cancelled on `/restart fresh` | no marker, no exit, error notice (R3) |
| F3 | marker written, shutdown fails (process survives) | `--check` reports it up, so the reaper **does nothing**; after `RESTART_STALE_SECS` it notifies and deletes (R9) |
| F4 | agent exits without a marker (crash) | no reap. A crash is not a restart; the operator sees a dead tab, as today |
| F5 | reaper runs while the agent is exiting | heartbeat gone mid-loop → `agent_run.sh --stop` is idempotent, then one tab opens |
| F6 | two markers for one agent (request then crash) | keyed by agent, last write wins; the reaper reaps once |
| F7 | marker JSON `agent` ≠ filename | moved aside and logged (R17) |
| F8 | `RESTART_MAX_PER_HOUR` exceeded | `.restart-refused.<agent>`, log line, no restart; the agent stays down until the operator acts (fail-closed, not silent) |
| F9 | watcher killed while reaping | launch lock is reclaimed by age/PID, as today (`fleet_claim.sh`) |
| F10 | Warp not running when the reaper opens the tab | `open warp://tab_config/…` launches Warp and the tab appears; failure is logged, marker kept for the next attempt |
| F11 | session file missing for `--continue` | the tab starts fresh; logged as `session-missing` rather than pretending continuity |
| F12 | no `PI_TRIGGER_DIR`, or the marker rename fails | **refused**: no exit (R5) — a shutdown without a marker is a crash with extra steps |
| F13 | `/restart` arrives by mail from a peer | refused and logged, unless the sender is in `PI_RESTART_ALLOWED_FROM` (R17) |
| F14 | reaper cannot open the tab (`open` fails, no Warp) | marker kept, logged, retried next pass; the agent stays down and visible (F10) |

## 5. What changes, once

| File | Change |
|---|---|
| `extensions/prompt-trigger` | `/restart [fresh]` directive + state machine + `ctx.shutdown()`; **0.10.0**, SPECS R22 |
| `warp/agents_start.sh` | `--reap` (always, first) and `--watch [--interval N]` |
| `warp/restart_reap.sh` | the marker parser + backoff + stop/open logic, testable with fixtures |
| `warp/install_restart_agent.sh` | L2: LaunchAgent install/uninstall |
| `warp/launch_configs/restart-watch.yaml` | L1: a tab that runs the watcher, installed by `tabs_install.sh` |
| `tests/restart.test.sh`, `tests/restart-reap.test.sh` | directive semantics (mock `ctx.shutdown`, assert marker+order), marker/backoff/reap with fixtures |
| `.gitignore` | `.restart-*.json` in the exchange dir is runtime state, not repo content |

## 6. Tests

| Suite | Cases |
|---|---|
| `prompt-trigger` | `/restart` idle → marker then shutdown (in that order, asserted by call order); mid-turn → deferred, no marker until settle; `/restart fresh` → newSession before marker; newSession failure → no marker, no shutdown; no reason → refused; `PI_RESTART_TOOL` unset → inert; marker for another agent → refused |
| `restart-reap` | marker + live heartbeat → no action; marker + dead heartbeat → stop + open + delete; stale marker → notify + delete, no kill; 4th restart in an hour → refused file, no stop; malformed marker → moved aside, logged; two markers → one reap |
| `--watch` | one iteration reaps and sleeps; a second watcher exits on the lock; `--reap` alone exits 0 with no markers |

## 7. Review log

| Round | Finding | Disposition |
|---|---|---|
| 1 | the reaper needs a state predicate; "heartbeat live" would have invented a second one beside the launcher's | R8 now uses `agent_run.sh --check`, the tested answer |
| 2 | the backoff counter was unspecified, and any counter the agent can write is not a budget | R10 puts it in `$HB_DIR` (host-side) |
| 3 | "no marker possible" had no rule, and exiting anyway is indistinguishable from a crash | R5: refuse, never exit |
| 4 | **mail is a channel between agents** — so `/restart` by mail let any peer halt another agent's turn | R17 refuses non-self senders unless allowlisted (F13) |
| 5 | autonomy requires the model to be able to decide — a slash command is not model-callable | R21: a `restart` tool gated by `PI_RESTART_TOOL`, the nudge gate's shape |
| 6 | the spec was silent on timers, and a restart obviously interacts with them | R22: timers survive, deliberately, cross-referenced to `docs/nudge.md` |
| 7 | the normal case never needs `--stop`, and saying otherwise implies a kill that does not happen | §1 now states the `--rm` ordering; `--stop` is the abnormal path and idempotent |

## 8. Open questions for the discussion

1. **Default level.** I would ship L0 + L1 and make L2 optional — a LaunchAgent that recreates
   Warp tabs at login is powerful and slightly surprising; it should be a deliberate install.
2. **Does `/restart fresh` also clear the nudge schedules?** Today they survive a session
   change by design. A "clean restart" arguably should not carry yesterday's timers, but
   clearing them would contradict `docs/nudge.md` §Persistence. My default: **keep them**,
   and require `/restart fresh` to be paired with `nudge off` when that is what is wanted.
3. **Should the reaper heal crashed agents** (dead container, no marker)? Tempting, and the
   same machinery would do it. My default: **no** — an agent the operator deliberately stopped
   looks identical, and auto-healing would resurrect it. Marker only.
4. **Cross-agent restart** is refused in R17. If you want a conductor to be able to restart its
   own team, that is a second, narrower grant (`RESTART_TEAM`) and should be its own decision.
