#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}/.."
cd "$ROOT"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Sources/Slipstream/Info.plist)"
ARCH="$(uname -m)"
APP="$PWD/.build/Slipstream.app"
DMG="$PWD/.build/Slipstream-${VERSION}-${ARCH}.dmg"
STAGE="$PWD/.build/dmg-stage"
BG_DIR="$STAGE/.background"

if [[ "${1:-}" != "--skip-build" ]]; then
  zsh Scripts/build.sh
elif [[ ! -d "$APP" ]]; then
  printf 'Missing %s; run Scripts/build.sh first.\n' "$APP" >&2
  exit 1
fi

# Keep temporary files under an isolated /tmp directory so Finder's .DS_Store
# bookmark metadata never embeds the builder's /Users/<name> home path.
TMP_WORK="$(mktemp -d /tmp/slipstream-dmg.XXXXXX)"
RW_DMG="$TMP_WORK/Slipstream-rw.dmg"
MOUNT_PLIST="$TMP_WORK/mount.plist"
MOUNT_DIR=""

cleanup() {
  if [[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]]; then
    hdiutil detach "$MOUNT_DIR" -force -quiet 2>/dev/null || true
  fi
  rm -rf "$TMP_WORK" "$STAGE"
}
trap cleanup EXIT

rm -rf "$STAGE" "$DMG"
mkdir -p "$BG_DIR"

# Copy without preserving local extended attributes (strips com.apple.macl / quarantine;
# note that macOS SIP may still attach opaque kernel com.apple.provenance tags locally).
export COPYFILE_DISABLE=1
cp -pRX "$APP" "$STAGE/Slipstream.app"
cp -X Assets/dmg-background.png "$BG_DIR/background.png"
ln -s /Applications "$STAGE/Applications"
xattr -cr "$STAGE" 2>/dev/null || true

# Create read-write DMG with headroom for styling and custom volume icon
# (converted to tight compressed UDZO below).
hdiutil create \
  -srcfolder "$STAGE" \
  -size 25m \
  -volname "Slipstream" \
  -fs HFS+ \
  -format UDRW \
  -ov \
  "$RW_DMG" >/dev/null

# Attach using -plist so deprecation notices never corrupt mount-point parsing.
hdiutil attach -readwrite -noverify -noautoopen -plist "$RW_DMG" > "$MOUNT_PLIST" 2>/dev/null
MOUNT_DIR="$(python3 - "$MOUNT_PLIST" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    data = plistlib.load(f)
for ent in data.get("system-entities", []):
    mp = ent.get("mount-point")
    if mp:
        print(mp)
        break
PY
)"

if [[ -z "$MOUNT_DIR" || ! -d "$MOUNT_DIR" ]]; then
  printf 'Failed to mount staging DMG.\n' >&2
  exit 1
fi

# Style Finder window using POSIX file paths so hidden .background resolves cleanly.
BG_POSIX="$MOUNT_DIR/.background/background.png"
sleep 1
if ! osascript <<EOF
tell application "Finder"
  tell disk "Slipstream"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 140, 860, 588}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 108
    set background picture of viewOptions to (POSIX file "$BG_POSIX" as alias)
    set position of item "Slipstream.app" of container window to {170, 195}
    set position of item "Applications" of container window to {490, 195}
    update without registering applications
    delay 2
    close
  end tell
end tell
EOF
then
  printf 'Warning: Finder window styling was skipped (headless or Automation denied).\n' >&2
fi

# Wait briefly for Finder to flush .DS_Store to disk before detaching.
for _ in 1 2 3 4 5; do
  if [[ -f "$MOUNT_DIR/.DS_Store" ]] && LC_ALL=C grep -aq "backgroundImageAlias" "$MOUNT_DIR/.DS_Store" 2>/dev/null; then
    break
  fi
  sleep 1
done

# Scrub any host macOS volume UUID embedded by Finder inside .DS_Store bookmarks
# (same-length zero UUID preserves B-tree/bookmark offsets while removing host identifiers).
if [[ -f "$MOUNT_DIR/.DS_Store" ]]; then
  python3 - "$MOUNT_DIR/.DS_Store" <<'PY'
import plistlib, subprocess, sys
ds_path = sys.argv[1]
uuids = set()
for vol in ("/", "/System/Volumes/Data"):
    try:
        out = subprocess.check_output(["diskutil", "info", "-plist", vol], stderr=subprocess.DEVNULL)
        d = plistlib.loads(out)
        for key in ("VolumeUUID", "DiskUUID", "APFSContainerUUID"):
            v = d.get(key)
            if isinstance(v, str) and len(v) == 36:
                uuids.add(v)
    except Exception:
        pass
raw = open(ds_path, "rb").read()
zero = b"00000000-0000-0000-0000-000000000000"
changed = False
for u in uuids:
    for enc in (u.encode("ascii"), u.lower().encode("ascii")):
        if enc in raw:
            raw = raw.replace(enc, zero)
            changed = True
if changed:
    with open(ds_path, "wb") as f:
        f.write(raw)
PY
fi

# Install custom volume icon after Finder closes so Finder does not strip it,
# disable Spotlight indexing, and lock .DS_Store so Finder cannot overwrite it on detach.
cp -X Assets/Slipstream.icns "$MOUNT_DIR/.VolumeIcon.icns"
SetFile -c icnC "$MOUNT_DIR/.VolumeIcon.icns" 2>/dev/null || true
SetFile -a C "$MOUNT_DIR" 2>/dev/null || true
touch "$MOUNT_DIR/.metadata_never_index"
rm -rf "$MOUNT_DIR/.fseventsd" "$MOUNT_DIR/.Trashes"
if [[ -f "$MOUNT_DIR/.DS_Store" ]]; then
  chmod 444 "$MOUNT_DIR/.DS_Store"
  chflags uchg "$MOUNT_DIR/.DS_Store"
fi
sync
hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach "$MOUNT_DIR" -force -quiet
MOUNT_DIR=""

# Convert to compressed read-only UDZO DMG.
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null

# Verify DMG integrity and write basename-only checksum (no local machine paths).
hdiutil verify "$DMG" >/dev/null
(cd "$PWD/.build" && shasum -a 256 "Slipstream-${VERSION}-${ARCH}.dmg" > "Slipstream-${VERSION}-${ARCH}.dmg.sha256")
printf 'Packaged %s\n' "$DMG"
cat "${DMG}.sha256"
