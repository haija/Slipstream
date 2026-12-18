#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}/.."
cd "$ROOT"

APP="$PWD/.build/Slipstream.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/OpenSource"

# Build with privacy-preserving source path remapping so local workspace paths
# are never embedded in the compiled binary.
xcrun swiftc \
  -swift-version 5 \
  -O \
  -D SLIPSTREAM_APP \
  -file-prefix-map "$PWD=." \
  -debug-prefix-map "$PWD=." \
  Sources/Slipstream/main.swift \
  Sources/Slipstream/SpacesController.swift \
  Sources/Slipstream/TrackpadCompletion.swift \
  Sources/Slipstream/TapLifecycle.swift \
  Sources/Slipstream/KeyboardSwitching.swift \
  Sources/Slipstream/AnimationTiming.swift \
  Sources/Slipstream/DisplayPacing.swift \
  Sources/Vendor/SpaceRabbit/*.swift \
  -o "$APP/Contents/MacOS/Slipstream" \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics

strip -x "$APP/Contents/MacOS/Slipstream"

cp Sources/Slipstream/Info.plist "$APP/Contents/Info.plist"
cp Assets/Slipstream.icns "$APP/Contents/Resources/Slipstream.icns"

# Bundle licenses, notices, and MPL-2.0 modified sources inside the app bundle.
cp LICENSE "$APP/Contents/Resources/OpenSource/LICENSE"
cp THIRD_PARTY.md "$APP/Contents/Resources/OpenSource/THIRD_PARTY.md"
ditto Sources/Vendor "$APP/Contents/Resources/OpenSource/Vendor"

# Default to ad-hoc signing so personal Apple Development certificates/emails
# are never accidentally embedded in public builds. Set SLIPSTREAM_SIGN_IDENTITY
# explicitly if signing with your own Developer ID Application certificate.
IDENTITY="${SLIPSTREAM_SIGN_IDENTITY:--}"
if [[ "$IDENTITY" == "-" ]]; then
  codesign --force --sign - --identifier io.github.haija.Slipstream "$APP"
else
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
fi

codesign --verify --strict "$APP"
"$APP/Contents/MacOS/Slipstream" --self-test

printf 'Built %s (signed with: %s)\n' "$APP" "$IDENTITY"
