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

if [[ -d Models/RealESRGAN.mlmodelc ]]; then
  echo "==> Bundling Real-ESRGAN model"
  cp -R Models/RealESRGAN.mlmodelc "$APP/Contents/Resources/"
elif [[ "${REQUIRE_MODEL:-0}" == "1" ]]; then
  echo "error: Models/RealESRGAN.mlmodelc is missing (run scripts/prepare_model.sh)" >&2
  exit 1
fi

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

# Signing: Developer ID when SIGN_IDENTITY is set (e.g. "Developer ID Application: Name (TEAMID)"),
# otherwise ad-hoc (the app then needs right-click > Open on first launch).
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
  echo "==> Signing with $SIGN_IDENTITY"
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
else
  echo "==> Signing (ad-hoc)"
  codesign --force --deep --sign - --options runtime "$APP"
fi
codesign --verify --strict --verbose=2 "$APP"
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

if [[ -n "${SIGN_IDENTITY:-}" ]]; then
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
fi

# Notarization: needs an App Store Connect API key (NOTARY_KEY_PATH to the .p8,
# NOTARY_KEY_ID, NOTARY_ISSUER_ID) and a Developer ID signature.
if [[ -n "${SIGN_IDENTITY:-}" && -n "${NOTARY_KEY_PATH:-}" ]]; then
  echo "==> Notarizing (this takes a few minutes)"
  xcrun notarytool submit "$DMG" --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" \
    --issuer "$NOTARY_ISSUER_ID" --wait --timeout 30m
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
fi

echo "==> Done: $DMG"
