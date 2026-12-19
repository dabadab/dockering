#!/usr/bin/env bash
# dockering.sh - maintain a list of docker compose projects.
#
# Usage:
#   dockering.sh enlist <dir>        find compose files under <dir>, ask which to manage
#   dockering.sh list                list managed compose files
#   dockering.sh update [<n|path>|all]  pull + recreate one (by number or path) or all
#   dockering.sh versions [<n|path>|all]  show nginx/apache/php versions in running services
#   dockering.sh remove <n|path>     remove an entry from the managed list

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIST_FILE="${DOCKERING_LIST:-$SCRIPT_DIR/managed.list}"

die() { echo "error: $*" >&2; exit 1; }

# --- docker compose command (v2 plugin preferred, v1 fallback) ---------------
if docker compose version >/dev/null 2>&1; then
    DC=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
    DC=(docker-compose)
else
    DC=()
fi
need_compose() { [[ ${#DC[@]} -gt 0 ]] || die "docker compose not found"; }

dc() { # dc <file> <args...>
    local file=$1; shift
    "${DC[@]}" -f "$file" --project-directory "$(dirname "$file")" "$@" </dev/null
}

# --- managed list helpers ---------------------------------------------------
read_list() {
    [[ -f $LIST_FILE ]] || return 0
    grep -v '^\s*\(#\|$\)' "$LIST_FILE"
}

is_managed() { read_list | grep -Fxq -- "$1"; }

# Resolve "all", a number, or a path to a list of files (one per line).
resolve_targets() {
    local sel=${1:-all}
    local -a items
    mapfile -t items < <(read_list)
    [[ ${#items[@]} -gt 0 ]] || die "no managed files (use: $0 enlist <dir>)"
    if [[ $sel == all ]]; then
        printf '%s\n' "${items[@]}"
    elif [[ $sel =~ ^[0-9]+$ ]]; then
        (( sel >= 1 && sel <= ${#items[@]} )) || die "no entry number $sel"
        printf '%s\n' "${items[sel-1]}"
    else
        local p; p=$(realpath -m -- "$sel")
        is_managed "$p" || die "not a managed file: $p"
        printf '%s\n' "$p"
    fi
}

# --- commands ---------------------------------------------------------------
cmd_enlist() {
    local dir=${1:-}
    [[ -n $dir && -d $dir ]] || die "usage: $0 enlist <directory>"
    dir=$(realpath -- "$dir")
    touch "$LIST_FILE"

    local f found=0 added=0
    while IFS= read -r -d '' f <&3; do
        found=$((found+1))
        if is_managed "$f"; then
            echo "already managed: $f"
            continue
        fi
        local ans
        read -r -p "Manage $f ? [y/N/q] " ans
        case ${ans,,} in
            y|yes) echo "$f" >> "$LIST_FILE"; added=$((added+1));;
            q|quit) break;;
        esac
    done 3< <(find "$dir" -type f \( -name 'docker-compose.yml' -o -name 'docker-compose.yaml' \
                -o -name 'compose.yml' -o -name 'compose.yaml' \) -print0 | sort -z)

    echo "Found $found compose file(s), added $added."
}

cmd_list() {
    local i=0 f
    [[ -n $(read_list) ]] || { echo "(no managed files)"; return 0; }
    while IFS= read -r f; do
        i=$((i+1))
        local note=""
        [[ -f $f ]] || note="  [MISSING]"
        printf '%3d  %s%s\n' "$i" "$f" "$note"
    done < <(read_list)
}

cmd_remove() {
    local sel=${1:-}
    [[ -n $sel ]] || die "usage: $0 remove <n|path>"
    local target; target=$(resolve_targets "$sel") || exit 1
    local tmp; tmp=$(mktemp)
    grep -Fxv -- "$target" "$LIST_FILE" > "$tmp"
    mv "$tmp" "$LIST_FILE"
    echo "removed: $target"
}

cmd_update() {
    need_compose
    local f rc=0
    while IFS= read -r f; do
        echo "=== Updating $f"
        [[ -f $f ]] || { echo "missing file, skipping" >&2; rc=1; continue; }
        dc "$f" pull --ignore-buildable 2>/dev/null || dc "$f" pull || { rc=1; continue; }
        # --build only matters for services with a build: section; harmless otherwise
        dc "$f" up -d --build --remove-orphans || rc=1
    done < <(resolve_targets "${1:-all}")
    return $rc
}

# Print the first version line of a command inside a container, or nothing.
probe() { # probe <file> <service> <cmd...>
    local file=$1 svc=$2; shift 2
    dc "$file" exec -T "$svc" "$@" 2>&1 | head -n1 | tr -d '\r'
}

version_of() { # version_of <file> <service> <nginx|apache|php>
    local file=$1 svc=$2 out=""
    case $3 in
        nginx)
            out=$(probe "$file" "$svc" nginx -v)
            [[ $out == *nginx* && $out != *"not found"* && $out != *"executable file"* ]] && echo "${out#*: }" ;;
        apache)
            for c in httpd apache2 apache2ctl; do
                out=$(probe "$file" "$svc" $c -v)
                if [[ $out == *"Server version"* ]]; then echo "${out#*: }"; return; fi
            done ;;
        php)
            out=$(probe "$file" "$svc" php -v)
            [[ $out == PHP\ * ]] && echo "${out%% (*}" ;;
    esac
}

cmd_versions() {
    need_compose
    local f svc
    while IFS= read -r f; do
        echo "=== $f"
        [[ -f $f ]] || { echo "  missing file"; continue; }
        local -a running
        mapfile -t running < <(dc "$f" ps --services --status running 2>/dev/null)
        if [[ ${#running[@]} -eq 0 ]]; then
            echo "  not running"
            continue
        fi
        for svc in "${running[@]}"; do
            local line="" sw v
            for sw in nginx apache php; do
                v=$(version_of "$f" "$svc" "$sw")
                [[ -n $v ]] && line+="$sw: $v; "
            done
            printf '  %-20s %s\n' "$svc" "${line:-none of nginx/apache/php found}"
        done
    done < <(resolve_targets "${1:-all}")
}

usage() { sed -n '2,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

case ${1:-} in
    enlist)   shift; cmd_enlist "$@";;
    list)     cmd_list;;
    update)   shift; cmd_update "$@";;
    versions) shift; cmd_versions "$@";;
    remove)   shift; cmd_remove "$@";;
    -h|--help|help|"") usage;;
    *) usage; exit 1;;
esac
