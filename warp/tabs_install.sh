#!/usr/bin/env bash
# Install the Warp Tab Configs — and the Launch Configurations — from this
# repo into the user's Warp config.
#
# Tab Configs (`tab_configs/*.toml`) open ONE tab; Launch Configurations
# (`launch_configs/*.yaml`) are the only Warp feature that can open several
# tabs AS A GROUP (tab configs cannot: open Warp issues #15252 / #16871).
#
# Copies every tab_configs/*.toml into Warp's tab-config directory, and every
# launch_configs/*.yaml into Warp's launch-configuration directory, for the
# current platform (same detection as agents_start.sh):
#   macOS (stable):       $HOME/.warp/tab_configs/
#   Linux:                ${XDG_DATA_HOME:-$HOME/.local/share}/warp-terminal/tab_configs/
#   Windows (Git Bash):   %APPDATA%\warp\Warp\data\tab_configs\
# Any platform: override with TAB_CONFIGS_DIR before running.
#
# Usage:
#   ./tabs_install.sh       # copy configs (skip identical files)
#   ./tabs_install.sh -f    # overwrite even if identical
#   TAB_CONFIGS_DIR="$HOME/.warp-preview/tab_configs" ./tabs_install.sh

set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/tab_configs" && pwd)"

# Platform-specific default, mirroring agents_start.sh (single source of
# truth would be nicer, but this must work standalone in plain bash):
os_default_tab_configs_dir() {
  case "$(uname -s)" in
    Darwin) echo "$HOME/.warp/tab_configs" ;;
    Linux)  echo "${XDG_DATA_HOME:-$HOME/.local/share}/warp-terminal/tab_configs" ;;
    MINGW*|MSYS*|CYGWIN*)
      # Windows (Git Bash / MSYS); %APPDATA%\warp\Warp\data\tab_configs\
      printf '%s\n' "${APPDATA}\\warp\\Warp\\data\\tab_configs" ;;
    *) echo "" ;;
  esac
}

os_default_launch_configs_dir() {
  case "$(uname -s)" in
    Darwin) echo "$HOME/.warp/launch_configurations" ;;
    Linux)  echo "${XDG_DATA_HOME:-$HOME/.local/share}/warp-terminal/launch_configurations" ;;
    MINGW*|MSYS*|CYGWIN*)
      printf '%s\n' "${APPDATA}\\warp\\Warp\\data\\launch_configurations" ;;
    *) echo "" ;;
  esac
}

DEST_DIR="${TAB_CONFIGS_DIR:-$(os_default_tab_configs_dir)}"
LAUNCH_SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/launch_configs" && pwd)"
LAUNCH_DEST_DIR="${LAUNCH_CONFIGS_DIR:-$(os_default_launch_configs_dir)}"
if [[ -z "$DEST_DIR" ]]; then
  echo "error: unsupported platform '$(uname -s)' — set TAB_CONFIGS_DIR explicitly" >&2
  exit 1
fi

# --- tab-group validation -------------------------------------------------
# A launch configuration can be syntactically valid and still open flat tabs:
# Warp only groups tabs that are ADJACENT and whose `group` index exists in
# `tab_groups` (docs, "Tab groups"). Both failures are silent at launch time, so
# they are checked here — after install, on the files that actually shipped.
#
# POSIX awk only (macOS ships BSD awk): no gensub, no \s.
check_launch_config_groups() {
  local file="$1"
  awk '
    function trim(x) { sub(/^[ \t]+/, "", x); sub(/[ \t]+$/, "", x); return x }
    function flush() {
      if (intab) { ntabs++; tabgroup[ntabs] = (hasgroup ? gidx : -1); tabtitle[ntabs] = title }
      hasgroup = 0
    }
    /tab_groups:[ \t]*$/ { in_groups = 1; next }
    /tabs:[ \t]*$/       { in_groups = 0; next }
    in_groups && /-[ \t]*name:/ {
      n = split($0, a, ":"); gname[++ngroups] = trim(a[2]); next
    }
    /-[ \t]*title:/ {
      flush()
      n = split($0, a, ":"); title = trim(a[2]); intab = 1; next
    }
    intab && /^[ \t]*group:/ {
      n = split($0, a, ":"); gidx = trim(a[2]) + 0; hasgroup = 1; next
    }
    END {
      flush()
      if (ntabs == 0 && ngroups == 0) exit 0
      bad = 0
      for (i = 1; i <= ntabs; i++) {
        g = tabgroup[i]
        if (g >= 0 && g + 1 > ngroups) {
          printf "  DEFECT %s: tab \"%s\" is in group %d but only %d group(s) exist\n", FILENAME, tabtitle[i], g, ngroups
          bad = 1
        }
        if (i > 1 && g >= 0 && g != tabgroup[i-1]) {
          for (j = 1; j < i; j++) {
            if (tabgroup[j] == g) {
              printf "  DEFECT %s: group %d reappears after another tab - \"%s\" opens UNGROUPED\n", FILENAME, g, tabtitle[i]
              bad = 1
              break
            }
          }
        }
      }
      for (g = 1; g <= ngroups; g++) {
        used = 0
        for (i = 1; i <= ntabs; i++) if (tabgroup[i] == g - 1) used = 1
        if (!used) {
          printf "  DEFECT %s: group \"%s\" has no member tab - Warp will not create it\n", FILENAME, gname[g]
          bad = 1
        }
      }
      exit bad
    }
  ' "$file"
}

warp_version() {
  case "$(uname -s)" in
    Darwin)
      defaults read /Applications/Warp.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null \
        || echo "unknown" ;;
    *) echo "unknown" ;;
  esac
}

FORCE=0

while getopts ":f" opt; do
  case "$opt" in
    f) FORCE=1 ;;
    *) echo "Usage: $0 [-f]" >&2; exit 1 ;;
  esac
done

if [[ ! -d "$SRC_DIR" ]]; then
  echo "error: source directory not found: $SRC_DIR" >&2
  exit 1
fi

mkdir -p "$DEST_DIR"

copied=0
skipped=0
for src in "$SRC_DIR"/*.toml; do
  [[ -e "$src" ]] || { echo "no .toml files in $SRC_DIR" >&2; exit 1; }
  name="$(basename "$src")"
  dest="$DEST_DIR/$name"
  if [[ -e "$dest" ]] && (( ! FORCE )) && cmp -s "$src" "$dest"; then
    echo "  unchanged: $name"
    skipped=$((skipped + 1))
  else
    cp -f "$src" "$dest"
    echo "  installed: $name -> $dest"
    copied=$((copied + 1))
  fi
done

# Launch Configurations (tab groups). Optional: skipped when the directory is
# absent, so an older checkout still installs its tab configs.
lcopied=0
lskipped=0
if [[ -d "$LAUNCH_SRC_DIR" && -n "$LAUNCH_DEST_DIR" ]]; then
  mkdir -p "$LAUNCH_DEST_DIR"
  for src in "$LAUNCH_SRC_DIR"/*.yaml; do
    [[ -e "$src" ]] || continue
    name="$(basename "$src")"
    dest="$LAUNCH_DEST_DIR/$name"
    if [[ -e "$dest" ]] && (( ! FORCE )) && cmp -s "$src" "$dest"; then
      echo "  unchanged: $name"
      lskipped=$((lskipped + 1))
    else
      cp -f "$src" "$dest"
      echo "  installed: $name -> $dest"
      lcopied=$((lcopied + 1))
    fi
  done
fi

echo
if (( lcopied + lskipped > 0 )); then
  echo "Launch configuration check (tab grouping):"
  lc_fail=0
  for installed in "$LAUNCH_DEST_DIR"/*.yaml; do
    [[ -e "$installed" ]] || continue
    if check_launch_config_groups "$installed"; then
      echo "  ok: $(basename "$installed") — group indices and adjacency are valid"
    else
      lc_fail=1
    fi
  done
  if (( lc_fail )); then
    echo "  ^ the configuration is stored but Warp will open those tabs flat." >&2
  else
    echo "  Warp $(warp_version) detected."
    echo "  If the tabs still open FLAT, it is not this file. Two known causes:"
    echo "    1. launched into the ACTIVE window (⌘+Enter) instead of a new one —"
    echo "       open it with Enter / File > Launch Configurations instead;"
    echo "    2. a Warp build older than 2026.09.16 (the release that added tab"
    echo "       group persistence to launch configs) — update Warp."
    echo "  Full report: bash warp/diagnose-tab-groups.sh"
  fi
fi

echo
echo "Done: $copied tab config(s) installed, $skipped unchanged."
echo "      $lcopied launch config(s) installed, $lskipped unchanged."
echo "New tab configs appear in Warp's '+' menu automatically."
if (( lcopied + lskipped > 0 )); then
  echo "Launch Configurations: Command Palette -> 'Launch Configuration' (tab groups live there)."
fi
