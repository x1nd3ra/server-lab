# Source from the Debian administrator's interactive Bash configuration.
# Tested on disposable Debian with mocked service commands, local Git repositories
# and a small real CMake project. Full realm and service-account checks are pending.
#
# RULES FOR THIS FILE
#   * Discover modules from the filesystem except for the explicit wow-cfg-pb shortcut.
#   * Site-specific values live in the settings block only.
#   * Plain commands. A trick is allowed only with a comment saying why.

# shellcheck source=/dev/null
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/bash/ui.sh" || return 1

# ---------------------------------------------------------------- settings ---
# Set any of these before sourcing this file to override the default.
: "${ACORE_USER:=azerothcore}"                              # service account
: "${ACORE_ROOT:=/opt/azerothcore}"                         # src/, build/, env/dist/
: "${ACORE_BACKUP_DIR:=/srv/backups/azerothcore}"           # archives
: "${ACORE_SCRIPT_DIR:=/usr/local/lib/server-lab/wow}"      # root-owned script copies
: "${ACORE_BUILD_JOBS:=2}"                                  # default for wow-build / wow-compile
: "${ACORE_AUTH_SESSION:=wow-auth}"                         # tmux session names
: "${ACORE_WORLD_SESSION:=wow-world}"

# Clear managed aliases so Bash resolves each shortcut to its function.
unset -f wow 2>/dev/null || true
unalias wow wow-help wow-cfg-auth wow-cfg-world wow-cfg-pb wow-start-auth wow-start-world wow-status wow-auth wow-start wow-stop wow-build wow-compile wow-update wow-updatemods wow-update-pull \
    wow-world wow-conf wow-config-update wow-config-overwrite \
    wow-config-revert wow-backup wow-backup-full wow-restore 2>/dev/null || true

# ------------------------------------------------------------------- tmux ---
_acore_tmux() {
    sudo -u "$ACORE_USER" -H tmux "$@"
}

wow-world() { _acore_tmux attach -t "=$ACORE_WORLD_SESSION"; }
wow-auth() { _acore_tmux attach -t "=$ACORE_AUTH_SESSION"; }

# Read-only snapshot. ss reports the actual listening addresses, including custom ports.
wow-status() {
    local state_style process session state pane listeners endpoints mysql_state markers newest age now
    sudo -v || return
    if ! listeners=$(sudo -u "$ACORE_USER" -H ss -H -ltnp); then
        listeners=unknown
    fi
    for process in authserver worldserver; do
        session=$ACORE_AUTH_SESSION
        if [[ $process == worldserver ]]; then session=$ACORE_WORLD_SESSION; fi
        if pgrep -u "$ACORE_USER" -x "$process" >/dev/null; then
            state=running
        elif [[ $? == 1 ]]; then
            state=stopped
        else
            state=unknown
        fi
        if _acore_tmux has-session -t "=$session" 2>/dev/null; then pane=present; else pane=unavailable; fi
        endpoints=unknown
        if [[ $listeners != unknown ]]; then
            endpoints=$(awk -v name="\"$process\"" 'index($0,name) { print $4 }' <<< "$listeners")
        fi
        endpoints=${endpoints:-none visible}
        case $state in
            running) state_style=success ;;
            *) state_style=warning ;;
        esac
        ui_printf "$state_style" '%s: %s' "$process" "$state"
        printf ' | tmux %s: %s | TCP listeners: %s\n' \
            "$session" "$pane" "${endpoints//$'\n'/ }"
    done
    mysql_state=$(systemctl is-active mysql.service) || :
    case $mysql_state in
        active) state_style=success ;;
        failed) state_style=error ;;
        *) state_style=warning ;;
    esac
    ui_printf "$state_style" 'MySQL service: %s\n' "${mysql_state:-unknown}"
    ui_printf heading 'Filesystem space (server and backups):\n'
    sudo df -h -- "$ACORE_ROOT" "$ACORE_BACKUP_DIR" || :
    if ! markers=$(sudo find "$ACORE_BACKUP_DIR" -regextype posix-extended -mindepth 2 -maxdepth 2 \
        -type f -regex '.*/[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}_(standard|full)_[A-Za-z0-9]+/COMPLETE' -printf '%T@\n'); then
        ui_printf warning 'Newest completed backup: unknown\n'
    elif [[ -z $markers ]]; then
        ui_printf warning 'Newest completed backup: none\n'
    else
        newest=$(sort -nr <<< "$markers" | sed -n '1p')
        now=$(date +%s)
        age=$((now - ${newest%.*}))
        if (( age < 0 )); then
            ui_printf warning 'Newest completed backup: timestamp is in the future\n'
        else
            ui_printf success 'Newest completed backup: %dd %dh %dm ago\n' "$((age/86400))" "$((age/3600%24))" "$((age/60%60))"
        fi
    fi
}

wow-help() {
    ui_printf heading '%s\n' 'Daily'
    ui_printf emphasis '  %s' 'wow-help'
    printf '                %s\n' 'Show this reference'
    ui_printf emphasis '  %s' 'wow-status'
    printf '              %s\n' 'Show processes, sessions, ports, MySQL, disk and backup age'
    ui_printf emphasis '  %s' 'wow-start'
    printf '               %s\n' 'Start auth, then world'
    ui_printf emphasis '  %s' 'wow-start-auth'
    printf '          %s\n' 'Start auth only'
    ui_printf emphasis '  %s' 'wow-start-world'
    printf '         %s\n' 'Start world only'
    ui_printf emphasis '  %s' 'wow-stop'
    printf '                %s\n' 'Shut down world, then auth'
    ui_printf emphasis '  %s' 'wow-auth / wow-world'
    printf '    %s\n' 'Attach to the corresponding console (detach: Ctrl+b, then d)'
    printf '%s\n' ''
    ui_printf heading '%s\n' 'Configuration'
    ui_printf emphasis '  %s' 'wow-cfg-auth'
    printf '            %s\n' 'Edit authserver.conf'
    ui_printf emphasis '  %s' 'wow-cfg-world'
    printf '           %s\n' 'Edit worldserver.conf'
    ui_printf emphasis '  %s' 'wow-cfg-pb'
    printf '              %s\n' 'Edit the Playerbots config'
    ui_printf emphasis '  %s' 'wow-conf [NAME]'
    printf '         %s\n' 'List configs, or open one by name'
    ui_printf emphasis '  %s' 'wow-config-update'
    printf '       %s\n' 'Merge new template options interactively'
    ui_printf emphasis '  %s' 'wow-config-overwrite'
    printf '    %s\n' 'Reset configs to templates after confirmation'
    ui_printf emphasis '  %s' 'wow-config-revert'
    printf '       %s\n' 'Restore a selected reset or pre-revert snapshot'
    printf '%s\n' ''
    ui_printf heading '%s\n' 'Backups'
    ui_printf emphasis '  %s' 'wow-backup'
    printf '              %s\n' 'Back up the Standard database list and configs'
    ui_printf emphasis '  %s' 'wow-backup-full'
    printf '         %s\n' 'Back up the Full database list and configs'
    ui_printf emphasis '  %s' 'wow-restore --check'
    printf '     %s\n' 'Verify archive contents'
    ui_printf emphasis '  %s' 'wow-restore'
    printf '             %s\n' 'Select an archive to restore its databases'
    printf '%s\n' ''
    ui_printf heading '%s\n' 'Updates and builds'
    ui_printf emphasis '  %s' 'wow-update'
    printf '              %s\n' 'Fetch and preview core and module changes'
    ui_printf emphasis '  %s' 'wow-updatemods'
    printf '          %s\n' 'Fetch and preview module changes'
    ui_printf emphasis '%s\n' '  wow-update-pull core | modules | module NAME'
    printf '%s\n' '                          Fast-forward the selected source checkout(s)'
    ui_printf emphasis '  %s' 'wow-build [JOBS]'
    printf '        %s\n' 'Reconfigure, rebuild and install'
    ui_printf emphasis '  %s' 'wow-compile [JOBS]'
    printf '      %s\n' 'Reconfigure, clean-build and install'
}

wow-start() { _acore_start auth world; }
wow-start-auth() { _acore_start auth; }
wow-start-world() { _acore_start world; }

_acore_start() {
    local runtime="$ACORE_ROOT/env/dist"
    local server session process
    sudo -v || return

    # Check every requested binary as the account that will launch it.
    local binary
    for server in "$@"; do
        binary="$runtime/bin/${server}server"
        if ! sudo -u "$ACORE_USER" -H test -f "$binary" ||
            ! sudo -u "$ACORE_USER" -H test -x "$binary"; then
            ui_printf error 'Server executable is missing or not executable by %s: %s\n' "$ACORE_USER" "$binary" >&2
            return 1
        fi
    done

    for server in "$@"; do
        case $server in
            auth) session=$ACORE_AUTH_SESSION ;;
            world) session=$ACORE_WORLD_SESSION ;;
        esac
        process=${server}server
        if _acore_tmux has-session -t "=$session" 2>/dev/null; then
            _acore_server_pane "$session" "$process" >/dev/null || { _acore_start_failure "$session"; return 1; }
            ui_printf success 'Already running: %s in %s.\n' "$process" "$session"
            continue
        fi
        if pgrep -x "$process" >/dev/null; then
            ui_printf error '%s is already running outside the expected session. Inspect it with ps -C %s -o user,pid,tty,args.\n' \
                "$process" "$process" >&2
            return 1
        fi
        # The pane shell expands TMUX_PANE and sets retention before the server starts.
        # shellcheck disable=SC2016
        _acore_tmux new-session -d -s "$session" -c "$runtime/bin" \
            bash -c 'tmux set-option -w -t "$TMUX_PANE" remain-on-exit failed || exit
                exec "$@"' bash "$runtime/bin/$process" --config "$runtime/etc/$process.conf" || return
        ui_printf heading 'Launch submitted: %s\n' "$session"
        # A detached launch can succeed even when the program exits immediately.
        sleep 1
        if ! _acore_server_pane "$session" "$process" >/dev/null 2>&1; then
            ui_printf error 'Could not confirm %s after launch. Inspect the console for startup errors.\n' \
                "$process" >&2
            _acore_start_failure "$session"
            return 1
        fi
    done
    printf 'Inspect startup with wow-%s.\n' "$server"
}

# A retained pane can be inspected later, including failures after the initial check.
_acore_start_failure() {
    local session=$1 state
    state=$(_acore_tmux list-panes -s -t "=$session" -F '#{pane_dead}') || return
    if [[ $state == 1 ]]; then
        _acore_tmux capture-pane -pt "=$session" -S -40 >&2 || :
        ui_printf warning 'After reading the error, close this dead session before retrying: sudo -u %q -H tmux kill-session -t %q\n' \
            "$ACORE_USER" "=$session" >&2
    fi
}

_acore_wait_for_stop() {
    local process=$1 elapsed
    for ((elapsed = 0; elapsed < 60; elapsed++)); do
        pgrep -u "$ACORE_USER" -x "$process" >/dev/null || return 0
        sleep 1
    done
    ui_printf error '%s is still running. Inspect its tmux console.\n' "$process" >&2
    return 1
}

# The console reads keystrokes. Only target a single pane whose foreground
# process is the server itself or a server launched by the pane's shell.
_acore_server_pane() {
    local session=$1 process=$2 pane pid details
    local pane_id pane_pid pane_tty parent group foreground tty
    if pane=$(_acore_tmux list-panes -s -t "=$session" -F '#{pane_id} #{pane_pid} #{pane_tty}') &&
        [[ -n $pane && $pane != *$'\n'* ]]; then
        read -r pane_id pane_pid pane_tty <<< "$pane"
        pid=$(pgrep -u "$ACORE_USER" -x "$process") || pid=
        if [[ $pid =~ ^[0-9]+$ ]] &&
            details=$(ps -p "$pid" -o ppid=,pgid=,tpgid=,tty=); then
            read -r parent group foreground tty <<< "$details"
            if [[ $pane_tty == "/dev/$tty" && $group == "$foreground" &&
                ( $pid == "$pane_pid" || $parent == "$pane_pid" ) ]]; then
                printf '%s\n' "$pane_id"
                return 0
            fi
        fi
    fi
    ui_printf error 'Cannot confirm %s in session %s. Inspect it with: sudo -u %q -H tmux attach -t %q\n' \
        "$process" "$session" "$ACORE_USER" "=$session" >&2
    printf 'If this is an idle shell you opened, type exit there before retrying startup.\n' >&2
    return 1
}

wow-stop() {
    local pane
    sudo -v || return

    if pgrep -u "$ACORE_USER" -x worldserver >/dev/null; then
        pane=$(_acore_server_pane "$ACORE_WORLD_SESSION" worldserver) || return
        # Clear any partial console input before submitting the shutdown command.
        _acore_tmux send-keys -t "$pane" C-u 'server shutdown 20' Enter || return
        _acore_wait_for_stop worldserver || return
    fi

    if pgrep -u "$ACORE_USER" -x authserver >/dev/null; then
        pane=$(_acore_server_pane "$ACORE_AUTH_SESSION" authserver) || return
        _acore_tmux send-keys -t "$pane" C-c || return
        _acore_wait_for_stop authserver || return
    fi
    ui_printf success 'authserver and worldserver are stopped.\n'
}

# ------------------------------------------------------------------ build ---
_acore_build_usage() {
    ui_printf error 'Usage: %s [JOBS]   (JOBS is a whole number of 1 or more; default %s)\n' \
        "$1" "$ACORE_BUILD_JOBS" >&2
}

# _acore_build JOBS [EXTRA_BUILD_OPTION...]
# For rebuilds only. The first configure needs options (install folder, compiler,
# modules) that live in the install chapter, so this refuses until a configured
# build folder exists. Then it configures again (keeps cached options, so added or
# removed module folders are picked up), builds, and installs. Each step runs only
# if the previous one passed.
_acore_build() {
    local jobs=$1
    shift
    if pgrep -x authserver >/dev/null || pgrep -x worldserver >/dev/null; then
        ui_printf error 'Stop AzerothCore before rebuilding and installing.\n' >&2
        return 1
    fi
    if ! sudo -u "$ACORE_USER" -H test -f "$ACORE_ROOT/build/CMakeCache.txt"; then
        ui_printf error 'No configured build found in %s/build.\n' "$ACORE_ROOT" >&2
        printf 'Run the first configure and build from the install chapter. Use this command for rebuilds.\n' >&2
        return 1
    fi
    sudo -u "$ACORE_USER" -H cmake -S "$ACORE_ROOT/src" -B "$ACORE_ROOT/build" &&
        sudo -u "$ACORE_USER" -H cmake --build "$ACORE_ROOT/build" --parallel "$jobs" "$@" &&
        sudo -u "$ACORE_USER" -H cmake --install "$ACORE_ROOT/build"
}

wow-build() {
    if (( $# > 1 )) || [[ ! ${1-$ACORE_BUILD_JOBS} =~ ^[1-9][0-9]*$ ]]; then
        _acore_build_usage wow-build
        return 1
    fi
    _acore_build "${1-$ACORE_BUILD_JOBS}"
}

wow-compile() {
    if (( $# > 1 )) || [[ ! ${1-$ACORE_BUILD_JOBS} =~ ^[1-9][0-9]*$ ]]; then
        _acore_build_usage wow-compile
        return 1
    fi
    _acore_build "${1-$ACORE_BUILD_JOBS}" --clean-first
}

# ----------------------------------------------------------------- update ---
# Run Git as the service account that owns the checkouts.
_acore_update() {
    local action=$1 scope=$2 module=${3:-}
    local heading='' error='' warning='' success='' reset=''
    if ui_enabled; then
        heading=$(ui_code heading)
        error=$(ui_code error)
        warning=$(ui_code warning)
        success=$(ui_code success)
        reset=$(ui_code reset)
    fi
    sudo -u "$ACORE_USER" -H bash -s -- "$ACORE_ROOT/src" "$scope" "$heading" "$error" "$warning" "$success" "$reset" "$action" "$module" <<'CHECK'
cd "$1" || exit 1
scope=$2
heading=$3 error=$4 warning=$5 success=$6 reset=$7
action=$8 module=$9
failed=0
updated=0
repos=()
if [[ $scope == core || $scope == all ]]; then repos+=(.); fi
if [[ $scope != core ]]; then
    for dir in modules/*/; do
        [[ -d $dir ]] || continue
        repo=${dir%/}
        if [[ $scope != module || ${repo##*/} == "$module" ]]; then repos+=("$repo"); fi
    done
fi
if [[ $scope == module && ${#repos[@]} == 0 ]]; then
    printf '%sERROR: module folder not found: %s%s\n' "$error" "$module" "$reset"
    exit 1
fi

# Fetch the configured upstream branch explicitly so a deleted remote branch
# fails here instead of merging a stale remote-tracking ref.
pull_repo() {
    local repo=$1 git_dir operation changes branch remote ref before target
    git_dir=$(git -C "$repo" rev-parse --absolute-git-dir) || return 1
    for operation in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply sequencer BISECT_START; do
        if [[ -e $git_dir/$operation ]]; then
            printf 'An unfinished Git operation needs attention.\n' >&2
            return 1
        fi
    done
    changes=$(git -C "$repo" status --porcelain --untracked-files=all --ignore-submodules=none) || return 1
    if [[ -n $changes ]]; then
        printf 'Local changes or untracked files need attention:\n%s\n' "$changes" >&2
        return 1
    fi
    if ! branch=$(git -C "$repo" symbolic-ref --quiet --short HEAD) ||
        ! remote=$(git -C "$repo" config --get "branch.$branch.remote") ||
        ! ref=$(git -C "$repo" config --get "branch.$branch.merge"); then
        printf 'Select a local branch with a configured upstream.\n' >&2
        return 1
    fi
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    git -C "$repo" fetch --quiet --no-recurse-submodules -- "$remote" "$ref" || return 1
    target=$(git -C "$repo" rev-parse --verify 'FETCH_HEAD^{commit}') || return 1
    if [[ $before == "$target" ]]; then
        printf '%sUp to date.%s\n' "$success" "$reset"
        return 0
    fi
    if ! git -C "$repo" merge-base --is-ancestor "$before" "$target"; then
        printf 'The upstream does not contain the local HEAD. Inspect local commits before updating.\n' >&2
        return 1
    fi
    git -C "$repo" -c submodule.recurse=false merge --ff-only --no-autostash --no-overwrite-ignore --no-squash "$target" || return 1
    updated=$((updated + 1))
    printf '%sUpdated %s to %.12s.%s\n' "$success" "$name" "$target" "$reset"
}

for repo in "${repos[@]}"; do
    name=${repo##*/}
    [[ $repo == . ]] && name=core
    printf '\n%s== %s%s\n' "$heading" "$name" "$reset"
    if [[ ! -e $repo/.git ]]; then
        if [[ $repo == . || $scope == module ]]; then
            printf '%sERROR: not a Git checkout.%s\n' "$error" "$reset"
            failed=1
        else
            printf '%sSkipped: not a Git checkout.%s\n' "$warning" "$reset"
        fi
        continue
    fi
    if [[ $action == pull ]]; then
        if ! pull_repo "$repo"; then
            printf '%sERROR: update failed for %s.%s\n' "$error" "$name" "$reset"
            failed=1
        fi
        continue
    fi
    if ! git -C "$repo" fetch --quiet; then
        printf '%sERROR: git fetch failed.%s\n' "$error" "$reset"
        failed=1
        continue
    fi
    if ! git -C "$repo" status --short --branch; then
        printf '%sERROR: git status failed.%s\n' "$error" "$reset"
        failed=1
        continue
    fi
    if ! git -C "$repo" rev-parse --verify --quiet '@{upstream}' >/dev/null; then
        printf '%sERROR: no upstream branch is set, so there is nothing to compare.%s\n' "$error" "$reset"
        failed=1
        continue
    fi
    if ! incoming=$(git -C "$repo" log -5 --oneline 'HEAD..@{upstream}'); then
        printf '%sERROR: git log failed.%s\n' "$error" "$reset"
        failed=1
        continue
    fi
    if [[ -z $incoming ]]; then
        printf '%sUp to date.%s\n' "$success" "$reset"
    else
        printf 'Incoming commits (newest 5):\n%s\n' "$incoming"
    fi
done
if [[ $action == pull ]]; then
    if (( failed )); then
        printf '%sUpdate incomplete. Repositories advanced: %d. See failures above.%s\n' "$error" "$updated" "$reset"
    else
        printf 'Repositories advanced: %d.\n' "$updated"
    fi
fi
exit "$failed"
CHECK
}

wow-update() { _acore_update preview all; }
wow-updatemods() { _acore_update preview modules; }

wow-update-pull() {
    if (( $# == 1 )) && [[ $1 == core || $1 == modules ]]; then
        _acore_update pull "$1"
        return
    fi
    if (( $# == 2 )) && [[ $1 == module && -n $2 && $2 != */* ]]; then
        _acore_update pull module "$2"
        return
    fi
    ui_printf error 'Usage: wow-update-pull core | modules | module NAME\n' >&2
    return 2
}

# ----------------------------------------------------------------- config ---
# wow-conf [NAME]
# No argument: list the configuration files. NAME is the file name without
# .conf, or a part of it. An exact match wins; otherwise a part must match
# exactly one file.
wow-conf() {
    local etc="$ACORE_ROOT/env/dist/etc"
    local query=${1:-} list file name base
    local -a names=() exact=() partial=()

    list=$(sudo -u "$ACORE_USER" -H find "$etc" -maxdepth 2 -type f -name '*.conf') || return
    [[ -n $list ]] || { ui_printf error 'No .conf files found under %s.\n' "$etc" >&2; return 1; }
    while IFS= read -r file; do
        name=${file#"$etc"/}
        names+=("${name%.conf}")
    done < <(sort <<< "$list")

    if [[ -z $query ]]; then
        printf '%s\n' "${names[@]}"
        return 0
    fi
    query=${query%.conf}
    for name in "${names[@]}"; do
        base=${name##*/}
        if [[ $name == "$query" || $base == "$query" ]]; then
            exact+=("$name")
        elif [[ $name == *"$query"* ]]; then
            partial+=("$name")
        fi
    done
    if (( ${#exact[@]} == 1 )); then
        sudo -u "$ACORE_USER" -H nano "$etc/${exact[0]}.conf"
    elif (( ${#exact[@]} > 1 )); then
        ui_printf error 'More than one file is named "%s":\n' "$query" >&2
        printf '  %s\n' "${exact[@]}" >&2
        return 1
    elif (( ${#partial[@]} == 1 )); then
        sudo -u "$ACORE_USER" -H nano "$etc/${partial[0]}.conf"
    elif (( ${#partial[@]} > 1 )); then
        ui_printf error '"%s" matches more than one file. Use a longer name:\n' "$query" >&2
        printf '  %s\n' "${partial[@]}" >&2
        return 1
    else
        ui_printf error 'No configuration file matches "%s". Run wow-conf to list them.\n' "$query" >&2
        return 1
    fi
}

_acore_edit_config() {
    local file="$ACORE_ROOT/env/dist/etc/$1"
    sudo -u "$ACORE_USER" -H test -f "$file" || { ui_printf error 'Config missing or inaccessible: %s\n' "$file" >&2; return 1; }
    sudo -u "$ACORE_USER" -H nano "$file"
}
wow-cfg-world() { _acore_edit_config worldserver.conf; }
wow-cfg-auth() { _acore_edit_config authserver.conf; }
wow-cfg-pb() { _acore_edit_config modules/playerbots.conf; }

# -------------------------------------------------- installed script copies ---
# The wrappers below run root-owned copies in $ACORE_SCRIPT_DIR, so a script
# cannot be changed by the account that runs it and nothing depends on the
# administrator's home folder. The install chapter, step 2, installs these copies.
_acore_require_script() {
    local path="$ACORE_SCRIPT_DIR/$1"
    if [[ ! -r "$path" ]]; then
        ui_printf error 'Script missing: %s. See the srv-learn install chapter, step 2 (Install the server shortcuts).\n' "$path" >&2
        return 1
    fi
}

# Archive scripts run as root.
_acore_archive() {
    local script=$1
    shift
    _acore_require_script "$script" || return
    local -a overrides=()
    if [[ -v WOW_STANDARD_DBS ]]; then overrides+=("WOW_STANDARD_DBS=$WOW_STANDARD_DBS"); fi
    if [[ -v WOW_FULL_DBS ]]; then overrides+=("WOW_FULL_DBS=$WOW_FULL_DBS"); fi
    sudo -H env NO_COLOR="${NO_COLOR:-}" "${overrides[@]}" ACORE_DIR="$ACORE_ROOT" WOW_BACKUP_DIR="$ACORE_BACKUP_DIR" \
        bash "$ACORE_SCRIPT_DIR/$script" "$@"
}

wow-backup() { _acore_archive wow-backup.sh "$@"; }
wow-backup-full() { wow-backup --full "$@"; }
wow-restore() { _acore_archive wow-restore.sh "$@"; }

# Configuration scripts run as the service account. Standard input stays on the
# terminal for their prompts. sudo resets the environment, so pass paths with env.
_acore_config() {
    local script=$1
    _acore_require_script "$script" || return
    sudo -u "$ACORE_USER" -H env NO_COLOR="${NO_COLOR:-}" ACORE_DIR="$ACORE_ROOT" ACORE_SOURCE_DIR="$ACORE_ROOT/src" \
        bash "$ACORE_SCRIPT_DIR/$script"
}

wow-config-update() { _acore_config wow-config-update.sh; }
wow-config-overwrite() { _acore_config wow-config-overwrite.sh; }
wow-config-revert() { _acore_config wow-config-revert.sh; }
