#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)

LC_ALL=C LANG=C TZ=UTC \
  "$ROOT/scripts/xcodegen-tool.sh" generate \
    --no-env \
    --spec "$ROOT/project.yml" \
    --project "$ROOT" \
    --project-root "$ROOT"
