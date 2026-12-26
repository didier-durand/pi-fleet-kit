# pi-fleet-kit

Code coverage of the Pi extensions (L = Lines, B = Branches):

[![pi-obs coverage](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fdidier-durand%2Fpi-fleet-kit%2Fbadges%2Fpi-obs.json&cacheSeconds=300&v=2)](https://github.com/didier-durand/pi-fleet-kit/actions/workflows/pi-obs-unit-tests.yml)
[![prompt-trigger coverage](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fdidier-durand%2Fpi-fleet-kit%2Fbadges%2Fprompt-trigger.json&cacheSeconds=300&v=2)](https://github.com/didier-durand/pi-fleet-kit/actions/workflows/prompt-trigger-unit-tests.yml)
[![whitelist-models coverage](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fdidier-durand%2Fpi-fleet-kit%2Fbadges%2Fwhitelist-models.json&cacheSeconds=300&v=2)](https://github.com/didier-durand/pi-fleet-kit/actions/workflows/whitelist-models-unit-tests.yml)
[![git-status coverage](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fdidier-durand%2Fpi-fleet-kit%2Fbadges%2Fgit-status.json&cacheSeconds=300&v=2)](https://github.com/didier-durand/pi-fleet-kit/actions/workflows/git-status-unit-tests.yml)

> 📰 **Want the story?** — [I run a fleet of AI coding agents](https://didierdurand.substack.com/p/i-run-a-fleet-of-ai-coding-agents) on Substack: how the fleet is built, why it exists, and what it takes to keep multi-agent work honest. New to Pi Agent? Start with [Pi: The Minimal Coding Agent That Refused to Grow Up](https://didierdurand.substack.com/p/pi-the-minimal-coding-agent-that) — I run my work and this publication on a coding agent with exactly four tools. And if you wonder whether minimalism scales: [Pi Agent's Philosophy: Confirmed by Microsoft Research — the Crutch Becomes a Cage!](https://didierdurand.substack.com/p/pi-agents-philosophy-confirmed-by) — less harness, more model: a new MSR paper says the minimalists were right, and that Pi still isn't minimal enough.
>
> 🏠 **LIVED-IN, NOT A DEMO** — this repository is the fleet I run continuously every day on my own machine or servers — on-prem or in the cloud. It is not a reference example maintained for readers: it is my actual working setup, kept in working order because it is in daily use. As my requirements grow, the repo is updated to always match them — new capabilities land here because the fleet needs them, not to chase trends.
>
> 🤖 **Note:** every artifact of this repo — code, docs included — is 100% automatically produced by a pair of (Pi Agent, GLM 5.3 Flash) running in the `pi-fleet-kit` container of the fleet itself. The repository is its own dogfood: the agents you get by running this solution wrote the solution.

pi-fleet-kit is a ready-made solution for running a **fleet of Pi coding agents on a single machine** (desktop or server): each agent lives in its own Docker sandbox with fully isolated state — its own persistent home, its own workspace git clone, its own credentials — while sharing one image and one compose file. The fleet is operated from Warp tabs (or a macOS Dock app), with live per-agent git status, file-triggered prompts bridging automation to running sessions, and an agent-to-agent mailbox (message + file exchange with correlated, traceable replies — so delegation can cascade across agents, e.g. plan → code → review; a request gets **one** reply, duplicates inside a short window are suppressed and that suppression never costs a message — [why](docs/duplicate-replies.md)).

Three capabilities make it more than N sandboxes:

- **A worker pool for long tasks.** Four `pi-worker-*` agents take work orders from *any* team, run them under a written execution discipline (`run-task`: restate the mandate, timeout every step, record every command, verify the end state), and hand back two archives — the deliverable and the evidence — that the requester can actually open. Their Warp tabs open as a real tab group.
- **Docker for the six agents that need it, behind a filtered proxy.** `pi-testing-1/2` reach the **host engine** through their team's socket proxy, and the four team-independent workers through a **pool proxy of their own** — each pinned by digest, each with its own API-section grant, which is the command filter (`CONTAINERS`, `EXEC`, `IMAGES`, `NETWORKS`, `POST`; `BUILD`, `VOLUMES`, `SECRETS`, `SWARM`, `SYSTEM` and friends stay at 0). A guard shim in `PATH` enforces an attachment matrix on *calls* — own workspace only, no `container:` peers, no `--privileged`, no `compose`, no fleet network — and refuses anything the proxy would 403, naming the flag. The guard's **122 refusal cases** run on every change to the guard, the fleet config or the skills; the per-team DinD daemons remain as an opt-in rollback (`--profile dind`).
- **An operator door.** A Telegram bridge lets you message a CI-launched agent from your phone and have reachable events (issue opened, comment, new PR) pushed to you — no agent has to be running, and no handle ever lands in the repo. The `pi-fleet-kit` agent instantiated by the solution is itself the configuration manager: prompt it with your requirements — more or fewer agents, different names, different skills or models — and it adapts the fleet's config (compose services, mounts, tab configs) accordingly.

> 🚀 **Want to run it yourself?** The CI fleet test brings this exact fleet up on a bare GitHub runner with the stored config unmodified — **[Run your own fleet](docs/run-your-own-fleet.md)** turns that proof into a step-by-step guide: fleet-root layout, the agent recipe, telemetry choices, and CI-style verification on your machine.
>
> 👁️ **Parallel agents you cannot see are agents you cannot trust.** Handing real work to several autonomous agents at once only stays under control if there is an efficient way to watch them — which is why observability is a first-class part of the fleet, not an add-on: every session emits OpenTelemetry spans, metrics and logs that a single OTel Collector fans out to Jaeger (one UI to see all agents' activity at a glance, with distributed traces across agents exchanging mailbox messages) and to a permanent archive watched in real time by a watchdog that alerts on faults, errors and silence. Combined with the Warp tabs (one live pane per agent, footer status always visible), you watch the whole fleet from one desk — before anything goes sideways, not after.

## Documentation map

| Doc | Description |
|---|---|
| [extensions/](extensions/README.md) | Extension hub: the two loading channels, inventory of all extensions, npm packaging and release steps |
| [extensions/git-status](extensions/git-status/README.md) | Live git state in the agent footer: branch, ahead/behind, dirty counts — multi-repo aware |
| [extensions/prompt-trigger](extensions/prompt-trigger/README.md) | File-triggered prompts and the agent-to-agent mailbox: envelopes via `send.sh`, correlated replies, footer counters, `/pi-trigger list` |
| [extensions/whitelist-models](extensions/whitelist-models/README.md) | Model policy: a session is restricted to an allowlist; any change outside it is reverted, recorded and reported (`/whitelist-models`) |
| [extensions/pi-obs](extensions/pi-obs/README.md) | Session observability: token/cost footer, `/pi-obs` reports, OpenTelemetry export to Jaeger |
| [warp/](warp/README.md) | Warp terminal setup: tab configs, the agent launcher, the fleet app, diagnostics |
| [skills/](skills/) | The 18 installable agent skills (Agent Skills spec) |
| [docs/](docs/) | Supplementary docs: signing & agent attribution ([Commit signing & attribution](docs/signing-attribution.md)) · registering the signing key on GitHub ([register-signing-key](docs/register-signing-key.md)) · running the fleet on your own machine ([Run your own fleet](docs/run-your-own-fleet.md)) · how two agents talk ([The two-way mailbox dialog](docs/mailbox-dialog.md)) · letting an agent run commands in other host containers ([Host exec](docs/host-exec.md)) — design, implementation pending · the operator-to-agent Telegram door ([Telegram bridge](docs/telegram-bridge.md)) — design, pilot on pi-personal · one request answered twice ([Duplicate replies](docs/duplicate-replies.md)) — issue + proposal |
| [CI.md](CI.md) | The CI map: all workflows, their triggers, and their success-gated dependency chains |

## Running environment

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 12, "rankSpacing": 28, "padding": 6, "diagramPadding": 8, "subGraphTitleMargin": {"top": 4, "bottom": 2}}}}%%
flowchart TB
  subgraph MACHINE["Developer machine / Server"]
    subgraph HOST["HOST — macOS · Linux · Windows"]
    direction LR
    WARP["Warp terminal — one tab per agent · agent_run.sh → docker compose run --rm · one instance per agent (heartbeat + fixed name)<br/>agents_start.sh · tabs_install.sh · fleet_doctor.sh · fleet app (macOS)"]
    FILES["Host files & shell env · $PI_FLEET_KIT_HOME/pi-fleet-kit — repo: compose · skills · extensions · $PI_FLEET_KIT_HOME/pi-agents/[agent] — workspace clones<br/>$PI_FLEET_KIT_HOME/pi-exchange/[agent] — mailbox exchange dirs (mounted /exchange — bridge active on every agent (PI_MAILBOX=1)) · $PI_FLEET_KIT_HOME/.ssh — signing key · env: model key · GitHub token · git identity · .env = dollar-brace refs"]
  end
  subgraph DOCKER["Docker — compose project: pi-agents · image: ghcr.io/didier-durand/pi-sandbox"]
    direction LR
    FLEET["pi-fleet-kit<br/>pi-fleet-kit-home → /home/pi/.pi/agent"]
    DEV["pi-developer-1<br/>pi-developer-home → /home/pi/.pi/agent<br/>+ /exchange"]
    CODING["pi-coding-1<br/>pi-coding-1-home → /home/pi/.pi/agent<br/>+ /exchange"]
    CODING2["pi-coding-2<br/>pi-coding-2-home → /home/pi/.pi/agent<br/>+ /exchange"]
    REVIEW["pi-review-1<br/>pi-review-1-home → /home/pi/.pi/agent<br/>+ /exchange"]
    REVIEW2["pi-review-2<br/>pi-review-2-home → /home/pi/.pi/agent<br/>+ /exchange"]
    TEST1["pi-testing-1<br/>pi-testing-1-home → /home/pi/.pi/agent<br/>+ /exchange"]
    TEST2["pi-testing-2<br/>pi-testing-2-home → /home/pi/.pi/agent<br/>+ /exchange"]
    RESEARCH["pi-research<br/>pi-research-home → /home/pi/.pi/agent"]
    PERSONAL["pi-personal<br/>pi-personal-home → /home/pi/.pi/agent"]
  end
  end
  LLM["LLM providers (OpenRouter)<br/>model set per agent in compose.yml"]
  GH["GitHub<br/>clone / pull / push over HTTPS (GITHUB_TOKEN)<br/>per-agent signed commits → Verified badge"]
  NPM["npm registry · pi.dev/packages<br/>PI_PACKAGES=npm:pi-web-access<br/>pi-git-status · pi-prompt-trigger"]
  HOST -->|"docker compose run"| DOCKER
  HOST -->|"bind mounts · named volumes · env passthrough"| DOCKER
  DOCKER -->|"LLM API calls"| LLM
  DOCKER -->|"git over HTTPS · SSH signing"| GH
  DOCKER -->|"pi install"| NPM
  classDef warp fill:#DBEAFE,stroke:#2563EB,color:#1E3A8A
  classDef files fill:#F1F5F9,stroke:#64748B,color:#334155
  classDef yellow fill:#FEF3C7,stroke:#B45309,color:#92400E
  classDef blue fill:#DBEAFE,stroke:#1D4ED8,color:#1E40AF
  classDef cyan fill:#CFFAFE,stroke:#0E7490,color:#155E75
  classDef green fill:#DCFCE7,stroke:#15803D,color:#166534
  classDef magenta fill:#FCE7F3,stroke:#BE185D,color:#9D174D
  classDef white fill:#FFFFFF,stroke:#64748B,color:#334155
  classDef llm fill:#FFF8EC,stroke:#C08A2D,color:#7A5410
  classDef gh fill:#F2FAF2,stroke:#3C8C4E,color:#256B36
  classDef npm fill:#FFF8EC,stroke:#C08A2D,color:#7A5410
  class WARP warp
  class FILES files
  class FLEET yellow
  class DEV white
  class CODING blue
  class CODING2 blue
  class REVIEW cyan
  class REVIEW2 cyan
  class RESEARCH green
  class PERSONAL magenta
  class LLM llm
  class GH gh
  class NPM npm
  style HOST fill:#F5F9FF,stroke:#4A78B5,color:#2B4C7E
  style DOCKER fill:#F7F4FD,stroke:#6A4FA3,color:#4C3575
  style MACHINE fill:#FBFDFF,stroke:#94A3B8,color:#334155
```

The whole system in one picture: the host runs **Warp** (one tab per agent,
launching through `agent_run.sh`) and, on macOS, the **Pi Agent Fleet** Dock
app; Docker runs eight sandbox containers (image `ghcr.io/didier-durand/pi-sandbox`) from the `pi-agents` compose
project, each with its own
persistent Pi-home volume, its own workspace git
clone, and read-only mounts of this repo's skills/extensions; outside, the
agents talk to the model API (OpenRouter), GitHub (HTTPS auth + SSH commit
signing), and npm (Pi Packages, including this repo's published extensions).

## TypeScript audit

Run daily (05:00 CET) from the dedicated
[pi-fleet-kit-audit](https://github.com/didier-durand/pi-fleet-kit-audit) repo: its CI clones
pi-fleet-kit fresh on every run, audits the extensions for TypeScript security & efficiency
(type-aware ESLint: security, ReDoS, sonarjs), publishes timestamped Markdown reports and a live
summary there. Lint findings never fail the job — the report tables carry the status.
## Machine requirements (portability)

No path in this repo is user-specific: all runtime paths derive from one
environment variable, **`PI_FLEET_KIT_HOME`** — the fleet root directory
(default: the host home). Expected layout under it:

- **`$PI_FLEET_KIT_HOME/pi-fleet-kit/`** — this repo (clone it there)
- **`$PI_FLEET_KIT_HOME/pi-agents/`** — agent workspace clones
- **`$PI_FLEET_KIT_HOME/pi-exchange/`** — watchdog exchange dirs
- **`$PI_FLEET_KIT_HOME/.ssh/pi-agent-signing`** — the agents' signing key

Export `PI_FLEET_KIT_HOME` (in your shell profile or `.env`) to relocate
the whole fleet — e.g. `PI_FLEET_KIT_HOME=/srv/fleet`. The default keeps
the classic layout. Everything else adapts per machine; tool lookup covers
the standard install locations on macOS (`/usr/local/bin`,
`/opt/homebrew/bin`, `$HOME/.docker/bin`) and Linux.

## Per-agent skills

Each agent loads **only the skills assigned to it** — defined in
`compose.yml` per service (mount the skill dir read-only, then pass
`--skill /repo-skills/<name>`, repeatable):

| Agent | Skills |
|---|---|
| `pi-fleet-kit` | `best-practices-github`, `best-practices-python`, `build-skill`, `message-agent` |
| `pi-developer-1` | `best-practices-github`, `best-practices-python`, `message-agent`, `prompt-agent`, `research-web`, `review-dialog`, `review-implementation-plan`, `review-specifications`, `run-task`, `write-implementation-plan`, `write-specifications` |
| `pi-developer-2` | `best-practices-github`, `best-practices-python`, `message-agent`, `prompt-agent`, `research-web`, `review-dialog`, `review-implementation-plan`, `review-specifications`, `run-task`, `write-implementation-plan`, `write-specifications` |
| `pi-coding-1` | `best-practices-github`, `best-practices-python`, `message-agent`, `prompt-agent`, `write-code`, `write-implementation-plan`, `write-pull-request`, `write-ticket` |
| `pi-coding-2` | `best-practices-github`, `best-practices-python`, `message-agent`, `prompt-agent`, `write-code`, `write-implementation-plan`, `write-pull-request`, `write-ticket` |
| `pi-review-1` | `best-practices-github`, `best-practices-python`, `message-agent`, `review-dialog`, `review-pull-request` |
| `pi-review-2` | `best-practices-github`, `best-practices-python`, `message-agent`, `review-dialog`, `review-pull-request` |
| `pi-research` | `best-practices-github`, `best-practices-publishing`, `best-practices-python`, `message-agent`, `research-web` |
| `pi-personal` | `best-practices-github`, `best-practices-linkedin`, `best-practices-publishing`, `best-practices-python`, `best-practices-substack`, `message-agent` |
| `pi-testing-1` | `best-practices-github`, `best-practices-python`, `message-agent`, `prompt-agent`, `run-live-tests`, `write-code`, `write-pull-request`, `write-ticket` |
| `pi-testing-2` | `best-practices-github`, `best-practices-python`, `message-agent`, `prompt-agent`, `run-live-tests`, `write-code`, `write-pull-request`, `write-ticket` |
| `pi-worker-a` | `best-practices-github`, `message-agent`, `run-task`, `write-ticket` |
| `pi-worker-b` | `best-practices-github`, `message-agent`, `run-task`, `write-ticket` |
| `pi-worker-c` | `best-practices-github`, `message-agent`, `run-task`, `write-ticket` |
| `pi-worker-d` | `best-practices-github`, `message-agent`, `run-task`, `write-ticket` |

To change an agent's list: edit that service's two blocks in `compose.yml`
(the mounts under `volumes:` and the `--skill` flags under `command:`), then
relaunch the tab. Skills live in `skills/` and are mounted read-only, so
agents can never modify them; updates flow through `git pull`.

Infrastructure for running [Pi](https://github.com/earendil-works/pi-coding-agent)
coding agents in Docker sandboxes, with reproducible GitHub authentication
mirroring the host's setup.

## Contents

| File | Purpose |
|---|---|
| `compose.yml` | Defines the agent services. The agent roster is the table above (`compose.yml` is the source of truth) — all running the `ghcr.io/didier-durand/pi-sandbox` image (CI-published, public), each with its own persistent Pi-home volume and a bind-mounted workspace under `$PI_FLEET_KIT_HOME/pi-agents/`. |
| `Dockerfile.pi` | Builds the `pi-sandbox` image: Node 24 base, git + ripgrep + GitHub CLI (`gh`, from the official cli.github.com apt repo), Python 3.12 (python-build-standalone, pinned release — satisfies the >= 3.12 requirement of the Substack publishing toolchain) + uv (the fleet's sole Python dependency manager — best-practices-python), **the Docker CLI + compose plugin** (static, pinned — the guard shim in `PATH` fronts it; agents without `DOCKER_HOST` get a clear refusal), **the Google Cloud CLI** (versioned archive, pinned **and checksum-verified** for both architectures, +397 MB uncompressed; the arm archive has no interpreter of its own, so both run on the image's `python3` via `CLOUDSDK_PYTHON`), `pi` installed globally, the entrypoint wrapper below, and a non-root `pi` user (least privilege — the agent runs unprivileged). CI asserts **9 tools** on both arches on main (and on the native arch for every pull request) and publishes it as `ghcr.io/didier-durand/pi-sandbox`. |
| `utils/gen-fleet-registry.sh` | Generates `fleet/agent-registry.md` (the fleet "who does what" table) from `compose.yml`; the `fleet/` directory is mounted read-only into every agent at `/fleet`. |
| `utils/check-extension.sh` · `utils/run-tests.sh` | CI helpers: per-extension sanity gate (manifest, CHANGELOG, tsc, npm-pack tarball, optional live-load smoke test) and unit tests under V8 coverage with a Markdown job summary — each driven by its own GitHub workflow. |
| `utils/entrypoint.sh` | Container entrypoint. Before handing off to `pi`, it configures the agent's git environment from env vars passed by Compose: commit identity (`GITHUB_USER_NAME`/`GITHUB_USER_EMAIL` — per agent: each mounts the shared signing key (`.ssh/pi-agent-signing`; format via the sibling `.format` file — `gpg` imports the mounted key into the boot keyring and signs with the key matching the agent's email; default `ssh`) and commits under its own registered address `durand.didier+pi-<agent>@gmail.com`) and a token-based git credential helper (`GITHUB_TOKEN`) — the container has no keyring, so auth must come from the environment. Warns loudly at start when a credential is empty (the bare `- GITHUB_TOKEN` passthrough passes an unset host var silently as empty — the cause of most "cannot commit" surprises). **Signing is mandatory**: it refuses to boot without the signing key — the full model in [docs/signing-attribution.md](docs/signing-attribution.md). |
| `.env` | Credentials bridge for Compose. Holds **`${VAR}` references only** (e.g. `GITHUB_TOKEN=${GITHUB_TOKEN}`), resolved from the host shell when `docker compose` runs. |
| `.gitignore` | Excludes `.DS_Store`, coverage output and the legacy agent workspace (`finance-agent/`); agent workspaces now live outside this repo in `$PI_FLEET_KIT_HOME/pi-agents/`. |
| `.githooks/pre-commit` | Layered local gate: compose consistency (15 agents), skill-graph consistency, skill/extension version-tag drift (warning; blocking on main), literal secrets in `.env`, `.DS_Store`, secret patterns (tokens, keys, Telegram), the no-PII guard for Telegram handles, and registry freshness. See [Secret-leak guard](#secret-leak-guard-pre-commit-hook). |
| `package.json` | Pi package manifest (see below). |
| `skills/` | Installable Pi skills; each subdirectory holds a `SKILL.md` (Agent Skills spec) — **the tree is the list**, so it cannot go stale. Every skill is versioned, tagged `skill-<name>-<x.y.z>`, and mapped into a dependency graph ([`skills/skill-graph.md`](skills/skill-graph.md)) that the pre-commit hook and CI keep consistent: `apply-pull-request-review`, `best-practices-github`, `best-practices-linkedin`, `best-practices-publishing`, `best-practices-python`, `best-practices-substack`, `build-skill`, `hello-world`, `host-exec`, `message-agent`, `prompt-agent`, `research-web`, `review-dialog`, `review-implementation-plan`, `review-pull-request`, `review-specifications`, `run-live-tests`, `write-code`, `write-implementation-plan`, `write-pull-request`, `write-specifications`, `write-ticket`, plus `run-task` (execute an assigned task end to end and hand the result over as archive + evidence). |
| `extensions/` | Shared Pi extensions (`git-status`, `prompt-trigger` — also published as standalone npm Pi Packages, `pi-git-status` / `pi-prompt-trigger`; `prompt-trigger` 0.8.0 owns the mailbox, including duplicate-reply suppression, and can nudge its own sessions) plus `whitelist-models` (the model allowlist every agent loads) plus `pi-obs` (OpenTelemetry observability: live token/cost footer, `/pi-obs` reports, OTLP export to Jaeger) — see [extensions/README.md](extensions/README.md). |
| `fleet/` | Fleet-level files shared with agents: `agent-registry.md` (the generated who-does-what table), mounted read-only at `/fleet` in every container. |
| `docs/` | Supplementary docs: registering the signing key on GitHub ([register-signing-key](docs/register-signing-key.md)) · commit signing & attribution ([signing-attribution](docs/signing-attribution.md)) · adapting and running the fleet ([Run your own fleet](docs/run-your-own-fleet.md)) · the two-way mailbox dialog ([mailbox-dialog](docs/mailbox-dialog.md)) · letting an agent run commands in other host containers ([host-exec](docs/host-exec.md), design) · the human-to-agent Telegram bridge ([telegram-bridge](docs/telegram-bridge.md), design) · containers for the testing agents ([per-team DinD](docs/dind.md), design) · duplicate replies in the mailbox ([duplicate-replies](docs/duplicate-replies.md), issue + proposal) · reaching the host engine for lab containers ([host-proxy](docs/host-proxy.md), spec) · an agent prompting itself on an interval ([nudge](docs/nudge.md), design) · driving an agent from the host with cron or launchd ([external-triggers](docs/external-triggers.md)) · the model allowlist every agent loads ([whitelist-models](docs/whitelist-models.md), design) |
| `CI.md` | The CI map: all workflows, their triggers, and their success-gated dependency chains. |
| `LICENSE` | MIT license text. |
| `warp/` | The Warp operating layer: one Tab Config per agent (`tab_configs/`), a launch configuration that opens the worker pool as a **tab group** (`launch_configs/workers.yaml`), the launchers (`agent_run.sh`, `agents_start.sh`), an installer for both artifact kinds (`tabs_install.sh`), the tab-group diagnostic (`diagnose-tab-groups.sh`), a fleet diagnostic (`fleet_doctor.sh`), a macOS Dock app builder (`build_fleet_app.sh`), and feature-request drafts (`issues/`). |
| `tests/` | Suites that need no daemon or model: the DinD guard's 76 refusal cases (`docker-guard.test.sh`), the `run-task` record helper (`run-step.test.sh`) and bundler (`run-bundle.test.sh`). |

## Fleet registry

`fleet/agent-registry.md` is the fleet's "who does what" table — generated
from `compose.yml` by `utils/gen-fleet-registry.sh` (compose stays the
single source of truth; never edit the registry by hand). Its columns are
defined by the generator (`utils/gen-fleet-registry.sh`) — profile (`x-profile`
in `compose.yml`), model, telegram, docker daemon, Pi home volume, skills,
extensions, Pi Packages, prompt-trigger state, workspace — and that list is
**not** repeated as an enumeration elsewhere: a generated table's columns are
its generator's business, and a prose copy drifts the moment a column is
added. Every container mounts the whole `fleet/` directory read-only at
`/fleet` (room for future fleet-level files), so **agents can discover the
rest of the fleet** (compose.yml itself is not visible inside containers) —
e.g. the `pi-fleet-kit` agent reads `/fleet/agent-registry.md` when
reconfiguring the fleet. A pre-commit
hook regenerates the registry from any staged `compose.yml` change and
rejects commits that would let the two drift apart.

## Pi package (fetching skills from GitHub)

This repo is a valid [Pi package](https://github.com/earendil-works/pi-coding-agent/blob/main/docs/packages.md):
`package.json` declares the `pi-package` keyword and points Pi's `pi.skills`
manifest at `./skills`, so any agent can fetch its skills directly from this
GitHub repository with:

```bash
pi install git:github.com/didier-durand/pi-fleet-kit@v0.1.0
```

(Git tags and commits are pinned; `pi update --extensions` reconciles the
checkout without moving a pinned ref.)

Inside the Docker sandboxes, agents can do the same — `GITHUB_TOKEN` is
already passed through for git-over-HTTPS auth, so no extra login is needed:

```bash
pi install git:github.com/didier-durand/pi-fleet-kit@v0.1.0
```

Only the resources declared in the manifest (`skills/`) are loaded; the rest
of the repo (compose, Dockerfile, warp configs) is ignored by Pi.

## Community packages on npm

The two extensions are also published as standalone, individually
installable Pi Packages — no fleet-kit infrastructure required:

```bash
pi install npm:pi-git-status      # live git state in the pi footer
pi install npm:pi-prompt-trigger  # file-triggered prompts for a running TUI
```

Both carry the `pi-package` keyword and appear in the Pi package gallery.
See [extensions/README.md](extensions/README.md) for details and the
release workflow.


## Usage

```bash
# Run the agent (pulls ghcr.io/didier-durand/pi-sandbox:latest on first use —
# the package is public, no docker login needed):
docker build -t pi-sandbox -f Dockerfile.pi .

# Run the agent:
docker compose -f $PI_FLEET_KIT_HOME/pi-fleet-kit/compose.yml run --rm pi-personal

# Teardown (deletes volumes and ALL agent state):
docker compose -f $PI_FLEET_KIT_HOME/pi-fleet-kit/compose.yml down -v
```

### Agent workspaces must be git clones

Each agent works in its own independently cloned repository
(`$PI_FLEET_KIT_HOME/pi-agents/<agent>`, mounted as `/workspace`) — the `git-status`
footer extension is inactive otherwise. `warp/agent_run.sh` bootstraps this
at launch: `pi-fleet-kit`'s workspace (a clone of this repo, its natural
domain) is cloned automatically from the origin if missing; other agents'
workspaces are per-project clones only you know, so the launcher warns and
prints the exact `git clone` command when a workspace is not a repo.

### Environment variables passed to agents

| Variable | Sourced from | Used for |
|---|---|---|
| `OPENROUTER_API_KEY` | host env via `.env` reference | Pi's `openrouter` provider |
| `GITHUB_TOKEN` | host env via `.env` reference | `gh` CLI + git-over-HTTPS auth inside the container |
| `GITHUB_USER_NAME` | host env passthrough | git commit author name |
| `GITHUB_USER_EMAIL` | host env passthrough | git commit author email |

If these are exported in your shell, nothing else is needed. `.env` exists as
a fallback so the Compose file documents its own expectations.

> ⚠️ **CAUTION — `.env` must contain references, never literal secrets.**
> This file is tracked in git on purpose, and it can stay safe **only** as
> long as every value is a `${VAR}` placeholder resolved from the host
> environment. Writing a real token (e.g. `GITHUB_TOKEN=ghp_…`) into `.env`
> puts a live credential into git history — an irreversible leak, even in a
> private repo. The pre-commit hook below blocks this, but treat the hook as
> a seatbelt, not a licence.

## Cloud credentials (gcloud)

The image ships the **client**, never a credential. Two ways to give an agent
access, both from the host — pick one per agent:

| Pattern | How | When |
|---|---|---|
| **Service-account key, mounted** | mount the key read-only and set `GOOGLE_APPLICATION_CREDENTIALS=/path/key.json` in that service's `environment` | the agent needs GCP on every task; the key is scoped to a service account, not a human |
| **Activate at start** | mount the key, then `gcloud auth activate-service-account --key-file=/path/key.json` before the task | the agent needs GCP occasionally, and you would rather keep `CLOUDSDK_CONFIG` inside its home volume |

```yaml
# compose service fragment
    volumes:
      - ${PI_FLEET_KIT_HOME:-$HOME}/.gcp/pi-agent-sa.json:/home/pi/.gcp/key.json:ro
    environment:
      - GOOGLE_APPLICATION_CREDENTIALS=/home/pi/.gcp/key.json
```

Rules that follow from the fleet's own:

- **No key in the repo, ever** — `.gcp/` lives under the fleet root on the host,
  like the signing key; the pre-commit secret scan and the no-PII guard cover the
  repository, not your home directory.
- **Scoped, not shared** — one service account per agent (or per pool): the
  attribution that the mailbox and the commit signature give you is worthless if
  every agent acts as the same GCP principal.
- **`CLOUDSDK_CONFIG` is already inside the agent's persistent volume**
  (`/home/pi/.pi/agent/gcloud`, set in the image). This is not cosmetic: an agent's
  **only** persistent path is `/home/pi/.pi/agent` — nothing else under `/home/pi`
  is mounted — so gcloud's default `~/.config/gcloud` would lose every credential
  on the next container recreation. Per-agent by construction, which is also why
  one principal per agent fits.
- **Scope the service account narrowly.** The Docker guard bounds what an agent
  can do *locally*; it bounds nothing about what an authenticated `gcloud` can do
  *in your project*. An agent holding a key acts with that principal's full
  permissions — so grant the few roles the task needs, one account per agent (or
  per pool), and prefer a project you are willing to lose.
- **Verify from inside the container**:
  `docker exec pi-coding-1 gcloud auth list` and
  `docker exec pi-coding-1 gcloud config get-value project`, and confirm the
  config lives in the volume: `docker exec pi-coding-1 gcloud config list
  --format='value(core.account)'` after a restart should still answer.

The client itself is asserted by the image CI (`gcloud version` on both
architectures), so a broken install fails the build, not the agent.

## Secret-leak guard (pre-commit hook)

Every commit is scanned before it lands:

1. **`.env` policy** — any `*TOKEN*/*KEY*/*SECRET*/*PASSWORD*=` line must be
   a `${VAR}` reference, empty, or a quoted placeholder.
2. **All staged files** — checked against known token signatures (`ghp_`,
   `gho_`, `github_pat_`, `sk-or-v1-`, `sk-…`, `AKIA…`, `glpat-`, `xox…`,
   PEM private keys). Matches block the commit; only line numbers are
   reported, never the secret itself.

**Required one-time setup per clone** (git hooks are local config and do not
travel with the repo):

```bash
git config core.hooksPath .githooks
```

Emergency bypass (avoid): `git commit --no-verify`.

## Prerequisites

### Universal (the sandbox itself — no host-side Node/pi needed)

- **Docker + Compose v2**: Docker Desktop (macOS/Windows) or Docker Engine
  with the compose plugin (Linux). The `warp/` scripts also probe the usual
  Docker Desktop install locations (`/usr/local/bin`, `/opt/homebrew/bin`,
  `$HOME/.docker/bin`, `/usr/bin`), so launcher contexts with a minimal `PATH`
  work too. Where available, **Docker Desktop is a nice addition** beyond
  the engine itself: its GUI makes it efficient to inspect, start/stop and
  read logs of the agent containers without leaving the desktop.
- **The repo at `$PI_FLEET_KIT_HOME/pi-fleet-kit`** — the one path convention other files
  depend on (see [Machine requirements](#machine-requirements-portability)).
- **Credentials in the host shell** (the tracked `.env` holds only
  `${VAR}` references — the real values must be exported):
  `OPENROUTER_API_KEY`, `GITHUB_TOKEN`, `GITHUB_USER_NAME`,
  `GITHUB_USER_EMAIL`.
- **The sandbox image**: pulled from GHCR by default
  (`ghcr.io/didier-durand/pi-sandbox:latest` — CI-built and verified on
  every push, public package). To build and run a local image instead:
  `export PI_SANDBOX_IMAGE=pi-sandbox - **The sandbox image built once**:- **The sandbox image built once**: docker build -t pi-sandbox -f Dockerfile.pi .`
  `docker build -t pi-sandbox -f Dockerfile.pi .`
  (CI also publishes it as `ghcr.io/didier-durand/pi-sandbox`, multi-arch
  and verified on every push — private package for now; switching the
  fleet to it later is a one-line change per service.)
- **Git hooks configured once per clone**:
  `git config core.hooksPath .githooks`
- **Packages float to their latest version at boot**: the entrypoint runs `pi update --extensions` before `pi` starts (~0.2 s when current), so agents always run the newest package and Pi never prints *"Package Updates Available"*. Best effort — an offline boot warns and continues with the installed version. `PI_PACKAGE_UPDATE=0` skips it.
- **Network access** at first launch: npm registry (the `PI_PACKAGES`
  auto-install of `pi-web-access`) and the model API.
- **Agent workspaces as git clones** under `$PI_FLEET_KIT_HOME/pi-agents/` (`git-status` is
  inactive otherwise) — see [Agent workspaces must be git
  clones](#agent-workspaces-must-be-git-clones).

### Warp terminal (the intended operating layer)

- [Warp](https://www.warp.dev) — available for macOS, Windows, and Linux
  (x64/ARM64).
- `warp/tabs_install.sh` then puts one tab config per agent into Warp's
  per-platform config directory (auto-detected on all three platforms).
- Every tab launches the agent through `warp/agent_run.sh`, which enforces
  **one instance per agent** (heartbeat claim, orphan healing, fixed
  container names) — plain `docker compose run` bypasses that discipline
  and is the headless fallback, not the primary interface.

### macOS capstone — the "Pi Agent Fleet" Dock app (optional)

- Built by `warp/build_fleet_app.sh` into `$HOME/Applications`: one Dock icon
  for the whole fleet (running-dot while agents are up, click-while-running
  convergence via `agents_start.sh`).
- Requires the Xcode Command Line Tools (`xcode-select --install`) for
  `swiftc`; without them it degrades to a basic osacompile launcher without
  the dot or click-while-running behavior.
- Linux/Windows: use the Warp tabs directly; the app is macOS-only.
