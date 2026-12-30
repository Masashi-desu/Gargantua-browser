#!/bin/bash
# Use a separate keyring, X server and D-Bus session. Never unlock the
# caller's keyring or give the test visibility into a real browser session.
set -eu
# CEF also uses the secret service when opening a new persistent profile.
# A locked keyring can stall its first navigation for a full D-Bus timeout.
ulimit -c 0
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
export HOME="$dir" XDG_RUNTIME_DIR="$dir/run" XDG_DATA_HOME="$dir/data" XDG_CONFIG_HOME="$dir/config" XDG_CACHE_HOME="$dir/cache"
mkdir -m 700 "$XDG_RUNTIME_DIR"
unset GNOME_KEYRING_CONTROL DBUS_SESSION_BUS_ADDRESS
dbus-run-session -- xvfb-run -a -s "-screen 0 1360x888x24 -nolisten tcp" \
    env GARGANTUA_TEST_DISPLAY=1 XDG_SESSION_TYPE=x11 bash -ec '
    printf "temporary test keyring" | gnome-keyring-daemon --unlock --components=secrets >/dev/null
    exec python3 -B "$@"' -- "$@"
