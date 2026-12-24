#!/usr/bin/env bash
# grant-lab-access.sh — HOST-side helper: write an agent's guard policy files.
#
# Run this on the HOST, never inside a container. The policy lives in
# $PI_FLEET_KIT_HOME/.guard/<agent>.{allow,networks}, mounted read-only into the
# agent at /fleet-policy — which is why an agent cannot grant itself anything and
# why this script must be run by the operator.
#
# Usage:
#   utils/grant-lab-access.sh <agent> <pattern> [--networks] [--dry-run]
#
#   <agent>    a fleet agent (checked against utils/list-agents.sh)
#   <pattern>  a glob for containers (or networks with --networks), e.g. pentest-lab-*
#
# Refuses patterns that would reach the fleet itself, and refuses to run inside a
# container (where the file would be invisible to the agent anyway).
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GUARD_DIR="${PI_FLEET_KIT_HOME:-$HOME}/.guard"

usage() { sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

AGENT=""; PATTERN=""; NETWORKS=0; DRY=0
for a in "$@"; do
	case "$a" in
		--networks) NETWORKS=1 ;;
		--dry-run)  DRY=1 ;;
		-h|--help)  usage ;;
		-*) echo "grant-lab-access: unknown option $a" >&2; exit 2 ;;
		*)  if [[ -z "$AGENT" ]]; then AGENT="$a"; elif [[ -z "$PATTERN" ]]; then PATTERN="$a"; else usage; fi ;;
	esac
done
[[ -n "$AGENT" && -n "$PATTERN" ]] || usage

# inside a container the file would be created in the wrong filesystem
if [[ "${PI_GRANT_ALLOW_CONTAINER:-0}" != "1" ]] && { [[ -f /.dockerenv ]] || grep -qa 'docker\|containerd' /proc/1/cgroup 2>/dev/null; }; then
	echo "grant-lab-access: this looks like a container — run it on the HOST." >&2
	echo "                  The policy is mounted read-only into the agent; writing it here grants nothing." >&2
	exit 1
fi

# the agent must exist in the fleet
if ! "$REPO_DIR/utils/list-agents.sh" 2>/dev/null | grep -qx "$AGENT"; then
	echo "grant-lab-access: '$AGENT' is not a fleet agent (see utils/list-agents.sh)" >&2
	exit 1
fi

# the pattern must not reach the fleet or its plumbing
case "$PATTERN" in
	pi-*|pi-agents_*|pi-fleet-kit_*|dind-*|proxy-*|'*'|'')
		echo "grant-lab-access: pattern '$PATTERN' would reach the fleet — refused." >&2
		echo "                  Name the labs instead, e.g. pentest-lab-*" >&2
		exit 1 ;;
esac

KIND="containers"; EXT="allow"
(( NETWORKS )) && { KIND="networks"; EXT="networks"; }
FILE="$GUARD_DIR/$AGENT.$EXT"

if (( DRY )); then
	echo "would write: $FILE"
	echo "             $PATTERN"
	exit 0
fi

mkdir -p "$GUARD_DIR"
chmod 755 "$GUARD_DIR"
if [[ -f "$FILE" ]] && grep -qxF "$PATTERN" "$FILE"; then
	echo "already granted: $AGENT may use $KIND matching '$PATTERN'"
	exit 0
fi
printf '%s\n' "$PATTERN" >>"$FILE"
chmod 644 "$FILE"
echo "granted: $AGENT may use $KIND matching '$PATTERN'"
echo "         -> $FILE"
# A bind mount is LIVE: a new file inside an already-mounted directory is visible
# at once. Only a NEW MOUNT needs a restart — saying "restart" unconditionally
# sends the operator through a needless recreate (and interrupts running tasks).
if docker exec "$AGENT" test -d /fleet-policy 2>/dev/null; then
	echo "         no restart needed: $AGENT already mounts the policy directory"
else
	echo "         restart needed (the mount is new): ./warp/agent_run.sh --stop $AGENT && ./warp/agents_start.sh $AGENT"
fi
