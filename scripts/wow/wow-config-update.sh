#!/usr/bin/env bash
# STATUS: REVIEWED DRAFT — checked against upstream Config Merger source, Bash syntax-checked, mock-tested, and live-tested on the current Debian server on 2026-11-04. The snapshot was created and all main and installed module configs were processed; no new options were found.
# Uses AzerothCore's own Python Config Merger. It does not implement the merge itself.
# The merger remains interactive: review each proposed option before accepting it.
# A private pre-run snapshot is made before the merger starts, in addition to the
# per-file .bak copies created by AzerothCore's Python tool.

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

ACORE_SOURCE_DIR="${ACORE_SOURCE_DIR:-$ACORE_DIR/src}"
MERGER="$ACORE_SOURCE_DIR/apps/config-merger/python/config_merger.py"
ETC_DIR="$ACORE_DIR/env/dist/etc"
MODULES_DIR="$ETC_DIR/modules"

# Check the required command and source files before modifying any configuration.
if ! command -v python3 >/dev/null 2>&1; then
    ui_printf error 'ERROR: python3 was not found. Install Python 3 or correct your PATH.\n' >&2
    exit 1
fi

if [[ ! -f "$MERGER" || ! -r "$MERGER" ]]; then
    ui_printf error 'ERROR: AzerothCore Python Config Merger was not found or is not readable:\n  %s\n' "$MERGER" >&2
    printf 'Check the AzerothCore source checkout and update it if necessary.\n' >&2
    exit 1
fi

if [[ ! -d "$ETC_DIR" ]]; then
    ui_printf error 'ERROR: installed configuration directory does not exist:\n  %s\n' "$ETC_DIR" >&2
    exit 1
fi

if [[ ! -d "$MODULES_DIR" ]]; then
    ui_printf error 'ERROR: installed module configuration directory does not exist:\n  %s\n' "$MODULES_DIR" >&2
    exit 1
fi

# The merger creates timestamped .bak files beside the live configuration files.
# Check both the main config files and their templates before invoking it.
for config_name in authserver worldserver; do
    dist_file="$ETC_DIR/$config_name.conf.dist"
    live_file="$ETC_DIR/$config_name.conf"

    if [[ ! -f "$dist_file" || ! -r "$dist_file" ]]; then
        ui_printf error 'ERROR: missing or unreadable distribution template:\n  %s\n' "$dist_file" >&2
        exit 1
    fi

    if [[ ! -f "$live_file" || ! -r "$live_file" ]]; then
        ui_printf error 'ERROR: missing or unreadable live configuration:\n  %s\n' "$live_file" >&2
        exit 1
    fi

    if [[ ! -w "$live_file" ]]; then
        ui_printf error 'ERROR: live configuration is not writable:\n  %s\n' "$live_file" >&2
        exit 1
    fi
done

if [[ ! -w "$ETC_DIR" ]]; then
    ui_printf error 'ERROR: configuration directory is not writable; the merger cannot create its backup files:\n  %s\n' "$ETC_DIR" >&2
    exit 1
fi

# Check module templates and report templates that have no matching live .conf.
# AzerothCore's merger skips those missing live files rather than creating them.
shopt -s nullglob
module_dist_files=("$MODULES_DIR"/*.conf.dist)

if (( ${#module_dist_files[@]} > 0 )); then
    if [[ ! -w "$MODULES_DIR" ]]; then
        ui_printf error 'ERROR: module configuration directory is not writable; the merger cannot create its backup files:\n  %s\n' "$MODULES_DIR" >&2
        exit 1
    fi

    for dist_file in "${module_dist_files[@]}"; do
        live_file="${dist_file%.dist}"

        if [[ ! -r "$dist_file" ]]; then
            ui_printf error 'ERROR: module distribution template is not readable:\n  %s\n' "$dist_file" >&2
            exit 1
        fi

        if [[ ! -f "$live_file" ]]; then
            ui_printf warning 'WARNING: no matching live module config; AzerothCore Config Merger will skip it:\n  %s\n' "$live_file" >&2
            continue
        fi

        if [[ ! -r "$live_file" || ! -w "$live_file" ]]; then
            ui_printf error 'ERROR: module config exists but is not readable and writable:\n  %s\n' "$live_file" >&2
            exit 1
        fi
    done
else
    ui_printf warning 'WARNING: no module .conf.dist templates were found in %s.\n' "$MODULES_DIR" >&2
fi

# Preserve the complete installed configuration directory before the merger runs.
# Config files can contain database credentials, so keep this snapshot private and
# outside the Git repository. A failed copy stops the script before any merge begins.
BACKUP_ROOT="$HOME/wow-config-update-backups"
umask 077

if ! mkdir -p -- "$BACKUP_ROOT" || ! chmod 700 "$BACKUP_ROOT"; then
    ui_printf error 'ERROR: could not create or secure the private configuration snapshot directory:\n  %s\n' "$BACKUP_ROOT" >&2
    exit 1
fi

snapshot_stamp="$(date +%F_%H-%M-%S)"
if ! SNAPSHOT_DIR="$(mktemp -d "$BACKUP_ROOT/${snapshot_stamp}_XXXXXX")"; then
    ui_printf error 'ERROR: could not create a unique configuration snapshot directory under %s.\n' "$BACKUP_ROOT" >&2
    exit 1
fi

if ! cp -a "$ETC_DIR/." "$SNAPSHOT_DIR/"; then
    ui_printf error 'ERROR: configuration snapshot copy failed. No Config Merger changes were started.\n' >&2
    printf 'The incomplete snapshot was left for inspection at: %s\n' "$SNAPSHOT_DIR" >&2
    exit 1
fi

if ! touch "$SNAPSHOT_DIR/COMPLETE"; then
    ui_printf error 'ERROR: could not mark the configuration snapshot complete. No Config Merger changes were started.\n' >&2
    exit 1
fi

ui_printf success 'Configuration safety snapshot created: %s\n' "$SNAPSHOT_DIR"

run_merger() {
    local target="$1"
    local description="$2"
    local status

    ui_printf heading '\n=== Merging %s ===\n' "$description"

    if python3 "$MERGER" "$ETC_DIR" "$target"; then
        ui_printf success 'Finished processing %s.\n' "$description"
    else
        status=$?
        ui_printf error 'ERROR: Config Merger failed while processing %s (exit status %s). Stopping; later stages were not run.\n' \
            "$description" "$status" >&2
        return "$status"
    fi
}

# "both" is an AzerothCore-supported target: authserver first, then worldserver.
run_merger "both" "Authserver and Worldserver configurations"

if (( ${#module_dist_files[@]} > 0 )); then
    run_merger "modules" "module configurations"
else
    printf '\nNo module templates to process; skipping the module merge.\n'
fi

ui_printf success '\nConfig Merger commands completed. Review the output above and inspect any updated .conf files and timestamped .bak files.\n'
