#!/usr/bin/env bash
# Prints the developer directory of the Xcode that XCODE_VERSION names, for example 26.3.
# CI and releases pin it, so a newer or beta Xcode added to the runner is never picked up.
set -euo pipefail
version="${XCODE_VERSION:?Set XCODE_VERSION, for example 26.3}"
fail() { echo "error: $*" >&2; exit 1; }
[[ "$version" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || fail "XCODE_VERSION must look like 26.3."
developer="/Applications/Xcode_${version}.app/Contents/Developer"
[[ -x "$developer/usr/bin/xcodebuild" ]] || fail "Xcode $version isn't installed at $developer."
# Keep all of the output and take its first line here: piping into head closes the pipe
# after one line, and xcodebuild then aborts with a broken pipe writing the next.
output="$(DEVELOPER_DIR="$developer" "$developer/usr/bin/xcodebuild" -version)"
reported="${output%%$'\n'*}"
[[ "$reported" == "Xcode $version" ]] || fail "Expected Xcode $version, found: $reported"
printf '%s\n' "$developer"
