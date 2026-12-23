#!/usr/bin/env bash
# fleet/docker-guard.sh — the only path to `docker` for a fleet agent.
#
# Installed as /usr/local/bin/docker by the sandbox image (a thin shim execs
# this file), so an agent typing `docker …` goes through here — no discipline
# required. This file lives in fleet/ because that directory is mounted
# read-only into EVERY agent at /fleet: any agent that ever gets a DOCKER_HOST
# therefore also gets the guard.
#
# THE POLICY — one decision per thing a container can attach to:
#
#   path        bind sources must be the agent's OWN workspace, no '..'
#   namespace   pid/ipc/uts/userns/cgroupns/network: never host, never another
#               container's (`container:<name>` is a namespace join too)
#   volume      named volumes are daemon-global → prefixed pi-<agent>-; anonymous
#               volumes are allowed (daemon-internal, no host path)
#   device      `--device` refused
#   capability  `--cap-add`, `--security-opt`, `--privileged` refused
#   network     host mode refused; `container:<peer>` refused
#
# Plus: names/tags/projects are prefixed pi-<agent>- (collision safety), verbs
# that act on EXISTING objects may only target pi-<agent>-* (a peer's containers
# are off limits), `compose` is refused (a compose file declares all of the
# above, and injecting -p is not validation), and anything unparseable fails
# closed. Read verbs (ps, images, version, info, pull) pass through.
set -euo pipefail

REAL_DOCKER="${PI_REAL_DOCKER:-/usr/bin/docker}"

refuse() {
	echo "refusing: $*" >&2
	exit 1
}

agent="${PI_AGENT_ID:-}"
[[ -n "$agent" ]] || refuse "PI_AGENT_ID is unset — cannot tell which agent is calling. It is exported by the entrypoint for the agent's own shell; from a host \`docker exec\`, pass it: docker exec -e PI_AGENT_ID=<agent> <container> docker …"
[[ -n "${DOCKER_HOST:-}" ]] || refuse "this agent is not wired to a daemon (DOCKER_HOST is unset)"

[[ "$DOCKER_HOST" =~ ^tcp://pi-dind-([0-9]+):2375$ ]] \
	|| refuse "DOCKER_HOST must be tcp://pi-dind-<team>:2375 (got ${DOCKER_HOST})"
daemon_team="${BASH_REMATCH[1]}"

# Home team: declared explicitly when the name does not carry it (the worker
# pool: pi-worker-a..d), otherwise inferred from a numeric suffix. A suffix-less
# agent with no declaration is a cross-cutting role — any daemon is fine.
my_team="${PI_DIND_TEAM:-}"
if [[ -z "$my_team" ]]; then
	case "$agent" in
		*-[0-9]) my_team="${agent##*-}" ;;
		*) my_team="" ;;
	esac
fi
[[ -z "$my_team" || "$my_team" =~ ^[0-9]+$ ]] 	|| refuse "PI_DIND_TEAM must be a team number (got ${PI_DIND_TEAM})"
if [[ -n "$my_team" && "$my_team" != "$daemon_team" ]]; then
	refuse "$agent (home team ${my_team}) is wired to a daemon of another team (${DOCKER_HOST})"
fi

prefix="${agent}-"
ws="/pi-agents/${agent}"
verb="${1:-}"
[[ -n "$verb" ]] || refuse "usage: docker <verb> [args…]"
shift
args=("$@")
out=()

# --- helpers ------------------------------------------------------------------

# rewrite_volume_spec <spec> → prints the (possibly prefixed) spec, or refuses.
#   <dest>                    anonymous volume  → allowed as-is
#   <name>:<dest>[:opts]      named volume      → prefixed pi-<agent>-<name>
#   /abs/path:<dest>[:opts]   bind             → own workspace only, no '..'
rewrite_volume_spec() {
	local spec="$1" src rest
	case "$spec" in
		*:*) src="${spec%%:*}"; rest="${spec#*:}" ;;
		*) printf '%s' "$spec"; return 0 ;;   # anonymous: unchanged
	esac
	case "$src" in
		"") printf '%s' "$spec"; return 0 ;;  # ':dest' — anonymous
		/*)                                  # bind
			case "/${src}/" in
				*/../*) refuse "mount source '$src' must not contain '..'" ;;
			esac
			[[ "$src" == "$ws" || "$src" == "$ws/"* ]] \
				|| refuse "mount source '$src' is outside your workspace ($ws) — a peer's files are not yours to read"
			printf '%s' "$spec"
			return 0 ;;
		*)
			# a plain volume name; anything else (relative path, './x') is a
			# mistake we refuse rather than reclassify
			[[ "$src" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] \
				|| refuse "volume source '$src' must be an absolute path or a plain volume name"
			if [[ "$src" == "$prefix"* ]]; then
				printf '%s' "$spec"          # already ours: unchanged
			else
				printf '%s%s:%s' "$prefix" "$src" "$rest"
			fi ;;
	esac
}

# rewrite_mount_spec <spec> — the --mount form (comma key=value list)
rewrite_mount_spec() {
	local spec="$1" part type="" src="" rest="" outspec=""
	local -a parts=() kept=()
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
			rewrite_volume_spec "${src}:/x" >/dev/null   # reuse the bind rules
			printf '%s' "$spec"
			return 0 ;;
		volume)
			[[ -n "$src" ]] || { printf '%s' "$spec"; return 0; }   # anonymous
			[[ "$src" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] \
				|| refuse "volume source '$src' must be a plain volume name"
			if [[ "$src" == "$prefix"* ]]; then printf '%s' "$spec"; return 0; fi
			for part in "${parts[@]}"; do
				case "$part" in
					source=*) kept+=("source=${prefix}${src}") ;;
					src=*)    kept+=("src=${prefix}${src}") ;;
					*)        kept+=("$part") ;;
				esac
			done
			outspec="$(IFS=,; printf '%s' "${kept[*]}")"
			printf '%s' "$outspec"
			return 0 ;;
		tmpfs)
			printf '%s' "$spec"
			return 0 ;;
		*)
			refuse "--mount type '${type:-?}' is not allowed" ;;
	esac
}

# rewrite_mounts — walk args up to `--`, validating and rewriting attachments
rewrite_mounts() {
	local i=0 a spec
	while (( i < ${#args[@]} )); do
		a="${args[$i]}"
		[[ "$a" == "--" ]] && return 0        # everything after is the command
		case "$a" in
			-v|--volume)
				spec="${args[$((i + 1))]:-}"
				[[ -n "$spec" ]] || refuse "$verb: $a needs a value"
				args[i + 1]="$(rewrite_volume_spec "$spec")"
				i=$((i + 2)) ;;
			-v=*)
				args[i]="-v=$(rewrite_volume_spec "${a#-v=}")"
				i=$((i + 1)) ;;
			--volume=*)
				args[i]="--volume=$(rewrite_volume_spec "${a#--volume=}")"
				i=$((i + 1)) ;;
			--mount)
				spec="${args[$((i + 1))]:-}"
				[[ -n "$spec" ]] || refuse "$verb: --mount needs a value"
				args[i + 1]="$(rewrite_mount_spec "$spec")"
				i=$((i + 2)) ;;
			--mount=*)
				args[i]="--mount=$(rewrite_mount_spec "${a#--mount=}")"
				i=$((i + 1)) ;;
			-v*|--volume*|--mount*)
				refuse "unrecognised mount option '$a'" ;;
			*)
				i=$((i + 1)) ;;
		esac
	done
}

# deny_dangerous_flags — namespace, device and capability attachments
deny_dangerous_flags() {
	local a
	for a in "${args[@]}"; do
		[[ "$a" == "--" ]] && return 0
		case "$a" in
			--privileged|--privileged=*|\
			--pid=*|--ipc=*|--uts=*|--userns=*|--cgroupns=*|\
			--net=host|--network=host|--net=container:*|--network=container:*|\
			--device|--device=*|--device-cgroup-rule=*|\
			--cap-add|--cap-add=*|--security-opt|--security-opt=*|\
			--volumes-from|--volumes-from=*|--runtime=*|--link|--link=*)
				refuse "$verb: '$a' is not allowed in a fleet container" ;;
		esac
	done
}

# Every positional argument of a target-taking verb must be ours — not just the
# first one (`rm -f mine peer` must not delete the peer's container).
validate_targets() {
	local i=0 a seen=0
	while (( i < ${#args[@]} )); do
		a="${args[$i]}"
		if [[ "$a" == "--" ]]; then
			# `docker exec [OPTS] CONTAINER COMMAND…` — after -- comes the
			# command, not a target. `docker rm/stop/… [OPTS] NAME…` — after --
			# come the names, so validation must continue there.
			[[ "$verb" == "exec" ]] && return 0
			i=$((i + 1))
			continue
		fi
		if [[ "$a" == -* ]]; then
			if [[ " $value_flags " == *" $a "* ]]; then i=$((i + 2)); else i=$((i + 1)); fi
			continue
		fi
		[[ "$a" == "$prefix"* ]] \
			|| refuse "$verb $a — only ${prefix}* (another agent's containers are off limits)"
		seen=$((seen + 1))
		# `exec CONTAINER COMMAND…`: everything after the container is the
		# command, so stop validating (the other verbs accept many names)
		[[ "$verb" == "exec" ]] && return 0
		i=$((i + 1))
	done
	(( seen > 0 )) || refuse "$verb: a target is required"
}

prefix_tag() {
	local t="$1"
	[[ "$t" == "$prefix"* ]] && printf '%s' "$t" || printf '%s%s' "$prefix" "$t"
}

# --- verb dispatch ------------------------------------------------------------

case "$verb" in
	build)
		# the context is tarred CLIENT-side; an absolute path outside the agent's
		# own filesystem is a mistake at best and a leak at worst
		for a in "${args[@]}"; do
			case "$a" in
				/*) [[ "$a" == /workspace || "$a" == /workspace/* ]] \
						|| refuse "build context '$a' must live under /workspace" ;;
				--net=*|--network=*)
					[[ "${a#*=}" == "none" ]] \
						|| refuse "build: '${a}' is not allowed (only --network=none)" ;;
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
		rewrite_mounts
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
