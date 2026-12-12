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

Install the extension itself once per agent home (persists in the
volume):

```bash
pi install git:github.com/badlogic/pi-telegram
```

Config lands in `~/.pi/agent/telegram.json` — the persistent home
volume, so it survives container recreation. Inbound images and files
are downloaded to `~/.pi/agent/tmp/telegram`.

## Fleet config changes — deliberately none in compose

| Layer | Change |
|---|---|
| **compose.yml** | **none.** No token, no env var, no new mount: the extension is installed into the agent home and configured by the operator in the TUI |
| **.env** | none |
| **Dockerfile** | none (installable from git at runtime; optional `PI_PACKAGES` line only if you want a rebuild-from-scratch path — see the pinning caveat) |
| **entrypoint** | none. The door is closed until a human runs `/telegram-connect`; **operator action is the authorization**, which no env-var guard can match |
| **registry** | optional `x-telegram` column marking which agents are bridged |

This is the minimal-change property the fleet wants: an agent's ability to
be reached from a phone is a **runtime, per-session, operator-granted**
property — not a configuration constant.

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

## Risk register

| Risk | Severity | Mitigation |
|---|---|---|
| **Bot discovered and paired first** by a stranger (bot usernames are enumerable) | **high** — a stranger then holds operator authority over an agent with `GITHUB_TOKEN` and the signing key | Create bot → connect → `/start` **in one sitting**; verify `/telegram-status`; on any doubt, revoke the token in BotFather and re-pair. Never leave a created bot uncon­nected overnight |
| **Phone compromise** (Telegram session hijacked) | high | 2FA on the Telegram account; the bridge uses a DM, so device-level access is the whole attack surface; `/telegram-disconnect` in the tab is the kill switch |
| **Two sessions fight for one token** | medium — dropped/duplicated updates | One bot per agent; connect in a single tab; the extension documents it |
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

1. this design (operator review)
2. install + pair on pi-personal, run the verification recipe, record the
   result in this doc
3. if it holds: optional registry `x-telegram` column + a `PI_PACKAGES`
   line for reproducibility
4. only then consider a second agent — and only one with a reason
   (pi-fleet-kit for fleet status, never a coder: a phone door on a
   write-capable agent adds exposure without adding leverage)
