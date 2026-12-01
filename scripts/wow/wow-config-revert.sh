#!/usr/bin/env bash
# STATUS: REVIEWED DRAFT — Bash syntax-checked and isolated functional tests passed on 2026-11-04. Not yet tested on the project's Debian server.
# Restores a completed configuration snapshot created by wow-config-overwrite
# or by this script immediately before a previous revert operation.

set -euo pipefail

# shellcheck source=/dev/null
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/bash/ui.sh" || exit 1

if [[ -z ${ACORE_DIR:-} ]]; then
    ui_printf error 'Set ACORE_DIR to the AzerothCore installation directory.\n' >&2
    exit 2
fi

if [[ -z "${HOME:-}" ]]; then
    ui_printf error 'ERROR: HOME is not set; cannot locate configuration snapshots.\n' >&2
    exit 1
fi

ETC_DIR="$ACORE_DIR/env/dist/etc"
BACKUP_ROOT="${WOW_CONFIG_OVERWRITE_BACKUP_ROOT:-$HOME/wow-config-overwrite-backups}"

fail() {
    ui_printf error 'ERROR: %s\n' "$*" >&2
    exit 1
}

check_server_stopped() {
    if ! command -v pgrep >/dev/null 2>&1; then
        fail 'pgrep is unavailable, so the script cannot verify that authserver and worldserver are stopped. Install procps or restore it to PATH.'
    fi

    local process_name status
    for process_name in authserver worldserver; do
        if pgrep -x "$process_name" >/dev/null 2>&1; then
            fail "$process_name appears to be running. Stop the server cleanly, then run this script again. No configuration files were changed."
        else
            status=$?
            if (( status > 1 )); then
                fail "pgrep could not verify whether $process_name is running (exit status $status). No configuration files were changed."
            fi
        fi
    done
}

validate_relative_target() {
    local relative_target="$1"

    [[ -n "$relative_target" ]] || return 1
    [[ "$relative_target" != /* ]] || return 1

    case "$relative_target" in
        modules/*.conf)
            local module_name="${relative_target#modules/}"
            [[ "$module_name" =~ ^[A-Za-z0-9_.+-]+\.conf$ ]] || return 1
            ;;
        *.conf)
            [[ "$relative_target" =~ ^[A-Za-z0-9_.+-]+\.conf$ ]] || return 1
            ;;
        *)
            return 1
            ;;
    esac
}

check_destination_safety() {
    local relative_target="$1"
    local target="$ETC_DIR/$relative_target"

    if [[ -L "$target" ]]; then
        fail "Refusing to restore over a symbolic-link destination: $target"
    fi
    if [[ -e "$target" && ! -f "$target" ]]; then
        fail "Destination exists but is not a regular file: $target"
    fi
    if [[ -f "$target" && ! -w "$target" ]]; then
        fail "Destination is not writable: $target"
    fi

    if [[ "$relative_target" == modules/*.conf ]]; then
        if [[ -L "$ETC_DIR/modules" ]]; then
            fail "Refusing to use a symbolic-link module configuration directory: $ETC_DIR/modules"
        fi
        if [[ -e "$ETC_DIR/modules" && ! -d "$ETC_DIR/modules" ]]; then
            fail "Module configuration path is not a directory: $ETC_DIR/modules"
        fi
    fi
}

# Read and validate one manifest into MANIFEST_STATES and MANIFEST_PATHS.
load_manifest() {
    local snapshot_dir="$1"
    local state relative_target extra saved_file
    MANIFEST_STATES=()
    MANIFEST_PATHS=()
    declare -A seen=()

    [[ -f "$snapshot_dir/SNAPSHOT_COMPLETE" ]] || fail "Snapshot is not marked complete: $snapshot_dir"
    [[ -f "$snapshot_dir/manifest.tsv" && -r "$snapshot_dir/manifest.tsv" ]] || fail "Snapshot manifest is missing or unreadable: $snapshot_dir/manifest.tsv"

    while IFS=$'\t' read -r state relative_target extra || [[ -n "${state:-}${relative_target:-}${extra:-}" ]]; do
        [[ -n "${state:-}" && -n "${relative_target:-}" && -z "${extra:-}" ]] || fail "Malformed line in $snapshot_dir/manifest.tsv"
        validate_relative_target "$relative_target" || fail "Unsafe or unsupported destination path in snapshot manifest: $relative_target"
        [[ -z "${seen[$relative_target]+yes}" ]] || fail "Duplicate destination in snapshot manifest: $relative_target"
        seen[$relative_target]=1

        case "$state" in
            EXISTING)
                saved_file="$snapshot_dir/files/$relative_target"
                [[ -f "$saved_file" && ! -L "$saved_file" && -r "$saved_file" ]] || fail "Saved configuration file is missing or invalid: $saved_file"
                ;;
            NEW)
                ;;
            *)
                fail "Unknown snapshot manifest state '$state' for $relative_target"
                ;;
        esac

        MANIFEST_STATES+=("$state")
        MANIFEST_PATHS+=("$relative_target")
    done < "$snapshot_dir/manifest.tsv"

    (( ${#MANIFEST_PATHS[@]} > 0 )) || fail "Snapshot manifest contains no configuration files: $snapshot_dir/manifest.tsv"
}

check_server_stopped

if [[ ! -d "$ACORE_DIR" || ! -d "$ETC_DIR" || -L "$ETC_DIR" ]]; then
    fail "AzerothCore installation or installed configuration directory not found or unsafe: $ETC_DIR"
fi
if [[ -L "$BACKUP_ROOT" ]]; then
    fail "Refusing to use a symbolic-link backup directory: $BACKUP_ROOT"
fi
if [[ ! -d "$BACKUP_ROOT" ]]; then
    fail "No configuration snapshots directory exists: $BACKUP_ROOT"
fi

shopt -s nullglob
candidates=("$BACKUP_ROOT"/*)
snapshots=()
for candidate in "${candidates[@]}"; do
    if [[ -d "$candidate" && ! -L "$candidate" && -f "$candidate/SNAPSHOT_COMPLETE" && -f "$candidate/manifest.tsv" && -f "$candidate/KIND" ]]; then
        kind="$(<"$candidate/KIND")"
        if [[ "$kind" == overwrite || "$kind" == pre-revert ]]; then
            snapshots+=("$candidate")
        fi
    fi
done

(( ${#snapshots[@]} > 0 )) || fail "No complete overwrite or pre-revert safety snapshots were found in $BACKUP_ROOT"

mapfile -t snapshots < <(printf '%s\n' "${snapshots[@]}" | sort -r)

ui_printf heading '\nAvailable configuration snapshots (newest first):\n'
for i in "${!snapshots[@]}"; do
    kind="$(<"${snapshots[$i]}/KIND")"
    case "$kind" in
        overwrite) label='overwrite snapshot' ;;
        pre-revert) label='pre-revert safety snapshot' ;;
    esac
    printf '  %2d) %-27s %s\n' "$((i + 1))" "$label" "$(basename "${snapshots[$i]}")"
done

ui_printf warning '\nSelect a snapshot to apply. This restores the files to the state recorded in that snapshot.\n'
read -r -p 'Snapshot number (or q to quit): ' selection
if [[ "$selection" == q || "$selection" == Q ]]; then
    ui_printf warning 'Cancelled. No configuration files were changed.\n'
    exit 0
fi
[[ "$selection" =~ ^[0-9]+$ ]] || fail 'Please enter a listed number or q.'
selection_number=$((10#$selection))
(( selection_number >= 1 && selection_number <= ${#snapshots[@]} )) || fail 'Selection is outside the displayed range.'

SELECTED_SNAPSHOT="${snapshots[$((selection_number - 1))]}"
load_manifest "$SELECTED_SNAPSHOT"

ui_printf heading '\nSelected snapshot: %s\n' "$(basename "$SELECTED_SNAPSHOT")"
printf 'Snapshot type:     %s\n' "$(<"$SELECTED_SNAPSHOT/KIND")"
printf 'Files affected:    %s\n\n' "${#MANIFEST_PATHS[@]}"
for i in "${!MANIFEST_PATHS[@]}"; do
    relative_target="${MANIFEST_PATHS[$i]}"
    target="$ETC_DIR/$relative_target"
    check_destination_safety "$relative_target"

    case "${MANIFEST_STATES[$i]}" in
        EXISTING)
            printf '  RESTORE  %s\n' "$relative_target"
            ;;
        NEW)
            if [[ -f "$target" ]]; then
                ui_printf warning '  REMOVE   %s (it did not exist in the selected snapshot)\n' "$relative_target"
            else
                printf '  ENSURE ABSENT  %s\n' "$relative_target"
            fi
            ;;
    esac
done

ui_printf warning '\nA separate safety snapshot of the current affected files will be created before reverting.\n'
printf 'Database contents are not affected. Only the listed configuration files are changed.\n'
read -r -p 'Type REVERT CONFIGS to continue: ' confirmation
[[ "$confirmation" == 'REVERT CONFIGS' ]] || {
    ui_printf warning 'Aborted. No configuration files were changed.\n'
    exit 1
}

# Build a fresh snapshot of the current state of exactly the affected files.
# It uses the same manifest format and can itself be selected in a later revert.
case "$BACKUP_ROOT/" in
    "$ACORE_DIR/"*) fail "Backup directory must be outside the AzerothCore installation: $BACKUP_ROOT" ;;
esac
umask 077
if ! chmod 700 -- "$BACKUP_ROOT"; then
    fail "Could not secure backup directory permissions: $BACKUP_ROOT"
fi
snapshot_stamp="$(date +%F_%H-%M-%S_%N)"
if ! SAFETY_SNAPSHOT="$(mktemp -d "$BACKUP_ROOT/${snapshot_stamp}_pre-revert_XXXXXX")"; then
    fail "Could not create a pre-revert safety snapshot under $BACKUP_ROOT"
fi
if ! chmod 700 -- "$SAFETY_SNAPSHOT"; then
    ui_printf error 'ERROR: Could not secure safety snapshot permissions. Inspect: %s\n' "$SAFETY_SNAPSHOT" >&2
    exit 1
fi
printf 'pre-revert\n' > "$SAFETY_SNAPSHOT/KIND"
printf 'Created: %s\nAzerothCore directory: %s\nSource snapshot: %s\n' \
    "$(date --iso-8601=seconds)" "$ACORE_DIR" "$SELECTED_SNAPSHOT" > "$SAFETY_SNAPSHOT/INFO.txt"
: > "$SAFETY_SNAPSHOT/manifest.tsv"

for relative_target in "${MANIFEST_PATHS[@]}"; do
    target="$ETC_DIR/$relative_target"
    if [[ -L "$target" ]]; then
        ui_printf error 'ERROR: Destination became a symbolic link before the safety snapshot: %s\n' "$target" >&2
        printf 'Incomplete safety snapshot retained at: %s\n' "$SAFETY_SNAPSHOT" >&2
        exit 1
    elif [[ -f "$target" ]]; then
        printf 'EXISTING\t%s\n' "$relative_target" >> "$SAFETY_SNAPSHOT/manifest.tsv"
        snapshot_file="$SAFETY_SNAPSHOT/files/$relative_target"
        if ! mkdir -p -- "$(dirname "$snapshot_file")" || ! cp -a -- "$target" "$snapshot_file"; then
            ui_printf error 'ERROR: Could not snapshot current file %s. No revert copies were started.\n' "$relative_target" >&2
            printf 'Incomplete safety snapshot retained at: %s\n' "$SAFETY_SNAPSHOT" >&2
            exit 1
        fi
    elif [[ ! -e "$target" ]]; then
        printf 'NEW\t%s\n' "$relative_target" >> "$SAFETY_SNAPSHOT/manifest.tsv"
    else
        ui_printf error 'ERROR: Destination is not a regular file: %s\n' "$target" >&2
        printf 'Incomplete safety snapshot retained at: %s\n' "$SAFETY_SNAPSHOT" >&2
        exit 1
    fi
done
if ! touch "$SAFETY_SNAPSHOT/SNAPSHOT_COMPLETE"; then
    ui_printf error 'ERROR: Could not mark the safety snapshot complete. No revert copies were started.\n' >&2
    printf 'Inspect: %s\n' "$SAFETY_SNAPSHOT" >&2
    exit 1
fi
ui_printf success '\nPre-revert safety snapshot created: %s\n' "$SAFETY_SNAPSHOT"

for i in "${!MANIFEST_PATHS[@]}"; do
    relative_target="${MANIFEST_PATHS[$i]}"
    target="$ETC_DIR/$relative_target"

    case "${MANIFEST_STATES[$i]}" in
        EXISTING)
            saved_file="$SELECTED_SNAPSHOT/files/$relative_target"
            if [[ "$relative_target" == modules/*.conf ]]; then
                if ! mkdir -p -- "$ETC_DIR/modules"; then
                    ui_printf error 'ERROR: Could not create module config directory. Safety snapshot: %s\n' "$SAFETY_SNAPSHOT" >&2
                    exit 1
                fi
            fi
            if ! cp -a -- "$saved_file" "$target"; then
                ui_printf error 'ERROR: Could not restore %s. The operation may be partial.\n' "$relative_target" >&2
                printf 'Use the pre-revert safety snapshot to return to the previous state: %s\n' "$SAFETY_SNAPSHOT" >&2
                exit 1
            fi
            if ! cmp -s -- "$saved_file" "$target"; then
                ui_printf error 'ERROR: Verification failed after restoring %s.\n' "$relative_target" >&2
                printf 'Pre-revert safety snapshot: %s\n' "$SAFETY_SNAPSHOT" >&2
                exit 1
            fi
            ui_printf success '  Restored %s\n' "$relative_target"
            ;;
        NEW)
            if [[ -f "$target" ]]; then
                if ! rm -- "$target"; then
                    ui_printf error 'ERROR: Could not remove newly created config %s.\n' "$relative_target" >&2
                    printf 'Pre-revert safety snapshot: %s\n' "$SAFETY_SNAPSHOT" >&2
                    exit 1
                fi
            fi
            if [[ -e "$target" || -L "$target" ]]; then
                ui_printf error 'ERROR: Verification failed; expected %s to be absent.\n' "$relative_target" >&2
                printf 'Pre-revert safety snapshot: %s\n' "$SAFETY_SNAPSHOT" >&2
                exit 1
            fi
            ui_printf success '  Removed/absent %s\n' "$relative_target"
            ;;
    esac
done

ui_printf success '\nConfiguration revert completed and verified.\n'
printf 'Restored snapshot:          %s\n' "$SELECTED_SNAPSHOT"
printf 'Pre-revert safety snapshot: %s\n' "$SAFETY_SNAPSHOT"
printf 'Review the resulting configs before starting authserver or worldserver.\n'
