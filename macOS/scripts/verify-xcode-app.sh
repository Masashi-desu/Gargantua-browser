#!/bin/sh
set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  echo "usage: $0 /path/to/Gargantua.app [preview|development]" >&2
  exit 64
fi

APP=$1
EXPECTED_MODE=${2:-auto}
EXECUTABLE="$APP/Contents/MacOS/Gargantua"
INFO_PLIST="$APP/Contents/Info.plist"

case "$EXPECTED_MODE" in
  auto|preview|development) ;;
  *)
    echo "unsupported signing verification mode: $EXPECTED_MODE" >&2
    exit 64
    ;;
esac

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

HELPER_ENTITLEMENTS=$(mktemp \
  "${TMPDIR:-/tmp}/gargantua-cef-helper-entitlements.XXXXXX")
ENTITLEMENTS=$(mktemp \
  "${TMPDIR:-/tmp}/gargantua-xcode-entitlements.XXXXXX")
SIGNED_COMPONENTS=$(mktemp \
  "${TMPDIR:-/tmp}/gargantua-signed-components.XXXXXX")
trap 'rm -f "$ENTITLEMENTS" "$HELPER_ENTITLEMENTS" "$SIGNED_COMPONENTS"' \
  EXIT HUP INT TERM

codesign --verify --deep --strict --verbose=2 "$APP"
SIGNATURE_INFO=$(codesign -d --verbose=4 "$APP" 2>&1)
printf '%s\n' "$SIGNATURE_INFO" | grep -Eq 'flags=.*runtime'
TEAM_ID=$(printf '%s\n' "$SIGNATURE_INFO" \
  | sed -n 's/^TeamIdentifier=//p')
case "$TEAM_ID" in
  ""|"not set") SIGNING_MODE=preview ;;
  *) SIGNING_MODE=development ;;
esac
if [ "$EXPECTED_MODE" != auto ] && [ "$EXPECTED_MODE" != "$SIGNING_MODE" ]; then
  echo "expected $EXPECTED_MODE signature, found $SIGNING_MODE" >&2
  exit 1
fi

for HELPER in "$APP"/Contents/Frameworks/Gargantua\ Helper*.app
do
  : > "$HELPER_ENTITLEMENTS"
  codesign -d --entitlements :- "$HELPER" \
    > "$HELPER_ENTITLEMENTS" 2>/dev/null || true
  if [ "$SIGNING_MODE" = preview ]; then
    if ! grep -q \
      'com.apple.security.cs.disable-library-validation' \
      "$HELPER_ENTITLEMENTS"; then
      echo "ad-hoc helper is missing the preview Library Validation exception" >&2
      exit 1
    fi
  elif grep -q \
    'com.apple.security.cs.disable-library-validation' \
    "$HELPER_ENTITLEMENTS"; then
    echo "Apple Development helper unexpectedly disables Library Validation" >&2
    exit 1
  fi
  if [ "$(basename -- "$HELPER")" = "Gargantua Helper (Renderer).app" ]; then
    if ! grep -q 'com.apple.security.cs.allow-jit' "$HELPER_ENTITLEMENTS"; then
      echo "CEF Renderer is missing its JIT entitlement" >&2
      exit 1
    fi
  fi
done

test ! -e "$APP/Contents/MacOS/Gargantua.debug.dylib"
if otool -L "$EXECUTABLE" | grep -q 'Gargantua.debug.dylib'; then
  echo "Xcode app must not depend on a split debug dylib under Hardened Runtime signing" >&2
  exit 1
fi

codesign -d --entitlements :- "$APP" > "$ENTITLEMENTS" 2>/dev/null || true
if grep -q 'com.apple.security.app-sandbox' "$ENTITLEMENTS"; then
  echo "development app unexpectedly enables App Sandbox" >&2
  exit 1
fi
if [ "$SIGNING_MODE" = preview ]; then
  if ! grep -q \
    'com.apple.security.cs.disable-library-validation' \
    "$ENTITLEMENTS"; then
    echo "Xcode ad-hoc preview cannot load its separately signed CEF runtime" >&2
    exit 1
  fi
else
  if grep -q \
    'com.apple.security.cs.disable-library-validation' \
    "$ENTITLEMENTS"; then
    echo "Apple Development app unexpectedly disables Library Validation" >&2
    exit 1
  fi
  if ! printf '%s\n' "$SIGNATURE_INFO" \
    | grep -q '^Authority=Apple Development:'; then
    echo "development app is not signed by Apple Development" >&2
    exit 1
  fi

  {
    printf '%s\n' "$APP"
    printf '%s\n' \
      "$APP/Contents/Frameworks/Chromium Embedded Framework.framework"
    printf '%s\n' \
      "$APP/Contents/Frameworks/libGargantuaCEFBridge.dylib"
    find \
      "$APP/Contents/Frameworks/Chromium Embedded Framework.framework/Libraries" \
      -maxdepth 1 \
      -type f \
      -name '*.dylib' \
      -print
    find "$APP/Contents/Frameworks" \
      -maxdepth 1 \
      -type d \
      -name 'Gargantua Helper*.app' \
      -print
    for OPTIONAL_COMPONENT in \
      "$APP/Contents/Helpers/gargantua-agent-server" \
      "$APP/Contents/SharedSupport/bin/gargantua" \
      "$APP/Contents/SharedSupport/bin/gargantua-mcp"
    do
      if [ -e "$OPTIONAL_COMPONENT" ]; then
        printf '%s\n' "$OPTIONAL_COMPONENT"
      fi
    done
  } > "$SIGNED_COMPONENTS"

  while IFS= read -r COMPONENT; do
    COMPONENT_TEAM_ID=$(codesign -d --verbose=4 "$COMPONENT" 2>&1 \
      | sed -n 's/^TeamIdentifier=//p')
    if [ "$COMPONENT_TEAM_ID" != "$TEAM_ID" ]; then
      echo "nested code TeamIdentifier differs from the outer app" >&2
      exit 1
    fi
  done < "$SIGNED_COMPONENTS"

  DESIGNATED_REQUIREMENT=$(codesign -d -r- "$APP" 2>&1)
  if ! printf '%s\n' "$DESIGNATED_REQUIREMENT" \
    | grep -q 'designated =>'; then
    echo "Apple Development app has no designated requirement" >&2
    exit 1
  fi
  if printf '%s\n' "$DESIGNATED_REQUIREMENT" \
    | grep -Eq 'designated =>[[:space:]]*cdhash'; then
    echo "Apple Development designated requirement depends only on cdhash" >&2
    exit 1
  fi
fi

test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$INFO_PLIST")" = Gargantua
test "$(/usr/libexec/PlistBuddy -c 'Print :GargantuaBuildFlavor' "$INFO_PLIST")" = cef
test "$(/usr/libexec/PlistBuddy -c 'Print :GargantuaEmbeddedCEF' "$INFO_PLIST")" = true
test ! -e "$APP/Contents/SharedSupport/bin/gargantua-chromium-host"

echo "Verified runnable embedded-CEF $SIGNING_MODE app: $APP"
