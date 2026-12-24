#!/usr/bin/env bash
# fleet_claim.sh — who owns an agent, shared by agents_start.sh and agent_run.sh.
#
# Sourced, not executed. Both launchers must agree on ONE state directory and on
# ONE notion of "this agent is spoken for", or a restart opens a second tab for an
# agent that already has one (the user sees twice the tabs, half of them failed on
# the duplicate container name).
#
# Three pieces of evidence, in increasing durability:
#
#   claim    $HB_DIR/launching.<agent>/   a tab is INSIDE agent_run.sh right now:
#                                        from the script's start until `exec docker`
#                                        (~seconds to a minute: image pull, workspace
#                                        clone, credential refresh). mkdir is atomic
#                                        and portable — macOS has no flock(1).
#   heartbeat $HB_DIR/heartbeat.<agent>   the tab's docker client is alive (written
#                                        by agent_run.sh, refreshed every 5s).
#   container                            the durable fact: `docker compose run --name
#                                        <agent>` — Docker itself refuses a duplicate.
#
# Executors call fc_claim_take before doing anything destructive, so two tabs can
# never both "heal" and then race to create the same container.
#
# Warp exposes no API to enumerate its tabs, so no check can ask "is there a tab
# named X?". These three are the observable substitutes, and the claim is the one
# that closes the window the heartbeat cannot see.

FC_CLAIM_STALE="${FC_CLAIM_STALE:-180}"   # seconds before a claim with an unknown PID is stale
FC_DEBOUNCE="${FC_DEBOUNCE:-90}"          # seconds a just-opened tab counts as "launching"

# Portable file mtime (macOS stat -f %m, GNU stat -c %Y). Validated: some stat
# builds print labels on stderr and a number on stdout.
fc_mtime() {
	local t=""
	t="$(stat -f %m "$1" 2>/dev/null || true)"
	case "$t" in ''|*[!0-9]*) t="$(stat -c %Y "$1" 2>/dev/null || true)" ;; esac
	case "$t" in ''|*[!0-9]*) t=0 ;; esac
	printf '%s\n' "$t"
}

fc_age() {  # seconds since the file's mtime; 0 when unknown
	local m; m="$(fc_mtime "$1")"
	(( m == 0 )) && { printf '0\n'; return; }
	printf '%s\n' "$(( $(date +%s) - m ))"
}

fc_pid_alive() {
	case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac
	kill -0 "$1" 2>/dev/null || return 1
	# A zombie answers kill -0 but is dead for our purposes — ps decides that.
	# When ps is NOT available, kill -0 is the only evidence and a live PID must
	# count as alive: a missing tool must never make the whole fleet look absent,
	# which is exactly how a launcher ends up opening a second set of tabs.
	if command -v ps >/dev/null 2>&1; then
		case "$(ps -p "$1" -o state= 2>/dev/null || true)" in ''|Z*) return 1 ;; esac
	fi
	return 0
}

# The state directory. DELIBERATELY independent of PI_FLEET_KIT_HOME and $HOME:
# a Dock/Automator launch and a shell launch can disagree about those, and when
# they do, the two contexts keep separate lock and heartbeat directories, never
# see each other, and both open a full set of tabs. The repo parent is the one
# path every invocation derives from the file it is running.
fleet_state_dir() {
	if [[ -n "${PI_HEARTBEAT_DIR:-}" ]]; then printf '%s\n' "$PI_HEARTBEAT_DIR"; return 0; fi
	local self="${BASH_SOURCE[0]}"
	printf '%s\n' "$(cd "$(dirname "$self")/.." && pwd)/.pi-agent-fleet"
}

fc_claim_dir()     { printf '%s/launching.%s\n' "$1" "$2"; }
fc_heartbeat()     { printf '%s/heartbeat.%s\n' "$1" "$2"; }
fc_debounce_file() { printf '%s/.launched.%s\n' "$1" "$2"; }

# Is a live claim out on this agent? (dir, hbdir, agent)
fc_claim_live() {
	local dir; dir="$(fc_claim_dir "$1" "$2")"
	[[ -d "$dir" ]] || return 1
	# A READABLE pid is definitive: alive => live, dead => stale (no grace period,
	# so a killed launcher is reclaimed at once rather than locking the agent for
	# FC_CLAIM_STALE seconds).
	local pid; pid="$(cat "$dir/pid" 2>/dev/null || true)"
	case "$pid" in
		''|*[!0-9]*)
			# No usable pid (interrupted write, hostile value): be conservative
			# while the claim is young. Compare the MTIME, not an age — a claim
			# created this very second has age 0, and fc_mtime returns 0 for
			# "unknown", so the two must not be conflated.
			local m; m="$(fc_mtime "$dir")"
			(( m != 0 && $(date +%s) - m < FC_CLAIM_STALE )) && return 0
			return 1 ;;
		*)
			fc_pid_alive "$pid" ;;
	esac
}

# Take the claim. Returns non-zero only when a LIVE owner has it — never steals.
# (dir, hbdir, agent)
fc_claim_take() {
	local hb="$1" agent="$2" dir attempt
	dir="$(fc_claim_dir "$hb" "$agent")"
	mkdir -p "$hb" 2>/dev/null || return 2
	for attempt in 1 2; do
		if mkdir "$dir" 2>/dev/null; then
			printf '%s\n' "$$" > "$dir/pid" 2>/dev/null || true
			return 0
		fi
		fc_claim_live "$hb" "$agent" && return 1
		rm -rf "$dir" 2>/dev/null || true          # stale owner: reclaim
	done
	mkdir "$dir" 2>/dev/null || return 1
	printf '%s\n' "$$" > "$dir/pid" 2>/dev/null || true
	return 0
}

# Release, but only if the claim is ours (another tab may own it by now).
fc_claim_release() {
	local dir; dir="$(fc_claim_dir "$1" "$2")"
	[[ -d "$dir" ]] || return 0
	[[ "$(cat "$dir/pid" 2>/dev/null || true)" == "$$" ]] || return 0
	rm -rf "$dir" 2>/dev/null || true
	return 0
}

# Where did the ownership evidence come from? Used for honest messages.
fc_claim_owner() {
	local dir; dir="$(fc_claim_dir "$1" "$2")"
	[[ -d "$dir" ]] || { printf '\n'; return; }
	printf 'pid %s\n' "$(cat "$dir/pid" 2>/dev/null || printf '?')"
}

fc_debounce_live() {
	local f; f="$(fc_debounce_file "$1" "$2")"
	[[ -f "$f" ]] || return 1
	(( $(fc_age "$f") < FC_DEBOUNCE ))
}

fc_debounce_touch() {
	local f; f="$(fc_debounce_file "$1" "$2")"
	mkdir -p "$1" 2>/dev/null || true
	touch "$f" 2>/dev/null || true
}

# Clear every piece of launch state for an agent: a deliberate teardown (-R) must
# not leave debounce markers behind, or the reopen pass silently skips everything
# it just stopped.
fc_forget() {
	rm -rf "$(fc_claim_dir "$1" "$2")" 2>/dev/null || true
	rm -f "$(fc_debounce_file "$1" "$2")" 2>/dev/null || true
}
