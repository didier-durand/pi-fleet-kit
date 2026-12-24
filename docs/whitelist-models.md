# whitelist-models — restricting a session to an allowlist of models

The fleet runs three models. This extension makes that a rule instead of a convention: a
session configured for `PI_FLEET_MODEL_2` cannot be switched to anything else, whether by
`/model`, `Ctrl+P`, an RPC `set_model`, or a restored session.

Derived from `pi-personal`'s *Model Pin* proposal (`msg-1798105020942-39894`), amended in
review — §9 lists what changed and why.

```text
compose.yml (every agent)
  - PI_MODEL_ALLOW=${PI_FLEET_MODEL_1},${PI_FLEET_MODEL_2},${PI_FLEET_MODEL_3}
  - PI_MODEL_PIN_REQUIRED=1
  command: [..., "--extension", "/repo-extensions/whitelist-models/whitelist-models.ts"]
```

## 1. What it is, and what it is not

**A guard, not a sandbox.** It runs inside the process it polices, in the same trust
domain as the model's tool calls. Two consequences, both real:

- a session started without `--extension …/whitelist-models.ts` is unguarded;
- an agent that can write `auth.json`, export a key, or add a `models.json` entry can mint
  its own path to a provider regardless of what the allowlist says.

So the control that actually holds is **credential scoping per agent** (§7). This
extension is the *policy layer*: fast refusal, a clear message, an audit trail. Treating
it as the boundary is the mistake the design exists to prevent.

## 2. Where the list lives

First hit wins, so a run can always be tightened without editing files:

| # | Source | Scope | Use |
|---|---|---|---|
| 1 | `--model-allow "a,b,c"` | one process | testing, CI overrides |
| 2 | `PI_MODEL_ALLOW` env | one process | **the fleet channel** — set per agent in `compose.yml` |
| 3 | `/fleet-policy/models.allow` | read-only mount | the `~/.guard:/fleet-policy:ro` pattern, when present |
| 4 | `<agent-dir>/model-pin.json` | this box, all sessions | interactive convenience |
| — | nothing | — | **inert**, and says so once |

`PI_MODEL_PIN_REQUIRED=1` changes two things: no policy becomes a startup **error** (not a
quiet inert), and **source 4 is refused** — the agent-dir file lives in the agent's own
home volume, so an agent could widen a single-source policy by writing
`{"allow": ["*"]}`. Agent-writable policy is not policy; that is the same lesson as the
exec allowlist that had to move out of an env var (`f0314db`).

`mode` is `enforce` (default, reverts) or `warn` (records and notifies, changes nothing).
`PI_MODEL_PIN_MODE` / `--model-pin-mode` override it for a run.

**Why not `settings.json`.** Its schema has `additionalProperties: true`, so an unknown key
survives — but an extension writing policy into host-owned config is a trap: it is loaded,
cached and rewritten by the host, and will collide with a future core feature.

**Why not `enabledModels` / `--models` / `/scoped-models`.** They are the opposite of an
allowlist. In `dist/core/agent-session.js`, `_addPersistedDefaultToNonEmptyScope()` appends
any model you switch to onto `enabledModels` **and persists the widened list** — a scope
grows to accommodate every model ever used, and nothing rejects `/model provider/id`
outside it. They are selection conveniences; this is a policy.

## 3. Patterns

Case-insensitive, anchored, whole-ref matches:

| Token | Means |
|---|---|
| `*` | any run of characters, **including `/`** |
| `?` | exactly one character |
| anything else | literal, including `{`, `}`, `$` and `.` |

`{a,b}` alternation and minimatch's `**` are **not** supported — deliberately. A policy
language that silently accepts a pattern it does not implement is worse than a small one;
`**` degrades to `*`, which matches a superset, so a pattern written for minimatch never
under-matches silently.

Each pattern is tried against `provider/id` **and** the bare id, mirroring core's two-way
convention. Model ids may themselves contain `/`
(`openrouter/deepseek/deepseek-v4.1-flash-1017`), so `provider` is everything before the
**first** slash. Catalog aliases carry a `~` prefix (`~anthropic/claude-haiku-latest`);
the `~` is part of the id, so a pattern omitting it will not match.

## 4. What it intercepts

| Path | Covered | How |
|---|---|---|
| `/model provider/id` | ✅ | `model_select` (`source: "set"`) |
| `Ctrl+P` cycling | ✅ | `model_select` (`source: "cycle"`) |
| `pi.setModel()` from another extension, RPC `set_model` | ✅ | same event |
| Session restore (`--resume`) | ✅ | `model_select` (`source: "restore"`) **and** the `session_start` check |
| Startup `--model`, `PI_MODEL` | ✅ | `session_start` check on `ctx.model` |
| A second `pi` process, another agent, a shell | ❌ | out of process |
| A provider your credentials already cover | ❌ | §7 |

A `restore` event can arrive **before** `session_start` has resolved the policy, in which
case the handler is inert and the `session_start` check is what catches an off-list
restored model. That is why both exist; neither is redundant.

On an RPC `set_model` the caller still gets a success response — the command succeeded, the
guard reverted afterwards — so the authoritative value is the later `get_state` or
`model_changed` event, not the command reply.

## 5. Outcomes, and why the audit entry distinguishes them

| Situation | Action | Entry |
|---|---|---|
| off-list, `warn` | notify warning, change nothing | `violation` / `warned` |
| off-list, `enforce`, revert about to be attempted | — | `violation` / `pending` |
| off-list, `enforce`, previous model allowed | `setModel(previous)` | `violation` / `reverted` |
| off-list, `enforce`, no previous or previous also off-list | `setModel(first allowed *available*)` | `violation` / `reverted` |
| off-list, `enforce`, **nothing allowed is available** (no credential) | notify `error`, model unchanged | `violation` / `unreverted` |
| policy required but absent | notify `error` | `missing-policy` |
| a source present but unusable or empty | notify warning | `config-problem` |

`pending` is written before the `setModel()` call and followed by the outcome. Entries are
append-only, so an interrupted revert shows as a `pending` with no outcome — the one state
that means "detected but not corrected".

The first version wrote `blocked` in the first, second and fourth cases alike — so the trail
could not answer the one question it exists for ("was it allowed?"), and `blocked` was a
lie in two of the three. `unreverted` is the entry to alert on: it is the only outcome where
an unapproved model was actually used after being detected.

Leaving the session on a working model beats leaving it with none, which is why the
`unreverted` case does not simply refuse to continue. The entry and the error notification
are what make it safe: a silent pass would not be.

## 6. Commands

```text
/whitelist-models               status: list, mode, source, current model, violations
/whitelist-models check <ref>   would this model be allowed, and by which pattern
/whitelist-models reload        re-read the sources without restarting
```

`check` builds the same `ModelRef` the runtime uses and calls the same matcher, so it
cannot disagree with enforcement — a re-implementation in the command was one of the
defects found in review (§9).

## 7. The real boundary: credentials

The extension runs as the agent. What it cannot do is stop an agent that can obtain a
credential. So the boundary is **per-agent credential scoping** in `compose.yml`:

- only the keys for the providers that agent may use — the fleet uses one provider
  (`openrouter`) for all three models, so this is one key, not three;
- no ambient cloud credentials (`AWS_*`, `GOOGLE_*`, … ) passed through;
- `models.json` restricted to the same provider set.

That boundary does not depend on the model cooperating, which is the property the extension
lacks. Deployment order, if a narrower policy is ever wanted: credential scoping →
`PI_MODEL_ALLOW` → `warn` for a week (read the entries; expect false refusals from aliases)
→ `enforce`.

## 8. Fleet wiring

| Piece | Where |
|---|---|
| `PI_MODEL_ALLOW` = the three fleet models | every agent service in `compose.yml` |
| `PI_MODEL_PIN_REQUIRED=1` | every agent service |
| `--extension …/whitelist-models.ts` | every agent's `command:` |
| `Nudge`-style visibility | the `Models` column of the generated registry |
| invariant "every model an agent may run is allowed" | `utils/check-compose-consistency.sh` |
| unit tests | `utils/run-tests.sh whitelist-models` in `whitelist-models-unit-tests.yml` |

The operator never has to remember the list: `PI_FLEET_MODEL_1..3` in `.env` are the same
variables the agents' `--model` flags use, so an allowlist that misses a model the fleet
runs is impossible by construction — and CI proves it (`check-compose-consistency.sh`
resolves each agent's `--model` against its own allowlist).

## 9. What review changed from the proposal

| # | Proposal | Now | Why |
|---|---|---|---|
| 1 | `blocked` for every violation | `warned` / `reverted` / `unreverted` | the trail claimed blocks that did not happen |
| 2 | an unparseable file → inert, "reported" | reported as `config-problem` with the parse error | the stored error was never shown: fail-open was silent |
| 3 | "`model_select` does not fire on restore" | it does (`source: "restore"`), and both checks stay | the type says so; the doc would have invited deleting the startup check |
| 4 | `/model-pin-check` re-split the ref | same matcher as the runtime | `~alias/id` read NOT allowed for an allowed model |
| 5 | no `PI_MODEL_PIN_REQUIRED` (open question 1) | implemented, and it refuses the agent-writable file | a fleet invariant cannot rest on a source the agent can rewrite |
| 6 | agent-dir JSON as source 3 | moved to 4, after a read-only mount | policy files, not agent-writable ones |
| 7 | no unit tests (5 manual runs) | 26 tests, including the lockout guard | the one extension whose mistakes are silent |
| 8 | patterns recompiled per check | cached | `firstAllowed()` walks the whole catalogue |
| 9 | status line never cleared | cleared on `session_shutdown` | the UI outlives the session |
| 10 | name `model-pin` | `whitelist-models` | the operator's name |
