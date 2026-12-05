#!/bin/bash
# Builds WiFile.app (universal: Apple silicon + Intel), runs the end-to-end tests and
# produces dist/WiFile-<version>-mac.dmg.
#
#   ./mac/build.sh               # build, test, package
#   ./mac/build.sh --skip-tests
#
# Signing: set WIFILE_MAC_IDENTITY to a "Developer ID Application: ..." identity to sign with the
# hardened runtime, and WIFILE_NOTARY_PROFILE to a notarytool keychain profile to notarize.
# Without them the app is ad-hoc signed (fine for your own Macs; see README for Gatekeeper).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
VERSION="$(sed -n 's:.*<Version>\(.*\)</Version>.*:\1:p' "$ROOT/src/WiFile/WiFile.csproj")"
SKIP_TESTS=0
[[ "${1:-}" == "--skip-tests" ]] && SKIP_TESTS=1

cd "$HERE"
export SWIFTPM_DISABLE_SANDBOX=1

if [[ $SKIP_TESTS == 0 ]]; then
    echo "== Running end-to-end tests"
    swift build --product WiFileTests -q
    .build/debug/WiFileTests
fi

echo "== Building WiFile $VERSION (arm64 + x86_64)"
swift build -c release --product WiFile --triple arm64-apple-macosx13.0 -q
swift build -c release --product WiFile --triple x86_64-apple-macosx13.0 -q

APP="$ROOT/out/mac/WiFile.app"
rm -rf "$ROOT/out/mac"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create -output "$APP/Contents/MacOS/WiFile" \
    .build/arm64-apple-macosx/release/WiFile .build/x86_64-apple-macosx/release/WiFile
sed "s/__VERSION__/$VERSION/g" Info.plist > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE.txt"

echo "== Making the icon"
ICONSET="$ROOT/out/mac/WiFile.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
    sips -z $s $s "$ROOT/assets/WiFile.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$ROOT/assets/WiFile.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/WiFile.icns"
rm -rf "$ICONSET"

if [[ -n "${WIFILE_MAC_IDENTITY:-}" ]]; then
    echo "== Signing with $WIFILE_MAC_IDENTITY"
    codesign --force --options runtime --timestamp --sign "$WIFILE_MAC_IDENTITY" "$APP"
else
    echo "warning: WIFILE_MAC_IDENTITY not set: the app is ad-hoc signed and Gatekeeper will warn on other Macs." >&2
    codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"

echo "== Packaging the disk image"
mkdir -p "$ROOT/dist"
DMG="$ROOT/dist/WiFile-$VERSION-mac.dmg"
STAGE="$ROOT/out/mac/dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "WiFile $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
rm -rf "$STAGE"

if [[ -n "${WIFILE_MAC_IDENTITY:-}" ]]; then
    codesign --sign "$WIFILE_MAC_IDENTITY" --timestamp "$DMG"
    if [[ -n "${WIFILE_NOTARY_PROFILE:-}" ]]; then
        echo "== Notarizing"
        xcrun notarytool submit "$DMG" --keychain-profile "$WIFILE_NOTARY_PROFILE" --wait
        xcrun stapler staple "$DMG"
    fi
fi

echo "== Done"
echo "App: $APP"
ls -lh "$DMG" | awk '{print "DMG: " $9 " (" $5 ")"}'
