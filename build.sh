#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
VERSION="$(tr -d '[:space:]' < "${ROOT_DIR}/VERSION")"
APP_NAME="SmartShrink"
BUNDLE_ID="com.smartshrink.app"
BUILD_DIR="${ROOT_DIR}/build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
DMG_STAGING="${BUILD_DIR}/dmg_staging"
DMG_OUT="${ROOT_DIR}/${APP_NAME}-${VERSION}.dmg"

rm -rf "${BUILD_DIR}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

echo "Compiling ${APP_NAME} (arm64-apple-macosx14.0, -O)…"
swiftc -O -parse-as-library \
  -target arm64-apple-macosx14.0 \
  -framework SwiftUI \
  -framework AppKit \
  -framework ImageIO \
  -framework CoreGraphics \
  -framework CoreImage \
  -framework UniformTypeIdentifiers \
  -framework AVFoundation \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework AudioToolbox \
  -o "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" \
  "${ROOT_DIR}/SmartShrink.swift"

cat > "${APP_BUNDLE}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

if [ -f "${ROOT_DIR}/Resources/AppIcon.icns" ]; then
  cp "${ROOT_DIR}/Resources/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
fi

if [ -f "${ROOT_DIR}/readme.txt" ]; then
  cp "${ROOT_DIR}/readme.txt" "${APP_BUNDLE}/Contents/Resources/readme.txt"
fi

echo "Ad-hoc signing with Hardened Runtime ${APP_BUNDLE}…"
codesign --force --options runtime --sign - "${APP_BUNDLE}"

if [ "${1:-}" = "--dmg" ] || [ "${BUILD_DMG:-1}" = "1" ]; then
  echo "Packaging ${DMG_OUT}…"
  rm -rf "${DMG_STAGING}" "${DMG_OUT}"
  mkdir -p "${DMG_STAGING}"
  cp -R "${APP_BUNDLE}" "${DMG_STAGING}/"
  ln -s /Applications "${DMG_STAGING}/Applications"
  [ -f "${ROOT_DIR}/readme.txt" ] && cp "${ROOT_DIR}/readme.txt" "${DMG_STAGING}/readme.txt"
  [ -f "${ROOT_DIR}/READ_ME_If_Blocked.txt" ] && cp "${ROOT_DIR}/READ_ME_If_Blocked.txt" "${DMG_STAGING}/READ ME - 如何開啟 (If Blocked).txt"

  hdiutil create \
    -volname "${APP_NAME} ${VERSION}" \
    -srcfolder "${DMG_STAGING}" \
    -ov \
    -format UDZO \
    "${DMG_OUT}"
  echo "Built DMG: ${DMG_OUT}"
fi

echo "Done: ${APP_BUNDLE}"
