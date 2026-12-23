#!/usr/bin/env bash
# Version/tag agreement for every skill (called by the pre-commit hook).
#
# House rule (build-skill §6.7): a skill delivery carries a header version AND
# the annotated tag skill-<name>-<x.y.z> on the same commit. Three deliveries
# in this repo shipped a tag while the header still read the previous version —
# because a scripted version bump silently matched nothing. Those cases are
# invisible to a tag-exists check (the tag DOES exist); they are caught only by
# comparing the header ON THE TAGGED COMMIT with the version IN THE TAG NAME.
#
# Rules:
#   1. FAIL — a skill's CURRENT header version has no tag skill-<name>-<x.y.z>.
#   2. FAIL — a tag pointing at HEAD disagrees with HEAD's header version.
#   3. FAIL — a `skill-*` tag names no current skill and is not a documented
#      rename (utils/skill-tag-renames.txt). Caught for real on 2026-12-23: PR
#      #12 was closed unmerged and its branch deleted, but tag
#      skill-use-strix-1.0.0 survived, pointing at a commit on no branch. Rule 1
#      never looks at it (there is no skills/use-strix to walk from), so an
#      abandoned PR was invisible to every check.
#   4. FAIL — a `skill-*` tag points at a commit that is not reachable from
#      HEAD: the work it names was never merged. This is what distinguishes an
#      abandoned branch from a rename.
#   5. WARN — a historical tag disagrees with its commit's header (a tag that
#      names a version no header ever carried). Tags are never MOVED, so this
#      is reported rather than repaired — but it can be *removed*: on
#      2026-12-13 four such phantom tags (write-pull-request 1.4.2 / 1.5.0,
#      review-pull-request 1.3.2 / 1.4.0) were deleted under the retag
#      protocol's conditions (young, zero consumers, disclosed) so the
#      baseline is clean and CI can run --strict.
#
# Usage: utils/check-skill-versions.sh [--strict]
#   --strict  treat any warning as a failure (CI uses it on main: the
#             baseline is clean, so drift must never be merely reported)
set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
STRICT=0
[[ "${1:-}" == "--strict" ]] && STRICT=1

fail=0
warn=0
checked=0

for dir in skills/*/; do
  name="$(basename "$dir")"
  file="$dir/SKILL.md"
  [[ -f "$file" ]] || continue
  checked=$((checked + 1))
  header="$(grep -m1 -oE 'Skill version: [0-9]+\.[0-9]+\.[0-9]+' "$file" | awk '{print $3}')"
  if [[ -z "$header" ]]; then
    echo "  FAIL: $name — no 'Skill version: x.y.z' header" >&2
    fail=$((fail + 1))
    continue
  fi
  expected="skill-$name-$header"
  if ! git rev-parse -q --verify "refs/tags/$expected" >/dev/null; then
    echo "  FAIL: $name — header says $header but tag $expected does not exist" >&2
    fail=$((fail + 1))
    continue
  fi
  # every tag for this skill: the commit it points at must carry that version
  for tag in $(git tag -l "skill-$name-*" | sort -V); do
    version="${tag#"skill-$name-"}"
    commit_header="$(git show "$tag:skills/$name/SKILL.md" 2>/dev/null | grep -m1 -oE 'Skill version: [0-9]+\.[0-9]+\.[0-9]+' | awk '{print $3}')"
    [[ -n "$commit_header" ]] || continue
    if [[ "$commit_header" != "$version" ]]; then
      if [[ "$(git rev-list -1 "$tag")" == "$(git rev-parse HEAD)" ]]; then
        echo "  FAIL: $name — tag $tag points at HEAD whose header says $commit_header" >&2
        fail=$((fail + 1))
      else
        echo "  WARN: $name — tag $tag points at a commit whose header says $commit_header (legacy, not moved)" >&2
        warn=$((warn + 1))
      fi
    fi
  done
done

# --- rules 3 and 4: tags that name nothing, or name unmerged work ------------
RENAMES="$REPO_DIR/utils/skill-tag-renames.txt"
renamed_to() {  # historical name -> current skill dir, or empty
  [[ -f "$RENAMES" ]] || return 0
  awk -v k="$1" '$1 == k { print $3; exit }' "$RENAMES"
}
head_commit="$(git rev-parse HEAD)"
tags_checked=0
for tag in $(git tag -l 'skill-*'); do
  tags_checked=$((tags_checked + 1))
  # skill-<name>-<x.y.z>  -> <name>  (names may contain hyphens)
  base="${tag#skill-}"
  name="${base%-*}"
  [[ "$name" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && name="${base}"   # defensive
  if [[ ! -d "skills/$name" ]]; then
    mapped="$(renamed_to "$name")"
    if [[ -z "$mapped" ]]; then
      echo "  FAIL: tag $tag — no skills/$name and no rename recorded in utils/skill-tag-renames.txt" >&2
      fail=$((fail + 1))
      continue
    fi
    name="$mapped"
  fi
  # reachability: the tag must name work that is ON HEAD's history
  if ! git merge-base --is-ancestor "$(git rev-list -1 "$tag")" "$head_commit" 2>/dev/null; then
    echo "  FAIL: tag $tag — points at a commit that is not reachable from HEAD (abandoned branch?)" >&2
    fail=$((fail + 1))
  fi
done

if (( fail > 0 )) || { (( STRICT )) && (( warn > 0 )); }; then
  echo "skill-versions: FAILED ($checked skills, $tags_checked tag(s), $fail error(s), $warn legacy warning(s))" >&2
  exit 1
fi
if (( warn > 0 )); then
  echo "skill-versions: OK ($checked skills, $tags_checked tag(s); $warn legacy warning(s) — run --strict for a clean baseline)"
else
  echo "skill-versions: OK ($checked skills, $tags_checked tag(s), no version/tag drift)"
fi
