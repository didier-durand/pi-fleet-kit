# best-practices-github — revision history

| Version | Date | Change |
|---|---|---|
| 1.5.0 | 2026-12-22 | The DCO trailer is mandatory, produced by `git commit -s` and naming the same per-agent email as the author; §1 gained the uid-on-key check (a valid signature under a non-uid email renders `unknown_key`) and the missing-trailer check; signing and DCO are named as two distinct gates that must agree. From this repository's own experience: two PRs failed DCO because no skill said `-s`. |
| 1.4.2 | 2026-12-10 | The harness version is READ, never remembered: §1 pre-flight reads `pi --version` (the container may be recreated on a newer image mid-session — volumes persist, session continues); the Author line attests the harness actually executing (§4). Lesson: the 1.9.0 image swap mid-session made the remembered 1.8.0 stale. |
| 1.4.0 | 2026-12-09 | Every commit message starts with the `Author:` identity line (§4) — message-level attribution matching the PR Author-line convention. |
| 1.3.0 | 2026-12-05 | Branch base named explicitly — bare `checkout -b` inherits HEAD and silently stacks (§3.4); pre-PR `origin/main..HEAD` scope gate, noting rebasing does **not** un-stack (§5); PR body must not describe less than its diff (§5); non-negotiable #9. From a real case: a branch cut off a feature branch carried 766 lines into an unrelated PR. |
| 1.1.0 | 2026-12-03 | Amend-recovery procedure + tag-orphan check (§4); house-conventions override (§4); rationale-complete review rounds + task traceability (§5); history-rewrite protocol (§7); retag exception protocol + multi-stream tags (§8); CI priority-zero + branch-protection-as-admin (§9); non-negotiables updated. |
| 1.0.1 | 2026-11-24 | (original v1.0.1) |
