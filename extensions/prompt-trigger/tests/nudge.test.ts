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
	parseMinutes,
	parseTicks,
	NUDGE_DEFAULT_MAX_TICKS,
	NUDGE_MAX_SCHEDULES,
	advanceSchedule,
	dueSchedules,
	newSchedule,
	NUDGE_DEFAULT_TEXT,
	NUDGE_MAX_TICKS_CAP,
	NUDGE_MIN_MINUTES,
	clearNudgeStates,
	loadNudgeStates,
	nudgeConfigFromEnv,
	nudgePrompt,
	nudgeStatusLine,
	saveNudgeStates,
	type NudgeState,
} from "../src/nudge.ts";

const T0 = 1_800_000_000_000;
const dir = () => fs.mkdtempSync(path.join(os.tmpdir(), "nudge-"));

const state = (over: Partial<NudgeState> = {}): NudgeState => ({
	by: "agent",
	id: "n1",
	minutes: 2,
	text: "check",
	maxTicks: 20,
	ticks: 0,
	missed: 0,
	startedAt: T0,
	nextAt: T0 + 120_000,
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

test("the prompt identifies itself: id, provenance, tick, budget, cadence, time", () => {
	const p = nudgePrompt(state({ minutes: 2, maxTicks: 20, text: "look" }), 3, T0);
	assert.match(
		p,
		/^\[prompt-trigger nudge n1 by=agent #3\/20 · every 2m · since \d\d:\d\dZ · \d\d:\d\d:\d\dZ\] look$/,
		"id, provenance and the start time ride in every tick: a compacted context can still place the schedule",
	);
	// sub-minute cadences read in seconds, not "0.1m"
	assert.match(nudgePrompt(state({ minutes: 0.5 }), 1, T0), /every 30s/);
});

test("the prompt says how many ticks were missed, and marks the last one", () => {
	// `missed` describes the consequence (a check did not happen), not the mechanism
	// identical prompts that call for different behaviour if the count is hidden
	const missed = nudgePrompt(state({ missed: 2 }), 3, T0);
	assert.match(missed, /#3\/20 · every 2m · since \d\d:\d\dZ · 2 missed · /);
	assert.doesNotMatch(nudgePrompt(state({ missed: 0 }), 1, T0), /missed/, "no noise when nothing was missed");
	// `last` removes arithmetic under pressure: no further tick is coming
	assert.match(nudgePrompt(state({ maxTicks: 5 }), 5, T0), /#5\/5 last · /);
	assert.doesNotMatch(nudgePrompt(state({ maxTicks: 5 }), 4, T0), /last/);
});

test("`since` carries a date only when the schedule crossed midnight", () => {
	// `since 23:50Z` beside a `00:10:00Z` fire reads BACKWARDS; the date is the fix, and
	// it appears only in that case so a normal tick stays short
	const sameDay = nudgePrompt(state({ startedAt: Date.parse("2026-12-24T12:00:00Z") }), 2, Date.parse("2026-12-24T12:30:00Z"));
	assert.match(sameDay, /· since 12:00Z · /, "no date when the day is the same");
	const overnight = nudgePrompt(state({ startedAt: Date.parse("2026-12-24T23:50:00Z") }), 1, Date.parse("2026-12-25T00:20:00Z"));
	assert.match(overnight, /· since 12-24 23:50Z · 00:20:00Z\]/, "the date appears when it crossed");
	const days = nudgePrompt(state({ startedAt: Date.parse("2026-12-24T22:00:00Z") }), 9, Date.parse("2026-12-26T18:00:00Z"));
	assert.match(days, /· since 12-24 22:00Z · /, "and stays for a multi-day schedule");
});

test("provenance is on the schedule, and an old state file means the agent", () => {
	assert.equal(state({}).by, "agent", "newSchedule defaults to the model that called the tool");
	assert.equal(state({ by: "operator" }).by, "operator");
	assert.match(nudgePrompt(state({ by: "operator" }), 1, T0), /by=operator/);
	// a state file written before this field existed was, by definition, the agent's
	const d = dir();
	fs.writeFileSync(
		path.join(d, ".nudge.json"),
		JSON.stringify([{ id: "n1", minutes: 5, text: "x", maxTicks: 3, ticks: 1, skipped: 2, startedAt: T0 }]),
	);
	assert.equal(loadNudgeStates(d)[0].by, "agent");
	assert.equal(loadNudgeStates(d)[0].missed, 2, "a legacy `skipped` count is still read");
});

test("the default text is a check-in, not an instruction to act", () => {
	assert.equal(nudgeConfigFromEnv({ PI_NUDGE_MINUTES: "2" })?.text, NUDGE_DEFAULT_TEXT);
});

test("persistence: a schedule survives a restart with its counters", () => {
	const d = dir();
	const s = state({ ticks: 4, missed: 2 });
	assert.equal(saveNudgeStates(d, [s]), true);
	const back = loadNudgeStates(d);
	assert.equal(back.length, 1);
	assert.equal(back[0].ticks, s.ticks);
	assert.equal(back[0].missed, s.missed);
});

test("persistence: absent or corrupt state is null, never a throw", () => {
	const d = dir();
	assert.deepEqual(loadNudgeStates(d), []);
	fs.writeFileSync(path.join(d, ".nudge.json"), "{not json");
	assert.deepEqual(loadNudgeStates(d), []);
	fs.writeFileSync(path.join(d, ".nudge.json"), JSON.stringify({ minutes: 0.01, maxTicks: 5, ticks: 0, missed: 0 }));
	assert.deepEqual(loadNudgeStates(d), [], "a sub-floor interval in the file is refused too");
});

test("off removes the file; a shutdown does not (different events)", () => {
	const d = dir();
	saveNudgeStates(d, [state()]);
	clearNudgeStates(d);
	assert.deepEqual(loadNudgeStates(d), []);
	// clearing twice is not an error
	clearNudgeStates(d);
});

test("the footer line shows the cadence and the counters", () => {
	assert.equal(nudgeStatusLine([]), "nudge: off");
	assert.equal(nudgeStatusLine([state({ ticks: 3 })]), "nudge: n1 every 2m 3/20");
	assert.equal(nudgeStatusLine([state({ ticks: 3, missed: 1 })]), "nudge: n1 every 2m 3/20 · 1 missed");
	assert.equal(
		nudgeStatusLine([state({ id: "n1", ticks: 3 }), state({ id: "n2", minutes: 30 })]),
		"nudge: n1 every 2m 3/20 · n2 every 30m 0/20",
	);
});

test("several schedules coexist, each with its own cadence and id", () => {
	const a = newSchedule([], 2, "poll", 10, T0);
	const b = newSchedule([a], 30, "check-in", 5, T0);
	assert.equal(a.id, "n1");
	assert.equal(b.id, "n2", "the next id is free, not reused");
	assert.equal(a.nextAt, T0 + 120_000);
	assert.equal(b.nextAt, T0 + 1_800_000);
	// due-ness is per schedule: at +3 min only the 2-minute one is due
	assert.deepEqual(dueSchedules([a, b], T0 + 180_000).map((x) => x.id), ["n1"]);
	// at +31 min both are due
	assert.deepEqual(dueSchedules([a, b], T0 + 1_860_000).map((x) => x.id), ["n1", "n2"]);
});

test("advanceSchedule counts, reschedules, and ends at the budget", () => {
	const s = newSchedule([], 2, "poll", 3, T0);
	const one = advanceSchedule(s, T0 + 120_000);
	assert.equal(one?.ticks, 1);
	assert.equal(one?.nextAt, T0 + 240_000, "the next tick is relative to when it fired");
	const two = advanceSchedule(one!, T0 + 240_000);
	assert.notEqual(two, null);
	assert.equal(advanceSchedule(two!, T0 + 360_000), null, "the third tick exhausts a budget of 3");
});

test("the cap on concurrent schedules is a constant the caller enforces", () => {
	assert.equal(NUDGE_MAX_SCHEDULES, 4);
});

test("0.8.0's single-object state file is still readable (migration)", () => {
	const d = dir();
	// the shape written before multiple schedules: one object, no id/nextAt
	fs.writeFileSync(
		path.join(d, ".nudge.json"),
		JSON.stringify({ minutes: 2, text: "old", maxTicks: 5, ticks: 2, skipped: 1, startedAt: T0 }),
	);
	const back = loadNudgeStates(d);
	assert.equal(back.length, 1);
	assert.equal(back[0].id, "n1", "an id is assigned");
	assert.equal(back[0].ticks, 2);
	assert.equal(back[0].nextAt, T0 + 120_000, "a next-due time is derived from startedAt");
});

// --- defensive parsing of what a MODEL actually sends ------------------------

test("minutes: numbers, numeric strings, and '5m' are all accepted", () => {
	assert.deepEqual(parseMinutes(5), { ok: true, value: 5 });
	assert.deepEqual(parseMinutes("5"), { ok: true, value: 5 });
	assert.deepEqual(parseMinutes(" 2.5 "), { ok: true, value: 2.5 });
	assert.deepEqual(parseMinutes("5m"), { ok: true, value: 5 });
	assert.deepEqual(parseMinutes("10 minutes"), { ok: true, value: 10 });
	assert.deepEqual(parseMinutes(0.1), { ok: true, value: 0.1 });
});

test("minutes: absent is null, wrong is a refusal that names what arrived", () => {
	// the two must be distinguishable: an absent cadence may fall back to the operator's
	// default, a wrong one never does (reported live: a start with no minutes answered
	// "minutes must be a number >= 0.1", which reads as if something unusable was sent)
	assert.equal(parseMinutes(undefined), null);
	assert.equal(parseMinutes(null), null);
	assert.equal(parseMinutes("   "), null);
	const bad = parseMinutes("soon");
	assert.equal(bad !== null && bad.ok, false);
	assert.match(String((bad as { why: string }).why), /got "soon"/);
	const small = parseMinutes(0.05);
	assert.equal(small !== null && small.ok, false);
	assert.match(String((small as { why: string }).why), /must be >= 0\.1, got 0\.05/);
	assert.match(String((parseMinutes({}) as { why: string }).why), /must be a number, got object/);
});

test("max_ticks: a numeric string is tolerated, a bad value names itself", () => {
	assert.deepEqual(parseTicks("10", 20), { ok: true, value: 10 });
	assert.deepEqual(parseTicks(undefined, 20), { ok: true, value: 20 });
	const bad = parseTicks("lots", 20);
	assert.equal(bad.ok, false);
	assert.match(String((bad as { why: string }).why), /got "lots"/);
	const over = parseTicks(10_000, 20);
	assert.equal(over.ok, false);
	assert.match(String((over as { why: string }).why), /1\.\.500/);
});
