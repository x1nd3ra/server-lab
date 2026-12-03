#!/usr/bin/env bash
# Tests acore-admin.bash with mock sudo, pgrep, tmux, cmake and nano, and real
# Git using local bare repositories. It never starts a server, builds anything,
# touches MySQL or reads the real /opt/azerothcore. The workspace is removed on
# success and kept on failure.
#
# To test another copy of the file (for example a scratch copy with a deliberate
# mistake), set ACORE_ADMIN_FILE=/path/to/acore-admin.bash.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ADMIN_FILE="${ACORE_ADMIN_FILE:-$(cd -- "$SCRIPT_DIR/.." && pwd)/acore-admin.bash}"

fail() {
    printf '\nTEST FAILED: %s\n' "$*" >&2
    printf 'Workspace kept at: %s\n' "${TEST_ROOT:-not-created}" >&2
    exit 1
}

[[ -r "$ADMIN_FILE" ]] || fail "acore-admin.bash is missing or not readable: $ADMIN_FILE"

STAGE=""
stage() { STAGE="$1"; printf 'Stage %s ... ' "$1"; }
pass() { printf 'PASS\n'; }

assert_contains() {
    [[ "$1" == *"$2"* ]] || fail "Stage $STAGE: $3. Expected to find: $2. Got: $1"
}
assert_not_contains() {
    [[ "$1" != *"$2"* ]] || fail "Stage $STAGE: $3. Did not expect: $2. Got: $1"
}
assert_eq() {
    [[ "$1" == "$2" ]] || fail "Stage $STAGE: $3. Expected '$2', got '$1'"
}
assert_rc() {
    [[ "$rc" == "$1" ]] || fail "Stage $STAGE: $2. Expected exit status $1, got $rc. Output: $out"
}
assert_rc_nonzero() {
    [[ "$rc" != 0 ]] || fail "Stage $STAGE: $1. Expected a non-zero exit status. Output: $out"
}
count_lines() { grep -c -- "$1" "$2" || true; }

# run_fn COMMAND...: run in a subshell, keep output and exit status.
run_fn() { out=$("$@" 2>&1) && rc=0 || rc=$?; }

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/acore-admin-test.XXXXXX")"
export TEST_LOG="$TEST_ROOT/calls.log"
export TEST_STATE="$TEST_ROOT/state"
TEST_BIN="$TEST_ROOT/bin"
mkdir -p "$TEST_BIN" "$TEST_STATE" "$TEST_ROOT/home" "$TEST_ROOT/scripts"
: > "$TEST_LOG"
log_clear() { : > "$TEST_LOG"; }

# Keep Git away from the real user's configuration.
export HOME="$TEST_ROOT/home"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

# ------------------------------------------------------------------ mocks ---
cat > "$TEST_BIN/sudo" <<'MOCK'
#!/usr/bin/env bash
# Mock sudo: records the target user, then runs the command. Standard input passes through.
user=""
while (( $# > 0 )); do
    case $1 in
        -u) user=$2; shift 2 ;;
        -H) shift ;;
        -v) printf 'sudo -v\n' >> "$TEST_LOG"; exit 0 ;;
        *) break ;;
    esac
done
printf 'sudo user=%s cmd=%s\n' "${user:-root}" "$*" >> "$TEST_LOG"
exec "$@"
MOCK

cat > "$TEST_BIN/pgrep" <<'MOCK'
#!/usr/bin/env bash
# Mock pgrep: a process is "running" when $TEST_STATE/running has a line "NAME PID".
name=${*: -1}
user=""
for ((i = 1; i <= $#; i++)); do
    [[ ${!i} == -u ]] && { j=$((i + 1)); user=${!j}; }
done
[[ -n $user ]] && printf 'pgrep user=%s name=%s\n' "$user" "$name" >> "$TEST_LOG"
[[ -f $TEST_STATE/running ]] || exit 1
while read -r proc pid; do
    if [[ $proc == "$name" ]]; then
        printf '%s\n' "$pid"
        exit 0
    fi
done < "$TEST_STATE/running"
exit 1
MOCK

cat > "$TEST_BIN/tmux" <<'MOCK'
#!/usr/bin/env bash
# Mock tmux: records every call. send-keys to a pane "stops" its server.
printf 'tmux %s\n' "$*" >> "$TEST_LOG"
case $1 in
    has-session) [[ -f $TEST_STATE/has-session ]]; exit ;;
    new-session)
        [[ ! -f $TEST_STATE/dead-pane ]] || exit 0
        case $* in
            *worldserver*) echo 'worldserver 4242' >> "$TEST_STATE/running" ;;
            *authserver*) echo 'authserver 4343' >> "$TEST_STATE/running" ;;
        esac
        ;;
    capture-pane) printf 'fixture startup failed\n' ;;
    list-panes)
        if [[ $* == *pane_dead* ]]; then
            if [[ -f $TEST_STATE/dead-pane ]]; then printf '1\n'; else printf '0\n'; fi
            exit
        fi
        case $* in
            *world*) printf '%%1 4242 /dev/pts/1\n' ;;
            *auth*) printf '%%2 4343 /dev/pts/2\n' ;;
        esac
        ;;
    send-keys)
        case $* in
            *"-t %1"*) sed -i '/^worldserver /d' "$TEST_STATE/running" ;;
            *"-t %2"*) sed -i '/^authserver /d' "$TEST_STATE/running" ;;
        esac
        ;;
esac
exit 0
MOCK

cat > "$TEST_BIN/ps" <<'MOCK'
#!/usr/bin/env bash
case $2 in
    4242) echo '100 4242 4242 pts/1' ;;
    4343) echo '100 4343 4343 pts/2' ;;
    *) exit 1 ;;
esac
MOCK

cat > "$TEST_BIN/cmake" <<'MOCK'
#!/usr/bin/env bash
# Mock cmake: records the call. Fails when $TEST_STATE/cmake-fail-on holds a word that is in the arguments.
printf 'cmake %s\n' "$*" >> "$TEST_LOG"
if [[ -f $TEST_STATE/cmake-fail-on ]]; then
    word=$(<"$TEST_STATE/cmake-fail-on")
    [[ " $* " == *" $word "* ]] && exit 1
fi
exit 0
MOCK

cat > "$TEST_BIN/nano" <<'MOCK'
#!/usr/bin/env bash
printf 'nano %s\n' "$*" >> "$TEST_LOG"
MOCK
chmod +x "$TEST_BIN"/*
export PATH="$TEST_BIN:$PATH"

# --------------------------------------------------------------- settings ---
# Test settings; the file must honour them.
export ACORE_USER=testsvc
export ACORE_ROOT="$TEST_ROOT/acore"
export ACORE_BACKUP_DIR="$TEST_ROOT/backups"
export ACORE_SCRIPT_DIR="$TEST_ROOT/scripts"
mkdir -p "$ACORE_ROOT/src/modules" "$ACORE_ROOT/env/dist/etc/modules" "$ACORE_ROOT/build"

# ------------------------------------------------------------------ Stage a ---
stage "a: settings can be overridden and the file can be sourced again"
defaults=$(env -i PATH="$PATH" HOME="$HOME" bash -c \
    "source '$ADMIN_FILE'; printf '%s|%s|%s|%s|%s|%s|%s' \
    \"\$ACORE_USER\" \"\$ACORE_ROOT\" \"\$ACORE_BACKUP_DIR\" \"\$ACORE_SCRIPT_DIR\" \
    \"\$ACORE_BUILD_JOBS\" \"\$ACORE_AUTH_SESSION\" \"\$ACORE_WORLD_SESSION\"")
assert_eq "$defaults" \
    "azerothcore|/opt/azerothcore|/srv/backups/azerothcore|/usr/local/lib/server-lab/wow|2|wow-auth|wow-world" \
    "default settings"
overridden=$(env -i PATH="$PATH" HOME="$HOME" ACORE_USER=bob ACORE_BUILD_JOBS=7 bash -c \
    "source '$ADMIN_FILE'; source '$ADMIN_FILE'; printf '%s|%s' \"\$ACORE_USER\" \"\$ACORE_BUILD_JOBS\"")
assert_eq "$overridden" "bob|7" "overrides survive being sourced twice"
flags=$(env -i PATH="$PATH" HOME="$HOME" bash -c "source '$ADMIN_FILE'; printf '%s' \"\$-\"")
assert_not_contains "$flags" "e" "sourcing must not turn on errexit"
assert_not_contains "$flags" "u" "sourcing must not turn on nounset"
kept=$(env -i PATH="$PATH" HOME="$HOME" bash -c \
    "shopt -s expand_aliases; wow-pb() { :; }; alias wow-ah=true; alias wow-tm=false; source '$ADMIN_FILE'; \
     declare -F wow-pb >/dev/null && printf 'function-kept '; alias wow-ah >/dev/null 2>&1 && printf 'alias-kept '; alias wow-tm >/dev/null && printf 'tm-kept'; true")
assert_eq "$kept" "function-kept alias-kept tm-kept" "the reader's own shortcuts survive sourcing"
stale=$(env -i PATH="$PATH" HOME="$HOME" bash -c \
    "shopt -s expand_aliases; alias wow-start=true; source '$ADMIN_FILE'; \
     alias wow-start >/dev/null 2>&1 && printf 'alias-left'; type -t wow-start")
assert_eq "$stale" "function" "an old alias that hides a command is removed"
# shellcheck source=/dev/null
source "$ADMIN_FILE"
pass

# ------------------------------------------------------------------ Git setup ---
REMOTES="$TEST_ROOT/remotes"
mkdir -p "$REMOTES"
make_remote() {   # make_remote NAME: bare remote with one commit
    local name=$1 seed="$TEST_ROOT/seed-$1"
    git init -q --bare -b main "$REMOTES/$name.git"
    git init -q -b main "$seed"
    printf 'first\n' > "$seed/file.txt"
    [[ $name == core ]] && printf '/modules/\n' > "$seed/.gitignore"
    git -C "$seed" add -A
    git -C "$seed" commit -q -m "first commit of $name"
    git -C "$seed" remote add origin "$REMOTES/$name.git"
    git -C "$seed" push -q origin main
}
push_commit() {   # push_commit NAME MESSAGE: a new commit on the remote
    local seed="$TEST_ROOT/seed-$1"
    printf '%s\n' "$2" >> "$seed/file.txt"
    git -C "$seed" commit -q -am "$2"
    git -C "$seed" push -q origin main
}
for repo in core mod-alpha mod-beta; do make_remote "$repo"; done
git clone -q "$REMOTES/core.git" "$ACORE_ROOT/src-core-tmp"
rm -rf "$ACORE_ROOT/src"
mv "$ACORE_ROOT/src-core-tmp" "$ACORE_ROOT/src"
mkdir -p "$ACORE_ROOT/src/modules/not-a-repo"
git clone -q "$REMOTES/mod-alpha.git" "$ACORE_ROOT/src/modules/mod-alpha"
git clone -q "$REMOTES/mod-beta.git" "$ACORE_ROOT/src/modules/mod-beta"
printf 'plain folder\n' > "$ACORE_ROOT/src/modules/not-a-repo/readme.txt"

# ------------------------------------------------------------------ Stage b ---
stage "b: wow-update lists the core and every Git module, skips other folders"
run_fn wow-update
assert_rc 0 "all repositories are up to date"
assert_contains "$out" "== core" "core is listed"
assert_contains "$out" "== mod-alpha" "first module is listed"
assert_contains "$out" "== mod-beta" "second module is listed"
assert_contains "$out" "== not-a-repo" "plain folder is listed"
assert_contains "$out" "Skipped: not a Git checkout." "plain folder is skipped"
assert_eq "$(grep -c 'Up to date\.' <<< "$out")" "3" "three repositories are up to date"
assert_contains "$out" "## main...origin/main" "git status is shown"
push_commit mod-alpha "upstream change in alpha"
run_fn wow-update
assert_rc 0 "an incoming commit is not an error"
assert_contains "$out" "Incoming commits (newest 5):" "incoming commits are announced"
assert_contains "$out" "upstream change in alpha" "the incoming commit is shown"
assert_eq "$(grep -c 'Up to date\.' <<< "$out")" "2" "the other two stay up to date"
assert_contains "$(<"$TEST_LOG")" "sudo user=testsvc cmd=bash -s" "the preview runs as the service account"
git -C "$ACORE_ROOT/src/modules/mod-alpha" merge -q --ff-only origin/main
pass

# ------------------------------------------------------------------ Stage c ---
stage "c: wow-updatemods does not preview the core"
run_fn wow-updatemods
assert_rc 0 "modules are up to date"
assert_not_contains "$out" "== core" "core is not listed"
assert_contains "$out" "== mod-alpha" "module is listed"
assert_contains "$out" "== mod-beta" "module is listed"
pass

# ------------------------------------------------------------------ Stage d ---
stage "d: one broken repository does not stop the others"
git -C "$ACORE_ROOT/src/modules/mod-alpha" remote set-url origin "$TEST_ROOT/does-not-exist.git"
run_fn wow-update
assert_rc 1 "a failed fetch makes the exit status 1"
assert_contains "$out" "ERROR: git fetch failed." "the failure is reported"
assert_contains "$out" "== mod-beta" "the next repository is still checked"
assert_contains "$out" "Up to date." "the other repositories are still checked"
assert_eq "$(grep -c 'ERROR' <<< "$out")" "1" "exactly one error"
git -C "$ACORE_ROOT/src/modules/mod-alpha" remote set-url origin "$REMOTES/mod-alpha.git"
git -C "$ACORE_ROOT/src/modules/mod-beta" checkout -q -b local-only
run_fn wow-update
assert_rc 1 "a branch without an upstream makes the exit status 1"
assert_contains "$out" "ERROR: no upstream branch is set" "missing upstream is reported"
git -C "$ACORE_ROOT/src/modules/mod-beta" checkout -q main
run_fn wow-update
assert_rc 0 "back to a clean state"
# Real repositories for discovery and fetch. Inject a read failure in just one.
export TEST_REAL_GIT
TEST_REAL_GIT=$(command -v git)
cat > "$TEST_BIN/git" <<'MOCK'
#!/usr/bin/env bash
if [[ $2 == modules/mod-alpha && $3 == "$TEST_GIT_FAIL" ]]; then exit 1; fi
exec "$TEST_REAL_GIT" "$@"
MOCK
chmod +x "$TEST_BIN/git"
for subcommand in status log; do
    TEST_GIT_FAIL=$subcommand run_fn wow-update
    assert_rc 1 "$subcommand failure propagates"
    assert_contains "$out" "ERROR: git $subcommand failed." "failed command is named"
    assert_contains "$out" "== mod-beta" "later modules are still checked"
    assert_eq "$(grep -c 'Up to date' <<< "$out")" "2" "only successful checks claim up to date"
done
rm "$TEST_BIN/git"
pass

stage "pull: exact scope and fast-forward updates in disposable checkouts"
core="$ACORE_ROOT/src"
alpha="$core/modules/mod-alpha"
beta="$core/modules/mod-beta"
core_before=$(git -C "$core" rev-parse HEAD)
alpha_before=$(git -C "$alpha" rev-parse HEAD)
for name in core mod-alpha mod-beta; do push_commit "$name" "pull fixture $name"; done
run_fn wow-update
assert_rc 0 "preview with incoming commits"
assert_eq "$(git -C "$core" rev-parse HEAD)" "$core_before" "preview preserves HEAD"
run_fn wow-update-pull core
assert_rc 0 "core-only fast-forward"
assert_eq "$(git -C "$core" rev-parse HEAD)" "$(git -C "$TEST_ROOT/seed-core" rev-parse HEAD)" "core advanced"
assert_eq "$(git -C "$alpha" rev-parse HEAD)" "$alpha_before" "module untouched"
run_fn wow-update-pull module mod-beta
assert_rc 0 "single module fast-forward"
assert_eq "$(git -C "$beta" rev-parse HEAD)" "$(git -C "$TEST_ROOT/seed-mod-beta" rev-parse HEAD)" "selected module advanced"
assert_eq "$(git -C "$alpha" rev-parse HEAD)" "$alpha_before" "other module untouched"
run_fn wow-update-pull module mod-beta
assert_rc 0 "repeat pull"
assert_contains "$out" "Repositories advanced: 0" "repeat is a no-op"
run_fn wow-update-pull
assert_rc 2 "scope required"
run_fn wow-update-pull module ../core
assert_rc 2 "only immediate module names accepted"
for name in missing not-a-repo; do
    run_fn wow-update-pull module "$name"
    assert_rc 1 "invalid individual checkout"
done
pass

stage "pull: local changes, divergence, failed upstream and partial results"
push_commit mod-beta "second beta change"
for dirty in untracked tracked staged; do
    case $dirty in
        untracked) printf 'keep\n' > "$alpha/local" ;;
        tracked) printf 'keep\n' >> "$alpha/file.txt" ;;
        staged) git -C "$alpha" add file.txt ;;
    esac
    run_fn wow-update-pull modules
    assert_rc 1 "refuse $dirty change"
    assert_contains "$out" 'update failed for mod-alpha' "failed checkout named"
    assert_eq "$(git -C "$alpha" rev-parse HEAD)" "$alpha_before" "dirty checkout untouched"
    if [[ $dirty == untracked ]]; then
        assert_contains "$out" 'Update incomplete. Repositories advanced: 1' "partial update reported"
        assert_eq "$(cat "$alpha/local")" keep "untracked content preserved"
        assert_eq "$(git -C "$beta" rev-parse HEAD)" "$(git -C "$TEST_ROOT/seed-mod-beta" rev-parse HEAD)" "later module advanced"
        rm "$alpha/local"
    else
        assert_eq "$(tail -1 "$alpha/file.txt")" keep "edit preserved"
    fi
done
git -C "$alpha" commit -qm 'local work'
local_commit=$(git -C "$alpha" rev-parse HEAD)
run_fn wow-update-pull module mod-alpha
assert_rc 1 "diverged branches refused"
assert_eq "$(git -C "$alpha" rev-parse HEAD)" "$local_commit" "local commit preserved"
git -C "$alpha" switch -q --detach
run_fn wow-update-pull module mod-alpha
assert_rc 1 "detached HEAD refused"
git -C "$alpha" switch -qc no-upstream
run_fn wow-update-pull module mod-alpha
assert_rc 1 "missing upstream refused"
git -C "$alpha" switch -q main
git -C "$alpha" remote set-url origin "$TEST_ROOT/missing.git"
run_fn wow-update-pull module mod-alpha
assert_rc 1 "unavailable remote refused"
assert_eq "$(git -C "$alpha" rev-parse HEAD)" "$local_commit" "failed fetch preserves local HEAD"
git -C "$alpha" remote set-url origin "$REMOTES/mod-alpha.git"
run_fn wow-update-pull modules
assert_contains "$out" 'Skipped: not a Git checkout.' "plain folder skipped"
pass

stage "pull: protect ignored paths, active Git operations and a deleted upstream"
seed="$TEST_ROOT/seed-mod-beta"
printf 'upstream copy\n' > "$seed/generated.txt"
git -C "$seed" add generated.txt
git -C "$seed" commit -qm 'track a previously ignored file'
git -C "$seed" push -q origin main
printf 'generated.txt\n' >> "$beta/.git/info/exclude"
printf 'keep local copy\n' > "$beta/generated.txt"
before=$(git -C "$beta" rev-parse HEAD)
run_fn wow-update-pull module mod-beta
assert_rc 1 "ignored file collision refused"
assert_eq "$(cat "$beta/generated.txt")" "keep local copy" "ignored file preserved"
assert_eq "$(git -C "$beta" rev-parse HEAD)" "$before" "collision preserves HEAD"
rm "$beta/generated.txt"
git -C "$beta" bisect start
run_fn wow-update-pull module mod-beta
assert_rc 1 "active bisect refused"
git -C "$beta" bisect reset
git -C "$seed" push -q origin main:temporary
git -C "$beta" fetch -q origin
git -C "$beta" branch -qu origin/temporary
git -C "$seed" push -q origin --delete temporary
run_fn wow-update-pull module mod-beta
assert_rc 1 "deleted upstream refused despite a cached tracking ref"
assert_eq "$(git -C "$beta" rev-parse HEAD)" "$before" "stale ref not merged"
pass

# ------------------------------------------------------------------ Stage e ---
stage "e: wow-conf lists, opens by name, and reports ambiguity"
ETC="$ACORE_ROOT/env/dist/etc"
mkdir -p "$ETC/modules/sub"
for f in worldserver authserver modules/alpha modules/alpha-extra modules/beta modules/sub/deep; do
    : > "$ETC/$f.conf"
done
: > "$ETC/worldserver.conf.dist"
: > "$ETC/modules/beta.conf.dist"
log_clear
run_fn wow-conf
assert_rc 0 "listing works"
assert_contains "$out" "worldserver" "worldserver listed"
assert_contains "$out" "authserver" "authserver listed"
assert_contains "$out" "modules/alpha" "module config listed"
assert_contains "$out" "modules/alpha-extra" "module config listed"
assert_contains "$out" "modules/beta" "module config listed"
assert_not_contains "$out" ".dist" "template files are not listed"
assert_not_contains "$out" "deep" "files deeper than two levels are not listed"
assert_eq "$(count_lines "^nano " "$TEST_LOG")" "0" "listing does not open an editor"
log_clear
run_fn wow-conf worldserver
assert_rc 0 "exact name"
assert_contains "$(<"$TEST_LOG")" "nano $ETC/worldserver.conf" "worldserver.conf is opened"
assert_contains "$(<"$TEST_LOG")" "sudo user=testsvc" "the editor runs as the service account"
log_clear
run_fn wow-cfg-world
assert_contains "$(<"$TEST_LOG")" "nano $ETC/worldserver.conf" "wow-cfg-world opens worldserver.conf"
log_clear
touch "$ETC/modules/playerbots.conf"
run_fn wow-cfg-auth
assert_contains "$(<"$TEST_LOG")" "nano $ETC/authserver.conf" "auth config"
run_fn wow-cfg-pb
assert_contains "$(<"$TEST_LOG")" "nano $ETC/modules/playerbots.conf" "bot config"
log_clear
run_fn wow-conf alpha
assert_rc 0 "an exact name wins over a partial match"
assert_contains "$(<"$TEST_LOG")" "nano $ETC/modules/alpha.conf" "alpha.conf is opened"
assert_eq "$(count_lines "^nano " "$TEST_LOG")" "1" "only one file is opened"
log_clear
run_fn wow-conf bet
assert_rc 0 "a unique partial name opens"
assert_contains "$(<"$TEST_LOG")" "nano $ETC/modules/beta.conf" "beta.conf is opened"
log_clear
run_fn wow-conf beta.conf
assert_rc 0 "a typed .conf suffix is accepted"
assert_contains "$(<"$TEST_LOG")" "nano $ETC/modules/beta.conf" "beta.conf is opened"
log_clear
run_fn wow-conf alph
assert_rc 1 "an ambiguous partial name fails"
assert_contains "$out" "matches more than one file" "ambiguity is explained"
assert_contains "$out" "modules/alpha-extra" "candidates are listed"
assert_eq "$(count_lines "^nano " "$TEST_LOG")" "0" "no editor opens when ambiguous"
run_fn wow-conf zzz
assert_rc 1 "no match fails"
assert_contains "$out" 'No configuration file matches "zzz"' "no-match message"
pass

# ------------------------------------------------------------------ Stage f ---
stage "f: wow-build and wow-compile"
SRC="$ACORE_ROOT/src"; BUILD="$ACORE_ROOT/build"
: > "$TEST_STATE/running"
log_clear
run_fn wow-build
assert_rc 1 "refuses when no configured build exists"
assert_contains "$out" "No configured build found" "first-build refusal message"
assert_eq "$(count_lines "^cmake " "$TEST_LOG")" "0" "nothing runs without a configured build"
run_fn wow-compile
assert_rc 1 "wow-compile also refuses without a configured build"
: > "$BUILD/CMakeCache.txt"
log_clear
run_fn wow-build
assert_rc 0 "default build"
cm=$(grep '^cmake ' "$TEST_LOG")
assert_eq "$cm" "cmake -S $SRC -B $BUILD
cmake --build $BUILD --parallel 2
cmake --install $BUILD" "configure, build, install, in that order, with the default jobs"
assert_eq "$(count_lines 'sudo user=testsvc cmd=cmake' "$TEST_LOG")" "3" "all three steps run as the service account"
log_clear
run_fn wow-build 3
assert_contains "$(<"$TEST_LOG")" "cmake --build $BUILD --parallel 3" "explicit jobs"
assert_not_contains "$(<"$TEST_LOG")" "--clean-first" "wow-build never cleans"
log_clear
ACORE_BUILD_JOBS=5 run_fn wow-build
assert_contains "$(<"$TEST_LOG")" "--parallel 5" "the ACORE_BUILD_JOBS setting is the default"
for cmd in wow-build wow-compile; do
    log_clear
    run_fn "$cmd" ""
    assert_rc 1 "$cmd rejects an explicitly empty job count"
    assert_eq "$(count_lines "^cmake " "$TEST_LOG")" "0" "no build for empty job count"
done
for bad in 0 abc -1 1.5 "1 2"; do
    log_clear
    # shellcheck disable=SC2086
    run_fn wow-build $bad
    assert_rc 1 "bad JOBS '$bad' is rejected"
    assert_contains "$out" "Usage: wow-build [JOBS]" "usage is shown for '$bad'"
    assert_eq "$(count_lines "^cmake " "$TEST_LOG")" "0" "nothing runs for '$bad'"
done
log_clear
run_fn wow-compile
assert_contains "$(<"$TEST_LOG")" "cmake --build $BUILD --parallel 2 --clean-first" "wow-compile cleans first"
log_clear
run_fn wow-compile 4
assert_contains "$(<"$TEST_LOG")" "cmake --build $BUILD --parallel 4 --clean-first" "wow-compile takes JOBS"
run_fn wow-compile x
assert_rc 1 "wow-compile rejects bad JOBS"
assert_contains "$out" "Usage: wow-compile [JOBS]" "usage names wow-compile"
for running in worldserver authserver; do
    printf '%s 999\n' "$running" > "$TEST_STATE/running"
    log_clear
    run_fn wow-build
    assert_rc 1 "refuses while $running runs"
    assert_contains "$out" "Stop AzerothCore before rebuilding" "refusal message for $running"
    assert_eq "$(count_lines "^cmake " "$TEST_LOG")" "0" "no build while $running runs"
done
: > "$TEST_STATE/running"
printf -- '--build\n' > "$TEST_STATE/cmake-fail-on"
log_clear
run_fn wow-build
assert_rc_nonzero "a failed build step fails the command"
assert_not_contains "$(<"$TEST_LOG")" "cmake --install" "install does not run after a failed build"
rm -f "$TEST_STATE/cmake-fail-on"
printf -- '-S\n' > "$TEST_STATE/cmake-fail-on"
log_clear
run_fn wow-build
assert_rc_nonzero "a failed configure step fails the command"
assert_eq "$(count_lines "^cmake " "$TEST_LOG")" "1" "only configure ran"
rm -f "$TEST_STATE/cmake-fail-on"
pass

# ------------------------------------------------------------------ Stage g ---
stage "g: archive and configuration wrappers use the installed scripts"
log_clear
for cmd in wow-backup wow-backup-full wow-restore wow-config-update wow-config-overwrite wow-config-revert; do
    run_fn "$cmd"
    assert_rc 1 "$cmd fails when its script is not installed"
    assert_contains "$out" "Script missing: $ACORE_SCRIPT_DIR/" "$cmd names the missing script"
    assert_contains "$out" "install chapter, step 2 (Install the server shortcuts)" "$cmd points to the installation step"
done
assert_eq "$(count_lines '^sudo' "$TEST_LOG")" "0" "nothing runs through sudo when a script is missing"
for s in wow-backup.sh wow-restore.sh wow-config-update.sh wow-config-overwrite.sh wow-config-revert.sh; do
    cat > "$ACORE_SCRIPT_DIR/$s" <<'FAKE'
read -r -t 1 line || line=none
printf 'RAN=%s ARGS=%s ACORE_DIR=%s ACORE_SOURCE_DIR=%s WOW_BACKUP_DIR=%s STDIN=%s\n' \
    "${0##*/}" "$*" "${ACORE_DIR:-}" "${ACORE_SOURCE_DIR:-}" "${WOW_BACKUP_DIR:-}" "$line"
FAKE
done
log_clear
NO_COLOR=1 run_fn wow-backup <<< ""
assert_contains "$out" "RAN=wow-backup.sh" "wow-backup runs its script"
assert_contains "$out" "ACORE_DIR=$ACORE_ROOT" "ACORE_DIR is passed"
assert_contains "$out" "WOW_BACKUP_DIR=$ACORE_BACKUP_DIR" "WOW_BACKUP_DIR is passed"
assert_contains "$(<"$TEST_LOG")" "sudo user=root cmd=env" "archive scripts run as root"
assert_contains "$(<"$TEST_LOG")" "env NO_COLOR=1" "archive wrapper passes NO_COLOR through sudo"
run_fn wow-backup-full <<< ""
assert_contains "$out" "ARGS=--full" "wow-backup-full passes --full"
run_fn wow-restore --check <<< ""
assert_contains "$out" "RAN=wow-restore.sh" "wow-restore runs its script"
assert_contains "$out" "ARGS=--check" "wow-restore passes its argument"
log_clear
WOW_STANDARD_DBS='lab_auth lab_chars' WOW_FULL_DBS='lab_auth lab_world' run_fn wow-restore --check <<< ""
assert_contains "$(<"$TEST_LOG")" 'WOW_STANDARD_DBS=lab_auth lab_chars' 'custom Standard scope crosses sudo'
assert_contains "$(<"$TEST_LOG")" 'WOW_FULL_DBS=lab_auth lab_world' 'custom Full scope crosses sudo'
for cmd in wow-config-update wow-config-overwrite wow-config-revert; do
    log_clear
    NO_COLOR=1 run_fn "$cmd" <<< "typed answer"
    assert_contains "$(<"$TEST_LOG")" "env NO_COLOR=1" "$cmd passes NO_COLOR through sudo"
    assert_rc 0 "$cmd runs"
    assert_contains "$out" "RAN=$cmd.sh" "$cmd runs its own script"
    assert_contains "$out" "ACORE_DIR=$ACORE_ROOT" "$cmd gets ACORE_DIR"
    assert_contains "$out" "ACORE_SOURCE_DIR=$ACORE_ROOT/src" "$cmd gets ACORE_SOURCE_DIR"
    assert_contains "$out" "STDIN=typed answer" "$cmd keeps standard input for prompts"
    assert_contains "$(<"$TEST_LOG")" "sudo user=testsvc cmd=env" "$cmd runs as the service account"
done
pass

# ------------------------------------------------------------------ Stage i ---
stage "i: session names, start and orderly stop use the settings"
log_clear
run_fn wow-world
assert_contains "$(<"$TEST_LOG")" "tmux attach -t =wow-world" "wow-world attaches to the world session"
run_fn wow-auth
assert_contains "$(<"$TEST_LOG")" "tmux attach -t =wow-auth" "wow-auth attaches to the auth session"
log_clear
ACORE_WORLD_SESSION=custom-world run_fn wow-world
assert_contains "$(<"$TEST_LOG")" "tmux attach -t =custom-world" "the world session name is a setting"
log_clear
bin="$ACORE_ROOT/env/dist/bin"
mkdir -p "$bin"
for server in auth world; do
    binary="$bin/${server}server"
    log_clear
    run_fn "wow-start-$server"
    assert_rc 1 "individual start rejects its missing executable"
    assert_contains "$out" "$binary" "missing executable is named"
    assert_not_contains "$(<"$TEST_LOG")" "tmux new-session" "nothing launched"

    touch "$binary"
    chmod +x "$binary"
    : > "$TEST_STATE/running"
    log_clear
    run_fn "wow-start-$server"
    assert_rc 0 "individual start"
    assert_eq "$(count_lines '^tmux new-session' "$TEST_LOG")" "1" "only one launch"
    assert_contains "$(<"$TEST_LOG")" "/${server}server --config" "requested server"
    rm "$binary"
done
touch "$bin/authserver"
chmod +x "$bin/authserver"
for problem in missing non-executable; do
    if [[ $problem == non-executable ]]; then touch "$bin/worldserver"; fi
    : > "$TEST_STATE/running"
    log_clear
    run_fn wow-start
    assert_rc 1 "combined start rejects a $problem worldserver"
    assert_contains "$out" "$bin/worldserver" "worldserver path is named"
    assert_not_contains "$(<"$TEST_LOG")" "tmux new-session" "authserver was not launched"
done
chmod +x "$bin/worldserver"
: > "$TEST_STATE/running"
log_clear
run_fn wow-start
assert_rc 0 "wow-start"
assert_contains "$(<"$TEST_LOG")" 'remain-on-exit failed' "early failure output is retained"
RT="$ACORE_ROOT/env/dist"
assert_contains "$(<"$TEST_LOG")" "tmux new-session -d -s wow-auth -c $RT/bin" "auth launch directory"
assert_contains "$(<"$TEST_LOG")" "$RT/bin/authserver --config $RT/etc/authserver.conf" "authserver launch"
assert_contains "$(<"$TEST_LOG")" "tmux new-session -d -s wow-world -c $RT/bin" "world launch directory"
assert_contains "$(<"$TEST_LOG")" "$RT/bin/worldserver --config $RT/etc/worldserver.conf" "worldserver launch"
printf 'worldserver 4242\nauthserver 4343\n' > "$TEST_STATE/running"
log_clear
run_fn wow-stop
assert_rc 0 "wow-stop"
assert_contains "$out" "authserver and worldserver are stopped." "completion line"
assert_contains "$(<"$TEST_LOG")" "tmux send-keys -t %1 C-u server shutdown 20 Enter" "orderly shutdown typed into the world pane"
assert_contains "$(<"$TEST_LOG")" "tmux send-keys -t %2 C-c" "Ctrl+C sent to the auth pane"
assert_contains "$(<"$TEST_LOG")" "pgrep user=testsvc name=worldserver" "process checks use the service account setting"
: > "$TEST_STATE/running"
touch "$TEST_STATE/dead-pane"
run_fn wow-start-world
assert_rc 1 "a newly dead pane is reported as a launch failure"
assert_contains "$out" "fixture startup failed" "recent console output is printed"
assert_contains "$out" "close this dead session" "retry guidance is printed"
touch "$TEST_STATE/has-session"
log_clear
run_fn wow-start-world
assert_rc 1 "a retained pane blocks retry until inspected"
assert_contains "$out" "fixture startup failed" "retained console is captured on retry"
assert_not_contains "$(<"$TEST_LOG")" "tmux new-session" "nothing is restarted"
assert_not_contains "$(<"$TEST_LOG")" "tmux kill-session" "nothing is destroyed"
rm "$TEST_STATE/dead-pane" "$TEST_STATE/has-session"
pass

# ------------------------------------------------------------------ Stage h ---
stage "h: rule enforcement - no module names in acore-admin.bash"
check_no_module_names() {   # check_no_module_names FILE: fails if a module name is present
    ! grep -iE 'mod-|playerbots|ahbot|transmog' "$1" | grep -vFx -e 'wow-cfg-pb() { _acore_edit_config modules/playerbots.conf; }' -e "    printf '              %s\\n' 'Edit the Playerbots config'"
}
if ! check_no_module_names "$ADMIN_FILE"; then
    fail "Stage $STAGE: $ADMIN_FILE names a module. Discover modules from the filesystem instead."
fi
mutant="$TEST_ROOT/acore-admin-mutant.bash"
cp -- "$ADMIN_FILE" "$mutant"
printf 'wow-pb() { wow-conf mod-playerbots; }\n' >> "$mutant"
if check_no_module_names "$mutant" >/dev/null; then
    fail "Stage $STAGE: the check did not catch a deliberately added module name."
fi
pass

printf '\nAll stages passed.\n'
rm -rf -- "$TEST_ROOT"
