#!/bin/bash
set -e
BUNDLE=FrenchLive.app
# Optional: FRENCHLIVE_SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk
# (the macOS 27 SDK needs Xcode's SwiftUI macro plugin; CLT-only machines can use 26).
SDK_ARGS=()
if [ -n "$FRENCHLIVE_SDK" ]; then SDK_ARGS=(--sdk "$FRENCHLIVE_SDK"); fi
swift build -c release "${SDK_ARGS[@]}" 2>&1
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"
mkdir -p "$BUNDLE/Contents/Resources"
cp .build/release/FrenchLive "$BUNDLE/Contents/MacOS/"
cp Resources/Info.plist "$BUNDLE/Contents/"
# A stable signing identity keeps macOS privacy grants (Screen Recording, Mic,
# Speech) across rebuilds; an ad-hoc signature changes with every build, which
# silently invalidates them. Falls back to ad-hoc when the identity is absent.
SIGN_ID="${SIGN_ID:-FrenchLive Local Signing}"
if ! security find-identity -p codesigning 2>/dev/null | grep -q "$SIGN_ID"; then
    echo "Signing identity '$SIGN_ID' not found - using ad-hoc (permissions will reset each build)"
    SIGN_ID="-"
fi
codesign --force --sign "$SIGN_ID" --entitlements Resources/FrenchLive.entitlements --deep "$BUNDLE"
echo "Built: $(pwd)/$BUNDLE"
