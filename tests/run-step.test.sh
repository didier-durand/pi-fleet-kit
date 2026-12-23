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

# NUMBERING: the invariant that must hold is "one step never overwrites another".
# A cross-process allocator was tried twice and failed on CI, so the guarantee is
# now: --step NN is an order (refused if taken), and without it the slot is
# reserved by creating the file itself under noclobber. Both are asserted here.
d="$(newdir explicit)"
for i in 1 2 3 4 5 6 7 8; do
	PI_RUN_DIR="$d" bash "$STEP" --step "$i" "e$i" -- echo "s$i" >/dev/null 2>&1 &
done
wait
n_files="$(ls "$d"/02-output/*.out 2>/dev/null | wc -l | tr -d ' ')"
n_uniq="$(ls "$d"/02-output/*.out 2>/dev/null | sed 's|.*/\(..\)-.*|\1|' | sort -u | wc -l | tr -d ' ')"
[[ "$n_files" == "8" && "$n_uniq" == "8" ]] && ok "--step honoured exactly in parallel (8/8)" \
  || bad "--step numbers honoured" "files=$n_files unique=$n_uniq"

d="$(newdir clobber)"
for i in 1 2 3 4 5; do
	PI_RUN_DIR="$d" bash "$STEP" same-slug -- echo "s$i" >/dev/null 2>&1 &
done
wait
n_files="$(ls "$d"/02-output/*.out 2>/dev/null | wc -l | tr -d ' ')"
n_content="$(cat "$d"/02-output/*.out 2>/dev/null | sort -u | wc -l | tr -d ' ')"
[[ "$n_files" == "5" && "$n_content" == "5" ]] && ok "same slug in parallel never clobbers (5 files, 5 outputs)" \
  || bad "same slug in parallel" "files=$n_files distinct outputs=$n_content"

d="$(newdir takenstep)"
PI_RUN_DIR="$d" bash "$STEP" first -- echo one >/dev/null 2>&1
PI_RUN_DIR="$d" bash "$STEP" --step 1 second -- echo two >/dev/null 2>&1
[[ $? -eq 2 ]] && ok "--step refuses a number already recorded" \
  || bad "--step refuses a taken number" "did not exit 2"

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
