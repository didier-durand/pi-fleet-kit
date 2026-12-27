/**
 * reply-dedupe.ts — "one request, one reply", made fail-open.
 *
 * The mailbox delivered two replies for one request (see
 * docs/duplicate-replies.md): identical body, same correlation, same session,
 * distinct envelope ids, 2 s apart, attempts=0 on both. The settle path cannot
 * do that (it deletes the working entry before writing), so the second write
 * comes from somewhere else — and the cure must not cost a message, because a
 * suppressed reply breaks a dialog while a duplicate only wastes a turn.
 *
 * The rule implemented here:
 *
 *   Suppress a reply iff a previous reply for the same request is PROVABLY
 *   present (our marker, or the envelope itself in the sender's inbox or
 *   processed dir) AND it was created inside REPLY_DEDUPE_WINDOW AND it carried
 *   the SAME BODY.
 *
 * The body is the discriminator on both sides of the wire (0.10.2 fixed the
 * receiver, 0.10.3 fixes this one). Time alone cannot tell a transport duplicate
 * from the second half of a dialog — and "acknowledge, then deliver proof" is
 * the house protocol, so a second message with a different body must always
 * leave. A marker written by an older version carries no digest, and an unknown
 * body fails OPEN: send.
 *
 * Consequences, all deliberate:
 *   - the marker is written AFTER a successful atomic write, never before, so a
 *     failed send leaves no memory and the retry goes through;
 *   - the window is bounded, so a legitimate resend minutes later always passes;
 *   - an empty correlation disables dedupe entirely (fail-open);
 *   - `error` replies are never suppressed — an error is information;
 *   - anything unexpected (unreadable dir, bad JSON) fails OPEN: send.
 *
 * Nothing here talks to Pi; it is pure filesystem logic so it can be tested
 * without a runtime. `now` is injectable for the same reason.
 */
import * as crypto from "node:crypto";
import * as fs from "node:fs";
import * as path from "node:path";

/** The body digest that makes "duplicate" mean *the same message*, not *another message*. */
export function bodyDigest(body: string): string {
	return crypto.createHash("sha256").update(body, "utf8").digest("hex").slice(0, 16);
}

export const DEFAULT_DEDUPE_WINDOW_MS = 120_000;

/** Window from the environment, defensively parsed. */
export function dedupeWindowMs(env: NodeJS.ProcessEnv = process.env): number {
	const raw = env.PI_REPLY_DEDUPE_WINDOW;
	if (raw === undefined || raw === "") return DEFAULT_DEDUPE_WINDOW_MS;
	const n = Number(raw);
	return Number.isFinite(n) && n >= 0 ? n : DEFAULT_DEDUPE_WINDOW_MS;
}

const markerDir = (ownDir: string) => path.join(ownDir, ".replied");
const markerPath = (ownDir: string, key: string) => path.join(markerDir(ownDir), key);

/**
 * True when replying again for `request` would duplicate a reply that is already
 * on disk inside the window. Never throws: any error returns false (send).
 */
export function shouldSuppressReply(
	ownDir: string,
	senderDir: string,
	request: { id: string; from: string },
	type: string,
	nowMs: number,
	windowMs: number,
	body = "",
): boolean {
	try {
		// errors are information, never duplicates of a reply
		if (type !== "reply") return false;
		// no request identity → no key → no dedupe (fail-open)
		if (!request.id) return false;
		// a zero window disables the feature
		if (windowMs <= 0) return false;

		// 1. our own marker: written only after a reply actually landed
		try {
			const lines = fs.readFileSync(markerPath(ownDir, request.id), "utf8").split("\n");
			const at = Number.parseInt(lines[0] ?? "", 10);
			const digest = (lines[2] ?? "").trim();
			if (Number.isFinite(at) && at > 0 && nowMs - at <= windowMs) {
				// same body (or a pre-digest marker: fail open and send)
				if (digest !== "" && bodyDigest(body) === digest) return true;
			}
		} catch {
			/* no marker: fall through to the evidence check */
		}

		// 2. the envelope itself, still queued or already handled by the sender
		for (const sub of ["inbox", "processed"]) {
			const dir = path.join(senderDir, sub);
			let names: string[];
			try {
				names = fs.readdirSync(dir);
			} catch {
				continue;
			}
			for (const name of names) {
				if (!name.endsWith(".json")) continue;
				let env: { type?: string; correlation_id?: string; created?: string; body?: string };
				try {
					env = JSON.parse(fs.readFileSync(path.join(dir, name), "utf8"));
				} catch {
					continue;
				}
				if (env.type !== "reply") continue;
				if (env.correlation_id !== request.id) continue;
				if (env.body !== body) continue;      // a follow-up, not a duplicate
				const at = Date.parse(env.created ?? "");
				if (Number.isFinite(at) && nowMs - at <= windowMs) return true;
			}
		}
		return false;
	} catch {
		return false; // fail open: a broken check must never silence a reply
	}
}

/**
 * Record that a reply for `request` was successfully written. Best effort: a
 * failure here only weakens dedupe (the evidence check still works), and is
 * reported to the caller so it can be logged — never thrown.
 */
export function markReplySent(
	ownDir: string,
	request: { id: string },
	replyId: string,
	nowMs: number,
	body = "",
): boolean {
	try {
		if (!request.id) return false;
		fs.mkdirSync(markerDir(ownDir), { recursive: true });
		const tmp = `${markerPath(ownDir, request.id)}.tmp-${process.pid}`;
		fs.writeFileSync(tmp, `${nowMs}\n${replyId}\n${bodyDigest(body)}\n`);
		fs.renameSync(tmp, markerPath(ownDir, request.id));
		return true;
	} catch {
		return false;
	}
}

/**
 * Prune markers: keep anything younger than the window — pruning an old enough
 * marker only weakens dedupe, but pruning a young one opens the gap between the
 * check and the write that the window exists to close.
 */
export function pruneMarkers(ownDir: string, nowMs: number, windowMs: number, keep = 500): number {
	let removed = 0;
	try {
		const dir = markerDir(ownDir);
		const names = fs.readdirSync(dir).filter((n) => !n.includes(".tmp-"));
		// the timestamp lives in the marker itself, not in its mtime: mtime is
		// wall-clock (and coarse on the fleet's bind mounts), while the marker
		// records the same injected clock the suppression check uses.
		const withAge = names.map((n) => {
			let at = 0;
			try {
				at = Number.parseInt(fs.readFileSync(path.join(dir, n), "utf8").split("\n")[0] ?? "", 10);
			} catch {
				at = 0;
			}
			if (!Number.isFinite(at) || at <= 0) {
				try { at = fs.statSync(path.join(dir, n)).mtimeMs; } catch { at = 0; }
			}
			return { n, at };
		});
		const excess = withAge.length - keep;
		withAge
			.sort((a, b) => a.at - b.at)
			.slice(0, Math.max(0, excess))
			.forEach(({ n, at }) => {
				// never remove a marker younger than the window
				if (nowMs - at <= windowMs) return;
				try {
					fs.unlinkSync(path.join(dir, n));
					removed++;
				} catch {
					/* best effort */
				}
			});
	} catch {
		/* nothing to prune */
	}
	return removed;
}
