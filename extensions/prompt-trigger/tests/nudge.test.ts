/**
 * nudge.test.ts — the scheduler's pure logic (docs/nudge.md, SPECS R17).
 *
 * The interesting cases are the ones that were wrong in the proposal or would be
 * wrong if a knob came back: off by default, a floor that refuses rather than clamps,
 * a cap that cannot be exceeded, persistence that survives a restart, and a prompt
 * that identifies itself so a model can tell a nudge from an order.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import {
	NUDGE_DEFAULT_MAX_TICKS,
	NUDGE_DEFAULT_TEXT,
	NUDGE_MAX_TICKS_CAP,
	NUDGE_MIN_MINUTES,
	clearNudgeState,
	loadNudgeState,
	nudgeConfigFromEnv,
	nudgePrompt,
	nudgeStatusLine,
	saveNudgeState,
	type NudgeState,
} from "../src/nudge.ts";

const T0 = 1_800_000_000_000;
const dir = () => fs.mkdtempSync(path.join(os.tmpdir(), "nudge-"));

const state = (over: Partial<NudgeState> = {}): NudgeState => ({
	minutes: 2,
	text: "check",
	maxTicks: 20,
	ticks: 0,
	skipped: 0,
	startedAt: T0,
	...over,
});

test("OFF by default: an unset interval costs nothing", () => {
	assert.equal(nudgeConfigFromEnv({}), null);
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "" }), null);
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "  " }), null);
});

test("the floor REFUSES rather than clamping", () => {
	// a silent clamp would hide a misconfiguration; the doc says refuse
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "0.05" }), null);
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "0" }), null);
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "-2" }), null);
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "abc" }), null);
	assert.notEqual(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: String(NUDGE_MIN_MINUTES) }), null);
});

test("the tick cap is bounded by the hard cap", () => {
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "2" })?.maxTicks, NUDGE_DEFAULT_MAX_TICKS);
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "2", PI_NUDGE_MAX_TICKS: "9999" })?.maxTicks, NUDGE_MAX_TICKS_CAP);
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "2", PI_NUDGE_MAX_TICKS: "0" }), null);
});

test("the tool can be enabled WITHOUT a default cadence (independent decisions)", () => {
	const cfg = nudgeConfigFromEnv({ PI_NUDGE_TOOL: "1" });
	assert.notEqual(cfg, null, "the capability alone must be reachable");
	assert.equal(cfg?.minutes, null, "no default schedule is imposed");
	assert.equal(cfg?.toolEnabled, true);
	// and a cadence alone does not enable the tool
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "2" })?.toolEnabled, false);
});

test("the tool is off unless explicitly enabled", () => {
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "2" })?.toolEnabled, false);
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "2", PI_NUDGE_TOOL: "1" })?.toolEnabled, true);
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "2", PI_NUDGE_TOOL: "true" })?.toolEnabled, false);
});

test("the prompt identifies itself: tick, budget, cadence, time", () => {
	const p = nudgePrompt(state({ minutes: 2, maxTicks: 20, text: "look" }), 3, T0);
	assert.match(p, /^\[prompt-trigger nudge #3\/20 · every 2m · \d\d:\d\d:\d\dZ\] look$/);
	// sub-minute cadences read in seconds, not "0.1m"
	assert.match(nudgePrompt(state({ minutes: 0.5 }), 1, T0), /every 30s/);
});

test("the default text is a check-in, not an instruction to act", () => {
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "2" })?.text, NUDGE_DEFAULT_TEXT);
});

test("persistence: a schedule survives a restart with its counters", () => {
	const d = dir();
	const s = state({ ticks: 4, skipped: 2 });
	assert.equal(saveNudgeState(d, s), true);
	const back = loadNudgeState(d);
	assert.deepEqual(back, s);
});

test("persistence: absent or corrupt state is null, never a throw", () => {
	const d = dir();
	assert.equal(loadNudgeState(d), null);
	fs.writeFileSync(path.join(d, ".nudge.json"), "{not json");
	assert.equal(loadNudgeState(d), null);
	fs.writeFileSync(path.join(d, ".nudge.json"), JSON.stringify({ minutes: 0.01, maxTicks: 5, ticks: 0, skipped: 0 }));
	assert.equal(loadNudgeState(d), null, "a sub-floor interval in the file is refused too");
});

test("off removes the file; a shutdown does not (different events)", () => {
	const d = dir();
	saveNudgeState(d, state());
	clearNudgeState(d);
	assert.equal(loadNudgeState(d), null);
	// clearing twice is not an error
	clearNudgeState(d);
});

test("the footer line shows the cadence and the counters", () => {
	assert.equal(nudgeStatusLine(null, false), "nudge: off");
	assert.equal(nudgeStatusLine(state({ ticks: 3 }), true), "nudge: every 2m 3/20");
	assert.equal(nudgeStatusLine(state({ ticks: 3, skipped: 1 }), true), "nudge: every 2m 3/20 · 1 skipped");
	assert.equal(nudgeStatusLine(state({ ticks: 3 }), false), "nudge: off (3/20 fired, 0 skipped)");
});
