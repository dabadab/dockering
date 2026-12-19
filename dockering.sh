#!/usr/bin/env bash
# dockering.sh - maintain a list of docker compose projects.
#
# Usage:
#   dockering.sh enlist <dir>        find compose files under <dir>, ask which to manage
#   dockering.sh list                list managed compose files
#   dockering.sh update [<n|path>|all]  pull + recreate one (by number or path) or all
#   dockering.sh versions [<n|path>|all]  show nginx/apache/php versions in running services
#   dockering.sh audit [<n|path>|all]  check those versions for known CVEs (NVD, needs curl+jq)
#   dockering.sh remove <n|path>     remove an entry from the managed list
#
# Problems are written to stderr; exit status is 1 if any were reported, else 0.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIST_FILE="${DOCKERING_LIST:-$SCRIPT_DIR/managed.list}"

die() { echo "error: $*" >&2; exit 1; }
# Problems go to stderr; every warning is self-contained (names the compose file).
# Every warning counts as a problem; the script exits 1 if there was any.
PROBLEMS=0
warn() { echo "WARNING: $*" >&2; PROBLEMS=$((PROBLEMS+1)); }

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
        [[ -f $f ]] || { warn "$f: compose file is missing, skipped"; rc=1; continue; }
        dc "$f" pull --ignore-buildable 2>/dev/null || dc "$f" pull \
            || { warn "$f: pull failed, not updated"; rc=1; continue; }
        # --build only matters for services with a build: section; harmless otherwise
        dc "$f" up -d --build --remove-orphans || { warn "$f: up -d failed"; rc=1; }
    done < <(resolve_targets "${1:-all}")
    return $rc
}

# Fill RUNNING with the running services of <file>. On failure warn and return 1.
running_services() {
    local out err
    RUNNING=()
    if ! out=$(dc "$1" ps --services --status running 2>/dev/null); then
        err=$(dc "$1" ps --services --status running 2>&1 >/dev/null | head -n3 | tr '\n' ' ')
        warn "$1: cannot query docker compose: ${err:-unknown error}"
        return 1
    fi
    [[ -n $out ]] && mapfile -t RUNNING <<<"$out"
    return 0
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
        [[ -f $f ]] || { echo "  missing file"; warn "$f: compose file is missing"; continue; }
        running_services "$f" || continue
        if [[ ${#RUNNING[@]} -eq 0 ]]; then
            echo "  not running"
            continue
        fi
        for svc in "${RUNNING[@]}"; do
            local line="" sw v
            for sw in nginx apache php; do
                v=$(version_of "$f" "$svc" "$sw")
                [[ -n $v ]] && line+="$sw: $v; "
            done
            printf '  %-20s %s\n' "$svc" "${line:-none of nginx/apache/php found}"
        done
    done < <(resolve_targets "${1:-all}")
}

# --- vulnerability audit (NVD) ----------------------------------------------
NVD_URL="${NVD_URL:-https://services.nvd.nist.gov/rest/json/cves/2.0}"
NVD_CACHE_DIR="${NVD_CACHE_DIR:-$SCRIPT_DIR/.cache/nvd}"
NVD_CACHE_MIN=60
NVD_LAST_CALL=0

plain_version() { grep -oE '[0-9]+(\.[0-9]+)+' <<<"$1" | head -n1; }

# CPE without version: the version is passed as a range so NVD evaluates the
# affected-version ranges (a versioned virtualMatchString alone also matches
# CVEs whose CPE has a wildcard version).
cpe_of() { # cpe_of <nginx|apache|php>
    case $1 in
        nginx)  echo "cpe:2.3:a:f5:nginx";;
        apache) echo "cpe:2.3:a:apache:http_server";;
        php)    echo "cpe:2.3:a:php:php";;
    esac
}

# Fill the cache file for <product> <version> unless it is fresh.
# Return: 0 fresh/updated, 2 query failed but a stale cache is used, 1 failed.
nvd_query() {
    local sw=$1 ver=$2
    local cache="$NVD_CACHE_DIR/${sw}_${ver}.json"
    mkdir -p "$NVD_CACHE_DIR"
    if [[ -f $cache && -n $(find "$cache" -mmin -"$NVD_CACHE_MIN" 2>/dev/null) ]]; then
        return 0
    fi

    # Without an API key NVD allows 5 requests / 30 s: keep a safe distance.
    if [[ -z ${NVD_API_KEY:-} ]]; then
        local wait=$(( NVD_LAST_CALL + 7 - $(date +%s) ))
        (( NVD_LAST_CALL > 0 && wait > 0 )) && sleep "$wait"
    fi
    NVD_LAST_CALL=$(date +%s)

    local -a hdr=()
    [[ -n ${NVD_API_KEY:-} ]] && hdr=(-H "apiKey: $NVD_API_KEY")
    local raw tmp
    tmp=$(mktemp)
    if raw=$(curl -fsS -m 60 "${hdr[@]}" -G "$NVD_URL" \
                --data-urlencode "virtualMatchString=$(cpe_of "$sw")" \
                --data-urlencode "versionStart=$ver" -d versionStartType=including \
                --data-urlencode "versionEnd=$ver" -d versionEndType=including \
                --data-urlencode "resultsPerPage=2000" 2>/dev/null) &&
       jq -e '
         [ .vulnerabilities[]?.cve
           | select(.vulnStatus != "Rejected")
           | (first(.metrics.cvssMetricV31[]?, .metrics.cvssMetricV30[]?,
                    .metrics.cvssMetricV2[]?) // {}) as $m
           | { id: .id,
               score: ($m.cvssData.baseScore // 0),
               sev: (($m.cvssData.baseSeverity // $m.baseSeverity // "UNKNOWN") | ascii_upcase) } ]
         | sort_by(-.score)' <<<"$raw" >"$tmp" 2>/dev/null; then
        mv "$tmp" "$cache"
        return 0
    fi
    rm -f "$tmp"
    [[ -f $cache ]] && return 2
    return 1
}

print_audit() { # print_audit <file> <svc> <sw> <version>
    local file=$1; shift
    local svc=$1 sw=$2 ver=$3 rc=0 cache
    cache="$NVD_CACHE_DIR/${sw}_${ver}.json"
    nvd_query "$sw" "$ver" || rc=$?
    if (( rc == 1 )); then
        printf '  %-20s %-7s %-10s could not query NVD\n' "$svc" "$sw" "$ver"
        warn "$file: service $svc: $sw $ver could not be checked, NVD query failed (offline? rate limit?)"
        return
    fi
    local total crit high med low
    read -r total crit high med low < <(jq -r '
        [length,
         (map(select(.sev=="CRITICAL"))|length),
         (map(select(.sev=="HIGH"))|length),
         (map(select(.sev=="MEDIUM"))|length),
         (map(select(.sev=="LOW"))|length)] | @tsv' "$cache")
    local stale=""
    if (( rc == 2 )); then
        stale="  (NVD query failed, showing cached data)"
        warn "$file: service $svc: NVD query for $sw $ver failed, result below is from an outdated cache"
    fi
    if (( total == 0 )); then
        printf '  %-20s %-7s %-10s no known CVEs%s\n' "$svc" "$sw" "$ver" "$stale"
        return
    fi
    printf '  %-20s %-7s %-10s CRITICAL %d  HIGH %d  MEDIUM %d  LOW %d  (%d CVEs)%s\n' \
        "$svc" "$sw" "$ver" "$crit" "$high" "$med" "$low" "$total" "$stale"
    local n=$(( crit + high )) shown=10
    PROBLEMS=$((PROBLEMS+1))
    {
        echo "WARNING: $file: service $svc: $sw $ver has $total known CVEs (CRITICAL $crit, HIGH $high, MEDIUM $med, LOW $low)"
        jq -r --argjson max "$shown" \
            '[.[] | select(.sev=="CRITICAL" or .sev=="HIGH")][:$max][]
             | "    \(.id)  \(.score)  \(.sev)"' "$cache"
        (( n > shown )) && echo "    ... and $((n - shown)) more critical/high"
    } >&2
    jq -r --argjson max "$shown" \
        '[.[] | select(.sev=="CRITICAL" or .sev=="HIGH")][:$max][]
         | "      \(.id)  \(.score)  \(.sev)"' "$cache"
    (( n > shown )) && echo "      ... and $((n - shown)) more critical/high"
}

cmd_audit() {
    need_compose
    command -v curl >/dev/null || die "curl is required for audit"
    command -v jq   >/dev/null || die "jq is required for audit"
    local f svc
    while IFS= read -r f; do
        echo "=== $f"
        [[ -f $f ]] || { echo "  missing file"; warn "$f: compose file is missing"; continue; }
        running_services "$f" || continue
        if [[ ${#RUNNING[@]} -eq 0 ]]; then
            echo "  not running"
            continue
        fi
        for svc in "${RUNNING[@]}"; do
            local sw v found=0
            for sw in nginx apache php; do
                v=$(plain_version "$(version_of "$f" "$svc" "$sw")")
                [[ -n $v ]] || continue
                found=1
                print_audit "$f" "$svc" "$sw" "$v"
            done
            (( found )) || printf '  %-20s none of nginx/apache/php found\n' "$svc"
        done
    done < <(resolve_targets "${1:-all}")
    echo
    echo "Note: matches are based on upstream version numbers from NVD. Distro images"
    echo "(Debian/Ubuntu) backport security fixes without changing the version, so"
    echo "results can over-report. Results are cached for ${NVD_CACHE_MIN} minutes."
}

usage() { sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

case ${1:-} in
    enlist)   shift; cmd_enlist "$@";;
    list)     cmd_list;;
    update)   shift; cmd_update "$@";;
    versions) shift; cmd_versions "$@";;
    audit)    shift; cmd_audit "$@";;
    remove)   shift; cmd_remove "$@";;
    -h|--help|help|"") usage; exit 0;;
    *) usage; exit 1;;
esac
# Exit status: 0 = all OK, 1 = at least one problem was reported on stderr.
(( PROBLEMS == 0 ))
