#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
ARCH=${1:-$(uname -m)}
CONFIGURATION=${2:-Release}
if [ -n "${GARGANTUA_CEF_ROOT:-}" ]; then
  CEF_ROOT=$GARGANTUA_CEF_ROOT
else
  CEF_ROOT=$("$ROOT/scripts/fetch-cef.sh" "$ARCH")
fi
BUILD_ROOT=${GARGANTUA_CEF_BRIDGE_BUILD_ROOT:-"$ROOT/.build/cef-bridge/$ARCH/${CONFIGURATION}"}

test -d "$CEF_ROOT"
test -d "$CEF_ROOT/Release/Chromium Embedded Framework.framework"

find_tool() {
  NAME=$1
  if command -v "$NAME" >/dev/null 2>&1; then
    command -v "$NAME"
  elif [ -x "/opt/homebrew/opt/$NAME/bin/$NAME" ]; then
    printf '%s\n' "/opt/homebrew/opt/$NAME/bin/$NAME"
  else return 1
  fi
}

if ! CMAKE=$(find_tool cmake) || ! NINJA=$(find_tool ninja); then
  TOOL_PATHS=$("$ROOT/scripts/bootstrap-cef-build-tools.sh")
  CMAKE=$(printf '%s\n' "$TOOL_PATHS" | sed -n '1p')
  NINJA=$(printf '%s\n' "$TOOL_PATHS" | sed -n '2p')
fi
mkdir -p "$BUILD_ROOT"
"$CMAKE" -S "$ROOT/CEFBridge" -B "$BUILD_ROOT" -G Ninja \
  -DCMAKE_MAKE_PROGRAM="$NINJA" \
  -DCMAKE_BUILD_TYPE="$CONFIGURATION" \
  -DPROJECT_ARCH="$ARCH" \
  -DCEF_ROOT="$CEF_ROOT" \
  -DUSE_SANDBOX=ON >&2
"$CMAKE" --build "$BUILD_ROOT" \
  --target GargantuaCEFBridge GargantuaCEFHelper GargantuaCEFConformance >&2
printf '%s\n' "$BUILD_ROOT/artifacts"
