#!/bin/bash
set -e

APP_NAME="M558Utility"
APP_BUNDLE="${APP_NAME}.app"
SWIFT_SOURCE="M558Utility.swift"

echo "🔨 Building ${APP_NAME}..."

# Clean previous build
rm -rf "${APP_BUNDLE}"

# Create .app bundle structure
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

# Copy Info.plist
cp Info.plist "${APP_BUNDLE}/Contents/"

# Copy app icon
cp AppIcon.icns "${APP_BUNDLE}/Contents/Resources/"

# Compile Swift source
swiftc -O \
    -o "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" \
    "${SWIFT_SOURCE}" \
    -framework Cocoa \
    -framework CoreGraphics \
    -framework IOKit

echo "✅ Build complete: ${APP_BUNDLE}"
echo ""
echo "📋 Usage:"
echo "   open ${APP_BUNDLE}                     # Launch the app"
echo "   cp -r ${APP_BUNDLE} /Applications/     # Install to Applications"
echo ""
echo "⚠️  First launch:"
echo "   1. Grant Accessibility permission in System Settings"
echo "   2. Grant Automation permission for System Events"
