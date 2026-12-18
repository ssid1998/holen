#!/bin/sh
# Holen v1 packaging (frozen): version 1.0.0, build 1 unless HOLEN_VERSION/HOLEN_BUILD are set explicitly.
# Builds Holen.app (universal) and Holen.zip (legacy Stow.zip name is retired).
# Default signing is local ad-hoc for internal testing only. Public distribution
# requires HOLEN_SIGN_IDENTITY="Developer ID Application: ..." plus notarization,
# stapling and clean-install checks (see scripts/package-dmg.sh); never publish ad-hoc builds.
# The torrent helper (holen-torrentd) is built from torrent-helper/ when Homebrew's
# libtorrent-rasterbar + cmake are present, or taken from STOW_TORRENT_HELPER / Helpers/.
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
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Frameworks" "$APP/Contents/Resources" "$APP/Contents/Resources/Fonts"
cp "$BIN" "$APP/Contents/MacOS/Stow"
cp "$CLI_BIN" "$APP/Contents/Helpers/stow"

# Torrent helper: prebuilt override, repo-root Helpers/ copy, or build from torrent-helper/ source.
if [ -n "${STOW_TORRENT_HELPER:-}" ] && [ -f "$STOW_TORRENT_HELPER" ]; then
  cp "$STOW_TORRENT_HELPER" "$APP/Contents/Helpers/holen-torrentd"
  chmod 755 "$APP/Contents/Helpers/holen-torrentd"
elif [ -f Helpers/holen-torrentd ]; then
  cp Helpers/holen-torrentd "$APP/Contents/Helpers/holen-torrentd"
  chmod 755 "$APP/Contents/Helpers/holen-torrentd"
elif [ -f torrent-helper/CMakeLists.txt ] && command -v cmake >/dev/null 2>&1; then
  TORRENT_BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/holen-torrent-build.XXXXXX")"
  if cmake -S torrent-helper -B "$TORRENT_BUILD_DIR" -DCMAKE_BUILD_TYPE=Release >/dev/null && cmake --build "$TORRENT_BUILD_DIR" --target holen-torrentd >/dev/null; then
    cp "$TORRENT_BUILD_DIR/holen-torrentd" "$APP/Contents/Helpers/holen-torrentd"
    chmod 755 "$APP/Contents/Helpers/holen-torrentd"
  else
    echo "Warning: torrent helper build failed; Torrents will show helper-unavailable." >&2
  fi
  rm -rf "$TORRENT_BUILD_DIR"
else
  echo "Warning: no torrent helper available; Torrents will show helper-unavailable." >&2
fi
# Bundle the helper's non-system libraries into Contents/Frameworks with @loader_path rewrites.
if [ -f "$APP/Contents/Helpers/holen-torrentd" ]; then
  python3 scripts/bundle-helper-libs.py "$APP"
fi

if [ -n "${STOW_LLAMA_HELPER:-}" ] && [ -f "$STOW_LLAMA_HELPER" ]; then
  cp "$STOW_LLAMA_HELPER" "$APP/Contents/Helpers/llama-cli"
  chmod 755 "$APP/Contents/Helpers/llama-cli"
elif [ -f Helpers/llama-cli ]; then
  cp Helpers/llama-cli "$APP/Contents/Helpers/llama-cli"
  chmod 755 "$APP/Contents/Helpers/llama-cli"
fi

if [ -d Helpers/Frameworks ]; then
  for dylib in Helpers/Frameworks/*.dylib; do
    [ -f "$dylib" ] || continue
    cp "$dylib" "$APP/Contents/Frameworks/"
  done
fi

cp LICENSE "$APP/Contents/Resources/LICENSE"
cp THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"
if [ -d Sources/Stow/Resources/Fonts ]; then
  cp -R Sources/Stow/Resources/Fonts/. "$APP/Contents/Resources/Fonts/"
fi
if [ -d Resources/QuickActions ]; then
  cp -R Resources/QuickActions "$APP/Contents/Resources/"
fi
if [ -d "$BIN_DIR/Stow_Stow.bundle" ]; then
  cp -R "$BIN_DIR/Stow_Stow.bundle" "$APP/Contents/Resources/"
fi
swift scripts/make-icon.swift "$OUTPUT_DIR/AppIcon.iconset"
iconutil -c icns "$OUTPUT_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
# Keep the intermediate iconset in this new build directory for inspection.

if [ -d Extension ]; then
  rsync -a --exclude test --exclude node_modules --exclude safari Extension/ "$APP/Contents/Resources/Extension/"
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
      <key>CFBundleURLSchemes</key><array><string>stow</string><string>holen</string></array>
    </dict>
    <dict>
      <key>CFBundleURLName</key><string>com.siddhanth.stow.torrent</string>
      <key>CFBundleURLSchemes</key><array><string>magnet</string></array>
    </dict>
  </array>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>BitTorrent torrent file</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Owner</string>
      <key>LSItemContentTypes</key><array><string>com.siddhanth.stow.torrent</string></array>
    </dict>
  </array>
  <key>UTImportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>com.siddhanth.stow.torrent</string>
      <key>UTTypeDescription</key><string>BitTorrent torrent file</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string></array>
      <key>UTTypeTagSpecification</key>
      <dict>
        <key>public.filename-extension</key><array><string>torrent</string></array>
        <key>public.mime-type</key><array><string>application/x-bittorrent</string></array>
      </dict>
    </dict>
  </array>
</dict>
</plist>
PLIST

if [ "${STOW_TRIAL:-0}" = 1 ]; then
  plutil -replace CFBundleIdentifier -string com.siddhanth.stow.trial "$APP/Contents/Info.plist"
  plutil -replace CFBundleDisplayName -string "Holen Trial" "$APP/Contents/Info.plist"
  plutil -remove CFBundleURLTypes "$APP/Contents/Info.plist"
  plutil -remove CFBundleDocumentTypes "$APP/Contents/Info.plist"
  plutil -remove UTImportedTypeDeclarations "$APP/Contents/Info.plist"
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
# Verify bundled Mach-O files. The main binary must be universal; the torrent helper
# may be arm64-only (Homebrew libtorrent is Apple-silicon only). Nothing may keep
# linking Homebrew or other local paths after library bundling.
verify_universal_binary() {
  bin_path="$1"
  archs="$(lipo -archs "$bin_path" 2>/dev/null || true)"
  has_arm64=0
  has_x86_64=0
  for arch in $archs; do
    case "$arch" in
      arm64) has_arm64=1 ;;
      x86_64) has_x86_64=1 ;;
    esac
  done
  if [ "$has_arm64" != 1 ] || [ "$has_x86_64" != 1 ]; then
    echo "Expected universal (arm64 + x86_64) binary at $bin_path, got: ${archs:-non-Mach-O}" >&2
    exit 1
  fi
}

verify_no_local_dylib_leaks() {
  bin_path="$1"
  leaks="$(otool -L "$bin_path" | tail -n +2 | awk '{print $1}' | grep -E '^(/opt/homebrew/|/usr/local/|/Users/)' || true)"
  if [ -n "$leaks" ]; then
    echo "Disallowed non-system dylib dependency in $bin_path:" >&2
    echo "$leaks" >&2
    exit 1
  fi
}

verify_universal_binary "$APP/Contents/MacOS/Stow"
verify_no_local_dylib_leaks "$APP/Contents/MacOS/Stow"
for helper in "$APP/Contents/Helpers/"*; do
  [ -f "$helper" ] || continue
  verify_no_local_dylib_leaks "$helper"
  case "$helper" in
    */holen-torrentd) ;;
    *) verify_universal_binary "$helper" ;;
  esac
done
for dylib in "$APP/Contents/Frameworks/"*.dylib; do
  [ -f "$dylib" ] || continue
  verify_no_local_dylib_leaks "$dylib"
done
rmdir "$APP/Contents/Frameworks" 2>/dev/null || true

# Safari Web Extension appex. Safari discovers app extensions inside the
# installed app bundle (Safari Settings, Extensions pane). Resources are
# the shared web extension with a Safari manifest variant; the native
# principal class is a deliberate no-op (all logic is JavaScript). The
# appex is signed inside-out in the signing section below.
SAFARI_APPEX="$APP/Contents/PlugIns/HolenExtension.appex"
mkdir -p "$SAFARI_APPEX/Contents/MacOS" "$SAFARI_APPEX/Contents/Resources"
rsync -a --exclude test --exclude node_modules --exclude safari Extension/ "$SAFARI_APPEX/Contents/Resources/"
python3 scripts/make-safari-manifest.py Extension/manifest.json "$SAFARI_APPEX/Contents/Resources/manifest.json" "$VERSION"
clang -arch arm64 -arch x86_64 -framework Foundation Extension/safari/SafariExtensionHandler.m -o "$SAFARI_APPEX/Contents/MacOS/HolenExtension"
verify_universal_binary "$SAFARI_APPEX/Contents/MacOS/HolenExtension"
APP_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")"
APPEX_PLIST="$SAFARI_APPEX/Contents/Info.plist"
# PlistBuddy creates the file on first Add (macOS 27 plutil has no -create).
/usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string Holen" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string HolenExtension" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $APP_ID.SafariExtension" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleInfoDictionaryVersion string 6.0" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleName string HolenExtension" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundlePackageType string XPC!" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $VERSION" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $BUILD_NUMBER" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string 14.0" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Add :NSExtension dict" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Add :NSExtension:NSExtensionPointIdentifier string com.apple.Safari.extension" "$APPEX_PLIST"
/usr/libexec/PlistBuddy -c "Add :NSExtension:NSExtensionPrincipalClass string SafariExtensionHandler" "$APPEX_PLIST"

# Inside-out signing (no deprecated --deep for signing): frameworks, helpers, main binary, then the app.
if [ -n "${HOLEN_SIGN_IDENTITY:-}" ]; then
  [ "$APP" = "$OUTPUT_DIR/Holen.app" ] && [ -n "${HOLEN_VERSION:-}" ] && [ -n "${HOLEN_BUILD:-}" ] || exit 1
  case "$HOLEN_SIGN_IDENTITY" in
    "Developer ID Application: "*) ;;
    *) echo "Use a Developer ID Application identity." >&2; exit 1 ;;
  esac
  SIGN_FLAGS="--options runtime --timestamp --sign $HOLEN_SIGN_IDENTITY"
else
  SIGN_FLAGS="--sign -"
fi
sign_target() {
  codesign --force $SIGN_FLAGS "$1"
}
if [ -d "$APP/Contents/Frameworks" ]; then
  for dylib in "$APP/Contents/Frameworks/"*.dylib; do
    [ -f "$dylib" ] || continue
    sign_target "$dylib"
  done
fi
for helper in "$APP/Contents/Helpers/"*; do
  [ -f "$helper" ] || continue
  sign_target "$helper"
done
if [ -d "$APP/Contents/PlugIns" ]; then
  for appex in "$APP/Contents/PlugIns/"*; do
    [ -d "$appex" ] || continue
    case "$appex" in
      *HolenExtension.appex) codesign --force $SIGN_FLAGS --entitlements Extension/safari/HolenExtension.entitlements "$appex" ;;
      *) sign_target "$appex" ;;
    esac
  done
fi
sign_target "$APP/Contents/MacOS/Stow"
sign_target "$APP"
codesign --verify --deep --strict "$APP"
ditto -c -k --keepParent "$APP" "$OUTPUT_DIR/Holen.zip"
echo "Built $APP"
