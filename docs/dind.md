# Per-team DinD: build/run containers from inside the fleet

> **Status: design — nothing is wired yet.** No agent carries a `DOCKER_HOST`
> in `compose.yml`; the registry's "Docker daemon" column reads "—" for every
> agent. The diagram below is the target state, not the current one.
>
> The testing agents need the **real** Docker CLI — `run`, `create`, `exec`,
> `rm`, `build` — not an allowlist. The answer is one **private daemon per
> team**, reachable only by that team's testing agent. No host socket, no
> daemon API to the host, no `--privileged` on the agents themselves.

## Why not the alternatives

| Option | Verdict | Reason |
|---|---|---|
| Host socket (`/var/run/docker.sock`) | ❌ | root-equivalent: one injected `curl` to the socket owns the host |
| `DOCKER_HOST=tcp://host:2376` (host daemon) | ❌ | same power, plus a listening port on the host |
| Forced-command gateway with an allowlist | ❌ **for these verbs** | `run`/`build`/`exec` are the escape itself: `-v /:/host`, `--pid host`, buildkit running Dockerfile `RUN` lines as host root. Argument filtering is unbounded and fails open |
| DinD **per agent** | ✅ but costly | 9 daemons, 9 image caches, 9 storage volumes |
| **DinD per team** | ✅ **chosen** | two daemons; isolation exactly where the fleet already draws it |
| DinD fleet-wide | ⚠️ | one daemon means any agent can `exec` into another's containers and read its mounted workspace |

Per-team is the topology that matches `message-agent` §Team boundaries: agents
of a team may exchange work anyway, so sharing a daemon among them adds no new
trust; **across** teams the daemons are separate, so the boundary is
structural rather than conventional.

## Topology

```text
team 1:  pi-testing-1 ──DOCKER_HOST──► pi-dind-1  (its own daemon, storage, cache)
         pi-worker-a, pi-worker-b ──► pi-dind-1     (their HOME team's daemon)
team 2:  pi-testing-2 ──DOCKER_HOST──► pi-dind-2
         pi-worker-c, pi-worker-d ──► pi-dind-2
others:  no DOCKER_HOST — no route to any daemon
```

Only the testing agents are connected **for now**: they are the ones that
build images and run containers as part of verification. Adding another agent
later is one environment line — but it must be a decision, not a default,
because everything in the daemon becomes reachable to it.

## Compose wiring

```yaml
  # one daemon per team, named like everything else in the fleet. It is
  # infrastructure, not an agent: it mounts no /workspace, so utils/list-agents.sh
  # (used by the fleet test) does not select it — agents are detected by what
  # they mount, never by a name prefix.
  pi-dind-1:
    container_name: pi-dind-1
    image: docker:dind-rootless        # see "privilege" below
    volumes:
      - pi-dind-1-data:/var/lib/docker
      # every agent workspace, at the SAME path the agents see: Docker
      # resolves -v on the DAEMON's filesystem, not the client's
      - ${PI_FLEET_KIT_HOME:-$HOME}/pi-agents:/pi-agents
    restart: unless-stopped

  pi-dind-2:
    container_name: pi-dind-2
    image: docker:dind-rootless
    volumes:
      - pi-dind-2-data:/var/lib/docker
      - ${PI_FLEET_KIT_HOME:-$HOME}/pi-agents:/pi-agents
    restart: unless-stopped

  pi-testing-1:
    environment:
      - DOCKER_HOST=tcp://pi-dind-1:2375    # ← the capability
      - PI_DIND=1                           # ← the marker: "you are in DinD"
    depends_on:
      - pi-dind-1

  pi-testing-2:
    environment:
      - DOCKER_HOST=tcp://pi-dind-2:2375
    depends_on:
      - pi-dind-2
```

Top-level volumes: `pi-dind-1-data`, `pi-dind-2-data`.

## The one image change

The sandbox image needs the **docker CLI** (`docker-ce-cli` plus
`docker-compose-plugin`, or the static binary):

```dockerfile
RUN apt-get update && apt-get install -y --no-install-recommends \
      docker-ce-cli docker-compose-plugin && rm -rf /var/lib/apt/lists/*
```

Because the entrypoint and the image move together, this follows the rebuild
cycle in `run-your-own-fleet.md` §3.1b: CI build → `docker pull` → recreate
the container. The toolchain smoke gains an eighth tool (`docker --version`).

**How the guard knows an agent's team.** It reads `PI_DIND_TEAM` when the
compose file sets it, and only falls back to a numeric name suffix otherwise.
The declaration exists because the worker pool is named with letters
(`pi-worker-a`…`pi-worker-d`): without it the guard would classify a worker as a
cross-cutting role and let it reach **any** daemon — the check would have
silently degraded to *allow*, which is the one failure mode a boundary check must
not have. With it, a mis-wired worker is refused loudly:

```text
refusing: pi-worker-a (home team 1) is wired to a daemon of another team (tcp://pi-dind-2:2375)
```

**The worker pool.** The four `pi-worker-*` agents also carry `DOCKER_HOST`, each
pointing at its **home team's** daemon (`a`,`b` → `pi-dind-1`; `c`,`d` →
`pi-dind-2`). They are the fleet's long-task executors, and long tasks are
usually container work.

This creates one deliberate asymmetry with the team boundary: a worker accepts
work orders from **any** team, but it always executes Docker on its **home
team's** daemon. So team 2 dispatching a container task to `pi-worker-a` puts the
containers on team 1's daemon — visible in team 1's `docker ps`, counted against
team 1's storage. That is the capacity-ownership model (the profile says *home
team N*), not a leak: the isolation that matters — *no agent reaches a daemon it
was not wired to* — still holds exactly, because the wiring is per-daemon network
membership. A team that needs its container work to stay inside its own daemon
dispatches to its own home workers.

## Status: the six Docker-capable agents now use the host-daemon profile

As of 2026-12-24 the six agents that can run containers are wired to a **socket
proxy** in front of the host engine, in **write mode**: the two testers to their
team's proxy, and the four `pi-worker-*` to a pool proxy of their own (they are
team-independent, so a team's proxy would tie pool capacity to that team), because the pentest
workflow must `exec` into and copy files from lab containers that a per-team
daemon cannot see. [host-proxy.md](host-proxy.md) is the spec and the flag table.

The design below is still the reference for what the guard enforces and why the
boundary is the network; the two per-team daemons remain in compose behind
`profiles: ["dind"]` as the documented rollback path:

```bash
docker compose --profile dind up -d pi-dind-1     # then re-wire the agents' DOCKER_HOST
```

What changed in the security posture, stated without decoration: those six agents
can now create, exec into and remove containers **on the host engine**. The proxy's
API-section filter and the guard's attachment matrix are the only limits, and the
guard is client-side. The nine agents without a Docker endpoint are unaffected.

## Worked example — pi-testing-1

```bash
# which daemon am I on? worth stating once: it is NOT the host's
docker version --format '{{.Server.Version}}'

# the trivial proof
docker run --rm alpine ls /
#   bin dev etc home lib media mnt opt proc root run sbin srv sys tmp usr var

# the real work: run something against its own workspace
docker run --rm -v /pi-agents/pi-testing-1:/src -w /src alpine ls -la
```

Naming convention (needed because a daemon is shared inside a team):

```bash
docker build -t pi-testing-1-app-tests .          # tags are per-daemon, so prefix
docker run --rm --name pi-testing-1-alpine-ls alpine ls /
```

**`docker compose` is refused** by the guard for now (see Limits): a compose
file declares mounts, privileges and namespaces — exactly what the guard
constrains — and injecting `-p` is not validation. Multi-container work is done
with explicit `run`/`build` until a compose validator exists.

A tiny wrapper injects the prefix automatically, so the agent cannot forget
it; the convention is what keeps two agents of the same team from colliding
on tags, names and compose projects. **Where it lives**: `fleet/docker-guard.sh`, **not** in a skill directory.
`fleet/` is mounted read-only into *every* agent at `/fleet` by construction,
so the guard reaches any agent that ever gets a `DOCKER_HOST` — whereas a
skill-directory script would only reach the agents that happen to carry that
skill, which is exactly the capability-without-guard split the guard exists to
prevent. **Until it ships, neither the prefix nor the team guard is enforced**:
both are documentation, and this section is the specification for
implementation step 5.

## Wiring another agent (the procedure)

The wiring is one environment line; the *decision* is the suffix rule.

```yaml
  pi-coding-1:                       # ← team 1 agent
    environment:
      - DOCKER_HOST=tcp://pi-dind-1:2375
    depends_on:
      - pi-dind-1
```

Three conditions, in this order:

1. **Same team.** The agent's name suffix must match the daemon's suffix
   (`pi-*-2` → `pi-dind-2`). Wiring a team-2 agent to `pi-dind-1` hands it
   `exec` and `rm` over team-1's containers and read access to their mounted
   workspaces — the team boundary is then enforced by nothing.
2. **The prefix wrapper is in place.** With more than one agent per daemon,
   `docker build -t app-tests .` from two agents is one tag and one silent
   overwrite. The wrapper that injects `pi-<agent>-` into image tags,
   container names and compose projects must exist *before* the second agent
   is wired.
3. **The table below gains a row.** The daemon's reach is a security fact:
   it is written down, not remembered.

### Wired agents — recorded in the generated registry

The record is **`fleet/agent-registry.md`'s "Docker daemon" column**, not a
hand-maintained table here: the registry is generated from compose by
`utils/gen-fleet-registry.sh` and the pre-commit hook refuses a stale one. A
`DOCKER_HOST` line added without regenerating therefore fails the commit —
which is the only kind of record that does not drift.

### How the guard is actually invoked (the `PATH` shim)

A check nobody calls enforces nothing. The guard is therefore **wired into the
command itself**: the image ships `/usr/local/bin/docker` as a shim that runs
the guard, injects the agent's prefix, and then executes the real CLI
(`/usr/bin/docker` from `docker-ce-cli`). `/usr/local/bin` precedes `/usr/bin`
in `PATH`, so an agent typing `docker …` goes through it — no discipline
required, nothing to remember.

```text
agent:  docker build -t app-tests .        (the only thing it ever types)
  ↓ /usr/local/bin/docker  (the shim)
  1. guard:   DOCKER_HOST is tcp://pi-dind-<my team>:2375, else refuse
  2. prefix:  build -t app-tests → -t pi-testing-1-app-tests
  3. exec:    /usr/bin/docker build -t pi-testing-1-app-tests .
```

What the shim prefixes, and what it refuses:

| Verb | Shim behaviour |
|---|---|
| `build -t <tag>` | tag becomes `pi-<agent>-<tag>` (idempotent: an already-prefixed tag is left alone) |
| `run`, `create` | `--name` prefixed; **no `--name`** → one is generated (`pi-<agent>-<random>`) |
| `compose …` | `-p pi-<agent>` added unless already present |
| `rm`, `rmi`, `exec`, `logs`, `stop`, `start`, `restart`, `inspect` | the **target must already be `pi-<agent>-*`** — touching a peer's containers is refused, which is what keeps a shared daemon honest inside a team |
| anything it cannot parse | **refused** (fail-closed), with the expected shape |

An agent with **no** `DOCKER_HOST` gets `refusing: this agent is not wired to a
daemon` — which is the accurate answer, and better than *"Cannot connect to the
Docker daemon"*.

Two consequences to accept:

1. **`docker` is no longer the stock CLI.** The toolchain smoke must assert
   both that the shim exists and that it delegates (`docker --version` through
   the shim equals the real CLI's version), otherwise a broken shim would look
   like a broken Docker.
2. **The skill explains, the shim enforces.** `run-live-tests` still documents
   *why* names are prefixed and *when* to prune; that text is guidance, not the
   mechanism.

### The guard (explicit parse, no compose keys)

**The daemon must be named `pi-dind-<team>` and listen on 2375** — that is the
contract the guard enforces, stated here so nobody discovers it by being
refused. A suffix-less daemon (`dind`), a unix socket, a decorated name
(`pi-dind-1-backup`) or a different port is refused: fail-closed, because an
unparseable endpoint is an endpoint whose team nobody can check — and a wrong
port would otherwise surface as a TLS/handshake error that reads like a network
fault.

```bash
if [[ ! "${DOCKER_HOST:-}" =~ ^tcp://pi-dind-([0-9]+):2375$ ]]; then
  echo "refusing: DOCKER_HOST must be tcp://pi-dind-<team>:<port> (got: ${DOCKER_HOST:-unset})" >&2
  exit 1
fi
daemon_team="${BASH_REMATCH[1]}"
case "${PI_AGENT_ID:-}" in
  *-[0-9]) my_team="${PI_AGENT_ID##*-}" ;;
  *)       my_team="" ;;                  # cross-cutting role: no team, any daemon
esac
[[ -z "$my_team" || "$my_team" == "$daemon_team" ]] || {
  echo "refusing: $PI_AGENT_ID is wired to a daemon of another team ($DOCKER_HOST)" >&2
  exit 1
}
```

Its test table — the cases that matter, including the ones the first draft got
wrong by parsing with `##*-`:

| `DOCKER_HOST` | parsed team | result |
|---|---|---|
| `tcp://pi-dind-1:2375` | `1` | allow (team 1) / refuse (team 2) |
| `unix:///var/run/docker.sock` | — | refuse: not a `pi-dind-<team>` endpoint |
| `tcp://dind:2375` | — | refuse: daemon has no team |
| `tcp://pi-dind-1-backup:2375` | — | refuse: decorated name |
| `tcp://pi-dind-01:2375` | `01` | allow only for an agent named `*-01` |
| `tcp://pi-dind-1:2376` | — | refuse: wrong port (the wiring says 2375) |
| unset | — | refuse: no route configured (see the failure mode below) |

### The boundary is the network, not the guard

The guard is a **client-side shim**: it constrains what the *wired agent's CLI*
asks for. It cannot constrain the daemon's **API**, so any container that can
reach `pi-dind-<team>:2375` can drive it directly with `curl` — and a privileged
daemon would then hand out host devices.

The real boundary is therefore **network isolation**: `pi-dind-1` lives only on
`dind-1-net`, where the only other member is `pi-testing-1`. `pi-coding-1`,
`pi-review-1` and the rest are on `default` and **cannot resolve the daemon at
all**. The guard then does what it can honestly do — keep the wired agent from
asking for something it should not — and the daemon is protected by not being
reachable.

That split also fixes the earlier wording: *"the mitigation is the guard"* was
true for one client and false for the fleet.

**Finding (2026-12-22, dind-smoke run 51001678065).** `docker:dind-rootless`
does not start on a GitHub-hosted runner:

```
[rootlesskit:parent] error: failed to start the child: fork/exec /proc/self/exe: operation not permitted
```

rootlesskit needs unprivileged user namespaces, which the hosted runner kernel
does not grant. Since CI is where this design is exercised, the fleet ships the
**privileged** daemon and records it as the exception the table anticipates —
the mitigation being the guard, which refuses `--privileged`, `--device`,
`--cap-add`, `--security-opt` and any bind outside the agent's own workspace.
If the host later gains unprivileged user namespaces, switch the image back and
delete this paragraph.

## Privilege — the honest choice

| Variant | Daemon flags | Blast radius | Notes |
|---|---|---|---|
| `docker:dind-rootless` | `--security-opt seccomp=unconfined` (apparmor likewise), cgroup v2 | **the user namespace** | preferred — **but it does not start on GitHub-hosted runners** (see the finding below) |
| `docker:dind` | `privileged: true` | **host-equivalent** | **shipped**, as a recorded exception with the operator's sign-off |

**Why the privileged variant is host-equivalent, not "one kernel exploit
away".** Inside a privileged daemon, an agent can run:

```bash
docker run --rm --privileged -v /dev:/dev --pid host alpine sh
```

The nested container receives the **daemon's** `/dev`, which is the host's
`/dev`, and the host's PID namespace. That is host device and namespace access
**by configuration** — no exploit, no race, nothing to patch. So the privileged
variant must be treated as "the agent has operator power over this host", and
recorded as such; rootless is the default we ship.

Either way the **agent** containers stay unprivileged — only the daemon carries
flags, and agents reach it only through the Docker API, never a shell.

## Operational gaps to close before wiring a second agent

1. **Registry pull limits.** Anonymous Docker Hub pulls are rate-limited per
   IP; a fleet that rebuilds repeatedly hits the ceiling and the failure looks
   like a network flake. Two ways out, with different costs: authenticate the
   pull — which puts a **credential inside the daemon**, a container agents can
   `exec` into — or run a **pull-through mirror**, which keeps the credential
   out of the fleet entirely. The mirror is the better default; if you
   authenticate, treat the daemon as holding a secret.
2. **No storage cap.** The daemon volumes live on the host's disk: a runaway
   build can fill it and take the whole fleet down. The portable mitigation is
   a **monitored threshold plus a hard prune** (`docker system prune -af
   --filter until=24h`, alerted above a size you pick). `--storage-opt size=`
   is *not* portable — it needs an xfs backing store with project quotas and is
   unsupported on Docker Desktop/macOS, so it is an optional hardening on a
   Linux host, never the plan.
3. **`docker compose` is not available yet.** The guard refuses it: a compose
   file can declare `privileged: true`, `cap_add`, host namespaces or a bind of
   `/etc`, and none of that passes through the guard's checks. When compose
   support returns it will need a validator that reads the file — and the path
   rule will be the one below, because compose splits paths in two:

   | What | Resolved by | Path |
   |---|---|---|
   | the compose **file** | the **client** (the agent) | `/workspace/compose.yml` |
   | **volume sources** inside it | the **daemon** | `/pi-agents/pi-testing-1:/src` |
4. **`DOCKER_HOST` unset has a confusing failure mode**: the CLI falls back to
   a socket that does not exist and reports *"Cannot connect to the Docker
   daemon"*. Agents should read that as "this agent is not wired to a daemon",
   not as "the daemon is down".

### The identity invariant (what the guard must not change)

For an **allowed** invocation the guard must hand the real CLI exactly what the
agent typed, except for the documented rewrites:

| Rewrite | Why |
|---|---|
| `build -t <tag>` → `pi-<agent>-<tag>` | tags are daemon-global |
| `run/create --name <n>` → `pi-<agent>-<n>` (or a generated one) | names are daemon-global |
| `-v <name>:…` → `-v pi-<agent>-<name>:…` | volumes are daemon-global |
| *(compose: refused)* | a file declares all of the above |

Everything else — flags, mounts, commands, `--` handling — must pass through
byte-identical. The suite asserts this as a named section (*IDENTITY*), because
a rewriter that silently drops an argument is as harmful as one that lets a
forbidden one through: the failure lands far from the guard, as a docker
argument error the agent cannot explain.

### The attachment policy (one decision per kind)

Every way a container can reach outside itself is decided once, and the guard's
test suite has a case for each:

| Attachment | Decision |
|---|---|
| **path** (bind) | the agent's **own** workspace only; any `..` refused |
| **namespace** (`pid`, `ipc`, `uts`, `userns`, `cgroupns`, `network`) | never `host`, never another container's (`container:<name>`) |
| **volume** (named) | prefixed `pi-<agent>-`, so a peer's volume is unreachable — names are daemon-global |
| **volume** (anonymous) | allowed: daemon-internal, no host path |
| **device** | `--device` refused |
| **capability** | `--privileged`, `--cap-add`, `--security-opt` refused |
| **network mode** | `host` refused, `container:<peer>` refused; `build` allows `--network=none` only |
| **compose** | refused: a file declares all of the above, and `-p` is not validation |

## Limits of the guard (what it does not do)

- **`compose` is refused.** No file-level validation exists yet, so the verb is
  unavailable rather than half-guarded.
- **`pull` is allowed** (images must come from somewhere): an agent can fill the
  daemon's disk with images. That is the storage gap below, not a guard rule.
- **The guard constrains the *container spec*, not the *workload*.** A container
  built from the agent's own Dockerfile runs whatever that Dockerfile says —
  including network access. It cannot mount a peer's files or the host's, which
  is the boundary that matters.
- **It is a shell script in a read-only mount.** An agent with write access to
  its own image could bypass it; agents do not have that, by design.

## Rules that keep a shared daemon healthy

1. **Prefix everything** with the agent id (images, container names, compose
   projects) — enforced by the wrapper.
2. **`--rm` by default** for one-shot runs; long-lived containers are the
   exception and must be named.
3. **Prune on a schedule**: `docker system prune -af --filter until=24h` per
   daemon (host cron or a compose service), otherwise the volume grows
   monotonically.
4. **Watch the volume**: a size alert in pi-obs/`fleet_doctor` beats
   discovering a full disk mid-build.
5. **Never mount the agent's Pi home** into a container — that is where
   credentials live, and `exec` inside the container would expose them.

## What an agent still cannot do

- See or touch **fleet containers** (they live in the host's daemon).
- Reach the **host filesystem** except the paths mounted into its daemon
  (`/pi-agents`, plus whatever a container explicitly mounts from there).
- Affect **the other team's** daemon or its containers.

## CI: a dedicated smoke job

The fleet test cannot cover this (privileged sidecars on the shared runner),
so `dind-smoke.yml` (manual + weekly) does:

```bash
docker run --rm alpine ls /                 # the daemon works
docker build -t smoke .                     # a build works (2-line Dockerfile)
docker exec … true                          # exec works
docker rm -f … && docker rmi smoke          # cleanup works
docker ps --format '{{.Names}}' | grep -c . # nothing left behind
```

## Change inventory

| Layer | Change |
|---|---|
| `compose.yml` | `pi-dind-1`, `pi-dind-2` services + two volumes; `DOCKER_HOST` on `pi-testing-1/2` only |
| `Dockerfile.pi` | `docker-ce-cli` + compose plugin; toolchain smoke 7 → 8 → 9 tools (9 = 8 + `gcloud`) |
| image build | one CI run, then the documented rebuild cycle |
| host | nothing (no socket, no daemon port on the host) |
| CI | `dind-smoke.yml` |
| `fleet/docker-guard.sh` | the guard + prefix injector (mounted read-only into every agent) |
| image | `/usr/local/bin/docker` shim → guard → `/usr/bin/docker`; toolchain smoke asserts the shim delegates |
| docs | this file + a README doc-map line |
| constraint | `/workspace` is the **agent contract**: `utils/list-agents.sh` selects services by that mount, so infrastructure must never mount it (a daemon would be counted as an agent) and an agent must always mount it (otherwise it silently disappears from the fleet test and the exchange-dir setup) |

## Verifying this design's claims

Each claim in this document that *can* be checked mechanically is checked by a
command — run them before trusting a revision of it:

```bash
# 1. the registry really records the wiring (both compose env styles)
cp compose.yml /tmp/t.yml
python3 - <<'PY'
s = open("/tmp/t.yml").read()
i = s.index("  pi-testing-1:\n"); j = s.index("\n  pi-testing-2:", i)
b = s[i:j].replace("      - PI_OBS_OTLP_ENDPOINT=",
                   "      - DOCKER_HOST=tcp://pi-dind-1:2375\n      - PI_OBS_OTLP_ENDPOINT=", 1)
open("/tmp/t.yml","w").write(s[:i] + b + s[j:])
PY
utils/gen-fleet-registry.sh /tmp/t.yml - | grep pi-testing-1   # → the endpoint

# 2. the guard refuses what it claims to refuse (the table above)
#    paste the guard snippet, then call it with each row's DOCKER_HOST

# 3. infrastructure is not counted as an agent
utils/list-agents.sh | grep -c dind || echo "0 — correct"
```

A design whose claims cannot be re-run by the next reader is a claim, not a
check. (The first draft of this doc got the registry column wrong *because* it
was asserted without running this.)

## Implementation order

1. **Rootless spike** in one tab: `docker:dind-rootless` + `DOCKER_HOST`, run
   `alpine ls /` and a small build. If rootless cannot build the fleet's
   images, fall back to `privileged: true` and record why.
2. compose services + `DOCKER_HOST` for the two testing agents; registry
   untouched (daemons are not agents).
3. Image: CLI + smoke tool.
4. `dind-smoke.yml`.
5. Three artifacts, in this order: **`fleet/docker-guard.sh`** (guard +
   prefix injector) → **the `/usr/local/bin/docker` shim** in the image
   (+ smoke assertion that it delegates) → **`run-live-tests` text** ("containers
   run in YOUR daemon — names are prefixed for you, `--rm`, prune, never mount
   the Pi home"). Step 5 is not done until the shim is in the image and the
   smoke proves it: prose alone changes nothing.
