#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
PROJECT_PATH="$ROOT_DIR/Manager/TartarusManager.xcodeproj"
SCHEME="TartarusManager"
ARCH="arm64"

VERSION="$(awk -F'"' '/MARKETING_VERSION:/{print $2; exit}' "$ROOT_DIR/Manager/project.yml" 2>/dev/null || true)"
VERSION="${VERSION:-0.1.3}"

DERIVED_DATA="$(mktemp -d "${TMPDIR:-/tmp}/tartarus-release.XXXXXX")"
DMG_STAGING="$(mktemp -d "${TMPDIR:-/tmp}/tartarus-dmg.XXXXXX")"
cleanup() {
    rm -rf "$DERIVED_DATA" "$DMG_STAGING"
}
trap cleanup EXIT

echo "==> Building libHell2Modding.dylib (arm64, macOS 14.0+)"
"$ROOT_DIR/Loader/scripts/build_dylib.sh"

echo "==> Building $SCHEME v$VERSION ($ARCH, Release)"
xcodebuild \
    -project "$PROJECT_PATH" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination "platform=macOS,arch=$ARCH" \
    -derivedDataPath "$DERIVED_DATA" \
    clean build

APP_PATH="$DERIVED_DATA/Build/Products/Release/TartarusManager.app"
if [[ ! -d "$APP_PATH" ]]; then
    echo "Error: Built app not found at $APP_PATH" >&2
    exit 1
fi

echo "==> Verifying bundled resources and code signature"
test -f "$APP_PATH/Contents/Resources/libHell2Modding.dylib"
test -f "$APP_PATH/Contents/Resources/AppIcon.icns"
test -f "$APP_PATH/Contents/Resources/Assets.car"
codesign --force --deep --sign - "$APP_PATH"
codesign --verify --deep --strict "$APP_PATH"

echo "==> Verifying macOS deployment target (minos 14.0)"
otool -l "$APP_PATH/Contents/MacOS/TartarusManager" | grep -A3 LC_BUILD_VERSION
otool -l "$APP_PATH/Contents/Resources/libHell2Modding.dylib" | grep -A3 LC_BUILD_VERSION

mkdir -p "$DIST_DIR"
ZIP_NAME="TartarusManager-$VERSION-$ARCH.zip"
DMG_NAME="TartarusManager-$VERSION-$ARCH.dmg"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"
DMG_PATH="$DIST_DIR/$DMG_NAME"
rm -f "$ZIP_PATH" "$DMG_PATH"

echo "==> Packaging $ZIP_NAME"
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"

echo "==> Packaging $DMG_NAME"
cp -R "$APP_PATH" "$DMG_STAGING/TartarusManager.app"
ln -s /Applications "$DMG_STAGING/Applications"
hdiutil create \
    -volname "Tartarus Manager $VERSION" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDZO \
    "$DMG_PATH" >/dev/null

(cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt)

echo ""
echo "Release artifacts ready in $DIST_DIR:"
ls -lh "$DIST_DIR"
cat "$DIST_DIR/SHA256SUMS.txt"
