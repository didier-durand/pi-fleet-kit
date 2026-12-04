# Commit signing & agent attribution

> Every commit in the fleet is **cryptographically signed** and shows the
> **Verified** badge on GitHub. This doc explains the model: one signing
> key, per-agent identities, and how attribution works — plus the setup
> steps and the enforcement chain.

## The model in one paragraph

All agents share **one GPG secret key** (the fleet signing key), mounted
read-only into every agent container. Each agent, however, **commits under
its own email** — `durand.didier+pi-<agent>@gmail.com`, a Gmail
plus-addressed alias. The GPG key carries **one uid per agent email**, so
git's signature is resolved per agent, and GitHub matches each commit's
author email to the registered key → Verified for all of them. Attribution
is then trivial: filter by author address
(`author:durand.didier+pi-coding-1@gmail.com`) and you have every commit
that agent ever made.

## The two identities on a commit

| Field | Source | Value |
|---|---|---|
| **Author / Committer** | compose env (`GITHUB_USER_EMAIL=durand.didier+pi-<agent>@gmail.com`) | the agent's own address |
| **Signature** | the fleet signing key (mounted, `gpg.format=openpgp`), resolved by the commit email | shared — one key |

Agent attribution = the author email; integrity = the shared signature.
The combination means: every agent's commits are attributable **and**
every commit is provably produced by a container that held the fleet key.

## Setup (host, one-time)

1. **The GPG key**: generate (or reuse) a signing-capable key whose uids
   include the agent emails. For each agent:
   ```bash
   gpg --quick-add-uid <KEY-ID> "Didier Durand <durand.didier+pi-<agent>@gmail.com>"
   ```
2. **GitHub bindings**: add each plus-addressed email to your GitHub
   account (Settings → Emails → verify), then register the GPG public key
   (Settings → SSH and GPG keys → New GPG key). GitHub verifies a commit
   when its author email is verified on the account AND is a uid on the
   registered GPG key.
3. **The key file** at the exact path compose mounts:
   ```bash
   gpg --armor --export-secret-keys <KEY-ID> > "$PI_FLEET_KIT_HOME/.ssh/pi-agent-signing"
   chmod 600 "$PI_FLEET_KIT_HOME/.ssh/pi-agent-signing"
   echo gpg > "$PI_FLEET_KIT_HOME/.ssh/pi-agent-signing.format"   # format marker
   ```
   A marker file is only needed to override auto-detection: the
   entrypoint reads the key's first line and selects `openpgp` (PGP
   block) vs `ssh` automatically.

   **The passphrase is optional.** The default model is a
   passphrase-less key file (headless-friendly, one less credential).
   A passphrase-protected key also works — the entrypoint then uses
   `GPG_PASSPHRASE` (loopback import + passphrase-file signing) —
   see Trade-offs below.
4. **Per-agent wiring** (compose): each agent carries
   `GITHUB_USER_EMAIL=durand.didier+pi-<agent>@gmail.com` and mounts the
   shared key read-only at `/home/pi/.ssh/signing_key`.

## The mandate (fail-closed, three layers)

- **Entrypoint**: refuses to boot when the signing key is missing or is
  an empty directory (the classic silent-failure of a bind-mount whose
  source was never created) — the error names the host fix. It imports
  the key into a per-boot keyring (headless, loopback) and configures
  `commit.gpgsign true` + `gpg.format openpgp` + `user.signingkey` = the
  agent's email.
- **Skill pre-flight** (`best-practices-github` §1): if `commit.gpgsign`
  is not true, the agent **stops** — no unsigned commits, no
  self-configured keys — and reports the infrastructure gap.
- **CI**: the image-build smoke runs assert the refusal live (a container
  without a mounted key must fail to boot, on both platforms).

## Attribution in practice

```bash
# every commit by one agent (across all repos that use the fleet identity):
git log --author="durand.didier+pi-coding-1@gmail.com"

# GitHub search, same idea:
#  author:durand.didier+pi-coding-1@gmail.com

# verify a commit's signature locally:
git log -1 --show-signature <sha>
```

The mail delivery note: all `+<agent>` addresses are Gmail aliases of the
same inbox — notifications land together, attribution is per-address.

## Verifying the chain end to end

```bash
# inside the agent (or via docker exec):
git log -1 --show-signature
#   → gpg: Signature made … using EDDSA key 2E380B94E290D440
#   → gpg: Good signature from "durand.didier+pi-<agent>@gmail.com"

# from GitHub's side (the authoritative verdict):
gh api "repos/<owner>/<repo>/commits/<sha>" --jq '.commit.verification'
#   → {"verified": true, "reason": "valid"}
```

## Trade-offs, stated

- **One key**: whoever holds the key file can sign as any agent. The
  mitigations: read-only mount, the key lives outside every workspace
  (never swept into a commit — the pre-commit secret guard also covers
  it), and GitHub's signature display makes misuse visible.
- **No passphrase** in the container flow: a passphrase would block
  headless boots. The pass phrase-less key file is chmod 600 and lives
  outside all workspace trees. If that trade is unacceptable, the
  alternative is no automated signing (agents commit unsigned and report
  it) — a policy decision, not a technical one.
- **The GPG passphrase alternative**: a passphrase-protected key works
  with `GPG_PASSPHRASE` passed through compose (the entrypoint imports
  with loopback pinentry) — more secret-hygiene, one more credential to
  manage. The repo supports both; the passphrase-less model is the
  current default.
