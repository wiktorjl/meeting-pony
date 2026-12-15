#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
args=(--disable-xctest)
# Match bundle.sh on Command Line Tools installations where the default SDK
# lacks the SwiftUI macros. Swift Testing's macros also live in a separate folder.
developer_dir="$(xcode-select --print-path)"
if [[ -d "$developer_dir/SDKs/MacOSX26.5.sdk" ]]; then
    args+=(--sdk "$developer_dir/SDKs/MacOSX26.5.sdk")
fi
plugins="$developer_dir/usr/lib/swift/host/plugins/testing"
if [[ -d "$plugins" ]]; then
    args+=(-Xswiftc -plugin-path -Xswiftc "$plugins")
fi
exec swift test "${args[@]}" "$@"
