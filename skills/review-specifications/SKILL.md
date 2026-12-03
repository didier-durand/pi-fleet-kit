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

Skill version: 1.2.0 (semver — matches tag skill-review-specifications-1.2.0)
Author: Didier Durand
Date: 2026-12-03

The spec-review CHECKLIST of the review family. The shared review
protocol — read-only constraints, severity-tagged findings, the
structured output block, the PR-first dialog channel (trigger message,
gh pr review mechanics, one PR carrying all rounds), tone — comes from
the review-dialog skill (`Depends on` below). This file defines what a
specification must satisfy.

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
4. **Output format** (the review-dialog block, with these spec PASS/FAIL lines):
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

## Depends on

- `review-dialog`
- `write-specifications`
- `prompt-agent`

## Used by

- *(none)*
