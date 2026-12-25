#!/usr/bin/env bash
# Tests for warp/agents_start.sh's command line: --help, --order, and the
# refusals. The help text is the script's own header comment, so these cases
# guard against a header that drifts away from the options the code implements.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
START="$ROOT/warp/agents_start.sh"
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s: %s\n' "$1" "${2:-}" >&2; }

HELP="$(bash "$START" --help 2>&1)"; rc=$?
[[ "$rc" == "0" ]] && ok "--help exits 0" || bad "--help exit" "$rc"
bash "$START" -h >/dev/null 2>&1 && ok "-h still works" || bad "-h" "non-zero exit"

echo "every implemented option appears in the help"
for opt in "-w" "-n" "-R" "-G" "--order" "-h"; do
	# usage() strips "# " from the header, so the rendered help indents by two
	grep -qF -- "  $opt" <<< "$HELP" && ok "$opt documented" || bad "$opt documented" "missing from the header"
done
grep -qF -- "--help" <<< "$HELP" && ok "--help documented" || bad "--help documented" "missing"

echo "the help explains the things that are not obvious"
for topic in "PI_HEARTBEAT_DIR" "PI_COMPOSE_EXTRA" "PI_LAUNCH_DEBOUNCE" "APPENDS tabs" "canonical" "one tab per agent"; do
	grep -qi -- "$topic" <<< "$HELP" && ok "mentions $topic" || bad "mentions $topic" "absent"
done

echo "--order: the order without side effects"
HB="$(mktemp -d)"; rm -rf "$HB"
out="$(PI_HEARTBEAT_DIR="$HB" bash "$START" --order 2>&1)"
[[ "$(wc -l <<< "$out")" == "15" ]] && ok "prints the 15 agents" || bad "--order count" "$(wc -l <<< "$out")"
[[ ! -e "$HB" ]] && ok "creates no state directory" || bad "side effects" "$(ls -a "$HB" | tr '\n' ' ')"
first="$(head -1 <<< "$out")"
[[ "$first" == "pi-fleet-kit" ]] && ok "starts with the fleet-kit" || bad "first agent" "$first"

echo "refusals point at the help"
err="$(bash "$START" -z 2>&1)"; rc=$?
[[ "$rc" != "0" ]] && grep -q "unknown option '-z'" <<< "$err" && grep -q -- "--help" <<< "$err" \
	&& ok "unknown option names the letter and points at --help" || bad "unknown option" "$err"
err="$(bash "$START" pi-nobody 2>&1)"; rc=$?
[[ "$rc" != "0" ]] && grep -q "unknown agent 'pi-nobody'" <<< "$err" && ok "unknown agent is refused by name" || bad "unknown agent" "$err"

echo "the help is the header: no option exists only in the code"
# every getopts letter must be mentioned in the header, or --help is incomplete
letters="$(grep -o 'getopts ":[a-zA-Z]*"' "$START" | sed 's/getopts "://; s/"$//')"
for (( i = 0; i < ${#letters}; i++ )); do
	l="${letters:$i:1}"
	grep -qF -- "  -$l" <<< "$HELP" && ok "getopts -$l is documented" || bad "getopts -$l" "not in the header"
done

echo
if (( FAIL == 0 )); then
	printf 'agents-start-cli: %d passed, 0 failed\n' "$PASS"
	exit 0
fi
printf 'agents-start-cli: %d passed, %d FAILED\n' "$PASS" "$FAIL" >&2
exit 1
