#!/usr/bin/env bash
# Exercise thin/universal packaging with real Mach-O fixtures, without building Swift.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
project="$work/project"
mkdir -p "$project/Scripts" "$project/Packages/RakerKit/Sources/RakerDevApp/Resources"
cp "$root/Scripts/package-app.sh" "$project/Scripts/"
cp "$root/Packages/RakerKit/Sources/RakerDevApp/Resources/Raker.icns" \
    "$project/Packages/RakerKit/Sources/RakerDevApp/Resources/"
printf 'int main(void) { return 0; }\n' > "$work/main.c"
for arch in arm64 x86_64; do
    bundle="$work/$arch/Raker.app"
    mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Helpers" "$bundle/Contents/Resources"
    xcrun clang -arch "$arch" -mmacosx-version-min=15.0 "$work/main.c" -o "$bundle/Contents/MacOS/Raker"
    cp "$bundle/Contents/MacOS/Raker" "$bundle/Contents/Helpers/raker"
done
export PREBUILT_ARM64="$work/arm64/Raker.app"
export PREBUILT_X86_64="$work/x86_64/Raker.app"
export SIGN_IDENTITY=- CONFIG=debug RELEASE=0
export VERSION=0.0.1 BUILD_NUMBER=1 BUNDLE_ID=app.raker.packaging-test
export RAKER_SIGNING_DIR="$work/no-signing"
app="$project/build/Raker.app"

ARCHS="$(uname -m)" bash "$project/Scripts/package-app.sh"
xcrun lipo "$app/Contents/MacOS/Raker" -verify_arch "$(uname -m)"
xcrun lipo "$app/Contents/Helpers/raker" -verify_arch "$(uname -m)"

ARCHS="arm64 x86_64" bash "$project/Scripts/package-app.sh"
for arch in arm64 x86_64; do
    xcrun lipo "$app/Contents/MacOS/Raker" -verify_arch "$arch"
    xcrun lipo "$app/Contents/Helpers/raker" -verify_arch "$arch"
done
codesign --verify --deep --strict "$app"
before="$(shasum -a 256 "$app/Contents/MacOS/Raker" "$app/Contents/Helpers/raker")"
if ARCHS=arm64 PREBUILT_ARM64="$PREBUILT_X86_64" bash "$project/Scripts/package-app.sh" > "$work/rejected.log" 2>&1; then
    echo "error: accepted an x86_64-only app as arm64" >&2
    exit 1
fi
[[ "$(shasum -a 256 "$app/Contents/MacOS/Raker" "$app/Contents/Helpers/raker")" == "$before" ]] || {
    echo "error: failed verification replaced the previous app" >&2
    exit 1
}
echo "ok: native and universal packaging; wrong architecture preserves previous app"
