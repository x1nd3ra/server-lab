# Source from the Debian administrator's interactive Bash configuration.
# STATUS: Based on commands tested on Debian. Test this file after installation.
unalias wow wow-auth wow-start wow-stop wow-build wow-compile wow-update wow-updatemods \
    wow-world wow-pb wow-ah wow-tm wow-config-update wow-config-overwrite wow-config-revert wow-backup wow-backup-full wow-restore 2>/dev/null || true

_acore_tmux() {
    sudo -u azerothcore -H tmux "$@"
}

wow() { _acore_tmux attach -t '=wow-world'; }
wow-auth() { _acore_tmux attach -t '=wow-auth'; }

wow-start() {
    local runtime=/opt/azerothcore/env/dist
    local server session
    sudo -v || return

    for server in auth world; do
        session="wow-$server"
        if _acore_tmux has-session -t "=$session" 2>/dev/null; then
            printf 'Session already exists: %s\n' "$session"
            continue
        fi
        if pgrep -x "${server}server" >/dev/null; then
            printf '%s is already running outside the expected session.\n' "${server}server" >&2
            return 1
        fi
        _acore_tmux new-session -d -s "$session" -c "$runtime/bin" \
            "$runtime/bin/${server}server" \
            --config "$runtime/etc/${server}server.conf" || return
        printf 'Launch submitted: %s\n' "$session"
    done
}

_acore_wait_for_stop() {
    local process=$1 elapsed
    for ((elapsed = 0; elapsed < 60; elapsed++)); do
        pgrep -u azerothcore -x "$process" >/dev/null || return 0
        sleep 1
    done
    printf '%s is still running. Inspect its tmux console.\n' "$process" >&2
    return 1
}

_acore_server_pane() {
    local session=$1 process=$2 pane
    pane=$(_acore_tmux list-panes -t "=$session" \
        -F '#{pane_id} #{pane_pid}') || return
    local pane_id pane_pid
    read -r pane_id pane_pid <<< "$pane"
    if [[ "$pane" == *$'\n'* ]] ||
        ! pgrep -u azerothcore -x "$process" | grep -Fxq "$pane_pid"; then
        printf 'Cannot identify the server pane in %s.\n' "$session" >&2
        return 1
    fi
    printf '%s\n' "$pane_id"
}

wow-stop() {
    local pane
    sudo -v || return

    if pgrep -u azerothcore -x worldserver >/dev/null; then
        pane=$(_acore_server_pane wow-world worldserver) || return
        # Clear any partial console input before submitting the shutdown command.
        _acore_tmux send-keys -t "$pane" C-u 'server shutdown 20' Enter || return
        _acore_wait_for_stop worldserver || return
    fi

    if pgrep -u azerothcore -x authserver >/dev/null; then
        pane=$(_acore_server_pane wow-auth authserver) || return
        _acore_tmux send-keys -t "$pane" C-c || return
        _acore_wait_for_stop authserver || return
    fi
    printf 'Both migrated server processes are stopped.\n'
}

_acore_build() {
    if pgrep -x 'authserver|worldserver' >/dev/null; then
        printf 'Stop AzerothCore before rebuilding and installing.\n' >&2
        return 1
    fi
    sudo -u azerothcore -H bash -c '
        set -e
        cd /opt/azerothcore/build
        cmake --build . --parallel 2 "$@"
        cmake --install .
    ' bash "$@"
}

wow-build() { _acore_build; }
wow-compile() { _acore_build --clean-first; }

_acore_update_preview() {
    sudo -u azerothcore -H bash -s -- "$@" <<'CHECK'
set -euo pipefail
cd /opt/azerothcore/src
for repo in "$@"; do
    printf '\n%s\n' "$repo"
    git -C "$repo" fetch
    git -C "$repo" status --short --branch
    git -C "$repo" log -5 --oneline 'HEAD..@{upstream}'
done
CHECK
}

wow-update() {
    _acore_update_preview . modules/mod-playerbots modules/mod-ah-bot-plus modules/mod-transmog
}

wow-updatemods() {
    _acore_update_preview modules/mod-playerbots modules/mod-ah-bot-plus modules/mod-transmog
}

_acore_edit() {
    sudo -u azerothcore -H nano "/opt/azerothcore/env/dist/etc/$1"
}

wow-world() { _acore_edit worldserver.conf; }
wow-pb() { _acore_edit modules/playerbots.conf; }
wow-ah() { _acore_edit modules/mod_ahbot.conf; }
wow-tm() { _acore_edit modules/transmog.conf; }

_acore_archive() {
    local script=$1
    shift
    local archive_tool="/usr/local/lib/server-lab/wow/$script"
    if [[ ! -r "$archive_tool" ]]; then
        printf 'Archive tool missing: %s. See the server-lab WoW README for installation.\n' "$archive_tool" >&2
        return 1
    fi
    sudo -H env ACORE_DIR=/opt/azerothcore WOW_BACKUP_DIR=/srv/backups/azerothcore \
        bash "$archive_tool" "$@"
}

wow-backup() { _acore_archive wow-backup.sh "$@"; }
wow-backup-full() { wow-backup --full "$@"; }
wow-restore() { _acore_archive wow-restore.sh "$@"; }

_acore_config() {
    local script="${BASH_SOURCE[0]%/*}/$1"
    local script_body
    script_body=$(cat -- "$script") || return

    # Pass the wrapper as command text so the service account need not traverse
    # the administrator's home. Keep standard input available for merge prompts.
    sudo -u azerothcore -H env ACORE_DIR=/opt/azerothcore \
        ACORE_SOURCE_DIR=/opt/azerothcore/src bash -c "$script_body"
}

wow-config-update() { _acore_config wow-config-update.sh; }
wow-config-overwrite() { _acore_config wow-config-overwrite.sh; }
wow-config-revert() { _acore_config wow-config-revert.sh; }
