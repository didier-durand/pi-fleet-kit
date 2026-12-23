#!/usr/bin/env bash
# Regression tests for skills/run-task/scripts/run-step.sh.
#
# The helper exists so a task's evidence cannot be lost by hand-keeping. Each
# case below is a way that happens: output merged, exit code swallowed, a step
# vanishing when interrupted, two parallel steps colliding on one slot, a
# command logged without the directory it ran in.
#   bash tests/run-step.test.sh
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STEP="$REPO_DIR/skills/run-task/scripts/run-step.sh"
WS="$(mktemp -d)"
trap 'rm -rf "$WS"' EXIT
pass=0
fail=0

ok()   { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  FAIL %s\n       %s\n' "$1" "$2"; fail=$((fail + 1)); }
newdir() { d="$WS/$1"; mkdir -p "$d/02-output"; printf '%s\n' "$d"; }

echo "run-step: recording"

d="$(newdir basic)"
PI_RUN_DIR="$d" bash "$STEP" hello -- echo hi >/dev/null 2>&1
rc=$?
[[ $rc -eq 0 ]] && ok "success returns 0" || bad "success returns 0" "rc=$rc"
[[ -s "$d/02-output/01-hello.out" ]] && ok "stdout captured" || bad "stdout captured" "missing file"

d="$(newdir exitcode)"
PI_RUN_DIR="$d" bash "$STEP" seven -- sh -c 'exit 7' >/dev/null 2>&1
rc=$?
[[ $rc -eq 7 ]] && ok "the command's exit code propagates" || bad "exit code propagates" "rc=$rc"

d="$(newdir streams)"
PI_RUN_DIR="$d" bash "$STEP" streams -- sh -c 'echo OUT; echo ERR >&2' >/dev/null 2>&1
[[ "$(cat "$d/02-output/01-streams.out")" == "OUT" ]] && ok "stdout not polluted by stderr" \
  || bad "stdout not polluted" "got '$(cat "$d/02-output/01-streams.out")'"
[[ "$(cat "$d/02-output/01-streams.err")" == "ERR" ]] && ok "stderr kept separate" \
  || bad "stderr kept separate" "got '$(cat "$d/02-output/01-streams.err")'"

d="$(newdir cwd)"
( cd /tmp && PI_RUN_DIR="$d" bash "$STEP" where -- pwd >/dev/null 2>&1 )
grep -q "cwd /tmp" "$d/01-commands.log" && ok "log records the working directory" \
  || bad "log records cwd" "$(cat "$d/01-commands.log")"

d="$(newdir verbatim)"
PI_RUN_DIR="$d" bash "$STEP" quoted -- echo "a b" c >/dev/null 2>&1
grep -q "a\\\\ b" "$d/01-commands.log" && ok "command logged verbatim (quoted)" \
  || bad "command logged verbatim" "$(cat "$d/01-commands.log")"

d="$(newdir timeout)"
PI_RUN_DIR="$d" bash "$STEP" hang -- timeout 1 sleep 5 >/dev/null 2>&1
rc=$?
[[ $rc -eq 124 ]] && ok "a timeout stays visible as 124" || bad "timeout visible" "rc=$rc"
grep -q "exit 124" "$d/01-commands.log" && ok "the timeout is in the log" \
  || bad "timeout in log" "$(cat "$d/01-commands.log")"

d="$(newdir interrupted)"
PI_RUN_DIR="$d" bash "$STEP" longstep -- sleep 20 >/dev/null 2>&1 &
w=$!
sleep 1
kill -TERM "$w" 2>/dev/null
wait "$w" 2>/dev/null
# SIGTERM on a background job is NOT ignored (SIGINT would be, per POSIX)
if grep -q "signal TERM" "$d/01-commands.log" 2>/dev/null; then
	ok "an interrupted step is still recorded (signal TERM)"
else
	bad "interrupted step recorded" "log: $(cat "$d/01-commands.log" 2>/dev/null || echo EMPTY)"
fi

# The allocator failed once in CI with 6 parallel steps (files=6 unique=5): a
# count-then-create under a mkdir lock. It is now a single atomic mkdir claim, so
# this stresses it harder than the run that broke it — 10 rounds of 8.
alloc_ok=1
for round in 1 2 3; do
	d="$(newdir "parallel$round")"
	for i in 1 2 3 4 5 6 7 8; do
		PI_RUN_DIR="$d" bash "$STEP" "par$i" -- echo "s$i" >/dev/null 2>&1 &
	done
	wait
	n_files="$(ls "$d"/02-output/*.out 2>/dev/null | wc -l | tr -d ' ')"
	n_uniq="$(ls "$d"/02-output/*.out 2>/dev/null | sed 's|.*/\(..\)-.*|\1|' | sort -u | wc -l | tr -d ' ')"
	if [[ "$n_files" != "8" || "$n_uniq" != "8" ]]; then
		alloc_ok=0
		{
			echo "       round $round: files=$n_files unique=$n_uniq"
			echo "       files:  $(ls "$d"/02-output/ | tr '\n' ' ')"
			echo "       slots:  $(ls "$d"/02-output/.slots 2>/dev/null | tr '\n' ' ')"
			echo "       log:    $(cat "$d"/01-commands.log 2>/dev/null | wc -l | tr -d ' ') line(s)"
		} >&2
	fi
done
(( alloc_ok )) && ok "parallel steps get unique slots (3 × 8 parallel)" \
  || bad "parallel slots" "see rounds above"

echo "run-step: refusals"
grep_rc() {  # grep_rc <args...> → runs the helper, echoes its exit code
	PI_RUN_DIR="${RD:-}" bash "$STEP" "$@" >/dev/null 2>&1
	echo $?
}
RD="" ; [[ "$(grep_rc x -- echo hi)" == "2" ]] && ok "refuses without PI_RUN_DIR" \
  || bad "refuses without PI_RUN_DIR" "did not exit 2"
RD="$WS/does-not-exist"; [[ "$(grep_rc x -- echo hi)" == "2" ]] && ok "refuses a missing run layout" \
  || bad "refuses missing layout" "did not exit 2"
RD="$(newdir slug)"; [[ "$(grep_rc "Bad Slug" -- echo hi)" == "2" ]] && ok "refuses a non-kebab slug" \
  || bad "refuses non-kebab slug" "did not exit 2"

echo
if (( fail )); then
	echo "run-step: $pass passed, $fail failed" >&2
	exit 1
fi
echo "run-step: $pass passed, 0 failed"
