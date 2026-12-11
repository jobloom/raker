# The SDK and flags Raker is built with, shared by package-app.sh, which builds the app, and
# benchmark.py, which builds its CLI the same way. Sourced, not run.

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
package="$root/Packages/RakerKit"

fail() { echo "error: $*" >&2; exit 1; }

# The macOS SDK to build with: the selected developer tools' default, the newest the Command Line
# Tools have. RAKER_SDK=<path> picks another.
SDKROOT="${RAKER_SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
export SDKROOT
[[ -f "$SDKROOT/SDKSettings.json" ]] || fail "$SDKROOT is not a macOS SDK."
sdk_version="$(plutil -extract Version raw -o - "$SDKROOT/SDKSettings.json")"

# SwiftPM compiles with that SDK, but its default build system links without telling clang the SDK,
# and the app and its CLI then say they were built with the macOS 15.0 SDK, their deployment target.
# macOS keeps the old behaviour of its frameworks for such an app. These flags give clang the SDK at
# link time; package-app.sh checks the version each binary records.
swift_flags=(-Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$SDKROOT")
