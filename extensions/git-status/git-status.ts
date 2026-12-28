/**
 * git-status extension — reflect the workspace's git state live in the Pi UI.
 *
 * Shows a footer status line: branch, ahead/behind vs upstream, and the
 * number of uncommitted changes. Refreshes after every tool call (bash /
 * edit / write all mutate git state), on agent turns ending, and at session
 * start. Discovers which repos to track: /workspace itself, plus every
 * nested clone found by a bounded scan (retried while none exist). With a
 * single repo the footer is rich (ahead/behind + line stats); with several,
 * it renders one compact segment per repo, prefixed by the repo name.
 *
 * Linux/macOS/Windows(Git Bash) compatible: plain `git` plumbing only.
 */

import * as fs from "node:fs";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

const ID = "git-status";
// the label renders in the STANDARD pi footer grey: exactly what theme.fg("dim", …)
// emits (256-color 102; identical for the dark and light themes)
const PREFIX = "\x1b[38;5;102m" + ID + ": " + "\x1b[39m"; // label dim, content untouched
const MIN_INTERVAL_MS = 500; // throttle: git runs at most ~2x/second
const DIFF_FILE_LIMIT = 500; // per-repo dirty-file cap before diffing is skipped
// A behind-count derived from an upstream ref nobody refreshed is a floor, not a
// measurement. Past this age the footer says so, using FETCH_HEAD's mtime.
const FETCH_STALE_MS = 6 * 3_600_000;
const LINE_LIMIT = 500;      // changed-lines guard for the +/- display
const MAX_REPOS = 5;         // compact segments shown when several repos exist

// The repos the footer tracks (absolute paths), discovered at session start
// and re-discovered whenever one disappears.
let repos: string[] = [];

// Test support: module-level state (tracked repos + display-name cache) is
// global; the unit tests reset it between cases. Not part of the extension's
// public contract — the default export is.
let suspended = false;
let staleSkips = 0;
let pollTimer: NodeJS.Timeout | undefined;
const stopPoll = (): void => {
	if (pollTimer) clearInterval(pollTimer);
	pollTimer = undefined;
};

export function _resetState(): void {
	repos = [];
	nameCache.clear();
	suspended = false;
	staleSkips = 0;
}

export async function resolveRepos(pi: ExtensionAPI): Promise<string[]> {
	nameCache.clear(); // full rediscovery: repo identities may have changed
	const found: string[] = [];
	// (a) cwd (= /workspace) already inside a repo? `rev-parse` also works
	// from a subdirectory and resolves to the containing toplevel.
	const top = await pi.exec("git", ["rev-parse", "--show-toplevel"]);
	if (top.code === 0) {
		const t = top.stdout.trim();
		if (t) found.push(t);
	}
	// (b) nested clones: bounded scan for .git dirs; node_modules excluded
	// (dependency trees may contain vendored .git dirs at shallow depth).
	const scan = await pi.exec("find", ["/workspace", "-maxdepth", "3", "-name", ".git", "-type", "d"]);
	if (scan.code === 0) {
		for (const p of scan.stdout.split("\n").filter(Boolean)) {
			found.push(p.replace(/\/\.git$/, ""));
		}
	}
	return [...new Set(found
		.filter((p) => !/(^|\/)node_modules(\/|$)/.test(p)))]
		.sort((a, b) => a.split("/").length - b.split("/").length || a.localeCompare(b));
}

// Display name for a repo: derived from the origin remote URL when one
// exists (…/my-repo.git → "my-repo"), falling back to the directory
// basename. Cached per root — the origin rarely changes mid-session, and
// the cache is cleared on every full rediscovery.
const nameCache = new Map<string, string>();
export async function repoDisplayName(pi: ExtensionAPI, root: string): Promise<string> {
	const hit = nameCache.get(root);
	if (hit) return hit;
	let name = root.split("/").filter(Boolean).pop() ?? root;
	const url = await pi.exec("git", ["-C", root, "config", "--get", "remote.origin.url"]);
	if (url.code === 0) {
		const u = url.stdout.trim();
		if (u) {
			// both https://host/user/repo.git and git@host:user/repo.git end
			// with the repo name after the last '/' or ':'
			const last = u.split(/[/:]/).filter(Boolean).pop() ?? "";
			name = last.replace(/\.git$/, "") || name;
		}
	}
	nameCache.set(root, name);
	return name;
}

/**
 * A captured ctx dies at session replacement (`/new`, `fork`, `switchSession`) and at
 * reload, and Pi makes the old one THROW on any access. The footer is cosmetic: taking
 * the agent down over a stale widget is not a trade anyone would choose — which is what
 * happened on 2026-12-28 (`/new` → uncaughtException → pi exited).
 *
 * So: refresh never throws. A stale context suspends the poller until the next
 * session_start re-binds a live one, and the skip is counted so it can be reported
 * instead of silently swallowed (a silent catch hides real bugs just as well).
 */

export async function refresh(pi: ExtensionAPI, ctx: ExtensionContext): Promise<void> {
	try {
		await refreshInner(pi, ctx);
	} catch (err) {
		const msg = err instanceof Error ? err.message : String(err);
		if (/stale/i.test(msg)) {
			suspended = true;
			staleSkips++;
			stopPoll();
			return;
		}
		throw err;          // a genuine defect must stay visible
	}
}

async function refreshInner(pi: ExtensionAPI, ctx: ExtensionContext): Promise<void> {
	if (!ctx.hasUI) return; // print/JSON mode: no UI to update

	// Verify known repos; any disappearance triggers a full rediscovery so
	// replacements and new clones are picked up on the same tick. The scan
	// only runs while nothing is known, so a late clone is picked up within
	// one poll interval.
	if (repos.length) {
		const checks = await Promise.all(
			repos.map((r) => pi.exec("git", ["-C", r, "rev-parse", "--is-inside-work-tree"])),
		);
		if (checks.some((c) => c.code !== 0)) repos = [];
	}
	if (repos.length === 0) repos = await resolveRepos(pi);
	if (repos.length === 0) {
		// No repo anywhere in /workspace: clear any stale status
		ctx.ui.setWidget(ID, undefined, { placement: "belowEditor" });
		return;
	}

	if (repos.length === 1) await refreshSingle(pi, ctx, repos[0]);
	else await refreshMulti(pi, ctx, repos);
}

/** Human age: "7h" under two days, "3d" beyond. */
export function fetchAgeLabel(ageMs: number): string {
	if (!Number.isFinite(ageMs) || ageMs < 0) return "";
	const hours = Math.floor(ageMs / 3_600_000);
	if (hours < 48) return `${hours}h`;
	return `${Math.floor(hours / 24)}d`;
}

/** Age of the last fetch, from FETCH_HEAD's mtime. null = unknown/never fetched. */
export async function fetchAge(
	g: (...args: string[]) => Promise<{ code: number; stdout: string }>,
	repoRoot: string,
	nowMs: number,
): Promise<number | null> {
	try {
		const r = await g("rev-parse", "--git-path", "FETCH_HEAD");
		if (r.code !== 0) return null;
		const rel = r.stdout.trim();
		if (!rel) return null;
		const abs = rel.startsWith("/") ? rel : `${repoRoot}/${rel}`;
		return nowMs - fs.statSync(abs).mtimeMs;
	} catch {
		return null;   // never fetched, or no FETCH_HEAD: say nothing rather than guess
	}
}

// One repo: the full, rich footer (ahead/behind + line stats).
export async function refreshSingle(pi: ExtensionAPI, ctx: ExtensionContext, repoRoot: string): Promise<void> {
	const g = (...args: string[]) => pi.exec("git", ["-C", repoRoot, ...args]);

	// -b: include branch + upstream divergence; --porcelain v1: stable format
	const { code, stdout, stderr } = await g("status", "--porcelain=v1", "-b");

	if (code !== 0) {
		// Repo broke underneath us (deleted .git etc.): full rediscovery
		repos = [];
		ctx.ui.setWidget(ID, undefined, { placement: "belowEditor" });
		return;
	}

	const lines = stdout.split("\n").filter((l) => l.length > 0);
	const head = lines[0] ?? ""; // "## main...origin/main [ahead 1, behind 2]"
	const dirtyRows = lines.slice(1);
	// Tracked-vs-untracked split (the one category split worth a footer slot):
	// `f:` measures TRACKED changes — the same surface `l:` diffs — and untracked
	// files get their own `u:` count. Untracked noise (build output, scratch)
	// no longer inflates the edit signal or triggers diffing.
	const untracked = dirtyRows.filter((r) => r.startsWith("??")).length;
	const tracked = dirtyRows.length - untracked;

	// Line counts (+added/−deleted) for dirty worktree and ahead range.
	// Skipped when the change surface is too large (diff cost grows with it).
	let addDel = "";      // e.g. "+156/−89" for the worktree
	let aheadAddDel = ""; // e.g. "+41/−12" for the ahead commit range
	// Guardrails are LINE-based (display: >500L) whenever the diff is
	// computable; the file-count cap only decides whether diffing at all is
	// worth it (cost scales with change surface — TRACKED changes only:
	// untracked files never enter a diff).
	if (tracked > 0 && tracked <= DIFF_FILE_LIMIT) {
		const [wt, ix] = await Promise.all([
			g("diff", "--shortstat"),
			g("diff", "--cached", "--shortstat"),
		]);
		// worktree + index: sum both shortstats when they differ
		const a = shortstatFull(wt.stdout), b = shortstatFull(ix.stdout);
		addDel = a.addDel && b.addDel && a.addDel !== b.addDel ? sum(a.addDel, b.addDel) : (a.addDel || b.addDel);
		if (overLines(addDel, LINE_LIMIT)) addDel = `>${LINE_LIMIT}L`; // align guard with lines
	}
	// ahead/behind from "[ahead 1, behind 2]" — parsed BEFORE the ahead-diff
	// block below, which reads `ahead` (const: TDZ crash if declared later)
	// NOTE: no `.*` in the behind-only alternative — a leading `.*` matches at
	// position 0 and steals the match from the `\[ahead` alternative.
	const ab = /\[ahead (\d+)(?:, behind (\d+))?|behind (\d+)\]/.exec(head);
	const ahead = ab?.[1] ?? ""; // behind-only match: no ahead commits → hide ↑
	const behind = ab?.[2] ?? ab?.[3] ?? "";

	let aheadFiles = "";
	if (ahead && Number(ahead) > 0 && Number(ahead) <= DIFF_FILE_LIMIT) {
		const ab2 = await g("diff", "--shortstat", "@{u}..HEAD");
		const s = shortstatFull(ab2.stdout);
		aheadAddDel = s.addDel;
		aheadFiles = s.files;
		if (overLines(aheadAddDel, LINE_LIMIT)) aheadAddDel = `>${LINE_LIMIT}L`;
	}

	// branch: "## main..." | "## No commits yet on main" | "## HEAD (no branch)"
	let branch = head.replace(/^## /, "");
	branch = branch.split("...")[0].replace("No commits yet on ", "").trim();

	const theme = ctx.ui.theme;
	// Repo-name prefix: derived from the origin remote URL (fallback: dir
	// basename) — always identifies which repo the line describes.
	const repoName = await repoDisplayName(pi, repoRoot);
	const parts: string[] = [];
	parts.push(theme.fg("accent", `${repoName}: ⎇ ${branch || "detached"}`));
	if (ahead) parts.push(theme.fg("success", aheadAddDel ? `↑ c:${ahead} f:${aheadFiles} l:${aheadAddDel}` : `↑ c:${ahead}`));
	if (behind) {
		// `c:` is only as fresh as the last fetch: a ref two days old can understate
		// the true distance by dozens of commits, and "clean" makes it look settled.
		const age = await fetchAge(g, repoRoot, Date.now());
		const label = age !== null && age > FETCH_STALE_MS ? fetchAgeLabel(age) : "";
		parts.push(theme.fg("warning", label ? `↓ c:${behind} · unfetched ${label}` : `↓ c:${behind}`));
	}
	// Guard display: exact file counts are always known (from porcelain); lines
	// beyond the limit are shown as l:>500 — aligned with the line metric.
	// `u:` rides the same warning segment, only when present; a repo whose changes
	// are ALL untracked shows `u:` alone (l: has nothing to measure).
	if (tracked > 0 || untracked > 0) {
		const untrackedPart = untracked > 0 ? ` · u:${untracked}` : "";
		let seg: string;
		if (tracked > DIFF_FILE_LIMIT) seg = `● f:${tracked} l:>${DIFF_FILE_LIMIT}`;
		else if (tracked > 0) seg = addDel ? `● f:${tracked} l:${addDel}` : `● f:${tracked}`;
		else seg = `● u:${untracked}`;
		if (tracked > 0) seg += untrackedPart;
		parts.push(theme.fg("warning", seg));
	} else parts.push(theme.fg("success", "✓clean"));

	ctx.ui.setWidget(ID, [PREFIX + parts.join(" ")], { placement: "belowEditor" });
}

// Several repos: one compact segment per repo — repo name, branch,
// ahead/behind counts and dirty file count. Line stats are skipped in this
// mode: N repos × 3 diffs per tick would scale the refresh cost with the
// workspace's repo count, and the compact line must stay readable.
export async function refreshMulti(pi: ExtensionAPI, ctx: ExtensionContext, list: string[]): Promise<void> {
	const theme = ctx.ui.theme;
	const shown = list.slice(0, MAX_REPOS);
	const segs: string[] = [];
	let stale = false;
	for (const repoRoot of shown) {
		const gm = (...args: string[]) => pi.exec("git", ["-C", repoRoot, ...args]);
		const s = await pi.exec("git", ["-C", repoRoot, "status", "--porcelain=v1", "-b"]);
		if (s.code !== 0) {
			stale = true; // vanished mid-tick: full rediscovery next refresh
			continue;
		}
		const lines = s.stdout.split("\n").filter((l) => l.length > 0);
		const head = lines[0] ?? "";
		const dirty = lines.length - 1;
		// branch: "## main..." | "## No commits yet on main" | "## HEAD (no branch)"
		const branch = head.replace(/^## /, "").split("...")[0].replace("No commits yet on ", "").trim();
		const ab = /\[ahead (\d+)(?:, behind (\d+))?|behind (\d+)\]/.exec(head);
		const ahead = ab?.[1] ?? "";
		const behind = ab?.[2] ?? ab?.[3] ?? "";
		const name = await repoDisplayName(pi, repoRoot);
		let seg = `${name}: ⎇ ${branch || "detached"}`;
		if (ahead) seg += ` ↑${ahead}`;
		if (behind) {
			// the rich footer says "· unfetched Nd"; here it rides the count itself,
			// because a multi-repo line has no room for words — but the omission is
			// the same one, and a stale ref understates drift silently
			const age = await fetchAge(gm, repoRoot, Date.now());
			const label = age !== null && age > FETCH_STALE_MS ? fetchAgeLabel(age) : "";
			seg += label ? ` ↓${behind}·${label}` : ` ↓${behind}`;
		}
		if (dirty > DIFF_FILE_LIMIT) seg += ` ●f:${dirty}`;
		else if (dirty > 0) seg += ` ●${dirty}`;
		else seg += ` ✓`;
		// Segment color: warning when there is something to act on, success
		// when the repo is clean and in sync.
		segs.push(theme.fg(dirty > 0 || behind ? "warning" : "success", seg));
	}
	if (segs.length === 0) {
		// Every known repo went stale: rediscover from scratch next refresh
		repos = [];
		ctx.ui.setWidget(ID, undefined, { placement: "belowEditor" });
		return;
	}
	const more = list.length - shown.length;
	const extra = more > 0 ? ` +${more} more` : "";
	ctx.ui.setWidget(ID, [PREFIX + segs.join(" │ ") + extra], { placement: "belowEditor" });
}

// " 3 files changed, 156 insertions(+), 89 deletions(-)" -> {files:"3", addDel:"+156/−89"}
export function shortstatFull(out: string): { files: string; addDel: string } {
	const f = /(\d+) files? changed/.exec(out);
	const a = /(\d+) insertions?/.exec(out);
	const d = /(\d+) deletions?/.exec(out);
	if (!a && !d) return { files: "", addDel: "" };
	return { files: f?.[1] ?? "", addDel: `+${a?.[1] ?? 0}/−${d?.[1] ?? 0}` };
}

// "+156/−89" -> true when added+deleted exceed the guard limit
function overLines(addDel: string, limit: number): boolean {
	const m = /\+(\d+)\/−(\d+)/.exec(addDel);
	if (!m) return false;
	return Number(m[1]) + Number(m[2]) > limit;
}

function sum(x: string, y: string): string {
	const pa = /\+(\d+)\/−(\d+)/.exec(x), pb = /\+(\d+)\/−(\d+)/.exec(y);
	if (!pa || !pb) return x || y;
	return `+${Number(pa[1]) + Number(pb[1])}/−${Number(pa[2]) + Number(pb[2])}`;
}

// --- /git-status: the files behind the footer's f:/l: totals ----------------

const REPORT_ROW_CAP = 200; // per-section listing cap before "… +N more"

export interface NumstatRow { added: number | null; deleted: number | null }

/** `git diff --numstat` output → path → [added, deleted]; binary ("-") rows keep nulls. */
export function parseNumstat(out: string): Map<string, NumstatRow> {
	const map = new Map<string, NumstatRow>();
	for (const line of out.split("\n")) {
		if (line.length === 0) continue;
		const t1 = line.indexOf("\t");
		if (t1 < 0) continue;
		const t2 = line.indexOf("\t", t1 + 1);
		if (t2 < 0) continue;
		const a = line.slice(0, t1), d = line.slice(t1 + 1, t2), path = line.slice(t2 + 1);
		map.set(path, { added: a === "-" ? null : Number(a), deleted: d === "-" ? null : Number(d) });
	}
	return map;
}

/** Merge two numstat maps (worktree + staged): per-path sums; a binary side keeps the row binary. */
export function mergeNumstat(a: Map<string, NumstatRow>, b: Map<string, NumstatRow>): Map<string, NumstatRow> {
	const merged = new Map<string, NumstatRow>();
	for (const [path, row] of a) merged.set(path, { ...row });
	for (const [path, row] of b) {
		const prev = merged.get(path);
		merged.set(path, prev
			? { added: prev.added === null || row.added === null ? null : prev.added + row.added, deleted: prev.deleted === null || row.deleted === null ? null : prev.deleted + row.deleted }
			: { ...row });
	}
	return merged;
}

/** The +/- display for one file: "untracked", "+?/−?" (binary or unmatched), or "+a/−d". */
function fileLines(row: NumstatRow | undefined, untracked: boolean): string {
	if (untracked) return "untracked"; // diff (and therefore l:) never counts untracked files
	if (row === undefined || row.added === null || row.deleted === null) return "+?/−?";
	return `+${row.added}/−${row.deleted}`;
}

/** One repo's file report: the dirty worktree+index files, then the ahead-range files.
 *  Totals are the same numbers the footer shows (porcelain f:, diff-based l:), now
 *  attributed per file. Returns "" when the repo vanished mid-command (rediscovery
 *  happens on the next refresh tick). */
export async function fileReport(pi: ExtensionAPI, root: string): Promise<string> {
	const g = (...args: string[]) => pi.exec("git", ["-C", root, ...args]);
	const st = await g("status", "--porcelain=v1", "-b");
	if (st.code !== 0) return "";
	const lines = st.stdout.split("\n").filter((l) => l.length > 0);
	const head = lines[0] ?? ""; // "## main...origin/main [ahead 1, behind 2]"
	const dirtyRows = lines.slice(1);
	const name = await repoDisplayName(pi, root);
	const branch = head.replace(/^## /, "").split("...")[0].replace("No commits yet on ", "").trim() || "detached";

	const out: string[] = [`${name} · ⎇ ${branch}`];

	// Column-aligned rows: status (2) + path (padded) + counts, one shared path
	// width across BOTH sections of the repo so the +/- columns line up.
	interface Row { status: string; path: string; lines: string }
	const renderRows = (rows: Row[], width: number): string[] =>
		rows.map((r) => `  ${r.status.padEnd(2)} ${r.path.padEnd(width)}  ${r.lines}`);

	// dirty worktree+index: per-file +/- from the merged numstat maps (the same
	// diff surfaces the footer's shortstat totals come from). Header vocabulary
	// matches the footer's split: f: = tracked changes (what l: diffs), u: =
	// untracked files (shown only when present; they carry no line counts).
	const untrackedCount = dirtyRows.filter((r) => r.startsWith("??")).length;
	const trackedCount = dirtyRows.length - untrackedCount;
	const untrackedPart = untrackedCount > 0 ? ` u:${untrackedCount}` : "";
	let dirtyBlock: { header: string; rows: Row[]; hidden: number } | null = null;
	if (dirtyRows.length === 0) {
		out.push("  ✓clean");
	} else if (trackedCount > DIFF_FILE_LIMIT) {
		out.push(`  ● f:${trackedCount}${untrackedPart} l:>${LINE_LIMIT} — too many changed files to diff (footer guard)`);
	} else {
		const [wt, ix] = await Promise.all([g("diff", "--numstat"), g("diff", "--cached", "--numstat")]);
		const merged = mergeNumstat(parseNumstat(wt.stdout), parseNumstat(ix.stdout));
		let totA = 0, totD = 0;
		const rows: Row[] = [];
		for (const row of dirtyRows) {
			const status = row.slice(0, 2);
			const path = row.slice(3);
			const isUntracked = status.trim() === "??";
			const counts = merged.get(path);
			if (!isUntracked && counts?.added !== null && counts?.added !== undefined) totA += counts.added;
			if (!isUntracked && counts?.deleted !== null && counts?.deleted !== undefined) totD += counts.deleted;
			rows.push({ status, path, lines: fileLines(counts, isUntracked) });
		}
		dirtyBlock = {
			header: `  ● dirty (f:${trackedCount}${untrackedPart} l:+${totA}/−${totD}):`,
			rows: rows.slice(0, REPORT_ROW_CAP),
			hidden: rows.length - Math.min(rows.length, REPORT_ROW_CAP),
		};
	}

	// ahead range: the files the unpushed commits touch — the footer's ↑ f:/l: attributed
	const ab = /\[ahead (\d+)(?:, behind (\d+))?|behind (\d+)\]/.exec(head);
	const ahead = ab?.[1] ?? "";
	let aheadBlock: { header: string; rows: Row[]; hidden: number } | null = null;
	if (ahead && Number(ahead) > 0 && Number(ahead) <= DIFF_FILE_LIMIT) {
		const upstream = head.split("...")[1]?.split(/[\s\]]/)[0] ?? "upstream";
		const diff = await g("diff", "--numstat", "@{u}..HEAD");
		if (diff.code === 0) {
			const rows: Row[] = [];
			let totA = 0, totD = 0;
			for (const [path, counts] of parseNumstat(diff.stdout)) {
				if (counts.added !== null) totA += counts.added;
				if (counts.deleted !== null) totD += counts.deleted;
				rows.push({ status: "", path, lines: fileLines(counts, false) });
			}
			aheadBlock = {
				header: `  ↑ ahead of ${upstream} by ${ahead} commit${ahead === "1" ? "" : "s"} (f:${rows.length} l:+${totA}/−${totD}):`,
				rows: rows.slice(0, REPORT_ROW_CAP),
				hidden: rows.length - Math.min(rows.length, REPORT_ROW_CAP),
			};
		}
	}

	// render both blocks with ONE shared path width so the counts column aligns
	const width = Math.max(0, ...(dirtyBlock?.rows ?? []).map((r) => r.path.length), ...(aheadBlock?.rows ?? []).map((r) => r.path.length));
	for (const block of [dirtyBlock, aheadBlock]) {
		if (block === null) continue;
		out.push(block.header);
		out.push(...renderRows(block.rows, width));
		if (block.hidden > 0) out.push(`  … +${block.hidden} more files`);
	}
	return out.join("\n");
}

/** Emit command output: notify with UI, plain stdout without (print/JSON modes). */
function emit(ctx: ExtensionContext, text: string): void {
	if (ctx.hasUI && ctx.ui.notify) ctx.ui.notify(text, "info");
	else console.log(text);
}

/** The /git-status command body: per-repo file reports for every tracked repo. */
export async function showFileReport(pi: ExtensionAPI, ctx: ExtensionContext): Promise<void> {
	if (staleSkips > 0) {
		emit(
			ctx,
			`git-status: footer suspended ${staleSkips}× after a session replacement (a captured ctx went stale); it resumes at the next session start`,
		);
	}
	const list = repos.length > 0 ? repos : await resolveRepos(pi);
	if (list.length === 0) {
		emit(ctx, "git-status: no git repository found in /workspace");
		return;
	}
	const parts: string[] = [];
	for (const root of list) parts.push(await fileReport(pi, root));
	emit(ctx, parts.filter((p) => p !== "").join("\n"));
}

export default function (pi: ExtensionAPI) {
	pi.registerCommand("git-status", {
		description: "List the files behind the footer's f:/l: totals (dirty worktree+index, and the ahead range vs upstream)",
		handler: async (_args: string, ctx: ExtensionContext) => {
			await showFileReport(pi, ctx);
		},
	});
	let last = 0;
	let pending = false;
	let streaming = false; // skip periodic ticks while a turn is running

	const throttled = async (pi: ExtensionAPI, ctx: ExtensionContext) => {
		const now = Date.now();
		if (now - last < MIN_INTERVAL_MS) {
			// Coalesce bursts: schedule one trailing refresh
			if (pending) return;
			pending = true;
			setTimeout(() => {
				pending = false;
				void refresh(pi, ctx);
			}, MIN_INTERVAL_MS - (now - last));
			return;
		}
		last = now;
		await refresh(pi, ctx);
	};

	pi.on("session_start", async (_event, ctx) => {
		void refresh(pi, ctx);
		// Periodic re-refresh: catches changes by EXTERNAL actors (the user in
		// another terminal, sibling agents, the watchdog, a git pull elsewhere)
		// that no tool event will announce. Zero tokens — filesystem work only.
		const pollMs = Number(process.env.PI_GIT_POLL_MS) || 3000;
		stopPoll();
		suspended = false;      // a live context arrived: polling may resume
		pollTimer = setInterval(() => {
			if (streaming) return; // tool-triggered refreshes cover this period
			void throttled(pi, ctx);
		}, pollMs);
	});
	pi.on("session_shutdown", async () => {
		stopPoll();
	});
	pi.on("tool_result", async (_event, ctx) => void throttled(pi, ctx));
	pi.on("agent_end", async (_event, ctx) => void throttled(pi, ctx));
	pi.on("agent_start", async () => {
		streaming = true;
	});
	pi.on("agent_end", async () => {
		streaming = false;
	});
}
