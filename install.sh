#!/usr/bin/env bash
#
# MacsFan installer — compiles MacsFan.swift and installs MacsFan.app.
#   curl -fsSL https://raw.githubusercontent.com/matejrondzik/macsfan/main/install.sh | bash
#
set -euo pipefail

REPO="matejrondzik/macsfan"

echo "MacsFan installer"
echo "================="

if [ "$(uname -s)" != "Darwin" ]; then
  echo "Error: MacsFan only runs on macOS." >&2
  exit 1
fi

if ! xcode-select -p >/dev/null 2>&1; then
  echo "Xcode Command Line Tools are required to compile MacsFan."
  echo "Starting their installation now — re-run this script once it finishes."
  xcode-select --install || true
  exit 1
fi

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# Prefer a local MacsFan.swift (cloned repo), otherwise download from GitHub.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || true)"
if [ -n "${SCRIPT_DIR}" ] && [ -f "${SCRIPT_DIR}/MacsFan.swift" ]; then
  SRC="${SCRIPT_DIR}/MacsFan.swift"
  echo "• Using local MacsFan.swift"
else
  echo "• Downloading MacsFan.swift…"
  curl -fsSL "https://raw.githubusercontent.com/${REPO}/main/MacsFan.swift" -o "${WORKDIR}/MacsFan.swift"
  SRC="${WORKDIR}/MacsFan.swift"
fi

echo "• Compiling (about 30 seconds)…"
swiftc -O "${SRC}" -o "${WORKDIR}/macsfan"

echo "• Installing MacsFan.app…"
"${WORKDIR}/macsfan" --install

APP="/Applications/MacsFan.app"
[ -d "$APP" ] || APP="$HOME/Applications/MacsFan.app"
open "$APP"

echo ""
echo "✓ Done — look for the fan icon in your menu bar."
