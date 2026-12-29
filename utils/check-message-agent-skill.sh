#!/usr/bin/env bash
# Sanity checks for the message-agent skill (called by the message-agent-skill-check
# workflow).
#
# The skill TEACHES the agent how to drive send.sh — this script guards the
# contract between SKILL.md and the code it documents:
#   1. SKILL.md standard conformance (valid frontmatter, name = dir,
#      version header in the house format)
#   2. flag parity: every --flag the skill uses exists in send.sh
#   3. protocol-identity parity: send.sh's hardcoded protocol/version match
#      src/envelope.ts (ENVELOPE_PROTOCOL / ENVELOPE_VERSION)
#   4. roster parity: the skill's peer list matches the compose.yml services
#   5. functional smoke: the skill's exact commands run against a temp
#      exchange fleet (plain send, attach send, both failure paths)
#
# Exit codes: 0 all good · 1 any check failed (loud, with the failing check named).

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL="$REPO/skills/message-agent"
SEND="$REPO/extensions/prompt-trigger/send.sh"
ENVELOPE="$REPO/extensions/prompt-trigger/src/envelope.ts"
COMPOSE="$REPO/compose.yml"
[[ -d "$SKILL" && -f "$SKILL/SKILL.md" && -f "$SEND" && -f "$ENVELOPE" && -f "$COMPOSE" ]] \
	|| { echo "FAIL: expected files missing (skills/message-agent/SKILL.md, send.sh, envelope.ts, compose.yml)" >&2; exit 1; }

fail=0
step() { echo "::group::$1"; }
end_group() { echo "::endgroup::"; }
ok() { echo "  OK: $1"; }
bad() { echo "  FAIL: $1" >&2; fail=1; }

# --- 1. SKILL.md standard conformance -----------------------------------------
step "1. SKILL.md conformance (Agent Skills standard)"
NAME="$(sed -n 's/^name: *//p' "$SKILL/SKILL.md" | head -1 | tr -d '[:space:]')"
[ "$(basename "$SKILL")" = "$NAME" ] || bad "frontmatter name '$NAME' must match the directory name 'message-agent'"
[ -n "$NAME" ] || bad "frontmatter has no name:"
sed -n '1,10p' "$SKILL/SKILL.md" | grep -q '^description:' || bad "frontmatter has no description: (the router — the skill never loads without it)"
sed -n '1,15p' "$SKILL/SKILL.md" | grep -qE '^Skill version: [0-9]+\.[0-9]+\.[0-9]+' \
	|| bad "no 'Skill version: x.y.z' header (house format: every skill is versioned)"
grep -q '^Author:' "$SKILL/SKILL.md" || bad "no Author: line in the version header"
# `wc -w` is locale-dependent: with LC_ALL=C it drops words that contain multibyte
# characters and reported 2459 for a 2540-word file (2026-12-29). awk's NF counts
# whitespace-separated fields the same way everywhere, so the gate means one thing.
WORDS="$(awk '{ n += NF } END { print n + 0 }' "$SKILL/SKILL.md")"
[ "$WORDS" -le 2500 ] || bad "SKILL.md is $WORDS words (limit 2500) — split it or move bulk to supporting files"
[ "$fail" = 0 ] && ok "frontmatter, description router, version header, size"
end_group

# --- 2. flag parity: skill vs send.sh ------------------------------------------
step "2. flag parity (every flag the skill uses is real in send.sh)"
# flags send.sh actually implements (its case statement is the contract):
KNOWN_FLAGS="$(grep -oE '\-\-[a-z][a-z-]*' "$SEND" | sort -u)"
[ -n "$KNOWN_FLAGS" ] || bad "could not extract any flags from send.sh — parser drift?"
# every --flag used in the skill must be one of them:
USED_FLAGS="$(grep -oE '\-\-[a-z][a-z-]*' "$SKILL/SKILL.md" | sort -u || true)"
MISSING="$(comm -23 <(printf '%s\n' "$USED_FLAGS" | grep -v '^$' || true) <(printf '%s\n' "$KNOWN_FLAGS") || true)"
if [ -n "$MISSING" ]; then
	bad "SKILL.md uses flag(s) send.sh does not implement: $(echo "$MISSING" | tr '\n' ' ')"
else
	ok "all skill flags are implemented in send.sh ($(printf '%s\n' "$USED_FLAGS" | grep -v '^$' | tr '\n' ' '))"
fi
# and the script path the skill teaches must exist in the repo:
[ -f "$REPO/extensions/prompt-trigger/send.sh" ] || bad "the skill's send.sh path does not exist in the repo"
[ "$fail" = 0 ] && ok "skill's script path exists"
end_group

# --- 3. protocol-identity parity: send.sh vs envelope.ts ------------------------
step "3. protocol identity parity (send.sh header vs ENVELOPE_PROTOCOL/VERSION)"
TS_PROTOCOL="$(sed -n 's/.*ENVELOPE_PROTOCOL = "\(.*\)".*/\1/p' "$ENVELOPE" | head -1)"
TS_VERSION="$(sed -n 's/.*ENVELOPE_VERSION = "\(.*\)".*/\1/p' "$ENVELOPE" | head -1)"
if [ -z "$TS_PROTOCOL" ] || [ -z "$TS_VERSION" ]; then
	bad "could not read ENVELOPE_PROTOCOL/ENVELOPE_VERSION from src/envelope.ts"
fi
grep -q "PROTOCOL=\"$TS_PROTOCOL\"" "$SEND" || bad "send.sh protocol differs from src/envelope.ts ENVELOPE_PROTOCOL ('$TS_PROTOCOL')"
grep -q "VERSION=\"$TS_VERSION\"" "$SEND" || bad "send.sh version differs from src/envelope.ts ENVELOPE_VERSION ('$TS_VERSION')"
[ "$fail" = 0 ] && ok "send.sh and envelope.ts agree: $TS_PROTOCOL / $TS_VERSION"
end_group

# --- 4. roster parity: skill's peer list vs compose.yml services ----------------
step "4. roster parity (skill's fleet list vs compose.yml services)"
# the roster lives on ONE line in the skill: extract the backticked ids from it
# the sed/grep patterns are literal (backticks are data, not expansion)
# shellcheck disable=SC2016
SKILL_ROSTER="$(sed -n '/The full fleet roster:/,/recipient id/p' "$SKILL/SKILL.md" | grep -o '`[a-z][a-z0-9-]*`' | tr -d '`' | sort)"
# The agents are the services that mount a /workspace — NOT every pi-* service.
# Infrastructure carries a pi- name too (the per-team DinD daemons pi-dind-1/2),
# and a name-prefix filter would demand that a daemon be listed as a peer a
# request can be addressed to. utils/list-agents.sh is the single definition
# (it is what the fleet test and the host setup use).
COMPOSE_ROSTER="$("$REPO/utils/list-agents.sh" "$COMPOSE" | sort)"
[ -n "$SKILL_ROSTER" ] || bad "could not extract the roster line from SKILL.md"
DIFF="$(comm -3 <(printf '%s\n' "$SKILL_ROSTER") <(printf '%s\n' "$COMPOSE_ROSTER") | tr -d '\t \n' || true)"
if [ -n "$DIFF" ]; then
	bad "roster drift between SKILL.md and compose.yml services (diff: $DIFF)"
else
	ok "the skill's roster matches the compose services ($(printf '%s\n' "$SKILL_ROSTER" | tr '\n' ' '))"
fi
end_group

# --- 5. functional smoke: the skill's exact commands, temp fleet ----------------
step "5. functional smoke (skill commands against a temp exchange fleet)"
TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT
mkdir -p "$TMP/pi-a/inbox" "$TMP/pi-b/inbox"
echo '{"session_id":"sess-a"}' > "$TMP/pi-a/.sender"
export PI_TRIGGER_DIR="$TMP/pi-a"
BODY="$TMP/peer-request.txt"
cat > "$BODY" <<'EOF'
Please review the auth module.
EOF
SEND_SH="$SEND" "$SEND" pi-b "$BODY" > "$TMP/out1" 2>&1 \
	|| { bad "plain send failed: $(cat "$TMP/out1")"; end_group; exit 1; }
grep -q '^sent: .*type=request id=msg-' "$TMP/out1" || bad "plain send did not print the expected 'sent:' line"
ENV1="$(ls "$TMP/pi-b/inbox")"
# literal JS for node: no shell expansion intended
# shellcheck disable=SC2016
TMP="$TMP" ENV1="$ENV1" node -e '
const fs = require("fs");
const env = JSON.parse(fs.readFileSync(`${process.env.TMP}/pi-b/inbox/${process.env.ENV1}`, "utf8"));
const keys = Object.keys(env);
if (keys.slice(0, 3).join(",") !== "protocol,version,type") { console.error("header order: " + keys.join(",")); process.exit(1); }
' || bad "the sent envelope does not carry the protocol,version,type header order"
"$SEND" pi-b "$BODY" --attach="$BODY" > "$TMP/out2" 2>&1 \
	|| { bad "attach send failed: $(cat "$TMP/out2")"; end_group; exit 1; }
[ "$(find "$TMP/pi-b/attachments" -maxdepth 1 -mindepth 1 | wc -l)" = 1 ] || bad "attach send did not stage exactly one attachments/<msg-id>/ dir"
# failure paths: loud, exit 1, actionable
if "$SEND" pi-nobody "$BODY" >/dev/null 2>&1; then bad "unknown recipient must fail (exit 1)"; else :; fi
if env -u PI_TRIGGER_DIR "$SEND" pi-b "$BODY" >/dev/null 2>&1; then bad "missing PI_TRIGGER_DIR must fail (exit 1)"; else :; fi
[ "$fail" = 0 ] && ok "plain send, attach staging, header order, both failure paths"
end_group

# --- verdict -------------------------------------------------------------------
[ "$fail" = 0 ] || { echo "message-agent skill check: FAILED" >&2; exit 1; }
echo "message-agent skill check: ALL PASSED"
