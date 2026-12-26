#!/usr/bin/env bash
# agents_start.sh — start (or reorder) the Pi fleet's Warp tabs.
#
# USAGE
#   agents_start.sh [options] [agent ...]
#
#   No agent names  → the whole fleet, in the canonical tab order.
#   Agent names     → only those agents, each in its NORMAL slot — the layout
#                     belongs to the fleet, not to the command line
#                     (`agents_start.sh pi-review-1 pi-coding-1` opens coding-1
#                     first). Hyphens or underscores both work.
#
# OPTIONS
#   -w            Open tabs in a NEW Warp window (default: the focused window;
#                 one is created anyway if none is open).
#   -n            Skip the tab-config install step (already installed).
#   -R            REORDER: stop every agent container, then reopen all tabs in
#                 the canonical order. Warp only APPENDS tabs and cannot move
#                 one, so this is the only way back once the bar is out of
#                 sequence. Sessions stay on disk (`--continue` resumes them);
#                 the OLD tabs are left dead on screen — close them by hand.
#   -G            Open the worker tabs FLAT, outside their group. By default the
#                 four pi-worker-* tabs are ONE TAB GROUP ("Pi workers") in their
#                 own window: Warp's launch configurations are the only artifact
#                 that creates groups, and only in a NEW window.
#   --order       Print the tab order this call WOULD use and exit. No tabs, no
#                 containers, no lock:
#                   agents_start.sh --order pi-review-1 pi-coding-1
#                   pi-coding-1
#                   pi-review-1
#   -h, --help    Print this help and exit.
#
# ENVIRONMENT
#   PI_HEARTBEAT_DIR     Where launch claims and heartbeats live. Default: the
#                        checkout's .pi-agent-fleet, deliberately NOT derived from
#                        $HOME or PI_FLEET_KIT_HOME — those differ between a Dock
#                        launch and a shell launch, and when they did, both
#                        contexts opened a full set of tabs.
#   PI_LAUNCH_DEBOUNCE   Seconds a just-opened tab counts as "still booting"
#                        (default 90). Within that window its agent is skipped.
#   PI_COMPOSE_FILE      The compose file (default: the checkout's compose.yml).
#   PI_COMPOSE_EXTRA     The external skills overlay (default:
#                        compose.extra.yml beside it). When present it is
#                        checked BEFORE any tab opens, and a violation — or an
#                        inability to check — aborts the launch.
#   PI_FLEET_KIT_HOME    Used by the compose file and by agent_run.sh, not here.
#
# WHAT IT GUARANTEES
#   - One tab per agent: a running container, a live launch claim and a
#     just-opened marker all suppress a second tab (warp/fleet_claim.sh).
#   - Canonical order: the tab order IS compose.yml's service order (FLEET_ORDER is
#     derived from it, never kept by hand), so the registry and the tabs cannot
#     disagree. Reordering the stanzas reorders both. tests/fleet-order.test.sh
#     pins the expected order and proves the derivation.
#   - Convergence: every click ends with every requested agent running exactly
#     once, verified at the end; failures are reported loudly, never silently.
#
# EXAMPLES
#   agents_start.sh                     # the fleet, in order
#   agents_start.sh -w pi-testing-1     # one agent, in a new window
#   agents_start.sh -R                  # order was lost: stop everything, reopen
#   agents_start.sh --order             # what would be opened, and in what order
#
#   Re-opening a tab is how a change goes live: extensions, the model allowlist
#   and the skills overlay are all read at container start. After a `git pull`,
#   `-R` applies them to the whole fleet at once.

set -euo pipefail

WARP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# FLEET_ORDER is the TAB ORDER. It is NOT kept here: it is read from compose.yml,
# where the service stanzas ARE the order — one source, and the same file the registry
# generator reads, so the two consumers can never disagree again (they did: the
# registry followed compose while the launcher followed a hand-kept list).
#
# Service order in compose is semantically free: it changes no container, name, volume
# or network. Reordering the stanzas reorders the tabs, the registry and --order at once.
#
# Agents are the services that mount /workspace — the same rule every checker in this
# repo uses. Workers come last because they open as their own group in their own window
# (see the launch-configuration note below).
FLEET_ORDER=()
while IFS= read -r _agent; do
  [[ -n "$_agent" ]] && FLEET_ORDER+=("$_agent")
done < <(awk '
  /^volumes:/ { sec = "volumes"; next }
  sec != "volumes" && /^  [a-z0-9-]+:$/ { if (svc != "" && ws) print svc; svc = $1; sub(/:$/, "", svc); ws = 0; next }
  sec != "volumes" && svc != "" && /pi-agents\// && /:\/workspace/ { ws = 1 }
  END { if (svc != "" && ws) print svc }
' "$WARP_DIR/../compose.yml")
unset _agent
if (( ${#FLEET_ORDER[@]} == 0 )); then
  echo "error: no agents found in $WARP_DIR/../compose.yml — refusing to launch nothing" >&2
  exit 1
fi
ALL_AGENTS=("${FLEET_ORDER[@]}")

NEW_WINDOW=0
NO_INSTALL=0
REORDER=0
FLAT_GROUP=0
PRINT_ORDER=0
SHOW_HELP=0
_keep=()
for _arg in "$@"; do
  case "$_arg" in
    --order) PRINT_ORDER=1 ;;
    --help)  SHOW_HELP=1 ;;
    *)       _keep+=("$_arg") ;;
  esac
done
set -- ${_keep[@]+"${_keep[@]}"}
unset _arg _keep

# The worker pool is a TAB GROUP, not four loose tabs: Warp has no URI to put a
# single tab into a group (issue #16256), and a `group:` key in a Tab Config is
# parsed but ignored on stable builds (#17105). Only a launch configuration
# creates a group, and it only restores one in a NEW window — which is why the
# workers open in their own window.
LAUNCH_CONFIG_NAME="Pi workers"
WORKERS=()
for _a in "${ALL_AGENTS[@]}"; do
  [[ "$_a" == pi-worker-* ]] && WORKERS+=("$_a")
done
unset _a

usage() {
  # every leading comment line after the shebang, whatever the header length
  # (the range was hardcoded once and silently truncated the options list)
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' \
    "${BASH_SOURCE[0]}"
}

if (( SHOW_HELP )); then usage; exit 0; fi

while getopts ":wnRGh" opt; do
  case "$opt" in
    w) NEW_WINDOW=1 ;;
    n) NO_INSTALL=1 ;;
    R) REORDER=1 ;;
    G) FLAT_GROUP=1 ;;
    h) usage; exit 0 ;;
    *) echo "unknown option '-${OPTARG:-$opt}' — run '$0 --help' for the full list" >&2; exit 1 ;;
  esac
done
shift $((OPTIND - 1))

# Normalize names (underscores -> hyphens) and build the selection.
# NOTE: no `declare -A` here — macOS still ships bash 3.2, which lacks
# associative arrays.
# Portable file mtime (macOS stat -f %m, GNU stat -c %Y).
file_mtime() {
  local t=""
  t="$(stat -f %m "$1" 2>/dev/null || true)"
  case "$t" in ''|*[!0-9]*) t="$(stat -c %Y "$1" 2>/dev/null || true)" ;; esac
  case "$t" in ''|*[!0-9]*) t=0 ;; esac
  echo "$t"
}

# Fleet-launch mutual exclusion. Two Dock clicks (or a click while a previous
# pass is still opening tabs) used to run two passes concurrently: both saw
# "container not up yet" and both opened a tab for the same agent — the second
# tab's agent_run.sh then failed (duplicate container) and the user saw a red
# tab. Warp exposes no API to enumerate its tabs, so exclusion + debounce is
# the only reliable equivalent of "a tab with this name already exists".
# mkdir is atomic and portable (macOS has no flock(1)).
# shellcheck source=warp/fleet_claim.sh
. "$WARP_DIR/fleet_claim.sh"
# ONE state directory, derived from this file's location (fleet_state_dir), so a
# Dock launch and a shell launch cannot end up with separate locks/heartbeats.
HB_DIR="$(fleet_state_dir)"
LOCK_DIR="$HB_DIR/launch.lock"
LOCK_MAX_AGE=180          # a lock older than this is stale (killed launcher)
LAUNCH_DEBOUNCE="${PI_LAUNCH_DEBOUNCE:-90}"   # seconds a just-opened tab counts as "launching"
FC_DEBOUNCE="$LAUNCH_DEBOUNCE"

acquire_launch_lock() {
  local waited=0 pid age mtime
  # The lock lives in HB_DIR: if the directory itself does not exist yet (fresh
  # machine, cleaned ~), mkdir of the LOCK can never succeed — and with a mtime
  # of "unknown" every pass looked stale, so the loop spun forever without ever
  # counting a wait. Both are fixed here: create the parent, and only reclaim a
  # lock whose age is KNOWN to be too old.
  mkdir -p "$HB_DIR" 2>/dev/null || {
    echo "cannot create $HB_DIR — refusing to launch without the launch lock" >&2
    return 1
  }
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
    mtime="$(file_mtime "$LOCK_DIR")"
    age=0
    [[ "$mtime" != "0" ]] && age=$(( $(date +%s) - mtime ))
    if [[ -n "${pid:-}" ]] && ! kill -0 "$pid" 2>/dev/null; then
      rm -rf "$LOCK_DIR"; continue        # owner died: reclaim
    fi
    if (( mtime != 0 && age > LOCK_MAX_AGE )); then
      rm -rf "$LOCK_DIR"; continue        # stale lock (age known)
    fi
    # Live owner, or an mtime we cannot read: wait, and give up after 20s.
    if (( waited >= 20 )); then
      echo "another fleet launch is in progress (lock: $LOCK_DIR) — not starting a second pass" >&2
      return 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
  echo "$$" > "$LOCK_DIR/pid"
  trap 'rm -rf "$LOCK_DIR"' EXIT INT TERM
  return 0
}

# A tab opened moments ago has no container yet: without this, any click in
# that window opens a duplicate tab. The marker is per agent and refreshed on
# every open.
launch_marker() { fc_debounce_file "$HB_DIR" "$1"; }
recently_launched() { fc_debounce_live "$HB_DIR" "$1"; }
# A tab that is INSIDE agent_run.sh right now (image pull, workspace clone,
# credential refresh) has no container and no heartbeat yet: the claim is the only
# evidence, and without it a restart opens a second tab for the same agent.
being_launched() { fc_claim_live "$HB_DIR" "$1"; }

# Canonical order, always: a requested subset occupies its normal slots, so
# `agents_start.sh pi-review-1 pi-coding-1` opens coding-1 first — the layout is a
# property of the fleet, not of the command line that asked for it.
sort_by_fleet_order() {
  local out=() want a
  for a in "${FLEET_ORDER[@]}"; do
    for want in "$@"; do
      [[ "$a" == "$want" ]] && out+=("$a")
    done
  done
  printf '%s\n' "${out[@]}"
}

known_agent() {
  local n="$1" a
  for a in "${ALL_AGENTS[@]}"; do [[ "$a" == "$n" ]] && return 0; done
  return 1
}
agents=()
if (( $# )); then
  for arg in "$@"; do
    [[ "$arg" == "--order" ]] && continue
    name="${arg//_/-}"
    if ! known_agent "$name"; then
      echo "error: unknown agent '$arg' (expected one of: ${ALL_AGENTS[*]})" >&2
      exit 1
    fi
    agents+=("$name")
  done
else
  agents=("${ALL_AGENTS[@]}")
fi

# canonical order for every path (subset or full fleet)
if (( ${#agents[@]} )); then
  _ordered="$(sort_by_fleet_order "${agents[@]}")"
  agents=()
  while IFS= read -r _a; do
    [[ -n "$_a" ]] && agents+=("$_a")
  done <<< "$_ordered"
  unset _a _ordered
fi

if (( PRINT_ORDER )); then
  printf '%s\n' "${agents[@]}"
  exit 0
fi

# --- Platform helpers -------------------------------------------------------

OS="$(uname -s)"

default_tab_configs_dir() {
  case "$OS" in
    Darwin) echo "$HOME/.warp/tab_configs" ;;
    Linux)  echo "${XDG_DATA_HOME:-$HOME/.local/share}/warp-terminal/tab_configs" ;;
    MINGW*|MSYS*|CYGWIN*)
      # Windows (Git Bash / MSYS); %APPDATA%\warp\Warp\data\tab_configs\
      printf '%s\n' "${APPDATA}\\warp\\Warp\\data\\tab_configs" ;;
    *) echo "" ;;
  esac
}

default_launch_configs_dir() {
  case "$OS" in
    Darwin) echo "$HOME/.warp/launch_configurations" ;;
    Linux)  echo "${XDG_DATA_HOME:-$HOME/.local/share}/warp-terminal/launch_configurations" ;;
    MINGW*|MSYS*|CYGWIN*) printf '%s\n' "${APPDATA}\\warp\\Warp\\data\\launch_configurations" ;;
    *) echo "" ;;
  esac
}

# Path of the installed "Pi workers" launch configuration, or empty.
# Found by its `name:` field, NOT by its filename: the repo ships
# `workers.yaml` while the configuration is named "Pi workers", and Warp's own
# issues disagree about whether the URI wants the name or the path (#15003,
# #6303). Matching the name here is what makes the URI attempts below possible.
launch_config_file() {
  local dest; dest="${LAUNCH_CONFIGS_DIR:-$(default_launch_configs_dir)}"
  [[ -n "$dest" && -d "$dest" ]] || return 1
  local f
  for f in "$dest"/*.yaml "$dest"/*.yml; do
    [[ -e "$f" ]] || continue
    if [[ "$(awk -F': *' '/^name:/{print $2; exit}' "$f")" == "$LAUNCH_CONFIG_NAME" ]]; then
      printf '%s\n' "$f"
      return 0
    fi
  done
  return 1
}

launch_config_installed() {
  launch_config_file >/dev/null 2>&1
}

open_uri() {
  local uri="$1"
  case "$OS" in
    Darwin)
      if command -v open >/dev/null; then open "$uri"; else echo "error: 'open' not found" >&2; return 1; fi ;;
    Linux)
      if command -v xdg-open >/dev/null; then xdg-open "$uri"; else echo "error: 'xdg-open' not found (install xdg-utils)" >&2; return 1; fi ;;
    MINGW*|MSYS*|CYGWIN*) start "" "$uri" ;;
    *) echo "error: unsupported platform '$OS' — open $uri manually" >&2; return 1 ;;
  esac
}

# --- 1. Install tab configs (idempotent) ------------------------------------

if (( ! NO_INSTALL )); then
  dest="${TAB_CONFIGS_DIR:-$(default_tab_configs_dir)}"
  if [[ -z "$dest" ]]; then
    echo "warning: unknown platform for tab-config dir; set TAB_CONFIGS_DIR and rerun tabs_install.sh" >&2
  else
    echo "Installing tab configs (if changed) into: $dest"
    TAB_CONFIGS_DIR="$dest" "$WARP_DIR/tabs_install.sh"
  fi
fi

# --- 1b. The external skills overlay must be SAFE before any tab opens -------
# It is a capability channel (docs/extra-skills.md §4): a file that can add a mount
# can add the docker socket. Refuse to launch on a violation, AND on "could not
# check" — the three-outcome rule: unverified is not fine.
COMPOSE_EXTRA="${PI_COMPOSE_EXTRA:-$(dirname "${PI_COMPOSE_FILE:-$WARP_DIR/../compose.yml}")/compose.extra.yml}"
if [[ -f "$COMPOSE_EXTRA" ]]; then
  extra_out="$("$WARP_DIR/../utils/check-compose-extra.sh" "${PI_COMPOSE_FILE:-$WARP_DIR/../compose.yml}" "$COMPOSE_EXTRA" 2>&1)"
  rc=$?
  if (( rc != 0 )); then
    echo "$extra_out" >&2
    if (( rc == 2 )); then
      echo "error: could not verify $COMPOSE_EXTRA — refusing to launch unchecked" >&2
    else
      echo "error: $COMPOSE_EXTRA violates the overlay rules — refusing to launch" >&2
    fi
    echo "       fix it in R (rerun apply.sh) or remove the file." >&2
    exit 1
  fi
  echo "Extra skills: $(grep -c -- '- ' "$COMPOSE_EXTRA" 2>/dev/null || echo 0) mount(s) from $(basename "$COMPOSE_EXTRA")"
fi

# --- 1c. Stale tab configs cannot relaunch (docs/restart.md D1) --------------
# A config installed before the wrapper runs agent_run.sh directly, so its tab dies with
# the agent and a restart request silently does nothing. Name it here, once, instead of
# letting the operator discover it when a restart does not happen.
if (( ! NO_INSTALL )) || [[ -n "${TAB_CONFIGS_DIR:-}${PI_TAB_CONFIGS_DIR:-}" ]]; then
  cfg_dir="${TAB_CONFIGS_DIR:-${PI_TAB_CONFIGS_DIR:-$(default_tab_configs_dir)}}"
  stale=0
  for f in "$cfg_dir"/*.toml; do
    [[ -e "$f" ]] || continue
    grep -q "generated-by: agent_watch" "$f" || stale=$((stale + 1))
  done
  (( stale > 0 )) && echo "warning: $stale tab config(s) predate the restart wrapper — run tabs_install.sh, then reopen those tabs"
fi

# --- 2. Open one tab per agent ----------------------------------------------

# Bring the running Warp window to the front (no new window, no new tab).
focus_warp() {
  case "$OS" in
    Darwin) open -a Warp >/dev/null 2>&1 || true ;;
    Linux)  if command -v wmctrl >/dev/null 2>&1; then wmctrl -xa Warp >/dev/null 2>&1 || true; fi ;;
    *) true ;;
  esac
}

# True if a container for this agent is already up (i.e. its tab is already
# open). Delegates to agent_run.sh --check, which is strictly READ-ONLY: it
# only reports state (with the robust docker lookup, needed because
# launchers like Automator apps run this script with a minimal PATH).
# Container removal happens exclusively in agent_run.sh's launch path, and
# there only for the agent being launched — a click can thus never destroy
# other agents' healthy tabs.
# Takes the agent name as $1 — it used to read the global $agent, which worked
# only because every caller happened to be the loop that sets it; any call from
# elsewhere died on "agent: unbound variable" under set -u.
agent_running() {
  "$WARP_DIR/agent_run.sh" --check "$1" >/dev/null 2>&1
}

# --- Reorder mode: stop the fleet first, then reopen everything in order -----

if (( REORDER )); then
  echo "Reordering: stopping all agent containers (sessions kept on disk;"
  echo "tabs will resume them via --continue)."
  for agent in "${agents[@]}"; do
    "$WARP_DIR/agent_run.sh" --stop "$agent"
    # the containers are gone on purpose, so the "just opened" markers must go too
    fc_forget "$HB_DIR" "$agent"
  done
fi

acquire_launch_lock || exit 0

# The worker pool is opened as ONE launch configuration (a single tab group)
# when the whole pool is absent — that is the only shape Warp can group. If any
# worker tab is already open, reopening the configuration would duplicate those
# agents (two tabs, two containers for one agent), so the missing ones are
# opened individually and the user is told how to regroup.
worker_group_wanted() {
  (( FLAT_GROUP == 0 )) || return 1
  launch_config_installed || return 1
  local w
  for w in "${WORKERS[@]}"; do
    # only if the pool is part of what this call is asked to bring up
    local requested=0 a
    for a in "${agents[@]}"; do [[ "$a" == "$w" ]] && requested=1; done
    (( requested )) || continue
    agent_running "$w" && return 1
    being_launched "$w" && return 1
    recently_launched "$w" && return 1
  done
  return 0
}

echo
echo "Opening agent tab(s) in Warp (skipping agents running or just launched):"
opened=0
skipped=0
skip_running=0
skip_launching=0
skip_debounce=0
skip_deferred=0
GROUP_PENDING=0
if worker_group_wanted; then GROUP_PENDING=1; fi
GROUP_DONE=0
GROUP_FAILED=0

# Open the four worker tabs as one group; verify they actually came up, and fall
# back to individual tabs if the URI did nothing (a launch configuration that
# Warp does not resolve fails silently).
open_worker_group() {
  local w up=0 attempt uri
  # Warp's docs say the launch URI takes a PATH, issue #15003 says it matches the
  # yaml `name:` field, and #6303 says it needs the filename to equal `name:`.
  # Rather than betting on one reading, try both and then VERIFY: the pool is up
  # or it is not, and the second form costs one `open`.
  local file base dir
  file="$(launch_config_file)"
  base="$(basename "$file")"
  dir="$(dirname "$file")"
  local uris=(
    "warp://launch/${LAUNCH_CONFIG_NAME// /%20}"
    "warp://launch/${base// /%20}"
    "warp://launch/${dir#/}/${base// /%20}"
  )
  echo "  group:    ${WORKERS[*]}  (${uris[0]})"
  mkdir -p "$HB_DIR" 2>/dev/null || true
  for attempt in "${uris[@]}"; do
    open_uri "$attempt" || { echo "  FAILED:   $attempt" >&2; continue; }
    # Warp opens the configuration in a new window; its four tabs then run
    # agent_run.sh. Give them a few seconds before concluding it did nothing.
    local i
    for i in 1 2 3 4 5 6 7 8; do
      for w in "${WORKERS[@]}"; do agent_running "$w" && up=1; done
      (( up )) && break
      sleep 1
    done
    (( up )) && break
    echo "  retry:    that URI resolved to nothing; trying the path form" >&2
  done
  if (( up )); then
    # only now: a marker says "a tab was just opened for this agent", and
    # touching them on a failed attempt would make the fallback below skip the
    # workers for LAUNCH_DEBOUNCE seconds — opening nothing at all.
    for w in "${WORKERS[@]}"; do touch "$(launch_marker "$w")" 2>/dev/null || true; done
    echo "  started:  worker pool as tab group \"$LAUNCH_CONFIG_NAME\" (4 tabs, new window)"
    GROUP_DONE=1
    return 0
  fi
  GROUP_FAILED=1
  echo "  WARNING:  no launch URI opened the group — Warp did not resolve" >&2
  echo "            \"$LAUNCH_CONFIG_NAME\"; opening the four tabs flat instead" >&2
  return 1
}

# ORDER MATTERS AND IS THE WHOLE FIX: `warp://launch` creates a NEW WINDOW and
# focuses it, and every `warp://tab_config` after it opens a tab in the ACTIVE
# window. Opening the group first therefore pulled every non-worker agent into the
# workers window. Non-workers first (main window), the group last (its own window).
for agent in "${agents[@]}"; do
  if agent_running "$agent"; then
    echo "  skipped:  $agent (already running in an open tab)"
    skipped=$((skipped + 1)); skip_running=$((skip_running + 1))
    continue
  fi
  if being_launched "$agent"; then
    echo "  skipped:  $agent (a tab is launching it right now — $(fc_claim_owner "$HB_DIR" "$agent"))"
    skipped=$((skipped + 1)); skip_launching=$((skip_launching + 1))
    continue
  fi
  if recently_launched "$agent"; then
    echo "  skipped:  $agent (a tab was opened <${LAUNCH_DEBOUNCE}s ago — still booting)"
    skipped=$((skipped + 1)); skip_debounce=$((skip_debounce + 1))
    continue
  fi
  # the pool is opened as ONE group after this loop (see the order note above)
  if (( GROUP_PENDING )) && [[ "$agent" == pi-worker-* ]]; then
    echo "  deferred: $agent (opened with the \"$LAUNCH_CONFIG_NAME\" group at the end)"
    skipped=$((skipped + 1)); skip_deferred=$((skip_deferred + 1))
    continue
  fi
  uri="warp://tab_config/${agent//-/_}"
  (( NEW_WINDOW )) && uri="$uri?new_window=true"
  if open_uri "$uri"; then
    echo "  started:  $agent  ($uri)"
    mkdir -p "$HB_DIR" 2>/dev/null || true
    touch "$(launch_marker "$agent")" 2>/dev/null || true
    opened=$((opened + 1))
    # Brief pause so Warp processes the URIs in the order they are opened
    # (otherwise rapid-fire opens can land out of order).
    (( opened > 1 || skipped > 0 )) && sleep 0.7
  else
    echo "  FAILED:  $agent" >&2
  fi
done

# --- the pool, last: its own window, its own group --------------------------
if (( GROUP_PENDING )); then
  if ! open_worker_group; then
    GROUP_PENDING=0
    echo "  falling back to individual worker tabs:"
    for agent in "${WORKERS[@]}"; do
      agent_running "$agent" && continue
      being_launched "$agent" && { echo "  skipped:  $agent (a tab is launching it right now)"; continue; }
      uri="warp://tab_config/${agent//-/_}"
      if open_uri "$uri"; then
        echo "  started:  $agent  ($uri)"
        mkdir -p "$HB_DIR" 2>/dev/null || true
        touch "$(launch_marker "$agent")" 2>/dev/null || true
        opened=$((opened + 1))
        sleep 0.7
      else
        echo "  FAILED:  $agent" >&2
      fi
    done
  fi
fi

echo
echo "Launch state: $HB_DIR (shared by every launcher for this checkout)"
if (( REORDER )); then
  echo
  echo "Reorder done. New tabs are in compose.yml order at the end of the bar —"
  echo "close any old agent tabs left over (they now show a finished process)."
elif (( opened == 0 )); then
  echo "Nothing to do: every requested agent already has a running container — focusing"
  echo "Warp. No tab was opened, and none was closed (Warp cannot close a tab)."
  focus_warp
else
  # Truthful by construction: the fleet never opens a second tab for one agent, and
  # it cannot close a tab at all — so the line reports the reasons it HAS, and says
  # out loud what it did NOT do (warp/README.md, "Restarting one agent").
  reasons=""
  sep=""
  if (( skip_running ));   then reasons="${reasons}${sep}${skip_running} running";        sep=", "; fi
  if (( skip_launching )); then reasons="${reasons}${sep}${skip_launching} launching now"; sep=", "; fi
  if (( skip_debounce ));  then reasons="${reasons}${sep}${skip_debounce} opened moments ago"; sep=", "; fi
  if (( skip_deferred ));  then reasons="${reasons}${sep}${skip_deferred} in the worker group"; sep=", "; fi
  why=""
  if [ -n "$reasons" ]; then why=" ($reasons)"; fi
  echo "Done: $opened opened, $skipped skipped${why}."
  echo "Nothing was closed: Warp cannot close a tab. Existing tabs stay where they are,"
  echo "and a tab whose container was stopped now shows a finished process — close it by hand."
  if (( GROUP_DONE )); then
    echo "The worker pool is grouped (\"$LAUNCH_CONFIG_NAME\") in its own window."
    echo "Placement: every other agent opened in the ACTIVE window; the pool opened"
    echo "           last, in a NEW window — opening it first would have pulled the"
    echo "           rest of the fleet into the workers window."
  elif (( GROUP_FAILED )); then
    echo "WARNING: the worker tabs are FLAT — no launch URI resolved \"$LAUNCH_CONFIG_NAME\"."
    echo "         Group them with: Command Palette → Launch Configuration →"
    echo "         \"$LAUNCH_CONFIG_NAME\", opened as a NEW window (not ⌘+Enter)."
    echo "         If the entry is missing, run warp/tabs_install.sh."
  elif (( FLAT_GROUP == 0 )) && [[ ${#WORKERS[@]} -gt 0 ]]; then
    echo "Note: some worker tabs were already up, so the pool was not reopened as"
    echo "      a group (that would duplicate them). To regroup: stop the workers,"
    echo "      then ./agents_start.sh, or launch \"$LAUNCH_CONFIG_NAME\" from the"
    echo "      Command Palette into a new window."
  fi
  echo "Each new tab runs agent_run.sh: one instance per agent, last session resumed."

  # Convergence check: ANY click must end with every requested agent up in
  # exactly one tab. Tabs just opened need a moment to boot their container,
  # so poll for up to ~10s before reporting a failure.
  echo
  echo "Verifying every requested agent is up..."
  verified=0
  for _ in 1 2 3 4 5; do
    all_ok=1
    for a in "${agents[@]}"; do
      agent_running "$a" || all_ok=0
    done
    if (( all_ok )); then verified=1; break; fi
    sleep 2
  done
  if (( verified )); then
    echo "OK: all ${#agents[@]} requested agent(s) running, one instance each."
  else
    echo "WARNING: could not confirm some agent(s) are running — check their tabs for errors (docker down? image missing?)" >&2
  fi
fi
