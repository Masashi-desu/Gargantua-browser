#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
PROJECT="$ROOT/Gargantua.xcodeproj"

if [ ! -f "$PROJECT/project.pbxproj" ]; then
  echo "missing generated project: $PROJECT" >&2
  echo "run 'make xcode-generate' and include Gargantua.xcodeproj in the change" >&2
  exit 1
fi
if [ -L "$PROJECT" ] || [ -n "$(find "$PROJECT" -type l -print -quit)" ]; then
  echo "generated Xcode project must not contain symlinks: $PROJECT" >&2
  exit 1
fi

TEMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/gargantua-xcode-check.XXXXXX")
trap 'rm -rf "$TEMP_DIR"' EXIT HUP INT TERM

generate_into() {
  destination=$1
  mkdir -p "$destination"
  rsync -a \
    --exclude .build \
    --exclude .swiftpm \
    --exclude DerivedData \
    --exclude Gargantua.xcodeproj \
    --exclude LocalRuntime \
    "$ROOT/" "$destination/"
  LC_ALL=C LANG=C TZ=UTC \
    "$ROOT/scripts/xcodegen-tool.sh" generate \
      --quiet \
      --no-env \
      --spec "$destination/project.yml" \
      --project "$destination" \
      --project-root "$destination"
}

generate_into "$TEMP_DIR/first/macOS"
generate_into "$TEMP_DIR/second/macOS"

for generated_project in \
  "$TEMP_DIR/first/macOS/Gargantua.xcodeproj" \
  "$TEMP_DIR/second/macOS/Gargantua.xcodeproj"
do
  if [ -L "$generated_project" ] || [ -n "$(find "$generated_project" -type l -print -quit)" ]; then
    echo "XcodeGen emitted an unexpected symlink: $generated_project" >&2
    exit 1
  fi
done

if ! diff -ruN -x xcuserdata \
  "$TEMP_DIR/first/macOS/Gargantua.xcodeproj" \
  "$TEMP_DIR/second/macOS/Gargantua.xcodeproj" >/dev/null; then
  echo "XcodeGen output is not deterministic under the pinned environment" >&2
  diff -ruN -x xcuserdata \
    "$TEMP_DIR/first/macOS/Gargantua.xcodeproj" \
    "$TEMP_DIR/second/macOS/Gargantua.xcodeproj" >&2 || true
  exit 1
fi

if ! diff -ruN -x xcuserdata \
  "$PROJECT" "$TEMP_DIR/first/macOS/Gargantua.xcodeproj" >/dev/null; then
  echo "Gargantua.xcodeproj is stale; run 'make xcode-generate'" >&2
  diff -ruN -x xcuserdata \
    "$PROJECT" "$TEMP_DIR/first/macOS/Gargantua.xcodeproj" >&2 || true
  exit 1
fi

"$ROOT/scripts/check-xcode-project-model.py"
echo "Gargantua.xcodeproj is current and matches Package.swift"
