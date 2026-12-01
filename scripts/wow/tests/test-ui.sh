#!/usr/bin/env bash
# Exercise the UI with real pseudo-terminals and independently redirected streams.
# The child shell launched by script expands the quoted paths below.
# shellcheck disable=SC2016
set -Eeuo pipefail
export WOW_SCRIPTS
WOW_SCRIPTS=$(cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export SHELL="$BASH" TERM=xterm WOW_OUTPUT="$tmp/redirected"
unset NO_COLOR ACORE_DIR
run_error() {
    local rc=0
    script -qec "$1" /dev/null </dev/null > "$tmp/tty" || rc=$?
    [[ $rc == 2 ]]
}

command='bash "$WOW_SCRIPTS/wow-config-update.sh"'
run_error "$command"' > "$WOW_OUTPUT"'
grep -Fq $'\033[1;91mSet ACORE_DIR' "$tmp/tty"
[[ ! -s $WOW_OUTPUT ]]
run_error "$command"' 2> "$WOW_OUTPUT"'
grep -Fxq 'Set ACORE_DIR to the AzerothCore installation directory.' "$WOW_OUTPUT"
[[ ! -s $tmp/tty ]]

for setting in 'NO_COLOR=1' 'TERM=dumb'; do
    run_error "$setting $command"
    [[ $(tr -d '\r' < "$tmp/tty") == 'Set ACORE_DIR to the AzerothCore installation directory.' ]]
done

# An interactive shell can redirect a shortcut long after sourcing its definitions.
script -qec 'source "$WOW_SCRIPTS/acore-admin.bash"
    ui_printf success "%s\n" "100% complete" > "$WOW_OUTPUT"
    ui_printf success "%s\n" "100% complete"' /dev/null </dev/null > "$tmp/tty"
grep -Fxq '100% complete' "$WOW_OUTPUT"
grep -Fq $'\033[92m100% complete\033[0m' "$tmp/tty"
printf 'Terminal colour, redirection and exit status checks passed.\n'

# Compare visible help and alignment with the command reference.
sed -n '/^```text$/,/^```$/p' "$WOW_SCRIPTS/README.md" | sed '1d;$d' > "$tmp/help"
script -qec 'source "$WOW_SCRIPTS/acore-admin.bash"
    wow-help > "$WOW_OUTPUT"
    wow-help' /dev/null </dev/null > "$tmp/tty"
cmp "$tmp/help" "$WOW_OUTPUT"
grep -Fq $'\033[1;96mDaily\033[0m' "$tmp/tty"
grep -Fq $'\033[1;97m  wow-help\033[0m                Show this reference' "$tmp/tty"
sed -E $'s/\033\\[[0-9;]*m//g; s/\r$//' "$tmp/tty" | cmp "$tmp/help" -
script -qec 'source "$WOW_SCRIPTS/acore-admin.bash"; NO_COLOR=1 wow-help' /dev/null </dev/null |
    tr -d '\r' | cmp "$tmp/help" -
printf 'Help colours and plain-text alignment checks passed.\n'
