#!/usr/bin/env bash
# Extension version/tag agreement (called by CI on main; warns in pre-commit).
#
# Tag namespace rule: an extension's release tag is
#   <extension-name>-<version>       e.g. prompt-trigger-0.5.0, pi-obs-0.5.0
# The bare v<version> form is RETIRED (legacy: v0.4.1, v0.5.0 predate the
# rule) because extensions share one repository: two extensions on the same
# version would collide on one tag name — which happened on 2026-12-13, when
# prompt-trigger 0.5.0 reused and overwrote pi-obs's v0.5.0.
#
# Rules:
#   1. FAIL — the CURRENT package.json version has no <name>-<version> tag.
#   2. FAIL — that tag points at a commit whose package.json carries a
#             different version (a bumped-but-not-applied delivery).
#   3. WARN — bare v<version> legacy tags exist (reported, never moved).
#
# Usage: utils/check-extension-versions.sh [--strict]
set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
STRICT=0
[[ "${1:-}" == "--strict" ]] && STRICT=1

fail=0
warn=0
checked=0

for dir in extensions/*/; do
  name="$(basename "$dir")"
  pkg="$dir/package.json"
  [[ -f "$pkg" ]] || continue
  checked=$((checked + 1))
  version="$(node -p "require('./$pkg').version" 2>/dev/null || echo "")"
  if [[ -z "$version" ]]; then
    echo "  FAIL: $name — no version in package.json" >&2
    fail=$((fail + 1))
    continue
  fi
  tag="$name-$version"
  if ! git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    echo "  FAIL: $name — package.json says $version but tag $tag does not exist" >&2
    fail=$((fail + 1))
    continue
  fi
  tagged_version="$(git show "$tag:extensions/$name/package.json" 2>/dev/null | grep -m1 '"version"' | sed -E 's/.*"version"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')"
  if [[ -n "$tagged_version" && "$tagged_version" != "$version" ]]; then
    echo "  FAIL: $name — tag $tag points at a commit whose package.json says $tagged_version" >&2
    fail=$((fail + 1))
  fi
done

# legacy bare v<version> tags: ambiguous across extensions, reported only
for legacy in $(git tag -l "v[0-9]*"); do
  echo "  WARN: legacy tag $legacy (bare v<version>) — extensions must use <name>-<version>" >&2
  warn=$((warn + 1))
done

if (( fail > 0 )) || { (( STRICT )) && (( warn > 0 )); }; then
  echo "extension-versions: FAILED ($checked extensions, $fail error(s), $warn legacy warning(s))" >&2
  exit 1
fi
if (( warn > 0 )); then
  echo "extension-versions: OK ($checked extensions; $warn legacy tag(s) — kept, never moved)"
else
  echo "extension-versions: OK ($checked extensions, no version/tag drift)"
fi
