#!/usr/bin/env bash
# STATUS: LIVE-TESTED — Standard backup and MySQL 8.4.11 integration verified on Debian 13 on 4 November 2026. Recursive config-snapshot permission normalization and the dump-completion check were added afterward; both harnesses passed on Debian on 4 November 2026 afterward; a refreshed live Standard backup is still required before this revision is considered validated.
# Creates a compressed, timestamped backup archive. It never stops server
# processes; authserver and worldserver must already be shut down cleanly.

set -Eeuo pipefail

SCRIPT_NAME="${0##*/}"

fail() {
    ui_printf error 'ERROR: %s\n' "$*" >&2
    exit 1
}

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib/bash/ui.sh" || exit 1
# shellcheck source=/dev/null
source "$SCRIPT_DIR/wow-archive-settings.sh" || fail "Install wow-archive-settings.sh alongside $SCRIPT_NAME."

usage() {
    cat <<USAGE
Usage: $SCRIPT_NAME [--standard|--full]

  --standard  Back up: $WOW_STANDARD_DBS (default)
  --full      Back up: $WOW_FULL_DBS
USAGE
}

BACKUP_TYPE="standard"
case "${1:-}" in
    ""|--standard)
        [[ $# -le 1 ]] || { usage >&2; exit 2; }
        ;;
    --full)
        [[ $# -eq 1 ]] || { usage >&2; exit 2; }
        BACKUP_TYPE="full"
        ;;
    -h|--help)
        usage
        exit 0
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac

if [[ -z ${ACORE_DIR:-} ]]; then
    ui_printf error 'Set ACORE_DIR to the AzerothCore installation directory.\n' >&2
    exit 2
fi

[[ -n "${HOME:-}" ]] || fail 'HOME is not set; cannot determine the backup location.'

ETC_DIR="$ACORE_DIR/env/dist/etc"
BACKUP_ROOT="${WOW_BACKUP_DIR:-$HOME/wow-backups}"

names=$(archive_databases "$BACKUP_TYPE") || exit 1
mapfile -t DATABASES <<< "$names"

# Keep the prerequisites explicit. In particular, never fall back to a tool
# that might silently produce a different or incomplete archive format.
for required_command in pgrep mysql mysqldump gzip sha256sum cp diff find sort xargs mktemp realpath date df du git hostname mkdir chmod mv rm grep head awk tail; do
    command -v "$required_command" >/dev/null 2>&1 || fail "Required command not found: $required_command"
done

[[ -d "$ACORE_DIR" ]] || fail "AzerothCore source/install directory not found: $ACORE_DIR"
[[ -d "$ETC_DIR" && ! -L "$ETC_DIR" ]] || fail "Live configuration directory is missing or is a symbolic link: $ETC_DIR"

# A configuration snapshot must be complete. Refuse symbolic links and special
# files rather than accidentally storing a pointer to data outside the archive.
UNSAFE_LINK="$(find "$ETC_DIR" -type l -print -quit)"
[[ -z "$UNSAFE_LINK" ]] || fail "A symbolic link exists under $ETC_DIR ($UNSAFE_LINK). Review it before backing up; no archive was created."
UNSAFE_ENTRY="$(find "$ETC_DIR" ! -type d ! -type f -print -quit)"
[[ -z "$UNSAFE_ENTRY" ]] || fail "A non-regular, non-directory entry exists under $ETC_DIR ($UNSAFE_ENTRY). Review it before backing up; no archive was created."

# Refuse to run while either server process is alive. This is a guard, not a
# shutdown routine: killing tmux sessions can interrupt a server uncleanly.
check_server_stopped() {
    local process_name status
    for process_name in authserver worldserver; do
        if pgrep -x "$process_name" >/dev/null 2>&1; then
            fail "$process_name is still running. Shut it down cleanly, verify that it has exited, then retry. No backup was started."
        else
            status=$?
            (( status == 1 )) || fail "Could not reliably check for $process_name (pgrep exit status $status). No backup was started."
        fi
    done
}
check_server_stopped

# Check that the requested databases exist and that local root authentication
# works before creating an archive directory.
for database in "${DATABASES[@]}"; do
    found_database="$(mysql -u root --batch --skip-column-names --execute="SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE BINARY SCHEMA_NAME='${database}';")" \
        || fail "Could not query MySQL as root while checking $database. No backup was started."
    [[ "$found_database" == "$database" ]] || fail "Required database does not exist: $database. No backup was started."
done

umask 077
if [[ -L "$BACKUP_ROOT" ]]; then
    fail "Backup root is a symbolic link; refusing to use it: $BACKUP_ROOT"
fi
mkdir -p -- "$BACKUP_ROOT" || fail "Could not create backup root: $BACKUP_ROOT"

ACORE_DIR_REAL="$(realpath -e -- "$ACORE_DIR")" || fail "Could not resolve AzerothCore path: $ACORE_DIR"
BACKUP_ROOT_REAL="$(realpath -e -- "$BACKUP_ROOT")" || fail "Could not resolve backup path: $BACKUP_ROOT"
HOME_REAL="$(realpath -e -- "$HOME")" || fail "Could not resolve home directory: $HOME"
[[ "$BACKUP_ROOT_REAL" != / ]] || fail 'Backup root cannot be the filesystem root (/). Choose a dedicated directory.'
[[ "$BACKUP_ROOT_REAL" != "$HOME_REAL" ]] || fail 'Backup root cannot be the home directory itself. Use a dedicated subdirectory such as ~/wow-backups.'
case "$BACKUP_ROOT_REAL/" in
    "$ACORE_DIR_REAL/"*) fail "Backup directory must be outside the AzerothCore installation: $BACKUP_ROOT_REAL" ;;
esac
case "$ACORE_DIR_REAL/" in
    "$BACKUP_ROOT_REAL/"*) fail "Backup directory cannot contain the AzerothCore installation: $BACKUP_ROOT_REAL" ;;
esac
chmod 700 -- "$BACKUP_ROOT_REAL" || fail "Could not set private permissions on backup root: $BACKUP_ROOT_REAL"
[[ -w "$BACKUP_ROOT_REAL" ]] || fail "Backup root is not writable: $BACKUP_ROOT_REAL"

printf '\n============================================================\n'
ui_printf heading 'AZEROTHCORE DATABASE BACKUP — %s\n' "${BACKUP_TYPE^^}"
printf '============================================================\n'
printf 'Installation: %s\n' "$ACORE_DIR_REAL"
printf 'Archive root: %s\n' "$BACKUP_ROOT_REAL"
printf 'Databases:    %s\n' "${DATABASES[*]}"
printf 'Config source: %s\n\n' "$ETC_DIR"
printf 'Filesystem space before backup:\n'
df -h -- "$BACKUP_ROOT_REAL" | tail -n 1
printf '\nThe server processes are stopped. The backup will not start or stop them.\n'
printf 'Each database export uses a global read lock while mysqldump runs; the lock is released between database exports.\n'
ui_printf warning 'Do not run HeidiSQL edits or other manual SQL writes until the whole backup has finished.\n'
printf 'No existing backup will be deleted.\n\n'

TIMESTAMP="$(date +%Y-%m-%d_%H-%M-%S)"
STAGING_DIR=""
FINAL_DIR=""

cleanup() {
    local exit_status=$?
    if [[ -n "$STAGING_DIR" && -d "$STAGING_DIR" ]]; then
        case "$STAGING_DIR" in
            "$BACKUP_ROOT_REAL"/.staging_*)
                printf 'Removing incomplete staging directory: %s\n' "$STAGING_DIR" >&2
                rm -rf -- "$STAGING_DIR" || ui_printf warning 'WARNING: Could not remove incomplete staging directory: %s\n' "$STAGING_DIR" >&2
                ;;
            *)
                ui_printf warning 'WARNING: Refusing automatic cleanup of unexpected path: %s\n' "$STAGING_DIR" >&2
                ;;
        esac
    fi
    return "$exit_status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

STAGING_DIR="$(mktemp -d "$BACKUP_ROOT_REAL/.staging_${TIMESTAMP}_${BACKUP_TYPE}_XXXXXX")" \
    || fail 'Could not create a unique staging directory.'
chmod 700 -- "$STAGING_DIR" || fail "Could not secure staging directory: $STAGING_DIR"
STAGING_TOKEN="${STAGING_DIR##*_}"
FINAL_DIR="$BACKUP_ROOT_REAL/${TIMESTAMP}_${BACKUP_TYPE}_${STAGING_TOKEN}"

mkdir -m 700 -- "$STAGING_DIR/config" || fail 'Could not create configuration snapshot directory.'

ui_printf heading 'Copying live configuration files...\n'
cp -a -- "$ETC_DIR/." "$STAGING_DIR/config/" || fail 'Configuration copy failed; no completed archive will be created.'

# cp -a preserves source modes. A recovery snapshot may contain secrets, so
# normalize the entire copied tree rather than trusting the source permissions:
# every regular file becomes owner-only (600), every directory owner-only (700).
find "$STAGING_DIR/config" -type f -exec chmod 600 -- {} + \
    || fail 'Could not secure configuration snapshot files.'
find "$STAGING_DIR/config" -depth -type d -exec chmod 700 -- {} + \
    || fail 'Could not secure configuration snapshot directories.'

diff -qr -- "$ETC_DIR" "$STAGING_DIR/config" >/dev/null \
    || fail 'Configuration snapshot verification failed; no completed archive will be created.'
ui_printf success '  Configuration snapshot copied, secured and verified.\n\n'

# Record enough provenance to identify which server/module sources were paired
# with this database snapshot. A missing Git checkout is recorded, not fatal.
git_revision() {
    local label="$1"
    local directory="$2"
    local owner commit dirty changes top_level resolved_directory

    resolved_directory="$(realpath -e -- "$directory" 2>/dev/null || true)"
    local -a git_cmd=(git)
    # Git may consult checkout-local configuration. Inspect another user's
    # checkout as its owner, without changing root's Git trust settings.
    if (( EUID == 0 )) && [[ -d $directory && ! -O $directory ]]; then
        owner=$(stat -c %U -- "$resolved_directory")
        git_cmd=(setpriv --reuid "$owner" --regid "$(id -g "$owner")" --init-groups --reset-env git)
    fi
    top_level=$("${git_cmd[@]}" -C "$directory" rev-parse --show-toplevel 2>/dev/null) || top_level=
    if [[ -n $resolved_directory && $top_level == "$resolved_directory" ]] &&
        commit=$("${git_cmd[@]}" -C "$directory" rev-parse --verify HEAD 2>/dev/null); then
        if changes=$("${git_cmd[@]}" -C "$directory" status --porcelain 2>/dev/null); then
            dirty=no
            [[ -z $changes ]] || dirty=yes
        else
            dirty=unknown
        fi
        printf 'source.%s.commit=%s\nsource.%s.dirty=%s\n' "$label" "$commit" "$label" "$dirty"
    else
        printf 'source.%s.commit=unavailable\nsource.%s.dirty=unknown\n' "$label" "$label"
    fi
}

{
    printf 'format_version=1\n'
    printf 'backup_type=%s\n' "$BACKUP_TYPE"
    printf 'created_local=%s\n' "$(date --iso-8601=seconds)"
    printf 'hostname=%s\n' "$(hostname)"
    printf 'acore_installation=%s\n' "$ACORE_DIR_REAL"
    printf 'config_source=%s\n' "$ETC_DIR"
    printf 'mysql_client_version=%s\n' "$(mysql --version 2>&1)"
    printf 'mysqldump_version=%s\n' "$(mysqldump --version 2>&1)"
    printf 'gzip_version=%s\n' "$(gzip --version | head -n 1)"
    for database in "${DATABASES[@]}"; do
        printf 'database=%s\n' "$database"
    done
    source_dir=${ACORE_SOURCE_DIR:-$ACORE_DIR_REAL/src}
    if [[ -z ${ACORE_SOURCE_DIR:-} && ! -e $source_dir/.git && -e $ACORE_DIR_REAL/.git ]]; then
        source_dir=$ACORE_DIR_REAL
    fi
    git_revision azerothcore "$source_dir"
    if [[ -d "$source_dir/modules" ]]; then
        shopt -s nullglob
        for module_directory in "$source_dir"/modules/*; do
            [[ -d "$module_directory" ]] || continue
            module_name="${module_directory##*/}"
            git_revision "module_${module_name}" "$module_directory"
        done
        shopt -u nullglob
    fi
} > "$STAGING_DIR/manifest.txt" || fail 'Could not write backup manifest.'
chmod 600 -- "$STAGING_DIR/manifest.txt"

ui_printf heading 'Exporting databases...\n'
for database in "${DATABASES[@]}"; do
    check_server_stopped
    dump_file="$STAGING_DIR/${database}.sql.gz"
    printf '  %-20s ' "$database"
    # --lock-all-tables takes a global read lock for the duration of the dump.
    # This covers both InnoDB and MyISAM tables. With the game processes stopped,
    # it prevents concurrent SQL writes from producing a mixed-state export.
    if ! mysqldump -u root \
        --lock-all-tables \
        --quick \
        --routines \
        --events \
        --triggers \
        --hex-blob \
        --comments \
        --dump-date \
        --default-character-set=utf8mb4 \
        --databases "$database" | gzip -6 > "$dump_file"; then
        ui_printf error 'FAILED\n' >&2
        fail "Database export failed for $database. No completed archive will be created."
    fi
    [[ -s "$dump_file" ]] || fail "Database dump is empty: $database"
    gzip -t -- "$dump_file" || fail "Compressed dump integrity check failed: $database"
    # mysqldump writes "-- Dump completed on <date>" as the very last line of a
    # finished dump (--comments and --dump-date above guarantee it). If that line
    # is missing, the dump was cut short, even though gzip accepts the file.
    dump_last_line="$(gzip -dc -- "$dump_file" | tail -n 1)" \
        || fail "Could not read the end of the dump: $database"
    [[ "$dump_last_line" == '-- Dump completed on '* ]] \
        || fail "The dump for $database does not end with mysqldump's completion line, so it may be cut short. No completed archive will be created."
    chmod 600 -- "$dump_file" || fail "Could not secure database dump: $database"
    check_server_stopped
    ui_printf success 'dumped and gzip-verified\n'
done

check_server_stopped
ui_printf heading '\nGenerating SHA-256 checksums...\n'
(
    cd -- "$STAGING_DIR"
    find . -type f ! -name 'checksums.sha256' ! -name 'COMPLETE' -print0 \
        | sort -z \
        | xargs -0 sha256sum > checksums.sha256
    sha256sum --check --quiet checksums.sha256
) || fail 'Checksum generation or verification failed; no completed archive will be created.'
chmod 600 -- "$STAGING_DIR/checksums.sha256" || fail 'Could not secure checksum file.'
ui_printf success '  All stored files passed SHA-256 verification.\n'

# COMPLETE is deliberately the final file created inside staging. The directory
# becomes visible as a normal archive only after a same-filesystem rename.
printf 'backup_complete=true\n' > "$STAGING_DIR/COMPLETE" || fail 'Could not write completion marker.'
chmod 600 -- "$STAGING_DIR/COMPLETE"
[[ ! -e "$FINAL_DIR" ]] || fail "Final archive path already exists: $FINAL_DIR"
mv -T -- "$STAGING_DIR" "$FINAL_DIR" || fail 'Could not publish completed backup archive.'
STAGING_DIR=""

ui_printf success '\n<%s> backup completed successfully.\n' "${BACKUP_TYPE^^}"
printf 'Archive: %s\n' "$FINAL_DIR"
printf 'Size:    %s\n' "$(du -sh -- "$FINAL_DIR" | awk '{print $1}')"
printf 'Contents: %s database dump(s), configuration snapshot, manifest and checksums.\n' "${#DATABASES[@]}"
printf 'No existing archives were removed.\n'
printf '\nFilesystem space after backup:\n'
df -h -- "$BACKUP_ROOT_REAL" | tail -n 1
# Stable, machine-readable last line. The restore script reads the archive path here.
printf 'ARCHIVE_PATH=%s\n' "$FINAL_DIR"
