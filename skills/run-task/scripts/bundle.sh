#!/usr/bin/env bash
# bundle.sh — put everything the requester asked for into ONE archive, so the
# hand-off is a single file and not a scavenger hunt through a run directory.
#
# Usage:
#   PI_RUN_DIR=/path/to/runs/2026-12-23-migrate ./bundle.sh <task-slug>
#
# What goes in (paths are inside the run directory):
#   03-artifacts/**      the DELIVERABLES — the files you produced on purpose
#   05-report.md         the report (required: a bundle without it is an
#                        unreviewable pile of files)
#   02-output/*.head     head/tail EXTRACTS of large logs, if present
#   02-output/*.tail
#   03-artifacts/MANIFEST.txt   checksums, if you built one
#
# What deliberately does NOT go in:
#   * the full raw logs — they are evidence for the audit, not payload for the
#     requester (the extracts plus the run-directory pointer carry the proof);
#   * credential-shaped files (*.key, *.pem, *.env, id_*) — skipped loudly, so
#     a secret cannot leave the workspace just because it sat in the wrong
#     directory. Say in the report what was withheld and why.
#
# Output: $PI_RUN_DIR/06-bundle/<slug>-<YYYY-MM-DD>.tar.gz (+ .sha256).
# The archive is built from a SORTED file list (tar -T), which both GNU tar and
# macOS bsdtar accept, so the same invocation works on every platform here.
set -uo pipefail

usage() { sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

[[ $# -ge 1 ]] || usage
slug="$1"
[[ "$slug" =~ ^[a-z0-9][a-z0-9-]*$ ]] || {
	echo "bundle: slug must be kebab-case (got '$slug')" >&2
	exit 2
}
[[ -n "${PI_RUN_DIR:-}" ]] || {
	echo "bundle: PI_RUN_DIR is unset — point it at the run directory" >&2
	exit 2
}
[[ -d "$PI_RUN_DIR/03-artifacts" ]] || {
	echo "bundle: $PI_RUN_DIR/03-artifacts does not exist — deliverables go there" >&2
	exit 2
}
[[ -s "$PI_RUN_DIR/05-report.md" ]] || {
	echo "bundle: $PI_RUN_DIR/05-report.md is missing or empty — write the report" >&2
	echo "        first: a bundle without it cannot be reviewed." >&2
	exit 2
}

outdir="$PI_RUN_DIR/06-bundle"
mkdir -p "$outdir"
name="$slug-$(date -u +%Y-%m-%d).tar.gz"
archive="$outdir/$name"
list="$outdir/.filelist.$$"
skipped="$outdir/.skipped.$$"
trap 'rm -f "$list" "$skipped"' EXIT

( cd "$PI_RUN_DIR" && find 03-artifacts -type f | sort ) >"$list"
echo "05-report.md" >>"$list"

# large-log extracts, if the record has any
for f in "$PI_RUN_DIR"/02-output/*.head "$PI_RUN_DIR"/02-output/*.tail; do
	[[ -e "$f" ]] && printf '02-output/%s\n' "$(basename "$f")" >>"$list"
done

# withhold credential-shaped files instead of shipping them by accident
CREDENTIAL_SHAPED='(^|/)(\.env[^/]*|[^/]*\.(key|pem|p12|pfx|crt)|id_[^/]*|[^/]*_rsa)$'
grep -E "$CREDENTIAL_SHAPED" "$list" >"$skipped" 2>/dev/null || true
grep -Ev "$CREDENTIAL_SHAPED" "$list" >"$list.keep" 2>/dev/null || true
mv "$list.keep" "$list"

if [[ -s "$skipped" ]]; then
	echo "bundle: WITHHELD (credential-shaped, not delivered):" >&2
	sed 's/^/          /' "$skipped" >&2
	echo "        say so in 05-report.md under 'Not delivered'." >&2
fi

rm -f "$archive"
if ! tar -czf "$archive" -C "$PI_RUN_DIR" -T "$list"; then
	echo "bundle: tar failed — archive not produced" >&2
	exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then
	sha256sum "$archive" | awk '{print $1}' >"$archive.sha256"
else
	shasum -a 256 "$archive" | awk '{print $1}' >"$archive.sha256"
fi

entries="$(wc -l <"$list" | tr -d ' ')"
size="$(wc -c <"$archive" | tr -d ' ')"
echo "bundle: $archive"
echo "        $entries file(s), $size bytes, sha256 $(cat "$archive.sha256")"
echo "        deliver by path (mailbox /exchange), never inline the content."
