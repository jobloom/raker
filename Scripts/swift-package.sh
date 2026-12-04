#!/usr/bin/env bash
# Shared SwiftPM setup. Call with build or test, then normal SwiftPM arguments.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
swift_subcommand="${1:?Expected a SwiftPM subcommand}"
shift
cd "$root/Packages/RakerKit"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$root/build/ModuleCache/clang}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-$root/build/ModuleCache/swift}"
args=(--cache-path "$root/build/swift-cache")
developer_dir="$(xcode-select -p)"
if [[ "$developer_dir" == *CommandLineTools* ]]; then
    # SwiftBuild assumes full Xcode; the native builder supports Command Line Tools.
    args+=(--build-system native)
    if [[ "$swift_subcommand" == test ]]; then
        frameworks="$developer_dir/Library/Developer/Frameworks"
        args+=(-Xswiftc -plugin-path -Xswiftc "$developer_dir/usr/lib/swift/host/plugins/testing"
               -Xswiftc -F -Xswiftc "$frameworks" -Xlinker "-F$frameworks"
               -Xlinker -rpath -Xlinker "$frameworks")
    fi
fi
# Opt in only in a host sandbox that cannot start SwiftPM's nested sandbox.
if [[ "${RAKER_DISABLE_SWIFTPM_SANDBOX:-0}" == 1 ]]; then args+=(--disable-sandbox); fi
exec swift "$swift_subcommand" "${args[@]}" "$@"
