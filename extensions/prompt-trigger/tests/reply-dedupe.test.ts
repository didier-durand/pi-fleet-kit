/**
 * reply-dedupe.test.ts — "one request, one reply", fail-open.
 *
 * The cases below are the edge cases in docs/duplicate-replies.md. The ones
 * marked LIVENESS are the point of the design: they fail if someone later
 * "hardens" dedupe by tightening it, which would trade a duplicate (one wasted
 * turn) for a suppressed reply (a broken dialog).
 *
 * `now` is injected everywhere — no sleeps, no wall clock, no flakiness.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import {
	DEFAULT_DEDUPE_WINDOW_MS,
	dedupeWindowMs,
	markReplySent,
	pruneMarkers,
	shouldSuppressReply,
} from "../src/reply-dedupe.ts";

const WINDOW = 120_000;
const T0 = 1_800_000_000_000;

/** Two agent dirs side by side, the fleet layout: exchanges/<self> and exchanges/<peer>. */
function fixture() {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "pt-dedupe-"));
	const self = path.join(root, "self");
	const sender = path.join(root, "peer");
	for (const d of [self, sender]) for (const sub of ["inbox", "processed", "pending"]) fs.mkdirSync(path.join(d, sub), { recursive: true });
	return { root, self, sender };
}

function writeReplyEnvelope(sender: string, sub: string, id: string, correlation: string, createdMs: number) {
	fs.writeFileSync(
		path.join(sender, sub, `${id}.json`),
		JSON.stringify({
			id,
			from: "peer",
			to: "self",
			type: "reply",
			correlation_id: correlation,
			created: new Date(createdMs).toISOString(),
			body: "SKILLS: x",
			attempts: 0,
		}),
	);
}

const REQ = { id: "msg-req-1", from: "peer" };

test("first reply is never suppressed", () => {
	const { self, sender } = fixture();
	assert.equal(shouldSuppressReply(self, sender, REQ, "reply", T0, WINDOW), false);
});

test("a marker inside the window suppresses the second reply", () => {
	const { self, sender } = fixture();
	markReplySent(self, REQ, "msg-reply-1", T0);
	assert.equal(shouldSuppressReply(self, sender, REQ, "reply", T0 + 2_000, WINDOW), true);
});

test("LIVENESS: a marker older than the window does not suppress", () => {
	const { self, sender } = fixture();
	markReplySent(self, REQ, "msg-reply-1", T0);
	assert.equal(shouldSuppressReply(self, sender, REQ, "reply", T0 + WINDOW + 1, WINDOW), false);
});

test("LIVENESS: a failed send leaves no marker, so the retry sends", () => {
	const { self, sender } = fixture();
	// the send failed: writeReply never reached markReplySent
	assert.equal(shouldSuppressReply(self, sender, REQ, "reply", T0 + 1_000, WINDOW), false);
});

test("LIVENESS: an empty correlation disables dedupe", () => {
	const { self, sender } = fixture();
	markReplySent(self, { id: "" }, "msg-reply-1", T0);
	assert.equal(shouldSuppressReply(self, sender, { id: "", from: "peer" }, "reply", T0 + 1_000, WINDOW), false);
});

test("LIVENESS: errors are never suppressed", () => {
	const { self, sender } = fixture();
	markReplySent(self, REQ, "msg-reply-1", T0);
	assert.equal(shouldSuppressReply(self, sender, REQ, "error", T0 + 1_000, WINDOW), false);
});

test("a zero window disables dedupe (documented escape hatch)", () => {
	const { self, sender } = fixture();
	markReplySent(self, REQ, "msg-reply-1", T0);
	assert.equal(shouldSuppressReply(self, sender, REQ, "reply", T0 + 1, 0), false);
});

test("the reply still queued in the sender's inbox counts as evidence", () => {
	const { self, sender } = fixture();
	writeReplyEnvelope(sender, "inbox", "msg-reply-1", REQ.id, T0);
	assert.equal(shouldSuppressReply(self, sender, REQ, "reply", T0 + 2_000, WINDOW), true);
});

test("the reply already handled by the sender counts as evidence", () => {
	const { self, sender } = fixture();
	writeReplyEnvelope(sender, "processed", "msg-reply-1", REQ.id, T0);
	assert.equal(shouldSuppressReply(self, sender, REQ, "reply", T0 + 2_000, WINDOW), true);
});

test("LIVENESS: evidence older than the window does not suppress", () => {
	const { self, sender } = fixture();
	writeReplyEnvelope(sender, "processed", "msg-reply-1", REQ.id, T0);
	assert.equal(shouldSuppressReply(self, sender, REQ, "reply", T0 + WINDOW + 1, WINDOW), false);
});

test("LIVENESS: a reply for a DIFFERENT request never suppresses (correlation is the request id)", () => {
	const { self, sender } = fixture();
	writeReplyEnvelope(sender, "processed", "msg-reply-1", "msg-other-request", T0);
	assert.equal(shouldSuppressReply(self, sender, REQ, "reply", T0 + 2_000, WINDOW), false);
});

test("a request envelope is not evidence of a reply", () => {
	const { self, sender } = fixture();
	fs.writeFileSync(
		path.join(sender, "processed", "msg-req-1.json"),
		JSON.stringify({ id: REQ.id, type: "request", correlation_id: undefined, created: new Date(T0).toISOString() }),
	);
	assert.equal(shouldSuppressReply(self, sender, REQ, "reply", T0 + 2_000, WINDOW), false);
});

test("FAIL-OPEN: an unreadable/corrupt envelope does not throw and does not suppress", () => {
	const { self, sender } = fixture();
	fs.writeFileSync(path.join(sender, "processed", "broken.json"), "{not json");
	assert.equal(shouldSuppressReply(self, sender, REQ, "reply", T0 + 1_000, WINDOW), false);
});

test("FAIL-OPEN: a missing sender dir does not throw", () => {
	const { self, root } = fixture();
	assert.equal(shouldSuppressReply(self, path.join(root, "nope"), REQ, "reply", T0, WINDOW), false);
});

test("markReplySent is idempotent and records the newest send", () => {
	const { self } = fixture();
	assert.equal(markReplySent(self, REQ, "msg-reply-1", T0), true);
	assert.equal(markReplySent(self, REQ, "msg-reply-2", T0 + 5_000), true);
	const raw = fs.readFileSync(path.join(self, ".replied", REQ.id), "utf8");
	assert.match(raw, new RegExp(`^${T0 + 5_000}`));
	assert.match(raw, /msg-reply-2/);
});

test("LIVENESS: pruneMarkers never removes a marker younger than the window", () => {
	const { self } = fixture();
	for (let i = 0; i < 6; i++) markReplySent(self, { id: `msg-req-${i}` }, `msg-reply-${i}`, T0 - i * 1_000);
	const removedYoung = pruneMarkers(self, T0, WINDOW, 0);
	assert.equal(removedYoung, 0, "all markers are younger than the window");
	// old enough markers are fair game
	const removedOld = pruneMarkers(self, T0 + WINDOW + 1, WINDOW, 0);
	assert.equal(removedOld, 6);
});

test("env: the window falls back to the default unless it is a sane number", () => {
	assert.equal(dedupeWindowMs({}), DEFAULT_DEDUPE_WINDOW_MS);
	assert.equal(dedupeWindowMs({ PI_REPLY_DEDUPE_WINDOW: "abc" }), DEFAULT_DEDUPE_WINDOW_MS);
	assert.equal(dedupeWindowMs({ PI_REPLY_DEDUPE_WINDOW: "-5" }), DEFAULT_DEDUPE_WINDOW_MS);
	assert.equal(dedupeWindowMs({ PI_REPLY_DEDUPE_WINDOW: "30" }), 30);
	assert.equal(dedupeWindowMs({ PI_REPLY_DEDUPE_WINDOW: "0" }), 0);
});
