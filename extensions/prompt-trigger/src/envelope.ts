/**
 * prompt-trigger — mailbox envelope (SPECS v1.1.0 R9).
 *
 * Every mailbox message is a JSON envelope with exactly these fields
 * (aligned with the fleet's agent-to-agent mailbox architecture,
 * pi-mailbox-arch.json level 1):
 *
 *   id             unique message id: msg-<ts>-<pid>
 *   from           sender agent id
 *   to             recipient agent id
 *   session_id     the SENDING session's pi session id — the receiver's
 *                  telemetry links its spans back to the sender's trace
 *                  (pi-obs derives traces deterministically from session
 *                  ids, so this alone resolves the sender's trace)
 *   protocol      FIXED protocol label: "pi-fleet-kit" (0.1.0+ envelopes;
 *                  legacy 0.2–0.4 envelopes omit it — parsers accept its
 *                  absence, validate its presence)
 *   version       envelope schema version: semver ("0.1.0" at time of
 *                  writing)
 *   type          request | reply | error
 *   correlation_id echoes the request id on replies (null on requests)
 *   created        ISO timestamp
 *   body           the prompt text
 *   attempts       retry counter (maintained by the extension)
 *   attachments    OPTIONAL list of { name, bytes, sha256 } — files live
 *                  under attachments/<msg-id>/ in the recipient's
 *                  exchange dir (paths derivable, never stored, R14)
 *
 * Fail-closed: an envelope that does not validate parses to `undefined` —
 * the extension moves it to failed/ with the parse error recorded; it is
 * never consumed, never silently dropped. Agents never hand-craft JSON:
 * send.sh builds envelopes; this module builds replies.
 */

export type EnvelopeType = "request" | "reply" | "error";

/** Envelope protocol identity: FIXED by the fleet kit and VERSIONED for
 *  forward compatibility. send.sh and this module must emit the same pair
 *  (send.sh hardcodes it — keep them in sync). */
export const ENVELOPE_PROTOCOL = "pi-fleet-kit";
export const ENVELOPE_VERSION = "0.1.0";

export interface Envelope {
	id: string;
	from: string;
	to: string;
	session_id: string;
	type: EnvelopeType;
	correlation_id: string | null;
	created: string;
	body: string;
	attempts: number;
	attachments?: AttachmentMeta[];
	/** 1..9 = urgent (delivered on Pi's `steer` lane); absent/0 = normal. */
	priority?: number;
	/** 0.1.0+ envelopes carry the protocol identity; legacy ones omit it. */
	protocol?: string;
	version?: string;
}

const ENVELOPE_TYPES: readonly EnvelopeType[] = ["request", "reply", "error"];

/** Mint a unique message id: msg-<epoch-ms>-<pid>. */
/**
 * `msg-<ms>-<pid>-<6 hex>`.
 *
 * The random tail is not decoration: **pid is per-container**, so every agent's shell
 * has the same small pid values, while the clock is shared. Two senders hitting the
 * same recipient in the same millisecond with the same pid produced the SAME filename,
 * and the atomic `mv` then silently REPLACED the first envelope — a lost order and a
 * body/correlation mismatch, reported by pi-developer-1 on 2026-12-30 as three
 * separate symptoms of one collision.
 */
export function newEnvelopeId(nowMs = Date.now(), pid = process.pid, rand = Math.random): string {
	const tail = Math.floor(rand() * 0x1000000).toString(16).padStart(6, "0");
	return `msg-${nowMs}-${pid}-${tail}`;
}

/** A field is a usable string: non-empty after trim. */
function str(v: unknown): string | undefined {
	return typeof v === "string" && v.trim() !== "" ? v : undefined;
}

/** Metadata for one attachment file (R14): listed in the header, the file
 *  itself lives at attachments/<msg-id>/<name> in the recipient's exchange dir. */
export interface AttachmentMeta {
	name: string;
	bytes: number;
	sha256: string;
}

const MAX_ATTACHMENTS = 10;
const SAFE_NAME = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const HEX64 = /^[0-9a-f]{64}$/;

/**
 * Validate the OPTIONAL priority field: absent, or an integer 1..9.
 * Anything else is a violation (a string result), never a silent default — a
 * message that claims urgency is either well-formed or rejected.
 */
function parsePriority(raw: unknown): number | undefined | string {
	if (raw === undefined || raw === null) return undefined;
	if (typeof raw !== "number" || !Number.isInteger(raw)) return "priority must be an integer 1-9";
	if (raw < 1 || raw > 9) return "priority must be between 1 and 9";
	return raw;
}

/**
 * Validate the OPTIONAL attachments field (R14) — fail-closed: array of
 * well-formed entries, strictly ascending by name (sorted + unique), at
 * most MAX_ATTACHMENTS. Discriminated result: `undefined` = the field is
 * absent (or an empty array — no attachments); a `string` = the violation
 * reason; an array = the cleaned list.
 */
function parseAttachments(raw: unknown): AttachmentMeta[] | string | undefined {
	if (raw === undefined) return undefined;
	if (!Array.isArray(raw)) return "attachments must be an array";
	if (raw.length > MAX_ATTACHMENTS) return `too many attachments (max ${MAX_ATTACHMENTS})`;
	let previous = "";
	const list: AttachmentMeta[] = [];
	for (const entry of raw) {
		if (typeof entry !== "object" || entry === null) return "attachment entries must be objects";
		const e = entry as { name?: unknown; bytes?: unknown; sha256?: unknown };
		const name = str(e.name);
		if (!name || !SAFE_NAME.test(name) || name.length > 255) {
			return `unsafe attachment name: ${JSON.stringify(e.name ?? null)} (expected [A-Za-z0-9][A-Za-z0-9._-]*, no separators, no leading dot)`;
		}
		if (previous !== "" && name <= previous) return "attachments must be sorted strictly ascending by name (unique)";
		previous = name;
		if (typeof e.bytes !== "number" || !Number.isInteger(e.bytes) || e.bytes <= 0) {
			return `attachment "${name}": bytes must be a positive integer`;
		}
		if (typeof e.sha256 !== "string" || !HEX64.test(e.sha256)) {
			return `attachment "${name}": sha256 must be 64 lowercase hex chars`;
		}
		list.push({ name, bytes: e.bytes, sha256: e.sha256 });
	}
	return list.length > 0 ? list : undefined;
}

/**
 * Parse one raw file content as an envelope — fail-closed: `undefined`
 * on ANY violation (not JSON, missing/empty fields, unknown type,
 * negative attempts, reply without correlation_id). The error reason is
 * reported via the optional callback for the failed/ ledger note.
 */
export function parseEnvelope(
	raw: string,
	onError?: (reason: string) => void,
): Envelope | undefined {
	const bad = (reason: string): undefined => {
		onError?.(reason);
		return undefined;
	};
	let doc: unknown;
	try {
		doc = JSON.parse(raw);
	} catch (e) {
		return bad(`not JSON: ${e instanceof Error ? e.message : String(e)}`);
	}
	if (typeof doc !== "object" || doc === null || Array.isArray(doc)) {
		return bad("envelope must be a JSON object");
	}
	const d = doc as Record<string, unknown>;
	// protocol identity (0.1.0+ envelopes): fail-closed when present — a
	// foreign protocol name or a malformed version is not a fleet envelope.
	// Absent = legacy (0.2–0.4) envelope: accepted (the transition rule).
	if (d.protocol !== undefined || d.version !== undefined) {
		if (d.protocol !== ENVELOPE_PROTOCOL) return bad(`protocol must be "${ENVELOPE_PROTOCOL}", got ${JSON.stringify(d.protocol)}`);
		if (typeof d.version !== "string" || !/^\d+\.\d+\.\d+$/.test(d.version)) return bad(`version must be semver, got ${JSON.stringify(d.version)}`);
	}
	const id = str(d.id);
	if (!id) return bad("missing or empty id");
	const from = str(d.from);
	if (!from) return bad("missing or empty from");
	const to = str(d.to);
	if (!to) return bad("missing or empty to");
	const session = str(d.session_id);
	if (!session) return bad("missing or empty session_id (the sender's pi session id — required for distributed traces)");
	const type = str(d.type) as EnvelopeType | undefined;
	if (!type || !ENVELOPE_TYPES.includes(type)) {
		return bad(`type must be one of ${ENVELOPE_TYPES.join("|")}, got ${JSON.stringify(d.type)}`);
	}
	const correlation: string | null = d.correlation_id === null || d.correlation_id === undefined ? null : str(d.correlation_id) ?? null;
	if (d.correlation_id !== null && d.correlation_id !== undefined && correlation === null) {
		return bad("correlation_id present but not a usable string");
	}
	if (correlation === null && type !== "request") {
		return bad(`${type} requires a correlation_id`);
	}
	if (correlation !== null && type === "request") {
		return bad("a request carries no correlation_id (replies echo it)");
	}
	const created = str(d.created);
	if (!created) return bad("missing or empty created");
	if (Number.isNaN(Date.parse(created))) return bad(`created is not an ISO timestamp: ${JSON.stringify(d.created)}`);
	const body = typeof d.body === "string" ? d.body : undefined;
	if (body === undefined || body.trim() === "") return bad("missing or empty body");
	const attemptsRaw = d.attempts ?? 0;
	const attempts = typeof attemptsRaw === "number" && Number.isInteger(attemptsRaw) && attemptsRaw >= 0 ? attemptsRaw : undefined;
	if (attempts === undefined) return bad("attempts must be a non-negative integer");
	const priority = parsePriority(d.priority);
	if (typeof priority === "string") return bad(priority);
	const parsedAttachments = parseAttachments(d.attachments);
	if (typeof parsedAttachments === "string") return bad(parsedAttachments);
	const attachments = parsedAttachments;
	return {
		id, from, to, session_id: session, type, correlation_id: correlation, created, body, attempts,
		...(attachments !== undefined ? { attachments } : {}),
		...(priority !== undefined ? { priority } : {}),
		...(d.protocol !== undefined ? { protocol: d.protocol as string, version: d.version as string } : {}),
	};
}

/** Build a reply (or error) envelope answering a request. */
export function buildReply(
	request: Envelope,
	from: string,
	body: string,
	type: EnvelopeType = "reply",
	nowMs = Date.now(),
	pid = process.pid,
	sessionId = "",
	attachments?: AttachmentMeta[],
): Envelope {
	const reply: Envelope = {
		id: newEnvelopeId(nowMs, pid),
		from,
		to: request.from,
		session_id: sessionId,
		type,
		correlation_id: request.id,
		created: new Date(nowMs).toISOString(),
		body,
		attempts: 0,
		...(attachments !== undefined && attachments.length > 0 ? { attachments } : {}),
		protocol: ENVELOPE_PROTOCOL,
		version: ENVELOPE_VERSION,
	};
	return reply;
}

/** Serialize an envelope for the wire (single JSON line). */
export function serializeEnvelope(e: Envelope): string {
	return JSON.stringify(e);
}

/** Extract readable text from a pi message content field (string or array of typed blocks). */
export function contentText(content: unknown): string | undefined {
	if (typeof content === "string") return content || undefined;
	if (Array.isArray(content)) {
		const texts = content
			.filter((b): b is { type: "text"; text: string } =>
				typeof b === "object" && b !== null && (b as { type?: unknown }).type === "text" && typeof (b as { text?: unknown }).text === "string")
			.map((b) => (b as { text: string }).text);
		return texts.length ? texts.join("\n") : undefined;
	}
	return undefined;
}
