#!/usr/bin/env bash
# apply.sh — REFERENCE implementation of R's side of docs/extra-skills.md.
#
# Copy this file (and assignments.yml) into the external repo that owns your
# skills; it is deliberately dependency-free bash so it runs wherever the skills
# live. It validates its own inputs, then writes the fleet's overlay:
#
#   <fleet>/compose.extra.yml     (atomic rename; merged by warp/agent_run.sh)
#
# Usage:
#   apply.sh [--check] [--require-clean] [--verify] [--table] [--fleet <dir>]
#
#   --check          validate and report only; write nothing
#   --require-clean  a dirty working tree is an error (default: a warning)
#   --verify         also check the fleet's shape checker accepts the result
#   --table          print agent → skills
#   --fleet          directory holding compose.yml (default: $PI_FLEET_KIT_HOME/pi-fleet-kit)
#
# Exit: 0 ok (warnings allowed) · 2 any error, nothing written.
#
# What it deliberately does NOT do: run docker, touch git, or write anywhere but
# the overlay. Assignment lives here; provisioning stays with the fleet.
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SELF_DIR/.." && pwd)"          # the repo holding skills/
MANIFEST="${MANIFEST:-$SELF_DIR/assignments.yml}"
SKILLS_DIR="${SKILLS_DIR:-$REPO_DIR/skills}"
FLEET="${PI_FLEET_KIT_HOME:-$HOME}/pi-fleet-kit"

CHECK_ONLY=0
REQUIRE_CLEAN=0
VERIFY=0
TABLE=0
while (( $# )); do
	case "$1" in
		--check) CHECK_ONLY=1 ;;
		--require-clean) REQUIRE_CLEAN=1 ;;
		--verify) VERIFY=1 ;;
		--table) TABLE=1 ;;
		--fleet) FLEET="${2:?--fleet needs a directory}"; shift ;;
		-h|--help) awk 'NR>1 && /^#/ { sub(/^# ?/, ""); print; next } NR>1 { exit }' "${BASH_SOURCE[0]}"; exit 0 ;;
		*) echo "apply.sh: unknown argument '$1'" >&2; exit 2 ;;
	esac
	shift
done

[[ -f "$MANIFEST" ]] || { echo "apply.sh: no manifest at $MANIFEST" >&2; exit 2; }
[[ -d "$SKILLS_DIR" ]] || { echo "apply.sh: no skills directory at $SKILLS_DIR" >&2; exit 2; }
BASE_COMPOSE="$FLEET/compose.yml"
[[ -f "$BASE_COMPOSE" ]] || { echo "apply.sh: no fleet compose at $BASE_COMPOSE (use --fleet)" >&2; exit 2; }
OVERLAY="$FLEET/compose.extra.yml"

ERRORS=0
WARNINGS=0
err()  { echo "  error:   $*" >&2; ERRORS=$((ERRORS + 1)); }
warn() { echo "  warning: $*" >&2; WARNINGS=$((WARNINGS + 1)); }

# --- the fleet's agents, from compose.yml (the same rule the checkers use) ---
FLEET_AGENTS="$(awk '
  /^volumes:/ { sec = "volumes"; next }
  sec != "volumes" && /^  [a-z0-9-]+:$/ { if (svc != "" && ws) print svc; svc = $1; sub(/:$/, "", svc); ws = 0; next }
  sec != "volumes" && svc != "" && /pi-agents\// && /:\/workspace/ { ws = 1 }
  END { if (svc != "" && ws) print svc }
' "$BASE_COMPOSE")"

# --- the fleet's own --skill names: an external skill with one of these LOSES ---
FLEET_SKILLS="$(awk '
  /"--skill", "/ { gsub(/.*"--skill", "/, ""); gsub(/".*/, ""); n = $0; sub(/.*\//, "", n); print n }
' "$BASE_COMPOSE" | sort -u)"

is_fleet_agent() { grep -qxF "$1" <<< "$FLEET_AGENTS"; }

# --- parse the manifest: `agents:` then `  <agent>: [a, b]` -------------------
# Deliberately minimal YAML: the manifest is a two-level map of names to lists.
# Anything richer belongs in a script, not in a file whose job is attribution.
AGENTS_LISTED=""
declare -a PAIRS=() 2>/dev/null || PAIRS=()
MANIFEST_AGENT=""
while IFS= read -r line; do
	line="${line%%#*}"
	[[ "$line" =~ ^[[:space:]]*$ ]] && continue
	if [[ "$line" =~ ^agents:[[:space:]]*$ ]]; then continue; fi
	if [[ "$line" =~ ^[[:space:]]+([a-z0-9-]+):[[:space:]]*(.*)$ ]]; then
		MANIFEST_AGENT="${BASH_REMATCH[1]}"
		list="${BASH_REMATCH[2]}"
		list="${list#[}"; list="${list%]}"
		list="${list//\"/}"
		AGENTS_LISTED+="$MANIFEST_AGENT"$'\n'
		if ! is_fleet_agent "$MANIFEST_AGENT"; then
			err "$MANIFEST_AGENT: not a fleet service in $BASE_COMPOSE (a typo must not mean 'no skills')"
		fi
		IFS=',' read -r -a names <<< "$list"
		for n in "${names[@]}"; do
			n="$(echo "$n" | tr -d '[:space:]')"
			[[ -z "$n" ]] && continue
			case "$n" in
				*/*|*..*|[-]*)
					err "$MANIFEST_AGENT: skill '$n' is a path, not a name" ;;
				*)
					PAIRS+=("$MANIFEST_AGENT|$n") ;;
			esac
		done
		continue
	fi
	err "manifest line not understood: $line"
done < "$MANIFEST"

# --- validate each pair ------------------------------------------------------
# (an agent absent from the manifest gets no extra skills: a statement, not a hole)
EMITTED=""
for pair in "${PAIRS[@]:-}"; do
	[[ -z "$pair" ]] && continue
	agent="${pair%%|*}"
	name="${pair#*|}"
	dir="$SKILLS_DIR/$name"

	# dedupe: the same skill twice for one agent is not an error
	grep -qxF "$agent|$name" <<< "$EMITTED" && continue

	if [[ ! -e "$dir" ]]; then
		err "$agent: skill '$name' does not exist in $SKILLS_DIR"; continue
	fi
	if [[ -L "$dir" ]]; then
		err "$agent: skill '$name' is a symlink — the review would not cover what runs"; continue
	fi
	[[ -d "$dir" ]] || { err "$agent: '$name' is not a directory"; continue; }
	[[ -f "$dir/SKILL.md" ]] || { err "$agent: skill '$name' has no SKILL.md"; continue; }

	desc="$(awk -F': *' '/^description:/{ sub(/^description: */, ""); print; exit }' "$dir/SKILL.md")"
	[[ -n "$desc" ]] || err "$agent: skill '$name' has no description — Pi drops it silently"
	declared="$(awk -F': *' '/^name:/{ print $2; exit }' "$dir/SKILL.md" | tr -d '"')"
	if [[ -n "$declared" && "$declared" != "$name" ]]; then
		warn "$agent: skill '$name' declares name '$declared' — /skill:$declared will differ from the path"
	fi
	if grep -qxF "${declared:-$name}" <<< "$FLEET_SKILLS"; then
		warn "$agent: skill '$name' collides with a fleet --skill skill — the fleet one wins and this one is dead weight"
	fi
	EMITTED+="$agent|$name"$'\n'
done > /dev/null   # (validation writes only to stderr)

if (( ERRORS )); then
	echo "apply.sh: $ERRORS error(s), $WARNINGS warning(s) — nothing written" >&2
	exit 2
fi

# --- provenance --------------------------------------------------------------
commit="$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
dirty="no"
if [[ -n "$(git -C "$REPO_DIR" status --porcelain 2>/dev/null || true)" ]]; then
	dirty="yes"
	if (( REQUIRE_CLEAN )); then
		echo "apply.sh: working tree is dirty and --require-clean was given — nothing written" >&2
		exit 2
	fi
	warn "working tree is dirty: the agents will run unreviewed content"
fi
manifest_hash="$( (shasum -a 256 "$MANIFEST" 2>/dev/null || sha256sum "$MANIFEST" 2>/dev/null) | cut -d' ' -f1)"

if (( TABLE )); then
	echo "agent → skills"
	for a in $FLEET_AGENTS; do
		list="$(grep "^$a|" <<< "$EMITTED" | cut -d'|' -f2 | paste -sd', ' - 2>/dev/null || true)"
		printf '  %-16s %s\n' "$a" "${list:-—}"
	done
fi

# --- render to a temp file (atomic; a tab may open at any moment) -------------
tmp="$(mktemp "$FLEET/.compose.extra.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
{
	echo "# compose.extra.yml — GENERATED by apply.sh in R, do not edit"
	echo "# repo:      $REPO_DIR"
	echo "# commit:    $commit            (dirty: $dirty)"
	echo "# manifest:  sha256:${manifest_hash:-unknown}       $(basename "$MANIFEST")"
	echo "# generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo "# agents:    $(grep -c . <<< "$AGENTS_LISTED" || echo 0) with extra skills"
	echo "services:"
	for a in $FLEET_AGENTS; do
		names="$(grep "^$a|" <<< "$EMITTED" | cut -d'|' -f2 || true)"
		[[ -z "$names" ]] && continue
		echo "  $a:"
		echo "    volumes:"
		for n in $names; do
			echo "      - $SKILLS_DIR/$n:/home/pi/.pi/agent/skills/$n:ro"
		done
	done
} > "$tmp"

# The MOUNTS are what matters; the provenance comment is a note. Distinguishing the
# two is the difference between nagging on every content commit and hiding a real
# reassignment (docs/extra-skills.md §8).
mounts_of() { grep -- '      - ' "$1" 2>/dev/null || true; }

if (( CHECK_ONLY )); then
	if [[ ! -f "$OVERLAY" ]]; then
		echo "apply.sh: STRUCTURAL difference — no overlay yet; run apply.sh without --check" >&2
		exit 2
	fi
	if ! diff -q <(mounts_of "$OVERLAY") <(mounts_of "$tmp") >/dev/null; then
		echo "apply.sh: STRUCTURAL difference — the manifest no longer matches the overlay:" >&2
		diff <(mounts_of "$OVERLAY") <(mounts_of "$tmp") | sed 's/^/  /' >&2
		echo "  regenerate with apply.sh, then reopen the affected agents' tabs" >&2
		exit 2
	fi
	old_commit="$(awk -F': *' '/^# commit:/{ print $2; exit }' "$OVERLAY" | cut -d' ' -f1)"
	if [[ -n "$old_commit" && "$old_commit" != "$commit" ]]; then
		# content is live through the mount: a new commit needs no regeneration
		echo "apply.sh: mounts unchanged (R is at $commit, file says $old_commit) — content is live"
		exit 0
	fi
	echo "apply.sh: up to date ($(mounts_of "$OVERLAY" | grep -c . ) mount(s), $WARNINGS warning(s))"
	exit 0
fi

mv "$tmp" "$OVERLAY"
trap - EXIT
echo "apply.sh: wrote $OVERLAY ($(mounts_of "$OVERLAY" | grep -c . ) mount(s), $WARNINGS warning(s))"

if (( VERIFY )); then
	if ! "$FLEET/utils/check-compose-extra.sh" "$BASE_COMPOSE" "$OVERLAY"; then
		echo "apply.sh: the fleet's checker rejected the overlay — fix R before relaunching" >&2
		exit 2
	fi
fi
exit 0
