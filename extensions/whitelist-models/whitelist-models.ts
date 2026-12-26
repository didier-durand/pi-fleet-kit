/**
 * whitelist-models — restrict a Pi session to an allowlist of models.
 *
 * Enforcement is a guard, not a sandbox: on every model change that lands
 * outside the allowlist the extension switches back and says why. It catches
 *
 *   - `/model provider/id`, `Ctrl+P` cycling, `pi.setModel()` from another
 *     extension and RPC `set_model` → via the `model_select` event;
 *   - the startup model (`--model`, `PI_MODEL`, session restore) → checked in
 *     `session_start` against `ctx.model`.
 *
 * What it cannot do: stop a process that never loads this extension, or reach a
 * provider whose credentials are present. The boundary that actually holds is
 * credential scoping per agent (docs/whitelist-models.md §7); this is the
 * policy layer on top — fast refusal, clear message, audit trail.
 *
 * Where the list lives (first hit wins — see src/policy.ts):
 *   1. --model-allow "a,b,c"             one run
 *   2. PI_MODEL_ALLOW                    compose.yml, per agent (the fleet channel)
 *   3. /fleet-policy/models.allow        read-only mount, when present
 *   4. <agent-dir>/model-pin.json        interactive convenience; NOT used when
 *                                        PI_MODEL_PIN_REQUIRED=1 (agent-writable)
 *
 * Command: /whitelist-models [status | check <ref> | reload]
 */

import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import {
	INERT,
	type ModelRef,
	type Policy,
	type ReadResult,
	isAllowed,
	matchingPatterns,
	refOf,
	resolvePolicy,
} from "./src/policy.ts";

const POLICY_FILE = "/fleet-policy/models.allow";

const agentDir = () => process.env.PI_CODING_AGENT_DIR?.trim() || join(homedir(), ".pi", "agent");

/**
 * `undefined` = the file is not there (a normal state). `ok: false` = it is there
 * and unreadable, which is a problem to report and never a pattern list.
 */
const readIfExists = (path: string): ReadResult | undefined => {
	if (!existsSync(path)) return undefined;
	try {
		return { ok: true, text: readFileSync(path, "utf8") };
	} catch (err) {
		return { ok: false, error: (err as Error).message };
	}
};

export default function (pi: ExtensionAPI) {
	let policy: Policy = INERT;
	let applying = false;
	let violations = 0;
	let lastStatus = "";
	/** Problems from the last resolve(), surfaced to the operator once per session. */
	let problems: string[] = [];
	let missing = false;

	const notify = (ctx: any, text: string, level: "info" | "warning" | "error") => {
		if (ctx?.hasUI) ctx.ui.notify(text, level);
	};

	const entry = (data: Record<string, unknown>) => {
		pi.appendEntry("whitelist-models", { ...data, mode: policy.mode, at: Date.now() });
	};

	const RED = "\x1b[31m";
	const RESET = "\x1b[0m";
	const setStatus = (ctx: any, text: string) => {
		if (!ctx?.hasUI) return;
		lastStatus = text;
		ctx.ui.setStatus("whitelist-models", text);
	};
	/** The only line this extension ever shows: a violation, in red, and it persists —
	 *  an attribution failure that vanishes on the next model switch is a failure nobody
	 *  remembers. Counted, so a repeat offender is visible at a glance. */
	const setViolation = (ctx: any, text: string) => {
		const many = violations > 1 ? ` (${violations} violations this session)` : "";
		setStatus(ctx, `${RED}${text}${many}${RESET}`);
	};

	const resolve = (): void => {
		const agentPath = join(agentDir(), "model-pin.json");
		const r = resolvePolicy({
			flagAllow: pi.getFlag("model-allow") as string | undefined,
			flagMode: pi.getFlag("model-pin-mode") as string | undefined,
			env: process.env,
			readPolicyFile: () => readIfExists(POLICY_FILE),
			readAgentFile: () => readIfExists(agentPath),
			policyFilePath: POLICY_FILE,
			agentFilePath: agentPath,
		});
		policy = r.policy;
		problems = r.problems;
		missing = r.missing;
		// A policy that could not be built must never be reported as "no policy":
		// an unreadable file and an absent one are different conditions.
		for (const problem of r.problems) {
			entry({ event: r.missing ? "missing-policy" : "config-problem", detail: problem });
		}
	};

	const available = (ctx: any): any[] => {
		try {
			const fromRegistry = ctx?.modelRegistry?.getAvailable?.();
			if (Array.isArray(fromRegistry) && fromRegistry.length) return fromRegistry;
		} catch {
			/* fall through to the session scope */
		}
		const scoped = ctx?.scopedModels;
		if (Array.isArray(scoped) && scoped.length) return scoped.map((s: any) => s.model).filter(Boolean);
		return [];
	};

	const firstAllowed = (ctx: any): any | undefined => available(ctx).find((m) => isAllowed(policy.allow, m as ModelRef));

	const revertTo = async (ctx: any, target: any, ref: string, why: string): Promise<void> => {
		applying = true;
		try {
			const ok = await pi.setModel(target);
			entry({ event: "violation", action: ok ? "reverted" : "unreverted", to: refOf(target as ModelRef), why });
			notify(
				ctx,
				ok
					? `whitelist-models: ${why} — switched to ${refOf(target as ModelRef)}`
					: `whitelist-models: ${why} — could not switch to ${refOf(target as ModelRef)}`,
				ok ? "warning" : "error",
			);
			setViolation(ctx, `models: ${ref} refused → ${refOf(target as ModelRef)}`);
		} finally {
			applying = false;
		}
	};

	/**
	 * The one place a violation is handled, so the audit entry can never claim a
	 * block that did not happen: `warned`, `reverted` and `unreverted` are
	 * distinct actions, and only the second one means the model changed.
	 */
	const guard = async (ctx: any, model: any, previous: any, source: string): Promise<void> => {
		if (!policy.allow.length || !model) return;
		if (isAllowed(policy.allow, model as ModelRef)) return;

		violations += 1;
		const ref = refOf(model as ModelRef);
		entry({ event: "violation", action: policy.mode === "warn" ? "warned" : "pending", model: ref, source });

		if (policy.mode === "warn") {
			setViolation(ctx, `models: ${ref} not allowed (warn) — allowed: ${policy.allow.join(", ")}`);
			notify(ctx, `whitelist-models (warn): ${ref} is not allowed`, "warning");
			return;
		}

		const target = previous && isAllowed(policy.allow, previous as ModelRef) ? previous : firstAllowed(ctx);
		if (!target) {
			entry({ event: "violation", action: "unreverted", model: ref, source, detail: "no allowed model is available" });
			setViolation(ctx, `models: ${ref} NOT allowed and no allowed model available — still running it`);
			notify(ctx, `whitelist-models: ${ref} is not allowed and no allowed model is available`, "error");
			return;
		}
		await revertTo(ctx, target, ref, `${ref} is not allowed`);
	};

	pi.registerFlag("model-allow", {
		description: "Comma-separated model allowlist for this run (patterns on provider/id or id)",
		type: "string",
		default: "",
	});
	pi.registerFlag("model-pin-mode", {
		description: "warn | enforce (default enforce)",
		type: "string",
		default: "",
	});

	pi.registerCommand("whitelist-models", {
		description: "Model allowlist: status | check <ref> | reload",
		handler: async (args, ctx) => {
			const parts = String(args ?? "").trim().split(/\s+/).filter(Boolean);
			const sub = parts[0] ?? "status";

			if (sub === "check") {
				const ref = parts[1] ?? (ctx.model ? refOf(ctx.model as ModelRef) : "");
				if (!ref) {
					ctx.ui.notify("usage: /whitelist-models check <provider/modelId | model-id>", "warning");
					return;
				}
				if (!policy.allow.length) {
					ctx.ui.notify(`${ref}: allowed (no allowlist: everything is allowed)`, "info");
					return;
				}
				const hits = matchingPatterns(policy.allow, ref);
				ctx.ui.notify(
					hits.length
						? `${ref}: allowed by ${hits.join(", ")} (${policy.mode}, ${policy.source})`
						: `${ref}: NOT allowed (${policy.mode}, ${policy.source})`,
					hits.length ? "info" : "warning",
				);
				return;
			}

			if (sub === "reload") {
				resolve();
				ctx.ui.notify(
					policy.allow.length
						? `whitelist-models reloaded: ${policy.allow.join(", ")} (${policy.mode}, ${policy.source})`
						: `whitelist-models reloaded: no allowlist — inactive`,
					policy.allow.length ? "info" : "warning",
				);
				if (policy.allow.length && ctx.model) await guard(ctx, ctx.model, undefined, "reload");
				return;
			}

			// `patterns` — the configured rules, nothing else. Useful when tuning a glob.
			if (sub === "patterns") {
				ctx.ui.notify(
					policy.allow.length
						? `whitelist-models patterns (${policy.mode}, ${policy.source}): ${policy.allow.join(", ")}`
						: "whitelist-models patterns: none — the extension is inactive",
					policy.allow.length ? "info" : "warning",
				);
				return;
			}

			// `models [provider] [all]` — the catalogue of one provider, resolved through the
			// allowlist, so the question "what may I actually use?" has an answer. Default
			// provider: openrouter (the fleet's only one); `all` also lists what is refused.
			if (sub === "models") {
				const provider = parts[1] && parts[1] !== "all" ? parts[1] : "openrouter";
				const showAll = parts.includes("all");
				const catalogue = available(ctx).filter((m: any) => String(m?.provider ?? "") === provider);
				if (!catalogue.length) {
					ctx.ui.notify(
						`whitelist-models: no model of provider '${provider}' is available here (credentials?)`,
						"warning",
					);
					return;
				}
				const currentRef = ctx.model ? refOf(ctx.model as ModelRef) : "";
				// Sorted, so the same policy always reads the same way — registry order is not
				// an order, and a list that reshuffles is a list nobody compares across runs.
				const allowedSet = catalogue
					.filter((m: any) => isAllowed(policy.allow, m as ModelRef))
					.map((m: any) => refOf(m as ModelRef))
					.sort();
				const refused = catalogue
					.filter((m: any) => !isAllowed(policy.allow, m as ModelRef))
					.map((m: any) => refOf(m as ModelRef))
					.sort();
				const mark = (ref: string) => (ref === currentRef ? "  ← current" : "");
				const lines: string[] = [];
				if (!policy.allow.length) {
					lines.push(
						`whitelist-models: inactive — no allowlist, so all ${catalogue.length} ${provider} models are allowed`,
					);
				} else {
					lines.push(
						`whitelist-models [${policy.mode}] ${provider}: ${catalogue.length} available here · ` +
							`${allowedSet.length} allowed · ${refused.length} refused`,
					);
				}
				for (const ref of allowedSet) lines.push(`  ✓ ${ref}${mark(ref)}`);
				if (showAll) {
					// a provider catalogue can be 50 deep; a notification nobody can read is
					// the same as no notification
					const cap = 40;
					for (const ref of refused.slice(0, cap)) lines.push(`  ✗ ${ref}${mark(ref)}`);
					if (refused.length > cap) lines.push(`  … ${refused.length - cap} more refused`);
				} else if (refused.length) {
					lines.push(`  … ${refused.length} refused (add \`all\` to list them)`);
				}
				// the current model must be identifiable even when it is the refused one
				if (currentRef && !allowedSet.includes(currentRef) && !showAll) {
					lines.push(`  ✗ ${currentRef}  ← current (NOT allowed)`);
				}
				ctx.ui.notify(lines.join("\n"), allowedSet.length || !policy.allow.length ? "info" : "warning");
				return;
			}

			const current = ctx.model ? refOf(ctx.model as ModelRef) : "unknown";
			if (!policy.allow.length) {
				ctx.ui.notify(
					`whitelist-models: inactive — no allowlist in --model-allow, PI_MODEL_ALLOW, ${POLICY_FILE} or ` +
						`${join(agentDir(), "model-pin.json")} | current ${current}`,
					"warning",
				);
				return;
			}
			const ok = isAllowed(policy.allow, ctx.model as ModelRef);
			ctx.ui.notify(
				`whitelist-models [${policy.mode}] from ${policy.source}: ${policy.allow.join(", ")} | ` +
					`current ${current} ${ok ? "(allowed)" : "(NOT allowed)"} | ${violations} violation(s)`,
				ok ? "info" : "warning",
			);
		},
	});

	pi.on("session_start", async (_event, ctx) => {
		resolve();

		for (const problem of problems) {
			notify(ctx, `whitelist-models: ${problem}`, missing ? "error" : "warning");
		}

		if (!policy.allow.length) {
			if (!problems.length) {
				// installing the extension must not change behaviour until policy exists
				notify(ctx, "whitelist-models: no allowlist configured — inactive", "info");
			}
			return;
		}

		// No startup status line. A permanent "3 model patterns" told the operator
		// nothing they did not already configure, and a line that is always present
		// stops being read. The allowlist is one command away: /whitelist-models.
		await guard(ctx, ctx.model, undefined, "startup");
	});

	pi.on("model_select", async (event, ctx) => {
		if (applying || !policy.allow.length) return;
		await guard(ctx, event.model, event.previousModel, event.source);
	});

	pi.on("session_shutdown", async (_event, ctx) => {
		// the UI outlives the session: a status left behind would claim a pin that
		// no longer exists after /new or a shutdown.
		if (ctx?.hasUI && lastStatus) ctx.ui.setStatus("whitelist-models", undefined);
		lastStatus = "";
	});
}
