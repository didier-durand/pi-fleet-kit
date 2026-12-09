#!/usr/bin/env bash
# Skill-graph consistency checker (pre-commit hook; runs when any
# skills/*/SKILL.md or skills/skill-graph.md is staged).
#
# Invariants:
#   1. every skill carries exactly the two sections:
#      "## Depends on" and "## Used by"
#   2. "Used by" is the EXACT inverse of "Depends on" across all skills:
#      X lists Y in "Depends on"  <=>  Y lists X in "Used by"
#   3. skills/skill-graph.md carries exactly one arrow per "Depends on"
#      edge (A --> B means A depends on B)
#   4. no edge points at a skill that does not exist

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail=0

# Parse: per skill, the two sections' lists; and the graph's edges.
# literal JS passed to node -e — no shell expansion wanted
# shellcheck disable=SC2016
MAP="$(node -e '
const fs = require("fs"), path = require("path");
const root = path.join(process.argv[1], "skills");
const depends = {}, usedBy = {};
const names = fs.readdirSync(root).filter((d) =>
  fs.existsSync(path.join(root, d, "SKILL.md")));
for (const skill of names) {
  const s = fs.readFileSync(path.join(root, skill, "SKILL.md"), "utf8");
  const dep = s.match(/## Depends on\n\n((?:- [^\n]+\n)+)/);
  const use = s.match(/## Used by\n\n((?:- [^\n]+\n)+)/);
  if (!dep || !use) { console.log("MISSING_SECTIONS " + skill); continue; }
  const parse = (block) =>
    [...block.matchAll(/- \`([a-z-]+)\`/g)].map((x) => x[1])
      .filter((x) => x !== "(none)");
  depends[skill] = parse(dep[1]);
  usedBy[skill] = parse(use[1]);
}
const g = fs.readFileSync(path.join(root, "skill-graph.md"), "utf8");
const idMap = {};
for (const m of g.matchAll(/([A-Z0-9]+)\["([a-z-]+)"\]/g)) idMap[m[1]] = m[2];
const graph = [...g.matchAll(/^    ([A-Z0-9]+) --> ([A-Z0-9]+)$/gm)]
  .map(([_, a, b]) => (idMap[a] ?? "?") + "->" + (idMap[b] ?? "?"));
const deps = [];
for (const [a, list] of Object.entries(depends)) for (const b of list) deps.push(a + "->" + b);
console.log(JSON.stringify({ names, depends, usedBy, graph, deps }));
' "$REPO_DIR")"

# literal JS passed to node -e — no shell expansion wanted
# shellcheck disable=SC2016
echo "$MAP" | node -e '
const data = JSON.parse(require("fs").readFileSync(0, "utf8"));
let fail = 0;
const err = (m) => { console.error("  FAIL: " + m); fail = 1; };
for (const n of data.names) {
  if (!data.depends[n]) continue; // MISSING_SECTIONS already reported
}
if ((data.graph?.length ?? 0) === 0) err("skill-graph.md has no edges");
// inverse consistency: X depends on Y <=> Y used by X
for (const [x, list] of Object.entries(data.depends)) {
  for (const y of list) {
    if (!data.names.includes(y)) err(`${x} depends on unknown skill "${y}"`);
    if (!(data.usedBy[y] ?? []).includes(x)) err(`${x} depends on ${y}, but ${y} does not list ${x} in "Used by"`);
  }
}
for (const [y, list] of Object.entries(data.usedBy)) {
  for (const x of list) {
    if (!(data.depends[x] ?? []).includes(y)) err(`${y} is used by ${x}, but ${x} does not list ${y} in "Depends on"`);
  }
}
// graph == depends edges
const deps = [...data.deps].sort();
const graph = [...data.graph].sort();
for (const e of deps) if (!graph.includes(e)) err(`edge ${e} missing from skill-graph.md`);
for (const e of graph) if (!deps.includes(e)) err(`graph edge ${e} is not in any "Depends on" section`);
console.error(`  checked ${data.names.length} skills, ${deps.length} edges — ` + (fail ? "FAILED" : "consistent"));
process.exit(fail);
' "$REPO_DIR" || fail=1

[[ $fail = 0 ]] && { echo "skill-graph: ALL PASSED"; exit 0; }
echo "skill-graph: FAILED" >&2
exit 1
