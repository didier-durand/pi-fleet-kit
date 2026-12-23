#!/usr/bin/env bash
# bundle.sh — put the hand-off into archives the requester can actually OPEN.
#
# Usage:
#   PI_RUN_DIR=/path/to/runs/2026-12-23-migrate ./bundle.sh <task-slug>
#   ... ./bundle.sh --only deliverable <slug>     # just what was asked for
#   ... ./bundle.sh --only evidence <slug>        # just the record
#
# TWO archives, because a requester needs two different things and they have
# different sizes and audiences:
#
#   <slug>-<date>.tar.gz            THE DELIVERABLE (small, reviewable)
#     03-artifacts/**              what they asked for
#     05-report.md                 the report
#     03-artifacts/MANIFEST.txt    checksums
#     02-output/*.head|.tail       extracts of large logs, if present
#
#   <slug>-<date>-evidence.tar.gz   THE RECORD (for analysis when something
#    00-mandate.md                 went wrong — full, not summarised)
#    01-commands.log               every step: time, exit, duration, bytes, cwd
#    02-output/**                  full stdout/stderr per step + 00-env.txt
#    04-observations.md
#    05-report.md
#    03-artifacts/MANIFEST.txt
#    EVIDENCE-NOTES.txt            what was substituted and why
#
# Why two: the requester of a task cannot read your workspace — each agent mounts
# only its own `pi-agents/<agent>` — so a report that cites "the run directory"
# points at a path they cannot open. The evidence archive is the only channel for
# the full record, and it is separate from the deliverable so the deliverable
# stays small enough to review.
#
# Both archives withhold credential-shaped files (*.env, *.key, *.pem, *.p12,
# *.pfx, *.crt, id_*, *_rsa) loudly, and the deliverable requires 05-report.md:
# a bundle without the report cannot be reviewed.
#
# Size discipline for evidence: a file larger than PI_EVIDENCE_MAX_FILE_BYTES
# (default 50 MB) is replaced by its head and tail extracts and named in
# EVIDENCE-NOTES.txt with its size and sha256 — never silently truncated.
set -uo pipefail

usage() { sed -n '2,44p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

ONLY="both"
while [[ "${1:-}" == --* ]]; do
	case "$1" in
	--only) ONLY="${2:-}"; shift 2 ;;
	*) echo "bundle: unknown option $1" >&2; exit 2 ;;
	esac
done
case "$ONLY" in deliverable|evidence|both) ;; *) echo "bundle: --only wants deliverable|evidence" >&2; exit 2 ;; esac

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
	echo "        first: neither archive can be reviewed without it." >&2
	exit 2
}

MAX_FILE="${PI_EVIDENCE_MAX_FILE_BYTES:-52428800}"   # 50 MB per evidence file
outdir="$PI_RUN_DIR/06-bundle"
mkdir -p "$outdir"
date_tag="$(date -u +%Y-%m-%d)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

CREDENTIAL_SHAPED='(^|/)(\.env[^/]*|[^/]*\.(key|pem|p12|pfx|crt)|id_[^/]*|[^/]*_rsa)$'
withheld="$work/withheld.txt"
: >"$withheld"

# filter <list-file> — drop credential-shaped paths, recording them
filter_credentials() {
	local list="$1"
	grep -E "$CREDENTIAL_SHAPED" "$list" >>"$withheld" 2>/dev/null || true
	grep -Ev "$CREDENTIAL_SHAPED" "$list" >"$list.keep" 2>/dev/null || : >"$list.keep"
	mv "$list.keep" "$list"
}

make_archive() {  # make_archive <archive-path> <list-file>
	local archive="$1" list="$2" entries size
	rm -f "$archive"
	tar -czf "$archive" -C "$PI_RUN_DIR" -T "$list" || {
		echo "bundle: tar failed for $archive" >&2
		return 1
	}
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$archive" | awk '{print $1}' >"$archive.sha256"
	else
		shasum -a 256 "$archive" | awk '{print $1}' >"$archive.sha256"
	fi
	entries="$(wc -l <"$list" | tr -d ' ')"
	size="$(wc -c <"$archive" | tr -d ' ')"
	echo "  $(basename "$archive"): $entries file(s), $size bytes"
	echo "    sha256 $(cat "$archive.sha256")"
}

# --- deliverable -----------------------------------------------------------
if [[ "$ONLY" != "evidence" ]]; then
	dres="$work/deliverable.list"
	( cd "$PI_RUN_DIR" && find 03-artifacts -type f | sort ) >"$dres"
	echo "05-report.md" >>"$dres"
	for f in "$PI_RUN_DIR"/02-output/*.head "$PI_RUN_DIR"/02-output/*.tail; do
		[[ -e "$f" ]] && printf '02-output/%s\n' "$(basename "$f")" >>"$dres"
	done
	filter_credentials "$dres"
	echo "bundle: deliverable"
	make_archive "$outdir/$slug-$date_tag.tar.gz" "$dres" || exit 1
fi

# --- evidence --------------------------------------------------------------
if [[ "$ONLY" != "deliverable" ]]; then
	eres="$work/evidence.list"
	: >"$eres"
	for f in 00-mandate.md 01-commands.log 04-observations.md 05-report.md; do
		[[ -e "$PI_RUN_DIR/$f" ]] && echo "$f" >>"$eres"
	done
	[[ -e "$PI_RUN_DIR/03-artifacts/MANIFEST.txt" ]] &&
		echo "03-artifacts/MANIFEST.txt" >>"$eres"
	if [[ -d "$PI_RUN_DIR/02-output" ]]; then
		( cd "$PI_RUN_DIR" && find 02-output -type f ! -name '.slots' | sort ) >>"$eres"
	fi
	filter_credentials "$eres"

	# oversized files: substitute head/tail extracts, and say so. The notes file
	# must live UNDER the run directory: tar is invoked with -C "$PI_RUN_DIR", so
	# a path outside it cannot be added.
	notes="$outdir/EVIDENCE-NOTES.txt"
	{
		echo "Evidence archive for: $slug ($date_tag)"
		echo "Per-file limit: $MAX_FILE bytes. Files above it are represented by"
		echo "head/tail extracts (2 MB each); originals stay in the run directory."
		echo
	} >"$notes"
	big=0
	final="$work/evidence.final"
	: >"$final"
	while IFS= read -r rel; do
		[[ -n "$rel" ]] || continue
		size="$(wc -c <"$PI_RUN_DIR/$rel" 2>/dev/null | tr -d ' ' || echo 0)"
		if [[ -n "$size" ]] && (( size > MAX_FILE )); then
			big=$((big + 1))
			base="$(basename "$rel")"
			head -c 2097152 "$PI_RUN_DIR/$rel" >"$PI_RUN_DIR/02-output/$base.head"
			tail -c 2097152 "$PI_RUN_DIR/$rel" >"$PI_RUN_DIR/02-output/$base.tail"
			printf '02-output/%s.head\n02-output/%s.tail\n' "$base" "$base" >>"$final"
			{
				echo "SUBSTITUTED: 02-output/$base ($size bytes)"
				echo "  → 02-output/$base.head + 02-output/$base.tail (2 MB each)"
				if command -v sha256sum >/dev/null 2>&1; then
					echo "  sha256 $(sha256sum "$PI_RUN_DIR/$rel" | awk '{print $1}')"
				else
					echo "  sha256 $(shasum -a 256 "$PI_RUN_DIR/$rel" | awk '{print $1}')"
				fi
			} >>"$notes"
		else
			echo "$rel" >>"$final"
		fi
	done <"$eres"
	echo "06-bundle/EVIDENCE-NOTES.txt" >>"$final"
	mv "$final" "$eres"
	filter_credentials "$eres"

	echo "bundle: evidence$([[ $big -gt 0 ]] && echo " ($big file(s) substituted, see EVIDENCE-NOTES.txt)")"
	make_archive "$outdir/$slug-$date_tag-evidence.tar.gz" "$eres" || exit 1
fi

if [[ -s "$withheld" ]]; then
	echo "bundle: WITHHELD (credential-shaped, in neither archive):" >&2
	sed 's/^/          /' "$withheld" >&2
	echo "        say so in 05-report.md under 'Not delivered'." >&2
fi

echo "bundle: written to $outdir"
echo "        deliver BOTH by path (/exchange/<agent>/) — the requester cannot"
echo "        read your workspace, so an unpinned run directory is unreachable."
