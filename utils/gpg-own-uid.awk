# gpg-own-uid.awk — print the uid of THIS agent on the shared signing key.
#
# Reads `gpg --with-colons --list-keys` on stdin, matches $AGENT_EMAIL, prints
# the uid string (field 10) of the first match, or nothing.
#
# The email must be matched LITERALLY. The first version used `$0 ~ email`,
# which treats every plus-addressed address as a regular expression: `+` is a
# quantifier, so `durand.didier+pi-testing-1@gmail.com` matches no line at all —
# not even its own. The consequence was silent: MY_UID stayed empty, the
# set-primary step was skipped by its own guard, and every agent signed with the
# key export's built-in primary uid (pi-review-2's) instead of its own.
#
# Usage: awk -F: -v e="$AGENT_EMAIL" -f gpg-own-uid.awk
$1 == "uid" && index($0, e) > 0 { print $10; exit }
