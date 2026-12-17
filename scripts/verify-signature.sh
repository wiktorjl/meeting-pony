#!/usr/bin/env bash
# Check a Meeting Pony app bundle before it is shipped or published.
#
#   ./scripts/verify-signature.sh build/MeetingPony.app
#   EXPECT_TEAM_ID=TEAMID ./scripts/verify-signature.sh build/MeetingPony.app   # also Developer ID + notarization
#
# The hardened runtime is required for every build, ad-hoc included. Without it macOS
# honors DYLD_* variables, so other code could load itself into Meeting Pony and use the
# microphone and system-audio permissions people grant it.
set -euo pipefail

APP="${1:?usage: verify-signature.sh <path to .app>}"
EXPECT_TEAM_ID="${EXPECT_TEAM_ID:-}"

fail() {
    echo "error: $*" >&2
    exit 1
}

codesign --verify --strict --verbose=1 "$APP" >/dev/null 2>&1 || fail "$APP has no valid code signature"
details="$(codesign --display --verbose=4 "$APP" 2>&1)"
flags="$(sed -n 's/^CodeDirectory .*flags=0x[0-9a-f]*(\([^)]*\)).*/\1/p' <<<"$details")"
[[ ",$flags," == *",runtime,"* ]] || fail "$APP is not signed with the hardened runtime (flags: ${flags:-none})"

# These entitlements would reopen the injection paths the hardened runtime closes.
entitlements="$(codesign --display --entitlements - "$APP" 2>/dev/null || true)"
for key in com.apple.security.get-task-allow \
    com.apple.security.cs.allow-dyld-environment-variables \
    com.apple.security.cs.disable-library-validation; do
    [[ "$entitlements" != *"$key"* ]] || fail "$APP has the $key entitlement"
done

if [ -n "$EXPECT_TEAM_ID" ]; then
    team="$(sed -n 's/^TeamIdentifier=//p' <<<"$details")"
    [ "$team" = "$EXPECT_TEAM_ID" ] || fail "$APP is signed by team '${team:-none}', expected $EXPECT_TEAM_ID"
    xcrun stapler validate "$APP" >/dev/null || fail "$APP has no stapled notarization ticket"
    spctl --assess --type execute "$APP" >/dev/null 2>&1 || fail "Gatekeeper rejects $APP"
fi

echo "Verified $APP (${flags}${EXPECT_TEAM_ID:+, team $EXPECT_TEAM_ID, notarized})"
