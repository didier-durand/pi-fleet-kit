/**
 * whitelist-models — pure policy logic.
 *
 * No fs, no Pi, no timers: everything here is a function of its arguments, so
 * the rules that decide whether a model may run are testable without a session.
 * The extension entry point supplies the sources; this module decides.
 */

export type Mode = "warn" | "enforce";

/** Where an allowlist came from. `none` means the extension is inert. */
export type Origin = "flag" | "env" | "policy-file" | "agent-file" | "none";

export interface Policy {
	/** Patterns, in the order given. Empty only for `origin: "none"`. */
	allow: readonly string[];
	mode: Mode;
	origin: Origin;
	/** Human-readable provenance, safe to show in a notification. */
	source: string;
}

/** A model reference as the runtime sees it. */
export interface ModelRef {
	provider: string;
	id: string;
}

export const INERT: Policy = {
	allow: [],
	mode: "enforce",
	origin: "none",
	source: "no allowlist configured",
};

// ── patterns ────────────────────────────────────────────────────────────────

const compiled = new Map<string, RegExp>();

/**
 * Glob → RegExp, cached. `*` is any run of characters **including `/`** (that is
 * what makes `openrouter/deepseek/*` cover a model id with slashes), `?` is one
 * character, everything else is literal — `{a,b}` and `**` are NOT special, so a
 * pattern that looks like alternation silently means nothing. Case-insensitive.
 */
export function globToRegExp(pattern: string): RegExp {
	const hit = compiled.get(pattern);
	if (hit) return hit;
	const body = pattern
		.replace(/[.+^${}()|[\]\\]/g, "\\$&")
		.replace(/\*/g, ".*")
		.replace(/\?/g, ".");
	const re = new RegExp(`^${body}$`, "i");
	compiled.set(pattern, re);
	return re;
}

/** `provider/id`, the form every pattern is matched against first. */
export function refOf(model: ModelRef): string {
	return `${model.provider}/${model.id}`;
}

/**
 * One model against one pattern. Mirrors core's two-way convention: the pattern
 * is tried against `provider/id` and against the bare id, so both
 * `openrouter/deepseek/*` and `deepseek-v4.1-flash-1017` are meaningful.
 */
export function patternMatches(pattern: string, model: ModelRef): boolean {
	const re = globToRegExp(pattern);
	return re.test(refOf(model)) || re.test(model.id);
}

/** One model against the whole list. An empty list allows everything (inert). */
export function isAllowed(allow: readonly string[], model: ModelRef): boolean {
	if (!allow.length) return true;
	return allow.some((pattern) => patternMatches(pattern, model));
}

/**
 * A raw reference string (`openrouter/deepseek/deepseek-v4.1-flash-1017`, or a
 * bare id) against the list. Used by the `check` command so it cannot disagree
 * with the runtime: it builds the same `ModelRef` the runtime has — first slash
 * is the provider separator, everything after it is the id.
 */
export function refToModel(ref: string): ModelRef {
	const slash = ref.indexOf("/");
	if (slash <= 0) return { provider: "", id: ref };
	return { provider: ref.slice(0, slash), id: ref.slice(slash + 1) };
}

/** Which patterns match a reference — the answer `/whitelist-models check` shows. */
export function matchingPatterns(allow: readonly string[], ref: string): string[] {
	const model = refToModel(ref);
	return allow.filter((pattern) => patternMatches(pattern, model));
}

// ── parsing ─────────────────────────────────────────────────────────────────

/** Comma- or whitespace-separated patterns. Blanks dropped; `#` starts a comment. */
export function parseAllowList(raw: string): string[] {
	return raw
		.split("\n")
		.map((line) => line.replace(/#.*/, ""))
		.join(",")
		.split(/[,\s]+/)
		.map((s) => s.trim())
		.filter(Boolean);
}

export type JsonOutcome =
	| { kind: "ok"; allow: string[]; mode?: Mode }
	| { kind: "empty" }
	| { kind: "invalid"; error: string };

/**
 * A JSON policy file. `invalid` is deliberately distinct from `empty` and from
 * "absent": the first version collapsed all three into "inert", so a typo
 * silently disabled the policy it was supposed to configure.
 */
export function parsePolicyJson(text: string): JsonOutcome {
	let parsed: unknown;
	try {
		parsed = JSON.parse(text);
	} catch (err) {
		return { kind: "invalid", error: (err as Error).message };
	}
	if (!parsed || typeof parsed !== "object") return { kind: "invalid", error: "not a JSON object" };
	const obj = parsed as { allow?: unknown; mode?: unknown };
	const allow = Array.isArray(obj.allow) ? obj.allow.map(String).filter(Boolean) : [];
	if (!allow.length) return { kind: "empty" };
	const mode = String(obj.mode ?? "").toLowerCase();
	return { kind: "ok", allow, mode: mode === "warn" ? "warn" : mode === "enforce" ? "enforce" : undefined };
}

export function parseMode(raw: unknown): Mode | undefined {
	const s = String(raw ?? "").trim().toLowerCase();
	return s === "warn" ? "warn" : s === "enforce" ? "enforce" : undefined;
}

// ── resolution ──────────────────────────────────────────────────────────────

/**
 * What a reader found. `undefined` = the file is not there (a normal state);
 * `ok: false` = it is there and could not be read (a problem to report).
 */
export type ReadResult = { ok: true; text: string } | { ok: false; error: string };

export interface Sources {
	/** `--model-allow`, highest precedence (one run). */
	flagAllow?: string | undefined;
	flagMode?: string | undefined;
	env: Record<string, string | undefined>;
	/** `/fleet-policy/models.allow` (read-only mount), when the file exists. */
	readPolicyFile?: () => ReadResult | undefined;
	/** `<agent-dir>/model-pin.json`, the interactive convenience. */
	readAgentFile?: () => ReadResult | undefined;
	policyFilePath: string;
	agentFilePath: string;
}

export interface Resolution {
	policy: Policy;
	/** Problems that must be reported even though the resolution succeeded or fell back. */
	problems: string[];
	/** `true` when the operator demanded a policy and none could be honoured. */
	missing: boolean;
}

/**
 * First hit wins, so a run can always be tightened without editing files:
 * flag → env → read-only policy file → agent-dir file.
 *
 * The agent-dir file is skipped when `PI_MODEL_PIN_REQUIRED=1`: it lives in the
 * agent's own home volume, so an agent could widen its own allowlist there —
 * agent-writable policy is not policy (the same lesson as the exec allowlist).
 */
export function resolvePolicy(s: Sources): Resolution {
	const problems: string[] = [];
	const required = String(s.env.PI_MODEL_PIN_REQUIRED ?? "").trim() === "1";
	const modeOverride = parseMode(s.flagMode) ?? parseMode(s.env.PI_MODEL_PIN_MODE);

	const make = (allow: string[], origin: Origin, source: string, fileMode?: Mode): Resolution => ({
		policy: { allow, mode: modeOverride ?? fileMode ?? "enforce", origin, source },
		problems,
		missing: false,
	});

	const fromFlag = String(s.flagAllow ?? "").trim();
	if (fromFlag) {
		const allow = parseAllowList(fromFlag);
		if (allow.length) return make(allow, "flag", "--model-allow");
		problems.push("--model-allow was given but contains no patterns; ignored");
	}

	const fromEnv = String(s.env.PI_MODEL_ALLOW ?? "").trim();
	if (fromEnv) {
		const allow = parseAllowList(fromEnv);
		if (allow.length) return make(allow, "env", "PI_MODEL_ALLOW");
		problems.push("PI_MODEL_ALLOW is set but contains no patterns; ignored");
	}

	const policyRead = s.readPolicyFile?.();
	if (policyRead?.ok === false) {
		problems.push(`${s.policyFilePath} is unreadable: ${policyRead.error}`);
	} else if (policyRead?.ok === true) {
		const allow = parseAllowList(policyRead.text);
		if (allow.length) return make(allow, "policy-file", s.policyFilePath);
		problems.push(`${s.policyFilePath} exists but lists no patterns; ignored`);
	}

	if (required) {
		problems.push(
			"PI_MODEL_PIN_REQUIRED=1: no allowlist in --model-allow, PI_MODEL_ALLOW or " +
				`${s.policyFilePath}; the agent-dir file is not used when a policy is required`,
		);
		return { policy: INERT, problems, missing: true };
	}

	const agentRead = s.readAgentFile?.();
	if (agentRead?.ok === false) {
		problems.push(`${s.agentFilePath} is unreadable: ${agentRead.error}`);
	} else if (agentRead?.ok === true) {
		const parsed = parsePolicyJson(agentRead.text);
		if (parsed.kind === "ok") return make(parsed.allow, "agent-file", s.agentFilePath, parsed.mode);
		if (parsed.kind === "invalid") {
			// fail-open, but LOUDLY: the file is present and unusable, which is not
			// the same condition as "no file" and must not be reported as such.
			problems.push(`${s.agentFilePath} is unusable: ${parsed.error}`);
		} else {
			problems.push(`${s.agentFilePath} lists no patterns; ignored`);
		}
	}

	return { policy: INERT, problems, missing: required };
}
