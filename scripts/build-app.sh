#!/bin/sh
# Builds dist/Stow.app (universal, ad-hoc signed) and dist/Stow.zip.
set -eu
cd "$(dirname "$0")/.."

swift build -c release --arch arm64 --arch x86_64
BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
BIN="$BIN_DIR/Stow"
CLI_BIN="$BIN_DIR/StowCLI"

VERSION="$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')"
VERSION="${VERSION:-1.0}"
APP=dist/Stow.app
rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Stow"
cp "$CLI_BIN" "$APP/Contents/Helpers/stow"
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"

swift scripts/make-icon.swift dist/AppIcon.iconset
iconutil -c icns dist/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf dist/AppIcon.iconset

if [ -d Extension ]; then
  rsync -a --exclude test --exclude node_modules Extension/ "$APP/Contents/Resources/Extension/"
  sed -i '' "s/\"version\": \"[0-9.]*\"/\"version\": \"$VERSION\"/" "$APP/Contents/Resources/Extension/manifest.json"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Stow</string>
  <key>CFBundleDisplayName</key><string>Stow</string>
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

codesign --force --deep --sign - "$APP"
ditto -c -k --keepParent "$APP" dist/Stow.zip
echo "Built $APP"
