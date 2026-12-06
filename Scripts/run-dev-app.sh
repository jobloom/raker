#!/usr/bin/env bash
# Builds the SwiftUI shell with its CLI, wraps it in an app bundle and opens it.
#
#   CONFIG=release     build optimized (default: debug)
#   SIGN_IDENTITY=...  sign with this identity (default: the one Scripts/setup-dev-signing.sh
#                      creates, else ad hoc)
#   NO_LAUNCH=1        build the bundle without opening it
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${CONFIG:-debug}" "$root/Scripts/package-app.sh"
if [[ "${NO_LAUNCH:-0}" != 1 ]]; then open "$root/build/Raker.app"; fi
