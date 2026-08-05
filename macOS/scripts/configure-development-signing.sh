#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
REPOSITORY_ROOT=$(CDPATH='' cd -- "$ROOT/.." && pwd)
ENV_FILE=${GARGANTUA_SIGNING_ENV_FILE:-"$REPOSITORY_ROOT/.env"}
OUTPUT="$ROOT/Config/Signing.local.xcconfig"

read_env_value() {
  variable_name=$1
  variable_count=$(grep -c "^${variable_name}=" "$ENV_FILE" || true)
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

IDENTITY=$(read_env_value MAC_APP_DEVELOPMENT_IDENTITY)
TEAM_ID=$(read_env_value MAC_APP_DEVELOPMENT_TEAM_ID)

if ! printf '%s\n' "$IDENTITY" \
  | grep -Eq '^(Apple Development|[0-9A-Fa-f]{40})$'; then
  echo "MAC_APP_DEVELOPMENT_IDENTITY must be Apple Development or a certificate SHA-1" >&2
  exit 1
fi
if ! printf '%s\n' "$TEAM_ID" | grep -Eq '^[A-Z0-9]{10}$'; then
  echo "MAC_APP_DEVELOPMENT_TEAM_ID must be a 10-character Team ID" >&2
  exit 1
fi

umask 077
TEMPORARY_OUTPUT=$(mktemp "$ROOT/Config/.Signing.local.xcconfig.XXXXXX")
trap 'rm -f "$TEMPORARY_OUTPUT"' EXIT HUP INT TERM
{
  printf '%s\n' '// Generated from the repository root .env; do not commit.'
  printf 'MAC_APP_DEVELOPMENT_IDENTITY = %s\n' "$IDENTITY"
  printf 'MAC_APP_DEVELOPMENT_TEAM_ID = %s\n' "$TEAM_ID"
} > "$TEMPORARY_OUTPUT"
mv -f "$TEMPORARY_OUTPUT" "$OUTPUT"
trap - EXIT HUP INT TERM

echo "$OUTPUT"
