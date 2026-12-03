# Skills

The fleet's installable agent skills (Agent Skills spec — one `SKILL.md`
per directory). The graph below mirrors the `Related skills` section at
the bottom of every skill: an arrow `A → B` means A's section lists B.

```mermaid
flowchart TD
    subgraph PROTO["Inter-agent protocol"]
        direction LR
        MSG["message-agent"]
        PA["prompt-agent"]
    end

    subgraph CHAIN["Authoring and shipping chain"]
        direction LR
        WS["write-specifications"]
        WIP["write-implementation-plan"]
        WC["write-code"]
        WPR["write-pull-request"]
        RPR["review-pull-request"]
        APR["apply-pull-request-review"]
    end

    subgraph BP["Best practices"]
        direction LR
        BGH["best-practices-github"]
        BPU["best-practices-publishing"]
        BSUB["best-practices-substack"]
    end

    subgraph META["Meta and research"]
        direction LR
        BSK["build-skill"]
        HW["hello-world"]
        RW["research-web"]
    end

    MSG --> PA
    PA --> MSG
    PA --> WS
    PA --> WIP
    PA --> WC
    PA --> RPR

    WS --> WIP
    WS --> WC
    WS --> PA
    WS --> RW
    WIP --> WS
    WIP --> WC
    WIP --> PA
    WC --> BGH
    WC --> WPR
    WC --> RPR
    WC --> PA
    WPR --> WC
    WPR --> BGH
    WPR --> RPR
    WPR --> APR
    RPR --> APR
    RPR --> WPR
    RPR --> BGH
    RPR --> PA
    APR --> RPR
    APR --> WPR
    APR --> BGH
    APR --> PA

    BGH --> BSK
    BGH --> WC
    BGH --> WPR
    BGH --> RPR
    BGH --> APR
    BPU --> RW
    BPU --> BSUB
    BPU --> WS
    BSUB --> BPU
    BSUB --> RW
    BSUB --> PA

    BSK --> WS
    BSK --> WIP
    BSK --> BGH
    HW --> BSK
    RW --> WS
    RW --> BPU
```

Reading the graph:

- **Inter-agent protocol** — the two halves of a delegation: `message-agent`
  (the transport, HOW) and `prompt-agent` (the work-order contract, WHAT).
  They point at each other and at the artifact skills the work flows into.
- **Authoring and shipping chain** — the delegation lifecycle:
  `write-specifications` → `write-implementation-plan` → `write-code` →
  `write-pull-request` → `review-pull-request` → `apply-pull-request-review`,
  with the loop edges (each stage's Related list reaches forward and back).
- **Best practices** — the standards skills that govern the chain's
  artifacts (`best-practices-github`) and the publication pipelines
  (`best-practices-publishing` → `best-practices-substack`).
- **Meta and research** — `build-skill` (the meta-skill that authors the
  others), `research-web` (the input stage), and `hello-world` (the
  minimal example, pointing at its author).

**Maintenance rule:** the graph is the union of the per-skill
`Related skills` sections — when you add or remove an edge there, update
it here in the same commit. Each skill's own `SKILL.md` is the detailed
reference; install them per agent with the compose wiring
(`--skill /repo-skills/<name>` — see the root README's per-agent table).
