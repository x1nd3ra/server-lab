#!/usr/bin/env bash
# STATUS: UPDATED TEST HARNESS — twelve mock-based stages; 12/12 passed on Debian on 4 November 2026 after the dump-completion check was added.
# Creates a disposable fake installation and mocks MySQL client/dump commands.

set -Eeuo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_SCRIPT="$(cd -- "$SCRIPT_DIR/.." && pwd)/wow-backup.sh"
fail() { printf 'TEST FAILED: %s\nWorkspace retained: %s\n' "$*" "${TEST_ROOT:-not-created}" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$*"; }
assert_eq() { [[ "$1" == "$2" ]] || fail "$3 (expected '$2', got '$1')"; }

[[ -r "$BACKUP_SCRIPT" ]] || fail "Backup script missing: $BACKUP_SCRIPT"
bash -n "$BACKUP_SCRIPT" || fail 'Backup script failed Bash syntax check.'

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wow-backup-test.XXXXXX")"
TEST_HOME="$TEST_ROOT/home"
TEST_ACORE="$TEST_HOME/azerothcore-wotlk"
TEST_ETC="$TEST_ACORE/env/dist/etc"
TEST_BACKUPS="$TEST_HOME/wow-backups"
MOCK_BIN="$TEST_ROOT/mock-bin"
DUMP_LOG="$TEST_ROOT/dump-log"
mkdir -p "$TEST_ETC/modules" "$TEST_ACORE/modules/mod-playerbots/conf" "$MOCK_BIN"
: > "$DUMP_LOG"

cat > "$MOCK_BIN/pgrep" <<'MOCK'
#!/usr/bin/env bash
if [[ "${TEST_SERVER_RUNNING:-0}" == 1 ]]; then exit 0; fi
if [[ -n "${TEST_PGREP_ERROR_ON_CHECK:-}" || -n "${TEST_SERVER_START_ON_CHECK:-}" ]]; then
    f="${TEST_PGREP_CALLS_FILE:?}"; n=0
    [[ ! -f "$f" ]] || n="$(<"$f")"
    n=$((n + 1)); printf '%s' "$n" > "$f"
    if [[ -n "${TEST_PGREP_ERROR_ON_CHECK:-}" && "$n" -ge "$TEST_PGREP_ERROR_ON_CHECK" ]]; then
        exit 2
    fi
    if [[ -n "${TEST_SERVER_START_ON_CHECK:-}" && "$n" -ge "$TEST_SERVER_START_ON_CHECK" ]]; then
        exit 0
    fi
fi
exit 1
MOCK

cat > "$MOCK_BIN/mysql" <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == --version ]]; then echo 'mysql mock 11.8'; exit 0; fi
q=''
for arg in "$@"; do [[ "$arg" == --execute=* ]] && q="${arg#--execute=}"; done
if [[ "$q" =~ SCHEMA_NAME=\'([^\']+)\' ]]; then
    db="${BASH_REMATCH[1]}"
    [[ "${TEST_MISSING_DB:-}" == "$db" ]] || printf '%s\n' "$db"
    exit 0
fi
exit 2
MOCK

cat > "$MOCK_BIN/mysqldump" <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == --version ]]; then echo 'mysqldump mock 11.8'; exit 0; fi
db=''
for arg in "$@"; do db="$arg"; done
printf '%s\n' "$db" >> "${TEST_DUMP_LOG:?}"
if [[ "${TEST_FAIL_DUMP_DB:-}" == "$db" ]]; then
    printf -- '-- partial dump for %s\n' "$db"
    exit 23
fi
cat <<SQL
-- Mock dump for $db
CREATE DATABASE IF NOT EXISTS \`$db\`;
USE \`$db\`;
CREATE TABLE mock_backup_test (id INT PRIMARY KEY);
INSERT INTO mock_backup_test VALUES (1);
SQL
# A cut-short dump that still exits 0: the completion line is simply missing.
if [[ "${TEST_TRUNCATE_DUMP_DB:-}" == "$db" ]]; then exit 0; fi
printf -- '-- Dump completed on 2026-01-01 00:00:00\n'
MOCK
chmod 700 "$MOCK_BIN"/*

printf 'WorldDatabaseInfo = "DUMMY-WORLD-CONFIG"\n' > "$TEST_ETC/worldserver.conf"
printf 'Playerbots.Enabled = 0\n' > "$TEST_ETC/modules/playerbots.conf"
printf 'repository placeholder\n' > "$TEST_ETC/.gitkeep"
printf 'module placeholder\n' > "$TEST_ETC/modules/.gitkeep"
# Deliberately loosen source permissions to ensure the backup normalizes them.
chmod 644 "$TEST_ETC/worldserver.conf" "$TEST_ETC/modules/playerbots.conf"
chmod 664 "$TEST_ETC/.gitkeep" "$TEST_ETC/modules/.gitkeep"
chmod 775 "$TEST_ETC" "$TEST_ETC/modules"

run_backup() {
    local mode="${1:-}"
    (( $# == 0 )) || shift
    if [[ -n "$mode" ]]; then
        env HOME="$TEST_HOME" ACORE_DIR="$TEST_ACORE" WOW_BACKUP_DIR="$TEST_BACKUPS" \
            TEST_DUMP_LOG="$DUMP_LOG" PATH="$MOCK_BIN:$PATH" "$@" \
            bash "$BACKUP_SCRIPT" "$mode"
    else
        env HOME="$TEST_HOME" ACORE_DIR="$TEST_ACORE" WOW_BACKUP_DIR="$TEST_BACKUPS" \
            TEST_DUMP_LOG="$DUMP_LOG" PATH="$MOCK_BIN:$PATH" "$@" \
            bash "$BACKUP_SCRIPT"
    fi
}
count_completed() {
    find "$TEST_BACKUPS" -mindepth 1 -maxdepth 1 -type d -name '20??-??-??_*' \
        -exec test -f '{}/COMPLETE' \; -print 2>/dev/null | wc -l | tr -d ' '
}

printf 'Test workspace: %s\n' "$TEST_ROOT"

printf '\n[1/12] Standard scope and compressed archive...\n'
run_backup | tee "$TEST_ROOT/standard-run.log"
mapfile -t standard < <(find "$TEST_BACKUPS" -mindepth 1 -maxdepth 1 -type d -name '*_standard_*' -print | sort)
assert_eq "${#standard[@]}" 1 'Standard archive count'
STD="${standard[0]}"
# The restore script will read the new archive's location from this line.
assert_eq "$(tail -n 1 "$TEST_ROOT/standard-run.log")" "ARCHIVE_PATH=$(realpath -e -- "$STD")" 'Last output line must be ARCHIVE_PATH=<archive>'
assert_eq "$(grep -c '^ARCHIVE_PATH=' "$TEST_ROOT/standard-run.log")" 1 'ARCHIVE_PATH line count'
[[ -f "$STD/COMPLETE" && -s "$STD/acore_auth.sql.gz" && -s "$STD/acore_characters.sql.gz" ]] || fail 'Standard archive is incomplete'
[[ ! -e "$STD/acore_world.sql.gz" && ! -e "$STD/acore_playerbots.sql.gz" ]] || fail 'Standard contains Full-only databases'
assert_eq "$(wc -l < "$DUMP_LOG" | tr -d ' ')" 2 'Standard dump count'
grep -Fxq 'backup_type=standard' "$STD/manifest.txt" || fail 'Standard manifest backup_type mismatch'
mapfile -t manifest_dbs < <(sed -n 's/^database=//p' "$STD/manifest.txt")
assert_eq "$(printf '%s\n' "${manifest_dbs[@]}" | sort)" "$(printf '%s\n' acore_auth acore_characters | sort)" 'Standard manifest database scope'
gzip -t "$STD"/*.sql.gz || fail 'Standard gzip validation failed'
(cd "$STD" && sha256sum --check --quiet checksums.sha256) || fail 'Standard checksum validation failed'
cmp -s "$TEST_ETC/worldserver.conf" "$STD/config/worldserver.conf" || fail 'World config snapshot mismatch'
cmp -s "$TEST_ETC/modules/playerbots.conf" "$STD/config/modules/playerbots.conf" || fail 'Module config snapshot mismatch'
assert_eq "$(stat -c '%a' "$TEST_BACKUPS")" 700 'Backup-root permissions'
assert_eq "$(stat -c '%a' "$STD")" 700 'Archive permissions'
assert_eq "$(stat -c '%a' "$STD/acore_auth.sql.gz")" 600 'Dump permissions'
[[ -z "$(find "$STD/config" -type d ! -perm 700 -print -quit)" ]] || fail 'A configuration snapshot directory is not mode 700'
[[ -z "$(find "$STD/config" -type f ! -perm 600 -print -quit)" ]] || fail 'A configuration snapshot file is not mode 600'
pass 'Standard includes two expected database dumps and a recursively private config snapshot.'

printf '\n[2/12] Full scope...\n'
: > "$DUMP_LOG"
# Capture a real terminal as well as the piped Standard run above.
# The terminal child expands BACKUP_SCRIPT after receiving its environment.
# shellcheck disable=SC2016
env -u NO_COLOR TERM=xterm HOME="$TEST_HOME" ACORE_DIR="$TEST_ACORE" WOW_BACKUP_DIR="$TEST_BACKUPS" \
    TEST_DUMP_LOG="$DUMP_LOG" PATH="$MOCK_BIN:$PATH" BACKUP_SCRIPT="$BACKUP_SCRIPT" \
    script -qec 'exec bash "$BACKUP_SCRIPT" --full' /dev/null </dev/null > "$TEST_ROOT/full.tty"
mapfile -t full < <(find "$TEST_BACKUPS" -mindepth 1 -maxdepth 1 -type d -name '*_full_*' -print | sort)
assert_eq "${#full[@]}" 1 'Full archive count'
FULL="${full[0]}"
grep -Fq $'\033[' "$TEST_ROOT/full.tty" || fail 'Full backup has no terminal colours'
assert_eq "$(tail -n 1 "$TEST_ROOT/full.tty" | tr -d '\r')" "ARCHIVE_PATH=$FULL" 'Plain terminal archive record'
if grep -Fq $'\033[' "$TEST_ROOT/standard-run.log" "$FULL/manifest.txt"; then
    fail 'Colour escaped into redirected output or archive metadata'
fi
for db in acore_auth acore_characters acore_world acore_playerbots; do
    [[ -s "$FULL/${db}.sql.gz" ]] || fail "Full archive missing $db"
done
assert_eq "$(wc -l < "$DUMP_LOG" | tr -d ' ')" 4 'Full dump count'
grep -Fxq 'backup_type=full' "$FULL/manifest.txt" || fail 'Full manifest backup_type mismatch'
mapfile -t manifest_dbs < <(sed -n 's/^database=//p' "$FULL/manifest.txt")
assert_eq "$(printf '%s\n' "${manifest_dbs[@]}" | sort)" "$(printf '%s\n' acore_auth acore_characters acore_world acore_playerbots | sort)" 'Full manifest database scope'
gzip -t "$FULL"/*.sql.gz || fail 'Full gzip validation failed'
(cd "$FULL" && sha256sum --check --quiet checksums.sha256) || fail 'Full checksum validation failed'
pass 'Full includes all four databases and all checks pass.'

before="$(count_completed)"
printf '\n[3/12] Running-server guard...\n'
if run_backup '' TEST_SERVER_RUNNING=1 > "$TEST_ROOT/running.log" 2>&1; then fail 'Running-server guard did not stop backup'; fi
assert_eq "$(count_completed)" "$before" 'Archives changed after running-server refusal'
pass 'Running server blocks backup before staging.'

printf '\n[4/12] Missing database guard...\n'
if run_backup '' TEST_MISSING_DB=acore_characters > "$TEST_ROOT/missing-db.log" 2>&1; then fail 'Missing database was accepted'; fi
assert_eq "$(count_completed)" "$before" 'Archives changed after missing database refusal'
pass 'Missing database blocks backup before staging.'

printf '\n[5/12] Server starts during export...\n'
: > "$TEST_ROOT/pgrep-calls"; : > "$DUMP_LOG"
if run_backup '' TEST_SERVER_START_ON_CHECK=5 TEST_PGREP_CALLS_FILE="$TEST_ROOT/pgrep-calls" > "$TEST_ROOT/mid-run.log" 2>&1; then
    fail 'Backup continued after a server process appeared mid-run'
fi
assert_eq "$(wc -l < "$DUMP_LOG" | tr -d ' ')" 1 'Mid-run process test dump count'
assert_eq "$(count_completed)" "$before" 'Completed archive was published after mid-run process start'
assert_eq "$(find "$TEST_BACKUPS" -mindepth 1 -maxdepth 1 -type d -name '.staging_*' | wc -l | tr -d ' ')" 0 'Incomplete stage remains'
pass 'A process appearing during a dump prevents archive publication.'

printf '\n[6/12] mysqldump failure...\n'
if run_backup '' TEST_FAIL_DUMP_DB=acore_auth > "$TEST_ROOT/dump-failure.log" 2>&1; then fail 'Mock dump failure was ignored'; fi
assert_eq "$(count_completed)" "$before" 'Completed archive was published after dump failure'
assert_eq "$(find "$TEST_BACKUPS" -mindepth 1 -maxdepth 1 -type d -name '.staging_*' | wc -l | tr -d ' ')" 0 'Failed stage remains'
pass 'Dump failure aborts and removes its incomplete stage.'

printf '\n[7/12] Invalid option...\n'
if run_backup --not-valid > "$TEST_ROOT/invalid-option.log" 2>&1; then fail 'Invalid option was accepted'; fi
pass 'Unsupported options are rejected.'

printf '\n[8/12] Symlink in config tree...\n'
ln -s "$TEST_ROOT/outside-secret" "$TEST_ETC/unsafe-link"
if run_backup > "$TEST_ROOT/symlink.log" 2>&1; then fail 'Config symlink was accepted'; fi
rm "$TEST_ETC/unsafe-link"
assert_eq "$(count_completed)" "$before" 'Archive count changed after symlink refusal'
pass 'Config symlinks are rejected.'

printf '\n[9/12] Unsafe backup-root location...\n'
home_mode="$(stat -c '%a' "$TEST_HOME")"
if env HOME="$TEST_HOME" ACORE_DIR="$TEST_ACORE" WOW_BACKUP_DIR="$TEST_HOME" TEST_DUMP_LOG="$DUMP_LOG" PATH="$MOCK_BIN:$PATH" bash "$BACKUP_SCRIPT" > "$TEST_ROOT/unsafe-root.log" 2>&1; then
    fail 'HOME itself was accepted as backup root'
fi
assert_eq "$(stat -c '%a' "$TEST_HOME")" "$home_mode" 'Home permissions changed'
pass 'HOME cannot be used as backup root and its permissions remain unchanged.'

printf '\n[10/12] pgrep error handling...\n'
: > "$TEST_ROOT/pgrep-error-calls"
if run_backup '' TEST_PGREP_ERROR_ON_CHECK=1 TEST_PGREP_CALLS_FILE="$TEST_ROOT/pgrep-error-calls" > "$TEST_ROOT/pgrep-error.log" 2>&1; then
    fail 'Backup proceeded when pgrep returned an error'
fi
assert_eq "$(count_completed)" "$before" 'Archives changed after pgrep error'
assert_eq "$(find "$TEST_BACKUPS" -mindepth 1 -maxdepth 1 -type d -name '.staging_*' | wc -l | tr -d ' ')" 0 'Staging directory created after pgrep error'
grep -Fq 'Could not reliably check for authserver' "$TEST_ROOT/pgrep-error.log" || fail 'pgrep error was not reported clearly'
pass 'A pgrep error is distinguished from a stopped server and blocks backup.'

printf '\n[11/12] Dump without completion line...\n'
if run_backup '' TEST_TRUNCATE_DUMP_DB=acore_characters > "$TEST_ROOT/truncated-dump.log" 2>&1; then fail 'A dump without the completion line was accepted'; fi
grep -Fq 'completion line' "$TEST_ROOT/truncated-dump.log" || fail 'Cut-short dump was not reported clearly'
assert_eq "$(count_completed)" "$before" 'Completed archive was published after a cut-short dump'
assert_eq "$(find "$TEST_BACKUPS" -mindepth 1 -maxdepth 1 -type d -name '.staging_*' | wc -l | tr -d ' ')" 0 'Cut-short dump left a staging directory'
pass 'A dump missing its completion line is rejected even though gzip and the exit status look fine.'

for invalid in '' 'sys' 'a a' 'ok ../other' $'ok\nignored'; do
    if run_backup --standard "WOW_STANDARD_DBS=$invalid" > "$TEST_ROOT/invalid-list.log" 2>&1; then
        fail "Invalid database list was accepted: '$invalid'"
    fi
    assert_eq "$(count_completed)" "$before" 'Archive count changed on invalid scope'
done

printf '\n[12/12] Existing completed archives are preserved...\n'
[[ -f "$STD/COMPLETE" && -f "$FULL/COMPLETE" ]] || fail 'A completed archive was removed'
(cd "$STD" && sha256sum --check --quiet checksums.sha256) || fail 'Standard archive changed'
(cd "$FULL" && sha256sum --check --quiet checksums.sha256) || fail 'Full archive changed'
assert_eq "$(count_completed)" "$before" 'Completed archive count changed'
pass 'No pruning or replacement occurred.'

printf '\nALL BACKUP TESTS PASSED (12/12).\n'
printf 'Retained disposable test workspace: %s\n' "$TEST_ROOT"
printf 'No real database was accessed.\n'
