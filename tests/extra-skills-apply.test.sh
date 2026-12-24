#!/usr/bin/env bash
# Tests for tools/extra-skills/apply.sh — R's side of docs/extra-skills.md.
#
# The script owns attribution: which agent wears which skill from the external
# repo. Its job is to refuse loudly, because every silent failure here means an
# agent quietly runs without the personality the operator assigned to it.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APPLY_SRC="$ROOT/tools/extra-skills/apply.sh"
CHECK="$ROOT/utils/check-compose-extra.sh"
BASE="$ROOT/compose.yml"
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s: %s\n' "$1" "${2:-}" >&2; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

skill() {  # skill <repo> <name> [description]
	local repo="$1" name="$2" desc="${3:-$2 skill}"
	mkdir -p "$repo/skills/$name"
	printf -- '---\nname: %s\ndescription: %s\n---\n\n# %s\n' "$name" "$desc" "$name" > "$repo/skills/$name/SKILL.md"
}

fleet() {  # fleet <dir> — a fake fleet whose compose.yml is the real one
	local dir="$1"
	mkdir -p "$dir/utils"
	cp "$BASE" "$dir/compose.yml"
	cp "$ROOT/.env" "$dir/.env" 2>/dev/null || true
	cp "$CHECK" "$dir/utils/check-compose-extra.sh"
}

repo() {  # repo <dir> — a fake R with apply.sh installed at R/fleet/
	local dir="$1"
	mkdir -p "$dir/fleet"
	cp "$APPLY_SRC" "$dir/fleet/apply.sh"
	git -C "$dir" init -q 2>/dev/null || true
	git -C "$dir" config user.email t@example.com 2>/dev/null || true
	git -C "$dir" config user.name t 2>/dev/null || true
}

run_apply() {  # run_apply <repo> <fleet> [args...] → sets OUT and RC
	local r="$1" f="$2"; shift 2
	OUT="$(bash "$r/fleet/apply.sh" --fleet "$f" "$@" 2>&1)"; RC=$?
}

echo "valid manifest → an overlay the fleet's checker accepts"
R="$TMP/r1"; F="$TMP/f1"; repo "$R"; fleet "$F"
skill "$R" alpha; skill "$R" beta
printf 'agents:\n  pi-review-1: [alpha, beta]\n  pi-worker-a: [beta]\n' > "$R/fleet/assignments.yml"
run_apply "$R" "$F"
[[ "$RC" == "0" ]] && ok "writes the overlay" || bad "writes the overlay" "exit $RC: $OUT"
[[ -f "$F/compose.extra.yml" ]] && ok "the file exists" || bad "the file exists" "missing"
bash "$CHECK" "$BASE" "$F/compose.extra.yml" >/dev/null 2>&1 && ok "the fleet's checker accepts it" || bad "checker" "rejected"
grep -q "skills/alpha:/home/pi/.pi/agent/skills/alpha:ro" "$F/compose.extra.yml" && ok "alpha is mounted read-only for pi-review-1" || bad "alpha mount" "$(grep -c . "$F/compose.extra.yml") lines"
[[ "$(grep -c -- '- ' "$F/compose.extra.yml")" == "3" ]] && ok "3 mounts: 2 for review-1, 1 for worker-a" || bad "mount count" "$(grep -c -- '- ' "$F/compose.extra.yml")"
! grep -q "pi-coding-1:" "$F/compose.extra.yml" && ok "an unlisted agent is not touched" || bad "unlisted agent" "pi-coding-1 appears"
[[ -z "$(find "$F" -maxdepth 1 -name '.compose.extra.*' -print -quit)" ]] && ok "no temp file left behind (atomic rename)" || bad "temp file" "leftover"
grep -q "^# commit:" "$F/compose.extra.yml" && ok "provenance header present" || bad "header" "no commit line"

echo "idempotent: the same inputs produce the same mounts"
cp "$F/compose.extra.yml" "$TMP/first.yml"
run_apply "$R" "$F"
diff <(grep -v '^# generated:' "$TMP/first.yml") <(grep -v '^# generated:' "$F/compose.extra.yml") >/dev/null \
	&& ok "second run differs only in the timestamp" || bad "idempotence" "the mounts changed"

echo "refusals: nothing is written on error"
before="$(md5sum "$F/compose.extra.yml" | cut -d' ' -f1)"
printf 'agents:\n  pi-review-1: [alpha, missing]\n  pi-nonexistent: [beta]\n' > "$R/fleet/assignments.yml"
run_apply "$R" "$F"
[[ "$RC" == "2" ]] && ok "unknown skill and unknown agent are errors" || bad "unknown skill/agent" "exit $RC"
grep -q "does not exist" <<< "$OUT" && ok "the missing skill is named" || bad "missing skill message" "$OUT"
grep -q "not a fleet service" <<< "$OUT" && ok "the unknown agent is named" || bad "unknown agent message" "$OUT"
[[ "$(md5sum "$F/compose.extra.yml" | cut -d' ' -f1)" == "$before" ]] && ok "the previous overlay is untouched" || bad "overlay" "was rewritten on error"

echo "refusals: skill hygiene"
printf 'agents:\n  pi-review-1: [noskillmd]\n' > "$R/fleet/assignments.yml"
mkdir -p "$R/skills/noskillmd"
run_apply "$R" "$F"; [[ "$RC" == "2" ]] && ok "a directory without SKILL.md is refused" || bad "no SKILL.md" "exit $RC"

printf -- '---\nname: nodesc\n---\n' > "$R/skills/nodesc/SKILL.md" 2>/dev/null || { mkdir -p "$R/skills/nodesc"; printf -- '---\nname: nodesc\n---\n' > "$R/skills/nodesc/SKILL.md"; }
printf 'agents:\n  pi-review-1: [nodesc]\n' > "$R/fleet/assignments.yml"
run_apply "$R" "$F"; [[ "$RC" == "2" ]] && ok "a skill without a description is refused (Pi drops it silently)" || bad "no description" "exit $RC"

skill "$R" real; ln -s "$R/skills/real" "$R/skills/linked"
printf 'agents:\n  pi-review-1: [linked]\n' > "$R/fleet/assignments.yml"
run_apply "$R" "$F"; [[ "$RC" == "2" ]] && ok "a symlinked skill is refused" || bad "symlink" "exit $RC"

printf 'agents:\n  pi-review-1: [../escape]\n' > "$R/fleet/assignments.yml"
run_apply "$R" "$F"; [[ "$RC" == "2" ]] && ok "a path instead of a name is refused" || bad "path name" "exit $RC"

echo "dedupe: the same skill twice for one agent is one mount"
printf 'agents:\n  pi-review-1: [alpha, alpha]\n' > "$R/fleet/assignments.yml"
run_apply "$R" "$F"
[[ "$(grep -c -- '- ' "$F/compose.extra.yml")" == "1" ]] && ok "emitted once" || bad "dedupe" "$(grep -c -- '- ' "$F/compose.extra.yml") mounts"

echo "provenance: a dirty tree warns, and --require-clean refuses"
printf 'agents:\n  pi-review-1: [alpha]\n' > "$R/fleet/assignments.yml"
echo "junk" >> "$R/skills/alpha/SKILL.md"
run_apply "$R" "$F"
[[ "$RC" == "0" ]] && ok "dirty tree is a warning by default" || bad "dirty warning" "exit $RC"
grep -q "(dirty: yes)" "$F/compose.extra.yml" && ok "the header records it" || bad "dirty header" "not recorded"
run_apply "$R" "$F" --require-clean
[[ "$RC" == "2" ]] && ok "--require-clean refuses" || bad "--require-clean" "exit $RC"

echo "--check writes nothing; --table lists the attribution"
git -C "$R" add -A >/dev/null 2>&1; git -C "$R" commit -qm clean >/dev/null 2>&1 || true
before="$(md5sum "$F/compose.extra.yml" | cut -d' ' -f1)"
run_apply "$R" "$F" --check
[[ "$RC" == "0" ]] && ok "--check succeeds" || bad "--check" "exit $RC"
[[ "$(md5sum "$F/compose.extra.yml" | cut -d' ' -f1)" == "$before" ]] && ok "--check wrote nothing" || bad "--check" "modified the overlay"
run_apply "$R" "$F" --table --check
grep -q "pi-review-1 *alpha" <<< "$OUT" && ok "--table shows agent → skills" || bad "--table" "$OUT"

echo "--verify runs the fleet's own checker"
run_apply "$R" "$F" --verify
[[ "$RC" == "0" ]] && ok "--verify accepts a well-formed overlay" || bad "--verify" "exit $RC: $OUT"

echo
if (( FAIL == 0 )); then
	printf 'extra-skills-apply: %d passed, 0 failed\n' "$PASS"
	exit 0
fi
printf 'extra-skills-apply: %d passed, %d FAILED\n' "$PASS" "$FAIL" >&2
exit 1
