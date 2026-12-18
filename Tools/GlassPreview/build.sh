#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
app="$root/dist/Launchbit Glass Preview.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$root/build/glass-preview-cache"

xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macosx26.0" \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -module-cache-path "$root/build/glass-preview-cache" \
  "$root"/Tools/GlassPreview/*.swift -o "$contents/MacOS/LaunchbitGlassPreview"

cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>local.launchbit.glass-preview</string>
    <key>CFBundleExecutable</key>
    <string>LaunchbitGlassPreview</string>
    <key>CFBundleName</key>
    <string>Launchbit Glass Preview</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

plutil -lint "$contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
if [[ "${1:-}" == "--open" ]]; then
  open "$app"
fi
