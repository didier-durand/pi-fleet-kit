/**
 * pi-obs — PR-update marker windows.
 *
 * A marker records a WINDOW over the session files: a start timestamp and
 * (optionally) a stop timestamp. Stats inside the window are computed at
 * QUERY time by aggregating the session JSONL entries whose timestamp
 * falls inside it — parse on demand, no resident counters, nothing shared
 * with the extension runtime (the OTel telemetry state is never touched:
 * this module only reads session files and its own marker file).
 *
 * The marker lives on the persistent home volume, so the window survives
 * container recreation and session-file rotation (aggregation spans all
 * session files in the sessions directory, filtered by timestamp).
 *
 * Lifecycle (see bin/piobs mark):
 *   mark start [--label L]   open the window (zero point); refuses if one
 *                            is already open
 *   mark stop                close the window — the counted range freezes;
 *                            still queryable until reset
 *   mark reset               delete the marker — everything back to zero;
 *                            the next start re-zeros
 *   mark show                print the current window as JSON
 *   stats                    aggregate the current window (or the whole
 *                            session when no marker exists)
 */

import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync, unlinkSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { computeStats, reportSession, type EntryLike } from "./stats.ts";

export interface Marker {
	label?: string;
	startedAt: string;
	stoppedAt: string | null;
}

/**
 * Resolve the agent home per CALL — `os.homedir()` caches after its first
 * use, so a test (or a process that changes HOME mid-flight) would get a
 * stale path. In the fleet images HOME is always set (entrypoint), so this
 * is the home volume; os.homedir() is only the fallback for host usage.
 */
function agentHome(): string {
	return process.env.HOME || homedir();
}

/** The marker file lives on the persistent home volume (survives reboots). */
export function markerPath(): string {
	return join(agentHome(), ".pi", "agent", "pi-obs-marker.json");
}

export function readMarker(): Marker | null {
	if (!existsSync(markerPath())) return null;
	try {
		const m = JSON.parse(readFileSync(markerPath(), "utf8")) as Marker;
		return typeof m.startedAt === "string" ? m : null;
	} catch {
		return null;
	}
}

function writeMarker(m: Marker): void {
	mkdirSync(join(agentHome(), ".pi", "agent"), { recursive: true });
	writeFileSync(markerPath(), JSON.stringify(m, null, 2) + "\n");
}

export function markStart(label?: string, opts?: { now?: string }): Marker {
	const existing = readMarker();
	if (existing && !existing.stoppedAt) {
		throw new Error("a marker window is already open — stop or reset it first (piobs mark stop | piobs mark reset)");
	}
	if (existing?.stoppedAt) {
		throw new Error("a marker window is already stopped — reset it before opening a new one (piobs mark reset)");
	}
	const m: Marker = { startedAt: opts?.now ?? new Date().toISOString(), stoppedAt: null, ...(label ? { label } : {}) };
	writeMarker(m);
	return m;
}

export function markStop(opts?: { now?: string }): Marker {
	const m = readMarker();
	if (!m) throw new Error("no marker window open — start one first (piobs mark start)");
	if (m.stoppedAt) throw new Error("marker window already stopped — reset it to start a new one");
	m.stoppedAt = opts?.now ?? new Date().toISOString();
	writeMarker(m);
	return m;
}

export function markReset(): boolean {
	const p = markerPath();
	if (!existsSync(p)) return false;
	unlinkSync(p);
	return true;
}

/** True when the entry's timestamp falls inside the marker window. */
function insideWindow(e: EntryLike, startedAt: string, stoppedAt: string | null): boolean {
	const ts = e.timestamp;
	if (typeof ts !== "string") return false;
	if (ts < startedAt) return false;
	if (stoppedAt && ts >= stoppedAt) return false;
	return true;
}

/**
 * Aggregate the current window: all session JSONL files in the sessions
 * directory, entries inside the marker window. Assumes the marker exists.
 */
export function statsForMarker(marker: Marker, sessionsDir: string): ReturnType<typeof computeStats> {
	const startedAt = marker.startedAt;
	const stoppedAt = marker.stoppedAt ?? "9999-12-31T23:59:59.999Z";
	const entries: EntryLike[] = [];
	for (const file of listSessionFiles(sessionsDir)) {
		for (const line of readFileSync(file, "utf8").split("\n")) {
			if (!line.trim()) continue;
			let e: EntryLike;
			try {
				e = JSON.parse(line) as EntryLike;
			} catch {
				continue;
			}
			if (insideWindow(e, startedAt, stoppedAt)) entries.push(e);
		}
	}
	return computeStats(entries);
}

/** Sessions directory used by the CLI (overridable for tests). */
export function defaultSessionsDir(): string {
	return join(agentHome(), ".pi", "agent", "sessions");
}

/** List session JSONL files (sessions dir + one level of subdirectories,
 * newest first). Exported for tests. */
export function listSessionFiles(sessionsDir: string): string[] {
	if (!existsSync(sessionsDir)) return [];
	const out: string[] = [];
	for (const d of readdirSync(sessionsDir, { withFileTypes: true })) {
		const p = join(sessionsDir, d.name);
		if (d.isDirectory()) {
			for (const f of readdirSync(p)) {
				if (f.endsWith(".jsonl")) out.push(join(p, f));
			}
		} else if (d.name.endsWith(".jsonl")) out.push(p);
	}
	return out.sort().reverse();
}

/** IO abstraction so tests drive runMarkCommand without spawning. */
export interface MarkIo {
	stdout(line: string): void;
	stderr(line: string): void;
	exit(code: number): never;
}

export const defaultMarkIo: MarkIo = {
	stdout: (line) => process.stdout.write(`${line}\n`),
	stderr: (line) => process.stderr.write(`${line}\n`),
	exit: (code) => process.exit(code),
};

/** The `mark` / windowed-stats commands for bin/piobs. */
export async function runMarkCommand(args: string[], io: MarkIo = defaultMarkIo, env: NodeJS.ProcessEnv = process.env): Promise<void> {
	const sub = args[0];
	if (sub === "start") {
		const labelIdx = args.indexOf("--label");
		const label = labelIdx !== -1 ? args[labelIdx + 1] : undefined;
		const m = markStart(label);
		io.stdout(`pi-obs marker: window open (zero point ${m.startedAt}${m.label ? `, "${m.label}"` : ""}) — stats now count only entries inside the window`);
		return;
	}
	if (sub === "stop") {
		const m = markStop();
		io.stdout(`pi-obs marker: window stopped (${m.startedAt} → ${m.stoppedAt}${m.label ? `, "${m.label}"` : ""}) — the range is frozen and still queryable with "piobs stats"; reset to zero it`);
		return;
	}
	if (sub === "reset") {
		io.stdout(markReset() ? "pi-obs marker: window deleted — counters back to zero (no active window)" : "pi-obs marker: nothing to reset — no marker window exists");
		return;
	}
	if (sub === "show") {
		const m = readMarker();
		io.stdout(m ? JSON.stringify(m, null, 2) : "pi-obs marker: none — the whole session is the window");
		return;
	}
	if (sub === "stats") {
		const m = readMarker();
		if (!m) {
			io.stderr("pi-obs marker: no window — run \"piobs mark start\" first (or use \"piobs report\" for the whole session)");
			io.exit(2);
		}
		for (const line of reportSession(statsForMarker(m, defaultSessionsDir()))) io.stdout(line);
		return;
	}
	io.stderr("usage: piobs mark <start [--label L] | stop | reset | show | stats>");
	io.exit(2);
}
