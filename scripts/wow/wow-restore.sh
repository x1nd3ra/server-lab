#!/usr/bin/env bash
# STATUS: TESTED, with limits. Mock suite (scripts/wow/tests/test-restore.sh), real MySQL on a
# throwaway instance (stage 9 of tests/test-backup-mysql.sh) and live drills on Debian, 5 November 2026.
#
# Restores AzerothCore databases from an archive made by wow-backup.sh.
#
#   wow-restore           interactive restore
#   wow-restore --check   verify archives only; changes nothing
#
# Safety design:
#   * refuses to run while authserver or worldserver is running (never stops them)
#   * fully verifies the chosen archive before offering to use it
#   * shows exactly what will be deleted and requires a typed phrase
#   * makes a verified safety backup of the current databases FIRST; if that
#     fails, nothing is changed
#   * replaces a database by dropping it and importing its dump (a plain import
#     would leave extra tables, routines and events behind)
#   * never touches configuration files

set -Eeuo pipefail
umask 077
export LC_ALL=C

CMD_NAME="wow-restore"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_SCRIPT="$SCRIPT_DIR/wow-backup.sh"

# ---------------------------------------------------------------- colours ---
# Colour only helps; every message also says what it means in words. Colours
# are off when output is not a terminal, when NO_COLOR is set, or TERM=dumb.
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != dumb ]]; then
    RST=$'\e[0m'; WHT=$'\e[1;97m'; RED=$'\e[1;91m'; YEL=$'\e[93m'; YELB=$'\e[1;93m'
    GRN=$'\e[92m'; GRNB=$'\e[1;92m'; CYN=$'\e[1;96m'; DIM=$'\e[90m'; BAR=$'\e[1;97;41m'
else
    RST=''; WHT=''; RED=''; YEL=''; YELB=''; GRN=''; GRNB=''; CYN=''; DIM=''; BAR=''
fi

# Printing must never abort the script (for example if the terminal went away).
out() { printf '%s\n' "$*" || true; }
blank() { out ''; }
err() { printf '%s\n' "${RED}ERROR: $*${RST}" >&2 || true; }
banner() {   # white-on-red bar, padded to a fixed width
    local text="$1" pad
    pad=$((66 - ${#text}))
    if (( pad < 0 )); then pad=0; fi
    printf '%s %s%*s%s\n' "$BAR" "$text" "$pad" '' "$RST" || true
}
die() { err "$*"; exit 1; }
die_unchanged() {
    err "$*"
    out "${GRNB}NOTHING was changed. Your databases are exactly as they were.${RST}"
    exit 1
}

usage() {
    cat <<USAGE
Usage: $CMD_NAME [--check]

  (no option)  Restore databases from a backup archive (interactive).
  --check      Verify the integrity of backup archives. Changes nothing and
               does not need the game servers to be stopped.

Exit status: 0 done / all archives OK, 1 error or a check failed,
             2 wrong usage, 3 cancelled by you (nothing was changed).
USAGE
}

# shellcheck source=/dev/null
source "$SCRIPT_DIR/wow-archive-settings.sh" || die "Install wow-archive-settings.sh alongside $CMD_NAME."
# Pin both lists for the child process that creates the safety backup.
export WOW_STANDARD_DBS WOW_FULL_DBS

MODE=restore
case "${1:-}" in
    "") ;;
    --check) MODE=check ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { usage >&2; exit 2; }

# ----------------------------------------------------------- prerequisites ---
required=(gzip sha256sum find sort date df du awk sed head tail grep wc tr realpath mktemp hostname numfmt)
if [[ "$MODE" == restore ]]; then
    if [[ -z ${ACORE_DIR:-} ]]; then
        printf 'Set ACORE_DIR to the AzerothCore installation directory.\n' >&2
        exit 2
    fi
    required+=(pgrep mysql bash)
fi
for command_name in "${required[@]}"; do
    command -v "$command_name" >/dev/null 2>&1 || die "Required command not found: $command_name"
done
[[ -n "${HOME:-}" ]] || die 'HOME is not set; cannot find the backup directory.'
if [[ "$MODE" == restore ]]; then
    [[ -r "$BACKUP_SCRIPT" ]] || die "The backup script is missing (it makes the safety backup): $BACKUP_SCRIPT"
fi

BACKUP_ROOT="${WOW_BACKUP_DIR:-$HOME/wow-backups}"
[[ -d "$BACKUP_ROOT" ]] || die "Backup directory not found: $BACKUP_ROOT"
[[ ! -L "$BACKUP_ROOT" ]] || die "Backup directory is a symbolic link; refusing to use it: $BACKUP_ROOT"
BACKUP_ROOT_REAL="$(realpath -e -- "$BACKUP_ROOT")" || die "Could not resolve the backup directory: $BACKUP_ROOT"

# ----------------------------------------------------------------- state ---
PHASE=start            # start | safety | replacing | done
SAFETY_PATH=""
CURRENT_DB=""
LOG_FILE=""
MISSING_DBS=()      # target databases that do not exist right now
CREATED_EMPTY=()    # empty databases created by this run for the safety backup

remove_empty_databases() {   # undo our own empty databases if the safety backup could not be made
    local db
    for db in "${CREATED_EMPTY[@]}"; do
        mysql -u root --execute="DROP DATABASE IF EXISTS \`${db}\`;" </dev/null >/dev/null 2>&1 || true
    done
    CREATED_EMPTY=()
}

# shellcheck disable=SC2317,SC2329  # Invoked by the EXIT trap.
cleanup() {
    local status=$?
    if [[ -n "$LOG_FILE" && -f "$LOG_FILE" ]]; then rm -f -- "$LOG_FILE"; fi
    return "$status"
}
trap cleanup EXIT

show_danger() {   # shown when the replacement stopped half-way
    blank
    banner "!! ${1} DO NOT START THE SERVER !!"
    if [[ -n "$SAFETY_PATH" ]]; then
        out "Your data from before the restore is in the safety backup:"
        out "  ${WHT}${SAFETY_PATH}${RST}"
        out "To go back: run ${WHT}${CMD_NAME}${RST} and choose the backup at the path above."
    fi
}

# shellcheck disable=SC2317,SC2329  # Invoked by the INT and TERM traps.
on_interrupt() {
    local signal_name="$1" code=130
    trap - INT TERM
    if [[ "$signal_name" == TERM ]]; then code=143; fi
    blank
    case "$PHASE" in
        replacing)
            show_danger "INTERRUPTED WHILE REPLACING ${CURRENT_DB:-a database}."
            ;;
        safety)
            remove_empty_databases
            out "${YEL}Interrupted during the safety backup.${RST}"
            out "${GRNB}NOTHING was changed. Your databases are exactly as they were.${RST}"
            ;;
        *)
            out "${YEL}Interrupted.${RST} ${GRNB}Nothing was changed.${RST}"
            ;;
    esac
    exit "$code"
}
trap 'on_interrupt INT' INT
trap 'on_interrupt TERM' TERM

# ------------------------------------------------------------- archives ---
human_age() {   # seconds -> "14 hours old"
    local seconds="$1" n unit
    if (( seconds < 0 )); then printf 'dated in the future'; return; fi
    if (( seconds < 90 )); then printf 'just now'; return; fi
    if (( seconds < 5400 )); then n=$(( (seconds + 30) / 60 )); unit=minute
    elif (( seconds < 129600 )); then n=$(( (seconds + 1800) / 3600 )); unit=hour
    else n=$(( (seconds + 43200) / 86400 )); unit=day
    fi
    if (( n == 1 )); then printf '1 %s old' "$unit"; else printf '%d %ss old' "$n" "$unit"; fi
}

ARCH_PATH=(); ARCH_TIME=(); ARCH_TYPE=(); ARCH_EPOCH=(); ARCH_SIZE=(); ARCH_OK=()
SKIPPED=0

scan_archives() {
    local dir name type stamp epoch ok size
    local name_pattern='^([0-9]{4}-[0-9]{2}-[0-9]{2})_([0-9]{2})-([0-9]{2})-([0-9]{2})_(standard|full)_[A-Za-z0-9]+$'
    ARCH_PATH=(); ARCH_TIME=(); ARCH_TYPE=(); ARCH_EPOCH=(); ARCH_SIZE=(); ARCH_OK=()
    SKIPPED=0
    while IFS= read -r -d '' dir; do
        name="${dir##*/}"
        [[ "$name" =~ $name_pattern ]] || continue
        type="${BASH_REMATCH[5]}"
        stamp="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}:${BASH_REMATCH[3]}:${BASH_REMATCH[4]}"
        # Cheap checks only; the full verification runs on the archive you choose.
        ok=1
        if [[ ! -f "$dir/COMPLETE" || -L "$dir/COMPLETE" || ! -f "$dir/manifest.txt" ]]; then ok=0; fi
        if (( ok == 1 )) && ! grep -Fxq "backup_type=$type" "$dir/manifest.txt"; then ok=0; fi
        if (( ok == 0 )) && [[ "$MODE" == restore ]]; then
            SKIPPED=$((SKIPPED + 1))
            continue
        fi
        epoch="$(date -d "$stamp" +%s 2>/dev/null)" || epoch=0
        size="$(du -sh -- "$dir" 2>/dev/null | awk '{print $1}')" || size='?'
        ARCH_PATH+=("$dir"); ARCH_TIME+=("${stamp:0:16}"); ARCH_TYPE+=("$type")
        ARCH_EPOCH+=("$epoch"); ARCH_SIZE+=("$size"); ARCH_OK+=("$ok")
    done < <(find "$BACKUP_ROOT_REAL" -mindepth 1 -maxdepth 1 -type d -print0 | sort -rz)
}

VERIFY_SHOW=1
VERIFY_FAILS=0
VERIFY_TYPE=""
VERIFY_MANIFEST_HOST=""

record() {   # record "label" status(0 = ok) ["detail"]
    local label="$1" status="$2" detail="${3:-}" pad
    pad="$(printf '%*s' $((24 - ${#label})) '' | tr ' ' '.')"
    if [[ "$status" == 0 ]]; then
        if [[ "$VERIFY_SHOW" == 1 ]]; then
            out "  $label $pad ${GRN}OK${RST}${detail:+ ${DIM}($detail)${RST}}"
        fi
    else
        VERIFY_FAILS=$((VERIFY_FAILS + 1))
        out "  $label $pad ${RED}FAILED${RST}${detail:+ - $detail}"
    fi
}

# Full integrity check of one archive. Returns 0 only if every check passes.
verify_archive() {
    local dir="$1" name type db file bad count present listed special header last
    local -a expected=() found=()
    name="${dir##*/}"
    VERIFY_FAILS=0; VERIFY_TYPE=""; VERIFY_MANIFEST_HOST=""

    if [[ -f "$dir/COMPLETE" && ! -L "$dir/COMPLETE" ]] && grep -Fxq 'backup_complete=true' "$dir/COMPLETE"; then
        record 'completion marker' 0
    else
        record 'completion marker' 1 'COMPLETE is missing or unreadable'
    fi

    if [[ ! -f "$dir/manifest.txt" || -L "$dir/manifest.txt" ]]; then
        record 'manifest' 1 'manifest.txt is missing'; return 1
    fi
    if ! grep -Fxq 'format_version=1' "$dir/manifest.txt"; then
        record 'manifest' 1 'unknown or missing format_version (this script understands 1)'; return 1
    fi
    type="$(awk -F= '$1 == "backup_type" { print $2; exit }' "$dir/manifest.txt")"
    case "$type" in
        standard|full) ;;
        *) record 'manifest' 1 "unknown backup type '$type'"; return 1 ;;
    esac
    if [[ "$name" != *"_${type}_"* ]]; then
        record 'manifest' 1 "backup type '$type' does not match the folder name"; return 1
    fi
    VERIFY_TYPE="$type"
    VERIFY_MANIFEST_HOST="$(awk -F= '$1 == "hostname" { print $2; exit }' "$dir/manifest.txt")"
    record 'manifest' 0 "type: $type"

    local names
    names=$(archive_databases "$type") || { record 'database list' 1 'invalid settings'; return 1; }
    mapfile -t expected <<< "$names"
    mapfile -t found < <(sed -n 's/^database=//p' "$dir/manifest.txt" | sort)
    if [[ "$(printf '%s\n' "${expected[@]}" | sort)" == "$(printf '%s\n' "${found[@]}")" ]]; then
        record 'database list' 0 "${expected[*]}"
    else
        record 'database list' 1 "configured: ${expected[*]}; manifest lists: ${found[*]:-nothing}. Use the profile from when the backup was made."
    fi

    bad=''
    for db in "${expected[@]}"; do
        file="$dir/$db.sql.gz"
        if [[ ! -f "$file" || -L "$file" || ! -s "$file" ]]; then bad+="$db.sql.gz "; fi
    done
    count="$(find "$dir" -maxdepth 1 -name '*.sql.gz' | wc -l)"
    if [[ -n "$bad" ]]; then
        record 'dump files' 1 "missing or empty: $bad"
    elif (( count != ${#expected[@]} )); then
        record 'dump files' 1 "unexpected extra dump files ($count found)"
    else
        record 'dump files' 0 "${#expected[@]} dumps"
    fi
    local dumps_present=1
    if [[ -n "$bad" ]]; then dumps_present=0; fi

    if [[ ! -f "$dir/checksums.sha256" ]]; then
        record 'checksums (SHA-256)' 1 'checksums.sha256 is missing'
    else
        if (cd -- "$dir" && sha256sum --check --quiet checksums.sha256 >/dev/null 2>&1); then
            record 'checksums (SHA-256)' 0
        else
            record 'checksums (SHA-256)' 1 'a file was changed, damaged or is missing'
        fi
        present="$(cd -- "$dir" && find . -type f ! -name checksums.sha256 ! -name COMPLETE -print | sort)"
        listed="$(sed -n 's/^[0-9a-f]\{64\}  //p' "$dir/checksums.sha256" | sort)"
        special="$(find "$dir" ! -type d ! -type f -print -quit)"
        if [[ "$present" == "$listed" && -z "$special" ]]; then
            record 'file list' 0 'every file is covered by a checksum'
        else
            record 'file list' 1 'files were added or removed after the backup, or an unsafe entry exists'
        fi
    fi

    if (( dumps_present == 1 )); then
        bad=''
        for db in "${expected[@]}"; do
            gzip -t -- "$dir/$db.sql.gz" >/dev/null 2>&1 || bad+="$db "
        done
        if [[ -z "$bad" ]]; then record 'gzip integrity' 0; else record 'gzip integrity' 1 "damaged: $bad"; fi

        # Each dump must really be for the database it is named after, or a
        # restore could drop one database and fill a different one.
        bad=''
        for db in "${expected[@]}"; do
            header="$(gzip -dc -- "$dir/$db.sql.gz" 2>/dev/null | head -n 200 || true)"
            if ! grep -Eq "^CREATE DATABASE .*\`$db\`" <<<"$header" || ! grep -Fxq "USE \`$db\`;" <<<"$header"; then
                bad+="$db "
            fi
        done
        if [[ -z "$bad" ]]; then record 'dump matches database' 0; else record 'dump matches database' 1 "wrong or unreadable content: $bad"; fi

        bad=''
        for db in "${expected[@]}"; do
            last="$(gzip -dc -- "$dir/$db.sql.gz" 2>/dev/null | tail -n 1 || true)"
            if [[ "$last" != '-- Dump completed on '* ]]; then bad+="$db "; fi
        done
        if [[ -z "$bad" ]]; then record 'dump completion line' 0; else record 'dump completion line' 1 "cut short: $bad"; fi
    fi

    (( VERIFY_FAILS == 0 ))
}

# ------------------------------------------------------------------ menu ---
SELECTED=-1       # index into ARCH_*; -2 means "all" (--check only)
SHOW_STEPS=(10 25 50 100 100000)

choose_archive() {
    local total=${#ARCH_PATH[@]} step=0 limit i answer age now status_text
    now="$(date +%s)"
    while true; do
        limit=${SHOW_STEPS[$step]}
        if (( limit > total )); then limit=$total; fi
        blank
        out "Backups in ${BACKUP_ROOT_REAL} (newest first, showing ${limit} of ${total}):"
        blank
        for (( i = 0; i < limit; i++ )); do
            age="$(human_age $(( now - ARCH_EPOCH[i] )))"
            if [[ "${ARCH_OK[i]}" == 1 ]]; then status_text="${DIM}${age}${RST}"; else status_text="${RED}NOT COMPLETE${RST}"; fi
            printf '  %-4s  %s  %-8s %6s  %s\n' "[$((i + 1))]" "${ARCH_TIME[i]}" "${ARCH_TYPE[i]^^}" "${ARCH_SIZE[i]}" "$status_text" || true
        done
        if (( SKIPPED > 0 )); then
            blank
            out "${YEL}${SKIPPED} incomplete folder(s) not shown. Run '${CMD_NAME} --check' to see them.${RST}"
        fi
        blank
        local hint='q = quit'
        if (( limit < total )); then hint="m = show more    $hint"; fi
        if [[ "$MODE" == check ]]; then hint="a = check all    $hint"; fi
        out "  $hint"
        printf 'Select backup number: ' || true
        if ! read -r answer; then
            blank; out "No input received. ${GRNB}Nothing was changed.${RST}"; exit 3
        fi
        case "$answer" in
            q|Q) out "${GRNB}Nothing was changed.${RST}"; exit 3 ;;
            m|M)
                if (( limit < total )); then step=$((step + 1)); else out "${YEL}All backups are already shown.${RST}"; fi
                ;;
            a|A)
                if [[ "$MODE" == check ]]; then SELECTED=-2; return 0; fi
                out "${YEL}Please type a number from 1 to ${limit}, m, or q.${RST}"
                ;;
            ''|*[!0-9]*)
                out "${YEL}Please type a number from 1 to ${limit}, m, or q.${RST}"
                ;;
            *)
                if (( ${#answer} > 6 )); then
                    out "${YEL}Please type a number from 1 to ${limit}, m, or q.${RST}"
                else
                    answer=$((10#$answer))
                    if (( answer >= 1 && answer <= limit )); then SELECTED=$((answer - 1)); return 0; fi
                    out "${YEL}Please type a number from 1 to ${limit}, m, or q.${RST}"
                fi
                ;;
        esac
    done
}

# ------------------------------------------------------------ check mode ---
run_check_mode() {
    local i fails=0 total
    scan_archives
    total=${#ARCH_PATH[@]}
    if (( total == 0 )); then die "No backup folders found in $BACKUP_ROOT_REAL"; fi
    choose_archive
    blank
    if (( SELECTED >= 0 )); then
        out "${CYN}Checking ${ARCH_TIME[SELECTED]}  ${ARCH_TYPE[SELECTED]^^}  (${ARCH_PATH[SELECTED]##*/})${RST}"
        VERIFY_SHOW=1
        if [[ "${ARCH_OK[SELECTED]}" == 1 ]] && verify_archive "${ARCH_PATH[SELECTED]}"; then
            blank
            out "${GRNB}This backup is intact.${RST} Its files are complete, undamaged and unchanged since it was made."
            out "${DIM}This does not test an actual restore; it proves the archive itself is sound.${RST}"
            exit 0
        fi
        blank
        out "${RED}This backup FAILED the check. Do not restore from it.${RST}"
        exit 1
    fi
    VERIFY_SHOW=0
    for (( i = 0; i < total; i++ )); do
        out "${CYN}[$((i + 1))] ${ARCH_TIME[i]}  ${ARCH_TYPE[i]^^}  (${ARCH_PATH[i]##*/})${RST}"
        if [[ "${ARCH_OK[i]}" != 1 ]]; then
            out "  ${RED}NOT COMPLETE - missing COMPLETE marker or manifest${RST}"
            fails=$((fails + 1))
        elif verify_archive "${ARCH_PATH[i]}"; then
            out "  ${GRN}OK${RST}"
        else
            out "  ${RED}FAILED${RST}"
            fails=$((fails + 1))
        fi
    done
    blank
    if (( fails == 0 )); then
        out "${GRNB}All ${total} backups are intact.${RST}"
        exit 0
    fi
    out "${RED}${fails} of ${total} backups FAILED the check. Do not restore from those.${RST}"
    exit 1
}

if [[ "$MODE" == check ]]; then
    run_check_mode
fi

# --------------------------------------------------------- restore mode ---
# 1. The servers must be stopped. This script never stops them itself.
for server_process in authserver worldserver; do
    if pgrep -x "$server_process" >/dev/null 2>&1; then
        die_unchanged "$server_process is still running. Shut the server down cleanly first, then run $CMD_NAME again."
    else
        status=$?
        (( status == 1 )) || die_unchanged "Could not reliably check for $server_process (pgrep exit status $status)."
    fi
done
mysql -u root --batch --skip-column-names --execute='SELECT 1' </dev/null >/dev/null 2>&1 \
    || die_unchanged 'Cannot connect to MySQL as root. Check that the MySQL service is running.'

out "${GRN}Checked: authserver and worldserver are not running.${RST}"

# 2. Choose an archive.
scan_archives
if (( ${#ARCH_PATH[@]} == 0 )); then
    die_unchanged "No completed backups found in $BACKUP_ROOT_REAL"
fi
choose_archive

ARCHIVE="${ARCH_PATH[SELECTED]}"
ARCHIVE_NAME="${ARCHIVE##*/}"
ARCHIVE_STAMP="${ARCH_TIME[SELECTED]}"

# 3. Verify it completely before it is even previewed.
blank
out "${CYN}Verifying ${ARCHIVE_NAME} ...${RST}"
VERIFY_SHOW=1
if ! verify_archive "$ARCHIVE"; then
    blank
    die_unchanged "This backup failed verification and will not be used. Run '$CMD_NAME --check' to inspect your backups."
fi
TYPE="$VERIFY_TYPE"
TYPE_UPPER="${TYPE^^}"
names=$(archive_databases "$TYPE") || exit 1
mapfile -t DBS <<< "$names"

# 4. A database that does not exist right now (for example after an interrupted
#    restore) is created empty after you confirm, so the safety backup can run.
for db in "${DBS[@]}"; do
    found_db="$(mysql -u root --batch --skip-column-names --execute="SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE BINARY SCHEMA_NAME='${db}';" </dev/null 2>/dev/null)" \
        || die_unchanged "Could not query MySQL while checking $db."
    if [[ "$found_db" != "$db" ]]; then MISSING_DBS+=("$db"); fi
done

# 5. There must be room for the safety backup (estimated from current database sizes).
db_list=''
for db in "${DBS[@]}"; do db_list+="'${db}',"; done
db_list="${db_list%,}"
db_bytes="$(mysql -u root --batch --skip-column-names \
    --execute="SELECT COALESCE(SUM(data_length + index_length), 0) FROM information_schema.tables WHERE table_schema IN (${db_list});" \
    </dev/null 2>/dev/null)" || die_unchanged 'Could not read the current database sizes from MySQL.'
[[ "$db_bytes" =~ ^[0-9]+$ ]] || die_unchanged "Unexpected database size answer from MySQL: '$db_bytes'"
free_bytes="$(df --output=avail -B1 -- "$BACKUP_ROOT_REAL" | tail -n 1 | tr -d ' ')"
[[ "$free_bytes" =~ ^[0-9]+$ ]] || die_unchanged 'Could not read the free disk space.'
needed_bytes=$((db_bytes + 52428800))
if (( free_bytes < needed_bytes )); then
    die_unchanged "Not enough free disk space for the safety backup: about $(numfmt --to=iec --suffix=B "$needed_bytes") needed, $(numfmt --to=iec --suffix=B "$free_bytes") free in $BACKUP_ROOT_REAL."
fi

# 6. The preview.
now="$(date +%s)"
age_text="$(human_age $(( now - ARCH_EPOCH[SELECTED] )))"
PHRASE="RESTORE ${TYPE_UPPER}"

blank
out "${CYN}==================== RESTORE PREVIEW ====================${RST}"
blank
out "Backup:   ${WHT}${ARCHIVE_STAMP}  ${TYPE_UPPER}${RST}   ${YEL}(${age_text})${RST}"
out "Path:     ${DIM}${ARCHIVE}${RST}"
if [[ -n "$VERIFY_MANIFEST_HOST" && "$VERIFY_MANIFEST_HOST" != "$(hostname)" ]]; then
    out "${YELB}Note: this backup was made on a different computer (${VERIFY_MANIFEST_HOST}), not on $(hostname).${RST}"
fi
blank
banner "!! WARNING: THIS DELETES YOUR CURRENT DATABASES !!"
blank
out "${RED}These databases will be DELETED and replaced by the backup:${RST}"
for db in "${DBS[@]}"; do out "  ${WHT}- ${db}${RST}"; done
out "${RED}Everything saved in them AFTER ${ARCHIVE_STAMP} WILL BE LOST.${RST}"
if (( ${#MISSING_DBS[@]} > 0 )); then
    blank
    out "${YELB}Note:${RST} these databases do not exist right now: ${MISSING_DBS[*]}"
    out "The safety backup will contain an empty database for each missing name. Restoring that safety backup recreates it empty."
fi
blank
out "${GRN}NOT touched:${RST}  all other databases and configuration files"
blank
out "${WHT}WHAT WILL HAPPEN, IN THIS ORDER${RST}"
out " ${YELB}1. SAFETY BACKUP${RST}"
out "    The current databases are saved to a new ${TYPE_UPPER} backup."
out "    ${YEL}If this step fails:${RST} the script ${GRNB}STOPS and NOTHING is changed.${RST}"
out " ${YELB}2. RESTORE${RST}"
out "    Each database above is deleted and rebuilt from the chosen backup."
out "    ${YEL}If this step fails:${RST} ${RED}the databases may be left incomplete.${RST}"
out "    The script then shows where the safety backup is and how to restore it."
blank
out "${GRN}After a successful restore you can UNDO it by restoring the safety backup.${RST}"
out "${DIM}Tip: run this inside tmux, so a dropped connection cannot interrupt the restore.${RST}"
out "${DIM}Free disk space: $(numfmt --to=iec --suffix=B "$free_bytes"); the safety backup needs about $(numfmt --to=iec --suffix=B "$needed_bytes") at most.${RST}"
blank
out "To continue, type exactly:  ${YELB}${PHRASE}${RST}"
out "Anything else cancels and changes nothing."
printf '> ' || true
if ! read -r answer; then
    blank; out "No input received. ${GRNB}Nothing was changed.${RST}"; exit 3
fi
if [[ "$answer" != "$PHRASE" ]]; then
    out "${YEL}Cancelled. You typed \"${answer}\"; expected \"${PHRASE}\".${RST}"
    out "${GRNB}Nothing was changed.${RST}"
    exit 3
fi

# 7. Step 1: the safety backup. Nothing has been changed yet.
blank
PHASE=safety
out "${YELB}Step 1 of 2:${RST} creating the safety backup (${TYPE_UPPER}) ..."
for db in "${MISSING_DBS[@]}"; do
    if mysql -u root --execute="CREATE DATABASE \`${db}\`;" </dev/null; then
        CREATED_EMPTY+=("$db")
    else
        remove_empty_databases
        die_unchanged "Could not create the empty database $db for the safety backup."
    fi
done
LOG_FILE="$(mktemp "${TMPDIR:-/tmp}/wow-restore-safety.XXXXXX")"
if ! bash "$BACKUP_SCRIPT" "--${TYPE}" </dev/null >"$LOG_FILE" 2>&1; then
    err 'the safety backup failed. The last lines of its output:'
    tail -n 15 "$LOG_FILE" | sed 's/^/    /' || true
    remove_empty_databases
    die_unchanged 'No restore was attempted because the safety backup could not be made.'
fi
SAFETY_PATH="$(tail -n 1 "$LOG_FILE")"
if [[ "$SAFETY_PATH" != ARCHIVE_PATH=/* ]]; then
    SAFETY_PATH=''
    remove_empty_databases
    die_unchanged 'The backup script did not report where the safety backup was saved.'
fi
SAFETY_PATH="${SAFETY_PATH#ARCHIVE_PATH=}"
if [[ ! -d "$SAFETY_PATH" || "$(dirname -- "$SAFETY_PATH")" != "$BACKUP_ROOT_REAL" ]]; then
    bad_path="$SAFETY_PATH"; SAFETY_PATH=''
    remove_empty_databases
    die_unchanged "The reported safety backup is not where expected: $bad_path"
fi
VERIFY_SHOW=0
if ! verify_archive "$SAFETY_PATH" || [[ $VERIFY_TYPE != "$TYPE" ]]; then
    remove_empty_databases
    die_unchanged "The safety backup was made but failed verification: $SAFETY_PATH"
fi
out "  ${GRN}Saved and verified:${RST} ${WHT}${SAFETY_PATH}${RST}"

# A custom database (or a safety copy of a missing database) may have no
# tables. Accept zero only if the schema exists and its dump defines no tables.
empty_as_archived() {
    local db=$1 schema
    schema=$(mysql -u root --batch --skip-column-names \
        --execute="SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE BINARY SCHEMA_NAME='$db';") || return 1
    [[ $schema == "$db" ]] || return 1
    gzip -dc -- "$ARCHIVE/$db.sql.gz" | awk '
        /^CREATE TABLE / || /^-- (Table structure for table|Temporary view structure for view) / { tables=1 }
        END { exit tables }
    '
}

# 8. Step 2: replace each database. A dropped-then-failed import cannot be
#    undone by this script; the safety backup is the way back.
blank
PHASE=replacing
trap '' HUP      # a dropped terminal must not interrupt the replacement
out "${YELB}Step 2 of 2:${RST} replacing databases ..."
for db in "${DBS[@]}"; do
    CURRENT_DB="$db"
    printf 'Replacing %-17s ... ' "$db" || true
    started="$(date +%s)"
    if mysql -u root --execute="DROP DATABASE IF EXISTS \`${db}\`;" </dev/null \
        && gzip -dc -- "$ARCHIVE/$db.sql.gz" | mysql -u root --default-character-set=utf8mb4; then
        tables="$(mysql -u root --batch --skip-column-names \
            --execute="SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${db}';" \
            </dev/null 2>/dev/null || true)"
        if [[ $tables =~ ^[1-9][0-9]*$ ]] || { [[ $tables == 0 ]] && empty_as_archived "$db"; }; then
            out "${GRN}done${RST} ${DIM}($tables tables, $(( $(date +%s) - started )) s)${RST}"
        else
            out "${RED}FAILED${RST}"
            err "Could not confirm the restored tables in $db."
            show_danger "${db} LOOKS EMPTY OR INCOMPLETE."
            exit 1
        fi
    else
        out "${RED}FAILED${RST}"
        err "importing $db failed."
        show_danger "${db} MAY BE INCOMPLETE."
        exit 1
    fi
done
CURRENT_DB=""
PHASE="done"

blank
out "${GRNB}Restore finished.${RST} ${#DBS[@]} database(s) were replaced from the ${ARCHIVE_STAMP} ${TYPE_UPPER} backup."
out "Safety backup (your data from before the restore):"
out "  ${WHT}${SAFETY_PATH}${RST}"
out "To undo this restore, run ${WHT}${CMD_NAME}${RST} and choose that safety backup."
out "Configuration files were not touched. You can start the server again when you are ready."
exit 0
