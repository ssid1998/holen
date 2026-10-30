#!/bin/sh
# Builds dist/MDM.app (universal, ad-hoc signed) and dist/MDM.zip.
set -eu
cd "$(dirname "$0")/.."

swift build -c release --arch arm64 --arch x86_64
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/MDM"

# The version is the latest release tag, so Options and the extension show which build is running.
VERSION="$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')"
VERSION="${VERSION:-1.0}"
APP=dist/MDM.app
rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MDM"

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
  <key>CFBundleName</key><string>MDM</string>
  <key>CFBundleDisplayName</key><string>MDM</string>
  <key>CFBundleIdentifier</key><string>com.rizaardiyanto.mdm</string>
  <key>CFBundleExecutable</key><string>MDM</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>com.rizaardiyanto.mdm</string>
      <key>CFBundleURLSchemes</key><array><string>mdm</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP"
ditto -c -k --keepParent "$APP" dist/MDM.zip
echo "Built $APP"
