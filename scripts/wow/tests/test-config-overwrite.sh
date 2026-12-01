#!/usr/bin/env bash
# STATUS: TESTED — all nine test stages passed in the isolated Linux test environment on 2026-11-04.
# Creates a disposable fake AzerothCore tree. It never reads or writes the real
# ~/azerothcore-wotlk installation. The generated workspace is intentionally
# retained for manual inspection after the tests finish.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
OVERWRITE_SCRIPT="$(cd -- "$SCRIPT_DIR/.." && pwd)/wow-config-overwrite.sh"
REVERT_SCRIPT="$(cd -- "$SCRIPT_DIR/.." && pwd)/wow-config-revert.sh"

fail() {
    printf '\nTEST FAILED: %s\n' "$*" >&2
    printf 'The disposable test workspace has been retained at: %s\n' "${TEST_ROOT:-not-created}" >&2
    exit 1
}

assert_file_equals() {
    local actual="$1"
    local expected="$2"
    local description="$3"
    if ! cmp -s -- "$actual" "$expected"; then
        fail "$description (file comparison failed: $actual vs $expected)"
    fi
}

assert_file_missing() {
    local path="$1"
    [[ ! -e "$path" && ! -L "$path" ]] || fail "Expected file to be absent: $path"
}

assert_manifest_line() {
    local manifest="$1"
    local expected="$2"
    grep -Fqx -- "$expected" "$manifest" || fail "Expected manifest entry not found: $expected in $manifest"
}

[[ -f "$OVERWRITE_SCRIPT" && -r "$OVERWRITE_SCRIPT" ]] || fail "Overwrite script is missing or not readable: $OVERWRITE_SCRIPT"
[[ -f "$REVERT_SCRIPT" && -r "$REVERT_SCRIPT" ]] || fail "Revert script is missing or not readable: $REVERT_SCRIPT"

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wow-config-overwrite-test.XXXXXX")"
TEST_HOME="$TEST_ROOT/home"
TEST_ACORE_DIR="$TEST_HOME/azerothcore-wotlk"
TEST_ETC_DIR="$TEST_ACORE_DIR/env/dist/etc"
TEST_MODULE_SOURCE="$TEST_ACORE_DIR/src/modules"
TEST_BACKUP_ROOT="$TEST_HOME/wow-config-overwrite-backups"
TEST_BIN="$TEST_ROOT/test-bin"

mkdir -p \
    "$TEST_ETC_DIR/modules" \
    "$TEST_MODULE_SOURCE/mod-playerbots/conf" \
    "$TEST_MODULE_SOURCE/mod-ahbot-plus/conf" \
    "$TEST_MODULE_SOURCE/mod-future/conf" \
    "$TEST_BIN"

# Fake pgrep controls the server-state guard without depending on processes on
# the machine running this test. It reports a server process only when asked.
cat > "$TEST_BIN/pgrep" <<'PGREP_EOF'
#!/usr/bin/env bash
if [[ "${TEST_FAKE_SERVER_RUNNING:-0}" == 1 ]]; then
    exit 0
fi
exit 1
PGREP_EOF
chmod +x "$TEST_BIN/pgrep"

# Main configuration: authserver exists and has a restrictive mode; worldserver
# does not exist yet, so the test checks creation and later removal.
printf 'LoginDatabaseInfo = "CUSTOM-AUTH-VALUE"\n' > "$TEST_ETC_DIR/authserver.conf"
chmod 600 "$TEST_ETC_DIR/authserver.conf"
cat > "$TEST_ETC_DIR/authserver.conf.dist" <<'EOF_AUTH_DIST'
LoginDatabaseInfo = "TEMPLATE-AUTH-VALUE"
EOF_AUTH_DIST
cat > "$TEST_ETC_DIR/worldserver.conf.dist" <<'EOF_WORLD_DIST'
WorldDatabaseInfo = "TEMPLATE-WORLD-VALUE"
EOF_WORLD_DIST

# Two existing module configs plus one module config that does not yet exist.
printf 'Playerbots.Enabled = 0\nCustom.Playerbots.Note = "KEEP-ME-UNTIL-OVERWRITE"\n' > "$TEST_ETC_DIR/modules/playerbots.conf"
cat > "$TEST_MODULE_SOURCE/mod-playerbots/conf/playerbots.conf.dist" <<'EOF_PB_DIST'
Playerbots.Enabled = 1
EOF_PB_DIST

printf 'AuctionHouseBot.EnableSeller = 0\n' > "$TEST_ETC_DIR/modules/mod_ahbot.conf"
cat > "$TEST_MODULE_SOURCE/mod-ahbot-plus/conf/mod_ahbot.conf.dist" <<'EOF_AHBOT_DIST'
AuctionHouseBot.EnableSeller = 1
EOF_AHBOT_DIST

cat > "$TEST_MODULE_SOURCE/mod-future/conf/future-module.conf.dist" <<'EOF_NEW_MODULE_DIST'
FutureModule.Enabled = 1
EOF_NEW_MODULE_DIST

# Save fixture copies for exact post-revert assertions.
cp -a "$TEST_ETC_DIR/authserver.conf" "$TEST_ROOT/original-authserver.conf"
cp -a "$TEST_ETC_DIR/modules/playerbots.conf" "$TEST_ROOT/original-playerbots.conf"
cp -a "$TEST_ETC_DIR/modules/mod_ahbot.conf" "$TEST_ROOT/original-mod_ahbot.conf"

run_overwrite() {
    local server_running="$1"
    env \
        HOME="$TEST_HOME" \
        ACORE_DIR="$TEST_ACORE_DIR" \
        WOW_CONFIG_OVERWRITE_BACKUP_ROOT="$TEST_BACKUP_ROOT" \
        TEST_FAKE_SERVER_RUNNING="$server_running" \
        PATH="$TEST_BIN:$PATH" \
        bash "$OVERWRITE_SCRIPT"
}

run_revert() {
    local server_running="$1"
    env \
        HOME="$TEST_HOME" \
        ACORE_DIR="$TEST_ACORE_DIR" \
        WOW_CONFIG_OVERWRITE_BACKUP_ROOT="$TEST_BACKUP_ROOT" \
        TEST_FAKE_SERVER_RUNNING="$server_running" \
        PATH="$TEST_BIN:$PATH" \
        bash "$REVERT_SCRIPT"
}

printf 'Test workspace: %s\n' "$TEST_ROOT"
printf '\n[1/9] Checking that the overwrite confirmation can be cancelled...\n'
if printf 'no\n' | run_overwrite 0 > "$TEST_ROOT/overwrite-cancel.log" 2>&1; then
    fail 'Overwrite unexpectedly accepted an invalid confirmation.'
fi
assert_file_equals "$TEST_ETC_DIR/authserver.conf" "$TEST_ROOT/original-authserver.conf" 'Cancelled overwrite changed authserver.conf'
assert_file_missing "$TEST_ETC_DIR/worldserver.conf"
[[ ! -e "$TEST_BACKUP_ROOT" ]] || fail 'Cancelled overwrite unexpectedly created a backup directory.'
printf '  PASS: invalid confirmation changed nothing.\n'

printf '\n[2/9] Checking that a running-server indication blocks overwrite...\n'
if printf 'OVERWRITE CONFIGS\n' | run_overwrite 1 > "$TEST_ROOT/overwrite-running.log" 2>&1; then
    fail 'Overwrite unexpectedly continued while the fake server was running.'
fi
assert_file_equals "$TEST_ETC_DIR/authserver.conf" "$TEST_ROOT/original-authserver.conf" 'Server-state guard changed authserver.conf'
[[ ! -e "$TEST_BACKUP_ROOT" ]] || fail 'Server-state guard unexpectedly created a backup directory.'
printf '  PASS: active-server guard stopped the operation before snapshot/copy.\n'

printf '\n[3/9] Running a confirmed overwrite against the dummy installation...\n'
printf 'OVERWRITE CONFIGS\n' | run_overwrite 0

assert_file_equals "$TEST_ETC_DIR/authserver.conf" "$TEST_ETC_DIR/authserver.conf.dist" 'Main authserver config was not replaced from its template'
assert_file_equals "$TEST_ETC_DIR/worldserver.conf" "$TEST_ETC_DIR/worldserver.conf.dist" 'Missing worldserver config was not created from its template'
assert_file_equals "$TEST_ETC_DIR/modules/playerbots.conf" "$TEST_MODULE_SOURCE/mod-playerbots/conf/playerbots.conf.dist" 'Playerbots config was not replaced from module source template'
assert_file_equals "$TEST_ETC_DIR/modules/mod_ahbot.conf" "$TEST_MODULE_SOURCE/mod-ahbot-plus/conf/mod_ahbot.conf.dist" 'AHBot config was not replaced from module source template'
assert_file_equals "$TEST_ETC_DIR/modules/future-module.conf" "$TEST_MODULE_SOURCE/mod-future/conf/future-module.conf.dist" 'Missing module config was not created from module source template'

mapfile -t OVERWRITE_SNAPSHOTS < <(find "$TEST_BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '*_*' -print | sort)
(( ${#OVERWRITE_SNAPSHOTS[@]} == 1 )) || fail "Expected exactly one overwrite snapshot, found ${#OVERWRITE_SNAPSHOTS[@]}"
OVERWRITE_SNAPSHOT="${OVERWRITE_SNAPSHOTS[0]}"
[[ -f "$OVERWRITE_SNAPSHOT/SNAPSHOT_COMPLETE" ]] || fail 'Overwrite snapshot lacks SNAPSHOT_COMPLETE marker.'
[[ -f "$OVERWRITE_SNAPSHOT/OVERWRITE_COMPLETE" ]] || fail 'Successful overwrite snapshot lacks OVERWRITE_COMPLETE marker.'
assert_manifest_line "$OVERWRITE_SNAPSHOT/manifest.tsv" $'EXISTING\tauthserver.conf'
assert_manifest_line "$OVERWRITE_SNAPSHOT/manifest.tsv" $'EXISTING\tmodules/playerbots.conf'
assert_manifest_line "$OVERWRITE_SNAPSHOT/manifest.tsv" $'EXISTING\tmodules/mod_ahbot.conf'
assert_manifest_line "$OVERWRITE_SNAPSHOT/manifest.tsv" $'NEW\tworldserver.conf'
assert_manifest_line "$OVERWRITE_SNAPSHOT/manifest.tsv" $'NEW\tmodules/future-module.conf'
assert_file_equals "$OVERWRITE_SNAPSHOT/files/authserver.conf" "$TEST_ROOT/original-authserver.conf" 'Snapshot did not preserve original authserver.conf'
assert_file_equals "$OVERWRITE_SNAPSHOT/files/modules/playerbots.conf" "$TEST_ROOT/original-playerbots.conf" 'Snapshot did not preserve original playerbots.conf'
[[ "$(stat -c '%a' "$TEST_ETC_DIR/authserver.conf")" == 600 ]] || fail 'Overwrite changed the existing authserver.conf permissions.'
printf '  PASS: all existing files were snapshotted; missing configs were created and recorded.\n'

printf '\n[4/9] Checking that the revert confirmation can be cancelled...\n'
if printf '1\nno\n' | run_revert 0 > "$TEST_ROOT/revert-cancel.log" 2>&1; then
    fail 'Revert unexpectedly accepted an invalid confirmation.'
fi
assert_file_equals "$TEST_ETC_DIR/authserver.conf" "$TEST_ETC_DIR/authserver.conf.dist" 'Cancelled revert changed authserver.conf'
assert_file_equals "$TEST_ETC_DIR/worldserver.conf" "$TEST_ETC_DIR/worldserver.conf.dist" 'Cancelled revert changed worldserver.conf'
printf '  PASS: invalid revert confirmation changed nothing.\n'

printf '\n[5/9] Running revert and checking restoration/removal behaviour...\n'
printf '1\nREVERT CONFIGS\n' | run_revert 0
assert_file_equals "$TEST_ETC_DIR/authserver.conf" "$TEST_ROOT/original-authserver.conf" 'Revert did not restore original authserver.conf'
assert_file_equals "$TEST_ETC_DIR/modules/playerbots.conf" "$TEST_ROOT/original-playerbots.conf" 'Revert did not restore original playerbots.conf'
assert_file_equals "$TEST_ETC_DIR/modules/mod_ahbot.conf" "$TEST_ROOT/original-mod_ahbot.conf" 'Revert did not restore original mod_ahbot.conf'
assert_file_missing "$TEST_ETC_DIR/worldserver.conf"
assert_file_missing "$TEST_ETC_DIR/modules/future-module.conf"
[[ "$(stat -c '%a' "$TEST_ETC_DIR/authserver.conf")" == 600 ]] || fail 'Revert did not restore authserver.conf permissions.'
printf '  PASS: existing configs restored and newly created configs removed.\n'

printf '\n[6/9] Checking the pre-revert safety snapshot...\n'
mapfile -t PRE_REVERT_SNAPSHOTS < <(find "$TEST_BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '*pre-revert*' -print | sort)
(( ${#PRE_REVERT_SNAPSHOTS[@]} == 1 )) || fail "Expected one pre-revert safety snapshot, found ${#PRE_REVERT_SNAPSHOTS[@]}"
PRE_REVERT_SNAPSHOT="${PRE_REVERT_SNAPSHOTS[0]}"
[[ -f "$PRE_REVERT_SNAPSHOT/SNAPSHOT_COMPLETE" ]] || fail 'Pre-revert snapshot lacks SNAPSHOT_COMPLETE marker.'
assert_manifest_line "$PRE_REVERT_SNAPSHOT/manifest.tsv" $'EXISTING\tworldserver.conf'
assert_manifest_line "$PRE_REVERT_SNAPSHOT/manifest.tsv" $'EXISTING\tmodules/future-module.conf'
assert_file_equals "$PRE_REVERT_SNAPSHOT/files/worldserver.conf" "$TEST_ETC_DIR/worldserver.conf.dist" 'Pre-revert snapshot did not preserve the pre-revert worldserver config'
assert_file_equals "$PRE_REVERT_SNAPSHOT/files/modules/future-module.conf" "$TEST_MODULE_SOURCE/mod-future/conf/future-module.conf.dist" 'Pre-revert snapshot did not preserve the pre-revert new module config'
printf '  PASS: current pre-revert state is preserved as a separate complete snapshot.\n'
[[ "$(stat -c '%a' "$TEST_BACKUP_ROOT")" == 700 ]] || fail 'Backup root is not private (expected mode 700).'
[[ "$(stat -c '%a' "$PRE_REVERT_SNAPSHOT")" == 700 ]] || fail 'Pre-revert snapshot directory is not private (expected mode 700).'

printf '\n[7/9] Checking that a damaged snapshot is rejected before any restore...\n'
cp "$OVERWRITE_SNAPSHOT/files/authserver.conf" "$TEST_ROOT/saved-overwrite-authserver.conf"
rm -- "$OVERWRITE_SNAPSHOT/files/authserver.conf"
if printf '2\nREVERT CONFIGS\n' | run_revert 0 > "$TEST_ROOT/revert-damaged-snapshot.log" 2>&1; then
    fail 'Revert unexpectedly accepted a snapshot with a missing saved file.'
fi
assert_file_equals "$TEST_ETC_DIR/authserver.conf" "$TEST_ROOT/original-authserver.conf" 'Rejected damaged snapshot changed authserver.conf'
mapfile -t PRE_REVERT_AFTER_REJECTION < <(find "$TEST_BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '*pre-revert*' -print)
(( ${#PRE_REVERT_AFTER_REJECTION[@]} == 1 )) || fail 'Damaged snapshot validation created an unnecessary safety snapshot.'
cp "$TEST_ROOT/saved-overwrite-authserver.conf" "$OVERWRITE_SNAPSHOT/files/authserver.conf"
printf '  PASS: incomplete snapshot was rejected before a restore or new snapshot.\n'

printf '\n[8/9] Checking that a pre-revert snapshot can itself be selected...\n'
# The pre-revert snapshot is newest and records the overwritten state. Applying
# it again should restore the template contents and recreate the two new files.
printf 'temporary post-revert edit\n' > "$TEST_ETC_DIR/authserver.conf"
printf '1\nREVERT CONFIGS\n' | run_revert 0
assert_file_equals "$TEST_ETC_DIR/authserver.conf" "$TEST_ETC_DIR/authserver.conf.dist" 'Applying pre-revert snapshot did not restore its authserver state'
assert_file_equals "$TEST_ETC_DIR/worldserver.conf" "$TEST_ETC_DIR/worldserver.conf.dist" 'Applying pre-revert snapshot did not recreate worldserver.conf'
assert_file_equals "$TEST_ETC_DIR/modules/future-module.conf" "$TEST_MODULE_SOURCE/mod-future/conf/future-module.conf.dist" 'Applying pre-revert snapshot did not recreate the new module config'
printf '  PASS: pre-revert safety snapshot is selectable and restores its recorded state.\n'

printf '\n[9/9] Final snapshot inventory...\n'
find "$TEST_BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -print | sort
printf '\nALL TESTS PASSED.\n'
printf 'Retained disposable test workspace: %s\n' "$TEST_ROOT"
printf 'No live AzerothCore configuration was read or changed.\n'
