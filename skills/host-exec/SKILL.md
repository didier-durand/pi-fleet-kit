---
name: host-exec
description: >
  Run commands inside OTHER containers on the same host (build rigs, test
  environments, ephemeral workloads — never fleet agent containers) over the
  host's forced-command SSH gateway. Use when the user asks an agent to
  inspect, probe or work inside another container on the host — e.g. "run
  the test suite in the api-build container", "check what's in the db-rig
  container", "exec into that container and ...". Not for messaging agents
  (message-agent) and not for daemon administration (refused by design).
---

# Host exec: run commands in other containers

Skill version: 1.1.0 (semver — matches tag skill-host-exec-1.1.0)
Author: Didier Durand
Date: 2026-12-07

You (an agent container) can run arbitrary commands inside **non-fleet
containers** running on the same host. The transport is SSH to the host's
**gateway**: the key never grants a shell, the gateway accepts **only**
`exec <container> <argv…>`, and every call is audited host-side with your
agent identity. The full model: `docs/host-exec.md` (repo) — read it when
the wiring fails and the fix is not obvious from the pre-flight table.

## Pre-flight

| Check | How | If failing |
|---|---|---|
| ssh client | `command -v ssh` | sandbox image lacks openssh-client — report; image rebuild needed. **Stop.** |
| exec key mounted | `test -f /home/pi/.ssh/docker_host_key` | this agent is not authorized — tell the user "host-exec not wired for this agent (compose mounts the key only for authorized agents)". **Stop.** |
| pinned host key | `test -f /fleet/known_hosts` | fleet wiring incomplete — report, do not improvise ssh options. **Stop.** |
| host reachable | first call fails with timeout | Docker host gateway unreachable — report; the operator checks sshd (Remote Login) on the host. **Stop.** |

All four pass → proceed. None of these are retried blindly: a wiring gap
stays a wiring gap until the operator fixes it.

## Procedure

1. **Run a command** through the wrapper (the `$SKILL_DIR` is this
   skill's directory — Pi resolves it for you):

   ```bash
   bash "$SKILL_DIR/host-exec" <container> -- <argv…>
   ```

   Examples:

   ```bash
   bash "$SKILL_DIR/host-exec" api-build -- ls /app
   bash "$SKILL_DIR/host-exec" test-rig -- pytest -q
   bash "$SKILL_DIR/host-exec" db-check -- psql -Atc "select 1"
   ```

   Exit code = the remote command's exit code; stdout/stderr stream back
   directly. `BatchMode=yes` is baked in — no prompt can ever hang you.

2. **Interpret failures by their prefix**:

   - `refused:` (exit 1) — the host gateway rejected the request shape.
     Only `exec <container> <argv…>` is legal; you asked for something
     else (or hit a fleet container — out of scope by design).
   - `host-exec:` (exit 2) — a pre-flight gap; follow the pre-flight
     table, tell the user.

2. **Move files** — same channel, same audit, two verbs (tar framing
   handled by the wrapper; paths are space-separated tokens — **no
   spaces in paths**):

   ```bash
   # import: local file -> remote DIRECTORY (keeps its basename)
   bash "$SKILL_DIR/host-exec" import <container> <local-file> <remote-dir>
   bash "$SKILL_DIR/host-exec" import my-rig ./report.pdf /tmp

   # export: remote path -> local file
   bash "$SKILL_DIR/host-exec" export <container> <remote-path> <local-file>
   bash "$SKILL_DIR/host-exec" export my-rig /var/log/app.log ./app.log
   ```

   `import` streams a tar of the local file over the gateway
   (`docker cp -` extracts it into the remote directory); `export`
   streams the remote path back as a tar and unwraps it locally.
   Renaming on import: import, then `exec … mv` — one extra step, not
   a fourth verb.

## Conventions (non-negotiables)

- **Targets are non-fleet containers only.** Fleet agent containers are
  reached via the mailbox / their workspace mounts — never exec (the
  gateway policy: do not ask).
- **No secrets on the command line.** The full argv is audited host-side
  (`timestamp, agent, container, argv`); anything in the arguments lands
  in that log. Pass secrets via stdin or env-var files inside the target.
- **The wrapper is ergonomics, not a boundary.** The gateway enforces
  everything; plain `ssh` (same flags as the wrapper bakes in) is an
  equivalent fallback — but use the wrapper first.
- **Idempotent commands.** Re-running a step must not corrupt the target;
  prefer read-only probes (`ls`, `cat`, `ps`) before mutating ones.

## Quick reference

```bash
bash "$SKILL_DIR/host-exec" <c> -- <argv…>                        # exec
bash "$SKILL_DIR/host-exec" import <c> <local-file> <remote-dir>  # file in
bash "$SKILL_DIR/host-exec" export <c> <remote-path> <local-file> # file out
# exit 0..255 = remote exit code · exit 1 = gateway refused
# exit 2 = pre-flight gap (see the table) · argv is AUDITED — no secrets
```

## Depends on

- *(none — standalone leaf: standard ssh + the host gateway; no other
  skill is involved at runtime)*

## Used by

- *(none — no other skill invokes host-exec; agents call it directly
  when their workflow needs to reach a non-fleet container)*
