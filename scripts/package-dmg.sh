#!/bin/sh
# Holen v1 DMG naming (frozen): --internal -> Holen-Internal.dmg (local ad-hoc test only);
# public (no flag) -> Holen.dmg and requires a Developer ID Application signature on the app.
# Add --notarize (public Holen.dmg only) to submit to Apple notarytool, staple, and run spctl.
# Legacy Stow.zip/Stow.dmg names are retired; build-app.sh emits Holen.zip.
set -eu

dir="${1:?Pass a fresh Holen build directory}"
shift

internal=0
notarize=0
for arg in "$@"; do
  case "$arg" in
    --internal) internal=1 ;;
    --notarize) notarize=1 ;;
    *)
      echo "Usage: $0 <build-dir> [--internal | --notarize]" >&2
      exit 2
      ;;
  esac
done

if [ "$internal" = 1 ] && [ "$notarize" = 1 ]; then
  echo "Cannot combine --internal with --notarize." >&2
  exit 2
fi

app="$dir/Holen.app"
codesign --verify --deep --strict "$app"

if [ "$internal" = 1 ]; then
  name=Holen-Internal
else
  codesign -dv --verbose=4 "$app" 2>&1 | grep -q '^Authority=Developer ID Application:' || {
    echo "Missing Developer ID Application signature." >&2
    exit 1
  }
  name=Holen
fi

stage="$(mktemp -d "${TMPDIR:-/tmp}/${name}-volume.XXXXXX")"
trap 'rm -rf "$stage"' EXIT INT TERM

image="$dir/$name.dmg"
ditto "$app" "$stage/Holen.app"
ln -s /Applications "$stage/Applications"
hdiutil create -quiet -volname "$name" -srcfolder "$stage" -format UDZO "$image"

if [ "$name" = Holen ]; then
  codesign --timestamp --sign "${HOLEN_SIGN_IDENTITY:?Signing identity required}" "$image"
  codesign --verify --strict "$image"
fi

hdiutil verify "$image"

if [ "$notarize" = 1 ]; then
  profile="${HOLEN_NOTARY_PROFILE:-holen-notary}"
  xcrun notarytool submit "$image" --keychain-profile "$profile" --wait
  xcrun stapler staple "$image"
  xcrun stapler validate "$image"
  spctl -a -t open --context context:primary-signature -v "$image"
fi

shasum -a 256 "$image"

if [ "$notarize" = 1 ]; then
  echo "Signed, notarized, stapled, and Gatekeeper-verified: $image"
else
  echo "Local image only. Public distribution requires --notarize (notarization, stapling and clean install checks)."
fi
