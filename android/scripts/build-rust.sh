#!/bin/sh
# Build the same static core as iOS and hide all symbols except the narrow JNI API.
set -eu
NDK=$1
DEST=$2
shift 2
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
export PATH="$HOME/.cargo/bin:$PATH"
export CARGO_TARGET_DIR="$ROOT/target"
case "$(uname -s)" in
    Darwin) HOST=darwin-x86_64 ;;
    Linux) HOST=linux-x86_64 ;;
    *) echo "Run the NDK build from Linux or macOS" >&2; exit 64 ;;
esac
BIN="$NDK/toolchains/llvm/prebuilt/$HOST/bin"
cd "$ROOT"
for ABI in "$@"; do
    case "$ABI" in
        arm64-v8a) TARGET=aarch64-linux-android ;;
        x86_64) TARGET=x86_64-linux-android ;;
        *) echo "Unsupported ABI: $ABI" >&2; exit 64 ;;
    esac
    CC="$BIN/${TARGET}26-clang"
    KEY=$(printf '%s' "$TARGET" | tr '-' '_')
    UPPER=$(printf '%s' "$KEY" | tr '[:lower:]' '[:upper:]')
    env "CC_$KEY=$CC" "AR_$KEY=$BIN/llvm-ar" "CARGO_TARGET_${UPPER}_LINKER=$CC" \
        python3 core/build-release.py cargo build --locked -p gargantua-bridge --lib --target "$TARGET" --release
    mkdir -p "$DEST/$ABI"
    "$CC" -std=c17 -Wall -Wextra -Werror -fvisibility=hidden -fPIC -shared -O2 \
        -Wl,-z,relro,-z,now,-z,max-page-size=16384,--no-undefined,--exclude-libs,ALL \
        -Wl,-soname,libgargantua_android.so -Icore/bridge/include \
        android/app/src/main/cpp/core_jni.c "$CARGO_TARGET_DIR/$TARGET/release/libgargantua_bridge.a" \
        -llog -landroid -ldl -lm -o "$DEST/$ABI/libgargantua_android.so"
done
