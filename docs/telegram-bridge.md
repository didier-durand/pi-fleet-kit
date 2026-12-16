# Human over Telegram — the pi-telegram bridge

> The fleet's first **outside** door: a paired operator talks to one agent
> from a phone. This doc is the design for piloting
> [`badlogic/pi-telegram`](https://github.com/badlogic/pi-telegram) on
> **pi-personal** — the trust boundary, the pairing model, what crosses
> Telegram's servers, and why the fleet config barely changes.

## Why this extension

| Candidate | Stars | Fit |
|---|---|---|
| **badlogic/pi-telegram** | **322** (144 forks) | Pi's author; **session-local** DM bridge (`/telegram-connect`, `/telegram-disconnect`); config in the agent home; pairing-based allowlist |
| llblab/pi-telegram | 159 | actively maintained runtime adapter; larger surface, npm-distributed |
| tuchg/Lucarne | 345 | not Pi-specific — generic notification/approval daemon |

The session-local shape is what makes it fit this fleet: the bot belongs
to **that Pi session in that tab**, exactly like the Warp tab owns its
container. Connect = the operator opens the door; disconnect = it closes.
There is no sidecar daemon to supervise and nothing that leaks between
sessions.

## Goals and non-goals

- **Goal**: the operator can read an agent's output, answer its questions
  and issue short instructions from Telegram (DM only), while keeping the
  whole approval loop — signing, publishing, merges — in the fleet's
  audit trail.
- **Non-goal**: a public or team-facing bot. No groups, no multi-user
  routing, no fleet-wide bot. One bot, one agent, one paired human.
- **Non-goal**: moving code or secrets through Telegram. It is a control
  channel, not a data channel (see Privacy).

## The constraints that shape the design

1. **One session per bot.** The extension is explicit: only one Pi
   session may connect a given bot token at a time (Telegram allows one
   `getUpdates` consumer). A second connect in another tab would fight
   for the update stream.
2. **Pairing, not configuration.** There is no allowlist env var: the
   **first DM user becomes the allowed user** and the extension ignores
   everyone else. The operator's own `/start` IS the authorization —
   which is stronger than an env var, but only if it happens before
   anyone else finds the bot.
3. **Telegram is a cloud service.** Every message crosses and is stored
   on Telegram's servers. Nothing sent there can be considered private
   from a third party.
4. **An inbound Telegram message carries operator authority.** Once
   paired, the DM is trusted like the TUI: it can instruct the agent to
   commit, push, publish. The bridge therefore extends the operator's
   identity to their phone.

**No PII in the repository — ever.** Neither the operator's handle
(`@…`) nor the numeric user id is recorded in Git, not even in docs or
examples: they belong in the `TELEGRAM_RECIPIENT` secret (CI) or in
`telegram.json` on the agent's home volume (fleet). The pre-commit hook
blocks the mechanical slips — `t.me/<handle>` links and
`TELEGRAM_*=@handle` assignments — so a copy-paste cannot leak an
identity into the history.

## The two Telegram identities (never swap them)

Telegram calls both of them "users", which is where the confusion starts:

| Role | Who | Configured as | Evidence |
|---|---|---|---|
| **Sender** (agent side) | the **bot** created with @BotFather | `TELEGRAM_BOT_TOKEN` → `telegram.json.botToken`; `getMe` yields its `id`, `username` and `is_bot: true` | every message from the agent arrives *from* this account |
| **Recipient** (human side) | **you**, the operator | `allowedUserId` in `telegram.json` — from the `recipient` dispatch input or the `TELEGRAM_RECIPIENT` secret: a **numeric user id** | the only account the bot answers; everyone else is dropped |

Failure modes this distinction prevents (both rejected at pre-flight in the
CI variant, and the first is silent in the volume-native setup):

- **Recipient = the bot's own id** → the bot would only accept messages from
  itself; in practice it answers nobody. The workflow compares the two ids
  and refuses.
- **Recipient = a @username** → not an id at all; the extension compares
  numbers, so nothing matches. Rejected as non-numeric.
- **Token = a human account's token** → `is_bot: false`; BotFather tokens are
  the only valid senders. Rejected.

A useful sanity check in the volume-native case: `/telegram-status` in the
tab reports the paired user id, and `getMe` (or the boot log line
`telegram bridge: bot @…`) reports the sender.

## Trust boundary

- **Inbound**: messages from the paired Telegram user are delivered into
  the session with a `[telegram]` prefix, exactly the way mailbox
  deliveries are self-identifying. Anything from any other Telegram user
  is dropped by the extension.
- **Outbound**: replies go to the paired DM. The `telegram_attach` tool
  sends files **to that same chat** — a prompt-injected agent can at worst
  send files to the operator's own DM, not to a third party.
- **The container is unchanged**: the bridge runs inside the Pi process
  with the same filesystem, credentials and signing key as the TUI
  session. It adds a transport, not a privilege.

## Flow

```mermaid
sequenceDiagram
    autonumber
    participant OP as operator phone
    participant TG as Telegram cloud
    participant EXT as pi-telegram in the container
    participant PI as pi session pi-personal
    OP->>TG: DM to the personal bot
    TG-->>EXT: getUpdates long poll
    EXT->>EXT: sender check - paired user only
    EXT->>PI: user message with telegram prefix
    PI-->>EXT: streamed assistant text
    EXT-->>TG: draft streaming or editMessageText
    TG-->>OP: reply in the DM
```

## Setup — once per agent, inside its tab

Do this **in the agent's own Warp tab**, immediately after creating the
bot (the pairing window is the risk):

```text
1. BotFather: /newbot → name, username → copy the token
2. in the pi-personal tab:  /telegram-setup      (paste the token)
                            /telegram-connect
3. in Telegram, DM the bot: /start                ← FIRST user wins the pairing
4. in the tab:              /telegram-status      (verify the paired user id)
```

The extension itself is **declared in compose**, not installed by hand:
`PI_PACKAGES` on the service carries a **commit-pinned** git spec, and
the entrypoint installs it into the agent home at boot (idempotent —
skipped when `settings.json` already lists it):

```yaml
- PI_PACKAGES=npm:pi-web-access git:github.com/badlogic/pi-telegram@cb34008460b6c1ca036d92322f69d87f626be0fc
```

The pin matters: a `git:` spec without a ref follows `main` at install
time, so a silent upstream change would land in every fresh agent home.
With `@<sha>` the checkout is reconciled to that commit and never moves.

Because the install happens **before** `pi` starts, the extension is
loaded in the session's first turn — no `/new` required to make
`/telegram-setup` appear.

Config lands in `~/.pi/agent/telegram.json` — the persistent home
volume, so it survives container recreation. Inbound images and files
are downloaded to `~/.pi/agent/tmp/telegram`.

## Fleet config changes — one line, no secrets

| Layer | Change |
|---|---|
| **compose.yml** | **one line**: `PI_PACKAGES` gains the commit-pinned `git:` spec on the bridged service. No token, no env var, no new mount — configuration stays in the agent home |
| **.env** | none |
| **Dockerfile** | none — the package is installed into the home volume at boot, so the image stays unchanged |
| **entrypoint** | none. The door is closed until a human runs `/telegram-connect`; **operator action is the authorization**, which no env-var guard can match |
| **registry** | optional `x-telegram` column marking which agents are bridged |

The split to keep straight: **the extension is declared** (compose, pinned
— reproducible, reviewable, in the diff) while **reachability is granted
at runtime** (the operator's `/telegram-connect` in that session). Neither
depends on a secret in the repo, and neither can drift silently.

The one exception is **env provisioning** of tokens for
rebuild-from-scratch automation — opt-in, per agent, with its own naming
rule and checker (see *Multiple agents, multiple bots*). It changes
compose only when you choose it.

**Compatibility — verified, not assumed.** The package was last committed
2026-04-04, before the `@mariozechner/pi-*` → `@earendil-works/*` scope
rename, and it imports `@sinclair/typebox` at runtime while Pi ships
`typebox` — a real risk. Tested against **Pi 1.10.0** (2026-12-16): it
loads, registers `telegram_attach`, answers `/telegram-connect` with
`handled`, and a full round-trip (`SELF-TEST OK`) succeeds. One caveat
observed: loading it **twice** (a global `pi install` *and* `-e`) fails
with `Tool "telegram_attach" conflicts` — use one path only.

**Pinning caveat**: a `git:` install follows `main` at install time and is
not version-pinned. Its only updates happen when someone explicitly
reinstalls. Treat the bridge as an audited, pinned dependency: reinstall
deliberately, never automatically.

## Privacy and audit

- **What crosses Telegram**: prompts the operator sends, and the agent's
  replies. Both are on Telegram's servers. **Rule: control traffic only**
  — approvals, short instructions, status. Never paste code, config,
  tokens or customer data into the DM; ask the agent to summarize.
- **Audit trail stays in the fleet**: `PI_OBS_CAPTURE_PROMPTS=1` records
  the delivered `[telegram]` prompt as `pi.content.text` on the spans,
  so every remote instruction is captured in the archive and visible in
  Jaeger. That is a *feature* of the bridge, not a leak: the archive is
  host-local.
- **Files flow in both directions** through `~/.pi/agent/tmp/telegram`
  (inbound) and `telegram_attach` (outbound). Both stay inside the agent
  home volume and the paired chat.

## Multiple agents, multiple bots

The fleet can host several bridged agents at once — one bot each. The
first question is usually "how do we namespace the tokens?", and the
honest answer is: **with the extension as shipped, there is nothing to
namespace.**

### Isolation is structural, not configured

The extension reads exactly one file — `~/.pi/agent/telegram.json`
(`botToken`, `botUsername`, `botId`, `allowedUserId`,
`lastUpdateId`) — and **never reads `process.env`**. Since every agent
owns its own Pi home volume, each agent already has its own
`telegram.json`: own token, own paired user, own update cursor. Two
agents cannot collide, and no environment variable exists to get wrong.

| Concern | Namespaced by |
|---|---|
| Bot token | the agent's home volume (`pi-<agent>-home`) |
| Paired Telegram user | same file — each bot pairs independently |
| `lastUpdateId` (poll cursor) | same file — no cursor sharing, no replay |
| Outbound attachments | `~/.pi/agent/tmp/telegram` — per volume |

**Therefore: keep the volume-native model. Add env vars only if you need
non-interactive provisioning** (rebuilding an agent home from scratch,
automation, disaster recovery) — and then follow the rule below without
exception.

### If you provision through env: the per-agent naming rule

The extension ignores env, so env provisioning is a **fleet-side** step:
the entrypoint writes `telegram.json` from a token it receives. The
naming trap is in how compose passes it:

```yaml
# WRONG — bare passthrough: every bridged agent receives the SAME host
# value for TELEGRAM_BOT_TOKEN. Two agents then poll one bot: Telegram
# serves updates to whoever asks, the lastUpdateId cursors fight, and
# messages get lost or duplicated. This is the collision to avoid.
- TELEGRAM_BOT_TOKEN

# RIGHT — explicit per-agent mapping: the host var name carries the
# agent id, the container-side name stays generic.
- TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN_PI_PERSONAL:-}
```

And in `.env` (template only — `${…}` refs, never literals):

```bash
TELEGRAM_BOT_TOKEN_PI_PERSONAL=${TELEGRAM_BOT_TOKEN_PI_PERSONAL}
TELEGRAM_BOT_TOKEN_PI_FLEET_KIT=${TELEGRAM_BOT_TOKEN_PI_FLEET_KIT}
```

Rules that follow:

1. **Host var name = `TELEGRAM_BOT_TOKEN_PI_<AGENT>`** with dashes
   turned into underscores (`pi-fleet-kit` →
   `TELEGRAM_BOT_TOKEN_PI_FLEET_KIT`). The agent id is part of the
   variable name — that is the whole isolation mechanism for the host
   side.
2. **Never a bare `- TELEGRAM_BOT_TOKEN`** in a service. The checker
   (below) refuses it: one shared value across agents is precisely the
   failure mode this rule exists for — the same class of bug as the
   self-referencing `PI_FLEET_KIT_HOME` default that once collapsed every
   mount source to `/`.
3. **Empty means "not bridged"**: use `${VAR:-}` and treat an empty value
   as "no Telegram for this agent" — the entrypoint skips provisioning
   silently. A bridged agent with an empty token but a `--telegram`
   intent should fail loudly instead.
4. **Prefer volume-native when you can**: an env-provisioned token is
   visible in `docker inspect` and `/proc/1/environ`; a token in the
   volume is visible only to someone who can already read the home
   volume. Env provisioning trades that for reproducibility — make the
   trade knowingly.

### Per-agent invariants

| Invariant | Why | Enforcement |
|---|---|---|
| **One bot : one agent, never shared** | the polling stream is per-bot; sharing loses messages | naming rule + BotFather rotation per bot |
| **Bot identity matches the agent** | a copied token would silently bridge the wrong agent | **shipped in the entrypoint**: when `telegram.json` exists it calls `getMe`, logs `telegram bridge: bot @<username>`, and refuses to boot if `TELEGRAM_EXPECTED_BOT` is set and differs; getMe failure (offline/revoked) only warns |
| **Each bot pairs with the operator** | pairing is per bot; an unpaired bot is a waiting door | `/telegram-status` per tab, and the one-sitting pairing procedure |
| **Bot username encodes the agent** | a phone with five chats must be unambiguous | convention: `@pi_personal_bot`, `@pi_fleet_kit_bot` |
| **Replies say who is answering** | same | convention: the agent's own instructions ask it to tag replies like `[pi-personal]` |

### Registry and checker — shipped

- **Registry**: an `x-telegram: "<label>"` service key renders a
  **Telegram** column in `fleet/agent-registry.md`; pi-personal carries
  `x-telegram: "operator DM"`. The reachability table is now complete:
  mailbox · host-exec · Telegram.
- **Checker** (`utils/check-compose-consistency.sh`, three rules, all
  verified to bite):
  1. a **bare** `- TELEGRAM_BOT_TOKEN` passthrough is refused — one host
     value would put several agents on one bot;
  2. a token mapped from **another agent's** variable is refused
     (cross-wiring);
  3. a service that maps a token must declare `x-telegram` (config and
     registry cannot drift apart).
  The default stays volume-native: no token mapping at all is legal, and
  is what pi-personal uses today.

### Rollout order

1. **pi-personal** — pilot, one bot, one week of use.
2. **pi-fleet-kit** — if a second bridge earns its keep: fleet status
   queries from anywhere.
3. **Stop there.** Coders and reviewers keep their loop in the mailbox
   and the PR: a phone door on a write-capable agent adds exposure
   without adding leverage.

### Bidirectional in CI: receive with pi-telegram, send with a companion

`pi-telegram` is **reply-only** — every outbound call it makes is bound to an
inbound turn, so it cannot start a conversation. A CI agent that only
receives must always wait for the human to speak first, which is useless
for *"done, take a look"* or *"blocked, need a decision"*.

`tools/ci/telegram-outbound.ts` closes the other direction: it registers
one tool, **`telegram_send`**, that posts to the Bot API with
`chat_id = TELEGRAM_RECIPIENT`. Loaded with `-e` next to the bridge (the
two coexist; loading pi-telegram twice, however, fails with a
`telegram_attach` conflict), it makes the CI agent truly bidirectional:

| Direction | Who carries it | Identity used |
|---|---|---|
| **receive** (human → agent) | `pi-telegram` | inbound `from.id` must equal `allowedUserId` |
| **send** (agent → human) | `telegram-outbound` (`telegram_send`) | `chat_id` = `TELEGRAM_RECIPIENT` |
| lifecycle notices | the driver (`online`, `going offline`) | same recipient |

Verified end-to-end with Pi 1.10.0: the tool registers alongside the
bridge, the model calls it, and a bogus token returns a clean
`Telegram sendMessage failed (401)` — i.e. the request reaches the Bot API
with the correct chat id and only the credential decides the outcome.

## CI variant: a manually dispatched agent on Telegram

`.github/workflows/telegram-agent.yml` runs **one** pi-sandbox container in
GitHub Actions with the bridge live, for a bounded time — a phone-reachable
agent you start with a button, not a permanently exposed service.

- **Manual dispatch only** (`workflow_dispatch`) — no push, schedule or PR
  trigger. The job *is* the agent's lifetime: max 6h, capped at 350 min.
- **Headless connect**: a CI job has no TUI, so the workflow drives pi in
  **RPC mode** and sends `/telegram-connect` as a prompt — RPC's `prompt`
  command executes extension commands, and the driver requires
  `disposition: "handled"` as proof the bridge answered. A package that
  failed to load returns `"started"` and the job fails with that diagnosis.
- **Pre-paired, no pairing window**: `telegram.json` is written with
  `botToken` + `allowedUserId` from secrets *before* the session starts, so
  a stranger who finds the bot is ignored. This is the one case where the
  env-provisioning rule applies: the token comes from a secret into a file
  inside the ephemeral runner, never into compose or a volume.
- **Secrets required** (repository secrets): `OPENROUTER_API_KEY`,
  `TELEGRAM_BOT_TOKEN`, `TELEGRAM_RECIPIENT` (your numeric user id, not a
  @username). Inputs: `model`, `recipient`, `minutes`, `bot_package`
  (commit-pinned).
- **Recipient resolution**: the `recipient` dispatch input when given, else
  the repository secret `TELEGRAM_RECIPIENT`, else the job fails. It is
  written into `telegram.json` as `allowedUserId` — the one account the
  bot answers.
- **Model resolution**: the `model` input when given, else the repository
  **variable** `OPENROUTER_MODEL` (the same one the fleet's other CI
  flows use — bare id like `z-ai/glm-5.3-flash`, the `openrouter/`
  prefix is added), else the job fails. Never a silently different model.
- **`self_test` input (default on)**: after connecting, the driver sends
  one throwaway prompt and prints the answer in the **CI log** (never to
  Telegram — the bridge is reply-only, with no chat context outside an
  inbound message). It separates the two failure layers: `SELF-TEST OK`
  means the bridge loaded *and* the model/key work, so anything left is
  phone-side (wrong recipient id, DMing another bot). A missing answer
  fails fast with the reason instead of a silent timeout.
- **No repository write access**: the job exposes no write `GITHUB_TOKEN`
  and makes no commits — the image entrypoint (signing mandate) is skipped
  on purpose.
- **Concurrency group** `telegram-agent`: two jobs polling one token would
  fight over `getUpdates`.

**Verified 2026-12-16**, both layers:

| Run | Proves |
|---|---|
| 49738125163 (`Telegram hello`) | credential → `getMe` → bot identity → recipient discovered by pairing (masked) → `sendMessage` → **message received** |
| 49744165672 (`Telegram agent`, 6 min, numeric recipient) | the same path with **no pairing dependency**: recipient from the secret, two inbound turns answered, and the **outbound notices received by the operator** (`online` at start, `going offline` at the duration limit) — the only layer a log cannot prove on its own |
| 49739007087 (`Telegram agent`, 10 min) | the **conversational** path in CI: `/telegram-connect` → `handled` (bridge polling), self-test `SELF-TEST OK`, a real human DM answered, an inbound turn settling at 06:59, the 5-minute heartbeat, and a clean shutdown at the duration limit |

Two blockers the first real dispatch exposed, both fixed: a `container:`
job runs `run:` steps under **`sh`** (so `set -o pipefail` died instantly —
every step now declares `shell: bash`), and the agent workflow lacked the
pairing fallback that the hello workflow had.

### Event notifications: an issue opened warns the operator

`telegram-issue-notify.yml` sends **one** Telegram message when an issue is
opened or reopened (`issues: [opened, reopened]`, plus manual dispatch as a
smoke test). No model, no session — the notification path only.

An issue is **untrusted input**, and the workflow is built around that:

- the title, body and author reach the step through **environment
  variables**, never interpolated into the script (a title containing shell
  syntax would otherwise become code);
- the title is truncated (200 chars), newlines and control characters are
  stripped, and the message is sent as **plain text** — no `parse_mode`, so
  nothing is interpreted and no attacker-supplied URL is previewed;
- the body is summarised as a **word count**, not echoed: the phone shows
  "there is a new issue", the content stays where it belongs — on GitHub;
- issues opened by **bots** are skipped (dependabot noise), and a manual
  dispatch always runs so the path can be tested without opening an issue.

**Pairing is a bootstrap, not a configuration.** It reads the bot's pending
updates, and those are *transient*: the bridge advances `getUpdates` offsets
while polling, so a completed run can leave nothing to pair from (observed:
the first agent run consumed the `/start`, and the next pairing attempt
found no updates). Set `TELEGRAM_RECIPIENT` to the numeric id once and no
run ever depends on that history again.

Getting your numeric Telegram user id: DM `@userinfobot` — it answers with
`Id: <number>`. That number is the allowlist value.

## Risk register

| Risk | Severity | Mitigation |
|---|---|---|
| **Bot discovered and paired first** by a stranger (bot usernames are enumerable) | **high** — a stranger then holds operator authority over an agent with `GITHUB_TOKEN` and the signing key | Create bot → connect → `/start` **in one sitting**; verify `/telegram-status`; on any doubt, revoke the token in BotFather and re-pair. Never leave a created bot uncon­nected overnight |
| **Phone compromise** (Telegram session hijacked) | high | 2FA on the Telegram account; the bridge uses a DM, so device-level access is the whole attack surface; `/telegram-disconnect` in the tab is the kill switch |
| **Two sessions fight for one token** | medium — dropped/duplicated updates | One bot per agent; connect in a single tab; the extension documents it |
| **Cross-wired tokens** — agent A provisioned with agent B's bot | high — two agents' conversations interleave on one DM stream | per-agent var naming (`TELEGRAM_BOT_TOKEN_PI_<AGENT>`), no bare passthrough (checker), `getMe` identity assertion at boot |
| **Telegram content stored by a third party** | medium | Control traffic only; no code, no secrets |
| **Unpinned git dependency** | medium | Install once, reinstall deliberately, note the commit you installed |
| **Prompt injection via a forwarded message** | low — the paired user is the operator | Messages arrive `[telegram]`-prefixed and are visible in the transcript; the review/merge gates still apply |

## Verification recipe (manual — CI cannot reach Telegram)

```text
1. /telegram-status in the tab → connected, paired user id = operator
2. Telegram DM "ping" → reply within the tab and on the phone
3. ask for a file → the reply arrives with the attachment
4. from a SECOND Telegram account, DM the bot → no delivery (ignored)
5. "stop" mid-run → the active turn aborts
6. /telegram-disconnect → the bot stops polling; the DM goes silent
```

## Implementation order

| # | Step | State |
|---|---|---|
| 1 | this design (operator review) | **done** |
| 2 | declarative install — `PI_PACKAGES` with the commit-pinned `git:` spec | **done** (`compose.yml`, pi-personal) |
| 3 | registry `x-telegram` column + three checker rules | **done** |
| 4 | entrypoint `getMe` bot-identity assertion | **done** |
| 5 | create the bot, pair it, run the verification recipe below, record the result here | **operator** |
| 6 | a second agent only with a reason (pi-fleet-kit for status, never a coder) | **not planned** |
