#!/usr/bin/env bash
# One-command release: bump version, build, package (dmg + zip), tag, push,
# and create the GitHub release with both assets.
#
#   ./release.sh 1.0.1
#
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:?usage: ./release.sh <version>   e.g. ./release.sh 1.0.1}"
TAG="v$VERSION"
APP="AceOfSpades.app"
ZIP="AceOfSpades-$TAG.zip"
DMG="AceOfSpades-$TAG.dmg"

command -v gh >/dev/null || { echo "ERROR: gh CLI not installed"; exit 1; }
git diff --quiet || { echo "ERROR: working tree dirty — commit or stash first"; exit 1; }
git rev-parse "$TAG" >/dev/null 2>&1 && { echo "ERROR: tag $TAG already exists"; exit 1; }

echo "==> Bumping version to $VERSION"
sed -i '' -E "s/^let VERSION[[:space:]]*=[[:space:]]*\".*\"/let VERSION = \"$VERSION\"/" AceOfSpades.swift
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" Info.plist

echo "==> Building"
./build.sh >/dev/null

echo "==> Packaging $ZIP"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "==> Packaging $DMG"
rm -f "$DMG"
STAGE="$(mktemp -d)/AceOfSpades"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "AceOfSpades" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

echo "==> Committing + tagging $TAG"
git add AceOfSpades.swift Info.plist
git commit -m "release: $TAG" >/dev/null
git tag "$TAG"
git push
git push origin "$TAG"

echo "==> Creating GitHub release $TAG"
NOTES="$(mktemp)"
cat > "$NOTES" <<EOF
Native macOS handler for **acestream://** links — plays in IINA, VLC, or mpv via a
native Apple container engine.

## Install
1. Install Apple \`container\` (one time): https://github.com/apple/container/releases
2. Download \`$DMG\`, open it, drag **AceOfSpades** to Applications.
3. First launch (ad-hoc signed, not notarized):
   \`\`\`
   xattr -dr com.apple.quarantine /Applications/AceOfSpades.app
   \`\`\`
   or right-click the app → **Open** → **Open**.

First run installs the container kernel and builds the engine image automatically.

**Requires macOS 26+ on Apple Silicon** and a player (IINA / VLC / mpv).
EOF
gh release create "$TAG" "$DMG" "$ZIP" --title "AceOfSpades $TAG" --notes-file "$NOTES"

echo "==> Done: $(gh release view "$TAG" --json url -q .url)"
