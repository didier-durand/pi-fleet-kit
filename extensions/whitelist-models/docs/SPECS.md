# whitelist-models — specifications

Version 1.0.0. Companion to `docs/whitelist-models.md` (the reasoning) and `README.md`
(the operator's view). Requirements are numbered `R1…` so a review can cite them.

## Scope

Restrict a running Pi session to an allowlist of models, by reverting any model change
that lands outside it, recording the event, and telling the operator why. A guard, not a
sandbox: the boundary is credential scoping per agent.

## Requirements

**R1 — Sources, first hit wins.** `--model-allow` → `PI_MODEL_ALLOW` →
`/fleet-policy/models.allow` → `<agent-dir>/model-pin.json` → inert. The origin is always
reported (`flag`, `env`, `policy-file`, `agent-file`, `none`).

**R2 — Required mode.** `PI_MODEL_PIN_REQUIRED=1` (trimmed; no other spelling) makes a
missing policy a reported `missing-policy` event and refuses the agent-dir source, because
that file is inside the agent's writable home. Required is satisfied by flag, env or the
read-only policy file.

**R3 — Modes.** `enforce` (default) reverts; `warn` records and notifies without changing
the model. `--model-pin-mode` / `PI_MODEL_PIN_MODE` beat the file's `mode`; an unknown mode
string is not invented — the default applies.

**R4 — Patterns.** Case-insensitive, anchored, whole-match. `*` = any run of characters
including `/`; `?` = exactly one character; all other characters literal (`{a,b}`, `**`,
`.` are literal). Each pattern is tried against `provider/id` and the bare id.

**R5 — Coverage.** `model_select` handles `set`, `cycle` and `restore`; `session_start`
checks `ctx.model` (startup `--model`, `PI_MODEL`, restore). An off-list restored model is
caught even if `model_select` fires before the policy is resolved.

**R6 — Outcomes are distinct.** `warned` (nothing changed), `reverted` (to a named model),
`unreverted` (no allowed model available — the session keeps running, loudly). No entry
may claim a block that did not happen.

**R7 — Revert target.** The previous model when it is allowed; otherwise the first allowed
*available* model; otherwise `unreverted` plus an `error` notification. The revert's own
`model_select` is suppressed by an `applying` flag, so one violation produces one entry.

**R8 — Audit.** Every event appends a `whitelist-models` session entry with `event`,
`action` (when applicable), `model`, `to`, `source`, `mode`, `at`. Entries are append-only
(the API has no update), so a revert writes `pending` before the attempt and a second entry
with its outcome after it; a `pending` with no outcome is how an interrupted revert is
visible.

**R9 — Problems are never silent.** A source that is present but unusable (`config-problem`)
is distinguished from an absent one; an empty-but-configured source is reported, because it
is usually a typo.

**R10 — Commands.** `/whitelist-models [status|check <ref>|reload]`. `check` uses the same
`ModelRef` construction and the same matcher as enforcement, so it cannot disagree.

**R11 — UI: silence, or a violation.** No status line while the policy is satisfied — a permanent
count of the operator's own configuration is noise, and a line that is always present stops being
read. The allowlist is displayed on demand by `/whitelist-models`.

A violation sets a **red** status line that **persists** for the rest of the session: it names the
refused model and the replacement, and appends a count after the first. `warn` mode paints red too
(the action differs, the violation does not), and the `unreverted` case says the session kept
running. The line is cleared on `session_shutdown`. Notifications only when `ctx.hasUI`.

**R12 — Performance.** Compiled patterns are cached per pattern string; a violation checks
the previous model first and only walks the catalogue when it must.

**R13 — Tests.** `node --test` suite covering pattern semantics, matching, parsing,
resolution precedence, required mode, the problem/absent distinction, and the **lockout
guard**: every model any fleet agent runs must pass the allowlist the fleet ships.

## Non-requirements

- Stopping a process that never loaded the extension.
- Reaching a provider whose credentials are present (R7 of the design: credential scoping).
- Enforcing anything about *subagents* a Pi session spawns; those are separate processes
  and need the same `--extension` and env to be covered.
- Replacing `enabledModels` / `--models`: they are selection scopes, not policies.

## Revisions

| Version | Change |
|---|---|
| 1.0.0 | First release. Derived from `pi-personal`'s Model Pin proposal; review corrected the audit vocabulary (R6), the silent fail-open (R9), the restore claim (R5), the `check` re-implementation (R10), the agent-writable source (R2), and added the cache (R12) and the test suite (R13). |
