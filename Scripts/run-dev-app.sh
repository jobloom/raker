#!/usr/bin/env bash
# Builds the development app. Run setup-dev-signing.sh once for stable privacy grants.
# CONFIG=release builds optimized; NO_LAUNCH=1 only creates the bundle.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${CONFIG:-debug}" "$root/Scripts/package-app.sh"
if [[ "${NO_LAUNCH:-0}" != 1 ]]; then open "$root/build/Raker.app"; fi
