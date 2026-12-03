#!/usr/bin/env bash
# Select a full Xcode whose compatibility runtime supports both release architectures.
set -euo pipefail
while IFS= read -r candidate; do
    runtime="$candidate/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/macosx/libswiftCompatibility56.a"
    if [[ -f "$runtime" ]] && lipo -verify_arch arm64 x86_64 "$runtime" >/dev/null 2>&1; then
        printf '%s\n' "$candidate/Contents/Developer"
        exit 0
    fi
done < <(printf '%s\n' /Applications/Xcode*.app | sort -Vr)
echo "No full Xcode with arm64 and x86_64 compatibility runtimes is installed." >&2
exit 1
