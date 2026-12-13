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
#   3. WARN — a historical tag disagrees with its commit's header (legacy
#      no-op bumps; tags are never moved, so this is reported, not enforced).
#
# Usage: utils/check-skill-versions.sh [--strict]
#   --strict  turn the historical warnings into failures (for a clean repo)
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

if (( fail > 0 )) || { (( STRICT )) && (( warn > 0 )); }; then
  echo "skill-versions: FAILED ($checked skills, $fail error(s), $warn legacy warning(s))" >&2
  exit 1
fi
if (( warn > 0 )); then
  echo "skill-versions: OK ($checked skills; $warn legacy warning(s) — run --strict for a clean baseline)"
else
  echo "skill-versions: OK ($checked skills, no version/tag drift)"
fi
