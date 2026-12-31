#!/bin/bash
set -eu
test "$#" -eq 2 || { echo "usage: $0 /path/to/gargantua /path/to/gargantua-core" >&2; exit 64; }
here="$(dirname "$0")"
python3 -B "$here/providers.py" "$2"
exec bash "$here/linux-session.sh" "$here/sync_smoke.py" "$@"
