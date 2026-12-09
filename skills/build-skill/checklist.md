# Build-skill review checklist

- [ ] Conforms to the SKILL.md / Agent Skills standard (valid frontmatter, kebab-case name matching the directory)
- [ ] Description routes: contains "Use when ..." with concrete triggers
- [ ] Self-contained: succeeds with SKILL.md alone; relative paths only
- [ ] Portable: no bash 4+ features, `stat`/`sed -i`/paths handled per §4, OS case-statement if platform branching exists
- [ ] Brief: no sentence without behavioral effect; tables/lists over prose
- [ ] Complete: all five required sections present or consciously marked N/A
- [ ] Accurate: canonical methods; commands verified against target platforms
- [ ] Consistent: idempotent steps; explicit pre-flight; no CWD/ambient-state reliance
- [ ] Efficient: fail-fast; no redundant checks; no speculative steps
- [ ] Fluent: step dependencies named; outputs feed named inputs; re-runnable
- [ ] Tested: smoke-tested as written, failure path exercised, platform coverage stated
- [ ] Shell-clean: every shipped shell script passes `bash -n` AND `shellcheck` with zero findings (directives are pure `key=value` lines — SC1125)
- [ ] Graph: `Depends on` / `Used by` present and evidence-backed; `Used by` is the exact inverse; skill-graph.md re-rendered; `utils/check-skill-graph.sh` green
- [ ] Versioned: header version bumped (patch/minor per change size), annotated tag `skill-<name>-<x.y.z>` created and pushed with the commit (§6 step 7)

## Quick reference — the non-negotiables

1. Scope first: trigger, outcome, platform, existing coverage.
2. Router description ("Use when ...") or the skill will never load.
3. Portable: POSIX-safe subset, no bash 4+, per-platform quirks handled, Git Bash supported.
4. Brief but complete: every sentence changes behavior; every inferable step cut, every silent-failure mode covered.
5. Accuracy / Consistency / Efficiency / Fluency answered for every step.
6. All six sections present; smoke-tested as written before delivery.
7. Every delivery is versioned: header bumped, `skill-<name>-<x.y.z>`
   annotated tag pushed with the commit — an untagged update is not delivered.
