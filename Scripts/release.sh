#!/usr/bin/env bash
# Signs and notarizes a universal app and DMG from native builds; never publishes anything.
# PREBUILT_ARM64 and PREBUILT_X86_64 name Raker.app bundles that package-app.sh built on each
# kind of Mac (this Mac's own architecture can be built here instead).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
: "${VERSION:?Set VERSION (for example 0.1.0)}"
: "${BUNDLE_ID:?Set the reserved release bundle ID}"
: "${SIGN_IDENTITY:?Set the Developer ID Application identity}"
: "${NOTARY_KEY_PATH:?Set the App Store Connect API private-key path}"
: "${NOTARY_KEY_ID:?Set the App Store Connect API key ID}"
: "${NOTARY_ISSUER_ID:?Set the App Store Connect API issuer ID}"
[[ -f "$NOTARY_KEY_PATH" ]] || { echo "Notary private key not found." >&2; exit 1; }
notary=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
RELEASE=1 CONFIG=release ARCHS="arm64 x86_64" "$root/Scripts/package-app.sh"
app="$root/build/Raker.app"
output="$root/build/release"
mkdir -p "$output"
staging="$(mktemp -d "$root/build/notarize.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
archive="$staging/Raker.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"
xcrun notarytool submit "$archive" "${notary[@]}" --wait --output-format json > "$output/app-notarization.json"
python3 - "$output/app-notarization.json" <<'CHECK'
import json, sys
result = json.load(open(sys.argv[1]))
if result.get("status") != "Accepted":
    raise SystemExit("App notarization was not accepted; see app-notarization.json for the submission ID.")
CHECK
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --deep --strict "$app"
spctl --assess --type execute --verbose=2 "$app"
mkdir "$staging/disk"
ditto "$app" "$staging/disk/Raker.app"
ln -s /Applications "$staging/disk/Applications"
dmg="$output/Raker-$VERSION-universal.dmg"
hdiutil create -ov -format UDZO -volname Raker -srcfolder "$staging/disk" "$dmg"
codesign --sign "$SIGN_IDENTITY" --timestamp "$dmg"
xcrun notarytool submit "$dmg" "${notary[@]}" --wait --output-format json > "$output/dmg-notarization.json"
python3 - "$output/dmg-notarization.json" <<'CHECK'
import json, sys
result = json.load(open(sys.argv[1]))
if result.get("status") != "Accepted":
    raise SystemExit("DMG notarization was not accepted; see dmg-notarization.json for the submission ID.")
CHECK
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
(cd "$output" && shasum -a 256 "Raker-$VERSION-universal.dmg" > "Raker-$VERSION-universal.dmg.sha256")
echo "Verified artifacts are in $output. Nothing has been published."
