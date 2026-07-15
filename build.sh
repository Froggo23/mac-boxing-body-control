#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
ARCH="$(uname -m)"
BUILD_DIR="$ROOT/build"
APP_DIR="$BUILD_DIR/Mac Boxing Body Control.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
MODULE_CACHE_DIR="$BUILD_DIR/ModuleCache"

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$MODULE_CACHE_DIR"
rm -f "$MACOS_DIR/MacBoxingBodyControl"

swiftc \
  -target "$ARCH-apple-macosx14.0" \
  -O \
  -module-cache-path "$MODULE_CACHE_DIR" \
  -framework Cocoa \
  -framework AVFoundation \
  -framework Vision \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework CoreImage \
  "$ROOT/Sources/MacBoxingBodyControl/main.swift" \
  -o "$MACOS_DIR/MacBoxingBodyControl"

cp "$ROOT/Info.plist" "$CONTENTS_DIR/Info.plist"

codesign \
  --force \
  --sign - \
  --requirements '=designated => identifier "local.codex.MacBoxingBodyControl"' \
  "$APP_DIR" >/dev/null

echo "$APP_DIR"
