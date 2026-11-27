#!/bin/bash
# STATUS: REVIEWED DRAFT — syntax-checked, mock-tested, and successfully live-tested on the project's Debian server on 2026-11-04. Both tmux sessions were created; login succeeded and Playerbots world-thread initialization was observed.
# This script is tailored to the repository's documented root-based AzerothCore layout.
# It starts authserver and worldserver in separate tmux sessions if those sessions
# do not already exist. It does not stop or restart existing sessions.

if [[ -z "${HOME:-}" ]]; then
    printf 'ERROR: HOME is not set; cannot locate the AzerothCore installation.\n' >&2
    exit 1
fi

ACORE_BIN_DIR="$HOME/azerothcore-wotlk/env/dist/bin"
AUTH_SERVER="$ACORE_BIN_DIR/authserver"
WORLD_SERVER="$ACORE_BIN_DIR/worldserver"

# Check prerequisites before creating either tmux session.
if ! command -v tmux >/dev/null 2>&1; then
    printf 'ERROR: tmux was not found. Install tmux or correct your PATH.\n' >&2
    exit 1
fi

for server_binary in "$AUTH_SERVER" "$WORLD_SERVER"; do
    if [[ ! -x "$server_binary" ]]; then
        printf 'ERROR: server executable is missing or not executable: %s\n' "$server_binary" >&2
        exit 1
    fi
done

start_server() {
    local session_name="$1"
    local executable_name="$2"
    local display_name="$3"

    # An existing session is left untouched to avoid starting a duplicate process.
    if tmux has-session -t "=$session_name" 2>/dev/null; then
        printf '%s session already exists; skipping: %s\n' "$display_name" "$session_name"
        return 0
    fi

    # Create a shell in the AzerothCore binary directory and ask tmux to print
    # the new pane's unique ID. send-keys targets a pane, not just a session.
    local pane_id
    if ! pane_id=$(tmux new-session -d -P -F '#{pane_id}' \
        -s "$session_name" -c "$ACORE_BIN_DIR"); then
        printf 'ERROR: could not create tmux session: %s\n' "$session_name" >&2
        return 1
    fi

    if [[ -z "$pane_id" ]]; then
        printf 'ERROR: tmux created session %s but did not return its pane ID. The session was left open for inspection.\n' \
            "$session_name" >&2
        return 1
    fi

    # Send the server command to the exact pane created above, then press Enter.
    if ! tmux send-keys -t "$pane_id" "./$executable_name" C-m; then
        printf 'ERROR: created session %s (pane %s), but could not send the %s launch command. The session was left open for inspection.\n' \
            "$session_name" "$pane_id" "$display_name" >&2
        return 1
    fi

    printf 'Submitted %s launch command in tmux session: %s\n' "$display_name" "$session_name"
}

startup_failed=0

start_server "wow-auth" "authserver" "authserver" || startup_failed=1
start_server "wow-world" "worldserver" "worldserver" || startup_failed=1

if (( startup_failed != 0 )); then
    printf 'One or more startup operations failed. Check the messages above and inspect the tmux sessions before retrying.\n' >&2
    exit 1
fi

printf 'Startup check finished. Attach to the sessions to inspect their startup output.\n'
