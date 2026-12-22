#!/usr/bin/env bash
# List the fleet's AGENT services — one per line, sorted.
#
# "Agent" is defined by what the service IS, not by its name: a service that
# runs the sandbox image and mounts a workspace. That distinction matters as
# soon as the fleet grows infrastructure services with a pi- name (the per-team
# DinD daemons, pi-dind-1 / pi-dind-2): a `grep '^pi-'` filter would treat them
# as agents and try to prompt them.
#
# Usage:
#   utils/list-agents.sh [compose-file]     # default: ./compose.yml
#
# Used by the fleet test (which prompts every agent) and by the host setup
# steps (which create one exchange dir per agent). Registry/consistency keep
# their own awk: they already detect agents structurally (workspace mount).
set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE="${1:-$REPO_DIR/compose.yml}"
[[ -f "$COMPOSE" ]] || { echo "error: no compose file: $COMPOSE" >&2; exit 1; }

# Two backends, ONE definition (a service mounting a /workspace bind):
#   - docker available → `docker compose config` (authoritative: interpolation
#     resolved, profiles applied)
#   - otherwise (pre-commit hook, a laptop without docker) → the same rule
#     parsed from the YAML text with awk
if ! command -v docker >/dev/null 2>&1 || ! docker compose -f "$COMPOSE" config >/dev/null 2>&1; then
  awk '
    /^services:/ { f = 1; next }
    f && /^[^ #]/ { f = 0 }
    f && /^  [a-z0-9-]+:$/ { svc = $1; sub(/:$/, "", svc) }
    f && svc != "" && /pi-agents\/[a-z0-9-]+:\/workspace/ { print svc }
  ' "$COMPOSE" | sort -u
  exit 0
fi

docker compose -f "$COMPOSE" config --format json 2>/dev/null \
  | node -e '
    let s = "";
    process.stdin.on("data", (d) => (s += d)).on("end", () => {
      let cfg;
      try { cfg = JSON.parse(s); } catch { console.error("error: compose config is not valid JSON"); process.exit(1); }
      const services = cfg.services ?? {};
      const agents = [];
      for (const [name, svc] of Object.entries(services)) {
        const volumes = svc.volumes ?? [];
        // an agent mounts a workspace; infrastructure (jaeger, dind) does not
        const hasWorkspace = volumes.some((v) => typeof v === "object" && v.type === "bind" && v.target === "/workspace");
        if (hasWorkspace) agents.push(name);
      }
      console.log(agents.sort().join("\n"));
    });'
