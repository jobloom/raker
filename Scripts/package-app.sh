#!/usr/bin/env bash
# Builds Raker.app with its CLI for this Mac and checks the bundle before replacing
# build/Raker.app. Nothing is fetched: RakerKit's packages are in Packages/Vendor/.
#
#   CONFIG=debug|release   (default: release)
#   SIGN_IDENTITY=...      sign with this identity (default: the one setup-dev-signing.sh
#                          creates, else ad hoc)
#   RAKER_SDK=...          build with this macOS SDK (default: the newest the Command Line
#                          Tools have)
set -euo pipefail
. "$(dirname "$0")/common.sh"

config="${CONFIG:-release}"
[[ "$config" == debug || "$config" == release ]] || fail "CONFIG must be debug or release."

mkdir -p "$root/build"
staging="$(mktemp -d "$root/build/package.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
app="$staging/Raker.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"

swift build --package-path "$package" -c "$config" "${swift_flags[@]}"
bin_dir="$(swift build --package-path "$package" -c "$config" --show-bin-path "${swift_flags[@]}")"
cp "$bin_dir/RakerDevApp" "$app/Contents/MacOS/Raker"
cp "$bin_dir/raker" "$app/Contents/Helpers/raker"
# The resource bundles the app's own modules carry: the rule engine's baseline pack and GRDB's
# privacy manifest. Only these go in. The build folder also holds the test targets' bundles,
# such as PersistenceTests' fixtures, and the development runner's, whose icon is copied on its
# own below. A new module with resources adds its bundle here.
for name in RakerKit_RuleEngine GRDB_GRDB; do
    [[ -d "$bin_dir/$name.bundle" ]] || fail "$bin_dir/$name.bundle is missing."
    cp -R "$bin_dir/$name.bundle" "$app/Contents/Resources/"
done
cp "$root/Packages/RakerKit/Sources/RakerDevApp/Resources/Raker.icns" "$app/Contents/Resources/"
# Raker's license travels with the app, and so do the vendored libraries' own licenses: without
# them there is no app.
[[ -f "$root/LICENSE" ]] || fail "$root/LICENSE is missing."
cp "$root/LICENSE" "$app/Contents/Resources/LICENSE"
mkdir -p "$app/Contents/Resources/ThirdParty"
for license in GRDB.swift/LICENSE swift-argument-parser/LICENSE.txt; do
    [[ -f "$root/Packages/Vendor/$license" ]] || fail "Packages/Vendor/$license is missing."
    cp "$root/Packages/Vendor/$license" "$app/Contents/Resources/ThirdParty/${license%%/*}-$(basename "$license")"
done
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.raker.dev</string>
<key>CFBundleName</key><string>Raker</string>
<key>CFBundleDisplayName</key><string>Raker</string>
<key>CFBundleIconFile</key><string>Raker.icns</string>
<key>CFBundleExecutable</key><string>Raker</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.0.1</string>
<key>CFBundleVersion</key><string>1</string>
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
# signature is new on every build, so macOS would ask again after each rebuild. No secure
# timestamp: signing needs no network.
identity="${SIGN_IDENTITY:--}"
signing="${RAKER_SIGNING_DIR:-$HOME/Library/Developer/Raker}"
sign_args=(--force --timestamp=none)
if [[ -z "${SIGN_IDENTITY:-}" && -f "$signing/signing.keychain-db" && -f "$signing/password" ]]; then
    security unlock-keychain -p "$(cat "$signing/password")" "$signing/signing.keychain-db"
    identity="Raker Development"
    sign_args+=(--keychain "$signing/signing.keychain-db")
elif [[ -z "${SIGN_IDENTITY:-}" ]]; then
    echo "warning: signing ad hoc, so macOS asks for folder access again after every build." >&2
    echo "         Run Scripts/setup-dev-signing.sh once to keep the answers." >&2
fi
codesign "${sign_args[@]}" --sign "$identity" "$app/Contents/Helpers/raker"
codesign "${sign_args[@]}" --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
plutil -lint "$app/Contents/Info.plist"
# The app and its CLI record the SDK they were linked with, and macOS gives them the behaviour of
# its frameworks for that SDK. A binary that records another SDK than the one above fails the build.
for binary in MacOS/Raker Helpers/raker; do
    recorded="$(vtool -show-build "$app/Contents/$binary" | awk '$1 == "sdk" { print $2; exit }')"
    [[ "$recorded" == "$sdk_version" ]] \
        || fail "$binary says it was built with the macOS ${recorded:-unknown} SDK, not $sdk_version ($SDKROOT)."
done
"$app/Contents/Helpers/raker" --help >/dev/null
# Test fixtures never ship: a test target's bundle in the app fails the build.
test_bundles="$(find "$app" -name '*Tests.bundle')"
[[ -z "$test_bundles" ]] || fail "Raker.app holds test bundles: $test_bundles"
# Replace the previous build only after the new bundle passes its checks.
rm -rf "$root/build/Raker.app"
mv "$app" "$root/build/Raker.app"
echo "Built $root/build/Raker.app ($config, macOS $sdk_version SDK)"
