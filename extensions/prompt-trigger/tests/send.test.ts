/**
 * prompt-trigger — send.sh integration tests (R14 attachments): the
 * bash helper is driven end to end against real temp exchange dirs —
 * copy-before-commit, the header list, the caps, and orphan cleanup.
 * Node is required by send.sh itself, so the test process has it.
 */

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { afterEach, test } from "node:test";

const ROOT = path.resolve(import.meta.dirname, "..");

const dirs: string[] = [];
afterEach(() => {
	while (dirs.length > 0) fs.rmSync(dirs.pop() ?? ".", { recursive: true, force: true });
});

/** A minimal fleet: sender dir (with .sender identity) + recipient dir with an inbox. */
function makeFleet(): { sender: string; recipient: string } {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "sendsh-test-"));
	dirs.push(root);
	const sender = path.join(root, "pi-a");
	const recipient = path.join(root, "pi-b");
	fs.mkdirSync(path.join(sender, "inbox"), { recursive: true });
	fs.mkdirSync(path.join(recipient, "inbox"), { recursive: true });
	fs.writeFileSync(path.join(sender, ".sender"), JSON.stringify({ session_id: "sess-a-1" }));
	return { sender, recipient };
}

function run(args: string[], sender: string): { status: number; stdout: string; stderr: string } {
	try {
		const stdout = execFileSync("bash", [path.join(ROOT, "send.sh"), ...args], {
			env: { ...process.env, PI_TRIGGER_DIR: sender },
			encoding: "utf8",
			stdio: ["pipe", "pipe", "pipe"],
		});
		return { status: 0, stdout, stderr: "" };
	} catch (err) {
		const e = err as { status?: number; stdout?: string; stderr?: string };
		return { status: e.status ?? 1, stdout: e.stdout ?? "", stderr: e.stderr ?? "" };
	}
}

const sha256 = (file: string): string => createHash("sha256").update(fs.readFileSync(file)).digest("hex");

const envelopeOf = (recipient: string): Record<string, unknown> => {
	const sent = fs.readdirSync(path.join(recipient, "inbox")).filter((n) => !n.startsWith("."));
	assert.equal(sent.length, 1, "exactly one envelope");
	return JSON.parse(fs.readFileSync(path.join(recipient, "inbox", sent[0]), "utf8"));
};

const sentCount = (recipient: string): number =>
	fs.readdirSync(path.join(recipient, "inbox")).filter((n) => !n.startsWith(".")).length;

test("send.sh --attach: files are staged before the envelope; the header lists them", () => {
	const { sender, recipient } = makeFleet();
	const src1 = path.join(sender, "report.txt");
	fs.writeFileSync(src1, "the report");
	const src2 = path.join(sender, "data.json");
	fs.writeFileSync(src2, "{}");
	const r = run(["pi-b", src1, `--attach=${src1}`, `--attach=${src2}`], sender);
	assert.equal(r.status, 0, `stderr: ${r.stderr}`);

	const env = envelopeOf(recipient) as { id: string; attachments: { name: string; bytes: number; sha256: string }[] };
	const id = env.id;
	assert.deepEqual(env.attachments, [
		{ name: "data.json", bytes: 2, sha256: sha256(path.join(recipient, "attachments", id, "data.json")) },
		{ name: "report.txt", bytes: 10, sha256: sha256(path.join(recipient, "attachments", id, "report.txt")) },
	], "sorted by name; sizes and hashes of the STAGED copies");
	// the staged copies carry the source content, and the source is COPIED (not moved)
	assert.equal(fs.readFileSync(path.join(recipient, "attachments", id, "report.txt"), "utf8"), "the report");
	assert.equal(fs.readFileSync(path.join(sender, "report.txt"), "utf8"), "the report");
});

test("send.sh without --attach: no attachments field (0.3.x wire format preserved)", () => {
	const { sender, recipient } = makeFleet();
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "just text");
	const r = run(["pi-b", body], sender);
	assert.equal(r.status, 0, `stderr: ${r.stderr}`);
	assert.equal("attachments" in envelopeOf(recipient), false);
});

test("send.sh: too many attachments fails closed — no envelope, no staged dir", () => {
	const { sender, recipient } = makeFleet();
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "x");
	const args = ["pi-b", body];
	for (let i = 0; i < 11; i++) {
		const f = path.join(sender, `f${i}.txt`);
		fs.writeFileSync(f, "x");
		args.push(`--attach=${f}`);
	}
	const r = run(args, sender);
	assert.equal(r.status, 1);
	assert.match(r.stderr, /too many attachments/);
	assert.equal(sentCount(recipient), 0, "nothing sent");
	assert.equal(fs.existsSync(path.join(recipient, "attachments")), false, "nothing staged");
});

test("send.sh: an oversized total fails closed and cleans the staged dir", () => {
	const { sender, recipient } = makeFleet();
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "x");
	const big = path.join(sender, "big.bin");
	fs.writeFileSync(big, Buffer.alloc(21 * 1024 * 1024, 1)); // > 20 MiB cap
	const r = run(["pi-b", body, `--attach=${big}`], sender);
	assert.equal(r.status, 1);
	assert.match(r.stderr, /exceeds the 20 MiB cap/);
	assert.equal(sentCount(recipient), 0);
	const staged = fs.existsSync(path.join(recipient, "attachments")) ? fs.readdirSync(path.join(recipient, "attachments")) : [];
	assert.equal(staged.length, 0, "the staged dir was removed (an empty parent may remain)");
});

test("send.sh: a missing attachment source fails closed with nothing staged", () => {
	const { sender, recipient } = makeFleet();
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "x");
	const r = run(["pi-b", body, "--attach=/nonexistent/file.txt"], sender);
	assert.equal(r.status, 1);
	assert.match(r.stderr, /attachment not found/);
	assert.equal(sentCount(recipient), 0);
	const staged = fs.existsSync(path.join(recipient, "attachments")) ? fs.readdirSync(path.join(recipient, "attachments")) : [];
	assert.equal(staged.length, 0, "nothing staged");
});

test("send.sh: an unsafe attachment BASENAME fails closed", () => {
	const { sender, recipient } = makeFleet();
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "x");
	const unsafe = path.join(sender, ".hidden");
	fs.writeFileSync(unsafe, "x");
	const r = run(["pi-b", body, `--attach=${unsafe}`], sender);
	assert.equal(r.status, 1);
	assert.match(r.stderr, /unsafe attachment name/);
	assert.equal(sentCount(recipient), 0);
	const staged = fs.existsSync(path.join(recipient, "attachments")) ? fs.readdirSync(path.join(recipient, "attachments")) : [];
	assert.equal(staged.length, 0, "nothing staged");
});

test("send.sh: a safe basename under a subdirectory stages by basename", () => {
	const { sender, recipient } = makeFleet();
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "x");
	const sub = path.join(sender, "sub");
	fs.mkdirSync(sub);
	const nested = path.join(sub, "file.txt");
	fs.writeFileSync(nested, "content");
	const r = run(["pi-b", body, `--attach=${nested}`], sender);
	assert.equal(r.status, 0, `stderr: ${r.stderr}`);
	const env = envelopeOf(recipient) as { id: string };
	assert.ok(fs.existsSync(path.join(recipient, "attachments", env.id, "file.txt")), "staged by basename");
});

test("send.sh header: protocol + version first, type right after (schema 0.1.0)", () => {
	const { sender, recipient } = makeFleet();
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "ping");
	const r = run(["pi-b", body], sender);
	assert.equal(r.status, 0, `stderr: ${r.stderr}`);

	const env = envelopeOf(recipient) as { protocol: string; version: string; type: string };
	assert.equal(env.protocol, "pi-fleet-kit", "fixed protocol label");
	assert.equal(env.version, "0.1.0", "envelope schema version");
	assert.equal(env.type, "request");
	// the JSON preserves insertion order — the header shape is a wire contract
	const keys = Object.keys(envelopeOf(recipient));
	assert.deepEqual(keys.slice(0, 3), ["protocol", "version", "type"], `header order: ${keys.join(", ")}`);

	// parity: the shell helper and the TS module must emit the SAME protocol/version
	const script = fs.readFileSync(path.join(ROOT, "send.sh"), "utf8");
	assert.ok(script.includes('"pi-fleet-kit"') && script.includes('"0.1.0"'), "send.sh carries the identity");
});

// --- backpressure (traffic regulation) ---------------------------------------

/** Fill a recipient's live queue with n envelopes (inbox), so depth is known. */
function flood(recipient: string, n: number, dir = "inbox"): void {
	fs.mkdirSync(path.join(recipient, dir), { recursive: true });
	for (let i = 0; i < n; i++) fs.writeFileSync(path.join(recipient, dir, `msg-${i}.json`), "{}");
}

test("a request is refused while the recipient's queue is saturated, with a fixable message", () => {
	const { sender, recipient } = makeFleet();
	flood(recipient, 5);
	const r = run([path.basename(recipient), "-"], sender); // body from stdin, empty → usage; use a file
	void r;
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "hello");
	const res = (() => {
		try {
			execFileSync("bash", [path.join(ROOT, "send.sh"), path.basename(recipient), body], {
				env: { ...process.env, PI_TRIGGER_DIR: sender, PI_MAIL_QUEUE_LIMIT: "5" },
				encoding: "utf8", stdio: ["pipe", "pipe", "pipe"],
			});
			return { status: 0, stderr: "" };
		} catch (err) {
			const e = err as { status?: number; stderr?: string };
			return { status: e.status ?? 1, stderr: e.stderr ?? "" };
		}
	})();
	assert.equal(res.status, 3, "exit 3 is backpressure, distinct from usage (2) and failure (1)");
	assert.match(res.stderr, /REFUSED — pi-b has 5 queued message/);
	assert.match(res.stderr, /Replies and errors are never throttled/, "the message says what still passes");
	assert.equal(sentCount(recipient), 5, "nothing was written");
});

test("a REPLY is delivered at any depth: it closes work instead of adding it", () => {
	const { sender, recipient } = makeFleet();
	flood(recipient, 9);
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "here is the answer");
	const out = execFileSync(
		"bash",
		[path.join(ROOT, "send.sh"), path.basename(recipient), body, "--type=reply", "--correlation-id=msg-req-1"],
		{ env: { ...process.env, PI_TRIGGER_DIR: sender, PI_MAIL_QUEUE_LIMIT: "5" }, encoding: "utf8" },
	);
	assert.match(out, /^sent: /);
	assert.equal(sentCount(recipient), 10, "the reply landed above the limit");
});

test("the limit is configurable and 0 disables the gate", () => {
	const { sender, recipient } = makeFleet();
	flood(recipient, 20);
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "hi");
	const out = execFileSync("bash", [path.join(ROOT, "send.sh"), path.basename(recipient), body], {
		env: { ...process.env, PI_TRIGGER_DIR: sender, PI_MAIL_QUEUE_LIMIT: "0" },
		encoding: "utf8",
	});
	assert.match(out, /^sent: /, "0 means no throttle");
});

test("a malformed limit is a configuration error, not a silent default", () => {
	const { sender, recipient } = makeFleet();
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "hi");
	try {
		execFileSync("bash", [path.join(ROOT, "send.sh"), path.basename(recipient), body], {
			env: { ...process.env, PI_TRIGGER_DIR: sender, PI_MAIL_QUEUE_LIMIT: "abc" },
			encoding: "utf8", stdio: ["pipe", "pipe", "pipe"],
		});
		assert.fail("should have refused");
	} catch (err) {
		const e = err as { status?: number; stderr?: string };
		assert.equal(e.status, 2, "usage/config error");
		assert.match(e.stderr ?? "", /must be a non-negative integer/);
	}
});

test("--queue reports depth without sending, and names its own limits", () => {
	const { sender, recipient } = makeFleet();
	flood(recipient, 3);
	flood(recipient, 2, "working");
	const out = execFileSync("bash", [path.join(ROOT, "send.sh"), `--queue=${path.basename(recipient)}`], {
		env: { ...process.env, PI_TRIGGER_DIR: sender },
		encoding: "utf8",
	});
	assert.match(out, /pi-b: inbox=3 working=2 pending=0 total=5/);
	assert.match(out, /snapshot: counts move as the recipient claims/, "a count is a snapshot, and it says so");
	assert.equal(sentCount(recipient), 3, "--queue writes nothing");
});

// --- envelope ids: pid is per-container, so <ms>-<pid> was not unique ---------

test("the envelope id carries an entropy tail, and the file on disk uses it", () => {
	const { sender, recipient } = makeFleet();
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "hi");
	execFileSync("bash", [path.join(ROOT, "send.sh"), path.basename(recipient), body], {
		env: { ...process.env, PI_TRIGGER_DIR: sender },
		encoding: "utf8",
	});
	const files = fs.readdirSync(path.join(recipient, "inbox")).filter((n) => n.endsWith(".json"));
	assert.equal(files.length, 1);
	const env = JSON.parse(fs.readFileSync(path.join(recipient, "inbox", files[0]), "utf8"));
	// msg-<ms>-<pid>-<hex>: without the hex, two agents whose shells share a pid value
	// (every container's pids start at 1) collided inside the same millisecond and the
	// atomic mv silently replaced one envelope with the other.
	assert.match(String(env.id), /^msg-\d{10,}-\d+-[0-9a-f]{6,}$/, `id shape: ${env.id}`);
	assert.equal(files[0], `${env.id}.json`, "filename and header id agree");
});

test("a burst of sends from one shell produces one envelope each (no clobber)", () => {
	const { sender, recipient } = makeFleet();
	const body = path.join(sender, "body.txt");
	fs.writeFileSync(body, "burst");
	for (let i = 0; i < 5; i++) {
		execFileSync("bash", [path.join(ROOT, "send.sh"), path.basename(recipient), body], {
			env: { ...process.env, PI_TRIGGER_DIR: sender },
			encoding: "utf8",
		});
	}
	assert.equal(sentCount(recipient), 5, "five sends, five envelopes — none replaced");
});
