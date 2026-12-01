#!/usr/bin/env bash
# STATUS: REVIEWED DRAFT — Bash syntax-checked and isolated functional tests passed on 2026-11-04. Not yet tested on the project's Debian server.
# This is a destructive configuration reset. It snapshots every target before
# the first copy and records whether each destination existed beforehand.

set -euo pipefail

# shellcheck source=/dev/null
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/bash/ui.sh" || exit 1

if [[ -z ${ACORE_DIR:-} ]]; then
    ui_printf error 'Set ACORE_DIR to the AzerothCore installation directory.\n' >&2
    exit 2
fi

if [[ -z "${HOME:-}" ]]; then
    ui_printf error 'ERROR: HOME is not set; cannot determine the backup location.\n' >&2
    exit 1
fi

ETC_DIR="$ACORE_DIR/env/dist/etc"
ACORE_SOURCE_DIR="${ACORE_SOURCE_DIR:-$ACORE_DIR/src}"
MODULE_SOURCE_DIR="$ACORE_SOURCE_DIR/modules"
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

if [[ ! -d "$ACORE_DIR" || ! -d "$ETC_DIR" ]]; then
    fail "AzerothCore installation or installed configuration directory not found: $ETC_DIR"
fi
if [[ -L "$ETC_DIR" ]]; then
    fail "Refusing to operate because the installed configuration directory is a symbolic link: $ETC_DIR"
fi

check_server_stopped

# Collect all source templates and their installed destinations before asking
# for confirmation. This makes the preview complete and catches filename clashes.
shopt -s nullglob
main_templates=("$ETC_DIR"/*.conf.dist)
module_templates=("$MODULE_SOURCE_DIR"/*/conf/*.conf.dist)

sources=()
relative_targets=()
declare -A seen_targets=()

add_target() {
    local source_file="$1"
    local relative_target="$2"

    [[ -f "$source_file" && -r "$source_file" ]] || fail "Template is missing, not a regular file, or unreadable: $source_file"
    [[ ! -L "$source_file" ]] || fail "Refusing to use a symbolic-link template: $source_file"
    [[ "$relative_target" =~ ^(modules/)?[A-Za-z0-9_.+-]+\.conf$ ]] || fail "Template filename contains unsupported characters: $relative_target"

    if [[ -n "${seen_targets[$relative_target]+yes}" ]]; then
        fail "More than one template maps to the same installed configuration: $relative_target"
    fi
    seen_targets[$relative_target]=1

    local target="$ETC_DIR/$relative_target"
    if [[ -L "$target" ]]; then
        fail "Refusing to overwrite a symbolic-link destination: $target"
    fi
    if [[ -e "$target" && ! -f "$target" ]]; then
        fail "Destination exists but is not a regular file: $target"
    fi
    if [[ -f "$target" && ( ! -r "$target" || ! -w "$target" ) ]]; then
        fail "Existing configuration is not both readable and writable: $target"
    fi

    sources+=("$source_file")
    relative_targets+=("$relative_target")
}

for source_file in "${main_templates[@]}"; do
    add_target "$source_file" "$(basename "${source_file%.dist}")"
done
for source_file in "${module_templates[@]}"; do
    add_target "$source_file" "modules/$(basename "${source_file%.dist}")"
done

(( ${#sources[@]} > 0 )) || fail "No .conf.dist templates were found in the main or module source directories."

if [[ -e "$ETC_DIR/modules" && ( ! -d "$ETC_DIR/modules" || -L "$ETC_DIR/modules" ) ]]; then
    fail "The installed module configuration path is not a normal directory: $ETC_DIR/modules"
fi

printf '\n============================================================\n'
ui_printf danger 'CONFIGURATION HARD OVERWRITE — DESTRUCTIVE OPERATION\n'
printf '============================================================\n'
printf 'Installation: %s\n' "$ACORE_DIR"
printf 'Targets:      %s configuration file(s)\n\n' "${#sources[@]}"
for i in "${!sources[@]}"; do
    target="$ETC_DIR/${relative_targets[$i]}"
    if [[ -f "$target" ]]; then
        ui_printf warning '  REPLACE  %s\n' "${relative_targets[$i]}"
    else
        printf '  CREATE   %s\n' "${relative_targets[$i]}"
    fi
done
printf '\nExisting config contents will be saved in a private snapshot first.\n'
printf 'New config files will be recorded so the revert script can remove them.\n'
printf 'Backup location: %s\n\n' "$BACKUP_ROOT"
ui_printf warning 'This resets the listed live configs to their current template contents.\n'
ui_printf warning 'All custom values in those files will be replaced.\n'

read -r -p 'Type OVERWRITE CONFIGS to continue: ' confirmation
[[ "$confirmation" == 'OVERWRITE CONFIGS' ]] || {
    ui_printf warning 'Aborted. No configuration files were changed.\n'
    exit 1
}

# Keep snapshots outside the installation and private because configuration
# files may contain database credentials.
case "$BACKUP_ROOT/" in
    "$ACORE_DIR/"*) fail "Backup directory must be outside the AzerothCore installation: $BACKUP_ROOT" ;;
esac
if [[ -L "$BACKUP_ROOT" ]]; then
    fail "Refusing to use a symbolic-link backup directory: $BACKUP_ROOT"
fi
umask 077
if ! mkdir -p -- "$BACKUP_ROOT"; then
    fail "Could not create backup directory: $BACKUP_ROOT"
fi
if ! chmod 700 -- "$BACKUP_ROOT"; then
    fail "Could not secure backup directory permissions: $BACKUP_ROOT"
fi

snapshot_stamp="$(date +%F_%H-%M-%S_%N)"
if ! SNAPSHOT_DIR="$(mktemp -d "$BACKUP_ROOT/${snapshot_stamp}_overwrite_XXXXXX")"; then
    fail "Could not create a unique snapshot directory under $BACKUP_ROOT"
fi
if ! chmod 700 -- "$SNAPSHOT_DIR"; then
    ui_printf error 'ERROR: Could not secure snapshot permissions. Inspect the incomplete directory: %s\n' "$SNAPSHOT_DIR" >&2
    exit 1
fi

printf 'overwrite\n' > "$SNAPSHOT_DIR/KIND"
printf 'Created: %s\nAzerothCore directory: %s\n' "$(date --iso-8601=seconds)" "$ACORE_DIR" > "$SNAPSHOT_DIR/INFO.txt"
: > "$SNAPSHOT_DIR/manifest.tsv"

ui_printf heading '\nCreating configuration snapshot...\n'
for relative_target in "${relative_targets[@]}"; do
    target="$ETC_DIR/$relative_target"
    if [[ -L "$target" ]]; then
        ui_printf error 'ERROR: Destination became a symbolic link during preparation: %s\n' "$target" >&2
        printf 'Incomplete snapshot retained at: %s\n' "$SNAPSHOT_DIR" >&2
        exit 1
    elif [[ -f "$target" ]]; then
        printf 'EXISTING\t%s\n' "$relative_target" >> "$SNAPSHOT_DIR/manifest.tsv"
        snapshot_file="$SNAPSHOT_DIR/files/$relative_target"
        if ! mkdir -p -- "$(dirname "$snapshot_file")" || ! cp -a -- "$target" "$snapshot_file"; then
            ui_printf error 'ERROR: Could not snapshot %s. No overwrite copies were started.\n' "$relative_target" >&2
            printf 'Incomplete snapshot retained at: %s\n' "$SNAPSHOT_DIR" >&2
            exit 1
        fi
    elif [[ ! -e "$target" ]]; then
        printf 'NEW\t%s\n' "$relative_target" >> "$SNAPSHOT_DIR/manifest.tsv"
    else
        ui_printf error 'ERROR: Destination is not a regular file: %s\n' "$target" >&2
        printf 'Incomplete snapshot retained at: %s\n' "$SNAPSHOT_DIR" >&2
        exit 1
    fi
done

if ! touch "$SNAPSHOT_DIR/SNAPSHOT_COMPLETE"; then
    ui_printf error 'ERROR: Could not mark the snapshot complete. No overwrite copies were started.\n' >&2
    printf 'Inspect the snapshot at: %s\n' "$SNAPSHOT_DIR" >&2
    exit 1
fi
ui_printf success 'Complete snapshot created: %s\n' "$SNAPSHOT_DIR"

# The snapshot is now complete. Any failure below leaves it available to the
# companion revert script; no attempt is made to hide a partial overwrite.
if (( ${#module_templates[@]} > 0 )) && [[ ! -d "$ETC_DIR/modules" ]]; then
    if ! mkdir -p -- "$ETC_DIR/modules"; then
        ui_printf error 'ERROR: Could not create the installed module config directory.\n' >&2
        printf 'No template copies were completed. Snapshot: %s\n' "$SNAPSHOT_DIR" >&2
        exit 1
    fi
fi

ui_printf heading '\nApplying templates...\n'
for i in "${!sources[@]}"; do
    source_file="${sources[$i]}"
    relative_target="${relative_targets[$i]}"
    target="$ETC_DIR/$relative_target"

    if ! cp -- "$source_file" "$target"; then
        ui_printf error 'ERROR: Copy failed for %s. The operation may be partial.\n' "$relative_target" >&2
        printf 'Use wow-config-revert with this snapshot to restore the previous state:\n  %s\n' "$SNAPSHOT_DIR" >&2
        exit 1
    fi
    if ! cmp -s -- "$source_file" "$target"; then
        ui_printf error 'ERROR: Verification failed for %s.\n' "$relative_target" >&2
        printf 'Use wow-config-revert with this snapshot to restore the previous state:\n  %s\n' "$SNAPSHOT_DIR" >&2
        exit 1
    fi
    ui_printf success '  Updated %s\n' "$relative_target"
done

if ! touch "$SNAPSHOT_DIR/OVERWRITE_COMPLETE"; then
    ui_printf warning 'WARNING: All files were copied and verified, but the completion marker could not be written.\n' >&2
    printf 'The safety snapshot remains valid for reverting: %s\n' "$SNAPSHOT_DIR" >&2
    exit 1
fi

ui_printf success '\nOverwrite completed and verified.\n'
printf 'Safety snapshot: %s\n' "$SNAPSHOT_DIR"
printf 'Review the resulting configs before starting authserver or worldserver.\n'
