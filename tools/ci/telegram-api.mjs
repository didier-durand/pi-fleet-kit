#!/usr/bin/env node
/**
 * Minimal Telegram Bot API helper for CI steps — keeps the workflows free of
 * inline JavaScript (which shellcheck cannot parse and reviewers cannot test).
 *
 * Usage (env: TELEGRAM_BOT_TOKEN, TELEGRAM_RECIPIENT):
 *   node tools/ci/telegram-api.mjs preflight [--write-env "$GITHUB_ENV"]
 *       → the ONE implementation of the identity rules: sender must be a bot,
 *         recipient must be a human id (secret/input, else discovered by
 *         pairing and masked), exports BOT_ID/BOT_USER/RECIPIENT.
 *   node tools/ci/telegram-api.mjs getme
 *       → "<id> <username> <bot|NOT-A-BOT>"
 *   node tools/ci/telegram-api.mjs pair
 *       → the numeric id of the last HUMAN who wrote to the bot ("" if none).
 *         Used when TELEGRAM_RECIPIENT holds a handle instead of an id.
 *   node tools/ci/telegram-api.mjs send              (text on stdin)
 *       → "ok" or "failed: <description>" — sends to TELEGRAM_RECIPIENT.
 *   node tools/ci/telegram-api.mjs send <chat_id>    (text on stdin)
 *
 * Exit codes: 0 on success, 2 on a configuration problem, 3 on an API refusal.
 */
const TOKEN = process.env.TELEGRAM_BOT_TOKEN ?? "";
const RECIPIENT = process.env.TELEGRAM_RECIPIENT ?? "";
const api = (m) => `https://api.telegram.org/bot${TOKEN}/${m}`;

const die = (code, msg) => {
	console.error(msg);
	process.exit(code);
};

/**
 * BotFather tokens are "<bot id digits>:<35-ish base64url chars>". Diagnose a
 * malformed value by STRUCTURE only — never echo it (the log is public).
 */
function tokenProblem(token) {
	if (token === "") return "empty";
	if (token !== token.trim()) return "leading or trailing whitespace/newline (re-paste it)";
	if (/["'`]/.test(token)) return "contains a quote character — the secret must be the raw token";
	if (token.startsWith("@")) return "starts with @ — that is a username, not a token";
	if (!token.includes(":")) return "no ':' separator — a BotFather token looks like 123456789:AAE...";
	const [idPart, secretPart] = token.split(":");
	if (!/^\d{6,}$/.test(idPart)) return "the part before ':' is not a numeric bot id";
	if (!/^[A-Za-z0-9_-]{30,}$/.test(secretPart)) return "the part after ':' is not a valid token secret";
	return "";
}

/**
 * Retry a Telegram call: notifications are best-effort-but-should-arrive, and
 * a runner sees occasional DNS/TLS hiccups ("fetch failed") plus 429s when
 * several events fire at once. 3 attempts, honouring retry_after on 429.
 */
async function withRetry(label, fn, attempts = 3) {
	let lastErr;
	for (let i = 1; i <= attempts; i++) {
		try {
			return await fn();
		} catch (err) {
			lastErr = err;
			const wait = (err.retryAfter ?? i * 2) * 1000;
			console.error(`${label} attempt ${i}/${attempts} failed: ${err.message}`);
			if (i < attempts) await new Promise((r) => setTimeout(r, wait));
		}
	}
	throw lastErr;
}

async function json(res) {
	try {
		return await res.json();
	} catch {
		return {};
	}
}

async function main() {
	const [cmd, arg] = process.argv.slice(2);
	if (!TOKEN) die(2, "TELEGRAM_BOT_TOKEN is not set");
	const problem = tokenProblem(TOKEN);
	if (problem) {
		die(2, `TELEGRAM_BOT_TOKEN is malformed: ${problem} (length ${TOKEN.length}; set it again with: gh secret set TELEGRAM_BOT_TOKEN)`);
	}

	if (cmd === "getme") {
		const res = await fetch(api("getMe"));
		const j = await json(res);
		const r = j.result ?? {};
		if (!res.ok || !r.id) die(3, `getMe failed: ${j.description ?? res.status}`);
		console.log(`${r.id} ${r.username ?? "?"} ${r.is_bot === true ? "bot" : "NOT-A-BOT"}`);
		return;
	}

	if (cmd === "pair") {
		const res = await fetch(api("getUpdates?limit=20"));
		const j = await json(res);
		if (!res.ok) die(3, `getUpdates failed: ${j.description ?? res.status}`);
		let found = "";
		for (const u of j.result ?? []) {
			const m = u.message ?? u.edited_message ?? null;
			if (m && m.from && m.from.is_bot === false) found = String(m.from.id);
		}
		// stdout is the id only — the caller masks it before anything is logged
		console.log(found);
		return;
	}

	if (cmd === "preflight") {
		// One implementation of the rules every workflow needs: the sender must
		// be a bot, the recipient must be a human numeric id (from the secret/
		// input, or discovered by pairing), and a discovered id is masked.
		const envFileIdx = process.argv.indexOf("--write-env");
		const envFile = envFileIdx !== -1 ? process.argv[envFileIdx + 1] : "";

		const res = await fetch(api("getMe"));
		const j = await json(res);
		const me = j.result ?? {};
		if (!res.ok || !me.id) die(3, `getMe failed: ${j.description ?? res.status}`);
		if (me.is_bot !== true) die(2, `the token is not a bot account (is_bot=false) — use the BotFather token`);
		const botId = String(me.id);
		const botUser = me.username ?? "?";

		let recipient = RECIPIENT;
		let how = "from the repository secret/input";
		if (!/^-?\d+$/.test(recipient)) {
			how = "paired from the bot's updates";
			const pr = await fetch(api("getUpdates?limit=20"));
			const pj = await json(pr);
			if (!pr.ok) die(3, `getUpdates failed: ${pj.description ?? pr.status}`);
			let found = "";
			for (const u of pj.result ?? []) {
				const m = u.message ?? u.edited_message ?? null;
				if (m && m.from && m.from.is_bot === false) found = String(m.from.id);
			}
			if (found === "") {
				// Two causes, indistinguishable from the API: nobody ever wrote to
				// the bot, or a previous bridge/agent run consumed the updates
				// (getUpdates offsets advance while polling — the backlog is
				// transient). Either way the durable fix is the numeric id.
				die(
					2,
					"no pending Telegram updates to pair from — either nobody DMed the bot yet, " +
						"or a previous run's bridge already consumed them. Fix permanently: set the " +
						"numeric id once (gh secret set TELEGRAM_RECIPIENT --body <id>). Or DM the bot " +
						"again immediately before re-running.",
				);
			}
			// mask BEFORE anything can log it (this repository is public)
			console.log(`::add-mask::${found}`);
			recipient = found;
		}
		if (recipient === botId) die(2, `the recipient is the BOT itself (id ${botId}) — set a human id, or pair from a DM`);

		const lines = [`BOT_ID=${botId}`, `BOT_USER=${botUser}`, `RECIPIENT=${recipient}`, `TELEGRAM_RECIPIENT=${recipient}`];
		if (envFile) {
			const { appendFileSync } = await import("node:fs");
			appendFileSync(envFile, lines.map((l) => l + "\n").join(""), "utf8");
		}
		console.log(`sender (the bot): @${botUser} (id ${botId})`);
		console.log(`recipient: ${how}${how.startsWith("paired") ? " — id masked" : ""}`);
		return;
	}

	if (cmd === "send") {
		const chat = arg ?? RECIPIENT;
		if (!chat) die(2, "no chat id: set TELEGRAM_RECIPIENT or pass one");
		const chunks = await readStdin();
		const text = chunks.trim() === "" ? "(empty message)" : chunks;
		const MAX = 4000;
		for (let i = 0; i < text.length; i += MAX) {
			const chunk = text.slice(i, i + MAX);
			await withRetry("sendMessage", async () => {
				const res = await fetch(api("sendMessage"), {
					method: "POST",
					headers: { "content-type": "application/json" },
					body: JSON.stringify({ chat_id: /^-?\d+$/.test(String(chat)) ? Number(chat) : chat, text: chunk }),
				});
				const j = await json(res);
				if (res.status === 429) {
					const err = new Error(`rate limited (retry_after ${j.parameters?.retry_after ?? "?"}s)`);
					err.retryAfter = j.parameters?.retry_after ?? 3;
					throw err;
				}
				if (!res.ok || j.ok !== true) {
					const err = new Error(`Telegram refused (${res.status}): ${j.description ?? "no description"}`);
					err.permanent = res.status >= 400 && res.status < 500;
					throw err;
				}
			}).catch((err) => {
				console.log(`failed: ${err.message}`);
				process.exit(3);
			});
		}
		console.log("ok");
		return;
	}

	die(2, "usage: telegram-api.mjs <preflight [--write-env F] | getme | pair | send [chat_id]>");
}

function readStdin() {
	return new Promise((resolve) => {
		let s = "";
		process.stdin.on("data", (d) => (s += d));
		process.stdin.on("end", () => resolve(s));
		if (process.stdin.isTTY) resolve("");
	});
}

main().catch((err) => die(3, `unexpected: ${err?.message ?? err}`));
