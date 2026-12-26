#!/usr/bin/env bash
# Tests for utils/gpg-own-uid.awk — picking THIS agent's uid on the shared signing key.
#
# The defect this pins: the uid was matched with `$0 ~ email`, i.e. as a REGEX. Every
# plus-addressed identity ("durand.didier+pi-testing-1@gmail.com") contains '+', which is a
# quantifier, so the pattern matched no uid at all — not even the agent's own. MY_UID stayed
# empty, the set-primary step was skipped by its own guard, and every agent signed with the key
# export's built-in primary uid (pi-review-2's) under the wrong Signed-By, silently, for days.
#
# A regex would also match a NEIGHBOUR: '.' matches any character, so
# "durand.didier+pi-review-1@gmail.com" as a regex matches "...+pi-reviewX1@..." too.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AWK_FILE="$ROOT/utils/gpg-own-uid.awk"
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s: %s\n' "$1" "${2:-}" >&2; }

# a --with-colons key listing with four uids, in the order gpg emits them
LISTING="$(cat <<'LIST'
pub:u:255:22:2E380B94E290D440:1:::u:::scESC::::::23::0:
fpr:::::::::ABCDEF0123456789ABCDEF0123456789ABCDEF01:
uid:u::::1::hash::pi-review-2 <durand.didier+pi-review-2@gmail.com>::::::::::0:
uid:u::::1::hash::pi-testing-1 <durand.didier+pi-testing-1@gmail.com>::::::::::0:
uid:u::::1::hash::pi-review-1 <durand.didier+pi-review-1@gmail.com>::::::::::0:
uid:u::::1::hash::pi-worker-a <durand.didier+pi-worker-a@gmail.com>::::::::::0:
LIST
)"

pick() { printf '%s\n' "$LISTING" | awk -F: -v e="$1" -f "$AWK_FILE"; }

echo "a plus-addressed identity matches its OWN uid"
got="$(pick 'durand.didier+pi-testing-1@gmail.com')"
[[ "$got" == *"pi-testing-1"* ]] && ok "pi-testing-1 found" || bad "pi-testing-1" "got '$got'"

echo "and it is not the neighbour that the export lists first"
[[ "$(pick 'durand.didier+pi-testing-1@gmail.com')" != *"pi-review-2"* ]] \
	&& ok "review-2 is not selected for testing-1" || bad "neighbour leak" "selected review-2"

echo "every fleet identity resolves to itself"
for a in pi-review-1 pi-review-2 pi-worker-a; do
	got="$(pick "durand.didier+$a@gmail.com")"
	[[ "$got" == *"+$a@"* ]] && ok "$a → itself" || bad "$a" "got '$got'"
done

echo "the regex trap this replaces, demonstrated"
# the old matcher, kept here as the failing case it was
old="$(printf '%s\n' "$LISTING" | awk -F: -v e='durand.didier+pi-testing-1@gmail.com' '$1=="uid" && $0 ~ e {print $10; exit}')"
[[ -z "$old" ]] && ok "the regex matcher finds nothing (which is why set-primary never ran)" \
	|| bad "regex matcher" "unexpectedly matched '$old'"

echo "an identity absent from the key yields nothing, rather than a wrong uid"
[[ -z "$(pick 'durand.didier+pi-nobody@gmail.com')" ]] && ok "absent uid → empty" \
	|| bad "absent uid" "matched '$(pick 'durand.didier+pi-nobody@gmail.com')'"

echo "dots are literal too: review-1 must not match reviewX1"
weird="uid:u::::1::hash::Other <durand.didier+pi-reviewX1@gmail.com>::::::::::0:"
got="$(printf '%s\n' "$weird" | awk -F: -v e='durand.didier+pi-review-1@gmail.com' -f "$AWK_FILE")"
[[ -z "$got" ]] && ok "'.' does not wildcard" || bad "dot wildcard" "matched '$got'"

echo "the fingerprint is field 10 — asking for 11 gave an empty string"
# Both halves of the alignment were broken: the uid matched nothing AND the fpr was read from
# the wrong field, so the `[ -n ] && [ -n ]` guard skipped without a word either way.
fpr10="$(printf '%s\n' "$LISTING" | awk -F: '$1=="fpr" {print $10; exit}')"
[[ "$fpr10" == "ABCDEF0123456789ABCDEF0123456789ABCDEF01" ]] && ok "fpr from \$10" || bad "fpr field" "got '$fpr10'"
fpr11="$(printf '%s\n' "$LISTING" | awk -F: '$1=="fpr" {print $11; exit}')"
[[ -z "$fpr11" ]] && ok "\$11 is empty (the second silent failure)" || bad "\$11" "got '$fpr11'"

echo
if (( FAIL == 0 )); then
	printf 'signing-uid: %d passed, 0 failed\n' "$PASS"
	exit 0
fi
printf 'signing-uid: %d passed, %d FAILED\n' "$PASS" "$FAIL" >&2
exit 1
