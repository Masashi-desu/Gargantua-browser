#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
VERSION_FILE="$ROOT/.xcodegen-version"
SHA256_FILE="$ROOT/.xcodegen-sha256"
if [ ! -f "$VERSION_FILE" ] || [ -L "$VERSION_FILE" ] || \
   [ ! -f "$SHA256_FILE" ] || [ -L "$SHA256_FILE" ]; then
  echo "XcodeGen pin files must be regular, non-symlink files" >&2
  exit 1
fi
VERSION=$(tr -d '[:space:]' < "$VERSION_FILE")
EXPECTED_SHA256=$(tr -d '[:space:]' < "$SHA256_FILE")
if ! printf '%s\n' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
  echo "invalid XcodeGen version pin: $VERSION" >&2
  exit 1
fi
if ! printf '%s\n' "$EXPECTED_SHA256" | grep -Eq '^[0-9a-f]{64}$'; then
  echo "invalid XcodeGen SHA-256 pin" >&2
  exit 1
fi
RELEASE_URL="https://github.com/yonaskolb/XcodeGen/releases/download/$VERSION/xcodegen.zip"
CACHE_ROOT=${GARGANTUA_XCODEGEN_CACHE_DIR:-"$ROOT/.build/tools/xcodegen"}
VERSION_CACHE="$CACHE_ROOT/$VERSION"
CACHED_ARCHIVE="$VERSION_CACHE/xcodegen.zip"

mkdir -p "$CACHE_ROOT"
CACHE_ROOT_PHYSICAL=$(CDPATH='' cd -- "$CACHE_ROOT" && pwd -P)
if [ -L "$VERSION_CACHE" ]; then
  echo "XcodeGen version cache must not be a symlink: $VERSION_CACHE" >&2
  exit 1
fi
mkdir -p "$VERSION_CACHE"
VERSION_CACHE_PHYSICAL=$(CDPATH='' cd -- "$VERSION_CACHE" && pwd -P)
case "$VERSION_CACHE_PHYSICAL/" in
  "$CACHE_ROOT_PHYSICAL/"*) ;;
  *)
    echo "XcodeGen version cache escapes its cache root" >&2
    exit 1
    ;;
esac

TEMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/gargantua-xcodegen.XXXXXX")
STAGED_ARCHIVE=
cleanup() {
  rm -rf "$TEMP_DIR"
  if [ -n "$STAGED_ARCHIVE" ]; then rm -f "$STAGED_ARCHIVE"; fi
}
trap cleanup EXIT HUP INT TERM

archive_sha256() {
  shasum -a 256 "$1" | awk '{print $1}'
}

archive_is_trusted() {
  [ -f "$1" ] && [ ! -L "$1" ] && [ "$(archive_sha256 "$1")" = "$EXPECTED_SHA256" ]
}

if ! archive_is_trusted "$CACHED_ARCHIVE"; then
  if ! command -v curl >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1; then
    echo "curl and unzip are required to bootstrap XcodeGen $VERSION" >&2
    exit 1
  fi

  DOWNLOADED_ARCHIVE="$TEMP_DIR/xcodegen.zip"
  echo "Bootstrapping XcodeGen $VERSION into $CACHED_ARCHIVE" >&2
  curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
    --connect-timeout 15 --max-time 180 --retry 3 --retry-delay 1 --retry-all-errors \
    "$RELEASE_URL" --output "$DOWNLOADED_ARCHIVE"
  ACTUAL_SHA256=$(archive_sha256 "$DOWNLOADED_ARCHIVE")
  if [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
    echo "XcodeGen archive checksum mismatch" >&2
    echo "expected: $EXPECTED_SHA256" >&2
    echo "actual:   $ACTUAL_SHA256" >&2
    exit 1
  fi

  # Stage on the cache filesystem and rename atomically so concurrent generators never observe
  # a partially copied cross-volume download.
  STAGED_ARCHIVE=$(mktemp "$VERSION_CACHE/.xcodegen.zip.XXXXXX")
  cp "$DOWNLOADED_ARCHIVE" "$STAGED_ARCHIVE"
  if [ "$(archive_sha256 "$STAGED_ARCHIVE")" != "$EXPECTED_SHA256" ]; then
    echo "XcodeGen staged archive checksum mismatch" >&2
    exit 1
  fi
  mv -f "$STAGED_ARCHIVE" "$CACHED_ARCHIVE"
  STAGED_ARCHIVE=
fi

# Execute from a fresh extraction of the verified archive. This prevents a same-version PATH
# binary or a modified extracted cache from bypassing the release checksum pin.
VERIFIED_ARCHIVE="$TEMP_DIR/verified-xcodegen.zip"
cp "$CACHED_ARCHIVE" "$VERIFIED_ARCHIVE"
if [ "$(archive_sha256 "$VERIFIED_ARCHIVE")" != "$EXPECTED_SHA256" ]; then
  echo "XcodeGen cached archive changed during verification" >&2
  exit 1
fi
if unzip -Z1 "$VERIFIED_ARCHIVE" | grep -Eq '(^/|(^|/)\.\.(/|$))'; then
  echo "XcodeGen archive contains an unsafe path" >&2
  exit 1
fi
unzip -q "$VERIFIED_ARCHIVE" -d "$TEMP_DIR/unpacked"
if [ -n "$(find "$TEMP_DIR/unpacked" -type l -print -quit)" ]; then
  echo "XcodeGen archive must not contain symlinks" >&2
  exit 1
fi
XCODEGEN="$TEMP_DIR/unpacked/xcodegen/bin/xcodegen"
if [ ! -f "$XCODEGEN" ] || [ -L "$XCODEGEN" ] || [ ! -x "$XCODEGEN" ]; then
  echo "XcodeGen archive does not contain xcodegen/bin/xcodegen" >&2
  exit 1
fi

ACTUAL_VERSION=$("$XCODEGEN" --version 2>/dev/null | sed -n 's/^Version: //p')
if [ "$ACTUAL_VERSION" != "$VERSION" ]; then
  echo "XcodeGen $VERSION is required; verified archive reports ${ACTUAL_VERSION:-unknown}" >&2
  exit 1
fi

"$XCODEGEN" "$@"
