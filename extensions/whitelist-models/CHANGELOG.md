# Changelog

## [1.1.0] - 2026-12-26 — the status line only speaks when something is wrong

`models [enforce] 3 model patterns` was permanent, and permanent is invisible: it told the
operator a number they had configured themselves one compose file ago. Removed.

- **Silence while the policy holds.** No status line at startup, none on an allowed switch.
- **A violation paints red and stays.** It names the refused model and the replacement, and
  appends a count after the first, so a repeat offender is visible without reading the transcript.
  `warn` mode paints red as well — the action differs, the violation does not — and the
  `unreverted` case says the session kept running on a model it was told not to use.
- **The allowlist is a command**, not a banner: `/whitelist-models` prints the patterns, the mode,
  the source, and whether the current model is inside the list.
- **Two views instead of one blob**: `/whitelist-models patterns` shows the rules alone (for tuning
  a glob), and `/whitelist-models models [provider] [all]` resolves the provider's **available**
  catalogue through the allowlist — `5 available here · 2 allowed · 3 refused`, each allowed model
  marked, the current one arrowed, and `all` to list the refused ones too. The default provider is
  `openrouter`; a provider with no credentials says so instead of showing an empty list.
- 6 new extension-level tests (32 total): no line at startup · red on revert · the line survives a
  later allowed switch · red in warn mode · the unreverted wording · the command still shows the list.


## [1.0.1] - 2026-12-24

- **Status line says what it counts.** `[enforce] 3 pattern(s)` became
  `models [enforce] 3 model patterns`: the footer renders the text without the status key,
  so the line has to be self-describing — and "patterns" alone did not say *of what*.

## [1.0.0] - 2026-12-24 — whitelist-models

First release, derived from `pi-personal`'s *Model Pin* proposal (`msg-1798105020942-39894`)
and corrected during review. A guard, not a sandbox: it reacts to a model change and
switches back, records what happened, and says why.

- **Allowlist sources, first hit wins**: `--model-allow` → `PI_MODEL_ALLOW` →
  `/fleet-policy/models.allow` (read-only mount) → `<agent-dir>/model-pin.json`.
- **`PI_MODEL_PIN_REQUIRED=1`** makes a missing policy an error instead of inert, and
  **refuses the agent-dir file** — agent-writable policy is not policy.
- **Audit entries distinguish outcomes**: `warned` / `reverted` / `unreverted` / `pending`,
  never a blanket `blocked` for events where nothing was blocked.
- **An unusable config is a reported problem**, not a silent inert: "file is present and
  broken" and "no file" are different conditions.
- **Defensive revert**: back to the previous model when it is allowed, otherwise to the
  first allowed *available* model, otherwise an `unreverted` entry plus a notification —
  a session is never left without a working model, and never left on an unapproved one
  without saying so.
- **`/whitelist-models [status | check <ref> | reload]`**; `check` uses the runtime's own
  matcher, so it cannot disagree with enforcement.
- **Pattern language**: `*` (crosses `/`), `?` (one char), case-insensitive, anchored;
  `{a,b}` and `**` are literal, deliberately — a policy language that silently accepts a
  pattern it does not implement is worse than a small one.
- 26 unit tests, including the lockout guard: every model the fleet runs must pass the
  allowlist the fleet ships.
