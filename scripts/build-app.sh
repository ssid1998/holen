#!/bin/sh
# Builds dist/Stow.app (universal, ad-hoc signed) and dist/Stow.zip.
set -eu
cd "$(dirname "$0")/.."

set --
if [ "${STOW_BETA:-0}" = 1 ]; then
  [ "${STOW_TRIAL:-0}" != 1 ] || exit 1
  set -- -Xswiftc -DSTOW_BETA
fi
if [ "${STOW_TRIAL:-0}" = 1 ]; then set -- -Xswiftc -DSTOW_TRIAL; fi
swift build -c release --arch arm64 --arch x86_64 "$@"
BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
BIN="$BIN_DIR/Stow"
CLI_BIN="$BIN_DIR/StowCLI"

VERSION="$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')"
VERSION="${VERSION:-1.0}"
OUTPUT_DIR="${STOW_OUTPUT_DIRECTORY:-dist/build-$(date +%Y%m%d-%H%M%S)}"
if [ -e "$OUTPUT_DIR" ]; then
  echo "Refusing to overwrite existing output directory: $OUTPUT_DIR" >&2
  exit 1
fi
mkdir -p "$OUTPUT_DIR"
APP="$OUTPUT_DIR/Stow.app"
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
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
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
  plutil -replace CFBundleDisplayName -string "Stow Trial" "$APP/Contents/Info.plist"
  plutil -remove CFBundleURLTypes "$APP/Contents/Info.plist"
  mv "$APP" "$OUTPUT_DIR/Stow Trial.app"
  APP="$OUTPUT_DIR/Stow Trial.app"
fi
if [ "${STOW_BETA:-0}" = 1 ]; then
  plutil -replace CFBundleIdentifier -string com.siddhanth.stow.beta "$APP/Contents/Info.plist"
  plutil -replace CFBundleName -string "Holen Beta" "$APP/Contents/Info.plist"
  plutil -replace CFBundleDisplayName -string "Holen Beta" "$APP/Contents/Info.plist"
  mv "$APP" "$OUTPUT_DIR/Holen Beta.app"
  APP="$OUTPUT_DIR/Holen Beta.app"
fi
codesign --force --deep --sign - "$APP"
ditto -c -k --keepParent "$APP" "$OUTPUT_DIR/Stow.zip"
echo "Built $APP"
