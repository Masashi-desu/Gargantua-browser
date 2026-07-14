#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
  echo "usage: $0 /path/to/Gargantua.app" >&2
  exit 64
fi

APP=$1
EXECUTABLE="$APP/Contents/MacOS/Gargantua"
INFO_PLIST="$APP/Contents/Info.plist"

test -d "$APP"
test -x "$EXECUTABLE"
test -f "$INFO_PLIST"
if [ ! -f "$APP/Contents/Resources/DefaultDashboard/index.html" ] \
  && [ ! -f "$APP/Contents/Resources/Gargantua_GargantuaApp.bundle/index.html" ]; then
  echo "missing bundled dashboard index.html" >&2
  exit 1
fi
test -x "$APP/Contents/Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework"
test -f "$APP/Contents/Frameworks/Chromium Embedded Framework.framework/Versions/Current/Resources/Info.plist"
CEF_BINARY="$APP/Contents/Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework"
test "$(LC_ALL=C grep -a -o 'Gargantua Browser Key' "$CEF_BINARY" | wc -l | tr -d ' ')" = 1
test "$(LC_ALL=C grep -a -o 'Chromium Safe Storage' "$CEF_BINARY" | wc -l | tr -d ' ')" = 0
test -x "$APP/Contents/Frameworks/Gargantua Helper.app/Contents/MacOS/Gargantua Helper"
test -x "$APP/Contents/Frameworks/Gargantua Helper (Alerts).app/Contents/MacOS/Gargantua Helper (Alerts)"
test -x "$APP/Contents/Frameworks/Gargantua Helper (GPU).app/Contents/MacOS/Gargantua Helper (GPU)"
test -x "$APP/Contents/Frameworks/Gargantua Helper (Plugin).app/Contents/MacOS/Gargantua Helper (Plugin)"
test -x "$APP/Contents/Frameworks/Gargantua Helper (Renderer).app/Contents/MacOS/Gargantua Helper (Renderer)"
test -f "$APP/Contents/Frameworks/libGargantuaCEFBridge.dylib"
test -f "$APP/Contents/SharedSupport/CEF/cef.version.json"
test -f "$APP/Contents/SharedSupport/CEF/LICENSE-CEF.txt"

HELPER_ENTITLEMENTS=$(mktemp "${TMPDIR:-/tmp}/gargantua-cef-helper-entitlements.XXXXXX")
ENTITLEMENTS=
trap 'rm -f "$ENTITLEMENTS" "$HELPER_ENTITLEMENTS"' EXIT HUP INT TERM
for HELPER in "$APP"/Contents/Frameworks/Gargantua\ Helper*.app
do
  codesign -d --entitlements :- "$HELPER" > "$HELPER_ENTITLEMENTS" 2>/dev/null
  grep -q 'com.apple.security.cs.disable-library-validation' "$HELPER_ENTITLEMENTS"
  if [ "$(basename -- "$HELPER")" = "Gargantua Helper (Renderer).app" ]; then
    grep -q 'com.apple.security.cs.allow-jit' "$HELPER_ENTITLEMENTS"
  fi
done

codesign --verify --deep --strict --verbose=2 "$APP"
codesign -d --verbose=4 "$APP" 2>&1 | grep -Eq 'flags=.*runtime'

test ! -e "$APP/Contents/MacOS/Gargantua.debug.dylib"
if otool -L "$EXECUTABLE" | grep -q 'Gargantua.debug.dylib'; then
  echo "Xcode app must not depend on a split debug dylib under ad-hoc Hardened Runtime signing" >&2
  exit 1
fi

ENTITLEMENTS=$(mktemp "${TMPDIR:-/tmp}/gargantua-xcode-entitlements.XXXXXX")
codesign -d --entitlements :- "$APP" > "$ENTITLEMENTS" 2>/dev/null
if grep -q 'com.apple.security.app-sandbox' "$ENTITLEMENTS"; then
  echo "Xcode preview app unexpectedly enables App Sandbox" >&2
  exit 1
fi
if ! grep -q 'com.apple.security.cs.disable-library-validation' "$ENTITLEMENTS"; then
  echo "Xcode ad-hoc preview cannot load its separately signed CEF runtime" >&2
  exit 1
fi

test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$INFO_PLIST")" = Gargantua
test "$(/usr/libexec/PlistBuddy -c 'Print :GargantuaBuildFlavor' "$INFO_PLIST")" = cef
test "$(/usr/libexec/PlistBuddy -c 'Print :GargantuaEmbeddedCEF' "$INFO_PLIST")" = true
test ! -e "$APP/Contents/SharedSupport/bin/gargantua-chromium-host"

echo "Verified runnable embedded-CEF app: $APP"
