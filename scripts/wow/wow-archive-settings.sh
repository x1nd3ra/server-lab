# shellcheck shell=bash
# Shared by the installed backup and restore scripts. Each list is space-separated.
# An explicitly empty setting is an error. Defaults describe existing format-1 archives.
: "${WOW_STANDARD_DBS=acore_auth acore_characters}"
: "${WOW_FULL_DBS=acore_auth acore_characters acore_world acore_playerbots}"

archive_databases() {
    local type=$1 list db
    case $type in
        standard) list=$WOW_STANDARD_DBS ;;
        full) list=$WOW_FULL_DBS ;;
        *) return 1 ;;
    esac
    local -a names
    local -A seen=()
    read -r -a names <<< "$list"
    if [[ $list == *$'\n'* || ${#names[@]} == 0 ]]; then
        printf 'Invalid %s database list. Supply names on one line.\n' "$type" >&2
        return 1
    fi
    for db in "${names[@]}"; do
        if [[ ! $db =~ ^[a-zA-Z0-9_]{1,64}$ ]]; then
            printf 'Invalid database name in %s list: %s\n' "$type" "$db" >&2
            return 1
        fi
        case ${db,,} in
            mysql|information_schema|performance_schema|sys|ndbinfo)
                printf 'Refusing system database: %s\n' "$db" >&2
                return 1 ;;
        esac
        if [[ -v seen[${db,,}] ]]; then
            printf 'Duplicate database in %s list: %s\n' "$type" "$db" >&2
            return 1
        fi
        seen[${db,,}]=1
    done
    printf '%s\n' "${names[@]}"
}
