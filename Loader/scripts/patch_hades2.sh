#!/usr/bin/env bash
set -euo pipefail

BACKUP_DIR="$HOME/Library/Application Support/TartarusManager/Backups"
BACKUP_BIN="$BACKUP_DIR/Hades II.vanilla"
BACKUP_SHA="$BACKUP_DIR/Hades II.vanilla.sha256"

usage() {
    echo "Usage: $0 <status|patch|restore> [path/to/Hades II] [--force]" >&2
    exit 2
}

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

is_injection_ready() {
    local bin="$1"
    local cs_info entitlements
    cs_info="$(codesign -dvv "$bin" 2>&1 || true)"
    if ! echo "$cs_info" | grep -q "flags=.*(adhoc,runtime)\|flags=0x[0-9a-f]*runtime"; then
        # Not signed with Hardened Runtime.
        return 0
    fi
    entitlements="$(codesign -d --entitlements - --xml "$bin" 2>/dev/null || true)"
    if echo "$entitlements" | grep -q "com.apple.security.cs.allow-dyld-environment-variables" &&
       echo "$entitlements" | grep -q "com.apple.security.cs.disable-library-validation"; then
        return 0
    fi
    return 1
}

cmd="${1:-}"
[[ -n "$cmd" ]] || usage
shift

FORCE=0
BIN_ARG=""
for arg in "$@"; do
    case "$arg" in
        --force) FORCE=1 ;;
        *) BIN_ARG="$arg" ;;
    esac
done

if [[ -n "$BIN_ARG" ]]; then
    TARGET_BIN="$BIN_ARG"
else
    TARGET_BIN="$(find_hades2_bin || true)"
fi

if [[ -z "$TARGET_BIN" || ! -f "$TARGET_BIN" ]]; then
    echo "Error: Hades II executable not found. Pass path explicitly." >&2
    exit 1
fi

case "$cmd" in
    status)
        echo "Binary: $TARGET_BIN"
        echo "Archs:  $(lipo -archs "$TARGET_BIN")"
        echo "SHA256: $(shasum -a 256 "$TARGET_BIN" | awk '{print $1}')"
        codesign -dvv "$TARGET_BIN" 2>&1 | grep -E "Identifier=|Format=|CodeDirectory|Signature=|Runtime Version=" || true
        if is_injection_ready "$TARGET_BIN"; then
            echo "Injection status: READY (DYLD_INSERT_LIBRARIES permitted; patching not required)"
        else
            echo "Injection status: PATCH REQUIRED (Hardened Runtime blocks DYLD_INSERT_LIBRARIES)"
        fi
        if [[ -f "$BACKUP_BIN" ]]; then
            echo "Backup: $BACKUP_BIN (present)"
        else
            echo "Backup: none"
        fi
        ;;
    patch)
        if is_injection_ready "$TARGET_BIN" && [[ "$FORCE" -ne 1 ]]; then
            echo "Binary already permits DYLD_INSERT_LIBRARIES; skipping patch (pass --force to strip and ad-hoc re-sign anyway)."
            exit 0
        fi
        mkdir -p "$BACKUP_DIR"
        if [[ ! -f "$BACKUP_BIN" ]]; then
            cp -p "$TARGET_BIN" "$BACKUP_BIN"
            shasum -a 256 "$BACKUP_BIN" | awk '{print $1}' > "$BACKUP_SHA"
            echo "Created vanilla backup: $BACKUP_BIN"
        else
            echo "Preserving existing vanilla backup: $BACKUP_BIN"
        fi
        codesign --remove-signature "$TARGET_BIN"
        codesign --force --sign - "$TARGET_BIN"
        codesign --verify --strict "$TARGET_BIN"
        echo "Patched and ad-hoc signed: $TARGET_BIN"
        ;;
    restore)
        if [[ ! -f "$BACKUP_BIN" || ! -f "$BACKUP_SHA" ]]; then
            echo "Error: vanilla backup or SHA-256 file missing in $BACKUP_DIR" >&2
            exit 1
        fi
        expected_sha="$(cat "$BACKUP_SHA")"
        actual_sha="$(shasum -a 256 "$BACKUP_BIN" | awk '{print $1}')"
        if [[ "$expected_sha" != "$actual_sha" ]]; then
            echo "Error: backup SHA-256 mismatch ($actual_sha != $expected_sha)" >&2
            exit 1
        fi
        cp -p "$BACKUP_BIN" "$TARGET_BIN"
        restored_sha="$(shasum -a 256 "$TARGET_BIN" | awk '{print $1}')"
        if [[ "$restored_sha" != "$expected_sha" ]]; then
            echo "Error: restored binary SHA-256 mismatch" >&2
            exit 1
        fi
        echo "Restored vanilla binary (SHA256: $restored_sha)"
        ;;
    *)
        usage
        ;;
esac
