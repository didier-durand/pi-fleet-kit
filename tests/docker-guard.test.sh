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

# a stub "real" docker that also knows a container listing, so the guard can
# resolve an ID to a name the way it resolves everything else: by asking the daemon
cat > "$STUB_DIR/docker-ls" <<'STUBLS'
#!/usr/bin/env bash
if [[ "${1:-}" == "container" && "${2:-}" == "ls" ]]; then
	printf '%s\t%s\n' \
		aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa "pi-worker-a-run1" \
		bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb "pi-worker-a-run2" \
		1f6cb9473a0900000000000000000000000000000000000000000000000000abcd "pentest-lab-dvga" \
		7f00d00dcafe0000000000000000000000000000000000000000000000000000aa "pi-testing-1-box"
	exit 0
fi
printf 'EXEC %s\n' "$*"
STUBLS
chmod +x "$STUB_DIR/docker-ls"

# a stub whose listing contains an all-hex container NAME, which must still be
# judged as a name (docker accepts name-or-ID in the same position)
cat > "$STUB_DIR/docker-ls-hexname" <<'STUBHEX'
#!/usr/bin/env bash
if [[ "${1:-}" == "container" && "${2:-}" == "ls" ]]; then
	printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\tpi-worker-a-run1\n'
	printf 'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc\tdeadbeefcafe\n'
	exit 0
fi
printf 'EXEC %s\n' "$*"
STUBHEX
chmod +x "$STUB_DIR/docker-ls-hexname"

# two containers sharing one 4-hex prefix: docker would call that ambiguous too
cat > "$STUB_DIR/docker-ls-ambiguous" <<'STUBAMB'
#!/usr/bin/env bash
if [[ "${1:-}" == "container" && "${2:-}" == "ls" ]]; then
	printf 'abcd11111111111111111111111111111111111111111111111111111111111111\tpi-worker-a-one\n'
	printf 'abcd22222222222222222222222222222222222222222222222222222222222222\tpi-worker-a-two\n'
	exit 0
fi
printf 'EXEC %s\n' "$*"
STUBAMB
chmod +x "$STUB_DIR/docker-ls-ambiguous"

# a stub whose listing fails: the guard cannot resolve an ID, which is a
# could-not-check and must never be reported as a refusal
cat > "$STUB_DIR/docker-ls-dead" <<'STUBDEAD'
#!/usr/bin/env bash
if [[ "${1:-}" == "container" ]]; then
	echo "error during connect: daemon unreachable" >&2
	exit 1
fi
printf 'EXEC %s\n' "$*"
STUBDEAD
chmod +x "$STUB_DIR/docker-ls-dead"

# a stub "real" docker that answers like the socket proxy on a refused section
cat > "$STUB_DIR/docker-403" <<'STUB403'
#!/usr/bin/env bash
echo "<html><body><h1>403 Forbidden</h1>Request forbidden by administrative rules.</body></html>" >&2
exit 1
STUB403
chmod +x "$STUB_DIR/docker-403"

# a policy dir that authorises nothing, for the "not yours" cases
EMPTY_POLICY="$(mktemp -d)"
# a policy that authorises the all-hex NAME, to prove names are matched as names
HEX_POLICY="$(mktemp -d)"
printf 'deadbeefcafe\n' > "$HEX_POLICY/pi-worker-a.allow"
trap 'rm -rf "$EMPTY_POLICY" "$HEX_POLICY"' EXIT

# the exec allowlist is a read-only policy FILE (an env var would be
# agent-writable, which is the hole this replaced)
POLICY_DIR="$(mktemp -d)"
printf '# labs the operator authorises\npentest-lab-*\n' > "$POLICY_DIR/pi-worker-a.allow"
printf 'pentest-lab-*\n' > "$POLICY_DIR/pi-testing-1.allow"
printf 'pentest-lab-*\n' > "$POLICY_DIR/pi-testing-2.allow"
printf '# lab networks this agent may attach to\npentest-lab-*\n' > "$POLICY_DIR/pi-worker-a.networks"
printf 'pentest-lab-*\n' > "$POLICY_DIR/pi-testing-1.networks"
trap 'rm -rf "$STUB_DIR" "$POLICY_DIR"' EXIT

pass=0
fail=0

# run_case <name> <expect: exec|refuse|refuse-match> <agent> <docker-host> <args…>
run_case() {
	local name="$1" expect="$2" agent="$3" host="$4"
	shift 4
	local out rc ok
	out="$(PI_AGENT_ID="$agent" DOCKER_HOST="$host" PI_REAL_DOCKER="$STUB_DIR/docker" \
		PI_DIND_TEAM="${TEAM:-}" bash "$GUARD" "$@" 2>&1)"
	rc=$?
	# audit lines ([guard] …) are expected output, not the result
	out="$(printf '%s\n' "$out" | grep -v '^\[guard\] ' || true)"
	ok=1
	case "$expect" in
		exec)   { [[ $rc -eq 0 && "$out" == EXEC* ]]; } || ok=0 ;;
		EXEC*)
			# a glob is intended here: generated container names vary
			# shellcheck disable=SC2053
			{ [[ $rc -eq 0 && "$out" == $expect ]]; } || ok=0 ;;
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

# run_hp <name> <expect> <agent> <args…> — the host-proxy profile, with the
# host agents root and (optionally) an exec allowlist / read-only flag
run_hp() {
	local name="$1" expect="$2" agent="$3"
	shift 3
	local out rc ok
	out="$(PI_AGENT_ID="$agent" DOCKER_HOST="tcp://pi-docker-proxy-${TEAM:-1}:2375" \
		PI_REAL_DOCKER="${HP_STUB:-$STUB_DIR/docker}" PI_DIND_TEAM="${TEAM:-}" \
		PI_HOST_AGENTS_ROOT="${HP_ROOT-/host/pi-agents}" \
		PI_GUARD_POLICY_DIR="${HP_POLICY:-$POLICY_DIR}" PI_GUARD_READONLY="${HP_RO:-0}" \
		PI_PROXY_GRANT="${HP_GRANT-CONTAINERS,EXEC,IMAGES,NETWORKS,POST,ALLOW_START,ALLOW_STOP,ALLOW_RESTARTS}" \
		PI_FLEET_REGISTRY="${HP_REGISTRY:-$REPO_DIR/fleet/agent-registry.md}" \
		bash "$GUARD" "$@" 2>&1)"
	rc=$?
	# the audit line ([guard] exec …) is expected output, not the result
	out="$(printf '%s\n' "$out" | grep -v '^\[guard\] ' || true)"
	ok=1
	case "$expect" in
		exec)   { [[ $rc -eq 0 && "$out" == EXEC* ]]; } || ok=0 ;;
		EXEC*)
			# shellcheck disable=SC2053
			{ [[ $rc -eq 0 && "$out" == $expect ]]; } || ok=0 ;;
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

# The worker pool: letters, no numeric suffix, home team declared (PI_DIND_TEAM).
# Without the declaration a worker would be "cross-cutting" and the check would
# silently allow any daemon — the case below pins that it does not.
TEAM=1 run_case "worker, declared home team, own daemon"      exec   pi-worker-a tcp://pi-dind-1:2375 ps
TEAM=1 run_case "worker, declared home team, foreign daemon"  refuse pi-worker-a tcp://pi-dind-2:2375 ps
TEAM=2 run_case "worker of team 2, own daemon"                exec   pi-worker-c tcp://pi-dind-2:2375 ps
TEAM=2 run_case "worker of team 2, team-1 daemon refused"     refuse pi-worker-c tcp://pi-dind-1:2375 ps
TEAM=x run_case "non-numeric home team refused"               "team number" pi-worker-a tcp://pi-dind-1:2375 ps
run_case "socket mount refused"             "must be tcp" pi-testing-1 unix:///var/run/docker.sock ps
run_case "no team in daemon name"           "must be tcp" pi-testing-1 tcp://dind:2375 ps
run_case "wrong port refused"               "must be tcp" pi-testing-1 tcp://pi-dind-1:2376 ps
run_case "unwired agent refused"            "not wired"  pi-testing-1 "" ps

echo "docker-guard: prefix injection"
run_case "build tag prefixed"               "EXEC build -t pi-testing-1-app ." pi-testing-1 tcp://pi-dind-1:2375 build -t app .
run_case "build tag idempotent"             "EXEC build -t pi-testing-1-app ." pi-testing-1 tcp://pi-dind-1:2375 build -t pi-testing-1-app .
run_case "run --name prefixed"              "EXEC run --name pi-testing-1-rig alpine true" pi-testing-1 tcp://pi-dind-1:2375 run --name rig alpine true

echo "docker-guard: existing objects are agent-scoped"
run_case "rm own container"                 "EXEC rm pi-testing-1-rig" pi-testing-1 tcp://pi-dind-1:2375 rm pi-testing-1-rig
run_case "rm peer container refused"        "off limits" pi-testing-1 tcp://pi-dind-1:2375 rm pi-coding-1-rig
run_case "exec peer container refused"      "off limits" pi-testing-1 tcp://pi-dind-1:2375 exec pi-coding-1-rig sh
run_case "logs own container"               "EXEC logs --tail 50 pi-testing-1-rig" pi-testing-1 tcp://pi-dind-1:2375 logs --tail 50 pi-testing-1-rig

echo "docker-guard: unknown verbs fail closed"
run_case "system prune refused"             "not allowed" pi-testing-1 tcp://pi-dind-1:2375 system prune -af
run_case "no verb refused"                  "usage" pi-testing-1 tcp://pi-dind-1:2375

echo "docker-guard: mounts are scoped to the agent's own workspace"
run_case "own workspace allowed"            "EXEC run --name pi-testing-1-x -v /pi-agents/pi-testing-1:/src alpine ls" \
	pi-testing-1 tcp://pi-dind-1:2375 run --name x -v /pi-agents/pi-testing-1:/src alpine ls
run_case "peer workspace refused"           "outside your workspace" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm -v /pi-agents/pi-coding-2:/x alpine cat /x/f
run_case "peer workspace via --volume= refused" "outside your workspace" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm --volume=/pi-agents/pi-coding-2:/x alpine ls /x
run_case "peer workspace via --mount refused"   "outside your workspace" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm --mount type=bind,source=/pi-agents/pi-coding-2,target=/x alpine ls /x
run_case "named volume via --mount must be in scope" "is not in your scope" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm --mount type=volume,source=mydata,target=/x alpine ls /x
run_case "volumes-from refused"             "not allowed" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm --volumes-from pi-coding-2-x alpine ls /
run_case "host path refused"                "outside your workspace" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm -v /etc:/x alpine ls /x

echo "docker-guard: privilege and namespace overrides are refused"
run_case "--privileged refused"             "not allowed" pi-testing-1 tcp://pi-dind-1:2375 run --rm --privileged alpine id
run_case "--pid=host refused"               "not allowed" pi-testing-1 tcp://pi-dind-1:2375 run --rm --pid=host alpine ps aux
run_case "--net=host refused"               "not allowed" pi-testing-1 tcp://pi-dind-1:2375 run --rm --net=host alpine true
run_case "--cap-add refused"                "not allowed" pi-testing-1 tcp://pi-dind-1:2375 run --rm --cap-add=SYS_ADMIN alpine true
run_case "--device refused"                 "not allowed" pi-testing-1 tcp://pi-dind-1:2375 run --rm --device /dev/sda alpine true
run_case "security-opt no-new-privileges allowed (it only restricts)" \
	"EXEC run --name pi-testing-1-* --rm --security-opt no-new-privileges:true alpine true" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm --security-opt no-new-privileges:true alpine true
run_case "security-opt no-new-privileges= form allowed" \
	"EXEC run --name pi-testing-1-* --rm --security-opt=no-new-privileges alpine true" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm --security-opt=no-new-privileges alpine true
run_case "--security-opt refused"           "not allowed" pi-testing-1 tcp://pi-dind-1:2375 run --rm --security-opt seccomp=unconfined alpine true

echo "docker-guard: every target is checked, not just the first"
run_case "rm peer as 2nd target refused"    "off limits" pi-testing-1 tcp://pi-dind-1:2375 rm -f pi-testing-1-mine pi-coding-2-theirs
run_case "stop peer as 2nd target refused"  "off limits" pi-testing-1 tcp://pi-dind-1:2375 stop pi-testing-1-mine pi-coding-2-theirs
run_case "rm two own containers allowed"    "EXEC rm -f pi-testing-1-a pi-testing-1-b" \
	pi-testing-1 tcp://pi-dind-1:2375 rm -f pi-testing-1-a pi-testing-1-b

echo "docker-guard: build contexts stay in the agent's filesystem"
run_case "relative context allowed"         "EXEC build -t pi-testing-1-x ." pi-testing-1 tcp://pi-dind-1:2375 build -t x .
run_case "/workspace context allowed"       "EXEC build -t pi-testing-1-x /workspace" pi-testing-1 tcp://pi-dind-1:2375 build -t x /workspace
run_case "daemon-side context refused"      "must live under /workspace" pi-testing-1 tcp://pi-dind-1:2375 build -t x /pi-agents/pi-coding-2

echo "docker-guard: traversal and alternate mount spellings (round-3 blockers)"
run_case ".. traversal to a peer refused"    "must not contain" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm -v /pi-agents/pi-testing-1/../pi-coding-2:/x alpine ls /x
run_case ".. traversal to the host refused"  "must not contain" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm -v /pi-agents/pi-testing-1/../../../etc:/x alpine ls /x
run_case "-v= short form checked"            "outside your workspace" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm -v=/pi-agents/pi-coding-2:/x alpine ls /x
run_case "-v= own workspace allowed"         "EXEC run --name pi-testing-1-x -v=/pi-agents/pi-testing-1:/src alpine ls" \
	pi-testing-1 tcp://pi-dind-1:2375 run --name x -v=/pi-agents/pi-testing-1:/src alpine ls
run_case "unknown -v spelling refused"       "unrecognised mount option" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm -vfoo alpine ls /
run_case ".. traversal via --mount refused"  "must not contain" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm --mount type=bind,source=/pi-agents/pi-testing-1/../pi-coding-2,target=/x alpine ls /x
run_case "anonymous volume allowed"          "EXEC run --name pi-testing-1-x -v /data alpine ls /data" \
	pi-testing-1 tcp://pi-dind-1:2375 run --name x -v /data alpine ls /data
run_case "named volume must be in scope"        "is not in your scope" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm -v mydata:/data alpine ls /data

echo "docker-guard: compose — version is a read, everything else is refused"
run_case "compose version allowed"           exec   pi-testing-1 tcp://pi-dind-1:2375 compose version
run_case "compose --version allowed"         exec   pi-testing-1 tcp://pi-dind-1:2375 compose --version
run_case "compose up refused"                "not available" pi-testing-1 tcp://pi-dind-1:2375 compose up -d
run_case "compose run refused"               "not available" pi-testing-1 tcp://pi-dind-1:2375 compose run --rm svc
run_case "compose down refused"              "not available" pi-testing-1 tcp://pi-dind-1:2375 compose down
run_case "compose up refused"                "not available through the guard" \
	pi-testing-1 tcp://pi-dind-1:2375 compose -f /workspace/compose.yml up -d
run_case "compose run refused"               "not available through the guard" \
	pi-testing-1 tcp://pi-dind-1:2375 compose run --rm evil cat /etc/passwd

echo "docker-guard: one case per ATTACHMENT KIND (the review's matrix)"
# path
run_case "path: own workspace ok"        "EXEC run --name pi-testing-1-x -v /pi-agents/pi-testing-1:/s alpine ls" \
	pi-testing-1 tcp://pi-dind-1:2375 run --name x -v /pi-agents/pi-testing-1:/s alpine ls
run_case "path: peer refused"            "outside your workspace" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm -v /pi-agents/pi-coding-2:/s alpine ls
# namespace
run_case "namespace: --pid=host refused" "not allowed" pi-testing-1 tcp://pi-dind-1:2375 run --rm --pid=host alpine true
run_case "namespace: --network=container peer refused" "not allowed" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm --network=container:pi-coding-2-theirs alpine true
run_case "namespace: --net=container peer refused"     "not allowed" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm --net=container:pi-coding-2-theirs alpine true
run_case "namespace: --ipc=container peer refused"     "not allowed" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm --ipc=container:pi-coding-2-theirs alpine true
# volume
run_case "volume: peer volume refused, not rewritten" "is not in your scope" \
	pi-testing-1 tcp://pi-dind-1:2375 run --name x -v pi-coding-2-data:/x alpine ls
run_case "volume: relative source refused" "absolute path or a plain volume name" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm -v ../pi-coding-2:/x alpine ls
run_case "volume: --volumes-from refused"  "not allowed" pi-testing-1 tcp://pi-dind-1:2375 run --rm --volumes-from peer alpine true
# device
run_case "device: --device refused"       "not allowed" pi-testing-1 tcp://pi-dind-1:2375 run --rm --device /dev/sda alpine true
# capability
run_case "capability: --privileged refused" "not allowed" pi-testing-1 tcp://pi-dind-1:2375 run --rm --privileged alpine true
run_case "capability: --cap-add refused"    "not allowed" pi-testing-1 tcp://pi-dind-1:2375 run --rm --cap-add=SYS_ADMIN alpine true
# network
run_case "network: --net=host refused"      "not allowed" pi-testing-1 tcp://pi-dind-1:2375 run --rm --net=host alpine true

echo "docker-guard: build cannot reach the fleet network"
run_case "build --network=host refused"     "only --network=none" pi-testing-1 tcp://pi-dind-1:2375 build --network=host -t x .
run_case "build --network=none allowed"     "EXEC build --network=none -t pi-testing-1-x ." \
	pi-testing-1 tcp://pi-dind-1:2375 build --network=none -t x .

echo "docker-guard: -- ends docker's flags"
run_case "command arg after -- is not a mount" "EXEC run --name pi-testing-1-x --rm alpine -- -v /etc:/x" \
	pi-testing-1 tcp://pi-dind-1:2375 run --name x --rm alpine -- -v /etc:/x

echo "docker-guard: IDENTITY — an allowed call reaches the CLI unchanged"
# The invariant: for allowed input, the EXEC line equals what the agent typed
# (plus the documented rewrites: tag, --name, project, volume source). Every
# case here is an input that needs NO rewrite, so it must come out identical.
identity() {  # identity <name> <args…>
	local name="$1"; shift
	local out
	out="$(PI_AGENT_ID=pi-testing-1 DOCKER_HOST=tcp://pi-dind-1:2375 PI_REAL_DOCKER="$STUB_DIR/docker" \
		bash "$GUARD" "$@" 2>&1)"
	if [[ "$out" == "EXEC $*" ]]; then
		printf '  ok   %s\n' "$name"; pass=$((pass + 1))
	else
		printf '  FAIL %s\n       expected EXEC %s\n       got      %s\n' "$name" "$*" "$out"
		fail=$((fail + 1))
	fi
}

identity "ps"                       ps -a
identity "images"                   images --format '{{.Repository}}'
identity "version"                  version --format '{{.Server.Version}}'
run_case "own volume already prefixed (unchanged)" \
	"EXEC run --name pi-testing-1-* -v pi-testing-1-data:/x alpine ls /x" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm -v pi-testing-1-data:/x alpine ls /x
run_case "own bind (name generated)"      "EXEC run --name pi-testing-1-*-v /pi-agents/pi-testing-1:/s alpine ls /s" \
	pi-testing-1 tcp://pi-dind-1:2375 run --rm -v /pi-agents/pi-testing-1:/s alpine ls /s
identity "exec with -- command"     exec pi-testing-1-x -- ls -l /
identity "exec with flags"          exec -e A=b pi-testing-1-x env
identity "rm -- own container"      rm -- pi-testing-1-x
identity "logs with --tail"         logs --tail 50 pi-testing-1-x
identity "build with own tag"       build -t pi-testing-1-app .

# run_pool <name> <expect> <agent> <args…> — the shared worker-pool proxy
run_pool() {
	local name="$1" expect="$2" agent="$3"
	shift 3
	local out rc ok
	out="$(PI_AGENT_ID="$agent" DOCKER_HOST="tcp://pi-docker-proxy-workers:2375" \
		PI_REAL_DOCKER="$STUB_DIR/docker" PI_DIND_TEAM="${TEAM:-}" \
		PI_HOST_AGENTS_ROOT="${HP_ROOT-/host/pi-agents}" \
		PI_GUARD_POLICY_DIR="${HP_POLICY:-$POLICY_DIR}" PI_GUARD_READONLY="${HP_RO:-0}" \
		PI_PROXY_GRANT="${HP_GRANT-CONTAINERS,EXEC,IMAGES,POST}" \
		PI_FLEET_REGISTRY="$REPO_DIR/fleet/agent-registry.md" \
		bash "$GUARD" "$@" 2>&1)"
	rc=$?
	out="$(printf '%s\n' "$out" | grep -v '^\[guard\] ' || true)"
	ok=1
	case "$expect" in
		exec)   { [[ $rc -eq 0 && "$out" == EXEC* ]]; } || ok=0 ;;
		refuse) { [[ $rc -ne 0 && "$out" == refusing:* ]]; } || ok=0 ;;
		*)      { [[ $rc -ne 0 && "$out" == *"$expect"* ]]; } || ok=0 ;;
	esac
	if (( ok )); then printf '  ok   %s\n' "$name"; pass=$((pass + 1))
	else printf '  FAIL %s\n       expected %s, got rc=%s out=%s\n' "$name" "$expect" "$rc" "${out//$'\n'/ | }"; fail=$((fail + 1)); fi
}

echo "docker-guard: host-proxy profile (docs/host-proxy.md)"

# --- profile selection ------------------------------------------------------
TEAM=1 run_hp "proxy endpoint → host-proxy profile"        exec   pi-testing-1 ps
TEAM=1 run_case "unix socket still refused"                "must be tcp" pi-testing-1 unix:///var/run/docker.sock ps
TEAM=1 run_case "host.docker.internal refused"             "must be tcp" pi-testing-1 tcp://host.docker.internal:2375 ps

# --- read-only profile ------------------------------------------------------
HP_RO=1 TEAM=1 run_hp "read: ps allowed"                   exec   pi-testing-1 ps
HP_RO=1 TEAM=1 run_hp "read: logs on own container"        exec   pi-testing-1 logs pi-testing-1-x
HP_RO=1 TEAM=1 run_hp "read: run refused"                  "read-only" pi-testing-1 run alpine true
HP_RO=1 TEAM=1 run_hp "read: exec refused"                 "read-only" pi-testing-1 exec pi-testing-1-x true
HP_RO=1 TEAM=1 run_hp "read: cp refused"                   "read-only" pi-testing-1 cp pi-testing-1-x:/a /host/pi-agents/pi-testing-1/a
HP_RO=1 TEAM=1 run_hp "read: rm refused"                   "read-only" pi-testing-1 rm pi-testing-1-x

# --- write profile: attachments --------------------------------------------
TEAM=1 run_hp "bind: own workspace allowed"                exec   pi-testing-1 run -v /host/pi-agents/pi-testing-1:/src alpine ls
TEAM=1 run_hp "bind: peer workspace refused"               "outside your workspace" pi-testing-1 run -v /host/pi-agents/pi-coding-2:/src alpine ls
TEAM=1 run_hp "bind: /etc refused"                         "outside your workspace" pi-testing-1 run -v /etc:/src alpine ls
TEAM=1 run_hp "bind: docker.sock refused"                  "outside your workspace" pi-testing-1 run -v /var/run/docker.sock:/s alpine ls
TEAM=1 run_hp "network host refused"                       "not allowed" pi-testing-1 run --network host alpine true
TEAM=1 run_hp "fleet network refused"                      "never attachable" pi-testing-1 run --network pi-fleet-kit_default alpine true
TEAM=1 run_hp "own network allowed"                        exec   pi-testing-1 run --network pi-testing-1-lab alpine true
TEAM=1 run_hp "privileged refused"                         "not allowed" pi-testing-1 run --privileged alpine true
TEAM=1 run_hp "cap-add refused"                            "not allowed" pi-testing-1 run --cap-add NET_ADMIN alpine true
TEAM=1 run_hp "device refused"                             "not allowed" pi-testing-1 run --device /dev/kvm alpine true
TEAM=1 run_hp "security-opt refused"                       "not allowed" pi-testing-1 run --security-opt seccomp=unconfined alpine true
TEAM=1 run_hp "pid host refused"                           "not allowed" pi-testing-1 run --pid host alpine true
TEAM=1 run_hp "restart always refused"                     "host persistence" pi-testing-1 run --restart always alpine true
TEAM=1 run_hp "restart no allowed"                         exec   pi-testing-1 run --restart no alpine true

# --- the documented rewrite: /workspace == the host workspace ---------------
TEAM=1 run_hp "bind: /workspace rewritten to the host path"  "EXEC run --name pi-testing-1-*-v /host/pi-agents/pi-testing-1:/src alpine ls /src" pi-testing-1 run -v /workspace:/src alpine ls /src
TEAM=1 run_hp "bind: /workspace/sub rewritten"               "EXEC run --name pi-testing-1-*-v /host/pi-agents/pi-testing-1/runs:/r alpine ls /r" pi-testing-1 run -v /workspace/runs:/r alpine ls /r
TEAM=1 run_hp "bind: /workspace/../etc still refused"        "must not contain" pi-testing-1 run -v /workspace/../etc:/s alpine ls
TEAM=1 run_hp "cp: /workspace dest rewritten" exec pi-testing-1 cp pentest-lab-1:/x /workspace/03-artifacts/x

# --- exec / cp targets ------------------------------------------------------
TEAM=1 run_hp "exec: own container"                        exec   pi-testing-1 exec pi-testing-1-x true
TEAM=1 run_hp "exec: peer agent refused"                   "fleet infrastructure" pi-testing-1 exec pi-review-1 true
TEAM=1 run_hp "exec: another agent's prefix refused"       "not yours" pi-testing-1 exec pi-worker-b-x true
EMPTY_POLICY="$(mktemp -d)"
HP_POLICY="$EMPTY_POLICY" TEAM=1 run_hp "exec: lab without a policy file refused" "not in this agent's exec allowlist" pi-testing-1 exec pentest-lab-1 true
TEAM=1 run_hp "exec: lab allowed by allowlist"  exec pi-testing-1 exec pentest-lab-1 true
BAD_POLICY="$(mktemp -d)"; printf 'pi-*\n' > "$BAD_POLICY/pi-testing-1.allow"
HP_POLICY="$BAD_POLICY" TEAM=1 run_hp "policy matching the fleet aborts"  "matches the fleet container" pi-testing-1 ps
HP_ALLOW=pentest-lab-* HP_REGISTRY=/nonexistent TEAM=1 run_hp "allowlist without the registry refuses to run" "protected floor cannot be enforced" pi-testing-1 ps
TEAM=1 run_hp "cp: extract into workspace"      exec   pi-testing-1 cp pentest-lab-1:/root/loot.json /host/pi-agents/pi-testing-1/loot.json
TEAM=1 run_hp "cp: extract outside workspace refused" "resolves outside your workspace" pi-testing-1 cp pentest-lab-1:/etc/passwd /etc/passwd
TEAM=1 run_hp "cp: stdout allowed"              exec   pi-testing-1 cp pentest-lab-1:/x -
HP_ROOT= TEAM=1 run_hp "cp: host root unset refuses"          "PI_HOST_AGENTS_ROOT is unset" pi-testing-1 cp pentest-lab-1:/x /tmp/x

# --- the proxy's grant is the ceiling (BUILD=0, VOLUMES=0, no SYSTEM) ------
TEAM=1 run_hp "build refused: proxy has BUILD=0"           "needs BUILD=1" pi-testing-1 build -t x .
TEAM=1 run_hp "volume refused: proxy has VOLUMES=0"        "needs VOLUMES=1" pi-testing-1 volume create v
TEAM=1 run_hp "system prune refused"                       "not exposed" pi-testing-1 system prune -f
TEAM=1 run_hp "swarm refused"                              "not exposed" pi-testing-1 swarm init
TEAM=1 run_hp "plugin refused"                             "not exposed" pi-testing-1 plugin install x

# --- per-proxy grants: the pool proxy is narrower than the team proxies -----
HP_GRANT=CONTAINERS,EXEC,IMAGES,POST TEAM=1 run_hp "pool grant: network refused"    "needs NETWORKS=1" pi-worker-a network create lab
HP_GRANT=CONTAINERS,EXEC,IMAGES,POST TEAM=1 run_hp "pool grant: exec still allowed"  exec pi-worker-a exec pentest-lab-1 true
HP_GRANT=CONTAINERS,IMAGES,POST TEAM=1 run_hp "grant without EXEC: exec refused"     "needs EXEC=1" pi-testing-1 exec pentest-lab-1 true
HP_GRANT= TEAM=1 run_hp "no grant declared: read verb refused"                      "declares no grant" pi-testing-1 ps
HP_GRANT=IMAGES TEAM=1 run_hp "grant without CONTAINERS: ps refused"                 "needs CONTAINERS=1" pi-testing-1 ps

# --- lifecycle verbs need their OWN proxy section, not just CONTAINERS ------
HP_GRANT=CONTAINERS,EXEC,IMAGES,POST TEAM=1 run_hp "pool grant: start refused"   "needs ALLOW_START=1" pi-worker-a start pi-worker-a-x
HP_GRANT=CONTAINERS,EXEC,IMAGES,POST TEAM=1 run_hp "pool grant: stop refused"    "needs ALLOW_STOP=1" pi-worker-a stop pi-worker-a-x
HP_GRANT=CONTAINERS,EXEC,IMAGES,POST TEAM=1 run_hp "pool grant: restart refused" "needs ALLOW_RESTARTS=1" pi-worker-a restart pi-worker-a-x
TEAM=1 run_hp "team grant: start allowed"                                        exec pi-testing-1 start pi-testing-1-x
TEAM=1 run_hp "team grant: restart allowed"                                      exec pi-testing-1 restart pi-testing-1-x

# --- inspect -f: the short form must be a value flag, not a target ----------
TEAM=1 run_hp "inspect -f: template is not a target"      exec   pi-testing-1 inspect -f '{{.State.Status}}' pi-testing-1-x
TEAM=1 run_hp "inspect --format: template is not a target" exec   pi-testing-1 inspect --format '{{.State.Status}}' pi-testing-1-x

# --- a rewritten volume name is a DIFFERENT volume: it must be announced -----
# pi-testing-2 mounted a lab volume read-only, got rc=0 and an EMPTY directory:
# the guard had prefixed the name, Docker created a fresh empty volume, and
# nothing said so. Silent substitution is the worst failure mode here.
vol_audit() {  # vol_audit <name> <expect-substring> <args…>
	local name="$1" expect="$2"; shift 2
	local out
	out="$(PI_AGENT_ID=pi-worker-a DOCKER_HOST="tcp://pi-docker-proxy-workers:2375" \
		PI_REAL_DOCKER="$STUB_DIR/docker" PI_HOST_AGENTS_ROOT=/host/pi-agents \
		PI_GUARD_POLICY_DIR="$POLICY_DIR" PI_PROXY_GRANT=CONTAINERS,EXEC,IMAGES,POST \
		PI_FLEET_REGISTRY="$REPO_DIR/fleet/agent-registry.md" \
		bash "$GUARD" "$@" 2>&1)"
	if [[ "$out" == *"$expect"* ]]; then
		printf '  ok   %s\n' "$name"; pass=$((pass + 1))
	else
		printf '  FAIL %s\n       expected %s, got %s\n' "$name" "$expect" "${out//$'\n'/ | }"
		fail=$((fail + 1))
	fi
}
vol_audit "foreign volume: refused, not silently rewritten" \
	"is not in your scope" \
	run --rm -v pentest-lab-2_strix-runs:/r:ro alpine ls /r
vol_audit "unprefixed volume: refused with the correct form" \
	"write 'pi-worker-a-mydata:/dest'" \
	run --rm -v mydata:/x alpine ls /x
vol_audit "foreign volume via --mount: refused" \
	"is not in your scope" \
	run --rm --mount type=volume,source=pentest-lab-2_strix-runs,target=/r alpine ls /r
vol_audit "own volume: allowed, unchanged" \
	"-v pi-worker-a-data:/d" \
	run --rm -v pi-worker-a-data:/d alpine ls /d

# --- the FLAG must not change the decision (pi-testing-2's observation) -----
# Their endpoint refused 'inspect -f <fmt> <container>' while plain 'inspect
# <container>' succeeded: the same guard refusing a flag, not a container. The
# property to pin is agreement — both forms must reach the same verdict.
agree() {  # agree <name> <expect: exec|refuse> <container>
	local name="$1" expect="$2" c="$3" a b
	a="$(PI_AGENT_ID=pi-worker-a DOCKER_HOST="tcp://pi-docker-proxy-workers:2375" \
		PI_REAL_DOCKER="$STUB_DIR/docker" PI_HOST_AGENTS_ROOT=/host/pi-agents \
		PI_GUARD_POLICY_DIR="$POLICY_DIR" PI_PROXY_GRANT=CONTAINERS,EXEC,IMAGES,POST \
		PI_FLEET_REGISTRY="$REPO_DIR/fleet/agent-registry.md" \
		bash "$GUARD" inspect "$c" 2>&1; echo "rc=$?")"
	b="$(PI_AGENT_ID=pi-worker-a DOCKER_HOST="tcp://pi-docker-proxy-workers:2375" \
		PI_REAL_DOCKER="$STUB_DIR/docker" PI_HOST_AGENTS_ROOT=/host/pi-agents \
		PI_GUARD_POLICY_DIR="$POLICY_DIR" PI_PROXY_GRANT=CONTAINERS,EXEC,IMAGES,POST \
		PI_FLEET_REGISTRY="$REPO_DIR/fleet/agent-registry.md" \
		bash "$GUARD" inspect -f '{{.State.Status}}' "$c" 2>&1; echo "rc=$?")"
	local ra rb
	ra="$(printf '%s' "$a" | tail -1)"; rb="$(printf '%s' "$b" | tail -1)"
	if [[ "$ra" == "$rb" && "$ra" == "rc=0" && "$expect" == "exec" ]] || \
	   [[ "$ra" == "$rb" && "$ra" != "rc=0" && "$expect" == "refuse" ]]; then
		printf '  ok   %s\n' "$name"; pass=$((pass + 1))
	else
		printf '  FAIL %s\n       plain: %s | -f: %s\n' "$name" "$ra" "$rb"
		fail=$((fail + 1))
	fi
}
agree "inspect agrees with inspect -f (allowed container)"  exec   pentest-lab-1
agree "inspect agrees with inspect -f (refused container)"  refuse pi-review-1
agree "inspect agrees with inspect -f (own container)"      exec   pi-worker-a-x

# --- a policy READ failure is an infrastructure fault, not a decision -------
BROKEN_POLICY="$(mktemp -d)"; mkdir -p "$BROKEN_POLICY/pi-worker-a.allow"
HP_POLICY="$BROKEN_POLICY" TEAM=1 run_hp "unreadable policy: says so, not 'not allowed'" "infrastructure fault" pi-worker-a exec pentest-lab-1 id

# --- network policy: the same file-based control as containers --------------
TEAM=1 run_hp "network policy: lab network allowed"        exec   pi-worker-a run --network pentest-lab-2 alpine true
TEAM=1 run_hp "network policy: fleet network still refused" "never attachable" pi-worker-a run --network pi-agents_default alpine true
TEAM=1 run_hp "network policy: dind network refused"        "never attachable" pi-worker-a run --network dind-1-net alpine true
TEAM=1 run_hp "network policy: own network allowed"         exec   pi-worker-a run --network pi-worker-a-lab alpine true
TEAM=1 run_hp "network policy: bridge allowed"              exec   pi-worker-a run --network bridge alpine true
EMPTY_NET="$(mktemp -d)"; cp "$POLICY_DIR/pi-worker-a.allow" "$EMPTY_NET/"
HP_POLICY="$EMPTY_NET" TEAM=1 run_hp "network policy: no file → lab network refused" "is refused" pi-worker-a run --network pentest-lab-2 alpine true

# --- the guard must not depend on the CWD ------------------------------------
# The first allowlist implementation expanded ${PI_GUARD_EXEC_ALLOW} unquoted in a
# for-list, so a file in the agent's workspace whose name matched the pattern
# replaced the pattern itself: 'pentest-lab-*' became 'pentest-lab-readonly-…'
# and every lab container was refused. Reproduced from a real blocked run.
cwd_decoy() {  # cwd_decoy <name> <expect-substring|exec> <args…>
	local name="$1" expect="$2"; shift 2
	local d out rc
	d="$(mktemp -d)"; : >"$d/pentest-lab-readonly-reissue-064655"
	out="$( cd "$d" && PI_AGENT_ID=pi-worker-a DOCKER_HOST="tcp://pi-docker-proxy-workers:2375" \
		PI_REAL_DOCKER="$STUB_DIR/docker" PI_HOST_AGENTS_ROOT=/host/pi-agents \
		PI_GUARD_POLICY_DIR="$POLICY_DIR" PI_PROXY_GRANT=CONTAINERS,EXEC,IMAGES,POST \
		PI_FLEET_REGISTRY="$REPO_DIR/fleet/agent-registry.md" \
		bash "$GUARD" "$@" 2>&1 )"
	rc=$?
	rm -rf "$d"
	out="$(printf '%s\n' "$out" | grep -v '^\[guard\] ' || true)"
	if [[ "$expect" == "exec" ]]; then
		{ [[ $rc -eq 0 && "$out" == EXEC* ]]; } && { printf '  ok   %s\n' "$name"; pass=$((pass + 1)); return; }
	else
		{ [[ $rc -ne 0 && "$out" == *"$expect"* ]]; } && { printf '  ok   %s\n' "$name"; pass=$((pass + 1)); return; }
	fi
	printf '  FAIL %s\n       expected %s, got rc=%s out=%s\n' "$name" "$expect" "$rc" "${out//$'\n'/ | }"
	fail=$((fail + 1))
}
cwd_decoy "CWD decoy does not shadow the allowlist" exec exec pentest-lab-2-strix id
cwd_decoy "CWD decoy does not weaken the floor"     "fleet infrastructure" exec pi-review-1 id

# --- the cp audit line carries the DIRECTION (data out vs data in) ----------
cp_audit() {  # cp_audit <name> <expect-substring> <args…>
	local name="$1" expect="$2"; shift 2
	local out
	out="$(PI_AGENT_ID=pi-worker-a DOCKER_HOST="tcp://pi-docker-proxy-workers:2375" \
		PI_REAL_DOCKER="$STUB_DIR/docker" PI_HOST_AGENTS_ROOT=/host/pi-agents \
		PI_GUARD_POLICY_DIR="$POLICY_DIR" PI_PROXY_GRANT=CONTAINERS,EXEC,IMAGES,POST \
		PI_FLEET_REGISTRY="$REPO_DIR/fleet/agent-registry.md" \
		bash "$GUARD" "$@" 2>&1)"
	if [[ "$out" == *"$expect"* ]]; then
		printf '  ok   %s\n' "$name"; pass=$((pass + 1))
	else
		printf '  FAIL %s\n       expected %s, got %s\n' "$name" "$expect" "${out//$'\n'/ | }"
		fail=$((fail + 1))
	fi
}
cp_audit "audit: extraction shows ← container → host" \
	"[guard] cp   pi-worker-a ← pentest-lab-1:/etc/hostname → /host/pi-agents/pi-worker-a/x" \
	cp pentest-lab-1:/etc/hostname /workspace/x
cp_audit "audit: injection shows → container ← host" \
	"[guard] cp   pi-worker-a → pentest-lab-1:/tmp/p ← /host/pi-agents/pi-worker-a/p" \
	cp /workspace/p pentest-lab-1:/tmp/p

# --- read verbs honour the allowlist; mutating verbs do not ------------------
TEAM=1 run_hp "inspect a lab container (allowlist)"   exec pi-worker-a inspect pentest-lab-1
TEAM=1 run_hp "logs a lab container (allowlist)"      exec pi-worker-a logs --tail 5 pentest-lab-1
TEAM=1 run_hp "stats a lab container (allowlist)"     exec pi-worker-a stats pentest-lab-1
TEAM=1 run_hp "rm a lab container refused"            "never modified" pi-worker-a rm pentest-lab-1
TEAM=1 run_hp "stop a lab container refused"          "never modified" pi-worker-a stop pentest-lab-1
TEAM=1 run_hp "inspect the fleet refused"             "fleet infrastructure" pi-worker-a inspect pi-review-1
TEAM=1 run_hp "inspect a peer prefix refused"                              "not in this agent's exec allowlist" pi-worker-a inspect pi-worker-b-x
HP_POLICY="$EMPTY_POLICY" TEAM=1 run_hp "inspect a lab without a policy file refused" "not in this agent's exec allowlist" pi-worker-a inspect pentest-lab-1

# --- the refusal must be actionable: proxy name, flag, remedy ---------------
TEAM=1 run_hp "refusal names the proxy"                  "[proxy pi-docker-proxy-1]" pi-testing-1 build -t x .
TEAM=1 run_hp "refusal names the flag to raise"          "needs BUILD=1" pi-testing-1 build -t x .
TEAM=1 run_hp "refusal names the remedy"                 "Ask the operator to add BUILD (the bare section name" pi-testing-1 build -t x .

# --- a proxy 403 the guard did not predict is translated --------------------
hp403() {  # hp403 <name> <expect-substring> <args…>
	local name="$1" expect="$2"; shift 2
	local out rc
	out="$(PI_AGENT_ID=pi-testing-1 DOCKER_HOST="tcp://pi-docker-proxy-1:2375" \
		PI_REAL_DOCKER="$STUB_DIR/docker-403" PI_DIND_TEAM=1 \
		PI_HOST_AGENTS_ROOT=/host/pi-agents PI_PROXY_GRANT=CONTAINERS,EXEC,IMAGES,NETWORKS,POST \
		PI_FLEET_REGISTRY="$REPO_DIR/fleet/agent-registry.md" \
		bash "$GUARD" "$@" 2>&1)"
	rc=$?
	if [[ $rc -ne 0 && "$out" == *"$expect"* ]]; then
		printf '  ok   %s\n' "$name"; pass=$((pass + 1))
	else
		printf '  FAIL %s\n       expected %s, got rc=%s out=%s\n' "$name" "$expect" "$rc" "${out//$'\n'/ | }"
		fail=$((fail + 1))
	fi
}
hp403 "proxy 403 is translated, not raw HTML"   "was rejected by the proxy (HTTP 403)" ps
hp403 "translation names the proxy"             "[proxy pi-docker-proxy-1]" ps
hp403 "translation names the section"           "ps needs CONTAINERS=1" ps
hp403 "translation keeps the proxy's own words" "403 Forbidden" ps

# --- container IDs are resolved to names, then judged as names ---------------
# The canonical form an agent reaches for is an ID, because `docker ps` hands out
# IDs. Matching IDs against a name prefix refused an agent's OWN containers too.
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: own container by 12-hex ID allowed"      exec pi-worker-a inspect aaaaaaaaaaaa
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: own container by full 64-hex ID allowed" exec pi-worker-a inspect aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HP_STUB="$STUB_DIR/docker-ls" HP_POLICY="$EMPTY_POLICY" run_hp "id: foreign by ID judged as its NAME" "not yours and not in this agent" pi-testing-1 inspect 1f6cb9473a09
HP_STUB="$STUB_DIR/docker-ls" HP_POLICY="$EMPTY_POLICY" run_hp "id: the refusal names the resolved NAME, not the ID" "pentest-lab-dvga is not yours" pi-testing-1 inspect 1f6cb9473a09
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: allowlisted via its resolved name" exec pi-worker-a inspect 1f6cb9473a09
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: unknown ID is could-not-check"          "could not be checked" pi-worker-a inspect 0123456789ab
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: not the message of a policy refusal"    "not a policy decision" pi-worker-a inspect 0123456789ab
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: a NAME is never resolved (no hex)"      "not yours and not in this agent" pi-worker-a inspect zzzzzzzzzzzz
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: mutation by own ID still allowed"        exec pi-worker-a rm aaaaaaaaaaaa
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: mutation by allowlisted ID still refused" "only pi-worker-a-*" pi-worker-a rm 1f6cb9473a09
HP_STUB="$STUB_DIR/docker-ls-dead" run_hp "id: no daemon answer is could-not-check" "could not be checked" pi-worker-a inspect aaaaaaaaaaaa
HP_STUB="$STUB_DIR/docker-ls-dead" run_hp "id: no daemon answer still refuses"       refuse pi-worker-a inspect aaaaaaaaaaaa

# an all-hex container NAME is a legal name: docker resolves name-or-ID, and the
# resolver must not turn a name into a "could not be checked"
HP_STUB="$STUB_DIR/docker-ls-hexname" HP_POLICY="$HEX_POLICY" run_hp "id: an all-hex NAME is judged as a name" exec pi-worker-a inspect deadbeefcafe
HP_STUB="$STUB_DIR/docker-ls-hexname" HP_POLICY="$EMPTY_POLICY" run_hp "id: a foreign all-hex NAME is refused as a name" "not yours and not in this agent" pi-testing-1 inspect deadbeefcafe

# the review found exec/cp bypassing the resolution entirely: they find their own
# target and judged it as a literal string
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: exec by own ID allowed"            exec pi-worker-a exec aaaaaaaaaaaa sh -c true
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: exec by allowlisted lab ID allowed" exec pi-worker-a exec 1f6cb9473a09 id
HP_STUB="$STUB_DIR/docker-ls" HP_POLICY="$EMPTY_POLICY" run_hp "id: exec by foreign ID judged as its NAME" "not yours and not in this agent" pi-testing-1 exec 1f6cb9473a09 id
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: cp by own ID allowed"             exec pi-worker-a cp aaaaaaaaaaaa:/tmp/x /workspace/x
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: cp by allowlisted ID allowed"     exec pi-worker-a cp /workspace/x 1f6cb9473a09:/tmp/x
# docker resolves any unique prefix, not only >=12 hex
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: a 4-hex prefix of an own container" exec pi-worker-a inspect aaaa
# two containers sharing a prefix is a could-not-check, never a policy refusal
HP_STUB="$STUB_DIR/docker-ls-ambiguous" run_hp "id: an ambiguous prefix is could-not-check" "could not be checked" pi-worker-a inspect abcd
HP_STUB="$STUB_DIR/docker-ls-ambiguous" run_hp "id: an ambiguous prefix is not called not-yours" "not a policy decision" pi-worker-a inspect abcd

# an inline `target_ok "$(resolve_arg …)"` refused TWICE: `refuse` exits, but only the
# subshell, so the outer command ran with an empty name and emitted the ownership
# sentence the first refusal exists to keep out of an agent's mouth
one_refusal() {  # one_refusal <name> <agent> <args…>
	local name="$1" agent="$2"; shift 2
	local out rc refuses
	out="$(HP_STUB="$STUB_DIR/docker-ls-dead" PI_AGENT_ID="$agent" \
		DOCKER_HOST="tcp://pi-docker-proxy-${TEAM:-1}:2375" PI_REAL_DOCKER="$STUB_DIR/docker-ls-dead" \
		PI_DIND_TEAM="${TEAM:-}" PI_HOST_AGENTS_ROOT="${HP_ROOT-/host/pi-agents}" \
		PI_GUARD_POLICY_DIR="$POLICY_DIR" PI_GUARD_READONLY=0 \
		PI_PROXY_GRANT="CONTAINERS,EXEC,IMAGES,POST" bash "$GUARD" "$@" 2>&1)"
	rc=$?
	refuses="$(printf '%s\n' "$out" | grep -c '^refusing:' || true)"
	if [[ $rc -ne 0 && $refuses -eq 1 ]] && ! printf '%s' "$out" | grep -q "not yours"; then
		printf '  ok   %s\n' "$name"; pass=$((pass + 1))
	else
		printf '  FAIL %s\n       expected ONE refusal and no ownership sentence, got rc=%s refusals=%s out=%s\n' \
			"$name" "$rc" "$refuses" "${out//$'\n'/ | }"
		fail=$((fail + 1))
	fi
}

# every verb in the reach table needs an ID case, not just the one verb I tested first
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: logs by own ID"    exec pi-worker-a logs aaaaaaaaaaaa
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: stats by own ID"   exec pi-worker-a stats aaaaaaaaaaaa --no-stream
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: top by own ID"     exec pi-worker-a top aaaaaaaaaaaa
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: port by own ID"    exec pi-worker-a port aaaaaaaaaaaa
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: stop by own ID"    exec pi-worker-a stop aaaaaaaaaaaa
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: start by own ID"   exec pi-worker-a start aaaaaaaaaaaa
HP_STUB="$STUB_DIR/docker-ls" run_hp "id: restart by own ID" exec pi-worker-a restart aaaaaaaaaaaa
HP_STUB="$STUB_DIR/docker-ls" HP_POLICY="$EMPTY_POLICY" run_hp "id: logs by foreign ID is refused" "not yours and not in this agent" pi-testing-1 logs 1f6cb9473a09

one_refusal "id: exec an unresolvable ID refuses exactly once" pi-worker-a exec aaaa sh -c true
one_refusal "id: cp an unresolvable ID refuses exactly once"  pi-worker-a cp aaaa:/tmp/x /workspace/x

# --- the shared pool endpoint ------------------------------------------------
TEAM=1 run_pool "team agent on the pool proxy refused"     "shared pool proxy" pi-testing-1 ps
TEAM= run_pool "teamless worker on the pool proxy allowed" exec pi-worker-a ps

# --- dind profile keeps its contract ---------------------------------------
TEAM=1 run_case "dind: cp is not available"                "only available in the host-proxy profile" pi-testing-1 tcp://pi-dind-1:2375 cp a b
TEAM=1 run_case "dind: network is not available"           "only available in the host-proxy profile" pi-testing-1 tcp://pi-dind-1:2375 network ls
TEAM=1 run_case "dind: tag is not available"               "only available in the host-proxy profile" pi-testing-1 tcp://pi-dind-1:2375 tag a b

# --- guard-version: the rollout state, measurable -----------------------------
# Asked when something looks wrong: which guard code is the agent actually running?
# The guard is mounted and re-read per invocation, so the answer is its file digest —
# and it must answer even with no daemon wired, because that is when it gets asked.
guard_version() {
	local out rc
	out="$(env -u DOCKER_HOST bash "$GUARD" guard-version 2>&1)"; rc=$?
	if [[ $rc -eq 0 && "$out" == *"guard: "*"docker-guard.sh"* && "$out" == *"sha256: "* ]]; then
		printf '  ok   guard-version reports its file and digest without a daemon\n'; pass=$((pass + 1))
	else
		printf '  FAIL guard-version (rc=%s): %s\n' "$rc" "$out"; fail=$((fail + 1))
	fi
}
guard_version

# --- tag: the destination is ours, the source is an input ---------------------
# Prefixing the SOURCE made every pulled image untaggable: `docker tag alpine:latest mine:1`
# turned into "images/pi-<agent>-alpine:latest/tag" → No such image (pi-testing-2, 2026-12-30)
HP_POLICY="$POLICY_DIR" run_hp "tag: a PULLED image can be tagged into our namespace" "EXEC tag alpine:latest pi-worker-a-mine:1" pi-worker-a tag alpine:latest mine:1
HP_POLICY="$POLICY_DIR" run_hp "tag: the destination is namespaced, the source is not"     "EXEC tag ghcr.io/x/y:1 pi-worker-a-probe:1" pi-worker-a tag ghcr.io/x/y:1 probe:1
HP_POLICY="$POLICY_DIR" run_hp "tag: an already-namespaced destination is untouched"      "EXEC tag alpine pi-worker-a-x:1" pi-worker-a tag alpine pi-worker-a-x:1
HP_POLICY="$POLICY_DIR" run_hp "rmi: a foreign ref stays refused"                         "only pi-worker-a-*" pi-worker-a rmi ghcr.io/github/super-linter:latest

# --- networks: the reachable set is NOT scoped per agent (operator decision) ---
# A NETWORKS grant is a host-wide read by design. Pinning it here so the next reader
# does not "fix" it into a per-agent policy: that version existed for one afternoon
# and was reverted as too much to manage and as a silent narrowing for team agents.
HP_POLICY="$POLICY_DIR" run_hp "net: ls is unfiltered"                        exec pi-worker-a network ls
HP_POLICY="$POLICY_DIR" run_hp "net: inspect any network (grant is the gate)"  exec pi-worker-a network inspect pentest-lab
HP_POLICY="$EMPTY_POLICY" run_hp "net: inspect does NOT consult .networks"     exec pi-worker-a network inspect some-other-lab
HP_GRANT="CONTAINERS,EXEC,IMAGES,POST" run_hp "net: without the NETWORKS grant, inspect is refused" "needs NETWORKS" pi-worker-a network inspect pentest-lab
HP_POLICY="$POLICY_DIR" run_hp "net: connect stays refused"                   "attaching a container to a network" pi-worker-a network connect pentest-lab c1
HP_POLICY="$POLICY_DIR" run_hp "net: disconnect stays refused"                "attaching a container to a network" pi-worker-a network disconnect pentest-lab c1

# --- the reach map, made mechanical ------------------------------------------
# Every defect in this file's history was a rule that was right where it was
# tested and absent where it was reached: exec/cp bypassing the resolution, and
# `target_ok "$(resolve_arg …)"` refusing twice because `refuse` ends only the
# subshell. Asking "which paths can reach this rule" is the review's job; these
# three checks are the part a machine can hold.
static_case() {  # static_case <name> <0-if-ok-command…>
	local name="$1"; shift
	if "$@"; then printf '  ok   %s\n' "$name"; pass=$((pass + 1))
	else printf '  FAIL %s\n' "$name"; fail=$((fail + 1)); fi
}

# 1. no refusal reachable through a command substitution in an argument position:
#    `refuse` exits the subshell, so the caller runs with "" and speaks a second,
#    false refusal. This is the class fixed in #54.
no_inline_judge() { ! grep -q 'target_ok "\$(' "$GUARD"; }
static_case "reach: no target is judged through an inline command substitution" no_inline_judge

# 2. a second target parser is a silent bypass. Three places derive a container
#    from argv: the shared walk, exec's own finder, cp's src/dst parse. The count
#    is asserted so that ADDING one fails here and forces a row in the reach table
#    (docs/host-proxy.md) and a case in this file.
parser_count() { [[ "$(grep -c 'resolve_arg "' "$GUARD")" -eq 3 ]]; }   # walk · exec · cp
static_case "reach: exactly the three known target parsers resolve their target" parser_count

# 3. a fallback that bypasses a layer must say so: the mkfifo branch drops the
#    403 translation, so it must print before it execs.
fifo_fallback_speaks() {
	awk '/mkfifo "\$fifo" 2>\/dev\/null \|\| \{/,/^\}/' "$GUARD" | grep -q 'echo "\[guard\]'
}
static_case "reach: the FIFO fallback announces the layer it skips" fifo_fallback_speaks

# 4. the reach table is the registry. A count cannot see an OMISSION — the exec/cp
#    defect added no call sites at all — so every container-taking verb named in
#    docs/host-proxy.md must have an ID case here. A new verb can now fail three
#    ways: no row in the table, no case here, or no resolve_arg call.
reach_table_covered() {
	local doc="$REPO_DIR/docs/host-proxy.md" v missing=()
	local verbs
	verbs="$(awk '/### The reach map/,/^Five greps|^### The five/' "$doc" \
		| sed -n 's/^| \([^|]*\) |.*/\1/p' | grep -o '`[a-z]*`' | tr -d '`' | sort -u)"
	[[ -n "$verbs" ]] || { echo "          no verbs parsed from the reach table"; return 1; }
	for v in $verbs; do
		grep -qE "\"[^\"]*\" +exec +pi-[a-z0-9-]+ +$v +[0-9a-f]{4,}" "$BASH_SOURCE" || missing+=("$v")
	done
	if (( ${#missing[@]} )); then echo "          no ID case for: ${missing[*]}"; return 1; fi
	return 0
}
static_case "reach: every verb in the reach table has an ID case" reach_table_covered

printf '\ndocker-guard: %d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
