/** Marker lifecycle + windowed stats tests (run with node --test, type-stripped). */
import assert from "node:assert/strict";
import { test } from "node:test";
import { mkdtempSync, mkdirSync, writeFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
	defaultSessionsDir,
	listSessionFiles,
	markReset,
	markStart,
	markStop,
	markerPath,
	readMarker,
	statsForMarker,
	runMarkCommand,
	defaultMarkIo as _defaultMarkIo,
} from "../../src/marker.ts";

// TRACE: the real default io must never run inside tests — fail loudly with the stack
import { runMarkCommand as _run } from "../../src/marker.ts";

const iso = (offsetMs: number, base = new Date("2026-12-10T00:00:00Z")): string =>
	new Date(base.getTime() + offsetMs).toISOString();

/** A fake sessions directory: one subdir (pi's layout) with two rotated files. */
function fakeSessions(entries: Array<{ file: string; lines: string[] }>): string {
	const dir = mkdtempSync(join(tmpdir(), "piobs-marker-"));
	const sub = join(dir, "--workspace--");
	mkdirSync(sub);
	for (const { file, lines } of entries) writeFileSync(join(sub, file), lines.join("\n") + "\n");
	return dir;
}

const line = (ts: string, tokens: number): string =>
	JSON.stringify({ type: "message", id: "e" + ts, timestamp: ts, message: { role: "assistant", provider: "p", model: "m", usage: { input: tokens, output: 0, cacheRead: 0, cacheWrite: 0, reasoning: 0, totalTokens: tokens, cost: { total: tokens / 1000 } } } });

/** Point markerPath/session dir at a temp sandbox for the duration of fn. */
async function withSandbox<T>(sessions: string | null, fn: () => T | Promise<T>): Promise<T> {
	const orig = process.env.HOME;
	const home = mkdtempSync(join(tmpdir(), "piobs-home-"));
	process.env.HOME = home;
	try {
		// session dir override is not configurable in marker.ts yet: emulate by
		// creating the default sessions dir with the fake content
		if (sessions) mkdirSync(join(home, ".pi", "agent", "sessions", "--workspace--"), { recursive: true });
		if (sessions) writeFileSync(join(home, ".pi", "agent", "sessions", "--workspace--", "s.jsonl"), sessions);
		return await fn(); // await INSIDE the try — the sandbox must outlive the async body
	} finally {
		process.env.HOME = orig;
	}
}

const entry = (ts: string, tokens: number): string => line(ts, tokens);

test("marker lifecycle: start refuses a second open window", () => {
	withSandbox(null, () => {
		markStart("first", { now: iso(0) });
		assert.throws(() => markStart("second", { now: iso(0) }), /already open/);
		markStop({ now: iso(1) });
		assert.throws(() => markStart("third", { now: iso(2) }), /already stopped/); // stop freezes; reset re-zeros
		assert.ok(markReset());
		assert.ok(!readMarker());
		markStart("after-reset", { now: iso(3) }); // a fresh zero point
		assert.equal(readMarker()?.label, "after-reset");
	});
});

test("statsForMarker counts only entries inside the window, across rotated files", () => {
	withSandbox(null, () => {
		// two rotated session files (a container recreation mid-window)
		const dir = defaultSessionsDir();
		const sub = join(dir, "--workspace--");
		mkdirSync(sub, { recursive: true });
		writeFileSync(join(sub, "before.jsonl"), [entry(iso(-10_000), 100)].join("\n"));
		writeFileSync(join(sub, "after.jsonl"), [entry(iso(0), 200), entry(iso(5_000), 300)].join("\n"));
		markStart(undefined, { now: iso(0) });
		writeFileSync(join(sub, "after.jsonl"), [entry(iso(0), 200), entry(iso(5_000), 300)].join("\n"));
		const m = readMarker()!;
		const stats = statsForMarker(m, dir);
		assert.equal(stats.assistantMessages, 2); // entries AFTER startedAt only
		assert.equal(stats.usage.input, 200 + 300);
	});
});

test("mark stop freezes the window; entries after stop are excluded", () => {
	withSandbox(null, () => {
		const dir = defaultSessionsDir();
		const sub = join(dir, "--workspace--");
		mkdirSync(sub, { recursive: true });
		markStart(undefined, { now: iso(0) });
		markStop({ now: iso(2_000) });
		writeFileSync(join(sub, "s.jsonl"), [entry(iso(-5_000), 100), entry(iso(1_000), 400), entry(iso(10_000), 500)].join("\n"));
		const stats = statsForMarker(readMarker()!, dir);
		assert.equal(stats.usage.input, 400); // only the in-window entry counts
	});
});

test("listSessionFiles sorts newest-first", () => {
	withSandbox(null, () => {
		const dir = defaultSessionsDir();
		const sub = join(dir, "--workspace--");
		mkdirSync(sub, { recursive: true });
		for (const n of ["b.jsonl", "a.jsonl"]) writeFileSync(join(sub, n), "");
		const files = listSessionFiles(dir);
		assert.ok(files[0].endsWith("b.jsonl"), "newest (name-sorted desc) first");
	});
});

test("reset removes the marker file", () => {
	withSandbox(null, () => {
		markStart();
		assert.ok(existsSync(markerPath()));
		markReset();
		assert.ok(!existsSync(markerPath()));
	});
});


// ---- runMarkCommand verb coverage (injectable IO) ----
import type { MarkIo } from "../../src/marker.ts";

function fakeIo(): MarkIo & { out: string[]; err: string[] } {
	const out: string[] = [];
	const err: string[] = [];
	return {
		out, err,
		stdout: (l) => out.push(l),
		stderr: (l) => err.push(l),
		exit: (code) => { const e = new Error("exit " + code + ": " + err.join(" ")); (e as Error & { stackTrace?: string }).stackTrace = new Error().stack; throw e; },
	};
}

test("mark verbs: start/stop/stats/report lifecycle through the CLI layer", async () => {
	await withSandbox(null, async () => {
		const io = fakeIo();
		await runMarkCommand(["start", "--label", "pr-3"], io);
		console.error("DIAG markerPath:", markerPath(), "exists:", existsSync(markerPath()));
		assert.ok(io.out[0].includes("window open"), "start announces the zero point");
		// stats inside the window (empty session dir → zeroed stats block)
		const io2 = fakeIo();
		await runMarkCommand(["stats"], io2);
		assert.ok(io2.out.some((l) => l.includes("messages:")), "stats block present");
		const io3 = fakeIo();
		await runMarkCommand(["stop"], io3);
		assert.ok(io3.out[0].includes("window stopped"), "stop freezes the range");
		const io4 = fakeIo();
		await runMarkCommand(["show"], io4);
		assert.ok(io4.out[0].includes("stoppedAt"), "show prints the frozen window as JSON");
		const io5 = fakeIo();
		await runMarkCommand(["reset"], io5);
		assert.ok(io5.out[0].includes("back to zero"), "reset deletes the marker");
	});
});

test("mark verbs: refuse, warn and exit paths", async () => {
	await withSandbox(null, async () => {
		const io = fakeIo();
		await assert.rejects(() => runMarkCommand(["stats"], io), /no window/); // the exit path throws with the refusal message
		const io2 = fakeIo();
		await assert.rejects(() => runMarkCommand(["bogus"], io2), /usage: piobs mark/);
		const io3 = fakeIo();
		await runMarkCommand(["start"], io3);
		const io4 = fakeIo();
		await assert.rejects(() => runMarkCommand(["start"], io4), /already open/);
		const io5 = fakeIo();
		await runMarkCommand(["stop"], io5); // the stop after start is LEGAL
		assert.ok(io5.out[0].includes("window stopped"), "stop freezes the open window");
		const io6 = fakeIo();
		await assert.rejects(() => runMarkCommand(["stop"], io6), /already stopped/); // second stop refused
		const io7 = fakeIo();
		await runMarkCommand(["reset"], io7);
		await runMarkCommand(["show"], io6);
		assert.ok(io6.out.at(-1)!.includes("none"), "show reports absence after reset");
	});
});
