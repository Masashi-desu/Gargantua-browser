#!/bin/bash
set -eu
test "$#" -eq 1 || { echo "usage: $0 /path/to/gargantua" >&2; exit 64; }
here="$(dirname "$0")"
exec bash "$here/linux-session.sh" "$here/smoke.py" "$@"
