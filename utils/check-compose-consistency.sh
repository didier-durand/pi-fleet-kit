#!/usr/bin/env bash
# Consistency checker for compose.yml's agent wiring (called by the
# message-agent-skill-check workflow and the pre-commit hook).
#
# House invariant: the agent name is defined ONCE per service (the service
# key) and every derived identity must agree with it. Per pi-* service:
#   1. Pi-home named volume <name>-home mounted at /home/pi/.pi/agent,
#      and declared in the top-level volumes: block
#   2. workspace bind-mount pi-agents/<name>
#   3. PI_OBS_RESOURCE_SERVICE exactly pi-agent-<name>
#   4. skill mounts == --skill flags (set equality)
#   5. mailbox bridge: - PI_MAILBOX=1 present, and - PI_TRIGGER_DIR=
#      NEVER declared anywhere (the entrypoint derives the mail dir from
#      the identity; a declared PI_TRIGGER_DIR contradicts that)
#   6. restart: PI_RESTART_TOOL=1 requires exactly one PI_RESTART_ALLOWED_FROM —
#      who may ask for a restart is a declared answer, not a default
#   6. Telegram bridge (docs/telegram-bridge.md): the default is
#      volume-native (no token in compose at all). IF a service maps
#      TELEGRAM_BOT_TOKEN, it must come from TELEGRAM_BOT_TOKEN_PI_<ITS OWN
#      AGENT>; a BARE "- TELEGRAM_BOT_TOKEN" passthrough and a foreign
#      agent's variable are both cross-wiring (one bot, two agents, cursors
#      fighting) and are refused
# Line-based (awk) like gen-fleet-registry.sh - no YAML dependency.
# The per-agent validations run in END (the top-level volumes: block is
# at the END of the file - declared[] is only complete there).

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE="${1:-$REPO_DIR/compose.yml}"

[[ -f "$COMPOSE" ]] || { echo "error: no compose file: $COMPOSE" >&2; exit 1; }

step() { echo "::group::$1"; }
end_group() { echo "::endgroup::"; }

step "compose.yml: agent identity consistency (name defined once, derived everywhere)"
VIOLATIONS="$(awk -v COUNTS=/tmp/.consistency-counts '
  /^volumes:/ { sec = "volumes"; next }
  sec != "volumes" && /^  [a-z0-9-]+:$/ {
    if (svc != "") { order[++n] = svc }
    svc = $1; sub(/:$/, "", svc)
    home[svc] = 0; ws[svc] = 0; res[svc] = 0
    mailbox[svc] = 0; trigger[svc] = 0
    restart_tool[svc] = 0; restart_from[svc] = 0
    tg_x[svc] = 0; tg_own[svc] = 0; tg_bare[svc] = 0; tg_foreign[svc] = 0
    skills_m[svc] = ""; skills_f[svc] = ""
    dind_net[svc] = 0; proxy_net[svc] = 0
    proxy_wired[svc] = 0; host_root[svc] = 0; dind_marker[svc] = 0
    proxy_svc[svc] = 0; proxy_target[svc] = ""; grant_decl[svc] = ""
  }
  sec == "volumes" && /^  [a-z0-9-]+-home:$/ {
    line = $1; sub(/:$/, "", line); declared[line] = 1
    next
  }
  sec != "volumes" && svc != "" {   # agents are detected by their /workspace mount (ws below)
    line = $0
    if (line ~ ("[ -]" svc "-home:/home/pi/.pi/agent")) home[svc]++
    if (line ~ ("pi-agents/" svc ":")) ws[svc]++
    if (line ~ ("PI_OBS_RESOURCE_SERVICE=pi-agent-" svc "$")) res[svc]++
    if (line ~ /- PI_MAILBOX=1/) mailbox[svc]++
    if (line ~ /- PI_TRIGGER_DIR=/) trigger[svc]++
    if (line ~ /- PI_RESTART_TOOL=1/) restart_tool[svc]++
    if (line ~ /- PI_RESTART_ALLOWED_FROM=/) restart_from[svc]++
    if (line ~ /^ *x-telegram: /) tg_x[svc]++
    norm = toupper(svc); gsub(/-/, "_", norm)
    if (line ~ ("TELEGRAM_BOT_TOKEN_" norm)) tg_own[svc]++
    if (line ~ /- TELEGRAM_BOT_TOKEN$/) tg_bare[svc]++
    if (line ~ /TELEGRAM_BOT_TOKEN_PI_/ && line !~ ("TELEGRAM_BOT_TOKEN_" norm)) tg_foreign[svc]++
    # network membership is the CAPABILITY (docs/host-proxy.md): the guard derives
    # its profile from DOCKER_HOST, which the agent controls, so reaching both a
    # dind daemon and a proxy would let it choose its own profile
    if (line ~ /^ *- dind-[0-9]+-net/) dind_net[svc]++
    if (line ~ /^ *- proxy-([0-9]+|workers)-net/) proxy_net[svc]++
    if (line ~ /DOCKER_HOST=tcp:\/\/pi-docker-proxy-/) proxy_wired[svc]++
    if (line ~ /^ *- CONTAINERS=1/) proxy_svc[svc]++
    if (svc ~ /^pi-docker-proxy-/ && line ~ /^ *- [A-Z_]+=1/) {
      k = line; sub(/^ *- /, "", k); sub(/=1.*/, "", k)
      pgrant[svc] = (pgrant[svc] == "" ? k : pgrant[svc] "|" k)
    }
    if (line ~ /DOCKER_HOST=tcp:\/\/pi-docker-proxy-/) {
      t = line; sub(/.*pi-docker-proxy-/, "", t); sub(/:.*/, "", t); proxy_target[svc] = t
    }
    if (line ~ /^ *- PI_PROXY_GRANT=/) { g = line; sub(/^ *- PI_PROXY_GRANT=/, "", g); grant_decl[svc] = g }
    if (line ~ /^ *- (SECRETS|SWARM|SYSTEM|PLUGINS|AUTH)=1/) proxy_danger[svc]++
    if (line ~ /^ *- BUILD=1/) proxy_build[svc]++
    if (line ~ /PI_HOST_AGENTS_ROOT=/) host_root[svc]++
    if (line ~ /- PI_DIND=1/) dind_marker[svc]++
    rest = line
    while (match(rest, /--skill", "\/repo-skills\/[a-z0-9-]+"/)) {
      s = substr(rest, RSTART, RLENGTH)
      sub(/^.*repo-skills\//, "", s); sub(/"$/, "", s)
      skills_f[svc] = (skills_f[svc] == "" ? s : skills_f[svc] "|" s)
      rest = substr(rest, RSTART + RLENGTH)
    }
    rest = line
    while (match(rest, /skills\/[a-z0-9-]+:\/repo-skills\//)) {
      s = substr(rest, RSTART, RLENGTH)
      sub(/^[^:]*skills\//, "", s); sub(/:\/repo-skills.*$/, "", s)
      skills_m[svc] = (skills_m[svc] == "" ? s : skills_m[svc] "|" s)
      rest = substr(rest, RSTART + RLENGTH)
    }
  }
  function sorted(csv,   a, i, j, t, out) {
    m = split(csv, a, "|")
    for (i = 2; i <= m; i++)
      for (j = i; j > 1 && a[j - 1] > a[j]; j--) { t = a[j - 1]; a[j - 1] = a[j]; a[j] = t }
    out = ""
    for (i = 1; i <= m; i++) out = (out == "" ? a[i] : out "|" a[i])
    return out
  }
  END {
    if (svc != "") order[++n] = svc   # the last service has no successor to flush it
    v = 0
    for (k = 1; k <= n; k++) {
      svc = order[k]
      # the docker proxies are not agents (no workspace) but their grant is a
      # security surface: check it before the agent-only gate
      if (svc ~ /^pi-docker-proxy-/) {
        # record the grant for the agents pointing at this proxy
        proxy_of[svc] = ""
        if (proxy_danger[svc] > 0) { print svc ": proxy grants a security-critical API section (SECRETS/SWARM/SYSTEM/PLUGINS/AUTH) - docs/host-proxy.md keeps those at 0"; v++ }
        if (proxy_build[svc] > 0) { print svc ": proxy grants BUILD=1 but the guard refuses docker build in this profile - the two must agree (docs/host-proxy.md)"; v++ }
        if (proxy_svc[svc] == 0) { print svc ": proxy declares no CONTAINERS=1 - a proxy that exposes nothing is a misconfiguration"; v++ }
        continue
      }
      if (ws[svc] == 0) continue   # not an agent (infra has no workspace)
      norm = toupper(svc); gsub(/-/, "_", norm)   # per-service: pi-personal -> PI_PERSONAL
      total++
      if (home[svc] != 1) { print svc ": Pi-home mount must be exactly <name>-home:/home/pi/.pi/agent (found " home[svc] ")"; v++ }
      key = svc "-home"
      if (!(key in declared)) { print svc ": named volume " key " is not declared in the top-level volumes: block"; v++ }
      if (res[svc] != 1) { print svc ": PI_OBS_RESOURCE_SERVICE must be exactly pi-agent-" svc " (found " res[svc] ")"; v++ }
      if (mailbox[svc] > 1) { print svc ": PI_MAILBOX=1 declared more than once"; v++ }
      if (trigger[svc] > 0) { print svc ": PI_TRIGGER_DIR is derived by the entrypoint and must never be declared in compose"; v++ }
      # A restart capability without a stated "who may ask" is a capability whose
      # answer lives in a default. Declare it, once per agent, every time.
      if (restart_tool[svc] > 0 && restart_from[svc] != 1) { print svc ": PI_RESTART_TOOL=1 requires exactly one PI_RESTART_ALLOWED_FROM (who may ask for a restart, docs/restart.md R16)"; v++ }
      if (sorted(skills_m[svc]) != sorted(skills_f[svc])) { print svc ": skill mounts (" skills_m[svc] ") != --skill flags (" skills_f[svc] ") (as sets)"; v++ }
      if (tg_bare[svc] > 0) { print svc ": bare \"- TELEGRAM_BOT_TOKEN\" passthrough is forbidden - map it from TELEGRAM_BOT_TOKEN_" norm " (docs/telegram-bridge.md)"; v++ }
      if (tg_own[svc] > 0 && tg_x[svc] == 0) { print svc ": maps a Telegram token but declares no x-telegram profile"; v++ }
      if (tg_foreign[svc] > 0) { print svc ": maps TELEGRAM_BOT_TOKEN from another agent variable - cross-wiring two agents onto one bot (docs/telegram-bridge.md)"; v++ }
      if (proxy_wired[svc] > 0) {
        want = proxy_target[svc]
        # the agent must be on the network of the proxy it points at
        if (want == "workers") {
          if (proxy_net[svc] == 0) { print svc ": points at the worker-pool proxy but is not on proxy-workers-net"; v++ }
        } else if (want ~ /^[0-9]+$/) {
          if (proxy_net[svc] == 0) { print svc ": points at pi-docker-proxy-" want " but is not on proxy-" want "-net"; v++ }
        }
        if (grant_decl[svc] == "") { print svc ": is wired to a proxy but declares no PI_PROXY_GRANT - the guard would refuse every verb (docs/host-proxy.md)"; v++ }
      }
      if (proxy_wired[svc] > 0 && host_root[svc] == 0) { print svc ": is wired to a docker proxy but declares no PI_HOST_AGENTS_ROOT - the guard cannot resolve host paths and will refuse every bind (docs/host-proxy.md)"; v++ }
      if (proxy_wired[svc] > 0 && dind_marker[svc] > 0) { print svc ": is wired to a docker proxy but still claims PI_DIND=1 - a capability marker that lies is worse than none"; v++ }
      if (dind_net[svc] > 0 && proxy_net[svc] > 0) { print svc ": is on BOTH a dind network and a proxy network - it could pick its own guard profile by choosing DOCKER_HOST (docs/host-proxy.md)"; v++ }
    }
    # second pass: the declared grant must equal the real grant of the proxy —
    # otherwise the guard refuses verbs the proxy would allow (or believes it may
    # do things the proxy will 403)
    for (k = 1; k <= n; k++) {
      svc = order[k]
      if (proxy_wired[svc] == 0 || grant_decl[svc] == "") continue
      pname = "pi-docker-proxy-" proxy_target[svc]
      if (!(pname in pgrant)) { print svc ": points at " pname ", which is not a service in this compose file"; v++; continue }
      real = ""
      m = split(pgrant[pname], pa, "|")
      for (i = 1; i <= m; i++) {
        if (pa[i] == "PING" || pa[i] == "VERSION" || pa[i] == "EVENTS" || pa[i] == "INFO") continue
        real = (real == "" ? pa[i] : real "|" pa[i])
      }
      decl = grant_decl[svc]; gsub(/,/, "|", decl)   # compose uses commas
      if (sorted(decl) != sorted(real)) {
        print svc ": PI_PROXY_GRANT (" sorted(decl) ") != actual grant of " pname " (" sorted(real) ") - the guard and the proxy must agree (docs/host-proxy.md)"
        v++
      }
    }
    print total + 0 > COUNTS
    print v + 0 > COUNTS
    close(COUNTS)
  }
' "$COMPOSE" || true)"
COUNTS_FILE=/tmp/.consistency-counts
AGENTS="$(sed -n 1p "$COUNTS_FILE" 2>/dev/null || true)"
V="$(sed -n 2p "$COUNTS_FILE" 2>/dev/null || true)"
rm -f "$COUNTS_FILE"
# awk must have produced two NUMBERS: anything else means it died (a dead
# parser is not a clean bill of health — report it, never score it as 0)
if [[ "$AGENTS" == "0" ]]; then
  echo "  FAIL: no agent services parsed — the file is not a fleet compose (or the parser drifted)" >&2
  end_group
  echo "compose-consistency: FAILED" >&2
  exit 1
fi
if [[ ! "$AGENTS" =~ ^[0-9]+$ || ! "$V" =~ ^[0-9]+$ ]]; then
  echo "  FAIL: the checker could not run (awk output: ${AWK_ERR:-<none>} / ${AGENTS:-<empty>})" >&2
  end_group
  echo "compose-consistency: FAILED" >&2
  exit 1
fi
if [[ "${V:-0}" -gt 0 ]]; then
  echo "$VIOLATIONS" | while IFS= read -r msg; do echo "  FAIL: $msg" >&2; done
  echo "  checked $AGENTS agent service(s), $V violation(s)" >&2
  end_group
  echo "compose-consistency: FAILED" >&2
  exit 1
fi
echo "  OK: $AGENTS agent service(s) - identity, workspace, telemetry id, skills and mailbox wiring all consistent"
end_group
echo "compose-consistency: ALL PASSED"
exit 0
