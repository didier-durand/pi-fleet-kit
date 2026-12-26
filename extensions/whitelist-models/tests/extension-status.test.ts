/**
 * extension-status.test.ts — the only line whitelist-models ever shows.
 *
 * The rule it pins: silence at startup, and a RED line that PERSISTS when a violation
 * happens. The first version printed `models [enforce] 3 model patterns` permanently —
 * information the operator had just configured themselves — and a line that is always
 * present stops being read.
 */
import { test } from "node:test";
import assert from "node:assert/strict";
import activate from "../whitelist-models.ts";

const RED = "\x1b[31m";

interface Harness {
	statuses: string[];
	setModel: (m: unknown) => Promise<boolean>;
	handlers: Record<string, (e?: unknown, c?: unknown) => Promise<void>>;
	ctx: any;
	switchedTo: string[];
}

function harness(models: Array<{ provider: string; id: string }>, current: { provider: string; id: string }): Harness {
	const statuses: string[] = [];
	const switchedTo: string[] = [];
	const handlers: Record<string, (e?: unknown, c?: unknown) => Promise<void>> = {};
	const pi: any = {
		on: (e: string, h: any) => { handlers[e] = h; },
		appendEntry: () => {},
		registerCommand: () => {},
		registerFlag: () => {},
		getFlag: () => undefined,
		registerTool: () => () => {},
		setModel: async (m: any) => { switchedTo.push(`${m.provider}/${m.id}`); return true; },
	};
	const ctx: any = {
		hasUI: true,
		model: current,
		modelRegistry: { getAvailable: () => models },
		scopedModels: [],
		ui: {
			notify: () => {},
			setStatus: (_k: string, text: string | undefined) => { statuses.push(text ?? "(cleared)"); },
		},
	};
	activate(pi);
	return { statuses, setModel: pi.setModel, handlers, ctx, switchedTo };
}

const ALLOW = { provider: "openrouter", id: "z-ai/glm-5.3-flash" };

const CATALOGUE = [
	{ provider: "openrouter", id: "z-ai/glm-5.3-flash" },
	{ provider: "openrouter", id: "deepseek/deepseek-v4.1-flash-1017" },
	{ provider: "openrouter", id: "mistralai/mistral-5-nano" },
	{ provider: "openrouter", id: "anthropic/claude-opus-4" },
	{ provider: "openrouter", id: "openai/gpt-5" },
];

function plain(shown: string[]) {
	const handlers: Record<string, any> = {};
	const commands: Record<string, any> = {};
	const registry = { current: ALLOW as any };
	const pi: any = {
		on: (e: string, h: any) => { handlers[e] = h; },
		appendEntry: () => {}, registerFlag: () => {}, getFlag: () => undefined,
		registerTool: () => () => {},
		// a switch must be visible to the extension's own view of "current"
		setModel: async (m: any) => { registry.current = m; return true; },
		registerCommand: (n: string, d: any) => { commands[n] = d; },
	};
	activate(pi);
	return { handlers, commands, registry };
}

function plainCtx(shown: string[], registry?: { current: any }) {
	return {
		hasUI: true,
		// a snapshot would freeze the model at ctx-creation time, so a switch made by the
		// extension during session_start would never be visible to its own later reads
		get model() { return registry ? registry.current : ALLOW; },
		modelRegistry: { getAvailable: () => CATALOGUE },
		scopedModels: [],
		ui: { notify: (m: string) => shown.push(m), setStatus: () => {} },
	};
}
const OFF = { provider: "anthropic", id: "claude-opus-4" };

test("nothing is shown at startup when the current model is allowed", async () => {
	process.env.PI_MODEL_ALLOW = "openrouter/z-ai/glm-5.3-flash";
	const h = harness([ALLOW], ALLOW);
	await h.handlers.session_start({}, h.ctx);
	assert.deepEqual(h.statuses, [], "no startup line at all");
	assert.deepEqual(h.switchedTo, [], "and nothing to switch");
	delete process.env.PI_MODEL_ALLOW;
});

test("a violation shows a RED line naming what was refused and what replaced it", async () => {
	process.env.PI_MODEL_ALLOW = "openrouter/z-ai/glm-5.3-flash";
	const h = harness([ALLOW], OFF);
	await h.handlers.session_start({}, h.ctx);
	const line = h.statuses.at(-1) ?? "";
	assert.ok(line.startsWith(RED), `must be red: ${JSON.stringify(line)}`);
	assert.match(line, /anthropic\/claude-opus-4 refused → openrouter\/z-ai\/glm-5\.3-flash/);
	assert.equal(h.switchedTo.length, 1, "and the model was actually switched back");
	delete process.env.PI_MODEL_ALLOW;
});

test("the violation line PERSISTS through a later allowed switch", async () => {
	process.env.PI_MODEL_ALLOW = "openrouter/z-ai/glm-5.3-flash";
	const h = harness([ALLOW], OFF);
	await h.handlers.session_start({}, h.ctx);
	const before = h.statuses.length;
	// an allowed model select afterwards must not repaint the status line
	await h.handlers.model_select({ model: ALLOW, previousModel: OFF, source: "set" }, h.ctx);
	assert.equal(h.statuses.length, before, "no status update for an allowed model");
	assert.ok((h.statuses.at(-1) ?? "").includes(RED), "the red line is still there");
	delete process.env.PI_MODEL_ALLOW;
});

test("warn mode also paints red — the action differs, the violation does not", async () => {
	process.env.PI_MODEL_ALLOW = "openrouter/z-ai/glm-5.3-flash";
	process.env.PI_MODEL_PIN_MODE = "warn";
	const h = harness([ALLOW], OFF);
	await h.handlers.session_start({}, h.ctx);
	const line = h.statuses.at(-1) ?? "";
	assert.ok(line.startsWith(RED), "red in warn mode too");
	assert.match(line, /not allowed \(warn\) — allowed: openrouter\/z-ai\/glm-5\.3-flash/);
	assert.equal(h.switchedTo.length, 0, "warn never switches");
	delete process.env.PI_MODEL_ALLOW;
	delete process.env.PI_MODEL_PIN_MODE;
});

test("no allowed model available → red, and it says the session kept running", async () => {
	process.env.PI_MODEL_ALLOW = "openrouter/z-ai/glm-5.3-flash";
	const h = harness([OFF], OFF);   // the catalogue has nothing allowed
	await h.handlers.session_start({}, h.ctx);
	const line = h.statuses.at(-1) ?? "";
	assert.ok(line.startsWith(RED));
	assert.match(line, /NOT allowed and no allowed model available — still running it/);
	delete process.env.PI_MODEL_ALLOW;
});

test("`patterns` lists the configured rules, and nothing else", async () => {
	process.env.PI_MODEL_ALLOW = "openrouter/z-ai/*,openrouter/mistralai/*";
	const shown: string[] = [];
	const { handlers, commands, registry } = plain(shown);
	await handlers.session_start({}, plainCtx(shown, registry));
	await commands["whitelist-models"].handler("patterns", plainCtx(shown, registry));
	const text = shown.join("\n");
	assert.match(text, /patterns \(enforce, PI_MODEL_ALLOW\): openrouter\/z-ai\/\*, openrouter\/mistralai\/\*/);
	assert.doesNotMatch(text, /✓|✗/, "no catalogue in the patterns view");
	delete process.env.PI_MODEL_ALLOW;
});

test("`models` resolves the catalogue through the allowlist, marking each", async () => {
	process.env.PI_MODEL_ALLOW = "openrouter/z-ai/*,openrouter/mistralai/*";
	const shown: string[] = [];
	const { handlers, commands, registry } = plain(shown);
	const ctx = plainCtx(shown, registry);
	await handlers.session_start({}, ctx);
	await commands["whitelist-models"].handler("models", ctx);
	const text = shown.join("\n");
	assert.match(text, /openrouter: 5 available here · 2 allowed · 3 refused/, `got: ${text}`);
	assert.match(text, /✓ openrouter\/z-ai\/glm-5\.3-flash {2}← current/, "the current model is marked");
	assert.match(text, /✓ openrouter\/mistralai\/mistral-5-nano/);
	assert.match(text, /… 3 refused \(add `all` to list them\)/, "refused are counted, not dumped");
	assert.doesNotMatch(text, /✗ openrouter\/anthropic/, "and not listed without `all`");
	delete process.env.PI_MODEL_ALLOW;
});

test("`models all` lists the refused ones too, and the provider can be chosen", async () => {
	process.env.PI_MODEL_ALLOW = "openrouter/z-ai/*,openrouter/mistralai/*";
	const shown: string[] = [];
	const { handlers, commands, registry } = plain(shown);
	const ctx = plainCtx(shown, registry);
	await handlers.session_start({}, ctx);
	await commands["whitelist-models"].handler("models all", ctx);
	const text = shown.join("\n");
	assert.match(text, /✗ openrouter\/deepseek\/deepseek-v4\.1-flash-1017/, "a non-matching sibling is refused");
	assert.match(text, /✗ openrouter\/anthropic\/claude-opus-4/, `got: ${text}`);
	assert.match(text, /✗ openrouter\/openai\/gpt-5/);

	shown.length = 0;
	await commands["whitelist-models"].handler("models anthropic", plainCtx(shown, registry));
	assert.match(shown.join("\n"), /no model of provider 'anthropic' is available/, "a provider with no credentials says so");
	delete process.env.PI_MODEL_ALLOW;
});

test("`models` sorts, so the same policy always reads the same way", async () => {
	process.env.PI_MODEL_ALLOW = "openrouter/z-ai/*,openrouter/mistralai/*";
	const shown: string[] = [];
	const { handlers, commands, registry } = plain(shown);
	const ctx = plainCtx(shown, registry);
	await handlers.session_start({}, ctx);
	await commands["whitelist-models"].handler("models", ctx);
	const allowed = shown.join("\n").split("\n").filter((l) => l.startsWith("  ✓"));
	assert.deepEqual(
		allowed.map((l) => l.replace(/^\s+✓ /, "").replace(/ .*/, "")),
		["openrouter/mistralai/mistral-5-nano", "openrouter/z-ai/glm-5.3-flash"],
		"alphabetical, not registry order",
	);
	delete process.env.PI_MODEL_ALLOW;
});

test("with no policy at all, `models` says everything is allowed", async () => {
	delete process.env.PI_MODEL_ALLOW;
	const shown: string[] = [];
	const { handlers, commands, registry } = plain(shown);
	const ctx = plainCtx(shown, registry);
	await handlers.session_start({}, ctx);
	await commands["whitelist-models"].handler("models", ctx);
	assert.match(shown.join("\n"), /inactive — no allowlist, so all 5 openrouter models are allowed/);
});

test("the current model is identifiable even when it is the refused one", async () => {
	process.env.PI_MODEL_ALLOW = "openrouter/mistralai/*";
	const shown: string[] = [];
	const { handlers, commands, registry } = plain(shown);
	const ctx = plainCtx(shown, registry);
	await handlers.session_start({}, ctx);   // switches away, so force the marker case
	await commands["whitelist-models"].handler("models", ctx);
	const text = shown.join("\n");
	assert.match(text, /✓ openrouter\/mistralai\/mistral-5-nano {2}← current/, "the switched-to model is current");
	assert.doesNotMatch(text, /✗ openrouter\/z-ai/, "refusals stay hidden without `all`");
	delete process.env.PI_MODEL_ALLOW;
});

test("the allowlist is one command away, which is why no line is needed", async () => {
	process.env.PI_MODEL_ALLOW = "openrouter/z-ai/glm-5.3-flash,openrouter/mistralai/mistral-5-nano";
	const shown: string[] = [];
	const handlers: Record<string, any> = {};
	const commands: Record<string, any> = {};
	const pi: any = {
		on: (e: string, h: any) => { handlers[e] = h; },
		appendEntry: () => {}, registerFlag: () => {}, getFlag: () => undefined,
		registerTool: () => () => {}, setModel: async () => true,
		registerCommand: (n: string, d: any) => { commands[n] = d; },
	};
	const ctx: any = {
		hasUI: true, model: ALLOW,
		modelRegistry: { getAvailable: () => [ALLOW] }, scopedModels: [],
		ui: { notify: (m: string) => shown.push(m), setStatus: () => {} },
	};
	activate(pi);
	await handlers.session_start({}, ctx);
	await commands["whitelist-models"].handler("status", ctx);
	const text = shown.join("\n");
	assert.match(text, /openrouter\/z-ai\/glm-5\.3-flash/, "the list is printed on demand");
	assert.match(text, /openrouter\/mistralai\/mistral-5-nano/);
	assert.match(text, /\(allowed\)/, "and whether the current model is inside it");
	delete process.env.PI_MODEL_ALLOW;
});
