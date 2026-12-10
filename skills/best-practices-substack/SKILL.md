---
name: best-practices-substack
description: >
  Proven recipes for publishing and maintaining Substack articles from an
  agent console: authentication with session cookies, the draft-first
  workflow, frontmatter conventions, in-place updates of published posts,
  fixing internal links for Substack, X teasers with images (OAuth 2.0
  refresh chain), and LinkedIn Unicode formatting. Use when creating,
  editing, republishing, or cross-posting Substack content.
---

# Best practices — Substack publishing from an agent console

Skill version: 1.4.3
Author: Didier Durand
Date: 2026-12-08

All paths assume the repository root
contains `tools/substack/`, `tools/x-twitter/`, and `tools/linkedin/` (run
commands from the repo root). Security rules first — they win over every
recipe below.

## 0. Security invariants (never violate)

- Never paste tokens, session cookies, or API keys into chat or tracked
  files. Inject credentials as environment variables of the console.
- Substack session cookies grant **broad account access** — far broader than
  a scoped OAuth token. Every Substack network operation requires an explicit
  `--allow-unofficial` opt-in; the unofficial client is not endorsed by
  Substack and can change without notice.
- X/LinkedIn publishing requires the user's explicit go-ahead before any
  irreversible action (`--publish`, delete, re-post). Publication and deletion
  are **not idempotent** — never auto-retry.

## 1. Environment setup (the sandbox wipes it)

- The console has no system Python and no root. Install a standalone build:
  `python-build-standalone` release from `astral-sh/python-build-standalone`,
  aarch64 variant, into `~/.local/`, symlinked as `~/.local/bin/python3`.
  **The sandbox resets periodically** — if `python3` disappears, reinstall
  the same way before anything else.
- The Substack tool (`tools/substack/`) requires **Python 3.12+** (nested
  quotes in f-strings fail on 3.11). Its venv is `tools/substack/.venv`
  (pinned `python-substack==0.10.0`); recreate with
  `python3 -m venv tools/substack/.venv && .venv/bin/python -m pip install
  -r tools/substack/requirements.txt` when the sandbox wipes it.
- Run tools via their wrappers (`substack.sh`, `x_actions.sh`,
  `linkedin.sh`) with `~/.local/bin` on PATH; wrappers select the right
  interpreter. Relative paths resolve from the **current working
  directory**, not the script directory — use absolute paths when the shell
  starts in `/workspace`.

## 2. Substack authentication (headless console)

- Sign-in browser flows cannot run in the console. Obtain the session-cookie
  header in the user's browser (DevTools → Network → authenticated request →
  copy the full `cookie:` header) and inject it as `SUBSTACK_COOKIES`
  together with `SUBSTACK_PUBLICATION=https://NAME.substack.com`.
- Cookies expire on Substack's schedule. When commands fail with auth
  errors, ask for a fresh header — do not retry.
- Verify identity before writes: `substack.sh whoami --publication …
  --allow-unofficial` returns the numeric account ID and confirms the
  publication. Store that ID for `--confirm-user`.

## 3. Draft-first workflow (the golden path)

1. Write the article `.md` in a **dated directory** per article
   (`articles/YYYY-MM-DD-slug/`), image referenced by relative path.
2. **Preview offline first** — always, even for tiny edits:
   `substack.sh post FILE` (no network, validates front matter, title,
   subtitle, tags, local images).
3. Create the draft:
   `substack.sh post FILE.md --publication https://PUB.substack.com
   --allow-unofficial --confirm-user ID --confirm-publication SLUG
   --create-draft` → prints draft ID + editor URL.
4. The user reviews in the browser editor (formatting, byline, audience,
   cover). Publication is a separate explicit step:
   `substack.sh publish DRAFT_ID … --publish` (web-only).
   **Add `--send-email` only when the user explicitly wants subscribers
   emailed** — it is irreversible.
5. Local image references are uploaded and rewritten automatically at draft
   creation; the repo keeps local paths.
6. **Purge AI-provenance metadata from images BEFORE upload** (lesson:
   2026-12-10, frontier-intelligence-advantage). AI-generated illustrations
   (e.g. OpenAI gpt-image) embed a C2PA Content Credentials manifest
   (`caBX`/JUMBF chunk, IPTC `trainedAlgorithmicMedia` source type). The
   manifest rides along wherever the file goes: when the same PNG is later
   attached to an X post, X detects it at upload and applies a locked
   "Made with AI" media label. **The tools do this natively by default**
   (2026-12-10): shared `tools/provenance.py` strips PNG `caBX` and JPEG
   APP11/JUMBF from the uploaded copy — `substack.sh post` at image
   upload, `x_actions.py post --image` at attach — with a printed note;
   `--keep-provenance` opts out; pixels stay byte-identical; malformed
   files are refused and unhandled formats pass through with a warning.
   The repo file itself is never modified by the tools — for a repo-level
   purge (as when the metadata is already committed), strip in place:
   drop the `caBX` chunk and verify no residual signals (`c2pa`, `jumb`,
   `caBX`, `trainedAlgorithmicMedia`) remain in the bytes. Note the
   trade-off honestly when asked: the metadata is a true provenance
   statement; purging it removes a transparency signal, so surface that
   to the user rather than doing it silently.

## 4. Frontmatter conventions (tool contract)

- **Closed set — the ONLY frontmatter keys that may exist are these
  seven, and every article `.md` carries ALL of them**:
  - `subtitle:` — quoted, single line (reaches Substack). Example:
    `"The real news in the abc proof announcement isn't the math — it's
    that frontier intelligence now lives behind one company's door."`
  - `tags:` — a **single comma-separated line** (a YAML list raises an
    error; reaches Substack). Example: `AI governance, frontier AI,
    internal deployment, AI safety, mathematics, GenAI`
  - `word-count:` — body word count: strip front matter, image lines, URLs,
    and markdown markers, count the remaining prose (the abc example:
    `2258`)
  - `reading-time:` — word-count ÷ ~225 words/minute, rounded to the
    nearest minute + `min` (example: `11 min`)
  - `version:` — semver of the article text; bump the minor version on
    substantive revisions (new research, numbers, sections) and the patch
    version on copy edits
  - `author:` — the human author's name (the byline, `Didier Durand`)
  - `date:` — ISO `YYYY-MM-DD` of the current version
- **Unknown keys are a hard error** — the set is closed, nothing is
  filtered silently anymore: a front matter line with a key outside the
  seven fails the draft run. In particular `sources:` front matter is
  GONE: the citation record lives in the article's Sources SECTION
  (two-level linking, §7) — not in front matter.
- **Metadata is part of the edit**: whenever the prose changes materially,
  refresh `word-count` / `reading-time`, move `date` to the edit date, and
  bump `version`. Stale metadata on a changed article is a hygiene violation
  of the same class as factual drift (§11).
- Reference implementation with the full field set:
  `articles/drafts/article-standard-stacks-better-ai-results.md` in
  `github.com/didier-durand/articles-posts` (version 1.0.0) — update it
  or the tool to the closed seven-key set before reuse.

## 5. Regenerating a draft after edits (avoid the classic mistakes)

- The Substack tool has **no update-draft command**. The pattern is:
  create a new draft from the edited file, then delete the old one with
  `clean --delete-all-drafts --confirm-count N --keep NEW_ID`.
- **Always pass the NEW draft ID to `--keep`.** Passing the old ID deletes
  the fresh draft (this happened). Before deleting, list with
  `clean … --allow-unofficial` (no flags) to see the actual draft IDs and
  set `--confirm-count` to the exact number — its guard refuses mismatches
  and protects against double deletions.
- An old draft may already have been deleted by the user in the dashboard:
  `clean` reports 0 cleanable drafts and the guard refuses — trust it, do
  not force.

## 6. Updating a PUBLISHED article in place (no duplicate post)

Never regenerate a published article as a new draft — that duplicates the
post and re-emails nothing. Update the existing post ID directly:

1. Fetch the draft: `api.get_draft(POST_ID)`. `draft_body` is a JSON string.
2. Edit the ProseMirror JSON **surgically** (recursive walk over
   `content` lists/dicts) — do **not** round-trip the body through
   markdown (`export_draft_to_markdown` + `update_draft_from_markdown`
   flags dozens of paragraphs as unsupported and mangles formatting).
3. Save with `api.put_draft(POST_ID, draft_body=json.dumps(body),
   title=…, subtitle=…)` — note the client signature: `put_draft(id,
   **fields)`; passing a dict as positional argument sends garbage.
4. Propagate: the live page keeps serving the **CDN-cached old version**
   after `put_draft` alone. Finish with
   `api.prepublish_draft(POST_ID)` +
   `api.publish_draft(POST_ID, send=False, share_automatically=False)`
   (`send=True` re-emails subscribers — never). Verify the fresh render
   with a cache-busting query (`?cb=<random>`).
5. Keep a backup of the fetched draft JSON in `/tmp` before editing.

## 7. Document-internal links die on Substack

Substack's editor strips raw-HTML anchor targets (`<a id="…"></a>`), so
`[x](#anchor)` citations become dead links. The tool now **rewrites them
automatically** at draft creation: for every `(#anchor)` link it finds the
`<a id="anchor">` source line and substitutes that line's URL, keeping the
repository `.md` anchored (correct on GitHub).

- This needs correct URL extraction: source lines may contain their URL as
  a markdown link `[url](url)` — take the first clean URL only
  (`https://[^\s\]]+`). A greedy `\S+` swallows the `](second-url` and
  produces `…%5D(https://…` 404s (this bug shipped once).
- Citation format that renders as `[1]` on GitHub **and** Substack:
  `[\[1\]](#anchor)` — escaped-bracket link text; plain regexes cannot
  cross the escaped `]`, use `(?:\\.|[^\\\]])*` style patterns.
- Numbered Sources section: prefix each line with
  `<a id="anchor"></a>[n] ` and hyperlink its URL (`[url](url)`).
- Verify with `markdown_it` (the exact parser the Substack tool uses):
  assert `href="#anchor"` renders with text `[1]`.
- npm-package names are not GitHub repos: `@earendil-works/pi-coding-agent`
  lives at `github.com/earendil-works/pi`. Verify every source URL with a
  HEAD/GET probe before publishing (403 on shields.io and 405 on Hacker
  News are HEAD-method quirks — fine via GET; a real 404 is not).

### Two-level hyperlinking (content → Sources → external)

Citations are two-level, and the structure must survive the push to
Substack:

1. **Level 1 — body → Sources**: every inline citation in the article
   body hyperlinks to its **Sources entry** (`[\[n\]](#anchor)`), never
   directly to the external URL. The reader always lands on the source
   list first, where the source is contextualized.
2. **Level 2 — Sources → external**: each Sources entry carries, after
   the anchor and number, a **2-sentence summary** of the external
   content (what it is and what it claims — the author's own words,
   written from the source, no invented claims), followed by the link
   to the external content itself:

   ```markdown
   <a id="s1"></a>[1] The Freehand paper audits eight agent harnesses
   and reports that a bash-only harness outperforms all of them on
   frontier models at half the cost. Its authors are a Microsoft
   Research collaboration, and the audit is not vendor-neutral.
   — [https://arxiv.org/abs/…](https://arxiv.org/abs/…)
   ```

3. **Preserved when pushing**: the Substack draft must keep the Sources
   section verbatim — every entry as summary + link together, never
   collapsed to a bare URL list — and keep inline citations live. A source
   entry that is a bare URL without its 2-sentence summary, or an
   inline citation that is not a link, is a structure violation — fix
   the draft before pushing.

### The verified in-page hop pattern (Source-n headings)

The tool's default anchor rewrite sends citations straight to the external
URL, which loses Level 1 (the reader never sees the Sources list). The
two-level structure IS achievable on Substack — verified end-to-end on a
live post (2026-12-10, 39/39 citations hopping in-page, 24/24 entry anchors
rendered):

- Substack auto-assigns every heading an anchor `id="§" + slug` (lowercase,
  punctuation stripped, spaces → dashes). Verified against live posts:
  `## Sources` → `§sources`. Headings made of plain words + digits
  (`Source 1`, `Source 24`) therefore predictably anchor to `§source-1`,
  `§source-24`.
- **Pattern**: turn each Sources entry into a `### Source n` heading with
  the entry (title, summary, external link) as the paragraph below it, and
  rewire every inline citation link to `href="#§source-n"`. The repo `.md`
  stays GitHub-anchored (`<a id>` + `(#anchor)`) — the transformation is
  draft-side only (in draft_body ProseMirror JSON, citation links are link
  MARKS on text nodes, not standalone link nodes).
- The articles-posts tool implements this pattern **natively by default**
  (2026-12-10): `substack.sh post FILE` applies the transform at the
  markdown level (citations → `#§source-n`, entries → `### Source n`
  headings), falls back to external URLs for unnumbered entries, restores
  the raw § glyph after creation (markdown_it percent-encodes it), and
  warns when citations would stay dead. `--flat-citations` restores the
  legacy direct-external rewrite. Draft surgery (below) remains the
  fallback for drafts created before the change: fetch `draft_body`,
  rewrite the marks, insert the heading nodes, `put_draft(id, **fields)`
  (dict-as-positional sends garbage — see §6), back up the fetched JSON
  to `/tmp` first.
- Regex lesson (bug shipped once, caught by offline preview 2026-12-10):
  the anchor-rewrite pattern `[^\\]\\]` matched single-digit citations but
  FAILED on two-digit ones (`[10]`+ stayed dead `#anchor` links — 21 of 39
  rewritten). The correct character class is `[^\\\]]` per the pattern
  above. **Always assert `rewritten count == total citation count`** after
  the rewrite; per-number success is not implied by single-number success.
- Drafts have **no API render endpoint**: `prepublish_draft` returns only
  `{errors, suggestions}` (clean = format accepted, nothing more), and the
  editor page embeds the same JSON, not rendered HTML. The heading-anchor
  prediction and `#§…` href survival can therefore only be fully verified
  on the LIVE page after publishing (next §10 recipe). Ask the user to
  click a citation in the editor for a zero-risk pre-publish check, or
  verify immediately after publish and repair in place if needed.

## 8. X teasers (text + image)

- OAuth 2.0 user token with `tweet.read tweet.write users.read` is enough
  for text; **attaching images requires `media.write`**, granted only at
  consent time — refreshing a token **cannot add scopes**. Re-authorize
  with the full scope set:
  `--scope "tweet.read tweet.write users.read media.write offline.access"`.
- Tokens live ~2 hours. The refresh token is **single-use**: every
  successful refresh rotates it. The tool persists the rotated token to
  `~/.zshrc` — renew browser-free by sourcing that file and running
  `x_oauth_login.py --client-id "$X_CLIENT_ID" --client-secret
  "$X_CLIENT_SECRET" --refresh`, all inside the same shell invocation that
  then posts (env vars do not survive across console shells).
- If one token of the pair is stale and the other valid, refresh fixes it;
  if both are stale, ask the user for a fresh browser sign-in. After a
  sign-in, inject the **pair** (access + refresh) together.
- Post with image: `x_actions.sh post FILE.txt --image IMG.png --publish
  --confirm-user ID` — images upload one-shot via `POST /2/media/upload`
  (requires `media.write`); text-only posts need only `tweet.write`.
- X has **no edit API**: to change a published post (e.g. swap its image),
  delete + repost (`delete ID --publish --confirm-user ID`, then `post …
  --publish`). Keep the same teaser text and only swap the image.
- Preview the weighted length first (URL counts 23, emoji 2; limit 280).
- One funnel per article: X post → Substack article → GitHub repo. Use the
  **same image** in the article and its X post.

## 9. LinkedIn teasers (Unicode rendering)

> **LinkedIn-specific authority moved to `best-practices-linkedin`** —
> teaser anatomy, the markdown-source/Unicode contract, the full
> round-trip verification recipe, and publish guardrails live there.
> This section retains the converter mechanics notes.

- LinkedIn strips markdown. `linkedin.py post FILE --convert` renders the
  teaser's `**bold**`, `*italic*`, and `[label](url)` as Unicode
  Mathematical Sans-Serif glyphs that LinkedIn displays styled:
  bold = caps `0x1D5D4`/smalls `0x1D5EE` (+ digits `0x1D7EC`),
  italic = caps `0x1D608`/smalls `0x1D622`,
  bold-italic = caps `0x1D63C`/smalls `0x1D656`.
- Build glyph tables from `unicodedata.lookup` anchors, **never** from
  memory — the base offsets are surprising (e.g. `0x1D5D0` is *Small W*).
- The parser is nesting-aware (`**a *b* c**` renders the inner run as
  Bold-Italic); style functions must skip non-alpha characters (a styled
  space decodes as a wrong glyph) and preserve case (lookup by the actual
  character, not its lowercased form).
- `--convert` and `--markdown` are mutually exclusive; `--markdown` strips
  formatting entirely (and now also handles single-asterisk italics).
- Verify with a **round-trip decode test**: every glyph name decoded back
  to text must equal the source string.
- The client refuses to post while the teaser still contains a
  "[article link]" placeholder — replace it with the real URL first.

## 10. Verification recipes (do not skip)

- Substack draft: re-fetch the draft JSON and count patterns — e.g.
  no `%5D`, image srcs present, and for two-level drafts: citation link
  marks with `href="#§source-n"` == total citation count, one `Source n`
  heading per entry, one external link per entry. Assertions beat
  eyeballing. (`"href": "#"` count == 0 is the assertion for LEGACY
  raw-anchor fixes only — a two-level draft must keep its `#§…` hrefs.)
- Live page: `curl -s "https://PUB/p/SLUG?cb=$RANDOM"` (cache-buster).
  For legacy raw-anchor fixes `href="#` must count 0; for two-level
  drafts assert instead: `href="#§source-n"` count == citation count,
  `id="§source-n"` rendered for every entry, ZERO `<a href="https?://…">[n]</a>`
  (citations gone straight-external = regression), and every Source block
  carries ≥1 external link. Substack wraps each heading with its own
  permalink (`https://PUB/i/<post_id>/source-n`) — that self-link is
  expected noise, not an error. CDN-cached old versions are common for a
  while after updates.
- Every external link: probe with HEAD/GET and accept 200/301/302/403/405
  (403/405 on shields.io and Hacker News are method quirks, not failures);
  anything else is a broken link to fix before publishing.
- X/LinkedIn previews are offline by default — run them before any publish.

## 11. Housekeeping and hygiene

- Commit teaser source files (`.md`) alongside the article; commit
  generated plain-text variants (`.txt`) too — they are the paste-ready
  artifacts.
- Delete superseded drafts; the tool's `--confirm-count` guard is the
  safety net — never bypass it with `--force`-style flags.
- Fix factual drift the moment it is spotted (wrong metric names, stale
  counts, dead URLs): the repo file and the live article must be updated
  in the same session, using the in-place recipe (§6) for published ones.
- Keep one directory per article with its own images and teasers; dated
  directory names; swap the hero embed in the `.md` when the live article
  changes its illustration.

## Depends on

- `best-practices-publishing`
- `prompt-agent`

## Used by

- *(none)*
