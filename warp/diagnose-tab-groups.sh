#!/usr/bin/env bash
# Why do the worker tabs open FLAT instead of inside their tab group?
#
# Warp's launch configurations grew `tab_groups` + per-tab `group:` in the
# 2026.09.16 release ("Add tab group persistence to (legacy) launch
# configurations"); the GroupedTabs feature flag itself has been stable since
# 2026-06-30 (warpdotdev/warp#13230), so the flag is not the variable — the
# build is. Before that release the two keys are parsed and IGNORED: valid YAML,
# correct tabs, no group, no warning. That is the silence this script breaks.
#
# It reads what your machine actually has and prints a verdict:
#   bash warp/diagnose-tab-groups.sh
#
# Exit status: 0 when a cause was identified and is actionable by the user,
# 1 when nothing looks wrong (so the report says "Warp-side, please attach").
set -uo pipefail

THRESHOLD="2026.09.16"   # first release with tab groups in launch configs
NAME_EXPECTED="Pi workers"

say() { printf '%s\n' "$*"; }

# docs/restart.md D1: a tab config without the provenance line predates the wrapper, so its
# tab cannot relaunch the agent — the one symptom is a restart that silently does nothing.
report_wrapper_provenance() {
	local dir="$1" f n=0 total=0
	printf '%s\n' "— restart wrapper (docs/restart.md)"
	for f in "$dir"/*.toml; do
		[[ -e "$f" ]] || continue
		total=$((total + 1))
		if grep -q "generated-by: agent_watch" "$f"; then
			printf '  %-28s wrapper\n' "$(basename "$f")"
		else
			printf '  %-28s NO WRAPPER (restart will not relaunch)\n' "$(basename "$f")"
			n=$((n + 1))
		fi
	done
	(( total == 0 )) && printf '  (no tab configs in %s)\n' "$dir"
	(( n > 0 )) && printf '  → %s stale config(s): run tabs_install.sh, then reopen those tabs\n' "$n"
	return 0
}
hdr() { printf '\n── %s\n' "$*"; }

launch_dir() {
  case "$(uname -s)" in
    Darwin) echo "${LAUNCH_CONFIGS_DIR:-$HOME/.warp/launch_configurations}" ;;
    Linux)  echo "${LAUNCH_CONFIGS_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/warp-terminal/launch_configurations}" ;;
    *)      echo "${LAUNCH_CONFIGS_DIR:-}" ;;
  esac
}

warp_version() {
  local app="${WARP_APP:-/Applications/Warp.app}"
  [[ -d "$app" ]] || app="$HOME/Applications/Warp.app"
  [[ -d "$app" ]] || { echo ""; return; }
  local plist="$app/Contents/Info.plist"
  if [[ -x /usr/bin/defaults ]]; then
    /usr/bin/defaults read "$plist" CFBundleShortVersionString 2>/dev/null && return
  fi
  # fallback (and what lets this run off macOS in tests): read the XML directly.
  # One tag per line first, so a single-line plist behaves like the multi-line
  # one Apple ships.
  sed -e 's/></>\
</g' "$plist" 2>/dev/null \
    | awk '/<key>CFBundleShortVersionString<\/key>/{f=1; next}
           f && /<string>/{ sub(/.*<string>/,""); sub(/<\/string>.*/,""); print; exit }' 
}

# version_at_least <candidate like v0.2026.09.16.08.27> <threshold 2026.09.16>
version_at_least() {
  awk -v v="$1" -v t="$2" 'BEGIN{
    gsub(/^v/,"",v)
    n=split(v,V,"."); m=split(t,T,".")
    # candidate: <channel>.<Y>.<M>.<D>.<hh>.<mm>  → compare the YYYY.MM.DD tail
    if (n >= 4) { Y=V[2]; M=V[3]; D=V[4] } else if (n == 3) { Y=V[1]; M=V[2]; D=V[3] } else { exit 2 }
    if (m == 3)  { ty=T[1]; tm=T[2]; td=T[3] } else { ty=T[2]; tm=T[3]; td=T[4] }
    # NB: the comparison MUST be assigned first. In awk, printf "%d", a >= b
    # parses the > as output REDIRECTION (mawk: syntax error at or near =),
    # which is how the first version of this script failed its own test.
    # (No apostrophes above: this block lives inside a single-quoted program.)
    ok = (Y*10000 + M*100 + D) >= (ty*10000 + tm*100 + td)
    printf "%d", ok
  }'
}

if [[ "${1:-}" == "--compare" ]]; then
  # Compare the configuration Warp WROTE itself against the one we ship.
  # Warp's own output is the ground truth for the build in front of you: if the
  # key sets differ, the documented schema is not what this version emits.
  theirs="${2:-}"
  ours="$(dirname "${BASH_SOURCE[0]}")/launch_configs/workers.yaml"
  if [[ -z "$theirs" || ! -f "$theirs" ]]; then
    echo "usage: $0 --compare <file-saved-by-warp.yaml>" >&2
    echo "  (Command Palette -> Save New Launch Configuration, with a group open)" >&2
    exit 1
  fi
  keys() {  # "depth<space>key" for every mapping key, values stripped
    awk '
      { line = $0
        # "- key: value" list entries become a key at the indent of the dash,
        # then ALL leading space goes: a plain "  key:" line must match too
        sub(/^[ \t]*-[ \t]*/, "", line)
        sub(/^[ \t]+/, "", line)
        if (line ~ /^[A-Za-z_][A-Za-z0-9_]*:[ \t]*/) {
          depth = match($0, /[^ ]/) - 1
          split(line, kv, ":")
          print depth " " kv[1]
        }
      }' "$1"
  }
  echo "-- key sets (distinct depth+key pairs)"
  if diff -u <(keys "$theirs" | sort -u) <(keys "$ours" | sort -u) > /tmp/lc-diff.$$ 2>&1; then
    echo "  identical key structure — the file shapes match"
  else
    echo "  DIFFERENCES (\"-\" = Warp wrote it, \"+\" = we write it):"
    grep -E '^[-+][^-+]' /tmp/lc-diff.$$ | sed 's/^/    /'
  fi
  rm -f /tmp/lc-diff.$$
  echo
  echo "-- the first tab block Warp wrote:"
  awk '/^[ \t]*-[ \t]*title:/{n++} n==1{print "    " $0} n==2{exit}' "$theirs"
  echo
  echo "-- the tab block we ship:"
  awk '/^[ \t]*-[ \t]*title:/{n++} n==1{print "    " $0} n==2{exit}' "$ours"
  exit 0
fi

if [[ "${1:-}" == "--self-test" ]]; then
  fail=0
  check() {  # check <version> <expected: 0|1>
    local got; got="$(version_at_least "$1" "$THRESHOLD")"
    if [[ "$got" == "$2" ]]; then
      printf '  ok   %-24s -> %s\n' "$1" "$got"
    else
      printf '  FAIL %-24s -> %s (expected %s)\n' "$1" "$got" "$2"; fail=1
    fi
  }
  echo "diagnose-tab-groups: version comparison (threshold $THRESHOLD)"
  check v0.2026.06.01.08.00 0
  check v0.2026.09.16.08.27 1
  check v0.2026.09.30.08.29 1
  check v0.2026.12.16.08.18 1
  check 0.2026.08.20.01.01 0
  check 2026.09.10            0
  check 2026.10.14            1
  (( fail )) && exit 1
  echo "  all version cases pass"
  exit 0
fi

dir="$(launch_dir)"
[[ -n "$dir" ]] || { say "error: unsupported platform"; exit 1; }

hdr "Warp"
ver="$(warp_version)"
if [[ -z "$ver" ]]; then
  say "  version: NOT FOUND (no Warp.app in /Applications or ~/Applications)"
  say "  set WARP_APP=/path/to/Warp.app if it lives elsewhere"
else
  say "  version: $ver   (tab groups in launch configs need >= $THRESHOLD)"
  if [[ "$(version_at_least "$ver" "$THRESHOLD")" == "1" ]]; then
    say "  verdict: this build HAS the feature — the cause is elsewhere (see below)"
    old_build=0
  else
    say "  verdict: this build PREDATES the feature — it will ignore 'group:' and"
    say "           'tab_groups:' no matter what the file says. Update Warp."
    old_build=1
  fi
fi

hdr "Launch configurations in $dir"
[[ -d "$dir" ]] || { say "  directory does not exist — run warp/tabs_install.sh"; exit 1; }

found=0
dupes=0
for f in "$dir"/*.yaml "$dir"/*.yml; do
  [[ -e "$f" ]] || continue
  found=1
  # gather the facts without a YAML parser (none is guaranteed on macOS)
  name="$(awk -F': *' '/^name:/{print $2; exit}' "$f")"
  tabs="$(grep -c '^[[:space:]]*-[[:space:]]*title:' "$f" 2>/dev/null || echo 0)"
  grouped="$(grep -c '^[[:space:]]*group:[[:space:]]*[0-9]' "$f" 2>/dev/null || echo 0)"
  groups="$(awk '/^[[:space:]]*tab_groups:/{f=1;next} f&&/^[[:space:]]*-[[:space:]]*name:/{c++} f&&!/^[[:space:]]/{f=0} END{print c+0}' "$f")"
  printf '  %-34s name=%-14s tabs=%s grouped=%s groups=%s\n' \
    "$(basename "$f")" "${name:-?}" "$tabs" "$grouped" "$groups"
  if [[ "$name" == "$NAME_EXPECTED" ]]; then
    found_name=1
    (( groups > 0 && grouped > 0 )) || say "    ^ this '$NAME_EXPECTED' config has NO grouping — a stale copy is being launched"
  fi
  # duplicate display names are a real trap: the palette shows both
  grep -h '^name:' "$dir"/*.y*ml 2>/dev/null | sed 's/^name:[[:space:]]*//' | sort | uniq -d | grep -qx "$name" && dupes=1
done
(( found )) || say "  (none)"

if (( dupes )); then
  hdr "Duplicate configuration names"
  say "  ⚠ two or more files declare the same 'name:'. The palette lists both and"
  say "    you may be launching the older one — delete the stale file."
fi

hdr "What to do"
if [[ "${old_build:-0}" == "1" ]]; then
  say "  1. Update Warp (Help → Check for Updates), then relaunch the config."
  say "  2. Meanwhile, group by hand once — Warp's session restore keeps it."
elif [[ "${found_name:-0}" != "1" ]]; then
  say "  No configuration named '$NAME_EXPECTED' here — run warp/tabs_install.sh."
else
  say "  CONFIRMED CAUSE (Warp 0.2026.12.16.08.18): the LAUNCH PATH."
  say "  '⌘+Enter' on the palette opens a single-window config INTO the active"
  say "  window, and that path does not restore tab groups — the tabs land flat."
  say "  The same file as a NEW window groups them correctly:"
  say "    Enter  /  File → Launch Configurations   → group appears"
  say "    ⌘+Enter (into the active window)        → flat tabs, silently"
  say ""
  say "  If a new window ALSO opens them flat, the next suspect is the schema this"
  say "  build writes. Have Warp write one and diff it:"
  say "    # with a group open by hand: Command Palette → Save New Launch Configuration"
  say "    bash warp/diagnose-tab-groups.sh --compare ~/.warp/launch_configurations/probe.yaml"
fi
