#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

REQUESTED_VERSION="${1:-}"
APP_BUNDLE="build/EchoVault.app"
STAGING_DIR="build/dmg_staging"
ICONSET_TMP="build/AppIcon.iconset"
RW_DMG="build/temp_rw.dmg"
OUT_DIR="dist"

ENTITLEMENTS="Sources/App/EchoVault.entitlements"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

if ! xcodebuild -version >/dev/null 2>&1; then
  if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

# A standalone packaging request always builds the working tree.
if [ "${ECHOVAULT_BUILT:-0}" != 1 ]; then
  SKIP_DMG=1 ./scripts/setup_and_build.sh
fi
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist")"
BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_BUNDLE/Contents/Info.plist")"
if [ -n "$REQUESTED_VERSION" ] && [ "$REQUESTED_VERSION" != "$VERSION" ]; then
  echo "Requested $REQUESTED_VERSION, built $VERSION. Refusing to mislabel DMG." >&2
  exit 1
fi
OUT_DMG="$OUT_DIR/EchoVault-${VERSION}-arm64.dmg"

echo "==> [1/4] Preparing staging folder..."
rm -rf "$STAGING_DIR" "$ICONSET_TMP" "$RW_DMG"
mkdir -p "$STAGING_DIR" "$OUT_DIR"

ditto "$APP_BUNDLE" "$STAGING_DIR/EchoVault.app"
xattr -cr "$STAGING_DIR/EchoVault.app" || true
CLI_PATH="$STAGING_DIR/EchoVault.app/Contents/MacOS/echovault-ctl"
if [ ! -x "$CLI_PATH" ]; then
  echo "Missing executable echovault-ctl in app bundle." >&2
  exit 1
fi
# Sign nested code first. Only the recorder needs audio-input entitlements.
codesign --force --sign - "$CLI_PATH"
codesign --force --entitlements "$ENTITLEMENTS" --sign - "$STAGING_DIR/EchoVault.app"
if [ "${VERIFY_SIGNATURE:-0}" = 1 ]; then
  codesign --verify --strict --verbose=2 "$CLI_PATH"
  codesign --verify --deep --strict --verbose=2 "$STAGING_DIR/EchoVault.app"
  codesign -d --entitlements - "$STAGING_DIR/EchoVault.app" 2>/dev/null | grep -q "com.apple.security.device.audio-input"
  "$CLI_PATH" --version | grep -Fx "echovault-ctl $VERSION ($BUILD_NUMBER)"
fi
ln -s /Applications "$STAGING_DIR/Applications"

echo "==> [2/4] Building .VolumeIcon.icns..."
APPICONSET="Sources/Resources/Assets.xcassets/AppIcon.appiconset"
if [ -d "$APPICONSET" ] && command -v iconutil >/dev/null 2>&1; then
  mkdir -p "$ICONSET_TMP"
  cp "$APPICONSET"/icon_*.png "$ICONSET_TMP"/
  if iconutil -c icns "$ICONSET_TMP" -o "$STAGING_DIR/.VolumeIcon.icns" 2>/dev/null; then
    echo "    Created custom .VolumeIcon.icns"
  else
    rm -f "$STAGING_DIR/.VolumeIcon.icns"
  fi
  rm -rf "$ICONSET_TMP"
fi

echo "==> [3/4] Creating compressed DMG ($OUT_DMG)..."
if hdiutil create -volname "EchoVault" -srcfolder "$STAGING_DIR" -ov -format UDRW "$RW_DMG" >/dev/null 2>&1; then
  MOUNT_DIR="$(mktemp -d "$ROOT_DIR/build/echovault-mount.XXXXXXXX")"
  if hdiutil attach -readwrite -noverify -noautoopen -nobrowse -mountpoint "$MOUNT_DIR" "$RW_DMG" >/dev/null; then
    trap 'hdiutil detach "$MOUNT_DIR" -quiet || true' EXIT
    if [ -f "$MOUNT_DIR/.VolumeIcon.icns" ] && command -v SetFile >/dev/null 2>&1; then
      SetFile -a C "$MOUNT_DIR" || true
      SetFile -a V "$MOUNT_DIR/.VolumeIcon.icns" || true
    fi
    hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach "$MOUNT_DIR" -force -quiet
    trap - EXIT
  fi
  rmdir "$MOUNT_DIR" 2>/dev/null || true
  hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -ov -o "$OUT_DMG"
  rm -f "$RW_DMG"
else
  echo "    Falling back to direct UDZO image creation..."
  hdiutil create -volname "EchoVault" -srcfolder "$STAGING_DIR" -ov -format UDZO -imagekey zlib-level=9 "$OUT_DMG"
fi

rm -rf "$STAGING_DIR"

# Unregister workspace build copies from LaunchServices so Spotlight Apps launcher never shows duplicate EchoVault icons
if [ "${ECHOVAULT_SKIP_LSREGISTER:-0}" != 1 ] && [ -x "$LSREGISTER" ]; then
  "$LSREGISTER" -u "$ROOT_DIR/build/EchoVault.app" >/dev/null 2>&1 || true
  "$LSREGISTER" -u "$ROOT_DIR/build/DerivedData/Build/Products/Release/EchoVault.app" >/dev/null 2>&1 || true
fi

if [ "${KEEP_BUILD_APP:-0}" != "1" ]; then
  rm -rf "$ROOT_DIR/build/DerivedData" "$ROOT_DIR/build/EchoVault.app"
fi

# Include the source files XcodeGen used, including local files not yet in Git.
SOURCE_ARCHIVE="$OUT_DIR/EchoVault-${VERSION}-source.zip"
SNAPSHOT="$(mktemp -d "$ROOT_DIR/build/echovault-source.XXXXXXXX")"
trap 'rm -rf "$SNAPSHOT"' EXIT
# The system zip writes Chinese paths without the UTF-8 flag. Use the Python
# shipped with the Xcode tools so readers agree on the names of the documents.
/usr/bin/python3 -B - "$SNAPSHOT/source.zip" \
  Sources CLI scripts docs .github project.yml .gitignore LICENSE NOTICE \
  README.md README_EN.md CONTRIBUTING.md 'EchoVault PRD 文档.md' \
  EchoVault.xcodeproj/project.pbxproj EchoVault.xcodeproj/xcshareddata/xcschemes <<'PY'
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile
import sys

excluded = {".pcm", ".aac", ".m4a", ".wav", ".caf", ".mp3", ".log"}
with ZipFile(sys.argv[1], "x", compression=ZIP_DEFLATED) as archive:
    for root in map(Path, sys.argv[2:]):
        if not root.exists():
            continue
        for item in sorted(root.rglob("*")) if root.is_dir() else [root]:
            if item.is_symlink() or item.is_dir() or item.suffix.lower() in excluded:
                continue
            if {".DS_Store", "xcuserdata", "__pycache__"}.isdisjoint(item.parts):
                archive.write(item)
PY
mv "$SNAPSHOT/source.zip" "$SOURCE_ARCHIVE"
echo "==> [4/4] DMG ready:"
ls -lh "$OUT_DMG"
{
  echo "Version $VERSION ($BUILD_NUMBER)"
  echo "Base: $(git rev-parse HEAD 2>/dev/null || echo source-snapshot)"
  if [ -n "$(git status --porcelain --untracked-files=normal 2>/dev/null || true)" ]; then
    echo "Source includes working-tree changes"
  fi
  shasum -a 256 "$OUT_DMG" "$SOURCE_ARCHIVE"
} | tee "$OUT_DMG.build.txt"
