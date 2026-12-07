#!/bin/sh
set -e
cd "$(dirname "$0")"
APP=Lyrics.app
mkdir -p "$APP/Contents/MacOS"
# Universal: one binary for Apple silicon and Intel.
T=$(mktemp -d)
swiftc -O -parse-as-library -target arm64-apple-macos14 Lyrics.swift -o "$T/arm64" & A=$!
swiftc -O -parse-as-library -target x86_64-apple-macos14 Lyrics.swift -o "$T/x86_64" & X=$!
wait $A; wait $X   # each wait fails the script (set -e) if that compile failed
lipo -create "$T/arm64" "$T/x86_64" -output "$APP/Contents/MacOS/Lyrics"; rm -rf "$T"
mkdir -p "$APP/Contents/Resources" && cp AppIcon.icns "$APP/Contents/Resources/"   # made from icon.png (1024px)
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.lyricssync</string>
  <key>CFBundleName</key><string>Lyrics</string>
  <key>CFBundleExecutable</key><string>Lyrics</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>0.3.2</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Lyrics reads what Music, Spotify or your browser is playing to show synced lyrics.</string>
</dict></plist>
EOF
codesign -s - --force "$APP"
touch "$APP"   # fresh bundle date, or Finder/Dock keep a stale cached icon (ditto and the zip preserve it)
echo "Built $APP"

# Install: quit the running copy (unsaved editor work is lost), replace /Applications/Lyrics.app, reopen.
# NO_INSTALL=1 ./build.sh just builds (e.g. for a release zip).
[ -n "$NO_INSTALL" ] && exit 0
pkill -x Lyrics && sleep 1 || true
rm -rf /Applications/Lyrics.app
ditto "$APP" /Applications/Lyrics.app
open /Applications/Lyrics.app
echo "Installed to /Applications/Lyrics.app"
