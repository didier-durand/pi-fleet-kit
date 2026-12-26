# whitelist-models

Restrict a Pi session to an allowlist of models. Any model change that lands outside
the list is reverted, recorded in the session, and reported with a reason.

```bash
pi --extension ./whitelist-models.ts --model-allow "openrouter/z-ai/*,openrouter/deepseek/*"
```

**This is a guard, not a sandbox.** It runs inside the process it polices, in the same
trust domain as the model's tool calls. The boundary that actually holds is
**credential scoping per agent** — see [`docs/whitelist-models.md`](../../docs/whitelist-models.md) §7.

## What it catches

| Path | How |
|---|---|
| `/model provider/id` | `model_select` (`source: "set"`) |
| `Ctrl+P` cycling | `model_select` (`source: "cycle"`) |
| `pi.setModel()` from another extension, RPC `set_model` | same event |
| session restore (`--resume`) | `model_select` (`source: "restore"`), plus a `session_start` check |
| startup `--model`, `PI_MODEL` | `session_start` check on `ctx.model` |

## Where the list lives

First hit wins:

| # | Source | Scope |
|---|---|---|
| 1 | `--model-allow "a,b"` | one run |
| 2 | `PI_MODEL_ALLOW` | one process — **the fleet channel** (compose) |
| 3 | `/fleet-policy/models.allow` | read-only mount, when present |
| 4 | `<agent-dir>/model-pin.json` | interactive convenience; **not used** when `PI_MODEL_PIN_REQUIRED=1` |

```json
{ "allow": ["openrouter/deepseek/*", "openrouter/z-ai/glm-5.3-flash"], "mode": "enforce" }
```

`mode` is `enforce` (default: reverts) or `warn` (records and notifies, changes nothing).
`PI_MODEL_PIN_MODE` / `--model-pin-mode` override it per run — `PI_MODEL_PIN_MODE=warn`
is the safe way to roll a new policy out.

## Patterns

Case-insensitive, anchored whole-ref matches: `*` is any run of characters **including
`/`**, `?` is one character, everything else is literal (`{a,b}` and `**` are **not**
special). Each pattern is tried against `provider/id` **and** the bare id, so
`openrouter/deepseek/*` and `deepseek/deepseek-v4.1-flash-1017` both work.

## The status line: silence, or a violation

Nothing is shown while the policy is satisfied. A permanent `3 model patterns` would be
information the operator configured themselves, and a line that is always on stops being read.

**A violation paints a red line, and it stays.** It names what was refused and what replaced it,
and adds a count once there has been more than one in the session:

```
models: anthropic/claude-opus-4 refused → openrouter/z-ai/glm-5.3-flash
models: openrouter/openai/gpt-5 NOT allowed and no allowed model available — still running it (2 violations this session)
```

`warn` mode paints red too — the action differs, the violation does not. The line is cleared when
the session ends, because it belongs to that session.

## Commands — where the allowlist is displayed

```text
/whitelist-models              status: patterns, mode, source, current model, violations
/whitelist-models patterns     just the configured patterns — for tuning a glob
/whitelist-models models       the provider's catalogue resolved through the allowlist
/whitelist-models models all   …including the refused ones, each marked
/whitelist-models models <p>   another provider (default: openrouter)
/whitelist-models check <ref>  would one reference be allowed, and by which pattern
/whitelist-models reload       re-read the sources without restarting
```

`models` is the view that answers a question the patterns cannot:

```text
whitelist-models [enforce] openrouter: 5 available here · 2 allowed · 3 refused
  ✓ openrouter/z-ai/glm-5.3-flash  ← current
  ✓ openrouter/mistralai/mistral-5-nano
  … 3 refused (add `all` to list them)
```

It resolves against the models **available in this agent** (credentials included), so a glob that
matches nothing — or a pattern naming a model this agent cannot reach — is visible instead of
implied.

## Audit trail

Every event appends a `whitelist-models` session entry, visible in the session JSONL:

| `event` | `action` | Meaning |
|---|---|---|
| `violation` | `pending` | off-list, enforce mode — the revert is being attempted (see below) |
| `violation` | `warned` | off-list, warn mode — nothing changed |
| `violation` | `reverted` | off-list, switched back to `to` |
| `violation` | `unreverted` | off-list, **no allowed model was available** — the session kept running |
| `missing-policy` | — | `PI_MODEL_PIN_REQUIRED=1` and no policy could be built |
| `config-problem` | — | a source was present but unusable or empty |

`unreverted` is the entry to alert on: it is the only outcome where an unapproved model
was actually used after being detected.

`pending` is written *before* `setModel()` and is replaced in meaning by the outcome entry
that follows it. Session entries are append-only, so the two are separate lines, not one
updated line: **a `pending` with no `reverted`/`unreverted` after it means the revert never
completed** — the process died between detection and correction.
