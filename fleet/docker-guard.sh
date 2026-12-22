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

# target_of <value-taking flags> — first positional argument of $args, skipping
# flags and the values they consume. Reads the global `args` array.
target_of() {
	local vf=" $1 " i=0 a
	while (( i < ${#args[@]} )); do
		a="${args[$i]}"
		if [[ "$a" == --*=* ]]; then i=$((i + 1)); continue; fi
		if [[ "$a" == -* ]]; then
			if [[ "$vf" == *" $a "* ]]; then i=$((i + 2)); else i=$((i + 1)); fi
			continue
		fi
		printf '%s' "$a"
		return 0
	done
	return 1
}

case "$verb" in
	build)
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
		has_project=0
		for a in "${args[@]}"; do
			case "$a" in -p|--project-name|--project-name=*) has_project=1 ;; esac
		done
		if (( has_project )); then out=("${args[@]}"); else out=(-p "${prefix%?}" "${args[@]}"); fi ;;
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
		target="$(target_of "$value_flags")" || refuse "$verb: a target is required"
		[[ "$target" == "$prefix"* ]] \
			|| refuse "$verb $target — only ${prefix}* (another agent's containers are off limits)"
		out=("${args[@]}") ;;
	ps|images|version|info|pull)
		out=("${args[@]}") ;;
	*)
		refuse "docker verb '$verb' is not allowed through the guard" ;;
esac

exec "$REAL_DOCKER" "$verb" "${out[@]}"
