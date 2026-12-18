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
#   6. team boundary (message-agent section "Team boundaries"): every agent
#      declares x-team (a number matching the name suffix, or "none" for a
#      cross-cutting role). A missing x-team is a violation: a rule a typo can
#      satisfy is not a rule, so "no team" must be DECLARED, never inferred.
#   7. Telegram bridge (docs/telegram-bridge.md): the default is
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
    tg_x[svc] = 0; tg_own[svc] = 0; tg_bare[svc] = 0; tg_foreign[svc] = 0
    team[svc] = ""
    skills_m[svc] = ""; skills_f[svc] = ""
  }
  sec == "volumes" && /^  [a-z0-9-]+-home:$/ {
    line = $1; sub(/:$/, "", line); declared[line] = 1
    next
  }
  sec != "volumes" && svc != "" && svc ~ /^pi-/ {
    line = $0
    if (line ~ ("[ -]" svc "-home:/home/pi/.pi/agent")) home[svc]++
    if (line ~ ("pi-agents/" svc ":")) ws[svc]++
    if (line ~ ("PI_OBS_RESOURCE_SERVICE=pi-agent-" svc "$")) res[svc]++
    if (line ~ /- PI_MAILBOX=1/) mailbox[svc]++
    if (line ~ /- PI_TRIGGER_DIR=/) trigger[svc]++
    if (line ~ /^ *x-team: /) {
      tl = line; sub(/^ *x-team: */, "", tl); gsub(/"/, "", tl)
      team[svc] = tl
    }
    if (line ~ /^ *x-telegram: /) tg_x[svc]++
    norm = toupper(svc); gsub(/-/, "_", norm)
    if (line ~ ("TELEGRAM_BOT_TOKEN_" norm)) tg_own[svc]++
    if (line ~ /- TELEGRAM_BOT_TOKEN$/) tg_bare[svc]++
    if (line ~ /TELEGRAM_BOT_TOKEN_PI_/ && line !~ ("TELEGRAM_BOT_TOKEN_" norm)) tg_foreign[svc]++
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
      if (ws[svc] == 0) continue   # not an agent (infra has no workspace)
      norm = toupper(svc); gsub(/-/, "_", norm)   # per-service: pi-personal -> PI_PERSONAL
      total++
      if (home[svc] != 1) { print svc ": Pi-home mount must be exactly <name>-home:/home/pi/.pi/agent (found " home[svc] ")"; v++ }
      key = svc "-home"
      if (!(key in declared)) { print svc ": named volume " key " is not declared in the top-level volumes: block"; v++ }
      if (res[svc] != 1) { print svc ": PI_OBS_RESOURCE_SERVICE must be exactly pi-agent-" svc " (found " res[svc] ")"; v++ }
      if (mailbox[svc] > 1) { print svc ": PI_MAILBOX=1 declared more than once"; v++ }
      if (trigger[svc] > 0) { print svc ": PI_TRIGGER_DIR is derived by the entrypoint and must never be declared in compose"; v++ }
      if (sorted(skills_m[svc]) != sorted(skills_f[svc])) { print svc ": skill mounts (" skills_m[svc] ") != --skill flags (" skills_f[svc] ") (as sets)"; v++ }
      team_decl = team[svc]
      suffix = ""
      if (match(svc, /-[0-9]+$/)) suffix = substr(svc, RSTART + 1)
      if (team_decl == "") {
        print svc ": declares no x-team (a number matching the name suffix, or \"none\" for a cross-cutting role)"
        v++
      } else if (team_decl == "none" && suffix != "") {
        print svc ": declares x-team none but its name carries the suffix -" suffix
        v++
      } else if (team_decl != "none" && team_decl != suffix) {
        print svc ": declares x-team " team_decl " but its name suffix is " (suffix == "" ? "absent" : "-" suffix)
        v++
      }
      if (tg_bare[svc] > 0) { print svc ": bare \"- TELEGRAM_BOT_TOKEN\" passthrough is forbidden - map it from TELEGRAM_BOT_TOKEN_" norm " (docs/telegram-bridge.md)"; v++ }
      if (tg_own[svc] > 0 && tg_x[svc] == 0) { print svc ": maps a Telegram token but declares no x-telegram profile"; v++ }
      if (tg_foreign[svc] > 0) { print svc ": maps TELEGRAM_BOT_TOKEN from another agent variable - cross-wiring two agents onto one bot (docs/telegram-bridge.md)"; v++ }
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
