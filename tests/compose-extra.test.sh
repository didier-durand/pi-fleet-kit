#!/usr/bin/env bash
# Tests for utils/check-compose-extra.sh — the shape checker for the external
# skills overlay (docs/extra-skills.md §4, §5 C1–C8).
#
# The overlay is a capability channel: it may add read-only skill mounts and
# nothing else. Every case below is a way to smuggle something else in, plus the
# one case that must stay allowed (a restriction).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK="$ROOT/utils/check-compose-extra.sh"
BASE="$ROOT/compose.yml"
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s: %s\n' "$1" "${2:-}" >&2; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/skills/good-skill"
# the fixture fleet must look like a fleet: compose.yml next to its .env, because
# the checker's docker gate speaks only when it can resolve the variables
cp "$ROOT/compose.yml" "$TMP/compose.yml"
cp "$ROOT/.env" "$TMP/.env" 2>/dev/null || true
FIXTURE_BASE="$TMP/compose.yml"
printf -- '---\nname: good-skill\ndescription: fixture\n---\n' > "$TMP/skills/good-skill/SKILL.md"

# run <expected-exit> <name> <yaml-body> [extra-args]
run() {
	local want="$1" name="$2" body="$3"; shift 3
	local f="$TMP/case.yml"
	printf '%s\n' "$body" > "$f"
	local out rc
	out="$(bash "$CHECK" "${FIXTURE_BASE:-$BASE}" "$f" "$@" 2>&1)"; rc=$?
	if [[ "$rc" == "$want" ]]; then ok "$name"; else bad "$name" "exit $rc (want $want) · $(echo "$out" | head -2 | tr '\n' ' ')"; fi
	if [[ "$want" != "0" ]]; then
		# a refusal must say WHICH service and WHY, not just "invalid"
		grep -q "FAIL" <<< "$out" && ok "$name: says which rule" || bad "$name: says which rule" "no FAIL line"
	fi
}

SVC="services:
  pi-worker-a:
    volumes:"
mount() { printf '%s' "- $1:/home/pi/.pi/agent/skills/$2:ro"; }

echo "cannot check is not 'fine'"
out="$(bash "$CHECK" "$TMP/no-compose.yml" "$TMP/case.yml" 2>&1)"; rc=$?
[[ "$rc" == "2" ]] && ok "a missing base compose → exit 2 (cannot check)" || bad "cannot-check exit" "exit $rc"

echo "C1 · not configured"
out="$(bash "$CHECK" "$BASE" "$TMP/does-not-exist.yml" 2>&1)"; rc=$?
[[ "$rc" == "0" ]] && ok "absent overlay is not an error" || bad "absent overlay" "exit $rc"

echo "valid overlay"
run 0 "one skill" "services:
  pi-worker-a:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/good-skill:ro"
run 0 "several agents and skills" "services:
  pi-worker-a:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/good-skill:ro
  pi-review-1:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/good-skill:ro"

echo "read-only is mandatory"
run 1 "no mode (src:dst)" "services:
  pi-worker-a:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/good-skill"
run 1 "explicit rw" "services:
  pi-worker-a:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/good-skill:rw"

echo "the target must be that agent's own skill root"
run 1 "target under ~/.agents/skills" "services:
  pi-worker-a:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.agents/skills/good-skill:ro"
run 1 "target under /repo-skills" "services:
  pi-worker-a:
    volumes:
      - $TMP/skills/good-skill:/repo-skills/good-skill:ro"
run 1 "target at the agent dir root (not skills/)" "services:
  pi-worker-a:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/good-skill:ro"
run 1 "docker socket" "services:
  pi-worker-a:
    volumes:
      - /var/run/docker.sock:/home/pi/.pi/agent/skills/good-skill:ro"

echo "skill names are directory names, never paths"
run 1 "name with .." "services:
  pi-worker-a:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/../escape:ro"
run 1 "name with uppercase" "services:
  pi-worker-a:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/BadName:ro"

echo "one target per service"
run 1 "two mounts, one target" "services:
  pi-worker-a:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/dup:ro
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/dup:ro"

echo "capabilities are refused"
run 1 "privileged" "services:
  pi-worker-a:
    privileged: true"
run 1 "cap_add" "services:
  pi-worker-a:
    cap_add:
      - SYS_ADMIN"
run 1 "devices" "services:
  pi-worker-a:
    devices:
      - /dev/kvm"
run 1 "security_opt seccomp=unconfined" "services:
  pi-worker-a:
    security_opt:
      - seccomp=unconfined"

echo "BUT a restriction stays allowed (a refusal must never forbid a restriction)"
run 0 "security_opt no-new-privileges" "services:
  pi-worker-a:
    security_opt:
      - no-new-privileges:true
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/good-skill:ro"

echo "policy surfaces are refused"
run 1 "environment" "services:
  pi-worker-a:
    environment:
      - PI_MODEL_ALLOW=*"
run 1 "command" "services:
  pi-worker-a:
    command: [\"--model\", \"x\"]"
run 1 "env_file" "services:
  pi-worker-a:
    env_file:
      - /tmp/x.env"
run 1 "pid host" "services:
  pi-worker-a:
    pid: host"
run 1 "network_mode" "services:
  pi-worker-a:
    network_mode: host"
run 1 "unknown top-level key" "volumes:
  sneaky:
    driver: local"

echo "services: agents only"
run 1 "unknown service" "services:
  pi-nobody:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/good-skill:ro"
run 1 "an infrastructure service" "services:
  pi-docker-proxy-1:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/good-skill:ro"

echo "C8 · --verify-sources (host only)"
run 0 "existing source" "services:
  pi-worker-a:
    volumes:
      - $TMP/skills/good-skill:/home/pi/.pi/agent/skills/good-skill:ro" --verify-sources
run 1 "stale source" "services:
  pi-worker-a:
    volumes:
      - $TMP/skills/vanished:/home/pi/.pi/agent/skills/vanished:ro" --verify-sources

echo
if (( FAIL == 0 )); then
	printf 'compose-extra-checker: %d passed, 0 failed\n' "$PASS"
	exit 0
fi
printf 'compose-extra-checker: %d passed, %d FAILED\n' "$PASS" "$FAIL" >&2
exit 1
