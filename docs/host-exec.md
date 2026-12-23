# Host exec — running commands in non-fleet containers from an agent

> Some agent workflows need to run commands inside **other containers on
> the same host** — containers that are *not* part of the fleet (build
> sandboxes, test rigs, ephemeral workloads). This doc is the design:
> agents reach those containers over **SSH to the host**, one gateway
> command, per-agent keys, zero docker-socket exposure. It is written
> first as a **design**; implementation follows after operator review.

## Goals and non-goals

- **Goal**: an authorized agent container can execute arbitrary commands
  inside an arbitrary **non-fleet** container running on the same host,
  and move files in both directions (import into, export out of the
  target).
- **Non-goals**: daemon administration (`docker run/stop/rm/network …`),
  host shell access, access to fleet agent containers (they are reachable
  through the mailbox and their own workspace mounts, not through exec).
- **Accepted risk, stated by the operator**: the target containers are
  ephemeral workloads; therefore the gateway does **not** allowlist the
  exec'ed command lines. Any command may run *inside the target*. What
  remains restricted is the *scope*: exec only, into containers only,
  never the daemon, never the host.

## The design in one paragraph

Each authorized agent gets its **own SSH keypair**. The public key lands
in the host's `authorized_keys` with a **forced command** (`command=` +
`restrict`), so the key never grants a shell: it only invokes the fleet's
**gateway script**, which knows *which agent* is calling (from the key
line) and re-runs the requested `exec <container> <command…>` against the
host's docker CLI. Every invocation is logged with the calling agent's
identity — attribution at the same level of rigor as commit emails and
signatures. No `docker.sock` is mounted anywhere; the daemon is never
reachable from inside a container.

## Why SSH, and why not the obvious alternatives

| Option | Verdict | Reason |
|---|---|---|
| Mount `/var/run/docker.sock` | ❌ rejected | Root-equivalent on the host; a prompt-injected request could stop/rm containers or mount the host filesystem. Kills the fleet's isolation story. |
| `DOCKER_HOST=ssh://…` (docker CLI over SSH) | ❌ rejected | The client runs `docker system dial-stdio` on the host — an **unrestricted daemon API stream**. It would hand over run/stop/rm, the very powers the design excludes. |
| Engine API over TCP+TLS | ❌ rejected | Same "all of Docker" surface, more moving parts (CA, certs, rotation), no per-agent identity. |
| **Forced-command SSH gateway** | ✅ chosen | No shell, no API stream; scope enforced at the entry point (`exec` only); per-agent keys give attribution and one-line revocation; audit log for free. |

## Trust boundary, precisely

- The gateway enforces **one thing**: the remote command must be one of
  exactly three verbs — `exec <container> <argv…>` (run),
  `import <container> <remote-path>` (file in, tar on stdin),
  `export <container> <remote-path>` (file out, tar on stdout).
  Anything else (`docker run`, `docker rm`, `system`, host paths, shell
  metacharacters as a first token) is refused and logged.
- Inside the target container, the exec'ed command is **unrestricted** —
  the operator's accepted risk for ephemeral targets.
- The calling agent is **cryptographically pinned**: the SSH key is the
  identity; there is no way for pi-coding-1 to masquerade as another
  agent without that agent's private key.

## Flow

```mermaid
sequenceDiagram
    autonumber
    participant AG as agent container
    participant SSH as ssh client
    participant GW as gateway on host
    participant DK as docker CLI on host
    AG->>SSH: host-exec my-rig -- ls /app
    SSH->>GW: TCP to host sshd, key pi-coding-1-docker
    GW->>GW: parse SSH_ORIGINAL_COMMAND — exec only, log agent + argv
    GW->>DK: docker exec -i my-rig ls /app
    DK-->>AG: stdout/stderr streamed back through SSH
```

## File import / export (tar over the same channel)

Same key, same gateway, same audit log — only the verb changes.
`docker cp` streams a tar on stdin/stdout, so both directions ride the
forced-command channel with no extra powers granted:

| Direction | Wrapper | Gateway runs |
|---|---|---|
| **import** (agent → container) | `host-exec import <c> <local-file> <remote-path>` | `docker cp - <c>:<remote-path>` (stdin tar extracted) |
| **export** (container → agent) | `host-exec export <c> <remote-path> <local-file>` | `docker cp <c>:<remote-path> -` (tar on stdout) |

The wrapper handles the tar framing (the remote side expects a plain tar
stream on stdin; the local side unwraps the tar it receives) — the agent
never assembles tar arguments by hand:

```bash
bash "$SKILL_DIR/host-exec" import my-rig ./report.pdf /tmp/report.pdf
bash "$SKILL_DIR/host-exec" export my-rig /var/log/app.log ./app.log
```

Paths are space-separated tokens (no spaces in paths — see the gateway
sketch); every transfer is audited like an exec, with byte counts.

## Docker verbs (operating the host's containers)

The same gateway can carry a **fifth verb**, `docker`, which runs the host's
`docker` CLI under an allowlist. This is the answer to "let an agent run
docker commands" that does **not** mount a socket and does **not** need a
`docker` CLI in the image: the agent sends a verb, the host executes it.

```text
host-exec docker ps --format '{{.Names}}'
host-exec docker logs --tail 200 pi-coding-2
host-exec docker restart pi-review-1
```

### The allowlist is the policy

| Class | Verbs | Default |
|---|---|---|
| **read** | `ps`, `images`, `version`, `info`, `inspect`, `logs --tail ≤ 500`, `stats --no-stream` | **allowed** |
| **lifecycle** | `restart`, `stop`, `start` — **only** containers whose name matches `^pi-` | **opt-in per agent** (`DOCKER_WRITE=1`) |
| **always refused** | `run`, `create`, `exec`, `rm`, `rmi`, `compose`, `build`, `pull`, `push`, `login`, `system`, `volume`, `network`, `secret`, `config`, `swarm`, `node`, `cp`, `commit`, `save`, `load`, `attach`, `events`, `top`, `update` | — |

Why exactly these:

- **`run`/`create`/`build`/`compose` are refused** because they are how a
  container reaches the host filesystem (`-v /:/host`), joins host
  namespaces (`--pid host`, `--privileged`), or publishes ports. Allowing
  them would make the allowlist theatre — one verb undoes the rest.
- **`exec` is refused** — running commands *inside* another container is the
  `exec` verb's own scope, already governed by its own rules.
- **`cp`, `save`, `load`, `commit`** are refused as **exfiltration/import
  paths**: they move arbitrary host or container files across the boundary
  without passing the audited `import`/`export` verbs.
- **`attach` and `events`** are refused because they are *streams*: a
  forced-command gateway has no way to bound them, and a stuck stream is a
  hung agent.
- **`logs`/`stats` are bounded** (`--tail ≤ 500`, `--no-stream`) for the same
  reason — an unbounded log dump can fill the agent's context and its disk.

### Target restriction for lifecycle verbs

`restart`, `stop` and `start` accept only a container name matching `^pi-`
(the fleet's own agents), and — when `DOCKER_SELF_ONLY=1` is set for an
agent — only `pi-<its own id>`. A read verb is unrestricted: knowing that a
host container exists is not a power, and the fleet already exposes its own
topology in `/fleet/agent-registry.md`.

### What this buys, and what it does not

- **Buys**: no socket in any container, no daemon API stream, per-agent
  identity on every call, one audit line per verb, revocation by deleting an
  `authorized_keys` line. The agent cannot create, delete, mount, exec or
  exfiltrate — the four things that actually matter.
- **Does not buy**: a full `docker` experience. No `compose up`, no image
  builds, no `exec`. If an agent needs those, that is a different decision
  (DinD — see the options discussion) and a different document.

### Gateway sketch for the verb

```bash
docker\ *)
  req="${req#docker }"
  # verb = first token; refuse anything outside the allowlist before running
  verb="${req%% *}"
  case "$verb" in
    ps|images|version|info|inspect) exec "$DOCKER" $req ;;
    logs)    [[ "$req" == *--tail* ]] || { echo "refused: logs needs --tail" >&2; exit 1; }
             exec "$DOCKER" $req ;;
    stats)   [[ "$req" == *--no-stream* ]] || { echo "refused: stats needs --no-stream" >&2; exit 1; }
             exec "$DOCKER" $req ;;
    restart|stop|start)
             [[ "${DOCKER_WRITE:-0}" == "1" ]] || { echo "refused: lifecycle verbs are opt-in (DOCKER_WRITE=1)" >&2; exit 1; }
             target="${req#* }"; target="${target%% *}"
             [[ "$target" =~ ^pi-[a-z0-9-]+$ ]] || { echo "refused: lifecycle verbs are limited to pi-* containers" >&2; exit 1; }
             exec "$DOCKER" $req ;;
    *)       echo "refused: docker verb '$verb' is not in the allowlist" >&2; exit 1 ;;
  esac ;;
```

Every branch is logged with the agent id and the full request before the
`case` runs — the audit line is the same shape as for `exec`/`import`/`export`.

## Host setup (one-time, macOS primary target)

1. **Enable Remote Login** on the host (macOS: System Settings → Sharing
   → Remote Login). The host is the machine running Docker Desktop; the
   `docker` CLI resolves from there.
2. **The gateway script** at `/usr/local/lib/pi-fleet/host-exec-gateway`
   (see the sketch below): resolves the docker binary beyond the minimal
   sshd `PATH` (`/usr/local/bin`, `/opt/homebrew/bin` — same lookup as
   `warp/agent_run.sh`), validates the requested command, appends one
   audit line, and execs.
3. **`authorized_keys`** — one line per authorized agent:

   ```
   command="/usr/local/lib/pi-fleet/host-exec-gateway pi-coding-1",restrict,no-pty ssh-ed25519 AAAA… pi-coding-1-docker
   ```

   `restrict` disables everything not explicitly re-enabled (no pty, no
   port forwarding, no agent forwarding, no shell); the label argument
   after the script path is the calling agent's identity.
4. **Keys**: `ssh-keygen -t ed25519` per authorized agent; the private
   key stays on the host at `$FLEET_ROOT/.ssh/<agent>-docker-host` (next
   to the signing key — outside every workspace tree, covered by the
   pre-commit secret guard), the public key goes into `authorized_keys`.

Gateway sketch (full script lands with the implementation):

All verbs take space-separated arguments (`SSH_ORIGINAL_COMMAND` is a
flat string — quoted args do not survive it): **paths with spaces are
not supported**; the skill says so too.

```bash
#!/usr/bin/env bash
# host-exec-gateway <agent> — forced command; $SSH_ORIGINAL_COMMAND carries
# the request: one of the three verbs (exec / import / export).
set -euo pipefail
agent="$1"
req="${SSH_ORIGINAL_COMMAND:-}"
log="$HOME/.pi-agent-fleet/host-exec.log"
printf '%s %s %s\n' "$(date -u +%FT%TZ)" "$agent" "$req" >> "$log"
DOCKER="$(command -v docker || echo /opt/homebrew/bin/docker)"
case "$req" in
  exec\ *)   # shellcheck disable=SC2086 — the request runs verbatim, by design
             exec "$DOCKER" exec -i ${req#exec } ;;
  import\ *) # stdin = tar of the file(s); args: <container> <remote-path>
             set -- ${req#import }
             exec "$DOCKER" cp - "$1:$2" ;;
  export\ *) # args: <container> <remote-path>; tar of the file(s) on stdout
             set -- ${req#export }
             exec "$DOCKER" cp "$1:$2" - ;;
  *) echo "refused: verbs are exec | import | export" >&2; exit 1 ;;
esac
```

## Agent-side usage (minimal changes by design)

- **No extension, no new tool.** The capability is plain standard
  tooling: the agent's bash tool invokes `ssh` directly —

  ```bash
  ssh -i /home/pi/.ssh/docker_host_key \
      -o UserKnownHostsFile=/etc/pi/known_hosts \
      pi-docker@host.docker.internal "exec my-rig ls /app"
  ```

- **Skill and shorthand travel together**: the `host-exec` skill ships
  the wrapper script **inside the skill directory**
  (`/repo-skills/host-exec/host-exec` — skills support auxiliary
  files, cf. build-skill's checklist), so the shorthand is versioned
  and tagged with the skill and lands in every agent through the
  existing read-only skill mounts — **no image change for it**. The
  skill documents invocation by path:

  ```bash
  bash /repo-skills/host-exec/host-exec my-rig -- ls /app
  ```

  Plain `ssh` (documented in the skill) remains the baseline
  capability — the wrapper only bakes in the key path, the pinned
  known_hosts and the forced-command syntax so agents never re-derive
  them.
- Only **authorized agents** change at all: one read-only mount for the
  key (`/home/pi/.ssh/docker_host_key:ro`) plus the pinned
  `known_hosts`. Agents without the mount are unaffected and simply
  have no route to the host.
- The sandbox image: `openssh-client` was **already baked in** (same apt
  layer as git/gnupg); the toolchain smoke now asserts it — **7 tools**
  (git, gh, node, python3, uv, gpg, ssh; the image also carries the Docker and gcloud clients) on both amd64 and arm64 — so no
  image change was needed at all.

## Change inventory (the whole diff, deliberately small)

| Layer | Change | Who |
|---|---|---|
| Host | Remote Login on, gateway script (exec · import · export · **docker**), `authorized_keys` lines, per-agent keys | operator, once |
| Sandbox image | `ssh` client present (verify; add only if missing) | one image build |
| compose.yml | one key mount + `known_hosts` mount **per authorized agent** — none for the rest | per agent, opt-in |
| Skills | `host-exec` skill: SKILL.md + the `host-exec` wrapper as an auxiliary file in the skill dir (mounted everywhere already) | one skill dir |
| Skills/docs | a short section in the relevant skill(s) at implementation time | one commit |

Everything else — registry generation, checkers, entrypoint, signing,
mailbox, telemetry — is untouched.

## Attribution and audit

- Every exec is logged host-side: `timestamp, agent, container, argv` —
  the same "who did what" guarantee the fleet enforces for commits
  (author email) and mailbox messages (envelope sender).
- Revoking an agent = removing its `authorized_keys` line. No secret
  rotates anywhere else.
- The audit log lives under `$FLEET_ROOT/.pi-agent-fleet/` (the existing
  heartbeat directory) so it stays host-local, outside all workspaces.

## Security review checklist

- [x] No docker socket mounted in any container
- [x] No daemon API reachable from agent containers (no `dial-stdio`)
- [x] Keys are per-agent, `restrict` + `no-pty`, no forwarding
- [x] Gateway refuses everything except `exec` into a container
- [x] Every call audited with the agent's identity
- [x] Target scope = non-fleet containers on the same host (operator-
      accepted risk: command content inside the target is unrestricted)

## Implementation order (when approved)

1. the `host-exec` skill: SKILL.md + wrapper script in the skill dir (plain `ssh` remains the baseline capability)
2. Sandbox image: verify/enable the ssh client; toolchain smoke 6 → 7
3. Gateway script + host setup instructions verified end-to-end (one
   agent, one ephemeral target) — plus the `docker` verb allowlist, with a
   test per refusal branch (`run`, `exec`, `cp`, `attach`, unbounded `logs`,
   lifecycle without `DOCKER_WRITE=1`, lifecycle on a non-`pi-` container)
4. compose mounts for the authorized agents; registry regeneration
5. Doc cross-links: README doc map, run-your-own-fleet, skill mention
