#!/usr/bin/env bash
# Build a distributable Meeting Pony disk image (and zip) in dist/.
#
#   ./scripts/package.sh                                  # ad-hoc signed DMG
#   VERSION=1.2.0 ./scripts/package.sh                    # explicit version
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" \
#   NOTARY_PROFILE=meetingpony ./scripts/package.sh       # signed, notarized, stapled
#
# NOTARY_PROFILE is a keychain profile created once with:
#   xcrun notarytool store-credentials meetingpony --apple-id you@example.com --team-id TEAMID
# NOTARY_KEYCHAIN selects a keychain other than the default for that profile (used by CI).
# EXPECT_TEAM_ID makes the final check also require that team's signature and a stapled ticket.
# SKIP_BUILD=1 packages an existing build/MeetingPony.app (it must already be signed).
# Packages leave out diagnostics (DISTRIBUTION=1); set DISTRIBUTION=0 to keep them.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="MeetingPony"
DISPLAY_NAME="Meeting Pony"
APP_PATH="$ROOT_DIR/build/${APP_NAME}.app"
DIST_DIR="$ROOT_DIR/dist"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
NOTARY_KEYCHAIN="${NOTARY_KEYCHAIN:-}"

if [ "${SKIP_BUILD:-0}" != "1" ]; then
    SIGN_IDENTITY="$SIGN_IDENTITY" DISTRIBUTION="${DISTRIBUTION:-1}" "$ROOT_DIR/scripts/bundle.sh"
fi
[ -d "$APP_PATH" ] || { echo "error: $APP_PATH not found" >&2; exit 1; }
# Hardened runtime first; the team and notarization ticket are checked after notarizing.
EXPECT_TEAM_ID="" "$ROOT_DIR/scripts/verify-signature.sh" "$APP_PATH" >/dev/null

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist")"
ARCH="$(lipo -archs "$APP_PATH/Contents/MacOS/$APP_NAME" | tr ' ' '-')"
BASENAME="${APP_NAME}-${VERSION}-macos-${ARCH}"
DMG_PATH="$DIST_DIR/${BASENAME}.dmg"
ZIP_PATH="$DIST_DIR/${BASENAME}.zip"

mkdir -p "$DIST_DIR"
rm -f "$DMG_PATH" "$ZIP_PATH"

notarize() {
    local file="$1"
    local keychain=()
    [ -z "$NOTARY_KEYCHAIN" ] || keychain=(--keychain "$NOTARY_KEYCHAIN")
    echo "Notarizing $(basename "$file")..."
    # `stapler staple` below fails unless Apple accepted the submission.
    xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" ${keychain[@]+"${keychain[@]}"} --wait
}

# Notarize the app first (via zip) so the stapled ticket travels inside both the DMG and the zip.
if [ -n "$NOTARY_PROFILE" ]; then
    [ "$SIGN_IDENTITY" != "-" ] || { echo "error: notarization requires SIGN_IDENTITY (Developer ID)" >&2; exit 1; }
    TMP_ZIP="$(mktemp -d)/app.zip"
    ditto -c -k --keepParent "$APP_PATH" "$TMP_ZIP"
    notarize "$TMP_ZIP"
    xcrun stapler staple "$APP_PATH"
    rm -f "$TMP_ZIP"
fi

# --- DMG: app + /Applications shortcut for drag-to-install ---
echo "Creating $(basename "$DMG_PATH")..."
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
ditto "$APP_PATH" "$STAGING/${DISPLAY_NAME}.app"
ln -s /Applications "$STAGING/Applications"
for attempt in 1 2 3; do
    if hdiutil create -volname "$DISPLAY_NAME" -srcfolder "$STAGING" \
        -fs HFS+ -format ULFO -ov "$DMG_PATH" >/dev/null; then
        break
    fi
    if [ "$attempt" -eq 3 ]; then
        echo "error: hdiutil create failed after 3 attempts" >&2
        exit 1
    fi
    echo "hdiutil create failed (attempt $attempt/3), retrying..." >&2
    sleep 3
done

if [ "$SIGN_IDENTITY" != "-" ]; then
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
fi
if [ -n "$NOTARY_PROFILE" ]; then
    notarize "$DMG_PATH"
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH" >/dev/null
fi

# Check the app exactly as packaged: hardened runtime always, plus team and ticket when expected.
"$ROOT_DIR/scripts/verify-signature.sh" "$APP_PATH"

# --- Zip (e.g. for GitHub Releases / Homebrew casks) ---
echo "Creating $(basename "$ZIP_PATH")..."
ditto -c -k --keepParent --sequesterRsrc "$APP_PATH" "$ZIP_PATH"

# --- Checksums ---
(cd "$DIST_DIR" && shasum -a 256 "$(basename "$DMG_PATH")" "$(basename "$ZIP_PATH")" > "${BASENAME}.sha256")

echo
echo "Packages in $DIST_DIR:"
ls -lh "$DMG_PATH" "$ZIP_PATH" "$DIST_DIR/${BASENAME}.sha256" | awk '{print "  " $5 "\t" $9}'
if [ "$SIGN_IDENTITY" = "-" ]; then
    echo
    echo "note: ad-hoc signed, not notarized. Recipients must allow it in"
    echo "      System Settings → Privacy & Security → Open Anyway after the first launch attempt."
fi
