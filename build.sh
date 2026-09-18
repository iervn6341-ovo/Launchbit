#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
# A separately installed Command Line Tools toolchain is also supported:
# DEVELOPER_DIR=/Library/Developer/CommandLineTools bash build.sh
mkdir -p build/module-cache build/Launchbit.iconset dist/Launchbit.app/Contents/MacOS dist/Launchbit.app/Contents/Resources
SDK="$(xcrun --sdk macosx --show-sdk-path)"
if [[ ! -f Resources/LaunchbitIcon.png || Tools/MakeIcon.swift -nt Resources/LaunchbitIcon.png ]]; then
  xcrun swiftc -swift-version 5 -sdk "$SDK" -module-cache-path "$PWD/build/module-cache" Tools/MakeIcon.swift -o build/make-icon
  build/make-icon Resources/LaunchbitIcon.png
fi
xcrun swiftc -swift-version 5 -O -target arm64-apple-macosx14.0 -sdk "$SDK" \
  -module-cache-path "$PWD/build/module-cache" \
  Sources/*.swift -o dist/Launchbit.app/Contents/MacOS/Launchbit \
  -framework AppKit -framework AVFoundation -framework Carbon -framework CoreImage -framework ServiceManagement
cp Resources/Info.plist dist/Launchbit.app/Contents/Info.plist
if [[ ! -f dist/Launchbit.app/Contents/Resources/Launchbit.icns || Resources/LaunchbitIcon.png -nt dist/Launchbit.app/Contents/Resources/Launchbit.icns ]]; then
  while read -r size filename; do
    sips -z "$size" "$size" Resources/LaunchbitIcon.png --out "build/Launchbit.iconset/$filename" >/dev/null
  done <<'SIZES'
16 icon_16x16.png
32 icon_16x16@2x.png
32 icon_32x32.png
64 icon_32x32@2x.png
128 icon_128x128.png
256 icon_128x128@2x.png
256 icon_256x256.png
512 icon_256x256@2x.png
512 icon_512x512.png
1024 icon_512x512@2x.png
SIZES
  iconutil -c icns build/Launchbit.iconset -o dist/Launchbit.app/Contents/Resources/Launchbit.icns
fi
codesign --force --sign - dist/Launchbit.app
codesign --verify --strict --verbose=2 dist/Launchbit.app
echo "Built: $PWD/dist/Launchbit.app"
