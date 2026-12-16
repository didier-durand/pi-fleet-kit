#!/usr/bin/env node
/**
 * Drive a pi session in RPC mode with the pi-telegram extension connected.
 *
 * Why RPC: a CI job has no TUI, so nobody can type `/telegram-connect`. RPC's
 * `prompt` command executes extension commands (docs/rpc-commands.md), so we
 * send `/telegram-connect` as a prompt and require the response's
 * `disposition` to be "handled" — that is the proof the bridge is live. If the
 * extension failed to load, the prompt starts a normal turn instead ("started")
 * and the driver exits non-zero with the reason.
 *
 * Env: MODEL, BOT_PKG, MINUTES, TELEGRAM_BOT_TOKEN (used only for redaction).
 * Exit: 0 when the bridge ran for the requested duration; 1 on a broken bridge.
 */
import { spawn } from "node:child_process";

const MODEL = process.env.MODEL;
const BOT_PKG = process.env.BOT_PKG;
const MINUTES = Number(process.env.MINUTES ?? "60");
const SELF_TEST = (process.env.SELF_TEST ?? "false") === "true";
const TOKEN = process.env.TELEGRAM_BOT_TOKEN ?? "";

const redact = (s) => (TOKEN ? s.split(TOKEN).join("<redacted>") : s);
const log = (s) => console.log(redact(s));

if (!MODEL || !BOT_PKG || !Number.isFinite(MINUTES) || MINUTES <= 0) {
	console.error("driver: MODEL, BOT_PKG and a positive MINUTES are required");
	process.exit(1);
}

// RPC mode must not see a TTY on stdout (it is the protocol channel); the
// child inherits pipes, which is exactly what we want.
// The companion extension makes the bridge bidirectional: pi-telegram
// receives (reply-only), telegram-outbound sends proactively to RECIPIENT.
const OUTBOUND = process.env.OUTBOUND_EXT ?? "";
const args = ["--mode", "rpc", "--model", MODEL, "-e", BOT_PKG];
if (OUTBOUND) args.push("-e", OUTBOUND);
const pi = spawn("pi", args, {
	stdio: ["pipe", "pipe", "pipe"],
});

pi.stderr.on("data", (d) => process.stderr.write(redact(String(d))));
// A dying child must fail the pending step immediately, not after a timeout:
// a 30s (connect) or 120s (self-test) silence is otherwise indistinguishable
// from a slow model.
pi.on("exit", (code, signal) => {
	const why = `pi exited during startup (code ${code ?? "null"}${signal ? `, ${signal}` : ""})`;
	if (connectPending) connectPending.reject(new Error(why));
	if (selfTestPending) selfTestPending.reject(new Error(why));
	if (!connected) {
		console.error(`driver: ${why}`);
		process.exit(1);
	}
});

pi.on("error", (err) => {
	console.error(`driver: could not start pi: ${err.message}`);
	process.exit(1);
});

let buffered = "";
let connectPending = null; // resolve/reject for the /telegram-connect response
let selfTestPending = null; // resolve/reject for the self-test prompt
let lastAssistantText = "";
let connected = false;

pi.stdout.on("data", (chunk) => {
	buffered += chunk;
	let nl;
	while ((nl = buffered.indexOf("\n")) >= 0) {
		const line = buffered.slice(0, nl).trim();
		buffered = buffered.slice(nl + 1);
		if (!line) continue;
		let rec;
		try {
			rec = JSON.parse(line);
		} catch {
			log(`[pi] ${line.slice(0, 300)}`); // non-protocol noise, keep it visible
			continue;
		}
		// Responses to our commands
		if (rec.type === "response" && rec.id === "connect") {
			const disp = rec.data?.disposition;
			if (rec.success && disp === "handled") {
				connected = true;
				log("[bridge] /telegram-connect handled — the bot is polling now");
				connectPending?.resolve();
			} else {
				const why =
					disp === "started"
						? "the prompt started a model turn instead of an extension command — pi-telegram did NOT load (check the package spec and its typebox/type imports against this pi version)"
						: `unexpected disposition ${JSON.stringify(disp)}`;
				connectPending?.reject(new Error(why));
			}
			continue;
		}
		if (rec.type === "response" && rec.id === "selftest") {
			const disp = rec.data?.disposition;
			if (rec.success && (disp === "started" || disp === "queued")) {
				log("[self-test] prompt accepted — waiting for the answer (logged here, NOT sent to Telegram)");
			} else {
				selfTestPending?.reject(new Error(`self-test prompt rejected (${rec.success ? disp : JSON.stringify(rec.error ?? rec)})`));
			}
			continue;
		}
		// Session events: log the ones an operator cares about, compactly
		if (rec.type === "agent_settled") {
			log("[agent] turn settled");
			if (selfTestPending) {
				if (lastAssistantText.trim() !== "") selfTestPending.resolve(lastAssistantText.trim());
				else selfTestPending.reject(new Error("the model turn settled with no assistant text"));
			}
		} else if (rec.type === "extension_ui_request") {
			log(`[ui] ${rec.kind ?? rec.type} ${JSON.stringify(rec.message ?? "").slice(0, 200)}`);
		} else if (rec.type === "assistant_message" || rec.type === "message" || rec.type === "message_end") {
			const text = extractText(rec);
			if (text) lastAssistantText = text;
		} else if (rec.type === "error" || rec.error) {
			log(`[error] ${JSON.stringify(rec).slice(0, 400)}`);
		}
	}
});

/** Pull assistant text out of the shapes the RPC event stream uses. */
function extractText(rec) {
	const msg = rec.message ?? rec.data?.message ?? rec.data ?? rec;
	if (msg?.role !== undefined && msg.role !== "assistant") return "";
	const content = msg?.content;
	if (typeof content === "string") return content;
	if (Array.isArray(content)) {
		const parts = content
			.filter((c) => c && (c.type === "text" || typeof c.text === "string"))
			.map((c) => c.text ?? "")
			.join("");
		if (parts.trim() !== "") return parts;
	}
	if (typeof msg?.text === "string") return msg.text;
	return "";
}

/** One-shot Bot API send from the driver (independent of the agent's turn). */
async function notify(text) {
	const token = process.env.TELEGRAM_BOT_TOKEN;
	const recipient = process.env.TELEGRAM_RECIPIENT;
	if (!token || !recipient) return; // not configured: stay silent, never fail
	try {
		const res = await fetch(`https://api.telegram.org/bot${token}/sendMessage`, {
			method: "POST",
			headers: { "content-type": "application/json" },
			body: JSON.stringify({ chat_id: Number(recipient) || recipient, text }),
		});
		if (!res.ok) log(`[notify] sendMessage failed: HTTP ${res.status}`);
	} catch (err) {
		log(`[notify] sendMessage failed: ${err.message}`);
	}
}

function send(rec) {
	pi.stdin.write(`${JSON.stringify(rec)}\n`);
}

function connect() {
	return new Promise((resolve, reject) => {
		connectPending = { resolve, reject };
		send({ id: "connect", type: "prompt", message: "/telegram-connect" });
		setTimeout(() => reject(new Error("no response to /telegram-connect within 30s")), 30_000);
	});
}

function selfTest() {
	return new Promise((resolve, reject) => {
		selfTestPending = { resolve, reject };
		send({ id: "selftest", type: "prompt", message: "Reply with exactly: SELF-TEST OK" });
		setTimeout(() => reject(new Error("no self-test answer within 120s (model/API key problem?)")), 120_000);
	}).then(
		(answer) => {
			selfTestPending = null;
			const ok = /SELF-TEST OK/i.test(answer);
			log(`[self-test] model answered: ${JSON.stringify(answer.slice(0, 200))}`);
			if (!ok) log("[self-test] WARNING: the answer does not contain SELF-TEST OK — the model works, the reply was unexpected");
			log("[self-test] PASS — bridge loaded AND model reachable; the bot is waiting for YOUR DM now");
		},
		(err) => {
			selfTestPending = null;
			throw new Error(`self-test failed: ${err.message}`);
		},
	);
}

const deadline = Date.now() + MINUTES * 60_000;
let heartbeat;

async function main() {
	// Give the session a moment to reach session_start (config read, temp dir).
	await new Promise((r) => setTimeout(r, 3_000));
	await connect();
	await notify(`pi agent online (${MODEL}) — reply here, or wait for my reports.`);
	if (SELF_TEST) await selfTest();

	heartbeat = setInterval(() => {
		const left = Math.max(0, Math.round((deadline - Date.now()) / 60_000));
		log(`[bridge] alive — connected=${connected} — ${left} min left (bot answers DMs from the allowlisted user only)`);
	}, 5 * 60_000);

	while (Date.now() < deadline) {
		await new Promise((r) => setTimeout(r, 5_000));
		if (pi.exitCode !== null) throw new Error(`pi exited early with code ${pi.exitCode}`);
	}
	log("[bridge] duration reached — shutting the session down (the bot goes offline)");
	await notify("pi agent going offline (job duration reached) — the bot will not answer after this message.");
}

function shutdown(code) {
	if (heartbeat) clearInterval(heartbeat);
	try {
		pi.kill("SIGTERM");
	} catch {
		/* already gone */
	}
	process.exit(code);
}

process.on("SIGTERM", () => shutdown(0));
process.on("SIGINT", () => shutdown(130));

main()
	.then(() => shutdown(0))
	.catch((err) => {
		console.error(`driver: ${err.message}`);
		shutdown(1);
	});
