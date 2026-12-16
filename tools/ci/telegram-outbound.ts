/**
 * telegram-outbound — give the agent a way to START a Telegram conversation.
 *
 * pi-telegram is reply-only: it can answer a DM, but it has no notion of a chat
 * to speak into until the human writes first (every outbound call it makes is
 * bound to an inbound turn). For a CI-launched agent that means the operator
 * must always speak first — fine for a chat, useless for "I finished, take a
 * look" or "I am blocked, need a decision".
 *
 * This companion extension registers ONE tool, `telegram_send`, which posts to
 * the Bot API directly with chat_id = TELEGRAM_RECIPIENT. Together with
 * pi-telegram that makes the bridge bidirectional: pi-telegram receives,
 * this sends.
 *
 * Env: TELEGRAM_BOT_TOKEN (the bot = sender), TELEGRAM_RECIPIENT (the human).
 * Both are CI secrets; nothing is stored here.
 */
import { readFile } from "node:fs/promises";
import { basename } from "node:path";
import { Type } from "@sinclair/typebox";

interface ExtensionAPI {
	registerTool(tool: {
		name: string;
		label?: string;
		description: string;
		parameters: unknown;
		execute: (
			toolCallId: string,
			params: { text: string; attach?: string },
			signal?: AbortSignal,
			onUpdate?: unknown,
			ctx?: unknown,
		) => Promise<{ content: Array<{ type: "text"; text: string }>; details?: unknown }>;
	}): void;
}

const TOKEN = process.env.TELEGRAM_BOT_TOKEN ?? "";
const RECIPIENT = process.env.TELEGRAM_RECIPIENT ?? "";
const API = (method: string): string => `https://api.telegram.org/bot${TOKEN}/${method}`;
const MAX = 4000; // Telegram's 4096 limit, with margin

export default function (pi: ExtensionAPI): void {
	if (!TOKEN || !RECIPIENT) return; // inert without the CI secrets

	const chatId = Number.isFinite(Number(RECIPIENT)) ? Number(RECIPIENT) : RECIPIENT;

	async function post(method: string, body: Record<string, unknown>): Promise<string> {
		const res = await fetch(API(method), {
			method: "POST",
			headers: { "content-type": "application/json" },
			body: JSON.stringify({ chat_id: chatId, ...body }),
		});
		const json = (await res.json().catch(() => ({}))) as { ok?: boolean; description?: string };
		if (!res.ok || json.ok !== true) {
			throw new Error(`Telegram ${method} failed (${res.status}): ${json.description ?? "no description"}`);
		}
		return `sent via ${method} to ${String(chatId)}`;
	}

	pi.registerTool({
		name: "telegram_send",
		label: "Send Telegram message",
		description:
			"Send a message to the operator on Telegram (proactive — use it to report a result, ask a decision, or flag a blocker when the operator is not currently writing to you). Keep it short: this is a notification channel, not a data channel.",
		parameters: Type.Object({
			text: Type.String({ description: "Message text (markdown allowed, max ~4000 chars)" }),
			attach: Type.Optional(
				Type.String({ description: "Optional absolute path to a file to send as a document" }),
			),
		}),
		async execute(_toolCallId, params) {
			const text = String(params.text ?? "");
			const chunks: string[] = [];
			for (let i = 0; i < text.length; i += MAX) chunks.push(text.slice(i, i + MAX));
			if (chunks.length === 0) chunks.push("(empty message)");
			const results: string[] = [];
			for (const chunk of chunks) results.push(await post("sendMessage", { text: chunk }));

			const attach = params.attach;
			if (typeof attach === "string" && attach.trim() !== "") {
				const data = await readFile(attach);
				const form = new FormData();
				form.append("chat_id", String(chatId));
				form.append("document", new Blob([new Uint8Array(data)]), basename(attach));
				const res = await fetch(API("sendDocument"), { method: "POST", body: form });
				const json = (await res.json().catch(() => ({}))) as { ok?: boolean; description?: string };
				if (!res.ok || json.ok !== true) {
					throw new Error(`Telegram sendDocument failed (${res.status}): ${json.description ?? "no description"}`);
				}
				results.push(`attached ${basename(attach)}`);
			}
			return { content: [{ type: "text", text: results.join(" · ") }], details: {} };
		},
	});
}
