#!/usr/bin/env bash
# run-step.sh — run ONE step of a task and record it, so that the run directory
# answers "what exactly happened" without anyone retyping anything.
#
# The skill says: copy commands, never retype; keep stdout and stderr apart;
# never let a pipe truncate. This script is that discipline as code — the same
# record shape for every agent, on every platform.
#
# Usage:
#   PI_RUN_DIR=/path/to/runs/2026-12-23-migrate ./run-step.sh <slug> -- <command...>
#   ... ./run-step.sh --step 07 <slug> -- <command...>     # explicit number
#
#   <slug>      short kebab label for the step (migrate-users, curl-health)
#   --step NN   use this number instead of claiming one. ALWAYS pass it when
#               steps run in parallel: a single agent knows its own ordering,
#               and a cross-process allocator cannot be trusted to (see the
#               note on numbering below)
#   --          separates the label from the command (recommended; without it a
#               leading dash in the command would be read as an option)
#
# Writes, under $PI_RUN_DIR:
#   02-output/<nn>-<slug>.out   exact stdout
#   02-output/<nn>-<slug>.err   exact stderr
#   01-commands.log             appended: time, slug, exit code, duration, bytes,
#                               the WORKING DIRECTORY and the command VERBATIM
# Prints the captured stdout to stdout and the stderr to stderr, then exits with
# the command's own status — a drop-in wrapper, not a re-invention.
#
# Three properties that took a review round to get right, each because losing
# them loses the evidence the skill exists to produce:
#   * INTERRUPTION IS RECORDED. The child runs in the background and the wrapper
#     traps INT/TERM, so a killed step still writes its log line ("signal TERM")
#     instead of vanishing. A step missing from the record must never be
#     indistinguishable from a step that never ran.
#   * ONE STEP NEVER OVERWRITES ANOTHER. Pass --step NN for parallel steps (the
#     caller knows its own order); without it, the next free number is taken and
#     the slot is reserved atomically with noclobber, so a collision bumps
#     instead of clobbering.
#   * THE WORKING DIRECTORY IS PART OF THE COMMAND. A relative path in
#     01-commands.log is not reproducible without the cwd it ran in.
#
# Deliberately NOT a timeout wrapper: a step that can hang must be wrapped by the
# caller with `timeout`/`gtimeout` (see the skill's "no unbounded step" rule), so
# the hang is visible as its own status rather than hidden inside this script.
set -uo pipefail
set -C   # noclobber: '> file' fails if the file exists — the atomic reservation below

usage() {
	sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
	exit 2
}

STEP_NO=""
while [[ "${1:-}" == --* ]]; do
	case "$1" in
	--step)
		STEP_NO="${2:-}"
		[[ "$STEP_NO" =~ ^[0-9]{1,2}$ ]] || { echo "run-step: --step wants 1-2 digits" >&2; exit 2; }
		shift 2 ;;
	*) echo "run-step: unknown option $1" >&2; exit 2 ;;
	esac
done

[[ $# -ge 3 ]] || usage
slug="$1"
shift
[[ "$1" == "--" ]] && shift
[[ $# -ge 1 ]] || usage
[[ "$slug" =~ ^[a-z0-9][a-z0-9-]*$ ]] || {
	echo "run-step: slug must be kebab-case (got '$slug')" >&2
	exit 2
}
[[ -n "${PI_RUN_DIR:-}" ]] || {
	echo "run-step: PI_RUN_DIR is unset — create the run directory first (the" >&2
	echo "          skill's first step) and point PI_RUN_DIR at it." >&2
	exit 2
}
[[ -d "$PI_RUN_DIR/02-output" ]] || {
	echo "run-step: $PI_RUN_DIR/02-output does not exist — create the run" >&2
	echo "          directory layout before the first command." >&2
	exit 2
}
LOG="$PI_RUN_DIR/01-commands.log"

# --- pick the step number --------------------------------------------------
# NUMBERING IS THE CALLER'S BUSINESS WHEN STEPS RUN IN PARALLEL (`--step NN`).
# Three attempts at a cross-process allocator (a mkdir lock around a count, a
# per-number mkdir claim, both) passed locally — 30 rounds of 8, 72/72 at 12-way,
# also pinned to 2 CPUs — and both failed on a GitHub runner, where two steps got
# the same number. So the guarantee is split by what can actually be enforced:
#
#   * `--step NN`   honoured exactly, REFUSED if taken (an order, not a guess);
#   * no `--step`   next free number, and the slot is reserved ATOMICALLY by
#                   creating the output file itself with noclobber — a single
#                   `>` under `set -C`, which cannot succeed twice for one path.
#                   A taken number bumps to the next.
#
# What holds in both paths, and is the invariant that matters: **one step never
# overwrites another's evidence**. The prettiness of global ordering is the
# caller's to provide when it runs steps in parallel, because only the caller
# knows its own sequence.
slot_taken() {  # slot_taken <nn> → 0 if ANY slug already has this number
	local f
	for f in "$PI_RUN_DIR"/02-output/"$1"-*.out "$PI_RUN_DIR"/02-output/"$1"-*.err; do
		[[ -e "$f" ]] && return 0
	done
	return 1
}

reserve() {  # reserve <nn> <slug> → 0 if the slot files were created
	: >"$PI_RUN_DIR/02-output/$1-$2.out" 2>/dev/null || return 1
	: >"$PI_RUN_DIR/02-output/$1-$2.err" 2>/dev/null || {
		rm -f "$PI_RUN_DIR/02-output/$1-$2.out"
		return 1
	}
	return 0
}

if [[ -n "$STEP_NO" ]]; then
	nn="$(printf '%02d' "$STEP_NO")"
	# An explicit number is a claim on the ORDER: refused if any step already
	# holds it, not only if this slug does.
	if slot_taken "$nn" || ! reserve "$nn" "$slug"; then
		echo "run-step: step $nn is already recorded — pick another --step" >&2
		exit 2
	fi
else
	n=1
	while :; do
		nn="$(printf '%02d' "$n")"
		reserve "$nn" "$slug" && break
		n=$((n + 1))
		if (( n > 99 )); then
			echo "run-step: no free step number below 100 in $PI_RUN_DIR/02-output" >&2
			exit 2
		fi
	done
fi
out="$PI_RUN_DIR/02-output/$nn-$slug.out"
err="$PI_RUN_DIR/02-output/$nn-$slug.err"

# the command, quoted so the log line can be re-run by hand
quoted=""
for a in "$@"; do quoted="$quoted$(printf ' %q' "$a")"; done
cwd="$(pwd)"
start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
t0="$(date +%s)"

write_log() {  # $1 = exit code or "signal NAME"
	printf '%s | %s | exit %s | %ss | out %sB err %sB | cwd %s |%s\n' \
		"$start" "$slug" "$1" "$(( $(date +%s) - t0 ))" \
		"$(wc -c <"$out" 2>/dev/null | tr -d ' ' || echo 0)" \
		"$(wc -c <"$err" 2>/dev/null | tr -d ' ' || echo 0)" \
		"$cwd" "$quoted" >>"$LOG"
}

child=""
on_signal() {  # record, kill the child, exit non-zero
	local sig="$1"
	[[ -n "$child" ]] && kill -TERM "$child" 2>/dev/null
	[[ -n "$child" ]] && wait "$child" 2>/dev/null
	echo "run-step: interrupted by SIG$sig during $slug" >&2
	write_log "signal $sig"
	exit 143
}
trap 'on_signal TERM' TERM
trap 'on_signal INT' INT

"$@" >|"$out" 2>|"$err" &
child=$!
wait "$child"
rc=$?
child=""

write_log "$rc"
cat "$out"
cat "$err" >&2
echo "run-step: $slug → exit $rc, $(( $(date +%s) - t0 ))s, log 01-commands.log ($nn-$slug.out/.err)" >&2
exit "$rc"
