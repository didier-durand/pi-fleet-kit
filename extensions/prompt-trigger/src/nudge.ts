/**
 * nudge.ts — a self-triggered prompt on an interval (docs/nudge.md, SPECS R17).
 *
 * The idea comes from `pi-personal`'s standalone `interval-nudge` extension: a
 * `setInterval` OUTSIDE the agent loop injects a message when it fires, so the editor
 * stays live — a `sleep` in a bash call would occupy the turn for the whole interval.
 *
 * What changed when it moved into prompt-trigger, and why:
 *   - OFF unless PI_NUDGE_MINUTES is set (fleet-wide a default interval would fire in
 *     every session, including unrelated work);
 *   - delivered as `followUp`, never `steer` (steer is the fleet's priority lane, and
 *     a tick only fires when idle anyway — so there is no lane knob to get wrong);
 *   - the schedule is PERSISTED next to the mailbox state, because a session can be
 *     recreated at any time and a cadence that silently disappears is a trap;
 *   - no envelope, no correlation, no reply: a nudge is a prompt the agent sends
 *     itself, and it must never look like a mailbox request.
 *
 * Pure logic only — no Pi API, no timers, no clock of its own — so it can be tested
 * without a runtime, the same shape as reply-dedupe.ts.
 */
import * as fs from "node:fs";
import * as path from "node:path";

export const NUDGE_MIN_MINUTES = 0.1; // 6 s: below this it is a spin loop
export const NUDGE_MAX_TICKS_CAP = 500;
export const NUDGE_DEFAULT_MAX_TICKS = 20;
export const NUDGE_DEFAULT_TEXT =
	"Check-in: report anything that needs the operator's attention, then continue.";

export interface NudgeConfig {
	/** Default cadence. `null` means "no schedule" — the tool may still be enabled, so
	 *  an agent can schedule ITSELF without the operator imposing an interval. */
	minutes: number | null;
	text: string;
	maxTicks: number;
	toolEnabled: boolean;
}

/**
 * Parse a cadence the way a MODEL actually writes one.
 *
 * Reported live: `nudge(action="start", id="inc3-watch")` with no minutes produced "minutes must be a
 * number >= 0.1" — a sentence that describes neither what was missing nor what to send. Models also
 * send numbers as strings, and "5m" / "5 minutes" is a natural way to say five minutes.
 *
 * Returns `{ ok: true, value }`, `{ ok: false, why }` for a value that was sent but is unusable, or
 * `null` when the value was not sent at all — the caller decides whether a default exists, because
 * "absent" and "wrong" need different answers.
 */
export function parseMinutes(
	raw: unknown,
	min = NUDGE_MIN_MINUTES,
): { ok: true; value: number } | { ok: false; why: string } | null {
	if (raw === undefined || raw === null || (typeof raw === "string" && raw.trim() === "")) return null;
	let text: string;
	if (typeof raw === "number") text = String(raw);
	else if (typeof raw === "string") text = raw.trim().toLowerCase().replace(/\s*(minutes?|mins?|m)$/, "");
	else return { ok: false, why: `minutes must be a number, got ${typeof raw}` };
	const value = Number(text);
	if (!Number.isFinite(value)) return { ok: false, why: `minutes must be a number, got ${JSON.stringify(raw)}` };
	if (value < min) return { ok: false, why: `minutes must be >= ${min}, got ${value}` };
	return { ok: true, value };
}

/** Same tolerance for the tick budget: a model sending "10" as a string is not an error. */
export function parseTicks(raw: unknown, fallback: number, cap = NUDGE_MAX_TICKS_CAP): { ok: true; value: number } | { ok: false; why: string } {
	if (raw === undefined || raw === null || (typeof raw === "string" && raw.trim() === "")) return { ok: true, value: fallback };
	const value = typeof raw === "number" ? raw : Number(String(raw).trim());
	if (!Number.isInteger(value) || value < 1 || value > cap) {
		return { ok: false, why: `max_ticks must be a whole number 1..${cap}, got ${JSON.stringify(raw)}` };
	}
	return { ok: true, value };
}

/** Who asked for this schedule. The agent may stop its own; an operator schedule is
 *  not the agent's to cancel (docs/nudge.md §Independent stops). */
export type NudgeBy = "agent" | "operator";

export interface NudgeState {
	/** Who created it: the model (tool), or the operator (env cadence / command). */
	by: NudgeBy;
	/** Stable id, so a schedule can be stopped by name (`n1`, `n2`, …). */
	id: string;
	minutes: number;
	text: string;
	maxTicks: number;
	ticks: number;
	/** Firings that fell due while the agent was busy. `missed`, not `skipped`: the
	 *  scheduler did not choose to skip, the agent was mid-turn (idle-only policy). */
	missed: number;
	startedAt: number;
	/** Absolute time of the next tick — the scheduler compares it to `now`. */
	nextAt: number;
}

/** Several schedules may coexist (a 5-minute poll AND a 30-minute check-in), each
 *  firing on its own cadence. The cap is what keeps "piling up" from becoming an
 *  unbounded bill: every tick is a paid model call. */
export const NUDGE_MAX_SCHEDULES = 4;

const num = (raw: string | undefined): number | null => {
	if (raw === undefined || raw.trim() === "") return null;
	const n = Number(raw);
	return Number.isFinite(n) ? n : null;
};

/**
 * Read the configuration from the environment. Returns null when the feature is off —
 * which is the default, and the only state that costs nothing.
 *
 * TWO INDEPENDENT DECISIONS, which the first version wrongly entangled:
 *   PI_NUDGE_MINUTES  → a default cadence (null = none)
 *   PI_NUDGE_TOOL=1   → the model may schedule itself
 * An operator who wants the capability without imposing a cadence sets only the
 * second; the first version returned null in that case, so the tool was never
 * registered and the capability was unreachable.
 */
export function nudgeConfigFromEnv(env: NodeJS.ProcessEnv = process.env): NudgeConfig | null {
	const rawMinutes = num(env.PI_NUDGE_MINUTES);
	const toolEnabled = env.PI_NUDGE_TOOL === "1";
	if (rawMinutes === null && !toolEnabled) return null; // nothing requested
	if (rawMinutes !== null && rawMinutes < NUDGE_MIN_MINUTES) return null; // refused, not clamped
	const maxRaw = num(env.PI_NUDGE_MAX_TICKS);
	const maxTicks = maxRaw === null ? NUDGE_DEFAULT_MAX_TICKS : Math.min(Math.floor(maxRaw), NUDGE_MAX_TICKS_CAP);
	if (maxTicks < 1) return null;
	const text = (env.PI_NUDGE_TEXT ?? "").trim() || NUDGE_DEFAULT_TEXT;
	return { minutes: rawMinutes, text, maxTicks, toolEnabled };
}

/** The prompt a tick delivers: self-identifying, like the mailbox header. */
export function nudgePrompt(state: NudgeState, tick: number, nowMs: number): string {
	const stamp = new Date(nowMs).toISOString().slice(11, 19);
	const every = state.minutes < 1 ? `${Math.round(state.minutes * 60)}s` : `${state.minutes}m`;
	const id = state.id !== "" ? ` ${state.id}` : "";
	// A schedule can outlive the calendar day: `since 23:50Z` beside a `00:10:00Z` fire
	// reads BACKWARDS. When the start day differs, the date is shown — one field more,
	// in the only case where the time of day alone is ambiguous.
	const startIso = new Date(state.startedAt).toISOString();
	const startDay = startIso.slice(0, 10);
	const fireDay = new Date(nowMs).toISOString().slice(0, 10);
	const since = startDay === fireDay ? `${startIso.slice(11, 16)}Z` : `${startIso.slice(5, 10)} ${startIso.slice(11, 16)}Z`;
	// `last` removes arithmetic under pressure: no further tick is coming.
	const last = tick >= state.maxTicks ? " last" : "";
	// `missed` separates a repeated attempt from a first check — without it, two
	// identical prompts can mean "act once" or "you already acted, twice".
	const missed = state.missed > 0 ? ` · ${state.missed} missed` : "";
	// provenance decides whether the agent may stop it at all.
	return (
		`[prompt-trigger nudge${id} by=${state.by} #${tick}/${state.maxTicks}${last} · every ${every}` +
		` · since ${since}${missed} · ${stamp}Z] ${state.text}`
	);
}

const statePath = (exchangeDir: string) => path.join(exchangeDir, ".nudge.json");

/** Load the persisted schedules. Returns [] when absent or unreadable (fail-open: a
 *  broken file must not prevent the agent from working, it only loses the cadence).
 *  Accepts the single-object form written by 0.8.0 and wraps it. */
export function loadNudgeStates(exchangeDir: string): NudgeState[] {
	try {
		const raw = fs.readFileSync(statePath(exchangeDir), "utf8");
		const parsed = JSON.parse(raw) as unknown;
		const list = Array.isArray(parsed) ? parsed : [parsed];
		return list.map((x) => normalise(x)).filter((x): x is NudgeState => x !== null);
	} catch {
		return [];
	}
}

function normalise(input: unknown): NudgeState | null {
	try {
		// a state file written before the rename says `skipped` (the mechanism); the
		// meaning is the same, so it is read rather than discarded
		const raw = input as Partial<NudgeState> & { skipped?: unknown };
		const s: Partial<NudgeState> = {
			...raw,
			missed: typeof raw.missed === "number" ? raw.missed : typeof raw.skipped === "number" ? raw.skipped : undefined,
		};
		if (
			typeof s.minutes !== "number" || s.minutes < NUDGE_MIN_MINUTES ||
			typeof s.maxTicks !== "number" || s.maxTicks < 1 ||
			typeof s.ticks !== "number" ||
			typeof s.missed !== "number"
		) {
			return null;
		}
		const startedAt = typeof s.startedAt === "number" ? s.startedAt : Date.now();
		return {
			by: s.by === "operator" ? "operator" : "agent",
			id: typeof s.id === "string" && s.id !== "" ? s.id : "n1",
			minutes: s.minutes,
			text: typeof s.text === "string" && s.text !== "" ? s.text : NUDGE_DEFAULT_TEXT,
			maxTicks: Math.min(s.maxTicks, NUDGE_MAX_TICKS_CAP),
			ticks: s.ticks,
			missed: s.missed,
			startedAt,
			nextAt: typeof s.nextAt === "number" ? s.nextAt : startedAt + s.minutes * 60_000,
		};
	} catch {
		return null;
	}
}

/** Persist the schedule. Best effort: without an exchange dir the cadence still runs,
 *  it just does not survive the session — and the caller says so once. */
export function saveNudgeStates(exchangeDir: string, states: NudgeState[]): boolean {
	try {
		fs.mkdirSync(exchangeDir, { recursive: true });
		const tmp = `${statePath(exchangeDir)}.tmp-${process.pid}`;
		fs.writeFileSync(tmp, JSON.stringify(states, null, 2) + "\n");
		fs.renameSync(tmp, statePath(exchangeDir));
		return true;
	} catch {
		return false;
	}
}

/** Remove the persisted schedule — `nudge off`, not a shutdown (docs/nudge.md). */
export function clearNudgeStates(exchangeDir: string): void {
	try {
		fs.unlinkSync(statePath(exchangeDir));
	} catch {
		/* already gone */
	}
}

const every = (minutes: number) => (minutes < 1 ? `${Math.round(minutes * 60)}s` : `${minutes}m`);

/** One schedule, one line: `n1 every 5m 3/10 · 1 skipped`. */
export function scheduleLine(s: NudgeState): string {
	const missed = s.missed > 0 ? ` · ${s.missed} missed` : "";
	return `${s.id} every ${every(s.minutes)} ${s.ticks}/${s.maxTicks}${missed}`;
}

/** The footer line: every schedule and its counters, visible without a lookup. */
export function nudgeStatusLine(states: NudgeState[]): string {
	if (states.length === 0) return "nudge: off";
	return `nudge: ${states.map(scheduleLine).join(" · ")}`;
}

/** Which schedules are due at `nowMs`. Pure, so the scheduler's timing is testable
 *  without a real clock. */
export function dueSchedules(states: NudgeState[], nowMs: number): NudgeState[] {
	return states.filter((s) => s.nextAt <= nowMs);
}

/** Advance a schedule after a tick: count it, and either budget it out or set the
 *  next due time. Returns null when the schedule is finished. */
export function advanceSchedule(s: NudgeState, nowMs: number): NudgeState | null {
	const ticks = s.ticks + 1;
	if (ticks >= s.maxTicks) return null;
	return { ...s, ticks, nextAt: nowMs + s.minutes * 60_000 };
}

/** A new schedule, with the next id free in the list (`n1`, `n2`, …). */
export function newSchedule(
	states: NudgeState[],
	minutes: number,
	text: string,
	maxTicks: number,
	nowMs: number,
	by: NudgeBy = "agent",
): NudgeState {
	let n = 1;
	while (states.some((s) => s.id === `n${n}`)) n += 1;
	return {
		by,
		id: `n${n}`,
		minutes,
		text,
		maxTicks: Math.min(Math.max(1, Math.floor(maxTicks)), NUDGE_MAX_TICKS_CAP),
		ticks: 0,
		missed: 0,
		startedAt: nowMs,
		nextAt: nowMs + minutes * 60_000,
	};
}
