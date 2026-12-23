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
#   ./run-step.sh <slug> -- <command...>        # PI_RUN_DIR must be set
#
#   <slug>      short kebab label for the step (migrate-users, curl-health)
#   --          separates the label from the command (recommended; without it a
#               leading dash in the command would be read as an option)
#
# Writes, under $PI_RUN_DIR:
#   02-output/<nn>-<slug>.out   exact stdout
#   02-output/<nn>-<slug>.err   exact stderr
#   01-commands.log             appended: time, slug, exit code, duration, bytes,
#                               and the command VERBATIM
# Prints the captured stdout to stdout and the stderr to stderr, then exits with
# the command's own status — so it is a drop-in wrapper, not a re-invention.
#
# Deliberately NOT a timeout wrapper: a step that can hang must be wrapped by the
# caller with `timeout`/`gtimeout` (see the skill's "no unbounded step" rule), so
# the hang is visible as exit 124 rather than hidden inside this script.
set -uo pipefail

usage() {
	sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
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
	echo "run-step: PI_RUN_DIR is unset — create the run directory first (the skill's" >&2
	echo "          first step) and point PI_RUN_DIR at it." >&2
	exit 2
}
[[ -d "$PI_RUN_DIR/02-output" ]] || {
	echo "run-step: $PI_RUN_DIR/02-output does not exist — create the run directory" >&2
	echo "          layout before the first command." >&2
	exit 2
}

# one file per step, numbered in execution order
n=0
for f in "$PI_RUN_DIR"/02-output/*.out; do
	[[ -e "$f" ]] && n=$((n + 1))
done
n=$((n + 1))
nn="$(printf '%02d' "$n")"
out="$PI_RUN_DIR/02-output/$nn-$slug.out"
err="$PI_RUN_DIR/02-output/$nn-$slug.err"

# the command, quoted so the log can be re-run by hand
quoted=""
for a in "$@"; do
	case "$a" in
	*[[:space:]\'\"]*|"") quoted="$quoted '${a//\'/\'\\\'\'}'" ;;
	*) quoted="$quoted $a" ;;
	esac
done

start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
t0="$(date +%s)"
"$@" >"$out" 2>"$err"
rc=$?
t1="$(date +%s)"
dur=$((t1 - t0))

bytes_out="$(wc -c <"$out" | tr -d ' ')"
bytes_err="$(wc -c <"$err" | tr -d ' ')"

printf '%s | %s | exit %s | %ss | out %sB err %sB |%s\n' \
	"$start" "$slug" "$rc" "$dur" "$bytes_out" "$bytes_err" "$quoted" \
	>>"$PI_RUN_DIR/01-commands.log"

cat "$out"
cat "$err" >&2
echo "run-step: $slug → exit $rc, ${dur}s, log 01-commands.log ($nn-$slug.out/.err)" >&2
exit "$rc"
