#!/usr/bin/env bash
# Unit tests for utils/grant-lab-access.sh — the only tool that writes the
# operator's policy files, and until now the only fleet script with no tests.
#
# The script is refused-into-a-corner from inside a container on purpose, so the
# cases drive it with PI_GRANT_ALLOW_CONTAINER=1 and a throwaway policy dir.
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_DIR/utils/grant-lab-access.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# NO docker stub here on purpose: utils/list-agents.sh parses the compose file via
# `docker compose config`, and a stub that answers nothing makes it report "compose
# config is not valid JSON" — a fixture poorer than reality, hiding the real path.

pass=0; fail=0
run() {  # run <agent> <pattern> [flags…] → stdout+stderr, sets RC
	# PI_GRANT_FORCE_CONTAINER: the script's "am I in a container?" probe is true
	# on a dev box and FALSE on a CI VM, so a case that relies on it must say which
	# world it is testing — otherwise it asserts the environment, not the code
	OUT="$(PI_FLEET_KIT_HOME="$TMP/home" \
		PI_GRANT_ALLOW_CONTAINER="${ALLOW_CONTAINER:-1}" \
		PI_GRANT_FORCE_CONTAINER="${FORCE_CONTAINER:-0}" \
		bash "$SCRIPT" "$@" 2>&1)"; RC=$?
}
expect_ok()   { local n="$1"; if (( RC == 0 )); then printf '  ok   %s\n' "$n"; pass=$((pass+1)); else printf '  FAIL %s\n       rc=%s out=%s\n' "$n" "$RC" "$OUT"; fail=$((fail+1)); fi; }
expect_refuse() { local n="$1" m="$2"; if (( RC != 0 )) && [[ "$OUT" == *"$m"* ]]; then printf '  ok   %s\n' "$n"; pass=$((pass+1)); else printf '  FAIL %s\n       expected refusal naming %q, got rc=%s out=%s\n' "$n" "$m" "$RC" "$OUT"; fail=$((fail+1)); fi; }

echo "grant-lab-access: the wildcard, by kind"

run pi-worker-a '*' --networks
expect_ok "networks: '*' is accepted — the operator's 'no per-network auth'"
[[ "$(cat "$TMP/home/.guard/pi-worker-a.networks" 2>/dev/null)" == "*" ]] \
	&& { echo "  ok   networks: the file contains exactly '*'"; pass=$((pass+1)); } \
	|| { echo "  FAIL networks: file content is '$(cat "$TMP/home/.guard/pi-worker-a.networks" 2>/dev/null)'"; fail=$((fail+1)); }

run pi-worker-a '*' --dry-run --networks
expect_ok "networks: '*' --dry-run is allowed and writes nothing"

run pi-worker-a '*'
expect_refuse "containers: '*' is refused" "refused for CONTAINERS"
run pi-worker-a '*'
case "$OUT" in
	*"exec and cp into every"*) printf '  ok   containers: the refusal gives the real reason (exec/cp), not a false fleet claim\n'; pass=$((pass+1)) ;;
	*) printf '  FAIL containers: refusal reason is not the exec/cp one: %s\n' "$OUT"; fail=$((fail+1)) ;;
esac

echo "grant-lab-access: patterns that can only look like they work"

for pat in 'pi-*' 'pi-agents_*' 'dind-*' 'proxy-*' 'pi-docker-proxy-*'; do
	run pi-worker-a "$pat" --networks
	expect_refuse "networks: '$pat' refused (matches fleet plumbing)" "would match the fleet's own networks"
done
run pi-worker-a 'pi-*'
expect_refuse "containers: 'pi-*' refused" "would match the fleet's own containers"

echo "grant-lab-access: ordinary use still works"

run pi-worker-a 'pentest-lab-*'
expect_ok "containers: a lab pattern is written"
[[ "$(cat "$TMP/home/.guard/pi-worker-a.allow" 2>/dev/null)" == "pentest-lab-*" ]] \
	&& { echo "  ok   containers: lands in <agent>.allow"; pass=$((pass+1)); } \
	|| { echo "  FAIL containers: wrong file content"; fail=$((fail+1)); }
run pi-worker-a 'pentest-lab-*'
expect_ok "idempotent: the same pattern again is a no-op"
[[ "$(grep -c 'pentest-lab-\*' "$TMP/home/.guard/pi-worker-a.allow")" == "1" ]] \
	&& { echo "  ok   idempotent: the file is not duplicated"; pass=$((pass+1)); } \
	|| { echo "  FAIL idempotent: pattern written twice"; fail=$((fail+1)); }
run pi-testing-1 'pentest-lab'
expect_ok "networks: an exact network name is accepted"
run pi-worker-a 'pentest-lab*' --networks
expect_ok "networks: a plain lab glob is accepted"

echo "grant-lab-access: the two refusal floors around the tool itself"

run not-an-agent 'pentest-lab-*'
expect_refuse "unknown agent is refused" "is not a fleet agent"
ALLOW_CONTAINER=0 FORCE_CONTAINER=1 run pi-worker-a 'pentest-lab-*'
expect_refuse "running inside a container is refused without the override" "run it on the HOST"

printf '\ngrant-lab-access: %d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
