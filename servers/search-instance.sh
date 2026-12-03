#!/bin/bash
# ============================================================
# @name:        Search Instance
# @description: Cari VM berdasarkan nama atau ID, tampilkan project, domain, fixed IP, dan floating IP
# @mutates:     no
# @requires:    admin, jq
# @tags:        servers, search, network
# ============================================================

set -o errexit
set -o nounset
set -o pipefail

usage() {
    cat <<'EOF'
Usage: search-instance.sh [--exact | --regex] [--project NAMA|ID] [--limit N]
                          [--detail] [--csv | --csv=PATH] [--ids PATH] [--] [QUERY]

Cari instance (semua project) berdasarkan nama atau ID, lalu tampilkan
project, domain, fixed IP, floating IP, dan volume yang terpasang. Read-only.

Tanpa QUERY (mis. dari TUI) query dibaca dari terminal; setelah satu
pencarian ditawarkan pencarian berikutnya (kosong atau "q" = keluar).

QUERY:
  UUID lengkap      cari langsung berdasarkan ID (lintas project, huruf kecil)
  selain itu        cari berdasarkan nama:
    default         substring, tidak membedakan huruf besar/kecil; karakter
                    khusus regex diperlakukan literal ("web.01", "a+b", "[x]")
    --exact         nama persis (membedakan huruf besar/kecil)
    --regex         regex mentah, sintaks jq (Oniguruma), membedakan huruf
                    besar/kecil (pakai "(?i)" untuk sebaliknya). Selalu
                    mengambil daftar instance lengkap (bisa lambat).

Opsi:
  --project P       Persempit ke satu project (nama atau ID). Nama yang ada
                    di lebih dari satu domain ditolak: pakai ID.
  --limit N         Maksimum hasil yang ditampilkan (default 50, 1-1000).
                    Jika lebih, jumlah total ditampilkan; CSV/.ids hanya
                    memuat hasil yang ditampilkan.
  --detail          Tampilan detail per instance (otomatis jika tepat 1 hasil)
  --csv             Simpan ke /tmp/search-instance-<YYYYmmdd-HHMMSS>.csv
  --csv=PATH        Simpan ke PATH (tidak boleh sudah ada)
  --ids PATH        Tulis Instance ID hasil ke file .ids (format input
                    servers/live-migrate.sh --file); tidak boleh sudah ada
  -h, --help        Tampilkan help

Mode interaktif: --csv=PATH / --ids PATH dipakai untuk pencarian pertama;
pencarian berikutnya mendapat akhiran -2, -3, ... (file tidak pernah ditimpa).
Tanpa hasil: tidak ada file yang dibuat.

Tampilan:
  Banyak hasil : ID, Name, Status, Project, Domain, Fixed IP, Floating IP,
                 Volumes (jumlah volume terpasang)
  Detail       : ID, Name, Status, Power State, Host, AZ, Flavor, Created,
                 Project/Domain (nama + ID), per port: Port ID, Network,
                 MAC, Fixed IP (IPv6 bentuk kanonik) + floating IP-nya,
                 per volume: ID, Name, Device, Size, Type, Status, Bootable
  Project/domain yang tidak ada lagi: "(not found: <id>)"; lookup yang
  gagal: "(lookup failed: <id>)" dan exit code 1. Tanpa port/floating IP/
  volume: "-". Region tanpa layanan volume (Cinder): Volumes "n/a".

CSV (permission 600, satu baris per fixed IP):
  Instance ID,Instance Name,Status,Host,Project ID,Project Name,Domain ID,
  Domain Name,Network,Port ID,Fixed IP,Floating IP

Environment:
  OSOPS_OS_CMD                Perintah OpenStack CLI (default: openstack)
  OSOPS_CURL                  Perintah curl (default: curl; opsional)
  OSOPS_COMPUTE_API_VERSION   Compute microversion (default 2.47: nama flavor)
  OSOPS_SEARCH_BATCH          device_id/port_id per request API (default 50)
  OSOPS_SEARCH_OUTPUT_DIR     Direktori file CSV default (default /tmp)
EOF
}

for _arg in "$@"; do
    [[ "$_arg" == "--" ]] && break
    if [[ "$_arg" == "-h" || "$_arg" == "--help" ]]; then
        usage
        exit 0
    fi
done

# Logging terpusat (lib/logging.sh)
# shellcheck source=../lib/logging.sh
if ! source "${OSOPS_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/lib/logging.sh" 2>/dev/null; then
    echo "❌ lib/logging.sh tidak ditemukan. Periksa instalasi toolkit (install.sh)."
    exit 1
fi
log_init

# Akses API langsung (token lewat stdin curl, endpoint dari catalog)
# shellcheck source=../lib/api.sh
if ! source "$OSOPS_HOME/lib/api.sh" 2>/dev/null; then
    echo "❌ lib/api.sh tidak ditemukan. Periksa instalasi toolkit (install.sh)."
    exit 1
fi

# Bentuk kanonik IP (ip_normalize)
# shellcheck source=../lib/netinfo.sh
if ! source "$OSOPS_HOME/lib/netinfo.sh" 2>/dev/null; then
    echo "❌ lib/netinfo.sh tidak ditemukan. Periksa instalasi toolkit (install.sh)."
    exit 1
fi

# ============================================================
# Konfigurasi
# ============================================================

MODE="substring"       # substring | exact | regex (query nama)
PROJECT_ARG=""
PROJECT_ID=""
LIMIT=50
DETAIL=0
CSV_ON=0
CSV_PATH=""            # kosong = path default
IDS_PATH=""
QUERY=""
HAVE_QUERY=0

if [[ -n "${OSOPS_OS_CMD:-}" ]]; then
    read -ra OS_CMD <<< "$OSOPS_OS_CMD"
else
    OS_CMD=(openstack)
fi

COMPUTE_API_VERSION="${OSOPS_COMPUTE_API_VERSION:-2.47}"
COMPUTE_MAX=""
BATCH="${OSOPS_SEARCH_BATCH:-50}"
OUTPUT_DIR="${OSOPS_SEARCH_OUTPUT_DIR:-/tmp}"
CLI_PARALLEL=4

REGION="-"
AUTH_HOST="-"
WORK_DIR=""
XARGS_PID=""
SEARCH_NO=0
SEARCH_FAILED=0        # pencarian terakhir gagal / lookup sebagian gagal
ANY_FAILED=0
NET_API_STATE=""       # "" | ok | fail (Neutron API, sekali per run)
PROJECTS_STATE=""
DOMAINS_STATE=""
NETWORKS_STATE=""
SUBNETS_STATE=""
FIPS_STATE="ok"
VOLS_STATE=""          # ok | fail | na (tanpa layanan volume)

UUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

if [[ -t 1 ]]; then
    C_RED=$'\e[31m'
    C_YELLOW=$'\e[33m' C_RESET=$'\e[0m'
else
    C_RED="" C_YELLOW="" C_RESET=""
fi

# ============================================================
# Helpers
# ============================================================

die() {
    echo "${C_RED}❌ $1${C_RESET}"
    log_error -q "$1"
    exit "${2:-1}"
}

warn() {
    echo "${C_YELLOW}⚠️  $1${C_RESET}"
    log_warn -q "$1"
}

# Error di dalam satu pencarian: tidak keluar (mode interaktif lanjut)
search_error() {
    echo "${C_RED}❌ $1${C_RESET}"
    log_error -q "$1"
    SEARCH_FAILED=1
}

last_error_line() {
    grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n 1 | cut -c1-300
}

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

ask() {
    local __ask_reply=""
    printf '%s' "$2" > /dev/tty
    IFS= read -r __ask_reply < /dev/tty || __ask_reply=""
    printf -v "$1" '%s' "$__ask_reply"
}

# mv_ge A B => true jika microversion A >= B
mv_ge() {
    local a_maj="${1%%.*}" a_min="${1#*.}" b_maj="${2%%.*}" b_min="${2#*.}"
    (( a_maj > b_maj || (a_maj == b_maj && a_min >= b_min) ))
}

# Pesan "tidak ditemukan" dari OSC (OSC 5.x/7.x: "No server with a name or ID of '<x>' exists.")
is_not_found_text() {
    grep -qiE "no server with a name or id of|could not be found|\\(HTTP 404\\)" "$1" 2>/dev/null
}

# ============================================================
# OpenStack CLI wrapper (read-only: tidak ada os_run)
# ============================================================

os_cli() {
    "${OS_CMD[@]}" "$@"
}

# Seperti os_cli dengan compute microversion yang di-pin
os_compute() {
    "${OS_CMD[@]}" --os-compute-api-version "$COMPUTE_API_VERSION" "$@"
}

# ============================================================
# Setup: argumen, dependency, region
# ============================================================

need_value() {
    [[ -n "${2:-}" ]] || die "$1 membutuhkan nilai."
}

# check_new_file OPT PATH — file belum ada, direktori ada dan bisa ditulis
check_new_file() {
    local dir
    [[ -e "$2" || -L "$2" ]] && die "$1: file sudah ada (tidak ditimpa): $2"
    dir="$(dirname -- "$2")"
    [[ -d "$dir" ]] || die "$1: direktori tidak ada: $dir"
    [[ -w "$dir" ]] || die "$1: direktori tidak bisa ditulis: $dir"
    return 0
}

parse_args() {
    local -a pos=()
    local -i n_mode=0 n_regex=0
    while (( $# > 0 )); do
        case "$1" in
            --exact)      MODE="exact"; n_mode+=1; shift ;;
            --regex)      MODE="regex"; n_regex+=1; shift ;;
            --project)    need_value "$1" "${2:-}"; PROJECT_ARG="$2"; shift 2 ;;
            --project=*)  PROJECT_ARG="${1#*=}"; need_value --project "$PROJECT_ARG"; shift ;;
            --limit)      need_value "$1" "${2:-}"; LIMIT="$2"; shift 2 ;;
            --limit=*)    LIMIT="${1#*=}"; shift ;;
            --detail)     DETAIL=1; shift ;;
            --csv)        CSV_ON=1; shift ;;
            --csv=*)      CSV_ON=1; CSV_PATH="${1#*=}"; need_value --csv= "$CSV_PATH"; shift ;;
            --ids)        need_value "$1" "${2:-}"; IDS_PATH="$2"; shift 2 ;;
            --ids=*)      IDS_PATH="${1#*=}"; need_value --ids "$IDS_PATH"; shift ;;
            --)           shift; pos+=("$@"); break ;;
            -*)           die "Opsi tidak dikenal: $1 (lihat --help)" ;;
            *)            pos+=("$1"); shift ;;
        esac
    done

    if (( n_mode > 0 && n_regex > 0 )); then
        die "--exact dan --regex tidak bisa dipakai bersamaan."
    fi
    if (( ${#pos[@]} > 1 )); then
        die "QUERY harus satu argumen (nama dengan spasi: beri tanda kutip)."
    fi
    if (( ${#pos[@]} == 1 )); then
        QUERY="${pos[0]}"
        HAVE_QUERY=1
    fi

    if [[ ! "$LIMIT" =~ ^[0-9]+$ ]] || (( LIMIT < 1 || LIMIT > 1000 )); then
        die "--limit harus angka 1-1000 (dapat: $LIMIT)."
    fi
    if [[ ! "$BATCH" =~ ^[0-9]+$ ]] || (( BATCH < 1 || BATCH > 200 )); then
        die "OSOPS_SEARCH_BATCH harus angka 1-200 (dapat: $BATCH)."
    fi
    [[ "$COMPUTE_API_VERSION" =~ ^2\.[0-9]+$ ]] || \
        die "OSOPS_COMPUTE_API_VERSION tidak valid: $COMPUTE_API_VERSION"

    if (( CSV_ON )); then
        if [[ -n "$CSV_PATH" ]]; then
            check_new_file --csv "$CSV_PATH"
        else
            [[ -d "$OUTPUT_DIR" ]] || die "Direktori output tidak ada: $OUTPUT_DIR"
            [[ -w "$OUTPUT_DIR" ]] || die "Direktori output tidak bisa ditulis: $OUTPUT_DIR"
        fi
    fi
    [[ -n "$IDS_PATH" ]] && check_new_file --ids "$IDS_PATH"
    if [[ -n "$IDS_PATH" && -n "$CSV_PATH" && "$IDS_PATH" == "$CSV_PATH" ]]; then
        die "--csv dan --ids tidak boleh memakai file yang sama."
    fi
    return 0
}

require_deps() {
    command -v jq >/dev/null 2>&1 || \
        die "jq tidak ditemukan. Install jq terlebih dahulu (dnf/apt install jq)."
    command -v "${OS_CMD[0]}" >/dev/null 2>&1 || \
        die "OpenStack CLI tidak ditemukan: ${OS_CMD[0]}"
    command -v xargs >/dev/null 2>&1 || die "xargs tidak ditemukan (findutils)."
    return 0
}

make_work_dir() {
    WORK_DIR="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/search-instance.XXXXXX")" || \
        die "Gagal membuat direktori sementara di ${TMPDIR:-/tmp}."
    API_WORK_DIR="$WORK_DIR"
}

# descendants PID — semua turunan PID (pre-order)
descendants() {
    local c
    for c in $(pgrep -P "$1" 2>/dev/null); do
        echo "$c"
        descendants "$c"
    done
}

# Worker xargs mengabaikan SIGINT (proses async shell non-interaktif): hentikan
# xargs agar tidak memulai worker baru, lalu TERM seluruh pohon prosesnya
# (bash -c, openstack CLI, dan anaknya).
kill_workers() {
    local -a pids=()
    if [[ -n "$XARGS_PID" ]]; then
        kill -STOP "$XARGS_PID" 2>/dev/null || true
        mapfile -t pids < <(descendants "$XARGS_PID")
        (( ${#pids[@]} > 0 )) && { kill -TERM "${pids[@]}" 2>/dev/null || true; }
        kill -TERM "$XARGS_PID" 2>/dev/null || true
        kill -CONT "$XARGS_PID" 2>/dev/null || true
        XARGS_PID=""
    fi
    return 0
}

# Dipanggil lib/logging.sh saat script keluar (normal, error, sinyal)
on_exit() {
    kill_workers
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf "$WORK_DIR"
    fi
    api_cleanup
    return 0
}

# Region: OS_REGION_NAME; tanpa itu (mis. OS_CLOUD / clouds.yaml) region
# endpoint compute di catalog, jika hanya ada satu.
detect_region() {
    local host json
    REGION="${OS_REGION_NAME:-}"
    if [[ -z "$REGION" ]] && json="$(os_cli catalog show compute -f json 2>/dev/null)"; then
        REGION="$(jq -r '[ (.endpoints // [])[] | (.region_id // .region // empty) ] | unique
                         | if length == 1 then .[0] else empty end' <<< "$json" 2>/dev/null)" || REGION=""
    fi
    REGION="${REGION:--}"
    host="${OS_AUTH_URL:-}"
    host="${host#*://}"
    host="${host%%/*}"
    [[ -z "$host" && -n "${OS_CLOUD:-}" ]] && host="clouds.yaml: $OS_CLOUD"
    AUTH_HOST="${host:--}"
    echo "🌐 Region  : $REGION (auth: $AUTH_HOST)"
    log_event CONTEXT "region=$REGION" "auth_host=$AUTH_HOST"
}

# Maksimum compute microversion cloud. Di bawah versi yang di-pin (2.47):
# pakai 2.1, kolom Flavor berisi flavor ID.
check_microversion() {
    local json
    if json="$(os_cli versions show --service compute -f json 2>/dev/null)"; then
        COMPUTE_MAX="$(jq -r '[ .[] | select((.Status // "" | ascii_upcase) == "CURRENT")
                                     | ."Max Microversion" // empty | tostring ] | first // empty' <<< "$json" 2>/dev/null)" || COMPUTE_MAX=""
    fi
    if [[ "$COMPUTE_MAX" =~ ^2\.[0-9]+$ ]] && ! mv_ge "$COMPUTE_MAX" "$COMPUTE_API_VERSION"; then
        warn "Compute API maksimum $COMPUTE_MAX < $COMPUTE_API_VERSION: memakai 2.1 (Flavor berisi flavor ID)."
        COMPUTE_API_VERSION="2.1"
    fi
    log_event MICROVERSION "compute_max=${COMPUTE_MAX:--}" "used=$COMPUTE_API_VERSION"
    return 0
}

# ============================================================
# Lookup project/domain/network/subnet (sekali per run, di-cache)
# ============================================================

# load_map NAME STATEVAR JQ CMD... — hasil jq di $WORK_DIR/NAME.json; gagal → {} + state fail
load_map() {
    local name="$1" statevar="$2" filter="$3" errf="$WORK_DIR/$1.err"
    shift 3
    [[ -n "${!statevar}" ]] && return 0
    if os_cli "$@" > "$WORK_DIR/$name.raw" 2>"$errf" &&
            jq "$filter" "$WORK_DIR/$name.raw" > "$WORK_DIR/$name.json" 2>/dev/null; then
        printf -v "$statevar" '%s' ok
        log_result "resource=$name" action=lookup result=SUCCESS "count=$(jq length "$WORK_DIR/$name.json")"
    else
        printf -v "$statevar" '%s' fail
        echo '{}' > "$WORK_DIR/$name.json"
        warn "Gagal mengambil $name ($(last_error_line "$errf")); kolom terkait berisi (lookup failed: <id>)."
        log_result "resource=$name" action=lookup result=FAILED "msg=$(last_error_line "$errf")"
    fi
    rm -f "$WORK_DIR/$name.raw"
    return 0
}

load_projects() {
    load_map projects PROJECTS_STATE \
        '[ .[] | { key: (.ID // .id), value: { name: (.Name // .name // ""),
                                               domain_id: (."Domain ID" // .domain_id // "") } } ] | from_entries' \
        project list --long -f json
}

load_identity() {
    load_projects
    load_map domains DOMAINS_STATE \
        '[ .[] | { key: (.ID // .id), value: (.Name // .name // "") } ] | from_entries' \
        domain list -f json
}

load_networks() {
    load_map networks NETWORKS_STATE \
        '[ .[] | { key: (.ID // .id), value: (.Name // .name // "") } ] | from_entries' \
        network list -f json
}

# Hanya untuk fallback CLI: port list OSC tidak memuat network_id
load_subnets() {
    load_map subnets SUBNETS_STATE \
        '[ .[] | { key: (.ID // .id), value: (.Network // .network_id // "") } ] | from_entries' \
        subnet list -f json
}

# --project NAMA|ID → PROJECT_ID (dari project list; tidak ada lookup terpisah)
resolve_project() {
    local arg="$PROJECT_ARG" res n
    [[ -n "$arg" ]] || return 0
    load_projects
    if [[ "$PROJECTS_STATE" == "fail" ]]; then
        if [[ "$arg" =~ ^[0-9a-fA-F]{32}$ || "$arg" =~ $UUID_RE ]]; then
            PROJECT_ID="${arg,,}"
            warn "Project list gagal; --project dipakai apa adanya sebagai ID: $PROJECT_ID"
            return 0
        fi
        die "Project list gagal; --project '$arg' tidak bisa di-resolve (pakai project ID)."
    fi
    res="$(jq -r --arg a "$arg" '
        if has($a) then "id\t\($a)"
        else [ to_entries[] | select(.value.name == $a) ] as $m
          | if ($m | length) == 1 then "id\t\($m[0].key)"
            elif ($m | length) == 0 then "none"
            else "multi\t" + ([ $m[] | "\(.key) (domain \(.value.domain_id))" ] | join(", ")) end
        end' "$WORK_DIR/projects.json")"
    case "$res" in
        id$'\t'*)    PROJECT_ID="${res#*$'\t'}" ;;
        none)        die "Project tidak ditemukan: $arg" ;;
        multi$'\t'*) n="${res#*$'\t'}"; die "Nama project '$arg' ada di lebih dari satu domain; pakai ID: $n" ;;
    esac
    echo "📁 Project : $arg ($PROJECT_ID)"
    log_event PROJECT "arg=$arg" "project_id=$PROJECT_ID"
    return 0
}

# ============================================================
# 1. Instance
# ============================================================

# Filter --name yang dikirim ke Nova: HANYA untuk mempersempit, hasil akhir
# selalu ditentukan jq. Nova memperlakukan name sebagai regex tanpa anchor,
# dengan dialek/case-sensitivity yang bergantung backend DB (MySQL/MariaDB
# REGEXP + collation, PostgreSQL "~" case-sensitive, "|" di-escape di MySQL).
# Maka yang dikirim: potongan [A-Za-z0-9_-] terpanjang dari query, setiap
# huruf sebagai [xX] — selalu superset hasil yang benar di backend mana pun.
# Kosong = tanpa filter nama (daftar lengkap). Dipanggil lewat $(...): LC_ALL
# hanya berlaku di subshell (byte-wise, huruf non-ASCII memutus potongan).
server_name_filter() {
    LC_ALL=C
    local q="$1" run="" best="" out="" c i
    for (( i = 0; i < ${#q}; i++ )); do
        c="${q:i:1}"
        if [[ "$c" == [A-Za-z0-9_-] ]]; then
            run+="$c"
        else
            (( ${#run} > ${#best} )) && best="$run"
            run=""
        fi
    done
    (( ${#run} > ${#best} )) && best="$run"
    for (( i = 0; i < ${#best}; i++ )); do
        c="${best:i:1}"
        if [[ "$c" == [A-Za-z] ]]; then
            out+="[${c,,}${c^^}]"
        else
            out+="$c"
        fi
    done
    printf '%s' "$out"
}

# Normalisasi output "server list --long" (OSC 5.5.x/7.x) dan "server show"
# shellcheck disable=SC2016  # program jq, bukan ekspansi shell
JQ_NORM_SERVER='
def str: if . == null then "" else tostring end;
def power_text:
  if . == null or . == "" then ""
  elif type == "number" or (type == "string" and test("^[0-9]+$")) then
    ({ "0": "NOSTATE", "1": "Running", "3": "Paused", "4": "Shutdown", "6": "Crashed", "7": "Suspended" }[tostring]
     // tostring)
  else tostring end;
def flav:
  if type == "object" then (.original_name // .name // .id // "" | str)
  elif type == "string" then .
  else "" end;
def norm: {
  id: (.id // .ID | str),
  name: (.name // .Name | str),
  status: (.status // .Status | str),
  power: ((."OS-EXT-STS:power_state" // ."Power State" // .power_state) | power_text),
  host: (."OS-EXT-SRV-ATTR:host" // .Host // .compute_host // .hypervisor_hostname | str),
  az: (."OS-EXT-AZ:availability_zone" // ."Availability Zone" // .availability_zone | str),
  flavor: ((.flavor // .Flavor // ."Flavor Name" // ."Flavor ID") | flav),
  created: (.created // ."Created At" // .created_at | str),
  project_id: (.project_id // .tenant_id // ."Project ID" | str) };
'

# Saring ulang sesuai mode (semantik sebenarnya), --project, urutkan
# shellcheck disable=SC2016
JQ_MATCH='
def esc: gsub("(?<c>[\\\\^$.|?*+()\\[\\]{}])"; "\\\(.c)");
($q | esc) as $lit
| [ .[]
    | select($pid == "" or .project_id == $pid)
    | select(if $mode == "uuid" then (.id | ascii_downcase) == $q
             elif $mode == "exact" then .name == $q
             elif $mode == "regex" then (.name | test($q))
             else (.name | test($lit; "i")) end) ]
| unique_by(.id)
| sort_by([ (.name | ascii_downcase), .name, .project_id, .id ])
'

# fetch_by_id UUID OUT — satu "server show"; 0 hasil hanya jika OSC bilang
# not found ATAU API GET /servers/<id> menjawab 404. Return 1 = error.
fetch_by_id() {
    local id="$1" out="$2" errf="$WORK_DIR/show.err" raw="$WORK_DIR/show.raw"
    if os_compute server show "$id" -f json > "$raw" 2>"$errf"; then
        jq "$JQ_NORM_SERVER"' [ norm ]' "$raw" > "$out" 2>/dev/null || {
            search_error "Output server show tidak bisa diparse."
            return 1
        }
        return 0
    fi
    if is_not_found_text "$errf"; then
        echo '[]' > "$out"
        log_event NOT_FOUND "resource=$id" "via=cli-message"
        return 0
    fi
    # Teks pesan tidak dikenali: konfirmasi lewat Nova API (404 = tidak ada)
    local cli_err
    cli_err="$(last_error_line "$errf")"
    if api_compute_setup && ! api_get "$API_ENDPOINT/servers/$id" "$WORK_DIR/show-api.json"; then
        if [[ "$API_REASON" =~ (error|status)[:\ ]+404 ]]; then
            echo '[]' > "$out"
            API_HEADERS=()
            log_event NOT_FOUND "resource=$id" "via=api-404" "cli_msg=$cli_err"
            return 0
        fi
    fi
    API_HEADERS=()
    search_error "server show $id gagal: ${cli_err:-tidak ada pesan}"
    return 1
}

api_compute_setup() {
    api_setup compute || return 1
    # Endpoint compute di catalog biasanya sudah memuat versi (/v2.1 atau
    # /v2.1/<project_id>); tambahkan /v2.1 jika belum
    if [[ ! "$API_ENDPOINT" =~ /v2(\.[0-9]+)?(/[0-9a-fA-F-]+)?$ ]]; then
        API_ENDPOINT="$API_ENDPOINT/v2.1"
    fi
    API_HEADERS=("OpenStack-API-Version: compute $COMPUTE_API_VERSION"
                 "X-OpenStack-Nova-API-Version: $COMPUTE_API_VERSION")
    return 0
}

# fetch_by_name QUERY OUT — server list (semua halaman: tanpa --limit)
fetch_by_name() {
    local q="$1" out="$2" filter="" errf="$WORK_DIR/list.err" raw="$WORK_DIR/list.raw"
    local -a args=(server list --all-projects --long -n)

    if [[ "$MODE" != "regex" ]]; then
        filter="$(server_name_filter "$q")"
    fi
    if [[ -n "$filter" ]]; then
        args+=("--name=$filter")
    elif [[ "$MODE" == "regex" ]]; then
        echo "ℹ️  --regex: daftar instance diambil lengkap${PROJECT_ID:+ (project $PROJECT_ID)}, disaring di jq."
    else
        echo "ℹ️  Query tanpa huruf/angka ASCII: daftar instance diambil lengkap${PROJECT_ID:+ (project $PROJECT_ID)}, disaring di jq."
    fi
    [[ -n "$PROJECT_ID" ]] && args+=(--project "$PROJECT_ID")
    # Kolom eksplisit; kolom yang tidak dikenal versi OSC ini dibuang cliff
    args+=(-c ID -c Name -c Status -c "Power State" -c Host -c "Availability Zone"
           -c Flavor -c "Flavor Name" -c "Project ID" -c "Created At" -f json)
    log_event QUERY "server_name_filter=${filter:--}" "project_id=${PROJECT_ID:--}"

    if ! os_compute "${args[@]}" > "$raw" 2>"$errf"; then
        search_error "server list gagal: $(last_error_line "$errf")"
        return 1
    fi
    if ! jq "$JQ_NORM_SERVER"' if type == "array" then [ .[] | norm ] else error("bukan array") end' \
            "$raw" > "$out" 2>/dev/null; then
        search_error "Output server list tidak bisa diparse."
        return 1
    fi
    return 0
}

# ============================================================
# 2. Port dan floating IP (hanya instance yang ditampilkan)
# ============================================================

# shellcheck disable=SC2016
JQ_NORM_NET='
def str: if . == null then "" else tostring end;
def ipl:
  if type == "array" then map({ ip_address: (.ip_address | str | ascii_downcase), subnet_id: (.subnet_id | str) })
  elif type == "string" then [ scan("ip_address=.([0-9A-Fa-f.:/]*)., subnet_id=.([0-9A-Za-z-]*).") ]
                             | map({ ip_address: (.[0] | ascii_downcase), subnet_id: .[1] })
  else [] end;
def norm_port($dev): {
  id: (.id // .ID | str),
  device_id: (if (.device_id | str) != "" then (.device_id | str) else $dev end),
  network_id: (.network_id | str), net_err: "",
  mac: (.mac_address // ."MAC Address" | str),
  fixed_ips: ((.fixed_ips // ."Fixed IP Addresses") | ipl) };
def norm_fip: {
  ip: (.floating_ip_address // ."Floating IP Address" | str | ascii_downcase),
  fixed: (.fixed_ip_address // ."Fixed IP Address" | str | ascii_downcase),
  port_id: (.port_id // .Port | str) };
'

# api_batch PATH KEY PARAM IDSFILE OUT — ?PARAM=a&PARAM=b per batch, gabung ke OUT
api_batch() {
    local path="$1" key="$2" param="$3" idsf="$4" out="$5" i q id
    local -a ids=() files=()
    mapfile -t ids < "$idsf"
    for (( i = 0; i < ${#ids[@]}; i += BATCH )); do
        q=""
        for id in "${ids[@]:i:BATCH}"; do
            [[ "$id" =~ ^[0-9A-Za-z-]+$ ]] && q+="${q:+&}$param=$id"
        done
        [[ -n "$q" ]] || continue
        api_collect "$path" "$q" "$key" "$WORK_DIR/batch-$key-$i.json" || return 1
        files+=("$WORK_DIR/batch-$key-$i.json")
    done
    if (( ${#files[@]} == 0 )); then
        echo '[]' > "$out"
    else
        jq -s '[ .[][] ]' "${files[@]}" > "$out"
    fi
    return 0
}

# fetch_net_api IDS PORTS FIPS — Neutron API; return 1 = API tidak bisa dipakai
fetch_net_api() {
    local idsf="$1" ports="$2" fips="$3"
    [[ "$NET_API_STATE" == "fail" ]] && return 1
    API_HEADERS=()
    if ! api_setup network /v2.0; then
        NET_API_STATE="fail"
        return 1
    fi
    NET_API_STATE="ok"
    api_batch ports ports device_id "$idsf" "$WORK_DIR/ports.raw" || return 1
    jq "$JQ_NORM_NET"' [ .[] | norm_port("") ] | unique_by(.id)' "$WORK_DIR/ports.raw" > "$ports" || return 1
    jq -r '.[].id' "$ports" > "$WORK_DIR/port-ids"
    api_batch floatingips floatingips port_id "$WORK_DIR/port-ids" "$WORK_DIR/fips.raw" || return 1
    jq "$JQ_NORM_NET"' [ .[] | norm_fip ]' "$WORK_DIR/fips.raw" > "$fips" || return 1
    log_result resource=ports action=lookup result=SUCCESS method=api "instances=$(grep -c . "$idsf" || true)" \
        "count=$(jq length "$ports")" "batch=$BATCH"
    log_result resource=floatingips action=lookup result=SUCCESS method=api "count=$(jq length "$fips")"
    return 0
}

# parallel_ports DIR — "port list --device-id <id> --long -f json" per ID di
# DIR/ids, maksimal CLI_PARALLEL proses. Hasil DIR/<id>.json atau DIR/<id>.err.
parallel_ports() {
    local dir="$1" total done_n
    total="$(grep -c . "$dir/ids" || true)"
    (( total > 0 )) || return 0

    # shellcheck disable=SC2016  # dievaluasi oleh bash -c, bukan di sini
    xargs -P "$CLI_PARALLEL" -n 1 -a "$dir/ids" bash -c '
        d="$1"; shift
        id="${!#}"
        set -- "${@:1:$#-1}"
        if "$@" port list --device-id "$id" --long -f json > "$d/$id.tmp" 2> "$d/$id.err"; then
            mv "$d/$id.tmp" "$d/$id.json"
            rm -f "$d/$id.err"
        else
            rm -f "$d/$id.tmp"
        fi
        : > "$d/$id.done"
    ' _ "$dir" "${OS_CMD[@]}" &
    XARGS_PID=$!

    while kill -0 "$XARGS_PID" 2>/dev/null; do
        done_n="$(find "$dir" -maxdepth 1 -name '*.done' | wc -l)"
        [[ -t 1 ]] && printf '\r  port list: %d/%d' "$done_n" "$total"
        sleep 0.3
    done
    wait "$XARGS_PID" 2>/dev/null || true
    XARGS_PID=""
    [[ -t 1 ]] && printf '\r'
    printf '  port list: %d/%d selesai\n' "$(find "$dir" -maxdepth 1 -name '*.done' | wc -l)" "$total"
    return 0
}

# fetch_net_cli IDS PORTS FIPS PFAIL — fallback: port list per instance (paralel),
# network dari subnet list, floating IP dari satu floating ip list.
fetch_net_cli() {
    local idsf="$1" ports="$2" fips="$3" pfail="$4" dir="$WORK_DIR/cli-ports" id n failed=0
    local -a files=() failed_ids=()
    rm -rf "$dir"
    mkdir -p "$dir"
    cp "$idsf" "$dir/ids"
    n="$(grep -c . "$idsf" || true)"
    warn "Mode fallback CLI: port list per instance untuk $n instance (maks $CLI_PARALLEL paralel)."
    (( n > 20 )) && warn "Lebih dari 20 instance: fallback CLI bisa lambat (persempit query atau kecilkan --limit)."
    log_event METHOD method=cli "instances=$n" "parallel=$CLI_PARALLEL" "reason=${API_REASON:-api gagal}"

    parallel_ports "$dir"
    load_subnets

    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        if [[ -f "$dir/$id.json" ]] &&
                jq --arg dev "$id" "$JQ_NORM_NET"' [ .[] | norm_port($dev) ]' "$dir/$id.json" > "$dir/$id.norm" 2>/dev/null; then
            files+=("$dir/$id.norm")
        else
            failed=$(( failed + 1 ))
            failed_ids+=("$id")
            log_warn -q "port list --device-id $id gagal: $(last_error_line "$dir/$id.err")"
        fi
    done < "$idsf"

    if (( ${#files[@]} > 0 )); then
        # network_id dari subnet (port list OSC tidak memuat network_id)
        jq -s --slurpfile S "$WORK_DIR/subnets.json" --arg sstate "$SUBNETS_STATE" '
            $S[0] as $S
            | [ .[][]
                | (.fixed_ips[0].subnet_id // "") as $sid
                | if $sid == "" then .
                  elif $S[$sid] != null then .network_id = $S[$sid]
                  elif $sstate == "fail" then .net_err = "(lookup failed: subnet \($sid))"
                  else .net_err = "(not found: subnet \($sid))" end ]
            | unique_by(.id)' "${files[@]}" > "$ports"
    else
        echo '[]' > "$ports"
    fi
    printf '%s\n' "${failed_ids[@]}" | jq -R 'select(length > 0)' | jq -s '.' > "$pfail"

    local errf="$WORK_DIR/fips-cli.err"
    if os_cli floating ip list --long -f json > "$WORK_DIR/fips.raw" 2>"$errf" &&
            jq "$JQ_NORM_NET"' [ .[] | norm_fip ]' "$WORK_DIR/fips.raw" > "$fips" 2>/dev/null; then
        FIPS_STATE="ok"
        log_result resource=floatingips action=lookup result=SUCCESS method=cli "count=$(jq length "$fips")"
    else
        FIPS_STATE="fail"
        echo '[]' > "$fips"
        warn "Gagal mengambil floating IP ($(last_error_line "$errf")); kolom Floating IP berisi (lookup failed)."
        log_result resource=floatingips action=lookup result=FAILED method=cli "msg=$(last_error_line "$errf")"
    fi

    if (( failed > 0 )); then
        warn "$failed dari $n port list gagal; kolom port/IP instance tersebut berisi (lookup failed)."
        log_result resource=ports action=lookup result=FAILED method=cli "instances=$n" "failed=$failed"
    else
        log_result resource=ports action=lookup result=SUCCESS method=cli "instances=$n" "count=$(jq length "$ports")"
    fi
    return 0
}

fetch_net() {
    local idsf="$1" ports="$2" fips="$3" pfail="$4"
    FIPS_STATE="ok"
    echo '[]' > "$pfail"
    if fetch_net_api "$idsf" "$ports" "$fips"; then
        return 0
    fi
    if [[ "$NET_API_STATE" == "ok" ]]; then
        warn "Request Neutron API gagal ($API_REASON)."
    else
        warn "Neutron API tidak tersedia ($API_REASON)."
    fi
    fetch_net_cli "$idsf" "$ports" "$fips" "$pfail"
}

# ============================================================
# 2b. Volume (Cinder): satu daftar massal semua project, di-join lewat
# attachments[].server_id. Cinder tidak bisa memfilter volume per server.
# ============================================================

# Normalisasi GET volumes/detail dan "volume list --long -f json" (OSC 5.5.2/7.x)
# shellcheck disable=SC2016
JQ_NORM_VOL='
def str: if . == null then "" else tostring end;
[ .[] | {
    id: (.id // .ID | str),
    name: (.name // .Name | str),
    size: (.size // .Size | str),
    status: (.status // .Status | str),
    type: (.volume_type // .Type | str),
    bootable: (.bootable // .Bootable | str | ascii_downcase),
    attachments: [ ((.attachments // ."Attached to") | if type == "array" then .[] else empty end)
                   | objects | { server_id: (.server_id | str), device: (.device | str) } ] } ]
'

# Pesan "service tidak ada di catalog" (OSC: "service <x> not found")
is_missing_service() {
    [[ "$1" =~ (service [^ ]+ not found|endpoint for [^ ]+ service .*not found|tidak ditemukan di catalog|[Nn]o (service|endpoint)) ]]
}

# fetch_volumes OUT — VOLS_STATE = ok | fail | na (tidak ada layanan volume)
fetch_volumes() {
    local out="$1" raw="$WORK_DIR/volumes.raw" errf="$WORK_DIR/volumes.err" svc reason="" missing=0
    VOLS_STATE="fail"
    API_HEADERS=()
    for svc in volumev3 block-storage; do
        if api_setup "$svc"; then
            if api_collect volumes/detail "all_tenants=1" volumes "$raw" &&
                    jq "$JQ_NORM_VOL" "$raw" > "$out" 2>/dev/null; then
                VOLS_STATE="ok"
                log_result resource=volumes action=lookup result=SUCCESS method=api "service=$svc" \
                    "count=$(jq length "$out")"
                return 0
            fi
            reason="$API_REASON"
            break
        fi
        reason="$API_REASON"
        is_missing_service "$API_REASON" && missing=$(( missing + 1 ))
    done

    # Fallback CLI (API tidak tersedia / gagal); layanan tidak ada di catalog
    # dilaporkan di bawah jika CLI juga tidak menemukannya
    if (( missing < 2 )); then
        warn "Cinder API tidak bisa dipakai (${reason:--}); memakai volume list CLI."
    fi
    if os_cli volume list --all-projects --long -f json > "$raw" 2>"$errf" &&
            jq "$JQ_NORM_VOL" "$raw" > "$out" 2>/dev/null; then
        VOLS_STATE="ok"
        log_result resource=volumes action=lookup result=SUCCESS method=cli "count=$(jq length "$out")" \
            "api_reason=${reason:--}"
        return 0
    fi
    echo '[]' > "$out"
    if (( missing == 2 )) && is_missing_service "$(last_error_line "$errf")"; then
        VOLS_STATE="na"
        echo "ℹ️  Layanan volume (Cinder) tidak ada di catalog region ini; kolom Volumes: n/a."
        log_result resource=volumes action=lookup result=SKIPPED "reason=tidak ada layanan volume di catalog"
        return 0
    fi
    warn "Gagal mengambil volume (api: ${reason:--}; cli: $(last_error_line "$errf")); kolom Volumes berisi (lookup failed)."
    log_result resource=volumes action=lookup result=FAILED "msg=$(last_error_line "$errf")"
    return 0
}

# Peta IPv6 → bentuk kanonik (lib/netinfo.sh); satu kali per alamat unik
canon_ipv6() {
    local ports="$1" fips="$2" out="$3" ip c
    : > "$WORK_DIR/v6.tsv"
    while IFS= read -r ip; do
        if c="$(ip_normalize "$ip")"; then
            printf '%s\t%s\n' "$ip" "$c" >> "$WORK_DIR/v6.tsv"
        else
            log_warn -q "fixed IP tidak valid (ditulis apa adanya)"
        fi
    done < <(jq -r -n --slurpfile p "$ports" --slurpfile f "$fips" '
        [ ($p[0][] | .fixed_ips[].ip_address), ($f[0][] | .fixed) ]
        | map(select(type == "string" and test(":"))) | unique[]')
    jq -R 'split("\t") | { key: .[0], value: .[1] }' "$WORK_DIR/v6.tsv" | jq -s 'from_entries' > "$out"
}

# ============================================================
# 3. Gabung, tampilkan, simpan
# ============================================================

# Instance + project/domain + port/network/floating IP
# shellcheck disable=SC2016
JQ_ROWS='
def miss($state; $id): if $state == "fail" then "(lookup failed: \($id))" else "(not found: \($id))" end;
def ip4key: split(".") | map(tonumber? // 0);
def iporder: sort_by(if test(":") then [1, [], .] else [0, ip4key, ""] end);
$P[0] as $P | $D[0] as $D | $N[0] as $N | $V6[0] as $V6
| $ports[0] as $ports | $fips[0] as $fips | $pfail[0] as $pfail | $vols[0] as $vols
| def canon: ($V6[.] // .);
  [ .[] | . as $s
    | ($P[$s.project_id] // null) as $p
    | (if $p != null then ($p.domain_id // "") else "" end) as $did
    | ($pfail | index($s.id) != null) as $portfail
    | [ $ports[] | select(.device_id == $s.id) | . as $pt
        | { id, mac,
            network_id,
            network_name: (if .net_err != "" then .net_err
                           elif .network_id == "" then "-"
                           else ($N[.network_id] // miss($nstate; .network_id)) end),
            net_failed: ((.net_err | startswith("(lookup failed"))
                         or (.network_id != "" and $N[.network_id] == null and $nstate == "fail")),
            ips: ([ .fixed_ips[] | .ip_address | select(. != "") | canon ] | unique | iporder
                  | map(. as $ip
                        | { ip: $ip,
                            fips: (if $fstate == "fail" then null
                                   else [ $fips[] | select(.port_id == $pt.id and (.fixed | canon) == $ip) | .ip ]
                                        | unique end) })) } ]
      | sort_by([ (.network_name | ascii_downcase), .id ]) as $pl
    | (if $vstate != "ok" then null
       else [ $vols[] | select(any(.attachments[]; .server_id == $s.id))
              | . + { device: ([ .attachments[] | select(.server_id == $s.id) | .device ] | first // "") }
              | del(.attachments) ]
            | sort_by([ (.device == ""), .device, .id ]) end) as $vl
    | $s + {
        project_name: (if $s.project_id == "" then "-"
                       elif $p != null then $p.name
                       else miss($pstate; $s.project_id) end),
        domain_id: (if $did == "" then "-" else $did end),
        domain_name: (if $did == "" then "-" else ($D[$did] // miss($dstate; $did)) end),
        ports_failed: $portfail,
        ports: (if $portfail then [] else $pl end),
        fixed_text: (if $portfail then "(lookup failed)"
                     else ([ $pl[].ips[].ip ] | if length == 0 then "-" else join(", ") end) end),
        float_text: (if $portfail then "(lookup failed)"
                     elif $fstate == "fail" and ([ $pl[].ips[] ] | length) > 0 then "(lookup failed)"
                     else ([ $pl[].ips[].fips[]? ] | unique | if length == 0 then "-" else join(", ") end) end),
        lookup_failed: (($s.project_id != "" and $p == null and $pstate == "fail")
                        or ($did != "" and $D[$did] == null and $dstate == "fail")
                        or $portfail
                        or ($fstate == "fail" and ([ $pl[].ips[] ] | length) > 0)
                        or any($pl[]; .net_failed)
                        or $vstate == "fail"),
        volumes: $vl,
        vol_text: (if $vstate == "fail" then "(lookup failed)"
                   elif $vstate == "na" then "n/a"
                   elif ($vl | length) == 0 then "-"
                   else ($vl | length | tostring) end) } ]
'

# shellcheck disable=SC2016
JQ_DISPLAY_DEFS='
def clean: tostring | gsub("[[:cntrl:]]"; "?");
def dash: if . == null or . == "" then "-" else . end;
def pad($n): if $n > 0 then . + (" " * $n) else . end;
'

# shellcheck disable=SC2016
JQ_TABLE='
[ .[] | [ .id, (.name | dash | clean), (.status | dash), (.project_name | clean), (.domain_name | clean),
          .fixed_text, .float_text, .vol_text ] ] as $rows
| [ "ID", "Name", "Status", "Project", "Domain", "Fixed IP", "Floating IP", "Volumes" ] as $h
| [ range(0; 8) as $i | ([ $h[$i], $rows[][$i] ] | map(length) | max) ] as $w
| def line($r): [ range(0; 8) as $i | ($r[$i] | pad($w[$i] - ($r[$i] | length))) ] | join("  ") | sub(" +$"; "");
  line($h), line([ $w[] | "-" * . ]), ($rows[] | line(.))
'

# shellcheck disable=SC2016
JQ_DETAIL='
def kv($k; $v): "  " + ($k | pad(12 - length)) + ": " + ($v | dash | clean);
def withid($n; $id): if $id == "" or $id == "-" then ($n | dash)
                     elif ($n | startswith("(")) then $n
                     else "\($n) (\($id))" end;
def fiptext: if . == null then "(lookup failed)" elif length == 0 then "-" else join(", ") end;
.[]
| "",
  "── \(.name | dash | clean)",
  kv("ID"; .id), kv("Name"; .name), kv("Status"; .status), kv("Power State"; .power),
  kv("Host"; .host), kv("AZ"; .az), kv("Flavor"; .flavor), kv("Created"; .created),
  kv("Project"; withid(.project_name; .project_id)),
  kv("Domain"; withid(.domain_name; .domain_id)),
  (if .ports_failed then kv("Port"; "(lookup failed)")
   elif (.ports | length) == 0 then kv("Port"; "-")
   else (.ports | to_entries[]
         | .key as $k | .value
         | kv("Port \($k + 1)"; .id),
           ("    " + kv("Network"; withid(.network_name; .network_id))),
           ("    " + kv("MAC"; .mac)),
           (if (.ips | length) == 0 then ("    " + kv("Fixed IP"; "-"))
            else (.ips[] | "    " + kv("Fixed IP"; .ip) + "  → Floating IP: " + (.fips | fiptext)) end))
   end),
  (if .volumes == null then kv("Volume"; .vol_text)
   elif (.volumes | length) == 0 then kv("Volume"; "-")
   else (.volumes | to_entries[]
         | .key as $k | .value
         | kv("Volume \($k + 1)"; .id),
           ("    " + kv("Name"; .name)),
           ("    " + kv("Device"; .device)),
           ("    " + kv("Size"; (if .size == "" then "" else "\(.size) GB" end))),
           ("    " + kv("Type"; .type)),
           ("    " + kv("Status"; .status)),
           ("    " + kv("Bootable"; .bootable)))
   end)
'

# Satu baris per fixed IP; instance tanpa port / port tanpa IP: "-"
# shellcheck disable=SC2016
JQ_CSV='
def fiptext: if . == null then "(lookup failed)" elif length == 0 then "-" else join(";") end;
.[] as $s
| (if $s.ports_failed then [[ "(lookup failed)", "(lookup failed)", "(lookup failed)", "(lookup failed)" ]]
   elif ($s.ports | length) == 0 then [[ "-", "-", "-", "-" ]]
   else [ $s.ports[] as $p
          | if ($p.ips | length) == 0 then [ $p.network_name, $p.id, "-", "-" ]
            else ($p.ips[] | [ $p.network_name, $p.id, .ip, (.fips | fiptext) ]) end ] end)[] as $x
| [ $s.id, $s.name, $s.status, $s.host, $s.project_id, $s.project_name, $s.domain_id, $s.domain_name ] + $x
| map(. // "" | tostring | if . == "" then "-" else . end)
| @csv'

CSV_HEADER="Instance ID,Instance Name,Status,Host,Project ID,Project Name,Domain ID,Domain Name,Network,Port ID,Fixed IP,Floating IP"

# numbered_path PATH N — PATH untuk pencarian ke-N (N>1: akhiran -N sebelum ekstensi)
numbered_path() {
    local p="$1" n="$2" dir base ext
    (( n <= 1 )) && { printf '%s' "$p"; return 0; }
    dir="$(dirname -- "$p")"
    base="$(basename -- "$p")"
    if [[ "$base" == ?*.* ]]; then
        ext=".${base##*.}"
        base="${base%.*}"
    else
        ext=""
    fi
    printf '%s/%s-%s%s' "$dir" "$base" "$n" "$ext"
}

# unique_path PATH — PATH, atau PATH dengan akhiran -2..-100 jika sudah ada
unique_path() {
    local p="$1" n=1 cand="$1"
    while [[ -e "$cand" || -L "$cand" ]]; do
        n=$(( n + 1 ))
        (( n <= 100 )) || return 1
        cand="$(numbered_path "$p" "$n")"
    done
    printf '%s' "$cand"
}

# write_file PATH CONTENTFILE — umask 077 + noclobber: permission 600, tidak menimpa
write_file() {
    local path="$1" src="$2" errf="$WORK_DIR/write.err"
    if ! ( umask 077; set -o noclobber; cat "$src" > "$path" ) 2>"$errf"; then
        search_error "Gagal menulis $path: $(last_error_line "$errf")"
        return 1
    fi
    chmod 600 "$path" 2>/dev/null || true
    return 0
}

write_outputs() {
    local rows="$1" count="$2" query="$3" path base
    if (( CSV_ON )); then
        if [[ -n "$CSV_PATH" ]]; then
            path="$(numbered_path "$CSV_PATH" "$SEARCH_NO")"
            [[ "$SEARCH_NO" -gt 1 ]] && path="$(unique_path "$path")"
        else
            base="${OUTPUT_DIR%/}/search-instance-$(date +%Y%m%d-%H%M%S).csv"
            path="$(unique_path "$base")" || path=""
        fi
        if [[ -z "$path" ]]; then
            search_error "Tidak bisa menentukan nama file CSV unik."
        else
            { printf '%s\n' "$CSV_HEADER"; jq -r "$JQ_CSV" "$rows"; } > "$WORK_DIR/out.csv"
            if write_file "$path" "$WORK_DIR/out.csv"; then
                echo "💾 CSV     : $path"
                log_event OUTPUT type=csv "file=$path" "instances=$count" \
                    "rows=$(( $(wc -l < "$WORK_DIR/out.csv") - 1 ))"
            fi
        fi
    fi
    if [[ -n "$IDS_PATH" ]]; then
        path="$(numbered_path "$IDS_PATH" "$SEARCH_NO")"
        if [[ "$SEARCH_NO" -gt 1 ]] && ! path="$(unique_path "$path")"; then
            search_error "Tidak bisa menentukan nama file .ids unik."
            return 0
        fi
        { printf '# query=%s mode=%s generated=%s count=%s source=search-instance\n' \
              "$query" "$4" "$(date -Iseconds)" "$count"
          jq -r '.[].id' "$rows"; } > "$WORK_DIR/out.ids"
        if write_file "$path" "$WORK_DIR/out.ids"; then
            echo "💾 IDs     : $path  (servers/live-migrate.sh --file $path)"
            log_event OUTPUT type=ids "file=$path" "instances=$count"
        fi
    fi
    return 0
}

# ============================================================
# 4. Satu pencarian
# ============================================================

# validate_query Q — 0 = valid; pesan error sudah ditampilkan
validate_query() {
    local q="$1"
    if [[ -z "$q" ]]; then
        search_error "Query tidak boleh kosong atau hanya spasi."
        return 1
    fi
    if [[ "$q" == *[[:cntrl:]]* ]]; then
        search_error "Query berisi karakter kontrol."
        return 1
    fi
    if (( ${#q} > 255 )); then
        search_error "Query terlalu panjang (maks 255 karakter, batas nama Nova)."
        return 1
    fi
    if [[ "$MODE" == "regex" && ! "$q" =~ $UUID_RE ]] &&
            ! jq -n --arg r "$q" '"" | test($r)' >/dev/null 2>&1; then
        search_error "Regex tidak valid (sintaks jq/Oniguruma): $q"
        return 1
    fi
    return 0
}

# do_search QUERY — selalu return 0; kegagalan di SEARCH_FAILED
do_search() {
    local q kind servers="$WORK_DIR/servers.json" matched="$WORK_DIR/matched.json"
    local shown="$WORK_DIR/shown.json" rows="$WORK_DIR/rows.json" total n
    q="$(trim "$1")"
    SEARCH_FAILED=0
    SEARCH_NO=$(( SEARCH_NO + 1 ))

    validate_query "$q" || { ANY_FAILED=1; return 0; }
    if [[ "$q" =~ $UUID_RE ]]; then
        q="${q,,}"
        kind="uuid"
    else
        kind="$MODE"
    fi
    log_event INPUT "search=$SEARCH_NO" "mode=$kind" "query=$q" "project=${PROJECT_ARG:--}" "limit=$LIMIT"
    echo
    echo "🔎 Mencari ($kind): $q${PROJECT_ID:+  [project $PROJECT_ID]}"

    if [[ "$kind" == "uuid" ]]; then
        fetch_by_id "$q" "$servers" || { ANY_FAILED=1; return 0; }
    else
        fetch_by_name "$q" "$servers" || { ANY_FAILED=1; return 0; }
    fi
    jq --arg q "$q" --arg mode "$kind" --arg pid "$PROJECT_ID" "$JQ_MATCH" "$servers" > "$matched"
    total="$(jq length "$matched")"
    jq --argjson n "$LIMIT" '.[:$n]' "$matched" > "$shown"
    n="$(jq length "$shown")"

    if [[ "$kind" == "uuid" && "$total" == 0 && -n "$PROJECT_ID" && "$(jq length "$servers")" != 0 ]]; then
        echo "ℹ️  Instance $q ada, tetapi tidak di project $PROJECT_ID."
    fi
    log_result resource=servers action=lookup result=SUCCESS "mode=$kind" "count=$total" "shown=$n" \
        "truncated=$(( total > n ? 1 : 0 ))"

    if (( total == 0 )); then
        echo "${C_YELLOW}Tidak ada instance yang cocok.${C_RESET}"
        if (( CSV_ON )) || [[ -n "$IDS_PATH" ]]; then
            echo "   (tidak ada file yang dibuat)"
        fi
        log_event SEARCH_SUMMARY "search=$SEARCH_NO" "mode=$kind" total=0 shown=0 partial=0
        return 0
    fi

    # Lookup (di-cache per run) + port/floating IP hasil yang ditampilkan
    load_identity
    load_networks
    jq -r '.[].id' "$shown" > "$WORK_DIR/ids"
    fetch_net "$WORK_DIR/ids" "$WORK_DIR/ports.json" "$WORK_DIR/fips.json" "$WORK_DIR/pfail.json"
    canon_ipv6 "$WORK_DIR/ports.json" "$WORK_DIR/fips.json" "$WORK_DIR/v6.json"
    fetch_volumes "$WORK_DIR/volumes.json"

    jq --slurpfile P "$WORK_DIR/projects.json" --slurpfile D "$WORK_DIR/domains.json" \
        --slurpfile N "$WORK_DIR/networks.json" --slurpfile V6 "$WORK_DIR/v6.json" \
        --slurpfile ports "$WORK_DIR/ports.json" --slurpfile fips "$WORK_DIR/fips.json" \
        --slurpfile pfail "$WORK_DIR/pfail.json" --slurpfile vols "$WORK_DIR/volumes.json" \
        --arg pstate "$PROJECTS_STATE" --arg dstate "$DOMAINS_STATE" --arg nstate "$NETWORKS_STATE" \
        --arg fstate "$FIPS_STATE" --arg vstate "$VOLS_STATE" \
        "$JQ_ROWS" "$shown" > "$rows"

    echo
    if (( DETAIL || n == 1 )); then
        jq -r "$JQ_DISPLAY_DEFS$JQ_DETAIL" "$rows"
    else
        jq -r "$JQ_DISPLAY_DEFS$JQ_TABLE" "$rows"
    fi
    echo
    if (( total > n )); then
        echo "${C_YELLOW}ℹ️  Ditampilkan $n dari $total hasil; CSV/.ids hanya memuat $n.${C_RESET}"
        echo "   Persempit query (mis. --exact, --project) atau naikkan --limit."
    else
        echo "Total: $total instance"
    fi

    local lf
    lf="$(jq '[ .[] | select(.lookup_failed) ] | length' "$rows")"
    if (( lf > 0 )); then
        echo "${C_RED}❌ Sebagian lookup gagal untuk $lf instance; lihat peringatan di atas (exit 1).${C_RESET}"
        SEARCH_FAILED=1
    fi

    write_outputs "$rows" "$n" "$q" "$kind"
    (( SEARCH_FAILED )) && ANY_FAILED=1
    log_event SEARCH_SUMMARY "search=$SEARCH_NO" "mode=$kind" "total=$total" "shown=$n" \
        "truncated=$(( total > n ? 1 : 0 ))" "lookup_failed=$lf" "partial=$SEARCH_FAILED"
    return 0
}

main() {
    parse_args "$@"
    require_deps

    echo "========================================"
    echo "            Search Instance"
    echo "========================================"

    log_event OPTIONS "mode=$MODE" "project=${PROJECT_ARG:--}" "limit=$LIMIT" "detail=$DETAIL" \
        "csv=$CSV_ON" "csv_path=${CSV_PATH:--}" "ids_path=${IDS_PATH:--}" "os_cmd=${OS_CMD[*]}" \
        "curl=$API_CURL" "compute_api=$COMPUTE_API_VERSION" "batch=$BATCH"

    if (( ! HAVE_QUERY )); then
        ( : < /dev/tty ) 2>/dev/null || \
            die "Tidak ada terminal (/dev/tty); berikan QUERY sebagai argumen (lihat --help)."
    fi

    LOG_EXIT_HOOK=on_exit
    LOG_INTERRUPT_HOOK=kill_workers
    make_work_dir
    detect_region
    check_microversion
    resolve_project

    local q
    if (( HAVE_QUERY )); then
        do_search "$QUERY"
    else
        while true; do
            echo
            if (( SEARCH_NO == 0 )); then
                ask q "Nama atau ID instance (kosong/q = keluar): "
            else
                ask q "Cari lagi — nama atau ID (kosong/q = keluar): "
            fi
            q="$(trim "$q")"
            [[ -z "$q" || "$q" == "q" ]] && break
            do_search "$q"
        done
    fi

    echo
    echo "Log : ${LOG_FILE:-(logging nonaktif)}"
    log_event SUMMARY "region=$REGION" "searches=$SEARCH_NO" "failed=$ANY_FAILED"
    (( ANY_FAILED )) && exit 1
    return 0
}

main "$@"
