#!/usr/bin/env bash
# Tests for warp/agent_watch.sh — the loop that relaunches an agent in its own tab.
#
# Everything here is filesystem + exit codes: a stub stands in for agent_run.sh, so the
# loop's decisions are tested without docker, without Warp and without an agent.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WATCH="$ROOT/warp/agent_watch.sh"
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s: %s\n' "$1" "${2:-}" >&2; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# stub: counts calls, and on call N performs an action (write marker / exit code)
make_stub() {
	local dir="$1" calls="$2" action="$3"
	mkdir -p "$dir"
	cat > "$dir/stub.sh" <<STUB
#!/usr/bin/env bash
agent="\$1"
n=\$(cat "$dir/calls" 2>/dev/null || echo 0); n=\$((n+1)); echo "\$n" > "$dir/calls"
$action
exit $calls
STUB
	chmod +x "$dir/stub.sh"
}

run_watch() {  # run_watch <stub-dir> <agent> [max_per_hour]
	local dir="$1" agent="$2" max="${3:-3}"
	EXCH="$TMP/$agent"; mkdir -p "$EXCH"
	HB="$TMP/hb"; mkdir -p "$HB"
	mkdir -p "$TMP/$agent"
	PASS_ENV=(PI_RESTART_EXCHANGE_ROOT="$TMP" PI_HEARTBEAT_DIR="$HB" PI_AGENT_RUN="$dir/stub.sh" RESTART_MAX_PER_HOUR="$max")
	OUT="$(env "${PASS_ENV[@]}" timeout 20 bash "$WATCH" "$agent" 2>&1)"; RC=$?
	CALLS="$(cat "$dir/calls" 2>/dev/null || echo 0)"
}

echo "no marker → one run, exit with the agent's own code"
make_stub "$TMP/s1" 0 ':'
run_watch "$TMP/s1" pi-worker-a
[[ "$CALLS" == "1" ]] && ok "ran the agent once" || bad "ran once" "calls=$CALLS"
[[ "$RC" == "0" ]] && ok "exit code preserved (0)" || bad "exit code" "$RC"
grep -q "exited without a restart request" <<< "$OUT" && ok "says why it stopped" || bad "message" "$OUT"

echo "non-zero exit with no marker → exit code preserved (a stop is not a restart)"
make_stub "$TMP/s2" 1 ':'
run_watch "$TMP/s2" pi-worker-b
[[ "$CALLS" == "1" ]] && ok "did not relaunch after a failure" || bad "relaunch" "calls=$CALLS"
[[ "$RC" == "1" ]] && ok "exit code preserved (1)" || bad "exit code" "$RC"

echo "marker → relaunch once, in the same process, marker consumed"
make_stub "$TMP/s3" 0 "printf '{\n \"agent\": \"pi-worker-c\"\n}' > \"$TMP/pi-worker-c/.restart-request.pi-worker-c\"; exit 0"
# the stub exits 0 on every call, but the marker is written only on the first: make call 2 skip it
cat > "$TMP/s3/stub.sh" <<STUB
#!/usr/bin/env bash
n=\$(cat "$TMP/s3/calls" 2>/dev/null || echo 0); n=\$((n+1)); echo "\$n" > "$TMP/s3/calls"
if [ "\$n" = "1" ]; then
  printf '{\n "agent": "pi-worker-c"\n}\n' > "$TMP/pi-worker-c/.restart-request.pi-worker-c"
fi
exit 0
STUB
chmod +x "$TMP/s3/stub.sh"
run_watch "$TMP/s3" pi-worker-c
[[ "$CALLS" == "2" ]] && ok "relaunched exactly once" || bad "relaunch count" "calls=$CALLS"
grep -q "restart requested" <<< "$OUT" && ok "logged the relaunch" || bad "log" "$OUT"
ls -a "$TMP/pi-worker-c" 2>/dev/null | grep -q "^\.restart-request" && bad "marker consumed" "still present" || ok "marker consumed"

echo "stale marker → ignored, never reaped"
make_stub "$TMP/s4" 0 ':'
EXCH="$TMP/pi-worker-d"; mkdir -p "$EXCH"
printf '{"agent":"pi-worker-d"}' > "$EXCH/.restart-request.pi-worker-d"
touch -t 202001010000 "$TMP/pi-worker-d/.restart-request.pi-worker-d" 2>/dev/null || touch -d '2020-01-01' "$TMP/pi-worker-d/.restart-request.pi-worker-d" 2>/dev/null || true
run_watch "$TMP/s4" pi-worker-d
[[ "$CALLS" == "1" ]] && ok "no relaunch from a stale marker" || bad "stale relaunch" "calls=$CALLS"
grep -q "stale restart marker" <<< "$OUT" && ok "said it ignored a stale marker" || bad "stale log" "$OUT"

echo "backoff → refuses after the hourly budget, exit 75"
HB="$TMP/hb"; mkdir -p "$HB"; printf '%s\n%s\n%s\n' "$(date +%s)" "$(date +%s)" "$(date +%s)" > "$HB/restarts.pi-worker-e"
make_stub "$TMP/s5" 0 "printf '{\"agent\": \"pi-worker-e\"}' > \"$TMP/pi-worker-e/.restart-request.pi-worker-e\""
run_watch "$TMP/s5" pi-worker-e 3
[[ "$RC" == "75" ]] && ok "exit 75 on budget exhaustion" || bad "backoff exit" "$RC"
[[ -f "$TMP/pi-worker-e/.restart-refused.pi-worker-e" ]] && ok "wrote the refusal file" || bad "refusal file" "missing"

echo "marker naming another agent → rejected, no relaunch"
make_stub "$TMP/s6" 0 "printf '{\"agent\": \"pi-worker-a\"}' > \"$TMP/pi-worker-f/.restart-request.pi-worker-f\""
run_watch "$TMP/s6" pi-worker-f
[[ "$CALLS" == "1" ]] && ok "no relaunch for a foreign marker" || bad "foreign relaunch" "calls=$CALLS"
ls -a "$TMP/pi-worker-f" | grep -q "restart-rejected" && ok "marker moved aside" || bad "rejected marker" "$(ls "$TMP/pi-worker-f")"

echo
if (( FAIL == 0 )); then
	printf 'agent-watch: %d passed, 0 failed\n' "$PASS"
	exit 0
fi
printf 'agent-watch: %d passed, %d FAILED\n' "$PASS" "$FAIL" >&2
exit 1
