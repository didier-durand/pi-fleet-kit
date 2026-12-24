#!/usr/bin/env bash
# Shape checker for compose.extra.yml — the external overlay that adds per-agent
# extra skills (docs/extra-skills.md).
#
# The overlay is a CAPABILITY CHANNEL: a file that can add a mount can add
# /var/run/docker.sock and walk past the host-proxy design, or set PI_MODEL_ALLOW
# and unset the model allowlist. So this checker allows exactly one thing —
# read-only mounts of a skill directory into that agent's skill root — and refuses
# everything else with the rule it broke (docs/extra-skills.md §4, §5 C1–C8).
#
# Exit: 0 clean (or not configured) · 1 violation · 2 cannot check.
# Deliberately bash+awk: it runs from the Warp launcher on the host, where node
# may not be installed, and from CI where docker is (the syntax gate).
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE="${1:-$REPO_DIR/compose.yml}"
EXTRA="${2:-$(dirname "$BASE")/compose.extra.yml}"
VERIFY_SOURCES=0
[[ "${3:-}" == "--verify-sources" ]] && VERIFY_SOURCES=1

[[ -f "$BASE" ]] || { echo "error: no base compose file: $BASE" >&2; exit 2; }

if [[ ! -f "$EXTRA" ]]; then
	echo "compose-extra: not configured ($(basename "$EXTRA") absent)"
	exit 0
fi

# Agent services = the ones that mount /workspace, the same rule every other
# checker in this repo uses. Anything else in the overlay would be infrastructure
# wearing a personality.
AGENTS="$(awk '
  /^volumes:/ { sec = "volumes"; next }
  sec != "volumes" && /^  [a-z0-9-]+:$/ { if (svc != "" && ws) print svc; svc = $1; sub(/:$/, "", svc); ws = 0; next }
  sec != "volumes" && svc != "" && /pi-agents\// && /:\/workspace/ { ws = 1 }
  END { if (svc != "" && ws) print svc }
' "$BASE")"

# The expected mount root per agent: PI_CODING_AGENT_DIR when compose sets it,
# else Pi's default. A mount that lands anywhere else is never read.
declare -A ROOT_OF 2>/dev/null || true
AGENT_DIR_ROOT_EXPR="$(awk '
  /^  [a-z0-9-]+:$/ { svc = $1; sub(/:$/, "", svc); next }
  /- *PI_CODING_AGENT_DIR=/ { sub(/^.*PI_CODING_AGENT_DIR= */, "", $0); print svc "=" $0 }
' "$BASE")"

is_agent() { grep -qxF "$1" <<< "$AGENTS"; }
agent_dir_of() {
	local hit
	hit="$(awk -F= -v s="$1" '$1 == s { print $2 }' <<< "$AGENT_DIR_ROOT_EXPR" | head -1)"
	printf '%s\n' "${hit:-/home/pi/.pi/agent}"
}

VIOLATIONS=""
viol() { VIOLATIONS+="  FAIL: $1"$'\n'; }

# --- structural parse ------------------------------------------------------
# The canonical shape apply.sh emits: `services:`, two-space service names,
# four-space `volumes:`, six-space `- src:dst:ro` entries. Anything else is
# refused rather than guessed at — a checker that half-understands YAML is worse
# than one that demands a shape.
CUR_SVC=""
CUR_KEY=""
SEEN_TOP=0
while IFS= read -r line; do
	[[ "$line" =~ ^[[:space:]]*$ ]] && continue
	[[ "$line" =~ ^[[:space:]]*# ]] && continue

	if [[ "$line" == "services:" ]]; then SEEN_TOP=1; continue; fi

	if [[ "$line" =~ ^([a-zA-Z_][a-zA-Z0-9_.-]*): ]]; then
		key="${BASH_REMATCH[1]}"
		if (( ! SEEN_TOP )); then viol "top-level key '$key' before services:"; fi
		if [[ "$key" != "services" ]]; then
			viol "top-level key '$key' is not allowed — the overlay may only carry services:"
		fi
		continue
	fi

	if [[ "$line" =~ ^\ \ ([a-z0-9-]+):[[:space:]]*$ ]]; then
		CUR_SVC="${BASH_REMATCH[1]}"
		CUR_KEY=""
		if ! is_agent "$CUR_SVC"; then
			if grep -qxF "$CUR_SVC" <<< "$(awk '/^  [a-z0-9-]+:$/ { s = $1; sub(/:$/, "", s); print s }' "$BASE")"; then
				viol "$CUR_SVC: is a service in compose.yml but not an agent (no /workspace mount) — infrastructure is not a personality"
			else
				viol "$CUR_SVC: is not a service in compose.yml — compose merges by union and would CREATE it silently"
			fi
		fi
		continue
	fi

	if [[ -z "$CUR_SVC" ]]; then
		[[ "$line" =~ ^[[:space:]] ]] && viol "content before any service (line: $(echo "$line" | cut -c1-60))"
		continue
	fi

	if [[ "$line" =~ ^\ \ \ \ ([a-zA-Z_][a-zA-Z0-9_.-]*):(.*)$ ]]; then
		key="${BASH_REMATCH[1]}"
		CUR_KEY="$key"
		if [[ "$key" != "volumes" && "$key" != "security_opt" ]]; then
			viol "$CUR_SVC: key '$key' is refused — the overlay may add skill mounts and nothing else (no privileged/cap_add/devices/environment/command/env_file/…)"
		fi
		continue
	fi

	if [[ "$line" =~ ^\ \ \ \ \ \ -[[:space:]]+(.*)$ ]]; then
		item="${BASH_REMATCH[1]}"
		if [[ "$CUR_KEY" == "security_opt" ]]; then
			# a refusal must never forbid a RESTRICTION: no-new-privileges only tightens,
			# so it stays allowed — every other security option is refused
			if [[ ! "$item" =~ ^no-new-privileges(:true)?$ ]]; then
				viol "$CUR_SVC: security_opt '$item' is refused — only no-new-privileges (a restriction) is allowed here"
			fi
			continue
		fi
		if [[ "$CUR_KEY" != "volumes" ]]; then
			viol "$CUR_SVC: list item under '${CUR_KEY}:' (line: $(echo "$item" | cut -c1-60))"
			continue
		fi
		# short syntax only: the target must be visible to this checker
		if [[ "$item" == *":"* ]]; then
			dst="${item##*:}"
			rest="${item%:*}"
			mode="$dst"
			dst="${rest##*:}"
			rest="${rest%:*}"
			# `src:dst` with no mode, or `src:dst:mode`
			if [[ "$mode" != "ro" && "$mode" != "rw" && "$mode" != "z" && "$mode" != "Z" ]]; then
				dst="$mode"
				mode="(none)"
			fi
		else
			viol "$CUR_SVC: '$item' is not src:dst:ro — long-form volumes are refused (use the generated short form)"
			continue
		fi
		root="$(agent_dir_of "$CUR_SVC")/skills"
		if [[ "$mode" != "ro" ]]; then
			viol "$CUR_SVC: mount '$item' is not read-only — an agent must not edit the instructions it follows"
		fi
		if [[ "$dst" != "$root"/* ]]; then
			viol "$CUR_SVC: target '$dst' is outside '$root/' — targets must be that agent's own skill root (a second root would leave the agent-writable one open)"
			continue
		fi
		name="${dst#"$root"/}"
		if [[ ! "$name" =~ ^[a-z0-9][a-z0-9-]*$ || "$name" == *"/"* ]]; then
			viol "$CUR_SVC: skill name '$name' is not [a-z0-9][a-z0-9-]* — a name is a directory name, never a path"
		fi
		if grep -qxF "$CUR_SVC|$dst" <<< "${SEEN_TARGETS:-}"; then
			viol "$CUR_SVC: two mounts share the target '$dst' — one would win silently"
		fi
		SEEN_TARGETS="${SEEN_TARGETS:-}$CUR_SVC|$dst"$'\n'
		# the SOURCE is what gets mounted; the fleet's control surfaces must never
		# appear there even under an innocuous target (a socket mounted at
		# .../skills/x is a socket in the container, whatever the path says)
		src="${rest}"
		case "$src" in
			/var/run/*|*/docker.sock|/fleet-policy/*|*/.guard/*|*/.ssh/*|*/.docker/*|*/.gnupg/*)
				viol "$CUR_SVC: source '$src' is a fleet control surface — never mountable as a skill" ;;
			/*) : ;;
			*) viol "$CUR_SVC: source '$src' is not an absolute path" ;;
		esac
		if (( VERIFY_SOURCES )); then
			if [[ ! -d "$src" ]]; then
				viol "$CUR_SVC: mount source '$src' does not exist — the overlay is stale (Docker Desktop refuses such a mount; Linux creates an empty directory and the agent silently loses its skills)"
			fi
		fi
		continue
	fi

	viol "unrecognised line in an unexpected shape: $(echo "$line" | cut -c1-70)"
done < "$EXTRA"

# --- syntax gate, when docker can answer ------------------------------------
# The awk pass above is line-based and cannot see malformed YAML. docker compose
# can, and it is present in CI and on the host that runs the launcher.
# compose needs the fleet's variables; without .env the merge fails for ENV reasons,
# which is not a syntax verdict — so the gate only speaks when it can see them.
BASE_DIR="$(dirname "$BASE")"
ENV_ARGS=()
[[ -f "$BASE_DIR/.env" ]] && ENV_ARGS=(--env-file "$BASE_DIR/.env")
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
	if ! err="$(docker compose "${ENV_ARGS[@]}" -f "$BASE" -f "$EXTRA" config --quiet 2>&1)"; then
		viol "docker compose rejects the merge: $(echo "$err" | head -3 | tr '\n' ' ')"
	fi
fi

if [[ -n "$VIOLATIONS" ]]; then
	printf '%s' "$VIOLATIONS" >&2
	echo "compose-extra: FAILED — fix compose.extra.yml (it is generated: rerun apply.sh in R)" >&2
	exit 1
fi

COUNT="$(grep -c -- '- ' "$EXTRA" 2>/dev/null || true)"
echo "compose-extra: OK (${COUNT:-0} skill mount(s), shape only$([[ $VERIFY_SOURCES == 1 ]] && echo ' + sources verified'))"
exit 0
