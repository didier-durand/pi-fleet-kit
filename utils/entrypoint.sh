#!/usr/bin/env bash
# Entrypoint for the pi-sandbox image.
#
# Prepares the agent's git environment from env vars passed in by
# docker compose (host passthrough), then hands off to the real
# entrypoint `pi`.
#
# Why: the container has no macOS keyring / credential helper, so git
# identity and auth must come from the environment instead:
#   - GITHUB_TOKEN          -> credentials for git-over-HTTPS pushes/pulls
#                              (git's credential helper reads it; `gh` reads
#                              it directly too)
#   - GITHUB_USER_NAME      -> git commit author name
#   - GITHUB_USER_EMAIL     -> git commit author email
#   - OPENROUTER_API_KEY    -> Pi's "openrouter" provider (not used here,
#                              read by pi itself)
set -euo pipefail

# Agent identity: ONE source of truth - the compose service name, riding
# into the container on PI_OBS_RESOURCE_SERVICE=pi-agent-<name>. The mail
# dir is DERIVED from it when the bridge is activated (PI_MAILBOX=1): the
# agent name appears once in its service block, never in the trigger wiring.
case "${PI_OBS_RESOURCE_SERVICE:-}" in
  pi-agent-?*) PI_AGENT_ID="${PI_OBS_RESOURCE_SERVICE#pi-agent-}" ;;
  *) PI_AGENT_ID="${PI_AGENT_ID:-}" ;;
esac
export PI_AGENT_ID
if [ "${PI_MAILBOX:-0}" = "1" ] && [ -n "$PI_AGENT_ID" ]; then
  export PI_TRIGGER_DIR="/exchange/$PI_AGENT_ID"
fi

# Git commit identity (empty vars are fine; git just won't have a name/email
# set, which only matters when the agent commits):
git config --global user.name  "${GITHUB_USER_NAME:-}"
# Per-agent identity via Gmail plus-addressing: the base email gets
# "+<agent-id>" appended, so every agent commits under its OWN address
# (durand.didier+pi-coding-1@gmail.com, ...) while all deliveries land in
# the SAME inbox. Requires PI_AGENT_ID (the entrypoint derives it from the
# compose service identity) and the host email not already carrying a +tag.
AGENT_EMAIL="${GITHUB_USER_EMAIL:-}"
if [ -n "$PI_AGENT_ID" ] && [ -n "$AGENT_EMAIL" ]; then
  base="${AGENT_EMAIL%%@*}"; domain="${AGENT_EMAIL##*@}"
  case "$base" in
    *+*) : ;;   # already plus-tagged (e.g. by the operator) — leave untouched
    *) AGENT_EMAIL="$base+$PI_AGENT_ID@$domain" ;;
  esac
fi
git config --global user.email "$AGENT_EMAIL"

# Auth for git-over-HTTPS without a credential helper: embed the token in
# the remote URL at clone/push time is the agent's business — here we just
# make git use it automatically via an askpass-free helper. Simplest
# reliable trick: a tiny credential helper that echoes the env token.
if [[ -n "${GITHUB_TOKEN:-}" ]]; then
  # the helper is stored UNEXPANDED: ${GITHUB_TOKEN} must expand at git-commit
  # time, not at config time — hence single quotes
  # shellcheck disable=SC2016
  git config --global credential.helper '!f() { echo "username=x-access-token"; echo "password=${GITHUB_TOKEN}"; }; f'
fi

# Pre-flight warnings (the most common fleet gotcha): the bare `- GITHUB_TOKEN`
# compose entry passes the HOST value through silently — when the shell that
# launched compose did not export it, the container gets an EMPTY token and
# git commit/push fails later, far from the cause.
if [ -z "${GITHUB_TOKEN:-}" ]; then
  echo "[entrypoint] WARNING: GITHUB_TOKEN is empty — git commit/push to GitHub WILL fail." >&2
  echo "[entrypoint]            export it in the host shell (or .env) and relaunch this agent." >&2
fi
if [ -z "${GITHUB_USER_NAME:-}" ] || [ -z "${GITHUB_USER_EMAIL:-}" ]; then
  echo "[entrypoint] WARNING: git identity incomplete (GITHUB_USER_NAME / GITHUB_USER_EMAIL empty) — commits will carry no author." >&2
fi

# Optional commit signing: if a dedicated SSH signing key is mounted
# (compose: $PI_FLEET_KIT_HOME/.ssh/pi-agent-signing -> /home/pi/.ssh/signing_key), configure
# git to sign every commit with it. The key must be a SIGNING-ONLY key whose
# public half is registered on GitHub (Settings -> SSH and GPG keys ->
# type: Signing key); then commits made here show the Verified badge.
SIGN_KEY="${HOME}/.ssh/signing_key"
# A mount source that never existed on the host leaves an EMPTY DIRECTORY at
# the mount point (docker auto-creates it) — the classic silent failure.
if [[ -d "$SIGN_KEY" ]]; then   # -d catches the empty-dir case (a dir can pass -s!)
  echo "[entrypoint] ERROR: $SIGN_KEY is an EMPTY DIRECTORY — the host file ${PI_FLEET_KIT_HOME:-$HOME}/.ssh/pi-agent-signing does not exist." >&2
  echo "[entrypoint]            Export the signing key on the host:" >&2
  echo "[entrypoint]              gpg --armor --export-secret-keys <KEY-ID> > ${PI_FLEET_KIT_HOME:-$HOME}/.ssh/pi-agent-signing" >&2
  echo "[entrypoint]            then relaunch. House policy: ALL commits MUST be signed." >&2
  exit 1
fi
if [[ -s "$SIGN_KEY" ]]; then
  # signing format: a sibling <key>.format file says "gpg" or "ssh"; when
  # absent, DETECT from the key material itself (a PGP block is unambiguous —
  # guessing ssh for a PGP file produces "couldn\x27t load public key" at
  # commit time, far from the cause)
  SIGN_FORMAT="ssh"
  if [ -s "${SIGN_KEY}.format" ] && [ "$(cat "${SIGN_KEY}.format")" = "gpg" ]; then
    SIGN_FORMAT="gpg"
  elif head -1 "$SIGN_KEY" | grep -q "PGP"; then
    SIGN_FORMAT="gpg"   # auto-detected: a PGP keyblock cannot be signed as ssh
  fi
  if [ "$SIGN_FORMAT" = "gpg" ]; then
    # GPG signing needs the key IN THE KEYRING: import the mounted exported
    # secret key (one key, many uids — one per agent email). The keyring is
    # per-container ephemeral (signing-only use; recreated every boot).
    export GNUPGHOME="${HOME}/.gnupg"
    mkdir -p "$GNUPGHOME" && chmod 700 "$GNUPGHOME"
    # headless import: loopback pinentry feeds the passphrase (the key is
    # passphrase-protected; the interactive prompt would block agent boots).
    # GPG_PASSPHRASE rides the same compose passthrough as the other creds.
    gpg --batch --pinentry-mode loopback --passphrase "${GPG_PASSPHRASE:-}" --import "$SIGN_KEY" 2>/dev/null \
      || echo "[entrypoint] WARNING: GPG key import failed (wrong GPG_PASSPHRASE?) — commits will fail signature verification" >&2
    # signing itself also goes through gpg: loopback + passphrase-file
    # (a passphrase-protected key needs the passphrase at SIGN time too —
    # a passphrase-file avoids the quoting hell of embedding it in
    # gpg.program); the passphrase-less key needs no override
    if [ -n "${GPG_PASSPHRASE:-}" ]; then
      printf "%s\n" "$GPG_PASSPHRASE" > "$GNUPGHOME/passphrase"
      chmod 600 "$GNUPGHOME/passphrase"
      git config --global gpg.program "gpg --batch --pinentry-mode loopback --passphrase-file $GNUPGHOME/passphrase"
    else
      git config --global --unset gpg.program 2>/dev/null || true
    fi
    # git resolves the signing key from the committer email (the uids on the
    # imported key carry every agent address)
    git config --global user.signingkey "$(git config --global user.email)"
    # Signed-By alignment: make THIS agent's uid primary in the local keyring
    # (per-boot, ephemeral) so signatures report the agent's own address —
    # otherwise gpg reports whichever uid is primary on the shared key
    # LITERAL match (see utils/gpg-own-uid.awk): matching the email as a regex
    # silently fails for plus-addressed identities, and the failure is invisible
    # because the guard below then skips the whole step.
    MY_UID="$(gpg --with-colons --list-keys 2>/dev/null \
      | awk -F: -v e="$AGENT_EMAIL" -f /usr/local/bin/gpg-own-uid.awk)"
    # fpr carries the fingerprint in FIELD 10 of --with-colons output (asking for 11
    # yields an empty string, which the guard below then reads as "nothing to do")
    KEY_FPR="$(gpg --with-colons --list-keys 2>/dev/null | awk -F: '$1=="fpr" {print $10; exit}')"
    if [ -n "${MY_UID:-}" ] && [ -n "${KEY_FPR:-}" ]; then
      gpg --batch --pinentry-mode loopback --quick-set-primary-uid "$KEY_FPR" "$MY_UID" 2>/dev/null || true
    fi
    # Say it out loud when the alignment did not happen: a wrong Signed-By is a
    # wrong attribution on every commit this agent makes, and silence is how the
    # fleet ran for days signing as another agent.
    PRIMARY_UID="$(gpg --with-colons --list-keys 2>/dev/null | awk -F: '$1=="uid" {print $10; exit}')"
    case "$PRIMARY_UID" in
      *"$AGENT_EMAIL"*) : ;;
      *)
        echo "[entrypoint] WARNING: Signed-By will be WRONG — primary uid is '<${PRIMARY_UID:-none}>', this agent is $AGENT_EMAIL" >&2
        echo "[entrypoint]          check that the signing key carries this agent's uid and that gpg --quick-set-primary-uid succeeded" >&2
        ;;
    esac
  else
    git config --global user.signingkey "$SIGN_KEY"
  fi
  git config --global gpg.format openpgp
  git config --global commit.gpgsign true
fi

# Signing is MANDATORY (house policy): every commit by every agent must be
# signed. The mounted signing key auto-configures it above; if the key is
# absent, refuse to boot silently unsigned — the agent would otherwise
# produce unsigned commits and only find out at push time.
if [ -z "${GITHUB_TOKEN:-}" ]; then :; fi
if ! git config --global commit.gpgsign >/dev/null 2>&1 || [ "$(git config --global commit.gpgsign)" != "true" ]; then
  echo "[entrypoint] ERROR: commit signing is NOT configured (no mounted signing key at $SIGN_KEY)." >&2
  echo "[entrypoint]            House policy: ALL commits MUST be signed. Infrastructure update required:" >&2
  echo "[entrypoint]            provide ${PI_FLEET_KIT_HOME:-$HOME}/.ssh/pi-agent-signing (registered on GitHub as a Signing key)" >&2
  echo "[entrypoint]            and relaunch." >&2
  exit 1
fi

# Optional Telegram bridge self-check (docs/telegram-bridge.md): the bridge
# config lives in the agent home (telegram.json), never in compose. When it
# is present, identify the bot this agent is bridged to by calling getMe —
# a copied token would silently bridge the WRONG agent, so a mismatch with
# TELEGRAM_EXPECTED_BOT is fatal. Network failure only warns (offline boots
# must not be blocked); the bridge will not work until it is fixed.
tg_cfg="$HOME/.pi/agent/telegram.json"
if [[ -f "$tg_cfg" ]]; then
  tg_token="$(grep -o '"botToken"[[:space:]]*:[[:space:]]*"[^"]*"' "$tg_cfg" 2>/dev/null | sed 's/.*"[[:space:]]*:[[:space:]]*"//; s/"$//')"
  if [[ -n "${tg_token:-}" ]]; then
    tg_me="$(curl -fsS --max-time 10 "https://api.telegram.org/bot${tg_token}/getMe" 2>/dev/null || true)"
    tg_user="$(printf '%s' "${tg_me:-}" | grep -o '"username"[[:space:]]*:[[:space:]]*"[^"]*"' | sed 's/.*"[[:space:]]*:[[:space:]]*"//; s/"$//')"
    if [[ -n "${tg_user:-}" ]]; then
      echo "[entrypoint] telegram bridge: bot @${tg_user}"
      if [[ -n "${TELEGRAM_EXPECTED_BOT:-}" && "${tg_user}" != "${TELEGRAM_EXPECTED_BOT}" ]]; then
        echo "[entrypoint] FATAL: telegram bot @${tg_user} is not the expected @${TELEGRAM_EXPECTED_BOT} - refusing to bridge the wrong agent" >&2
        exit 1
      fi
    else
      echo "[entrypoint] WARNING: telegram.json present but getMe failed (offline, or the token was revoked) - the bridge will not work until it is fixed" >&2
    fi
  fi
fi

# Optional Pi Package auto-install: compose declares packages in PI_PACKAGES
# (space-separated specs — npm: or git:, e.g. "npm:pi-web-access" or
# "git:github.com/<owner>/<repo>@<sha>"; a git ref is pinned, a branch moves).
# Each is installed
# into the agent's persistent home if not already registered in settings.json
# — so a fresh agent home gets the fleet's packages on first launch, without
# a manual `pi install` in each TUI — and then refreshed to the latest version,
# so no agent ever boots with a stale package (see PI_PACKAGE_UPDATE).
# Failures (e.g. npm unreachable) warn but never block the agent from starting.
if [[ -n "${PI_PACKAGES:-}" ]]; then
  settings="$HOME/.pi/agent/settings.json"
  for pkg in $PI_PACKAGES; do
    if [[ -f "$settings" ]] && grep -qF "\"$pkg\"" "$settings" 2>/dev/null; then
      echo "[entrypoint] package already installed: $pkg"
    else
      echo "[entrypoint] installing Pi Package: $pkg"
      pi install "$pkg" || echo "[entrypoint] WARNING: failed to install $pkg (continuing without it)" >&2
    fi
  done

  # Float the packages to their latest version BEFORE pi starts. Two reasons:
  # (1) an installed package older than the registry makes pi print
  #     "Package Updates Available — run pi update --extensions" at every boot;
  # (2) the fleet's rule is that the image is the upgrade vehicle, so a package
  #     should not be frozen behind a manual `pi install`.
  # Cost: one registry round-trip (≈0.2s when already current, a few seconds
  # when an install is needed). Best effort: an offline boot must not be
  # blocked, and the cached version still works. Set PI_PACKAGE_UPDATE=0 to
  # skip (offline hosts, or an intentionally frozen agent home).
  if [[ "${PI_PACKAGE_UPDATE:-1}" != "0" ]]; then
    echo "[entrypoint] updating Pi Packages to their latest version"
    pi update --extensions 2>&1 | sed 's/^/[entrypoint]   /' \
      || echo "[entrypoint] WARNING: 'pi update --extensions' failed (offline?) — continuing with the installed versions" >&2
  fi
fi

# Hand off to the original entrypoint (pi) with the compose `command` args:
exec pi "$@"
