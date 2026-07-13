#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
CONFIGURATION=${CONFIGURATION:-release}
OUTPUT=${OUTPUT:-"$ROOT/.build/app"}
APP="$OUTPUT/Gargantua.app"
CONTENTS="$APP/Contents"

echo "building Gargantua with embedded CEF" >&2

cd "$ROOT"
swift build -c "$CONFIGURATION" --product GargantuaBrowser
swift build -c "$CONFIGURATION" --product gargantua-agent-server
swift build -c "$CONFIGURATION" --product gargantua
swift build -c "$CONFIGURATION" --product gargantua-mcp

BIN=$(swift build -c "$CONFIGURATION" --show-bin-path)
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Helpers" "$CONTENTS/Resources" "$CONTENTS/SharedSupport/bin"
cp "$ROOT/Packaging/Gargantua-Info.plist" "$CONTENTS/Info.plist"
cp "$BIN/GargantuaBrowser" "$CONTENTS/MacOS/Gargantua"
cp "$BIN/gargantua-agent-server" "$CONTENTS/Helpers/gargantua-agent-server"
cp "$BIN/gargantua" "$CONTENTS/SharedSupport/bin/gargantua"
cp "$BIN/gargantua-mcp" "$CONTENTS/SharedSupport/bin/gargantua-mcp"
cp "$ROOT/Documentation/ImplementationStatus.md" "$CONTENTS/SharedSupport/IMPLEMENTATION-STATUS.md"

RESOURCE_BUNDLE="$BIN/Gargantua_GargantuaApp.bundle"
if [ ! -d "$RESOURCE_BUNDLE" ]; then
  echo "missing SwiftPM resource bundle: $RESOURCE_BUNDLE" >&2
  exit 1
fi
# Keep non-code resources in the canonical macOS bundle location. GargantuaApp resolves this
# packaged path explicitly and falls back to SwiftPM's Bundle.module only for `swift run`.
cp -R "$RESOURCE_BUNDLE" "$CONTENTS/Resources/"

CODE_SIGN_IDENTITY=${CODE_SIGN_IDENTITY:--} \
  "$ROOT/scripts/embed-cef.sh" "$APP" "$(uname -m)" Release

if [ "${SKIP_CODESIGN:-0}" != "1" ]; then
  IDENTITY=${CODE_SIGN_IDENTITY:--}
  ENTITLEMENTS=${ENTITLEMENTS:-"$ROOT/Packaging/Gargantua.preview.entitlements"}
  if [ ! -f "$ENTITLEMENTS" ]; then
    echo "missing entitlements file: $ENTITLEMENTS" >&2
    exit 1
  fi
  ENTITLEMENTS_DIR=$(CDPATH='' cd -- "$(dirname -- "$ENTITLEMENTS")" && pwd)
  ENTITLEMENTS_PATH="$ENTITLEMENTS_DIR/$(basename -- "$ENTITLEMENTS")"
  TIMESTAMP=
  if [ "$IDENTITY" != "-" ]; then TIMESTAMP=--timestamp; fi
  for EXECUTABLE in \
    "$CONTENTS/Helpers/gargantua-agent-server" \
    "$CONTENTS/SharedSupport/bin/gargantua" \
    "$CONTENTS/SharedSupport/bin/gargantua-mcp"
  do
    # shellcheck disable=SC2086
    codesign --force --sign "$IDENTITY" --options runtime $TIMESTAMP "$EXECUTABLE"
  done
  # The CEF framework, bridge and Helper.app were signed by embed-cef.sh. Sign the outer
  # application last after all nested code and resources are in place.
  # shellcheck disable=SC2086
  codesign --force --sign "$IDENTITY" --options runtime $TIMESTAMP \
    --entitlements "$ENTITLEMENTS_PATH" "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"
fi

echo "$APP"
