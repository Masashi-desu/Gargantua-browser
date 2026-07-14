#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
APP=${1:?usage: embed-cef.sh /path/to/Gargantua.app [architecture] [configuration]}
ARCH=${2:-$(uname -m)}
CONFIGURATION=${3:-Release}
CEF_MANIFEST=${GARGANTUA_CEF_MANIFEST_PATH:-"$ROOT/cef.version.json"}

if [ -n "${GARGANTUA_CEF_ROOT:-}" ] || [ -n "${GARGANTUA_CEF_MANIFEST_PATH:-}" ]; then
  if [ -z "${GARGANTUA_CEF_ROOT:-}" ] || [ -z "${GARGANTUA_CEF_MANIFEST_PATH:-}" ]; then
    echo "GARGANTUA_CEF_ROOT and GARGANTUA_CEF_MANIFEST_PATH must be set together" >&2
    exit 64
  fi
  CEF_ROOT=$GARGANTUA_CEF_ROOT
  "$ROOT/scripts/verify-cef-artifact-manifest.py" \
    "$ARCH" --manifest "$CEF_MANIFEST" >&2
  "$ROOT/scripts/verify-custom-cef-conformance.py" \
    "$CEF_ROOT" \
    --architecture "$ARCH" \
    --manifest "$CEF_MANIFEST" >&2
else
  CEF_ROOT=$("$ROOT/scripts/fetch-cef.sh" "$ARCH")
fi

ARTIFACTS=$(GARGANTUA_CEF_ROOT="$CEF_ROOT" \
  "$ROOT/scripts/build-cef-bridge.sh" "$ARCH" "$CONFIGURATION")
FRAMEWORKS="$APP/Contents/Frameworks"
SHARED_SUPPORT="$APP/Contents/SharedSupport/CEF"

mkdir -p "$FRAMEWORKS" "$SHARED_SUPPORT"
rm -rf "$FRAMEWORKS/Chromium Embedded Framework.framework" \
  "$FRAMEWORKS/libGargantuaCEFBridge.dylib"
rm -rf "$FRAMEWORKS"/Gargantua\ Helper*.app
ditto "$CEF_ROOT/Release/Chromium Embedded Framework.framework" \
  "$FRAMEWORKS/Chromium Embedded Framework.framework"
CEF_FRAMEWORK="$FRAMEWORKS/Chromium Embedded Framework.framework"
mkdir -p "$CEF_FRAMEWORK/Versions/A"
mv "$CEF_FRAMEWORK/Chromium Embedded Framework" \
  "$CEF_FRAMEWORK/Libraries" \
  "$CEF_FRAMEWORK/Resources" \
  "$CEF_FRAMEWORK/Versions/A/"
ln -s A "$CEF_FRAMEWORK/Versions/Current"
ln -s 'Versions/Current/Chromium Embedded Framework' \
  "$CEF_FRAMEWORK/Chromium Embedded Framework"
ln -s Versions/Current/Libraries "$CEF_FRAMEWORK/Libraries"
ln -s Versions/Current/Resources "$CEF_FRAMEWORK/Resources"
"$ROOT/scripts/brand-cef-keychain.sh" \
  "$CEF_FRAMEWORK/Versions/A/Chromium Embedded Framework"
for HELPER in "$ARTIFACTS"/Gargantua\ Helper*.app
do
  ditto "$HELPER" "$FRAMEWORKS/$(basename -- "$HELPER")"
done
cp "$ARTIFACTS/libGargantuaCEFBridge.dylib" "$FRAMEWORKS/libGargantuaCEFBridge.dylib"
cp "$CEF_ROOT/LICENSE.txt" "$SHARED_SUPPORT/LICENSE-CEF.txt"
cp "$CEF_MANIFEST" "$SHARED_SUPPORT/cef.version.json"

/usr/libexec/PlistBuddy -c 'Set :GargantuaBuildFlavor cef' "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :GargantuaEmbeddedCEF true' "$APP/Contents/Info.plist"

if [ "${SKIP_CODESIGN:-0}" != "1" ]; then
  IDENTITY=${CODE_SIGN_IDENTITY:--}
  TIMESTAMP=
  HELPER_ENTITLEMENTS=
  RENDERER_ENTITLEMENTS="$ROOT/Packaging/Gargantua.cef-renderer.entitlements"
  if [ "$IDENTITY" = "-" ]; then
    HELPER_ENTITLEMENTS="$ROOT/Packaging/Gargantua.preview.entitlements"
    RENDERER_ENTITLEMENTS="$ROOT/Packaging/Gargantua.cef-renderer.preview.entitlements"
  else
    TIMESTAMP=--timestamp
  fi
  codesign --force --sign "$IDENTITY" --options runtime $TIMESTAMP \
    "$FRAMEWORKS/Chromium Embedded Framework.framework/Libraries/libEGL.dylib"
  codesign --force --sign "$IDENTITY" --options runtime $TIMESTAMP \
    "$FRAMEWORKS/Chromium Embedded Framework.framework/Libraries/libGLESv2.dylib"
  codesign --force --sign "$IDENTITY" --options runtime $TIMESTAMP \
    "$FRAMEWORKS/Chromium Embedded Framework.framework/Libraries/libvk_swiftshader.dylib"
  codesign --force --sign "$IDENTITY" --options runtime $TIMESTAMP \
    "$FRAMEWORKS/Chromium Embedded Framework.framework/Libraries/libcef_sandbox.dylib"
  codesign --force --sign "$IDENTITY" --options runtime $TIMESTAMP \
    "$FRAMEWORKS/Chromium Embedded Framework.framework"
  for HELPER in "$FRAMEWORKS"/Gargantua\ Helper*.app
  do
    if [ "$(basename -- "$HELPER")" = "Gargantua Helper (Renderer).app" ]; then
      codesign --force --sign "$IDENTITY" --options runtime $TIMESTAMP \
        --entitlements "$RENDERER_ENTITLEMENTS" "$HELPER"
    elif [ -n "$HELPER_ENTITLEMENTS" ]; then
      codesign --force --sign "$IDENTITY" --options runtime $TIMESTAMP \
        --entitlements "$HELPER_ENTITLEMENTS" "$HELPER"
    else
      codesign --force --sign "$IDENTITY" --options runtime $TIMESTAMP "$HELPER"
    fi
  done
  codesign --force --sign "$IDENTITY" --options runtime $TIMESTAMP \
    "$FRAMEWORKS/libGargantuaCEFBridge.dylib"
fi
