# Additional skills — external candidates

A curated pointer list of **external agent skills** worth adopting into
this fleet (or borrowing from), kept separate from the skills the fleet
actually ships (`skills/<name>/`). Each entry: what it does, why it
matters here, and how to bring it in.

## diagram-design — editorial diagrams as self-contained HTML + SVG

- **Source**: <https://github.com/cathrynlavery/diagram-design> (MIT)
- **What it is**: an agent skill that draws diagrams as **one
  self-contained HTML + SVG file** — 54 diagram types (architecture,
  sequence, quadrant, timelines, …), an editorial visual style ("no
  shadows, no Mermaid slop"), brand onboarding (it can pull a site's
  palette and fonts so every later diagram matches), import from
  draw.io / Mermaid / Excalidraw / PlantUML, and export to PNG/SVG.
- **Why it matters to this fleet**: our docs carry hand-written Mermaid
  (README architecture, mailbox-dialog flow diagrams) that we validate
  through kroki before every commit. This skill is the alternative
  quality bar for **one-off, richer** diagrams — the agent picks the
  diagram type, states a plan, and writes a single `.html` file that
  renders anywhere a browser runs, with no JS toolchain at render time.
  It also ships a **Pi-compatible** Agent Skills layout (the repo lists
  Pi among the hosts it works with), so it can be installed like any
  local skill.
- **Adoption path, when wanted**: install into the repo as a vendored
  skill (or reference-install via `npx skills add
  cathrynlavery/diagram-design`), mount it for the agents that produce
  documentation artifacts (pi-fleet-kit, the developer pool), and keep
  the kroki/Mermaid standard for **in-repo docs that must render on
  GitHub** — the two coexist: Mermaid for committed doc diagrams,
  diagram-design for standalone/brand-styled artifacts.
