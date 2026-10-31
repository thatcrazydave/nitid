#!/bin/bash
# Builds build/Nitid.app: release binaries for Apple silicon, the Core ML models, the icon and an Info.plist,
# signed ad hoc with the hardened runtime. SIGN_IDENTITY signs with a real certificate instead.
set -euo pipefail
cd "$(dirname "$0")/.."

NAME=Nitid
VERSION=${VERSION:-0.1.0}
BUNDLE_ID=${BUNDLE_ID:-app.nitid.mac}
APP="build/$NAME.app"

[ -d models/compiled ] || { echo "models/compiled is missing: run models/.venv/bin/python models/convert.py first" >&2; exit 1; }
swift build -c release --arch arm64 --product Nitid
swift build -c release --arch arm64 --product nitid-cli
BIN=$(swift build -c release --arch arm64 --show-bin-path)

rm -rf "build/$NAME.app" build/AppIcon.iconset
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Models"
cp "$BIN/Nitid" "$BIN/nitid-cli" "$APP/Contents/MacOS/"
cp -R models/compiled/*.mlmodelc "$APP/Contents/Resources/Models/"
cp NOTICE "$APP/Contents/Resources/"
swift scripts/make-icon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>$NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSArchitecturePriority</key><array><string>arm64</string></array>
  <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>Includes Real-ESRGAN models, BSD-3-Clause, Copyright (c) 2021 Xintao Wang.</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Image</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>public.image</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Movie</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>public.movie</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

codesign --force --options runtime --timestamp=none --sign "${SIGN_IDENTITY:--}" "$APP/Contents/MacOS/nitid-cli"
codesign --force --options runtime --timestamp=none --sign "${SIGN_IDENTITY:--}" "$APP"
codesign --verify --strict "$APP"
du -sh "$APP"
