#!/bin/sh
set -eu

if [ "$#" -eq 0 ]; then
  echo "usage: $0 command [argument ...]" >&2
  exit 64
fi

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
REPOSITORY_ROOT=$(CDPATH='' cd -- "$ROOT/.." && pwd)
ENV_FILE=${GARGANTUA_SIGNING_ENV_FILE:-"$REPOSITORY_ROOT/.env"}

read_env_value() {
  variable_name=$1
  required=${2:-required}
  variable_count=$(grep -c "^${variable_name}=" "$ENV_FILE" || true)
  if [ "$variable_count" -eq 0 ] && [ "$required" = optional ]; then
    return 0
  fi
  if [ "$variable_count" -ne 1 ]; then
    echo "expected exactly one ${variable_name} entry in $ENV_FILE" >&2
    exit 1
  fi
  variable_value=$(sed -n "s/^${variable_name}=//p" "$ENV_FILE")
  case "$variable_value" in
    \"*\")
      variable_value=${variable_value#\"}
      variable_value=${variable_value%\"}
      ;;
    \'*\')
      variable_value=${variable_value#\'}
      variable_value=${variable_value%\'}
      ;;
  esac
  printf '%s' "$variable_value"
}

if [ ! -f "$ENV_FILE" ]; then
  echo "missing signing environment file: $ENV_FILE" >&2
  exit 1
fi
ENV_PERMISSIONS=$(stat -f '%Lp' "$ENV_FILE")
case "$ENV_PERMISSIONS" in
  400|600) ;;
  *)
    echo "signing environment file must have mode 400 or 600" >&2
    exit 1
    ;;
esac

CERTIFICATE_VALUE=$(read_env_value \
  MAC_APP_DEVELOPMENT_CERTIFICATE_PATH optional)
CERTIFICATE_BASE64=$(read_env_value \
  MAC_APP_DEVELOPMENT_CERTIFICATE_BASE64 optional)
CERTIFICATE_PASSWORD=$(read_env_value \
  MAC_APP_DEVELOPMENT_CERTIFICATE_PASSWORD)
TEAM_ID=$(read_env_value MAC_APP_DEVELOPMENT_TEAM_ID)

if ! printf '%s\n' "$TEAM_ID" | grep -Eq '^[A-Z0-9]{10}$'; then
  echo "MAC_APP_DEVELOPMENT_TEAM_ID must be a 10-character Team ID" >&2
  exit 1
fi

TEMPORARY_ROOT=$(mktemp -d \
  "${TMPDIR:-/tmp}/gargantua-development-signing.XXXXXX")
TEMPORARY_KEYCHAIN="$TEMPORARY_ROOT/development.keychain-db"
TEMPORARY_KEYCHAIN_PASSWORD=$(uuidgen)
ORIGINAL_KEYCHAINS="$TEMPORARY_ROOT/original-keychains.txt"
CERTIFICATE_PEM="$TEMPORARY_ROOT/development.pem"

# shellcheck disable=SC2329 # Invoked by the trap immediately below.
cleanup() {
  if [ -f "$ORIGINAL_KEYCHAINS" ]; then
    set --
    while IFS= read -r keychain_path; do
      if [ -n "$keychain_path" ]; then
        set -- "$@" "$keychain_path"
      fi
    done < "$ORIGINAL_KEYCHAINS"
    if [ "$#" -gt 0 ]; then
      security list-keychains -d user -s "$@" >/dev/null 2>&1 || true
    fi
  fi
  security delete-keychain "$TEMPORARY_KEYCHAIN" >/dev/null 2>&1 || true
  rm -rf "$TEMPORARY_ROOT"
}
trap cleanup EXIT HUP INT TERM

umask 077
if [ -n "$CERTIFICATE_BASE64" ]; then
  CERTIFICATE_PATH="$TEMPORARY_ROOT/MAC_APP_DEVELOPMENT_CERTIFICATE.p12"
  if ! printf '%s' "$CERTIFICATE_BASE64" \
    | base64 --decode > "$CERTIFICATE_PATH" 2>/dev/null; then
    echo "MAC_APP_DEVELOPMENT_CERTIFICATE_BASE64 is not valid Base64" >&2
    exit 1
  fi
else
  if [ -z "$CERTIFICATE_VALUE" ]; then
    CERTIFICATE_VALUE=.env.d/MAC_APP_DEVELOPMENT_CERTIFICATE.p12
  fi
  case "$CERTIFICATE_VALUE" in
    /*) CERTIFICATE_PATH=$CERTIFICATE_VALUE ;;
    *) CERTIFICATE_PATH="$REPOSITORY_ROOT/$CERTIFICATE_VALUE" ;;
  esac
fi

if [ ! -f "$CERTIFICATE_PATH" ]; then
  echo "missing Apple Development .p12 at the configured path" >&2
  exit 1
fi
CERTIFICATE_PERMISSIONS=$(stat -f '%Lp' "$CERTIFICATE_PATH")
case "$CERTIFICATE_PERMISSIONS" in
  400|600) ;;
  *)
    echo "Apple Development .p12 must have mode 400 or 600" >&2
    exit 1
    ;;
esac

security list-keychains -d user \
  | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//' \
  > "$ORIGINAL_KEYCHAINS"
security create-keychain \
  -p "$TEMPORARY_KEYCHAIN_PASSWORD" \
  "$TEMPORARY_KEYCHAIN" >/dev/null
security set-keychain-settings \
  -lut 21600 \
  "$TEMPORARY_KEYCHAIN" >/dev/null
security unlock-keychain \
  -p "$TEMPORARY_KEYCHAIN_PASSWORD" \
  "$TEMPORARY_KEYCHAIN" >/dev/null
if ! security import "$CERTIFICATE_PATH" \
  -k "$TEMPORARY_KEYCHAIN" \
  -P "$CERTIFICATE_PASSWORD" \
  -T /usr/bin/codesign \
  -T /usr/bin/security >/dev/null 2>&1; then
  echo "Apple Development .p12 could not be imported" >&2
  exit 1
fi
security set-key-partition-list \
  -S apple-tool:,apple: \
  -s \
  -k "$TEMPORARY_KEYCHAIN_PASSWORD" \
  "$TEMPORARY_KEYCHAIN" >/dev/null 2>&1

set_signing_keychain_search_list() {
  set -- "$TEMPORARY_KEYCHAIN"
  while IFS= read -r keychain_path; do
    if [ -n "$keychain_path" ]; then
      set -- "$@" "$keychain_path"
    fi
  done < "$ORIGINAL_KEYCHAINS"
  security list-keychains -d user -s "$@" >/dev/null
}
set_signing_keychain_search_list

IDENTITY_HASHES=$(security find-identity \
  -v \
  -p codesigning \
  "$TEMPORARY_KEYCHAIN" 2>/dev/null \
  | awk '/"Apple Development:/ {print $2}')
IDENTITY_COUNT=$(printf '%s\n' "$IDENTITY_HASHES" \
  | awk 'NF {count++} END {print count+0}')
if [ "$IDENTITY_COUNT" -ne 1 ]; then
  echo "expected exactly one valid Apple Development identity in the .p12" >&2
  exit 1
fi
IDENTITY_HASH=$(printf '%s\n' "$IDENTITY_HASHES" | awk 'NF {print; exit}')

security find-certificate \
  -c "Apple Development" \
  -p \
  "$TEMPORARY_KEYCHAIN" > "$CERTIFICATE_PEM"
if ! openssl x509 \
  -in "$CERTIFICATE_PEM" \
  -noout \
  -checkend 0 >/dev/null 2>&1; then
  echo "Apple Development certificate is expired or not yet valid" >&2
  exit 1
fi
CERTIFICATE_TEAM_ID=$(openssl x509 \
  -in "$CERTIFICATE_PEM" \
  -noout \
  -subject \
  -nameopt RFC2253 \
  | sed -n 's/.*OU=\([^,]*\).*/\1/p')
if [ -z "$CERTIFICATE_TEAM_ID" ] || \
  [ "$CERTIFICATE_TEAM_ID" != "$TEAM_ID" ]; then
  echo "MAC_APP_DEVELOPMENT_TEAM_ID does not match the .p12 certificate" >&2
  exit 1
fi

export CODE_SIGN_IDENTITY="$IDENTITY_HASH"
export MAC_APP_DEVELOPMENT_IDENTITY="$IDENTITY_HASH"
export MAC_APP_DEVELOPMENT_TEAM_ID="$TEAM_ID"

set +e
"$@"
COMMAND_STATUS=$?
set -e
exit "$COMMAND_STATUS"
