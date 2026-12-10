#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="MeetingPony"
BUNDLE_DIR="$ROOT_DIR/build/${APP_NAME}.app"
CONTENTS_DIR="$BUNDLE_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

# Version metadata (override with VERSION=1.2.3 BUILD_NUMBER=42 ./scripts/bundle.sh)
VERSION="${VERSION:-$(git -C "$ROOT_DIR" describe --tags --match 'v*' --abbrev=0 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git -C "$ROOT_DIR" rev-list --count HEAD 2>/dev/null || echo 1)}"

# Signing identity: "-" = ad-hoc (local use). Set SIGN_IDENTITY="Developer ID Application: Name (TEAMID)"
# to sign with hardened runtime for distribution and notarization.
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

echo "Building ${APP_NAME} ${VERSION} (${BUILD_NUMBER}) (release)..."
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

# Generate macOS .icns icon from assets/icon.png (preferred) or assets/icon.svg
if command -v iconutil >/dev/null 2>&1; then
    TMP_ICON_DIR="$(mktemp -d)"
    ICONSET_DIR="$TMP_ICON_DIR/AppIcon.iconset"
    mkdir -p "$ICONSET_DIR"
    BASE_PNG=""
    if [ -f "$ROOT_DIR/assets/icon.png" ]; then
        # Place the full-bleed squircle on Apple's standard 824x824-in-1024x1024 Dock grid with subtle shadow
        PADDED_PNG="$TMP_ICON_DIR/icon_padded.png"
        swift - "$ROOT_DIR/assets/icon.png" "$PADDED_PNG" <<'SWIFT' >/dev/null 2>&1 || true
import AppKit
import CoreGraphics

let args = CommandLine.arguments
guard args.count >= 3,
      let img = NSImage(contentsOfFile: args[1]),
      let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { exit(1) }

let canvas = 1024
let inset: CGFloat = 100
let target = CGRect(x: inset, y: inset, width: CGFloat(canvas) - inset * 2, height: CGFloat(canvas) - inset * 2)
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(data: nil, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: 0,
                          space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }
ctx.interpolationQuality = .high
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 24,
              color: CGColor(colorSpace: cs, components: [0, 0, 0, 0.38])!)
ctx.draw(cg, in: target)
guard let out = ctx.makeImage(),
      let data = NSBitmapImageRep(cgImage: out).representation(using: .png, properties: [:]) else { exit(1) }
try data.write(to: URL(fileURLWithPath: args[2]))
SWIFT
        if [ -f "$PADDED_PNG" ]; then
            BASE_PNG="$PADDED_PNG"
        else
            BASE_PNG="$ROOT_DIR/assets/icon.png"
        fi
    elif [ -f "$ROOT_DIR/assets/icon.svg" ] && command -v qlmanage >/dev/null 2>&1; then
        qlmanage -t -s 1024 -o "$TMP_ICON_DIR" "$ROOT_DIR/assets/icon.svg" >/dev/null 2>&1 || true
        BASE_PNG="$TMP_ICON_DIR/icon.svg.png"
    fi
    if [ -n "$BASE_PNG" ] && [ -f "$BASE_PNG" ]; then
        for sz in 16 32 128 256 512; do
            sips -z $sz $sz "$BASE_PNG" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null 2>&1 || true
            sz2=$((sz * 2))
            sips -z $sz2 $sz2 "$BASE_PNG" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null 2>&1 || true
        done
        iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns" >/dev/null 2>&1 || true
    fi
    rm -rf "$TMP_ICON_DIR"
fi

cat > "$CONTENTS_DIR/Info.plist" << EOF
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
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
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

if [ "$SIGN_IDENTITY" = "-" ]; then
    # Ad-hoc codesign so macOS permissions (Microphone & System Audio Capture) bind cleanly
    echo "Signing ad-hoc (not notarizable; set SIGN_IDENTITY for distribution)"
    codesign --force --deep --sign - "$BUNDLE_DIR"
else
    # Developer ID: sign nested bundles first, then the app, with hardened runtime + secure timestamp
    echo "Signing with: $SIGN_IDENTITY"
    ENTITLEMENTS="$ROOT_DIR/scripts/MeetingPony.entitlements"
    find "$RESOURCES_DIR" -name "*.bundle" -maxdepth 1 -print0 | while IFS= read -r -d '' b; do
        codesign --force --timestamp --sign "$SIGN_IDENTITY" "$b"
    done
    codesign --force --timestamp --options runtime \
        --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" "$BUNDLE_DIR"
fi
codesign --verify --strict --verbose=1 "$BUNDLE_DIR"

echo "Bundled successfully at: $BUNDLE_DIR"
