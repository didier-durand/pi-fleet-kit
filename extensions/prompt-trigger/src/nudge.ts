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

export interface NudgeState {
	minutes: number;
	text: string;
	maxTicks: number;
	ticks: number;
	skipped: number;
	startedAt: number;
}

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
	return `[prompt-trigger nudge #${tick}/${state.maxTicks} · every ${every} · ${stamp}Z] ${state.text}`;
}

const statePath = (exchangeDir: string) => path.join(exchangeDir, ".nudge.json");

/** Load a persisted schedule. Returns null when absent or unreadable (fail-open: a
 *  broken file must not prevent the agent from working, it only loses the cadence). */
export function loadNudgeState(exchangeDir: string): NudgeState | null {
	try {
		const raw = fs.readFileSync(statePath(exchangeDir), "utf8");
		const s = JSON.parse(raw) as Partial<NudgeState>;
		if (
			typeof s.minutes !== "number" || s.minutes < NUDGE_MIN_MINUTES ||
			typeof s.maxTicks !== "number" || s.maxTicks < 1 ||
			typeof s.ticks !== "number" || typeof s.skipped !== "number"
		) {
			return null;
		}
		return {
			minutes: s.minutes,
			text: typeof s.text === "string" && s.text !== "" ? s.text : NUDGE_DEFAULT_TEXT,
			maxTicks: Math.min(s.maxTicks, NUDGE_MAX_TICKS_CAP),
			ticks: s.ticks,
			skipped: s.skipped,
			startedAt: typeof s.startedAt === "number" ? s.startedAt : Date.now(),
		};
	} catch {
		return null;
	}
}

/** Persist the schedule. Best effort: without an exchange dir the cadence still runs,
 *  it just does not survive the session — and the caller says so once. */
export function saveNudgeState(exchangeDir: string, state: NudgeState): boolean {
	try {
		fs.mkdirSync(exchangeDir, { recursive: true });
		const tmp = `${statePath(exchangeDir)}.tmp-${process.pid}`;
		fs.writeFileSync(tmp, JSON.stringify(state, null, 2) + "\n");
		fs.renameSync(tmp, statePath(exchangeDir));
		return true;
	} catch {
		return false;
	}
}

/** Remove the persisted schedule — `nudge off`, not a shutdown (docs/nudge.md). */
export function clearNudgeState(exchangeDir: string): void {
	try {
		fs.unlinkSync(statePath(exchangeDir));
	} catch {
		/* already gone */
	}
}

/** The footer line: the cadence and its counters, visible without a lookup. */
export function nudgeStatusLine(state: NudgeState | null, running: boolean): string {
	if (state === null) return "nudge: off";
	const every = state.minutes < 1 ? `${Math.round(state.minutes * 60)}s` : `${state.minutes}m`;
	if (!running) return `nudge: off (${state.ticks}/${state.maxTicks} fired, ${state.skipped} skipped)`;
	const skipped = state.skipped > 0 ? ` · ${state.skipped} skipped` : "";
	return `nudge: every ${every} ${state.ticks}/${state.maxTicks}${skipped}`;
}
