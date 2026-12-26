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

## Signed-By alignment: whose address the signature reports

A signature carries **one** signer identity — the *primary* uid of the key at the
moment of signing — and `git` prints it as `Signed-off-by`-adjacent metadata
(`git log --show-signature`, GitHub's "Verified" badge, `%GS` in a format
string). The fleet key carries one uid per agent email, so the primary uid decides
which address every commit of every agent appears to come from.

The fix is one line at boot, in the agent's **own ephemeral keyring**
(`utils/entrypoint.sh`), not in the shared key on the host:

```bash
gpg --quick-set-primary-uid "$KEY_FPR" "$MY_UID"   # MY_UID = this agent's uid on the key
```

```text
⚠ The uid must be matched LITERALLY. The first implementation used

    awk '$1=="uid" && $0 ~ e'          # e = durand.didier+pi-testing-1@gmail.com

  where '+', '.', '(' and friends are REGEX metacharacters. A plus-addressed
  identity therefore matched NO uid at all — not even its own — so MY_UID was
  empty, the guard skipped the set-primary step, and every agent signed with the
  key export's built-in primary uid (pi-review-2's). Silent, and it survived
  several days of pushes because the signature itself was valid.

  utils/gpg-own-uid.awk uses index($0, e) > 0; tests/signing-uid.test.sh pins
  both the positive (own identity) and the negative (a neighbour, and the '.'
  wildcard case). The entrypoint now also VERIFIES the result and warns when the
  primary uid is not the agent's own address.

⚠ A SECOND silent failure sat in the same three lines: the fingerprint was read
  from field 11 of `--with-colons` output instead of field 10, so KEY_FPR was
  always empty. With `[ -n "$MY_UID" ] && [ -n "$KEY_FPR" ]` guarding the call,
  the alignment was skipped whenever EITHER half was wrong — two bugs, one
  guard, and no message. Verified fixed end-to-end on a live keyring: the
  primary uid became the agent's own address.
```

Consequences worth knowing:

- **It is per boot, per container.** Each agent's keyring marks its own uid
  primary the moment it starts; the host key is never modified, so two agents
  cannot fight over it.
- **Long-lived sessions drift.** The marking happens at start; an agent whose
  session outlives a keyring change keeps the older marking. The one-liner above,
  run inside the container, re-asserts it.
- **Author, committer and Signed-By then agree.** Without the alignment the
  author is still right (it comes from the compose env) while the signature
  reports whichever uid happened to be primary — the case the verification
  section calls `unknown_key` when that address is not registered on the
  hosting account either.
- **It fails soft.** If the key has no uid for this agent yet, the entrypoint
  skips the step and signing still works; the mismatch shows up as the wrong
  Signed-By address, which is why registering every agent email on GitHub (see
  [register-signing-key](register-signing-key.md)) is part of the one-time setup.

Verify in one command, from the host or inside a container:

```bash
git log -1 --format='%an <%ae> | signer %GS'      # author  vs Signed-By address
```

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
