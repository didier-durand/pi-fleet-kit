#!/usr/bin/env bash
# fleet/docker-guard.sh — the only path to `docker` for a fleet agent.
#
# Installed as /usr/local/bin/docker by the sandbox image (a thin shim execs
# this file), so an agent typing `docker …` goes through here — no discipline
# required. This file lives in fleet/ because that directory is mounted
# read-only into EVERY agent at /fleet: any agent that ever gets a DOCKER_HOST
# therefore also gets the guard.
#
# What it enforces (docs/dind.md):
#   1. the agent is wired to a daemon, and the endpoint is tcp://pi-dind-<team>:2375
#   2. the agent's name suffix matches the daemon's team (no cross-team daemons)
#   3. names are prefixed pi-<agent>- (build tags, run/create names, compose projects)
#   4. verbs that act on an EXISTING object (rm, exec, logs, …) may only target
#      pi-<agent>-* — a peer's containers are off limits, even inside one team
#   5. anything unparseable is refused (fail-closed)
#
# Read verbs (ps, images, version, info, pull) pass through unchanged: knowing
# that a container exists is not a power.
set -euo pipefail

REAL_DOCKER="${PI_REAL_DOCKER:-/usr/bin/docker}"

refuse() {
	echo "refusing: $*" >&2
	exit 1
}

agent="${PI_AGENT_ID:-}"
[[ -n "$agent" ]] || refuse "PI_AGENT_ID is unset — cannot tell which agent is calling"
[[ -n "${DOCKER_HOST:-}" ]] || refuse "this agent is not wired to a daemon (DOCKER_HOST is unset)"

[[ "$DOCKER_HOST" =~ ^tcp://pi-dind-([0-9]+):2375$ ]] \
	|| refuse "DOCKER_HOST must be tcp://pi-dind-<team>:2375 (got ${DOCKER_HOST})"
daemon_team="${BASH_REMATCH[1]}"

my_team=""
case "$agent" in
	*-[0-9]) my_team="${agent##*-}" ;;
	*) my_team="" ;;   # cross-cutting role: belongs to no team, any daemon is fine
esac
if [[ -n "$my_team" && "$my_team" != "$daemon_team" ]]; then
	refuse "$agent is wired to a daemon of another team (${DOCKER_HOST})"
fi

prefix="${agent}-"
ws="/pi-agents/${agent}"

# Flags a fleet container may never carry: each one is a namespace, capability
# or device override — inside a privileged daemon, `--privileged` alone is the
# documented host-equivalent path (docs/dind.md).
deny_dangerous_flags() {
	local a
	for a in "${args[@]}"; do
		case "$a" in
			--privileged|--privileged=*|--pid=*|--ipc=*|--uts=*|--userns=*|\
			--net=host|--network=host|--cgroupns=*|--device|--device=*|\
			--cap-add|--cap-add=*|--security-opt|--security-opt=*|\
			--volumes-from|--volumes-from=*|--runtime=*|--device-cgroup-rule=*)
				refuse "$verb: '$a' is not allowed in a fleet container" ;;
		esac
	done
}

# A BIND source must be the agent's OWN workspace: the daemon mounts all of
# pi-agents, so an unrestricted bind is a read path into every peer's files.
# Named and anonymous volumes are daemon-internal (no host path) and allowed.
check_volume_spec() {
	local spec="$1" src=""
	case "$spec" in
		*:*) src="${spec%%:*}" ;;     # <source>:<dest>[:opts]
		*) return 0 ;;                # destination only = anonymous volume
	esac
	case "$src" in
		/*) ;;                        # absolute = bind: must be ours
		*) return 0 ;;                # named volume: daemon-side storage
	esac
	# string-prefix matching alone is not enough: /ws/../peer starts with /ws/
	case "/${src}/" in
		*/../*) refuse "mount source '$src' must not contain '..'" ;;
	esac
	[[ "$src" == "$ws" || "$src" == "$ws/"* ]] \
		|| refuse "mount source '$src' is outside your workspace ($ws) — a peer's files are not yours to read"
}

check_mount_spec() {
	local spec="$1" part type="" src=""
	local -a parts=()
	IFS=',' read -r -a parts <<< "$spec"
	for part in "${parts[@]}"; do
		case "$part" in
			type=*) type="${part#type=}" ;;
			source=*|src=*) src="${part#*=}" ;;
		esac
	done
	case "$type" in
		bind)
			[[ -n "$src" ]] || refuse "--mount type=bind needs source="
			check_volume_spec "${src}:x" ;;   # reuse the bind rules
		volume|tmpfs) return 0 ;;             # daemon-internal storage
		*) refuse "--mount type '${type:-?}' is not allowed" ;;
	esac
}

validate_mounts() {
	local i=0 a spec
	while (( i < ${#args[@]} )); do
		a="${args[$i]}"
		case "$a" in
			-v|--volume)
				spec="${args[$((i + 1))]:-}"
				[[ -n "$spec" ]] || refuse "$verb: $a needs a value"
				check_volume_spec "$spec"
				i=$((i + 2)) ;;
			-v=*)
				check_volume_spec "${a#-v=}"
				i=$((i + 1)) ;;
			--volume=*)
				check_volume_spec "${a#--volume=}"
				i=$((i + 1)) ;;
			--mount)
				spec="${args[$((i + 1))]:-}"
				[[ -n "$spec" ]] || refuse "$verb: --mount needs a value"
				check_mount_spec "$spec"
				i=$((i + 2)) ;;
			--mount=*)
				check_mount_spec "${a#--mount=}"
				i=$((i + 1)) ;;
			-v*|--volume*|--mount*)
				# any other spelling (-vfoo, --volumeX) is not understood, so it
				# cannot be validated — fail closed rather than pass it through
				refuse "unrecognised mount option '$a'" ;;
			*)
				i=$((i + 1)) ;;
		esac
	done
}

# Every positional argument of a target-taking verb must be ours — not just the
# first one (`rm -f mine peer` must not delete the peer's container).
validate_targets() {
	local i=0 a seen=0
	while (( i < ${#args[@]} )); do
		a="${args[$i]}"
		if [[ "$a" == -* ]]; then
			if [[ " $value_flags " == *" $a "* ]]; then i=$((i + 2)); else i=$((i + 1)); fi
			continue
		fi
		[[ "$a" == "$prefix"* ]] \
			|| refuse "$verb $a — only ${prefix}* (another agent's containers are off limits)"
		seen=$((seen + 1))
		i=$((i + 1))
	done
	(( seen > 0 )) || refuse "$verb: a target is required"
}

verb="${1:-}"
[[ -n "$verb" ]] || refuse "usage: docker <verb> [args…]"
shift
args=("$@")
out=()

# prefix_tag <tag> — idempotent
prefix_tag() {
	local t="$1"
	[[ "$t" == "$prefix"* ]] && printf '%s' "$t" || printf '%s%s' "$prefix" "$t"
}

case "$verb" in
	build)
		# the context is tarred CLIENT-side; an absolute path outside the agent's
		# own filesystem is a mistake at best and a leak at worst
		for a in "${args[@]}"; do
			case "$a" in
				/*) [[ "$a" == /workspace || "$a" == /workspace/* ]] \
						|| refuse "build context '$a' must live under /workspace" ;;
			esac
		done
		i=0
		while (( i < ${#args[@]} )); do
			case "${args[$i]}" in
				-t|--tag)
					[[ -n "${args[$((i + 1))]:-}" ]] || refuse "build: ${args[$i]} needs a value"
					out+=("${args[$i]}" "$(prefix_tag "${args[$((i + 1))]}")")
					i=$((i + 2)) ;;
				--tag=*)
					out+=("--tag=$(prefix_tag "${args[$i]#--tag=}")")
					i=$((i + 1)) ;;
				*)
					out+=("${args[$i]}")
					i=$((i + 1)) ;;
			esac
		done ;;
	run|create)
		deny_dangerous_flags
		validate_mounts
		has_name=0
		for a in "${args[@]}"; do
			case "$a" in --name|--name=*) has_name=1 ;; esac
		done
		if (( has_name )); then
			i=0
			while (( i < ${#args[@]} )); do
				case "${args[$i]}" in
					--name)
						[[ -n "${args[$((i + 1))]:-}" ]] || refuse "$verb: --name needs a value"
						out+=("--name" "$(prefix_tag "${args[$((i + 1))]}")")
						i=$((i + 2)) ;;
					--name=*)
						out+=("--name=$(prefix_tag "${args[$i]#--name=}")")
						i=$((i + 1)) ;;
					*)
						out+=("${args[$i]}")
						i=$((i + 1)) ;;
				esac
			done
		else
			out=("--name" "${prefix}$(date +%s)-$$" "${args[@]}")
		fi ;;
	compose)
		# A compose file declares mounts, privileges and namespaces — the exact
		# things this guard exists to constrain. Injecting -p is not validation,
		# so compose is refused until a validator reads the file (docs/dind.md).
		refuse "docker compose is not available through the guard yet — use run/build (docs/dind.md)" ;;
	rm|rmi|exec|logs|stop|start|restart|inspect|stats)
		# value-taking flags differ per verb (-f is "follow" for logs, "--format"
		# for inspect), so the list is per verb rather than global
		case "$verb" in
			logs)    value_flags="--tail --since --until -n" ;;
			exec)    value_flags="-e --env -u --user -w --workdir" ;;
			inspect) value_flags="--type --format" ;;
			stats)   value_flags="--format" ;;
			*)       value_flags="" ;;
		esac
		validate_targets
		out=("${args[@]}") ;;
	ps|images|version|info|pull)
		out=("${args[@]}") ;;
	*)
		refuse "docker verb '$verb' is not allowed through the guard" ;;
esac

exec "$REAL_DOCKER" "$verb" "${out[@]}"
