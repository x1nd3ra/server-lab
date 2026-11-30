#!/usr/bin/env bash
# STATUS: MYSQL INTEGRATION HARNESS — stages 1-6 passed on Debian 13/MySQL 8.4.11 on 4 November 2026 (after the permission fix and the dump-completion check). Stages 7-8 (restore over a changed database) passed on Debian on 5 November 2026 (reported). Stage 9 (the real wow-restore.sh against real MySQL, isolated instance) passed on Debian on 5 November 2026 (reported).
# Never connects to the system MySQL socket or TCP listener. The only
# databases it creates are inside its own temporary datadir under /var/tmp.

set -Eeuo pipefail
umask 077
unset WOW_STANDARD_DBS WOW_FULL_DBS ACORE_SOURCE_DIR

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_SCRIPT="$(cd -- "$SCRIPT_DIR/.." && pwd)/wow-backup.sh"
RESTORE_SCRIPT="$(cd -- "$SCRIPT_DIR/.." && pwd)/wow-restore.sh"

fail() {
    printf 'TEST FAILED: %s\n' "$*" >&2
    exit 1
}
pass() { printf 'PASS: %s\n' "$*"; }

apparmor_hint() {
    local candidate
    for candidate in "$INIT_LOG" "$SERVER_LOG" "$SERVER_STDOUT"; do
        [[ -r "$candidate" ]] || continue
        if grep -qiE 'apparmor|permission denied|operation not permitted' "$candidate"; then
            printf '\nNOTICE: The MySQL output suggests a filesystem permission or AppArmor denial.\n' >&2
            printf 'Do not disable AppArmor and do not move test files into the production MySQL datadir.\n' >&2
            printf 'Keep this test workspace and review the exact denial before changing anything.\n' >&2
            return 0
        fi
    done
    return 0
}

[[ "$EUID" -eq 0 ]] || fail 'Run this test as root, using the same local-socket root access expected by wow-backup.sh.'
id mysql >/dev/null 2>&1 || fail 'The MySQL system account (mysql) is missing.'
[[ -r "$BACKUP_SCRIPT" ]] || fail "Backup script missing: $BACKUP_SCRIPT"
bash -n "$BACKUP_SCRIPT" || fail 'Backup script failed Bash syntax validation.'

MYSQL_BIN="$(command -v mysql || true)"
DUMP_BIN="$(command -v mysqldump || true)"
SERVER_BIN="$(command -v mysqld || true)"
MYSQLX_OPTION=()
if [[ -n "$SERVER_BIN" ]] && "$SERVER_BIN" --no-defaults --verbose --help 2>/dev/null | grep -- '--mysqlx' >/dev/null; then
    MYSQLX_OPTION=(--mysqlx=0)
fi
for entry in MYSQL_BIN DUMP_BIN SERVER_BIN; do
    [[ -n "${!entry}" && -x "${!entry}" ]] || fail "Required MySQL executable not found: $entry. Check the MySQL server and client installation."
done

TEST_ROOT="$(mktemp -d /var/tmp/wow-backup-mysql-test.XXXXXX)" || fail 'Could not create a private test workspace under /var/tmp.'
TEST_ROOT="$(realpath -e -- "$TEST_ROOT")"
TEST_HOME="$TEST_ROOT/home"
TEST_ACORE="$TEST_HOME/azerothcore-wotlk"
TEST_ETC="$TEST_ACORE/env/dist/etc"
TEST_BACKUP_ROOT="$TEST_HOME/wow-backups"
DATA_SOURCE="$TEST_ROOT/mysql-source"
DATA_TARGET="$TEST_ROOT/mysql-target"
MOCK_BIN="$TEST_ROOT/test-bin"
SOCKET="$TEST_ROOT/mysql-test.sock"
PID_FILE="$TEST_ROOT/mysql-test.pid"
SERVER_LOG="$TEST_ROOT/mysql-test.log"
SERVER_STDOUT="$TEST_ROOT/mysql-test.stdout"
INIT_LOG="$TEST_ROOT/mysql-init.log"
TMP_DIR="$TEST_ROOT/tmp"
FIXTURE_SQL="$TEST_ROOT/create-fixtures.sql"
SERVER_PID=""
TEST_PASSED=0

mkdir -p "$TEST_HOME" "$TEST_ETC/modules" "$TEST_ACORE/modules" "$MOCK_BIN" "$TMP_DIR" "$DATA_SOURCE" "$DATA_TARGET"
chown -R mysql:mysql "$TEST_ROOT"
printf 'WorldDatabaseInfo = "isolated-backup-integration-test"\n' > "$TEST_ETC/worldserver.conf"
printf 'Playerbots.Enabled = 0\n' > "$TEST_ETC/modules/playerbots.conf"
printf 'repository placeholder\n' > "$TEST_ETC/.gitkeep"
printf 'module placeholder\n' > "$TEST_ETC/modules/.gitkeep"
# Deliberately loose source permissions exercise private snapshot normalization.
chmod 644 "$TEST_ETC/worldserver.conf" "$TEST_ETC/modules/playerbots.conf"
chmod 664 "$TEST_ETC/.gitkeep" "$TEST_ETC/modules/.gitkeep"
chmod 775 "$TEST_ETC" "$TEST_ETC/modules"

# The backup script expects these command names. The wrappers force every
# client connection onto the private socket, bypass all option files, and
# never contact the system MySQL instance. The pgrep wrapper also isolates
# this database test from the real WoW processes; process guards are covered
# by the separate mock harness.
cat > "$MOCK_BIN/mysql" <<'WRAPPER'
#!/usr/bin/env bash
set -Eeuo pipefail
if [[ "${1:-}" == '--version' ]]; then
    exec "$WOW_TEST_REAL_MYSQL_BIN" "$@"
fi
if [[ ${WOW_TEST_INTERRUPT:-} == 1 && ${*: -1} == --default-character-set=utf8mb4 ]]; then
    sed '/^USE `lab_auth`;/a CREATE TABLE partial_probe(n INT); SELECT SLEEP(45) /* fixture_interrupt */;' |
        "$WOW_TEST_REAL_MYSQL_BIN" --no-defaults --no-login-paths --protocol=socket --socket="$WOW_TEST_MYSQL_SOCKET" --skip-password "$@"
    exit $?
fi
exec "$WOW_TEST_REAL_MYSQL_BIN" --no-defaults --no-login-paths --protocol=socket --socket="$WOW_TEST_MYSQL_SOCKET" --skip-password "$@"
WRAPPER
cat > "$MOCK_BIN/mysqldump" <<'WRAPPER'
#!/usr/bin/env bash
set -Eeuo pipefail
if [[ "${1:-}" == '--version' ]]; then
    exec "$WOW_TEST_REAL_DUMP_BIN" "$@"
fi
exec "$WOW_TEST_REAL_DUMP_BIN" --no-defaults --no-login-paths --protocol=socket --socket="$WOW_TEST_MYSQL_SOCKET" --skip-password "$@"
WRAPPER
cat > "$MOCK_BIN/pgrep" <<'WRAPPER'
#!/usr/bin/env bash
# The integration test connects only to a throwaway MySQL instance. The
# process-detection behaviour is tested separately in test-backup.sh.
exit 1
WRAPPER
chmod 700 "$MOCK_BIN"/*
export WOW_TEST_REAL_MYSQL_BIN="$MYSQL_BIN"
export WOW_TEST_REAL_DUMP_BIN="$DUMP_BIN"
export WOW_TEST_MYSQL_SOCKET="$SOCKET"

mysql_test() {
    "$MYSQL_BIN" --no-defaults --no-login-paths --protocol=socket --socket="$SOCKET" --skip-password "$@"
}

cleanup_server() {
    local attempt process_state
    [[ -n "$SERVER_PID" ]] || return 0
    if kill -0 "$SERVER_PID" 2>/dev/null; then
        # Ask only the child process started by this test to shut itself down.
        mysql_test -u root --execute='SHUTDOWN' >/dev/null 2>&1 || true
        for ((attempt = 0; attempt < 10; attempt++)); do
            process_state="$(ps -o stat= -p "$SERVER_PID" 2>/dev/null | awk '{print $1}' || true)"
            [[ -z "$process_state" || "$process_state" == Z* ]] && break
            sleep 1
        done
        process_state="$(ps -o stat= -p "$SERVER_PID" 2>/dev/null | awk '{print $1}' || true)"
        if [[ -n "$process_state" && "$process_state" != Z* ]]; then
            kill -TERM "$SERVER_PID" 2>/dev/null || true
            for ((attempt = 0; attempt < 5; attempt++)); do
                process_state="$(ps -o stat= -p "$SERVER_PID" 2>/dev/null | awk '{print $1}' || true)"
                [[ -z "$process_state" || "$process_state" == Z* ]] && break
                sleep 1
            done
        fi
        process_state="$(ps -o stat= -p "$SERVER_PID" 2>/dev/null | awk '{print $1}' || true)"
        if [[ -n "$process_state" && "$process_state" != Z* ]]; then
            kill -KILL "$SERVER_PID" 2>/dev/null || true
        fi
    fi
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
}

cleanup() {
    local exit_status=$?
    cleanup_server
    if (( TEST_PASSED == 1 && exit_status == 0 )); then
        rm -rf -- "$TEST_ROOT"
    else
        printf '\nTest workspace retained for inspection: %s\n' "$TEST_ROOT" >&2
        [[ ! -f "$SERVER_LOG" ]] || { printf '\nMySQL log tail:\n' >&2; tail -n 60 "$SERVER_LOG" >&2; }
    fi
    return "$exit_status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

initialise_instance() {
    local datadir="$1"
    mkdir -p "$datadir"
    printf 'Initialising isolated MySQL data directory: %s\n' "$datadir"
    if ! "$SERVER_BIN" --no-defaults --initialize-insecure --user=mysql \
        --datadir="$datadir" --log-error="$INIT_LOG" > "$SERVER_STDOUT" 2>&1; then
        tail -n 80 "$INIT_LOG" "$SERVER_STDOUT" >&2 2>/dev/null || true
        apparmor_hint
        fail 'mysqld --initialize-insecure failed for the isolated test instance.'
    fi
}

start_instance() {
    local datadir="$1" attempt actual_datadir actual_socket skip_networking
    rm -f -- "$SOCKET" "$PID_FILE" "$SERVER_LOG" "$SERVER_STDOUT"
    "$SERVER_BIN" --no-defaults --user=mysql "${MYSQLX_OPTION[@]}" \
        --datadir="$datadir" \
        --socket="$SOCKET" \
        --pid-file="$PID_FILE" \
        --skip-networking \
        --log-error="$SERVER_LOG" \
        --tmpdir="$TMP_DIR" \
        --innodb-buffer-pool-size=64M \
        --max-connections=20 \
        --performance-schema=0 \
        > "$SERVER_STDOUT" 2>&1 &
    SERVER_PID=$!

    for ((attempt = 0; attempt < 45; attempt++)); do
        if mysql_test -u root --batch --skip-column-names --execute='SELECT 1' >/dev/null 2>&1; then
            break
        fi
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            tail -n 80 "$SERVER_LOG" "$SERVER_STDOUT" >&2 2>/dev/null || true
            apparmor_hint
            fail 'The isolated MySQL process exited before its socket became ready.'
        fi
        sleep 1
    done

    if ! mysql_test -u root --batch --skip-column-names --execute='SELECT 1' >/dev/null 2>&1; then
        apparmor_hint
        fail 'The isolated MySQL socket did not become ready within 45 seconds.'
    fi

    actual_datadir="$(mysql_test -u root -NBe 'SELECT @@datadir')"
    actual_socket="$(mysql_test -u root -NBe 'SELECT @@socket')"
    skip_networking="$(mysql_test -u root -NBe 'SELECT @@skip_networking')"
    [[ "$(realpath -e -- "$actual_datadir")" == "$(realpath -e -- "$datadir")" ]] \
        || fail "MySQL is using an unexpected datadir: $actual_datadir"
    [[ "$actual_socket" == "$SOCKET" ]] || fail "MySQL is using an unexpected socket: $actual_socket"
    [[ "$skip_networking" == 1 ]] || fail 'The isolated MySQL instance has TCP networking enabled; refusing to continue.'
    printf 'Isolated MySQL instance ready (temporary datadir, private socket, TCP disabled).\n'
}

db_query() {
    mysql_test -u root --batch --skip-column-names --default-character-set=utf8mb4 --execute="$1"
}

make_fixtures() {
    local index=0 database label id
    : > "$FIXTURE_SQL"
    for database in acore_auth acore_characters acore_world acore_playerbots; do
        index=$((index + 1))
        id=$((1000 + index))
        label="fixture_${database}_${TOKEN}"
        cat >> "$FIXTURE_SQL" <<SQL
CREATE DATABASE IF NOT EXISTS \`$database\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
USE \`$database\`;
CREATE TABLE innodb_probe (
    id INT PRIMARY KEY,
    label VARCHAR(160) NOT NULL,
    payload BLOB NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
CREATE TABLE myisam_probe (
    id INT PRIMARY KEY,
    label VARCHAR(160) NOT NULL
) ENGINE=MyISAM DEFAULT CHARSET=utf8mb4;
CREATE TABLE trigger_probe (
    id INT NOT NULL,
    label VARCHAR(160) NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
CREATE TABLE event_probe (
    id INT NOT NULL,
    label VARCHAR(160) NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
INSERT INTO innodb_probe VALUES ($id, '$label — UTF-8', UNHEX('00FF10A55A'));
INSERT INTO myisam_probe VALUES ($id, '$label — MyISAM');
CREATE PROCEDURE backup_test_proc() SELECT '$label';
CREATE TRIGGER backup_test_trigger AFTER INSERT ON innodb_probe
FOR EACH ROW INSERT INTO trigger_probe(id, label) VALUES (NEW.id, NEW.label);
CREATE EVENT backup_test_event
ON SCHEDULE AT CURRENT_TIMESTAMP + INTERVAL 1 DAY
DISABLE
DO INSERT INTO event_probe(id, label) VALUES ($id, '$label');
SQL
    done
    db_query "$(cat "$FIXTURE_SQL")" >/dev/null
}

verify_database() {
    local database="$1" index="$2" id expected_label actual
    id=$((1000 + index))
    expected_label="fixture_${database}_${TOKEN}"
    actual="$(db_query "SELECT CONCAT(id, '|', label, '|', HEX(payload)) FROM \`$database\`.innodb_probe WHERE id=$id;")"
    [[ "$actual" == "$id|$expected_label — UTF-8|00FF10A55A" ]] \
        || fail "InnoDB row or binary payload mismatch in $database (got: $actual)"
    actual="$(db_query "SELECT CONCAT(id, '|', label) FROM \`$database\`.myisam_probe WHERE id=$id;")"
    [[ "$actual" == "$id|$expected_label — MyISAM" ]] \
        || fail "MyISAM row mismatch in $database (got: $actual)"
    actual="$(db_query "SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA='$database' AND ROUTINE_NAME='backup_test_proc';")"
    [[ "$actual" == 1 ]] || fail "Stored procedure missing from $database"
    actual="$(db_query "SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA='$database' AND TRIGGER_NAME='backup_test_trigger';")"
    [[ "$actual" == 1 ]] || fail "Trigger missing from $database"
    actual="$(db_query "SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA='$database' AND EVENT_NAME='backup_test_event';")"
    [[ "$actual" == 1 ]] || fail "Scheduled event missing from $database"
    actual="$(db_query "CALL \`$database\`.backup_test_proc();")"
    [[ "$actual" == "$expected_label" ]] || fail "Stored procedure returned unexpected data in $database"

    # Exercise the restored trigger in the disposable target instance.
    db_query "INSERT INTO \`$database\`.innodb_probe VALUES ($((id + 100)), '$expected_label-trigger', UNHEX('AA'));" >/dev/null
    actual="$(db_query "SELECT COUNT(*) FROM \`$database\`.trigger_probe WHERE id=$((id + 100)) AND label='$expected_label-trigger';")"
    [[ "$actual" == 1 ]] || fail "Restored trigger did not execute in $database"
}

# Make one database differ from its backup in the ways a real server drifts:
# an extra table, a changed row, an extra row, an extra routine and an extra
# event. $2 is that database's fixture id (1000 + its index).
apply_drift() {
    local database="$1" id="$2"
    db_query "
USE \`$database\`;
CREATE TABLE IF NOT EXISTS drift_extra_table (id INT PRIMARY KEY);
INSERT IGNORE INTO drift_extra_table VALUES (1);
UPDATE innodb_probe SET label='DRIFTED' WHERE id=$id;
INSERT IGNORE INTO innodb_probe VALUES (9999, 'drift_extra_row', UNHEX('00'));
DROP PROCEDURE IF EXISTS drift_extra_proc;
CREATE PROCEDURE drift_extra_proc() SELECT 'drift';
DROP EVENT IF EXISTS drift_extra_event;
CREATE EVENT drift_extra_event ON SCHEDULE AT CURRENT_TIMESTAMP + INTERVAL 1 DAY DISABLE DO INSERT IGNORE INTO drift_extra_table VALUES (2);
" >/dev/null
}

# Prints, for information only, which parts of the drift survived (1 = still
# there, 0 = gone, n/a = the query failed, e.g. the table no longer exists).
drift_report() {
    local database="$1" id="$2"
    printf '        %-30s %s\n' 'extra table still present:' \
        "$(db_query "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$database' AND TABLE_NAME='drift_extra_table';" 2>/dev/null || printf 'n/a')"
    printf '        %-30s %s\n' 'extra row still present:' \
        "$(db_query "SELECT COUNT(*) FROM \`$database\`.innodb_probe WHERE id=9999;" 2>/dev/null || printf 'n/a')"
    printf '        %-30s %s\n' 'changed row still changed:' \
        "$(db_query "SELECT COUNT(*) FROM \`$database\`.innodb_probe WHERE id=$id AND label='DRIFTED';" 2>/dev/null || printf 'n/a')"
    printf '        %-30s %s\n' 'extra routine still present:' \
        "$(db_query "SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA='$database' AND ROUTINE_NAME='drift_extra_proc';" 2>/dev/null || printf 'n/a')"
    printf '        %-30s %s\n' 'extra event still present:' \
        "$(db_query "SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA='$database' AND EVENT_NAME='drift_extra_event';" 2>/dev/null || printf 'n/a')"
}

# The replacement method the restore script is expected to use: remove the
# whole database, then import its dump (the dump recreates the database).
restore_database() {
    local archive="$1" database="$2"
    db_query "DROP DATABASE \`$database\`;" >/dev/null || fail "Could not drop $database before restore"
    gzip -dc -- "$archive/$database.sql.gz" | \
        mysql_test -u root --default-character-set=utf8mb4 \
        || fail "Import failed for $database after dropping it"
}

# After a restore, the database must hold exactly what was backed up: no extra
# tables, rows, routines or events, and every original object working.
assert_exactly_as_backed_up() {
    local database="$1" index="$2" actual
    actual="$(db_query "SELECT GROUP_CONCAT(TABLE_NAME ORDER BY TABLE_NAME) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$database';")"
    [[ "$actual" == 'event_probe,innodb_probe,myisam_probe,trigger_probe' ]] \
        || fail "$database has unexpected tables after restore (got: $actual)"
    actual="$(db_query "SELECT COUNT(*) FROM \`$database\`.innodb_probe;")"
    [[ "$actual" == 1 ]] || fail "$database has $actual rows in innodb_probe after restore (expected exactly 1)"
    actual="$(db_query "SELECT COUNT(*) FROM \`$database\`.trigger_probe;")"
    [[ "$actual" == 0 ]] || fail "$database has $actual rows in trigger_probe after restore (expected 0)"
    actual="$(db_query "SELECT GROUP_CONCAT(ROUTINE_NAME ORDER BY ROUTINE_NAME) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA='$database';")"
    [[ "$actual" == backup_test_proc ]] || fail "$database has unexpected routines after restore (got: $actual)"
    actual="$(db_query "SELECT GROUP_CONCAT(EVENT_NAME ORDER BY EVENT_NAME) FROM information_schema.EVENTS WHERE EVENT_SCHEMA='$database';")"
    [[ "$actual" == backup_test_event ]] || fail "$database has unexpected events after restore (got: $actual)"
    verify_database "$database" "$index"
}

# Run the real wow-restore.sh against the isolated instance. $1 is what is
# typed at the prompts. Sets R_OUT and R_RC. The wrappers in $MOCK_BIN send
# every mysql/mysqldump call to the private socket; wow-restore.sh starts
# wow-backup.sh itself for the safety backup and that inherits the same PATH.
run_real_restore() {
    local input="$1"; shift
    R_OUT="$(printf '%b' "$input" | env HOME="$TEST_HOME" ACORE_DIR="$TEST_ACORE" \
        WOW_BACKUP_DIR="$TEST_BACKUP_ROOT" PATH="$MOCK_BIN:$PATH" NO_COLOR=1 \
        bash "$RESTORE_SCRIPT" "$@" 2>&1)" && R_RC=0 || R_RC=$?
}

# Menu position of an archive folder (newest first), recomputed each time
# because every restore adds a safety backup to the list.
menu_position() {
    local n
    n="$(find "$TEST_BACKUP_ROOT" -maxdepth 1 -type d -name '20[0-9][0-9]-*' -printf '%f\n' | sort -r | grep -nFx "$(basename -- "$1")" | cut -d: -f1 || true)"
    [[ -n "$n" ]] || fail "Archive $1 not found in the backup list"
    printf '%s' "$n"
}

show_restore_output_and_fail() {
    printf '%s\n' "$R_OUT" | tail -n 40
    fail "$1"
}

safety_archive_from_output() {
    printf '%s\n' "$R_OUT" | grep -F 'Saved and verified' | grep -oE "$TEST_BACKUP_ROOT/[^ ]+" | head -n 1 || true
}

check_archive() {
    local archive="$1" type="$2" db
    [[ -f "$archive/COMPLETE" && -f "$archive/manifest.txt" && -f "$archive/checksums.sha256" ]] \
        || fail "$type archive is missing completion or metadata files"
    [[ -z "$(find "$archive/config" -type d ! -perm 700 -print -quit)" ]] \
        || fail "$type archive contains a configuration directory without mode 700"
    [[ -z "$(find "$archive/config" -type f ! -perm 600 -print -quit)" ]] \
        || fail "$type archive contains a configuration file without mode 600"
    (cd -- "$archive" && sha256sum --check --quiet checksums.sha256) \
        || fail "$type archive checksum verification failed"
    for db in acore_auth acore_characters; do
        [[ -s "$archive/$db.sql.gz" ]] || fail "$type archive is missing $db dump"
        gzip -t -- "$archive/$db.sql.gz" || fail "$type $db gzip verification failed"
    done
    if [[ "$type" == standard ]]; then
        [[ ! -e "$archive/acore_world.sql.gz" && ! -e "$archive/acore_playerbots.sql.gz" ]] \
            || fail 'Standard archive unexpectedly contains Full-only database dumps'
    else
        for db in acore_world acore_playerbots; do
            [[ -s "$archive/$db.sql.gz" ]] || fail "Full archive is missing $db dump"
            gzip -t -- "$archive/$db.sql.gz" || fail "Full $db gzip verification failed"
        done
    fi
}

# Separate checkout ownership exercises Git provenance when root runs the backup.
src="$TEST_ACORE/src"
module="$src/modules/mod-fixture"
mkdir -p "$module"
chown -R mysql:mysql "$src"
as_owner=(setpriv --reuid mysql --regid mysql --init-groups --reset-env git)
for checkout in "$src" "$module"; do
    "${as_owner[@]}" -C "$checkout" init -q
    "${as_owner[@]}" -C "$checkout" -c user.name=fixture -c user.email=test@example.invalid \
        commit -q --allow-empty -m "fixture ${checkout##*/}"
done
core_sha=$("${as_owner[@]}" -C "$src" rev-parse HEAD)
module_sha=$("${as_owner[@]}" -C "$module" rev-parse HEAD)

TOKEN="${TEST_ROOT##*.}"
printf 'MySQL integration test workspace: %s\n' "$TEST_ROOT"
printf 'MySQL client: %s\nMySQL dump: %s\nMySQL server: %s\n' "$("$MYSQL_BIN" --version 2>&1)" "$("$DUMP_BIN" --version 2>&1)" "$("$SERVER_BIN" --version 2>&1)"
printf 'This test uses its own temporary datadir and Unix socket; TCP networking is disabled.\n'
printf 'No system MySQL socket, production acore_* database, or live config directory is used.\n\n'

printf '[1/9] Initialise isolated source MySQL...\n'
initialise_instance "$DATA_SOURCE"
start_instance "$DATA_SOURCE"
make_fixtures
pass 'Created InnoDB, MyISAM, BLOB, procedure, trigger and disabled-event fixtures in the isolated source instance.'

printf '\n[2/9] Run actual Standard backup...\n'
PATH="$MOCK_BIN:$PATH" HOME="$TEST_HOME" ACORE_DIR="$TEST_ACORE" \
    WOW_BACKUP_DIR="$TEST_BACKUP_ROOT" bash "$BACKUP_SCRIPT" --standard
mapfile -t standard_archives < <(find "$TEST_BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '*_standard_*' -print | sort)
[[ "${#standard_archives[@]}" -eq 1 ]] || fail 'Expected exactly one Standard archive.'
STANDARD_ARCHIVE="${standard_archives[0]}"
check_archive "$STANDARD_ARCHIVE" standard
grep -Fx "source.azerothcore.commit=$core_sha" "$STANDARD_ARCHIVE/manifest.txt"
grep -Fx "source.module_mod-fixture.commit=$module_sha" "$STANDARD_ARCHIVE/manifest.txt"
pass 'Standard used the real MySQL dump utility and produced valid compressed dumps and checksums.'

printf '\n[3/9] Run actual Full backup...\n'
PATH="$MOCK_BIN:$PATH" HOME="$TEST_HOME" ACORE_DIR="$TEST_ACORE" \
    WOW_BACKUP_DIR="$TEST_BACKUP_ROOT" bash "$BACKUP_SCRIPT" --full
mapfile -t full_archives < <(find "$TEST_BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '*_full_*' -print | sort)
[[ "${#full_archives[@]}" -eq 1 ]] || fail 'Expected exactly one Full archive.'
FULL_ARCHIVE="${full_archives[0]}"
check_archive "$FULL_ARCHIVE" full
pass 'Full exported all four databases using the real MySQL dump utility.'

printf '\n[4/9] Stop source instance; initialise a clean isolated restore target...\n'
cleanup_server
rm -rf -- "$DATA_SOURCE"
initialise_instance "$DATA_TARGET"
start_instance "$DATA_TARGET"
pass 'The restore target has a separate empty datadir and its own private socket.'

printf '\n[5/9] Import Standard archive and verify scope/data...\n'
# Use the real client directly for SQL stream imports; the socket and
# --no-defaults arguments are explicit and identical to the verification path.
for db in acore_auth acore_characters; do
    gzip -dc -- "$STANDARD_ARCHIVE/$db.sql.gz" | \
        mysql_test -u root --default-character-set=utf8mb4 \
        || fail "Standard import failed for $db"
done
verify_database acore_auth 1
verify_database acore_characters 2
for db in acore_world acore_playerbots; do
    actual="$(db_query "SHOW DATABASES LIKE '$db';")"
    [[ -z "$actual" ]] || fail "Standard import unexpectedly created $db"
done
pass 'Standard import recreated the two expected databases, preserved tested objects/data, and left World/Playerbots absent.'

printf '\n[6/9] Import Full archive and verify all four databases...\n'
for db in acore_auth acore_characters acore_world acore_playerbots; do
    gzip -dc -- "$FULL_ARCHIVE/$db.sql.gz" | \
        mysql_test -u root --default-character-set=utf8mb4 \
        || fail "Full import failed for $db"
done
verify_database acore_auth 1
verify_database acore_characters 2
verify_database acore_world 3
verify_database acore_playerbots 4
pass 'Full import recreated all four databases with valid InnoDB/MyISAM rows, binary payloads, procedures, triggers and events.'

printf '\n[7/9] OBSERVE: what does a plain import do to a database that changed after the backup?\n'
printf '    (information only: this stage records behaviour and does not pass or fail on it)\n'
apply_drift acore_characters 1002
plain_status=0
plain_output="$(gzip -dc -- "$FULL_ARCHIVE/acore_characters.sql.gz" | \
    mysql_test -u root --default-character-set=utf8mb4 2>&1)" || plain_status=$?
printf '    plain import exit status: %s\n' "$plain_status"
[[ -z "$plain_output" ]] || printf '    plain import messages: %s\n' "$(printf '%s' "$plain_output" | head -n 3)"
printf '    after the plain import (1 = still there, 0 = gone):\n'
drift_report acore_characters 1002
pass 'Recorded what a plain import leaves behind in a changed database (no assertion).'

printf '\n[8/9] Drop and import the Standard databases over changed copies; other databases stay untouched...\n'
# Start from a known state, then change both Standard databases and mark the
# two databases a Standard restore must not touch.
restore_database "$STANDARD_ARCHIVE" acore_auth
restore_database "$STANDARD_ARCHIVE" acore_characters
apply_drift acore_auth 1001
apply_drift acore_characters 1002
for db in acore_world acore_playerbots; do
    db_query "CREATE TABLE \`$db\`.restore_scope_marker (id INT PRIMARY KEY); INSERT INTO \`$db\`.restore_scope_marker VALUES (1);" >/dev/null
done
restore_database "$STANDARD_ARCHIVE" acore_auth
restore_database "$STANDARD_ARCHIVE" acore_characters
assert_exactly_as_backed_up acore_auth 1
assert_exactly_as_backed_up acore_characters 2
for db in acore_world acore_playerbots; do
    actual="$(db_query "SELECT COUNT(*) FROM \`$db\`.restore_scope_marker;")"
    [[ "$actual" == 1 ]] || fail "A Standard-style restore changed $db, which it must not touch"
done
pass 'Drop-and-import returned both changed databases exactly to their backed-up state and left World/Playerbots untouched.'

printf '\n[9/9] Run the REAL wow-restore.sh against real MySQL (isolated instance only)...\n'
[[ -f "$RESTORE_SCRIPT" ]] || fail "wow-restore.sh not found next to wow-backup.sh"

# State going in: auth and characters exactly as backed up, world and
# playerbots hold a scope marker. Change all four so we can see what a
# Standard restore touches and what it does not.
apply_drift acore_auth 1001
apply_drift acore_characters 1002
apply_drift acore_world 1003
printf '    9a. --check on the Standard archive (read-only)...\n'
run_real_restore "1\n" --check
[[ "$R_RC" -eq 0 ]] || show_restore_output_and_fail "--check failed on a good archive (exit $R_RC)"

printf '    9b. A wrong confirmation phrase must cancel and change nothing...\n'
run_real_restore "$(menu_position "$STANDARD_ARCHIVE")\nrestore standard\n"
[[ "$R_RC" -eq 3 ]] || show_restore_output_and_fail "Wrong phrase: expected exit 3 (cancelled), got $R_RC"
[[ "$(db_query "SELECT COUNT(*) FROM acore_auth.drift_extra_table;")" == 1 ]] \
    || fail "A cancelled restore changed acore_auth"

printf '    9c. Standard restore over changed databases...\n'
run_real_restore "$(menu_position "$STANDARD_ARCHIVE")\nRESTORE STANDARD\n"
[[ "$R_RC" -eq 0 ]] || show_restore_output_and_fail "Standard restore failed (exit $R_RC)"
grep -q 'Restore finished' <<<"$R_OUT" || show_restore_output_and_fail "No 'Restore finished' line"
assert_exactly_as_backed_up acore_auth 1
assert_exactly_as_backed_up acore_characters 2
[[ "$(db_query "SELECT COUNT(*) FROM acore_world.drift_extra_table;")" == 1 ]] \
    || fail "Standard restore touched acore_world (drift is gone)"
[[ "$(db_query "SELECT COUNT(*) FROM acore_playerbots.restore_scope_marker;")" == 1 ]] \
    || fail "Standard restore touched acore_playerbots (marker is gone)"
SAFETY_1="$(safety_archive_from_output)"
[[ -n "$SAFETY_1" && -d "$SAFETY_1" && "$SAFETY_1" == *_standard_* ]] \
    || show_restore_output_and_fail "Could not find the Standard safety backup path in the output"
gzip -dc -- "$SAFETY_1/acore_characters.sql.gz" | grep -q 'DRIFTED' \
    || fail "The safety backup does not contain the data from before the restore"

printf '    9d. Undo: restore the safety backup, the changed data must come back...\n'
run_real_restore "$(menu_position "$SAFETY_1")\nRESTORE STANDARD\n"
[[ "$R_RC" -eq 0 ]] || show_restore_output_and_fail "Undo restore failed (exit $R_RC)"
[[ "$(db_query "SELECT label FROM acore_characters.innodb_probe WHERE id=1002;")" == DRIFTED ]] \
    || fail "Undo did not bring back the pre-restore data in acore_characters"
[[ "$(db_query "SELECT COUNT(*) FROM acore_auth.drift_extra_table;")" == 1 ]] \
    || fail "Undo did not bring back the pre-restore data in acore_auth"

printf '    9e. Full restore replaces all four databases...\n'
run_real_restore "$(menu_position "$FULL_ARCHIVE")\nRESTORE FULL\n"
[[ "$R_RC" -eq 0 ]] || show_restore_output_and_fail "Full restore failed (exit $R_RC)"
assert_exactly_as_backed_up acore_auth 1
assert_exactly_as_backed_up acore_characters 2
assert_exactly_as_backed_up acore_world 3
assert_exactly_as_backed_up acore_playerbots 4
SAFETY_2="$(safety_archive_from_output)"
[[ -n "$SAFETY_2" && -d "$SAFETY_2" && "$SAFETY_2" == *_full_* ]] \
    || show_restore_output_and_fail "Could not find the Full safety backup path in the output"
pass 'The real wow-restore.sh restored Standard and Full archives on real MySQL, cancelled on a wrong phrase, kept World/Playerbots untouched on Standard, and its safety backups undid a restore.'

# Optional compatibility drill using the previous revision's actual producer.
if [[ -n ${WOW_TEST_LEGACY_BACKUP:-} ]]; then
    legacy=$(PATH="$MOCK_BIN:$PATH" HOME="$TEST_HOME" ACORE_DIR="$TEST_ACORE" \
        WOW_BACKUP_DIR="$TEST_BACKUP_ROOT" bash "$WOW_TEST_LEGACY_BACKUP" --standard | tail -n 1)
    position=$(menu_position "${legacy#ARCHIVE_PATH=}")
    run_real_restore "$position\nRESTORE STANDARD\n"
    [[ $R_RC == 0 ]] || show_restore_output_and_fail 'Legacy format-1 restore failed'
    pass 'Restored an archive written by the supplied legacy backup script.'
fi

export WOW_STANDARD_DBS=lab_auth WOW_FULL_DBS='lab_auth lab_world'
db_query 'CREATE DATABASE lab_auth; CREATE TABLE lab_auth.state (n INT); INSERT INTO lab_auth.state VALUES (1);
          CREATE DATABASE lab_world; CREATE TABLE lab_world.state (n INT); INSERT INTO lab_world.state VALUES (7);'
for profile in standard full; do
    result=$(PATH="$MOCK_BIN:$PATH" HOME="$TEST_HOME" ACORE_DIR="$TEST_ACORE" \
        WOW_BACKUP_DIR="$TEST_BACKUP_ROOT" bash "$BACKUP_SCRIPT" "--$profile" | tail -n 1)
    path=${result#ARCHIVE_PATH=}
    [[ -f $path/lab_auth.sql.gz && ! -e $path/acore_auth.sql.gz ]]
    if [[ $profile == standard ]]; then
        custom=$path
        [[ ! -e $path/lab_world.sql.gz ]]
    else
        [[ -f $path/lab_world.sql.gz ]]
    fi
    run_real_restore "$(menu_position "$path")\n" --check
    [[ $R_RC == 0 ]] || show_restore_output_and_fail "Custom $profile verification failed"
done
db_query 'UPDATE lab_auth.state SET n=2;'
position=$(menu_position "$custom")
# Delay a real import after a committed write. A second connection kills only
# the sleeping client for the fixture database in our private MySQL instance.

(
    for ((attempt=0; attempt<120; attempt++)); do
        client=$(db_query "SELECT ID FROM information_schema.processlist WHERE DB='lab_auth' AND INFO LIKE 'SELECT SLEEP(45)%' LIMIT 1;")
        if [[ $client =~ ^[0-9]+$ ]]; then db_query "KILL CONNECTION $client"; exit 0; fi
        sleep 0.25
    done
    exit 1
) &
killer=$!
WOW_TEST_INTERRUPT=1 run_real_restore "$position\nRESTORE STANDARD\n"
wait "$killer" || fail 'Did not observe the interrupted MySQL import'
[[ $R_OUT == *'  - lab_auth'* && $R_OUT != *'  - lab_world'* ]] ||
    show_restore_output_and_fail 'Restore preview does not match the custom Standard scope'
[[ $R_RC == 1 && $R_OUT == *'DO NOT START THE SERVER'* && $R_OUT != *'Restore finished'* ]] ||
    show_restore_output_and_fail 'Interrupted import was not reported'
[[ $(db_query 'SELECT COUNT(*) FROM lab_auth.partial_probe') == 0 ]]
[[ $(db_query 'SELECT n FROM lab_world.state') == 7 ]]
safety=$(safety_archive_from_output)
[[ -f $safety/lab_auth.sql.gz && ! -e $safety/lab_world.sql.gz ]]
run_real_restore "$(menu_position "$safety")\nRESTORE STANDARD\n"
[[ $R_RC == 0 ]] || show_restore_output_and_fail 'Recovery from interrupted import failed'
[[ $(db_query 'SELECT n FROM lab_auth.state') == 2 ]]
[[ $(db_query 'SELECT n FROM lab_world.state') == 7 ]]
pass 'Killed a live custom Standard import after a committed change, recovered the previous row from the reported safety archive and preserved the omitted database.'

# The safety backup of a previously absent target contains an empty schema.
db_query 'DROP DATABASE lab_auth'
run_real_restore "$(menu_position "$custom")\nRESTORE STANDARD\n"
[[ $R_RC == 0 ]] || show_restore_output_and_fail 'Could not restore missing target'
safety=$(safety_archive_from_output)
run_real_restore "$(menu_position "$safety")\nRESTORE STANDARD\n"
[[ $R_RC == 0 ]] || show_restore_output_and_fail 'Could not restore legitimately empty safety copy'
[[ $(db_query "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='lab_auth'") == 1 ]]
[[ $(db_query "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='lab_auth'") == 0 ]]
pass 'Recovered the empty safety copy of a target that had been absent.'

cleanup_server
TEST_PASSED=1
printf '\nALL MYSQL INTEGRATION TESTS PASSED.\n'
printf 'Actual MySQL dumps, gzip files, checksums and isolated imports were verified.\n'
printf 'Drop-and-import over changed databases was verified (see stage 7 for what a plain import leaves behind).\n'
printf 'The real wow-restore.sh was run against the isolated instance (stage 9).\n'
printf 'The temporary test datadirs and archives will now be removed.\n'
printf 'No production database or live server configuration was accessed.\n'
