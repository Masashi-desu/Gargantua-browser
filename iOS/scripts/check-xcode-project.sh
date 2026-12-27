#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
PROJECT=GargantuaMobile.xcodeproj
TEMP=$(mktemp -d "${TMPDIR:-/tmp}/gargantua-mobile-check.XXXXXX")
trap 'rm -rf "$TEMP"' EXIT HUP INT TERM
mkdir "$TEMP/iOS" "$TEMP/macOS"
rsync -a --exclude .build --exclude DerivedData --exclude "$PROJECT" "$ROOT/" "$TEMP/iOS/"
cp "$ROOT/../macOS/Package.swift" "$TEMP/macOS/"
LC_ALL=C LANG=C TZ=UTC "$ROOT/../macOS/scripts/xcodegen-tool.sh" generate \
    --quiet --no-env --spec "$TEMP/iOS/project.yml" --project "$TEMP/iOS" --project-root "$TEMP/iOS"
diff -ruN -x xcuserdata -x project.xcworkspace "$TEMP/iOS/$PROJECT" "$ROOT/$PROJECT"
