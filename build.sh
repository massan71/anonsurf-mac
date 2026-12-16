#!/bin/bash
# Builds AnonSurf.app: one universal binary (Apple silicon + Intel) that is
# both the menu bar app and the anonsurf-mac command-line tool.
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(sed -n 's/.*static let version = "\([^"]*\)".*/\1/p' Sources/Engine.swift)
[ -n "$VERSION" ] || { echo "cannot read version from Sources/Engine.swift" >&2; exit 1; }

APP=build/AnonSurf.app
rm -rf "$APP" build/obj
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj

for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 \
    -target "$arch-apple-macos13.0" \
    -o "build/obj/AnonSurf-$arch" Sources/*.swift
done
lipo -create -output "$APP/Contents/MacOS/AnonSurf" build/obj/AnonSurf-arm64 build/obj/AnonSurf-x86_64
rm -rf build/obj

# App icon: render once from Tools/make-icon.swift, then reuse Resources/AppIcon.icns.
if [ ! -f Resources/AppIcon.icns ]; then
  mkdir -p Resources
  swift Tools/make-icon.swift Resources/icon-1024.png >/dev/null
  ICONSET=$(mktemp -d)/AppIcon.iconset
  mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s Resources/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    d=$((s * 2))
    sips -z $d $d Resources/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
  rm -rf "$(dirname "$ICONSET")"
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>AnonSurf</string>
  <key>CFBundleDisplayName</key><string>AnonSurf</string>
  <key>CFBundleIdentifier</key><string>net.sangalli.anonsurf-mac</string>
  <key>CFBundleExecutable</key><string>AnonSurf</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
EOF

codesign --force --sign - "$APP" >/dev/null
echo "Built $APP $VERSION (universal)"
