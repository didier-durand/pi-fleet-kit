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
	NUDGE_MAX_TICKS_CAP,
	NUDGE_MIN_MINUTES,
	clearNudgeState,
	loadNudgeState,
	nudgeConfigFromEnv,
	nudgePrompt,
	nudgeStatusLine,
	saveNudgeState,
	type NudgeState,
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
		const nudge = nudgeState !== null ? ` · ${nudgeStatusLine(nudgeState, nudgeTimer !== undefined)}` : "";
		const value = ANSI_DIM_GREY + `pi-trigger: sent: ${mail.sent} · received: ${mail.received} · failed: ${mail.failed}${dupes}${nudge}` + ANSI_RESET;
		ctx.ui.setWidget(STATUS_KEY, [value], { placement: "belowEditor" });
	}

	// nudge state (docs/nudge.md): a self-triggered prompt on an interval. Off unless
	// PI_NUDGE_MINUTES is set; persisted next to the mailbox state so a recreated
	// session resumes the cadence instead of silently losing it.
	let nudgeTimer: ReturnType<typeof setInterval> | undefined;
	let nudgeState: NudgeState | null = null;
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

	/**
	 * Receiver-side duplicate detection, scoped to REPLIES only (R12b):
	 * a reply is a duplicate when `processed/` already holds a reply from the
	 * same sender for the same correlation. Requests are never deduped here — a
	 * re-sent order is a legitimate act by a sender whose reply was lost, and
	 * swallowing it would stop work.
	 */
	function isDuplicateReply(d: string, env: Envelope): boolean {
		if (env.type !== "reply" || !env.correlation_id) return false;
		try {
			const dir = path.join(d, "processed");
			for (const name of fs.readdirSync(dir)) {
				if (!name.endsWith(".json")) continue;
				try {
					const prev = JSON.parse(fs.readFileSync(path.join(dir, name), "utf8")) as {
						type?: string; from?: string; correlation_id?: string;
					};
					if (prev.type === "reply" && prev.from === env.from && prev.correlation_id === env.correlation_id) {
						return true;
					}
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
		if (type === "reply" && shouldSuppressReply(d, senderDir, request, type, nowMs, dedupeWindowMs())) {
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
			if (type === "reply" && !markReplySent(d, request, reply.id, nowMs)) {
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
			if (isDuplicateReply(d, env)) {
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
		// directives apply to the body, same as legacy (R5)
		if (env.body === "/new" || env.body.startsWith("/new ")) {
			const kickoff = env.body === "/new" ? "" : env.body.slice("/new ".length).trim();
			void (async () => {
				try {
					await (ctx as ExtensionCommandContext).newSession({});
					if (ctx.hasUI) ctx.ui.notify(`[prompt-trigger] fresh session started (mailbox ${env.id})`, "info");
					if (kickoff) deliver(kickoff);
					else {
						moveTo(claimed, path.join(d, "processed", path.basename(claimed)));
						ledgerAppend(d, env.id, "handled: fresh session started");
					}
				} catch (err) {
					if (ctx.hasUI) ctx.ui.notify(`[prompt-trigger] /new failed: ${String(err)}`, "error");
					requeueOrFail(d, claimed, { ...env, attempts: env.attempts + 1 });
				}
			})();
			return;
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
		for (const name of names.sort()) {
			const full = path.join(inbox, name);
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

		// Directive: /new [kickoff] — fresh session, token-free, no model call.
		if (content === "/new" || content.startsWith("/new ")) {
			const kickoff = content === "/new" ? "" : content.slice("/new ".length).trim();
			void (async () => {
				try {
					await (ctx as ExtensionCommandContext).newSession({});
					if (ctx.hasUI) ctx.ui.notify(`[prompt-trigger] fresh session started`, "info");
					if (kickoff) queueOrSend(pi, kickoff);
				} catch (err) {
					if (ctx.hasUI) ctx.ui.notify(`[prompt-trigger] /new failed: ${String(err)}`, "error");
				}
			})();
			tryDelete(file);
			return;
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

	// --- nudge: a self-triggered prompt on an interval (docs/nudge.md, R17) ------

	/** Persist, best effort. Without an exchange dir the cadence still runs — it just
	 *  does not survive the session, and the operator is told once. */
	function persistNudge(): void {
		if (nudgeState === null) return;
		if (dir) saveNudgeState(dir, nudgeState);
	}

	function stopNudge(why: string, removeFile = false): void {
		if (nudgeTimer !== undefined) clearInterval(nudgeTimer);
		nudgeTimer = undefined;
		if (nudgeState !== null) {
			if (removeFile && dir) clearNudgeState(dir);
			else persistNudge();
			pi.appendEntry("prompt-trigger-nudge", { stopped: why, ticks: nudgeState.ticks, skipped: nudgeState.skipped });
		}
		renderMailStatus();
	}

	/** One tick. Idle-only by design: a tick that lands mid-turn is counted as skipped,
	 *  never queued, because a 2-minute interval against a 10-minute turn would burst
	 *  at settle time (docs/nudge.md §Behaviour). */
	function fireNudge(reason: string): void {
		if (nudgeState === null) return;
		if (nudgeBusy) {
			nudgeState.skipped += 1;
			persistNudge();
			renderMailStatus();
			return;
		}
		nudgeState.ticks += 1;
		const content = nudgePrompt(nudgeState, nudgeState.ticks, Date.now());
		try {
			// followUp, never steer: steer is the fleet's priority lane, and a tick only
			// fires when idle — followUp is here for the race where the agent becomes
			// busy between the idle check and the send (queued, not rejected).
			pi.sendMessage(
				{ customType: "prompt-trigger-nudge", content, display: true, details: { reason, tick: nudgeState.ticks } },
				{ deliverAs: "followUp", triggerTurn: true },
			);
		} catch { /* a rejected tick must not kill the schedule */ }
		persistNudge();
		renderMailStatus();
		if (nudgeState.ticks >= nudgeState.maxTicks) stopNudge("tick budget reached");
	}

	function startNudge(minutes: number, text: string, maxTicks: number): string {
		stopNudge("replaced by a new schedule");
		nudgeState = {
			minutes,
			text,
			maxTicks: Math.min(Math.max(1, Math.floor(maxTicks)), NUDGE_MAX_TICKS_CAP),
			ticks: 0,
			skipped: 0,
			startedAt: Date.now(),
		};
		nudgeTimer = setInterval(() => fireNudge("interval"), minutes * 60_000);
		// never hold a headless `pi -p` open just for a timer
		(nudgeTimer as unknown as { unref?: () => void }).unref?.();
		persistNudge();
		renderMailStatus();
		return nudgeStatusLine(nudgeState, true);
	}

	pi.on("session_start", async (_event, ctx) => {
		dir = process.env.PI_TRIGGER_DIR;
		uiCtx = ctx; // the footer widget renders from this context
		// the nudge is independent of the mailbox: it runs whenever PI_NUDGE_MINUTES is
		// set, and only its PERSISTENCE needs the exchange dir (docs/nudge.md)
		if (nudgeConfig !== null && nudgeConfig.minutes !== null) {
			const resumed = dir ? loadNudgeState(dir) : null;
			if (resumed !== null && resumed.ticks < resumed.maxTicks) {
				nudgeState = resumed;
				nudgeTimer = setInterval(() => fireNudge("interval"), resumed.minutes * 60_000);
				(nudgeTimer as unknown as { unref?: () => void }).unref?.();
				if (ctx.hasUI) ctx.ui.notify(`[prompt-trigger] nudge resumed (${nudgeStatusLine(resumed, true)})`, "info");
			} else {
				startNudge(nudgeConfig.minutes, nudgeConfig.text, nudgeConfig.maxTicks);
			}
			if (dir === undefined && ctx.hasUI) {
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
		if (timer) clearInterval(timer);
		timer = setInterval(() => tick(pi, ctx), POLL_MS);
		if (ctx.hasUI) {
			ctx.ui.notify(`[prompt-trigger] watching ${dir} (poll ${POLL_MS}ms, mailbox active, self=${selfId})`, "info");
		}
	});

	pi.on("session_shutdown", async () => {
		if (timer) clearInterval(timer);
		timer = undefined;
		// the nudge timer goes, the file stays: a shutdown is not "off" (docs/nudge.md)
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
	pi.on("agent_end", async (_event, ctx) => {
		nudgeBusy = false;
		busy = false;
		// R12: the turn settled — write the reply for every pending request
		// (the answer is the turn's final assistant text).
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
			}),
			execute: async (
				_toolCallId: string,
				args: { action: "now" | "start" | "stop" | "status"; minutes?: number; text?: string; max_ticks?: number },
			) => {
				const action = args.action;
				const toolResult = (text: string) => ({ content: [{ type: "text" as const, text }], details: {} });
				// validation lives here: TypeBox refinements are not applied to tool args
				if (action === "start") {
					const minutes = Number(args.minutes);
					if (!Number.isFinite(minutes) || minutes < NUDGE_MIN_MINUTES) {
						return toolResult(`minutes must be a number >= ${NUDGE_MIN_MINUTES}`);
					}
					const maxTicks = args.max_ticks === undefined ? (nudgeConfig?.maxTicks ?? 20) : Number(args.max_ticks);
					if (!Number.isFinite(maxTicks) || maxTicks < 1 || maxTicks > NUDGE_MAX_TICKS_CAP) {
						return toolResult(`max_ticks must be 1..${NUDGE_MAX_TICKS_CAP}`);
					}
					const text = String(args.text ?? nudgeConfig?.text ?? "");
					return toolResult(startNudge(minutes, text, maxTicks));
				}
				if (action === "stop") {
					if (nudgeState === null) return toolResult("nudge: nothing to stop");
					stopNudge("model stopped it", true);
					return toolResult("nudge: off (schedule removed)");
				}
				if (action === "now") {
					if (nudgeState === null) return toolResult("nudge: no schedule — start one first");
					fireNudge("model asked");
					return toolResult("nudge: fired one tick");
				}
				return toolResult(nudgeStatusLine(nudgeState, nudgeTimer !== undefined));
			},
		});
	}

	pi.registerCommand("pi-trigger", {
		description: "Mailbox activity: messages sent / received / failed (usage: /pi-trigger [list])",
		handler: (async (args: string, ctx: ExtensionCommandContext) => {
			const parts = args.trim().split(/\s+/).filter(Boolean);
			const sub = parts[0] || "list";
			if (sub === "nudge") {
				const action = parts[1] || "status";
				const say = (m: string, level: "info" | "warning" = "info") => ctx.ui.notify(`[prompt-trigger] ${m}`, level);
				if (action === "status") {
					say(nudgeStatusLine(nudgeState, nudgeTimer !== undefined));
				} else if (action === "off") {
					if (nudgeState === null) say("nudge: nothing to stop", "warning");
					else { stopNudge("operator stopped it", true); say("nudge: off (schedule removed)"); }
				} else if (action === "now") {
					if (nudgeState === null) say("nudge: no schedule — start one first", "warning");
					else { fireNudge("operator asked"); say("nudge: fired one tick"); }
				} else if (action === "on") {
					const minutes = Number(parts[2] ?? nudgeConfig?.minutes ?? 0);
					if (!Number.isFinite(minutes) || minutes < NUDGE_MIN_MINUTES) {
						say(`nudge: minutes must be a number >= ${NUDGE_MIN_MINUTES}`, "warning");
						return;
					}
					const text = parts.slice(3).join(" ") || nudgeConfig?.text || "";
					say(startNudge(minutes, text, nudgeConfig?.maxTicks ?? 20));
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
