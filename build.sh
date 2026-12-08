#!/bin/sh
set -e
cd "$(dirname "$0")"
mkdir -p Cue.app/Contents/MacOS Cue.app/Contents/Resources
swiftc -O -swift-version 5 Cue.swift -o Cue.app/Contents/MacOS/Cue
cp AppIcon.icns Cue.app/Contents/Resources/
cat > Cue.app/Contents/Info.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Cue</string>
<key>CFBundleIdentifier</key><string>com.local.cue</string>
<key>CFBundleName</key><string>Cue</string>
<key>CFBundleDisplayName</key><string>Cue</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSUIElement</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Cue transcribes what you say so answers fit the conversation.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Cue transcribes the meeting on this Mac.</string>
<key>NSAudioCaptureUsageDescription</key><string>Cue listens to meeting audio to catch questions.</string>
</dict></plist>
EOF
for ID in $(security find-identity -v -p codesigning | awk '/Apple Development|Developer ID/ {print $2}') -; do
  codesign -s "$ID" --force Cue.app 2>/dev/null && Cue.app/Contents/MacOS/Cue --search check >/dev/null 2>&1 && break
done
echo signed with $ID
pkill -x Cue || true
rm -rf /Applications/Cue.app
cp -R Cue.app /Applications/
sleep 1
open /Applications/Cue.app
echo installed /Applications/Cue.app
