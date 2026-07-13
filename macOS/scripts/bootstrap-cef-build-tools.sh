#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TOOLS="$ROOT/.build/cef-tools"
CMAKE_VERSION=4.1.2
CMAKE_SHA256=3be85f5b999e327b1ac7d804cbc9acd767059e9f603c42ec2765f6ab68fbd367
CMAKE_ARCHIVE="$TOOLS/cmake-$CMAKE_VERSION-macos-universal.tar.gz"
CMAKE_URL="https://github.com/Kitware/CMake/releases/download/v$CMAKE_VERSION/cmake-$CMAKE_VERSION-macos-universal.tar.gz"
NINJA_VERSION=1.12.1
NINJA_SHA256=89a287444b5b3e98f88a945afa50ce937b8ffd1dcc59c555ad9b1baf855298c9
NINJA_ARCHIVE="$TOOLS/ninja-mac.zip"
NINJA_URL="https://github.com/ninja-build/ninja/releases/download/v$NINJA_VERSION/ninja-mac.zip"

verified_download() {
  URL=$1
  DESTINATION=$2
  EXPECTED=$3
  if [ -f "$DESTINATION" ] && [ "$(shasum -a 256 "$DESTINATION" | awk '{print $1}')" = "$EXPECTED" ]; then
    return
  fi
  rm -f "$DESTINATION" "$DESTINATION.part"
  curl --fail --location --output "$DESTINATION.part" "$URL"
  ACTUAL=$(shasum -a 256 "$DESTINATION.part" | awk '{print $1}')
  if [ "$ACTUAL" != "$EXPECTED" ]; then
    rm -f "$DESTINATION.part"
    echo "build tool checksum mismatch: expected $EXPECTED, got $ACTUAL" >&2
    exit 1
  fi
  mv "$DESTINATION.part" "$DESTINATION"
}

mkdir -p "$TOOLS"
if [ ! -x "$TOOLS/cmake/bin/cmake" ]; then
  verified_download "$CMAKE_URL" "$CMAKE_ARCHIVE" "$CMAKE_SHA256"
  rm -rf "$TOOLS/cmake"
  mkdir -p "$TOOLS/cmake"
  tar -xzf "$CMAKE_ARCHIVE" -C "$TOOLS/cmake" --strip-components=3 \
    "cmake-$CMAKE_VERSION-macos-universal/CMake.app/Contents/bin" \
    "cmake-$CMAKE_VERSION-macos-universal/CMake.app/Contents/share" \
    "cmake-$CMAKE_VERSION-macos-universal/CMake.app/Contents/doc"
fi
if [ ! -x "$TOOLS/ninja/ninja" ]; then
  verified_download "$NINJA_URL" "$NINJA_ARCHIVE" "$NINJA_SHA256"
  rm -rf "$TOOLS/ninja"
  mkdir -p "$TOOLS/ninja"
  ditto -x -k "$NINJA_ARCHIVE" "$TOOLS/ninja"
  chmod +x "$TOOLS/ninja/ninja"
fi

printf '%s\n%s\n' "$TOOLS/cmake/bin/cmake" "$TOOLS/ninja/ninja"
