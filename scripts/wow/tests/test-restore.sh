#!/usr/bin/env bash
# STATUS: NEW mock-based test harness for wow-restore.sh.
# Uses a tiny fake database engine (plain directories) behind mock mysql,
# mysqldump and pgrep commands, and the REAL wow-backup.sh for safety backups.
# Never touches a real database. A real-MySQL restore test is a separate step.

set -Eeuo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
WOW_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
RESTORE="$WOW_DIR/wow-restore.sh"
BACKUP="$WOW_DIR/wow-backup.sh"
TOTAL="$(grep -c '^stage ' "${BASH_SOURCE[0]}")"
STAGE=0

fail() { printf 'TEST FAILED: %s\nWorkspace retained: %s\n' "$*" "${TEST_ROOT:-not-created}" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$*"; }
stage() { STAGE=$((STAGE + 1)); printf '\n[%d/%d] %s\n' "$STAGE" "$TOTAL" "$1"; }
assert_eq() { [[ "$1" == "$2" ]] || fail "$3 (expected '$2', got '$1')"; }
assert_has() { grep -Fq -- "$2" <<<"$1" || fail "$3 (output does not contain: $2)"; }
assert_lacks() { ! grep -Fq -- "$2" <<<"$1" || fail "$3 (output unexpectedly contains: $2)"; }

[[ -r "$RESTORE" && -r "$BACKUP" ]] || fail 'wow-restore.sh or wow-backup.sh is missing'
bash -n "$RESTORE" || fail 'wow-restore.sh failed the Bash syntax check'

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wow-restore-test.XXXXXX")"
TEST_HOME="$TEST_ROOT/home"
TEST_ACORE="$TEST_HOME/azerothcore-wotlk"
TEST_ETC="$TEST_ACORE/env/dist/etc"
TEST_BACKUPS="$TEST_HOME/wow-backups"
MOCK_BIN="$TEST_ROOT/mock-bin"
FAKEDB="$TEST_ROOT/fakedb"
DBS=(acore_auth acore_characters acore_world acore_playerbots)
mkdir -p "$TEST_ETC/modules" "$TEST_ACORE/modules" "$MOCK_BIN" "$FAKEDB"

cat > "$MOCK_BIN/pgrep" <<'MOCK'
#!/usr/bin/env bash
if [[ "${TEST_SERVER_RUNNING:-0}" == 1 ]]; then exit 0; fi
exit 1
MOCK

# Fake MySQL: every database is a directory holding a file called "data".
cat > "$MOCK_BIN/mysql" <<'MOCK'
#!/usr/bin/env bash
root="${TEST_FAKEDB:?}"
if [[ "${1:-}" == --version ]]; then echo 'mysql mock 8.4'; exit 0; fi
q=''
for arg in "$@"; do [[ "$arg" == --execute=* ]] && q="${arg#--execute=}"; done
if [[ -z "$q" ]]; then            # an import: SQL arrives on stdin
    sql="$(cat)"
    db="$(sed -n 's/^USE `\(.*\)`;$/\1/p' <<<"$sql" | head -n 1)"
    [[ -n "$db" ]] || { echo 'mock mysql: no USE line in the import' >&2; exit 1; }
    if [[ "${TEST_FAIL_IMPORT_DB:-}" == "$db" ]]; then
        mkdir -p "$root/$db"; echo PARTIAL > "$root/$db/data"
        echo 'ERROR 1064 (mock): import failed' >&2; exit 1
    fi
    if [[ "${TEST_HANG_IMPORT_DB:-}" == "$db" ]]; then : > "${TEST_HANG_MARKER:?}"; sleep 60; fi
    mkdir -p "$root/$db"
    sed -n 's/^-- DATA: //p' <<<"$sql" > "$root/$db/data"
    exit 0
fi
case "$q" in
    'SELECT 1') echo 1 ;;
    *"WHERE BINARY SCHEMA_NAME="*)
        [[ "$q" =~ SCHEMA_NAME=\'([^\']+)\' ]]; db="${BASH_REMATCH[1]}"
        if [[ -d "$root/$db" ]]; then echo "$db"; fi ;;
    *"table_schema IN"*) echo "${TEST_DB_SIZE_BYTES:-1000000}" ;;
    *"COUNT(*) FROM information_schema.tables"*)
        [[ "$q" =~ table_schema=\'([^\']+)\' ]]; db="${BASH_REMATCH[1]}"
        if [[ -d "$root/$db" ]]; then echo 3; else echo 0; fi ;;
    CREATE\ DATABASE*)
        [[ "$q" =~ \`([^\`]+)\` ]]; mkdir -p "$root/${BASH_REMATCH[1]}"; : > "$root/${BASH_REMATCH[1]}/data" ;;
    DROP\ DATABASE\ IF\ EXISTS*)
        [[ "$q" =~ \`([^\`]+)\` ]]; rm -rf "$root/${BASH_REMATCH[1]}" ;;
    *) echo "mock mysql: unhandled query: $q" >&2; exit 2 ;;
esac
MOCK

cat > "$MOCK_BIN/mysqldump" <<'MOCK'
#!/usr/bin/env bash
root="${TEST_FAKEDB:?}"
if [[ "${1:-}" == --version ]]; then echo 'mysqldump mock 8.4'; exit 0; fi
db=''; for arg in "$@"; do db="$arg"; done
[[ -d "$root/$db" ]] || exit 2
if [[ "${TEST_FAIL_DUMP_DB:-}" == "$db" ]]; then echo '-- partial dump'; exit 23; fi
printf '%s\n' '-- MySQL dump (mock)' \
    "CREATE DATABASE /*!32312 IF NOT EXISTS*/ \`$db\` /*!40100 DEFAULT CHARACTER SET utf8mb4 */;" \
    "USE \`$db\`;" "-- DATA: $(cat "$root/$db/data")" '-- Dump completed on 2026-01-01 00:00:00'
MOCK
chmod 700 "$MOCK_BIN"/*

printf 'WorldDatabaseInfo = "DUMMY"\n' > "$TEST_ETC/worldserver.conf"
printf 'Playerbots.Enabled = 0\n' > "$TEST_ETC/modules/playerbots.conf"

# ---------------------------------------------------------------- helpers ---
set_state() { mkdir -p "$FAKEDB/$1"; printf '%s\n' "$2" > "$FAKEDB/$1/data"; }
get_state() { if [[ -d "$FAKEDB/$1" ]]; then cat "$FAKEDB/$1/data"; else echo MISSING; fi; }
snapshot() {
    local db
    for db in "${DBS[@]}"; do
        printf '%s=%s;extra=%s\n' "$db" "$(get_state "$db")" "$([[ -e "$FAKEDB/$db/extra" ]] && echo y || echo n)"
    done
}
reset_live() {
    local db
    for db in "${DBS[@]}"; do set_state "$db" "V3_$db"; : > "$FAKEDB/$db/extra"; done
}
count_archives() { find "$1" -mindepth 1 -maxdepth 1 -type d -name '20??-*' | wc -l | tr -d ' '; }
config_hash() { (cd "$TEST_ETC" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum); }

run_backup() {
    env HOME="$TEST_HOME" ACORE_DIR="$TEST_ACORE" WOW_BACKUP_DIR="$TEST_BACKUPS" TEST_FAKEDB="$FAKEDB" \
        PATH="$MOCK_BIN:$PATH" bash "$BACKUP" "$@" | tail -n 1
}

# run_restore "<stdin text>" [VAR=value ...]   ->  $OUT (stdout+stderr), $RC
RESTORE_ARGS=()
BACKUP_DIR_OVERRIDE=""
run_restore() {
    local input="$1"; shift
    OUT="$(printf '%b' "$input" | env HOME="$TEST_HOME" ACORE_DIR="$TEST_ACORE" \
        WOW_BACKUP_DIR="${BACKUP_DIR_OVERRIDE:-$TEST_BACKUPS}" TEST_FAKEDB="$FAKEDB" \
        PATH="$MOCK_BIN:$PATH" "$@" bash "$RESTORE" "${RESTORE_ARGS[@]}" 2>&1)" && RC=0 || RC=$?
}

safety_path_from() {   # the safety backup's folder, taken from the "Saved and verified" line
    grep -F 'Saved and verified' <<<"$1" | grep -oE "$TEST_BACKUPS/[^ ]+" | head -n 1 || true
}

idx_of() {   # position of an archive folder in the menu (newest first)
    local n
    n="$(find "$1" -maxdepth 1 -type d -name '20[0-9][0-9]-*' -printf '%f\n' | sort -r | grep -nFx "$2" | cut -d: -f1 || true)"
    [[ -n "$n" ]] || fail "archive $2 not found in $1"
    printf '%s' "$n"
}

regen_checksums() {   # same recipe as wow-backup.sh
    # shellcheck disable=SC2094  # find excludes the checksum file it writes.
    (cd -- "$1" && find . -type f ! -name checksums.sha256 ! -name COMPLETE -print0 | sort -z | xargs -0 sha256sum > checksums.sha256)
}

assert_unchanged() {   # assert_unchanged "<snapshot before>" "<archive count before>" "what"
    assert_eq "$(snapshot)" "$1" "$3: database contents changed"
    assert_eq "$(count_archives "$TEST_BACKUPS")" "$2" "$3: a backup folder was created"
}

# ------------------------------------------------------------ build state ---
for db in "${DBS[@]}"; do set_state "$db" "V1_$db"; done
STD_PATH="$(run_backup --standard | sed 's/^ARCHIVE_PATH=//')"
for db in "${DBS[@]}"; do set_state "$db" "V2_$db"; done
FULL_PATH="$(run_backup --full | sed 's/^ARCHIVE_PATH=//')"
STD_NAME="${STD_PATH##*/}"; FULL_NAME="${FULL_PATH##*/}"
[[ -d "$STD_PATH" && -d "$FULL_PATH" ]] || fail 'could not create the two test archives'
reset_live
printf 'Test workspace: %s\n' "$TEST_ROOT"

# ----------------------------------------------------------------- tests ---
stage 'Usage errors and --help'
RESTORE_ARGS=(--nope); run_restore ''
assert_eq "$RC" 2 'unknown option must exit 2'
RESTORE_ARGS=(--help); run_restore ''
assert_eq "$RC" 0 '--help must exit 0'; assert_has "$OUT" '--check' '--help text'
pass 'Unknown options are rejected; --help works.'

stage '--check on one good archive, and on all archives'
RESTORE_ARGS=(--check)
run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\n"
assert_eq "$RC" 0 '--check on a good archive'; assert_has "$OUT" 'This backup is intact' 'intact message'
assert_lacks "$OUT" 'FAILED' 'no failures on a good archive'
run_restore 'a\n'
assert_eq "$RC" 0 '--check all'; assert_has "$OUT" 'All 2 backups are intact' 'check-all summary'
pass 'Good archives pass --check, one at a time and all at once.'

stage 'Standard restore: replaces auth+characters, leaves world/playerbots, makes a safety backup'
RESTORE_ARGS=()
reset_live
before_config="$(config_hash)"; archives_before="$(count_archives "$TEST_BACKUPS")"
run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\nRESTORE STANDARD\n"
assert_eq "$RC" 0 'standard restore exit status'
assert_has "$OUT" 'Restore finished' 'success message'
assert_eq "$(get_state acore_auth)" V1_acore_auth 'acore_auth restored'
assert_eq "$(get_state acore_characters)" V1_acore_characters 'acore_characters restored'
assert_eq "$(get_state acore_world)" V3_acore_world 'acore_world must be untouched'
assert_eq "$(get_state acore_playerbots)" V3_acore_playerbots 'acore_playerbots must be untouched'
[[ ! -e "$FAKEDB/acore_auth/extra" && ! -e "$FAKEDB/acore_characters/extra" ]] || fail 'extra content survived in a restored database'
[[ -e "$FAKEDB/acore_world/extra" && -e "$FAKEDB/acore_playerbots/extra" ]] || fail 'world/playerbots were modified'
assert_eq "$(count_archives "$TEST_BACKUPS")" "$((archives_before + 1))" 'exactly one safety backup expected'
SAFETY1="$(safety_path_from "$OUT")"
[[ -d "$SAFETY1" ]] || fail 'safety backup path not shown in the output'
gzip -dc "$SAFETY1/acore_auth.sql.gz" | grep -Fq 'DATA: V3_acore_auth' || fail 'safety backup does not hold the pre-restore data'
assert_eq "$(config_hash)" "$before_config" 'configuration files must not change'
assert_lacks "$OUT" 'ARCHIVE_PATH=' 'internal backup output must not leak'
assert_lacks "$OUT" $'\e[' 'no colour codes when output is not a terminal'
pass 'Standard restore is exact, scoped, and leaves a verified safety backup.'

stage 'Undo: restoring the safety backup brings the pre-restore data back'
run_restore "$(idx_of "$TEST_BACKUPS" "${SAFETY1##*/}")\nRESTORE STANDARD\n"
assert_eq "$RC" 0 'undo restore exit status'
assert_eq "$(get_state acore_auth)" V3_acore_auth 'acore_auth back to its pre-restore data'
assert_eq "$(get_state acore_characters)" V3_acore_characters 'acore_characters back to its pre-restore data'
pass 'A restore can be undone with the safety backup.'

stage 'Full restore: replaces all four databases'
reset_live
run_restore "$(idx_of "$TEST_BACKUPS" "$FULL_NAME")\nRESTORE FULL\n"
assert_eq "$RC" 0 'full restore exit status'
for db in "${DBS[@]}"; do
    assert_eq "$(get_state "$db")" "V2_$db" "$db restored from the Full archive"
    [[ ! -e "$FAKEDB/$db/extra" ]] || fail "extra content survived in $db"
done
assert_has "$OUT" 'RESTORE FULL' 'full phrase shown'
pass 'Full restore replaces every database exactly.'

stage 'Cancelling changes nothing and creates no safety backup'
reset_live; snap="$(snapshot)"; n_arch="$(count_archives "$TEST_BACKUPS")"
run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\nrestore standard\n"
assert_eq "$RC" 3 'lowercase phrase'; assert_has "$OUT" 'Cancelled' 'cancel message'; assert_unchanged "$snap" "$n_arch" 'lowercase phrase'
run_restore "$(idx_of "$TEST_BACKUPS" "$FULL_NAME")\nRESTORE STANDARD\n"
assert_eq "$RC" 3 'wrong type phrase for a Full archive'; assert_unchanged "$snap" "$n_arch" 'wrong type phrase'
run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\n\n"
assert_eq "$RC" 3 'empty answer'; assert_unchanged "$snap" "$n_arch" 'empty answer'
run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\n"
assert_eq "$RC" 3 'end of input at the prompt'; assert_unchanged "$snap" "$n_arch" 'end of input at the prompt'
run_restore 'q\n'
assert_eq "$RC" 3 'quit at the menu'; assert_unchanged "$snap" "$n_arch" 'quit at the menu'
run_restore ''
assert_eq "$RC" 3 'end of input at the menu'; assert_unchanged "$snap" "$n_arch" 'end of input at the menu'
pass 'Every way of not typing the exact phrase cancels safely.'

stage 'Refusals: running server, no disk space, bad backup directory'
snap="$(snapshot)"; n_arch="$(count_archives "$TEST_BACKUPS")"
run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\nRESTORE STANDARD\n" TEST_SERVER_RUNNING=1
assert_eq "$RC" 1 'running server'; assert_has "$OUT" 'still running' 'running server message'
assert_lacks "$OUT" 'RESTORE PREVIEW' 'the restore itself must refuse before any preview (not only the backup script)'; assert_unchanged "$snap" "$n_arch" 'running server'
run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\nRESTORE STANDARD\n" TEST_DB_SIZE_BYTES=900000000000000
assert_eq "$RC" 1 'not enough disk space'; assert_has "$OUT" 'Not enough free disk space' 'disk space message'
assert_lacks "$OUT" 'RESTORE PREVIEW' 'no preview when there is no room for the safety backup'; assert_unchanged "$snap" "$n_arch" 'disk space'
ln -s "$TEST_BACKUPS" "$TEST_ROOT/linked-backups"
BACKUP_DIR_OVERRIDE="$TEST_ROOT/linked-backups"; run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\nRESTORE STANDARD\n"; BACKUP_DIR_OVERRIDE=""
assert_eq "$RC" 1 'symbolic-link backup directory'; assert_has "$OUT" 'symbolic link' 'symlink message'; assert_unchanged "$snap" "$n_arch" 'symlink backup directory'
pass 'Unsafe situations are refused before anything is changed.'

stage 'Safety backup failure stops everything'
run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\nRESTORE STANDARD\n" TEST_FAIL_DUMP_DB=acore_auth
assert_eq "$RC" 1 'safety backup failure exit status'
assert_has "$OUT" 'safety backup failed' 'failure message'; assert_has "$OUT" 'NOTHING was changed' 'reassurance'
assert_unchanged "$snap" "$n_arch" 'safety backup failure'
[[ -z "$(find "$TEST_BACKUPS" -maxdepth 1 -name '.staging_*')" ]] || fail 'a staging folder was left behind'
pass 'If the safety backup cannot be made, no database is touched.'

# A changed local profile cannot broaden a previously saved Standard archive.
reset_live; snap="$(snapshot)"; n_arch="$(count_archives "$TEST_BACKUPS")"
run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\nRESTORE STANDARD\n" WOW_STANDARD_DBS='acore_auth acore_world'
assert_eq "$RC" 1 'profile mismatch'
assert_has "$OUT" 'Use the profile from when the backup was made.' 'scope mismatch guidance'
assert_unchanged "$snap" "$n_arch" 'profile mismatch'

stage 'A missing database is created empty for the safety backup (and removed again if that fails)'
reset_live; snap="$(snapshot)"; n_arch="$(count_archives "$TEST_BACKUPS")"
rm -rf "$FAKEDB/acore_characters"
run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\nRESTORE STANDARD\n" TEST_FAIL_DUMP_DB=acore_auth
assert_eq "$RC" 1 'safety backup failure with a missing database'
assert_has "$OUT" 'do not exist right now' 'missing database noted in the preview'
[[ ! -e "$FAKEDB/acore_characters" ]] || fail 'the empty database we created was not removed after the failure'
assert_eq "$(count_archives "$TEST_BACKUPS")" "$n_arch" 'no archive after a failed safety backup'
run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\nRESTORE STANDARD\n"
assert_eq "$RC" 0 'restore with a missing database'
assert_eq "$(get_state acore_characters)" V1_acore_characters 'missing database restored'
assert_eq "$(get_state acore_auth)" V1_acore_auth 'existing database restored'
pass 'Restoring after a database has vanished works, and a failed attempt leaves no stray empty database.'

stage 'Import failure: loud warning, safety backup intact, recoverable'
reset_live
run_restore "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\nRESTORE STANDARD\n" TEST_FAIL_IMPORT_DB=acore_characters
assert_eq "$RC" 1 'import failure exit status'
assert_has "$OUT" 'DO NOT START THE SERVER' 'danger banner'; assert_has "$OUT" 'MAY BE INCOMPLETE' 'incomplete warning'
SAFETY2="$(safety_path_from "$OUT")"
[[ -d "$SAFETY2" ]] || fail 'safety backup path not shown after an import failure'
assert_eq "$(get_state acore_characters)" PARTIAL 'the failed import left the mock database partial'
RESTORE_ARGS=(--check); run_restore "$(idx_of "$TEST_BACKUPS" "${SAFETY2##*/}")\n"; RESTORE_ARGS=()
assert_eq "$RC" 0 'the safety backup passes --check'
run_restore "$(idx_of "$TEST_BACKUPS" "${SAFETY2##*/}")\nRESTORE STANDARD\n"
assert_eq "$RC" 0 'recovery restore exit status'
assert_eq "$(get_state acore_auth)" V3_acore_auth 'recovered acore_auth'
assert_eq "$(get_state acore_characters)" V3_acore_characters 'recovered acore_characters'
pass 'A failed import is reported loudly and the safety backup recovers the data.'

stage 'Ctrl+C during the replacement shows the recovery screen'
reset_live
HANG="$TEST_ROOT/hang-marker"; rm -f "$HANG"; n_arch="$(count_archives "$TEST_BACKUPS")"
printf '%b' "$(idx_of "$TEST_BACKUPS" "$STD_NAME")\nRESTORE STANDARD\n" > "$TEST_ROOT/interrupt.in"
# Job control gives the background job its own process group and normal Ctrl+C handling.
set -m
env HOME="$TEST_HOME" ACORE_DIR="$TEST_ACORE" WOW_BACKUP_DIR="$TEST_BACKUPS" TEST_FAKEDB="$FAKEDB" \
    PATH="$MOCK_BIN:$PATH" TEST_HANG_IMPORT_DB=acore_characters TEST_HANG_MARKER="$HANG" \
    bash "$RESTORE" < "$TEST_ROOT/interrupt.in" > "$TEST_ROOT/interrupt.out" 2>&1 &
restore_pid=$!
for _ in $(seq 1 100); do [[ -e "$HANG" ]] && break; sleep 0.2; done
[[ -e "$HANG" ]] || { kill -KILL -- "-$restore_pid" 2>/dev/null || true; set +m; fail 'the restore never reached the import step'; }
kill -INT -- "-$restore_pid"
RC=0; wait "$restore_pid" || RC=$?
set +m
OUT="$(cat "$TEST_ROOT/interrupt.out")"
assert_eq "$RC" 130 'exit status after Ctrl+C'
assert_has "$OUT" 'INTERRUPTED WHILE REPLACING' 'interrupt banner'; assert_has "$OUT" 'DO NOT START THE SERVER' 'do-not-start warning'
assert_eq "$(count_archives "$TEST_BACKUPS")" "$((n_arch + 1))" 'safety backup must exist after an interrupt'
SAFETY3="$(safety_path_from "$OUT")"
[[ -d "$SAFETY3" ]] || fail 'safety backup path not shown after an interrupt'
run_restore "$(idx_of "$TEST_BACKUPS" "${SAFETY3##*/}")\nRESTORE STANDARD\n"
assert_eq "$RC" 0 'recovery after an interrupt'; assert_eq "$(get_state acore_characters)" V3_acore_characters 'recovered after an interrupt'
pass 'An interrupted restore tells you where the safety backup is, and it recovers.'

TAMPER_N=0
tamper() {   # tamper "<description>" "<source archive>" <function applying the damage> "<expected FAILED label>"
    local desc="$1" source="$2" damage="$3" expected="$4" dir
    TAMPER_N=$((TAMPER_N + 1)); dir="$TEST_ROOT/tamper.$TAMPER_N"
    mkdir -m 700 "$dir"; cp -a -- "$source" "$dir/"
    "$damage" "$dir/${source##*/}"
    BACKUP_DIR_OVERRIDE="$dir"
    RESTORE_ARGS=(--check); run_restore '1\n'
    assert_eq "$RC" 1 "$desc: --check must fail"; assert_has "$OUT" "$expected" "$desc: expected failure label"
    RESTORE_ARGS=(); snap="$(snapshot)"; n_arch="$(count_archives "$TEST_BACKUPS")"
    run_restore '1\nRESTORE STANDARD\n'
    BACKUP_DIR_OVERRIDE=""
    assert_eq "$RC" 1 "$desc: restore must refuse"; assert_has "$OUT" 'failed verification' "$desc: refusal message"
    assert_unchanged "$snap" "$n_arch" "$desc"
}
damage_flip_byte()   { printf '\xff' | dd of="$1/acore_auth.sql.gz" bs=1 seek=25 conv=notrunc 2>/dev/null; }
damage_drop_listing(){ sed -i '1d' "$1/checksums.sha256"; }
damage_swap_dump()   { cp -f -- "$1/acore_characters.sql.gz" "$1/acore_auth.sql.gz"; regen_checksums "$1"; }
damage_no_trailer()  { gzip -dc -- "$1/acore_auth.sql.gz" | sed '$d' | gzip -6 > "$1/new.gz"; mv -f -- "$1/new.gz" "$1/acore_auth.sql.gz"; regen_checksums "$1"; }
damage_format()      { sed -i 's/^format_version=1$/format_version=2/' "$1/manifest.txt"; regen_checksums "$1"; }
damage_db_list()     { sed -i '/^database=acore_characters$/d' "$1/manifest.txt"; regen_checksums "$1"; }
damage_extra_file()  { printf 'x\n' > "$1/config/evil.conf"; }

stage 'Tampered or damaged archives are caught by --check and refused by restore'
tamper 'a flipped byte in a dump' "$STD_PATH" damage_flip_byte 'FAILED'
tamper 'a checksum line removed' "$STD_PATH" damage_drop_listing 'file list'
tamper 'a file added after the backup' "$STD_PATH" damage_extra_file 'file list'
tamper 'one dump swapped for another database' "$STD_PATH" damage_swap_dump 'dump matches database'
tamper 'a dump without its completion line' "$STD_PATH" damage_no_trailer 'dump completion line'
tamper 'an unknown format version' "$STD_PATH" damage_format 'format_version'
tamper 'a database missing from the manifest' "$STD_PATH" damage_db_list 'database list'
pass 'Seven kinds of damage are detected, and restore refuses every one.'

stage 'An archive without COMPLETE is hidden from restore and flagged by --check'
dir="$TEST_ROOT/incomplete"; mkdir -m 700 "$dir"; cp -a -- "$STD_PATH" "$dir/"; cp -a -- "$FULL_PATH" "$dir/"
rm -f -- "$dir/$STD_NAME/COMPLETE"
BACKUP_DIR_OVERRIDE="$dir"
run_restore '1\nq\n'
assert_eq "$RC" 3 'menu with an incomplete folder'; assert_has "$OUT" '1 incomplete folder(s) not shown' 'skipped note'
assert_has "$OUT" 'showing 1 of 1' 'only the complete archive is listed'
RESTORE_ARGS=(--check); run_restore 'a\n'; RESTORE_ARGS=()
assert_eq "$RC" 1 '--check all with an incomplete folder'; assert_has "$OUT" 'NOT COMPLETE' 'incomplete flagged'
BACKUP_DIR_OVERRIDE=""
pass 'Incomplete archives are never offered for restore, but --check reports them.'

stage 'A backup from a different computer produces a warning'
dir="$TEST_ROOT/otherhost"; mkdir -m 700 "$dir"; cp -a -- "$STD_PATH" "$dir/"
sed -i 's/^hostname=.*/hostname=some-other-machine/' "$dir/$STD_NAME/manifest.txt"; regen_checksums "$dir/$STD_NAME"
BACKUP_DIR_OVERRIDE="$dir"; snap="$(snapshot)"
run_restore '1\nno\n'
BACKUP_DIR_OVERRIDE=""
assert_eq "$RC" 3 'cancelled at the prompt'; assert_has "$OUT" 'different computer' 'hostname warning'; assert_has "$OUT" 'some-other-machine' 'other host name shown'
assert_eq "$(snapshot)" "$snap" 'nothing changed'
pass 'A backup made on another computer is flagged in the preview.'

stage 'Menu: paging, bad input, ages'
dir="$TEST_ROOT/menu"; mkdir -m 700 "$dir"
for n in 01 02 03 04 05 06 07 08 09 10 11 12; do cp -a -- "$STD_PATH" "$dir/2026-10-${n}_10-00-00_standard_Menu${n}"; done
BACKUP_DIR_OVERRIDE="$dir"
run_restore 'm\nq\n'
assert_has "$OUT" 'showing 10 of 12' 'first page'; assert_has "$OUT" 'showing 12 of 12' 'second page'; assert_eq "$RC" 3 'quit after paging'
run_restore 'abc\n0\n11\n99999999\n\nq\n'
BACKUP_DIR_OVERRIDE=""
assert_eq "$RC" 3 'quit after bad input'
assert_eq "$(grep -Fc 'Please type a number' <<<"$OUT")" 5 'five bad answers must each be refused'
assert_has "$OUT" 'days old' 'ages are shown'
pass 'The menu pages, refuses bad input, and shows ages.'

stage 'Colours: on for a terminal, off for NO_COLOR and for pipes'
if command -v script >/dev/null 2>&1; then
    dir="$TEST_ROOT/colour"; mkdir -m 700 "$dir"; cp -a -- "$STD_PATH" "$dir/"
    colour_run() {
        printf '1\n' | env HOME="$TEST_HOME" WOW_BACKUP_DIR="$dir" PATH="$MOCK_BIN:$PATH" TEST_FAKEDB="$FAKEDB" "$@" \
            script -qec "bash '$RESTORE' --check" /dev/null 2>&1 || true
    }
    on="$(colour_run TERM=xterm NO_COLOR=)"
    off="$(colour_run TERM=xterm NO_COLOR=1)"
    assert_has "$on" $'\e[' 'colour codes expected on a terminal'
    assert_has "$on" 'This backup is intact' 'message still readable with colours'
    assert_lacks "$off" $'\e[' 'NO_COLOR must switch colours off'
    pass 'Colours appear only on a terminal and respect NO_COLOR.'
else
    pass "SKIPPED: the 'script' utility is not installed, so the terminal colour path was not exercised."
fi

printf '\nALL RESTORE TESTS PASSED (%d/%d).\n' "$STAGE" "$TOTAL"
printf 'Retained disposable test workspace: %s\n' "$TEST_ROOT"
printf 'No real database was accessed.\n'
