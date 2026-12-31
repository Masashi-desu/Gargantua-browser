#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
ARCH=${GARGANTUA_ARCH:-$(uname -m)}
case "$ARCH" in
  arm64|x86_64) ;;
  *) echo "Unsupported macOS architecture: $ARCH" >&2; exit 64 ;;
esac
CONFIGURATION=${CONFIGURATION:-release}
OUTPUT=${OUTPUT:-"$ROOT/.build/app"}
APP="$OUTPUT/Gargantua.app"
CONTENTS="$APP/Contents"

echo "building Gargantua with embedded CEF" >&2

cd "$ROOT"
set -- -c "$CONFIGURATION"
if [ "$ARCH" != "$(uname -m)" ]; then set -- "$@" --arch "$ARCH"; fi
for PRODUCT in GargantuaBrowser gargantua-agent-server gargantua gargantua-mcp; do
  swift build "$@" --product "$PRODUCT"
done

BIN=$(swift build "$@" --show-bin-path)
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Helpers" "$CONTENTS/Resources" "$CONTENTS/SharedSupport/bin"
CODE_SIGN_IDENTITY=${CODE_SIGN_IDENTITY:--} \
  "$ROOT/scripts/build-rust.sh" "$APP" "$CONFIGURATION" "$ARCH"
cp "$ROOT/Packaging/Gargantua-Info.plist" "$CONTENTS/Info.plist"
cp "$BIN/GargantuaBrowser" "$CONTENTS/MacOS/Gargantua"
cp "$BIN/gargantua-agent-server" "$CONTENTS/Helpers/gargantua-agent-server"
cp "$BIN/gargantua" "$CONTENTS/SharedSupport/bin/gargantua"
cp "$BIN/gargantua-mcp" "$CONTENTS/SharedSupport/bin/gargantua-mcp"
cp "$ROOT/Documentation/ImplementationStatus.md" "$CONTENTS/SharedSupport/IMPLEMENTATION-STATUS.md"

# Use the same bundle layout as Xcode. SwiftPM's processed bundle may be
# either flat or versioned depending on the build backend.
RESOURCES="$ROOT/Sources/GargantuaApp/Resources"
cp -R "$RESOURCES/DefaultDashboard" "$RESOURCES/Gargantua.icns" "$CONTENTS/Resources/"
cp -R "$ROOT/Sources/GargantuaSync/ProviderIcons" "$CONTENTS/Resources/"

CODE_SIGN_IDENTITY=${CODE_SIGN_IDENTITY:--} \
  "$ROOT/scripts/embed-cef.sh" "$APP" "$ARCH" Release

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
