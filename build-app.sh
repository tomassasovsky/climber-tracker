#!/bin/sh
# Builds ClimberTracker.app into ./build (or $OUT)
set -e
cd "$(dirname "$0")"
MODEL="Models/yolo26${CT_BUNDLE_MODEL:-s}-pose.mlpackage"
if [ ! -d "$MODEL" ]; then
  echo "Missing $MODEL. Run Scripts/get-model.sh first." >&2
  exit 1
fi
swift build -c release --product ClimberTracker
APP=${OUT:-build}/ClimberTracker.app
mkdir -p "${OUT:-build}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/ClimberTracker "$APP/Contents/MacOS/"
mkdir -p "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# YOLO pose model, compiled for Core ML. Set CT_BUNDLE_MODEL=m for the larger, slower model.
xcrun coremlcompiler compile "$MODEL" "$APP/Contents/Resources/" >/dev/null
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Climber Tracker</string>
  <key>CFBundleDisplayName</key><string>Climber Tracker</string>
  <key>CFBundleIdentifier</key><string>local.climbertracker</string>
  <key>CFBundleExecutable</key><string>ClimberTracker</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
echo "Built $APP"
