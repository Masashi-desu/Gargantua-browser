#!/bin/sh
# Start an isolated emulator. Never select an attached device implicitly.
set -eu
cd "$(dirname "$0")/.."
: "${ANDROID_HOME:?Set ANDROID_HOME to the Android SDK}"
export PATH="$ANDROID_HOME/emulator:$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$PATH"
case "$(uname -m)" in
    arm64|aarch64) ABI=arm64-v8a ;;
    x86_64) ABI=x86_64 ;;
    *) exit 64 ;;
esac
# Multiple checkouts can run simultaneously. An explicit port must be free,
# otherwise choose an unused emulator slot and still verify the AVD name.
PORT=${GARGANTUA_EMULATOR_PORT:-}
if [ -z "$PORT" ]; then
    active=$(adb devices)
    PORT=5584
    while printf '%s\n' "$active" | grep -q "^emulator-${PORT}[[:space:]]"; do
        PORT=$((PORT + 2))
        if [ "$PORT" -gt 5682 ]; then
            echo "No free emulator slot" >&2
            exit 1
        fi
    done
fi
case "$PORT" in ''|*[!0-9]*) exit 64;; esac
if [ "$PORT" -lt 5554 ] || [ "$PORT" -gt 5682 ] || [ $((PORT % 2)) -ne 0 ]; then exit 64; fi
export ANDROID_SERIAL="emulator-$PORT"
if adb devices | grep -q "^${ANDROID_SERIAL}[[:space:]]"; then
    echo "Requested emulator port already in use" >&2
    exit 1
fi
TEMP=$(mktemp -d "${TMPDIR:-/tmp}/gargantua-avd.XXXXXX")
export ANDROID_AVD_HOME="$TEMP/avd" ANDROID_EMULATOR_HOME="$TEMP/emulator"
NAME=GargantuaVerification-$$
mkdir -p "$ANDROID_AVD_HOME" "$ANDROID_EMULATOR_HOME"
pid=
owned() {
    adb -s "$ANDROID_SERIAL" emu avd name </dev/null 2>/dev/null | tr -d '\r' | grep -Fxq "$NAME"
}
emulator_running() {
    # Only signal the child started below, even if its PID gets reused.
    [ -n "$pid" ] && [ "$(ps -p "$pid" -o ppid= 2>/dev/null | tr -d '[:space:]')" = "$$" ]
}
cleanup() {
    if emulator_running; then
        if ! owned || ! adb -s "$ANDROID_SERIAL" emu kill; then
            if emulator_running; then kill "$pid" 2>/dev/null || true; fi
        fi
        # QEMU can acknowledge shutdown and then hang on headless runners.
        remaining=15
        while [ "$remaining" -gt 0 ] && emulator_running; do
            sleep 1
            remaining=$((remaining - 1))
        done
        if emulator_running; then
            echo "Stopping unresponsive test emulator $NAME" >&2
            kill -KILL "$pid" 2>/dev/null || true
        fi
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf "$TEMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
# Command-line SDKs and Android Studio installations ship different hardware
# catalogs. Specify the tested display geometry on the disposable AVD itself.
printf 'no\n' | avdmanager create avd -n "$NAME" -k "system-images;android-36;default;$ABI"
config="$ANDROID_AVD_HOME/$NAME.avd/config.ini"
sed -E '/^(disk\.dataPartition\.size|hw\.lcd\.(width|height|density))[[:space:]]*=/d' \
    "$config" > "$config.new"
cat >> "$config.new" <<'AVD'
disk.dataPartition.size=6144M
hw.lcd.width=1080
hw.lcd.height=2400
hw.lcd.density=420
AVD
mv "$config.new" "$config"
echo "Starting isolated $NAME on $ANDROID_SERIAL"
emulator -avd "$NAME" -no-window -no-audio -no-boot-anim -no-snapshot -no-metrics \
    -gpu swiftshader -port "$PORT" -memory 3072 > "$TEMP/emulator.log" 2>&1 &
pid=$!
attempts=180
until owned && [ "$(adb -s "$ANDROID_SERIAL" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; do
    if [ "$attempts" -eq 0 ] || ! kill -0 "$pid" 2>/dev/null; then
        tail -30 "$TEMP/emulator.log" >&2
        exit 1
    fi
    attempts=$((attempts - 1))
    sleep 2
done
device() {
    owned || exit 1
    adb -s "$ANDROID_SERIAL" "$@" </dev/null
}
suite() {
    # The accessibility test needs a visible activity on this disposable AVD.
    device shell input keyevent KEYCODE_WAKEUP
    device shell wm dismiss-keyguard
    device shell wm size
    device shell wm density
    device shell am instrument -w org.gargantua.browser.test/androidx.test.runner.AndroidJUnitRunner > "$TEMP/tests"
    cat "$TEMP/tests"
    grep -Eq '^OK \([1-9][0-9]* tests?\)' "$TEMP/tests"
}
device install -r -t app/build/outputs/apk/debug/app-debug.apk
device install -r -t app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk
echo 'Phone'
suite
device shell wm size 2400x1600
device shell wm density 280
device shell cmd uimode night yes
echo 'Tablet (dark mode)'
suite
