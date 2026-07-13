#!/bin/sh
set -eu

BINARY=${1:?usage: brand-cef-keychain.sh /path/to/Chromium\ Embedded\ Framework}
SOURCE='Chromium Safe Storage'
TARGET='Gargantua Browser Key'

if [ ! -f "$BINARY" ]; then
  echo "missing CEF framework binary: $BINARY" >&2
  exit 1
fi

SOURCE_LENGTH=$(printf %s "$SOURCE" | wc -c | tr -d ' ')
TARGET_LENGTH=$(printf %s "$TARGET" | wc -c | tr -d ' ')
if [ "$SOURCE_LENGTH" != "$TARGET_LENGTH" ]; then
  echo "CEF Keychain branding strings must have identical byte lengths" >&2
  exit 1
fi

MATCHES=$(LC_ALL=C grep -a -o "$SOURCE" "$BINARY" | wc -l | tr -d ' ')
if [ "$MATCHES" != "1" ]; then
  echo "expected exactly one CEF Keychain service marker, found $MATCHES" >&2
  exit 1
fi

LC_ALL=C perl -0pi -e 's/Chromium Safe Storage/Gargantua Browser Key/g' "$BINARY"

BRANDED_MATCHES=$(LC_ALL=C grep -a -o "$TARGET" "$BINARY" | wc -l | tr -d ' ')
if [ "$BRANDED_MATCHES" != "1" ]; then
  echo "failed to brand the CEF Keychain service marker" >&2
  exit 1
fi
