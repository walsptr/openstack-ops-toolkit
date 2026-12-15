#!/bin/bash
# ============================================================
# @name:        Migrate Volume
# @description: Migrasi volume ke pool Cinder lain (batch), pool dipilih manual atau otomatis sesuai volume type
# @mutates:     yes
# @requires:    admin, jq, cinder
# @tags:        volumes, migrate, storage
# ============================================================

set -o errexit
set -o nounset
set -o pipefail

usage() {
    cat <<'EOF'
Usage: migrate-volume.sh [--volumes ID1,ID2,... | --file PATH]
                         [--pool HOST@BACKEND#POOL | --auto-pool] [--include-uncertain]
                         [--allow-in-use] [--force-host-copy] [--lock-volume]
                         [--no-confirm] [--parallel N] [--dry-run]
                         [--interval DETIK] [--timeout DETIK]
       migrate-volume.sh --list-pools

Migrasi volume Cinder ke pool lain dengan "cinder migrate <volume> <pool>",
lalu memantau migration_status, status, dan host sampai selesai.

Input volume (pilih satu; tanpa keduanya: paste interaktif):
  --volumes LIST       ID dipisah koma
  --file PATH          File: satu ID per baris atau dipisah koma, # = komentar
  Paste interaktif: satu ID per baris, dipisah koma, atau campuran; akhiri
  dengan baris kosong atau Ctrl-D. CRLF, spasi, komentar, dan duplikat
  dibersihkan; ID yang bukan UUID dilewati (SKIPPED) beserta alasannya.

Pool tujuan:
  --pool POOL          Satu pool untuk semua volume (nama persis
                       host@backend#pool). Volume yang type-nya tidak cocok
                       dengan pool itu dilewati.
  (default)            Per volume type: picker pool kandidat (cocok, bukan
                       pool asal, kapasitas cukup), urut kapasitas terbesar
  --auto-pool          Tanpa picker: pool cocok dengan kapasitas terbesar
                       per type
  --include-uncertain  Pool "tidak pasti" (extra_specs yang tidak bisa
                       dievaluasi) ikut ditawarkan / diizinkan, dengan label
  --list-pools         Tampilkan pool, kapasitas, dan matriks pool x volume
                       type, lalu keluar (read-only)

Pre-check dan eksekusi:
  --allow-in-use       Izinkan volume in-use (migrasi lewat Nova swap volume,
                       butuh konfirmasi tambahan)
  --force-host-copy    Kirim --force-host-copy True (jika didukung client)
  --lock-volume        Kirim --lock-volume True (jika didukung client;
                       hanya berlaku untuk volume available)
  --no-confirm         Tanpa konfirmasi per volume: rencana lengkap lalu
                       SATU konfirmasi batch (ketik jumlah volume)
  --parallel N         Jalankan sampai N migrasi bersamaan (maks. 3, default 1)
  --dry-run            Hanya pre-check dan rencana, tanpa migrasi
  --interval DETIK     Interval polling (default 10)
  --timeout DETIK      Batas pemantauan per volume (default 3600; akhiran m
                       untuk menit). Timeout hanya menghentikan pemantauan;
                       migrasi tetap berjalan (Cinder tidak punya abort).
  -h, --help           Tampilkan help

Konfirmasi per volume: y = migrate, n = lewati, c = ganti pool tujuan untuk
volume ini, q = hentikan batch. Ctrl-C tidak membatalkan migrasi yang sudah
diminta; script menampilkan volume yang masih bermigrasi dan cara mengeceknya.

Environment:
  OSOPS_OS_CMD                  Perintah OpenStack CLI (default: openstack)
  OSOPS_CINDER_CMD              Perintah cinder CLI (default: cinder)
  OSOPS_FZF, OSOPS_CURL         Pengganti fzf / curl
  OSOPS_VOLUME_API_VERSION      Volume microversion (default 3.48, minimum 3.13)
  OSOPS_MIGRATE_DETECT_TIMEOUT  Batas waktu (detik) sampai migrasi terdeteksi
                                berjalan setelah diterima (default 60)

cinder (python-cinderclient) tidak membaca OS_CLOUD/clouds.yaml: RC file
harus mengekspor OS_AUTH_URL, OS_USERNAME, dst.
EOF
}

for _arg in "$@"; do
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

# Akses API langsung (pool scheduler-stats, pesan error volume)
# shellcheck source=../lib/api.sh
if ! source "$OSOPS_HOME/lib/api.sh" 2>/dev/null; then
    echo "❌ lib/api.sh tidak ditemukan. Periksa instalasi toolkit (install.sh)."
    exit 1
fi

# ============================================================
# Konfigurasi
# ============================================================

INTERVAL=10
TIMEOUT_SPEC=3600
TIMEOUT_SEC=3600
DETECT_SEC="${OSOPS_MIGRATE_DETECT_TIMEOUT:-60}"
PARALLEL=1
DRY_RUN=0
NO_CONFIRM=0
LIST_POOLS=0
AUTO_POOL=0
INCLUDE_UNCERTAIN=0
ALLOW_IN_USE=0
FORCE_HOST_COPY=0
LOCK_VOLUME=0
VOLUMES_ARG=""
INPUT_FILE=""
POOL_ARG=""
INPUT_MODE=""

# Volume microversion (satu tempat, bisa di-override):
#   3.13 group_id di "volume show" (pre-check generic group).
# "cinder migrate" sendiri tidak butuh microversion (3.16 hanya untuk
# --cluster, tidak dipakai); force_host_copy/lock_volume ada sejak v2.
VOLUME_API_VERSION="${OSOPS_VOLUME_API_VERSION:-3.48}"
MV_VOLUME_REQUIRED="3.13"
# Compute: hanya "server show" untuk vm_state instance (volume in-use).
# 2.1 = baseline Nova API v2.1, didukung setiap cloud; tidak ada fitur
# yang bergantung pada microversion lebih tinggi.
COMPUTE_API_VERSION="${OSOPS_COMPUTE_API_VERSION:-2.1}"

# Wrapper CLI. Array tidak bisa di-export, jadi override lewat string,
# mis. RHOSO: OSOPS_OS_CMD="oc exec -n openstack openstackclient -- openstack"
if [[ -n "${OSOPS_OS_CMD:-}" ]]; then
    read -ra OS_CMD <<< "$OSOPS_OS_CMD"
else
    OS_CMD=(openstack)
fi
if [[ -n "${OSOPS_CINDER_CMD:-}" ]]; then
    read -ra CINDER_CMD <<< "$OSOPS_CINDER_CMD"
else
    CINDER_CMD=(cinder)
fi
read -ra FZF_CMD <<< "${OSOPS_FZF:-fzf}"

US=$'\x1f'

WORK_DIR=""
POOL_SOURCE=""
REPORT_FILE=""
LOCK_FILE=""
BATCH_STARTED=0
MIGRATING_ID=""
MIG_START=0
MODE="fg"
OUT_FD=""
CHOICE=""
PICKED=""
SKIP_REASON=""
WARN_MSG=""
RESULT=""
RESULT_MSG=""
N_LINES=0
N_DUP=0
N_INVALID=0
CINDER_OK=0
CINDER_REASON=""

ENTRIES=()          # urutan input (termasuk ID tidak valid)
POOLS=()            # nama pool (host@backend#pool)
TYPE_NAMES=()       # nama volume type (urutan list)
RESULTS=()          # id US result US dur US msg
APPROVED=()         # volume yang disetujui (mode paralel)
declare -A COUNTS=()
declare -A TYPE_SPECS=()     # nama type -> JSON extra_specs ("null" = tidak terbaca)
declare -A PROJECT_NAMES=()
declare -A VI=()             # id -> info volume (lihat remember_volume)
declare -A PLAN_DST=()       # id -> pool tujuan
declare -A PLAN_SKIP=()      # id -> alasan dilewati (kosong = akan dimigrasi)
declare -A PLAN_WARN=()      # id -> peringatan
declare -A RESERVED=()       # pool -> GB yang sudah direncanakan dalam batch
declare -A TYPE_DST=()       # type -> pool tujuan pilihan (mode default/auto)
declare -A RECORDED=()         # id -> 1 jika hasil sudah dicatat
declare -A WORKERS=()        # id -> pid worker (mode paralel)

# Info volume terakhir yang dibaca (get_volume)
V_NAME="-" V_STATUS="-" V_SIZE="-" V_TYPE="-" V_HOST="-" V_MIG="-" V_PROJECT_ID="-"
V_MULTI="false" V_ENC="false" V_REPL="-" V_CG="-" V_GROUP="-" V_UPDATED="-"
V_ATT_N="0" V_SERVERS="-" V_ERR=""
S_NAME="-" S_VMSTATE="-"

if [[ -t 1 ]]; then
    C_BOLD=$'\e[1m' C_RED=$'\e[31m' C_GREEN=$'\e[32m'
    C_YELLOW=$'\e[33m' C_CYAN=$'\e[36m' C_RESET=$'\e[0m'
else
    C_BOLD="" C_RED="" C_GREEN="" C_YELLOW="" C_CYAN="" C_RESET=""
fi

# ============================================================
# jq: kecocokan pool x volume type dan kapasitas (meniru scheduler Cinder)
# ============================================================
#
# Referensi (openstack/cinder, tag wallaby-eol):
#   cinder/scheduler/filters/capabilities_filter.py  CapabilitiesFilter._satisfies_extra_specs
#     - key ber-scope selain "capabilities:" diabaikan scheduler (dipakai driver)
#     - "capabilities:" dibuang, sisa scope = path di capabilities pool
#     - capability tidak dilaporkan pool => backend ditolak
#     - nilai list: cocok jika salah satu elemen cocok
#   cinder/scheduler/filters/extra_specs_ops.py  match()
#     - "=" berarti float(x) >= float(y); ==, !=, >=, <= numerik (ValueError => tidak cocok)
#     - s==, s!=, s<, s<=, s>, s>= string; <in> substring; <is> bool_from_string; <or>
#     - kata pertama bukan operator => perbandingan string utuh (value == req)
#   cinder/scheduler/filters/capacity_filter.py  CapacityFilter.backend_passes
#   cinder/utils.py  calculate_capacity_factors
#     - thin kecuali provisioning:type=thick; ratio hanya jika thin_provisioning_support
#     - reserved = floor(total * reserved_percentage / 100)
#     - thin: virtual_free = (total - reserved) * ratio - provisioned, dan
#       (provisioned + size) / ((total - reserved) * ratio) <= ratio
#     - thick: virtual_free = min(free, total - reserved - provisioned)
#     - free "infinite"/"unknown" => lolos
#   cinder/scheduler/host_manager.py: provisioned_capacity_gb default allocated_capacity_gb
#
# Keputusan toolkit (bukan perilaku Cinder): key yang tidak bisa dievaluasi
# (scope lain, capability yang tidak dilaporkan pool, TypeError di Cinder)
# membuat status "uncertain" (tidak pasti), bukan "match". Scheduler Cinder
# tetap memvalidasi pool tujuan saat migrate (scheduler/manager.py
# migrate_volume -> backend_passes_filters); jika ditolak, migration_status
# menjadi "error" sebelum ada data yang disalin.
# shellcheck disable=SC2016  # variabel jq ($x) di dalam kutip tunggal (disengaja)
MV_JQ='
def num: if type == "number" then . elif type == "string" then (gsub("^\\s+|\\s+$"; "") | tonumber? // null) else null end;
def pyfloat: if type == "number" then . elif type == "boolean" then (if . then 1 else 0 end)
    elif type == "string" then ((gsub("^\\s+|\\s+$"; "") | tonumber?) // "VE") else "TE" end;
def pybool: if type == "boolean" then .
    else ((tostring | gsub("^\\s+|\\s+$"; "") | ascii_downcase) as $s
          | (["1", "t", "true", "on", "y", "yes"] | index($s)) != null) end;
def specop($value; $req):
    ($req | [splits("\\s+")] | map(select(. != ""))) as $w
    | ($w[0] // null) as $op
    | ["=", "<in>", "<is>", "==", "!=", ">=", "<=", "s==", "s!=", "s<", "s<=", "s>", "s>="] as $ops
    | if $op != "<or>" and (($ops | index($op)) == null) then ($value == $req)
      elif $value == null then false
      elif $op == "<or>" then ([ $w | to_entries[] | select(.key % 2 == 1) | .value ] | any(. == $value))
      elif ($w | length) < 2 then false
      else $w[1] as $y
        | if ($op == "=" or $op == "==" or $op == "!=" or $op == ">=" or $op == "<=") then
            ($value | pyfloat) as $a | ($y | pyfloat) as $b
            | if $a == "TE" then null
              elif $a == "VE" or $b == "VE" then false
              elif $op == "=" or $op == ">=" then $a >= $b
              elif $op == "==" then $a == $b
              elif $op == "!=" then $a != $b
              else $a <= $b end
          elif $op == "<in>" then (if ($value | type) == "string" then ($value | contains($y)) else null end)
          elif $op == "<is>" then (($value | pybool) == ($y | pybool))
          elif $op == "s==" then $value == $y
          elif $op == "s!=" then $value != $y
          elif ($value | type) != "string" then null
          elif $op == "s<" then $value < $y
          elif $op == "s<=" then $value <= $y
          elif $op == "s>" then $value > $y
          else $value >= $y end
      end;
def lookup($caps; $path):
    reduce $path[] as $k ({ok: true, v: $caps};
        if .ok and (.v | type) == "object" and (.v | has($k)) then .v = .v[$k] else .ok = false end);
def evaluate($caps; $specs):
    if $specs == null then {status: "uncertain", reason: "extra_specs type tidak bisa dibaca"}
    else
    [ $specs | to_entries[] | .key as $k | (.value | tostring) as $req | ($k | split(":")) as $sc
      | if ($sc | length) > 1 and $sc[0] != "capabilities" then
          if $k == "provisioning:type" then
            (if $req == "thin" then "thin_provisioning_support"
             elif $req == "thick" then "thick_provisioning_support" else null end) as $f
            | if $f == null then {s: "u", r: "provisioning:type=\($req) tidak dikenal"}
              elif ($caps | has($f) | not) then {s: "u", r: "pool tidak melaporkan \($f)"}
              elif ($caps[$f] | pybool) then {s: "m"}
              else {s: "n", r: "\($f)=\($caps[$f]) (provisioning:type=\($req))"} end
          else {s: "u", r: "\($k): scope \($sc[0]) tidak dievaluasi"} end
        else
          (if $sc[0] == "capabilities" then $sc[1:] else $sc end) as $path
          | lookup($caps; $path) as $l
          | if ($l.ok | not) then {s: "u", r: "pool tidak melaporkan \($path | join(":"))"}
            else ($l.v | if type == "array" then . else [.] end) as $vals
              | [ $vals[] | specop(.; $req) ] as $res
              | if any($res[]; . == true) then {s: "m"}
                elif any($res[]; . == null) then {s: "u", r: "\($k)=\"\($req)\" tidak bisa dievaluasi (\($l.v | tojson))"}
                else {s: "n", r: "\($k)=\"\($req)\" vs pool \($l.v | tojson)"} end
            end
        end ]
    | if any(.[]; .s == "n") then {status: "nomatch", reason: ([ .[] | select(.s == "n") | .r ] | join("; "))}
      elif any(.[]; .s == "u") then {status: "uncertain", reason: ([ .[] | select(.s == "u") | .r ] | join("; "))}
      else {status: "match", reason: ""} end
    end;
def capacity($p; $thin; $req):
    $p.caps as $c
    | $c.free_capacity_gb as $free | $c.total_capacity_gb as $total
    | (($c.reserved_percentage // 0) | num // 0) as $resp
    | if $req <= 0 then {ok: true, avail: null, note: ""}
      elif $free == null then {ok: null, avail: null, note: "free_capacity_gb tidak tersedia"}
      elif ($free | type) == "string" and (($free | ascii_downcase) == "infinite" or ($free | ascii_downcase) == "unknown") then
        {ok: true, avail: null, note: "free_capacity_gb=\($free)"}
      elif ($total | type) == "string" and (($total | ascii_downcase) == "infinite" or ($total | ascii_downcase) == "unknown") then
        (if $resp == 0 then {ok: true, avail: null, note: "total_capacity_gb=\($total)"}
         else {ok: false, avail: null, note: "total_capacity_gb=\($total) dengan reserved_percentage=\($resp)"} end)
      elif ($free | num) == null or ($total | num) == null then {ok: null, avail: null, note: "kapasitas tidak bisa dibaca"}
      else ($total | num) as $t | ($free | num) as $f
        | if $t <= 0 then {ok: false, avail: 0, note: "total_capacity_gb=\($t)"}
          else
            ($c.thin_provisioning_support | if . == null then false else pybool end) as $ts
            | (if $ts then $c.max_over_subscription_ratio else 1 end) as $ratio_raw
            | ($ratio_raw | num) as $ratio
            | (($c.provisioned_capacity_gb // $c.allocated_capacity_gb // 0) | num) as $prov
            | if $ratio == null then {ok: null, avail: null, note: "max_over_subscription_ratio=\($ratio_raw)"}
              elif $prov == null then {ok: null, avail: null, note: "provisioned_capacity_gb tidak bisa dibaca"}
              else (($t * $resp / 100) | floor) as $rc | ($t - $rc) as $tra
                | if $thin and $ts then
                    ($tra * $ratio) as $ta | ($ta - $prov) as $vf
                    | if $ratio < 1 then {ok: false, avail: $vf, note: "max_over_subscription_ratio \($ratio) < 1"}
                      elif $ta <= 0 then {ok: false, avail: $vf, note: "kapasitas tersedia 0"}
                      elif (($prov + $req) / $ta) > $ratio then
                        {ok: false, avail: $vf, note: "rasio provisioned melebihi max_over_subscription_ratio \($ratio)"}
                      else {ok: ($vf >= $req), avail: $vf, note: "thin, ratio \($ratio)"} end
                  else ($tra - $prov) as $cf | (if $f < $cf then $f else $cf end) as $vf
                    | {ok: ($vf >= $req), avail: $vf, note: "thick"} end
              end
          end
      end;
def gb: if . == null then "-" else ((. * 10 | floor) / 10 | tostring) end;
'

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

has_tty() {
    ( : < /dev/tty ) 2>/dev/null
}

# ask VAR PROMPT — semua prompt membaca dari /dev/tty
# (nama lokal unik: printf -v harus mengisi variabel milik pemanggil)
ask() {
    local __ask_reply=""
    printf '%s' "$2" > /dev/tty
    IFS= read -r __ask_reply < /dev/tty || __ask_reply=""
    printf -v "$1" '%s' "$__ask_reply"
}

is_yes() {
    [[ "${1,,}" == "y" || "${1,,}" == "yes" ]]
}

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

valid_uuid() {
    [[ "$1" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

# mv_ge A B => true jika microversion A >= B
mv_ge() {
    local a_maj="${1%%.*}" a_min="${1#*.}" b_maj="${2%%.*}" b_min="${2#*.}"
    (( a_maj > b_maj || (a_maj == b_maj && a_min >= b_min) ))
}

fmt_elapsed() {
    printf '%02d:%02d:%02d' $(( $1 / 3600 )) $(( $1 % 3600 / 60 )) $(( $1 % 60 ))
}

term_cols() {
    local size
    size="$(stty size < /dev/tty 2>/dev/null)" || size=""
    size="${size#* }"
    [[ "$size" =~ ^[0-9]+$ ]] && (( size > 20 )) || size=120
    printf '%s' "$size"
}

# Baris error terakhir yang tidak kosong dari file stderr. Kredensial di URL
# (user:pass@, token/signature/key/password di query) dimasker karena pesan ini
# ditampilkan dan dicatat di log.
last_error_line() {
    grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n 1 | cut -c1-300 |
        sed -E 's#(://)[^/@[:space:]]*@#\1***@#g; s#([?&][A-Za-z_-]*(token|signature|key|password|secret)[A-Za-z_-]*=)[^&[:space:]]*#\1***#gI'
}

region_line() {
    local auth="${OS_AUTH_URL:-}"
    auth="${auth#*://}"
    auth="${auth%%/*}"
    printf '%s (auth %s)' "${OS_REGION_NAME:--}" "${auth:-${OS_CLOUD:+clouds.yaml: $OS_CLOUD}}"
}

# ============================================================
# CLI wrappers
# ============================================================

# Query OpenStack CLI (output ke stdout, tidak dicatat sebagai CMD)
os_cli() {
    "${OS_CMD[@]}" --os-volume-api-version "$VOLUME_API_VERSION" \
        --os-compute-api-version "$COMPUTE_API_VERSION" "$@"
}

# Query cinder CLI (tidak mengubah resource)
cinder_cli() {
    "${CINDER_CMD[@]}" --os-volume-api-version "$VOLUME_API_VERSION" "$@"
}

# Aksi cinder yang mengubah resource: dicatat (CMD), stderr di LOG_LAST_ERROR.
# Jangan dipanggil dalam $(...): LOG_LAST_ERROR tidak sampai ke pemanggil.
cinder_run() {
    log_run "${CINDER_CMD[@]}" --os-volume-api-version "$VOLUME_API_VERSION" "$@"
}

# Hanya "not found" eksplisit untuk ID ini yang dianggap tidak ada
is_not_found() {
    local msg="${2,,}" id="${1,,}"
    [[ "$msg" == *"$id"* ]] || return 1
    [[ "$msg" == *"no volume with a name or id of"* ||
       "$msg" == *"could not be found"* ||
       "$msg" == *"(http 404)"* ]]
}

# ============================================================
# Setup: argumen, dependency, work dir, microversion
# ============================================================

need_value() {
    [[ -n "${2:-}" ]] || die "$1 membutuhkan nilai."
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            --volumes)           need_value "$1" "${2:-}"; VOLUMES_ARG="$2"; shift 2 ;;
            --file)              need_value "$1" "${2:-}"; INPUT_FILE="$2"; shift 2 ;;
            --pool)              need_value "$1" "${2:-}"; POOL_ARG="$2"; shift 2 ;;
            --parallel)          need_value "$1" "${2:-}"; PARALLEL="$2"; shift 2 ;;
            --interval)          need_value "$1" "${2:-}"; INTERVAL="$2"; shift 2 ;;
            --timeout)           need_value "$1" "${2:-}"; TIMEOUT_SPEC="$2"; shift 2 ;;
            --auto-pool)         AUTO_POOL=1; shift ;;
            --include-uncertain) INCLUDE_UNCERTAIN=1; shift ;;
            --allow-in-use)      ALLOW_IN_USE=1; shift ;;
            --force-host-copy)   FORCE_HOST_COPY=1; shift ;;
            --lock-volume)       LOCK_VOLUME=1; shift ;;
            --no-confirm)        NO_CONFIRM=1; shift ;;
            --dry-run)           DRY_RUN=1; shift ;;
            --list-pools)        LIST_POOLS=1; shift ;;
            *)                   die "Parameter tidak dikenal: $1 (lihat --help)" ;;
        esac
    done

    if [[ -n "$VOLUMES_ARG" && -n "$INPUT_FILE" ]]; then
        die "--volumes dan --file tidak bisa dipakai bersamaan."
    fi
    if [[ -n "$POOL_ARG" ]] && (( AUTO_POOL )); then
        die "--pool dan --auto-pool tidak bisa dipakai bersamaan."
    fi
    [[ "$INTERVAL" =~ ^[1-9][0-9]*$ ]] || die "--interval harus bilangan bulat > 0 (detik)."
    [[ "$PARALLEL" =~ ^[1-9][0-9]*$ ]] || die "--parallel harus bilangan bulat 1-3."
    (( PARALLEL <= 3 )) || die "--parallel maksimal 3 (migrasi membebani storage)."
    [[ "$DETECT_SEC" =~ ^[1-9][0-9]*$ ]] || die "OSOPS_MIGRATE_DETECT_TIMEOUT harus bilangan bulat > 0."

    if [[ "$TIMEOUT_SPEC" =~ ^[1-9][0-9]*$ ]]; then
        TIMEOUT_SEC="$TIMEOUT_SPEC"
    elif [[ "$TIMEOUT_SPEC" =~ ^([1-9][0-9]*)m$ ]]; then
        TIMEOUT_SEC=$(( BASH_REMATCH[1] * 60 ))
    else
        die "--timeout harus bilangan bulat > 0 (detik), atau menit dengan akhiran m."
    fi

    return 0
}

require_deps() {
    command -v jq >/dev/null 2>&1 || \
        die "jq tidak ditemukan. Install jq terlebih dahulu (dnf/apt install jq)."
    command -v "${OS_CMD[0]}" >/dev/null 2>&1 || \
        die "OpenStack CLI tidak ditemukan: ${OS_CMD[0]}"
    if (( ! DRY_RUN && ! LIST_POOLS )); then
        command -v "${CINDER_CMD[0]}" >/dev/null 2>&1 || \
            die "cinder CLI (python-cinderclient) tidak ditemukan: ${CINDER_CMD[0]}"
        command -v flock >/dev/null 2>&1 || \
            die "flock (util-linux) tidak ditemukan."
    fi
    return 0
}

make_work_dir() {
    WORK_DIR="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/migrate-volume.XXXXXX")" || \
        die "Gagal membuat direktori sementara di ${TMPDIR:-/tmp}."
    mkdir -p "$WORK_DIR/req" "$WORK_DIR/st" "$WORK_DIR/res" "$WORK_DIR/w"
    API_WORK_DIR="$WORK_DIR"
}

# Bunuh proses beserta seluruh turunannya (worker + cinder/openstack di dalamnya)
kill_tree() {
    local pid="$1" child
    for child in $(pgrep -P "$pid" 2>/dev/null); do
        kill_tree "$child"
    done
    kill "$pid" 2>/dev/null || true
}

# Worker dihentikan (hanya pemantauannya, bukan migrasinya). Daftar WORKERS
# tetap ada agar hasil yang sudah selesai masih bisa dikumpulkan.
kill_workers() {
    local id
    for id in "${!WORKERS[@]}"; do
        kill_tree "${WORKERS[$id]}"
    done
    for id in "${!WORKERS[@]}"; do
        wait "${WORKERS[$id]}" 2>/dev/null || true
    done
    return 0
}

# Dipanggil lib/logging.sh saat script keluar (normal, error, sinyal)
# shellcheck disable=SC2329  # dipanggil lewat LOG_EXIT_HOOK
on_exit() {
    kill_workers
    api_cleanup
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf "$WORK_DIR"
    fi
    return 0
}

check_microversion() {
    local json="" max="" svc

    [[ "$VOLUME_API_VERSION" =~ ^3\.[0-9]+$ ]] || \
        die "OSOPS_VOLUME_API_VERSION tidak valid: $VOLUME_API_VERSION (harus 3.x)"
    mv_ge "$VOLUME_API_VERSION" "$MV_VOLUME_REQUIRED" || \
        die "Volume microversion $VOLUME_API_VERSION < $MV_VOLUME_REQUIRED (group_id dibutuhkan untuk pre-check)."

    for svc in block-storage volumev3; do
        if json="$(os_cli versions show --service "$svc" -f json 2>/dev/null)"; then
            max="$(jq -r '
                [ .[] | select((."Status" // "" | ascii_upcase) == "CURRENT")
                      | ."Max Microversion" | select(. != null and . != "") ]
                | first // empty' <<< "$json" 2>/dev/null)" || max=""
            [[ -n "$max" ]] && break
        fi
    done

    if [[ -z "$max" ]]; then
        warn "Max volume microversion cloud tidak bisa dicek, memakai $VOLUME_API_VERSION."
    elif ! mv_ge "$max" "$VOLUME_API_VERSION"; then
        if mv_ge "$max" "$MV_VOLUME_REQUIRED"; then
            warn "Max volume microversion cloud $max < $VOLUME_API_VERSION, memakai $max."
            VOLUME_API_VERSION="$max"
        else
            die "Cloud hanya mendukung volume microversion $max (< $MV_VOLUME_REQUIRED): keanggotaan generic group tidak bisa dicek."
        fi
    fi

    log_event MICROVERSION "volume_api_version=$VOLUME_API_VERSION" "cloud_max=${max:--}" \
        "compute_api_version=$COMPUTE_API_VERSION"
    return 0
}

# ============================================================
# cinder: autentikasi dan opsi yang didukung
# ============================================================

# python-cinderclient hanya membaca variabel OS_* (cinderclient/shell.py),
# tidak OS_CLOUD/clouds.yaml. Probe: "cinder version-list" (exit code saja,
# output tidak di-parse). CINDER_OK=1 jika bisa dipakai.
check_cinder() {
    local errf="$WORK_DIR/cinder-probe.err"

    CINDER_OK=0
    CINDER_REASON=""

    if ! command -v "${CINDER_CMD[0]}" >/dev/null 2>&1; then
        CINDER_REASON="cinder CLI (python-cinderclient) tidak ditemukan: ${CINDER_CMD[0]}"
    elif [[ -z "${OS_AUTH_URL:-}" && -n "${OS_CLOUD:-}" ]]; then
        CINDER_REASON="RC file hanya berisi OS_CLOUD ($OS_CLOUD); cinder tidak membaca clouds.yaml. Gunakan RC file yang mengekspor OS_AUTH_URL, OS_USERNAME, dst."
    elif [[ -z "${OS_AUTH_URL:-}" ]]; then
        CINDER_REASON="OS_AUTH_URL tidak diset; cinder tidak bisa autentikasi."
    elif ! cinder_cli version-list >/dev/null 2>"$errf"; then
        CINDER_REASON="cinder tidak bisa autentikasi/terhubung: $(last_error_line "$errf")"
    else
        CINDER_OK=1
    fi

    log_event CINDER_CHECK "ok=$CINDER_OK" "reason=${CINDER_REASON:--}" "cinder_cmd=${CINDER_CMD[*]}"
    return 0
}

# Opsi migrate yang diminta harus dikenal oleh cinder client (API mendukung
# force_host_copy/lock_volume sejak v2; yang bisa berbeda adalah client-nya).
check_migrate_options() {
    local help

    (( FORCE_HOST_COPY || LOCK_VOLUME )) || return 0

    help="$(cinder_cli help migrate 2>/dev/null)" || help=""
    if (( FORCE_HOST_COPY )) && [[ "$help" != *"--force-host-copy"* ]]; then
        die "cinder client ini tidak mendukung --force-host-copy."
    fi
    if (( LOCK_VOLUME )) && [[ "$help" != *"--lock-volume"* ]]; then
        die "cinder client ini tidak mendukung --lock-volume."
    fi
    return 0
}

# ============================================================
# Pool dan volume type
# ============================================================

# Pool + capabilities sekali per run: API GET /scheduler-stats/get_pools?detail=True
# (lib/api.sh), fallback "volume backend pool list --long -f json".
# Hasil dinormalisasi ke $WORK_DIR/pools.json: [{name, caps}].
load_pools() {
    local raw="$WORK_DIR/pools-raw.json" out="$WORK_DIR/pools.json" errf="$WORK_DIR/pools.err" svc api_ok=0

    for svc in volumev3 block-storage; do
        if api_setup "$svc"; then
            api_ok=1
            break
        fi
    done

    if (( api_ok )) && api_collect "scheduler-stats/get_pools" "detail=True" pools "$raw"; then
        POOL_SOURCE="api"
        jq '[ .[] | {name: .name, caps: (.capabilities // {})} ]' "$raw" > "$out" 2>/dev/null || POOL_SOURCE=""
    fi

    if [[ -z "$POOL_SOURCE" ]]; then
        log_info "pool lewat API tidak tersedia (${API_REASON:-?}), fallback ke CLI"
        # OSC 5.5.x (RHOSP 17.1) dengan volume API v3 tidak punya perintah ini
        # (pesannya ke stdout): yang bisa dipakai hanya API.
        if ! os_cli volume backend pool list --long -f json > "$raw" 2>"$errf"; then
            die "Gagal mengambil daftar pool. API: ${API_REASON:-?}; CLI: $(last_error_line "$errf" || true)$( [[ -s "$errf" ]] || head -n 1 "$raw" | cut -c1-200)"
        fi
        # OSC 7.x: {Name, Capabilities{...}}. OSC lama: kolom tetap tanpa free_capacity_gb.
        jq '[ .[] | {name: (.Name // .name),
                     caps: (if ((.Capabilities // .capabilities) | type) == "object"
                            then (.Capabilities // .capabilities)
                            else ({storage_protocol: .Protocol,
                                   thick_provisioning_support: .Thick,
                                   thin_provisioning_support: .Thin,
                                   total_volumes: .Volumes,
                                   total_capacity_gb: .Capacity,
                                   allocated_capacity_gb: .Allocated,
                                   max_over_subscription_ratio: ."Max Over Ratio"}
                                  | with_entries(select(.value != null))) end)} ]' \
            "$raw" > "$out" 2>/dev/null || die "Output pool list bukan JSON yang valid."
        POOL_SOURCE="cli"
        if ! jq -e 'all(.[]; .caps | has("free_capacity_gb"))' "$out" >/dev/null 2>&1; then
            warn "Data pool dari CLI tidak lengkap (tanpa free_capacity_gb/capabilities lengkap): kapasitas dan kecocokan bisa \"tidak pasti\"."
        fi
    fi

    mapfile -t POOLS < <(jq -r '.[].name | select(. != null)' "$out")
    (( ${#POOLS[@]} > 0 )) || die "Tidak ada pool Cinder yang dilaporkan scheduler."

    log_event POOLS "source=$POOL_SOURCE" "count=${#POOLS[@]}"
    return 0
}

# Semua volume type + extra_specs sekali per run => TYPE_SPECS[nama]
load_types() {
    local json errf="$WORK_DIR/types.err" line name specs

    json="$(os_cli volume type list --long -f json 2>"$errf")" || \
        die "Gagal mengambil daftar volume type: $(last_error_line "$errf")"

    TYPE_NAMES=()
    while IFS="$US" read -r name specs; do
        [[ -n "$name" ]] || continue
        TYPE_NAMES+=("$name")
        TYPE_SPECS[$name]="$specs"
    done < <(jq -r '.[] | [ (.Name // .name),
                             (((.Properties // .properties // ."Extra Specs" // .extra_specs) as $p
                               | if ($p | type) == "object" then $p elif $p == null or $p == "" then {} else null end)
                              | tojson) ] | join("\u001f")' <<< "$json" 2>/dev/null)

    # Properties sebagai string (format OSC lama): coba "volume type show"
    for name in "${TYPE_NAMES[@]}"; do
        [[ "${TYPE_SPECS[$name]}" == "null" ]] || continue
        load_type_show "$name" || true
    done

    log_event VOLUME_TYPES "count=${#TYPE_NAMES[@]}"
    return 0
}

# volume type show NAME => TYPE_SPECS[NAME]; return 1 jika tidak ditemukan
load_type_show() {
    local name="$1" json specs

    if ! json="$(os_cli volume type show "$name" -f json 2>/dev/null)"; then
        return 1
    fi
    specs="$(jq -c '(.properties // .extra_specs) as $p
                    | if ($p | type) == "object" then $p elif $p == null or $p == "" then {} else null end' \
             <<< "$json" 2>/dev/null)" || specs="null"
    TYPE_SPECS[$name]="${specs:-null}"
    return 0
}

# Extra specs type sebuah volume (JSON). Volume tanpa type: {} (tanpa syarat).
type_specs() {
    local t="$1"

    if [[ "$t" == "-" ]]; then
        printf '{}'
        return 0
    fi
    if [[ -z "${TYPE_SPECS[$t]+x}" ]]; then
        load_type_show "$t" || TYPE_SPECS[$t]="missing"
    fi
    printf '%s' "${TYPE_SPECS[$t]}"
}

type_thin() {
    local specs="$1"
    [[ "$specs" == "missing" ]] && specs="null"
    jq -r 'if (. // {})["provisioning:type"] == "thick" then "false" else "true" end' <<< "$specs" 2>/dev/null || echo true
}

# pool_eval TYPE POOL REQ_GB => PE_STATUS (match|uncertain|nomatch), PE_REASON,
# PE_OK (true|false|null), PE_AVAIL (GB atau "-"), PE_NOTE
pool_eval() {
    local t="$1" pool="$2" req="$3" specs thin

    specs="$(type_specs "$t")"
    if [[ "$specs" == "missing" ]]; then
        PE_STATUS="nomatch" PE_REASON="volume type $t tidak ditemukan" PE_OK="null" PE_AVAIL="-" PE_NOTE=""
        return 0
    fi
    thin="$(type_thin "$specs")"

    IFS="$US" read -r PE_STATUS PE_REASON PE_OK PE_AVAIL PE_NOTE < <(
        jq -r --arg pool "$pool" --argjson specs "$specs" --argjson thin "$thin" --argjson req "$req" \
            "$MV_JQ"'
            [ .[] | select(.name == $pool) ][0] as $p
            | if $p == null then ["nomatch", "pool tidak ditemukan", "null", "-", ""]
              else evaluate($p.caps; $specs) as $m | capacity($p; $thin; $req) as $c
                | [ $m.status, $m.reason, ($c.ok | tostring), ($c.avail | gb), $c.note ] end
            | join("\u001f")' "$WORK_DIR/pools.json"
    )
    return 0
}

# Kandidat untuk TYPE (pool harus muat REQ_GB): cocok dulu, lalu tidak pasti; urut kapasitas terbesar.
# Baris: pool US status US ok US avail US note US reason
type_candidates() {
    local t="$1" req="$2" specs thin

    specs="$(type_specs "$t")"
    [[ "$specs" == "missing" ]] && return 0
    thin="$(type_thin "$specs")"

    jq -r --argjson specs "$specs" --argjson thin "$thin" --argjson req "$req" \
        --argjson inc "$INCLUDE_UNCERTAIN" "$MV_JQ"'
        [ .[] | . as $p | evaluate($p.caps; $specs) as $m | capacity($p; $thin; $req) as $c
          | {name: $p.name, status: $m.status, reason: $m.reason, ok: $c.ok, avail: $c.avail, note: $c.note}
          | select(.status == "match" or ($inc == 1 and .status == "uncertain"))
          | select(.ok != false) ]
        | sort_by((if .status == "match" then 0 else 1 end),
                  (if .ok == true and .avail == null then -1e18 elif .avail == null then 1e18 else -.avail end), .name)
        | .[] | [ .name, .status, (.ok | tostring), (.avail | gb), .note, .reason ] | join("\u001f")' \
        "$WORK_DIR/pools.json"
}

# ============================================================
# --list-pools: pool, kapasitas, matriks pool x volume type
# ============================================================

list_pools() {
    local i name cells line pool vbn proto free total ratio prov t specs
    local -a specs_list=()

    for t in "${TYPE_NAMES[@]}"; do
        specs="$(type_specs "$t")"
        [[ "$specs" == "missing" ]] && specs="null"
        specs_list+=("$specs")
    done

    echo
    echo "${C_BOLD}Pool Cinder (sumber: $POOL_SOURCE)${C_RESET}"
    printf '%s%-50s %-16s %-8s %-6s %10s %10s %6s%s\n' "$C_BOLD" POOL BACKEND PROTOCOL PROV "FREE GB" "TOTAL GB" RATIO "$C_RESET"
    while IFS="$US" read -r pool vbn proto prov free total ratio; do
        printf '%-50s %-16s %-8s %-6s %10s %10s %6s\n' "$pool" "${vbn:0:16}" "${proto:0:8}" "$prov" "$free" "$total" "$ratio"
    done < <(jq -r '
        def v: if . == null or . == "" then "-" else tostring end;
        .[] | .caps as $c
        | [ .name, ($c.volume_backend_name | v), ($c.storage_protocol | v),
            ([ (if ($c.thin_provisioning_support | tostring | ascii_downcase) == "true" then "thin" else empty end),
               (if ($c.thick_provisioning_support | tostring | ascii_downcase) == "true" then "thick" else empty end) ]
             | if length == 0 then "-" else join("+") end),
            ($c.free_capacity_gb | v), ($c.total_capacity_gb | v), ($c.max_over_subscription_ratio | v) ]
        | join("\u001f")' "$WORK_DIR/pools.json")

    echo
    echo "${C_BOLD}Matriks pool x volume type${C_RESET}  (OK = cocok, ? = tidak pasti, - = tidak cocok)"
    for i in "${!TYPE_NAMES[@]}"; do
        printf '  T%-3s %s\n' "$(( i + 1 ))" "${TYPE_NAMES[$i]}"
    done
    echo

    line="$(printf '%-50s' POOL)"
    for i in "${!TYPE_NAMES[@]}"; do
        line+="$(printf ' %4s' "T$(( i + 1 ))")"
    done
    echo "${C_BOLD}${line}${C_RESET}"

    local specs_json
    specs_json="$(printf '%s\n' "${specs_list[@]}" | jq -s -c '.')"
    [[ ${#specs_list[@]} -gt 0 ]] || specs_json='[]'

    while IFS="$US" read -r name cells; do
        line="$(printf '%-50s' "$name")"
        IFS=',' read -ra cs <<< "$cells"
        for i in "${!cs[@]}"; do
            line+="$(printf ' %4s' "${cs[$i]}")"
        done
        echo "$line"
    done < <(jq -r --argjson types "$specs_json" "$MV_JQ"'
        .[] | . as $p
        | [ $p.name, ([ $types[] | evaluate($p.caps; .) | .status
                        | if . == "match" then "OK" elif . == "uncertain" then "?" else "-" end ] | join(",")) ]
        | join("\u001f")' "$WORK_DIR/pools.json")

    # Alasan "tidak pasti" per type/pool (tidak cocok: lihat matriks)
    echo
    echo "${C_BOLD}Detail tidak pasti${C_RESET}"
    jq -r --argjson types "$specs_json" --argjson names "$(printf '%s\n' "${TYPE_NAMES[@]}" | jq -R . | jq -s -c .)" "$MV_JQ"'
        . as $pools
        | [ range(0; $types | length) as $i
            | $pools[] | . as $p | evaluate($p.caps; $types[$i]) as $m
            | select($m.status == "uncertain")
            | "  T\($i + 1) \($names[$i]) @ \($p.name): \($m.reason)" ]
        | if length == 0 then "  (tidak ada)" else .[] end' "$WORK_DIR/pools.json"

    log_event SUMMARY action=list-pools "source=$POOL_SOURCE" "pools=${#POOLS[@]}" "types=${#TYPE_NAMES[@]}"
    return 0
}

# ============================================================
# Input: daftar volume ID
# ============================================================

declare -A SEEN=()
# add_line LINE — buang CR dan komentar, pecah per koma, bersihkan, buang duplikat
add_line() {
    local line="$1" tok key
    local -a toks=()

    line="${line//$'\r'/}"
    line="${line%%#*}"
    IFS=',' read -ra toks <<< "$line"

    for tok in "${toks[@]}"; do
        tok="$(trim "$tok")"
        [[ -z "$tok" ]] && continue
        N_LINES=$(( N_LINES + 1 ))
        key="${tok,,}"
        if [[ -n "${SEEN[$key]+x}" ]]; then
            N_DUP=$(( N_DUP + 1 ))
            continue
        fi
        SEEN[$key]=1
        if valid_uuid "$tok"; then
            ENTRIES+=("$key")
        else
            N_INVALID=$(( N_INVALID + 1 ))
            ENTRIES+=("$tok")
        fi
    done
    return 0
}

read_paste() {
    local line

    echo "Paste volume ID (satu per baris dan/atau dipisah koma)."
    echo "Akhiri dengan baris kosong atau Ctrl-D:"
    while true; do
        if ! IFS= read -r line < /dev/tty; then
            # Ctrl-D: baris terakhir tanpa newline tetap diproses
            [[ -n "$line" ]] && add_line "$line"
            break
        fi
        [[ -z "$(trim "${line//$'\r'/}")" ]] && break
        add_line "$line"
    done
    return 0
}

load_input() {
    local -a raw=()
    local line

    if [[ -n "$VOLUMES_ARG" ]]; then
        INPUT_MODE="argument"
        add_line "$VOLUMES_ARG"
    elif [[ -n "$INPUT_FILE" ]]; then
        INPUT_MODE="file"
        INPUT_FILE="${INPUT_FILE/#\~/$HOME}"
        [[ -f "$INPUT_FILE" && -r "$INPUT_FILE" ]] || \
            die "File '$INPUT_FILE' tidak ditemukan atau tidak bisa dibaca."
        # Seluruh file dibaca lebih dulu: prompt tidak boleh ikut membaca file
        mapfile -t raw < "$INPUT_FILE"
        for line in "${raw[@]}"; do
            add_line "$line"
        done
    else
        INPUT_MODE="paste"
        has_tty || die "Tidak ada terminal untuk input interaktif; gunakan --volumes atau --file."
        read_paste
    fi

    (( ${#ENTRIES[@]} > 0 )) || die "Tidak ada volume ID di dalam input."

    echo "🔢 ID      : ${#ENTRIES[@]} unik ($(( ${#ENTRIES[@]} - N_INVALID )) valid, $N_INVALID tidak valid), $N_DUP duplikat diabaikan"
    log_event INPUT "input_mode=$INPUT_MODE" "input_file=${INPUT_FILE:--}" "tokens=$N_LINES" \
        "unique=${#ENTRIES[@]}" "valid=$(( ${#ENTRIES[@]} - N_INVALID ))" "invalid=$N_INVALID" \
        "duplicates=$N_DUP" "volume_ids=$(IFS=,; printf '%s' "${ENTRIES[*]}")"
    return 0
}

# ============================================================
# Volume: info dan pre-check
# ============================================================

# Satu "volume show -f json". Return 0 = ada, 1 = tidak ditemukan, 2 = gagal dibaca.
get_volume() {
    local id="$1" json errf

    V_NAME="-" V_STATUS="-" V_SIZE="-" V_TYPE="-" V_HOST="-" V_MIG="-" V_PROJECT_ID="-"
    V_MULTI="false" V_ENC="false" V_REPL="-" V_CG="-" V_GROUP="-" V_UPDATED="-"
    V_ATT_N="0" V_SERVERS="-" V_ERR=""

    errf="$WORK_DIR/vshow.$BASHPID.err"
    if ! json="$(os_cli volume show "$id" -f json 2>"$errf")"; then
        V_ERR="$(last_error_line "$errf")"
        rm -f "$errf"
        is_not_found "$id" "$V_ERR" && return 1
        V_ERR="${V_ERR:-volume show gagal tanpa pesan}"
        return 2
    fi
    rm -f "$errf"

    if ! IFS="$US" read -r V_NAME V_STATUS V_SIZE V_TYPE V_HOST V_MIG V_PROJECT_ID V_MULTI V_ENC \
            V_REPL V_CG V_GROUP V_UPDATED V_ATT_N V_SERVERS < <(
        jq -r '
            def v: if . == null or . == "" then "-" else tostring end;
            def tf: if . == true or ((. | tostring | ascii_downcase) == "true") then "true" else "false" end;
            [ .name, .status, .size, (.type // .volume_type), ."os-vol-host-attr:host",
              (.migration_status // ."os-vol-mig-status-attr:migstat"),
              (."os-vol-tenant-attr:tenant_id" // .project_id), (.multiattach | tf), (.encrypted | tf),
              .replication_status, .consistencygroup_id, .group_id, .updated_at,
              (if (.attachments | type) == "array" then (.attachments | length) else "?" end),
              (if (.attachments | type) == "array" then ([ .attachments[] | .server_id // empty ] | join(",")) else null end) ]
            | map(v) | join("\u001f")' <<< "$json" 2>/dev/null
    ); then
        V_ERR="output volume show bukan JSON yang valid"
        return 2
    fi
    [[ "$V_NAME" == "None" ]] && V_NAME="-"
    [[ "$V_TYPE" == "None" ]] && V_TYPE="-"
    return 0
}

# Instance yang meng-attach volume => S_NAME, S_VMSTATE. Return 1 jika gagal dibaca.
get_server() {
    local sid="$1" json

    S_NAME="-" S_VMSTATE="-"
    json="$(os_cli server show "$sid" -f json 2>/dev/null)" || return 1
    IFS="$US" read -r S_NAME S_VMSTATE < <(
        jq -r 'def v: if . == null or . == "" then "-" else tostring end;
               [ .name, ."OS-EXT-STS:vm_state" ] | map(v) | join("\u001f")' <<< "$json" 2>/dev/null
    ) || return 1
    return 0
}

# Jumlah snapshot volume (semua project) => SNAP_COUNT; return 1 jika gagal
count_snapshots() {
    local id="$1" json errf="$WORK_DIR/snap.$BASHPID.err"

    SNAP_COUNT="-"
    SNAP_ERR=""
    # --all-projects wajib: snapshot bisa milik project lain
    if ! json="$(os_cli volume snapshot list --volume "$id" --all-projects -f json 2>"$errf")"; then
        SNAP_ERR="$(last_error_line "$errf")"
        SNAP_ERR="${SNAP_ERR:-snapshot list gagal tanpa pesan}"
        rm -f "$errf"
        return 1
    fi
    rm -f "$errf"
    SNAP_COUNT="$(jq -r 'if type == "array" then length else "x" end' <<< "$json" 2>/dev/null)" || SNAP_COUNT="x"
    if [[ ! "$SNAP_COUNT" =~ ^[0-9]+$ ]]; then
        SNAP_ERR="output snapshot list bukan JSON array"
        return 1
    fi
    return 0
}

# Nama project (satu "project list" per run)
load_projects() {
    local json pid pname

    json="$(os_cli project list -f json 2>/dev/null)" || json="[]"
    while IFS="$US" read -r pid pname; do
        [[ -n "$pid" ]] && PROJECT_NAMES[$pid]="$pname"
    done < <(jq -r '.[] | [ (.ID // .id), (.Name // .name) ] | join("\u001f")' <<< "$json" 2>/dev/null)
    return 0
}

project_name() {
    local p="$1"
    if [[ "$p" == "-" ]]; then printf '%s' "-"; return 0; fi
    printf '%s' "${PROJECT_NAMES[$p]:-$p}"
}

# Info volume per ID untuk tabel, log, TSV (dari V_* terakhir)
remember_volume() {
    VI[$1]="$V_NAME$US$V_SIZE$US$V_TYPE$US$V_STATUS$US$V_HOST$US$V_PROJECT_ID$US$V_SERVERS$US$S_NAME$US$S_VMSTATE$US$V_ENC$US$V_UPDATED$US$V_MIG"
}

# load_vi ID => I_NAME I_SIZE I_TYPE I_STATUS I_HOST I_PROJECT I_SERVERS I_SNAME I_VMSTATE I_ENC I_UPDATED I_MIG
load_vi() {
    I_NAME="-" I_SIZE="-" I_TYPE="-" I_STATUS="-" I_HOST="-" I_PROJECT="-" I_SERVERS="-"
    I_SNAME="-" I_VMSTATE="-" I_ENC="false" I_UPDATED="-" I_MIG="-"
    [[ -n "${VI[$1]+x}" ]] || return 0
    IFS="$US" read -r I_NAME I_SIZE I_TYPE I_STATUS I_HOST I_PROJECT I_SERVERS I_SNAME I_VMSTATE \
        I_ENC I_UPDATED I_MIG <<< "${VI[$1]}"
}

# Pre-check yang tidak bergantung pada pool tujuan. Membaca ulang volume.
# SKIP_REASON kosong => boleh dimigrasi; WARN_MSG = peringatan.
#
# Referensi (tag wallaby-eol):
#   cinder/volume/api.py  API.migrate_volume: status available/in-use;
#     migration_status None/deleting/error/success (AVAILABLE_MIGRATION_STATUS);
#     replication_status None/disabled/not-capable; tanpa consistencygroup_id
#     dan group_id; tanpa snapshot; host tujuan berbeda.
#   cinder/volume/manager.py  _migrate_volume_generic: volume ter-attach =>
#     nova update_server_volume (swap volume) untuk setiap attachment.
#   nova/compute/api.py  API.swap_volume: vm_state ACTIVE/PAUSED/RESIZED;
#     multiattach dengan > 1 attachment ditolak (MultiattachSwapVolumeNotSupported).
#   nova/virt/libvirt/driver.py  LibvirtDriver.swap_volume: encrypted volume
#     ditolak bila native LUKS aktif (default; kecuali
#     [workarounds]disable_native_luksv1).
# Keputusan toolkit: semua volume multiattach ditolak, in-use + encrypted ditolak.
volume_check() {
    local id="$1" rc=0 sid

    SKIP_REASON=""
    WARN_MSG=""
    S_NAME="-" S_VMSTATE="-"

    get_volume "$id" || rc=$?
    if (( rc == 1 )); then
        # Pesan API asli ikut ditampilkan/dicatat (ID salah, region/cloud lain, dsb.)
        SKIP_REASON="not found: $V_ERR"
        remember_volume "$id"
        return 0
    elif (( rc != 0 )); then
        SKIP_REASON="lookup failed: $V_ERR"
        remember_volume "$id"
        return 0
    fi

    if [[ "$V_STATUS" != "available" && "$V_STATUS" != "in-use" ]]; then
        SKIP_REASON="status=$V_STATUS"
    elif [[ "$V_MULTI" == "true" ]]; then
        SKIP_REASON="multiattach volume (tidak didukung)"
    elif [[ "$V_STATUS" == "in-use" ]] && (( ! ALLOW_IN_USE )); then
        SKIP_REASON="in-use (butuh --allow-in-use)"
    elif [[ "$V_MIG" != "-" && "$V_MIG" != "error" && "$V_MIG" != "success" && "$V_MIG" != "deleting" ]]; then
        SKIP_REASON="migration_status=$V_MIG"
    elif [[ "$V_REPL" != "-" && "$V_REPL" != "disabled" && "$V_REPL" != "not-capable" ]]; then
        SKIP_REASON="replication_status=$V_REPL (replikasi aktif)"
    elif [[ "$V_CG" != "-" ]]; then
        SKIP_REASON="anggota consistency group $V_CG"
    elif [[ "$V_GROUP" != "-" ]]; then
        SKIP_REASON="anggota group $V_GROUP"
    elif [[ "$V_HOST" == "-" ]]; then
        SKIP_REASON="pool asal tidak diketahui (os-vol-host-attr:host kosong)"
    elif [[ ! "$V_SIZE" =~ ^[0-9]+$ ]]; then
        SKIP_REASON="ukuran volume tidak diketahui ($V_SIZE)"
    elif [[ "$(type_specs "$V_TYPE")" == "missing" ]]; then
        SKIP_REASON="volume type $V_TYPE tidak ditemukan"
    elif ! count_snapshots "$id"; then
        SKIP_REASON="snapshot list gagal: $SNAP_ERR"
    elif (( SNAP_COUNT > 0 )); then
        SKIP_REASON="punya $SNAP_COUNT snapshot (Cinder menolak migrasi)"
    elif [[ "$V_STATUS" == "in-use" ]]; then
        if [[ "$V_ATT_N" != "1" || "$V_SERVERS" == "-" || "$V_SERVERS" == *,* ]]; then
            SKIP_REASON="in-use dengan $V_ATT_N attachment (harus tepat 1 instance)"
        elif [[ "$V_ENC" == "true" ]]; then
            SKIP_REASON="in-use + encrypted (Nova swap volume menolak volume encrypted)"
        else
            sid="$V_SERVERS"
            if ! get_server "$sid"; then
                SKIP_REASON="instance $sid tidak bisa dibaca"
            else
                case "${S_VMSTATE,,}" in
                    active|paused|resized) ;;
                    *) SKIP_REASON="instance $S_NAME vm_state=$S_VMSTATE (swap volume butuh active/paused/resized)" ;;
                esac
            fi
        fi
    fi

    if [[ -z "$SKIP_REASON" && "$V_ENC" == "true" ]]; then
        WARN_MSG="volume encrypted"
    fi

    remember_volume "$id"
    return 0
}

# Pre-check terhadap pool tujuan + reservasi kapasitas batch.
# Pakai I_* (load_vi). SKIP_REASON / WARN_MSG ditambahkan.
target_check() {
    local id="$1" dst="$2" req reserved

    load_vi "$id"

    if [[ -z "$dst" ]]; then
        SKIP_REASON="tidak ada pool kandidat untuk type $I_TYPE"
        return 0
    fi
    if [[ "$dst" == "$I_HOST" ]]; then
        SKIP_REASON="pool tujuan = pool asal"
        return 0
    fi

    reserved="${RESERVED[$dst]:-0}"
    req=$(( reserved + I_SIZE ))
    pool_eval "$I_TYPE" "$dst" "$req"

    case "$PE_STATUS" in
        nomatch)
            SKIP_REASON="type $I_TYPE tidak cocok dengan pool: $PE_REASON"
            return 0
            ;;
        uncertain)
            if (( ! INCLUDE_UNCERTAIN )); then
                SKIP_REASON="kecocokan type $I_TYPE dengan pool tidak pasti: $PE_REASON (gunakan --include-uncertain)"
                return 0
            fi
            WARN_MSG+="${WARN_MSG:+; }kecocokan tidak pasti: $PE_REASON"
            ;;
    esac

    case "$PE_OK" in
        false)
            SKIP_REASON="kapasitas pool tujuan tidak cukup: butuh $req GB (termasuk $reserved GB dari batch), tersedia $PE_AVAIL GB${PE_NOTE:+ ($PE_NOTE)}"
            return 0
            ;;
        null)
            WARN_MSG+="${WARN_MSG:+; }kapasitas tidak pasti: ${PE_NOTE:-?}"
            ;;
    esac

    RESERVED[$dst]="$req"
    return 0
}

release_reservation() {
    local dst="$1" size="$2" cur
    [[ -n "$dst" && "$size" =~ ^[0-9]+$ ]] || return 0
    cur="${RESERVED[$dst]:-0}"
    RESERVED[$dst]=$(( cur > size ? cur - size : 0 ))
    return 0
}

# ============================================================
# Pemilihan pool tujuan
# ============================================================

# Picker (fzf, fallback menu bernomor). Baris = output type_candidates. Hasil di PICKED.
pick_pool() {
    local title="$1" exclude="$2" line answer i
    local -a rows=() labels=() names=()
    local pool status ok avail reason label

    shift 2
    rows=("$@")
    PICKED=""

    for line in "${rows[@]}"; do
        IFS="$US" read -r pool status ok avail _ reason <<< "$line"
        [[ -n "$exclude" && "$pool" == "$exclude" ]] && continue
        if [[ "$avail" == "-" && "$ok" == "true" ]]; then
            label="$(printf '%-50s  free~%8s' "$pool" "infinite")"
        else
            label="$(printf '%-50s  free~%8s GB' "$pool" "$avail")"
        fi
        [[ "$ok" == "null" ]] && label+="  [kapasitas tidak pasti]"
        [[ "$status" == "uncertain" ]] && label+="  [TIDAK PASTI: ${reason:0:80}]"
        labels+=("$label")
        names+=("$pool")
    done

    (( ${#names[@]} > 0 )) || return 1

    if command -v "${FZF_CMD[0]}" >/dev/null 2>&1; then
        line="$(printf '%s\n' "${labels[@]}" |
            "${FZF_CMD[@]}" --layout=reverse --border --info=inline --height=40% \
                --prompt='🎯 pool > ' --header="$title")" || line=""
        PICKED="${line%% *}"
    else
        echo
        echo "$title"
        for i in "${!labels[@]}"; do
            printf '  %2d. %s\n' $(( i + 1 )) "${labels[$i]}"
        done
        ask answer "Pilih pool [1-${#names[@]}] (kosong = lewati): "
        if [[ "$answer" =~ ^[0-9]+$ ]] && (( answer >= 1 && answer <= ${#names[@]} )); then
            PICKED="${names[$((answer - 1))]}"
        fi
    fi

    [[ -n "$PICKED" ]]
}

pool_exists() {
    local p
    for p in "${POOLS[@]}"; do
        [[ "$p" == "$1" ]] && return 0
    done
    return 1
}

# Pool tujuan per volume type (default: picker; --auto-pool: kapasitas terbesar)
choose_type_pools() {
    local id t max min src all_src title status
    local -a types=() rows=()
    local -A tmax=() tmin=() tsrc=() tcount=()

    for id in "${ENTRIES[@]}"; do
        [[ -n "${PLAN_SKIP[$id]+x}" && -n "${PLAN_SKIP[$id]}" ]] && continue
        load_vi "$id"
        t="$I_TYPE"
        if [[ -z "${tcount[$t]+x}" ]]; then
            types+=("$t")
            tcount[$t]=0
            tmax[$t]=0
            tmin[$t]="$I_SIZE"
            tsrc[$t]="$I_HOST"
        fi
        tcount[$t]=$(( tcount[$t] + 1 ))
        (( I_SIZE > tmax[$t] )) && tmax[$t]="$I_SIZE"
        (( I_SIZE < tmin[$t] )) && tmin[$t]="$I_SIZE"
        [[ "${tsrc[$t]}" != "$I_HOST" ]] && tsrc[$t]="*"
    done

    for t in "${types[@]}"; do
        max="${tmax[$t]}"
        min="${tmin[$t]}"
        # Kandidat = pool yang muat untuk volume terkecil; volume yang tidak muat
        # ditolak per volume (target_check, termasuk akumulasi batch)
        mapfile -t rows < <(type_candidates "$t" "$min")
        # Pool asal semua volume type ini bukan kandidat
        all_src="${tsrc[$t]}"
        [[ "$all_src" == "*" ]] && all_src=""

        if (( AUTO_POOL )); then
            TYPE_DST[$t]=""
            for src in "${rows[@]}"; do
                IFS="$US" read -r PICKED status _ <<< "$src"
                [[ "$status" == "match" && "$PICKED" != "$all_src" ]] || continue
                TYPE_DST[$t]="$PICKED"
                break
            done
            log_event TARGET "type=$t" "dst=${TYPE_DST[$t]:--}" source=auto "volumes=${tcount[$t]}"
            continue
        fi

        title="Pool tujuan untuk type $t (${tcount[$t]} volume, terbesar $max GB)"
        if pick_pool "$title" "$all_src" "${rows[@]}"; then
            TYPE_DST[$t]="$PICKED"
            log_event TARGET "type=$t" "dst=$PICKED" source=picker "volumes=${tcount[$t]}"
        else
            TYPE_DST[$t]=""
            if (( ${#rows[@]} == 0 )); then
                log_event TARGET "type=$t" dst=- source=picker reason=no-candidate
            else
                log_event TARGET "type=$t" dst=- source=picker reason=not-selected
            fi
        fi
    done
    return 0
}

# ============================================================
# Rencana
# ============================================================

# Pre-check semua volume + pool tujuan => PLAN_SKIP, PLAN_DST, PLAN_WARN
build_plan() {
    local id dst

    for id in "${ENTRIES[@]}"; do
        if ! valid_uuid "$id"; then
            PLAN_SKIP[$id]="invalid id"
            continue
        fi
        volume_check "$id"
        PLAN_SKIP[$id]="$SKIP_REASON"
        PLAN_WARN[$id]="$WARN_MSG"
    done

    if [[ -n "$POOL_ARG" ]]; then
        log_event TARGET "dst=$POOL_ARG" source=argument
    else
        choose_type_pools
    fi

    # Pemeriksaan terhadap pool tujuan, urutan input (akumulasi kapasitas batch)
    for id in "${ENTRIES[@]}"; do
        [[ -z "${PLAN_SKIP[$id]}" ]] || continue
        load_vi "$id"
        if [[ -n "$POOL_ARG" ]]; then
            dst="$POOL_ARG"
        else
            dst="${TYPE_DST[$I_TYPE]:-}"
        fi
        SKIP_REASON=""
        WARN_MSG="${PLAN_WARN[$id]}"
        if [[ -z "$dst" && -z "$POOL_ARG" ]]; then
            SKIP_REASON="tidak ada pool kandidat / tidak dipilih untuk type $I_TYPE"
        else
            target_check "$id" "$dst"
        fi
        PLAN_SKIP[$id]="$SKIP_REASON"
        PLAN_WARN[$id]="$WARN_MSG"
        PLAN_DST[$id]="$dst"
    done
    return 0
}

plan_row() {
    local id="$1" dst="$2" tail="$3"
    load_vi "$id"
    printf '%-36s %-20s %-16s %5s %-14s %-9s %s → %s%s\n' "${id:0:36}" "${I_NAME:0:20}" \
        "$(project_name "$I_PROJECT" | cut -c1-16)" "${I_SIZE}G" "${I_TYPE:0:14}" "$I_STATUS" \
        "$I_HOST" "${dst:--}" "$tail"
}

print_plan() {
    local id will=0 gb=0 inuse=0

    PLAN_WILL=0
    PLAN_INUSE=0

    echo
    echo "${C_BOLD}Rencana migrasi$( (( DRY_RUN )) && echo ' (dry-run, tanpa migrasi)')${C_RESET}"
    printf '%s%-36s %-20s %-16s %5s %-14s %-9s %s%s\n' "$C_BOLD" ID NAME PROJECT SIZE TYPE STATUS "POOL ASAL → POOL TUJUAN" "$C_RESET"
    for id in "${ENTRIES[@]}"; do
        [[ -z "${PLAN_SKIP[$id]}" ]] || continue
        plan_row "$id" "${PLAN_DST[$id]}" ""
        [[ -n "${PLAN_WARN[$id]}" ]] && echo "    ${C_YELLOW}⚠️  ${PLAN_WARN[$id]}${C_RESET}"
        will=$(( will + 1 ))
        gb=$(( gb + I_SIZE ))
        if [[ "$I_STATUS" == "in-use" ]]; then
            inuse=$(( inuse + 1 ))
            echo "    ${C_YELLOW}in-use: instance $I_SNAME ($I_SERVERS) vm_state=$I_VMSTATE — migrasi lewat Nova swap volume${C_RESET}"
        fi
        if (( DRY_RUN )); then
            log_info "PLAN dry_run=true resource=$id name=\"$I_NAME\" src=$I_HOST dst=${PLAN_DST[$id]} size_gb=$I_SIZE type=\"$I_TYPE\" status=$I_STATUS warn=\"${PLAN_WARN[$id]}\""
        fi
    done
    (( will > 0 )) || echo "  (tidak ada)"

    print_skipped_plan

    PLAN_WILL=$will
    PLAN_INUSE=$inuse
    echo
    echo "${C_BOLD}Akan dimigrasi : $will volume, $gb GB${C_RESET}$( (( inuse > 0 )) && echo " ($inuse in-use)")"
    log_event PLAN_SUMMARY "dry_run=$DRY_RUN" "will_migrate=$will" "size_gb=$gb" "in_use=$inuse" \
        "skip=$(( ${#ENTRIES[@]} - will ))"
}

print_skipped_plan() {
    local id n=0

    for id in "${ENTRIES[@]}"; do
        [[ -n "${PLAN_SKIP[$id]}" ]] && n=$(( n + 1 ))
    done

    echo
    echo "${C_RED}${C_BOLD}!!! Volume yang TIDAK dimigrasi ($n) !!!${C_RESET}"
    if (( n == 0 )); then
        echo "  (tidak ada)"
        return 0
    fi
    printf '  %s%-36s %-20s %-14s %-9s %s%s\n' "$C_BOLD" ID NAME TYPE STATUS ALASAN "$C_RESET"
    for id in "${ENTRIES[@]}"; do
        [[ -n "${PLAN_SKIP[$id]}" ]] || continue
        load_vi "$id"
        printf '  %-36s %-20s %-14s %-9s %s\n' "${id:0:36}" "${I_NAME:0:20}" "${I_TYPE:0:14}" "$I_STATUS" "${PLAN_SKIP[$id]}"
        if (( DRY_RUN )); then
            log_info "PLAN dry_run=true resource=$id plan=SKIP reason=\"${PLAN_SKIP[$id]}\""
        fi
    done
    return 0
}

# ============================================================
# Laporan & hasil
# ============================================================

init_report() {
    local dir

    if [[ -n "$LOG_FILE" ]]; then
        dir="$(dirname "$LOG_FILE")"
    else
        dir="${TMPDIR:-/tmp}"
    fi

    REPORT_FILE="$dir/migrate-volume-${LOG_RUN_ID:-$(date +%Y%m%dT%H%M%S)-$$}-results.tsv"

    if ! ( umask 077; set -o noclobber
           printf 'volume_id\tname\tsize_gb\ttype\tsrc_pool\tdst_pool\tresult\tduration_s\treason\n' > "$REPORT_FILE" ) 2>/dev/null; then
        warn "Gagal membuat file laporan: $REPORT_FILE"
        REPORT_FILE=""
    fi

    log_event REPORT "file=${REPORT_FILE:--}"
}

tsv_clean() {
    local s="${1//$'\t'/ }"
    s="${s//$'\n'/ }"
    printf '%s' "${s//$'\r'/ }"
}

# record_result ID RESULT DURATION MSG — log + TSV (segera), info dari VI[ID]
# RESULT: SUCCESS FAILED SKIPPED DECLINED TIMEOUT ABORTED. TIMEOUT bukan nilai
# log_result yang valid: dicatat ABORTED (pemantauan dihentikan) + event TIMEOUT.
record_result() {
    local id="$1" result="$2" dur="$3" msg="$4" dst lres="$2" lmsg="$4"

    [[ -n "${RECORDED[$id]+x}" ]] && return 0
    RECORDED[$id]=1

    load_vi "$id"
    dst="${PLAN_DST[$id]:--}"

    if [[ "$result" == "TIMEOUT" ]]; then
        lres="ABORTED"
        lmsg="TIMEOUT: $msg"
        log_event TIMEOUT "resource=$id" "duration=$dur" "msg=$msg"
    fi
    log_result "resource=$id" action=migrate-volume "result=$lres" "name=$I_NAME" "size_gb=$I_SIZE" \
        "type=$I_TYPE" "src=$I_HOST" "dst=$dst" "duration=$dur" "msg=$lmsg"

    if [[ -n "$REPORT_FILE" ]]; then
        { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(tsv_clean "$id")" "$(tsv_clean "$I_NAME")" \
            "$I_SIZE" "$(tsv_clean "$I_TYPE")" "$(tsv_clean "$I_HOST")" "$(tsv_clean "$dst")" \
            "$result" "$dur" "$(tsv_clean "$msg")" >> "$REPORT_FILE"; } 2>/dev/null || true
    fi

    RESULTS+=("$id$US$result$US$dur$US$msg")
    COUNTS[$result]=$(( ${COUNTS[$result]:-0} + 1 ))
    return 0
}

# Volume yang belum diproses (q / interrupt / konfirmasi batch tidak cocok)
mark_remaining() {
    local result="$1" msg="$2" id
    for id in "${ENTRIES[@]}"; do
        [[ -n "${RECORDED[$id]+x}" ]] && continue
        if [[ -n "${PLAN_SKIP[$id]}" ]]; then
            record_result "$id" SKIPPED 0 "${PLAN_SKIP[$id]}"
        else
            record_result "$id" "$result" 0 "$msg"
        fi
    done
    return 0
}

result_color() {
    case "$1" in
        SUCCESS)                 printf '%s' "$C_GREEN" ;;
        FAILED|ABORTED|TIMEOUT)  printf '%s' "$C_RED" ;;
        *)                       printf '%s' "$C_YELLOW" ;;
    esac
}

check_cmd() {
    printf 'openstack volume show %s -c status -c migration_status -c os-vol-host-attr:host' "$1"
}

# Volume yang sudah diminta migrasi tetapi hasilnya belum final (masih berjalan
# di Cinder): dari $WORK_DIR/req (ditulis saat "accepted", juga oleh worker)
print_in_flight() {
    local f id r n=0
    local -a ids=()

    for f in "$WORK_DIR"/req/*; do
        [[ -e "$f" ]] || continue
        ids+=("$(basename "$f")")
    done
    (( ${#ids[@]} > 0 )) || return 0

    echo
    echo "${C_YELLOW}${C_BOLD}Volume yang sudah diminta migrasi (${#ids[@]}):${C_RESET}"
    for id in "${ids[@]}"; do
        r=""
        for f in "${RESULTS[@]}"; do
            [[ "$f" == "$id$US"* ]] && { IFS="$US" read -r _ r _ <<< "$f"; break; }
        done
        load_vi "$id"
        if [[ "$r" == "SUCCESS" || "$r" == "FAILED" ]]; then
            printf '  %-36s %-20s %s\n' "$id" "${I_NAME:0:20}" "$r"
        else
            n=$(( n + 1 ))
            printf '  %-36s %-20s %sMASIH BERJALAN / belum diverifikasi%s → %s\n' "$id" "${I_NAME:0:20}" \
                "$C_YELLOW" "$C_RESET" "${PLAN_DST[$id]:--}"
            printf '      cek: %s\n' "$(check_cmd "$id")"
        fi
    done
    if (( n > 0 )); then
        echo "  Cinder tidak punya abort: migrasi di atas tetap berjalan. Sukses = migration_status success"
        echo "  dan os-vol-host-attr:host = pool tujuan."
    fi
    return 0
}

print_summary() {
    local r id result dur msg n_ok=0 n_not=0

    for r in "${RESULTS[@]}"; do
        IFS="$US" read -r id result dur msg <<< "$r"
        if [[ "$result" == "SUCCESS" ]]; then n_ok=$(( n_ok + 1 )); else n_not=$(( n_not + 1 )); fi
    done

    echo
    echo "=============================================================================================="
    echo "                                 Ringkasan Migrate Volume"
    echo "=============================================================================================="
    echo "${C_GREEN}${C_BOLD}Volume yang berhasil dimigrasi ($n_ok)${C_RESET}"
    if (( n_ok > 0 )); then
        printf '%s%-36s %-20s %6s %-40s %6s%s\n' "$C_BOLD" ID NAME SIZE "POOL TUJUAN" DUR "$C_RESET"
        for r in "${RESULTS[@]}"; do
            IFS="$US" read -r id result dur msg <<< "$r"
            [[ "$result" == "SUCCESS" ]] || continue
            load_vi "$id"
            printf '%-36s %-20s %6s %-40s %6s\n' "$id" "${I_NAME:0:20}" "${I_SIZE}G" "${PLAN_DST[$id]:--}" "${dur}s"
        done
    else
        echo "  (tidak ada)"
    fi

    echo
    echo "${C_RED}${C_BOLD}!!! Volume yang TIDAK dimigrasi ($n_not) !!!${C_RESET}"
    if (( n_not > 0 )); then
        printf '  %s%-36s %-20s %-10s %6s  %s%s\n' "$C_BOLD" ID NAME RESULT DUR ALASAN "$C_RESET"
        for result in FAILED TIMEOUT ABORTED DECLINED SKIPPED; do
            for r in "${RESULTS[@]}"; do
                IFS="$US" read -r id _r dur msg <<< "$r"
                [[ "$_r" == "$result" ]] || continue
                load_vi "$id"
                printf '  %-36s %-20s %s%-10s%s %6s  %s\n' "${id:0:36}" "${I_NAME:0:20}" \
                    "$(result_color "$result")" "$result" "$C_RESET" "${dur}s" "${msg:0:140}"
            done
        done
    else
        echo "  (tidak ada)"
    fi

    print_in_flight

    echo
    for result in SUCCESS FAILED TIMEOUT ABORTED DECLINED SKIPPED; do
        printf '%-10s: %d\n' "$result" "${COUNTS[$result]:-0}"
    done
    echo
    echo "Log     : ${LOG_FILE:-(logging nonaktif)}"
    echo "Laporan : ${REPORT_FILE:-(tidak ada)}"
    echo "=============================================================================================="

    log_event SUMMARY "success=${COUNTS[SUCCESS]:-0}" "failed=${COUNTS[FAILED]:-0}" \
        "timeout=${COUNTS[TIMEOUT]:-0}" "aborted=${COUNTS[ABORTED]:-0}" \
        "declined=${COUNTS[DECLINED]:-0}" "skipped=${COUNTS[SKIPPED]:-0}"
}

# ============================================================
# Migrasi dan pemantauan
# ============================================================

# Pesan error volume dari Cinder user messages (API, best effort) => ERR_MSG
fetch_error_message() {
    local id="$1" out="$WORK_DIR/msg.$BASHPID.json"
    local -a saved=("${API_HEADERS[@]}")

    ERR_MSG=""
    [[ "$POOL_SOURCE" == "api" ]] || return 0

    API_HEADERS=("OpenStack-API-Version: volume 3.3")
    if api_get "$API_ENDPOINT/messages?resource_uuid=$id" "$out"; then
        ERR_MSG="$(jq -r '[ (.messages // [])[] ] | sort_by(.created_at // "") | last
                          | if . == null then empty else "\(.user_message // .event_id // "")" end' "$out" 2>/dev/null)" || ERR_MSG=""
    fi
    API_HEADERS=("${saved[@]}")
    rm -f "$out" "$out.err"
    return 0
}

# Status untuk layar (fg) atau file status (worker)
report_status() {
    local id="$1" line="$2" cols

    if [[ "$MODE" == "fg" ]]; then
        cols="$(term_cols)"
        printf '\r\e[K%s' "${line:0:cols-1}"
    else
        printf '%s\n' "$line" > "$WORK_DIR/st/$id.tmp" && mv -f "$WORK_DIR/st/$id.tmp" "$WORK_DIR/st/$id"
    fi
}

# Hasil "cinder migrate" dari output (stdout+stderr) => ACCEPT (yes|failed|unknown), ACCEPT_MSG.
# cinderclient (v3/shell.py do_migrate, sama di wallaby-eol dan 9.x) menangkap
# exception API dan tetap exit 0:
#   "Request to migrate volume <id> has been accepted."
#   "Migration for volume <id> failed: <pesan>."
parse_migrate_output() {
    local id="$1" file="$2" line

    ACCEPT="unknown"
    ACCEPT_MSG=""
    while IFS= read -r line; do
        line="${line//$'\r'/}"
        if [[ "${line,,}" == "request to migrate volume ${id,,} has been accepted." ]]; then
            ACCEPT="yes"
        elif [[ "${line,,}" == "migration for volume ${id,,} failed: "* ]]; then
            ACCEPT="failed"
            ACCEPT_MSG="${line#*failed: }"
            ACCEPT_MSG="${ACCEPT_MSG%.}"
        fi
    done < "$file"
    # Pesan gagal mengalahkan pesan diterima (tidak seharusnya muncul bersamaan)
    return 0
}

# Inti migrasi satu volume (dipakai mode sekuensial dan worker).
# MODE=fg: tampilan di terminal; MODE=bg: status ke file, tanpa prompt.
# Hasil: RESULT, RESULT_MSG, RESULT_DUR.
migrate_core() {
    local id="$1" dst="$2" out="$WORK_DIR/w/$1.migrate" start rc=0 phase line
    local status0 upd0 mig0 detected=0 last="" errors=0 elapsed
    local -a opts=()

    load_vi "$id"
    status0="$I_STATUS" upd0="$I_UPDATED" mig0="$I_MIG"

    (( FORCE_HOST_COPY )) && opts+=(--force-host-copy True)
    (( LOCK_VOLUME )) && opts+=(--lock-volume True)

    log_event VOLUME_INFO "resource=$id" "name=$I_NAME" "project_id=$I_PROJECT" \
        "project=$(project_name "$I_PROJECT")" "size_gb=$I_SIZE" "type=$I_TYPE" "status=$I_STATUS" \
        "src=$I_HOST" "dst=$dst" "encrypted=$I_ENC" "server=$I_SERVERS" "server_name=$I_SNAME" \
        "vm_state=$I_VMSTATE" "migration_status=$I_MIG"

    start=$SECONDS
    RESULT_DUR=0

    # Output tidak di-capture dengan $(...): LOG_LAST_ERROR harus sampai ke sini
    cinder_run migrate "${opts[@]}" "$id" "$dst" > "$out" 2>&1 || rc=$?
    [[ "$MODE" == "fg" ]] && cat "$out"
    parse_migrate_output "$id" "$out"

    if (( rc != 0 )); then
        RESULT="FAILED"
        RESULT_MSG="cinder migrate exit $rc: $(last_error_line "$out")"
        RESULT_DUR=$(( SECONDS - start ))
        return 0
    fi
    case "$ACCEPT" in
        failed)
            RESULT="FAILED"
            RESULT_MSG="migrate ditolak: ${ACCEPT_MSG:-tanpa pesan}"
            RESULT_DUR=$(( SECONDS - start ))
            return 0
            ;;
        unknown)
            RESULT="FAILED"
            RESULT_MSG="output cinder migrate tidak dikenali: $(last_error_line "$out")"
            RESULT_DUR=$(( SECONDS - start ))
            return 0
            ;;
    esac

    : > "$WORK_DIR/req/$id"
    log_event MIGRATE_REQUESTED "resource=$id" "dst=$dst" "force_host_copy=$FORCE_HOST_COPY" "lock_volume=$LOCK_VOLUME"

    # Pemantauan. Migrasi harus terdeteksi berjalan dalam DETECT_SEC: migration_status
    # starting/migrating/completing (API mengisi "starting" sebelum merespons),
    # updated_at berubah, atau host sudah pindah ke pool tujuan.
    while true; do
        elapsed=$(( SECONDS - start ))
        rc=0
        get_volume "$id" || rc=$?

        if (( rc == 1 )); then
            RESULT="FAILED"
            RESULT_MSG="volume tidak ditemukan saat pemantauan"
            break
        elif (( rc != 0 )); then
            errors=$(( errors + 1 ))
            phase="? (gagal dibaca: ${V_ERR:0:60})"
            log_warn -q "volume show $id gagal saat pemantauan: $V_ERR"
        else
            errors=0
            phase="status=$V_STATUS migration=$V_MIG host=$V_HOST"
            if [[ "$phase" != "$last" ]]; then
                log_event MIGRATION_STATUS "resource=$id" "status=$V_STATUS" "migration_status=$V_MIG" \
                    "host=$V_HOST" "elapsed=$elapsed"
                last="$phase"
            fi

            if (( ! detected )); then
                case "$V_MIG" in
                    starting|migrating|completing) detected=1 ;;
                esac
                [[ "$V_UPDATED" != "$upd0" || "$V_MIG" != "$mig0" || "$V_HOST" == "$dst" ]] && detected=1
                if (( detected )); then
                    log_event MIGRATION_DETECTED "resource=$id" "migration_status=$V_MIG" "elapsed=$elapsed"
                fi
            fi

            if (( detected )); then
                if [[ "$V_MIG" == "error" ]]; then
                    fetch_error_message "$id"
                    RESULT="FAILED"
                    RESULT_MSG="migration_status=error; status=$V_STATUS; host=$V_HOST${ERR_MSG:+; pesan: $ERR_MSG}"
                    break
                elif [[ "$V_MIG" == "success" ]]; then
                    if [[ "$V_HOST" != "$dst" ]]; then
                        RESULT="FAILED"
                        RESULT_MSG="migration_status=success tetapi host=$V_HOST (bukan pool tujuan)"
                        break
                    elif [[ "$V_STATUS" == "$status0" ]]; then
                        RESULT="SUCCESS"
                        RESULT_MSG=""
                        break
                    fi
                    # status belum kembali (mis. maintenance): tunggu
                fi
            elif (( elapsed >= DETECT_SEC )); then
                RESULT="FAILED"
                RESULT_MSG="migrasi tidak terdeteksi berjalan dalam ${DETECT_SEC} detik (migration_status=$V_MIG, status=$V_STATUS, host=$V_HOST)"
                break
            fi
        fi

        line="[${I_NAME:0:24}] $phase elapsed=$(fmt_elapsed "$elapsed")"
        report_status "$id" "$line"

        if (( elapsed >= TIMEOUT_SEC )); then
            RESULT="TIMEOUT"
            RESULT_MSG="pemantauan dihentikan setelah ${TIMEOUT_SEC} detik, migrasi mungkin masih berjalan; terakhir: $phase"
            break
        fi

        sleep "$INTERVAL"
    done

    [[ "$MODE" == "fg" ]] && printf '\r\e[K'
    RESULT_DUR=$(( SECONDS - start ))
    if [[ "$RESULT" == "SUCCESS" || "$RESULT" == "FAILED" ]]; then
        rm -f "$WORK_DIR/req/$id"
    fi
    return 0
}

# Validasi ulang tepat sebelum migrasi (state bisa berubah sejak rencana/konfirmasi)
revalidate() {
    local id="$1" dst="$2" host_plan type_plan size_plan

    load_vi "$id"
    host_plan="$I_HOST" type_plan="$I_TYPE" size_plan="$I_SIZE"

    volume_check "$id"
    [[ -n "$SKIP_REASON" ]] && return 0
    load_vi "$id"
    if [[ "$I_HOST" != "$host_plan" ]]; then
        SKIP_REASON="pool asal berubah sejak rencana ($host_plan → $I_HOST)"
    elif [[ "$I_TYPE" != "$type_plan" ]]; then
        SKIP_REASON="volume type berubah sejak rencana ($type_plan → $I_TYPE)"
    elif [[ "$I_SIZE" != "$size_plan" ]]; then
        SKIP_REASON="ukuran berubah sejak rencana ($size_plan → $I_SIZE GB)"
    elif [[ "$I_HOST" == "$dst" ]]; then
        SKIP_REASON="pool tujuan = pool asal"
    fi
    return 0
}

# ============================================================
# Konfirmasi
# ============================================================

show_volume() {
    local id="$1" dst="$2"

    load_vi "$id"
    echo
    printf '%-14s: %s\n' "Volume ID" "$id"
    printf '%-14s: %s\n' "Name" "$I_NAME"
    printf '%-14s: %s (%s)\n' "Project" "$(project_name "$I_PROJECT")" "$I_PROJECT"
    printf '%-14s: %s GB\n' "Size" "$I_SIZE"
    printf '%-14s: %s\n' "Type" "$I_TYPE"
    printf '%-14s: %s\n' "Status" "$I_STATUS"
    if [[ "$I_STATUS" == "in-use" ]]; then
        printf '%-14s: %s (%s) vm_state=%s\n' "Instance" "$I_SNAME" "$I_SERVERS" "$I_VMSTATE"
    fi
    printf '%-14s: %s\n' "Pool asal" "$I_HOST"
    printf '%-14s: %s%s%s\n' "Pool tujuan" "$C_BOLD" "$dst" "$C_RESET"
    [[ -n "${PLAN_WARN[$id]:-}" ]] && printf '%-14s: %s%s%s\n' "Peringatan" "$C_YELLOW" "${PLAN_WARN[$id]}" "$C_RESET"
    echo
}

confirm_volume() {
    local answer
    ask answer "Migrate volume ini? [y]es / [N]o / [c]hange pool / [q]uit batch: "
    case "${answer,,}" in
        y|yes) CHOICE="y" ;;
        c)     CHOICE="c" ;;
        q)     CHOICE="q" ;;
        *)     CHOICE="n" ;;
    esac
}

# Konfirmasi tambahan untuk volume in-use. Return 0 = lanjut.
confirm_in_use() {
    local id="$1" answer
    load_vi "$id"
    [[ "$I_STATUS" == "in-use" ]] || return 0
    echo "${C_YELLOW}⚠️  Volume in-use: data dipindah lewat Nova swap volume pada instance $I_SNAME ($I_SERVERS).${C_RESET}"
    echo "${C_YELLOW}   I/O instance terdampak selama copy; jika swap gagal, volume tetap di pool asal.${C_RESET}"
    ask answer "Lanjutkan migrasi volume in-use ini? [y/N]: "
    if is_yes "$answer"; then
        log_event DECISION "resource=$id" in_use=confirmed
        return 0
    fi
    log_event DECISION "resource=$id" in_use=declined
    return 1
}

# Ganti pool tujuan satu volume (opsi c). Reservasi kapasitas dipindah.
change_pool() {
    local id="$1" old new
    old="${PLAN_DST[$id]}"
    local -a rows=()

    load_vi "$id"
    mapfile -t rows < <(type_candidates "$I_TYPE" "$I_SIZE")
    if ! pick_pool "Pool tujuan untuk $I_NAME saja (type $I_TYPE, $I_SIZE GB)" "$I_HOST" "${rows[@]}"; then
        echo "Tidak ada pool dipilih; tetap ke $old."
        return 0
    fi
    new="$PICKED"
    [[ "$new" == "$old" ]] && return 0

    release_reservation "$old" "$I_SIZE"
    SKIP_REASON=""
    WARN_MSG=""
    [[ "${I_ENC}" == "true" ]] && WARN_MSG="volume encrypted"
    target_check "$id" "$new"
    if [[ -n "$SKIP_REASON" ]]; then
        warn "Pool $new tidak bisa dipakai: $SKIP_REASON. Tetap ke $old."
        RESERVED[$old]=$(( ${RESERVED[$old]:-0} + I_SIZE ))
        return 0
    fi
    PLAN_DST[$id]="$new"
    PLAN_WARN[$id]="$WARN_MSG"
    log_event DECISION "resource=$id" decision=change-pool "dst=$new"
    return 0
}

# Konfirmasi per volume. Return: CHOICE = y|n|q|skip (SKIP_REASON)
confirm_one() {
    local id="$1"

    while true; do
        revalidate "$id" "${PLAN_DST[$id]}"
        if [[ -n "$SKIP_REASON" ]]; then
            CHOICE="skip"
            return 0
        fi
        show_volume "$id" "${PLAN_DST[$id]}"
        confirm_volume
        [[ "$CHOICE" == "c" ]] || break
        change_pool "$id"
    done

    if [[ "$CHOICE" == "y" ]] && ! confirm_in_use "$id"; then
        CHOICE="n-inuse"
    fi
    return 0
}

# ============================================================
# Keamanan operasional
# ============================================================

check_session() {
    local answer

    [[ -n "${TMUX:-}" || -n "${STY:-}" ]] && return 0

    warn "Tidak berjalan di dalam tmux/screen. Jika koneksi SSH putus, pemantauan berhenti (migrasi yang sudah diminta tetap berjalan di Cinder)."
    ask answer "Tetap lanjut? [y/N]: "

    if ! is_yes "$answer"; then
        log_event DECISION session=no-tmux decision=cancel
        echo "❌ Dibatalkan. Jalankan ulang di dalam tmux/screen."
        exit 0
    fi

    log_event DECISION session=no-tmux decision=continue
    return 0
}

acquire_lock() {
    local dir holder

    if [[ -n "$LOG_FILE" ]]; then
        dir="$(dirname "$LOG_FILE")"
    else
        dir="${TMPDIR:-/tmp}"
    fi

    LOCK_FILE="$dir/migrate-volume.lock"
    ( umask 002; : >> "$LOCK_FILE" ) 2>/dev/null || true

    exec 9>>"$LOCK_FILE" || die "Tidak bisa membuka lock file: $LOCK_FILE"

    if ! flock -n 9; then
        holder="$(cat "$LOCK_FILE" 2>/dev/null)" || holder=""
        die "Migrate volume lain sedang berjalan${holder:+ ($holder)}. Lock: $LOCK_FILE"
    fi

    printf 'pid=%s user=%s run=%s\n' "$$" "${SUDO_USER:-$(id -un)}" "${LOG_RUN_ID:--}" > "$LOCK_FILE" 2>/dev/null || true
    log_event LOCK "file=$LOCK_FILE"
}

# Dipanggil lib/logging.sh saat SIGINT/SIGTERM (sebelum exit 130/143).
# Trap bisa jatuh di dalam "cinder_run ... > file": output dikembalikan ke
# stdout asli (OUT_FD) agar ringkasan tetap terlihat.
# shellcheck disable=SC2329  # dipanggil lewat LOG_INTERRUPT_HOOK
on_interrupt() {
    if [[ -n "$OUT_FD" ]]; then
        interrupt_summary "$1" >&"$OUT_FD" 2>&1
    else
        interrupt_summary "$1"
    fi
}

# Migrasi TIDAK dibatalkan (Cinder tidak punya abort); hanya pemantauan berhenti.
interrupt_summary() {
    local sig="$1" id f

    printf '\n'

    if (( ! BATCH_STARTED )); then
        log_event INTERRUPT "signal=$sig" phase=setup
        return 0
    fi

    # Worker dihentikan (hanya pemantauannya); hasil yang sudah selesai dicatat dulu
    kill_workers
    collect_results quiet
    # Worker yang dihentikan sebelum hasil "migrate" terbaca: permintaan mungkin
    # sudah terkirim, jadi ikut dilaporkan sebagai perlu dicek
    # ($WORK_DIR/w/<id>.migrate dibuat tepat saat "cinder migrate" dipanggil)
    for id in "${!WORKERS[@]}"; do
        if [[ ! -e "$WORK_DIR/req/$id" && -e "$WORK_DIR/w/$id.migrate" ]]; then
            echo unknown > "$WORK_DIR/req/$id"
        fi
    done
    WORKERS=()
    if [[ -n "$MIGRATING_ID" && ! -e "$WORK_DIR/req/$MIGRATING_ID" && -e "$WORK_DIR/w/$MIGRATING_ID.migrate" ]]; then
        echo unknown > "$WORK_DIR/req/$MIGRATING_ID"
    fi

    for f in "$WORK_DIR"/req/*; do
        [[ -e "$f" ]] || continue
        id="$(basename "$f")"
        [[ -n "${RECORDED[$id]+x}" ]] && continue
        if [[ -s "$f" ]]; then
            record_result "$id" ABORTED $(( SECONDS - MIG_START )) \
                "diinterupsi ($sig) saat perintah migrate berjalan, status permintaan tidak diketahui; cek: $(check_cmd "$id")"
        else
            record_result "$id" ABORTED $(( SECONDS - MIG_START )) \
                "pemantauan dihentikan ($sig); migrasi tetap berjalan di Cinder, cek: $(check_cmd "$id")"
        fi
        log_event IN_FLIGHT "resource=$id" "dst=${PLAN_DST[$id]:--}" "signal=$sig" \
            "request=$( [[ -s "$f" ]] && echo unknown || echo accepted )"
    done

    mark_remaining ABORTED "tidak diproses: batch diinterupsi ($sig)"
    log_event INTERRUPT "signal=$sig"
    print_summary
    return 0
}

# ============================================================
# Eksekusi
# ============================================================

# Migrasi satu volume di foreground (mode sekuensial)
run_one_fg() {
    local id="$1"

    MODE="fg"
    MIGRATING_ID="$id"
    MIG_START=$SECONDS
    load_vi "$id"
    echo "🚀 Migrate $I_NAME ($id): $I_HOST → ${PLAN_DST[$id]}"
    migrate_core "$id" "${PLAN_DST[$id]}"
    MIGRATING_ID=""
    echo "$(result_color "$RESULT")➡️  $I_NAME: $RESULT${RESULT_MSG:+ ($RESULT_MSG)}${C_RESET} [${RESULT_DUR}s]"
    record_result "$id" "$RESULT" "$RESULT_DUR" "$RESULT_MSG"
}

# Mode sekuensial dengan konfirmasi per volume
run_sequential_confirm() {
    local id

    BATCH_STARTED=1
    for id in "${ENTRIES[@]}"; do
        if [[ -n "${PLAN_SKIP[$id]}" ]]; then
            record_result "$id" SKIPPED 0 "${PLAN_SKIP[$id]}"
            continue
        fi

        echo
        echo "${C_CYAN}──── $id ────${C_RESET}"
        confirm_one "$id"

        case "$CHOICE" in
            skip)
                echo "⏭️  SKIPPED ($SKIP_REASON)"
                record_result "$id" SKIPPED 0 "$SKIP_REASON"
                ;;
            n|n-inuse)
                echo "⏭️  Dilewati."
                log_event DECISION "resource=$id" decision=declined
                record_result "$id" DECLINED 0 "$( [[ "$CHOICE" == n ]] && echo 'dilewati operator' || echo 'in-use tidak dikonfirmasi')"
                ;;
            q)
                echo "🛑 Batch dihentikan oleh operator."
                log_event DECISION "resource=$id" decision=quit
                mark_remaining ABORTED "tidak diproses: batch dihentikan operator (q)"
                break
                ;;
            y)
                log_event DECISION "resource=$id" decision=migrate "dst=${PLAN_DST[$id]}" confirm=per-volume
                run_one_fg "$id"
                ;;
        esac
    done
    return 0
}

# Konfirmasi per volume di depan (mode paralel) => APPROVED
confirm_all_upfront() {
    local id answer

    for id in "${ENTRIES[@]}"; do
        if [[ -n "${PLAN_SKIP[$id]}" ]]; then
            record_result "$id" SKIPPED 0 "${PLAN_SKIP[$id]}"
            continue
        fi
        echo
        echo "${C_CYAN}──── $id ────${C_RESET}"
        confirm_one "$id"
        case "$CHOICE" in
            skip)    record_result "$id" SKIPPED 0 "$SKIP_REASON" ;;
            n)       log_event DECISION "resource=$id" decision=declined
                     record_result "$id" DECLINED 0 "dilewati operator" ;;
            n-inuse) log_event DECISION "resource=$id" decision=declined
                     record_result "$id" DECLINED 0 "in-use tidak dikonfirmasi" ;;
            q)       log_event DECISION "resource=$id" decision=quit
                     echo "🛑 Konfirmasi dihentikan (q)."
                     mark_remaining ABORTED "tidak diproses: konfirmasi dihentikan operator (q)"
                     break ;;
            y)       log_event DECISION "resource=$id" decision=approve "dst=${PLAN_DST[$id]}" confirm=per-volume
                     APPROVED+=("$id") ;;
        esac
    done

    (( ${#APPROVED[@]} > 0 )) || return 0

    echo
    ask answer "Jalankan ${#APPROVED[@]} migrasi yang disetujui (paralel maks. $PARALLEL)? [y/N]: "
    if ! is_yes "$answer"; then
        log_event DECISION decision=parallel-cancel "count=${#APPROVED[@]}"
        for id in "${APPROVED[@]}"; do
            record_result "$id" DECLINED 0 "dibatalkan pada konfirmasi akhir"
        done
        APPROVED=()
    else
        log_event DECISION decision=parallel-start "count=${#APPROVED[@]}"
    fi
    return 0
}

# Konfirmasi batch (--no-confirm): ketik jumlah volume => APPROVED
confirm_batch() {
    local id answer

    if (( PLAN_WILL == 0 )); then
        echo "Tidak ada volume yang bisa dimigrasi."
        mark_remaining SKIPPED "-"
        return 0
    fi

    echo
    ask answer "Ketik jumlah volume yang akan dimigrasi untuk konfirmasi (kosong = batal): "
    answer="$(trim "$answer")"
    if [[ "$answer" != "$PLAN_WILL" ]]; then
        log_event DECISION decision=batch-cancel "expected=$PLAN_WILL" "typed=$answer"
        echo "❌ Konfirmasi tidak cocok ($answer ≠ $PLAN_WILL). Tidak ada volume yang dimigrasi."
        mark_remaining DECLINED "batch confirmation mismatch"
        return 0
    fi
    log_event DECISION decision=batch-confirm "count=$PLAN_WILL"

    if (( PLAN_INUSE > 0 )); then
        echo "${C_YELLOW}⚠️  $PLAN_INUSE volume in-use akan dimigrasi lewat Nova swap volume (I/O instance terdampak).${C_RESET}"
        ask answer "Sertakan volume in-use? [y/N]: "
        if is_yes "$answer"; then
            log_event DECISION in_use=confirmed "count=$PLAN_INUSE"
        else
            log_event DECISION in_use=declined "count=$PLAN_INUSE"
            for id in "${ENTRIES[@]}"; do
                [[ -z "${PLAN_SKIP[$id]}" ]] || continue
                load_vi "$id"
                [[ "$I_STATUS" == "in-use" ]] && record_result "$id" DECLINED 0 "in-use tidak dikonfirmasi"
            done
        fi
    fi

    for id in "${ENTRIES[@]}"; do
        [[ -n "${RECORDED[$id]+x}" ]] && continue
        if [[ -n "${PLAN_SKIP[$id]}" ]]; then
            record_result "$id" SKIPPED 0 "${PLAN_SKIP[$id]}"
        else
            APPROVED+=("$id")
        fi
    done
    return 0
}

# Jalankan APPROVED secara berurutan (tanpa prompt per volume), validasi ulang dulu
run_approved_sequential() {
    local id

    for id in "${APPROVED[@]}"; do
        echo
        echo "${C_CYAN}──── $id ────${C_RESET}"
        revalidate "$id" "${PLAN_DST[$id]}"
        if [[ -n "$SKIP_REASON" ]]; then
            echo "⏭️  SKIPPED ($SKIP_REASON)"
            record_result "$id" SKIPPED 0 "$SKIP_REASON"
            continue
        fi
        log_event DECISION "resource=$id" decision=migrate "dst=${PLAN_DST[$id]}" confirm=batch
        run_one_fg "$id"
    done
    return 0
}

# Worker (background, tanpa prompt): validasi ulang + migrasi + pemantauan.
# Hasil ke $WORK_DIR/res/<id>: RESULT US DUR US MSG. Log ditulis langsung.
worker() {
    local id="$1"

    MODE="bg"
    set +o errexit
    revalidate "$id" "${PLAN_DST[$id]}"
    if [[ -n "$SKIP_REASON" ]]; then
        printf 'SKIPPED%s0%s%s\n' "$US" "$US" "$SKIP_REASON" > "$WORK_DIR/res/$id.tmp"
    else
        migrate_core "$id" "${PLAN_DST[$id]}"
        printf '%s%s%s%s%s\n' "$RESULT" "$US" "$RESULT_DUR" "$US" "$RESULT_MSG" > "$WORK_DIR/res/$id.tmp"
    fi
    mv -f "$WORK_DIR/res/$id.tmp" "$WORK_DIR/res/$id"
    exit 0
}

# Ambil hasil worker yang sudah selesai (dicatat oleh proses utama)
collect_results() {
    local quiet="${1:-}" id result dur msg

    for id in "${!WORKERS[@]}"; do
        [[ -f "$WORK_DIR/res/$id" ]] || continue
        IFS="$US" read -r result dur msg < "$WORK_DIR/res/$id"
        wait "${WORKERS[$id]}" 2>/dev/null || true
        unset 'WORKERS[$id]'
        load_vi "$id"
        if [[ -z "$quiet" ]]; then
            printf '\r\e[K'
            echo "$(result_color "$result")➡️  $I_NAME ($id): $result${msg:+ ($msg)}${C_RESET} [${dur}s]"
        fi
        record_result "$id" "$result" "$dur" "$msg"
    done
    return 0
}

run_parallel() {
    local next=0 id line cols st
    local -A shown=()

    (( ${#APPROVED[@]} > 0 )) || return 0

    MIG_START=$SECONDS
    warn "Mode paralel: sampai $PARALLEL migrasi bersamaan membebani storage (copy data) dan jaringan storage."

    while (( next < ${#APPROVED[@]} || ${#WORKERS[@]} > 0 )); do
        while (( next < ${#APPROVED[@]} && ${#WORKERS[@]} < PARALLEL )); do
            id="${APPROVED[$next]}"
            next=$(( next + 1 ))
            log_event DECISION "resource=$id" decision=migrate "dst=${PLAN_DST[$id]}" mode=parallel
            load_vi "$id"
            echo "🚀 Mulai $I_NAME ($id): $I_HOST → ${PLAN_DST[$id]}"
            worker "$id" > "$WORK_DIR/w/$id.log" 2>&1 < /dev/null &
            WORKERS[$id]=$!
        done

        collect_results

        # Perubahan status per volume sebagai baris baru, ringkasan di baris terakhir
        for id in "${!WORKERS[@]}"; do
            [[ -f "$WORK_DIR/st/$id" ]] || continue
            st="$(cat "$WORK_DIR/st/$id" 2>/dev/null)" || st=""
            line="${st% elapsed=*}"
            if [[ -n "$line" && "${shown[$id]:-}" != "$line" ]]; then
                printf '\r\e[K%s\n' "$line"
                shown[$id]="$line"
            fi
        done
        cols="$(term_cols)"
        line="Berjalan: ${#WORKERS[@]} | antre: $(( ${#APPROVED[@]} - next )) | selesai: ${#RESULTS[@]} | elapsed $(fmt_elapsed $(( SECONDS - MIG_START )))"
        printf '\r\e[K%s' "${line:0:cols-1}"

        sleep 1
    done
    printf '\r\e[K'
    return 0
}

# ============================================================
# Main
# ============================================================

main() {
    # Salinan stdout asli untuk ringkasan interupsi
    exec {OUT_FD}>&1
    parse_args "$@"
    require_deps

    echo "========================================"
    echo "            Migrate Volume"
    echo "========================================"

    log_event OPTIONS "dry_run=$DRY_RUN" "list_pools=$LIST_POOLS" "no_confirm=$NO_CONFIRM" \
        "parallel=$PARALLEL" "pool=${POOL_ARG:--}" "auto_pool=$AUTO_POOL" \
        "include_uncertain=$INCLUDE_UNCERTAIN" "allow_in_use=$ALLOW_IN_USE" \
        "force_host_copy=$FORCE_HOST_COPY" "lock_volume=$LOCK_VOLUME" "interval=$INTERVAL" \
        "timeout_s=$TIMEOUT_SEC" "detect_s=$DETECT_SEC" "os_cmd=${OS_CMD[*]}" "cinder_cmd=${CINDER_CMD[*]}"

    LOG_EXIT_HOOK=on_exit
    make_work_dir
    check_microversion
    load_pools
    load_types

    if (( LIST_POOLS )); then
        list_pools
        return 0
    fi

    # cinder: wajib untuk migrasi; di dry-run hanya dilaporkan
    check_cinder
    if (( CINDER_OK )); then
        echo "🔧 cinder  : OK (volume microversion $VOLUME_API_VERSION)"
    elif (( DRY_RUN )); then
        warn "cinder belum bisa dipakai untuk migrasi: $CINDER_REASON"
    else
        die "$CINDER_REASON"
    fi
    if (( ! DRY_RUN )); then
        check_migrate_options
    fi

    if [[ -n "$POOL_ARG" ]]; then
        pool_exists "$POOL_ARG" || \
            die "Pool '$POOL_ARG' tidak ada di daftar pool (gunakan --list-pools; nama harus persis host@backend#pool)."
    elif (( ! AUTO_POOL )) && ! has_tty; then
        die "Tidak ada terminal untuk memilih pool; gunakan --pool atau --auto-pool."
    fi

    load_input
    load_projects

    echo "📦 Pool    : ${#POOLS[@]} (sumber: $POOL_SOURCE), volume type: ${#TYPE_NAMES[@]}"
    build_plan
    print_plan

    echo
    echo "🌐 Region  : $(region_line)"
    echo "⚙️  Opsi    : force-host-copy=$( (( FORCE_HOST_COPY )) && echo True || echo False)," \
         "lock-volume=$( (( LOCK_VOLUME )) && echo True || echo False), paralel=$PARALLEL," \
         "timeout=${TIMEOUT_SEC}s"

    if (( DRY_RUN )); then
        echo "Log          : ${LOG_FILE:-(logging nonaktif)}"
        return 0
    fi

    has_tty || die "Migrasi butuh terminal interaktif (/dev/tty) untuk konfirmasi."
    if (( PARALLEL > 1 )); then
        warn "--parallel $PARALLEL: beberapa migrasi berjalan bersamaan dan membebani storage."
    fi

    check_session
    acquire_lock
    init_report

    LOG_INTERRUPT_HOOK=on_interrupt
    if (( NO_CONFIRM )); then
        echo "✅ Mode    : tanpa konfirmasi per volume (konfirmasi batch)"
        BATCH_STARTED=1
        confirm_batch
        if (( PARALLEL > 1 )); then
            run_parallel
        else
            run_approved_sequential
        fi
    elif (( PARALLEL > 1 )); then
        echo "✅ Mode    : konfirmasi per volume, lalu eksekusi paralel"
        BATCH_STARTED=1
        confirm_all_upfront
        run_parallel
    else
        echo "✅ Mode    : konfirmasi per volume"
        run_sequential_confirm
    fi
    LOG_INTERRUPT_HOOK=""

    print_summary

    (( ${COUNTS[FAILED]:-0} == 0 && ${COUNTS[TIMEOUT]:-0} == 0 ))
}

main "$@"
