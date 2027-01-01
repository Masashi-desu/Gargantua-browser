#!/bin/sh
# $1 is the optional application bundle. No code is generated in a source directory.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
APP=${1:-}
MODE=${2:-debug}
ARCH=${3:-$(uname -m)}
case "$ARCH" in
    arm64) TRIPLE=aarch64-apple-darwin ;;
    x86_64) TRIPLE=x86_64-apple-darwin ;;
    *) echo "Unsupported macOS architecture: $ARCH" >&2; exit 64 ;;
esac
case "$MODE" in
    Release|release) PROFILE=release; set -- --release ;;
    *) PROFILE=debug; set -- ;;
esac
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
export CARGO_TARGET_DIR="$ROOT/../target"
export MACOSX_DEPLOYMENT_TARGET=14.0
export SDKROOT
SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
cd "$ROOT/.."
if [ "$(uname -m)" = "$ARCH" ]; then
    BIN="$CARGO_TARGET_DIR/$PROFILE/gargantua-core"
else
    set -- "$@" --target "$TRIPLE"
    BIN="$CARGO_TARGET_DIR/$TRIPLE/$PROFILE/gargantua-core"
fi
set -- cargo build --locked --package gargantua-bridge --bin gargantua-core "$@"
if [ "$PROFILE" = release ]; then
    set -- python3 core/build-release.py "$@"
fi
"$@"
if [ -n "$APP" ]; then
    DEST="$APP/Contents/Helpers"
else
    DEST="$ROOT/.build/rust"
fi
mkdir -p "$DEST"
TEMP=$(mktemp "$DEST/.core.XXXXXX")
trap 'rm -f "$TEMP"' EXIT INT TERM HUP
cp "$BIN" "$TEMP"
chmod 755 "$TEMP"
if [ -n "$APP" ] && [ "${SKIP_CODESIGN:-0}" != "1" ]; then
    codesign --force --sign "${CODE_SIGN_IDENTITY:--}" --options runtime \
        --identifier org.gargantua.browser.core "$TEMP"
fi
mv -f "$TEMP" "$DEST/gargantua-core"

# The Tauri runtime is a desktop-only Cargo workspace. Keep its build
# products out of the mobile/static core build and sign each nested binary.
export CARGO_TARGET_DIR="$ROOT/../desktop/ui/target"
set -- cargo build --locked --manifest-path "$ROOT/../desktop/ui/Cargo.toml"
UI_BIN="$CARGO_TARGET_DIR/$PROFILE"
if [ "$PROFILE" = release ]; then set -- python3 core/build-release.py "$@" --release; fi
if [ "$(uname -m)" != "$ARCH" ]; then
    set -- "$@" --target "$TRIPLE"
    UI_BIN="$CARGO_TARGET_DIR/$TRIPLE/$PROFILE"
fi
"$@"
if [ -n "$APP" ]; then
    LIB_DIR="$APP/Contents/Frameworks"
    CLI_DIR="$APP/Contents/SharedSupport/bin"
else
    LIB_DIR="$DEST"
    CLI_DIR="$DEST"
fi

install_ui_component() {
    mkdir -p "$2"
    TEMP=$(mktemp "$2/.ui.XXXXXX")
    cp "$UI_BIN/$1" "$TEMP"
    chmod 755 "$TEMP"
    if [ -n "$APP" ] && [ "${SKIP_CODESIGN:-0}" != "1" ]; then
        codesign --force --sign "${CODE_SIGN_IDENTITY:--}" --options runtime \
            --identifier "org.gargantua.browser.$3" "$TEMP"
    fi
    mv -f "$TEMP" "$2/$1"
}
install_ui_component libgargantua_ui.dylib "$LIB_DIR" ui
install_ui_component gargantua-design "$CLI_DIR" design
