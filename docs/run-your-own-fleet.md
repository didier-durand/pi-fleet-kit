# Run your own fleet

`pi-fleet-kit` ships with an executable proof that the fleet comes up **exactly as configured** on a bare machine: the [`prompt-trigger-fleet-test`](../.github/workflows/prompt-trigger-fleet-test.yml) CI workflow clones nothing but this repo on a clean GitHub runner, sets three environment variables, and brings the whole fleet up — every agent + the observability backend — with the **stored `compose.yml` unmodified**. Every agent gets a real prompt, a real LLM round-trip, and its telemetry is captured and asserted.

This doc walks the same path for your own machine: what the workflow does, why each step exists, and what you change to make the fleet yours. When you are done you will have the same guarantee CI has: agents that answer, a backend that captures, and a way to verify both.

---

## 1. Prerequisites

| Requirement | Notes |
|---|---|
| Docker + compose v2 | The fleet is one compose project (`name: pi-agents`). |
| A model API key | `OPENROUTER_API_KEY` in the examples — any pi-supported provider key works if you change the model IDs. |
| GitHub credentials (optional) | `GITHUB_TOKEN`, `GITHUB_USER_NAME`, `GITHUB_USER_EMAIL` — only if the agents should push with your identity. |
| pi-fleet-kit repo | `git clone` it under a fleet root (see below). |

## 2. One-time setup — the fleet root

Everything derives from **`PI_FLEET_KIT_HOME`** (defaults to your host home; export it to relocate the whole fleet). Three siblings live there:

```
$PI_FLEET_KIT_HOME/
├── pi-fleet-kit/          ← this repo (compose, extensions, skills, warp configs)
├── pi-agents/<agent>/     ← per-agent workspace git clones (created by the agents)
├── pi-exchange/<agent>/   ← mailbox/watchdog dirs per agent
└── .ssh/                  ← pi-agent-signing: the agents' signing key (mounted read-only)
```

**One gotcha the CI workflow encodes explicitly:** the `pi-exchange/<agent>/` directories must **pre-exist and be owned by YOU** before the first bring-up. Docker otherwise auto-creates missing bind-mount sources as **root**, which locks `send.sh` (and the agents) out of the maildirs. Reproduce the CI step:

**Same class of silent failure, different victim:** every bind-mount source must **exist as a file/dir on the host** before the container starts — Docker auto-creates missing ones (as empty dirs). A signing key mounted from a nonexistent host file surfaces as an empty *directory* inside the agent, and the entrypoint now refuses to boot with exactly that diagnosis. Check `ls -la ~/.ssh/pi-agent-signing` if signing fails.

```bash
for a in $(utils/list-agents.sh); do
  mkdir -p "$PI_FLEET_KIT_HOME/pi-exchange/$a"
  mkdir -p "$PI_FLEET_KIT_HOME/pi-agents/$a"      # the workspace bind source
done
```

Then export the credentials in your shell (or hardcode them in `.env` — it is a committed passthrough template resolving `${VAR}` from the host environment):

```bash
export OPENROUTER_API_KEY=…            # model access
export GITHUB_TOKEN=…                  # optional
export GITHUB_USER_NAME=… GITHUB_USER_EMAIL=…
# personal-agent credentials follow the same pattern (used only by pi-personal):
export X_ACCESS_TOKEN=… X_REFRESH_TOKEN=… X_CLIENT_ID=… X_CLIENT_SECRET=… SUBSTACK_COOKIES=…
```

## 3. Adapt the fleet to your needs

### 3.1 The agent recipe

Each agent is one compose service block. The fleet roster comes from
`utils/list-agents.sh`, which selects services that mount a **`/workspace`**
bind — so infrastructure such as a `pi-dind-1` daemon is excluded by
definition, not by name. That makes the mount path a **contract**: an agent
that mounts its workspace elsewhere silently vanishes from the roster (and
from the exchange-dir setup), and any infrastructure service that mounts
`/workspace` would be counted as an agent. To **add an agent**, copy a block and touch four things:

| Element | What to change |
|---|---|
| `image` | Keep `${PI_SANDBOX_IMAGE}` (defined in `.env`, no compose-side fallback) — one shared image, per-agent isolation comes from volumes. |
| `volumes` | A **dedicated named volume** for the Pi home (`my-agent-home:/home/pi/.pi/agent`) so sessions/auth never mix; a workspace bind-mount; exchange mount only if it must exchange. |
| `environment` | `PI_OBS_ENABLED=0/1` (telemetry export), `PI_TRIGGER_DIR=/exchange/<name>` (only when the mailbox bridge is wanted). |
| `command` | The full pi invocation: `--model`, `--extension`, `--skill` flags. |

Keep the `depends_on: *otlp-depends` alias — it is what makes any agent run pull the telemetry backend up first.

To **remove** an agent, delete its block (and optionally its named volume). To **rename**, rename the service key — the service name IS the agent identity (exchange dir, workspace clone, container name all follow).

### 3.1b Changing the entrypoint requires a new image

`utils/entrypoint.sh` is **baked into the image** (`COPY … /usr/local/bin/entrypoint.sh`),
so editing it does nothing until a new image is built and the container is
recreated — `git pull` and a tab refresh are not enough (tab configs only
describe how a tab is opened). The sequence is:

```bash
gh workflow run build-sandbox-image.yml          # or wait for the automatic run
docker pull ghcr.io/didier-durand/pi-sandbox:latest
docker rm -f <agent> && docker compose up -d <agent>
docker logs <agent> 2>&1 | head -20              # the [entrypoint] lines
```

The launcher (`agent_run.sh`) pulls `latest` on every launch, so reopening a
tab is usually enough — but a container still claimed by an open tab keeps
running the old entrypoint until it is closed or recreated.

### 3.2 Model, extensions, skills

Per agent, in its `command:`:

- **Model**: `--model ${PI_FLEET_MODEL_1}` → any pi-supported model ID. The flag is a single fleet-wide knob with no compose-side fallback: set `PI_FLEET_MODEL_1` in `.env` (provider is the `provider/` prefix) and roll every agent with `docker compose up -d --force-recreate` — Pi home volumes persist, so auth and sessions survive and `--continue` resumes the newest session under the new model. CI proves the round-trip through OpenRouter with `OPENROUTER_MODEL` from a repo variable.
- **Per-agent override (A/B)**: a service can interpolate a different knob — the fleet runs a two-model A/B with `PI_FLEET_MODEL_2` (DeepSeek V4.1 Flash, same price band, higher intelligence index) on `pi-coding-2` and — deliberately crossed for the cascade — `pi-review-1` (the reviewer runs a different model family than the coder it reviews). `pi-review-2` keeps `PI_FLEET_MODEL_1`. A third slot, `PI_FLEET_MODEL_3` (Mistral 5 Nano), is held by the four `pi-worker-*` agents alone — the worker pool is where long-running, high-volume, tool-driven work goes, so it gets its own model that can be changed without touching any agent pool. Compare the models live in Jaeger: filter traces by agent service and `gen_ai.request.model`; `pi.cost.total` is on every `pi.model` span, so cost per model is queryable too.
- **Extensions**: `--extension /repo-extensions/<ext>/index.ts` — the repo is mounted read-only at `/repo-extensions`, so every agent is one git pull away from extension updates. `git-status` and `pi-obs` are loaded on every fleet agent.
- **Skills**: `--skill /repo-skills/<name>` — the `skills/` tree is mounted per agent; give each agent only the skills it needs.

### 3.3 Telemetry: one collector, two configs

Agents export to `http://otlp-jaeger:4318` — a **network alias** owned by the `otlp-collector` service. You never edit agent endpoints; the backend behavior is env-selected:

| Environment | Config | Behavior |
|---|---|---|
| Host (default) | `otelcol-watchdog.yaml` | Fan-out to Jaeger (UI + storage) **and** a permanent file archive (`/data/otel-archive.jsonl`, the watchdog's source). |
| CI / headless verification | `OTELCOL_CONFIG=otelcol-capture.yaml` | File-only capture to a named volume — push-based, deterministic assertions on raw OTLP. |

Enable/disable per-agent telemetry with `PI_OBS_ENABLED`; the pi-obs footer's error counters (`exporter faults`, `drop events`, `faulted hooks`) are your live health signal.

### 3.4 The mailbox bridge (active on every agent)

The bridge is wired **per agent**: the exchange-tree mount (`pi-exchange:/exchange`), the `prompt-trigger` extension, the `message-agent` + `prompt-agent` skills and `PI_TRIGGER_DIR=/exchange/<agent>` (its basename = its mail id). Active on **every agent** in this fleet (each service sets `PI_MAILBOX=1`; the entrypoint derives `PI_TRIGGER_DIR` from the service identity). To re-dormant an agent, remove its `PI_MAILBOX=1` line (the extension stays loaded but never polls, sends or receives; the pre-flight in the message-agent skill reports it) — then re-activate by adding the line back.

What a requester can rely on, beyond delivery:

- **Two-way by design.** A reply is written by the receiving extension, correlated
  to the request, so a delegation cascade (plan → code → review) closes its loop
  without polling. The work-order contract is the `prompt-agent` skill; the send
  path is `message-agent`.
- **One request, one reply.** Duplicate replies for the same correlation inside
  `PI_REPLY_DEDUPE_WINDOW` (default 120 s) are suppressed **fail-open** — a
  doubtful case always sends, because a swallowed reply breaks a dialog while a
  duplicate only wastes a turn. The suppression is logged in the answering
  agent's session; the duplicate is not injected into the requester's turn, but
  the envelope is still recorded, so bookkeeping stays truthful.
  Design, evidence and the rejected alternatives: [duplicate-replies](duplicate-replies.md).
- **Evidence travels with the answer.** An agent that runs a task
  (`run-task`) hands back two archives over `/exchange` — the deliverable and
  the full record — because a peer **cannot read your workspace**: each agent
  mounts only its own `pi-agents/<agent>`.

### 3.5 Docker for the testing agents (optional, and gated)

Only the two testing agents and the four workers get a Docker endpoint, each
pointing at **its own team's** daemon (`pi-dind-1`/`pi-dind-2`, each on its own
network so no other agent can even resolve it). Inside the container, `docker` is
the guard shim: it enforces an attachment matrix (your own workspace only, no
`container:<peer>`, no `--privileged` or added capabilities, no `compose`),
prefixes names and volumes with your agent id, and refuses anything outside it.
`PI_DIND_TEAM` declares the home team the boundary check compares against — needed
because the worker pool's names carry no numeric suffix.

The boundary is the **network**, not the guard: an agent cannot reach a daemon it
is not wired to. Full design, the attachment matrix and the recorded exception
(`docker:dind` runs privileged because rootless cannot start on hosted runners):
[per-team DinD](dind.md).

## 4. First bring-up

```bash
cd $PI_FLEET_KIT_HOME/pi-fleet-kit
docker compose up -d                  # backend only if you name services: up -d otlp-collector
docker compose run --rm pi-fleet-kit  # one agent interactively
```

Order does not matter for the backend: every agent's `depends_on` pulls `otlp-collector`, `jaeger` and `otel-watchdog` up automatically on the first agent run. Jaeger's UI lands on http://localhost:16686.

## 5. Verify — the CI way

Two suites need neither a daemon nor a model, so they run anywhere — on your
machine too:

```bash
bash tests/docker-guard.test.sh     # 76 refusals: the DinD guard's whole matrix
bash tests/run-step.test.sh         # the run-task record survives interruption
bash tests/run-bundle.test.sh       # bundles withhold secrets, require the report
utils/check-compose-consistency.sh  # every agent: identity, mount, flag, mailbox
```


The workflow's checks are exactly what you should run after adapting the config:

**Round-trip per agent** (piped stdin + no TTY → pi runs print mode; compose `command:` stays unmodified):

```bash
echo "Reply with exactly: OK" | docker compose run -T pi-coding-1 | tail -5   # expect OK
```

**Backend health** (the collector's own health-check extension):

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:13133   # expect 200
```

**Docker-level proof**: run the agent **without `--rm`** once and read the state:

```bash
docker compose ps -a     # agent → Exited (0) ran to completion; otlp-collector → Up
```

**Telemetry assertion** (CI-mode, deterministic): with `OTELCOL_CONFIG=otelcol-capture.yaml`, raw OTLP lands in the capture volume — `docker compose cp otlp-collector:/data/otel-capture.jsonl - | tar -tvf -` or `docker compose exec otlp-collector head /data/otel-capture.jsonl`. On the host, use the Jaeger UI or the watchdog:

```bash
docker compose logs -f otel-watchdog
```

## 5b. Verifying a rollout — three commands, and one warning

**Your checkout is not the fleet's view.** Every agent runs what the *host mounts* serve:

```
${PI_FLEET_KIT_HOME}/pi-fleet-kit/extensions  →  /repo-extensions  (extension CODE — loaded at session start)
${PI_FLEET_KIT_HOME}/pi-fleet-kit/fleet       →  /fleet            (the guard — re-read on every docker call)
${PI_FLEET_KIT_HOME}/pi-fleet-kit/skills/<n>  →  /repo-skills/<n>  (skills — read on demand, advertised at session start)
```

So `git pull` in *your* working copy proves nothing about what an agent loads unless that copy **is** the
one compose mounts — and for a maintainer it usually is not (their `/workspace` is their own clone).

```bash
# 1. the extension code the fleet mounts (any agent, or the host path itself)
grep -m1 '"version"' /repo-extensions/prompt-trigger/package.json

# 2. the guard that is actually executing (digest, no daemon needed)
docker guard-version            # compare with: sha256sum fleet/docker-guard.sh

# 3. a skill the fleet mounts
grep -m1 '^Skill version:' /repo-skills/build-skill/SKILL.md
```

**What each answer needs to become live:**

| Changed | Becomes live on |
|---|---|
| the guard (`/fleet`) | a host `git pull` — nothing else: it is re-read per `docker` call |
| extension code (`/repo-extensions`) | host `git pull` **and** a session start (its code is exec'd once per session) |
| skill content | `/pi-trigger reload`, or the next session — the files are read on demand, the *advertised list* at start |
| `compose.yml` / env / grants | a **recreate** — grants live in environment variables |

**A receipt that cannot be faked:** extension-built reply ids carry a 6-hex tail
(`msg-<ms>-<pid>-<hex>`). A reply without it means the session is running code older than that build — whereas
a **request** id comes from the mounted `send.sh` script and carries the tail even on an old session. Judge a
rollout by a reply, never by an order the agent sends.

> **When two observers disagree about a mounted tree, compare the same path inside both containers before
> forming a theory.** Twice in one day a claim was measured against the wrong artefact — a maintainer's checkout
> instead of the mount — and twice the disagreement dissolved when both sides ran the same `grep` on the same
> path.

## 6. Warp tabs (optional but recommended)

The `warp/` directory carries one `tab_configs/*.toml` per agent (color + `agent_run.sh <agent>`), `tabs_install.sh` to install them, `agents_start.sh`, and a macOS fleet app builder. Adding an agent to the fleet means adding one tab config so it gets a dedicated Warp tab — see [warp/README.md](../warp/README.md).

## 7. House rules

- ⚠️ **Never `docker compose down -v`** on this project — it deletes the permanent OTLP archive and the watchdog state along with agent homes. Plain `docker compose down` keeps volumes.
- Agent containers are long-lived state; the telemetry volumes are append-only archives.
- The fleet test is round-based where LLM nondeterminism matters (an answer's *content* can vary; the CI assertions tolerate it by retrying up to 3 rounds) — apply the same tolerance to your own scripts.
- When kicking an agent that must **consume** a mailbox delivery, the turn must outlast container startup (~2.5 s) + the 1.5 s tick — give the LLM a long task (CI uses a 400-word essay), or the run exits before the first tick fires.
