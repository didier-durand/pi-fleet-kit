#!/usr/bin/env bash
# Regression tests for skills/run-task/scripts/bundle.sh — the hand-off must be
# ONE archive the requester can open, and it must not carry what it should not
# (full logs, credential-shaped files) or omit what it must (the report).
#   bash tests/run-bundle.test.sh
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUNDLE="$REPO_DIR/skills/run-task/scripts/bundle.sh"
WS="$(mktemp -d)"
trap 'rm -rf "$WS"' EXIT
pass=0
fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n       %s\n' "$1" "$2"; fail=$((fail + 1)); }

prep() {  # prep <dir> [--no-report] [--no-artifacts]
	d="$WS/$1"; mkdir -p "$d"
	[[ "${2:-}" == "--no-artifacts" ]] || mkdir -p "$d/03-artifacts"
	mkdir -p "$d/02-output"
	[[ "${2:-}" == "--no-report" ]] || printf 'Task: demo\nResult: DONE\n' >"$d/05-report.md"
	printf '%s\n' "$d"
}

d="$(prep happy)"
echo '{"rows":3}' >"$d/03-artifacts/result.json"
head -c 40 /dev/zero >"$d/02-output/01-build.head"
head -c 40 /dev/zero >"$d/02-output/01-build.out"     # full log: must NOT ship
PI_RUN_DIR="$d" bash "$BUNDLE" demo >/dev/null 2>&1
rc=$?
[[ $rc -eq 0 ]] && ok "bundles without error" || bad "bundles without error" "rc=$rc"
arc="$(ls "$d"/06-bundle/*.tar.gz 2>/dev/null | grep -v evidence | head -1)"
[[ -n "$arc" ]] && ok "archive created in 06-bundle/" || bad "archive created" "none found"
[[ -e "$arc.sha256" ]] && ok "sha256 sidecar written" || bad "sha256 sidecar" "missing"
listing="$(tar -tzf "$arc" 2>/dev/null)"
grep -qx '03-artifacts/result.json' <<<"$listing" && ok "deliverable included" || bad "deliverable included" "$listing"
grep -qx '05-report.md' <<<"$listing" && ok "report included" || bad "report included" "$listing"
grep -qx '02-output/01-build.head' <<<"$listing" && ok "log extract included" || bad "log extract included" "$listing"
if grep -q '01-build.out' <<<"$listing"; then bad "full log excluded" "01-build.out shipped"; else ok "full raw log NOT shipped"; fi

# credential-shaped files are withheld
echo 'TOKEN=x' >"$d/03-artifacts/.env"
echo 'k' >"$d/03-artifacts/server.pem"
echo 'priv' >"$d/03-artifacts/id_ed25519"
out="$(PI_RUN_DIR="$d" bash "$BUNDLE" demo 2>&1)"
listing="$(tar -tzf "$(ls "$d"/06-bundle/*.tar.gz | grep -v evidence | head -1)" 2>/dev/null)"
if grep -Eq '\.env|\.pem|id_ed25519' <<<"$listing"; then
	bad "credential-shaped files withheld" "$listing"
else
	ok "credential-shaped files withheld"
fi
grep -q WITHHELD <<<"$out" && ok "withheld files are announced" || bad "withheld announced" "$out"

# re-running replaces the archive instead of duplicating entries
arc="$(ls "$d"/06-bundle/*.tar.gz | grep -v evidence | head -1)"
before="$(tar -tzf "$arc" | wc -l | tr -d ' ')"
PI_RUN_DIR="$d" bash "$BUNDLE" demo >/dev/null 2>&1
after="$(tar -tzf "$arc" | wc -l | tr -d ' ')"
[[ "$before" == "$after" ]] && ok "re-run replaces, does not duplicate ($after entries)" \
	|| bad "re-run idempotent" "$before → $after"

# the checksum sidecar matches the archive
want="$(cd "$d/06-bundle" && { sha256sum "$(basename "$arc")" 2>/dev/null || shasum -a 256 "$(basename "$arc")"; } | awk '{print $1}')"
[[ "$(cat "$arc.sha256")" == "$want" ]] && ok "sha256 sidecar matches the archive" \
	|| bad "sha256 matches" "sidecar=$(cat "$arc.sha256") actual=$want"

echo "run-bundle: two archives"

d="$(prep two)"
echo '{"rows":1}' >"$d/03-artifacts/result.json"
echo "log line" >"$d/01-commands.log"
printf 'mandate\n' >"$d/00-mandate.md"
printf 'obs\n' >"$d/04-observations.md"
echo "env" >"$d/02-output/00-env.txt"
PI_RUN_DIR="$d" bash "$BUNDLE" two >/dev/null 2>&1
deliv="$(ls "$d"/06-bundle/two-*.tar.gz 2>/dev/null | grep -v evidence | head -1)"
evid="$(ls "$d"/06-bundle/two-*-evidence.tar.gz 2>/dev/null | head -1)"
[[ -n "$deliv" && -n "$evid" ]] && ok "both archives produced" || bad "both archives" "deliv=$deliv evid=$evid"
dl="$(tar -tzf "$deliv" 2>/dev/null)"
el="$(tar -tzf "$evid" 2>/dev/null)"
grep -qx '03-artifacts/result.json' <<<"$dl" && ok "deliverable carries the artifacts" || bad "deliverable artifacts" "$dl"
if grep -qx '01-commands.log' <<<"$dl"; then bad "deliverable excludes the record" "01-commands.log shipped"; else ok "deliverable excludes the record"; fi
for want in 00-mandate.md 01-commands.log 02-output/00-env.txt 04-observations.md; do
	grep -qx "$want" <<<"$el" || bad "evidence carries $want" "$el"
done
grep -qx '06-bundle/EVIDENCE-NOTES.txt' <<<"$el" && ok "evidence carries its notes" || bad "evidence notes" "$el"
[[ -e "$evid.sha256" && -e "$deliv.sha256" ]] && ok "both archives have a sha256 sidecar" \
	|| bad "sha256 sidecars" "missing"

d2="$(prep big)"
head -c 400 /dev/zero >"$d2/02-output/05-huge.out"
PI_RUN_DIR="$d2" PI_EVIDENCE_MAX_FILE_BYTES=100 bash "$BUNDLE" big >/dev/null 2>&1
evid2="$(ls "$d2"/06-bundle/big-*-evidence.tar.gz | head -1)"
el2="$(tar -tzf "$evid2")"
grep -q '05-huge.out.head' <<<"$el2" && grep -q '05-huge.out.tail' <<<"$el2" \
	&& ok "oversized evidence is substituted by extracts" || bad "oversized substitution" "$el2"
notes="$(tar -xzOf "$evid2" 06-bundle/EVIDENCE-NOTES.txt 2>/dev/null)"
grep -q 'SUBSTITUTED: 02-output/05-huge.out' <<<"$notes" && ok "the substitution is documented" \
	|| bad "substitution documented" "$notes"

echo "run-bundle: refusals"
rc_of() { PI_RUN_DIR="${RD:-}" bash "$BUNDLE" "$1" >/dev/null 2>&1; echo $?; }
RD="$(prep noreport --no-report)"; [[ "$(rc_of demo)" == "2" ]] && ok "refuses without 05-report.md" \
	|| bad "refuses without report" "did not exit 2"
RD="$(prep noart --no-artifacts)"; [[ "$(rc_of demo)" == "2" ]] && ok "refuses without 03-artifacts/" \
	|| bad "refuses without artifacts dir" "did not exit 2"
RD="$(prep badslug)"; [[ "$(rc_of "Not Kebab")" == "2" ]] && ok "refuses a non-kebab slug" \
	|| bad "refuses non-kebab slug" "did not exit 2"
RD=""; [[ "$(rc_of demo)" == "2" ]] && ok "refuses without PI_RUN_DIR" \
	|| bad "refuses without PI_RUN_DIR" "did not exit 2"

echo
if (( fail )); then echo "run-bundle: $pass passed, $fail failed" >&2; exit 1; fi
echo "run-bundle: $pass passed, 0 failed"
