#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOADER_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DYLIB_PATH="$LOADER_DIR/build/libHell2Modding.dylib"
LOG_FILE="$HOME/Library/Application Support/TartarusManager/Logs/loader.log"

find_hades2_bin() {
    local vdf="$HOME/Library/Application Support/Steam/steamapps/libraryfolders.vdf"
    if [[ -f "$vdf" ]]; then
        while IFS= read -r lib; do
            local candidate="$lib/steamapps/common/Hades II/Hades II.app/Contents/MacOS/Hades II"
            if [[ -f "$candidate" ]]; then
                echo "$candidate"
                return 0
            fi
        done < <(awk -F'"' '/"path"/{print $4}' "$vdf")
    fi
    return 1
}

if [[ ! -f "$DYLIB_PATH" ]]; then
    "$SCRIPT_DIR/build_dylib.sh"
fi

TARGET_BIN="${1:-}"
if [[ -z "$TARGET_BIN" ]]; then
    TARGET_BIN="$(find_hades2_bin || true)"
fi

if [[ -z "$TARGET_BIN" || ! -f "$TARGET_BIN" ]]; then
    echo "Error: Hades II executable not found. Pass path as first argument." >&2
    exit 1
fi

rm -f "$LOG_FILE"

export SteamAppId=1145350
export DYLD_INSERT_LIBRARIES="$DYLIB_PATH"
export HELL2MODDING_LOG_FILE="$LOG_FILE"

echo "Launching: $TARGET_BIN"
echo "Injecting: $DYLIB_PATH"
echo "Log file:  $LOG_FILE"

WATCHER_PID=""
cleanup() {
    if [[ -n "$WATCHER_PID" ]]; then
        kill "$WATCHER_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

(
    sleep 3
    if [[ -s "$LOG_FILE" ]]; then
        echo "[launch_poc] Injection verified via $LOG_FILE:" >&2
        cat "$LOG_FILE" >&2
    else
        echo "[launch_poc] Warning: $LOG_FILE not created after 3s. DYLD_INSERT_LIBRARIES may have been blocked by Hardened Runtime or Steam re-launch." >&2
        echo "[launch_poc] Try: ./Loader/scripts/patch_hades2.sh patch --force" >&2
    fi
) &
WATCHER_PID=$!

"$TARGET_BIN"
status=$?

cleanup
WATCHER_PID=""

if [[ -s "$LOG_FILE" ]]; then
    echo "=== Loader Log ($LOG_FILE) ==="
    cat "$LOG_FILE"
else
    echo "=== Loader Log missing: DYLD_INSERT_LIBRARIES did not load $DYLIB_PATH ===" >&2
    echo "Try: ./Loader/scripts/patch_hades2.sh patch --force" >&2
fi

exit "$status"
