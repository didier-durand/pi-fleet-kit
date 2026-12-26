#!/usr/bin/env bash
# Tests for the canonical tab order in warp/agents_start.sh.
#
# Warp can only APPEND tabs, so "the order" is whatever the launcher opens them in.
# These cases pin the order itself, the subset rule, and the drift guard that
# matters most: every agent in compose.yml must appear in FLEET_ORDER, or an agent
# would silently fall out of the launcher's alphabet of known names.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
START="$ROOT/warp/agents_start.sh"
COMPOSE="$ROOT/compose.yml"
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s: %s\n' "$1" "${2:-}" >&2; }

order_of() {  # order_of [agents...] → the resolved order
	bash "$START" --order "$@" 2>&1
}

# The operator's order: each team in the order it is read, ending with its tester,
# team 1 before team 2, the solo agents, then the worker pool (own group, own window).
EXPECTED_FULL="pi-fleet-kit pi-developer-1 pi-coding-1 pi-review-1 pi-testing-1 pi-developer-2 pi-coding-2 pi-review-2 pi-testing-2 pi-research pi-personal pi-worker-a pi-worker-b pi-worker-c pi-worker-d"

echo "the canonical order"
got="$(order_of | tr '\n' ' ' | sed 's/ $//')"
[[ "$got" == "$EXPECTED_FULL" ]] && ok "full fleet order is the documented one" || bad "full order" "got: $got"

echo "a requested subset keeps its normal slots (the layout is a property of the fleet)"
got="$(order_of pi-review-1 pi-coding-1 | tr '\n' ' ' | sed 's/ $//')"
[[ "$got" == "pi-coding-1 pi-review-1" ]] && ok "arguments are reordered, not obeyed" || bad "subset order" "got: $got"
got="$(order_of pi-testing-2 pi-developer-2 pi-review-1 | tr '\n' ' ' | sed 's/ $//')"
[[ "$got" == "pi-review-1 pi-developer-2 pi-testing-2" ]] && ok "a team reads developer → review → tester" || bad "team order" "got: $got"
got="$(order_of pi-personal pi-fleet-kit pi-testing-2 | tr '\n' ' ' | sed 's/ $//')"
[[ "$got" == "pi-fleet-kit pi-testing-2 pi-personal" ]] && ok "three out of order" || bad "3-subset" "got: $got"
got="$(order_of pi-worker-c | tr '\n' ' ' | sed 's/ $//')"
[[ "$got" == "pi-worker-c" ]] && ok "a single agent" || bad "single" "got: $got"

echo "the worker pool stays last (it opens as its own group in its own window)"
last_three="$(order_of | tail -3 | tr '\n' ' ' | sed 's/ $//')"
[[ "$last_three" == "pi-worker-b pi-worker-c pi-worker-d" ]] && ok "workers are the tail of the order" || bad "workers last" "got: $last_three"

echo "--order touches nothing"
HB="$(mktemp -d)"
rm -rf "$HB"
PI_HEARTBEAT_DIR="$HB" bash "$START" --order >/dev/null 2>&1
[[ ! -e "$HB" ]] && ok "no state directory, no lock, no launch marker" || bad "side effects" "$(ls -a "$HB" 2>/dev/null | tr '\n' ' ')"

echo "ONE source: the launcher reads compose.yml, it does not keep a list"
if grep -qE "^FLEET_ORDER=\([^)]" "$START"; then
	bad "no hand-kept list" "agents_start.sh still hardcodes FLEET_ORDER"
else
	ok "the order is derived from compose.yml (no hand-kept array)"
fi
# reordering the stanzas must be the ONLY way to change the order: prove the launcher
# and the registry generator read the same file and agree today
reg="$(awk -F'|' '/^\| pi-/{gsub(/ /,"",$2); printf "%s ", $2}' "$ROOT/fleet/agent-registry.md" | sed 's/ $//')"
ord="$(order_of | tr '\n' ' ' | sed 's/ $//')"
[[ "$reg" == "$ord" ]] && ok "registry row order == tab order" || bad "registry vs tabs" "registry: ${reg:0:40}… tabs: ${ord:0:40}…"

echo "drift guard: FLEET_ORDER must list exactly the agents in compose.yml"
compose_agents="$(awk '
  /^volumes:/ { sec = "volumes"; next }
  sec != "volumes" && /^  [a-z0-9-]+:$/ { if (svc != "" && ws) print svc; svc = $1; sub(/:$/, "", svc); ws = 0; next }
  sec != "volumes" && svc != "" && /pi-agents\// && /:\/workspace/ { ws = 1 }
  END { if (svc != "" && ws) print svc }
' "$COMPOSE" | sort)"
ordered_agents="$(order_of | sort)"
if [[ "$compose_agents" == "$ordered_agents" ]]; then
	ok "same set ($(echo "$compose_agents" | grep -c .) agents)"
else
	bad "set mismatch" "only in compose: $(comm -23 <(echo "$compose_agents") <(echo "$ordered_agents") | tr '\n' ' ') · only in FLEET_ORDER: $(comm -13 <(echo "$compose_agents") <(echo "$ordered_agents") | tr '\n' ' ')"
fi

echo "an unknown agent is still refused"
out="$(bash "$START" --order pi-nobody 2>&1)"; rc=$?
[[ "$rc" != "0" ]] && grep -q "unknown agent" <<< "$out" && ok "unknown name exits non-zero and names the problem" || bad "unknown agent" "exit $rc"

echo
if (( FAIL == 0 )); then
	printf 'fleet-order: %d passed, 0 failed\n' "$PASS"
	exit 0
fi
printf 'fleet-order: %d passed, %d FAILED\n' "$PASS" "$FAIL" >&2
exit 1
