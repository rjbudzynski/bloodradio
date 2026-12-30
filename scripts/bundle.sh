#!/bin/sh
# bundle.sh — wrap bin/bloodradio-gui into dist/Bloodradio.app.
#
# Usage:
#   scripts/bundle.sh                 # build .app (ad-hoc signed, runs locally)
#   SIGN_ID="Developer ID Application: Name (TEAMID)" scripts/bundle.sh
#                                     # hardened-runtime signature for distribution
#
# Blood emits a bare Mach-O; a macOS .app is just a directory:
#   Bloodradio.app/Contents/Info.plist   metadata (id, version, icon, ATS policy)
#   Bloodradio.app/Contents/MacOS/<bin>  the executable
#   Bloodradio.app/Contents/Resources/   icon and other assets
#
# Notes:
# - NSAppTransportSecurity/NSAllowsArbitraryLoadsForMedia lets AVPlayer open the many
#   radio streams that are plain http:// (a bare binary is exempt from ATS, a bundle is not).
# - The icon is built from assets/appicon.png (scripts/make_icon.py regenerates it).
# - For notarization: codesign with a Developer ID (below), then
#     ditto -c -k --keepParent dist/Bloodradio.app dist/Bloodradio.zip
#     xcrun notarytool submit dist/Bloodradio.zip --keychain-profile <profile> --wait
#     xcrun stapler staple dist/Bloodradio.app
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

APP_NAME=Bloodradio
BUNDLE_ID=${BUNDLE_ID:-io.github.rjbudzynski.bloodradio}
VERSION=${VERSION:-0.1.0}
BUILD=${BUILD:-1}
MIN_MACOS=${MIN_MACOS:-15.0}
BIN=${BIN:-$ROOT/bin/bloodradio-gui}
APP="$ROOT/dist/$APP_NAME.app"
SIGN_ID=${SIGN_ID:--}

if [ ! -x "$BIN" ]; then
  echo "bundle: $BIN not found; build it first: blood build gui.main -o bin/bloodradio-gui" >&2
  exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$APP_NAME"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# --- icon -------------------------------------------------------------------
if [ ! -f assets/appicon.png ]; then
  python3 scripts/make_icon.py assets/appicon.png
fi
ICONSET_DIR=$(mktemp -d "${TMPDIR:-/tmp}/bloodradio.XXXXXX")
ICONSET="$ICONSET_DIR/AppIcon.iconset"
mkdir -p "$ICONSET"
trap 'rm -rf "$ICONSET_DIR"' EXIT HUP INT TERM
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" assets/appicon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) assets/appicon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET_DIR"
trap - EXIT HUP INT TERM

# --- Info.plist -------------------------------------------------------------
# Built with plutil (no heredoc interpolation): env-supplied VERSION/BUNDLE_ID
# etc. can contain XML-special characters without breaking the plist.
PLIST="$APP/Contents/Info.plist"
printf '%s' '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict/></plist>' > "$PLIST"
plutil -insert CFBundleInfoDictionaryVersion -string '6.0' "$PLIST"
plutil -insert CFBundleName -string "$APP_NAME" "$PLIST"
plutil -insert CFBundleDisplayName -string "$APP_NAME" "$PLIST"
plutil -insert CFBundleIdentifier -string "$BUNDLE_ID" "$PLIST"
plutil -insert CFBundleExecutable -string "$APP_NAME" "$PLIST"
plutil -insert CFBundlePackageType -string 'APPL' "$PLIST"
plutil -insert CFBundleShortVersionString -string "$VERSION" "$PLIST"
plutil -insert CFBundleVersion -string "$BUILD" "$PLIST"
plutil -insert CFBundleIconFile -string 'AppIcon' "$PLIST"
plutil -insert CFBundleDevelopmentRegion -string 'en' "$PLIST"
plutil -insert LSMinimumSystemVersion -string "$MIN_MACOS" "$PLIST"
plutil -insert LSApplicationCategoryType -string 'public.app-category.music' "$PLIST"
plutil -insert NSPrincipalClass -string 'NSApplication' "$PLIST"
plutil -insert NSHighResolutionCapable -bool YES "$PLIST"
plutil -insert NSAppTransportSecurity -dictionary "$PLIST"
plutil -insert NSAppTransportSecurity.NSAllowsArbitraryLoadsForMedia -bool YES "$PLIST"
plutil -lint "$PLIST" >/dev/null

# --- signature --------------------------------------------------------------
if [ "$SIGN_ID" = "-" ]; then
  codesign --force --sign - "$APP" >/dev/null
else
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
fi
codesign --verify --deep --strict "$APP"
echo "bundle: built $APP"
echo "bundle: run with: open \"$APP\"   (or double-click it in Finder)"
