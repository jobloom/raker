#!/usr/bin/env bash
# Select the newest full Xcode on the runner; native builds validate its toolchain.
set -euo pipefail
while IFS= read -r candidate; do
    if [[ -x "$candidate/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc" ]]; then
        printf '%s\n' "$candidate/Contents/Developer"
        exit 0
    fi
done < <(printf '%s\n' /Applications/Xcode*.app | sort -Vr)
echo "No full Xcode is installed." >&2
exit 1
