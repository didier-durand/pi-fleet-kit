#!/usr/bin/env bash
# The fleet invariant behind whitelist-models (docs/whitelist-models.md §8):
# every agent must (a) load the extension, (b) carry a required policy, and
# (c) have its OWN --model allowed by that policy. (c) is the lockout guard —
# a policy that misses a model an agent runs takes that agent's model away at
# startup, and no unit test can see it because it is a property of the wiring,
# not of the matcher.
#
# The match is evaluated by the extension's own src/policy.ts, not by a
# re-implementation here: a checker that disagrees with the runtime is worse
# than no checker.
#
# Usage: check-model-allowlist.sh [compose-file] [dotenv-file]
set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE="${1:-$REPO_DIR/compose.yml}"
DOTENV="${2:-$REPO_DIR/.env}"

[[ -f "$COMPOSE" ]] || { echo "error: no compose file: $COMPOSE" >&2; exit 1; }
[[ -f "$DOTENV" ]] || { echo "error: no .env: $DOTENV" >&2; exit 1; }

echo "::group::compose.yml: every agent loads whitelist-models with a policy that allows its own model"

# service -> allowlist | model-var | extension-loaded | required
ROWS="$(awk '
  /^volumes:/ { sec = "volumes"; next }
  sec != "volumes" && /^  [a-z0-9-]+:$/ {
    if (svc != "" && ws) printf "%s\t%s\t%s\t%d\t%d\n", svc, allow[svc], mvar[svc], ext[svc], req[svc]
    svc = $1; sub(/:$/, "", svc); ws = 0
    allow[svc] = ""; mvar[svc] = ""; ext[svc] = 0; req[svc] = 0
    next
  }
  sec != "volumes" && svc != "" {
    if ($0 ~ ("pi-agents/" svc ":")) ws = 1
    if ($0 ~ /- PI_MODEL_ALLOW=/)            { allow[svc] = $0; sub(/^.*PI_MODEL_ALLOW=/, "", allow[svc]) }
    if ($0 ~ /- PI_MODEL_PIN_REQUIRED=1/)    req[svc] = 1
    if ($0 ~ /repo-extensions\/whitelist-models\/whitelist-models\.ts/) ext[svc] = 1
    if ($0 ~ /--model.*PI_FLEET_MODEL_[0-9]+/ && match($0, /PI_FLEET_MODEL_[0-9]+/)) mvar[svc] = substr($0, RSTART, RLENGTH)
  }
  END { if (svc != "" && ws) printf "%s\t%s\t%s\t%d\t%d\n", svc, allow[svc], mvar[svc], ext[svc], req[svc] }
' "$COMPOSE")"

[[ -n "$ROWS" ]] || { echo "  FAIL: no agent services parsed" >&2; echo "::endgroup::"; echo "model-allowlist: FAILED" >&2; exit 1; }

VIOLATIONS=""
AGENTS=0
while IFS=$'\t' read -r svc allow mvar ext req; do
  AGENTS=$((AGENTS + 1))
  if [[ "$ext" != "1" ]]; then
    VIOLATIONS+="  FAIL: $svc: does not load /repo-extensions/whitelist-models/whitelist-models.ts"$'\n'
    continue
  fi
  if [[ "$req" != "1" ]]; then
    VIOLATIONS+="  FAIL: $svc: loads whitelist-models but does not set PI_MODEL_PIN_REQUIRED=1 (a missing policy would be silent)"$'\n'
  fi
  if [[ -z "$allow" ]]; then
    VIOLATIONS+="  FAIL: $svc: loads whitelist-models but declares no PI_MODEL_ALLOW"$'\n'
    continue
  fi
  if [[ -z "$mvar" ]]; then
    VIOLATIONS+="  FAIL: $svc: no --model PI_FLEET_MODEL_N found - the lockout guard cannot be evaluated"$'\n'
    continue
  fi
  # resolve ${VAR} against .env — the same file compose reads
  model="$(grep -E "^${mvar}=" "$DOTENV" | tail -1 | cut -d= -f2- || true)"
  if [[ -z "$model" ]]; then
    VIOLATIONS+="  FAIL: $svc: $mvar is not defined in $(basename "$DOTENV")"$'\n'
    continue
  fi
  # the allowlist may itself be written as ${VAR,...}: expand exactly as compose
  # would, and name any variable that does not resolve — a silently-dropped
  # variable is how a policy shrinks without anyone editing it.
  EXPANDED="$(MODEL_ALLOW="$allow" node --env-file="$DOTENV" -e '
    const raw = process.env.MODEL_ALLOW ?? "";
    const missing = [];
    const out = raw.replace(/\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}/g, (_m, name, dflt) => {
      const v = process.env[name] ?? dflt;
      if (v === undefined) { missing.push(name); return ""; }
      return v;
    });
    console.log(out);
    console.log(missing.join(","));')"
  expanded="$(sed -n 1p <<< "$EXPANDED")"
  unresolved="$(sed -n 2p <<< "$EXPANDED")"
  if [[ -n "$unresolved" ]]; then
    VIOLATIONS+="  FAIL: $svc: PI_MODEL_ALLOW names undefined variable(s): $unresolved"$'\n'
    continue
  fi
  verdict="$(MODEL_LIST="$expanded" MODEL_ID="$model" node --env-file="$DOTENV" --input-type=module -e '
    import { isAllowed, matchingPatterns, refToModel } from "'"$REPO_DIR"'/extensions/whitelist-models/src/policy.ts";
    const patterns = (process.env.MODEL_LIST ?? "").split(/[,\s]+/).filter(Boolean);
    const ref = process.env.MODEL_ID ?? "";
    if (!patterns.length) { console.log("EMPTY"); process.exit(0); }
    const hits = matchingPatterns(patterns, ref);
    console.log(hits.length ? "OK " + hits.join(",") : "NO");')"
  case "$verdict" in
    OK*) : ;;
    EMPTY) VIOLATIONS+="  FAIL: $svc: PI_MODEL_ALLOW expands to no patterns (unresolved variable?)"$'\n' ;;
    *) VIOLATIONS+="  FAIL: $svc: its own model $model ($mvar) is NOT allowed by [$expanded] - the agent would lose its model at startup"$'\n' ;;
  esac
done <<< "$ROWS"

if [[ -n "$VIOLATIONS" ]]; then
  printf '%s' "$VIOLATIONS" >&2
  echo "  checked $AGENTS agent service(s)" >&2
  echo "::endgroup::"
  echo "model-allowlist: FAILED" >&2
  exit 1
fi
echo "  OK: $AGENTS agent service(s) - whitelist-models loaded, policy required, every agent's own model allowed"
echo "::endgroup::"
echo "model-allowlist: ALL PASSED"
