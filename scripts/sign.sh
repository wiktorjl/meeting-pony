#!/usr/bin/env bash
# Sign a Meeting Pony app bundle, always with the hardened runtime, then verify it.
#
#   ./scripts/sign.sh build/MeetingPony.app                     # ad-hoc (local use)
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" ./scripts/sign.sh build/MeetingPony.app
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:?usage: sign.sh <path to .app>}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
ENTITLEMENTS="$ROOT_DIR/scripts/MeetingPony.entitlements"

if [ "$SIGN_IDENTITY" = "-" ]; then
    echo "Signing ad-hoc with the hardened runtime (not notarizable; set SIGN_IDENTITY for distribution)"
    TIMESTAMP=(--timestamp=none)
else
    echo "Signing with: $SIGN_IDENTITY"
    TIMESTAMP=(--timestamp)
fi

# Nested bundles first, then the app. No --deep: it would give nested code the app's entitlements.
# SwiftPM resource bundles hold no code. Some toolchains write them without an Info.plist, which
# codesign can't sign on its own; the app's signature seals their files as resources either way.
find "$APP/Contents/Resources" -maxdepth 1 -name "*.bundle" -print0 | while IFS= read -r -d '' bundle; do
    if [ -f "$bundle/Contents/Info.plist" ]; then
        codesign --force "${TIMESTAMP[@]}" --sign "$SIGN_IDENTITY" "$bundle"
    else
        echo "Sealing $(basename "$bundle") as part of the app (it has no Info.plist to sign)"
    fi
done
codesign --force "${TIMESTAMP[@]}" --options runtime --entitlements "$ENTITLEMENTS" \
    --sign "$SIGN_IDENTITY" "$APP"

# Not notarized yet: check the signature and hardened runtime here; package.sh checks the
# team and the notarization ticket afterwards.
EXPECT_TEAM_ID="" "$ROOT_DIR/scripts/verify-signature.sh" "$APP"
