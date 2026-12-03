#!/usr/bin/env bash
# Uses real tmux, pgrep and ps with disposable stand-ins. Run on an idle test host.
set -euo pipefail
for cmd in tmux pgrep ps; do command -v "$cmd" >/dev/null; done
if pgrep -x authserver >/dev/null || pgrep -x worldserver >/dev/null; then
    echo 'A server process exists. Run this test on an idle disposable host.' >&2
    exit 1
fi
root=$(mktemp -d)
socket=$root/tmux.sock
mux() { tmux -f /dev/null -S "$socket" "$@"; }
cleanup() {
    local status=$?
    if (( status != 0 )); then
        printf 'Fixture events at failure:\n' >&2
        cat "$root/acore/env/dist/bin/events" >&2 2>/dev/null || :
        mux list-panes -a -F '#{session_name} #{pane_pid} #{pane_tty} dead=#{pane_dead} command=#{pane_current_command}' >&2 || :
        ps -C authserver,worldserver -o pid,ppid,pgid,tpgid,stat,tty,args >&2 || :
    fi
    mux kill-server 2>/dev/null || true
    rm -rf -- "$root"
}
trap cleanup EXIT
ACORE_ROOT="$root/acore"
ACORE_USER=$(id -un)
export ACORE_AUTH_SESSION=test-auth
export ACORE_WORLD_SESSION=test-world
# shellcheck source=/dev/null
source "$(dirname -- "$0")/../acore-admin.bash"
sudo() {
    [[ $1 != -v ]] || return 0
    [[ $1 == -u && $2 == "$ACORE_USER" && $3 == -H ]] || return 1
    shift 3
    case $1 in
        test) "$@" ;;
        tmux) shift; mux "$@" ;;
        *) return 1 ;;
    esac
}
bin=$ACORE_ROOT/env/dist/bin
mkdir -p "$bin"
cat > "$bin/authserver" <<'SERVER'
#!/bin/bash
name=${0##*/}
bin=${0%/*}
if [[ -e "$bin/fail-$name" ]]; then
    echo 'fixture startup failed'
    exit 1
fi
trap 'echo "$name interrupt" >> "$bin/events"; exit 0' INT
echo "$name started" >> "$bin/events"
while IFS= read -r line; do
    echo "$name $line" >> "$bin/events"
    [[ $line != 'server shutdown 20' ]] || exit 0
done
SERVER
chmod +x "$bin/authserver"
cp "$bin/authserver" "$bin/worldserver"

expect_failure() {
    if "$@" > "$root/output" 2>&1; then
        echo "Expected failure from $*" >&2
        exit 1
    fi
}
wait_for() {
    local n
    for ((n=0; n<100; n++)); do
        if "$@" >/dev/null 2>&1; then return 0; fi
        sleep 0.05
    done
    echo "Timed out waiting for $*" >&2
    return 1
}
shell_session() { mux new-session -d -s "$1" -c "$bin" bash --noprofile --norc -i; }
check_stop() {
    wow-stop
    grep -Fx 'worldserver server shutdown 20' "$bin/events"
    grep -Fx 'authserver interrupt' "$bin/events"
    local stopped
    stopped=$(grep -E ' (server shutdown 20|interrupt)$' "$bin/events")
    [[ $stopped == $'worldserver server shutdown 20\nauthserver interrupt' ]]
}
wow-start > "$root/output"
grep -Fx 'Launch submitted: test-auth' "$root/output"
grep -Fx 'Launch submitted: test-world' "$root/output"
grep -Fx 'Inspect startup with wow-world.' "$root/output"
wow-start > "$root/output"
grep -Fx 'Already running: worldserver in test-world.' "$root/output"
check_stop

: > "$bin/events"
shell_session test-auth
shell_session test-world
expect_failure wow-start
grep -F 'idle shell you opened' "$root/output"
touch "$bin/fail-authserver"
mux send-keys -t test-auth './authserver' Enter
visible_error() { mux capture-pane -pt test-auth | grep -F "fixture startup failed"; }
wait_for visible_error
rm "$bin/fail-authserver"
mux send-keys -t test-auth './authserver' Enter
mux send-keys -t test-world './worldserver' Enter
wait_for grep -Fx 'worldserver started' "$bin/events"
wait_for grep -Fx 'authserver started' "$bin/events"
wow-start
check_stop
mux has-session -t =test-world
mux has-session -t =test-auth

# An extra pane makes targeting ambiguous even when the server is in the first.
mux send-keys -t test-world './worldserver' Enter
wait_for _acore_server_pane test-world worldserver
extra=$(mux split-window -dt test-world -P -F '#{pane_id}' bash --noprofile --norc -i)
expect_failure wow-stop
grep -F 'Cannot confirm worldserver' "$root/output"
mux kill-pane -t "$extra"
wow-stop

# A background server shares the terminal while the shell owns keyboard input.
mux send-keys -t test-world './worldserver &' Enter
wait_for pgrep -u "$ACORE_USER" -x worldserver
expect_failure wow-stop
grep -F 'Cannot confirm worldserver' "$root/output"
mux send-keys -t test-world fg Enter
wait_for _acore_server_pane test-world worldserver
wow-stop
mux kill-session -t =test-world
mux kill-session -t =test-auth

# A server outside the expected session must block a duplicate launch.
mux new-session -d -s elsewhere -c "$bin" "$bin/authserver" --config unused
wait_for pgrep -u "$ACORE_USER" -x authserver
expect_failure wow-start
grep -F 'already running outside the expected session' "$root/output"
mux kill-session -t =elsewhere

touch "$bin/fail-worldserver"
expect_failure wow-start
grep -Fx 'Launch submitted: test-world' "$root/output"
grep -F 'Could not confirm worldserver after launch.' "$root/output"
grep -F 'fixture startup failed' "$root/output"
[[ $(mux list-panes -t test-world -F '#{pane_dead}') == 1 ]]
expect_failure wow-start-world
grep -F 'fixture startup failed' "$root/output"
mux kill-session -t =test-world
rm "$bin/fail-worldserver"
wow-start > "$root/output"
grep -Fx 'Already running: authserver in test-auth.' "$root/output"
grep -Fx 'Launch submitted: test-world' "$root/output"
wow-stop
printf 'Real tmux start and stop checks passed.\n'
