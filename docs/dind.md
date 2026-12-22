# Per-team DinD: build/run containers from inside the fleet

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
team 2:  pi-testing-2 ──DOCKER_HOST──► pi-dind-2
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
      - DOCKER_HOST=tcp://pi-dind-1:2375    # ← the only change to the agent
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
docker compose -p pi-testing-1 up -d              # compose projects too
```

A tiny wrapper injects the prefix automatically, so the agent cannot forget
it; the convention is what keeps two agents of the same team from colliding
on tags, names and compose projects.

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

### Wired agents

| Daemon | Wired agents |
|---|---|
| `pi-dind-1` | `pi-testing-1` |
| `pi-dind-2` | `pi-testing-2` |

### The guard (10 lines, no compose keys)

A wrapper can refuse a daemon that belongs to another team, turning a silent
boundary breach into a one-line error the moment someone edits compose:

```bash
case "${PI_AGENT_ID:-}" in *-[0-9]) my_team="${PI_AGENT_ID##*-}" ;; *) my_team="" ;; esac
daemon_team="${DOCKER_HOST##*-}"; daemon_team="${daemon_team%%:*}"
[[ -z "$my_team" || "$my_team" == "$daemon_team" ]] || {
  echo "refusing: $PI_AGENT_ID is wired to a daemon of another team ($DOCKER_HOST)" >&2
  exit 1
}
```

An agent without a suffix (a cross-cutting role) is allowed: it belongs to no
team, so no daemon is "another team's". This is the same policy as
`message-agent` §Team boundaries, expressed once in code instead of in an
`x-team` key.

## Privilege — the honest choice

| Variant | Container flags | Blast radius | Notes |
|---|---|---|---|
| `docker:dind-rootless` | none (needs user namespaces + `fuse-overlayfs`) | the user namespace | **preferred**; some builds/`--privileged` workloads unsupported |
| `docker:dind` | `privileged: true` | a kernel escape away from the host | works everywhere; try rootless first |

Either way the **agent** containers stay unprivileged — only the daemon has
the flag, and it is a container the agents can reach only through the Docker
API, never a shell.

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
| `Dockerfile.pi` | `docker-ce-cli` + compose plugin; toolchain smoke 7 → 8 tools |
| image build | one CI run, then the documented rebuild cycle |
| host | nothing (no socket, no daemon port on the host) |
| CI | `dind-smoke.yml` |
| skill/wrapper | the `docker` prefix wrapper with the team-suffix guard |
| docs | this file + a README doc-map line |

## Implementation order

1. **Rootless spike** in one tab: `docker:dind-rootless` + `DOCKER_HOST`, run
   `alpine ls /` and a small build. If rootless cannot build the fleet's
   images, fall back to `privileged: true` and record why.
2. compose services + `DOCKER_HOST` for the two testing agents; registry
   untouched (daemons are not agents).
3. Image: CLI + smoke tool.
4. `dind-smoke.yml`.
5. Skill text: `run-live-tests` gains "containers run in YOUR daemon — prefix
   names, `--rm`, prune, and never mount the Pi home".
