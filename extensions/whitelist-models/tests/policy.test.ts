/**
 * policy.test.ts — the rules that decide whether a model may run.
 *
 * The first version of this extension had four defects worth a regression test
 * each: an audit entry that said "blocked" when nothing was blocked, an
 * unreadable config that was reported as "no config", an agent-writable file
 * that could widen a policy the operator declared mandatory, and a `check`
 * command that re-implemented the matcher and could disagree with the runtime.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import {
	type ModelRef,
	globToRegExp,
	isAllowed,
	matchingPatterns,
	parseAllowList,
	parsePolicyJson,
	refOf,
	refToModel,
	resolvePolicy,
} from "../src/policy.ts";

const M1 = "openrouter/z-ai/glm-5.3-flash";
const M2 = "openrouter/deepseek/deepseek-v4.1-flash-1017";
const M3 = "openrouter/mistralai/mistral-5-nano";
const FLEET = [M1, M2, M3];

const model = (ref: string): ModelRef => refToModel(ref);
const fleetAllow = () => [...FLEET];

// ── patterns ────────────────────────────────────────────────────────────────

test("`*` crosses `/` — the whole reason `openrouter/deepseek/*` works", () => {
	assert.equal(globToRegExp("openrouter/deepseek/*").test(M2), true);
	assert.equal(globToRegExp("openrouter/*").test(M1), true);
	assert.equal(globToRegExp("*flash*").test(M2), true);
});

test("`*` is anchored: a pattern never matches a prefix or a suffix it does not name", () => {
	assert.equal(globToRegExp("openrouter/deepseek/*").test("anthropic/openrouter/deepseek/x"), false);
	assert.equal(globToRegExp("deepseek").test(M2), false, "the bare id is not a pattern prefix");
});

test("`?` is exactly one character", () => {
	assert.equal(globToRegExp("abc?").test("abcd"), true);
	assert.equal(globToRegExp("abc?").test("abc"), false);
	assert.equal(globToRegExp("abc?").test("abcde"), false);
});

test("matching is case-insensitive", () => {
	assert.equal(globToRegExp("OpenRouter/DeepSeek/*").test(M2), true);
});

test("`{a,b}` and `**` are NOT special — a pattern that looks like alternation means nothing", () => {
	assert.equal(globToRegExp("{a,b}").test("a"), false);
	assert.equal(globToRegExp("{a,b}").test("{a,b}"), true, "braces are literal");
	assert.equal(globToRegExp("a/**/b").test("a/x/y/b"), true, "`**` degrades to `*`, which is harmless");
	assert.equal(globToRegExp("a/**/b").test("a//b"), true, "and it does not require a segment like minimatch");
});

test("regex metacharacters in a model id are literal", () => {
	assert.equal(globToRegExp("openrouter/a.b").test("openrouter/axb"), false);
	assert.equal(globToRegExp("openrouter/a.b").test("openrouter/a.b"), true);
});

// ── matching against a model ────────────────────────────────────────────────

test("a pattern is tried against `provider/id` and against the bare id", () => {
	const allow = ["openrouter/z-ai/glm-5.3-flash"];
	assert.equal(isAllowed(allow, model(M1)), true);
	const bare = ["glm-5.3-flash"];
	assert.equal(
		isAllowed(bare, model(M1)),
		false,
		"the bare id is `z-ai/glm-5.3-flash`, so a pattern naming only the leaf does not match",
	);
	assert.equal(isAllowed(["z-ai/glm-5.3-flash"], model(M1)), true, "the bare id carries the publisher");
});

test("an empty allowlist allows everything — that is what inert means", () => {
	assert.equal(isAllowed([], model("anthropic/claude-opus-4")), true);
});

test("every one of the three fleet models passes the fleet allowlist", () => {
	// The lockout guard: a whitelist that misses one fleet model by a character
	// takes that agent's model away at startup.
	for (const ref of FLEET) {
		assert.equal(isAllowed(fleetAllow(), model(ref)), true, `${ref} must be allowed`);
	}
	assert.equal(fleetAllow().length, 3);
});

test("a model outside the fleet is refused", () => {
	for (const ref of ["anthropic/claude-opus-4", "openrouter/openai/gpt-5", "openrouter/z-ai/glm-5.4-flash"]) {
		assert.equal(isAllowed(fleetAllow(), model(ref)), false, `${ref} must be refused`);
	}
});

test("`matchingPatterns` names the patterns that allowed a ref", () => {
	const allow = ["openrouter/z-ai/*", "openrouter/deepseek/*"];
	assert.deepEqual(matchingPatterns(allow, M1), ["openrouter/z-ai/*"]);
	assert.deepEqual(matchingPatterns(allow, "openrouter/openai/gpt-5"), []);
});

test("`refToModel` splits on the FIRST slash, so ids may contain slashes", () => {
	assert.deepEqual(refToModel(M2), { provider: "openrouter", id: "deepseek/deepseek-v4.1-flash-1017" });
	assert.deepEqual(refToModel("glm-5.3-flash"), { provider: "", id: "glm-5.3-flash" });
	assert.deepEqual(refToModel("/x"), { provider: "", id: "/x" }, "a leading slash is not a provider");
});

test("`check <ref>` cannot disagree with the runtime: same ref, same answer", () => {
	// The first version re-split the ref inside the command; `~alias/id` produced a
	// provider of `~alias` that matched no pattern, so a valid model read NOT allowed.
	const allow = ["~anthropic/claude-haiku-latest"];
	assert.equal(matchingPatterns(allow, "~anthropic/claude-haiku-latest").length, 1);
	assert.equal(isAllowed(allow, model("~anthropic/claude-haiku-latest")), true);
	assert.equal(refOf(refToModel("~anthropic/claude-haiku-latest")), "~anthropic/claude-haiku-latest");
});

// ── parsing ─────────────────────────────────────────────────────────────────

test("an allowlist parses commas, whitespace, newlines, comments and blanks", () => {
	assert.deepEqual(parseAllowList("a,b"), ["a", "b"]);
	assert.deepEqual(parseAllowList("a, b ,c"), ["a", "b", "c"]);
	assert.deepEqual(parseAllowList("a\nb\nc"), ["a", "b", "c"]);
	assert.deepEqual(parseAllowList("# a comment\na # trailing\n\nb"), ["a", "b"]);
	assert.deepEqual(parseAllowList("   "), []);
});

test("a JSON policy keeps its mode; an unknown mode is not invented", () => {
	assert.deepEqual(parsePolicyJson('{"allow":["a"],"mode":"warn"}'), { kind: "ok", allow: ["a"], mode: "warn" });
	assert.deepEqual(parsePolicyJson('{"allow":["a"]}'), { kind: "ok", allow: ["a"], mode: undefined });
	assert.deepEqual(parsePolicyJson('{"allow":["a"],"mode":"shout"}'), {
		kind: "ok",
		allow: ["a"],
		mode: undefined,
	});
});

test("bad JSON, a non-object and an empty list are three different outcomes", () => {
	assert.equal(parsePolicyJson("{oops").kind, "invalid");
	assert.equal(parsePolicyJson('"just a string"').kind, "invalid");
	assert.equal(parsePolicyJson("null").kind, "invalid");
	assert.equal(parsePolicyJson('{"allow":[]}').kind, "empty");
	assert.equal(parsePolicyJson("{}").kind, "empty");
});

test("an unreadable file is a reported problem, never a pattern list", () => {
	// An unreadable plain-text policy file used to be parsed as patterns, so a
	// permission error silently became a list that allowed nothing.
	const denied = { ok: false as const, error: "EACCES: permission denied" };
	const fromPolicyFile = resolvePolicy(sources({ readPolicyFile: () => denied }));
	assert.equal(fromPolicyFile.policy.origin, "none");
	assert.match(fromPolicyFile.problems[0], /models\.allow is unreadable: EACCES/);

	const fromAgentFile = resolvePolicy(sources({ readAgentFile: () => denied }));
	assert.match(fromAgentFile.problems[0], /model-pin\.json is unreadable: EACCES/);

	// ...and it must be reported even when the operator declared the policy
	// optional: "present but broken" is never the same as "absent".
	const required = resolvePolicy(sources({ env: { PI_MODEL_PIN_REQUIRED: "1" }, readPolicyFile: () => denied }));
	assert.equal(required.missing, true);
	assert.match(required.problems[0], /unreadable/);
});

// ── resolution ──────────────────────────────────────────────────────────────

const sources = (over: Partial<Parameters<typeof resolvePolicy>[0]> = {}) => ({
	env: {} as Record<string, string | undefined>,
	policyFilePath: "/fleet-policy/models.allow",
	agentFilePath: "/home/pi/.pi/agent/model-pin.json",
	...over,
});

test("first hit wins: flag → env → policy file → agent file", () => {
	const all = sources({
		flagAllow: "from/flag",
		env: { PI_MODEL_ALLOW: "from/env" },
		readPolicyFile: () => ({ ok: true as const, text: "from/policy-file" }),
		readAgentFile: () => ({ ok: true as const, text: '{"allow":["from/agent-file"]}' }),
	});
	assert.deepEqual(resolvePolicy(all).policy.allow, ["from/flag"]);

	const noFlag = sources({
		env: { PI_MODEL_ALLOW: "from/env" },
		readPolicyFile: () => ({ ok: true as const, text: "from/policy-file" }),
		readAgentFile: () => ({ ok: true as const, text: '{"allow":["from/agent-file"]}' }),
	});
	assert.deepEqual(resolvePolicy(noFlag).policy.allow, ["from/env"]);

	const noEnv = sources({
		readPolicyFile: () => ({ ok: true as const, text: "from/policy-file" }),
		readAgentFile: () => ({ ok: true as const, text: '{"allow":["from/agent-file"]}' }),
	});
	const r = resolvePolicy(noEnv);
	assert.deepEqual(r.policy.allow, ["from/policy-file"]);
	assert.equal(r.policy.origin, "policy-file");
});

test("nothing configured is inert and is not reported as a problem", () => {
	const r = resolvePolicy(sources());
	assert.equal(r.policy.origin, "none");
	assert.deepEqual(r.problems, []);
	assert.equal(r.missing, false);
});

test("mode: CLI/env override beats the file, and the file beats the default", () => {
	assert.equal(
		resolvePolicy(sources({ env: { PI_MODEL_ALLOW: "a", PI_MODEL_PIN_MODE: "warn" } })).policy.mode,
		"warn",
	);
	assert.equal(
		resolvePolicy(sources({ env: { PI_MODEL_ALLOW: "a", PI_MODEL_PIN_MODE: "warn" }, flagMode: "enforce" }))
			.policy.mode,
		"enforce",
		"the flag is more specific than the environment",
	);
	assert.equal(resolvePolicy(sources({ env: { PI_MODEL_ALLOW: "a" } })).policy.mode, "enforce");
	assert.equal(
		resolvePolicy(sources({ readPolicyFile: () => "a", env: { PI_MODEL_PIN_MODE: "shout" } })).policy.mode,
		"enforce",
		"an unknown mode falls back to the default rather than being invented",
	);
});

test("an unusable agent file is a reported problem, not a silent inert", () => {
	// The regression: "fail-open, loudly" was fail-open silently — the parse error
	// was stored in `source` and the operator was told "no allowlist configured".
	const r = resolvePolicy(sources({ readAgentFile: () => ({ ok: true as const, text: "{oops" }) }));
	assert.equal(r.policy.origin, "none");
	assert.equal(r.problems.length, 1);
	assert.match(r.problems[0], /model-pin\.json is unusable/);
	assert.match(r.problems[0], /JSON/);
});

test("a configured-but-empty source is reported, because it is usually a typo", () => {
	const r = resolvePolicy(sources({ env: { PI_MODEL_ALLOW: " , " } }));
	assert.equal(r.problems.length, 1);
	assert.match(r.problems[0], /PI_MODEL_ALLOW is set but contains no patterns/);
});

test("PI_MODEL_PIN_REQUIRED=1: no policy is `missing`, and the agent file cannot supply one", () => {
	// An agent-writable file must not be able to shape a policy the operator
	// declared mandatory — the same lesson as the agent-writable exec allowlist.
	const r = resolvePolicy(
		sources({
			env: { PI_MODEL_PIN_REQUIRED: "1" },
			readAgentFile: () => ({ ok: true as const, text: '{"allow":["*"]}' }),
		}),
	);
	assert.equal(r.missing, true);
	assert.equal(r.policy.origin, "none");
	assert.match(r.problems[0], /PI_MODEL_PIN_REQUIRED=1/);
	assert.match(r.problems[0], /agent-dir file is not used/);
});

test("PI_MODEL_PIN_REQUIRED=1 is satisfied by env or by the read-only policy file", () => {
	for (const s of [
		sources({ env: { PI_MODEL_PIN_REQUIRED: "1", PI_MODEL_ALLOW: "a/b" } }),
		sources({ env: { PI_MODEL_PIN_REQUIRED: "1" }, readPolicyFile: () => ({ ok: true as const, text: "a/b" }) }),
	]) {
		const r = resolvePolicy(s);
		assert.equal(r.missing, false);
		assert.deepEqual(r.policy.allow, ["a/b"]);
	}
});

test("the required flag is `1` after trimming: no other spelling is a mandate", () => {
	for (const value of ["0", "true", "yes", "", "1x", "enforce"]) {
		const r = resolvePolicy(
			sources({ env: { PI_MODEL_PIN_REQUIRED: value }, readAgentFile: () => ({ ok: true as const, text: '{"allow":["x"]}' }) }),
		);
		assert.equal(r.missing, false, `PI_MODEL_PIN_REQUIRED=${JSON.stringify(value)} must not be a mandate`);
	}
	// Whitespace is trimmed rather than rejected: a compose value written as
	// `PI_MODEL_PIN_REQUIRED= 1 ` still means "mandatory", and silently ignoring it
	// would be the failure this flag exists to prevent.
	const padded = resolvePolicy(
		sources({ env: { PI_MODEL_PIN_REQUIRED: " 1 " }, readAgentFile: () => ({ ok: true as const, text: '{"allow":["x"]}' }) }),
	);
	assert.equal(padded.missing, true);
});

test("the fleet wiring this repo ships resolves to exactly three patterns, enforce", () => {
	// What compose sets for every agent, resolved end to end.
	const r = resolvePolicy(
		sources({
			env: { PI_MODEL_ALLOW: FLEET.join(","), PI_MODEL_PIN_REQUIRED: "1" },
		}),
	);
	assert.equal(r.missing, false);
	assert.deepEqual(r.policy.allow, FLEET);
	assert.equal(r.policy.mode, "enforce");
	assert.equal(r.policy.origin, "env");
	for (const ref of FLEET) assert.equal(isAllowed(r.policy.allow, model(ref)), true);
});
