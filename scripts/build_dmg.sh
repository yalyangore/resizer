#!/usr/bin/env bash
# Builds Resizer.app (universal: Apple Silicon + Intel) and packs it into a DMG.
# Usage: scripts/build_dmg.sh [version]      (macOS with Xcode command line tools)
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${1:-1.0.0}"
BUILD="${GITHUB_RUN_NUMBER:-1}"
APP_NAME="Resizer"
OUT="build"
APP="$OUT/$APP_NAME.app"
DMG="$OUT/$APP_NAME-$VERSION.dmg"

rm -rf "$OUT"
mkdir -p "$OUT"

echo "==> Compiling (release, universal)"
swift build -c release --arch arm64 --arch x86_64
BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"

echo "==> Assembling $APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" Resources/Info.plist > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

if [[ -d Models/LaMa.mlmodelc ]]; then
  echo "==> Bundling LaMa model"
  cp -R Models/LaMa.mlmodelc "$APP/Contents/Resources/"
elif [[ "${REQUIRE_MODEL:-0}" == "1" ]]; then
  echo "error: Models/LaMa.mlmodelc is missing (run scripts/prepare_model.sh)" >&2
  exit 1
else
  echo "warning: Models/LaMa.mlmodelc not found - building without the smart mode"
fi

echo "==> Building icon"
ICONSET="$OUT/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z $size $size Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z $double $double Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

echo "==> Signing (ad-hoc)"
codesign --force --deep --sign - --options runtime "$APP"
codesign --verify --verbose=2 "$APP"
lipo -info "$APP/Contents/MacOS/$APP_NAME"

echo "==> Creating $DMG"
STAGING="$OUT/dmg"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
# hdiutil's automatic sizing is too tight for the model; size the image explicitly.
SIZE_MB=$(( $(du -sm "$STAGING" | cut -f1) * 12 / 10 + 20 ))
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGING" -fs HFS+ -size "${SIZE_MB}m" -ov -format UDZO "$DMG"
rm -rf "$STAGING"
hdiutil verify "$DMG"

echo "==> Done: $DMG"
