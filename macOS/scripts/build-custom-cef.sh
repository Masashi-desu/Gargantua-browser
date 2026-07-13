#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
SOURCE_MANIFEST="$ROOT/Chromium/source.json"
WORK_ROOT=${GARGANTUA_CUSTOM_CEF_WORK_ROOT:-"$ROOT/.build/custom-cef"}
DOWNLOAD_ROOT="$WORK_ROOT/source"
TOOLS_ROOT="$WORK_ROOT/tools"
if [ -d "$DOWNLOAD_ROOT/chromium/src" ]; then
  DEFAULT_MIN_FREE_GIB=60
else
  DEFAULT_MIN_FREE_GIB=200
fi
MIN_FREE_GIB=${GARGANTUA_CUSTOM_CEF_MIN_FREE_GIB:-$DEFAULT_MIN_FREE_GIB}

case "$MIN_FREE_GIB" in
  ''|*[!0-9]*)
    echo "GARGANTUA_CUSTOM_CEF_MIN_FREE_GIB must be a non-negative integer" >&2
    exit 1
    ;;
esac
mkdir -p "$WORK_ROOT"
AVAILABLE_KIB=$(df -Pk "$WORK_ROOT" | awk 'NR == 2 { print $4 }')
REQUIRED_KIB=$((MIN_FREE_GIB * 1024 * 1024))
if [ "$AVAILABLE_KIB" -lt "$REQUIRED_KIB" ]; then
  echo "custom CEF build needs ${MIN_FREE_GIB} GiB of free working space; only $((AVAILABLE_KIB / 1024 / 1024)) GiB is available at $WORK_ROOT" >&2
  echo "choose a larger GARGANTUA_CUSTOM_CEF_WORK_ROOT or explicitly lower GARGANTUA_CUSTOM_CEF_MIN_FREE_GIB" >&2
  exit 1
fi

"$ROOT/scripts/verify-custom-cef-source.py" >&2

read_source() {
  /usr/bin/python3 - "$SOURCE_MANIFEST" "$1" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    value = json.load(handle)
for component in sys.argv[2].split("."):
    value = value[component]
print(value)
PY
}

CEF_BRANCH=$(read_source cef.branch)
CEF_COMMIT=$(read_source cef.commit)
CEF_REPOSITORY=$(read_source cef.repository)
CHROMIUM_CHECKOUT=$(read_source chromium.checkout)
CHROMIUM_COMMIT=$(read_source chromium.commit)
AUTOMATE_URL=$(read_source automation.url)
AUTOMATE_SHA256=$(read_source automation.sha256)
PATCH_SERIES=$(read_source patchSeries)
AUTOMATE="$TOOLS_ROOT/automate-git-$AUTOMATE_SHA256.py"

mkdir -p "$TOOLS_ROOT" "$DOWNLOAD_ROOT"
if [ ! -f "$AUTOMATE" ] || [ "$(shasum -a 256 "$AUTOMATE" | awk '{print $1}')" != "$AUTOMATE_SHA256" ]; then
  rm -f "$AUTOMATE" "$AUTOMATE.part"
  curl --fail --location --output "$AUTOMATE.part" "$AUTOMATE_URL"
  ACTUAL=$(shasum -a 256 "$AUTOMATE.part" | awk '{print $1}')
  if [ "$ACTUAL" != "$AUTOMATE_SHA256" ]; then
    rm -f "$AUTOMATE.part"
    echo "automate-git.py checksum mismatch: expected $AUTOMATE_SHA256, got $ACTUAL" >&2
    exit 1
  fi
  mv "$AUTOMATE.part" "$AUTOMATE"
fi

ARCH=${1:-$(uname -m)}
ARCH_FLAG=--arm64-build
CEF_ENABLE_AMD64=0
CEF_ENABLE_ARM64=0
case "$ARCH" in
  arm64)
    ARCH_FLAG=--arm64-build
    CEF_ENABLE_ARM64=1
    GN_OUT_CONFIGS=Release_GN_arm64
    ;;
  x86_64)
    ARCH_FLAG=--x64-build
    CEF_ENABLE_AMD64=1
    GN_OUT_CONFIGS=Release_GN_x64
    ;;
  *) echo "unsupported custom CEF architecture: $ARCH" >&2; exit 1 ;;
esac
export CEF_ENABLE_AMD64 CEF_ENABLE_ARM64 GN_OUT_CONFIGS

# Minimal release distributions never publish intermediary debug information. Explicitly omit
# Chromium, Blink and V8 DWARF from object files so a cross-build does not need space for both a
# target symbol tree and a host-tool symbol tree that make_distrib.py will discard.
GARGANTUA_GN_DEFINES="symbol_level=0 blink_symbol_level=0 v8_symbol_level=0"
if [ -n "${GN_DEFINES:-}" ]; then
  GN_DEFINES="$GN_DEFINES $GARGANTUA_GN_DEFINES"
else
  GN_DEFINES=$GARGANTUA_GN_DEFINES
fi
export GN_DEFINES

CLEAN_FLAG=
if [ "${GARGANTUA_CUSTOM_CEF_FORCE_CLEAN:-0}" = 1 ]; then
  CLEAN_FLAG=--force-clean
fi

/usr/bin/python3 "$AUTOMATE" \
  --download-dir="$DOWNLOAD_ROOT" \
  --branch="$CEF_BRANCH" \
  --url="$CEF_REPOSITORY" \
  --checkout="$CEF_COMMIT" \
  --chromium-checkout="$CHROMIUM_CHECKOUT" \
  --no-chromium-history \
  --force-config \
  "$ARCH_FLAG" \
  --no-build \
  --no-distrib \
  $CLEAN_FLAG >&2

CEF_CHECKOUT="$DOWNLOAD_ROOT/cef"
CHROMIUM_CHECKOUT_ROOT="$DOWNLOAD_ROOT/chromium/src"
test "$(git -C "$CEF_CHECKOUT" rev-parse HEAD)" = "$CEF_COMMIT"
test "$(git -C "$CHROMIUM_CHECKOUT_ROOT/cef" rev-parse HEAD)" = "$CEF_COMMIT"
test "$(git -C "$CHROMIUM_CHECKOUT_ROOT" rev-parse HEAD)" = "$CHROMIUM_COMMIT"

/usr/bin/python3 - "$ROOT/$PATCH_SERIES" <<'PY' | while IFS='|' read -r TARGET FILE; do
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    series = json.load(handle)
for patch in series["patches"]:
    print(f"{patch['target']}|{patch['file']}")
PY
  case "$TARGET" in
    cef)
      TARGET_ROOT="$CHROMIUM_CHECKOUT_ROOT/cef"
      ;;
    chromium)
      TARGET_ROOT="$CHROMIUM_CHECKOUT_ROOT"
      ;;
    *) echo "invalid patch target: $TARGET" >&2; exit 1 ;;
  esac
  PATCH="$ROOT/Chromium/patches/$FILE"
  if git -C "$TARGET_ROOT" apply --reverse --check "$PATCH" >/dev/null 2>&1; then
    echo "custom CEF patch already applied: $FILE" >&2
  else
    git -C "$TARGET_ROOT" apply --check "$PATCH"
    git -C "$TARGET_ROOT" apply "$PATCH"
  fi
done

/usr/bin/python3 "$AUTOMATE" \
  --download-dir="$DOWNLOAD_ROOT" \
  --branch="$CEF_BRANCH" \
  --url="$CEF_REPOSITORY" \
  --checkout="$CEF_COMMIT" \
  --chromium-checkout="$CHROMIUM_CHECKOUT" \
  --no-chromium-history \
  --force-config \
  "$ARCH_FLAG" \
  --no-update \
  --force-build \
  --no-debug-build \
  --minimal-distrib \
  --no-distrib-archive \
  --no-distrib-symbols \
  --no-distrib-docs >&2

DISTRIBUTION_ROOT="$CHROMIUM_CHECKOUT_ROOT/cef/binary_distrib"
case "$ARCH" in
  arm64) DISTRIBUTION_PATTERN="cef_binary_*_macosarm64_minimal" ;;
  x86_64) DISTRIBUTION_PATTERN="cef_binary_*_macosx64_minimal" ;;
esac
DISTRIBUTIONS=$(find "$DISTRIBUTION_ROOT" -mindepth 1 -maxdepth 1 \
  -type d -name "$DISTRIBUTION_PATTERN" -print)
if [ "$(printf '%s\n' "$DISTRIBUTIONS" | sed '/^$/d' | wc -l | tr -d ' ')" != 1 ]; then
  echo "expected exactly one $ARCH minimal distribution under $DISTRIBUTION_ROOT" >&2
  exit 1
fi
CUSTOM_DISTRIBUTION=$DISTRIBUTIONS
"$ROOT/scripts/verify-custom-cef-distribution.py" \
  "$CUSTOM_DISTRIBUTION" --architecture "$ARCH" >&2
printf '%s\n' "$CUSTOM_DISTRIBUTION"
