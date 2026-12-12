#!/bin/bash
# Builds NotchBar.app next to this script and launches it.
# Needs Xcode Command Line Tools:  xcode-select --install
set -e
cd "$(dirname "$0")"

APP="NotchBar.app"
ARCH="$(uname -m)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling for $ARCH ..."
# Swift macro plugins live inside the toolchain; tell swiftc where (harmless if unused).
TOOLCHAIN="$(dirname "$(dirname "$(xcrun -f swiftc)")")"
PLUGIN_FLAGS=""
for d in "$TOOLCHAIN/lib/swift/host/plugins" "$TOOLCHAIN/local/lib/swift/host/plugins"; do
  [ -d "$d" ] && PLUGIN_FLAGS="$PLUGIN_FLAGS -plugin-path $d"
done
swiftc -O -parse-as-library $PLUGIN_FLAGS \
  -target "${ARCH}-apple-macos13.0" \
  -framework Cocoa -framework SwiftUI -framework IOKit \
  -framework EventKit -framework Carbon -framework ServiceManagement \
  NotchBar.swift -o "$APP/Contents/MacOS/NotchBar"

echo "Building now-playing helper ..."
clang -dynamiclib -fobjc-arc -framework Foundation -O2 \
  mradapter.m -o "$APP/Contents/Resources/mradapter.dylib"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>               <string>NotchBar</string>
    <key>CFBundleDisplayName</key>        <string>NotchBar</string>
    <key>CFBundleIdentifier</key>         <string>com.kunal.notchbar</string>
    <key>CFBundleExecutable</key>         <string>NotchBar</string>
    <key>CFBundlePackageType</key>        <string>APPL</string>
    <key>CFBundleShortVersionString</key> <string>1.0</string>
    <key>CFBundleVersion</key>            <string>10</string>
    <key>LSMinimumSystemVersion</key>     <string>13.0</string>
    <key>LSUIElement</key>                <true/>
    <key>NSHighResolutionCapable</key>    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>NotchBar reads the current track from Spotify / Music, controls playback and sets the volume.</string>
    <key>NSCalendarsUsageDescription</key>
    <string>NotchBar shows today's events in the notch card.</string>
    <key>NSCalendarsFullAccessUsageDescription</key>
    <string>NotchBar shows today's events in the notch card.</string>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP"
echo "Built $APP"
pkill -x NotchBar 2>/dev/null || true
sleep 0.5
open "$APP"
echo "Launched. Hover the notch (or press Option+Space). Quit from the menu-bar icon."
