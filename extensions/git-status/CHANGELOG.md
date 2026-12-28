# Changelog

## [0.4.2] - 2026-12-28 — a stale context suspends the footer, it does not kill pi

Reported by the operator as an agent exit:

```
pi exiting due to uncaughtException:
Error: This extension ctx is stale after session replacement or reload.
  at refreshSingle (git-status.ts:171:21)  ← ctx.ui
  at async refresh (git-status.ts:104:27)
  at async throttled (git-status.ts:436:5)
```

`/new` replaced the session; the 3-second poller still held the **old** ctx and refreshed the footer
through it, and Pi makes a replaced context THROW. A cosmetic widget took the agent down.

Now `refresh` never throws on staleness: it marks the footer suspended, **stops the poller**, counts the
skip, and resumes at the next `session_start` (which carries a live ctx). The count is reported by
`/git-status` rather than swallowed — a silent catch hides real bugs just as well as it hides this one —
and a NON-stale error still propagates, so genuine defects stay visible.

Tests 59 → 62: refresh survives a stale ctx · the skip is reported · a real error still rejects.

## [0.4.1] - 2026-12-28 — the qualifier reaches the multi-repo footer too

0.4.0 printed the fetch age only in the **rich** footer, which renders when exactly one repo is tracked.
Agents usually have two or more (the workspace plus nested clones), and there the line is compact — so
pi-developer-2's 46-vs-136 staleness would have been invisible in the common case while being visible in
the rare one. The qualifier now rides the count itself:

```
api: ⎇ main ↑2 ●1 │ docs: ⎇ main ↓46·2d ✓
```

Words do not fit in that line, so the age is a suffix; the meaning is identical, and README says so.
Tests 57 → 59: a stale ref in multi-repo mode is labelled, a fresh one is not.

## [0.4.0] - 2026-12-28 — a behind count says how old its measurement is

Reported by the operator as a contradiction — "pentest-lab: ⎇ main ↓ c:46 ✓clean" — which it was not:
`c:` counts **commits**, not changes, so "46 behind and clean" is a checkout nobody updated. But the
number itself was misleading in a way we could fix, and pi-developer-2's measurement proved it:

```
git status -sb | head -1     ## main...origin/main [behind 46]
git fetch --all --prune
git status -sb | head -1     ## main...origin/main [behind 136]
```

**46 shown, 136 real.** The footer derived its count from an upstream ref nobody had refreshed since
two days earlier, and `✓clean` made the stale number look settled. A count from an old ref is a
FLOOR, not a measurement — so the footer now says so:

```
pentest-lab: ⎇ main ↓ c:46 · unfetched 2d ✓clean
```

The age comes from `.git/FETCH_HEAD`'s mtime (one `stat`, no extra git call beyond
`rev-parse --git-path`), it appears only past 6 hours and only when behind > 0, and it is **silent**
when no fetch has ever run — absence of a FETCH_HEAD is not evidence of staleness.

Tests 54 → 57: an aged ref is labelled, a ten-minute-old ref is not, and a repo with no FETCH_HEAD says
nothing. The aged cases create a real file with `utimesSync`, so the age is measured rather than mocked.

## [0.3.0] - 2026-11-29

- New `/git-status` command: the files behind the footer totals. The footer
  shows f:/l: as sums; the command attributes them per file — the dirty
  worktree+index entries (per-file +/- from merged worktree+staged numstat,
  the same diff surfaces the footer totals come from, so section totals
  match the footer) and the ahead range (@{u}..HEAD, the footer
  ↑ c:/f:/l: attributed). Untracked counted in f: but not l: (footer
  parity, stated on the line); binary/unmatched rows show +?/−?; 200-row
  listing cap with "… +N more"; the >500-file guard is respected (no
  diffing). Output via notify (TUI/RPC) or stdout (print/JSON).
- Footer f:/u: split: `f:` now measures TRACKED changes only — the same
  surface `l:` diffs — and untracked files get their own `u:<n>` count
  (appended to the dirty segment only when present; an all-untracked dirty
  state renders as `● u:<n>` alone, no meaningless l:). Untracked noise
  (build output, scratch) no longer inflates the edit signal, never
  triggers diffing and never counts toward the >500-file guard — a repo
  buried in untracked output stays at zero diff cost. The /git-status
  report header uses the same split vocabulary (f:2 u:1 l:+17/−4). A
  finer M/A/D/R split stays a deliberate omission (footer glancability).
- Coverage gate enforced: the unit script now runs Node's threshold flags
  at 95% lines AND branches (the suite sits at 100% lines / 95.9%
  branches / 97.6% funcs across 54 tests — the /git-status command, its
  report builder, and the fallback arms are all covered).

## [0.2.0] - 2026-11-24

Repo discovery: the footer no longer requires /workspace itself to be a
git repository.

- At session start the extension resolves which repo to track: /workspace
  if it is (or is inside) a repo, otherwise the shallowest nested clone
  found by a bounded scan (maxdepth 3, node_modules excluded).
- Discovery is retried while unresolved — a workspace cloned after the
  agent starts is picked up within one poll interval.
- Footer is prefixed with the repo name taken from the origin remote
  (`remote.origin.url` → `my-repo`; directory basename as fallback):
  `my-repo: ⎇ main …` — always identifies which repo the line describes,
  even with several clones in the workspace.
- **Unit tests + coverage CI**: 40 hermetic unit tests (Node built-in test
  runner, scriptable `pi.exec` fakes — no live git/LLM) covering parsing,
  caching, guards and rediscovery; `git-status-unit-tests` workflow runs
  them under c8 and reports coverage in the job summary (100% statements /
  functions, 96.9% branches). Internal functions are now exported for
  testability, plus a `_resetState()` test helper; package metadata gains
  `"type": "module"` and a `test` script.
- **Multiple repos**: when more than one repo is cloned in /workspace,
  the footer renders one compact segment per repo (name, branch,
  ahead/behind counts, dirty file count), separated by `│` — e.g.
  `api: ⎇ main ↑2 ●3 │ web: ⎇ feat/ui ✓`. Line stats are shown only in
  the single-repo mode; up to 5 repos are shown, with `+N more` beyond.
- All git plumbing runs against the discovered root (`git -C`), so the
  footer tracks the right repo regardless of the session cwd.
- Repo disappearing (workspace reset, .git removed) clears the footer and
  triggers re-discovery instead of leaving stale state.

## [0.1.0] - 2026-11-23

First public release.

- Footer status line: branch, ahead/behind vs upstream, dirty file count,
  +/- line stats for the worktree and the ahead range.
- Refreshes after every tool call (bash / edit / write), on agent turn end,
  and at session start; throttled to ~2 refreshes/second.
- Hidden entirely when the workspace is not a git repo.
- Linux/macOS/Windows(Git Bash) compatible: plain `git` plumbing only.
