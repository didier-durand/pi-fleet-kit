---
name: best-practices-linkedin
description: >
  House standards for LinkedIn posts written from an agent console:
  teaser anatomy (hook, arc, CTA), the markdown-source/Unicode-render
  formatting contract, offline verification with round-trip glyph
  decoding, and the publish guardrails of tools/linkedin. Use when
  writing, formatting, validating, or publishing LinkedIn teasers
  and posts.
---

# Best practices — LinkedIn posts

Skill version: 1.2.0 (semver — matches tag skill-best-practices-linkedin-1.2.0)
Author: Didier Durand
Date: 2026-12-10

All paths assume the repository root contains `tools/linkedin/` (run
commands from the repo root). Security rules first — they win over every
recipe below.

## 0. Security invariants (never violate)

- Never paste the `LINKEDIN_ACCESS_TOKEN` into chat, tracked files, or
  command output. It flows through environment variables only.
- **Publishing is irreversible** — never auto-retry, never publish
  without the user's explicit go-ahead: `--publish --confirm-member ID`
  is mandatory, and the offline preview is the default behavior.
- The client refuses to post while the teaser still contains a
  `"[article link]"` placeholder — replace it with the real URL first.
  This guard is a feature: never work around it in the source file
  before the article URL exists.

## 1. Environment

- `tools/linkedin/` is Python standard library only (no venv needed);
  run via the wrapper `tools/linkedin/linkedin.sh` or `python3
  tools/linkedin/linkedin.py` with Python 3.12+.
- `whoami` verifies the authorized member before any write — run it once
  per session before publishing.

## 2. Funnel discipline

- One funnel per article: X post → Substack article → GitHub repo. The
  LinkedIn teaser is written from the **published (or draft-complete)
  article**, never from memory — every factual claim in the teaser must
  already carry a source in the article (see `best-practices-publishing`).
- Commit BOTH teaser artifacts alongside the article in the same
  repository: the plain-markdown source (`.md`) and the paste-ready
  Unicode render (`.txt`) produced by `linkedin.py post FILE.md
  --convert` (regenerate the `.txt` whenever the `.md` changes).
  The `.txt` exists because pasting the raw `.md` into LinkedIn loses
  all formatting — that failure happened in practice (2026-12-10, the
  frontier-intelligence teaser): bold/italic markdown stripped, layout
  mangled. The human posts the `.txt`, never the `.md`; the tool still
  renders Unicode at post time from the `.md` source of truth.

## 3. Teaser anatomy (house structure)

- **Hook (1–2 lines):** a concrete number, a verbatim quote, or a named
  event. No throat-clearing.
- **Body arc (3–6 short paragraphs):** one idea per paragraph, emoji
  anchor at the start of each (🚨🔐💥🐢🏁🔍 — pick per meaning, not
  decoration). Facts copied verbatim from the article — quotes stay
  verbatim, numbers stay exact.
- **Contrast pair:** when the subject has tension (e.g., good-faith
  signals vs. structural pressure), give each side its own paragraph —
  the honesty is the credibility.
- **Bolded takeaway:** exactly one `**bolded**` thesis sentence.
- **CTA question:** one question the reader can answer from experience.
- **Link:** `👉 Read the article: [article link]` (placeholder until the
  article URL exists — see §0).
- **Hashtags:** 5–8, topical, at the end.
- **Length:** aim for ~150–250 words. Punchy beats complete; the article
  carries the depth.

## 4. Formatting contract (markdown source, Unicode only at render time)

- The repository file stays **plain markdown**: `**bold**`, `*italic*`,
  `[label](url)`, emoji as-is. **Never hand-write Unicode glyphs** in
  the source — LinkedIn strips markdown, and the tool renders styling at
  post time via `--convert` (Unicode Mathematical Sans-Serif glyphs).
- Glyph tables are built from `unicodedata.lookup` anchors, **never**
  from memory — the base offsets are surprising (e.g., `0x1D5D0` is
  *Small W*, and plain italics are `MATHEMATICAL SANS-SERIF ITALIC`, not
  `MATHEMATICAL ITALIC`).
- The style functions **skip non-alpha characters** — digits, `$`, `%`,
  quotes, emoji stay ASCII (a styled space decodes as a wrong glyph;
  styled digits decode wrong too). So `$25B` renders as `$25𝗕` — this
  is by design and displays correctly on LinkedIn.
- Case is preserved: look up each character by its actual form, never
  the lowercased one.
- `--convert` and `--markdown` are mutually exclusive; `--markdown`
  strips formatting entirely (it also handles single-asterisk italics).

## 5. Verify before any publish (assertions beat eyeballing)

1. **Offline preview** (default, no network):
   `python3 tools/linkedin/linkedin.py post FILE.md --convert` — with a
   temporary URL substituted for the `[article link]` placeholder in a
   `/tmp` copy if the article is not yet published. Fix the reported
   errors; the placeholder refusal is expected until then.
2. **Round-trip decode test:** decode every glyph in the preview output
   back to ASCII and assert each source line (minus `**`/`*` markers)
   appears verbatim. The decoder must recognize ALL of these name
   prefixes — missing one yields false failures:
   `MATHEMATICAL SANS-SERIF BOLD ITALIC`, `MATHEMATICAL SANS-SERIF BOLD`,
   `MATHEMATICAL SANS-SERIF ITALIC`, `MATHEMATICAL BOLD ITALIC`,
   `MATHEMATICAL ITALIC`, `MATHEMATICAL BOLD` — then map
   `SMALL X → x`, `CAPITAL X → X`, `DIGIT X → digit` (digits come as
   spelled-out names: `DIGIT FIVE` → `5`).
3. **Link probe:** every URL in the post: HEAD/GET, accept
   200/301/302/403/405 (403/405 are method/bot quirks on some sites);
   anything else is a broken link to fix before publishing.
4. Weighted-length awareness: LinkedIn's post limit is 3,000 characters;
   emoji and Unicode glyphs count per code point.
5. **Artifact sync**: after any `.md` edit, regenerate the `.txt` with
   `--convert` and re-run steps 1–2 — a stale `.txt` next to a changed
   source is the paste-ready artifact lying to the human. Verify the
   `.txt` opens with the intended first line rendered (e.g. a bolded
   thesis sentence) before handing it over.

## 6. Publishing

- `python3 tools/linkedin/linkedin.py post FILE.md --convert --publish
  --confirm-member ID` — only after §5 passes and the user has
  explicitly approved publishing.
- LinkedIn has no reliable edit API for published posts: treat the post
  as final. If something must change, delete + repost is the recovery
  path, and it loses reactions — get it right in the preview first.

## 7. Relationship to other skills

- `best-practices-substack` §9 keeps the short cross-post notes (glyph
  offset anchors, round-trip principle) for the whole funnel; this skill
  is the LinkedIn-specific authority.
- `best-practices-publishing` governs the article itself: research
  first, attribute every claim, Sources section with URLs.

## Quick reference

- Token flows by env var only; publish needs `--publish --confirm-member` + explicit user go-ahead.
- Source stays plain markdown; `--convert` renders Unicode at post time; glyphs from `unicodedata.lookup`, never memory; non-alpha stays ASCII; case preserved.
- Verify: offline preview → round-trip decode → link probe → 3,000-char limit.
- Teaser from the sourced article, never memory; one funnel per article; placeholder refusal is a feature.
- No edit API: preview-first, delete+repost loses reactions.

## Depends on

- `best-practices-publishing`

## Used by

- *(none)*
