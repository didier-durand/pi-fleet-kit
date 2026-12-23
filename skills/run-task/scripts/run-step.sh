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
#
#   <slug>      short kebab label for the step (migrate-users, curl-health)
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
#   * NUMBERING IS ATOMIC. Two steps running in parallel cannot both take 03:
#     the slot is reserved under a mkdir lock (macOS bash 3.2 has no flock).
#   * THE WORKING DIRECTORY IS PART OF THE COMMAND. A relative path in
#     01-commands.log is not reproducible without the cwd it ran in.
#
# Deliberately NOT a timeout wrapper: a step that can hang must be wrapped by the
# caller with `timeout`/`gtimeout` (see the skill's "no unbounded step" rule), so
# the hang is visible as its own status rather than hidden inside this script.
set -uo pipefail

usage() {
	sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
	exit 2
}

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

# --- reserve the step number atomically (parallel steps must not collide) ----
lock="$PI_RUN_DIR/02-output/.alloc.lock"
tries=0
while ! mkdir "$lock" 2>/dev/null; do
	tries=$((tries + 1))
	if (( tries > 100 )); then
		echo "run-step: could not reserve a step number (stale $lock?) — remove it" >&2
		exit 2
	fi
	sleep 0.1 2>/dev/null || sleep 1
done
n=0
for f in "$PI_RUN_DIR"/02-output/*.out; do
	[[ -e "$f" ]] && n=$((n + 1))
done
n=$((n + 1))
nn="$(printf '%02d' "$n")"
out="$PI_RUN_DIR/02-output/$nn-$slug.out"
err="$PI_RUN_DIR/02-output/$nn-$slug.err"
: >"$out"   # reserve the slot so the next caller counts it
rmdir "$lock" 2>/dev/null || true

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

"$@" >"$out" 2>"$err" &
child=$!
wait "$child"
rc=$?
child=""

write_log "$rc"
cat "$out"
cat "$err" >&2
echo "run-step: $slug → exit $rc, $(( $(date +%s) - t0 ))s, log 01-commands.log ($nn-$slug.out/.err)" >&2
exit "$rc"
