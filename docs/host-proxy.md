# The host-daemon profile: reaching the host engine through a socket proxy

**Status:** **implemented** — `fleet/docker-guard.sh` (profile + verbs + allowlist),
`tests/docker-guard.test.sh` (36 new cases, 76 `dind` cases unchanged),
`utils/check-compose-consistency.sh` (the dual-network assertion). The fleet wiring
(proxy service per team) is the rollout step below: it changes what an agent can
reach, so it is a deliberate compose edit, not a default.
**Supersedes nothing:** the per-team DinD design ([dind.md](dind.md)) stays the
default for every agent. This adds a second, narrower profile.

## Why

Two concrete demands, both from the pentest workflow:

1. **`exec` into a pentest-lab instance** — the lab containers run on the host
   engine (they are created by the operator or by Strix, not by the agent), so a
   per-team DinD daemon cannot see them at all.
2. **Extract files from those instances** — the loot has to come back into the
   agent's workspace, where `run-task` turns it into a bundled deliverable.

Neither is possible against a DinD daemon: it has its own storage and its own
container namespace. The host engine is the only place those containers exist.

## The model

```text
agent (pi-testing-1)          proxy (per team)              host engine
      │                             │                            │
      │ DOCKER_HOST=                │ /var/run/docker.sock:ro    │
      │ tcp://pi-docker-proxy-1:2375│ (only the proxy holds it)  │
      └────────── dind-1-net ───────┴───────────► /var/run/docker.sock
```

- **The proxy is the boundary.** It is the only thing that touches the host
  socket, and it exposes a *filtered* API surface (`CONTAINERS`, `IMAGES`,
  `NETWORKS`, `VOLUMES`, `EXEC`, `POST`…). A bypass of the guard gains exactly
  what the proxy allows — nothing more.
- **The guard stays in `PATH`** and becomes the *legible* path: it refuses early
  with a reason, prefixes what it creates, and logs the dangerous verbs.
- **Two modes per team**: `read` (proxy `POST=0`) and `write` (proxy `POST=1`).
  Read is the default and the only mode that should exist until a task needs more.

## Profile selection — derived, fail-closed

The guard derives the profile from `DOCKER_HOST`; there is no knob to set it
wrongly:

| `DOCKER_HOST` | Profile |
|---|---|
| `tcp://pi-dind-<n>:2375` | `dind` (today's behaviour, unchanged) |
| `tcp://pi-docker-proxy-<n>:2375` | `host-proxy` |
| anything else | **refused** (as today) |

One env the guard cannot infer, and which therefore must be declared:

| Variable | Meaning | Default |
|---|---|---|
| `PI_HOST_AGENTS_ROOT` | the **host** path of the agents root (`$PI_FLEET_KIT_HOME/pi-agents`), interpolated by compose | unset → **every bind and every `cp` local side is refused** |
| `PI_GUARD_POLICY_DIR` | directory holding `<agent>.allow`, the operator's exec allowlist | `/fleet-policy` |
| `PI_GUARD_READONLY` | `1` when the proxy runs `POST=0`; used for clear refusals only | unset |

`PI_GUARD_READONLY` is **not** a security control: the proxy is. If the two
disagree, the proxy wins and the agent sees a 403 instead of a guard message.

## Delta against today's guard

The matrix below describes the *target* state. Today's guard (`fleet/docker-guard.sh`)
does **not** implement all of it, and an implementer needs to know what is new:

| Piece | Today | This spec |
|---|---|---|
| profile selection | one profile, `pi-dind-<n>` only | derived: `dind` \| `host-proxy`, unknown refused |
| verbs allowed | `build`, `run`/`create`, `rm`/`rmi`/`exec`/`logs`/`stop`/`start`/`restart`/`inspect`/`stats`, `ps`/`images`/`version`/`info`/`pull` | **+ `cp`, `top`, `port`, `tag`, `network`, `volume`** (write profile), and a **read subset** that refuses every write verb |
| `cp` | refused (falls through to "verb not allowed") | allowed with a direction-aware local-path rule |
| target rule | `pi-<agent>-*` for `rm`/`rmi`/`exec`/`logs`/`stop`/`start`/`restart`/`inspect`/`stats` | same, **plus** the protected floor and the operator's policy file for `exec`/`cp` |
| workspace root | hardcoded `/pi-agents/<agent>` | `$PI_HOST_AGENTS_ROOT/<agent>` in `host-proxy`; unset ⇒ refuse |
| new env | — | `PI_HOST_AGENTS_ROOT`, `PI_GUARD_POLICY_DIR`, `PI_GUARD_READONLY` |
| startup validation | — | an allowlist pattern matching a protected name aborts the guard |
| audit | — | one stderr line per `exec`/`cp` |

### The profile is not a capability boundary

`DOCKER_HOST` is an environment variable **inside the agent's own container** — an
agent can export a different value and the guard will happily derive the other
profile. So profile selection is *convenience and legibility*, never a grant. The
grant is **network membership**:

| Agent is on | Can reach | Therefore |
|---|---|---|
| `dind-N-net` | `pi-dind-N` | `dind` profile |
| the proxy's network | `pi-docker-proxy-N` | `host-proxy` profile |
| both | both | **forbidden** — the agent could pick its profile by choosing the endpoint |

Hard rule, enforced by `utils/check-compose-consistency.sh` (new assertion): **no
agent is a member of both a `dind-*` network and a proxy network.** Moving an agent
to the proxy means removing it from `dind-N-net` and dropping its
`depends_on: pi-dind-N`, not just changing `DOCKER_HOST`.

## The matrix

| Attachment / verb | `dind` | `host-proxy` **read** | `host-proxy` **write** |
|---|---|---|---|
| bind source | `/pi-agents/<agent>` only, no `..` | — (no mounts in read verbs) | `$PI_HOST_AGENTS_ROOT/<agent>` only, no `..` |
| named volume | must already be `pi-<agent>-<name>` — **never rewritten** | — | must already be `pi-<agent>-<name>` |
| `--network` | `bridge`, `none`; `host` and `container:<peer>` refused | — | `bridge`, `none`, `pi-<agent>-*`; **`host`, `container:<peer>` and every fleet network refused** |
| `--privileged`, `--cap-add`, `--device` | refused | refused | refused |
| `--security-opt` | only `no-new-privileges` (it **restricts**) | same | same |
| `--pid/--ipc/--uts/--userns host` | refused | refused | refused |
| bind of `/var/run/docker.sock` | refused | refused | refused |
| `--restart` | — | — | only `no` (a container that outlives the agent is host persistence) |
| `ps images version info` (no target) | allowed | allowed | allowed |
| `inspect logs stats top port` (names a container) | own prefix only | own prefix **or** allowlist | own prefix **or** allowlist |
| `run build pull create` | allowed | **refused** (read-only) | allowed |
| `rm rmi tag stop start restart network volume` | allowed | **refused** | allowed |
| `exec cp` | own prefix only | **refused** | own prefix **or** allowlist (below) |
| `compose` | refused | refused | refused |
| `prune system swarm node plugin context` | refused | refused | refused |

**Read verbs that name a container obey the target rule**, exactly like `exec`:
protected floor → own prefix → the policy file. So `inspect`, `logs`,
`stats`, `top` and `port` work on a lab container the allowlist names, and
`logs pi-review-1` is refused because the fleet is protected.

**Mutating verbs do not.** `rm`, `stop`, `start`, `restart`, `tag` and `rmi`
accept only the agent's own `pi-<agent>-*` containers: a worker may inspect and
`exec` into the lab it is testing, but it may not delete or stop the operator's
lab. The refusal says so.

**A container ID is resolved, never trusted.** An agent holds IDs, not names —
`docker ps` prints IDs, and `docker inspect $(docker ps -aq --filter label=x)` is
the canonical way to reach a set of containers. The guard matches the *name*
prefix and the allowlist globs, so a raw ID matched neither and every ID-shaped
target was refused, **including the agent's own containers** (found by
pi-worker-a, msg-1798363664588-20251). An ID-shaped argument is therefore
resolved against the daemon's own listing (`container ls -a --no-trunc`, one call,
cached) and the resulting **name** is judged by the same rule as any other name:
an ID can never reach anything a name could not, and an ID for an allowlisted lab
container works exactly like its name.

"ID-shaped" covers any hex prefix docker would accept (4–64 characters, not only
the 12-character convention), and the resolution runs on **every** path that judges
a container — the shared target walk *and* the `exec` and `cp` branches, which find
their own target and used to bypass it. A prefix naming several containers is a
**could-not-check**, never a policy refusal. When no single container matches, that is
a **could-not-check** — the refusal says so rather than pretending it is policy.

Name-or-ID is one position, exactly as docker treats it, so a container legally
**named** `deadbeefcafe` is matched as a name before the value is read as an ID;
guarding only the ID reading would have made that container unreachable.

### The reach map — where a container target is judged

Every defect this guard has had was **a rule that was right where it was tested and
absent where it was reached**: `exec`/`cp` judged the raw argument while `inspect`
resolved it, and `target_ok "$(resolve_arg …)"` refused twice because `refuse` ends
the subshell rather than the caller. The review question is therefore *which paths
can reach this rule*, and the answer is a table, not a re-read of the diff:

| verb | target found by | resolves name-or-ID | judged by | test |
|---|---|---|---|---|
| `inspect` `logs` `stats` `top` `port` `rm` `stop` `start` `restart` | `validate_targets` walk | yes | own prefix / policy, prefix-only for mutations | the ID cases |
| `exec` (host-proxy) | its own finder | yes (`resolve_arg`) | `target_ok` | exec-by-ID cases |
| `cp` (host-proxy) | its own `src`/`dst` parse | yes (`resolve_arg`) | `target_ok` | cp-by-ID cases |

**A diff that touches a cell must touch its test.** `tests/docker-guard.test.sh` holds
four static checks so that the mechanical part cannot rot: no target judged through an
inline command substitution; exactly three `resolve_arg` call sites (a fourth parser
fails the build and forces a row here); every fallback that bypasses a layer announces
what it skipped; and **every verb named in this table has an ID case in the suite** —
which is the check that catches an *omission*, since the `exec`/`cp` defect added no
call sites to count. A new verb therefore fails three ways: no row here, no case there,
or no `resolve_arg` call.

What the call-site count counts, precisely: the literal form `resolve_arg "`, so an
indirection through a variable would slip past it. It is a tripwire for the shape that
has actually recurred, not a proof.

Five greps worth running on any change to this file, in order of yield:

1. `refuse` **reachable through a command substitution** — `"$(…)"` in an argument
   position of something that can exit: the caller then runs with `""`.
2. a **second target parser** — count the places that derive a container from argv.
3. **refusal counts, not vocabulary** — assert how many `refusing:` lines a path may
   emit, and which sentences must be *absent*; presence-matching let a wrong voice sit
   beside a right one.
4. **check-versus-action divergence** — any resolve/rewrite that judges one value and
   passes another to the CLI needs an assertion that the audit line and the `EXEC` line
   carry the same resolved value.
5. **cached negatives** — a memoised absence that could change: today `id_map_loaded` is
   set before the listing, so a daemon failure is cached as "a map exists and it is
   empty". That is fail-closed and deliberate; a memo whose second call would succeed is
   not.

Two classes the test suite structurally cannot see, so they are release-time checks, not
diff-time ones: **what the stub asserts about the daemon** (every case replaces `docker`
wholesale, so prefix resolution, `.Names` shape and exit codes are assumptions — one
recorded real-daemon transcript per output shape turns the stub into a regression pin),
and **the `||` fallbacks** (each bypasses a layer; each must print or refuse).

**Networks are NOT scoped per agent — a recorded decision.** `docker network ls` and
`docker network inspect` are unfiltered once the `NETWORKS` section is granted: names,
subnets, gateways, membership. That is a host-wide topology read, so the grant is given in
`compose.yml` only to the agents whose job is lab work (`pi-testing-1/2` today) — and the
grant is the whole gate.

A narrower version existed for one afternoon: `inspect` was gated by `<agent>.networks`,
the file that governs *attachment*, on the theory that a network you may attach to is a
network you may read. It was **reverted by the operator** — too much per-agent policy to
manage at this stage, and it silently narrowed a capability that team agents already held.
The reasoning is worth keeping even though the rule is gone: a `NETWORKS` grant is much
wider than the question that usually asks for it, so grant it deliberately, to few agents.

`network create`/`rm` stay prefixed to the agent's own networks, and
`network connect`/`disconnect` are refused whatever the grant says: a per-agent read policy
was judged too complex, attaching a container to a fleet network is not a complexity
trade-off but the boundary itself.

Only the listing verbs (`ps`, `images`) are unfiltered, and that is a deliberate
disclosure: `ps` reveals the fleet's container names and states. An operator who
cannot accept that disclosure turns the proxy's `CONTAINERS` section off and
relies on `logs`/`inspect` against allowlisted names only.

Three rules are new because a host engine has surfaces a DinD daemon never had:

1. **Fleet networks are off limits.** `docker run --network pi-fleet-kit_default`
   would place a container beside every agent. Only `bridge`, `none` and
   `pi-<agent>-*` are allowed.
2. **Host paths.** Bind sources and `cp`'s local side are host paths, so the
   workspace root must be passed in (`PI_HOST_AGENTS_ROOT`). Without it the
   profile refuses rather than guesses.
3. **No restart policies.** Persistence on the host engine is a capability the
   fleet does not grant.

## `exec` and `cp`: the protected floor plus an allowlist

The prefix rule (`pi-<agent>-*`) is what keeps `exec` off the fleet. It is
**never** relaxed. Cross-container access is a separate, explicit grant:

```text
target_ok(name):
  1. name is protected  → REFUSE   (checked first, whatever the allowlist says)
  2. name starts with "<agent>-"   → ALLOW   (own containers, as today)
  3. name matches a pattern in ${PI_GUARD_POLICY_DIR}/<agent>.allow → ALLOW
  4. otherwise → REFUSE
```

**Protected names** — read from `/fleet/agent-registry.md` (already mounted and
generated), plus the plumbing:

```text
every agent id in the registry      pi-review-1, pi-coding-1, pi-worker-a, …
pi-dind-*            pi-docker-proxy-*
otlp-collector       jaeger            otel-watchdog
```

**Startup validation:** if any policy pattern matches a protected
name (e.g. `pi-*`), the guard refuses to run at all. An operator cannot widen the
grant into the fleet by accident.

### Two failure modes that must not be confused

| Situation | Message | Meaning |
|---|---|---|
| no policy file, or no pattern matches | *"not in this agent's exec allowlist (…/<agent>.allow)"* | a **policy decision** — ask the operator |
| the file exists but cannot be read | *"could not be checked … infrastructure fault, not a policy decision — retry"* | a **fault** — retry, do not report a capability change |

The distinction was added after a testing agent lost ~60 s of scan polling to a
transient read error that looked exactly like a revoked permission. The guard now
retries a read three times before saying anything, and never reports a fault as a
policy answer.

### Creating the policy — the operator does it, no agent can

```bash
# on the HOST, never inside a container
utils/grant-lab-access.sh pi-worker-a 'pentest-lab-*'              # containers
utils/grant-lab-access.sh pi-worker-a 'pentest-lab-*' --networks   # networks
```

The helper validates the agent against `utils/list-agents.sh`, refuses any pattern
that would match the fleet's own plumbing (`pi-*`, `pi-agents_*`, `dind-*`,
`proxy-*`), refuses to run inside a container, is idempotent, and prints the restart
command (the mount is per-container).

**`*` means different things by kind, on purpose:**

| file | `*` | why |
|---|---|---|
| `<agent>.networks` | **accepted** | *"no per-network auth"* is a legitimate operator position: a tester or a worker may attach to **any** network. The guard's floor is applied **before** pattern matching, so `*` still cannot attach anything to `pi-agents_*`, `dind-*` or the proxy networks. |
| `<agent>.allow` | **refused** | `*` there means `exec` and `cp` into **every** non-fleet container on the host — code execution handed out by wildcard. Name the labs. |

By hand it is two files:

```bash
printf '# labs\npentest-lab-*\n' > ~/.guard/pi-worker-a.allow
printf '# lab networks\npentest-lab-*\n' > ~/.guard/pi-worker-a.networks
```

**Adding a policy entry needs no restart.** The directory is bind-mounted, so a new
file inside it is visible to the agent immediately; a restart is only needed the
first time, when the *mount itself* is new. The helper checks which case applies
(`docker exec <agent> test -d /fleet-policy`) instead of telling you to recreate
unconditionally — a needless recreate interrupts whatever the agent is running.

**An agent cannot do this for itself, and no agent can do it for another.** The
policy lives on the host, outside every container's write access, mounted read-only
at `/fleet-policy` — that is what makes it a control rather than a suggestion. When
an agent hits one of these refusals, the correct response is to name the file and
the pattern for the **operator**:

> *the operator must create `/fleet-policy/<agent>.allow` (and `<agent>.networks`
> for a fresh container on a lab network) with pattern `<p>`; on the host:
> `utils/grant-lab-access.sh <agent> '<p>' [--networks]`*

Asking a peer agent for the permission is the escalation this design forbids — it
was asked of this fleet on 2026-12-24, and the answer was no.

### Two ways a lab container becomes reachable

| Origin | Resulting name | Reached by |
|---|---|---|
| created **through** the guard (`docker run --name pentest-lab-1 …`) | `pi-<agent>-pentest-lab-1` (the guard prefixes) | own-prefix rule |
| created by the **host operator** or by Strix | `pentest-lab-1` | the operator's policy file |

Both are needed: a lab the agent builds itself is already covered, and the
operator's pre-existing labs are the reason the allowlist exists at all.

### `cp` is direction-aware

| Form | Rule |
|---|---|
| `cp <target>:<path> <local>` (**extraction**) | `<local>` must be inside `$PI_HOST_AGENTS_ROOT/<agent>` |
| `cp <local> <target>:<path>` (injection) | `<local>` must be inside the same root |
| `cp <target>:<path> -` (stdout) | allowed — nothing is written to the host |

**The local side is resolved, not string-matched.** A textual prefix check is
bypassable in one line:

```bash
ln -s /etc "$WS/out"                       # the agent can create this
docker cp lab:/x "$WS/out/passwd"          # textual check passes, write lands in /etc
```

So the guard runs `realpath -m` on the local side (creating nothing) and compares
the **resolved** path against the resolved workspace root; a path that traverses a
symlink out of the workspace is refused. The same resolution applies to bind
sources in the write profile, for the same reason.

Symlinks *inside* the target are a different matter: `docker cp` copies a symlink
as a symlink, and `-L` follows it **inside the target container's** filesystem —
neither reaches the host. An extracted symlink that the agent later follows is a
workspace hygiene problem, not a guard bypass, and it is why the extraction
destination should be `03-artifacts/` rather than a path the agent will execute.

Extraction therefore lands in the agent's own workspace, which is where
`run-task`'s `03-artifacts/` lives: **exec → cp → `bundle.sh` → one archive**.

### Audit

`exec` and `cp` are the highest-risk verbs in the matrix. Each logs one line to
the session (stderr), never into the exchange dir:

```text
[guard] exec pi-worker-a → pentest-lab-1: nmap -sV 10.0.0.5
[guard] cp   pi-worker-a ← pentest-lab-1:/root/loot.json → /Users/me/pi-agents/pi-worker-a/loot.json
[guard] cp   pi-worker-a → pentest-lab-1:/tmp/payload.sh ← /Users/me/pi-agents/pi-worker-a/payload.sh
```

The arrow on `cp` is the direction: **← out of the container**, **→ into it**. Data
leaving a lab and data entering it are different events in an audit, and a
direction-agnostic `←→` (the first version) told a reader nothing.

## Three proxies, three grants

The worker pool is **team-independent** — it takes orders from any team — so it
must not sit behind a team's proxy: that would tie pool capacity to a team and let
a team's grant leak into pool work. Each proxy therefore carries its own grant, and
the guard reads the one its agent declares:

| Proxy | Clients | Grant | Why different |
|---|---|---|---|
| `pi-docker-proxy-1` | `pi-testing-1` | `CONTAINERS EXEC IMAGES NETWORKS POST ALLOW_START ALLOW_STOP ALLOW_RESTARTS` | a tester manages long-lived lab containers and their network |
| `pi-docker-proxy-2` | `pi-testing-2` | same | same, team 2 |
| `pi-docker-proxy-workers` | the four `pi-worker-*` | `CONTAINERS EXEC IMAGES POST` | a worker creates and removes its own containers; it does not manage networks or long-lived containers |

The guard enforces the declared grant (`PI_PROXY_GRANT`) verb by verb, and
`utils/check-compose-consistency.sh` fails when the declaration and the proxy's
actual `=1` sections disagree — a mismatch is either a guard that refuses what the
proxy allows, or one that believes it may do what the proxy will 403.

The team rule is symmetric: a **team** agent may only use its team's proxy, and a
**team-independent** agent (the pool) may only use the shared one. A worker on a
team proxy would tie pool capacity to a team; a team agent on the pool proxy would
inherit a grant its team never agreed to.

## The proxy's grant is the ceiling

The proxy exposes API **sections**, and that is the command filtering this profile
relies on. A verb whose section is not granted comes back as an HTML 403 from
HAProxy — useless to an agent — so the guard refuses it first and names the flag:

| Docker verb | Proxy flag | Write profile |
|---|---|---|
| `ps`, `inspect`, `logs`, `export`, `run`, `create`, `rm`, `cp` | `CONTAINERS` (+ `POST`) | **1** |
| `exec` | `EXEC` | **1** |
| `images`, `pull` | `IMAGES` | **1** |
| `network create/ls` | `NETWORKS` | **1** |
| `start` | `CONTAINERS` + `ALLOW_START` | team proxies only |
| `stop` | `CONTAINERS` + `ALLOW_STOP` | team proxies only |
| `restart` | `CONTAINERS` + `ALLOW_RESTARTS` | team proxies only |
| `kill`, `pause`, `unpause` | — | **not exposed by the guard at all** (no verb dispatch) |
| `version`, `info` | `VERSION`, `INFO` | **1** |
| `build` | `BUILD` | **0** — the guard refuses it, with the flag named |
| `volume` | `VOLUMES` | **0** — a lab run needs no named volume |
| `system prune`, `swarm`, `service`, `node`, `plugin`, `secret`, `config` | `SYSTEM`, `SWARM`, `SERVICES`, `NODES`, `PLUGINS`, `SECRETS`, `CONFIGS` | **0** — never |
| `auth`, `session`, `grpc`, `distribution`, `commit` | `AUTH`, `SESSION`, `GRPC`, `DISTRIBUTION`, `COMMIT` | **0** |

Two consequences worth stating:

- **`POST=1` alone is not the grant.** It only turns on the mutating verbs *inside
  the sections already granted*; `BUILD=0` still means no build, whatever POST says.
- **The two sides must agree.** `utils/check-compose-consistency.sh` fails if a
  proxy grants a security-critical section, grants `BUILD=1` while the guard
  refuses `build`, or declares no `CONTAINERS=1` at all.

## Compose wiring

```yaml
  # one per team; the ONLY holder of the host socket
  pi-docker-proxy-1:
    image: tecnativa/docker-socket-proxy:<pinned>   # pinned by digest at implementation
    container_name: pi-docker-proxy-1
    restart: unless-stopped
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    environment:
      - CONTAINERS=1
      - IMAGES=1
      - NETWORKS=1
      - VOLUMES=1
      - POST=0            # read-only; POST=1 only for a write-profile team
    networks: [dind-1-net]

  pi-testing-1:
    environment:
      - DOCKER_HOST=tcp://pi-docker-proxy-1:2375
      - PI_DIND_TEAM=1
      - PI_GUARD_READONLY=1
      - PI_HOST_AGENTS_ROOT=${PI_FLEET_KIT_HOME:-$HOME}/pi-agents
      # write profile only:
      # (the allowlist is a file: ~/.guard/<agent>.allow, mounted read-only)
```

The DinD services stay exactly as they are; a team can have both, and an agent is
wired to one endpoint at a time. The capability marker follows the wiring:
`PI_DIND=1` means "wired to a per-team daemon", so a host-proxy agent carries
`PI_DIND=0` and `PI_GUARD_READONLY=1|0` instead — a marker that lies is worse than
no marker.

## What an agent can actually run — the verb list, observed

Written from a live verification session (`pi-testing-2`, 2026-12-30) and checked against
`fleet/docker-guard.sh`: every line below was executed, and the refusals are the guard's own words.

**Allowed** (with the grants on a team proxy): `ps` (`-a`, `-s`), `logs`, `exec` (own containers),
`run`, `start`, `stop`, `restart`, `pull`, `images` (`--digests`), `rmi` (own refs only),
`inspect` (own containers, or allowlisted), `network ls|inspect`, `tag`, `cp`, `top`, `port`.

**Refused**, and each for a different reason — worth knowing which:

| Command | Refusal | Why |
|---|---|---|
| `docker build …` | `needs BUILD=1` | the section is off: a build runs arbitrary `RUN` steps on the HOST daemon |
| `docker buildx ls` | `verb 'buildx' is not allowed` | not a known verb: the guard's list is closed |
| `docker login` / `logout` | `verb 'login' is not allowed` | no credential path exists — a **private** registry is unusable from an agent |
| `docker save` / `load` / `import` | `verb 'save'/'load'/'import' is not allowed` | moving image bytes in or out of the fleet |
| `docker image inspect …` | `verb 'image' is not allowed` | **`images` (plural) is allowed; `image` (singular) is not** — a one-word difference that reads like a policy failure |

Consequences worth stating, because they shape what a task can ask for:

- **An image can only enter through a registry pull.** No `login` means public registries only.
- **Image architecture and digests are not readable from an agent.** `image inspect` is refused,
  `inspect <foreign ref>` is refused (not yours), and `inspect <image-id>` cannot resolve. What works
  is `docker images --digests`; `docker inspect <own container>` gives `.Platform` = `linux` with no
  architecture. Proving `linux/arm64` needs a `--platform` pull plus a native run, not a metadata read.

### Which guard code is live? `docker guard-version`

The guard is not baked into the image: the shim `exec`s `/fleet/docker-guard.sh`, a **read-only bind
mount from the host repo**, re-read on every invocation. So a guard fix goes live when the HOST
checkout is updated (`git pull` in `$PI_FLEET_KIT_HOME/pi-fleet-kit`) — **no container recreate**, and
recreating a proxy would not help.

```bash
docker guard-version
# guard:  /fleet/docker-guard.sh
# sha256: 8b57dfa6…      ← the code this agent is actually running
# mtime:  2026-12-30T07:25:31Z
```

It answers before any profile or daemon check, so it works even on an agent with no proxy — which is
when the question is usually asked.

**The zero-verb fallback, which works on ANY guard build** (including one older than this verb, which is
exactly when you need it): `/fleet` is a readable mount, so read the file itself.

```bash
sha256sum /fleet/docker-guard.sh        # the digest of the code you are running
stat -c '%y' /fleet/docker-guard.sh     # when it was placed there
grep -c 'guard-version' /fleet/docker-guard.sh   # 0 ⇒ the guard predates this verb
```

And a refusal dates the guard too: **`docker guard-version` → `verb 'guard-version' is not allowed`** is
itself proof that the running guard is older than the verb that would have answered the question. When
the verb is refused for that reason, do not report it as a permission problem — report the digest. Compare the digest with `sha256sum fleet/docker-guard.sh` on the
host to settle "is the fix live?" without guessing, and without asking a peer to inspect a container
(the proxies are fleet infrastructure and correctly refuse inspection).

### Names are namespaced — resolve them after creation

The guard prefixes names it creates, so the name you asked for is not the name you get:

```text
docker run -d --name pyrit-1.2.1 …     →  container is pi-testing-2-pyrit-1.2.1
docker logs pyrit-1.2.1                →  not found
```

Read the real name back (`docker ps --format '{{.Names}}'`) rather than assuming it. **The
destination** of `docker tag` is namespaced too; its **source** is not, so tagging a pulled image
works — while `rmi` of a foreign ref stays refused, which means a foreign image pulled into the shared
cache can only be removed by the operator.

### Reaching a published port from inside an agent

`-p 127.0.0.1:PORT:PORT` binds the **daemon host's** loopback, not the agent's. The agent is itself a
container, so `curl http://127.0.0.1:PORT/` fails (`000`) while the service is healthy. Use the host
alias:

```bash
curl http://host.docker.internal:PORT/        # from an agent container
curl http://127.0.0.1:PORT/                   # from inside the service container itself
```

### `/workspace` is a host bind — stage large artefacts elsewhere

`/workspace` is the host's `pi-agents/<agent>` directory. In one session it sat at **100 % (3.7 G
free) while `/` had 273 G free**, because the host volume backing the bind is not the container's
root. Image tarballs, model caches and evidence bundles belong on `/` (or another container path);
a 2 GB artefact in `/workspace` is a full host disk, not a full container.

### `exec` into your own containers is the normal path

`docker exec` works on the containers the agent created (`pi-<agent>-*`) and is refused on anything
else unless the operator allowlisted it — the guard logs
`[guard] exec pi-testing-2 → pi-testing-2-pyrit-1.2.1: …` before running. "Can I exec into the
container I just started?" is the first question any live-verification order asks; the answer is yes,
under the name the guard gave it.

## What a refusal looks like to the caller

Two different refusals reach an agent, and both name the proxy, the flag and the
remedy — an agent that cannot tell *who* refused cannot report it usefully.

**The guard refuses first** (it knows the declared grant):

```text
refusing: [proxy pi-docker-proxy-workers] docker network needs NETWORKS=1;
          pi-docker-proxy-workers grants only: CONTAINERS,EXEC,IMAGES,POST.
          Ask the operator to add NETWORKS=1 to pi-docker-proxy-workers in compose.yml
          and to PI_PROXY_GRANT on pi-worker-a (docs/host-proxy.md)
```

**Or the proxy refuses** — when the declaration drifted from the proxy's real
grant, the guard translates HAProxy's HTML into the same shape, then shows the
proxy's own words:

```text
refusing: [proxy pi-docker-proxy-workers] docker ps was rejected by the proxy (HTTP 403).
          ps needs CONTAINERS=1 on pi-docker-proxy-workers; this agent declares PI_PROXY_GRANT=…
          The proxy is the boundary — ask the operator to raise the grant in compose.yml
          and to keep PI_PROXY_GRANT on pi-worker-a in step (docs/host-proxy.md).
          Proxy said:
            <html><body><h1>403 Forbidden</h1>…</body></html>
```

The translation streams: stderr goes through a FIFO into a background `tee`, so
`logs -f` and `exec -it` still show output live and the exit code is the CLI's own.
A process substitution was tried first and does not work — `wait` does not cover
it, so the check always saw an empty file.

## When the proxy is down

The guard does **not** pre-check connectivity. A dead proxy produces Docker's own
`connection refused`, which is the honest error: the guard's job is policy, not
liveness. The distinction matters:

- **policy failure → refuse** (the guard's own message, exit 1, nothing attempted);
- **reachability failure → propagate** (Docker's error, unchanged exit code).

Translating a network error into a guard refusal would hide an infrastructure
fault behind a security message — the same mistake as a masked `|| true`.

## Hardening the proxy itself

The proxy is now the most privileged process in the fleet's Docker story: it holds
`/var/run/docker.sock`. Treat it as such.

- **Pinned by digest** in compose (a tag can move — `docker:dind` did, 27 → 29).
- **No extra capabilities, no `--privileged`**, read-only socket mount.
- **On the team network only**, never published to a host port: an exposed
  `2375` would hand the host engine to anything that can reach the machine.
- **One proxy per team**, so a compromise is bounded by the same network
  isolation the DinD daemons rely on.
- **`POST=0` unless a task demands otherwise** — then the grant is one team, one
  agent, one allowlist.

## The adapter contract: what a compose-based skill must do instead

`docker compose` is refused, and that will not change without a file validator: a
compose file declares mounts, privileges and namespaces, and injecting `-p` is not
validation. A skill written around compose (`up -d`, `run --rm`, `down`) therefore
cannot run through the guard **as published** — and a refusal that cites this page
without saying what to do instead is a dead end. This is the sentence that belongs
here: **a compose-based skill becomes an explicit sequence of `run`/`exec`/`cp`
calls, and it may only remove what it created.**

| Compose | Guard-allowed equivalent | Note |
|---|---|---|
| `up -d` (a service) | `docker run -d --name <name> --network <labnet> …` then poll readiness | the guard prefixes the name with `pi-<agent>-`, so the agent owns it |
| `run --rm` (one-shot) | `docker run --rm --name <name> …` | same |
| `logs`, `exec`, `cp` | unchanged | `exec`/`cp` on an operator's lab container need the policy file |
| `ps` | `docker ps` | |
| `down` / `rm` of a **lab** container | **not possible** | mutating verbs are own-prefix only: the agent inspects and execs into the lab, the operator removes it |
| `down` / `rm` of its **own** container | `docker rm -f pi-<agent>-<name>` | own prefix, allowed |
| `volumes:` / `networks:` declared in the file | `docker network create pi-<agent>-<name>` (own prefix) or a network the policy names | nothing is created implicitly |
| `depends_on`, healthchecks, profiles | not expressible | the skill must poll explicitly |

### Three independent axes — a refusal on one is never fixed by a grant on another

The policy has three separate questions, each with its own file and its own floor:

| Axis | Question | File |
|---|---|---|
| **reachability** | which networks may this agent attach to? | `<agent>.networks` |
| **containers** | which foreign containers may it exec into or copy from? | `<agent>.allow` |
| **capabilities** | what may a container it starts *become*? | **closed by decision** — no file, no grant (see below) |

They are independent on purpose. An agent that hits a capability refusal and asks for
a network grant is shopping on the wrong axis — the refusal names the axis it belongs
to, and the answer is either a file on *that* axis or a documented boundary. That is
the property a conductor should rely on when reading a refusal: **the message tells
you which axis, and therefore who owns the decision.**

### The capability axis is closed by decision, not by omission

On 2026-12-24 the operator decided **not to add any further authorization surface**:
no `<agent>.caps` file, no capability grant, no additional network authorization
beyond what already exists. That is a decision, not a gap, and it is recorded here so
that no agent spends a dispatch asking for it.

What that fixes in place:

| Mode | Capabilities | Consequence |
|---|---|---|
| fresh container on a lab network | none | **connect-only** scanning (`-sT`, `-sV`); no SYN, no crafted packets |
| reuse of the operator's container | whatever the operator started it with | full posture, deviation recorded |

So a lab scan that needs raw sockets runs in the **operator's** container, and a fresh
one runs connect-only. There is no third option, and asking for one is asking the
wrong party: the answer is "reuse", not "grant".

### Capabilities: refused, and what that costs a scanner

`--cap-add` is refused in every profile, and it is the one refusal a pentest
workflow will hit repeatedly. The rule is deliberate — a capability is a change to
what the container *is*, not to what it can reach, and `NET_ADMIN` on a container
that ever shares a namespace is a host-level problem — but the cost is concrete:

| Capability | Needed for | Without it |
|---|---|---|
| `NET_RAW` | SYN / half-open scans, custom packets, ARP | only **connect** scans (`nmap -sT`, `-sV` still work) |
| `NET_ADMIN` | changing interfaces, routes, iptables *inside* the container | read-only network posture |

So a scanner without capabilities is a **connect-only** scanner: slower, noisier in
the target's logs, and unable to do half-open or crafted-packet techniques. That is
a real limitation of the current policy, not a bug — and it is the trade for not
having a capability policy at all.

A capability grant, if it is ever wanted, needs the same shape as containers and
networks — a per-agent policy file with an allowlist (`NET_RAW` only, never
`SYS_ADMIN`/`SYS_PTRACE`/`DAC_READ_SEARCH`) and a floor — and it is an operator
decision, because it changes the risk class of every container that agent starts.
It is **not** granted on request, and an agent should report the need rather than
improvise around it.

### A refusal must never forbid a restriction

Two refusals were over-broad in the same way, both found by an agent doing real work:

| Refused | Why that was wrong | Now |
|---|---|---|
| `docker compose version` | reads no file, runs nothing | allowed |
| `--security-opt no-new-privileges:true` | **hardens** the container — it removes the ability to gain privilege | allowed |

The rule that follows: **before refusing a flag, ask which direction it moves the
boundary.** A flag that narrows what the container can do is not a threat to the
guard; refusing it teaches agents that hardening is unavailable, which is worse than
the flag itself. `no-new-privileges` is the only `--security-opt` in that category —
`seccomp=unconfined`, `apparmor=unconfined`, `label=disable` and friends all relax
something and stay refused.

### What the guard does *not* decide

Two of the questions a lab dispatch raises are not the guard's:

| Question | Whose decision | Why not the guard |
|---|---|---|
| which IP a fresh container takes | the **lab's** | `--ip` is a network option, not an attachment; the guard passes it through, and a clash is the daemon's error (`address already in use`), not a refusal |
| how a secret reaches the container | the **order's** | the guard never inspects env values; `-e KEY=value` in argv is a *procedural* violation (secrets belong in a mounted file or the service env), and no guard rule can make argv safe |

`docker compose version` **is** allowed: it reads no file and runs nothing, and
refusing it only confuses an agent diagnosing its own toolchain. Every compose
operation that touches a file stays refused.

### An image with a docker preflight needs its wrapper as the command

A lab image whose CLI probes for `docker` **unconditionally**, before any runtime
backend is consulted, fails as a fresh container with a bare entrypoint:

```text
DOCKER NOT INSTALLED — The 'docker' CLI was not found in your PATH.
```

That is not the end of the story, and the first version of this section said it was —
wrongly. The lab ships a wrapper (`/usr/local/bin/strix-lab`) that registers the
`unix-local` backend *in the strix process* and neutralizes the backend-blind
preflights. The operator's compose service uses it the long way round
(`command: ["sleep","infinity"]`, then `docker exec … strix-lab`), which is why the
reuse path works.

**A fresh container can do the same thing directly** — run the wrapper as the command
instead of the bare entrypoint:

```bash
docker run -d --name <name> --network <labnet> <image> strix-lab <args…>
```

No socket is needed for `unix-local`: the container *is* the sandbox. What a fresh
container still cannot have is a capability grant (closed by decision), so it scans
**connect-only** — the posture difference, not an expressibility limit.

### The rule that outranks the table: three outcomes, never two

A guard check has three possible answers — **allowed**, **refused**, and **could not
be checked** — and the third must never be reported as either of the first two. Four
instances of the opposite surfaced in a single fleet task:

| Check | What it did | Why it was dangerous |
|---|---|---|
| exec-reuse path | had no container exit code | "the exit code is the verdict" silently became a guess |
| policy file unreadable | reported as *grant revoked* | a mount hiccup looked like a permission change (fixed: retried, then reported as a fault) |
| named-volume probe | `rc=0` with an **empty** listing | wrong namespace reported as "empty" — a tool that answers "empty" when it means "wrong volume" will be believed |
| findings total in a summary | never cross-checked against the JSON | the summary could disagree with its own evidence |

So: when you add a check here, write down what it prints when it **cannot run**. If
that output is the same as when it passes, the check is decoration.

### When the container already exists and is idle

"Fresh container" is not implementable fleet-wide until the networks policy names the
lab network for that agent, so the common case is an **existing, idle** container. The
adapter must say so explicitly, or every dispatch rediscovers exec-reuse and invents
its own locking:

1. **Check the container's state and idleness** — `docker inspect -f
   '{{.State.Status}}'` and a process probe (`pgrep -af <tool>`), both through the
   policy grant.
2. **Take a lock the next dispatch can see** — a file in the run directory
   (`runs/<date>-<slug>/.lock`) plus a marker inside the container, because two
   agents can reach the same lab container and neither can see the other's session.
3. **Record the reuse as a deviation** in the report (`Deviations:` line), with who
   authorised it. Reuse is legitimate; silent reuse is how two scans collide.

### Where the mapping is NOT mechanical — three cases from a live lab

`pi-testing-2` translated a real compose-based lab skill and hit three places where
the table above is wrong if applied mechanically. They are in the doc because they
were found empirically, not by reading.

**1. `up -d` of a service with a static address is not `run -d`.** The lab's strix
service declares `networks.lab.ipv4_address: 10.200.4.45`, and the lab's nftables
ruleset binds the bridge by name (`iifname labbr2`). A fresh container on
`--network pentest-lab-2` cannot take that address (the running container holds it),
gets an IPAM address under a different name, and is therefore a **different network
citizen** than the one the rules were written for. Mechanically possible,
semantically wrong. The honest mapping: **the lab owns that container** — a skill
attaches to it (`exec`) or the operator pre-provisions it.

**2. `compose run --rm` maps to `exec`, not to `run`.** For the same reason. The
corollary of "may only remove what it created" is **"may only exec into what the lab
created"**.

**3. Declared volumes are not addressable by the name the file uses.** Compose
prefixes with the project name (`strix-runs` → `pentest-lab-2_strix-runs`), and the
guard prefixes again for the agent (`→ pi-<agent>-pentest-lab-2_strix-runs`), which
Docker then **creates empty**. The observed shape was `rc=0` and an empty directory:
no error, wrong data — the worst failure mode for a skill that "reads its fixtures
from a declared volume". The guard now announces every rewrite:

The first fix was to *announce* that substitution. The second, and final, is to
**refuse it**: prefixing created a volume the agent can neither list nor remove
(`VOLUMES` is granted nowhere), so it is an invisible resource — and when the name
belonged to a lab it was also the wrong data, reported as an empty listing. A named
volume must now already be in the agent's scope:

```text
refusing: volume 'pentest-lab-2_strix-runs' is not in your scope —
          write 'pi-testing-2-pentest-lab-2_strix-runs:/dest' (your own volumes are
          pi-testing-2-*), or ask the operator for a volume policy entry
```

**Checking whether a volume is in use needs no volume grant.** `docker ps` is a
`CONTAINERS` verb, so an agent can ask the daemon who holds a volume without
`VOLUMES=1`:

```bash
docker ps -a --filter volume=pi-testing-2-pentest-lab-2_strix-runs   # empty = removable
docker ps -a --filter volume=pentest-lab-2_strix-runs                # the lab's holder
```

That is how a leftover was cleared without granting anything: the agent proved
nothing held it, and the operator ran the `rm`.

Reading a lab's volume is **not** supported today: `VOLUMES` is not granted on any
proxy, and a grant would need the same policy treatment as containers and networks
before it could be safe. A grant alone would not fix the namespace mismatch — the
name resolution differs between compose, the guard and the daemon.

Three consequences a skill author must accept:

1. **No implicit resources.** A compose file creates networks and volumes as a side
   effect; the guard requires each to be named and permitted.
2. **No cleanup of foreign containers.** A lab container the operator created can be
   inspected, exec'd into and copied from — never stopped or removed. A skill whose
   teardown assumes `down` will leave the lab running, and that is the intended
   behaviour.
3. **Readiness is the skill's job.** `up -d` returning is not "ready"; poll
   `docker inspect -f '{{.State.Health.Status}}'` or probe the port.

The `use-strix` skill is the worked example: its compose-based `instance-up.sh`
becomes `run -d --network pentest-lab-N` plus a poll, and its teardown step must be
dropped in favour of an operator action.

## What this profile does **not** claim

> The proxy is the boundary. The guard makes the intended path safe, legible and
> prefixed; it does not make a bypass impossible, and it never did.

- **No command filtering inside `exec`.** `docker exec lab sh -c '…'` is arbitrary
  by design; the control is *which container*, not *which command*.
- **No protection against a privileged target.** If the operator creates a lab
  container with the host socket or `--privileged`, `exec` into it is a host
  escape. The allowlist is the operator's statement that the container is fair
  game; the spec does not pretend to audit it.
- **No `compose`.** A compose file declares mounts, privileges and namespaces —
  the exact things this guard constrains — and there is still no file validator.

## Test plan — one case per cell

**Regression first:** the 76 existing cases must keep passing **unmodified** — they
are the `dind` profile's contract, and a spec that changes them silently is a spec
that broke DinD. The new cases go in their own block, and the suite reports both
counts (`dind: 76 passed`, `host-proxy: N passed`) so a reader sees which contract
was exercised.

```text
profile selection
  tcp://pi-dind-1:2375            → dind
  tcp://pi-docker-proxy-1:2375    → host-proxy
  unix:///var/run/docker.sock     → refused
  tcp://host.docker.internal:2375 → refused

read profile
  ps / logs / inspect             → allowed
  run / exec / cp / rm            → refused with "profile is read-only"

write profile — attachments
  -v $PI_HOST_AGENTS_ROOT/<agent> → allowed
  -v $PI_HOST_AGENTS_ROOT/<peer>  → refused
  -v /etc                         → refused
  -v /var/run/docker.sock         → refused
  --network host                  → refused
  --network pi-fleet-kit_default  → refused
  --network pi-<agent>-lab        → allowed
  --privileged                    → refused
  --cap-add NET_ADMIN             → refused
  --device /dev/kvm               → refused
  --security-opt seccomp=unconfined → refused
  --security-opt no-new-privileges:true → ALLOWED (it only restricts)
  --pid host                      → refused
  --restart always                → refused

exec / cp
  exec <own prefix>               → allowed
  exec pentest-lab-1 (allowlist)  → allowed
  exec pentest-lab-1 (no allowlist) → refused
  exec pi-review-1                → refused (protected)
  exec pi-worker-b-x              → refused (another agent's prefix)
  policy file containing pi-*     → guard refuses to start
  cp lab:/x /etc/passwd           → refused (local side outside the workspace)
  cp lab:/x $WS/03-artifacts/l    → allowed
  cp $WS/payload.sh lab:/tmp/     → allowed
  cp lab:/x -                     → allowed (stdout)
  ln -s /etc $WS/out; cp lab:/x $WS/out/passwd → refused (resolved local side escapes)
  -v $WS/link:/dest  where $WS/link → /etc        → refused (bind source resolved)
  cp -L lab:/link $WS/03-artifacts/             → allowed (resolves inside the target)
  PI_HOST_AGENTS_ROOT unset + any bind/cp → refused
```

## Rollout

1. **Read-only for one team** (`pi-testing-1`): `ps`, `logs`, `inspect` on the
   host engine. Nothing can be created, executed or removed.
2. **Write for one agent** (`pi-worker-a`, the pentest runner) with
   `~/.guard/<agent>.allow` containing `pentest-lab-*`.
3. Only then consider a second team. Every step is a compose edit plus a
   `docker compose up -d --force-recreate` of the affected services.

## Non-goals

- Replacing DinD. The default stays per-team DinD; this is an exception with a
  narrower grant.
- Giving agents the fleet as a target. `exec`/`cp` on fleet containers is refused
  by construction, and the allowlist cannot be widened into it.
- A general-purpose host escape hatch. If a task needs more than read + a named
  lab container, that is a new profile with its own spec.

## Open questions

1. **Proxy image and digest.** `tecnativa/docker-socket-proxy` is the reference
   implementation; the exact tag/digest and its flag names (`EXEC` vs
   `CONTAINERS`) are resolved at implementation time and recorded in compose.
2. **Does the write profile need `VOLUMES=1`?** Named volumes are prefixed
   `pi-<agent>-`, so they are safe, but a lab workflow may not need them at all —
   default to `0` unless a task requires it.
3. ~~Should `cp` be allowed in the read profile?~~ **Resolved: no.** `cp` is a
   POST at the API level, so `POST=0` blocks it; the guard refuses it first with a
   readable message rather than letting the proxy answer 403.
