/**
 * prompt-trigger extension — file-triggered prompts + agent mailbox
 * (SPECS v1.1.0: R1–R8 shipped in v0.1.0; R9–R12 the mailbox protocol).
 *
 * Two consumption passes per tick, over one watched directory
 * (PI_TRIGGER_DIR, mounted as /exchange):
 *
 * 1. MAILBOX pass (R9–R12): `inbox/` holds JSON envelopes
 *    (id, from, to, type request|reply|error, correlation_id, created,
 *    body, attempts — built by send.sh, never hand-crafted). Processing:
 *      ledger check (at-most-once) → atomic claim (mv inbox → working)
 *      → fail-closed parse (malformed → failed/) → deliver the body
 *      (as a user prompt, followUp-queued when busy) → reply on settle
 *      (type reply, correlation_id echoed, body = the turn's final
 *      assistant text, written ATOMICALLY to the sender's inbox).
 *      Completion: working → processed. Failure: working → failed
 *      (MAX_ATTEMPTS via the envelope's attempts counter).
 *
 * 2. LEGACY pass (R3–R8, unchanged): raw (non-envelope) files in the
 *    exchange ROOT are plain prompts — stability window, directives
 *    (/new [kickoff]), consumed by deletion. The transition rule of R9:
 *    root = legacy prompts, inbox/ = envelopes.
 *
 * Idle cost: a readdir + stat per file every poll interval — zero tokens.
 * Tokens are consumed only when a prompt (or reply) is actually delivered.
 *
 * Config: PI_TRIGGER_DIR (in-container path). Unset → extension dormant.
 */

import * as fs from "node:fs";
import * as path from "node:path";
import type {
	ExtensionAPI,
	ExtensionCommandContext,
	ExtensionContext,
} from "@earendil-works/pi-coding-agent";
import {
	buildReply,
	contentText,
	newEnvelopeId,
	parseEnvelope,
	serializeEnvelope,
	type Envelope,
	type EnvelopeType,
} from "./src/envelope.ts";
import { dedupeWindowMs, markReplySent, shouldSuppressReply } from "./src/reply-dedupe.ts";
import { Type } from "typebox";
import {
	NUDGE_MAX_SCHEDULES,
	NUDGE_MAX_TICKS_CAP,
	NUDGE_MIN_MINUTES,
	advanceSchedule,
	clearNudgeStates,
	dueSchedules,
	loadNudgeStates,
	newSchedule,
	nudgeConfigFromEnv,
	type NudgeBy,
	nudgePrompt,
	nudgeStatusLine,
	saveNudgeStates,
	scheduleLine,
	type NudgeState,
	parseMinutes,
	parseTicks,
} from "./src/nudge.ts";

const POLL_MS = 1500;          // poll interval (token-free idle)
const STABILITY_MS = 500;      // file must be this old + unchanged to be consumed
const MAX_FILES_PER_TICK = 5;  // cap per tick (observation cap): keeps turns sequential
const MAX_ATTEMPTS = 3;        // delivery attempts before failed/ (envelope attempts counter)
const deliveryAttempts = new Map<string, number>(); // legacy file prompts: rejections before failed/
const PROCESSED_KEEP = 100;    // processed/ retention: keep the last N handled messages

interface PendingFile {
	file: string;
	size: number;
	mtimeMs: number;
	seenAt: number; // first poll tick where this size/mtime was observed
}

/** Move a file atomically within the exchange filesystem; false when lost. */
function moveTo(from: string, to: string): boolean {
	try {
		fs.mkdirSync(path.dirname(to), { recursive: true });
		fs.renameSync(from, to);
		return true;
	} catch {
		return false;
	}
}

export default function (pi: ExtensionAPI) {
	let dir: string | undefined;
	let timer: NodeJS.Timeout | undefined;
	let busy = false; // streaming in progress
	let lastTickAt = 0;
	const pending = new Map<string, PendingFile>(); // legacy pass: path -> observation

	// --- footer status (the operator's view of THIS agent's mail activity) ---
	// sent      = outgoing envelopes confirmed by send.sh output (observed on
	//             the bash tool results — send.sh is external to this extension)
	// received  = envelopes delivered as prompts (requests AND replies)
	// failed    = envelopes THIS receiver moved to failed/ (malformed, max attempts)
	const mail = { sent: 0, received: 0, failed: 0, duplicates: 0 };
	// per-send details for /pi-trigger list (session-scoped: send.sh prints the
	// envelope path + ids; the envelope itself lives in the RECIPIENT's dir)
	const sentLog: Array<{ id: string; to: string; at: string }> = [];
	let uiCtx: ExtensionContext | null = null;
	const STATUS_KEY = "pi-trigger";
	const ANSI_DIM_GREY = "\x1b[38;5;102m"; // the pi footer dim grey (same byte as pi-obs)
	const ANSI_RESET = "\x1b[0m";
	function renderMailStatus(): void {
		const ctx = uiCtx as unknown as { hasUI?: boolean; ui?: { setWidget?: (key: string, lines: string[], opts: unknown) => void } } | null;
		if (ctx === null || ctx.hasUI !== true || ctx.ui?.setWidget === undefined) return;
		const dupes = mail.duplicates > 0 ? ` · dupes: ${mail.duplicates}` : "";
		// `nudge: N` is the number of ACTIVE schedules, always shown so a glance answers
		// "is anything scheduled?" — the per-schedule counters (ticks/budget) are one
		// command away in /pi-trigger nudge, because the footer is not a table.
		const nudge = ` · nudge: ${nudgeStates.length}`;
		const value = ANSI_DIM_GREY + `pi-trigger: sent: ${mail.sent} · received: ${mail.received} · failed: ${mail.failed}${dupes}${nudge}` + ANSI_RESET;
		ctx.ui.setWidget(STATUS_KEY, [value], { placement: "belowEditor" });
	}

	// nudge state (docs/nudge.md): a self-triggered prompt on an interval. Off unless
	// PI_NUDGE_MINUTES is set; persisted next to the mailbox state so a recreated
	// session resumes the cadence instead of silently losing it.
	// Reload (SPECS R18): a directive, not a prompt. Pi cannot reload while the agent
	// is running, and only a COMMAND handler gets the context that can (ctx.reload()).
	// So a /reload request is recorded, and dispatched as our own command once the
	// agent settles — the pattern the Pi docs prescribe.
	let reloadPending = false;
	// `/new` has the SAME context problem as reload: newSession() lives on
	// ExtensionCommandContext (a command handler), and the mailbox tick only has
	// ExtensionContext. Calling it there throws "ctx.newSession is not a function",
	// which is what users saw. The directive therefore dispatches OUR command.
	let newSessionPending = false;
	let newSessionKickoff = "";
	// A restart is a destructive verb: one pending request, dispatched as our own command
	// (only a command context has newSession; shutdown exists everywhere but one path is
	// simpler to reason about), and never guessed from an ambiguous directive.
	let restartPending: { fresh: boolean; reason: string; from: string } | null = null;

	let nudgeTimer: ReturnType<typeof setInterval> | undefined;
	// several schedules may coexist (docs/nudge.md): each fires on its own cadence
	let nudgeStates: NudgeState[] = [];
	let nudgeBusy = false;
	const nudgeConfig = nudgeConfigFromEnv();

	// mailbox state
	let ledgerIds = new Set<string>();       // handled message ids (R11: at-most-once)
	const workingReplies = new Map<string, Envelope>(); // working/<file>.json -> request envelope (reply on settle)
	let selfId = "";                          // this agent's exchange dir name
	let sessionId = "";                       // this agent's pi session id (envelope identity + replies)

	/** Publish this session's identity for send.sh (R13): a dotfile in the
	 *  exchange ROOT — invisible to the legacy prompt pass (dotfiles are
	 *  never consumed). Atomic; best-effort (R1: a failed write only costs
	 *  the sender identity, reported by send.sh as a loud, fail-closed error). */
	function publishSenderIdentity(d: string): void {
		try {
			const tmp = path.join(d, ".sender.tmp");
			fs.writeFileSync(tmp, JSON.stringify({ session_id: sessionId }));
			fs.renameSync(tmp, path.join(d, ".sender"));
		} catch { /* identity publication is best-effort */ }
	}

	// --- ledger (R11) ---------------------------------------------------------

	const ledgerPath = (d: string): string => path.join(d, "ledger.ndjson");

	function loadLedger(d: string): void {
		ledgerIds = new Set();
		try {
			for (const line of fs.readFileSync(ledgerPath(d), "utf-8").split("\n")) {
				if (!line.trim()) continue;
				try {
					const doc = JSON.parse(line) as { id?: unknown };
					if (typeof doc.id === "string") ledgerIds.add(doc.id);
				} catch { /* one bad ledger line never breaks the load (R1) */ }
			}
		} catch { /* no ledger yet — empty set */ }
	}

	function ledgerAppend(d: string, id: string, note: string): void {
		try {
			fs.appendFileSync(ledgerPath(d), `${JSON.stringify({ id, at: new Date().toISOString(), note })}\n`);
			ledgerIds.add(id);
		} catch { /* ledger write failures never block the agent (R1) */ }
	}

	// --- maildir layout (R10) ---------------------------------------------------

	function setupMaildir(d: string): void {
		for (const sub of ["inbox", "working", "pending", "processed", "failed"]) {
			try {
				fs.mkdirSync(path.join(d, sub), { recursive: true });
			} catch { /* existing dir or unwritable: dormant-safe (R1) */ }
		}
	}

	/** processed/ retention: keep the last PROCESSED_KEEP files (by name/time). */
	function pruneProcessed(d: string): void {
		const processed = path.join(d, "processed");
		let names: string[] = [];
		try {
			names = fs.readdirSync(processed).filter((n) => !n.startsWith(".")).sort();
		} catch {
			return;
		}
		const excess = names.length - PROCESSED_KEEP;
		for (let i = 0; i < excess; i++) {
			try { fs.unlinkSync(path.join(processed, names[i])); } catch { /* gone is fine */ }
		}
	}

	/** R10 crash recovery: replay claimed-but-unfinished work/ at startup. */
	function recoverWorking(pi: ExtensionAPI, ctx: ExtensionContext, d: string): void {
		const working = path.join(d, "working");
		let names: string[] = [];
		try {
			names = fs.readdirSync(working).filter((n) => !n.startsWith("."));
		} catch {
			return;
		}
		for (const name of names) {
			const claimed = path.join(working, name);
			const id = name.replace(/\.json$/, "");
			if (ledgerIds.has(id)) {
				// the work was done (delivered + ledgered) but the crash lost the
				// reply: answer the sender with an error reply — never re-deliver
				// (at-most-once work, R11).
				const env = parseEnvelope(safeRead(claimed));
				if (env && env.type === "request") {
					writeReply(d, selfId, env, `processing was interrupted by a restart; the result was lost — please resend the request`, "error");
				}
				moveTo(claimed, path.join(d, "processed", name));
				continue;
			}
			// un-ledgered: the claim happened but delivery never did — re-deliver
			// (the file is already claimed; process it on the next tick via the
			// working scan)
		}
	}

	// --- delivery + replies ---------------------------------------------------

	function finalAssistantText(ctx: ExtensionContext): string | undefined {
		try {
			const branch = (ctx as { sessionManager?: { getBranch?: () => unknown[] } }).sessionManager?.getBranch?.() ?? [];
			for (let i = branch.length - 1; i >= 0; i--) {
				const entry = branch[i] as { message?: { role?: unknown; content?: unknown } } | undefined;
				if (entry?.message?.role === "assistant") {
					return contentText(entry.message.content);
				}
			}
		} catch { /* no branch/session access: no reply body (R1) */ }
		return undefined;
	}

	/** R14: the attachment manifest line for a delivered envelope — tells the
	 *  receiving LLM where the files live (paths derivable: the receiver's own
	 *  exchange dir + the message id). `null` when the envelope carries none. */
	function attachmentsManifest(env: Envelope): string | null {
		const list = env.attachments;
		if (!list || list.length === 0) return null;
		const paths = list.map((a) => `/exchange/${selfId}/attachments/${env.id}/${a.name}`);
		return `[mailbox attachments: ${paths.join(", ")}]`;
	}

	/** Canonical attachment identity: names, sizes and digests, order-independent. */
	function attachmentKey(list?: { name?: string; bytes?: number; sha256?: string }[]): string {
		if (!Array.isArray(list) || list.length === 0) return "";
		return list
			.map((a) => `${a.name ?? ""}:${a.bytes ?? ""}:${a.sha256 ?? ""}`)
			.sort()
			.join("|");
	}

	/**
	 * Receiver-side duplicate detection, scoped to REPLIES only (R12b).
	 *
	 * A reply is a duplicate when `processed/` holds one that is
	 *   same sender, same correlation, **same body**, inside the dedupe window.
	 *
	 * The body is the discriminator, and leaving it out was a defect with a
	 * named victim: pi-developer-1 received an INTERIM report and then an
	 * ESCALATION from the same agent for the same request, 78 s apart and 300
	 * bytes different, and the escalation was skipped as a "duplicate"
	 * (2026-12-27). Matching on (sender, correlation) alone cannot tell a
	 * transport duplicate from the second half of a dialog — and a dialog is
	 * the house protocol: one message to acknowledge, one to deliver proof.
	 *
	 * The window stays for the same reason it exists on the sender side
	 * (docs/duplicate-replies.md): the observed duplicate is 2 s apart, and an
	 * identical body hours later is more likely a retry after a lost turn than
	 * a re-transmission. Outside the window we inject — a duplicate costs a
	 * turn, a swallowed answer costs the dialog.
	 *
	 * Requests are never deduped here: a re-sent order is a legitimate act by a
	 * sender whose reply was lost, and swallowing it would stop work.
	 */
	function isDuplicateReply(d: string, env: Envelope, nowMs: number): boolean {
		if (env.type !== "reply" || !env.correlation_id) return false;
		const windowMs = dedupeWindowMs();
		if (windowMs <= 0) return false;
		try {
			const dir = path.join(d, "processed");
			for (const name of fs.readdirSync(dir)) {
				if (!name.endsWith(".json")) continue;
				try {
					const prev = JSON.parse(fs.readFileSync(path.join(dir, name), "utf8")) as {
						type?: string; from?: string; correlation_id?: string; body?: string;
						created?: string; attachments?: { name?: string; bytes?: number; sha256?: string }[];
					};
					if (prev.type !== "reply") continue;
					if (prev.from !== env.from) continue;
					if (prev.correlation_id !== env.correlation_id) continue;
					if (prev.body !== env.body) continue;        // a follow-up, not a duplicate
					// the manifest is added at injection, not to the body, so two replies
					// with the same words and different PROOFS are not duplicates either
					if (attachmentKey(prev.attachments) !== attachmentKey(env.attachments)) continue;
					const at = Date.parse(prev.created ?? "");
					// an envelope we cannot date is one we cannot prove is inside the
					// window: fail open. (This used to fall through to `return true`,
					// so an unparsable `created` suppressed forever.)
					if (!Number.isFinite(at) || nowMs - at > windowMs) continue;
					return true;
				} catch { /* unreadable neighbour: ignore, fail open */ }
			}
		} catch { /* no processed dir: not a duplicate */ }
		return false;
	}

	/**
	 * A dedupe notice must reach the operator WITHOUT touching the terminal.
	 *
	 * `console.error` was the first implementation and it was wrong: in the TUI
	 * any raw write to stderr lands on the message entry line and leaves garbage
	 * there (reported by the operator on the worker pool). The channels that
	 * exist are the UI notification (interactive) and a session entry
	 * (headless/CI) — both render through the harness, neither writes bytes to
	 * the terminal. Never throws: a notice must not affect delivery.
	 */
	function logLine(msg: string): void {
		try {
			const ctx = uiCtx as unknown as {
				hasUI?: boolean;
				ui?: { notify?: (m: string, level?: string) => void };
			} | null;
			if (ctx !== null && ctx.hasUI === true && ctx.ui?.notify !== undefined) {
				ctx.ui.notify(`[prompt-trigger] ${msg}`, "info");
				return;
			}
		} catch { /* fall through to the session record */ }
		try {
			// headless: record it in the session, never on the terminal
			pi.appendEntry("mailbox", { notice: msg });
		} catch { /* never block a delivery */ }
	}

	/**
	 * R12: write a reply/error envelope to the sender's inbox (atomic).
	 *
	 * One request, one reply — but FAIL-OPEN (docs/duplicate-replies.md): a
	 * duplicate wastes a turn, while a suppressed reply breaks the dialog, so
	 * every doubtful case sends. Suppression needs evidence (`shouldSuppressReply`
	 * finds a previous reply in this window) and the marker is written only after
	 * the envelope has landed, so a failed send leaves no memory and the retry
	 * goes through.
	 */
	function writeReply(d: string, self: string, request: Envelope, body: string, type: EnvelopeType = "reply"): boolean {
		const nowMs = Date.now();
		const senderDir = path.join(d, "..", request.from);
		if (type === "reply" && shouldSuppressReply(d, senderDir, request, type, nowMs, dedupeWindowMs(), body)) {
			// suppress, but never surface as a send failure: a caller that sees
			// false would retry, and the retry loop is the disease
			logLine(`duplicate reply suppressed (request ${request.id})`);
			return true;
		}
		const reply = buildReply(request, self || request.to, body, type, nowMs, process.pid, sessionId);
		const senderInbox = path.join(senderDir, "inbox");
		if (!fs.existsSync(senderInbox)) return false;
		const tmp = path.join(senderInbox, `.tmp-${reply.id}`);
		try {
			fs.writeFileSync(tmp, serializeEnvelope(reply));
			fs.renameSync(tmp, path.join(senderInbox, `${reply.id}.json`));
			// the reply has landed: only now does it become evidence
			if (type === "reply" && !markReplySent(d, request, reply.id, nowMs, body)) {
				logLine(`dedupe marker not written for ${request.id} — dedupe degraded, reply sent`);
			}
			return true;
		} catch {
			try { fs.unlinkSync(tmp); } catch { /* already gone */ }
			return false;
		}
	}

	/** R10/R12 completion: reply written → processed; unreachable → failed + ledger note. */
	function settleReply(pi: ExtensionAPI, d: string, self: string, claimed: string, request: Envelope, answer: string | undefined): void {
		if (answer === undefined || answer === "") {
			// no answer text (turn produced nothing usable): error reply, retry logic applies
			if (request.attempts + 1 >= MAX_ATTEMPTS) {
				writeReply(d, self, request, `no answer was produced after ${request.attempts + 1} attempts`, "error");
				moveTo(claimed, path.join(d, "failed", path.basename(claimed)));
				mail.failed++;
				renderMailStatus();
				ledgerAppend(d, request.id, "failed: no answer after max attempts");
			} else {
				requeueOrFail(d, claimed, { ...request, attempts: request.attempts + 1 });
			}
			return;
		}
		const sent = writeReply(d, self, request, answer);
		if (sent) {
			moveTo(claimed, path.join(d, "processed", path.basename(claimed)));
			ledgerAppend(d, request.id, "handled: reply sent");
		} else {
			// sender unreachable: nowhere to deliver the answer — failed + ledger note
			moveTo(claimed, path.join(d, "failed", path.basename(claimed)));
			mail.failed++;
			renderMailStatus();
			ledgerAppend(d, request.id, `failed: sender inbox unreachable (${request.from})`);
		}
	}

	/** R10: delivery failed — re-queue with attempts+1, or give up in failed/. */
	function requeueOrFail(d: string, claimed: string, env: Envelope): void {
		if (env.attempts + 1 >= MAX_ATTEMPTS) {
			writeReply(d, selfId, env, `delivery failed after ${MAX_ATTEMPTS} attempts`, "error");
			moveTo(claimed, path.join(d, "failed", path.basename(claimed)));
			mail.failed++;
			renderMailStatus();
			ledgerAppend(d, env.id, `failed: delivery failed after max attempts`);
			return;
		}
		// back to the inbox with the incremented counter (fresh stability cycle)
		const dst = path.join(d, "inbox", path.basename(claimed));
		if (moveTo(claimed, dst)) {
			try {
				fs.writeFileSync(dst, serializeEnvelope(env));
			} catch { /* the file moved with the old attempts — next cycle recounts */ }
		}
	}

	/**
	 * Text-declared priority (in addition to the structured `priority` field):
	 * a first line of `PRIORITY:` / `PRIORITY: 2` / `[P2]` marks the message
	 * urgent, and the marker line is stripped from the delivered prompt so it
	 * never reaches the model as noise. Structured `--priority` wins.
	 */
	function textPriority(body: string): { body: string; priority: number } {
		const lines = body.split("\n");
		const first = lines[0] ?? "";
		const m = first.match(/^\s*(?:\[P([0-9])\]|PRIORITY(?::\s*([0-9]))?[:\s]*)$/i);
		if (!m) return { body, priority: 0 };
		const n = Number(m[1] ?? m[2] ?? "1");
		const rest = lines.slice(1).join("\n").replace(/^\n+/, "");
		return { body: rest === "" ? body : rest, priority: Number.isInteger(n) && n >= 1 && n <= 9 ? n : 1 };
	}

	/** Process one claimed envelope: deliver + schedule the reply. */
	function processEnvelope(pi: ExtensionAPI, ctx: ExtensionContext, d: string, claimed: string, env: Envelope): void {
		const deliver = (textIn: string): void => {
			// R12b: a duplicate reply is not injected a second time — that is the
			// wasted work this fixes. It is still moved to processed/ and still
			// ledgered, because bookkeeping that lies makes the sender retry.
			if (isDuplicateReply(d, env, Date.now())) {
				logLine(`duplicate reply skipped (${env.id} from ${env.from} · correlation ${env.correlation_id})`);
				ledgerAppend(d, env.id, "duplicate reply skipped: an earlier reply for this correlation was already delivered");
				moveTo(claimed, path.join(d, "processed", path.basename(claimed)));
				mail.duplicates++;
				renderMailStatus();
				return;
			}
			const marked = textPriority(textIn);
			const text = marked.body;
			const priority = env.priority ?? marked.priority;
			try {
				const manifest = attachmentsManifest(env);
				// the mailbox header line: the delivered prompt is self-identifying —
				// the id + sender are ALWAYS known to the receiving LLM (no memory,
				// no lookup), and requests carry the correlated-reply recipe so a
				// multi-turn task can close the loop with --type=reply (R12)
				const header = env.type === "request"
					? `[mailbox ${env.id}: request from ${env.from} — reply via: send.sh ${env.from} <body> --type=reply --correlation-id=${env.id}]`
					: `[mailbox ${env.id}: ${env.type} from ${env.from}${env.correlation_id ? ` · correlation ${env.correlation_id}` : ""}]`;
				if (!queueOrSend(pi, manifest === null ? `${header}\n${text}` : `${header}\n${text}\n${manifest}`, priority)) {
					// R10: rejected delivery — requeue with attempts+1, or failed/
					requeueOrFail(d, claimed, { ...env, attempts: env.attempts + 1 });
					return;
				}
				ledgerAppend(
					d, env.id,
					`${env.type === "request" ? "delivered: awaiting reply" : `delivered: ${env.type}`}` +
						(env.priority ? ` (priority ${env.priority}, steer lane)` : ""),
				);
				// distributed traces: record the delivery in the session so pi-obs
				// links the receiver's spans back to the sender's trace (R13)
				try {
					pi.appendEntry("mailbox", {
						id: env.id,
						from: env.from,
						to: env.to,
						type: env.type,
						correlation_id: env.correlation_id,
						session_id: env.session_id,
					});
				} catch { /* telemetry bookkeeping must never block a delivery (R1) */ }
				if (env.type === "request") workingReplies.set(claimed, env);
				else moveTo(claimed, path.join(d, "processed", path.basename(claimed)));
				mail.received++;
				renderMailStatus();
			} catch {
				requeueOrFail(d, claimed, { ...env, attempts: env.attempts + 1 });
			}
		};
		// One directive vocabulary for mail as well: `/pi-trigger <sub>` (canonical) or the
		// deprecated bare tokens. A directive never reaches the model and costs no model call.
		{
			const directive = parseDirective(env.body);
			if (directive !== null) {
				moveTo(claimed, path.join(d, "processed", path.basename(claimed)));
				const note = directive.legacy ? noteLegacy(d, env.id, directive.kind) : "";
				const reply = (body: string): void => {
					if (env.type !== "request") return;
					// the OUTCOME leads; a deprecation notice is a footnote, not a headline
					const sent = writeReply(d, selfId, env, note === "" ? body : `${body}\n\n${note}`);
					ledgerAppend(d, env.id, sent ? `replied: ${directive.kind}` : "failed: sender unreachable");
				};
				if (directive.kind === "refuse") {
					ledgerAppend(d, env.id, "refused: unrecognised directive form");
					if (ctx.hasUI) ctx.ui.notify(`[prompt-trigger] ${directive.why}`, "warning");
					reply(directive.why);
					return;
				}
				if (directive.kind === "restart") {
					const said = requestRestart(pi, ctx, directive.fresh, directive.reason, env.from ?? "");
					ledgerAppend(d, env.id, `restart ${directive.fresh ? "fresh" : "continue"}: ${said}`);
					// the reply carries the OUTCOME: a refusal must never be answered with a
					// sentence describing a restart that was not requested
					reply(
						said.startsWith("refused")
							? said
							: `restart ${directive.fresh ? "fresh" : "continue"} requested — the tab relaunches this agent ${directive.fresh ? "with a fresh session" : "continuing this session"} once it exits`,
					);
					return;
				}
				if (directive.kind === "reload") {
					ledgerAppend(d, env.id, "handled: reload requested");
					reply("reload requested; the runtime reloads when this agent is idle");
					requestReload(pi, ctx, `mailbox ${env.id} from ${env.from}`);
					return;
				}
				ledgerAppend(d, env.id, "handled: new session requested");
				reply("new session requested; the tab starts a fresh session when this agent is idle");
				requestNewSession(pi, ctx, directive.kickoff, `mailbox ${env.id} from ${env.from}`);
				return;
			}
		}

		deliver(env.body);
	}

	// --- mailbox pass (R9–R12) -------------------------------------------------

	function mailboxPass(pi: ExtensionAPI, ctx: ExtensionContext, d: string): void {
		const inbox = path.join(d, "inbox");
		let names: string[] = [];
		try {
			names = fs.readdirSync(inbox).filter((n) => !n.startsWith("."));
		} catch {
			return; // no inbox (legacy setup): nothing to do
		}
		// ONE request per turn, and the mailbox chooses WHICH one. `agent_end` answers
		// every pending request with the turn's FINAL assistant text, so a second request
		// claimed before the first settled would be replied to with the first one's answer
		// — a reply whose content belongs to a different order (reported by pi-developer-1
		// as a body/correlation crossing, 2026-12-30). The queued remainder stays in
		// inbox/, which also means queue depth keeps reflecting reality.
		//
		// When several are waiting, the turn takes the HIGHEST PRIORITY first, then the
		// oldest id: a steer-lane order must not wait behind a queued rename.
		let admitted: string | null = null;
		if (workingReplies.size === 0) {
			let bestPriority = -1;
			for (const name of names) {
				const peek = parseEnvelope(safeRead(path.join(inbox, name)));
				if (peek?.type !== "request") continue;
				const score = typeof peek.priority === "number" ? peek.priority : 0;
				if (admitted === null || score > bestPriority || (score === bestPriority && name < admitted)) {
					bestPriority = score;
					admitted = name;
				}
			}
		}
		for (const name of names.sort()) {
			const full = path.join(inbox, name);
			if (workingReplies.size > 0 || (admitted !== null && name !== admitted)) {
				const peek = parseEnvelope(safeRead(full));
				if (peek?.type === "request") continue;   // not this turn's request
			}
			const claimed = path.join(d, "working", name);
			// atomic claim (R10): mv inbox → working — one consumer wins
			if (!moveTo(full, claimed)) continue;
			const id = name.replace(/\.json$/, "");
			// at-most-once (R11): an already-handled id goes straight to processed
			if (ledgerIds.has(id)) {
				moveTo(claimed, path.join(d, "processed", name));
				continue;
			}
			const env = parseEnvelope(safeRead(claimed), (reason) => {
				ledgerAppend(d, id, `malformed envelope: ${reason}`);
			});
			if (!env) {
				moveTo(claimed, path.join(d, "failed", name));
				mail.failed++;
				renderMailStatus();
				continue;
			}
			processEnvelope(pi, ctx, d, claimed, env);
		}
	}

	function safeRead(file: string): string {
		try {
			return fs.readFileSync(file, "utf-8");
		} catch {
			return "";
		}
	}

	// --- legacy pass (R3–R8, v0.1.0 behavior) ---------------------------------

	function consume(
		pi: ExtensionAPI,
		ctx: ExtensionContext,
		file: string,
	): void {
		let content = "";
		try {
			content = fs.readFileSync(file, "utf-8").trim();
		} catch {
			return; // vanished between scan and read: next tick moves on
		}
		if (!content) {
			tryDelete(file);
			return;
		}

		// Same vocabulary from a file the operator dropped: the directive is the command.
		{
			const directive = parseDirective(content);
			if (directive !== null) {
				tryDelete(file);
				if (directive.legacy) {
					pi.appendEntry("prompt-trigger", { event: "legacy-directive", kind: directive.kind, canonical: `/pi-trigger ${directive.kind}` });
					if (uiCtx?.hasUI) uiCtx.ui.notify(`[prompt-trigger] legacy directive in a trigger file — canonical form is /pi-trigger ${directive.kind}`, "warning");
				}
				if (directive.kind === "refuse") {
					pi.appendEntry("prompt-trigger", { event: "directive-refused", why: directive.why });
					if (ctx.hasUI) ctx.ui.notify(`[prompt-trigger] ${directive.why}`, "warning");
					return;
				}
				if (directive.kind === "restart") {
					requestRestart(pi, ctx, directive.fresh, directive.reason, "operator");
					return;
				}
				if (directive.kind === "reload") {
					requestReload(pi, ctx, `trigger file ${path.basename(file)}`);
					return;
				}
				requestNewSession(pi, ctx, directive.kickoff, `trigger file ${path.basename(file)}`);
				return;
			}
		}

		// Regular prompt: visible in the TUI as if typed by the user.
		if (queueOrSend(pi, content)) {
			deliveryAttempts.delete(file);
			tryDelete(file);
			return;
		}
		// Delivery rejected (Pi streaming into a state we cannot queue into, or an
		// API change): retry on the next stable tick, bounded — never lose it and
		// never loop forever.
		const attempts = (deliveryAttempts.get(file) ?? 0) + 1;
		deliveryAttempts.set(file, attempts);
		if (attempts < MAX_ATTEMPTS) {
			if (ctx.hasUI) ctx.ui.notify(`[prompt-trigger] delivery rejected, retry ${attempts}/${MAX_ATTEMPTS}: ${path.basename(file)}`, "warning");
			return;
		}
		deliveryAttempts.delete(file);
		moveTo(file, path.join(dir as string, "failed", path.basename(file)));
		if (ctx.hasUI) ctx.ui.notify(`[prompt-trigger] delivery failed ${MAX_ATTEMPTS}x — moved to failed/: ${path.basename(file)}`, "error");
	}

	/**
	 * Deliver a prompt into the session. ALWAYS `deliverAs: "followUp"`:
	 * Pi REJECTS an unqualified send while the agent is streaming
	 * ("Agent is already processing. Specify streamingBehavior ('steer' or
	 * 'followUp')"), and our own `busy` flag is only a heuristic — it can lag
	 * Pi's real state by a tick, which is exactly how a prompt sent from the
	 * idle branch landed mid-turn and surfaced as an extension error.
	 * When the agent is idle, deliverAs changes nothing: Pi delivers the
	 * message immediately and starts a new turn.
	 *
	 * Returns false instead of throwing: a rejected delivery must not abort
	 * the tick (the caller keeps the file for a bounded retry, then failed/).
	 */
	function queueOrSend(pi: ExtensionAPI, content: string, priority = 0): boolean {
		// Two Pi-owned lanes, BOTH visible in the TUI (we deliberately keep no
		// private queue: a queued prompt the user cannot see is a prompt they
		// cannot trust):
		//   steer     → delivered after the current turn's tool calls, before the
		//               next LLM call  ⇒ a later PRIORITY message overtakes
		//               earlier normal ones, without aborting the run
		//   followUp  → delivered when the agent has no more tool calls
		const lane = priority > 0 ? "steer" : "followUp";
		try {
			pi.sendUserMessage(content, { deliverAs: lane });
			return true;
		} catch {
			// The caller keeps the prompt and reports it (ctx.ui is TUI-only —
			// an error notice must never enter the model's context).
			return false;
		}
	}

	function tryDelete(file: string): void {
		try {
			fs.unlinkSync(file);
		} catch {
			/* consumed concurrently or already gone */
		}
	}

	// --- tick: mailbox pass + legacy pass --------------------------------------

	function tick(pi: ExtensionAPI, ctx: ExtensionContext): void {
		if (!dir) return;
		const now = Date.now();

		mailboxPass(pi, ctx, dir);

		let names: string[] = [];
		try {
			names = fs.readdirSync(dir);
		} catch {
			return; // dir missing (e.g. volume not mounted): stay dormant
		}

		// Observe current state of candidate files (hidden/temp files skipped).
		const seen = new Set<string>();
		let candidates = 0;
		for (const name of names.sort()) {
			if (name.startsWith(".")) continue; // dotfiles are never prompts
			if (name === "inbox" || name === "working" || name === "pending" || name === "processed" || name === "failed" || name === "ledger.ndjson") continue; // maildir structure
			const full = path.join(dir, name);
			let st: fs.Stats;
			try {
				st = fs.statSync(full);
			} catch {
				pending.delete(full); // deleted since last tick
				continue;
			}
			if (!st.isFile()) continue;
			seen.add(full);
			candidates++;
			const prev = pending.get(full);
			if (
				prev &&
				prev.size === st.size &&
				prev.mtimeMs === st.mtimeMs
			) {
				// Unchanged across two consecutive ticks: stable if old enough.
				if (now - prev.seenAt >= STABILITY_MS && now - st.mtimeMs >= STABILITY_MS) {
					consume(pi, ctx, full);
					pending.delete(full);
				}
			} else {
				// First sighting (or still changing): remember, wait for stability.
				if (!prev || prev.size !== st.size || prev.mtimeMs !== st.mtimeMs) {
					pending.set(full, {
						file: full,
						size: st.size,
						mtimeMs: st.mtimeMs,
						seenAt: prev ? now : now,
					});
				}
				// Cap: at most MAX_FILES_PER_TICK prompts observed per tick.
				if (candidates > MAX_FILES_PER_TICK) break;
			}
		}

		// Forget observations for files that disappeared.
		for (const key of pending.keys()) {
			if (!seen.has(key)) pending.delete(key);
		}
		lastTickAt = now;
	}

	// --- wiring ----------------------------------------------------------------

	// --- nudge: self-triggered prompts on intervals (docs/nudge.md, R17) --------
	// Several schedules coexist, each with its own cadence and budget; one 1 s ticker
	// compares each schedule's `nextAt` to the clock. A per-schedule timer would be
	// N timers to cancel on shutdown, and the granularity is irrelevant next to the
	// 6 s floor.

	function persistNudge(): void {
		if (dir) saveNudgeStates(dir, nudgeStates);
	}

	function stopNudge(why: string, removeFile = false, id?: string): string {
		const before = nudgeStates.length;
		nudgeStates = id === undefined ? [] : nudgeStates.filter((s) => s.id !== id);
		const stopped = before - nudgeStates.length;
		if (nudgeStates.length === 0 && nudgeTimer !== undefined) {
			clearInterval(nudgeTimer);
			nudgeTimer = undefined;
		}
		if (removeFile && dir && nudgeStates.length === 0) clearNudgeStates(dir);
		else persistNudge();
		pi.appendEntry("prompt-trigger-nudge", { stopped: why, id: id ?? "all", count: stopped });
		renderMailStatus();
		return stopped === 0 ? `nudge: no schedule ${id ?? ""} to stop`.trim() : `nudge: stopped ${id ?? "all schedules"}`;
	}

	/** Fire the pending reload: dispatch OUR command, because `expandPromptTemplates:
	 *  true` runs only registered extension commands — never a built-in name. */
	function fireReload(pi: ExtensionAPI, ctx: ExtensionContext): void {
		if (!reloadPending) return;
		reloadPending = false;
		pi.appendEntry("prompt-trigger", { event: "reload", at: Date.now() });
		if (ctx.hasUI) ctx.ui.notify("[prompt-trigger] reloading extensions, skills and prompts", "info");
		pi.sendUserMessage("/pi-trigger reload", { expandPromptTemplates: true } as never);
	}

	type RestartDirective =
		| { kind: "continue" | "fresh"; reason: string }
		| { kind: "refuse"; why: string }
		| null;

	/**
	 * ONE vocabulary: the directive IS the command it dispatches.
	 *
	 *   /pi-trigger reload                  (was: /reload)
	 *   /pi-trigger new [kickoff]           (was: /new)
	 *   /pi-trigger restart [fresh]         (was: /restart)
	 *
	 * The bare tokens collided with Pi's own `/reload` and `/new`: the SAME word meant
	 * different things depending on whether it was typed or mailed, and a mail whose
	 * first line merely DOCUMENTED the directive fired it. The namespaced forms cannot
	 * collide, and the parser stops translating one name into another.
	 *
	 * The legacy tokens still work and are reported as deprecated (LEGACY_* below), so a
	 * message already in flight during a rollout does not stop working.
	 */
	type Directive =
		| { kind: "reload"; legacy: boolean }
		| { kind: "new"; kickoff: string; legacy: boolean }
		| { kind: "restart"; fresh: boolean; reason: string; legacy: boolean }
		| { kind: "refuse"; why: string; legacy: boolean };

	const ACCEPTED = "`/pi-trigger reload`, `/pi-trigger new [kickoff]`, `/pi-trigger restart [fresh]`";

	function parseDirective(text: string): Directive | null {
		const lines = text.split("\n");
		const first = (lines[0] ?? "").trim();
		const reason = lines.slice(1).join("\n");

		// canonical: /pi-trigger <sub> …
		const canonical = /^\/pi-trigger\s+(\S+)\s*(.*)$/i.exec(first);
		if (canonical !== null) {
			const sub = (canonical[1] ?? "").toLowerCase();
			const rest = (canonical[2] ?? "").trim();
			if (sub === "reload") {
				if (rest !== "") {
					return { kind: "refuse", why: `\`/pi-trigger reload\` takes no argument (got "${rest.slice(0, 40)}"). Accepted: ${ACCEPTED}.`, legacy: false };
				}
				return { kind: "reload", legacy: false };
			}
			if (sub === "new") return { kind: "new", kickoff: rest, legacy: false };
			if (sub === "restart") {
				if (rest === "") return { kind: "restart", fresh: false, reason, legacy: false };
				if (/^fresh$/i.test(rest)) return { kind: "restart", fresh: true, reason, legacy: false };
				return {
					kind: "refuse",
					why: `unrecognised restart form: "restart ${rest.slice(0, 40)}" — accepted are exactly \`/pi-trigger restart\` (continue) and \`/pi-trigger restart fresh\` (new session). Nothing was restarted.`,
					legacy: false,
				};
			}
			return { kind: "refuse", why: `unknown directive \`/pi-trigger ${sub.slice(0, 30)}\`. Accepted: ${ACCEPTED}.`, legacy: false };
		}

		// legacy: the bare tokens (deprecated, still honoured)
		if (first.toLowerCase() === "/reload") return { kind: "reload", legacy: true };
		if (first === "/new" || first.startsWith("/new ")) {
			return { kind: "new", kickoff: first === "/new" ? "" : first.slice("/new ".length).trim(), legacy: true };
		}
		if (/^\/restart\b/i.test(first)) {
			if (/^\/restart$/i.test(first)) return { kind: "restart", fresh: false, reason, legacy: true };
			if (/^\/restart\s+fresh$/i.test(first)) return { kind: "restart", fresh: true, reason, legacy: true };
			return {
				kind: "refuse",
				why:
					`unrecognised restart form: "${first.slice(0, 40)}" — accepted are exactly ` +
					"`/pi-trigger restart` (continue) and `/pi-trigger restart fresh` (new session), or the deprecated `/restart` forms. Nothing was restarted.",
				legacy: true,
			};
		}
		return null;
	}

	/** Report a legacy directive once, and hand back the line to prepend to a reply. */
	function noteLegacy(d: string, id: string, kind: string): string {
		const canon = `/pi-trigger ${kind}`;
		ledgerAppend(d, id, `legacy directive form (canonical: ${canon})`);
		const note = `accepted, but the bare form is deprecated — the canonical directive is \`${canon}\`.`;
		if (uiCtx?.hasUI) uiCtx.ui.notify(`[prompt-trigger] legacy directive from mail — canonical form is ${canon}`, "warning");
		return note;
	}

	/** Write `.restart-request.<agent>` atomically. Returns false if it could not be written:
	 *  exiting without it would be a crash, so the caller must refuse instead. */
	function writeRestartMarker(fresh: boolean, reason: string): boolean {
		if (!dir) return false;
		const target = path.join(dir, `.restart-request.${selfId}`);
		const tmp = `${target}.tmp-${process.pid}`;
		const body = JSON.stringify(
			{
				agent: selfId,
				request: fresh ? "restart-fresh" : "restart",
				fresh,
				reason,
				session: sessionId,
				requested_at: Math.floor(Date.now() / 1000),
				restarts_last_hour: 0,
			},
			null,
			2,
		);
		try {
			fs.writeFileSync(tmp, body);
			fs.renameSync(tmp, target);
			return true;
		} catch {
			try {
				fs.unlinkSync(tmp);
			} catch {
				/* nothing to clean */
			}
			return false;
		}
	}

	/** Dispatch our own `/pi-trigger restart` — the command owns newSession, the marker and
	 *  the shutdown, so there is exactly one path that can end this process. */
	function fireRestart(pi: ExtensionAPI, ctx: ExtensionContext): void {
		if (restartPending === null) return;
		const { fresh, reason } = restartPending;
		restartPending = null;
		const oneLine = reason.replace(/\s+/g, " ").trim();
		pi.appendEntry("prompt-trigger", { event: "restart-dispatched", fresh, reason: oneLine, at: Date.now() });
		pi.sendUserMessage(
			`/pi-trigger restart${fresh ? " fresh" : ""} ${oneLine}`,
			{ expandPromptTemplates: true } as never,
		);
	}

	/** Record a restart request: coalesced, deferred while a turn runs, refused without a reason. */
	function requestRestart(
		pi: ExtensionAPI,
		ctx: ExtensionContext,
		fresh: boolean,
		reason: string,
		from: string,
	): string {
		const why = reason.replace(/\s+/g, " ").trim();
		if (!why) {
			return "/restart needs a reason: put it on the lines after the directive (it travels into the marker and the session)";
		}
		if (process.env.PI_RESTART_TOOL !== "1") {
			return "restart is not enabled for this agent (PI_RESTART_TOOL=1) — nothing was requested";
		}
		if (restartPending !== null) {
			if (ctx.hasUI) ctx.ui.notify("[prompt-trigger] a restart is already pending — ignored", "warning");
			return "a restart is already pending";
		}
		const allowed = (process.env.PI_RESTART_ALLOWED_FROM ?? "")
			.split(/[,\s]+/)
			.filter(Boolean);
		if (from !== "" && from !== selfId && from !== "operator" && !allowed.includes(from)) {
			pi.appendEntry("prompt-trigger", { event: "restart-refused", why: "not allowed to restart this agent", from });
			if (ctx.hasUI) ctx.ui.notify(`[prompt-trigger] ${from} may not restart this agent`, "warning");
			return `refused: ${from} is not allowed to restart ${selfId} (PI_RESTART_ALLOWED_FROM)`;
		}
		restartPending = { fresh, reason: why, from };
		pi.appendEntry("prompt-trigger", { event: "restart-requested", fresh, reason: why, from, at: Date.now() });
		if (!nudgeBusy) fireRestart(pi, ctx);
		else if (ctx.hasUI) ctx.ui.notify("[prompt-trigger] restart requested — runs when the agent settles", "info");
		return fresh ? "restart (fresh session) requested" : "restart (continue) requested";
	}

	/** Dispatch our own `/new` command — the only place newSession() exists. */
	function fireNewSession(pi: ExtensionAPI, ctx: ExtensionContext): void {
		if (!newSessionPending) return;
		newSessionPending = false;
		const kickoff = newSessionKickoff;
		newSessionKickoff = "";
		pi.appendEntry("prompt-trigger", { event: "new-session", kickoff, at: Date.now() });
		pi.sendUserMessage(`/pi-trigger new${kickoff ? ` ${kickoff}` : ""}`, { expandPromptTemplates: true } as never);
	}

	/** Record a `/new` directive; dispatch now when idle, or when the agent settles. */
	function requestNewSession(pi: ExtensionAPI, ctx: ExtensionContext, kickoff: string, reason: string): void {
		if (newSessionPending) {
			if (ctx.hasUI) ctx.ui.notify("[prompt-trigger] /new already pending — ignored", "warning");
			return;
		}
		newSessionPending = true;
		newSessionKickoff = kickoff;
		pi.appendEntry("prompt-trigger", { event: "new-session-requested", kickoff, reason, at: Date.now() });
		if (!nudgeBusy) fireNewSession(pi, ctx);
		else if (ctx.hasUI) ctx.ui.notify("[prompt-trigger] /new requested — runs when the agent settles", "info");
	}

	/** Ask for a reload. Coalesced: a second request while one is pending is DROPPED,
	 *  not queued — 15 agents reloading their mounts repeatedly is a storm, and the
	 *  first reload already reads everything. */
	function requestReload(pi: ExtensionAPI, ctx: ExtensionContext, reason: string): boolean {
		if (reloadPending) {
			if (ctx.hasUI) ctx.ui.notify(`[prompt-trigger] reload already pending (${reason}) — ignored`, "warning");
			pi.appendEntry("prompt-trigger", { event: "reload-coalesced", reason, at: Date.now() });
			return false;
		}
		reloadPending = true;
		pi.appendEntry("prompt-trigger", { event: "reload-requested", reason, at: Date.now() });
		if (!nudgeBusy) fireReload(pi, ctx);   // idle: nothing to wait for
		else if (ctx.hasUI) ctx.ui.notify("[prompt-trigger] reload requested — runs when the agent settles", "info");
		return true;
	}

	/** One tick for one schedule. Idle-only: a tick that lands mid-turn is counted as
	 *  skipped, never queued (docs/nudge.md §Behaviour). */
	function fireNudge(s: NudgeState, reason: string): void {
		if (nudgeBusy) {
			const i = nudgeStates.findIndex((x) => x.id === s.id);
			if (i >= 0) nudgeStates[i] = { ...nudgeStates[i], missed: nudgeStates[i].missed + 1, nextAt: Date.now() + s.minutes * 60_000 };
			persistNudge();
			renderMailStatus();
			return;
		}
		const tick = s.ticks + 1;
		try {
			// followUp, never steer: steer is the fleet's priority lane, and a tick only
			// fires when idle — followUp is for the race where the agent becomes busy
			// between the idle check and the send (queued, not rejected).
			pi.sendMessage(
				{ customType: "prompt-trigger-nudge", content: nudgePrompt(s, tick, Date.now()), display: true, details: { reason, id: s.id, tick } },
				{ deliverAs: "followUp", triggerTurn: true },
			);
		} catch { /* a rejected tick must not kill the schedule */ }
		const advanced = advanceSchedule(s, Date.now());
		const i = nudgeStates.findIndex((x) => x.id === s.id);
		if (i >= 0) {
			if (advanced === null) {
				nudgeStates.splice(i, 1);
				pi.appendEntry("prompt-trigger-nudge", { stopped: "tick budget reached", id: s.id, ticks: tick });
				if (uiCtx?.hasUI) {
					uiCtx.ui.notify(`[prompt-trigger] nudge ${s.id} finished (${tick}/${s.maxTicks} ticks) — no further ticks`, "info");
				}
				if (nudgeStates.length === 0 && nudgeTimer !== undefined) {
					clearInterval(nudgeTimer);
					nudgeTimer = undefined;
				}
			} else {
				nudgeStates[i] = advanced;
			}
		}
		persistNudge();
		renderMailStatus();
	}

	let staleStops = 0;
	/** Run a timer body; a stale-ctx throw stops the timers instead of killing pi. */
	function guarded(what: string, body: () => void): void {
		try {
			body();
		} catch (err) {
			const msg = err instanceof Error ? err.message : String(err);
			if (!/stale/i.test(msg)) throw err;      // real defects stay visible
			staleStops++;
			if (timer) clearInterval(timer);
			timer = undefined;
			if (nudgeTimer !== undefined) clearInterval(nudgeTimer);
			nudgeTimer = undefined;
			// `pi` may be dead too, so nothing is logged here; session_start reports it
			void what;
		}
	}

	function tickNudge(): void {
		const now = Date.now();
		for (const s of dueSchedules(nudgeStates, now)) fireNudge(s, "interval");
	}

	function ensureTicker(): void {
		if (nudgeTimer !== undefined || nudgeStates.length === 0) return;
		nudgeTimer = setInterval(() => guarded("nudge tick", tickNudge), 1000);
		(nudgeTimer as unknown as { unref?: () => void }).unref?.();
	}

	function startNudge(minutes: number, text: string, maxTicks: number, by: NudgeBy = "agent"): string {
		if (nudgeStates.length >= NUDGE_MAX_SCHEDULES) {
			return `nudge: ${NUDGE_MAX_SCHEDULES} schedules already running — stop one first (${nudgeStates.map((s) => s.id).join(", ")})`;
		}
		const s = newSchedule(nudgeStates, minutes, text, maxTicks, Date.now(), by);
		nudgeStates.push(s);
		// the id is a handle; the TEXT is the reason. Record it at start, because a
		// compacted context would otherwise see a nudge with no memory of why.
		pi.appendEntry("prompt-trigger-nudge", {
			started: s.id,
			minutes: s.minutes,
			maxTicks: s.maxTicks,
			reason: s.text,
			at: s.startedAt,
		});
		ensureTicker();
		persistNudge();
		renderMailStatus();
		return `nudge: ${scheduleLine(s)} (${nudgeStates.length}/${NUDGE_MAX_SCHEDULES})`;
	}

	pi.on("session_start", async (_event, ctx) => {
		dir = process.env.PI_TRIGGER_DIR;
		uiCtx = ctx; // the footer widget renders from this context
		// the nudge is independent of the mailbox: it runs whenever PI_NUDGE_MINUTES is
		// set, and only its PERSISTENCE needs the exchange dir (docs/nudge.md)
		// D3 (docs/restart.md): the file is INTENT, the env is CAPABILITY. A capability
		// removed at the next start must not silently orphan schedules — keep them, do not
		// tick, and say so once.
		if (nudgeConfig === null) {
			const kept = dir ? loadNudgeStates(dir) : [];
			if (kept.length > 0) {
				nudgeStates = kept;
				pi.appendEntry("prompt-trigger-nudge", { event: "schedules-kept", count: kept.length, reason: "capability off" });
				if (ctx.hasUI) {
					ctx.ui.notify(
						`[prompt-trigger] ${kept.length} nudge schedule(s) persisted, nudge capability off — not ticking`,
						"warning",
					);
				}
				renderMailStatus();
			}
		}
		if (nudgeConfig !== null) {
			const resumed = dir ? loadNudgeStates(dir) : [];
			if (resumed.length > 0) {
				nudgeStates = resumed;
				ensureTicker();
				if (ctx.hasUI) ctx.ui.notify(`[prompt-trigger] nudge resumed (${nudgeStatusLine(nudgeStates)})`, "info");
			} else if (nudgeConfig.minutes !== null) {
				startNudge(nudgeConfig.minutes, nudgeConfig.text, nudgeConfig.maxTicks, "operator");
			}
			if (dir === undefined && nudgeStates.length > 0 && ctx.hasUI) {
				ctx.ui.notify("[prompt-trigger] nudge: not persisted — no exchange dir", "warning");
			}
			renderMailStatus();
		}
		if (!dir) return; // dormant: no trigger dir configured for this agent
		selfId = path.basename(dir);
		sessionId = String((ctx as { sessionManager?: { getSessionId?: () => unknown } }).sessionManager?.getSessionId?.() ?? "unknown");
		publishSenderIdentity(dir); // distributed traces: send.sh reads this for envelope session_id
		setupMaildir(dir);
		loadLedger(dir);
		pruneProcessed(dir);
		recoverWorking(pi, ctx, dir);
		uiCtx = ctx; // the footer widget renders from this context
		renderMailStatus();
		if (staleStops > 0 && ctx.hasUI) {
			ctx.ui.notify(
				`[prompt-trigger] timers had stopped ${staleStops}× after a session replacement — resumed on this session`,
				"warning",
			);
			staleStops = 0;
		}
		if (timer) clearInterval(timer);
		timer = setInterval(() => guarded("mailbox poll", () => tick(pi, ctx)), POLL_MS);
		if (ctx.hasUI) {
			ctx.ui.notify(`[prompt-trigger] watching ${dir} (poll ${POLL_MS}ms, mailbox active, self=${selfId})`, "info");
		}
	});

	pi.on("session_shutdown", async () => {
		if (timer) clearInterval(timer);
		timer = undefined;
		// the nudge ticker goes, the file stays: a shutdown is not "off" (docs/nudge.md)
		if (nudgeTimer !== undefined) clearInterval(nudgeTimer);
		nudgeTimer = undefined;
		persistNudge();
	});

	// Busy tracking: mid-run prompts queue as followUp instead of interrupting.
	pi.on("agent_start", async () => {
		busy = true;
		nudgeBusy = true;
	});

	// sent: observed on the bash tool results — send.sh prints one 'sent: '
	// line per envelope (the only writer of that line on the wire).
	pi.on("tool_execution_end", async (event) => {
		try {
			const e = event as { toolName?: unknown; result?: unknown };
			if (e.toolName !== "bash") return;
			const text = contentText(e.result);
			if (!text) return;
			const n = (text.match(/^sent: /gm) ?? []).length;
			if (n > 0) {
				mail.sent += n;
				renderMailStatus();
			}
			// /pi-trigger list details: send.sh prints 'sent: <path> (from=.. to=.. type=.. id=..)'
			for (const m of text.matchAll(/^sent: .*\(from=[^ )]+ to=([^ )]+) type=[^ )]+ id=(msg-[0-9-]+)\)/gm)) {
				sentLog.push({ id: m[2], to: m[1], at: new Date().toISOString() });
			}
		} catch { /* observation must never block a tool result (R1) */ }
	});
	pi.on("agent_settled", async (_event, ctx) => {
		// the documented place to send a command from a handler; a reload requested
		// mid-turn must wait until nothing is running (Pi cannot reload while it is)
		// Restart first, deliberately: it is terminal (the process ends), so a pending
		// reload or /new would be work done for a session that is about to stop existing.
		if (restartPending !== null) fireRestart(pi, ctx);
		if (newSessionPending) fireNewSession(pi, ctx);
		if (reloadPending) fireReload(pi, ctx);
	});

	pi.on("agent_end", async (_event, ctx) => {
		nudgeBusy = false;
		busy = false;
		// R12: the turn settled — write the reply for the pending request. The answer is
		// the turn's final assistant text, which is why the mailbox claims at most ONE
		// request per turn (see the maildir loop): two pending requests would both be
		// answered with that same text, i.e. one of them with the wrong order's content.
		if (workingReplies.size === 0 || !dir) return;
		const answer = finalAssistantText(ctx);
		for (const [claimed, env] of [...workingReplies]) {
			workingReplies.delete(claimed);
			settleReply(pi, dir, selfId, claimed, env, answer ?? undefined);
		}
	});
	// --- /pi-trigger command ---------------------------------------------------

	// Mail log details: sends are session-scoped (observed from send.sh's
	// 'sent:' lines — the envelope lives in the recipient's dir); receives and
	// failures come from the persisted ledger, with origin/type re-read from
	// the envelope when the processed/failed copy is still around.
	// The model-callable tool: registered ONLY when PI_NUDGE_TOOL=1. A model that can
	// schedule its own future turns is a self-continuation capability, so it is a
	// per-agent decision — and the env is read at load time, which is why this gate
	// works here while a flag-based gate would see only the declared default.
	if (nudgeConfig?.toolEnabled === true) {
		pi.registerTool({
			name: "nudge",
			label: "nudge",
			description:
				"Schedule a prompt to yourself on an interval (persisted, capped, idle-only). " +
				"Actions: now | start | stop | status.",
			// TypeBox, not a plain object: ToolDefinition<TParams extends TSchema>, and
			// the harness derives the params type from it. Refinements are still not
			// applied to tool arguments, so validation stays in execute().
			parameters: Type.Object({
				action: Type.Union([
					Type.Literal("now"), Type.Literal("start"), Type.Literal("stop"), Type.Literal("status"),
				]),
				minutes: Type.Optional(Type.Number()),
				text: Type.Optional(Type.String()),
				max_ticks: Type.Optional(Type.Number()),
				id: Type.Optional(Type.String()),
			}),
			execute: async (
				_toolCallId: string,
				args: {
					action: "now" | "start" | "stop" | "status";
					minutes?: number;
					text?: string;
					max_ticks?: number;
					id?: string;
				},
			) => {
				const action = args.action;
				const toolResult = (text: string) => ({ content: [{ type: "text" as const, text }], details: {} });
				// validation lives here: TypeBox refinements are not applied to tool args
				// #35: a refusal must record what ARRIVED, not only what was missing —
				// "the caller never sent `text`" and "the transport dropped it" are
				// indistinguishable from the tool result alone, and one of them is a
				// defect worth chasing.
				const received = Object.keys(args ?? {}).sort();
				const refuse = (why: string, extra: Record<string, unknown> = {}): ReturnType<typeof toolResult> => {
					pi.appendEntry("prompt-trigger-nudge", {
						refused: why,
						received,
						...extra,
						at: Date.now(),
					});
					return toolResult(why);
				};

				const unknown = Object.keys(args ?? {}).filter(
					(k) => !["action", "minutes", "text", "max_ticks", "id"].includes(k),
				);
				if (unknown.length) {
					return refuse(
						`unknown parameter(s): ${unknown.join(", ")} — accepted: action, minutes, text, max_ticks, id. ` +
							"Nothing was scheduled: a silently ignored argument is how a schedule ends up with a reason nobody wrote.",
						{ unknown },
					);
				}
				if (action === "start") {
					// ABSENT and WRONG are different: an absent cadence falls back to the
					// operator's configured one when there is one, while a wrong value is
					// refused with what arrived. Reported live: a start with no minutes
					// answered "minutes must be a number >= 0.1", which reads as if the
					// caller had sent something unusable rather than nothing at all.
					const parsed = parseMinutes(args.minutes);
					let minutes: number;
					if (parsed === null) {
						if (nudgeConfig?.minutes === null || nudgeConfig?.minutes === undefined) {
							return refuse(
								"start needs `minutes` — the interval between ticks. Nothing is configured as a default, " +
									"so say it, e.g. nudge(action=\"start\", minutes=5, text=\"poll target-1 until it answers, then nudge stop\").",
								{ minutes: "absent" },
							);
						}
						minutes = nudgeConfig.minutes;
					} else if (!parsed.ok) {
						return refuse(
							`${parsed.why} — send a number of minutes, e.g. minutes=5 or minutes=0.5 (floor ${NUDGE_MIN_MINUTES}). Nothing was scheduled.`,
							{ minutes: args.minutes ?? null },
						);
					} else {
						minutes = parsed.value;
					}
					const ticks = parseTicks(args.max_ticks, nudgeConfig?.maxTicks ?? 20);
					if (!ticks.ok) return refuse(`${ticks.why}. Nothing was scheduled.`, { max_ticks: args.max_ticks ?? null });
					const maxTicks = ticks.value;
					// the text is the reason AND the memory: it rides in every tick, so it
					// must say what to do and what ends the schedule. A generic fallback
					// ("check in") is the bill-with-a-heartbeat case, not a default.
					const own = String(args.text ?? "").trim();
					const configured = String(process.env.PI_NUDGE_TEXT ?? "").trim();
					if (!own && !configured) {
						return refuse(
							"start needs `text`: it is the schedule's reason and its memory after compaction. " +
								"Say what to do and what ends it, e.g. 'poll until target-1 answers, then nudge stop'.",
							{ has_text: Object.prototype.hasOwnProperty.call(args ?? {}, "text") },
						);
					}
					return toolResult(startNudge(minutes, own || configured, maxTicks, "agent"));
				}
				if (action === "stop") {
					if (nudgeStates.length === 0) return toolResult("nudge: nothing to stop");
					// an agent stops its OWN schedules: cancelling the operator's cadence is
					// the operator's call, and a silent tidy-up would disable a check-in
					// nobody would notice was gone
					const targetId = args.id?.trim() || undefined;
					const guardOp = targetId === undefined ? nudgeStates : nudgeStates.filter((x) => x.id === targetId);
					const operatorOwned = guardOp.filter((x) => x.by === "operator");
					if (operatorOwned.length > 0) {
						const names = operatorOwned.map((x) => x.id).join(", ");
						pi.appendEntry("prompt-trigger-nudge", { refused: "operator schedule", ids: names, at: Date.now() });
						if (uiCtx?.hasUI) uiCtx.ui.notify(`[prompt-trigger] nudge ${names} was scheduled by the operator — the agent may not stop it`, "warning");
						return toolResult(
							`refused: ${names} ${operatorOwned.length === 1 ? "is" : "are"} the operator's schedule (by=operator). ` +
								"Stop your own (by=agent) instead, or ask the operator to run /pi-trigger nudge off.",
						);
					}
					return toolResult(stopNudge("model stopped it", true, targetId));
				}
				if (action === "now") {
					if (nudgeStates.length === 0) return toolResult("nudge: no schedule — start one first");
					const target = nudgeStates.find((x) => x.id === (args.id?.trim() ?? "")) ?? nudgeStates[0];
					fireNudge(target, "model asked");
					return toolResult(`nudge: fired one tick (${target.id})`);
				}
				return toolResult(nudgeStatusLine(nudgeStates));
			},
		});
	}

	// The model-callable restart (RESTART_TOOL): autonomy needs it, since a slash command is
	// not callable from a turn. It records intent and returns; the dispatch happens on
	// agent_settled so a restart never interrupts the turn that asked for it.
	if (process.env.PI_RESTART_TOOL === "1") {
		pi.registerTool({
			name: "restart",
			label: "restart",
			description:
				"Restart this agent's process in its own tab. Continues the current session unless " +
				"fresh is exactly true. A reason is mandatory.",
			parameters: Type.Object({
				reason: Type.String(),
				fresh: Type.Optional(Type.Boolean()),
			}),
			execute: async (_id: string, args: { reason?: string; fresh?: unknown }) => {
				const toolResult = (text: string) => ({ content: [{ type: "text" as const, text }], details: {} });
				if (args?.fresh !== undefined && typeof args.fresh !== "boolean") {
					pi.appendEntry("prompt-trigger", { event: "restart-refused", why: "fresh was not a boolean", got: typeof args.fresh });
					return toolResult(
						"refused: `fresh` must be the boolean true or false — a string like \"true\" is not consent. Nothing was restarted.",
					);
				}
				const r = requestRestart(pi, uiCtx ?? ({} as ExtensionContext), args?.fresh === true, String(args?.reason ?? ""), "");
				pi.appendEntry("prompt-trigger", {
					event: "restart-tool",
					fresh: args?.fresh === true,
					reason: String(args?.reason ?? ""),
					result: r,
				});
				return toolResult(r);
			},
		});
	}

	pi.registerCommand("pi-trigger", {
		description: "Mailbox activity: messages sent / received / failed (usage: /pi-trigger [list])",
		handler: (async (args: string, ctx: ExtensionCommandContext) => {
			const parts = args.trim().split(/\s+/).filter(Boolean);
			const sub = parts[0] || "list";

			if (sub === "restart") {
				// TERMINAL. Order is the contract (docs/restart.md R3/R6): session decision,
				// then the marker, then the exit. Exiting without a marker would be a crash.
				const fresh = (parts[1] ?? "").toLowerCase() === "fresh";
				const rest = parts.slice(fresh ? 2 : 1).join(" ").trim();
				if (!rest) {
					ctx.ui.notify("[prompt-trigger] restart needs a reason after the form", "error");
					return;
				}
				// The marker + exit must run AFTER the session decision, and after a
				// replacement EVERY captured ctx/pi is stale — Pi says so explicitly
				// ("do not use a captured pi or command ctx after ctx.newSession()").
				// Found live: a fresh restart crashed the agent at shutdown because this
				// block appended an entry and called shutdown on the OLD context. So the
				// post-replacement work lives in withSession and uses the ctx it is handed.
				const finish = (c: { shutdown?: () => void; ui: { notify: (m: string, l?: string) => void } }): void => {
					if (!writeRestartMarker(fresh, rest)) {
						c.ui.notify(
							"[prompt-trigger] restart refused: the marker could not be written (no exchange dir?) — nothing was stopped",
							"error",
						);
						return;
					}
					if (typeof c.shutdown === "function") {
						c.shutdown();
						return;
					}
					c.ui.notify("[prompt-trigger] restart unavailable in this runtime", "error");
				};
				if (fresh) {
					if (typeof ctx.newSession !== "function") {
						ctx.ui.notify("[prompt-trigger] a fresh restart is unavailable in this runtime", "error");
						return;
					}
					// the audit line goes to the session being LEFT, so it is written
					// before the replacement rather than through dead handles after it
					pi.appendEntry("prompt-trigger", { event: "restart", fresh, reason: rest, at: Date.now() });
					const res = (await ctx.newSession({ withSession: async (c) => { finish(c as never); } })) as
						| { cancelled?: boolean }
						| undefined;
					if (res?.cancelled) {
						// nothing was replaced, so this ctx is still live
						ctx.ui.notify("[prompt-trigger] restart cancelled: the new session was not created", "warning");
					}
					return;
				}
				pi.appendEntry("prompt-trigger", { event: "restart", fresh, reason: rest, at: Date.now() });
				finish(ctx as never);
				return;
			}
			if (sub === "new") {
				// the ONLY place newSession() exists (ExtensionCommandContext). The
				// kickoff goes through withSession, so it lands in the NEW session.
				if (typeof ctx.newSession !== "function") {
					ctx.ui.notify("[prompt-trigger] /new is unavailable in this runtime", "error");
					return;
				}
				const kickoff = parts.slice(1).join(" ").trim();
				const res = (await ctx.newSession(
					kickoff
						? { withSession: async (c) => { await c.sendUserMessage(kickoff); } }
						: {},
				)) as { cancelled?: boolean } | undefined;
				if (res?.cancelled && ctx.hasUI) ctx.ui.notify("[prompt-trigger] /new cancelled", "warning");
				return;
			}
			if (sub === "reload") {
				// TERMINAL: `ctx.reload()` tears this runtime down and reloads every
				// resource; anything after the await would run from the PRE-reload code.
				// It is also how an injected `/reload` directive is dispatched, because
				// only a command handler is given the context that can reload.
				if (typeof ctx.reload !== "function") {
					ctx.ui.notify("[prompt-trigger] reload is unavailable in this runtime", "error");
					return;
				}
				reloadPending = false;
				await ctx.reload();
				return;
			}
			if (sub === "nudge") {
				const action = parts[1] || "status";
				const say = (m: string, level: "info" | "warning" = "info") => ctx.ui.notify(`[prompt-trigger] ${m}`, level);
				if (action === "status") {
					say(nudgeStatusLine(nudgeStates));
				} else if (action === "off") {
					if (nudgeStates.length === 0) say("nudge: nothing to stop", "warning");
					else say(stopNudge("operator stopped it", true, parts[2]));
				} else if (action === "now") {
					if (nudgeStates.length === 0) say("nudge: no schedule — start one first", "warning");
					else {
						const target = nudgeStates.find((x) => x.id === (parts[2] ?? "")) ?? nudgeStates[0];
						fireNudge(target, "operator asked");
						say(`nudge: fired one tick (${target.id})`);
					}
				} else if (action === "on") {
					const parsedOn = parseMinutes(parts[2] ?? nudgeConfig?.minutes);
					if (parsedOn === null || !parsedOn.ok) {
						say(
							`nudge: on needs minutes as a number, e.g. /pi-trigger nudge on 5 (floor ${NUDGE_MIN_MINUTES})` +
								(parsedOn === null ? " — nothing configured as a default" : ` — ${parsedOn.why}`),
							"warning",
						);
						return;
					}
					const text = parts.slice(3).join(" ") || nudgeConfig?.text || "";
					say(startNudge(parsedOn.value, text, nudgeConfig?.maxTicks ?? 20, "operator"));
				} else {
					say("usage: /pi-trigger nudge [status|on <minutes> [text]|off|now]", "warning");
				}
				return;
			}
			if (sub !== "list") {
				ctx.ui.notify("usage: /pi-trigger [list | nudge status|on|off|now] (unknown subcommand: " + sub + ")", "warning");
				return;
			}
			const emit = (text: string): void => {
				if (ctx.hasUI) ctx.ui.notify(text, "info");
				else console.log(text);
			};
			if (!dir) {
				emit("pi-trigger: dormant (no PI_TRIGGER_DIR configured)");
				return;
			}
			const short = (iso: string): string => iso ? iso.replace("T", " ").slice(0, 19) + "Z" : "—";
			const MAX_ROWS = 20;

			// received/failed: fresh ledger read
			const entries: Array<{ id: string; at: string; note: string }> = [];
			try {
				for (const line of fs.readFileSync(ledgerPath(dir), "utf-8").split("\n")) {
					if (!line.trim()) continue;
					try {
						const doc = JSON.parse(line) as { id?: unknown; at?: unknown; note?: unknown };
						if (typeof doc.id === "string") {
							entries.push({ id: doc.id, at: String(doc.at ?? ""), note: String(doc.note ?? "") });
						}
					} catch { /* skip bad line */ }
				}
			} catch { /* no ledger yet */ }

			// origin resolution: re-read the envelope wherever its copy survives
			const originOf = (id: string): { from: string; type: string } => {
				for (const sub of ["working", "processed", "failed", "inbox"]) {
					try {
						const doc = JSON.parse(fs.readFileSync(path.join(dir!, sub, id + ".json"), "utf-8")) as unknown;
						const env = parseEnvelope(JSON.stringify(doc));
						if (env) return { from: env.from, type: env.type };
					} catch { /* try next location */ }
				}
				return { from: "?", type: "?" }; // processed/ retention pruned it
			};

			emit("pi-trigger mail log — agent " + selfId + " (ledger: " + entries.length + " handled · sent this session: " + sentLog.length + ")");
			if (sentLog.length > 0) {
				emit("SENT");
				for (const e of sentLog.slice(-MAX_ROWS)) emit("  " + short(e.at) + " · to " + e.to + " · " + e.id);
				if (sentLog.length > MAX_ROWS) emit("  … and " + (sentLog.length - MAX_ROWS) + " earlier");
			}
			if (entries.length > 0) {
				emit("RECEIVED");
				let shown = 0;
				for (const e of [...entries].reverse()) {
					if (shown >= MAX_ROWS) { emit("  … and " + (entries.length - MAX_ROWS) + " earlier"); break; }
					const o = originOf(e.id);
					emit("  " + short(e.at) + " · from " + o.from + " · " + o.type + " · " + e.id + " · " + e.note);
					shown++;
				}
			}
			if (sentLog.length === 0 && entries.length === 0) emit("  (no mail activity yet)");
		}) as never,
	});
}
