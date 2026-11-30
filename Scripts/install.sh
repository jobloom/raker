#!/usr/bin/env bash
# Builds an optimized Raker.app and installs it in /Applications. Run it again after
# `git pull` to update; folder access you granted is kept because every build is
# signed with the same development identity.
#
#   INSTALL_DIR=...  install somewhere else (default: /Applications)
#   NO_LAUNCH=1      install without opening the app
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
install_dir="${INSTALL_DIR:-/Applications}"

"$root/Scripts/setup-dev-signing.sh"
CONFIG=release NO_LAUNCH=1 "$root/Scripts/run-dev-app.sh"

# Quit a running copy so the update replaces it cleanly.
osascript -e 'tell application id "app.raker.dev" to quit' >/dev/null 2>&1 || true

rm -rf "$install_dir/Raker.app"
cp -R "$root/build/Raker.app" "$install_dir/"
echo "Installed $install_dir/Raker.app"

if [[ "${NO_LAUNCH:-0}" != "1" ]]; then
    open "$install_dir/Raker.app"
fi
