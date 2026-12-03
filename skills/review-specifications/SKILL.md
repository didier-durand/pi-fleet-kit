---
name: review-specifications
description: >
  Reviewer-side check that a specification matches the house standard
  before it is approved for planning or implementation: required
  sections, requirement quality (verifiable, atomic, implementation-free),
  acceptance criteria, non-goals, external citations, version/tag
  alignment. Severity-tagged findings, read-only on the reviewed document.
  Use when a spec (draft or revision) must be reviewed — yours or a
  peer's — before sign-off.
---

# Specification Review

Skill version: 1.1.2 (semver — matches tag skill-review-specifications-1.1.2)
Author: Didier Durand
Date: 2026-12-03

## Hard constraints — never violated

- **Do not modify the spec under review.** No edits, no commits, no
  rewrites "while you're in there". The creator applies changes; you
  report findings.
- **Stay read-only** on the document and its repo: `cat`, `git log`,
  `git diff`, `git tag -l` — nothing that mutates state. **Posting a
  review on the spec-revision PR is the dialog channel, not a
  modification** — what remains forbidden in every case: merging,
  closing/reopening, editing the PR body or title, and any commit/push.
- **Judge against exactly the house standard** — the write-specifications
  skill (`/repo-skills/write-specifications/SKILL.md`) is the normative
  reference. Do not require anything beyond it: no style preferences, no
  length demands, no template sections the standard doesn't define.
- If a fix seems obvious and small, the temptation to "just do it" is
  exactly what this skill forbids — write it down as a finding instead.

## What the spec must satisfy

The standard is the write-specifications skill. The checklist, section by
section (every one of these is checkable in one pass):

1. **The nine required sections, in order**: problem statement, scope
   (In scope + Non-goals), functional requirements (`REQ-1`, `REQ-2`, …),
   constraints & assumptions, acceptance criteria, open questions,
   glossary, external references, document header (version / author /
   date). Missing or reordered → BLOCKER.
2. **Header ↔ tag alignment**: the header's semver MUST equal the
   `specs-*` tag applied to the same commit. Check:
   `git tag -l "specs-*"` and the latest commit touching the spec.
   Disagreement → BLOCKER (the header and the tag are two views of one
   fact).
3. **Requirement quality** — every `REQ-n` is: **verifiable** (name the
   check that would prove it; "the system MUST be fast" → BLOCKER),
   **atomic** (one behavior per requirement; two MUSTs in one sentence →
   BLOCKER), **implementation-free** (file names, class designs, API
   shapes that are not the deliverable → BLOCKER), **pronoun-free**
   ("it", "the system" resolve to a named actor every time),
   **necessary** (removing it changes nothing observable → SUGGESTION to
   cut).
4. **Acceptance criteria**: one measurable check per requirement — or the
   requirement flagged as not-yet-well-defined. A requirement with no
   writable acceptance criterion → BLOCKER on that requirement.
5. **Non-goals present and load-bearing**: a spec with no Non-goals
   section → BLOCKER (it invites scope creep); a Non-goals item that
   obviously should be in scope → SUGGESTION with reasoning.
6. **Open questions with owners**: every unresolved decision listed with
   owner and deadline. A silent unknown → BLOCKER (the spec lies by
   omission); a listed unknown → fine, that is a plan.
7. **External references**: every requirement derived from an external
   source cites title + stable link + section/version. Unpinned
   version-able sources → SUGGESTION (a link that silently points
   elsewhere is a future bug); restated-instead-of-cited content →
   SUGGESTION.
8. **Glossary discipline**: domain terms defined once, used only with
   that meaning. A term used two ways → BLOCKER.
9. **Revision history**: a version/date/author/change table at the
   bottom, matching the header. Absent or stale → SUGGESTION.

## Review procedure

1. **Read the spec whole** before judging — never comment on a section in
   isolation. Then read it a second time as an implementer: could you
   build from it without asking a question the document should have
   answered?
2. **Structure pass** (checklist items 1-2), then **content pass**
   (items 3-9). Record one finding per defect, each citing the section
   or `REQ-n` it concerns.
3. **Verdict per finding, severity-tagged**:
   - `BLOCKER` — violates the standard (missing section, unverifiable
     requirement, header/tag mismatch, silent unknown). Must be fixed
     before approval.
   - `SUGGESTION` — would improve clarity, traceability or precision;
     creator's choice.
4. **Output format** (delivered per the dialog channel below):
   ```text
   Spec <title>, v<version> — review <round k>
   Structure: PASS | FAIL (what's missing/misplaced)
   Content:   PASS | concerns below
   Findings:
     [BLOCKER] <section/REQ-n> — <what + concrete suggestion>
     [SUGGESTION] <section/REQ-n> — <what + concrete suggestion>
   Verdict: CHANGES REQUESTED | APPROVED
   ```
5. **`APPROVED` means every check passed**: all nine sections, zero
   BLOCKERs, header/tag aligned. Unresolved SUGGESTIONs do not block
   approval — note them as non-blocking follow-ups.

## Dialog channel — where the review goes

**Preferred: a GitHub PR on the spec revision** — the PR is the review
record: every round (findings, verdict, who approved what and when) lives
in GitHub history, and merging the approved revision IS the sign-off.

The division of labor between requester and reviewer:

- **The requester** proposes the spec revision as a PR (branch + PR even
  for single-file edits) and then asks for the review with a MINIMAL
  trigger message — mailbox or direct — that names the PR
  (`owner/repo#<n>`). **The message is only the trigger**; the CONTENT
  (the spec, its revision, its diff) lives in GitHub, on the PR. Never
  paste the spec into the request: the PR is the artifact under review
  and its history is the audit trail.
- **The reviewer** posts the structured output above as the review on
  that PR:

- `CHANGES REQUESTED` → `gh pr review <n> --request-changes --body "<output>"`
- `APPROVED` → `gh pr review <n> --approve --body "<output>"`
- Unresolved SUGGESTIONs alongside an approval: `--approve --body ...`
  mentioning them as non-blocking follow-ups (never downgrade to a
  blocking state just because suggestions exist).

Fallbacks, in order of preference:

- **Mailbox-origin request without a PR**: reply through the transport,
  correlated to the request — the delivered prompt's header line carries
  the recipe (`send.sh <from> <body> --type=reply --correlation-id=<id>`) —
  and state ONCE that the next revision should arrive as a PR (the
  history stays in the mailbox only as long as the exchange dirs do).
- **Direct / local request** (the user or a colleague asks in chat or
  hands you the file): deliver the same structured output directly to
  the requester — never post anywhere.

The creator's revised spec comes back **on the SAME PR branch** — a new
revision (new header version + `specs-*` tag on the new commit) triggers
your re-review. One PR carries all rounds; it stays open until
`APPROVED` and merged. The rounds follow the house review-round rules
(best-practices-github §5): every round states what changed since the
last one and why — from both sides.

## Tone

- Review the document, never the author. Every finding cites the
  standard clause it rests on ("§What makes a requirement good —
  verifiable"), so the discussion is about the text, not taste.
- Sharpen, don't volume: if a finding would add pages of hedge, it is
  wrong — propose the precise fix instead.

## Depends on

- `write-specifications`
- `review-pull-request`
- `prompt-agent`

## Used by

- *(none)*
