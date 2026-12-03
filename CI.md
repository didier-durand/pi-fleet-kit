# CI — workflows, triggers, dependencies

Fourteen GitHub workflows gate every artifact of this repo. This document
visualizes how they are triggered and how they chain into each other;
the workflows themselves live in [`.github/workflows/`](.github/workflows/).

## Trigger and dependency graph

```mermaid
flowchart LR
  subgraph TRIG["⌘ Event sources"]
    direction TB
    PUSH["git push → main<br/>path-filtered per workflow"]
    PR["pull_request<br/>same path filters"]
    CRON["⏰ schedule<br/>daily 04:00 UTC"]
    DISPATCH["▶ workflow_dispatch<br/>every workflow"]
  end

  subgraph EXT["🧩 Extension CI — one sanity + one unit-test workflow per extension"]
    direction TB
    GS_SANITY["git-status-check-sanity"]
    GS_UNIT["git-status-unit-tests"]
    PT_SANITY["prompt-trigger-check-sanity"]
    PT_UNIT["prompt-trigger-unit-tests"]
    OBS_SANITY["pi-obs-check-sanity"]
    OBS_UNIT["pi-obs-unit-tests"]
    OBS_COMPLIANCE["pi-obs-otel-compliance<br/>external OTLP dataset — parser vs ground truth"]
  end

  subgraph SKILL["📝 Skill CI — the skill ↔ code drift guard"]
    direction TB
    MSG_SKILL["message-agent-skill-check<br/>skill commands re-run against a temp exchange fleet"]
  end

  subgraph IMG["📦 Sandbox image CI"]
    direction TB
    BUILD["build-sandbox-image<br/>staging → verify → promote latest"]
    TESTIMG["test-sandbox-image<br/>live LLM — minimal + knowledge prompts"]
    GS_DOCKER["git-status-docker-tests<br/>the extension's unit tests inside the sandbox"]
    OBS_DOCKER["pi-obs-docker-tests<br/>the extension's unit tests inside the sandbox"]
    OBS_LIVE["pi-obs-otlp-live<br/>prompt/answer correlation over live OTLP"]
    FLEET_TEST["prompt-trigger-fleet-test<br/>the whole fleet up — exchanges via mailbox files + OTLP"]
  end

  PUSH --> GS_SANITY & GS_UNIT & PT_SANITY & PT_UNIT & OBS_SANITY & OBS_UNIT & MSG_SKILL & BUILD
  PR --> GS_SANITY & GS_UNIT & PT_SANITY & PT_UNIT & OBS_SANITY & OBS_UNIT & MSG_SKILL
  CRON --> BUILD
  DISPATCH -.-> EXT
  DISPATCH -.-> SKILL
  DISPATCH -.-> IMG
  BUILD == "on success" ==> TESTIMG
  BUILD == "on success" ==> GS_DOCKER
  BUILD == "on success" ==> OBS_DOCKER
  BUILD == "on success" ==> FLEET_TEST
  OBS_UNIT == "on success" ==> OBS_COMPLIANCE
  OBS_DOCKER == "on success" ==> OBS_LIVE

  classDef trig fill:#FEF3C7,stroke:#B45309,color:#92400E
  classDef sanity fill:#CFFAFE,stroke:#0E7490,color:#155E75
  classDef unit fill:#DBEAFE,stroke:#1D4ED8,color:#1E40AF
  classDef skill fill:#F3E8FF,stroke:#7E22CE,color:#581C87
  classDef compliance fill:#DCFCE7,stroke:#15803D,color:#166534
  classDef image fill:#FFF8EC,stroke:#C08A2D,color:#7A5410
  class PUSH,PR,CRON,DISPATCH trig
  class GS_SANITY,PT_SANITY,OBS_SANITY sanity
  class GS_UNIT,PT_UNIT,OBS_UNIT unit
  class MSG_SKILL skill
  class OBS_COMPLIANCE,OBS_LIVE compliance
  class BUILD,TESTIMG,GS_DOCKER,OBS_DOCKER image
```

## Reading the graph

- **Solid edges** — direct triggers: a push (path-filtered) or pull request
  runs the seven path-filtered workflows (six extension + the skill-check
  guard); the daily cron runs the image build.
- **Dotted edges** — `workflow_dispatch`: every workflow can also be run
  manually from the Actions tab.
- **Thick edges** — `workflow_run` success-gates: the downstream workflow
  runs only when the upstream completed successfully. A failure upstream
  means the downstream never starts.

## The chains

1. **Extension change** (e.g. `extensions/git-status/**`) →
   sanity gate (manifest, CHANGELOG, tsc, tarball, live-load smoke) →
   unit tests with coverage (job summary per-test report).

2. **pi-obs unit tests pass** → **OTLP compliance**: the parser runs
   against the largest external OpenTelemetry dataset in the repo
   (a real OpenTelemetry-demo export, ~117k spans, 17 services) with the
   parser's span count cross-checked against an independent ground truth.

3. **Image change** (or the daily 04:00 UTC cron) → **build-sandbox-image**:
   builds amd64+arm64, pushes the immutable `sha-` tag, pulls it back
   from GHCR, smoke-runs both platforms (entrypoint, pi, git/gh/node),
   then — and only then — promotes the verified digest to `latest`/`main`
   (+ `daily` on the cron, semver on version tags). A failed verification
   leaves `latest` pointing at the last good image.

4. **Image verified** → four parallel consumers:
   `test-sandbox-image` (live LLM: minimal prompt + knowledge prompt,
   both platforms), `git-status-docker-tests` and `pi-obs-docker-tests`
   (each extension's unit suite inside the sandbox), and
   **prompt-trigger-fleet-test** (the whole 9-agent fleet brought up on a
   bare runner from the stored compose.yml unmodified — the mailbox bridge is
   active on the cascade trio (pi-developer-1, pi-coding-1, pi-review-1) and
   dormant on the other five (R7); exchange dirs derived from compose itself;
   three real
   exchanges are proven — simple (mailbox files + OTLP), attachment (files
   + OTLP), and a depth-3 cascade pi-developer-1 → pi-coding-1 → pi-review-1
   with a correlated final report (mailbox files)) → **pi-obs-otlp-live** (a real prompt through the sandbox
   with pi-obs exporting OTLP; the captured spans must correlate the
   prompt with the answer on one traceId, displayed as a span tree in
   the job summary).

5. **Skill change** (`skills/message-agent/**`, `send.sh`, the envelope
   schema, `compose.yml`) → **message-agent-skill-check**: the checker
   (`utils/check-message-agent-skill.sh`) re-runs the skill's exact commands
   against a temp exchange fleet and guards SKILL.md ↔ code drift — flag
   parity, protocol-identity parity, roster parity, SKILL.md conformance.
   Docs drift surfaces here, before an agent ever follows a stale
   instruction.

## Shared machinery

| Script | Used by |
|---|---|
| `utils/check-extension.sh <name>` | the three `*-check-sanity` workflows |
| `utils/check-message-agent-skill.sh` | the `message-agent-skill-check` workflow |
| `utils/run-tests.sh <name> [paths…]` | the three `*-unit-tests` workflows |
| `config/otelcol-jaeger.yaml` | the `jaeger` compose service (second-level: receives from the collector in production, not CI) |
| `config/otelcol-capture.yaml` | the `otlp-collector` compose service, CI config (`OTELCOL_CONFIG=otelcol-capture.yaml`) — file-only capture backend |
| `config/otelcol-watchdog.yaml` | the `otlp-collector` compose service, host config (default) — Jaeger fan-out + permanent archive; tailed by `otel-watchdog` |
| `extensions/pi-obs/tests/tools/validate-external-otel.mjs` | `pi-obs-otel-compliance` |
| `extensions/pi-obs/tests/tools/otlp-capture-receiver.mjs` · `validate-otlp-correlation.mjs` · `otlp-trace-summary.mjs` | `pi-obs-otlp-live` |

Coverage badges: each unit-test run also emits a shields.io endpoint JSON
(`COVERAGE_BADGE_OUT`, written by `run-tests.sh`) and publishes it to the
orphan **`badges`** branch (main runs only) — the README's per-extension
coverage badges read these files via `img.shields.io/endpoint` (color:
brightgreen ≥ 95, yellow ≥ 90, orange ≥ 80, red below — matching the
coverage gates).

Every job summary carries the house formatting: thousand-separated
numbers, per-check ✅/❌ rows, and (for unit tests) the per-test table
with durations.
