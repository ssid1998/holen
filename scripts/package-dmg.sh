#!/bin/sh
# Holen v1 DMG naming (frozen): --internal -> Holen-Internal.dmg (local ad-hoc test only);
# public (no flag) -> Holen.dmg and requires a Developer ID Application signature on the app.
# Add --notarize (public Holen.dmg only) to submit to Apple notarytool, staple, and run spctl.
# Legacy Stow.zip/Stow.dmg names are retired; build-app.sh emits Holen.zip.
#
# Branded drag-to-Applications layout (rooh handoff,
# design/dmg/DMG_AND_MOVE_TO_APPS_HANDOFF.md): 920x400 Finder window with
# the multi-res TIFF in .background/, Holen.app at {302, 146} and the
# Applications shortcut at {618, 146}, converted to compressed UDZO.
# Width is 920 (not 660): Finder on macOS 27 enforces a 920pt minimum
# window width on open regardless of the stored bounds, so a 660-wide
# canvas left a white strip on the right (verified live 18 Dec).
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

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
background_src="$repo_root/Resources/dmg/holen-dmg-bg.tiff"
[ -f "$background_src" ] || {
  echo "Missing DMG background artwork: $background_src" >&2
  exit 1
}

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

if [ -e "/Volumes/$name" ]; then
  echo "A volume named $name is already mounted; detach it before packaging." >&2
  exit 1
fi

stage="$(mktemp -d "${TMPDIR:-/tmp}/${name}-volume.XXXXXX")"
rw_dir="$(mktemp -d "${TMPDIR:-/tmp}/${name}-rwsource.XXXXXX")"
rw_image="$rw_dir/image.dmg"
mountpoint=""
cleanup() {
  if [ -n "$mountpoint" ] && [ -e "$mountpoint" ]; then
    hdiutil detach -quiet "$mountpoint" >/dev/null 2>&1 || true
  fi
  rm -rf "$stage" "$rw_dir"
}
trap cleanup EXIT INT TERM

image="$dir/$name.dmg"
ditto "$app" "$stage/Holen.app"
ln -s /Applications "$stage/Applications"
mkdir "$stage/.background"
cp "$background_src" "$stage/.background/holen-dmg-bg.tiff"

stage_kb=$(du -sk "$stage" | awk '{print $1}')
rw_mb=$((stage_kb / 1024 + 32))
[ "$rw_mb" -ge 64 ] || rw_mb=64
hdiutil create -quiet -megabytes "$rw_mb" -volname "$name" -fs HFS+ "$rw_image"

attach_output=$(hdiutil attach -nobrowse "$rw_image")
mountpoint=$(printf '%s\n' "$attach_output" | tail -n 1 | awk -F '\t' '{print $NF}')
[ -n "$mountpoint" ] && [ -d "$mountpoint" ] || {
  echo "Could not determine the temporary DMG mount point." >&2
  exit 1
}
ditto "$stage" "$mountpoint"
chflags hidden "$mountpoint/.background"

layout_script="$rw_dir/layout.applescript"
# Absolute POSIX path for the background picture (relative colon paths are
# unreliable), bounds set after the picture/positions, and a settle delay
# before closing so Finder flushes .DS_Store. The final image is verified
# below; a layout attempt that does not land in .DS_Store fails packaging.
# The window origin varies per run: Finder only writes the bwsp bounds
# record when the bounds actually change, and it remembers the last
# bounds for /Volumes/$name across runs (verified live 17 Dec).
bounds_inset=$(( $$ % 17 ))
cat > "$layout_script" <<APPLESCRIPT
tell application "Finder"
    activate
    tell disk "$name"
        open
        delay 1
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set sidebar width of container window to 0
        set opts to the icon view options of container window
        set arrangement of opts to not arranged
        set icon size of opts to 112
        set text size of opts to 13
        set background picture of opts to POSIX file "/Volumes/$name/.background/holen-dmg-bg.tiff"
        set the bounds of container window to {200 + $bounds_inset, 140, 1120 + $bounds_inset, 568}
        set position of item "Holen.app" of container window to {302, 146}
        set position of item "Applications" of container window to {618, 146}
        delay 2
        close
        open
        update without registering applications
        delay 2
        close
    end tell
end tell
APPLESCRIPT

# Finder reports "busy" while another automation session is active;
# retry the whole layout script a bounded number of times.
finder_ok=0
for attempt in 1 2 3 4 5 6; do
  if osascript "$layout_script"; then
    # Finder occasionally drops either the background picture or the
    # bwsp bounds record on a single pass (verified live 17 Dec);
    # a second pass lands whichever the first missed, and records
    # already written persist in the volume's .DS_Store.
    osascript "$layout_script" || true
    finder_ok=1
    break
  fi
  echo "Finder layout attempt $attempt failed; retrying in 3s..." >&2
  sleep 3
done
[ "$finder_ok" = 1 ] || {
  echo "Could not apply the Finder DMG layout after 6 attempts." >&2
  exit 1
}
# Give Finder a moment to flush .DS_Store before detaching the image.
sleep 2

attempt=0
until [ ! -e "$mountpoint" ] || [ "$attempt" -ge 5 ]; do
  attempt=$((attempt + 1))
  if hdiutil detach -quiet "$mountpoint"; then
    break
  fi
  sleep 1
done
if [ -e "$mountpoint" ]; then
  hdiutil detach -quiet -force "$mountpoint" || true
fi
mountpoint=""

rm -f "$image"
hdiutil convert -quiet "$rw_image" -format UDZO -o "$image"

# Verify the branded layout actually landed in the finished image. (QA
# 17 Dec: a contents-verified DMG once shipped with backgroundType=none
# and a 920x466 window because nothing checked the .DS_Store.)
verify_mount="$(mktemp -d "${TMPDIR:-/tmp}/${name}-verify.XXXXXX")"
hdiutil attach -quiet -nobrowse -readonly "$image" -mountpoint "$verify_mount"
ds_store="$verify_mount/.DS_Store"
layout_ok=1
grep -a -F -q 'holen-dmg-bg.tiff' "$ds_store" || layout_ok=0
grep -a -F -q '{920, 428}' "$ds_store" || layout_ok=0
hdiutil detach -quiet "$verify_mount" >/dev/null 2>&1 || hdiutil detach -quiet -force "$verify_mount" >/dev/null 2>&1 || true
rmdir "$verify_mount" 2>/dev/null || true
if [ "$layout_ok" != 1 ]; then
  echo "Branded DMG layout verification failed: .DS_Store does not reference holen-dmg-bg.tiff in a 920x428 window. Finder may have been busy or in a bad state; fix that and re-run packaging." >&2
  rm -f "$image"
  exit 1
fi
echo "Verified branded DMG layout (.DS_Store references holen-dmg-bg.tiff, 920x428 window)."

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
