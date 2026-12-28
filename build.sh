#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/TempGuard.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "[1/4] Preparing build directory..."
rm -rf "$BUILD_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "[2/4] Compiling Objective-C sensor & process bridge..."
clang -fobjc-arc -O2 -Wall -Wextra \
    -c "$ROOT_DIR/Sources/SystemSensors.m" \
    -o "$BUILD_DIR/SystemSensors.o"

echo "[3/4] Compiling Swift application..."
xcrun swiftc -O \
    -parse-as-library \
    -import-objc-header "$ROOT_DIR/Sources/TempGuard-Bridging-Header.h" \
    "$ROOT_DIR/Sources/LaunchAgentManager.swift" \
    "$ROOT_DIR/Sources/ThermalController.swift" \
    "$ROOT_DIR/Sources/TempGuardViews.swift" \
    "$ROOT_DIR/Sources/AppMain.swift" \
    "$BUILD_DIR/SystemSensors.o" \
    -framework AppKit \
    -framework SwiftUI \
    -framework Foundation \
    -framework IOKit \
    -framework UserNotifications \
    -o "$MACOS_DIR/TempGuard"

echo "[4/4] Packaging and signing TempGuard.app..."
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "Build complete: $APP_BUNDLE"
echo "Run with: open \"$APP_BUNDLE\""
