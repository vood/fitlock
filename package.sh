#!/bin/sh
# Builds a universal fitlock binary and packs it into build/fitlock-<version>.dmg.
# The binary is ad-hoc signed. For a build macOS opens without complaint, pass a Developer ID
# identity as $2 and a notarytool keychain profile as $3: the image is then notarized and stapled.
#   ./package.sh 1.1.0 "Developer ID Application" notarytool
set -e
cd "$(dirname "$0")"
VERSION="${1:-dev}"
IDENTITY="${2:--}"
PROFILE="${3:-}"
MIN=14.4
rm -rf build/dmg && mkdir -p build/dmg
for ARCH in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "$ARCH-apple-macos$MIN" \
    -framework AppKit -framework Network -framework CryptoKit -framework WebKit -framework AVFoundation \
    -framework CoreAudio -framework CoreMediaIO \
    -o "build/fitlock-$ARCH" Sources/*.swift
done
lipo -create build/fitlock-arm64 build/fitlock-x86_64 -output build/dmg/fitlock
rm build/fitlock-arm64 build/fitlock-x86_64
if [ "$IDENTITY" = "-" ]; then TS=--timestamp=none; else TS=--timestamp; fi
codesign --force --options runtime $TS --sign "$IDENTITY" build/dmg/fitlock
if [ -n "$PROFILE" ]; then
  STEPS='  /Volumes/fitlock/fitlock install
  ~/.local/bin/fitlock auth'
  NOTE='Open Terminal and run:'
else
  STEPS='  cp /Volumes/fitlock/fitlock ~/Downloads/fitlock
  xattr -c ~/Downloads/fitlock
  ~/Downloads/fitlock install
  ~/.local/bin/fitlock auth'
  NOTE='This build is not notarized by Apple, so macOS will not run it straight
from the disk image. Open Terminal and run:'
fi
cat > build/dmg/Install.txt <<TXT
fitlock $VERSION

$NOTE

$STEPS

"install" copies fitlock to ~/.local/bin and keeps it running in the menu bar.
"auth" needs your own Google OAuth client file first; see the README:
https://github.com/vood/fitlock
TXT
rm -f "build/fitlock-$VERSION.dmg"
hdiutil create -quiet -volname fitlock -srcfolder build/dmg -ov -format UDZO "build/fitlock-$VERSION.dmg"
rm -rf build/dmg
if [ -n "$PROFILE" ]; then
  codesign --force --sign "$IDENTITY" "build/fitlock-$VERSION.dmg"
  xcrun notarytool submit "build/fitlock-$VERSION.dmg" --keychain-profile "$PROFILE" --wait
  xcrun stapler staple "build/fitlock-$VERSION.dmg"
fi
echo "built build/fitlock-$VERSION.dmg"
