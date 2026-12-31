/**
 * mailbox.test.ts — the mailbox protocol lifecycle (SPECS v1.1.0 R9–R12).
 *
 * Real temp exchange dirs (two agents' dirs side by side, sharing a parent —
 * the fleet layout), mocked poll interval, real wall-clock stability windows
 * with mtimes backdated via utimesSync — the same strategy as the v0.1.0
 * suite, extended to the maildir state machine: claim → deliver → reply →
 * processed, with the ledger giving at-most-once and the reply closing the
 * loop between two agents.
 */
import { test, mock } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import activatePromptTrigger from "../prompt-trigger.ts";

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const SETTLE = () => new Promise((r) => setImmediate(r));
const STABLE_GAP = 600; // > STABILITY_MS with margin
const tickOnce = (t: { mock: { timers: { tick: (ms: number) => void } } }) => t.mock.timers.tick(1500);


// --- fixture: a fleet exchange root with two agents' dirs --------------------

function makeFleet(): { root: string; dirA: string; dirB: string } {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "mailbox-fleet-"));
	const dirA = path.join(root, "pi-a");
	const dirB = path.join(root, "pi-b");
	for (const d of [dirA, dirB]) fs.mkdirSync(d);
	return { root, dirA, dirB };
}

// the latest rendering of the pi-trigger footer widget (joined lines)
function lastWidget(h: { widgets: Array<{ key: string; lines: string[] }> }): string {
	return (h.widgets.filter((w) => w.key === "pi-trigger").at(-1)?.lines ?? []).join("\n");
}

function envelope(to: string, body: string, overrides: Record<string, unknown> = {}): Record<string, unknown> {
	return {
		id: `msg-${Date.now()}-${Math.floor(Math.random() * 1e6)}`,
		from: "pi-a",
		session_id: "sess-sender-1",
		to,
		type: "request",
		correlation_id: null,
		created: new Date().toISOString(),
		body,
		attempts: 0,
		...overrides,
	};
}

interface Harness {
	pi: { sendUserMessage: (text: string, opts?: unknown) => void };
	sent: Array<{ text: string; opts?: unknown }>;
	notified: string[];
	handlers: Record<string, (e?: unknown, c?: unknown) => Promise<void>>;
	ctx: Record<string, unknown>;
}

function activate(opts: { nudgeTool?: boolean; restartTool?: boolean } = {}): Harness {
	const sent: Array<{ text: string; opts?: unknown }> = [];
	const notified: string[] = [];
	const newSessions: Array<Record<string, unknown>> = [];
	const appended: Array<{ type: string; data: unknown }> = [];
	const handlers: Record<string, (e?: unknown, c?: unknown) => Promise<void>> = {};
	const commands: Record<string, { description: string; handler: (args: string, ctx: unknown) => Promise<void> }> = {};
	// never inherit the fleet's env: PI_NUDGE_TOOL=1 registers a tool this mock
	// must accept, and every fleet agent carries that variable. A test that wants
	// the capability asks for it explicitly.
	if (opts.nudgeTool === true) process.env.PI_NUDGE_TOOL = "1";
	else delete process.env.PI_NUDGE_TOOL;
	if (opts.restartTool === true) process.env.PI_RESTART_TOOL = "1";
	else delete process.env.PI_RESTART_TOOL;
	delete process.env.PI_RESTART_ALLOWED_FROM;
	delete process.env.PI_NUDGE_TEXT;   // the default reason must never leak in from the shell
	const pi = {
		on: (event: string, handler: unknown) => { handlers[event] = handler as never; },
		registerTool: (def: { name: string }) => { tools.push(def); return () => {}; },
		registerFlag: (name: string, opts: unknown) => { flags[name] = opts; },
		getFlag: (name: string) => flags[name],
		sendUserMessage: (text: string, opts?: unknown) => { sent.push({ text, opts }); },
		// the nudge path uses sendMessage({customType, content}, {deliverAs, triggerTurn})
		sendMessage: (msg: { content?: unknown }, opts?: unknown) => {
			sent.push({ text: String(msg?.content ?? ""), opts });
		},
		appendEntry: (type: string, data?: unknown) => { guard("pi.appendEntry"); appended.push({ type, data }); },
		registerCommand: (name: string, def: { description: string; handler: (args: string, ctx: unknown) => Promise<void> }) => { commands[name] = def; },
	};
	const widgets: Array<{ key: string; lines: string[] }> = [];
	let reloads = 0;
	let shutdowns = 0;
	// Pi invalidates the captured ctx/pi after a session replacement. Model it: any
	// use of the OLD handles afterwards throws, exactly as the runtime does — the
	// crash we are preventing was "This extension ctx is stale after session
	// replacement", so a mock that tolerates stale use cannot see the bug.
	let stale = false;
	let staleUses = 0;
	const guard = (what: string): void => {
		if (!stale) return;
		staleUses++;
		throw new Error(`stale use of ${what} after session replacement`);
	};
	// the context Pi hands to `withSession` AFTER a replacement: same shape, live handles.
	// Using the OLD ctx after newSession is what crashed an agent live on 2026-12-28.
	const replaced = {
		hasUI: true,
		ui: { notify: (m: string) => { notified.push(m); }, setStatus: () => {} },
		shutdown: () => { guard("ctx.shutdown"); shutdowns++; },
		sendUserMessage: (text: string) => { sent.push({ text }); },
	};
	const tools: Array<{ name: string }> = [];
	const flags: Record<string, unknown> = {};
	const ctx = {
		hasUI: true,
		notified,
		ui: { notify: (msg: string, _level?: string) => notified.push(msg), setWidget: (key: string, lines: string[]) => { widgets.push({ key, lines }); } },
		// Pi runs withSession AFTER the replacement, with the NEW context — a mock
		// that skips it cannot catch a post-replacement use of a stale ctx, which is
		// how a fresh restart crashed an agent live (2026-12-28).
		newSession: async (o: Record<string, unknown>) => {
			newSessions.push(o);
			const withSession = o?.withSession as ((c: unknown) => Promise<void>) | undefined;
			if (typeof withSession === "function") await withSession(replaced);
			stale = true;   // from here on, the captured ctx/pi are dead handles
			return { cancelled: false };
		},
		reload: () => { reloads++; return Promise.resolve(); },
		shutdown: () => { guard("ctx.shutdown"); shutdowns++; },
		// the branch: one user entry + one assistant entry — the reply body
		sessionManager: { getBranch: () => [
			{ type: "message", message: { role: "user", content: [{ type: "text", text: "the question" }] } },
			{ type: "message", message: { role: "assistant", content: [{ type: "text", text: "the answer" }] } },
		] },
	};
	activatePromptTrigger(pi as never);
	return {
		pi: pi as never, commands, sent, notified, newSessions, appended, handlers,
		ctx: ctx as never, widgets, tools,
		reloads: () => reloads,
		shutdowns: () => shutdowns,
		staleUses: () => staleUses,
	};
}

// the two-tick lifecycle: mailbox envelopes are consumed on the FIRST tick
// (the maildir has its own stability semantics — the send.sh atomic rename
// makes them complete on arrival), the reply is written on agent_end.
async function runTicks(t: { mock: { timers: { tick: (ms: number) => void } } }, n: number) {
	for (let i = 0; i < n; i++) { tickOnce(t); await SETTLE(); }
}

// --- R10: maildir setup ------------------------------------------------------

test("session_start creates the maildir layout (idempotent)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { dirA } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		await SETTLE();
		for (const sub of ["inbox", "working", "pending", "processed", "failed"]) {
			assert.ok(fs.statSync(path.join(dirA, sub)).isDirectory(), `${sub}/ created`);
		}
		// idempotent: a second start does not throw
		await h.handlers.session_start(null, h.ctx);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(path.dirname(dirA), { recursive: true, force: true });
	}
});

// --- R9/R10/R12: the full request → reply loop --------------------------------

test("request envelope: claim → deliver → reply on settle → processed; reply correlates", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB; // agent B consumes a request FROM agent A
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		// both agents' inboxes exist (each agent's session_start creates its own)
		fs.mkdirSync(path.join(dirA, 'inbox'), { recursive: true });
		// agent A drops a request into B's inbox (atomic, send.sh-style)
		const req = envelope("pi-b", "please summarize the PR");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1); // one tick: claim + deliver

		assert.equal(h.sent.length, 1);
		assert.match(h.sent[0].text, /^\[mailbox msg-[0-9-]+: request from pi-a — reply via: send\.sh pi-a <body> --type=reply --correlation-id=msg-[0-9-]+\]\n/,
			"the delivered prompt is self-identifying (id + reply recipe)");
		assert.ok(h.sent[0].text.endsWith("please summarize the PR"), "the body follows the header");
		assert.ok(fs.existsSync(path.join(dirB, "working", `${req.id}.json`)), "claimed (working/) while the turn runs");

		// the turn settles: the reply goes to A's inbox, the message to processed/
		await h.handlers.agent_end(null, h.ctx);
		const replies = fs.readdirSync(path.join(dirA, "inbox")).filter((n) => !n.startsWith("."));
		assert.equal(replies.length, 1, "one reply envelope in A's inbox");
		const reply = JSON.parse(fs.readFileSync(path.join(dirA, "inbox", replies[0]), "utf-8"));
		assert.equal(reply.type, "reply");
		assert.equal(reply.correlation_id, req.id);
		assert.equal(reply.from, "pi-b");
		assert.equal(reply.to, "pi-a");
		assert.equal(reply.body, "the answer");
		assert.ok(fs.existsSync(path.join(dirB, "processed", `${req.id}.json`)), "completed → processed/");
		assert.ok(!fs.existsSync(path.join(dirB, "working", `${req.id}.json`)), "no longer working");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("busy agent: request delivered as followUp; reply still on settle", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, 'inbox'), { recursive: true });
		await h.handlers.agent_start(null, h.ctx); // streaming in progress
		const req = envelope("pi-b", "queued question");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		assert.match(h.sent[0].text, /\nqueued question$/, "body after the header line");
		assert.deepEqual(h.sent[0].opts, { deliverAs: "followUp" });
		await h.handlers.agent_end(null, h.ctx);
		assert.ok(fs.existsSync(path.join(dirA, "inbox", `msg-1.json`)) || fs.readdirSync(path.join(dirA, "inbox")).filter(n => !n.startsWith(".")).length === 1, "reply arrived");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- R9: malformed envelopes fail closed --------------------------------------

test("malformed envelope in inbox/ → failed/ + ledger note, never consumed", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.writeFileSync(path.join(dirB, "inbox", "msg-bad-1.json"), "{not json");
		await runTicks(t, 1);
		assert.equal(h.sent.length, 0, "never delivered");
		assert.ok(fs.existsSync(path.join(dirB, "failed", "msg-bad-1.json")), "moved to failed/");
		const ledger = fs.readFileSync(path.join(dirB, "ledger.ndjson"), "utf-8");
		assert.match(ledger, /malformed envelope/);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- R11: ledger at-most-once -------------------------------------------------

test("ledger at-most-once: a re-dropped handled id goes straight to processed, no re-delivery", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		const req = envelope("pi-b", "once only");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		await h.handlers.agent_end(null, h.ctx); // reply sent, processed, ledgered
		assert.equal(h.sent.length, 1);

		// the same message id re-dropped (crash artifact / duplicate producer)
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		assert.equal(h.sent.length, 1, "NO second delivery (at-most-once)");
		assert.ok(fs.existsSync(path.join(dirB, "processed", `${req.id}.json`)), "straight to processed/");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- R12: reply envelopes do not loop; error replies; unreachable senders -----

test("reply envelope delivered as a resume prompt — no reply-of-reply loop", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA; // agent A receives B's reply
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirB, 'inbox'), { recursive: true });
		const reply = envelope("pi-a", "the answer from B", { type: "reply", correlation_id: "msg-9-9", from: "pi-b" });
		fs.writeFileSync(path.join(dirA, "inbox", `${reply.id}.json`), JSON.stringify(reply));
		await runTicks(t, 1);
		assert.match(h.sent[0].text, /^\[mailbox msg-[0-9-]+: reply from pi-b · correlation msg-9-9\]\nthe answer from B$/,
			"reply header names type + correlation — no reply recipe (no reply-of-reply)");
		// no reply-of-reply: A must NOT write a reply to B's inbox
		await h.handlers.agent_end(null, h.ctx);
		assert.equal(fs.readdirSync(path.join(dirB, "inbox")).filter((n) => !n.startsWith(".")).length, 0, "no reply loop");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("unreachable sender: request → failed/ + ledger note", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet(); // pi-a's dir does not exist
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		const req = envelope("pi-b", "from a ghost", { from: "pi-ghost" });
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		await h.handlers.agent_end(null, h.ctx);
		assert.equal(h.sent.length, 1, "the prompt was still delivered");
		assert.ok(fs.existsSync(path.join(dirB, "failed", `${req.id}.json`)), "moved to failed/");
		const ledger = fs.readFileSync(path.join(dirB, "ledger.ndjson"), "utf-8");
		assert.match(ledger, /sender inbox unreachable/);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- R10: crash recovery + retention -------------------------------------------

test("crash recovery: a ledgered working/ file is NOT re-delivered; an error reply is sent", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		// pre-crash state: the message was delivered + ledgered, reply not written
		const req = envelope("pi-b", "interrupted work");
		fs.mkdirSync(path.join(dirB, "working"), { recursive: true });
		fs.writeFileSync(path.join(dirB, "working", `${req.id}.json`), JSON.stringify(req));
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		fs.writeFileSync(path.join(dirB, "ledger.ndjson"), `${JSON.stringify({ id: req.id, at: new Date().toISOString(), note: "delivered: awaiting reply" })}\n`);
		await h.handlers.session_start(null, h.ctx);
		await SETTLE();
		assert.equal(h.sent.length, 0, "NOT re-delivered (at-most-once)");
		const replies = fs.readdirSync(path.join(dirA, "inbox")).filter((n) => !n.startsWith("."));
		assert.equal(replies.length, 1, "an error reply explains the interruption");
		const reply = JSON.parse(fs.readFileSync(path.join(dirA, "inbox", replies[0]), "utf-8"));
		assert.equal(reply.type, "error");
		assert.equal(reply.correlation_id, req.id);
		assert.ok(fs.existsSync(path.join(dirB, "processed", `${req.id}.json`)), "closed out as processed");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("processed/ retention: only the last 100 are kept", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA;
	const h = activate();
	try {
		fs.mkdirSync(path.join(dirA, "processed"), { recursive: true });
		for (let i = 0; i < 105; i++) {
			fs.writeFileSync(path.join(dirA, "processed", `msg-${String(i).padStart(5, "0")}-1.json`), "{}");
		}
		await h.handlers.session_start(null, h.ctx);
		await SETTLE();
		const left = fs.readdirSync(path.join(dirA, "processed")).filter((n) => !n.startsWith("."));
		assert.equal(left.length, 100);
		assert.equal(left[0], "msg-00005-1.json", "the OLDEST five pruned");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- legacy transition rule (R9 backward compat) --------------------------------

test("transition rule: a raw (non-envelope) file in the exchange ROOT is still a legacy prompt", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		const raw = path.join(dirA, "raw-prompt.txt");
		fs.writeFileSync(raw, "just a plain prompt");
		const old = Date.now() / 1000 - 10;
		fs.utimesSync(raw, old, old);
		await tickOnce(t); await SETTLE();
		await sleep(STABLE_GAP);
		await tickOnce(t); await SETTLE();
		assert.deepEqual(h.sent, [{ text: "just a plain prompt", opts: { deliverAs: "followUp" } }]);
		assert.ok(!fs.existsSync(raw), "legacy consumption: deleted");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});


// --- branch-coverage tests (the remaining reachable paths) --------------------

test("ledger with corrupt lines: load skips them (R1 — one bad line never breaks the ledger)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		fs.mkdirSync(path.join(dirB, "inbox"), { recursive: true });
		fs.writeFileSync(path.join(dirB, "ledger.ndjson"), "{corrupt json\n" + `${JSON.stringify({ id: "msg-1-1", at: "x", note: "ok" })}\n` + "}}}\n");
		await h.handlers.session_start(null, h.ctx);
		await SETTLE();
		// the good id IS loaded: re-dropping it goes straight to processed
		const req = envelope("pi-b", "dup", { id: "msg-1-1" });
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		assert.equal(h.sent.length, 0, "the ledgered id was honored despite corrupt lines");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("exchange root removed mid-flight: reply still lands; ledger/prune failures absorbed", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "ask");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		assert.equal(h.sent.length, 1);
		// the CONSUMING agent's exchange root vanishes (volume unmounted)
		fs.rmSync(dirB, { recursive: true, force: true });
		await h.handlers.agent_end(null, h.ctx); // reply written; ledger append + moveTo fail silently
		const replies = fs.readdirSync(path.join(dirA, "inbox")).filter((n) => !n.startsWith("."));
		assert.equal(replies.length, 1, "the reply reached the sender despite the local fs loss");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("recovery: a ledgered working/ file with unparseable content closes as processed (no reply possible)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		fs.mkdirSync(path.join(dirB, "working"), { recursive: true });
		fs.writeFileSync(path.join(dirB, "working", "msg-9-9.json"), "");  // empty → unparseable
		fs.writeFileSync(path.join(dirB, "ledger.ndjson"), `${JSON.stringify({ id: "msg-9-9", at: "x", note: "delivered" })}\n`);
		await h.handlers.session_start(null, h.ctx);
		await SETTLE();
		assert.equal(h.sent.length, 0);
		assert.ok(fs.existsSync(path.join(dirB, "processed", "msg-9-9.json")), "closed without a reply (no envelope to answer)");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("no session manager: the no-answer path requeues with attempts+1 (retry, not failure)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	(h.ctx as { sessionManager?: unknown }) = {}; // no sessionManager: no answer text
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "ask");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		await h.handlers.agent_end(null, h.ctx); // answer undefined → attempts 0+1 < 3 → requeue
		assert.ok(fs.existsSync(path.join(dirB, "inbox", `${req.id}.json`)), "back in the inbox for a retry");
		const retry = JSON.parse(fs.readFileSync(path.join(dirB, "inbox", `${req.id}.json`), "utf-8"));
		assert.equal(retry.attempts, 1, "attempts incremented");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("getBranch throwing: absorbed (R1) — same no-answer retry path", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	(h.ctx as { sessionManager: { getBranch: () => never } }).sessionManager = { getBranch: () => { throw new Error("boom"); } };
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "ask");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		await h.handlers.agent_end(null, h.ctx); // getBranch throws → absorbed → requeue
		assert.ok(fs.existsSync(path.join(dirB, "inbox", `${req.id}.json`)), "requeued, not failed");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("error-type envelope: delivered, closed as processed (no reply-of-reply)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		const err = envelope("pi-b", "delivery failed upstream", { type: "error", correlation_id: "msg-1-1", from: "pi-a" });
		fs.writeFileSync(path.join(dirB, "inbox", `${err.id}.json`), JSON.stringify(err));
		await runTicks(t, 1);
		assert.match(h.sent[0].text, /^\[mailbox msg-[0-9-]+: error from pi-a · correlation msg-1-1\]\ndelivery failed upstream$/,
			"error header carries type + correlation");
		assert.ok(fs.existsSync(path.join(dirB, "processed", `${err.id}.json`)), "closed immediately (no reply expected)");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("sendUserMessage throwing: the delivery-failure path (attempts+1 → requeue; then failed/)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	let throwIt = true;
	h.pi.sendUserMessage = (text: string, opts?: unknown) => {
		if (throwIt) throw new Error("session closed");
		(h.sent as Array<{ text: string }>).push({ text, opts });
	};
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "will fail twice");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1); // delivery throws → attempts 1 → requeued
		assert.ok(fs.existsSync(path.join(dirB, "inbox", `${req.id}.json`)), "requeued after the first failure");
		throwIt = false;
		await runTicks(t, 1); // retry succeeds → delivered, working/
		assert.equal(h.sent.length, 1);
		await h.handlers.agent_end(null, h.ctx); // settled → reply → processed
		assert.ok(fs.existsSync(path.join(dirB, "processed", `${req.id}.json`)));
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("/new in an envelope dispatches our command with the kickoff", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true }); // the reply lands in A's inbox
		const req = envelope("pi-b", "/new start with this");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		assert.equal(h.newSessions.length, 0, "the tick never calls newSession itself — it cannot");
		assert.deepEqual(h.sent[0], {
			text: "/pi-trigger new start with this",
			opts: { expandPromptTemplates: true },
		});
		await h.handlers.agent_end(null, h.ctx); // the kickoff turn settles → reply → processed
		assert.ok(fs.existsSync(path.join(dirB, "processed", `${req.id}.json`)));
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("claim race: a working/ DIRECTORY shadowing the claim target → the inbox file is skipped this tick", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirB, "working", "claimed-dir.json"), { recursive: true });
		fs.writeFileSync(path.join(dirB, "inbox", "claimed-dir.json"), JSON.stringify(envelope("pi-b", "x")));
		await runTicks(t, 1); // rename(file → existing dir) fails → skipped, no crash
		assert.equal(h.sent.length, 0);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("legacy pass: an mtime-only touch re-observes (the branch split of the stability check)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		const raw = path.join(dirA, "touched.txt");
		fs.writeFileSync(raw, "stable content");
		const old = Date.now() / 1000 - 10;
		fs.utimesSync(raw, old, old);
		await tickOnce(t); await SETTLE();
		fs.utimesSync(raw, Date.now() / 1000 - 10, Date.now() / 1000 - 10); // mtime only
		await tickOnce(t); await SETTLE();
		assert.equal(h.sent.length, 0, "re-observed (mtime changed), not consumed");
		await sleep(STABLE_GAP);
		await tickOnce(t); await SETTLE();
		assert.equal(h.sent.length, 1, "consumed once stable");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- the last reachable branch outcomes ---------------------------------------

test("ledger.ndjson as a DIRECTORY: append failures absorbed (R1)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		fs.mkdirSync(path.join(dirB, "ledger.ndjson")); // the ledger is a DIR: every append fails
		const req = envelope("pi-b", "ask");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1); // ledgerAppend fails → absorbed
		await h.handlers.agent_end(null, h.ctx); // reply + settle still work
		const replies = fs.readdirSync(path.join(dirA, "inbox")).filter((n) => !n.startsWith("."));
		assert.equal(replies.length, 1, "the reply path is unaffected by ledger failures");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("processed/ retention: a directory among the oldest pruned names fails unlink — absorbed", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA;
	const h = activate();
	try {
		fs.mkdirSync(path.join(dirA, "processed"), { recursive: true });
		fs.mkdirSync(path.join(dirA, "processed", "msg-00000-1.json")); // unlink(EISDIR) → catch
		for (let i = 1; i < 105; i++) fs.writeFileSync(path.join(dirA, "processed", `msg-${String(i).padStart(5, "0")}-1.json`), "{}");
		await h.handlers.session_start(null, h.ctx); // prune runs; the dir-name unlink fails silently
		await SETTLE();
		const left = fs.readdirSync(path.join(dirA, "processed")).filter((n) => !n.startsWith("."));
		assert.ok(left.length <= 101, `retention ran (left: ${left.length})`);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("attempts=2 + no answer → MAX_ATTEMPTS reached: failed/ + error reply", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	(h.ctx as { sessionManager?: unknown }) = {}; // no answer available
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "last try", { attempts: 2 });
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		await h.handlers.agent_end(null, h.ctx);
		assert.ok(fs.existsSync(path.join(dirB, "failed", `${req.id}.json`)), "failed/ after max attempts");
		const replies = fs.readdirSync(path.join(dirA, "inbox")).filter((n) => !n.startsWith("."));
		assert.equal(replies.length, 1);
		const reply = JSON.parse(fs.readFileSync(path.join(dirA, "inbox", replies[0]), "utf-8"));
		assert.equal(reply.type, "error");
		assert.match(reply.body, /no answer was produced after 3 attempts/);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("attempts=2 + delivery throwing → MAX_ATTEMPTS: failed/ + error reply", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	h.pi.sendUserMessage = () => { throw new Error("session gone"); };
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "doomed", { attempts: 2 });
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1); // delivery throws → 2+1 >= 3 → failed/
		assert.ok(fs.existsSync(path.join(dirB, "failed", `${req.id}.json`)));
		const replies = fs.readdirSync(path.join(dirA, "inbox")).filter((n) => !n.startsWith("."));
		assert.equal(replies.length, 1);
		assert.equal(JSON.parse(fs.readFileSync(path.join(dirA, "inbox", replies[0]), "utf-8")).type, "error");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("bare /new in an envelope body: fresh session, no kickoff, straight to processed", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		const req = envelope("pi-b", "/new");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		assert.deepEqual(h.sent, [{ text: "/pi-trigger new", opts: { expandPromptTemplates: true } }], "dispatched, no kickoff argument");
		assert.equal(h.newSessions.length, 0, "the tick does not own newSession");
		assert.ok(fs.existsSync(path.join(dirB, "processed", `${req.id}.json`)), "consumed at once, not requeued");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("a /new memo is consumed even when the runtime cannot switch sessions", { timeout: 10000 }, async (t) => {
	// The failure is no longer silent (it was a TypeError swallowed into a
	// notification) and no longer requeues: the memo is a directive, and a runtime
	// that cannot switch sessions reports it through the command, not by looping.
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	delete (h.ctx as { newSession?: unknown }).newSession;
	try {
		await h.handlers.session_start(null, h.ctx);
		const req = envelope("pi-b", "/new kickoff");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		assert.deepEqual(h.sent, [{ text: "/pi-trigger new kickoff", opts: { expandPromptTemplates: true } }]);
		assert.ok(fs.existsSync(path.join(dirB, "processed", `${req.id}.json`)), "consumed, not requeued");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("delivery records a mailbox session entry — pi-obs links the sender's trace from it (R13)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "trace me");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1); // claim + deliver
		assert.equal(h.sent.length, 1, "the request was delivered");
		const mailboxEntries = h.appended.filter((a) => a.type === "mailbox");
		assert.equal(mailboxEntries.length, 1, `one mailbox entry: ${JSON.stringify(h.appended)}`);
		const data = mailboxEntries[0].data as Record<string, unknown>;
		assert.equal(data.id, req.id);
		assert.equal(data.from, "pi-a");
		assert.equal(data.session_id, "sess-sender-1", "the sender session id rides into the session file");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("delivery with attachments: the manifest line tells the LLM where the files are (R14)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	// the attachments the sender staged under the RECIPIENT dir
	const id = "msg-1-1";
	fs.mkdirSync(path.join(dirB, "attachments", id), { recursive: true });
	fs.writeFileSync(path.join(dirB, "attachments", id, "report.txt"), "the report");
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "summarize the attached report", { attachments: [
			{ name: "report.txt", bytes: 10, sha256: "a".repeat(64) },
		] });
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		assert.equal(h.sent.length, 1, "delivered");
		assert.ok(/\nsummarize the attached report/.test(h.sent[0].text), "the body follows the header line");
	assert.ok(h.sent[0].text.endsWith(`
[mailbox attachments: /exchange/pi-b/attachments/${req.id}/report.txt]`), "one manifest line with the derivable path");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("delivery without attachments: the body arrives bare (no manifest line)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "plain question");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		assert.equal(h.sent.length, 1);
		assert.match(h.sent[0].text, /^\[mailbox msg-[0-9-]+: request from pi-a — reply via: send\.sh pi-a <body> --type=reply --correlation-id=msg-[0-9-]+\]\nplain question$/,
			"header line + bare body, no manifest line");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("an attachments/ dir without an envelope is inert (orphan discipline, R14)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	fs.mkdirSync(path.join(dirB, "attachments", "msg-orphan"), { recursive: true });
	fs.writeFileSync(path.join(dirB, "attachments", "msg-orphan", "file.txt"), "nobody references me");
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		await runTicks(t, 3); // several ticks: the orphan dir is never touched
		assert.deepEqual(h.sent, [], "nothing delivered — no envelope references the dir");
		assert.ok(fs.existsSync(path.join(dirB, "attachments", "msg-orphan", "file.txt")), "the orphan file survives");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- the tool gate: PI_NUDGE_TOOL is a capability, not a config detail ------

test("the nudge tool is registered only when PI_NUDGE_TOOL=1", { timeout: 10000 }, async (t) => {
	// The regression this exists for: the gate was verified by reading the code, so
	// an inherited PI_NUDGE_TOOL=1 in the shell registered a tool the older harness
	// did not define and every test in that file failed. The gate is asserted here
	// in both directions, with the env set explicitly rather than inherited.
	const { root } = makeFleet();
	process.env.PI_TRIGGER_DIR = "/nonexistent-trigger-dir";
	try {
		const off = activate();
		assert.deepEqual(off.tools.map((x) => x.name), [], "no tool without the capability");

		const on = activate({ nudgeTool: true });
		assert.deepEqual(on.tools.map((x) => x.name), ["nudge"], "the capability registers the tool");
	} finally {
		delete process.env.PI_NUDGE_TOOL;
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- the nudge tool's argument contract (found by a live self-test) ---------

test("the nudge tool refuses an unknown parameter and names the accepted ones", { timeout: 10000 }, async (t) => {
	// Live finding: a caller passing `text_placeholder` instead of `text` got no
	// error, and the schedule ran with the generic fallback text — a nudge whose
	// stated reason is not the reason the caller meant.
	const { root } = makeFleet();
	process.env.PI_TRIGGER_DIR = root;
	const h = activate({ nudgeTool: true });
	try {
		const tool = h.tools.find((x) => x.name === "nudge") as unknown as {
			execute: (id: string, args: Record<string, unknown>) => Promise<{ content: Array<{ text: string }> }>;
		};
		const out = await tool.execute("call-1", { action: "start", minutes: 1, text_placeholder: "x" });
		assert.match(out.content[0].text, /unknown parameter\(s\): text_placeholder/);
		assert.match(out.content[0].text, /accepted: action, minutes, text, max_ticks, id/);
	} finally {
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("the nudge tool refuses `start` without a reason", { timeout: 10000 }, async (t) => {
	// The text is the schedule's memory; a generic fallback is the
	// bill-with-a-heartbeat case, not a default (docs/nudge.md).
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;   // the exchange dir: persistence needs it
	const h = activate({ nudgeTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		const tool = h.tools.find((x) => x.name === "nudge") as unknown as {
			execute: (id: string, args: Record<string, unknown>) => Promise<{ content: Array<{ text: string }> }>;
		};
		const out = await tool.execute("call-2", { action: "start", minutes: 1 });
		assert.match(out.content[0].text, /start needs `text`/);
		assert.match(out.content[0].text, /what ends it/);
		const ok = await tool.execute("call-3", { action: "start", minutes: 1, text: "poll, then nudge stop" });
		assert.match(ok.content[0].text, /nudge: n1 every 1m 0\/20/);
		const state = JSON.parse(fs.readFileSync(path.join(dirB, ".nudge.json"), "utf8"));
		assert.equal(state[0].text, "poll, then nudge stop", "the stated reason is what was stored");
		await tool.execute("call-4", { action: "stop", id: "n1" });   // release the ticker
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- provenance and the visible end (0.9.2) ---------------------------------

test("the operator's cadence is by=operator, and the agent tool is by=agent", { timeout: 10000 }, async (t) => {
	// The agent may stop its own schedules; cancelling the operator's cadence has to
	// be the operator's call — which is only enforceable if provenance is recorded.
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA;
	process.env.PI_NUDGE_MINUTES = "5";      // the env cadence: the operator's
	process.env.PI_NUDGE_TEXT = "env check";
	const operator = activate({ nudgeTool: true });
	try {
		await operator.handlers.session_start(null, operator.ctx);
		const persisted = JSON.parse(fs.readFileSync(path.join(dirA, ".nudge.json"), "utf8"));
		assert.equal(persisted[0].by, "operator", "an env cadence is the operator's schedule");
		await operator.handlers.session_shutdown();
	} finally {
		delete process.env.PI_NUDGE_MINUTES;
		delete process.env.PI_NUDGE_TEXT;
	}

	process.env.PI_TRIGGER_DIR = dirB;
	const agent = activate({ nudgeTool: true });
	try {
		await agent.handlers.session_start(null, agent.ctx);
		const tool = agent.tools.find((x) => x.name === "nudge") as unknown as {
			execute: (id: string, args: Record<string, unknown>) => Promise<{ content: Array<{ text: string }> }>;
		};
		await tool.execute("c1", { action: "start", minutes: 1, text: "mine, then stop" });
		const state = JSON.parse(fs.readFileSync(path.join(dirB, ".nudge.json"), "utf8"));
		assert.equal(state[0].by, "agent", "a tool call is the agent's own schedule");
		await tool.execute("c2", { action: "stop", id: "n1" });
	} finally {
		await agent.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("the agent's stop is REFUSED for an operator schedule", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA;
	process.env.PI_NUDGE_MINUTES = "5";
	process.env.PI_NUDGE_TEXT = "env check";
	const h = activate({ nudgeTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		const tool = h.tools.find((x) => x.name === "nudge") as unknown as {
			execute: (id: string, args: Record<string, unknown>) => Promise<{ content: Array<{ text: string }> }>;
		};
		const out = await tool.execute("c1", { action: "stop", id: "n1" });
		assert.match(out.content[0].text, /refused: n1 is the operator's schedule/);
		assert.match(out.content[0].text, /\/pi-trigger nudge off/);
		const still = JSON.parse(fs.readFileSync(path.join(dirA, ".nudge.json"), "utf8"));
		assert.equal(still.length, 1, "the operator's schedule survives the refusal");
		// …and the operator's own command still stops it. `off` removes the file once
		// the last schedule is gone (a shutdown keeps it) — that asymmetry is the design.
		await h.commands["pi-trigger"].handler("nudge off n1", h.ctx);
		assert.equal(
			fs.existsSync(path.join(dirA, ".nudge.json")),
			false,
			"the operator's stop clears the state file",
		);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_NUDGE_MINUTES;
		delete process.env.PI_NUDGE_TEXT;
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("the end of a schedule is an event, not an absence", { timeout: 10000 }, async (t) => {
	// budget exhaustion used to leave only a session entry: from inside, a schedule
	// that finished was indistinguishable from one that broke
	// Date must be mocked WITH setInterval: a mocked interval alone leaves Date.now()
	// real, so nextAt is in the future and the tick is never due (epoch quirk)
	t.mock.timers.enable({ apis: ["setInterval", "Date"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ nudgeTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		const tool = h.tools.find((x) => x.name === "nudge") as unknown as {
			execute: (id: string, args: Record<string, unknown>) => Promise<{ content: Array<{ text: string }> }>;
		};
		await tool.execute("c1", { action: "start", minutes: 0.1, max_ticks: 1, text: "one shot" });
		t.mock.timers.tick(6000);
		await SETTLE();
		assert.ok(
			h.notified.some((m) => /nudge n1 finished \(1\/1 ticks\)/.test(m)),
			`the operator sees it finish: ${JSON.stringify(h.notified)}`,
		);
		assert.ok(
			h.appended.some((x) => (x.data as { stopped?: string })?.stopped === "tick budget reached"),
			"and the session records why",
		);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- docs/restart.md: continue by default, fresh only on the exact form ----------

const restartAsk = (body: string, over: Record<string, unknown> = {}) => envelope("pi-b", body, over);

test("/restart dispatches our command and never ends the process itself", { timeout: 10000 }, async (t) => {
	// The tick has no newSession and must not exit from an event handler: it records the
	// request, the command owns the session decision, the marker and the shutdown.
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		const env = restartAsk("/restart\npolish the docs", { from: "pi-b" });
		fs.writeFileSync(path.join(dirB, "inbox", `${env.id}.json`), JSON.stringify(env));
		await runTicks(t, 1);
		assert.equal(h.shutdowns(), 0, "the tick must not shut the process down");
		const dispatched = h.sent.find((x) => x.text.startsWith("/pi-trigger restart"));
		assert.ok(dispatched, `dispatched: ${JSON.stringify(h.sent.map((x) => x.text))}`);
		assert.match(dispatched?.text ?? "", /^\/pi-trigger restart polish the docs$/, "CONTINUE is the default: no 'fresh' word");
		assert.deepEqual(dispatched?.opts, { expandPromptTemplates: true });
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("/restart fresh is the only way to ask for a new session", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		const env = restartAsk("/restart fresh\nextension needs a new process", { from: "pi-b" });
		fs.writeFileSync(path.join(dirB, "inbox", `${env.id}.json`), JSON.stringify(env));
		await runTicks(t, 1);
		assert.match(h.sent.find((x) => x.text.startsWith("/pi-trigger restart"))?.text ?? "", /restart fresh extension needs a new process/);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("an ambiguous or reasonless restart is REFUSED, never guessed", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		for (const [body, label] of [
			["/restart new\nwhy", "unknown form"],
			["/restart --fresh\nwhy", "flag form"],
			["/restart", "no reason"],
		]) {
			const env = restartAsk(body, { from: "pi-b" });
			fs.writeFileSync(path.join(dirB, "inbox", `${env.id}.json`), JSON.stringify(env));
			await runTicks(t, 1);
			assert.equal(
				h.sent.filter((x) => x.text.startsWith("/pi-trigger restart")).length,
				0,
				`${label}: nothing dispatched`,
			);
			assert.ok(h.notified.some((m) => /unrecognised restart form|needs a reason/.test(m)), `${label}: said why`);
		}
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("PI_RESTART_ALLOWED_FROM admits the coordinator, and nobody else", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	// operator decision 2026-12-27: pi-fleet-kit drives the fleet. The rule stays
	// one-directional — admitting the coordinator must not admit its peers.
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	// activate() scrubs the fleet's env on purpose (a fixture must not inherit the
	// world it is testing); the test then declares the world it wants
	process.env.PI_RESTART_ALLOWED_FROM = "pi-fleet-kit";
	try {
		await h.handlers.session_start(null, h.ctx);
		const coord = restartAsk("/restart\nrollout: reload extensions", { from: "pi-fleet-kit" });
		fs.writeFileSync(path.join(dirB, "inbox", `${coord.id}.json`), JSON.stringify(coord));
		await runTicks(t, 1);
		assert.equal(
			h.sent.filter((x) => x.text.startsWith("/pi-trigger restart")).length, 1,
			`the coordinator's request is dispatched (notified: ${JSON.stringify(h.notified)})`,
		);
		assert.ok(
			!h.notified.some((m) => /may not restart this agent/.test(m)),
			`no refusal notice for the coordinator: ${h.notified}`,
		);

		const worker = restartAsk("/restart\nlet me drive", { from: "pi-worker-a" });
		fs.writeFileSync(path.join(dirB, "inbox", `${worker.id}.json`), JSON.stringify(worker));
		await runTicks(t, 1);
		assert.equal(
			h.sent.filter((x) => x.text.startsWith("/pi-trigger restart")).length, 1,
			"a worker is still refused: allowance is not transitive",
		);
	} finally {
		delete process.env.PI_RESTART_ALLOWED_FROM;
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("a peer cannot restart an agent; the agent itself can", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		const peer = restartAsk("/restart\nbecause I said so", { from: "pi-a" });
		fs.writeFileSync(path.join(dirB, "inbox", `${peer.id}.json`), JSON.stringify(peer));
		await runTicks(t, 1);
		assert.equal(h.sent.filter((x) => x.text.startsWith("/pi-trigger restart")).length, 0, "peer refused");
		assert.ok(h.notified.some((m) => /may not restart this agent/.test(m)), `notified: ${h.notified}`);

		const self = restartAsk("/restart\nmy own reason", { from: "pi-b" });
		fs.writeFileSync(path.join(dirB, "inbox", `${self.id}.json`), JSON.stringify(self));
		await runTicks(t, 1);
		assert.equal(h.sent.filter((x) => x.text.startsWith("/pi-trigger restart")).length, 1, "self allowed");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("the reply to a REFUSED restart says refused, never requested", { timeout: 10000 }, async (t) => {
	// Found live: a peer's restart was refused by PI_RESTART_ALLOWED_FROM, the ledger recorded
	// "refused", and the reply said "restart continue requested — the tab relaunches…".
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const env = restartAsk("/restart\npeer asks", { from: "pi-a" });
		fs.writeFileSync(path.join(dirB, "inbox", `${env.id}.json`), JSON.stringify(env));
		await runTicks(t, 1);
		const replies = fs.readdirSync(path.join(dirA, "inbox")).filter((f) => f.endsWith(".json"));
		const body = replies.length ? String(JSON.parse(fs.readFileSync(path.join(dirA, "inbox", replies[0]), "utf8")).body) : "";
		assert.match(body, /^refused: pi-a is not allowed to restart pi-b/, `reply must carry the outcome: ${body}`);
		assert.doesNotMatch(body, /requested —/, "a refusal must never read as a request");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("the command writes the marker then shuts down, in that order", { timeout: 10000 }, async (t) => {
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		await h.commands["pi-trigger"].handler("restart tidy the tree", h.ctx);
		const marker = path.join(dirB, ".restart-request.pi-b");
		assert.ok(fs.existsSync(marker), "marker written");
		const body = JSON.parse(fs.readFileSync(marker, "utf8"));
		assert.equal(body.agent, "pi-b");
		assert.equal(body.fresh, false, "continue by default");
		assert.equal(body.reason, "tidy the tree");
		assert.equal(h.shutdowns(), 1, "and only then the process ends");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("a timer that sees a stale ctx stops instead of killing pi", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	// reported live 2026-12-28: `/new` replaced the session, the mailbox poller then
	// called tick() through the dead ctx, and the uncaughtException exited pi. The
	// footer/poller is cosmetic; the agent is not.
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		// replace the context the timers captured: every access now throws, as Pi's does
		(h.ctx as unknown as Record<string, unknown>).ui = {
			get notify(): never {
				throw new Error("This extension ctx is stale after session replacement or reload.");
			},
		};
		// three poll intervals: without the guard this throws out of the timer
		for (let i = 0; i < 3; i++) t.mock.timers.tick(1500);
		assert.ok(true, "no uncaught exception escaped the timers");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("the canonical directive is the command it dispatches", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	// `/reload` and `/new` collided with Pi's own commands: the same token meant different
	// things typed or mailed, and a mail that merely DOCUMENTED the directive fired it.
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		for (const [body, expect] of [
			["/pi-trigger reload", "reload"],
			["/pi-trigger new kick off", "new"],
			["/pi-trigger restart\nbecause the rollout is done", "restart"],   // reason on the NEXT line
		] as const) {
			// from SELF: a peer may not restart another agent (PI_RESTART_ALLOWED_FROM),
			// which is a different rule from the directive vocabulary under test here
			const env = restartAsk(body, { from: "pi-b" });
			fs.writeFileSync(path.join(dirB, "inbox", `${env.id}.json`), JSON.stringify(env));
			// a restart is dispatched at agent_settled, one tick later than the others
			await runTicks(t, 2);
			assert.equal(h.sent.filter((x) => x.text.startsWith("/pi-trigger " + expect)).length >= 1, true, `${body} dispatched`);
		}
		assert.ok(
			!h.notified.some((m) => /legacy directive/.test(m)),
			`the canonical form is not flagged as legacy: ${h.notified}`,
		);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("a legacy directive still works and says what to use instead", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		const env = restartAsk("/reload", { from: "pi-a" });
		fs.writeFileSync(path.join(dirB, "inbox", `${env.id}.json`), JSON.stringify(env));
		await runTicks(t, 1);
		assert.equal(h.sent.filter((x) => x.text.startsWith("/pi-trigger reload")).length, 1, "still honoured");
		assert.ok(
			h.notified.some((m) => /legacy directive/.test(m)),
			`the sender is told the canonical form: ${h.notified}`,
		);
		const reply = h.sent.find((x) => x.text.includes("canonical directive"));
		void reply;
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("an unknown /pi-trigger sub rejects instead of guessing", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		const env = restartAsk("/pi-trigger relaod", { from: "pi-a" });
		fs.writeFileSync(path.join(dirB, "inbox", `${env.id}.json`), JSON.stringify(env));
		await runTicks(t, 1);
		assert.equal(h.sent.filter((x) => x.text.startsWith("/pi-trigger ")).length, 0, "nothing dispatched");
		assert.ok(h.notified.some((m) => /unknown directive/.test(m)), `said why: ${h.notified}`);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("a fresh restart never touches the context it replaced", { timeout: 10000 }, async (t) => {
	// Found live 2026-12-28: the restart command called ctx.newSession(), then went on
	// to appendEntry and shutdown through the OLD context. Pi refuses that, and the
	// agent crashed instead of restarting. The marker and the exit must run inside
	// withSession, on the ctx Pi hands over.
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		await h.commands["pi-trigger"].handler("restart fresh after the rollout", h.ctx);
		assert.equal(h.newSessions.length, 1, "one session replacement");
		assert.equal(h.staleUses(), 0, "no handle was used after the replacement");
		assert.equal(h.shutdowns(), 1, "the exit happened, through the NEW context");
		const body = JSON.parse(fs.readFileSync(path.join(dirB, ".restart-request.pi-b"), "utf8"));
		assert.equal(body.fresh, true, "the marker was written after the replacement, not before");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("`restart fresh` switches session BEFORE writing the marker", { timeout: 10000 }, async (t) => {
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		await h.commands["pi-trigger"].handler("restart fresh new process please", h.ctx);
		assert.equal(h.newSessions.length, 1, "newSession ran first");
		const body = JSON.parse(fs.readFileSync(path.join(dirB, ".restart-request.pi-b"), "utf8"));
		assert.equal(body.fresh, true);
		assert.equal(h.shutdowns(), 1);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("the tool refuses a non-boolean `fresh` and never coerces it", { timeout: 10000 }, async (t) => {
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate({ restartTool: true });
	try {
		await h.handlers.session_start(null, h.ctx);
		const tool = h.tools.find((x) => x.name === "restart") as unknown as {
			execute: (id: string, args: Record<string, unknown>) => Promise<{ content: Array<{ text: string }> }>;
		};
		const out = await tool.execute("c1", { reason: "why not", fresh: "true" });
		assert.match(out.content[0].text, /refused: `fresh` must be the boolean/);
		assert.equal(h.sent.filter((x) => x.text.startsWith("/pi-trigger restart")).length, 0);
		const ok = await tool.execute("c2", { reason: "fine" });
		assert.match(ok.content[0].text, /restart \(continue\) requested/);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- #35: every refusal records what ARRIVED -------------------------------

test("a refusal records the received argument keys, not just what was missing", { timeout: 10000 }, async (t) => {
	// The defect this fixes: three refusals in a row, identical text, and no way to
	// tell "the caller never sent `text`" from "the transport dropped it".
	const { root } = makeFleet();
	process.env.PI_TRIGGER_DIR = root;
	const h = activate({ nudgeTool: true });
	try {
		const tool = h.tools.find((x) => x.name === "nudge") as unknown as {
			execute: (id: string, args: Record<string, unknown>) => Promise<{ content: Array<{ text: string }> }>;
		};
		await tool.execute("c1", { action: "start", minutes: 8, id: "build", max_ticks: 5 });

		const entry = h.appended
			.map((x) => x.data as Record<string, unknown>)
			.filter((d) => typeof d?.refused === "string")
			.at(-1);
		assert.ok(entry, `a refusal entry was written: ${JSON.stringify(h.appended)}`);
		assert.equal(entry.refused.includes("start needs `text`"), true);
		assert.deepEqual(entry.received, ["action", "id", "max_ticks", "minutes"], "what ARRIVED, sorted");
		assert.equal(entry.has_text, false, "and whether a text key was present at all");
	} finally {
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("an unknown parameter is also recorded with the received set", { timeout: 10000 }, async (t) => {
	const { root } = makeFleet();
	process.env.PI_TRIGGER_DIR = root;
	const h = activate({ nudgeTool: true });
	try {
		const tool = h.tools.find((x) => x.name === "nudge") as unknown as {
			execute: (id: string, args: Record<string, unknown>) => Promise<{ content: Array<{ text: string }> }>;
		};
		await tool.execute("c1", { action: "start", minutes: 1, text_placeholder: "x" });
		const entry = h.appended.map((x) => x.data as Record<string, unknown>).filter((d) => typeof d?.refused === "string").at(-1);
		assert.deepEqual(entry?.unknown, ["text_placeholder"]);
		assert.deepEqual(entry?.received, ["action", "minutes", "text_placeholder"]);
	} finally {
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- R18: /reload is a directive, not a prompt ------------------------------

test("/reload is consumed as a directive: never injected, dispatched when idle", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });   // send.sh creates it
		const env = envelope("pi-b", "/reload", { type: "request" });
		fs.writeFileSync(path.join(dirB, "inbox", `${env.id}.json`), JSON.stringify(env));
		await runTicks(t, 1);

		assert.equal(
			h.sent.filter((x) => x.text === "/reload").length,
			0,
			"the directive never reaches the model as a prompt",
		);
		const dispatched = h.sent.find((x) => x.text === "/pi-trigger reload");
		assert.ok(dispatched, `dispatched our own command: ${JSON.stringify(h.sent)}`);
		assert.deepEqual(
			dispatched?.opts,
			{ expandPromptTemplates: true },
			"dispatch needs expandPromptTemplates — otherwise it is plain user text",
		);
		assert.ok(
			fs.existsSync(path.join(dirB, "processed", `${env.id}.json`)),
			"the memo is processed, not left behind",
		);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("a /reload REQUEST is answered by the extension, with no model call", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });   // send.sh creates it
		const env = envelope("pi-b", "/reload", { type: "request" });
		fs.writeFileSync(path.join(dirB, "inbox", `${env.id}.json`), JSON.stringify(env));
		await runTicks(t, 1);

		// the reply is written immediately: waiting for a turn that will never happen
		// is how a request times out into a false failure
		const replies = fs.readdirSync(path.join(dirA, "inbox")).filter((f) => f.endsWith(".json"));
		assert.equal(replies.length, 1, `one reply in the sender's inbox: ${replies.join(",")}`);
		const body = JSON.parse(fs.readFileSync(path.join(dirA, "inbox", replies[0]), "utf8"));
		assert.equal(body.type, "reply");
		assert.match(String(body.body), /reload requested/);
		assert.equal(body.correlation_id, env.id);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("a reload waits for the agent to settle, and coalesces", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		await h.handlers.agent_start({}, h.ctx);      // a turn is running
		for (const id of ["msg-r1", "msg-r2"]) {
			const env = envelope("pi-b", "/reload", { id });
			fs.writeFileSync(path.join(dirB, "inbox", `${id}.json`), JSON.stringify(env));
			await runTicks(t, 1);
		}
		assert.equal(
			h.sent.filter((x) => x.text === "/pi-trigger reload").length,
			0,
			"Pi cannot reload while the agent runs, so nothing is dispatched yet",
		);
		await h.handlers.agent_settled({}, h.ctx);
		assert.equal(
			h.sent.filter((x) => x.text === "/pi-trigger reload").length,
			1,
			"exactly one dispatch: the second request was coalesced, not queued",
		);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("/pi-trigger reload calls ctx.reload() and is terminal", { timeout: 10000 }, async (t) => {
	const { root } = makeFleet();
	process.env.PI_TRIGGER_DIR = "/nonexistent-trigger-dir";
	const h = activate();
	try {
		await h.commands["pi-trigger"].handler("reload", h.ctx);
		assert.equal(h.reloads(), 1, "the command is the only thing that may reload");
		assert.equal(
			h.appended.filter((x) => (x.data as { event?: string })?.event === "reload").length,
			0,
			"no work after the reload: the handler returns immediately",
		);
	} finally {
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- footer status: sent / received / failed counters ------------------------

test("footer status counts: sent (bash results), received (deliveries), failed (malformed)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB; // agent B receives from A
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		// the permanent widget appears at session start, zeroed
		const last = () => { const w = h.widgets.filter((x) => x.key === "pi-trigger").at(-1); return (w?.lines ?? []).join("\n"); };
		assert.match(
			last(),
			/pi-trigger: sent: 0 · received: 0 · failed: 0 · nudge: 0\x1b\[0m$/,
			`zeroed at start, nudge included: ${last()}`,
		);

		// SENT: a bash tool result carrying send.sh's success line
		await h.handlers.tool_execution_end({ type: "tool_execution_end", toolName: "bash", result: "sent: /exchange/pi-b/inbox/msg-1-2.json (from=pi-a to=pi-b type=request id=msg-1-2)", isError: false });
		assert.match(last(), /sent: 1/, `send counted: ${last()}`);
		// non-bash tools never count
		await h.handlers.tool_execution_end({ type: "tool_execution_end", toolName: "read", result: "sent: fake", isError: false });
		assert.match(last(), /sent: 1/, "non-bash results ignored");

		// RECEIVED: one request delivered as a prompt
		const req = envelope("pi-b", "count me");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		assert.match(last(), /received: 1/, `delivery counted: ${last()}`);

		// FAILED: a malformed envelope
		fs.writeFileSync(path.join(dirB, "inbox", "msg-bad.json"), "{ not an envelope");
		await runTicks(t, 1);
		assert.match(last(), /failed: 1/, `malformed counted: ${last()}`);
		assert.ok(fs.existsSync(path.join(dirB, "failed", "msg-bad.json")), "the malformed envelope is in failed/");
		assert.match(last(), /pi-trigger: sent: 1 · received: 1 · failed: 1 · nudge: 0\x1b\[0m$/, `final state: ${last()}`);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- /pi-trigger list: the mail log ------------------------------------------

test("/pi-trigger list: sent (session) + received/failed (ledger) with origins", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		const notifiedAt = h.notified.length;

		// SENT detail: parsed from the bash 'sent:' line (id + recipient)
		await h.handlers.tool_execution_end({ type: "tool_execution_end", toolName: "bash", result: "sent: /exchange/pi-b/inbox/msg-1-2.json (from=pi-a to=pi-b type=request id=msg-1-2)", isError: false });

		// RECEIVED detail: one request delivered (processed/ keeps the envelope)
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "count me");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);

		// FAILED detail: a malformed envelope
		fs.writeFileSync(path.join(dirB, "inbox", "msg-bad.json"), "{ not an envelope");
		await runTicks(t, 1);

		// the command lists all three sections with origins, dates, notes
		await h.commands["pi-trigger"].handler("list", h.ctx);
		const out = h.notified.slice(notifiedAt).join("\n");
		assert.match(out, /pi-trigger mail log — agent pi-b/, "header names the agent");
		assert.match(out, /SENT\n  20[0-9-]+ [0-9:]+Z · to pi-b · msg-1-2/, "sent row: date, origin, id");
		assert.match(out, /20[0-9-]+ [0-9:]+Z · from pi-a · request · msg-1[0-9-]+ · delivered/, "received row: origin, type, note (ledger newest-first)");
		assert.match(out, /20[0-9-]+ [0-9:]+Z · from \? · \? · msg-bad · malformed envelope/, "failed row falls back to ? when no envelope copy survives");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- branch hardening: failure paths + command edges -------------------------

test("reply write failure: sender inbox unwritable → request failed + ledger note", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "count me");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1); // claim + deliver
		// the sender's inbox becomes unwritable (permissions, disk, …): the
		// reply write fails and the failure path (unlink tmp → false) runs
		fs.chmodSync(path.join(dirA, "inbox"), 0o555);
		await h.handlers.agent_end(null, h.ctx);
		assert.ok(fs.existsSync(path.join(dirB, "failed", `${req.id}.json`)), "request moved to failed/");
		assert.match(lastWidget(h), /failed: 1/, `counter ticked: ${lastWidget(h)}`);
		const ledger = fs.readFileSync(path.join(dirB, "ledger.ndjson"), "utf-8");
		assert.match(ledger, new RegExp(`"failed: sender inbox unreachable \\(pi-a\\)"`), "ledger note names the unreachable sender");
	} finally {
		fs.chmodSync(path.join(dirA, "inbox"), 0o755); // allow the cleanup rm
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("unreadable claimed envelope: safeRead degrades to '' → malformed → failed/", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	const req = envelope("pi-b", "count me");
	try {
		await h.handlers.session_start(null, h.ctx);
		const file = path.join(dirB, "inbox", `${req.id}.json`);
		fs.writeFileSync(file, JSON.stringify(req));
		fs.chmodSync(file, 0o000); // readable dir, unreadable file: readFileSync throws (cleanup works: unlink needs only dir write)
		await runTicks(t, 1);
		assert.ok(fs.existsSync(path.join(dirB, "failed", `${req.id}.json`)), "claimed but unreadable → failed/");
		const ledger = fs.readFileSync(path.join(dirB, "ledger.ndjson"), "utf-8");
		assert.match(ledger, /malformed envelope/, "ledger records the failure");
		assert.match(lastWidget(h), /failed: 1/, `counter ticked: ${lastWidget(h)}`);
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("/pi-trigger: unknown subcommand warns; dormant agent reports; print mode uses console.log", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		// dormant: the command answers before any session_start wired `dir`
		await h.commands["pi-trigger"].handler("list", h.ctx);
		assert.match(h.notified.at(-1) ?? "", /pi-trigger: dormant \(no PI_TRIGGER_DIR configured\)/, "dormant notice");

		// empty args default to "list"; the ledger is still empty here
		await h.handlers.session_start(null, h.ctx);
		await h.commands["pi-trigger"].handler("", h.ctx);
		assert.match(h.notified.at(-1) ?? "", /\(no mail activity yet\)/, "empty state via UI");
		// ledger edge lines: only-id (at/note absent → the ?? "" fallbacks) and a
		// corrupt line (the skip-bad-line catch)
		fs.appendFileSync(path.join(dirB, "ledger.ndjson"), JSON.stringify({ id: "msg-min" }) + "\n");
		fs.appendFileSync(path.join(dirB, "ledger.ndjson"), "not-json\n");
		// unknown subcommand → usage warning, no listing
		const at = h.notified.length;
		await h.commands["pi-trigger"].handler("status", h.ctx);
		assert.match(
			h.notified[at] ?? "",
			/usage: \/pi-trigger \[list \| nudge status\|on\|off\|now\] \(unknown subcommand: status\)/,
			"usage warning advertises the nudge surface",
		);
		assert.equal(h.notified.length, at + 1, "nothing else emitted");

		// print mode (no UI): the listing goes to console.log instead of ui.notify
		const logs: string[] = [];
		const orig = console.log;
		console.log = (msg: string) => { logs.push(msg); };
		try {
			await h.commands["pi-trigger"].handler("list", { hasUI: false } as never);
		} finally {
			console.log = orig;
		}
		assert.match(logs.join("\n"), /pi-trigger mail log — agent pi-b/, "print-mode header");
		// the crafted ledger lines render: the only-id entry lists with empty note,
		// the corrupt line was skipped by the parser (no crash)
		assert.match(logs.join("\n"), /from \? · \? · msg-min · $/m, "only-id ledger line tolerated");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("a delivery rejected mid-stream is retried, never lost, and never throws out of the tick", { timeout: 10000 }, async (t) => {
	// Regression: Pi rejects an unqualified sendUserMessage while streaming
	// ("Agent is already processing. Specify streamingBehavior ('steer' or
	// 'followUp')"). prompt-trigger used to omit deliverAs on its idle branch,
	// so a race between its own `busy` flag and Pi's real state surfaced as an
	// extension error AND lost the prompt. Now every send carries deliverAs,
	// and a rejection takes the requeue path.
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	const calls: Array<{ text: string; opts?: unknown }> = [];
	let reject = true;
	h.pi.sendUserMessage = (text: string, opts?: unknown) => {
		if (reject) throw new Error("Agent is already processing. Specify streamingBehavior ('steer' or 'followUp') to queue the message.");
		calls.push({ text, opts });
	};
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "survive the rejection");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1); // rejected → requeued, no throw
		assert.ok(fs.existsSync(path.join(dirB, "inbox", `${req.id}.json`)), "requeued after the rejection");
		assert.equal(calls.length, 0, "nothing delivered yet");
		reject = false;
		await runTicks(t, 1); // accepted → delivered
		assert.equal(calls.length, 1);
		assert.deepEqual(calls[0].opts, { deliverAs: "followUp" }, "every delivery carries deliverAs");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("a queued request is never answered with the previous one's text", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	// The defect behind pi-developer-1's "crossing" report (2026-12-30): `agent_end`
	// answers every pending request with the turn's FINAL assistant text, so two
	// requests claimed in one turn meant the second reply carried the first order's
	// content. One request per turn is the invariant; this pins it from the reply side.
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const first = envelope("pi-b", "order A: rename the helper");
		const second = envelope("pi-b", "order B: bump the version");
		fs.writeFileSync(path.join(dirB, "inbox", `${String(first.id)}.json`), JSON.stringify(first));
		fs.writeFileSync(path.join(dirB, "inbox", `${String(second.id)}.json`), JSON.stringify(second));

		await runTicks(t, 2);
		assert.equal(h.sent.length, 1, "one request is in flight, the other waits");
		await h.handlers.agent_end(null, h.ctx);

		const repliesFor = (id: unknown) =>
			fs.readdirSync(path.join(dirA, "inbox")).filter((n) => {
				if (!n.endsWith(".json")) return false;
				const env = JSON.parse(fs.readFileSync(path.join(dirA, "inbox", n), "utf8"));
				return env.correlation_id === id;
			});
		const delivered = String(h.sent[0]?.text).includes("order A") ? first.id : second.id;
		const waiting = delivered === first.id ? second.id : first.id;
		assert.equal(repliesFor(delivered).length, 1, "the delivered order was answered");
		assert.equal(repliesFor(waiting).length, 0, "the waiting order was NOT answered with that text");

		await runTicks(t, 2);   // next turn: the queued order is delivered
		assert.equal(h.sent.length, 2, "and it is delivered on the next turn");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("the queue admits HIGHEST priority first, then the oldest id", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const old = envelope("pi-b", "old low-priority order");
		const urgent = { ...envelope("pi-b", "urgent order"), priority: 3 };
		fs.writeFileSync(path.join(dirB, "inbox", `${String(old.id)}.json`), JSON.stringify(old));
		fs.writeFileSync(path.join(dirB, "inbox", `${String(urgent.id)}.json`), JSON.stringify(urgent));
		await runTicks(t, 2);
		assert.equal(h.sent.length, 1, "one admitted");
		assert.match(String(h.sent[0]?.text), /urgent order/, "priority wins over age");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("PRIORITY rides Pi's steer lane (both lanes are Pi-owned and TUI-visible)", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		// structured priority (send.sh --priority) and a normal message
		const urgent = envelope("pi-b", "urgent: stop the deploy");
		urgent.priority = 2;
		const normal = envelope("pi-b", "no rush: rename this helper");
		fs.writeFileSync(path.join(dirB, "inbox", `${urgent.id}.json`), JSON.stringify(urgent));
		fs.writeFileSync(path.join(dirB, "inbox", `${normal.id}.json`), JSON.stringify(normal));
		await runTicks(t, 2);
		// one request per turn: the urgent one is claimed, the other waits in inbox/
		assert.equal(h.sent.length, 1, "only one request is in flight");
		assert.equal(h.sent[0].opts?.deliverAs, "steer", "priority → steer");
		await h.handlers.agent_end(null, h.ctx);   // the turn settles, the request is answered
		await runTicks(t, 2);
		const normalLane = h.sent.find((m) => m.text.includes("no rush"));
		assert.equal(normalLane?.opts?.deliverAs, "followUp", "normal → followUp, on the next turn");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("a text marker on the first line marks priority and is stripped from the prompt", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		const req = envelope("pi-b", "[P2]\nincident: the collector is down");
		fs.writeFileSync(path.join(dirB, "inbox", `${req.id}.json`), JSON.stringify(req));
		await runTicks(t, 1);
		assert.equal(h.sent[0].opts?.deliverAs, "steer", "text marker → steer lane");
		assert.ok(!h.sent[0].text.includes("[P2]"), "the marker line is stripped before delivery");
		assert.ok(h.sent[0].text.includes("incident: the collector is down"));
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- duplicate replies (docs/duplicate-replies.md) -------------------------

test("a follow-up reply from the same sender is NOT a duplicate", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	// found live on 2026-12-27: an interim report and then an ESCALATION from the
	// same agent for the same request, 78 s apart and 300 bytes different — the
	// escalation was skipped because R12b compared (sender, correlation) only.
	// One message to acknowledge, one to deliver proof, is the house protocol;
	// a gate that cannot tell a duplicate from a second half of a dialog forbids it.
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirB, "inbox"), { recursive: true });
		const correlation = "msg-1798363575542-2519800";
		const interim = { ...envelope("pi-a", "interim: order dispatched"), type: "reply", correlation_id: correlation };
		const escalation = { ...envelope("pi-a", "ESCALATION: BLOCKED, verbatim blocker follows"), type: "reply", correlation_id: correlation };
		fs.writeFileSync(path.join(dirA, "inbox", `${String(interim.id)}.json`), JSON.stringify(interim));
		fs.writeFileSync(path.join(dirA, "inbox", `${String(escalation.id)}.json`), JSON.stringify(escalation));

		const before = h.sent.length;
		await runTicks(t, 2);

		assert.equal(h.sent.length - before, 2, "both replies are injected: different bodies, same request");
		assert.ok(
			!h.notified.some((m) => m.includes("duplicate reply skipped")),
			"nothing was called a duplicate",
		);
		const joined = h.sent.map((m) => m.text).join("\n");
		assert.match(joined, /ESCALATION: BLOCKED/, "the escalation actually reached the model");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("same words, different PROOFS are not duplicates", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	// the manifest is added at injection, not to the body: comparing bodies alone
	// would suppress the second run's evidence, which is the house dialog pattern
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirB, "inbox"), { recursive: true });
		const correlation = "msg-1798363575542-2519802";
		const one = { ...envelope("pi-a", "PROOFS: attached"), type: "reply", correlation_id: correlation,
			attachments: [{ name: "run.json", bytes: 10, sha256: "a".repeat(64) }] };
		const two = { ...envelope("pi-a", "PROOFS: attached"), type: "reply", correlation_id: correlation,
			attachments: [{ name: "run-fixed.json", bytes: 11, sha256: "b".repeat(64) }] };
		fs.writeFileSync(path.join(dirA, "inbox", `${String(one.id)}.json`), JSON.stringify(one));
		fs.writeFileSync(path.join(dirA, "inbox", `${String(two.id)}.json`), JSON.stringify(two));

		const before = h.sent.length;
		await runTicks(t, 2);
		assert.equal(h.sent.length - before, 2, "different attachment manifests: both reach the model");
		assert.ok(h.sent.some((m) => m.text.includes("run-fixed.json")), "the second run's evidence arrived");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("an undatable previous reply fails open instead of suppressing forever", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		// a processed reply with no usable `created`: we cannot prove it is inside the
		// window, so the cheap failure (a duplicate turn) is chosen over the expensive
		// one (a swallowed answer) — the reverse of the old fall-through
		const correlation = "msg-1798363575542-2519803";
		fs.writeFileSync(path.join(dirA, "processed", "msg-old.json"), JSON.stringify({
			id: "msg-old", from: "pi-a", to: dirA, type: "reply",
			correlation_id: correlation, created: "", body: "PROOFS: all twelve", attempts: 0,
		}));
		const fresh = { ...envelope("pi-a", "PROOFS: all twelve"), type: "reply", correlation_id: correlation };
		fs.mkdirSync(path.join(dirB, "inbox"), { recursive: true });
		fs.writeFileSync(path.join(dirA, "inbox", `${String(fresh.id)}.json`), JSON.stringify(fresh));

		const before = h.sent.length;
		await runTicks(t, 2);
		assert.equal(h.sent.length - before, 1, "injected: an undatable reply proves nothing");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("an identical body is still a duplicate — the body is the discriminator, not the id", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA;
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirB, "inbox"), { recursive: true });
		const correlation = "msg-1798363575542-2519801";
		const a = { ...envelope("pi-a", "PROOFS: all twelve"), type: "reply", correlation_id: correlation };
		const b = { ...envelope("pi-a", "PROOFS: all twelve"), type: "reply", correlation_id: correlation };
		fs.writeFileSync(path.join(dirA, "inbox", `${String(a.id)}.json`), JSON.stringify(a));
		fs.writeFileSync(path.join(dirA, "inbox", `${String(b.id)}.json`), JSON.stringify(b));

		const before = h.sent.length;
		await runTicks(t, 2);
		assert.equal(h.sent.length - before, 1, "byte-identical, same sender, same correlation: one prompt");
		assert.ok(h.notified.some((m) => m.includes("duplicate reply skipped")), "and it says so");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("a duplicate reply is delivered once: skipped, not injected twice", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	// any raw stderr write would land on the TUI message entry line
	const consoleErrors: string[] = [];
	const realError = console.error;
	console.error = (...args: unknown[]) => { consoleErrors.push(args.map(String).join(" ")); };
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA; // A receives the two replies
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirB, "inbox"), { recursive: true });
		// two replies for the SAME request correlation, distinct ids — the
		// observed shape: same body, 2 s apart, different envelope ids
		const correlation = "msg-1798033817729-2899991";
		const r1 = { ...envelope("pi-a", "SKILLS: x"), type: "reply", correlation_id: correlation };
		const r2 = { ...envelope("pi-a", "SKILLS: x"), type: "reply", correlation_id: correlation };
		fs.writeFileSync(path.join(dirA, "inbox", `${String(r1.id)}.json`), JSON.stringify(r1));
		fs.writeFileSync(path.join(dirA, "inbox", `${String(r2.id)}.json`), JSON.stringify(r2));

		const promptsBefore = h.sent.length;
		await runTicks(t, 2);

		assert.equal(h.sent.length - promptsBefore, 1, "the second reply is not injected as a prompt");
		const processed = fs.readdirSync(path.join(dirA, "processed")).filter((f) => f.endsWith(".json"));
		assert.equal(processed.length, 2, "both envelopes are still moved to processed/ (bookkeeping stays truthful)");
		const ledger = fs.readFileSync(path.join(dirA, "ledger.ndjson"), "utf-8");
		assert.match(ledger, /duplicate reply skipped/, "the skip is recorded in the ledger");
		assert.match(ledger, /delivered: reply/, "the first one is recorded as delivered");
		// the notice must reach the operator through the UI, never by writing to
		// the terminal: a raw stderr write lands on the TUI message entry line
		assert.ok(
			h.notified.some((m) => m.includes("duplicate reply skipped")),
			`the skip is notified through the UI (notified: ${JSON.stringify(h.notified)})`,
		);
		assert.equal(consoleErrors.length, 0, "nothing was written to stderr (it would corrupt the input line)");
	} finally {
		console.error = realError;
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("a re-sent REQUEST is never deduped, and a request may not carry a correlation", { timeout: 10000 }, async (t) => {
	t.mock.timers.enable({ apis: ["setInterval"] });
	const { root, dirA, dirB } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirB; // B receives two requests
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		fs.mkdirSync(path.join(dirA, "inbox"), { recursive: true });
		// two genuine, identical-looking requests: a sender whose reply was lost
		// re-asks. Both must be worked — requests are never deduped.
		const q1 = envelope("pi-b", "run task");
		const q2 = envelope("pi-b", "run task");
		fs.writeFileSync(path.join(dirB, "inbox", `${String(q1.id)}.json`), JSON.stringify(q1));
		fs.writeFileSync(path.join(dirB, "inbox", `${String(q2.id)}.json`), JSON.stringify(q2));

		const promptsBefore = h.sent.length;
		await runTicks(t, 1);
		assert.equal(h.sent.length - promptsBefore, 1, "one request per turn: the second waits in inbox/");
		await h.handlers.agent_end(null, h.ctx);   // the first is answered
		await runTicks(t, 2);
		assert.equal(h.sent.length - promptsBefore, 2, "both requests are injected — work is never swallowed");

		// and the invariant that makes reply-dedupe safe is enforced by the
		// schema itself: a request carrying a correlation is malformed (R9), so
		// a correlation cannot be reused to smuggle a second request past it.
		const bad = envelope("pi-b", "sneaky", { correlation_id: "msg-reused" });
		fs.writeFileSync(path.join(dirB, "inbox", `${String(bad.id)}.json`), JSON.stringify(bad));
		await runTicks(t, 1);
		assert.ok(fs.existsSync(path.join(dirB, "failed", `${String(bad.id)}.json`)), "a request with a correlation goes to failed/");
	} finally {
		await h.handlers.session_shutdown();
		delete process.env.PI_TRIGGER_DIR;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

// --- nudge: the scheduler inside the extension (docs/nudge.md, R17) ---------

test("nudge: fires while idle, skips while busy, stops at the tick budget", { timeout: 10000 }, async (t) => {
	// Date must be mocked too: the scheduler compares each schedule's `nextAt` to the
	// wall clock, so a mocked interval alone would fire against a frozen clock.
	t.mock.timers.enable({ apis: ["setInterval", "Date"] });
	const { root, dirA } = makeFleet();
	process.env.PI_TRIGGER_DIR = dirA;
	process.env.PI_NUDGE_MINUTES = "0.1"; // 6 s
	process.env.PI_NUDGE_MAX_TICKS = "2";
	const h = activate();
	try {
		await h.handlers.session_start(null, h.ctx);
		const nudges = () => h.sent.filter((m) => String((m.opts as { deliverAs?: string } | undefined)?.deliverAs) === "followUp");
		// idle: the first tick fires
		t.mock.timers.tick(6000);
		await SETTLE();
		assert.equal(nudges().length, 1, "an idle tick fires");
		// mid-run the file carries the counters (ticks 1, skipped 0)
		const mid = JSON.parse(fs.readFileSync(path.join(dirA, ".nudge.json"), "utf8"));
		assert.equal(mid.length, 1);
		assert.equal(mid[0].ticks, 1);
		assert.equal(mid[0].id, "n1");
		// busy: a tick during a turn is skipped, not queued
		await h.handlers.agent_start(null, h.ctx);
		t.mock.timers.tick(6000);
		await SETTLE();
		assert.equal(nudges().length, 1, "a tick mid-turn is skipped");
		// idle again: the second tick fires and reaches the budget → the schedule stops
		await h.handlers.agent_end(null, h.ctx);
		t.mock.timers.tick(6000);
		await SETTLE();
		assert.equal(nudges().length, 2, "the second tick fires");
		t.mock.timers.tick(6000);
		await SETTLE();
		assert.equal(nudges().length, 2, "the budget stops the schedule");
		// the budget exhausted the schedule, so the persisted list is empty and the
		// session entry carries the record (the file is state, not a log)
		const persisted = JSON.parse(fs.readFileSync(path.join(dirA, ".nudge.json"), "utf8"));
		assert.deepEqual(persisted, [], "an exhausted schedule leaves the state file");
	} finally {
		delete process.env.PI_TRIGGER_DIR;
		delete process.env.PI_NUDGE_MINUTES;
		delete process.env.PI_NUDGE_MAX_TICKS;
		await h.handlers.session_shutdown();
		fs.rmSync(root, { recursive: true, force: true });
	}
});
