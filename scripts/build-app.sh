#!/bin/sh
# Holen v1 packaging (frozen): version 1.0.0, build 1 unless HOLEN_VERSION/HOLEN_BUILD are set explicitly.
# Builds Holen.app (universal) and Holen.zip (legacy Stow.zip name is retired).
# Default signing is local ad-hoc for internal testing only. Public distribution
# requires HOLEN_SIGN_IDENTITY="Developer ID Application: ..." plus notarization,
# stapling and clean-install checks (see scripts/package-dmg.sh); never publish ad-hoc builds.
set -eu
cd "$(dirname "$0")/.."

set --
if [ "${STOW_BETA:-0}" = 1 ]; then
  [ "${STOW_TRIAL:-0}" != 1 ] || exit 1
  set -- -Xswiftc -DSTOW_BETA
fi
if [ "${STOW_TRIAL:-0}" = 1 ]; then set -- -Xswiftc -DSTOW_TRIAL; fi
ARCH_FLAGS="--arch arm64 --arch x86_64"
swift build -c release $ARCH_FLAGS "$@"
BIN_DIR="$(swift build -c release $ARCH_FLAGS --show-bin-path)"
BIN="$BIN_DIR/Stow"
CLI_BIN="$BIN_DIR/StowCLI"

# Frozen v1 default; upstream git tags (e.g. v1.5.0) must not leak into Holen packaging.
VERSION="${HOLEN_VERSION:-1.0.0}"
BUILD_NUMBER="${HOLEN_BUILD:-1}"
printf '%s\n' "$VERSION" | grep -Eq '^[0-9]+(\.[0-9]+){1,2}$' || exit 1
printf '%s\n' "$BUILD_NUMBER" | grep -Eq '^[1-9][0-9]*$' || exit 1
OUTPUT_DIR="${STOW_OUTPUT_DIRECTORY:-dist/build-$(date +%Y%m%d-%H%M%S)}"
if [ -e "$OUTPUT_DIR" ]; then
  echo "Refusing to overwrite existing output directory: $OUTPUT_DIR" >&2
  exit 1
fi
mkdir -p "$OUTPUT_DIR"
APP="$OUTPUT_DIR/Holen.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources" "$APP/Contents/Resources/Fonts"
cp "$BIN" "$APP/Contents/MacOS/Stow"
cp "$CLI_BIN" "$APP/Contents/Helpers/stow"
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"
if [ -d Sources/Stow/Resources/Fonts ]; then
  cp -R Sources/Stow/Resources/Fonts/. "$APP/Contents/Resources/Fonts/"
fi
if [ -d "$BIN_DIR/Stow_Stow.bundle" ]; then
  cp -R "$BIN_DIR/Stow_Stow.bundle" "$APP/Contents/Resources/"
fi
swift scripts/make-icon.swift "$OUTPUT_DIR/AppIcon.iconset"
iconutil -c icns "$OUTPUT_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
# Keep the intermediate iconset in this new build directory for inspection.

if [ -d Extension ]; then
  rsync -a --exclude test --exclude node_modules Extension/ "$APP/Contents/Resources/Extension/"
  sed -i '' "s/\"version\": \"[0-9.]*\"/\"version\": \"$VERSION\"/" "$APP/Contents/Resources/Extension/manifest.json"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Holen</string>
  <key>CFBundleDisplayName</key><string>Holen</string>
  <key>CFBundleIdentifier</key><string>com.siddhanth.stow</string>
  <key>CFBundleExecutable</key><string>Stow</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSFileQuarantineEnabled</key><true/>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>com.siddhanth.stow</string>
      <key>CFBundleURLSchemes</key><array><string>stow</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

if [ "${STOW_TRIAL:-0}" = 1 ]; then
  plutil -replace CFBundleIdentifier -string com.siddhanth.stow.trial "$APP/Contents/Info.plist"
  plutil -replace CFBundleDisplayName -string "Holen Trial" "$APP/Contents/Info.plist"
  plutil -remove CFBundleURLTypes "$APP/Contents/Info.plist"
  mv "$APP" "$OUTPUT_DIR/Holen Trial.app"
  APP="$OUTPUT_DIR/Holen Trial.app"
fi
if [ "${STOW_BETA:-0}" = 1 ]; then
  plutil -replace CFBundleIdentifier -string com.siddhanth.stow.beta "$APP/Contents/Info.plist"
  plutil -replace CFBundleName -string "Holen Beta" "$APP/Contents/Info.plist"
  plutil -replace CFBundleDisplayName -string "Holen Beta" "$APP/Contents/Info.plist"
  mv "$APP" "$OUTPUT_DIR/Holen Beta.app"
  APP="$OUTPUT_DIR/Holen Beta.app"
fi
if [ -n "${HOLEN_SIGN_IDENTITY:-}" ]; then
  [ "$APP" = "$OUTPUT_DIR/Holen.app" ] && [ -n "${HOLEN_VERSION:-}" ] && [ -n "${HOLEN_BUILD:-}" ] || exit 1
  case "$HOLEN_SIGN_IDENTITY" in
    "Developer ID Application: "*) ;;
    *) echo "Use a Developer ID Application identity." >&2; exit 1 ;;
  esac
  for item in "$APP/Contents/Helpers/stow" "$APP"; do
    codesign --force --options runtime --timestamp --sign "$HOLEN_SIGN_IDENTITY" "$item"
  done
else
  codesign --force --deep --sign - "$APP"
fi
codesign --verify --deep --strict "$APP"
ditto -c -k --keepParent "$APP" "$OUTPUT_DIR/Holen.zip"
echo "Built $APP"
