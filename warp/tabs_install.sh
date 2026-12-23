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
echo "Done: $copied tab config(s) installed, $skipped unchanged."
echo "      $lcopied launch config(s) installed, $lskipped unchanged."
echo "New tab configs appear in Warp's '+' menu automatically."
if (( lcopied + lskipped > 0 )); then
  echo "Launch Configurations: Command Palette -> 'Launch Configuration' (tab groups live there)."
fi
