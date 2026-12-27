#!/bin/sh
# No provisioning profile or signing credentials are needed for these local outputs.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/packages
for SDK in iphoneos iphonesimulator; do
    APP=".build/DerivedData/Build/Products/Release-$SDK/GargantuaMobile.app"
    test -s "$APP/Assets.car"
    test -x "$APP/GargantuaMobile"
    IMPORTS=$(xcrun nm -arch all -u "$APP/GargantuaMobile")
    if printf '%s\n' "$IMPORTS" | grep -Eq '(^|[[:space:]])_sqlite3_'; then
        echo "$SDK: the Rust core must bundle SQLite for all supported devices" >&2
        exit 1
    fi
    test ! -d "$APP/PlugIns"
    test ! -e "$APP/embedded.mobileprovision"
    test "$(/usr/libexec/PlistBuddy -c 'Print :DTPlatformName' "$APP/Info.plist")" = "$SDK"
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")" = org.gargantua.browser.mobile
    if [ "$SDK" = iphonesimulator ]; then
        codesign --verify --strict "$APP"
        ARCHS=$(lipo -archs "$APP/GargantuaMobile" | tr ' ' '\n' | LC_ALL=C sort | paste -sd - -)
        NAME="Simulator-$ARCHS"
    else
        test "$(lipo -archs "$APP/GargantuaMobile")" = arm64
        NAME=arm64-unsigned
    fi
    ARCHIVE=".build/packages/Gargantua-iOS-$NAME.zip"
    ditto -c -k --norsrc --keepParent "$APP" "$ARCHIVE"
    unzip -tq "$ARCHIVE"
    echo "$ARCHIVE"
done
