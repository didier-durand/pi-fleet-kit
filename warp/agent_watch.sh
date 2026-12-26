#!/usr/bin/env bash
# agent_watch.sh <agent> — run one agent, and relaunch it IN THIS TAB when it asks to
# restart (docs/restart.md). Anything else ends the loop with the agent's own exit code.
#
# Why this exists: a tab's life is decided by what it runs. Running `agent_run.sh`
# directly makes the tab's process the docker client, so the agent's exit ends the tab and
# a restart needs a new one — which Warp cannot put back in place. Running this loop
# instead lets the tab outlive the agent, so a requested restart keeps the SAME tab and the
# SAME position: no dead tabs, no host daemon, no reaper.
#
# The only signal that means "relaunch" is a marker the agent writes just before it exits:
#   <fleet>/pi-exchange/<agent>/.restart-request.<agent>
# A crash, a SIGINT, `agent_run.sh --stop` and a clean quit all write NO marker, and the
# loop exits — a stop must never be undone by a supervisor.
#
# `fresh` in the marker is NOT read here: the agent already applied it (newSession() before
# writing the marker), so the relaunch's `--continue` resumes the session the agent chose.

set -uo pipefail

WARP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=warp/fleet_claim.sh
. "$WARP_DIR/fleet_claim.sh"

# The one seam: tests point this at a stub, because everything else here needs docker.
AGENT_RUN="${PI_AGENT_RUN:-$WARP_DIR/agent_run.sh}"

AGENT="${1:-}"
case "$AGENT" in
	'' | -* | */* | *..*) echo "usage: $0 <agent>" >&2; exit 2 ;;
esac

FLEET_ROOT="${PI_FLEET_KIT_HOME:-$HOME}"
EXCH="${PI_RESTART_EXCHANGE_ROOT:-$FLEET_ROOT/pi-exchange}/$AGENT"
MARKER="$EXCH/.restart-request.$AGENT"
HB_DIR="$(fleet_state_dir)"
MAX_PER_HOUR="${RESTART_MAX_PER_HOUR:-3}"
HISTORY="$HB_DIR/restarts.$AGENT"

mtime_of() {
	local t=""
	t="$(stat -f %m "$1" 2>/dev/null || true)"
	case "$t" in '' | *[!0-9]*) t="$(stat -c %Y "$1" 2>/dev/null || true)" ;; esac
	case "$t" in '' | *[!0-9]*) t=0 ;; esac
	printf '%s\n' "$t"
}

# JSON without a parser: the marker is written by our own extension, one field per line.
marker_agent() { sed -n 's/.*"agent"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$1" 2>/dev/null | head -1; }

# Relaunches in the last hour, from the host-side counter (an agent cannot reset it).
restarts_last_hour() {
	[[ -f "$HISTORY" ]] || { printf '0\n'; return; }
	local cutoff now n
	now="$(date +%s)"
	cutoff=$((now - 3600))
	n="$(awk -v c="$cutoff" '$1 + 0 >= c' "$HISTORY" 2>/dev/null | wc -l | tr -d ' ')"
	printf '%s\n' "${n:-0}"
}

# A marker older than this loop's start is not intent: it is debris from a previous life.
drop_stale() {
	[[ -f "$MARKER" ]] || return 0
	local m; m="$(mtime_of "$MARKER")"
	if (( m != 0 && m < LOOP_START )); then
		mv -f "$MARKER" "$EXCH/.restart-stale.$AGENT.$(date +%s)" 2>/dev/null || true
		echo "[agent_watch] $AGENT: ignored a stale restart marker" >&2
	fi
}

consume() {
	# The WHOLE set, so two requests during one agent run coalesce into one relaunch.
	local f
	for f in "$EXCH"/.restart-request."$AGENT" "$EXCH"/.restart-request."$AGENT".*; do
		[[ -e "$f" ]] && mv -f "$f" "$EXCH/.restart-consumed.$AGENT.$(date +%s).$$" 2>/dev/null || true
	done
}

LOOP_START="$(date +%s)"
drop_stale

while :; do
	"$AGENT_RUN" "$AGENT"
	rc=$?

	[[ -n "$EXCH" && -f "$MARKER" ]] || {
		echo "[agent_watch] $AGENT: exited without a restart request (rc=$rc) — not relaunching"
		exit "$rc"
	}

	claimed_agent="$(marker_agent "$MARKER")"
	if [[ -n "$claimed_agent" && "$claimed_agent" != "$AGENT" ]]; then
		mv -f "$MARKER" "$EXCH/.restart-rejected.$AGENT.$(date +%s)" 2>/dev/null || true
		echo "[agent_watch] $AGENT: refused a marker naming '$claimed_agent' (rc=$rc)" >&2
		exit "$rc"
	fi

	m="$(mtime_of "$MARKER")"
	if (( m != 0 && m < LOOP_START )); then
		drop_stale
		echo "[agent_watch] $AGENT: exit had no current restart request (rc=$rc)" >&2
		exit "$rc"
	fi

	if (( $(restarts_last_hour) >= MAX_PER_HOUR )); then
		mkdir -p "$HB_DIR" 2>/dev/null || true
		printf '%s %s\n' "$(date +%s)" "refused" > "$EXCH/.restart-refused.$AGENT" 2>/dev/null || true
		echo "[agent_watch] $AGENT: $MAX_PER_HOUR restarts in the last hour — refusing to relaunch" >&2
		exit 75
	fi

	mkdir -p "$HB_DIR" 2>/dev/null || true
	printf '%s\n' "$(date +%s)" >> "$HISTORY" 2>/dev/null || true
	consume
	echo "[agent_watch] $AGENT: restart requested — relaunching in this tab"
	LOOP_START="$(date +%s)"
done
