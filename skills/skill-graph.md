# Skill graph

The fleet's installable agent skills (Agent Skills spec — one `SKILL.md`
per directory). The graph encodes the `Depends on` sections of every
skill: an arrow `A → B` means **A depends on B** (B needs, improves or
completes A). Each skill's own sections list both directions: outgoing
arrows are its `Depends on`, incoming arrows are its `Used by`.

```mermaid
flowchart TD
    subgraph PROTO["Inter-agent protocol"]
        direction LR
        MSG["message-agent"]
        PA["prompt-agent"]
        RDG["review-dialog"]
    end

    subgraph CHAIN["Authoring and shipping chain"]
        direction LR
        WS["write-specifications"]
        WIP["write-implementation-plan"]
        WC["write-code"]
        WPR["write-pull-request"]
        WTK["write-ticket"]
        RLT["run-live-tests"]
        RT["run-task"]
        RPR["review-pull-request"]
        APR["apply-pull-request-review"]
        RSP["review-specifications"]
        IPL["review-implementation-plan"]
    end

    subgraph BP["Best practices"]
        direction LR
        BGH["best-practices-github"]
        BPU["best-practices-publishing"]
        BLI["best-practices-linkedin"]
        BPY["best-practices-python"]
        BSUB["best-practices-substack"]
    end

    subgraph HE["Host access"]
        direction LR
        HX["host-exec"]
    end

    subgraph META["Meta and research"]
        direction LR
        BSK["build-skill"]
        HW["hello-world"]
        RW["research-web"]
        CFG["check-fleet-config"]
        WCD["write-competitive-dossier"]
    end

    PA --> MSG
    CFG --> MSG

    WS --> RW
    WCD --> RW
    WS --> PA
    WS --> RDG
    WIP --> WS
    WIP --> PA
    WIP --> RDG
    WC --> WIP
    WC --> BGH
    WC --> WPR
    WC --> RPR
    WC --> PA
    WPR --> WC
    WPR --> BGH
    WPR --> PA
    WPR --> MSG
    RLT --> BPY
    RLT --> WTK
    RT --> WTK
    RPR --> WPR
    RPR --> BGH
    RPR --> PA
    RPR --> RDG
    APR --> RPR
    APR --> WPR
    APR --> BGH
    APR --> PA
    APR --> RDG
    RSP --> WS
    RSP --> PA
    RSP --> RDG
    IPL --> WIP
    IPL --> PA
    IPL --> RDG

    BPU --> RW
    BSUB --> BPU
    BLI --> BPU
    BSUB --> PA

```

Reading the graph:

- **Inter-agent protocol** — the two halves of a delegation: `prompt-agent`
  (the work-order contract, WHAT) depends on `message-agent` (the
  transport, HOW) — an order is only complete when it can travel.
  `review-dialog` is the shared review protocol: every review skill
  (code, spec, plan) and the apply side declare it as their one shared
  dependency.
- **Verification** — `run-live-tests` is the testing agent's
  campaign: it builds on `best-practices-python` (runner, coverage,
  determinism) and ends every finding as a `write-ticket` ticket.
- **Execution** — `run-task` is the receiving side of an order: it executes
  the mandated steps faithfully, records the run (commands, raw output,
  end-state check) and files a `write-ticket` ticket when a step fails. It is
  the deliberate counterpart of `run-live-tests`: same evidence discipline,
  opposite posture — one executes the mandate, the other attacks it.
- **Tickets** — `write-ticket` files and updates GitHub issues; it is a
  standalone leaf (the identity line is stated in the skill itself), so any
  agent that may file a defect can carry it without pulling the authoring
  stack in.
- **Authoring and shipping chain** — the delegation lifecycle: each stage
  depends on the previous one (`write-code` on `write-implementation-plan`
  and the spec it implements; the PR on the code; the review on the PR;
  the applied fixes on the review) and on the order contract that
  delivers it. `review-specifications` judges specs against the
  write-specifications standard (it does not modify them);
  `review-implementation-plan` judges plans the same way — granularity,
  wave schedule, verification-first.
- **Best practices** — the standards skills: `best-practices-github`
  builds only on the house skill standard; the publication pipeline
  (`best-practices-publishing` → `best-practices-substack`) builds on
  research and specs; `best-practices-python` is a standalone standard
  (the substack toolchain runs Python, but the skills do not depend on
  each other); `best-practices-linkedin` extends the publication
  pipeline with the LinkedIn teaser standard, building on
  `best-practices-publishing`.
- **Host access** — `host-exec` is a standalone leaf: it wraps plain
  `ssh` against the host gateway (docs/host-exec.md); no skill depends
  on it and it depends on no skill.
- **Meta and research** — `build-skill` is the meta-skill: it is loaded
  when a skill is being created or refactored, but no skill depends on it
  at runtime — it, `research-web` and `hello-world` are dependency-free
  leaves.

**Maintenance rule:** the `Depends on` sections are the single source of
truth — the `Used by` sections and this graph are their exact inverse
(enforced by `utils/check-skill-graph.sh` on every commit). When an edge
changes, update the source skill's `Depends on` and regenerate both.
