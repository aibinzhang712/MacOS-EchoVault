#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> [1/5] Checking Xcode toolchain..."
if ! xcodebuild -version >/dev/null 2>&1; then
  if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
    echo "    Using DEVELOPER_DIR=$DEVELOPER_DIR"
  else
    echo "Error: Xcode.app not found at /Applications/Xcode.app." >&2
    exit 1
  fi
fi
xcodebuild -version

echo "==> [2/5] Checking AppIcon assets..."
if [ ! -f "Sources/Resources/Assets.xcassets/AppIcon.appiconset/icon_512x512@2x.png" ]; then
  xcrun swift scripts/generate_app_icon.swift
fi

echo "==> [3/5] Generating EchoVault.xcodeproj..."
if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate
elif [ -d "EchoVault.xcodeproj" ]; then
  echo "    xcodegen not installed; using existing EchoVault.xcodeproj"
else
  echo "Error: xcodegen is not installed and EchoVault.xcodeproj is missing." >&2
  echo "Install with: brew install xcodegen" >&2
  exit 1
fi

echo "==> [4/5] Building EchoVault (Release)..."
mkdir -p build dist
touch build/.metadata_never_index dist/.metadata_never_index
xcodebuild \
  -project EchoVault.xcodeproj \
  -scheme EchoVault \
  -configuration Release \
  -derivedDataPath build/DerivedData \
  build

APP_SRC="build/DerivedData/Build/Products/Release/EchoVault.app"
APP_DST="build/EchoVault.app"
if [ -d "$APP_SRC" ]; then
  rm -rf "$APP_DST"
  cp -R "$APP_SRC" "$APP_DST"
  echo "==> [5/5] Packaged app at: $ROOT_DIR/$APP_DST"
  if [ "${SKIP_DMG:-0}" != "1" ] && [ -x "scripts/package_dmg.sh" ]; then
    ECHOVAULT_BUILT=1 ./scripts/package_dmg.sh
  fi
else
  echo "Error: Built EchoVault.app not found at $APP_SRC" >&2
  exit 1
fi
