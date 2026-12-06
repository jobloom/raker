#!/usr/bin/env bash
# Builds Raker.app with its CLI and checks the bundle before replacing build/Raker.app.
#
#   CONFIG=debug|release   (default: release)
#   ARCHS="arm64 x86_64"   a universal bundle. Toolchains can't build the other architecture,
#                          so pass PREBUILT_ARM64 and PREBUILT_X86_64: Raker.app bundles built
#                          by this script on each kind of Mac.
#   SIGN_IDENTITY=...      sign with this identity (default: the one setup-dev-signing.sh
#                          creates, else ad hoc)
#   RELEASE=1              requires an explicit BUNDLE_ID, VERSION and Developer ID identity,
#                          and signs with the hardened runtime and a secure timestamp
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
config="${CONFIG:-release}"
version="${VERSION:-0.0.1}"
build_number="${BUILD_NUMBER:-1}"
bundle_id="${BUNDLE_ID:-app.raker.dev}"
release="${RELEASE:-0}"
fail() { echo "error: $*" >&2; exit 1; }
[[ "$config" == debug || "$config" == release ]] || fail "CONFIG must be debug or release."
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "VERSION must have three numeric components."
[[ "$build_number" =~ ^[1-9][0-9]*$ ]] || fail "BUILD_NUMBER must be a positive integer."
[[ "$bundle_id" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || fail "BUNDLE_ID must be a reverse-DNS identifier."
[[ "$release" == 0 || "$release" == 1 ]] || fail "RELEASE must be 0 or 1."
if [[ "$release" == 1 ]]; then
    [[ "$config" == release ]] || fail "Release bundles require CONFIG=release."
    [[ -n "${BUNDLE_ID:-}" && "$bundle_id" != *.dev ]] || fail "Set the reserved release BUNDLE_ID."
    [[ -n "${VERSION:-}" ]] || fail "Set VERSION for a release."
    [[ -n "${SIGN_IDENTITY:-}" && "$SIGN_IDENTITY" != - ]] || fail "A Developer ID SIGN_IDENTITY is required."
fi
read -r -a archs <<< "${ARCHS:-$(uname -m)}"
[[ "${#archs[@]}" -gt 0 ]] || fail "ARCHS is empty."
for arch in "${archs[@]}"; do
    [[ "$arch" == arm64 || "$arch" == x86_64 ]] || fail "Unsupported architecture: $arch"
done
prebuilt_for_arch() {
    case "$1" in
        arm64) printf '%s' "${PREBUILT_ARM64:-}" ;;
        x86_64) printf '%s' "${PREBUILT_X86_64:-}" ;;
    esac
}
for arch in "${archs[@]}"; do
    prebuilt="$(prebuilt_for_arch "$arch")"
    if [[ -n "$prebuilt" ]]; then
        [[ -d "$prebuilt/Contents/Resources" ]] || fail "Missing resources in prebuilt $arch app."
        lipo "$prebuilt/Contents/MacOS/Raker" -verify_arch "$arch" || fail "Invalid prebuilt $arch app."
        lipo "$prebuilt/Contents/Helpers/raker" -verify_arch "$arch" || fail "Invalid prebuilt $arch CLI."
    elif [[ "$arch" != "$(uname -m)" ]]; then
        fail "Build $arch on its native runner and supply PREBUILT_ARM64 and PREBUILT_X86_64 app paths."
    fi
done

mkdir -p "$root/build"
staging="$(mktemp -d "$root/build/package.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
app="$staging/Raker.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
app_inputs=()
cli_inputs=()
for arch in "${archs[@]}"; do
    prebuilt="$(prebuilt_for_arch "$arch")"
    if [[ -n "$prebuilt" ]]; then
        app_inputs+=("$prebuilt/Contents/MacOS/Raker")
        cli_inputs+=("$prebuilt/Contents/Helpers/raker")
        if [[ "$arch" == "${archs[0]}" ]]; then cp -R "$prebuilt/Contents/Resources/." "$app/Contents/Resources/"; fi
    else
        # This Mac's own architecture.
        (cd "$root/Packages/RakerKit" && swift build -c "$config")
        bin_dir="$(cd "$root/Packages/RakerKit" && swift build -c "$config" --show-bin-path)"
        app_inputs+=("$bin_dir/RakerDevApp")
        cli_inputs+=("$bin_dir/raker")
        if [[ "$arch" == "${archs[0]}" ]]; then
            for bundle in "$bin_dir"/*.bundle; do
                [[ -e "$bundle" ]] || continue
                [[ "$(basename "$bundle")" == RakerKit_RakerDevApp.bundle ]] && continue
                cp -R "$bundle" "$app/Contents/Resources/"
            done
        fi
    fi
done

if [[ "${#archs[@]}" == 1 ]]; then
    cp "${app_inputs[0]}" "$app/Contents/MacOS/Raker"
    cp "${cli_inputs[0]}" "$app/Contents/Helpers/raker"
else
    lipo -create "${app_inputs[@]}" -output "$app/Contents/MacOS/Raker"
    lipo -create "${cli_inputs[@]}" -output "$app/Contents/Helpers/raker"
fi
# Check one architecture per call for consistent behavior across Xcode/CLT versions.
for arch in "${archs[@]}"; do
    lipo "$app/Contents/MacOS/Raker" -verify_arch "$arch"
    lipo "$app/Contents/Helpers/raker" -verify_arch "$arch"
done
cp "$root/Packages/RakerKit/Sources/RakerDevApp/Resources/Raker.icns" "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle_id</string>
<key>CFBundleName</key><string>Raker</string>
<key>CFBundleDisplayName</key><string>Raker</string>
<key>CFBundleIconFile</key><string>Raker.icns</string>
<key>CFBundleExecutable</key><string>Raker</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$build_number</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSDownloadsFolderUsageDescription</key><string>Raker looks for large and old files in Downloads.</string>
<key>NSDesktopFolderUsageDescription</key><string>Raker looks for large and old files on your Desktop.</string>
<key>NSDocumentsFolderUsageDescription</key><string>Raker looks for large and old files in Documents.</string>
<key>NSRemovableVolumesUsageDescription</key><string>Raker shows what uses space on external drives you choose.</string>
<key>NSNetworkVolumesUsageDescription</key><string>Raker shows what uses space on network volumes you choose.</string>
</dict></plist>
PLIST

# Privacy answers, such as access to Downloads, are tied to the signature. An ad-hoc
# signature is new on every build, so macOS would ask again after each rebuild.
identity="${SIGN_IDENTITY:--}"
signing="${RAKER_SIGNING_DIR:-$HOME/Library/Developer/Raker}"
sign_args=(--force)
if [[ -z "${SIGN_IDENTITY:-}" && -f "$signing/signing.keychain-db" && -f "$signing/password" ]]; then
    security unlock-keychain -p "$(cat "$signing/password")" "$signing/signing.keychain-db"
    identity="Raker Development"
    sign_args+=(--keychain "$signing/signing.keychain-db")
elif [[ -z "${SIGN_IDENTITY:-}" ]]; then
    echo "warning: signing ad hoc, so macOS asks for folder access again after every build." >&2
    echo "         Run Scripts/setup-dev-signing.sh once to keep the answers." >&2
fi
if [[ "$release" == 1 ]]; then sign_args+=(--options runtime --timestamp); fi
codesign "${sign_args[@]}" --sign "$identity" "$app/Contents/Helpers/raker"
codesign "${sign_args[@]}" --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
plutil -lint "$app/Contents/Info.plist"
"$app/Contents/Helpers/raker" --help >/dev/null
# Replace the previous build only after the new bundle passes its checks.
rm -rf "$root/build/Raker.app"
mv "$app" "$root/build/Raker.app"
echo "Built $root/build/Raker.app (${archs[*]})"
