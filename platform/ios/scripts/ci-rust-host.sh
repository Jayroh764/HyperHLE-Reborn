#!/bin/bash
set -euo pipefail

# Runs one CI job for the pure-Rust iOS host. Called by
# .github/workflows/ios-rust-host.yml with "device" or "simulator".
#
# The script does the same work as the old inline workflow steps: build the
# patched shared SDL2 and the host, verify the Mach-O/plist results, boot the
# simulator and check the core's app picker, then commit the diagnostics back
# to the branch.

JOB=${1:-}
case "$JOB" in
    device|simulator)
        ;;
    *)
        echo "Usage: $0 device|simulator" >&2
        exit 2
        ;;
esac

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO=$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)
cd "$REPO"

export RESULT_DIR=${RESULT_DIR:-ios-rust-host-results}
export APP_ID=${APP_ID:-com.klugklug.hyperhle}
export CARGO_TERM_COLOR=${CARGO_TERM_COLOR:-always}
OUT="$RESULT_DIR/$JOB"
mkdir -p "$OUT"
DEVICE=${DEVICE:-}

select_xcode() {
    xcode=$(ls -d /Applications/Xcode_*.app 2>/dev/null | sort -V | tail -n 1 || true)
    if [ -n "$xcode" ]; then
        sudo xcode-select -s "$xcode/Contents/Developer"
    fi
    DEVELOPER_DIR=$(xcode-select -p)
    export DEVELOPER_DIR
    echo "DEVELOPER_DIR=$DEVELOPER_DIR"
    xcodebuild -version
    xcrun simctl list runtimes | tail -5 || true
}

install_tools() {
    if ! command -v cmake >/dev/null 2>&1; then brew install cmake; fi
    if ! command -v ninja >/dev/null 2>&1; then brew install ninja; fi
    if ! command -v jq >/dev/null 2>&1; then brew install jq; fi
    if ! command -v rsync >/dev/null 2>&1; then brew install rsync || true; fi
    xcrun --find clang
}

prepare_deps() {
    if [ ! -d vendor/boost/boost ]; then
        curl -fsSL --retry 4 --retry-delay 5 -o /tmp/boost.tar.gz \
            "https://archives.boost.io/release/1.81.0/source/boost_1_81_0.tar.gz"
        mkdir -p vendor
        tar xzf /tmp/boost.tar.gz -C vendor
        rm -rf vendor/boost
        mv vendor/boost_1_81_0 vendor/boost
    fi
    git submodule update --init --recursive
}

build_device() {
    rustup target add aarch64-apple-ios
    sh platform/ios/scripts/build-sdl-shared.sh iphoneos \
        2>&1 | tee "$OUT/build-sdl.log"
    sh platform/ios/scripts/build-rust-host.sh iphoneos Release \
        2>&1 | tee "$OUT/build-rust-host.log"

    app="build/rust-host-iphoneos/HyperHLE.app"
    ipa="dist/HyperHLE-iOS-rust-unsigned.ipa"
    test -x "$app/HyperHLE"
    test -f "$app/Frameworks/libSDL2-2.0.0.dylib"
    test -f "$ipa"
    file "$app/HyperHLE" "$app/Frameworks/libSDL2-2.0.0.dylib" | tee "$OUT/file.txt"
    grep -q 'arm64' "$OUT/file.txt"
    xcrun vtool -show-build "$app/HyperHLE" | tee "$OUT/build-version.txt"
    grep -q 'platform IOS$' "$OUT/build-version.txt"
    grep -q 'minos 15\.0' "$OUT/build-version.txt"
    xcrun otool -L "$app/HyperHLE" | tee "$OUT/otool-host.txt"
    grep -q '@rpath/libSDL2-2.0.0.dylib' "$OUT/otool-host.txt"
    xcrun otool -L "$app/Frameworks/libSDL2-2.0.0.dylib" | tee "$OUT/otool-sdl.txt"
    unzip -l "$ipa" | tee "$OUT/ipa.txt"
    echo "Device build and IPA verified."
}

build_simulator() {
    case "$(uname -m)" in
        x86_64) sim_target=x86_64-apple-ios ;;
        *) sim_target=aarch64-apple-ios-sim ;;
    esac
    echo "Simulator Rust target: $sim_target"
    rustup target add "$sim_target"
    sh platform/ios/scripts/build-sdl-shared.sh iphonesimulator \
        2>&1 | tee "$OUT/build-sdl.log"
    sh platform/ios/scripts/build-rust-host.sh iphonesimulator Release \
        2>&1 | tee "$OUT/build-rust-host.log"

    app="build/rust-host-iphonesimulator/HyperHLE.app"
    test -x "$app/HyperHLE"
    test -f "$app/Frameworks/libSDL2-2.0.0.dylib"
    file "$app/HyperHLE" "$app/Frameworks/libSDL2-2.0.0.dylib" | tee "$OUT/file.txt"
    xcrun vtool -show-build "$app/HyperHLE" | tee "$OUT/build-version.txt"
    grep -q 'platform IOSSIMULATOR$' "$OUT/build-version.txt"
    grep -q 'minos 15\.0' "$OUT/build-version.txt"
    xcrun otool -L "$app/HyperHLE" | tee "$OUT/otool-host.txt"
    grep -q '@rpath/libSDL2-2.0.0.dylib' "$OUT/otool-host.txt"
    codesign --verify --deep --strict "$app"
    echo "Simulator app binary verified."
}

launch_simulator() {
    app="build/rust-host-iphonesimulator/HyperHLE.app"
    runtime=$(xcrun simctl list runtimes --json | jq -r '
      [.runtimes[] | select(.isAvailable and (.identifier | contains(".iOS-")))]
      | sort_by(.version | split(".") | map(tonumber)) | last | .identifier // empty')
    test -n "$runtime"
    device=$(xcrun simctl list devices available -j | jq -r --arg rt "$runtime" '
      [.devices[$rt][] | select(.name | startswith("iPhone"))]
      | (map(select(.name | contains("SE")))[0] // .[0]).udid // empty')
    test -n "$device"
    echo "$runtime $device" > "$OUT/device.txt"
    xcrun simctl boot "$device" || true
    xcrun simctl bootstatus "$device" -b
    DEVICE=$device
    export DEVICE

    xcrun simctl install "$device" "$app"
    data=$(xcrun simctl get_app_container "$device" "$APP_ID" data)
    echo "$data" > "$OUT/data-container.txt"
    rm -f "$data/Documents/HyperHLE_auto_launch.txt"

    launch_out=$(xcrun simctl launch "$device" "$APP_ID" 2>&1)
    echo "$launch_out" | tee "$OUT/launch-picker.txt"
    pid=$(printf '%s\n' "$launch_out" | sed -n 's/^.*: \([0-9][0-9]*\)$/\1/p' | tail -n 1)
    test -n "$pid"
    echo "$pid" > "$OUT/picker.pid"

    log="$data/Documents/HyperHLE_log.txt"
    found=0
    for _ in $(seq 1 90); do
        if [ -f "$log" ] && grep -q 'No app specified, opening app picker' "$log"; then
            found=1
            break
        fi
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "HyperHLE process $pid exited before opening the picker" \
                | tee "$OUT/picker-error.txt"
            break
        fi
        sleep 1
    done
    sleep 3
    xcrun simctl io "$device" screenshot "$OUT/picker-cold.png" || true
    if [ -f "$log" ]; then
        cp "$log" "$OUT/HyperHLE_log-cold.txt"
    else
        find "$data" -maxdepth 5 \( -name '*.log' -o -name '*.txt' \) \
            > "$OUT/container.txt" 2>/dev/null || true
    fi
    if [ "$found" -ne 1 ]; then
        echo "Cold-start picker marker was not found in the app log." >&2
        exit 1
    fi
    kill -0 "$pid"
    if grep -Eq 'panicked at|fatal error|HyperHLE failed|HyperHLE panicked' "$log"; then
        echo "The app log contains a crash or failure." >&2
        grep -nE 'panicked at|fatal error|HyperHLE failed|HyperHLE panicked' "$log" >&2 || true
        exit 1
    fi
    echo "Cold-start picker is visible and the app is still running (PID $pid)."
}

launch_game_and_test_background() {
    local data log game_ipa apps launch_out game_pid auto found foreground_out fg_pid returned
    data=$(xcrun simctl get_app_container "$DEVICE" "$APP_ID" data)
    log="$data/Documents/HyperHLE_log.txt"

    # The cold-start picker test above leaves the app on its lock screen.
    # Terminate it before installing a game and launching with auto-launch.
    xcrun simctl terminate "$DEVICE" "$APP_ID" || true
    sleep 2

    game_ipa="build/ci-guitar-hero.ipa"
    mkdir -p build
    if [ ! -s "$game_ipa" ]; then
        curl -fLSs --retry 4 --retry-delay 5 --connect-timeout 30 --max-time 1800 \
            "https://archive.org/download/ios-ipa-collection/Guitar%20Hero%200.1.0.ipa" \
            -o "$game_ipa"
    fi
    test -s "$game_ipa"
    apps="$data/Documents/HyperHLE_apps"
    mkdir -p "$apps"
    rm -rf "$apps"/*
    cp "$game_ipa" "$apps/game.ipa"
    printf 'game.ipa' > "$data/Documents/HyperHLE_auto_launch.txt"
    rm -f "$log"

    launch_out=$(xcrun simctl launch "$DEVICE" "$APP_ID" 2>&1)
    echo "$launch_out" | tee "$OUT/launch-game.txt"
    game_pid=$(printf '%s\n' "$launch_out" \
        | sed -n 's/^.*: \([0-9][0-9]*\)$/\1/p' | tail -n 1)
    test -n "$game_pid"
    echo "$game_pid" > "$OUT/game.pid"

    auto=0
    for _ in $(seq 1 120); do
        if [ -f "$log" ] && grep -q 'Auto-launching:' "$log"; then
            auto=1
            break
        fi
        if ! kill -0 "$game_pid" 2>/dev/null; then
            echo "HyperHLE process $game_pid exited before auto-launching the game" \
                | tee "$OUT/background-error.txt"
            break
        fi
        sleep 1
    done
    if [ -f "$log" ]; then cp "$log" "$OUT/HyperHLE_log-game.txt"; fi
    if [ "$auto" -ne 1 ]; then
        echo "Auto-launch marker was not found in the app log." >&2
        exit 1
    fi
    sleep 8
    kill -0 "$game_pid"

    # Put HyperHLE in the background by opening Settings, then bring the
    # same process back to the foreground and expect the launcher again.
    xcrun simctl launch "$DEVICE" com.apple.Preferences \
        > "$OUT/launch-settings.txt" 2>&1 || true
    sleep 5
    kill -0 "$game_pid"
    xcrun simctl io "$DEVICE" screenshot "$OUT/game-backgrounded.png" || true

    foreground_out=$(xcrun simctl launch "$DEVICE" "$APP_ID" 2>&1 || true)
    echo "$foreground_out" | tee "$OUT/launch-foreground.txt"
    fg_pid=$(printf '%s\n' "$foreground_out" \
        | sed -n 's/^.*: \([0-9][0-9]*\)$/\1/p' | tail -n 1)
    if [ -n "$fg_pid" ] && [ "$fg_pid" != "$game_pid" ]; then
        echo "The app process changed from $game_pid to $fg_pid on return." \
            | tee "$OUT/background-error.txt"
        exit 1
    fi

    returned=0
    for _ in $(seq 1 90); do
        if [ -f "$log" ] \
            && grep -q 'App returned from the background; saving app state before reopening the app picker' "$log"; then
            returned=1
            break
        fi
        if ! kill -0 "$game_pid" 2>/dev/null; then
            echo "HyperHLE process $game_pid exited while returning from the background" \
                | tee "$OUT/background-error.txt"
            break
        fi
        sleep 1
    done
    sleep 4
    xcrun simctl io "$DEVICE" screenshot "$OUT/picker-returned.png" || true
    if [ -f "$log" ]; then cp "$log" "$OUT/HyperHLE_log-background.txt"; fi
    if [ "$returned" -ne 1 ]; then
        echo "Background-return picker marker was not found in the app log." >&2
        exit 1
    fi
    kill -0 "$game_pid"
    found=$(grep -c 'No app specified, opening app picker' "$log" || true)
    local picker_opens=$found
    found=$(grep -c 'Auto-launching:' "$log" || true)
    local auto_launches=$found
    {
        echo "pid=$game_pid"
        echo "picker_opens=$picker_opens"
        echo "auto_launches=$auto_launches"
    } > "$OUT/background-check.txt"
    if [ "$picker_opens" -lt 2 ]; then
        echo "The app picker did not open again after returning from the background." >&2
        exit 1
    fi
    if [ "$auto_launches" -ne 1 ]; then
        echo "The game auto-launched $auto_launches times instead of once." >&2
        exit 1
    fi
    if grep -Eq 'panicked at|fatal error|HyperHLE failed|HyperHLE panicked' "$log"; then
        echo "The app log contains a crash or failure after returning from the background." >&2
        grep -nE 'panicked at|fatal error|HyperHLE failed|HyperHLE panicked' "$log" >&2 || true
        exit 1
    fi
    echo "Background return reopened the picker in the same process (PID $game_pid)."
}

collect_simulator_diagnostics() {
    mkdir -p "$OUT"
    if [ -z "$DEVICE" ]; then
        echo "No booted simulator device was recorded."
        return 0
    fi
    xcrun simctl io "$DEVICE" screenshot "$OUT/final-screen.png" || true
    xcrun simctl spawn "$DEVICE" log show --last 15m --style compact \
        --predicate 'process == "HyperHLE"' \
        > "$OUT/simulator.log" 2>&1 || true
    data=$(xcrun simctl get_app_container "$DEVICE" "$APP_ID" data 2>/dev/null || true)
    if [ -n "$data" ]; then
        find "$data" -maxdepth 4 -mindepth 1 > "$OUT/container.txt" 2>/dev/null || true
        if [ -f "$data/Documents/HyperHLE_log.txt" ]; then
            cp "$data/Documents/HyperHLE_log.txt" "$OUT/HyperHLE_log.txt"
        fi
    fi
    xcrun simctl terminate "$DEVICE" "$APP_ID" || true
}

summarise_simulator() {
    {
        echo "### device"
        cat "$OUT/device.txt" 2>/dev/null || true
        echo
        echo "### launch"
        cat "$OUT/launch-picker.txt" 2>/dev/null || true
        echo
        echo "### build version"
        cat "$OUT/build-version.txt" 2>/dev/null || true
        echo
        echo "### linked libraries"
        cat "$OUT/otool-host.txt" 2>/dev/null || true
        echo
        echo "### picker error"
        cat "$OUT/picker-error.txt" 2>/dev/null || true
        echo
        echo "### HyperHLE log (first 160 lines)"
        head -160 "$OUT/HyperHLE_log-cold.txt" 2>/dev/null | cut -c 1-500 || true
        echo
        echo "### interesting log lines"
        grep -nEi 'No app specified|app picker|Auto-launching|returning|error|warning|fatal|panic|unsupported|first call|render' \
            "$OUT/HyperHLE_log-cold.txt" 2>/dev/null | head -200 | cut -c 1-500 || true
        echo
        echo "### background check"
        cat "$OUT/background-check.txt" "$OUT/background-error.txt" 2>/dev/null || true
        echo
        echo "### background log interesting lines"
        grep -nEi 'No app specified|app picker|Auto-launching|returned from the background|saving app state|error|warning|fatal|panic' \
            "$OUT/HyperHLE_log-background.txt" 2>/dev/null | head -200 | cut -c 1-500 || true
        echo
        echo "### simulator log, errors"
        grep -nEi 'hyperhle|fatal|crash|assert|dyld|Library not loaded' "$OUT/simulator.log" 2>/dev/null \
            | head -160 | cut -c 1-500 || true
    } > "$OUT/summary.txt"
    cat "$OUT/summary.txt"
    rm -f "$OUT/simulator.log"
}

commit_results() {
    [ -d "$OUT" ] || return 0
    for f in "$OUT"/*; do
        [ -f "$f" ] || continue
        case "$f" in
            *.png) continue ;;
        esac
        if [ "$(wc -c < "$f")" -gt 400000 ]; then
            tail -c 400000 "$f" > "$f.tail"
            mv "$f.tail" "$f"
        fi
    done
    git config user.name "github-actions[bot]"
    git config user.email "github-actions[bot]@users.noreply.github.com"
    git add -f "$RESULT_DIR/$JOB"
    if git diff --cached --quiet; then
        echo "No $JOB results to commit"
        return 0
    fi
    git commit -m "ci: iOS pure-Rust $JOB results [skip ci]"
    for _ in 1 2 3 4 5; do
        if git pull --rebase origin "${GITHUB_REF_NAME}" \
            && git push origin "HEAD:${GITHUB_REF_NAME}"; then
            return 0
        fi
        git rebase --abort 2>/dev/null || true
        sleep 5
    done
    echo "Could not push $JOB results after 5 attempts" >&2
    return 1
}

finish() {
    status=$?
    trap - EXIT
    set +e
    if [ "$JOB" = simulator ]; then
        collect_simulator_diagnostics
        summarise_simulator
    fi
    if ! commit_results && [ "$status" -eq 0 ]; then
        status=1
    fi
    exit "$status"
}
trap finish EXIT

select_xcode
install_tools
prepare_deps
if [ "$JOB" = device ]; then
    build_device
else
    build_simulator
    launch_simulator
    launch_game_and_test_background
fi
