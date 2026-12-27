# CI — workflows, triggers, dependencies

Eighteen GitHub workflows gate every artifact of this repo. This document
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
    WM_SANITY["whitelist-models-check-sanity"]
    WM_UNIT["whitelist-models-unit-tests<br/>26 cases — incl. the fleet lockout guard"]
  end

  subgraph SKILL["📝 Skill and fleet CI — the drift guards"]
    direction TB
    MSG_SKILL["message-agent-skill-check<br/>skill ↔ code parity, skill graph, versions/tags,<br/>guard + run-task helper suites"]
    DIND["dind-smoke<br/>per-team Docker: the guard's 76 cases<br/>+ a live daemon, weekly"]
  end

  subgraph TG["📱 Telegram door — operator to a CI-launched agent"]
    direction TB
    TG_HELLO["telegram-hello<br/>dispatch: one message, proves the bot"]
    TG_AGENT["telegram-agent<br/>dispatch: conversational agent, pairing allowlist"]
    TG_NOTIFY["telegram-issue-notify<br/>issues · issue_comment · pull_request opened"]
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
  CRON2["⏰ schedule<br/>Mondays 04:17 UTC"] --> DIND
  ISSUE["🐞 issues · issue_comment · pull_request opened"] --> TG_NOTIFY
  DISPATCH -.-> TG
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
  class MSG_SKILL,DIND skill
  class TG_HELLO,TG_AGENT,TG_NOTIFY trig
  class OBS_COMPLIANCE,OBS_LIVE compliance
  class BUILD,TESTIMG,GS_DOCKER,OBS_DOCKER image
```

## Reading the graph

- **Solid edges** — direct triggers: a push or pull request runs the
  path-filtered workflows (six extension gates + the skill/fleet guard); the
  daily cron runs the image build, and a weekly one runs the DinD smoke. The
  Telegram trio is dispatch- or event-driven (an issue, an issue comment, a
  newly opened PR) and never runs on push — it needs the bot token.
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
   from GHCR, smoke-runs both platforms (entrypoint, the signing mandate, pi, and the **nine-tool toolchain** — git, gh, node, python3, uv, gpg, ssh, docker, gcloud),
   then — and only then — promotes the verified digest to `latest`/`main`
   (+ `daily` on the cron, semver on version tags). A failed verification
   leaves `latest` pointing at the last good image.

4. **Image verified** → four parallel consumers:
   `test-sandbox-image` (live LLM: minimal prompt + knowledge prompt,
   both platforms), `git-status-docker-tests` and `pi-obs-docker-tests`
   (each extension's unit suite inside the sandbox), and
   **prompt-trigger-fleet-test** (the whole 15-agent fleet brought up on a
   bare runner from the stored compose.yml unmodified — the agent list is read
   from `utils/list-agents.sh`, so a new agent is covered the moment it exists — the mailbox bridge is
   active on every agent (PI_MAILBOX=1); exchange dirs derived from compose itself;
   three real
   exchanges are proven — simple (mailbox files + OTLP), attachment (files
   + OTLP), and a depth-3 cascade pi-developer-1 → pi-coding-1 → pi-review-1
   with a correlated final report (mailbox files)) → **pi-obs-otlp-live** (a real prompt through the sandbox
   with pi-obs exporting OTLP; the captured spans must correlate the
   prompt with the answer on one traceId, displayed as a span tree in
   the job summary).

5. **Skill or fleet change** (`skills/**`, `send.sh`, the envelope schema,
   `compose.yml`) → **message-agent-skill-check**, which is now the general
   skill/fleet guard and runs, in order:

   | Check | Guards |
   |---|---|
   | `utils/check-message-agent-skill.sh` | the skill's exact commands re-run against a temp exchange fleet — flag, protocol and roster parity, SKILL.md conformance |
   | `utils/check-skill-graph.sh` | every skill's `Depends on` is the exact inverse of its dependants' `Used by`, and `skills/skill-graph.md` carries one arrow per edge |
   | `utils/check-skill-versions.sh --strict` (main only) | each skill's header version has its `skill-<name>-<x.y.z>` tag **on the introducing commit**, and every tag names a skill that still exists or a documented rename |
   | `utils/check-extension-versions.sh` | `<ext>-<version>` tags match `package.json` |
   | `utils/check-compose-consistency.sh` | 15 agents: identity, workspace bind, telemetry id, skills (mount ⇔ `--skill` flag), mailbox wiring |
   | `tests/docker-guard.test.sh` | the DinD guard's refusals — 76 cases, no daemon needed. The job's path filter covers `fleet/**`, `utils/docker-shim.sh`, `tests/**` and `Dockerfile.pi`, so a guard change always meets its own suite (it did not before: a guard-only PR matched neither this job nor the weekly smoke) |
   | `tests/run-step.test.sh` · `tests/run-bundle.test.sh` | the `run-task` helpers: the record survives interruption, parallel steps never clobber, bundles withhold secrets and require the report |

   The pre-commit hook runs the same family locally (compose consistency,
   skill graph, version/tag drift as a warning, `.env` literals, secret
   patterns, the no-PII guard) — CI is where the cheap layers become
   blocking on main.

6. **Weekly, or on dispatch** → **dind-smoke**: the guard's 76 cases plus a
   real `docker:dind` daemon, proving the allowed path reaches its own daemon
   byte-identically, a peer workspace bind is refused, a cross-team daemon is
   refused, and the worker pool drives its home daemon while a team-2 worker
   is turned away from team 1's.

7. **An issue, an issue comment or a new PR** → **telegram-issue-notify**:
   the operator is told, from a CI runner, without any agent being up. The
   other two Telegram workflows are dispatch-only: **telegram-hello** proves
   the bot end to end, **telegram-agent** runs a conversational agent inside CI
   with a pairing allowlist and a `SELF-TEST` mode that spends one throwaway
   prompt to prove model + key before touching Telegram.

## A job that never started is not a failing job

When a workflow fails in **seconds with zero steps executed**, the workflow is not the subject:
nothing ran, so it cannot be evidence about the code, the YAML or the runner label. The reason is
in a place that has no log to hold it — the **check-run annotations**:

```bash
gh run view <run-id> --json jobs --jq '.jobs[] | "\(.databaseId) \(.name) \(.conclusion)"'
gh api repos/{owner}/{repo}/check-runs/<check-run-id>/annotations --jq '.[].message'
```

Two lessons, both paid for:

1. **The annotation, not the log.** A job with zero steps has *no log*, so "the log says nothing
   about billing" is guaranteed and means nothing. Reading the log first is the negative-search
   fallacy with extra steps.
2. **Public and private repositories fail differently.** Standard hosted runners are free for
   public repositories; private ones draw on included minutes and, when a payment fails or the
   spending limit is reached, are **refused before they start** with an annotation saying so. A
   public repo in the same account keeps working — so "our CI is green" is not evidence that the
   account is healthy, and "their CI is red" is not evidence that the workflow is wrong.

And the corollary that matters for a fleet with 19 workflows: **one account-level refusal looks
exactly like 19 broken workflows.** Check one job's annotations before investigating any of them.

## Shared machinery

| Script | Used by |
|---|---|
| `utils/check-extension.sh <name>` | the three `*-check-sanity` workflows |
| `utils/check-message-agent-skill.sh` | the `message-agent-skill-check` workflow |
| `utils/check-skill-graph.sh` · `utils/check-skill-versions.sh` · `utils/check-extension-versions.sh` | the skill/fleet guard (and the pre-commit hook) |
| `utils/check-compose-consistency.sh` | every agent's wiring, on every PR |
| `utils/list-agents.sh` | the fleet test and the launchers: one definition of "which agents exist", read from compose |
| `tests/docker-guard.test.sh` · `tests/run-step.test.sh` · `tests/run-bundle.test.sh` | the guard and the `run-task` helpers |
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
