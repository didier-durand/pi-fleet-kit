## [0.5.0] - 2026-12-10 — the PR-update marker

- `piobs mark start [--label=L] | stop | reset | show | stats` — a
  WINDOW over the session files for PR-update telemetry: start opens a
  zero point, stats aggregate only entries inside the window (parse on
  demand over the session JSONL — parse-on-demand by design, no
  resident counters), stop freezes the range (still queryable), reset
  re-zeros. Passive reader only — the OTel telemetry state is never
  touched. Markers live on the home volume (survive container
  recreation and session rotation; windows span rotated files by
  timestamp). Reason: PR updates must carry their own telemetry block
  (turns · tool calls · tokens · cost) without granting agents read
  access to the telemetry plane.

## [0.4.1] - 2026-11-30

- Footer activity breakdown: the status line now reads `pi-obs: turns: N
  · tool calls: N | otlp - spans: N · faulted hooks: N · drops: N · export
  faults: N` — `turns:` counts closed `pi.turn` spans, `tool calls:`
  closed `pi.tool <name>` spans (both tick at the same enqueue point as
  the span total, so all three agree on turn_end refreshes); the groups
  are separated by vertical bars, the fault group turns RED when any
  counter is non-zero; shown only when telemetry is active. Usage/cost
  removed from the footer: the core footer already displays tokens and $,
  so the pi-obs line carries only activity + errors. No "errors: total"
  on the footer: the three fault counters carry the state directly.
- The pipeline label names the configured exporters — `otlp -` when the
  OTLP exporter is active, `file -` when only the file exporter is,
  `otlp+file -` with both; the label never shows "otlp" when the counted
  spans land in a JSONL file only.

## [0.4.0] - 2026-12-02

- Per-run root rotation (interactive/RPC): the `pi.session` root used to
  export only at `session_shutdown`, so a running session's trace lived in
  Jaeger as orphaned `pi.run`/`pi.turn`/`pi.model` spans with no root and
  no `pi.session.id` anywhere — and a run killed before a clean exit lost
  the root forever. After EVERY settled run the root is now closed,
  exported (riding the collector's ~2s batch window) and a fresh root is
  minted with the same session attributes and the SAME derived trace id —
  the next run's spans parent to a root the backend already holds, while
  the session is still open. The fresh root records a `pi.session.rotated`
  event (semconv add-only) marking the rotation point; `pi.session.reason`
  keeps the original session_start reason on every root. Print mode keeps
  the 0.3.0 close-without-re-minting behavior (the session IS the run
  there; a fresh root would be guaranteed-empty).
- Wired the two registered-but-never-emitted metrics: `pi.cost.total`
  (counter, `$` — emitted at `message_end` when the usage payload carries
  a finite `cost.total`; mirrors the span attribute of the same name) and
  `pi.turn.duration` (histogram, `ms` — emitted at `turn_end`, measured
  from `turn_start`). The hook inventory's metric lists now match what the
  live handlers actually emit.
- `pi.tool.command` and `pi.tool.path` MIRRORED as span attributes on the
  `pi.tool <name>` span (kept on the `pi.tool.outcome` event too — the
  registry is add-only). Attributes are the queryable surface: Jaeger's
  Tags panel, attribute filters and backend-native search see the full
  command (`ls -alh /tmp`) without opening the event, the same
  backend-proof pattern as the R13 `pi.mailbox.session_ids` mirror.
- Footer span counter: the status line now reads `pi-obs: … tok · $… ·
  spans: N · errors: …` — a live count of enqueued spans (the telemetry
  pipeline's per-signal counter, refreshed on turn_end and agent_settled),
  shown only when telemetry is active; absent when no exporter is
  configured so the inactive footer keeps its exact previous shape.

## [0.3.0] - 2026-12-01

- Print-mode prompt capture: pi only fires the `input` hook for
  interactive typed input, so piped runs (print mode — scripts, CI
  kicks, `docker compose run -T`) recorded the LLM answer but never
  the prompt. pi-obs now synthesizes the missing `pi.user.input`
  events from `agent_end`'s message list (`pi.source: "print"`),
  deduped per run against the interactive/rpc/extension input events
  by content hash — every prompt of every run lands on the session
  span regardless of how the agent was driven. Repeated identical
  prompts in later runs record again (pi carries only the run's own
  messages in `agent_end`). Semconv `pi.source` gains the `print`
  value.
- Per-call LLM prompt facts on every `pi.model` span (before_provider_
  request): `pi.prompt.messages` (message count, re-sent history
  included), `pi.prompt.characters`, `pi.prompt.last_role` and
  `pi.prompt.hash` (content hash of the request TAIL — the message
  that triggered this call — joinable to the `pi.user.input` event
  hash on the session span). The tail verbatim,
  `pi.prompt.text`, is opt-in (PI_OBS_CAPTURE_PROMPTS=1, R2
  redacted). The full conversation history is re-sent by every call
  and is deliberately NOT duplicated per span.
- R13 links mirrored as a span attribute: Jaeger's OTLP leg was
  observed DROPPING link-bearing session spans entirely (orphaned
  children, 9 runs / 0 roots in a trace whose root existed in the
  archive). `pi.mailbox.session_ids` (comma-joined sender session
  ids) now mirrors the links on the session span — attributes are
  never rejected, so the cross-agent correlation survives in every
  backend; native links remain for backends that support them and in
  the archive.
- Root span survives killed print-mode runs: the `pi.session` root was
  enqueued only at `session_shutdown`, so a run ended uncleanly
  (timeout, signal, exit race) exported its children but lost the root
  — orphaned `pi.run` spans in Jaeger. In print mode (`ctx.mode` with
  no UI) the root now closes and exports at `agent_settled` (the
  session IS the run there), riding an already-drained batch; R13
  mailbox links attach there too. Interactive/RPC sessions keep the
  whole-session root closed at shutdown.
## [0.2.0] - 2026-11-27

- Distributed traces across agents (R13): live session traces derive
  deterministically from the session id (`deriveTraceId` — replay
  parity); a mailbox delivery (appended by the prompt-trigger
  extension as a `mailbox` session entry) becomes an OTLP SPAN LINK on
  the receiver session span — `traceId = deriveTraceId(sender
  session_id)` + the `pi.mailbox.session_id` link attribute.
- The footer status is PERMANENT by default (`PI_OBS_STATUS_VISIBLE=1`):
  "pi-obs: turns: 0 · tool calls: 0 · spans: 0 · errors: total: 0 - …" from launch; `0` restores
  the dynamic empty-at-zero appearance. The footer value names itself
  ("pi-obs: …") so the two footer extensions (pi-obs, git-status) are
  distinguishable. The WHOLE segment renders in the standard pi footer grey; the error
  breakdown is ALWAYS displayed (zeroed when clean), updated live, and
  turns RED the moment at least one error is detected. It
  carries a LIVE error report — `errors: total: N - faulted hooks: H -
  drop events: D - exporter faults: E` — updated the moment a fault is
  detected; `/pi-obs status` carries the same breakdown; zero faults
  keeps the footer clean.
- `pi.tool.input` registered in the semconv table (R4 add-only) — the
  tool_call handler no longer disables itself under
  `PI_OBS_CAPTURE_TOOL_IO=1`.
- Redaction tightened: credential-shaped assignments inside JSON
  (compact `JSON.stringify` and JSON-in-JSON escaped quotes) redact
  like shell/YAML `key=value` text.
- `/pi-obs errors`: list the detected error events in real time (a
  bounded in-session ring — category, time, detail; `--reverse` for
  newest first; the durable copy stays in the OTel log records).
- `/pi-obs reset-errors`: zero the footer error counters and clean the
  footer on demand; detection re-arms (new faults counted fresh),
  faulted hooks stay disabled (R1).

# Changelog

## [0.1.9] - 2026-11-19

- Version bump from 0.1.8 (see `git log pi-obs-0.1.8..pi-obs-0.1.9` for changes).
- Imported into pi-fleet-kit and aligned to the house package layout:
  publishable manifest (no `private`), `license`/`repository` fields,
  same field order as `pi-git-status`/`pi-prompt-trigger`. The repo's
  extension sanity checker (`utils/check-extension.sh`) now covers
  pi-obs; its tsc gate gained `--allowImportingTsExtensions` (multi-file
  extensions import with explicit `.ts` extensions, as loaded by pi).

## [0.1.8] - 2026-11-19

- Version bump from 0.1.7 (see `git log pi-obs-0.1.7..pi-obs-0.1.8` for changes).

## [0.1.7] - 2026-11-18

- Version bump from 0.1.6 (see `git log pi-obs-0.1.6..pi-obs-0.1.7` for changes).

## [0.1.6] - 2026-11-18

- Version bump from 0.1.5 (see `git log pi-obs-0.1.5..pi-obs-0.1.6` for changes).

## [0.1.5] - 2026-11-18

- Version bump from 0.1.4 (see `git log pi-obs-0.1.4..pi-obs-0.1.5` for changes).

## [0.1.4] - 2026-11-18

- Version bump from 0.1.3 (see `git log pi-obs-0.1.3..pi-obs-0.1.4` for changes).

## [0.1.3] - 2026-11-18

- Versioning follows the TypeScript convention: `package.json` is the single
  source of truth; the OTel resource, instrumentation scopes, and the `piobs`
  CLI derive it via `src/version.ts` (anti-drift test included).
- `utils/bump-pi-obs.sh` — parametrized release flow in one command
  (`--patch/--minor/--major/--version=X.Y.Z [--no-push]`): bump, signed
  commit, signed tag `pi-obs-vX.Y.Z`, push, and the release artifact
  `pi-obs-vX.Y.Z.tgz` in the package root.
- Pi package conventions: explicit `pi` manifest (extension at the package
  root), `pi-package` keyword, host package in `peerDependencies` (type-only
  import — never bundled), this changelog.

## [0.1.2]

- First release cut with the bump flow (see 0.1.3).

## [0.1.1]

- Packaging as an allowlist: `npm pack` ships exactly the runtime payload
  (shim + `src/` + `bin/` + README) — 17 files, ~48 kB, zero dependencies;
  verified standalone in a bare directory (CLI, report, and `pi -e` load).

## [0.1.0]

- Initial release: OpenTelemetry observability for the pi agent — live
  capture of all 41 hooks (spans/metrics/logs), dual exporters (file +
  OTLP/HTTP), R2 redaction, post-mortem replay (`piobs` CLI), and a
  black-box suite with otelcol + weaver conformance.
