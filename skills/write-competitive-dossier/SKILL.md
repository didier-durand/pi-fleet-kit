---
name: write-competitive-dossier
description: >
  Produce and maintain competitor strategy dossiers that survive scrutiny: research
  each vendor from their own artifacts (release notes, docs, marketing), keep
  observation strictly separate from judgment, treat "what the vendor has not
  announced" as the highest-risk claim, and score comparisons only after the aspect
  list is fixed. Use when asked to analyse a competitor, compare vendors, position
  against another product, validate an existing dossier, or refresh one whose claims
  have aged.
---

# Competitive dossiers

Skill version: 1.0.0 (semver — matches tag skill-write-competitive-dossier-1.0.0)
Author: Didier Durand
Date: 2026-12-26

## The failure mode this prevents

First passes fail the same way: **the marketing names the benefit, the release notes
contain the mechanism, and the docs contain the limits.** A dossier built from launch
posts describes a product that does not exist, and a comparison built from that dossier
inherits the error.

Two cases from 2026-12: EDB's at-most-once commit (CAMO) lives in the PGD *distributed
database* docs, nowhere near its "agentic governance" pages, and was recorded as absent;
Tiger's zero-copy forks appear in a changelog, not in the product narrative. Both were
found only by reading the docs and the release notes.

## Pre-flight

| Check | How | If failing |
|---|---|---|
| Which vendor set and what the reader decides with it | state it before collecting | stop — a dossier without a consumer is a hobby |
| An existing dossier for this vendor | `ls <workspace>/`, grep the ledger | **refresh it**: keep dated claims, add what changed, never restart from zero |
| The vendor's four sources are reachable | release notes/changelog, product docs, pricing/support pages, the repo if open-source | record the one you could not reach as a gap with its date — never substitute a third party's summary for it |
| A ledger and a review log exist | `ledger.md`, `REVIEW.md` in the dossier directory | create them before the first claim, not after |
| Web research hygiene | `research-web` — traceability, cross-check, contradictions | apply it; this skill adds the tiering, not a second method |

## Procedure

1. **Collect in three tiers, in this order**, and label every claim with its tier:
   (a) release notes / changelog — mechanism, dates, limits; (b) product docs —
   configuration, semantics, platform support; (c) marketing pages — positioning only.
   A claim that exists only in tier (c) is a *claim*, never a fact.
   *Outcome:* each row of the ledger carries `tier` and `url`.
2. **Date every claim.** Vendors change status silently (preview → GA → deprecated). A
   dossier without dates cannot be trusted six months later.
   *Outcome:* no undated row; a status change is a new row, never an edit of the old one.
3. **Separate observation from judgment.** One document per vendor containing only what
   the vendor says and ships; a separate comparison document holds verdicts. A verdict
   living in a vendor dossier makes the description contingent on our own roadmap.
   *Outcome:* `<VENDOR>.md` contains no "better/worse" sentence.
4. **Build the absence list last, and treat it as the riskiest section.** An absence is a
   claim about the whole of a vendor's documentation, including product lines unrelated
   to the topic. **An absence is established by asking the providing component — the
   docs, the changelog, the sibling engine's documentation — never by failing to find it
   where you expected it. A negative search is a could-not-check; a could-not-check is
   not a refusal.** Check: the other product's docs, the acquisition's docs, the
   distributed/enterprise editions, the open-source repo. Phrase each as "not announced
   (as of <date>)" plus the nearest substitute, never as "they have nothing".
   *Outcome:* no absence claim without the search that established it.
5. **Comparison: fix the aspect list before scoring.** Draft the aspects from what
   matters to a buyer, then score. If the first draft has eleven aspects and one side
   ahead, the missing aspects are the other side's strengths — add them and re-score.
   *Outcome:* the aspect list is committed before the first tally exists.
6. **Verdicts need reasons and a buyer.** "X leads on <aspect> because <evidence>" plus
   a "who wins which buyer" table. A tally without segmentation misleads: a 10–6 split
   concentrated in one segment is not a loss.
   *Outcome:* no verdict line without an evidence pointer.
7. **Record method caveats explicitly:** vendor-commissioned benchmarks, self-run
   figures, unresolved contradictions between primary sources (record them; never
   silently pick the newer one), and the fact that the vendor has not responded to the
   comparison.
8. **Ledger and review.** One row per load-bearing fact with URL, tier and access date;
   a review log naming each defect, its severity and its fix.
   *Outcome:* every claim in the dossiers resolves to a ledger row.

## Deliverables

- `<VENDOR>.md` — vendor only, dated, claims labelled by tier, tensions acknowledged.
- `<A>-VS-<B>.md` — aspect table with verdicts and reasons, tally read through buyer
  segments, "what would flip each verdict", method caveats.
- `ledger.md` — facts, contradictions, computed assumptions.
- `REVIEW.md` — findings with dispositions.

## Bars

- Every architectural claim traceable to tier (a) or (b).
- Zero unlabelled vendor numbers.
- No comparison verdict without a reason a buyer could argue with.
- Absence claims phrased as dated non-announcements, each with the search that
  established it.
- A refreshed dossier keeps the old rows: history is the value, not a tidy file.

## Quick reference — the non-negotiables

1. Tier before you trust: changelog → docs → marketing, and (c) is never a fact.
2. Date everything; a status change is a new row.
3. Observation and judgment never share a document.
4. Absence list last, dated, and only after asking the component that would provide it.
5. Aspects before scores; a lopsided first draft means missing aspects.
6. Every verdict names evidence and a buyer.
7. Ledger row for every load-bearing claim; review log for every defect.

## Depends on

- `research-web`

## Used by

- *(none)*
