#!/bin/sh
# Builds "build/Pocket Finder.app". Set VERSION to give it a version number.
set -eu
version="${VERSION:-0.0.0}"
cd "$(dirname "$0")/.."
swift build -c release --product PocketFinder
app="build/Pocket Finder.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/PocketFinder "$app/Contents/MacOS/"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>PocketFinder</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIdentifier</key><string>org.bert.pocket-finder</string>
<key>CFBundleName</key><string>Pocket Finder</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$version</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSRemovableVolumesUsageDescription</key><string>Pocket Finder reads and writes your Pocket's SD card.</string>
</dict></plist>
P
codesign --force --sign - "$app"
echo "Built $app"
