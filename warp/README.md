# Warp Tab Configs

Warp [Tab Configs](https://docs.warp.dev/terminal/windows/tab-configs/) (the
successor to Launch Configurations) let you open a preconfigured tab — with a
title, color, directory, and startup command — straight from the `+` menu in
the tab bar.

## What's here

One Tab Config per agent defined in `../compose.yml`:

| File | Tab name | Color | Launches |
|---|---|---|---|
| `tab_configs/pi_fleet_kit.toml` | pi-fleet-kit | yellow | `agent_run.sh pi-fleet-kit` |
| `tab_configs/pi_developer.toml` | pi-developer-1 | white | `agent_run.sh pi-developer-1` |
| `tab_configs/pi_coding_1.toml` | pi-coding-1 | blue | `agent_run.sh pi-coding-1` |
| `tab_configs/pi_coding_2.toml` | pi-coding-2 | blue | `agent_run.sh pi-coding-2` |
| `tab_configs/pi_review_1.toml` | pi-review-1 | cyan | `agent_run.sh pi-review-1` |
| `tab_configs/pi_review_2.toml` | pi-review-2 | cyan | `agent_run.sh pi-review-2` |
| `tab_configs/pi_testing_1.toml` | pi-testing-1 | green | `agent_run.sh pi-testing-1` |
| `tab_configs/pi_testing_2.toml` | pi-testing-2 | yellow | `agent_run.sh pi-testing-2` |
| `tab_configs/pi_worker_a.toml` … `pi_worker_d.toml` | pi-worker-a … pi-worker-d | blue/green/yellow/red | `agent_run.sh pi-worker-<x>` |
| `launch_configs/workers.yaml` | pi-worker-a … pi-worker-d **as one tab group** ("Pi workers" → group "Workers") | cyan | Command Palette → *Launch Configuration* |
| `tab_configs/pi_research.toml` | pi-research | green | `agent_run.sh pi-research` |
| `tab_configs/pi_personal.toml` | pi-personal | magenta | `agent_run.sh pi-personal` |

Each config opens a terminal in `$PI_FLEET_KIT_HOME/pi-fleet-kit` and runs `agent_run.sh` for

> **Credential freshness:** every tab start re-reads the credential variables (`OPENROUTER_API_KEY`, `GITHUB_TOKEN`, the `X_*` set, `SUBSTACK_COOKIES`) through a `zsh` sourcing the **latest `~/.zshrc`** before `docker compose run` — so tokens rotated on disk (the X/LinkedIn tools persist them there) are captured without restarting Warp or re-exporting anything. Launcher-set config (`PI_FLEET_KIT_HOME`, …) is never overridden.
that agent, so selecting it from the `+` menu drops you directly into the
agent's sandbox. The compose service `command` includes `--continue`, so
each launch resumes that agent's most recent session (fresh start: `/new`
inside pi).

**One instance per agent:** `agent_run.sh` refuses to start a second copy
if the agent is already up in an open tab. "Up" is detected via the
container **plus a per-tab heartbeat**: closing a Warp tab kills the docker
client but *not* its container, so a live container alone doesn't prove a
tab is open. Each tab's heartbeat file records its docker client's PID;
the agent counts as claimed only while that PID is alive. Closing the tab
kills the client, so the claim lapses **immediately** (no time window) —
the next click removes the orphaned container and opens a fresh tab.
This makes icon clicks idempotent: agents already up in tabs are skipped,
orphans are healed, and everything else gets exactly one tab. Each agent's
container also gets a fixed name + fleet label, so even a double-click
cannot race two copies into existence — Docker rejects the duplicate name.
Docker is looked up beyond `PATH` (Docker Desktop install locations) so the
check also works from Automator launchers with a minimal `PATH`.

**One tab per agent, even on a double click or a shell restart.** Warp exposes
no API to enumerate its open tabs, so "is a tab for this agent already open?" is
answered with four pieces of evidence, all in `warp/fleet_claim.sh`:

| Evidence | Covers | Lifetime |
|---|---|---|
| **launch claim** `launching.<agent>/` | a tab that is *inside* `agent_run.sh` but has no container yet — image pull, workspace clone, credential refresh | from the script's start to `exec docker` (taken with `mkdir`, which is atomic; macOS has no `flock`) |
| **heartbeat** `heartbeat.<agent>` | the tab's docker client is alive | written at launch, refreshed every 5s, removed when the tab dies |
| **container** | the durable fact — `docker compose run --name <agent>` | until it is stopped |
| **debounce** `.launched.<agent>` | a tab opened moments ago (default 90s, `PI_LAUNCH_DEBOUNCE`) | one launch |

The claim is the layer that was missing: two tabs opening at once both saw "no
container yet" and both launched, so one died on the duplicate container name
(red tabs). `agent_run.sh` now takes the claim **before** it heals or launches and
releases it at `exec`, when the heartbeat takes over — so an agent is never
unowned between the two mechanisms. The whole pass additionally runs under an
exclusive launch lock, and the Dock app ignores re-entrant clicks and clicks
within 30s.

**The state directory is one directory per checkout: `<repo>/.pi-agent-fleet`**
(override: `PI_HEARTBEAT_DIR`). It is derived from the script's own location,
*not* from `$HOME` or `PI_FLEET_KIT_HOME` — those differ between a Dock launch and
a shell launch, and when they did, the two contexts kept separate locks and
heartbeats, never saw each other, and each opened a full set of tabs: twice the
tabs, half of them failing on the duplicate container name. `agents_start.sh`
prints the directory it uses at the end of every run.

**Tab groups need a Launch Configuration.** Warp's Tab Configs cannot create
tab groups (open feature requests #15252 / #16871), so `launch_configs/workers.yaml`
opens the four workers as one group named *Workers* via the legacy Launch
Configurations feature. `tabs_install.sh` installs both artifacts; launch it
from the Command Palette (`Launch Configuration`) or File → Launch
Configurations. The individual `worker_*.toml` configs still exist for opening
a single worker.

**Docker daemon auto-start:** after a host reboot the daemon is usually DOWN
(Docker Desktop does not launch itself headlessly) and every tab would die
on its first `docker` call. Before anything else, the launcher probes the
engine (`docker info`); if it does not answer, it starts the platform's
daemon (`open -a Docker` on macOS, `systemctl/service start docker` on
Linux — passwordless only, never an interactive sudo) and polls it for up
to 90 seconds. If the engine still does not come up, the tab fails with
manual-start instructions instead of a cryptic docker error.

Before any launch (or state check), every container for the agent that is
**not** claimed by an open tab is removed first. Unclaimed covers orphans
left by closed tabs, duplicate instances from older versions of this setup
(random names, no fleet label — including any duplicates you currently
have), and manual `docker compose run` sessions. The icon is the single
source of truth: one click converges to exactly one container per agent.
So the first click after upgrading to this version cleans up all existing
duplicates automatically.

`agents_start.sh` (see below) opens one tab per agent in Warp and starts
the agents in their sandboxes. `tabs_install.sh` (see below) copies the
configs into Warp's config directory.

The `issues/` directory holds drafts of feature requests for the Warp repo
(e.g. `issues/issue_file_tree_open_shell.md` — run shell directly from the
File Tree), ready to paste into
[github.com/warpdotdev/warp/issues/new](https://github.com/warpdotdev/warp/issues/new).

## Launch all agents: `agents_start.sh`

Starts every agent in its own Warp tab (installing the tab configs first if
needed):

```bash
$PI_FLEET_KIT_HOME/pi-fleet-kit/warp/agents_start.sh
```

The script opens each config via the `warp://tab_config/<name>` URI scheme,
and each tab runs `agent_run.sh`, so the agents boot into their sandboxes
as the tabs open. Every click converges to the same desired state —
**one running instance per agent, in one tab each**:

| Situation on click | Result |
|---|---|
| Nothing running | One tab per agent is opened |
| Some agents up in tabs | Only the missing agents get tabs; the rest are left alone |
| All agents up in tabs | Warp window is brought to the front; nothing is opened |
| Tabs closed, containers left behind (orphans) | Orphans removed automatically, fresh tabs opened |
| A tab fails to boot its agent | Reported as a WARNING after the verification pass |

The script verifies after opening that every requested agent actually came
up (polling briefly), so a failed start is never silent. Agents started
manually (plain `docker compose run`, outside a tab) count as "in use" and
are skipped rather than duplicated.

| Invocation | Behavior |
|---|---|
| `agents_start.sh` | All eight agents, as tabs in the focused Warp window |
| `agents_start.sh -w` | All eight agents, in a new Warp window |
| `agents_start.sh pi-coding-1 pi-personal` | Only the named agents |
| `agents_start.sh -n` | Skip the install step (configs already installed) |
| `agents_start.sh -R` | Reorder: stop the fleet, reopen all tabs in `compose.yml` order |
| (any invocation) | Missing agents are (re)opened, running ones skipped, orphans healed — converges to one tab per agent |

**Tab order:** Warp appends newly opened tabs at the end of the tab bar and
provides no way to reposition them (there is no position parameter in the
URI scheme). Tabs opened one at a time therefore accumulate in "reopened
last = far right" order. To restore the canonical order (pi-fleet-kit,
pi-developer-1, pi-coding-1, pi-coding-2, pi-review-1, pi-review-2, pi-research, pi-personal), run `agents_start.sh -R`: it stops all
agent containers (sessions are kept on disk and resumed via `--continue`),
then reopens every tab in compose order (pi-fleet-kit, pi-coding-1,
pi-review-1, pi-research, pi-personal) — close the leftover old tabs
afterwards. A Warp feature request for proper tab-position control is
drafted in `issues/issue_tab_config_tab_position.md`.

It is cross-platform: `open` on macOS, `xdg-open` on Linux, `start` on
Windows, and the tab-config directory is chosen per platform (override with
`TAB_CONFIGS_DIR`). Agent names may use hyphens or underscores.

## Install: `tabs_install.sh`

Warp loads Tab Configs from a per-platform directory. `tabs_install.sh`
detects the platform (same logic as `agents_start.sh`) and installs every
`tab_configs/*.toml` from this repo into the right one:

| Platform | Default destination |
|---|---|
| macOS (stable) | `$HOME/.warp/tab_configs/` |
| Linux | `${XDG_DATA_HOME:-$HOME/.local/share}/warp-terminal/tab_configs/` |
| Windows (Git Bash/MSYS) | `%APPDATA%\warp\Warp\data\tab_configs\` |
| (any) override | `TAB_CONFIGS_DIR=...` |

```bash
$PI_FLEET_KIT_HOME/pi-fleet-kit/warp/tabs_install.sh
```

Usage:

| Invocation | Behavior |
|---|---|
| `tabs_install.sh` | Copy configs, skipping files already identical in the destination |
| `tabs_install.sh -f` | Force overwrite, even if the destination copy is identical |
| `TAB_CONFIGS_DIR=... tabs_install.sh` | Install into a custom directory instead of the default |

The script is idempotent — re-running after editing a `.toml` in this repo
only copies the files that changed. Existing configs in the destination
that aren't part of this repo are left untouched.

To target a non-default location, set `TAB_CONFIGS_DIR`:

```bash
TAB_CONFIGS_DIR=$HOME/.warp-preview/tab_configs $PI_FLEET_KIT_HOME/pi-fleet-kit/warp/tabs_install.sh
```

Warp Preview (macOS) reads `$HOME/.warp-preview/tab_configs/` — the same
override covers it.

Newly added files appear in the `+` menu automatically — no restart needed.

## Fleet app: Dock icon with running dot (`build_fleet_app.sh`)

A plain one-shot launcher (e.g. an Automator app) exits immediately after the
click — so the Dock never shows the standard black dot for a running
application, and a click while it "runs" cannot be handled. osacompile
applets have the same flaw: they are not stay-open by default and quit as
soon as the run handler returns. The builder therefore compiles a tiny
**native Swift app** (using `swiftc` from the Xcode Command Line Tools):

```bash
$PI_FLEET_KIT_HOME/pi-fleet-kit/warp/build_fleet_app.sh            # builds into $HOME/Applications
$PI_FLEET_KIT_HOME/pi-fleet-kit/warp/build_fleet_app.sh /Applications
```

Behavior:

- **Every click converges the fleet** — launch and Dock-click-while-running
  (`applicationShouldHandleReopen`) both run `agents_start.sh` (missing
  agents added, running ones skipped, orphans healed).
- **Black dot while the fleet runs** — the app stays open as long as any
  agent container is up.
- **Dot disappears when the fleet stops** — the app auto-quits ~60s after
  the last agent stops (grace period, also covering slow container boot).

If `swiftc` is missing the builder falls back to an osacompile applet that
can launch the fleet but will not stay running (no dot, no click-while-
running). Install the Command Line Tools (`xcode-select --install`) and
rebuild for the full behavior.

After building, remove any previous launcher app from the Dock and drag
`Pi Agent Fleet.app` in. The icon is generated from
`AI-agent-fleet-Icon-rounded.png` (the artwork with proper macOS-style
transparent rounded corners; falls back to `AI-agent-fleet-Icon.png` if
absent) — re-run the builder to refresh it after changing the artwork.
If Finder shows a stale icon, rebuild and run `killall Dock`.

## Open via URI scheme

Any config can also be opened without the menu, e.g. from a script or
Raycast/Alfred launcher:

```bash
open "warp://tab_config/pi_personal"            # new tab in focused window
open "warp://tab_config/pi_personal?new_window=true"  # new window
```

## Diagnose: `fleet_doctor.sh`

When a closed tab's agent does not come back up, this read-only diagnostic
prints the full state chain — docker binary used, heartbeat file and its
recorded PID (alive/dead/zombie), `agent_run.sh --check` result, containers
for the agent, docker reachability, compose file presence, and all
heartbeats. It never modifies anything:

```bash
$PI_FLEET_KIT_HOME/pi-fleet-kit/warp/fleet_doctor.sh pi-coding-1
```

Newly added files appear in the `+` menu automatically — no restart needed.

## Editing

- Edit the `.toml` files here, then re-run `tabs_install.sh` to sync the
  changes into Warp's config directory.
- Schema reference: [Tab Configs docs](https://docs.warp.dev/terminal/windows/tab-configs/)
  (panes, splits, parameters, shell overrides, etc.).
- Tip: right-click any tab in Warp and choose **Save as new config** to
  capture its current state as a new `.toml`.

### Restarting one agent, and why there is no `--fresh`

**No URI action closes, moves or renames a tab** — `warp://tab_config` and `warp://launch`
can only *open*. Three consequences, all by platform limit rather than by omission:

| Asked for | Reality |
|---|---|
| "restart the agent in the tab it already has" | **not expressible** — the tab's process *is* the attached docker client; stopping the container ends it and nothing can re-run it from outside |
| "`--fresh`: close the fleet tabs first" | **not expressible** — nothing can close a tab, and tab titles are not readable |
| "skip tabs the fleet did not create, by title" | **not expressible** — no titles |

Warp's product spec describes a local control CLI, `warpctrl` — `tab.list`, `tab.close`,
`tab.move`, `tab.rename`, plus window/pane equivalents — gated behind **Settings → Scripting**
(`warpdotdev/warp`, `specs/warp-control-cli/PRODUCT.md`), and its stable changelog records the
wrapper shipping in `2026.06.24`.

**That wrapper is not packaged on Stable.** Measured on build `0.2026.12.16.08.18.00` (Stable,
macOS): `/Applications/Warp.app/Contents/Resources/bin/` contains exactly one file, `oz` — no
`warpctrl` and no channel-suffixed variant. The discriminating detail is `oz` itself: it is
bundled *and* symlinked into `/usr/local/bin`, so the packaging and global-install mechanism
work; only `warpctrl` is absent.

Consequences, so nobody repeats the search:

- There is **no install path on Stable** — the Command Palette item cannot create a symlink to a
  file that is not there, and no amount of `PATH` or Spotlight searching will find it. A negative
  `mdfind` is not evidence either way; the `ls` above is.
- The Scripting toggle is therefore downstream: it cannot enable a surface the build does not
  contain. Check the bundle first, the settings pane second.
- **Preview is not a candidate either.** `script/macos/bundle` gates the feature per channel: only
  `RELEASE_CHANNEL = dev` adds `warp_control_cli` to `FEATURES`, and the wrapper is written only
  when that feature is present. Preview and Stable both omit it. So the trigger is not "a wrapper
  appears on Stable" — that is a proxy — but **`warp_control_cli` being enabled for a public
  channel**.
- There is **no standalone package** to install either: no cask, formula, npm or apt entry (Oz has
  all four) and no release assets. A standalone build target (`--artifact warpctrl`) exists but
  hard-errors without the feature and needs a running feature-enabled app to serve requests, so
  it is not a way around the gate.

If `warp_control_cli` is ever enabled for a public channel, this is what becomes possible, in the
order worth building it:

| First | Why |
|---|---|
| `tab.move` | repairs order **without `-R`** — no agent's turn killed to sort the bar |
| `tab.rename` | identity by our own marker instead of a title heuristic |
| `tab.close` | `--fresh` and a truthful `closed K` — each close **verified** with `tab.list`, because Warp's own warnings (running process, unsaved file, shared session) can *cancel* a close |

Until then, `-R` remains the order tool and old tabs are closed by hand. **Boundary, unchanged:**
`warpctrl` is same-user only with no inside/outside distinction, so an agent with host-exec on
the launcher host could close the operator's tabs — fleet agents run in containers without the
CLI and without host loopback, and must stay that way.

So the fleet does the two things it *can* do, and says so:

```bash
./warp/agent_run.sh --stop pi-review-2      # end that agent's container
./warp/agents_start.sh pi-review-2          # open its tab (new tab, canonical slot)
```
```bash
./warp/agents_start.sh -R                   # the whole fleet: stop every container,
                                            # reopen in canonical order
```

`-R` is the closest equivalent to "close and reopen": every container is stopped, every
tab is opened fresh, and **the old tabs are left dead on screen** — the script prints that,
because a finished process in a tab looks exactly like a crash. Close them by hand.

What *is* idempotent: **no second tab is ever opened for an agent** that is running or
mid-launch (`warp/fleet_claim.sh`): a repeated start is a no-op in containers, and the
summary reports why each agent was skipped rather than calling them all "already running".

### Tab order is fixed, and it is a property of the fleet

Warp can only **append** tabs, so the tab order IS the order the launcher opens them
in. `agents_start.sh` therefore has a single ordered list, `FLEET_ORDER`:

```text
pi-fleet-kit
pi-developer-1  pi-coding-1  pi-review-1  pi-testing-1     ← team 1, tester last
pi-developer-2  pi-coding-2  pi-review-2  pi-testing-2     ← team 2, same order
pi-research     pi-personal
pi-worker-a … pi-worker-d                                  ← the pool, own group, own window
```

**This list is not kept in the launcher.** It is `compose.yml`'s service order — the
launcher derives it, the registry generator reads the same file, and the order test proves
they agree. Reordering the service stanzas is therefore the *only* way to change the tab
order, and it cannot drift from the registry: not because two lists are kept in step, but
because there is one list.

Consequences worth knowing:

- **A requested subset keeps its normal slots.** `agents_start.sh pi-review-1
  pi-coding-1` opens `pi-coding-1` first — the layout belongs to the fleet, not to
  the command line that asked for it.
- **`--order` shows what a call would do**, and touches nothing (no lock, no markers,
  no containers): `agents_start.sh --order pi-review-1 pi-coding-1`.
- **Only `-R` can restore the order** once tabs are out of sequence, because Warp
  cannot move an existing tab. Opening a missing agent appends it at the end.
- `tests/fleet-order.test.sh` pins the order *and* guards the drift that matters: the
  list must contain exactly the agents `compose.yml` defines, so adding an agent
  without giving it a slot is a test failure rather than a silently unknown name.

### Order is the placement rule

`warp://launch` creates a **new window** and focuses it; every `warp://tab_config`
after it opens a tab in the **active** window. So the launcher opens every
non-worker agent **first** (they land in the main window) and the pool **last** (its
own window, its own group). Opening the group first — which the launcher used to do —
pulled the whole fleet into the workers window, and that is why agents ended up in
the wrong group on restart.

The one case the launcher cannot control: a **second** pass with the pool already up
and a non-worker missing. That tab opens in whatever window is active, and if that is
the workers window it must be dragged back. The summary says where each kind went.

## The fleet launcher opens the pool as a group

`agents_start.sh` (and therefore the Dock app built by `build_fleet_app.sh`,
which only calls it) opens the **whole** worker pool with one
`warp://launch/Pi%20workers` call when all four tabs are missing — so the pool
arrives as a **group**, in its own window, instead of four loose tabs.

| Situation | Behaviour |
|---|---|
| pool entirely absent | one launch URI → group "Workers", 4 tabs, new window |
| some worker tabs already up | the missing ones open **flat** (reopening the config would duplicate running agents) + a hint on how to regroup |
| `-G` | always flat: the pool is opened as four individual tabs |
| the URI resolves to nothing | three forms are tried (name, filename, path); then the tabs are opened flat and the summary **says so** — a silent half-launch is the one outcome this avoids |

Why a new window: Warp restores a group only on the launch path that creates a
window (see below). There is no URI to put a single existing tab into a group
(`warpdotdev/warp#16256`), and a `group:` key in a Tab Config is parsed but
ignored on stable builds (`#17105`).

## When the tabs open but the GROUP does not

**Symptom:** the four `pi-worker-*` tabs open and run correctly, but sit as
individual tabs in the tab bar instead of inside a **Workers** group.

**Cause, confirmed on Warp `0.2026.12.16.08.18`:** it is the **launch path**.
Launching the configuration with `⌘+Enter` on the palette — Warp's *"launch a
single-window config into the active window"* shortcut — appends the tabs to the
current window through a path that does **not** restore tab groups. The same file
opened as a **new window** groups all four tabs correctly.

```text
⌘+Enter  (into the active window)  → 4 flat tabs, no group   ← the trap
Enter    / File → Launch Configurations  → group "Workers", 4 tabs
```

This is why the config looked wrong for so long: the file was right the whole
time, and Warp fails the shortcut path **silently**. Everything below ranks the
remaining causes, which were ruled out here in this order.

| # | Cause | Status on this fleet | Distinguishing test |
|---|---|---|---|
| 1 | **launch path** — `⌘+Enter` into the active window | **CONFIRMED** (Warp 0.2026.12.16): group appears only via a new window | open with `Enter` / **File → Launch Configurations** |
| 2 | Warp build older than **2026.09.16**, the release that added *"tab group persistence to (legacy) launch configurations"* — before it `group:` / `tab_groups:` are parsed and **ignored** (the GroupedTabs flag is not the variable: stable since 2026-06-30, `warpdotdev/warp#13230`) | ruled out — build is 2026.12.16 | `bash warp/diagnose-tab-groups.sh` reads your bundle version |
| 3 | a **stale or duplicate** config with the same `name:` — the palette lists both and the old one is chosen | ruled out — one file | the script flags duplicate names |
| 4 | the file drifted (index out of range, group split by another tab, empty group) | ruled out — validator passes | `./warp/tabs_install.sh` names the defect |
| 5 | an attribute beyond the documented minimum (`pinned: true`) | not needed — grouping works | not reached |

Run `bash warp/diagnose-tab-groups.sh` for 2–4 in one report, and
`bash warp/diagnose-tab-groups.sh --compare <file-saved-by-warp.yaml>` to diff
this build's own schema against ours (Command Palette → *Save New Launch
Configuration* with a group open). The version comparison has a self-test:
`--self-test`.

### Reporting it upstream

Warp's `⌘+Enter` path and the new-window path disagree about tab groups, and
`#14624` was about the same area (saved configs opening flat). A minimal report:

```text
Warp 0.2026.12.16.08.18.00 (macOS, stable channel)

Launch configurations do not restore tab groups when launched INTO the active
window with ⌘+Enter from the palette. The identical file opened as a new window
(File → Launch Configurations, or Enter on the palette) groups its tabs
correctly.

Repro: a single-window config with
  windows[0].tabs[i].group: 0 and windows[0].tab_groups: [{name: X}]
1. open it with ⌘+Enter → tabs are flat, no group
2. open it as a new window → group X contains all tabs

Expected: both paths restore the group, or the shortcut is documented as
group-dropping. Related: #13898, #14624.
```
