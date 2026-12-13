---
name: best-practices-github
description: >
  Inventory of best practices for working with GitHub (and git) as an agent:
  environment checks, authentication, branch/commit/PR workflow, issues and
  reviews, secret hygiene, and CI awareness. Use when creating commits,
  push or PR workflows, version tagging, reviewing code, managing issues,
  or before any GitHub operation that might fail silently (auth, identity,
  remote access).
---

# GitHub Best Practices for Agents

Skill version: 1.4.4 (semver — matches tag skill-best-practices-github-1.4.4)
Author: Didier Durand
Date: 2026-12-05


Work through the sections in order: verify the environment FIRST (sections 1–2),
then follow the workflow guidance. Never skip the pre-flight checks — most
"silent" agent failures on GitHub are auth or identity problems.

## 1. Pre-flight: verify the environment before anything else

Run these checks once per session, before the first GitHub operation:

```bash
# Harness version: READ IT — never quote one from memory. The running
# container can be recreated on a newer image mid-"session" (volumes
# persist, the session continues) — a remembered version is stale the
# moment that happens. Every Author line comes from this query, run at
# commit time:
pi --version 2>/dev/null || echo "harness version: unavailable"

# Identity: commits need a name and email
git config --global user.name  # must be non-empty
git config --global user.email # must be non-empty

# Signing: is this environment signing commits? (fleet default when the
# signing key is mounted; portable repos may not sign)
git config --global commit.gpgsign || true  # true = every commit is signed

# Auth: gh CLI ready? (prints the account if OK)
gh auth status

# Auth: token present for git-over-HTTPS and API calls
[[ -n "${GITHUB_TOKEN:-}" ]] && echo "GITHUB_TOKEN set" || echo "GITHUB_TOKEN MISSING"
```

Decision table:

| Check | Status | Action |
|---|---|---|
| `user.name`/`user.email` | empty | Set them from context if known; otherwise ASK the user — never invent an identity |
| `gh auth status` | fails | Fall back to `GITHUB_TOKEN` (see §2); if neither works, stop and report |
| `GITHUB_TOKEN` | missing | Use `gh` OAuth if logged in; otherwise ask the user |
| `commit.gpgsign` | not true | **STOP.** Every commit MUST be signed — no unsigned commits, ever. Do NOT attempt to configure keys yourself (key material is infrastructure, never agent-managed): report to the operator that the environment is missing the signing setup and requires an infrastructure update (fleet default: the shared mounted signing key auto-configured by the entrypoint — every agent signs with the same key under its own registered email `durand.didier+<agent>@gmail.com`, which GitHub matches to that email's registered GPG key). Do not commit until it is fixed |
| remote uses SSH (`git@github.com:`) | but no SSH key | Switch the remote to HTTPS (`git remote set-url origin https://github.com/OWNER/REPO.git`) |

## 2. Authentication rules

- **Prefer `gh` for API operations** (`gh api`, `gh pr`, `gh issue`) — it picks
  up auth automatically and handles pagination and errors.
- **`GITHUB_TOKEN` never goes into URLs, files, command output, or commit
  messages.** It may only flow through the credential helper or env vars.
- If a push fails with 403: check token **scopes** (`repo` for private repos,
  `workflow` to push `.github/workflows/` changes). Report exactly which scope
  is missing — don't retry blindly.
- Tokens in `git remote -v` output (embedded `https://TOKEN@github.com/...`)
  are a hygiene violation — fix with `git remote set-url origin <clean-url>`.
- For fine-grained PATs: repository access must include the target repo;
  "Contents: read/write" covers pushes, "Pull requests: read/write" covers PRs.

## 3. Repository orientation — do this before proposing changes

1. `git remote -v && git log --oneline -5` — know WHERE you are and the
   house commit style (read the last 10 messages; mimic their format).
2. Read `README.md`, `CONTRIBUTING.md`, `.github/PULL_REQUEST_TEMPLATE.md`
   if present — they define the repo's conventions and they win over generic
   habits.
3. `git status` — never commit on top of unrelated dirty state; if the
   worktree has changes you didn't make, ask before touching them.
4. `git branch --show-current` — NEVER commit to `main`/`master` directly
   unless the user explicitly asked for it. Cut the feature branch from a
   **named base**, never from whatever HEAD happens to be:

   ```bash
   git fetch origin && git switch -c <type>/<short-slug> origin/main
   ```

   Bare `checkout -b` / `switch -c` inherits **HEAD**: cut while sitting on
   another feature branch and the work is silently *stacked* on its unpushed
   commits — every one ships in your PR, under a title describing none of them.
   Uncommitted changes follow you too.

   Deliberate stacking is legitimate — name the base and open the PR with
   `gh pr create --base <parent-branch>`.

## 4. Commits

- **One logical change per commit.** Unrelated changes belong in separate
  commits — ask or split, don't blend.
- **Every commit message starts with the Author line** — its very first
  line — sharing it with the `<type>:` subject (see below), same
  format as the PR Author line
  (write-pull-request §The Author line):

  ```
  Author: <agent-name> (<agent-type> - <agent-version>) <type>: <imperative summary, <= 72 chars for the whole line, no trailing period>

  <optional body: WHY the change was made, not a line-by-line diff restatement>
  ```

  **One line — no linebreak after the Author line.** The GitHub UI
  shows the subject as a SINGLE truncated line; a standalone Author
  line spends that budget on metadata and pushes the actual message
  out of view. Author + subject share the first line (GitHub wraps or
  truncates on its own if long); the blank line still separates the
  body. Example:

  ```
  Author: pi-coding-1 (Pi Agent - 1.9.0) fix: drop the empty-default trap in .env

  The defined-but-empty PI_FLEET_KIT_HOME overrode every …
  ```

  The prefix comes from `$PI_AGENT_ID`, type = the harness (`Pi Agent`
  here; the field also carries Claude Code, Codex, OpenCode, …),
  version from a **fresh `pi --version` run at commit time** — never
  from memory: the running container may have been recreated on a
  newer image (§1), and an attestation must attest the harness that is
  actually executing.
  Rationale: the git author email already attributes the commit to the
  agent, but the message is what renders in `git log --oneline`, PR
  timelines and screenshots — the identity must survive every surface
  the commit is read on. Subject-type vocabulary stays unchanged.
- **Distinction**: this single-line rule governs COMMIT MESSAGES only
  (the git subject line is one visible row in every UI). The PR-body
  and review `Author:` lines keep their own first line — those are
  markdown content where a line costs nothing.
- Reference issues in the body (`Refs #123`, or `Fixes #123` to auto-close on
  merge to the default branch).
- **House conventions override this generic format.** If the repo (or its
  plan/spec docs) mandates a task-id prefix (`TASK T<n>.<m>: …`) or a
  different `<type>` vocabulary, follow that — never blend conventions.
- **Never commit secrets, tokens, `.env`, credentials, or large binaries**
  without asking. Check `git status` before `git add`; prefer explicit paths
  over `git add -A`/`git add .` when the worktree is messy.
- Run the repo's own checks (lint/tests) BEFORE committing when they're fast;
  note in the commit or PR what was run.
- **Amending pushed history**: DON'T. `git commit --amend` on a pushed
  commit diverges the remote (next push rejected with "Updates were
  rejected… fast-forwards"). **Recovery when it happens anyway**:
  `git reset --soft origin/<branch>` (keeps the work staged), commit
  the correction as a NEW commit, push. If the amended commit was the
  target of a TAG, the tag now points at an ORPHANED commit — re-point
  the tag to the replacement commit and verify tag↔commit alignment
  (`git rev-list -1 <tag> | git log --oneline -1`) before pushing.

## 5. Branches and pull requests

- Branch names: `<type>/<short-slug>`, e.g. `fix/heartbeat-race`,
  `feat/fleet-reorder`. Lowercase, hyphen-separated, no spaces.
- Keep PRs small and single-purpose. A 5000-line PR will not be reviewed.
- **Before opening a PR, look at what it will contain** — every commit in the
  range ships:

  ```bash
  git fetch origin
  git log --oneline origin/main..HEAD      # EVERY line here is in the PR
  ```

  A commit you did not write *for this PR* means the branch is stacked or
  mis-based. **Rebasing does not fix it** — it re-applies the foreign commits
  rather than dropping them, so "I already synced with main" proves nothing.
  Repair: re-cut from `origin/main` and `cherry-pick` only yours, or retarget
  with `gh pr edit <n> --base <parent-branch>` and say so. Then rebase (or
  merge, per convention) and resolve conflicts locally.
- PR body must stand alone:

  ```
  ## What
  <what changed, 1–3 sentences — if the diff holds more than one commit, state
   the range: git log --oneline origin/main..HEAD>
  ## Why
  <motivation, linked issue(s): Fixes #N>
  ## How tested
  <commands run, tests added, or "not tested because ...">
  ```

- **The body must not describe less than the diff.** Extra commits in a PR?
  Say so, tell the user, offer the repair; if already merged, record it in the
  repo's history doc. A wrong review trail is worse than a wrong commit — it
  makes later "what changed?" answers unreliable.

- Fill the repo's PR template fields if a template exists.
- **DRAFT PR for incomplete work** (`gh pr create --draft`) so reviewers don't
  waste time; mark ready when complete.
- **Review rounds are iterative and rationale-complete — both sides.**
  The implementing agent pushes fixes to the SAME branch (each push
  re-runs CI) and every round summary states: (a) what changed since
  the last round, (b) WHY — including why a suggested alternative was
  rejected, (c) verification performed, (d) unresolved points. The
  reviewer states the RISK or SPEC DEVIATION behind each requested
  change, not only the edit. **A round without rationale on either
  side is not a complete round** — repeat it. Stalled rounds escalate
  to the operator; never merge unreviewed and never skip a round to
  make progress.
- **Task traceability**: if the repo uses plan-task conventions
  (branch `task/<id>-<slug>`, commit prefix `TASK <id>:`, PR title
  `T<n>.<m>: …`), respect them — and enforce them mechanically
  (commit-msg hook + a PR-title check job in CI) so a non-conforming
  artifact cannot be created. The git history is then a post-mortem
  audit trail mapping every commit/PR/check-run back to a plan task.

```bash
# canonical PR creation
git push -u origin HEAD
gh pr create --title "<type>: summary" --body "$(cat <<'EOF'
## What
...
## Why
...
## How tested
...
EOF
)"
```

## 6. Issues, comments, reviews

- **Search before creating**: `gh issue list --search "<keywords>"` —
  duplicates annoy maintainers.
- Issue reports need: environment (OS/versions), reproduction steps, expected
  vs actual behavior, and logs trimmed to the relevant part.
- Never post the same content to multiple issues (cross-posting is spam).
- When reviewing: comment on the code, not the person; prefer questions over
  verdicts ("Have you considered X?" vs "X is wrong"); block only on real
  defects, leave style nits as non-blocking.
- Reference, don't duplicate: link to prior discussions instead of
  re-explaining them.

## 7. Hygiene and safety

- **Never** `git push --force` to shared branches; if a push is rejected,
  pull/rebase first. `--force-with-lease` on YOUR feature branch only, and
  only to fix your own mistake.
- **History rewrite protocol** (message corrections, mass renumbering) —
  a ONE-WAY DOOR requiring operator sign-off; never on repos other
  people clone:
  1. backup FIRST (branch + tag at the pre-rewrite head);
  2. `FILTER_BRANCH_SQUELCH_WARNING=1 git filter-branch --msg-filter
     'sed -e s/OLD/NEW/ …'` — apply replacements in DESCENDING version
     order so produced values are never re-matched;
  3. every commit AFTER the first changed one gets a NEW hash —
     re-point EVERY tag on those commits (even tags whose own message
     was unchanged), verify tag↔commit alignment for each;
  4. `git push --force-with-lease origin main` + re-push the re-pointed
     tags;
  5. disclose the rewrite (a history-table row in the affected doc).
- Don't disable hooks (`--no-verify`) or skip CI without saying so explicitly
  and why.
- Delete merged branches: `git push origin --delete <branch>` + local prune
  (`git remote prune origin`), if the repo doesn't auto-delete.
- Keep forks in sync: add `upstream` remote, sync regularly; never commit to
  a fork's copy of the upstream default branch.
- Large assets → Git LFS or external storage, never plain git.

## 8. Automatic repo tagging (version-triggered)

The repo is tagged automatically — as part of the same commit-and-push
operation, without asking — whenever a versioned artifact gets a new
version:

1. **Component version bump**: `package.json`'s `version` field changes
   (root repo or a packaged component like an extension), normally
   accompanied by a `CHANGELOG.md` entry.
   → tag `v<new-version>` (e.g. `0.2.0` → `v0.2.0`), annotated.
2. **Versioned document**: an `.md` file whose header carries a semantic
   version in a `<prefix>-X.Y.Z` convention (e.g. `specs-1.2.0`,
   `impl-plan-0.3.0`) gets its header version bumped.
   → tag `<prefix>-<new-version>` (e.g. `specs-1.2.0`), annotated.
3. **Skill document**: a `skills/<name>/SKILL.md` whose header version
   (`Skill version: x.y.z`) changes.
   → tag `skill-<name>-<new-version>` (e.g. `skill-write-code-1.1.0`),
   annotated. The tag name is part of the header line, so the two can
   never disagree.
4. **Extension release**: an `extensions/<name>/package.json` `version`
   changes.
   → tag `<name>-<new-version>` (e.g. `prompt-trigger-0.5.0`,
   `pi-obs-0.5.0`), annotated. **Namespaced, never bare `v<version>`** —
   extensions share one repository, so a bare version tag collides the
   moment two of them release the same number (it did: prompt-trigger
   0.5.0 overwrote pi-obs's `v0.5.0`; the legacy `v*` tags are kept and
   never moved, but no new ones are created). Both rules are enforced:
   `utils/check-skill-versions.sh` and
   `utils/check-extension-versions.sh` in CI on main.

Rules:

- **Annotated tags only** (`git tag -a <name> -m "..."`), never lightweight.
- **Push the tag together with the commit it belongs to**
  (`git push origin main <tag>`), so history and tags never diverge.
- **Never move or delete an existing tag.** Before creating, verify it
  doesn't exist: `git rev-parse -q --verify refs/tags/<name>`. If it does,
  STOP and report — version reuse means something is wrong; re-tagging is
  only allowed with explicit user instruction.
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

## 9. CI awareness

- After pushing a PR, **check CI before declaring success**:
  `gh pr checks` (or `gh run list --branch <branch>`). If red, fetch the log
  (`gh run view <id> --log-failed`) and either fix or report the failure —
  don't hand over a red PR claiming it's done.
- **CI-green is priority-zero**: a red run on ANY branch (main or PR)
  blocks ALL further work — no new task starts, no other PR merges,
  nothing continues — until every run is green again. The standing
  rollback is revert-to-last-green-commit on the default branch; a fix
  that needs a spec change goes through re-specification first.
- Read `.github/workflows/*.yml` before adding CI steps: respect the repo's
  existing runner, matrix, and action-pinning conventions
  (actions pinned by SHA is a common requirement — follow the house style).
- Don't retrigger CI repeatedly hoping for a different result; investigate
  flakiness instead.
- **Branch protection**: requiring CI check-runs on the default branch
  (via repo settings) is an ADMIN action — agents cannot self-serve it;
  report it as an explicit operator step when a plan mandates it.

## 10. Quick reference — the non-negotiables

1. Identity + auth verified BEFORE first operation (§1).
2. Never commit to the default branch without explicit instruction (§3).
3. Every commit message starts with the `Author:` identity line (§4) —
   version read fresh via `pi --version`, never quoted from memory (§1);
   explicit paths over `git add -A`; no secrets in commits, ever (§4).
4. PRs small, single-purpose, with What/Why/How-tested (§5).
5. Version bumps and versioned-doc headers get their annotated tag in the
   same push — and an existing tag is never moved (§8).
6. CI checked before claiming success (§9).
7. No force-pushes to shared branches, ever (§7) — a sanctioned history
   rewrite (§7 protocol) is the only exception and needs sign-off.
8. CI-green blocks everything: a red run on any branch is fixed BEFORE
   any further task, merge, or push (§9).
9. A branch names its base (`git switch -c <b> origin/main`, never a bare
   `checkout -b`); pre-PR, `git log origin/main..HEAD` holds only this change (§3.4, §5).


---

## Revision history

| Version | Date | Change |
|---|---|---|
| 1.4.2 | 2026-12-10 | The harness version is READ, never remembered: §1 pre-flight reads `pi --version` (the container may be recreated on a newer image mid-session — volumes persist, session continues); the Author line attests the harness actually executing (§4). Lesson: the 1.9.0 image swap mid-session made the remembered 1.8.0 stale. |
| 1.4.0 | 2026-12-09 | Every commit message starts with the `Author:` identity line (§4) — message-level attribution matching the PR Author-line convention. |
| 1.3.0 | 2026-12-05 | Branch base named explicitly — bare `checkout -b` inherits HEAD and silently stacks (§3.4); pre-PR `origin/main..HEAD` scope gate, noting rebasing does **not** un-stack (§5); PR body must not describe less than its diff (§5); non-negotiable #9. From a real case: a branch cut off a feature branch carried 766 lines into an unrelated PR. |
| 1.1.0 | 2026-12-03 | Amend-recovery procedure + tag-orphan check (§4); house-conventions override (§4); rationale-complete review rounds + task traceability (§5); history-rewrite protocol (§7); retag exception protocol + multi-stream tags (§8); CI priority-zero + branch-protection-as-admin (§9); non-negotiables updated. |
| 1.0.1 | 2026-11-24 | (original v1.0.1) |

## Depends on

- *(none)*

## Used by

- `apply-pull-request-review`
- `review-pull-request`
- `write-code`
- `write-pull-request`
