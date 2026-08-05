#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
DERIVED_DATA_PATH=${DERIVED_DATA_PATH:-"$ROOT/DerivedData"}
APP="$DERIVED_DATA_PATH/Build/Products/SignedDebug/Gargantua.app"

if [ "${1:-}" != "--inside-signing-keychain" ]; then
  exec "$ROOT/scripts/with-apple-development-signing.sh" \
    "$0" --inside-signing-keychain
fi

xcodebuild \
  -quiet \
  -hideShellScriptEnvironment \
  -project "$ROOT/Gargantua.xcodeproj" \
  -scheme "Gargantua Signed Development" \
  -destination 'platform=macOS' \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  "MAC_APP_DEVELOPMENT_IDENTITY=$CODE_SIGN_IDENTITY" \
  "MAC_APP_DEVELOPMENT_TEAM_ID=$MAC_APP_DEVELOPMENT_TEAM_ID" \
  build

"$ROOT/scripts/verify-xcode-app.sh" "$APP" development
echo "$APP"
