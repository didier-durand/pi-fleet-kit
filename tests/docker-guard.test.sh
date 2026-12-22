#!/usr/bin/env bash
# Unit tests for fleet/docker-guard.sh — no Docker daemon needed.
#
# The guard is the only path to `docker` for a fleet agent, so its refusals are
# the security boundary: each case below asserts the exact behaviour the design
# promises (docs/dind.md). Run from the repo root:
#   bash tests/docker-guard.test.sh
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GUARD="$REPO_DIR/fleet/docker-guard.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT

# a stub "real" docker that prints what it was asked to run, one arg per line
cat > "$STUB_DIR/docker" <<'STUB'
#!/usr/bin/env bash
printf 'EXEC %s\n' "$*"
STUB
chmod +x "$STUB_DIR/docker"

pass=0
fail=0

# run_case <name> <expect: exec|refuse|refuse-match> <agent> <docker-host> <args…>
run_case() {
	local name="$1" expect="$2" agent="$3" host="$4"
	shift 4
	local out rc ok
	out="$(PI_AGENT_ID="$agent" DOCKER_HOST="$host" PI_REAL_DOCKER="$STUB_DIR/docker" \
		bash "$GUARD" "$@" 2>&1)"
	rc=$?
	ok=1
	case "$expect" in
		exec)   { [[ $rc -eq 0 && "$out" == EXEC* ]]; } || ok=0 ;;
		EXEC*)  { [[ $rc -eq 0 && "$out" == "$expect" ]]; } || ok=0 ;;
		refuse) { [[ $rc -ne 0 && "$out" == refusing:* ]]; } || ok=0 ;;
		*)      { [[ $rc -ne 0 && "$out" == *"$expect"* ]]; } || ok=0 ;;
	esac
	if (( ok )); then
		printf '  ok   %s\n' "$name"; pass=$((pass + 1))
	else
		printf '  FAIL %s\n       expected %s, got rc=%s out=%s\n' "$name" "$expect" "$rc" "${out//$'\n'/ | }"
		fail=$((fail + 1))
	fi
}

echo "docker-guard: wiring and team boundary"
run_case "wired, same team"                 exec  pi-testing-1 tcp://pi-dind-1:2375 ps
run_case "cross-team daemon refused"        refuse pi-testing-2 tcp://pi-dind-1:2375 ps
run_case "cross-cutting agent, any daemon"  exec  pi-research  tcp://pi-dind-2:2375 ps
run_case "socket mount refused"             "must be tcp" pi-testing-1 unix:///var/run/docker.sock ps
run_case "no team in daemon name"           "must be tcp" pi-testing-1 tcp://dind:2375 ps
run_case "wrong port refused"               "must be tcp" pi-testing-1 tcp://pi-dind-1:2376 ps
run_case "unwired agent refused"            "not wired"  pi-testing-1 "" ps

echo "docker-guard: prefix injection"
run_case "build tag prefixed"               "EXEC build -t pi-testing-1-app ." pi-testing-1 tcp://pi-dind-1:2375 build -t app .
run_case "build tag idempotent"             "EXEC build -t pi-testing-1-app ." pi-testing-1 tcp://pi-dind-1:2375 build -t pi-testing-1-app .
run_case "run --name prefixed"              "EXEC run --name pi-testing-1-rig alpine true" pi-testing-1 tcp://pi-dind-1:2375 run --name rig alpine true
run_case "compose project injected"         "EXEC compose -p pi-testing-1 up -d" pi-testing-1 tcp://pi-dind-1:2375 compose up -d

echo "docker-guard: existing objects are agent-scoped"
run_case "rm own container"                 "EXEC rm pi-testing-1-rig" pi-testing-1 tcp://pi-dind-1:2375 rm pi-testing-1-rig
run_case "rm peer container refused"        "off limits" pi-testing-1 tcp://pi-dind-1:2375 rm pi-coding-1-rig
run_case "exec peer container refused"      "off limits" pi-testing-1 tcp://pi-dind-1:2375 exec pi-coding-1-rig sh
run_case "logs own container"               "EXEC logs --tail 50 pi-testing-1-rig" pi-testing-1 tcp://pi-dind-1:2375 logs --tail 50 pi-testing-1-rig

echo "docker-guard: unknown verbs fail closed"
run_case "system prune refused"             "not allowed" pi-testing-1 tcp://pi-dind-1:2375 system prune -af
run_case "no verb refused"                  "usage" pi-testing-1 tcp://pi-dind-1:2375

printf '\ndocker-guard: %d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
