#!/usr/bin/env bash
# Launch one Pi agent in its Docker sandbox — at most one instance per agent.
#
# Used by the Warp tab configs and agents_start.sh. If the agent is already
# running in an open tab, print a notice and exit instead of starting a
# second copy, so repeated launches never produce duplicate agent tabs or
# agent processes.
#
# How "already running in an open tab" is detected:
#   - Closing a Warp tab kills the docker *client* but NOT its container,
#     which keeps running headless (an "orphan"). A running container alone
#     therefore does NOT prove a tab is open.
#   - Before starting an agent, this script writes a heartbeat file
#     containing the docker client's PID and leaves a small background loop
#     watching that PID. The heartbeat is PID-based (not time-based): an
#     agent counts as "claimed by an open tab" only while its client PID is
#     still alive. Closing the tab kills the client, so the claim lapses
#     IMMEDIATELY — no staleness window.
#   - Before launching (or before reporting state with --check), EVERY
#     container for this agent that is not claimed by an open tab is removed
#     first: orphans left by closed tabs, duplicate instances from older
#     versions of this setup, and manual `docker compose run` sessions.
#     One click therefore converges to exactly one container per agent.
#   - The launched container also gets a fixed name (the agent's name) and
#     a fleet label, so even in a race (two tabs opening at once) Docker
#     itself refuses the duplicate container name.
#
# Usage:
#   agent_run.sh <agent>          # heal own unclaimed containers, then launch
#   agent_run.sh --check <agent>  # READ-ONLY: exit 0 if the agent is up in a
#                                 # tab, exit 1 if not — never removes anything
#   agent_run.sh --stop <agent>   # stop the agent: remove its containers and
#                                 # heartbeat (used by agents_start.sh -R)
#
# Healing (container removal) happens ONLY in the launch path, and only for
# the agent being launched. --check is used by agents_start.sh for ALL agents
# on every click, so it must be side-effect-free: a wrong negative there
# would otherwise destroy other agents' healthy containers.
#
# Docker is looked up on PATH *and* in the usual install locations: this
# script may be invoked from launchers (Automator apps, etc.) whose PATH
# does not include /usr/local/bin or /opt/homebrew/bin.

set -euo pipefail

WARP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="${PI_COMPOSE_FILE:-$WARP_DIR/../compose.yml}"
# The external skills overlay (docs/extra-skills.md): merged when present, found by
# PATH CONVENTION rather than an env var, because a Warp tab inherits Warp's
# environment and never sees an export from the launcher. Compose appends lists, so
# the overlay can only ADD mounts — never remove one declared here.
COMPOSE_EXTRA="${PI_COMPOSE_EXTRA:-$(dirname "$COMPOSE_FILE")/compose.extra.yml}"
COMPOSE_ARGS=(-f "$COMPOSE_FILE")
[[ -f "$COMPOSE_EXTRA" ]] && COMPOSE_ARGS+=(-f "$COMPOSE_EXTRA")
# Fleet root: the repo (pi-fleet-kit/), workspaces (pi-agents/), exchange
# dirs (pi-exchange/) and the signing key (.ssh/) all live under it.
FLEET_ROOT="${PI_FLEET_KIT_HOME:-$HOME}"
# shellcheck source=warp/fleet_claim.sh
. "$WARP_DIR/fleet_claim.sh"
# ONE state directory for every launcher of this checkout (see fleet_claim.sh):
# deriving it from $FLEET_ROOT/$HOME let a shell launch and a Dock launch keep
# separate claims, which is how two full sets of tabs used to appear.
HB_DIR="$(fleet_state_dir)"
FRESH_SECS=20   # claim needs a heartbeat touched within this window
                # (the tab's watcher refreshes every 5s; wide enough to
                # survive brief system stalls/sleep, tight enough to kill
                # PID-reuse false positives in seconds)
FLEET_LABEL="pi.agent.fleet=1"
ALL_AGENTS=(pi-fleet-kit pi-developer-1 pi-developer-2 pi-coding-1 pi-coding-2 pi-review-1 pi-review-2 pi-research pi-personal pi-testing-1 pi-testing-2 pi-worker-a pi-worker-b pi-worker-c pi-worker-d)

# --- Parse arguments ----------------------------------------------------------

CHECK_ONLY=0
STOP_ONLY=0
[[ "${1:-}" == "--check" ]] && { CHECK_ONLY=1; shift; }
[[ "${1:-}" == "--stop"  ]] && { STOP_ONLY=1; shift; }

[[ $# -eq 1 ]] || { echo "usage: $0 [--check] <agent>  (one of: ${ALL_AGENTS[*]})" >&2; exit 1; }
agent="${1//_/-}"
hb="$HB_DIR/heartbeat.$agent"

known_agent() {
  local a
  for a in "${ALL_AGENTS[@]}"; do [[ "$a" == "$agent" ]] && return 0; done
  return 1
}
known_agent || { echo "error: unknown agent '$agent' (expected one of: ${ALL_AGENTS[*]})" >&2; exit 1; }

# --- Locate docker (PATH may be minimal in launcher contexts) -----------------

docker_bin() {
  local p
  command -v docker >/dev/null 2>&1 && { command -v docker; return 0; }
  for p in /usr/local/bin/docker /opt/homebrew/bin/docker "$HOME/.docker/bin/docker" /usr/bin/docker; do
    [[ -x "$p" ]] && { echo "$p"; return 0; }
  done
  return 1
}
DOCKER="$(docker_bin)" || { echo "error: docker not found (is Docker Desktop installed?)" >&2; exit 1; }

# --- Ensure the Docker daemon is up -------------------------------------------

# After a host reboot the docker CLI is on PATH but the daemon is DOWN
# (Docker Desktop does not auto-launch headlessly): every docker call fails
# and the tab's agent never starts. So before anything else, probe the
# engine; if it does not answer, start the platform's daemon and wait for
# it. Applies to every mode (--check/--stop included): without the engine
# they cannot do their job anyway, and starting it is side-effect-free for
# containers.

docker_running() { "$DOCKER" info >/dev/null 2>&1; }

start_daemon() {
  case "$(uname -s)" in
    Darwin)
      # Docker Desktop (or OrbStack): `open` launches the app; the engine
      # answers seconds to a minute later. No .app => nothing to start.
      if [[ -d "/Applications/Docker.app" ]]; then
        open -a Docker 2>/dev/null || true
      elif [[ -d "$HOME/Applications/Docker.app" ]]; then
        open -a Docker 2>/dev/null || true
      elif [[ -d "/Applications/OrbStack.app" ]]; then
        open -a OrbStack 2>/dev/null || true
      fi
      ;;
    Linux)
      # Root may not be needed (docker group / rootless); try unprivileged
      # first, then passwordless sudo. Never prompt for a password here:
      # an interactive sudo inside a launcher hangs the tab.
      systemctl start docker 2>/dev/null \
        || sudo -n systemctl start docker 2>/dev/null \
        || service docker start 2>/dev/null \
        || true
      ;;
  esac
}

if ! docker_running; then
  echo "Docker daemon is not running — starting it (can take up to a minute after a reboot)..." >&2
  start_daemon
  waited=0
  until docker_running; do
    if (( waited >= 90 )); then
      echo "error: Docker daemon did not come up within 90s." >&2
      echo "  macOS: launch Docker Desktop manually, wait for the whale icon, then retry." >&2
      echo "  Linux: run 'sudo systemctl start docker', then retry." >&2
      exit 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
  echo "Docker daemon is up (waited ${waited}s)."
fi

# --- Container / heartbeat state ----------------------------------------------

# Running containers for this agent, all launchers / versions combined.
all_ids()   { "$DOCKER" ps --filter "label=com.docker.compose.service=$agent" --format '{{.ID}}' 2>/dev/null; }

# Running containers started by THIS launcher (fleet label).
fleet_ids() { "$DOCKER" ps --filter "label=com.docker.compose.service=$agent" --filter "label=$FLEET_LABEL" --format '{{.ID}}' 2>/dev/null; }

# Running container with the agent's fixed name, if any.
named_id()  { "$DOCKER" ps --filter "name=^${agent}$" --format '{{.ID}}' 2>/dev/null; }

# Container with the agent's fixed name in any state (created, exited).
named_exists() { [[ -n "$("$DOCKER" ps -a --filter "name=^${agent}$" --format '{{.ID}}' 2>/dev/null)" ]]; }

# True if the open tab's docker client (PID recorded in the heartbeat file)
# is still alive. PID-based: closing the tab kills the client, so the claim
# lapses immediately — no time window, no staleness race.
# Zombie-aware: a closed tab's client can linger as a ZOMBIE (dead but not
# yet reaped). Zombies still answer `kill -0` and show an empty `ps comm`,
# so both must be treated as DEAD — otherwise the claim would never lapse
# and the agent's tab could never be reopened. `ps -o state=` decides:
# empty (gone) or Z (zombie) => claim dead.
# ANY running container of the agent counts as evidence (not just fleet-
# labeled ones): containers predating the label scheme must not look
# "absent" and get destroyed; they just make the agent look busy.
heartbeat_alive() {
  [[ -f "$hb" ]] || return 1
  # mtime must be fresh: the tab's watcher touches it every 5s. A stale file
  # means the watcher is gone (tab closed / SIGKILLed) even if macOS has
  # since RECYCLED the recorded PID into some other process — the mtime
  # check defeats that false positive completely.
  local m
  m="$(file_mtime "$hb")"
  (( $(date +%s) - m <= FRESH_SECS )) || return 1
  local pid state comm
  pid="$(cat "$hb" 2>/dev/null || true)"
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  state="$(ps -p "$pid" -o state= 2>/dev/null || true)"
  case "$state" in ''|Z*) return 1 ;; esac   # gone or zombie => claim dead
  comm="$(ps -p "$pid" -o comm= 2>/dev/null || true)"
  [[ -z "$comm" || "$comm" == *docker* ]]
}

file_mtime() {  # portable; validates output (some stat builds print labels)
  local t=""
  t="$(stat -f %m "$1" 2>/dev/null || true)"
  case "$t" in ''|*[!0-9]*) t="$(stat -c %Y "$1" 2>/dev/null || true)" ;; esac
  case "$t" in ''|*[!0-9]*) t=0 ;; esac
  echo "$t"
}

# An open tab claims the agent: a live client + at least one container.
claimed() { heartbeat_alive && { [[ -n "$(fleet_ids)" ]] || [[ -n "$(all_ids)" ]]; }; }

# Agent is up (in a tab, or mid-launch: client alive + container exists).
agent_up() { heartbeat_alive && { [[ -n "$(fleet_ids)" ]] || [[ -n "$(all_ids)" ]] || named_exists; }; }

# --- Cleanup before launch ----------------------------------------------------

# Remove every container for this agent that is not claimed by an open tab:
#   - claimed: keep the tab's container, drop OTHER running duplicates
#     (legacy instances from older launcher versions, manual runs).
#   - unclaimed: drop ALL running containers (orphans, duplicates, manual).
#   - fixed-name leftovers in a non-running state (created, exited) are
#     removed only when NO live client claims the agent — a tab whose
#     container is still being created has a live client and is protected.
heal_unclaimed() {
  local id keep fleet_list in_fleet f
  if claimed; then
    keep="$(named_id)"
    fleet_list="$(fleet_ids)"
    for id in $(all_ids); do
      [[ "$id" == "$keep" ]] && continue
      in_fleet=0
      for f in $fleet_list; do [[ "$id" == "$f" ]] && { in_fleet=1; break; }; done
      (( in_fleet )) && continue   # our own container: keep
      echo "note: '$agent': removing duplicate container $id" >&2
      "$DOCKER" rm -f "$id" >/dev/null 2>&1 || true
    done
  else
    for id in $(all_ids); do
      echo "note: '$agent': removing unclaimed container $id (orphan / duplicate / manual run)" >&2
      "$DOCKER" rm -f "$id" >/dev/null 2>&1 || true
    done
  fi
  if [[ -z "$(named_id)" ]] && named_exists && ! heartbeat_alive; then
    "$DOCKER" rm -f "$agent" >/dev/null 2>&1 || true
  fi
}

# --- Run ----------------------------------------------------------------------

if (( CHECK_ONLY )); then
  # READ-ONLY: never heal from a check — agents_start.sh checks every agent
  # on every click, and a wrong negative here must not kill healthy tabs.
  agent_up && exit 0 || exit 1
fi

if (( STOP_ONLY )); then
  # Stop the agent: drop all its containers (any launcher/version) and the
  # heartbeat claim. Used by agents_start.sh -R (fleet reorder).
  for id in $(all_ids); do
    echo "  stopped:  $agent (container $id)" >&2
    "$DOCKER" rm -f "$id" >/dev/null 2>&1 || true
  done
  named_exists && { "$DOCKER" rm -f "$agent" >/dev/null 2>&1 || true; }
  rm -f "$hb" 2>/dev/null || true
  fc_forget "$HB_DIR" "$agent"
  exit 0
fi

# Launch path. Claim the agent BEFORE touching anything: two tabs opening at once
# both pass the "is a container up?" check (there is none yet) and both heal and
# launch, so one of them dies on the duplicate container name. The claim is the
# single-flight primitive; it covers the window the heartbeat cannot see.
if ! fc_claim_take "$HB_DIR" "$agent"; then
  echo "'$agent' is already being launched by another tab ($(fc_claim_owner "$HB_DIR" "$agent")) — leaving it alone."
  echo "If that tab is gone, remove the stale claim: rm -rf '$HB_DIR/launching.$agent'"
  exit 0
fi
trap 'fc_claim_release "$HB_DIR" "$agent"' EXIT INT TERM

# Heal only THIS agent's unclaimed containers. Other agents' containers are never
# touched from here.
heal_unclaimed

if agent_up; then
  echo "'$agent' is already running in an open tab — not starting a second copy."
  echo "Use that tab, or /new inside that pi session for a fresh start."
  exit 0
fi

# Workspace bootstrap: git-status (and sane git hygiene) require each agent
# workspace ($FLEET_ROOT/pi-agents/<agent>, mounted as /workspace) to be a
# git clone — the git-status extension clears its footer entry entirely when the
# workspace is not a repo. pi-fleet-kit's workspace is the fleet-kit repo
# itself (same origin as this checkout), so it can be cloned automatically.
# Other agents' workspaces are per-project clones only the operator knows —
# warn instead of guessing.
ws="$FLEET_ROOT/pi-agents/$agent"
if [[ ! -d "$ws/.git" ]]; then
  if [[ "$agent" == "pi-fleet-kit" ]]; then
    url="$(git -C "$WARP_DIR/.." remote get-url origin 2>/dev/null || echo https://github.com/didier-durand/pi-fleet-kit)"
    if [[ -d "$ws" ]] && [[ -n "$(ls -A "$ws" 2>/dev/null)" ]]; then
      echo "warning: '$agent': $ws exists and is not empty but is not a git repo — not cloning;" >&2
      echo "warning: '$agent': git-status stays inactive until it is a git clone of the fleet-kit repo" >&2
    else
      echo "note: '$agent': workspace $ws is not a git clone — cloning from $url" >&2
      rm -rf "$ws"
      mkdir -p "$FLEET_ROOT/pi-agents"
      if ! git clone "$url" "$ws" >&2; then
        echo "warning: '$agent': clone failed — launching anyway, git-status stays inactive" >&2
      fi
    fi
  else
    echo "warning: '$agent': workspace $ws is not a git repo — git-status stays inactive" >&2
    echo "warning: '$agent': clone the project repo there, e.g.: git clone <url> $ws" >&2
  fi
fi

# Refresh the local image cache from GHCR (the default pull policy is
# "missing" — without an explicit pull, a stale cached `latest` would be
# reused even after a CI/daily build publishes a newer image). Silently
# skipped on failure (offline, rate-limit): the cached image still works.
# Sandbox image: same single source of truth as compose (PI_SANDBOX_IMAGE
# in the compose .env) — the shell hardcodes no default either. Resolve
# order: exported host env first (override), then the compose .env. If it
# resolves to nothing, skip the refresh with a warning: compose fails
# downstream anyway with a clear error, so the failure stays visible at
# the right layer.
SANDBOX_IMAGE="${PI_SANDBOX_IMAGE:-}"
if [[ -z "$SANDBOX_IMAGE" ]]; then
  env_file="$(dirname "$COMPOSE_FILE")/.env"
  if [[ -r "$env_file" ]]; then
    SANDBOX_IMAGE="$(sed -n 's/^PI_SANDBOX_IMAGE=//p' "$env_file" | tail -1)"
  fi
fi
if [[ -n "$SANDBOX_IMAGE" ]]; then
  "$DOCKER" pull "$SANDBOX_IMAGE" >/dev/null 2>&1 || true
else
  echo "warning: PI_SANDBOX_IMAGE not set (neither in env nor in the compose .env)" >&2
fi

# --- Credentials: capture the LATEST host env from ~/.zshrc ------------------

# The publishing tools persist ROTATED tokens to ~/.zshrc (X refresh tokens
# rotate on every use; a cookie header changes when the user re-signs in).
# A tab opened EARLIER holds the stale exported values, and the compose
# passthrough (- GITHUB_TOKEN, - X_ACCESS_TOKEN, ...) resolves from THIS
# invocation's environment - so the credentials must be re-read through a
# zsh sourcing ~/.zshrc right before `docker compose run`, and those values
# WIN over the ambient environment. Restricted to the credential allowlist:
# nothing else is overridden (launchers may deliberately set PI_FLEET_KIT_HOME
# or other config; .zshrc must not clobber launcher decisions). Values are
# transferred line-based as NAME=value - every credential the tools use is
# a single-line value (cookie headers and tokens have no embedded newlines).
# Silent no-op when zsh or ~/.zshrc is absent (Linux, fresh machines).
CRED_VARS=(OPENROUTER_API_KEY GITHUB_TOKEN GITHUB_USER_NAME GITHUB_USER_EMAIL X_ACCESS_TOKEN X_REFRESH_TOKEN X_CLIENT_ID X_CLIENT_SECRET SUBSTACK_COOKIES)
refresh_credentials() {
  command -v zsh >/dev/null 2>&1 || return 0
  [[ -r "$HOME/.zshrc" ]] || return 0
  local captured
  captured="$(zsh -c '
    source "$HOME/.zshrc" >/dev/null 2>&1 || true
    for v in "$@"; do
      print -r -- "$v=${(P)v}"
    done' zsh "${CRED_VARS[@]}" 2>/dev/null)" || captured=""
  local line name value known
  while IFS= read -r line; do
    [[ "$line" == *=* ]] || continue
    name="${line%%=*}"
    value="${line#*=}"
    [[ -n "$value" ]] || continue   # an empty value must not wipe the env
    known=0
    for v in "${CRED_VARS[@]}"; do [[ "$v" == "$name" ]] && { known=1; break; }; done
    (( known )) || continue          # paranoia: only allowlisted names
    export "$name=$value"
  done <<< "$captured"
}
refresh_credentials

# Heartbeat: record this tab's docker client PID (the PID survives the exec
# below), then watch it from a background loop. When the tab closes (or the
# container exits), the client dies; the loop then removes the heartbeat —
# but only if it is still ours (another tab may have claimed the agent since).
mkdir -p "$HB_DIR"
parent=$$
echo "$parent" > "$hb"   # also sets mtime: claim valid immediately
(
  while sleep 5; do
    # Dead OR zombie parent => the tab is gone; release the claim.
    state="$(ps -p "$parent" -o state= 2>/dev/null || true)"
    if [[ -z "$state" || "$state" == Z* ]] || ! kill -0 "$parent" 2>/dev/null; then
      if [[ "$(cat "$hb" 2>/dev/null || true)" == "$parent" ]]; then rm -f "$hb" 2>/dev/null || true; fi
      exit 0
    fi
    comm="$(ps -p "$parent" -o comm= 2>/dev/null || true)"
    if [[ -n "$comm" && "$comm" != *docker* ]]; then
      if [[ "$(cat "$hb" 2>/dev/null || true)" == "$parent" ]]; then rm -f "$hb" 2>/dev/null || true; fi
      exit 0
    fi
    if [[ "$(cat "$hb" 2>/dev/null || true)" == "$parent" ]]; then
      touch "$hb" 2>/dev/null || true   # keep mtime recent (human-readable liveness)
    fi
  done
) &

# hand-over: the heartbeat (written above) owns the agent from here on, so the
# claim is released without a gap
fc_claim_release "$HB_DIR" "$agent"
trap - EXIT INT TERM
exec "$DOCKER" compose "${COMPOSE_ARGS[@]}" run --rm --name "$agent" --label "$FLEET_LABEL" "$agent"
