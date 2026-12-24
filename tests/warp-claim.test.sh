#!/usr/bin/env bash
# Tests for warp/fleet_claim.sh — the single-flight claims that keep one tab per
# agent. No docker, no Warp: the module is pure filesystem + PIDs, which is the
# point of extracting it.
#
# The bug these exist for: a launcher run from a shell and one from a Dock app
# resolved DIFFERENT state directories (${PI_FLEET_KIT_HOME:-$HOME}/.pi-agent-fleet),
# so neither could see the other's lock, heartbeat or markers, and both opened a
# full set of tabs — twice the tabs, half of them failing on the duplicate
# container name.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s: %s\n' "$1" "${2:-}" >&2; }
check() { local name="$1" expected="$2" actual="$3"; [[ "$actual" == "$expected" ]] && ok "$name" || bad "$name" "expected [$expected] got [$actual]"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# source the module under test (it is designed to be sourced)
# shellcheck source=../warp/fleet_claim.sh
. "$ROOT/warp/fleet_claim.sh"

# ── the state directory: the actual root cause ──────────────────────────────

echo "fleet_state_dir: one directory for every launch context"

unset PI_HEARTBEAT_DIR
dir_a="$(cd "$ROOT/warp" && HOME=/Users/alice PI_FLEET_KIT_HOME=/Users/alice bash -c '. ./fleet_claim.sh; fleet_state_dir')"
dir_b="$(cd "$ROOT/warp" && HOME=/root PI_FLEET_KIT_HOME=/srv/other bash -c '. ./fleet_claim.sh; fleet_state_dir')"
check "independent of HOME and PI_FLEET_KIT_HOME" "$dir_a" "$dir_b"
check "is derived from the repo, not the environment" "$(cd "$ROOT" && pwd)/.pi-agent-fleet" "$dir_a"

export PI_HEARTBEAT_DIR="$TMP/explicit"
check "PI_HEARTBEAT_DIR still wins (an operator override)" "$TMP/explicit" "$(fleet_state_dir)"
unset PI_HEARTBEAT_DIR

HB="$TMP/state"

# ── claims ──────────────────────────────────────────────────────────────────

echo "claims: atomic, never stolen from a live owner"

mkdir -p "$HB"
fc_claim_take "$HB" pi-worker-a
check "a fresh claim can be taken" "0" "$?"
fc_claim_live "$HB" pi-worker-a
check "and is live" "0" "$?"

# a second tab in a child process cannot take it
bash -c ". '$ROOT/warp/fleet_claim.sh'; fc_claim_take '$HB' pi-worker-a"; rc=$?
check "a live claim is not stolen (child process)" "1" "$rc"

check "owner pid is reported" "$$" "$(fc_claim_owner "$HB" pi-worker-a | sed 's/pid //')"

fc_claim_release "$HB" pi-worker-a
fc_claim_live "$HB" pi-worker-a && check "release frees the claim" "free" "held" || ok "release frees the claim"

echo "claims: stale owners are reclaimed"

# dead pid
mkdir -p "$HB/launching.pi-worker-b"
echo 999999 > "$HB/launching.pi-worker-b/pid"
fc_claim_live "$HB" pi-worker-b && bad "a dead pid must not be live" "still live" || ok "a dead pid is not live"
fc_claim_take "$HB" pi-worker-b; rc=$?
check "a dead owner's claim is reclaimed" "0" "$rc"
fc_claim_release "$HB" pi-worker-b

# unknown pid, old mtime
mkdir -p "$HB/launching.pi-worker-c"
: > "$HB/launching.pi-worker-c/pid"
touch -t 202001010000 "$HB/launching.pi-worker-c" 2>/dev/null || touch -d '2020-01-01' "$HB/launching.pi-worker-c" 2>/dev/null || true
fc_claim_live "$HB" pi-worker-c && bad "an old claim with no pid must be stale" "still live" || ok "an old claim with no pid is stale"
fc_claim_take "$HB" pi-worker-c
check "and is reclaimed" "0" "$?"
fc_claim_release "$HB" pi-worker-c

# unknown pid, fresh mtime: respected — a launcher must not double-start on a
# claim it cannot explain
mkdir -p "$HB/launching.pi-worker-d"
: > "$HB/launching.pi-worker-d/pid"
fc_claim_live "$HB" pi-worker-d
check "a fresh claim with an unreadable pid is respected" "0" "$?"

echo "claims: release is owner-checked"

mkdir -p "$HB/launching.pi-testing-1"
echo 1 > "$HB/launching.pi-testing-1/pid"   # PID 1: alive, not us
fc_claim_release "$HB" pi-testing-1
[[ -d "$HB/launching.pi-testing-1" ]] && ok "a non-owner release leaves the claim" || bad "a non-owner release leaves the claim" "removed"

echo "debounce markers: a just-opened tab counts as launching"

fc_debounce_live "$HB" pi-worker-a && bad "no marker means no debounce" "live" || ok "no marker means no debounce"
fc_debounce_touch "$HB" pi-worker-a
fc_debounce_live "$HB" pi-worker-a
check "a fresh marker debounces" "0" "$?"
touch -t 202001010000 "$HB/.launched.pi-worker-a" 2>/dev/null || touch -d '2020-01-01' "$HB/.launched.pi-worker-a" 2>/dev/null || true
fc_debounce_live "$HB" pi-worker-a && bad "an old marker expires" "still live" || ok "an old marker expires"

echo "fc_forget: a deliberate teardown clears every piece of state"

fc_claim_take "$HB" pi-coding-1
fc_debounce_touch "$HB" pi-coding-1
fc_forget "$HB" pi-coding-1
[[ ! -d "$HB/launching.pi-coding-1" ]] && ok "the claim is gone" || bad "the claim is gone" "still there"
[[ ! -f "$HB/.launched.pi-coding-1" ]] && ok "the marker is gone" || bad "the marker is gone" "still there"

echo
if (( FAIL == 0 )); then
	printf 'warp-claim: %d passed, 0 failed\n' "$PASS"
	exit 0
fi
printf 'warp-claim: %d passed, %d FAILED\n' "$PASS" "$FAIL" >&2
exit 1
