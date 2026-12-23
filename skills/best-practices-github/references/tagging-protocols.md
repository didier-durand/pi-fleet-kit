# Tagging — the exception protocols

Consulted rarely; the operative tagging rules stay in §8 of the skill.

- **Retag exception protocol** (operator-instructed corrections only —
  e.g. a tag pointing at an orphaned commit after an amend, or a
  version-sequence linearization): conditions — the tag is YOUNG, has
  ZERO consumers, and the correction is DISCLOSED in the retag commit;
  mechanics — `git push origin :refs/tags/<name>` (delete remote), fix
  the local tag, re-create on the corrected commit, push. NEVER retag
  a tag others already consumed.
- **Multiple version streams coexist** in one repo (e.g. `specs-*` and
  `impl-plan-*` tags interleaved in history). Each stream is an
  independent sequence: renumbering ONE stream's tags is that stream's
  decision and must not touch the other stream's tags.
- One tag per version event. If a commit bumps several artifacts, create
  all matching tags in the same push.
- If the bump was committed but the tag forgotten, tag the commit that
  introduced the version (find it with `git log -1 --format=%H -- <file>`),
  not HEAD.
- **After ANY commit amend, verify tag↔commit alignment**: an amended
  commit gets a new hash; a tag that pointed at the old hash is now an
  orphan pointing at a commit unreachable from the branch.
