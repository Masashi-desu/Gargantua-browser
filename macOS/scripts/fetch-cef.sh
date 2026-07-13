#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
ARCH=${1:-$(uname -m)}
MANIFEST="$ROOT/cef.version.json"
CACHE_ROOT=${GARGANTUA_CEF_CACHE_ROOT:-"$ROOT/.build/cef"}
DOWNLOAD_ROOT=${GARGANTUA_CEF_DOWNLOAD_ROOT:-"$ROOT/.build/cef-downloads"}

"$ROOT/scripts/verify-cef-artifact-manifest.py" "$ARCH" >&2

case "$ARCH" in
  arm64|x86_64) ;;
  *) echo "unsupported CEF architecture: $ARCH" >&2; exit 1 ;;
esac

read_manifest() {
  /usr/bin/python3 - "$MANIFEST" "$ARCH" "$1" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)
value = manifest["platforms"][sys.argv[2]][sys.argv[3]]
print(value)
PY
}

read_top_manifest() {
  /usr/bin/python3 - "$MANIFEST" "$1" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    manifest = json.load(handle)
print(manifest[sys.argv[2]])
PY
}

DISTRIBUTION=$(read_top_manifest distribution)
case "$DISTRIBUTION" in
  upstream-binary|gargantua-custom) ;;
  *) echo "unsupported CEF distribution provenance: $DISTRIBUTION" >&2; exit 1 ;;
esac
ARCHIVE=$(read_manifest archive)
EXPECTED_SHA256=$(read_manifest sha256)
URL=$(read_manifest url)
EXPECTED_LICENSE_SHA256=$(/usr/bin/python3 - "$MANIFEST" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    print(json.load(handle)["licenseSHA256"])
PY
)
DESTINATION="$DOWNLOAD_ROOT/$ARCHIVE"
EXTRACTED_NAME=${ARCHIVE%.tar.bz2}
CEF_ROOT="$CACHE_ROOT/$EXTRACTED_NAME"

mkdir -p "$DOWNLOAD_ROOT" "$CACHE_ROOT"
if [ ! -f "$DESTINATION" ] || [ "$(shasum -a 256 "$DESTINATION" | awk '{print $1}')" != "$EXPECTED_SHA256" ]; then
  rm -f "$DESTINATION"
  curl --fail --location --output "$DESTINATION.part" "$URL"
  ACTUAL_SHA256=$(shasum -a 256 "$DESTINATION.part" | awk '{print $1}')
  if [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
    rm -f "$DESTINATION.part"
    echo "CEF archive checksum mismatch: expected $EXPECTED_SHA256, got $ACTUAL_SHA256" >&2
    exit 1
  fi
  mv "$DESTINATION.part" "$DESTINATION"
fi

if [ ! -d "$CEF_ROOT" ]; then
  TEMP_ROOT="$CACHE_ROOT/.extract-$$"
  rm -rf "$TEMP_ROOT"
  mkdir -p "$TEMP_ROOT"
  trap 'rm -rf "$TEMP_ROOT"' EXIT HUP INT TERM
  tar -xjf "$DESTINATION" -C "$TEMP_ROOT"
  EXTRACTED=$(find "$TEMP_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'cef_binary_*' -print -quit)
  if [ -z "$EXTRACTED" ]; then
    echo "CEF archive did not contain a binary distribution" >&2
    exit 1
  fi
  mv "$EXTRACTED" "$CEF_ROOT"
  rm -rf "$TEMP_ROOT"
  trap - EXIT HUP INT TERM
fi

ACTUAL_LICENSE_SHA256=$(shasum -a 256 "$CEF_ROOT/LICENSE.txt" | awk '{print $1}')
if [ "$ACTUAL_LICENSE_SHA256" != "$EXPECTED_LICENSE_SHA256" ]; then
  echo "CEF license digest mismatch: expected $EXPECTED_LICENSE_SHA256, got $ACTUAL_LICENSE_SHA256" >&2
  exit 1
fi

printf '%s\n' "$CEF_ROOT"
