#!/usr/bin/env bash
# Exercise the status report with disposable archives and simulated service states.
set -euo pipefail
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
export ACORE_ROOT=$root
ACORE_BACKUP_DIR="$root/backup dir"
mkdir -p "$ACORE_BACKUP_DIR/.staging_hidden"
touch "$ACORE_BACKUP_DIR/.staging_hidden/COMPLETE"
# shellcheck source=/dev/null
source "$(dirname "$0")/../acore-admin.bash"
pgrep() { [[ $3 == -x && ( $4 == "$running" || $running == both ) ]]; }
systemctl() { echo active; }
sudo() {
    case $1 in
        -v) return 0 ;;
        -u)
            shift 3
            case $1 in
                ss) printf '%s\n' "$sockets" ;;
                tmux) [[ $4 == "=$ACORE_AUTH_SESSION" ]] ;;
                *) return 2 ;;
            esac ;;
        df|find) command "$@" ;;
        *) return 2 ;;
    esac
}
running=authserver
sockets='LISTEN 0 32 127.0.0.1:13724 0.0.0.0:* users:(("authserver",pid=4,fd=1))'
report=$(wow-status)
grep -F "authserver: running | tmux $ACORE_AUTH_SESSION: present | TCP listeners: 127.0.0.1:13724" <<< "$report"
grep -F "worldserver: stopped | tmux $ACORE_WORLD_SESSION: unavailable | TCP listeners: none visible" <<< "$report"
grep -F 'Newest completed backup: none' <<< "$report"
archive="$ACORE_BACKUP_DIR/2026-11-30_12-00-00_standard_abc"
mkdir "$archive"
touch -d '2 hours ago' "$archive/COMPLETE"
running=both
report=$(wow-status)
grep -F 'worldserver: running' <<< "$report"
grep -F 'Newest completed backup: 0d 2h' <<< "$report"
running=neither
sockets=''
report=$(wow-status)
grep -F 'authserver: stopped' <<< "$report"
grep -F 'worldserver: stopped' <<< "$report"
