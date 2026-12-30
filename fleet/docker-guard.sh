#!/usr/bin/env bash
# fleet/docker-guard.sh — the only path to `docker` for a fleet agent.
#
# Installed as /usr/local/bin/docker by the sandbox image (a thin shim execs
# this file), so an agent typing `docker …` goes through here — no discipline
# required. This file lives in fleet/ because that directory is mounted
# read-only into EVERY agent at /fleet: any agent that ever gets a DOCKER_HOST
# therefore also gets the guard.
#
# TWO PROFILES, derived from DOCKER_HOST (docs/host-proxy.md):
#
#   dind        tcp://pi-dind-<team>:2375        — a per-team daemon the agent's
#                                                  team owns; the default
#   host-proxy  tcp://pi-docker-proxy-<team>:2375 — a filtered proxy in front of
#                                                  the HOST engine, for tasks that
#                                                  must reach containers the agent
#                                                  did not create (pentest labs)
#
# The profile is legibility, not a grant: DOCKER_HOST is an env var inside the
# agent's own container, so the real boundary is which endpoint the container can
# reach (network membership). The host-proxy profile adds `cp`, `top`, `port`,
# `tag`, `network`, `volume`, a read-only mode, host-path resolution and the
# exec/cp allowlist; the dind profile is unchanged.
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
set -f   # no pathname expansion: a pattern must never be expanded against the CWD

REAL_DOCKER="${PI_REAL_DOCKER:-/usr/bin/docker}"

refuse() {
	echo "refusing: $*" >&2
	exit 1
}

# Which code is actually live? Answered BEFORE any profile or daemon check, because the
# question is asked precisely when something looks wrong — and "the proxy was not
# redeployed" is the wrong answer when the guard is a mounted, re-read-per-call script.
# Prints the file it ran from and that file's digest: the rollout state, measurable.
if [[ "${1:-}" == "guard-version" ]]; then
	_self="${BASH_SOURCE[0]}"
	printf 'guard: %s\n' "$(cd "$(dirname "$_self")" 2>/dev/null && pwd)/$(basename "$_self")"
	printf 'sha256: %s\n' "$(sha256sum "$_self" 2>/dev/null | cut -d' ' -f1 || echo unavailable)"
	printf 'mtime: %s\n' "$(date -u -r "$_self" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || stat -c %y "$_self" 2>/dev/null || echo unavailable)"
	exit 0
fi

agent="${PI_AGENT_ID:-}"
[[ -n "$agent" ]] || refuse "PI_AGENT_ID is unset — cannot tell which agent is calling. It is exported by the entrypoint for the agent's own shell; from a host \`docker exec\`, pass it: docker exec -e PI_AGENT_ID=<agent> <container> docker …"
[[ -n "${DOCKER_HOST:-}" ]] || refuse "this agent is not wired to a daemon (DOCKER_HOST is unset)"

# Profile, derived from the endpoint — never from a knob the agent could set to
# grant itself more (docs/host-proxy.md §"The profile is not a capability
# boundary"). The grant is network membership; this is legibility.
if [[ "$DOCKER_HOST" =~ ^tcp://pi-dind-([0-9]+):2375$ ]]; then
	profile="dind"
	daemon_team="${BASH_REMATCH[1]}"
elif [[ "$DOCKER_HOST" =~ ^tcp://pi-docker-proxy-([0-9]+|workers):2375$ ]]; then
	profile="host-proxy"
	daemon_team="${BASH_REMATCH[1]}"
else
	refuse "DOCKER_HOST must be tcp://pi-dind-<team>:2375 or tcp://pi-docker-proxy-<team>:2375 (got ${DOCKER_HOST})"
fi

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
if [[ "$daemon_team" =~ ^[0-9]+$ ]]; then
	# a team endpoint: the agent must belong to that team
	if [[ -n "$my_team" && "$my_team" != "$daemon_team" ]]; then
		refuse "$agent (home team ${my_team}) is wired to a daemon of another team (${DOCKER_HOST})"
	fi
else
	# a shared pool endpoint (pi-docker-proxy-workers): only team-independent
	# agents may use it — a team agent here would tie pool capacity to a team
	if [[ -n "$my_team" ]]; then
		refuse "$agent (home team ${my_team}) is wired to the shared pool proxy (${DOCKER_HOST}) — team agents use their team's proxy"
	fi
fi

prefix="${agent}-"
if [[ "$profile" == "dind" ]]; then
	ws="/pi-agents/${agent}"
else
	# host paths: the daemon resolves bind sources on the HOST, so the root must
	# be declared. Empty here means "cannot resolve" and every bind/cp refuses.
	ws=""
	[[ -n "${PI_HOST_AGENTS_ROOT:-}" ]] && ws="${PI_HOST_AGENTS_ROOT%/}/${agent}"
fi
verb="${1:-}"
[[ -n "$verb" ]] || refuse "usage: docker <verb> [args…]"
shift
args=("$@")
out=()

# --- helpers ------------------------------------------------------------------

# resolve_path <abs-path> — resolve symlinks component by component, without
# requiring the path to exist (the equivalent of `realpath -m`, which BSD lacks).
# A textual prefix check is defeated by `ln -s /etc $WS/out`, so every path that
# is compared against the workspace is resolved first (docs/host-proxy.md).
resolve_path() {
	local p="$1" out="" comp tgt hops=0
	[[ "$p" == /* ]] || return 1
	local IFS=/
	for comp in $p; do
		case "$comp" in
			''|.) continue ;;
			..) out="${out%/*}"; continue ;;
		esac
		out="$out/$comp"
		while [[ -L "$out" ]]; do
			hops=$((hops + 1))
			(( hops > 8 )) && return 1          # symlink loop / absurd chain
			tgt="$(readlink "$out")" || return 1
			case "$tgt" in
				/*) out="$tgt" ;;
				*)  out="${out%/*}/$tgt" ;;
			esac
		done
	done
	unset IFS
	printf '%s' "${out:-/}"
}

# require_ws — the profile cannot resolve host paths without the root
require_ws() {
	[[ -n "$ws" ]] || refuse "PI_HOST_AGENTS_ROOT is unset — the host-proxy profile cannot resolve host paths (docs/host-proxy.md)"
}

# in_ws <path> — resolved containment test against the resolved workspace
in_ws() {
	local rp rws
	require_ws
	rp="$(resolve_path "$1")" || return 1
	rws="$(resolve_path "$ws")" || return 1
	[[ "$rp" == "$rws" || "$rp" == "$rws/"* ]]
}

# --- the protected floor: names no allowlist may ever reach -------------------
# Agent ids come from the generated registry (mounted at /fleet); the plumbing is
# listed literally. Read once, used by exec/cp target validation.
protected_names() {
	{
		[[ -r "${PI_FLEET_REGISTRY:-/fleet/agent-registry.md}" ]] &&
			awk -F'|' '/^\| pi-/{gsub(/ /, "", $2); print $2}' "${PI_FLEET_REGISTRY:-/fleet/agent-registry.md}"
		printf '%s\n' pi-dind-1 pi-dind-2 pi-docker-proxy-1 pi-docker-proxy-2 \
			otlp-collector jaeger otel-watchdog
	} 2>/dev/null | sort -u
}

is_protected() {
	local n="$1" p
	while IFS= read -r p; do
		[[ -n "$p" && "$n" == "$p" ]] && return 0
	done < <(protected_names)
	return 1
}

# validate the allowlist at startup: a pattern that can match a protected name
# would widen the grant into the fleet — refuse to run at all
# The allowlist is POLICY, not configuration: PI_GUARD_EXEC_ALLOW lives in the
# agent's own environment, so an agent can widen it with one `export` (verified:
# `PI_GUARD_EXEC_ALLOW=artex docker exec artex id` was allowed, which is why that
# variable no longer exists). The authoritative source is a file the agent cannot
# write, mounted read-only from the host:
#   ${PI_GUARD_POLICY_DIR:-/fleet-policy}/<agent>.allow    one pattern per line
# Missing file ⇒ no foreign exec at all. A security control with no policy is not
# a control, so this fails closed rather than falling back to something writable.
# Networks get the SAME treatment as containers: an operator policy file the agent
# cannot write. Without it the rule was identity-based (bridge/none/pi-<agent>-*),
# so an agent commissioned to run a fresh container on a lab network could not —
# reported by pi-developer-2 as a structural gap, and it is one.
#   ${PI_GUARD_POLICY_DIR:-/fleet-policy}/<agent>.networks   one pattern per line
# The fleet's own networks are refused whatever the file says: attaching to them is
# how a lab container would reach the agents.
network_patterns() {
	local f="${PI_GUARD_POLICY_DIR:-/fleet-policy}/${agent}.networks"
	[[ -r "$f" ]] || return 1
	awk '!/^[[:space:]]*#/ && NF {print}' "$f"
}

# is_fleet_network <name> — the floor: the fleet's plumbing is never a target,
# policy or not. Named once so every refusal can say WHICH rule it hit.
is_fleet_network() {
	case "$1" in
		pi-agents_*|pi-fleet-kit_*|dind-*|proxy-*|pi-dind-*|pi-docker-proxy-*) return 0 ;;
	esac
	return 1
}

network_allowed() {  # network_allowed <name> → 0 if attachable
	local n="$1" pat
	is_fleet_network "$n" && return 1
	case "$n" in
		bridge|none|"${prefix}"*) return 0 ;;
	esac
	while IFS= read -r pat; do
		[[ -n "$pat" ]] || continue
		# shellcheck disable=SC2254
		case "$n" in $pat) return 0 ;; esac
	done < <(network_patterns || true)
	return 1
}

# Returns 0 with patterns on stdout, 1 when there is no policy file, 2 when the
# file exists but could not be read. The distinction matters: 1 is a policy
# decision ("no foreign exec"), 2 is an infrastructure fault and must not be
# reported as a capability change (pi-testing-2 lost ~60s of polling to exactly
# that, and recorded an "unreadable" poll line).
allow_patterns() {
	local f="${PI_GUARD_POLICY_DIR:-/fleet-policy}/${agent}.allow" out
	[[ -e "$f" ]] || return 1
	# readable regular file? Decided here, not by awk's exit code: gawk skips a
	# directory with status 0 while mawk fails, so trusting awk made the fault
	# path platform-dependent (CI caught it).
	[[ -f "$f" && -r "$f" ]] || return 2
	[[ -s "$f" ]] || return 0            # empty file: a policy with no patterns
	out="$(awk '!/^[[:space:]]*#/ && NF {print}' "$f" 2>/dev/null)" || return 2
	printf '%s\n' "$out"
	return 0
}

# policy_patterns — allow_patterns with a short retry, so a transient read error
# (a bind mount hiccup under load) does not become a refusal
policy_patterns() {
	local try out rc
	for try in 1 2 3; do
		out="$(allow_patterns)"; rc=$?
		(( rc == 0 )) && { printf '%s\n' "$out"; return 0; }
		(( rc == 1 )) && return 1        # no file: a decision, not a fault
		sleep 0.05
	done
	return 2
}

validate_exec_allow() {
	local pat p
	local -a pats=()
	while IFS= read -r p; do [[ -n "$p" ]] && pats+=("$p"); done < <(allow_patterns || true)
	(( ${#pats[@]} )) || return 0
	# The protected floor comes from the generated registry. Without it the floor
	# is empty, so a broad allowlist (pi-*) would silently reach the fleet: an
	# allowlist therefore requires the registry, and refuses to run without it.
	[[ -r "${PI_FLEET_REGISTRY:-/fleet/agent-registry.md}" ]] \
		|| refuse "PI_GUARD_EXEC_ALLOW is set but the fleet registry (${PI_FLEET_REGISTRY:-/fleet/agent-registry.md}) is unreadable — the protected floor cannot be enforced, so no exec grant can be validated"
	for pat in "${pats[@]}"; do
		[[ -n "$pat" ]] || continue
		while IFS= read -r p; do
			# shellcheck disable=SC2254  # glob match is the point
			case "$p" in $pat) refuse "PI_GUARD_EXEC_ALLOW pattern '$pat' matches the fleet container '$p' — refusing to start" ;; esac
		done < <(protected_names)
	done
}
validate_exec_allow

# --- container IDs are resolved, never trusted -------------------------------
# An agent holds IDs, not names: `docker inspect $(docker ps -aq --filter label=X)`
# is the canonical way to reach a set of containers, and `docker ps` hands out IDs
# in its default output. This guard matched the NAME prefix and the allowlist globs
# against the literal argument, so every ID-shaped target was refused — including an
# agent's OWN containers, which is a read the design explicitly allows. Found by
# pi-worker-a (msg-1798363664588-20251) whose order had pushed it into exactly that
# form: the refusal was correct about ownership and useless as a refusal.
#
# The ID is never a credential. It is resolved against the daemon's own listing and
# the NAME is judged by the same rule as any other name, so an ID cannot reach
# anything a name could not.
looks_like_id() { [[ "${1:-}" =~ ^[0-9a-f]{4,64}$ ]]; }

id_map=""; id_map_loaded=""
load_id_map() {
	[[ -n "$id_map_loaded" ]] && return 0
	id_map_loaded=1
	id_map="$("$REAL_DOCKER" container ls -a --no-trunc --format '{{.ID}}	{{.Names}}' 2>/dev/null)" || return 1
	return 0
}

# resolve_target <arg> — the container NAME this value names; empty when it names
# none. An ID prefix is matched first; an EXACT NAME that happens to look like an
# ID (`deadbeefcafe`) is matched too, because docker accepts name-or-ID in the
# same position and a container may legally be named that way.
resolve_target() {
	local want="$1" line cid cname hits=0 hit="" namehits=0 namehit=""
	load_id_map || return 0
	while IFS= read -r line; do
		cid="${line%%	*}"; cname="${line#*	}"
		cname="${cname%%,*}"      # .Names can be a comma list; first is canonical
		cname="${cname#/}"
		if [[ "$cid" == "$want"* ]]; then
			hits=$((hits + 1)); hit="$cname"
		elif [[ "$cname" == "$want" ]]; then
			namehits=$((namehits + 1)); namehit="$cname"
		fi
	done <<<"$id_map"
	if (( hits == 1 )); then printf '%s' "$hit"
	elif (( hits == 0 && namehits == 1 )); then printf '%s' "$namehit"
	fi
	return 0
}

# resolve_arg <arg> — the value to judge: the resolved NAME when the argument names
# a container by ID (or is an all-hex NAME), else the argument itself. Refuses only
# when an ID-shaped value resolves to nothing: that is a could-not-check, and never
# a policy refusal. EVERY path that judges a container target must go through here.
resolve_arg() {
	local a="$1" resolved=""
	looks_like_id "$a" || { printf '%s' "$a"; return 0; }
	resolved="$(resolve_target "$a")" || resolved=""
	if [[ -n "$resolved" ]]; then printf '%s' "$resolved"; return 0; fi
	refuse "$verb $a: could not be checked — no single container on this agent's daemon resolves to that value (the daemon did not answer, or it names none/several). This is not a policy decision; 'docker ps -a --format {{.Names}}' lists the names you may address"
}

# target_allowed <name> — 0 own prefix/allowlist, 1 not allowed, 2 policy unreadable.
# A predicate so a caller can ASK instead of being refused (the ID fallback below).
target_allowed() {
	local n="$1" pat
	is_protected "$n" && return 1
	case "$n" in "$prefix"*) return 0 ;; esac
	while IFS= read -r pat; do
		[[ -n "$pat" ]] || continue
		# shellcheck disable=SC2254
		case "$n" in $pat) return 0 ;; esac
	done < <(policy_patterns || true)
	# '|| r=$?' so set -e cannot swallow it, and rc 1 (no file: a decision) must not
	# become rc 2 (unreadable: a fault) — the two refusals say different things
	local r=0
	policy_patterns >/dev/null || r=$?
	(( r == 2 )) && return 2
	return 1
}

# target_ok <name> — own prefix, or the operator's allowlist, never protected
target_ok() {
	local n="$1" rc=0
	is_protected "$n" && refuse "$n is fleet infrastructure — not a target"
	target_allowed "$n" || rc=$?
	(( rc == 0 )) && return 0
	if (( rc == 2 )); then
		refuse "$n could not be checked: the policy file ${PI_GUARD_POLICY_DIR:-/fleet-policy}/${agent}.allow exists but could not be read (transient mount error?). This is an infrastructure fault, not a policy decision — retry the command."
	fi
	refuse "$n is not yours and not in this agent's exec allowlist (${PI_GUARD_POLICY_DIR:-/fleet-policy}/${agent}.allow — created by the operator on the host, docs/host-proxy.md)"
}

# rewrite_volume_spec <spec> → prints the (possibly prefixed) spec, or refuses.
#   <dest>                    anonymous volume  → allowed as-is
#   <name>:<dest>[:opts]      named volume      → prefixed pi-<agent>-<name>
#   /abs/path:<dest>[:opts]   bind             → own workspace only, no '..'
# rewrite_own_workspace <path> — "/workspace" (the agent's own view) and
# "$ws" (the host path) mean the same directory. Translating the first into the
# second is the one documented rewrite of this profile: an agent should not have
# to know where its workspace lives on the host to mount it.
rewrite_own_workspace() {
	local p="$1"
	if [[ "$profile" == "host-proxy" && -n "$ws" ]]; then
		case "$p" in
			/workspace)   printf '%s' "$ws" ;;
			/workspace/*) printf '%s/%s' "$ws" "${p#/workspace/}" ;;
			*)            printf '%s' "$p" ;;
		esac
	else
		printf '%s' "$p"
	fi
}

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
			src="$(rewrite_own_workspace "$src")"
			[[ "$src" == "$ws" || "$src" == "$ws/"* ]] \
				|| refuse "mount source '$src' is outside your workspace ($ws) — a peer's files are not yours to read"
			# print the REWRITTEN spec: /workspace is this agent's host workspace
			printf '%s:%s' "$src" "$rest"
			return 0 ;;
		*)
			# a plain volume name; anything else (relative path, './x') is a
			# mistake we refuse rather than reclassify
			[[ "$src" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] \
				|| refuse "volume source '$src' must be an absolute path or a plain volume name"
			if [[ "$src" == "$prefix"* ]]; then
				printf '%s' "$spec"          # already ours: unchanged
			else
				# No silent rewrite. Prefixing created a volume the agent can
				# neither list nor remove (VOLUMES is granted nowhere) — an
				# invisible resource — and when the name belonged to a lab it was
				# also the wrong data, reported as an empty listing. The agent
				# must name its own scope, or the operator grants the name.
				refuse "volume '$src' is not in your scope — write '${prefix}${src}:/dest' (your own volumes are ${prefix}*), or ask the operator for a volume policy entry (docs/host-proxy.md)"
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
			refuse "volume '$src' is not in your scope — write 'source=${prefix}${src}' (your own volumes are ${prefix}*), or ask the operator for a volume policy entry (docs/host-proxy.md)"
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

# deny_profile_flags — rules that exist only in the host-proxy profile
deny_profile_flags() {
	[[ "$profile" == "host-proxy" ]] || return 0
	local i=0 a val
	while (( i < ${#args[@]} )); do
		a="${args[$i]}"
		[[ "$a" == "--" ]] && return 0
		case "$a" in
			--restart|--restart=*)
				val="${a#--restart=}"
				[[ "$a" == "--restart" ]] && val="${args[$((i + 1))]:-}"
				[[ "$val" == "no" ]] || refuse "--restart '$val' is refused on the host engine — a container that outlives the agent is host persistence"
				;;
			--net|--network)
				val="${args[$((i + 1))]:-}"
				network_allowed "$val" || refuse "--network '$val' is refused — allowed: bridge, none, ${prefix}*, or a pattern in ${PI_GUARD_POLICY_DIR:-/fleet-policy}/${agent}.networks (the fleet's own networks are never attachable, docs/host-proxy.md)"
				i=$((i + 2)); continue ;;
			--net=*|--network=*)
				val="${a#*=}"
				network_allowed "$val" || refuse "--network '$val' is refused — allowed: bridge, none, ${prefix}*, or a pattern in ${PI_GUARD_POLICY_DIR:-/fleet-policy}/${agent}.networks (the fleet's own networks are never attachable, docs/host-proxy.md)"
				;;
		esac
		i=$((i + 1))
	done
}

# deny_dangerous_flags — namespace, device and capability attachments
deny_dangerous_flags() {
	local a i=0 val
	# The `=` form and the two-token form are the same flag. This loop used to
	# match only the `=` form, so `--pid host` slipped through while `--pid=host`
	# was refused — found by the host-proxy tests, and it was true of the dind
	# profile as well.
	while (( i < ${#args[@]} )); do
		a="${args[$i]}"
		[[ "$a" == "--" ]] && return 0
		case "$a" in
			--pid|--ipc|--uts|--userns|--cgroupns|--device|--cap-add|--security-opt|--volumes-from|--runtime|--link|--net|--network)
				val="${args[$((i + 1))]:-}"
				case "$a" in
					--net|--network)
						[[ "$val" == "host" || "$val" == container:* ]] \
							&& refuse "$verb: '$a $val' is not allowed in a fleet container" ;;
					--security-opt)
						# no-new-privileges only RESTRICTS: refusing it would forbid
						# hardening, which is the opposite of this guard's purpose
						case "$val" in
							no-new-privileges|no-new-privileges:true|no-new-privileges:false) : ;;
							*) refuse "$verb: '--security-opt $val' is not allowed in a fleet container (only no-new-privileges is)" ;;
						esac ;;
					*)
						refuse "$verb: '$a $val' is not allowed in a fleet container" ;;
				esac
				i=$((i + 2)); continue ;;
		esac
		i=$((i + 1))
	done
	for a in "${args[@]}"; do
		[[ "$a" == "--" ]] && return 0
		case "$a" in
			--privileged|--privileged=*|\
			--pid=*|--ipc=*|--uts=*|--userns=*|--cgroupns=*|\
			--net=host|--network=host|--net=container:*|--network=container:*|\
			--device|--device=*|--device-cgroup-rule=*|\
			--cap-add|--cap-add=*|\
			--volumes-from|--volumes-from=*|--runtime=*|--link|--link=*)
				refuse "$verb: '$a' is not allowed in a fleet container" ;;
			--security-opt=*)
				case "${a#--security-opt=}" in
					no-new-privileges|no-new-privileges:true|no-new-privileges:false) : ;;
					*) refuse "$verb: '$a' is not allowed in a fleet container (only no-new-privileges is)" ;;
				esac ;;
		esac
	done
}

# Every positional argument of a target-taking verb must be ours — not just the
# first one (`rm -f mine peer` must not delete the peer's container).
# targets_may_be_foreign=1 → a container named by a READ verb may come from
# PI_GUARD_EXEC_ALLOW (inspecting the lab you are testing is the point). Mutating
# verbs stay own-prefix only: a worker must not delete or stop the operator's lab.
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
		a="$(resolve_arg "$a")"
		if [[ "$profile" == "host-proxy" && "${targets_may_be_foreign:-0}" == "1" ]]; then
			target_ok "$a"
		else
			[[ "$a" == "$prefix"* ]] \
				|| refuse "$verb $a — only ${prefix}* (another agent's containers are off limits; a foreign container may be inspected or executed, never modified — docs/host-proxy.md)"
		fi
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

# --- the proxy's grant is the ceiling ----------------------------------------
# Each proxy carries its own grant (the team proxies and the worker pool differ on
# purpose), so the guard cannot assume one set: compose declares the granted
# sections in PI_PROXY_GRANT and the guard refuses a verb whose section is absent,
# naming it. Unset means "no grant declared" → only read verbs, fail-closed.
granted_sections() { printf '%s' "${PI_PROXY_GRANT:-}"; }

# the proxy this agent is wired to, for messages: tcp://pi-docker-proxy-workers:2375
# → pi-docker-proxy-workers
proxy_name() { printf '%s' "${DOCKER_HOST#tcp://}" | sed 's/:.*//'; }

require_grant() {  # require_grant <SECTION> <verb>
	local sec="$1" v="$2" g p
	g="$(granted_sections)"
	p="$(proxy_name)"
	[[ -n "$g" ]] || refuse "[proxy $p] docker $v needs ${sec}=1, but this agent declares no grant (PI_PROXY_GRANT is unset). Ask the operator to set PI_PROXY_GRANT on $agent to match $p (docs/host-proxy.md)"
	case ",$g," in
		*",$sec,"*) return 0 ;;
	esac
	refuse "[proxy $p] docker $v needs ${sec}=1; $p grants only: $g. Ask the operator to add ${sec} (the bare section name, no =1) to $p in compose.yml and to PI_PROXY_GRANT on $agent (docs/host-proxy.md)"
}

# the section a verb needs — used to explain a proxy 403 that the guard did not
# predict (a declaration that drifted from the proxy's real grant)
section_for_verb() {
	case "$1" in
		exec) printf 'EXEC' ;;
		cp|run|create|rm|ps|images|inspect|logs|top|port|stats) printf 'CONTAINERS' ;;
		start) printf 'ALLOW_START' ;;
		stop) printf 'ALLOW_STOP' ;;
		restart) printf 'ALLOW_RESTARTS' ;;
		pull|tag|rmi) printf 'IMAGES' ;;
		network) printf 'NETWORKS' ;;
		volume) printf 'VOLUMES' ;;
		build) printf 'BUILD' ;;
		*) printf '?' ;;
	esac
}
# The socket proxy exposes a fixed set of API sections (docs/host-proxy.md). A verb
# the proxy does not expose would come back as an HTML 403 from HAProxy — useless
# to an agent — so the guard refuses it first and names the flag that would have
# to be raised. Keeping this list in step with compose is the checker's job.
if [[ "$profile" == "host-proxy" ]]; then
	case "$verb" in
		build)   require_grant BUILD build ;;
		volume)  require_grant VOLUMES volume ;;
		network) require_grant NETWORKS network ;;
		exec)    require_grant EXEC exec ;;
		cp)      require_grant CONTAINERS cp ;;
		pull|tag|rmi) require_grant IMAGES "$verb" ;;
		start)   require_grant CONTAINERS start; require_grant ALLOW_START start ;;
		stop)    require_grant CONTAINERS stop;  require_grant ALLOW_STOP stop ;;
		restart) require_grant CONTAINERS restart; require_grant ALLOW_RESTARTS restart ;;
		run|create|rm|ps|images|inspect|logs|top|port|stats)
			require_grant CONTAINERS "$verb" ;;
		prune|system|swarm|node|service|stack|plugin|secret|config|context|trust|manifest)
			refuse "docker $verb is not exposed by any fleet proxy (docs/host-proxy.md)" ;;
	esac
fi

# --- read-only profile --------------------------------------------------------
# The proxy (POST=0) is the enforcement; this exists so the refusal is a sentence
# rather than a 403 from an HTTP proxy.
if [[ "$profile" == "host-proxy" && "${PI_GUARD_READONLY:-0}" == "1" ]]; then
	case "$verb" in
		ps|images|version|info|inspect|logs|stats|top|port) : ;;
		*) refuse "this agent's profile is read-only (proxy POST=0) — '$verb' is not available (docs/host-proxy.md)" ;;
	esac
fi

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
		deny_profile_flags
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
	# --- host-proxy only -------------------------------------------------------
	# These verbs do not exist in the dind profile: a per-team daemon has no
	# foreign containers to exec into and no host paths to copy from, and adding
	# them there would widen a contract that 76 cases pin down.
	cp)
		[[ "$profile" == "host-proxy" ]] || refuse "docker cp is only available in the host-proxy profile (docs/host-proxy.md)"
		require_ws
		# direction-aware: the LOCAL side must resolve inside the workspace
		i=0; a=""; src=""; dst=""; seen=0
		while (( i < ${#args[@]} )); do
			a="${args[$i]}"
			case "$a" in
				-|*:*) : ;;                                   # '-' = stdout; paths
				-L|--follow-link|--archive|-a) i=$((i + 1)); continue ;;
				-*) refuse "cp: option '$a' is not allowed" ;;
			esac
			if (( seen == 0 )); then src="$a"; else dst="$a"; fi
			seen=$((seen + 1))
			i=$((i + 1))
		done
		(( seen == 2 )) || refuse "usage: docker cp <src> <dst>"
		tgt=""; local_side=""
		case "$src" in
			*:*) tgt="${src%%:*}"; local_side="$dst" ;;   # extraction
			*)   local_side="$src"; tgt="${dst%%:*}" ;;   # injection
		esac
		# `-` means stdout: nothing lands on the host
		if [[ "$local_side" != "-" ]]; then
			local_side="$(rewrite_own_workspace "$local_side")"
			in_ws "$local_side" || refuse "cp: local path '$local_side' resolves outside your workspace ($ws)"
		fi
		if [[ -n "$tgt" ]]; then
			resolved_tgt="$(resolve_arg "$tgt")" || exit 1
			target_ok "$resolved_tgt"
		fi
		# the direction is the audit's whole point: data OUT of a container is a
		# different event from data INTO it
		if [[ "$src" == *:* ]]; then
			echo "[guard] cp   $agent ← $tgt:${src#*:} → ${local_side}" >&2
		else
			echo "[guard] cp   $agent → $tgt:${dst#*:} ← ${local_side}" >&2
		fi
		out=("${args[@]}") ;;

	top|port)
		[[ "$profile" == "host-proxy" ]] || refuse "docker $verb is only available in the host-proxy profile"
		value_flags=""
		targets_may_be_foreign=1
		validate_targets
		out=("${args[@]}") ;;

	tag)
		[[ "$profile" == "host-proxy" ]] || refuse "docker tag is only available in the host-proxy profile"
		(( ${#args[@]} == 2 )) || refuse "usage: docker tag <src> <dst>"
		# The DESTINATION is ours to name; the SOURCE is an input we only reference.
		# Prefixing the source made every pulled image untaggable — `docker tag
		# alpine:latest mine:1` became `images/pi-<agent>-alpine:latest/tag`, i.e. "No
		# such image" — reported by pi-testing-2 with the exact API path (2026-12-30).
		# Aliasing a foreign image into the agent's namespace grants nothing: the shared
		# image keeps its own reference, and rmi stays own-prefix only.
		out=("${args[0]}" "$(prefix_tag "${args[1]}")") ;;

	network)
		[[ "$profile" == "host-proxy" ]] || refuse "docker network is only available in the host-proxy profile"
		case "${args[0]:-}" in
			# `ls` and `inspect` are read-only and unfiltered, exactly like `ps`:
			# DECISION (operator, 2026-12-27) — the reachable set of networks is NOT
			# scoped per agent. A NETWORKS grant is a host-wide topology read, so it is
			# granted in compose to the agents whose job is lab work and to nobody else.
			# An earlier version gated `inspect` by <agent>.networks "read where
			# attachment is allowed"; it was reverted as too much to manage, and because
			# it silently narrowed a capability that team agents already held.
			ls|inspect) out=("${args[@]}") ;;
			create|rm)
				# names are ours; `connect`/`disconnect` would attach a container
				# to a fleet network — the one thing this profile must not allow
				j=1
				out=("${args[0]}")
				while (( j < ${#args[@]} )); do
					nm="${args[$j]}"
					case "$nm" in
						-*) out+=("$nm") ;;
						*)  out+=("$(prefix_tag "$nm")") ;;
					esac
					j=$((j + 1))
				done ;;
			connect|disconnect)
				refuse "docker network ${args[0]} is refused — attaching a container to a network is how a fleet network would be reached" ;;
			*) refuse "docker network ${args[0]:-?} is not allowed" ;;
		esac ;;

	volume)
		[[ "$profile" == "host-proxy" ]] || refuse "docker volume is only available in the host-proxy profile"
		case "${args[0]:-}" in
			# `ls` and `inspect` are read-only and unfiltered, exactly like `ps`:
			# DECISION (operator, 2026-12-27) — the reachable set of networks is NOT
			# scoped per agent. A NETWORKS grant is a host-wide topology read, so it is
			# granted in compose to the agents whose job is lab work and to nobody else.
			# An earlier version gated `inspect` by <agent>.networks "read where
			# attachment is allowed"; it was reverted as too much to manage, and because
			# it silently narrowed a capability that team agents already held.
			ls|inspect) out=("${args[@]}") ;;
			create|rm)
				k=1
				out=("${args[0]}")
				while (( k < ${#args[@]} )); do
					nm="${args[$k]}"
					case "$nm" in
						-*) out+=("$nm") ;;
						*)  out+=("$(prefix_tag "$nm")") ;;
					esac
					k=$((k + 1))
				done ;;
			*) refuse "docker volume ${args[0]:-?} is not allowed" ;;
		esac ;;

	compose)
		# A compose file declares mounts, privileges and namespaces — the exact
		# things this guard exists to constrain. Injecting -p is not validation,
		# so any operation on a FILE is refused until a validator exists.
		# `compose version` reads no file and runs nothing: refusing it only
		# confuses an agent diagnosing its own toolchain (pi-worker-a hit this).
		case "${args[0]:-}" in
			version|--version|-v) out=("${args[@]}") ;;
			*) refuse "docker compose ${args[0]:-} is not available through the guard — a compose file declares mounts, privileges and namespaces, and injecting -p is not validation. Use run/build (docs/host-proxy.md)" ;;
		esac ;;
	rm|rmi|exec|logs|stop|start|restart|inspect|stats)
		# read verbs may name an allowlisted container; the rest may not
		case "$verb" in
			logs|inspect|stats) targets_may_be_foreign=1 ;;
			*) targets_may_be_foreign=0 ;;
		esac
		case "$verb" in
			logs)    value_flags="--tail --since --until -n" ;;
			exec)    value_flags="-e --env -u --user -w --workdir" ;;
			inspect) value_flags="--type --format -f" ;;
			stats)   value_flags="--format" ;;
			*)       value_flags="" ;;
		esac
		if [[ "$profile" == "host-proxy" && "$verb" == "exec" ]]; then
			# find the target (first positional after the value-flags), then the
			# command is everything after it
			i=0; a=""; tgt=""; cmd=()
			while (( i < ${#args[@]} )); do
				a="${args[$i]}"
				if [[ "$a" == "--" ]]; then i=$((i + 1)); continue; fi
				if [[ "$a" == -* ]]; then
					if [[ " $value_flags " == *" $a "* ]]; then i=$((i + 2)); else i=$((i + 1)); fi
					continue
				fi
				tgt="$a"; cmd=("${args[@]:$((i + 1))}"); break
			done
			[[ -n "$tgt" ]] || refuse "exec: a target is required"
			resolved_tgt="$(resolve_arg "$tgt")" || exit 1
			target_ok "$resolved_tgt"
			echo "[guard] exec $agent → $tgt: ${cmd[*]:-}" >&2
			out=("${args[@]}")
		else
			validate_targets
			out=("${args[@]}")
		fi ;;
	ps|images|version|info|pull)
		# listing verbs are unfiltered (a deliberate disclosure, docs/host-proxy.md);
		# `pull` takes an image, not a container
		out=("${args[@]}") ;;
	*)
		refuse "docker verb '$verb' is not allowed through the guard" ;;
esac

# Run the CLI, streaming stderr through tee so a proxy 403 can be translated
# afterwards without losing live output (logs -f, exec -it).
# A FIFO + a background tee: stderr still streams live, and the tee can be
# WAITED for — a process substitution cannot (`wait` does not cover it, which is
# why the first version of this check always saw an empty file).
errf="$(mktemp "${TMPDIR:-/tmp}/guard-err.XXXXXX")"
fifo="$(mktemp -u "${TMPDIR:-/tmp}/guard-fifo.XXXXXX")"
trap 'rm -f "$errf" "$fifo"' EXIT
mkfifo "$fifo" 2>/dev/null || {
	# The 403 translation is a legibility layer, not a control: validation already
	# ran, so refusing here would fail a permitted command. But a silent bypass
	# leaves an agent reading raw HTML from a proxy and concluding the wrong thing.
	echo "[guard] no FIFO in ${TMPDIR:-/tmp}: proxy 403s will NOT be translated this run — the daemon's own words are the answer" >&2
	rm -f "$errf"
	exec "$REAL_DOCKER" "$verb" "${out[@]}"
}
tee "$errf" <"$fifo" >&2 &
teepid=$!
# the CLI is allowed to fail: its exit code is the answer, not an error of ours
set +e
"$REAL_DOCKER" "$verb" "${out[@]}" 2>"$fifo"
rc=$?
set -e
wait "$teepid" 2>/dev/null || true
rm -f "$fifo"
if (( rc != 0 )) && grep -qi "403 Forbidden" "$errf" 2>/dev/null; then
	sec="$(section_for_verb "$verb")"
	{
		echo "refusing: [proxy $(proxy_name)] docker $verb was rejected by the proxy (HTTP 403)."
		if [[ "$sec" != "?" ]]; then
			echo "          $verb needs ${sec}=1 on $(proxy_name); this agent declares PI_PROXY_GRANT=$(granted_sections)."
		else
			echo "          $(proxy_name) does not expose this endpoint; this agent declares PI_PROXY_GRANT=$(granted_sections)."
		fi
		echo "          The proxy is the boundary — ask the operator to raise the grant in compose.yml"
		echo "          and to keep PI_PROXY_GRANT on $agent in step (docs/host-proxy.md)."
		echo "          Proxy said:"
		sed 's/^/            /' "$errf" | head -3
	} >&2
fi
exit "$rc"
