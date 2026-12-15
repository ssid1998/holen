#!/bin/sh
# Holen v1 DMG naming (frozen): --internal -> Holen-Internal.dmg (local ad-hoc test only);
# public (no flag) -> Holen.dmg and requires a Developer ID Application signature on the app.
# Legacy Stow.zip/Stow.dmg names are retired; build-app.sh emits Holen.zip.
# Local packaging only. Never submits to Apple or publishes; public still needs notarization + stapling.
set -eu
dir="${1:?Pass a fresh Holen build directory}"
app="$dir/Holen.app"
codesign --verify --deep --strict "$app"
case "${2:-}" in
  --internal) name=Holen-Internal ;;
  "")
    codesign -dv --verbose=4 "$app" 2>&1 | grep -q '^Authority=Developer ID Application:' || {
      echo "Missing Developer ID Application signature." >&2
      exit 1
    }
    name=Holen ;;
  *) exit 2 ;;
esac
stage="$dir/$name-volume"
image="$dir/$name.dmg"
mkdir "$stage"
ditto "$app" "$stage/Holen.app"
ln -s /Applications "$stage/Applications"
hdiutil create -quiet -volname "$name" -srcfolder "$stage" -format UDZO "$image"
if [ "$name" = Holen ]; then
  codesign --timestamp --sign "${HOLEN_SIGN_IDENTITY:?Signing identity required}" "$image"
  codesign --verify --strict "$image"
fi
hdiutil verify "$image"
shasum -a 256 "$image"
echo "Local image only. Public distribution requires notarization, stapling and clean install checks."
