#!/usr/bin/env bash
# Runs every RakerKit test suite. Extra arguments go to swift test.
set -euo pipefail
exec "$(dirname "$0")/swift-package.sh" test "$@"
