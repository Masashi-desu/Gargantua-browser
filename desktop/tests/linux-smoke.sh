#!/bin/bash
set -eu
test "$#" -eq 1 || { echo "usage: $0 /path/to/gargantua" >&2; exit 64; }
ulimit -c 0
exec dbus-run-session -- xvfb-run -a -s "-screen 0 1360x888x24 -nolisten tcp" \
    env GARGANTUA_TEST_DISPLAY=1 XDG_SESSION_TYPE=x11 python3 "$(dirname "$0")/smoke.py" "$1"
