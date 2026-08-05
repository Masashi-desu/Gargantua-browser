#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
OUTPUT=${OUTPUT:-"$ROOT/.build/development-app"}
CONFIGURATION=${CONFIGURATION:-debug}
APP="$OUTPUT/Gargantua.app"

OUTPUT="$OUTPUT" \
CONFIGURATION="$CONFIGURATION" \
ENTITLEMENTS="$ROOT/Packaging/Gargantua.development.entitlements" \
  "$ROOT/scripts/with-apple-development-signing.sh" \
  "$ROOT/scripts/build-app.sh"

"$ROOT/scripts/verify-xcode-app.sh" "$APP" development
echo "$APP"
