#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="MeetingPony"
BUNDLE_DIR="$ROOT_DIR/build/${APP_NAME}.app"
CONTENTS_DIR="$BUNDLE_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "Building ${APP_NAME} (release)..."
cd "$ROOT_DIR"
SDK_ARGS=()
if [ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]; then
    SDK_ARGS=(--sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk)
fi
swift build -c release "${SDK_ARGS[@]}"

BIN_DIR="$(swift build -c release "${SDK_ARGS[@]}" --show-bin-path)"
BIN_PATH="$BIN_DIR/$APP_NAME"
BUNDLE_RESOURCES="$BIN_DIR/${APP_NAME}_${APP_NAME}.bundle"

rm -rf "$BUNDLE_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

# Copy SwiftPM resource bundle & direct Resources inside Contents/Resources for clean codesigning
if [ -d "$BUNDLE_RESOURCES" ]; then
    cp -R "$BUNDLE_RESOURCES" "$RESOURCES_DIR/"
fi
if [ -f "$ROOT_DIR/Sources/MeetingPony/Resources/demo_call.wav" ]; then
    cp "$ROOT_DIR/Sources/MeetingPony/Resources/demo_call.wav" "$RESOURCES_DIR/demo_call.wav"
fi

# Generate macOS .icns icon from assets/icon.svg if possible
if [ -f "$ROOT_DIR/assets/icon.svg" ] && command -v qlmanage >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
    TMP_ICON_DIR="$(mktemp -d)"
    ICONSET_DIR="$TMP_ICON_DIR/AppIcon.iconset"
    mkdir -p "$ICONSET_DIR"
    qlmanage -t -s 1024 -o "$TMP_ICON_DIR" "$ROOT_DIR/assets/icon.svg" >/dev/null 2>&1 || true
    BASE_PNG="$TMP_ICON_DIR/icon.svg.png"
    if [ -f "$BASE_PNG" ]; then
        for sz in 16 32 128 256 512; do
            sips -z $sz $sz "$BASE_PNG" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null 2>&1 || true
            sz2=$((sz * 2))
            sips -z $sz2 $sz2 "$BASE_PNG" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null 2>&1 || true
        done
        iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns" >/dev/null 2>&1 || true
    fi
    rm -rf "$TMP_ICON_DIR"
fi

cat > "$CONTENTS_DIR/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Meeting Pony</string>
    <key>CFBundleExecutable</key>
    <string>MeetingPony</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.meetingpony.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Meeting Pony</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Meeting Pony uses your microphone to transcribe your voice and separate you from remote conference call speakers.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>Meeting Pony captures system and conference call audio (Zoom, Google Meet, Teams, Slack) to transcribe meetings live on-device.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Meeting Pony performs on-device speech recognition to transcribe your meetings in real time.</string>
</dict>
</plist>
EOF

# Ad-hoc codesign so macOS permissions (Microphone & System Audio Capture) bind cleanly
codesign --force --deep --sign - "$BUNDLE_DIR"

echo "Bundled successfully at: $BUNDLE_DIR"
