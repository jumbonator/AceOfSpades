#!/usr/bin/env bash
# Build AceOfSpades.app — a menu-bar + window app that registers the acestream://
# URL scheme, builds/boots the AceStream engine via Apple `container`, and opens
# streams in the chosen player. The engine build context is bundled inside the
# app so it can build the image under the hood on first launch.
set -euo pipefail
cd "$(dirname "$0")"

APP="AceOfSpades.app"
BIN="$APP/Contents/MacOS/AceOfSpades"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

echo "==> Compiling Swift binary"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -parse-as-library -o "$BIN" AceOfSpades.swift -framework SwiftUI -framework AppKit -lsqlite3

echo "==> Assembling bundle"
cp Info.plist "$APP/Contents/Info.plist"
cp -R engine "$APP/Contents/Resources/engine"   # build context for under-the-hood image build
cp logo.png logo-text.png "$APP/Contents/Resources/"   # onboarding + About artwork

echo "==> Generating app icon from logo.png"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
    sips -z "$s" "$s"           logo.png --out "$ICONSET/icon_${s}x${s}.png"    >/dev/null
    sips -z "$((s*2))" "$((s*2))" logo.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "==> Ad-hoc code signing"
codesign --force --sign - "$APP"

echo "==> Registering acestream:// with LaunchServices"
"$LSREGISTER" -f "$PWD/$APP"

echo "==> Done: $PWD/$APP"
echo "    Launch once to start listening:  open \"$PWD/$APP\""
echo "    Test a link:                     open \"acestream://4b7c5f21b435d79c823e47572655a9c157a3ba12\""
echo "    Logs:                            ~/Library/Logs/AceOfSpades.log"
