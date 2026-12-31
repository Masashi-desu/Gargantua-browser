#!/bin/sh
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
export CARGO_TARGET_DIR="$ROOT/target"
export IPHONEOS_DEPLOYMENT_TARGET=17.0
DEST="$ROOT/iOS/.build/rust/${PLATFORM_NAME}/${CONFIGURATION}"
mkdir -p "$DEST"
cd "$ROOT"
set --
for arch in $ARCHS; do
    case "$PLATFORM_NAME:$arch" in
        iphoneos:arm64) target=aarch64-apple-ios ;;
        iphonesimulator:arm64) target=aarch64-apple-ios-sim ;;
        iphonesimulator:x86_64) target=x86_64-apple-ios ;;
        *) echo "Unsupported SDK or architecture: $PLATFORM_NAME $arch" >&2; exit 64 ;;
    esac
    if [ "$CONFIGURATION" = Release ]; then
        python3 core/build-release.py cargo build --locked --release --lib -p gargantua-bridge --target "$target"
        profile=release
    else
        cargo build --locked --lib -p gargantua-bridge --target "$target"
        profile=debug
    fi
    set -- "$@" "$CARGO_TARGET_DIR/$target/$profile/libgargantua_bridge.a"
done
xcrun lipo -create "$@" -output "$DEST/libgargantua_bridge.a"
