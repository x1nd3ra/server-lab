# shellcheck shell=bash
# Shared Bash terminal output. Source this file before printing human-facing messages.
# Check the destination at print time, including when a caller redirects to stderr.
ui_enabled() {
    [[ -t 1 && -z ${NO_COLOR:-} && ${TERM:-dumb} != dumb ]]
}

ui_code() {
    case $1 in
        heading) printf '\033[1;96m' ;;
        success) printf '\033[92m' ;;
        strong_success) printf '\033[1;92m' ;;
        warning) printf '\033[93m' ;;
        strong_warning) printf '\033[1;93m' ;;
        error) printf '\033[1;91m' ;;
        danger) printf '\033[1;97;41m' ;;
        emphasis) printf '\033[1;97m' ;;
        detail) printf '\033[90m' ;;
        reset) printf '\033[0m' ;;
    esac
}

# Same literal format and arguments as printf, preceded by a style name.
ui_printf() {
    local style=$1 format=$2
    shift 2
    if ui_enabled; then
        # Reset on the same line so the next record starts with its own text.
        local newline=''
        if [[ $format == *'\n' ]]; then
            format=${format%'\n'}
            newline='\n'
        fi
        format="$(ui_code "$style")${format}$(ui_code reset)$newline"
    fi
    # shellcheck disable=SC2059
    printf "$format" "$@"
}
