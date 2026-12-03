#!/bin/bash
# ============================================================
# Tes servers/search-instance.sh dengan stub OpenStack CLI dan stub curl
# (tanpa cloud). Mode interaktif dijalankan di tmux (prompt dari /dev/tty).
#
#   bash tests/search-instance/run.sh            # semua tes
#   bash tests/search-instance/run.sh regex      # hanya tes yang namanya cocok
#   KEEP=1 bash tests/search-instance/run.sh     # simpan direktori kerja
#
# Butuh: bash, jq, tmux, setsid. python3 (opsional) untuk validasi CSV.
# ============================================================

set -o errexit
set -o nounset
set -o pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$ROOT/servers/search-instance.sh"
LIVE_MIGRATE="$ROOT/servers/live-migrate.sh"
STUB="$HERE/stub/openstack"
CSTUB="$HERE/stub/curl"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/si-test.XXXXXX")"
FILTER="${1:-}"
PASS=0
FAIL=0
FAILED_TESTS=()
TM=(tmux -L "si-test-$$")

TOKEN="gAAAAAstubTOKENrahasia-0123456789"
SECRET_PW="StubPassw0rd-Rahasia"
HEADER="Instance ID,Instance Name,Status,Host,Project ID,Project Name,Domain ID,Domain Name,Network,Port ID,Fixed IP,Floating IP"

S01=e0000000-0000-4000-8000-000000000001   # web.01   (Acme, "Prod")
S02=e0000000-0000-4000-8000-000000000002   # webX01
S03=e0000000-0000-4000-8000-000000000003   # a+b
S05=e0000000-0000-4000-8000-000000000005   # [test]  (tanpa port)
S06=e0000000-0000-4000-8000-000000000006   # Test-UPPER
S07=e0000000-0000-4000-8000-000000000007   # multi   (2 port, dual-stack)
S08=e0000000-0000-4000-8000-000000000008   # ghost   (project terhapus)
S09=e0000000-0000-4000-8000-000000000009   # orphan-dom (domain terhapus)
S10=e0000000-0000-4000-8000-000000000010   # café-01
S11=e0000000-0000-4000-8000-000000000011   # db, "main"
S12=e0000000-0000-4000-8000-000000000012   # WEB.01   (beta)
P1=a0000000000000000000000000000001
P2=a0000000000000000000000000000002

for tool in jq tmux setsid; do
    command -v "$tool" >/dev/null 2>&1 || { echo "❌ $tool dibutuhkan untuk tes"; exit 1; }
done

# shellcheck disable=SC2329  # dipanggil lewat trap EXIT
cleanup() {
    "${TM[@]}" kill-server 2>/dev/null || true
    if [[ -n "${KEEP:-}" ]]; then
        echo "Direktori kerja disimpan: $WORK"
    else
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT

# ============================================================
# Helpers
# ============================================================

CURRENT=""

ok() {
    PASS=$(( PASS + 1 ))
    echo "  ✅ $1"
}

bad() {
    FAIL=$(( FAIL + 1 ))
    FAILED_TESTS+=("$CURRENT: $1")
    echo "  ❌ $1"
    [[ -n "${2:-}" ]] && printf '     %s\n' "$2"
    return 0
}

expect_eq() {
    if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "dapat: '$2'  harap: '$3'"; fi
}

expect_match() {
    if [[ "$2" =~ $3 ]]; then ok "$1"; else bad "$1" "dapat: '${2:0:1500}'  pola: '$3'"; fi
}

expect_no_match() {
    if [[ "$2" =~ $3 ]]; then bad "$1" "pola tidak boleh muncul: '$3'"; else ok "$1"; fi
}

reset_state() {
    [[ -f "$WORK/state/calls.log" ]] && cat "$WORK/state/calls.log" >> "$WORK/all-calls.log"
    [[ -d "$WORK/log" ]] && cat "$WORK"/log/servers/*.log >> "$WORK/all-logs.txt" 2>/dev/null || true
    rm -rf "$WORK/state" "$WORK/log" "$WORK/tmp" "$WORK/out"
    mkdir -p "$WORK/state/scen" "$WORK/log" "$WORK/tmp" "$WORK/out"
    : > "$WORK/state/calls.log"
    : > "$WORK/state/curl.log"
    : > "$WORK/state/curl_auth.log"
}

scenario() {
    echo "$2" > "$WORK/state/scen/$1"
}

base_env() {
    printf '%s ' \
        "STUB_STATE=$(printf '%q' "$WORK/state")" \
        "OSOPS_OS_CMD=$(printf '%q' "$STUB")" \
        "OSOPS_CURL=$(printf '%q' "$CSTUB")" \
        "OSOPS_LOG_DIR=$(printf '%q' "$WORK/log")" \
        "OSOPS_SEARCH_OUTPUT_DIR=$(printf '%q' "$WORK/out")" \
        "TMPDIR=$(printf '%q' "$WORK/tmp")" \
        OS_REGION_NAME=RegionTest OS_INTERFACE=public \
        OS_AUTH_URL=https://keystone.test:5000/v3 OS_PROJECT_NAME=admin \
        OS_PROJECT_DOMAIN_NAME=Default OS_USERNAME=admin "OS_PASSWORD=$SECRET_PW"
}

# run [ENV=...]... -- ARGS... — tanpa tty; output di $OUT, exit code di $RC
run() {
    local -a envs=()
    while (( $# > 0 )) && [[ "$1" != "--" ]]; do
        envs+=("$1")
        shift
    done
    [[ "${1:-}" == "--" ]] && shift
    RC=0
    OUT="$(eval "env $(base_env)" '"${envs[@]}"' setsid -w bash '"$SCRIPT"' '"$@"' < /dev/null 2>&1)" || RC=$?
}

# run_tmux "ENV..." ARGS... — jalankan script di tmux (prompt dari /dev/tty)
run_tmux() {
    local tenv="$1" cmd=""
    shift
    (( $# > 0 )) && printf -v cmd '%q ' "$@"
    "${TM[@]}" kill-server 2>/dev/null || true
    "${TM[@]}" new-session -d -s t -x 220 -y 60 \
        "env $(base_env) $tenv bash $(printf '%q' "$SCRIPT") $cmd; echo __EXIT=\$?; sleep 3600"
}

screen_text() {
    "${TM[@]}" capture-pane -p -J -t t -S -5000 2>/dev/null
}

count_of() {
    screen_text | grep -cE -- "$1" || true
}

wait_for() {
    local pat="$1" n="${2:-1}" secs="${3:-30}" i
    for (( i = 0; i < secs * 5; i++ )); do
        (( $(count_of "$pat") >= n )) && return 0
        sleep 0.2
    done
    bad "timeout menunggu '$pat' (x$n)"
    screen_text | tail -n 15 | sed 's/^/     | /'
    return 1
}

keys() {
    "${TM[@]}" send-keys -t t "$@"
}

answer() {
    wait_for "$1" "$2" && keys -l "$3" && keys Enter
}

tmux_exit() {
    wait_for '__EXIT=' 1 "${1:-60}" || { echo "?"; return 0; }
    screen_text | grep -o '__EXIT=[0-9]*' | tail -n 1 | cut -d= -f2
}

log_text() {
    cat "$WORK"/log/servers/search-instance-*.log 2>/dev/null || true
}

calls() {
    cat "$WORK/state/calls.log"
}

# ID instance di tabel/detail (urutan tampil)
shown_ids() {
    grep -oE '^(  ID          : )?e[01]0{6}-0000-4000-8000-[0-9]{12}' <<< "$OUT" | grep -oE 'e[01][0-9a-f-]{34}' || true
}

out_files() {
    find "$WORK/out" -maxdepth 1 -type f | sort
}

# parse_with_live_migrate FILE — parser input --file milik servers/live-migrate.sh
# (fungsi trim, valid_uuid, load_ids diambil apa adanya).
# Output: "<jumlah> <invalid> <duplikat>" lalu satu ID per baris.
parse_with_live_migrate() {
    # shellcheck disable=SC2016  # dievaluasi di subshell bash
    bash -c '
        set -o errexit -o nounset -o pipefail
        eval "$(sed -n -e "/^trim() {/,/^}/p" -e "/^valid_uuid() {/,/^}/p" -e "/^load_ids() {/,/^}/p" "$1")"
        INPUT_FILE="$2"
        ENTRIES=()
        N_LINES=0 N_DUP=0 N_INVALID=0
        load_ids
        echo "${#ENTRIES[@]} $N_INVALID $N_DUP"
        printf "%s\n" "${ENTRIES[@]}"
    ' _ "$LIVE_MIGRATE" "$1"
}

# csv_rows FILE — jumlah record CSV (tanpa header); python3 jika ada
csv_rows() {
    if command -v python3 >/dev/null 2>&1; then
        python3 -I -c 'import csv,sys; r=list(csv.reader(open(sys.argv[1], newline=""))); print(len(r)-1)' "$1"
    else
        echo $(( $(wc -l < "$1") - 1 ))
    fi
}

# csv_field FILE ROW COL — nilai satu sel (python3), ROW 1 = record pertama
csv_field() {
    python3 -I -c 'import csv,sys; r=list(csv.reader(open(sys.argv[1], newline=""))); print(r[int(sys.argv[2])][int(sys.argv[3])])' "$@"
}

begin() {
    CURRENT="$1"
    if [[ -n "$FILTER" && "$1" != *"$FILTER"* ]]; then
        return 1
    fi
    echo
    echo "▶ $1"
    reset_state
}

# ============================================================
# Tes
# ============================================================

t_uuid() {
    begin "uuid: huruf besar dinormalisasi, detail, tanpa server list" || return 0
    run -- "${S07^^}"
    expect_eq "exit 0" "$RC" 0
    expect_match "mode uuid, huruf kecil" "$OUT" "Mencari \\(uuid\\): $S07"
    expect_match "server show dengan ID huruf kecil" "$(calls)" "server show $S07 -f json"
    expect_no_match "tanpa server list" "$(calls)" "server list"
    expect_match "detail: Name" "$OUT" "  Name        : multi"
    expect_match "detail: Power State" "$OUT" "Power State : Running"
    expect_match "detail: Host/AZ/Flavor/Created" "$OUT" "Host        : compute-b.*AZ          : nova.*Flavor      : m1.small.*Created     : 2026-11-01T10:00:00Z"
    expect_match "detail: Project nama + ID" "$OUT" "Project     : beta \\($P2\\)"
    expect_match "detail: Domain nama + ID" "$OUT" 'Domain      : Cust, "Dom" \(d0000000000000000000000000000002\)'
    expect_match "port dual-stack: network + MAC" "$OUT" "Port 1      : f0000000-0000-4000-8000-000000000072.*Network     : dual-net \\(b0000000-0000-4000-8000-000000000003\\).*MAC         : fa:16:3e:00:00:72"
    expect_match "IPv6 kanonik (2001:DB8:0:0::10 → 2001:db8::10)" "$OUT" "Fixed IP    : 2001:db8::10  → Floating IP: -"
    expect_match "floating IP hanya di 10.0.0.10" "$OUT" "Fixed IP    : 10.0.0.10  → Floating IP: 203.0.113.10"
    expect_match "10.0.0.11 tanpa floating IP" "$OUT" "Fixed IP    : 10.0.0.11  → Floating IP: -"
    expect_match "region di awal" "$(head -n 5 <<< "$OUT")" "Region  : RegionTest"
    expect_match "log mode=uuid" "$(log_text)" "INPUT search=1 mode=uuid query=$S07"
}

t_uuid_notfound() {
    begin "uuid tidak ada: pesan OSC, pesan lain + API 404, error" || return 0
    local id=e9999999-0000-4000-8000-000000000000
    run -- "$id"
    expect_eq "pesan OSC: exit 0" "$RC" 0
    expect_match "tidak ada hasil" "$OUT" "Tidak ada instance yang cocok"
    expect_no_match "pesan OSC: tanpa cek API" "$(cat "$WORK/state/curl.log")" "servers/"
    expect_match "log NOT_FOUND via cli-message" "$(log_text)" "NOT_FOUND resource=$id via=cli-message"

    reset_state
    scenario show_nf other
    run -- "$id"
    expect_eq "pesan lain: exit 0 (dikonfirmasi API)" "$RC" 0
    expect_match "GET /servers/<id>" "$(cat "$WORK/state/curl.log")" "nova.test:8774/v2.1/servers/$id"
    expect_match "log via=api-404" "$(log_text)" "NOT_FOUND resource=$id via=api-404"

    reset_state
    scenario show_nf other
    scenario catalog fail
    run -- "$id"
    expect_eq "pesan lain + API tidak tersedia: exit 1" "$RC" 1
    expect_match "error jelas" "$OUT" "server show $id gagal: ResourceNotFound"

    reset_state
    scenario show_nf error
    scenario catalog fail
    run -- "$id"
    expect_eq "HTTP 500: exit 1" "$RC" 1
    expect_no_match "HTTP 500 bukan 0 hasil" "$OUT" "Tidak ada instance yang cocok"
}

t_regex_chars() {
    begin "karakter regex literal (web.01, a+b, [test])" || return 0
    run -- web.01
    expect_eq "web.01: exit 0" "$RC" 0
    expect_eq "web.01: web.01 + WEB.01, bukan webX01" "$(shown_ids | sort | tr '\n' ' ')" "$S01 $S12 "
    expect_match "filter ke server [wW][eE][bB]" "$(calls)" "--name=\\[wW\\]\\[eE\\]\\[bB\\] "
    expect_match "tabel: kolom" "$OUT" "ID +Name +Status +Project +Domain +Fixed IP +Floating IP"
    expect_match "tabel: web.01 dengan floating IP" "$OUT" "$S01  web.01  ACTIVE  Acme, \"Prod\"  Default  +10.0.0.5  203.0.113.5"

    reset_state
    run -- a+b
    expect_eq "a+b: hanya a+b (bukan aab)" "$(shown_ids | tr '\n' ' ')" "$S03 "
    expect_match "a+b: satu hasil → detail" "$OUT" "  Name        : a\\+b"

    reset_state
    run -- "[test]"
    expect_eq "[test]: hanya [test] (bukan Test-UPPER)" "$(shown_ids | tr '\n' ' ')" "$S05 "
    expect_match "instance tanpa port: Port -" "$OUT" "  Port        : -"
}

t_case() {
    begin "case-insensitive (mysql dan pg)" || return 0
    run -- tEsT-uPpEr
    expect_eq "mysql: Test-UPPER" "$(shown_ids | tr '\n' ' ')" "$S06 "
    reset_state
    scenario db pg
    run -- tEsT-uPpEr
    expect_eq "pg (case-sensitive di server): tetap ditemukan" "$(shown_ids | tr '\n' ' ')" "$S06 "
    reset_state
    scenario db pg
    run -- web.01
    expect_eq "pg: web.01 + WEB.01" "$(shown_ids | sort | tr '\n' ' ')" "$S01 $S12 "
}

t_exact() {
    begin "--exact" || return 0
    run -- --exact web.01
    expect_eq "web.01 persis" "$(shown_ids | tr '\n' ' ')" "$S01 "
    reset_state
    run -- --exact WEB.01
    expect_eq "WEB.01 persis" "$(shown_ids | tr '\n' ' ')" "$S12 "
    reset_state
    run -- --exact web
    expect_match "substring tidak cocok" "$OUT" "Tidak ada instance yang cocok"
    expect_match "log mode=exact" "$(log_text)" "mode=exact query=web"
}

t_regex() {
    begin "--regex" || return 0
    run -- --regex '^web'
    expect_eq "^web (case-sensitive)" "$(shown_ids | sort | tr '\n' ' ')" "$S01 $S02 "
    expect_no_match "regex: tanpa --name ke server" "$(calls)" "--name"
    expect_match "pemberitahuan daftar lengkap" "$OUT" "--regex: daftar instance diambil lengkap"
    reset_state
    run -- --regex '(?i)^web\.'
    expect_eq "(?i)^web\\." "$(shown_ids | sort | tr '\n' ' ')" "$S01 $S12 "
    reset_state
    run -- --regex '^(a\+b|aab)$'
    expect_eq "alternasi | (di-escape MySQL, jadi tidak dikirim)" "$(shown_ids | sort | tr '\n' ' ')" \
        "$S03 e0000000-0000-4000-8000-000000000004 "
    reset_state
    run -- --regex '(['
    expect_eq "regex tidak valid: exit 1" "$RC" 1
    expect_match "pesan regex tidak valid" "$OUT" "Regex tidak valid"
    expect_no_match "regex tidak valid: tanpa server list" "$(calls)" "server list"
}

t_nonascii() {
    begin "non-ASCII: potongan ASCII atau daftar lengkap" || return 0
    run -- CAFÉ
    expect_eq "CAFÉ → café-01" "$(shown_ids | tr '\n' ' ')" "$S10 "
    expect_match "filter ASCII [cC][aA][fF]" "$(calls)" "--name=\\[cC\\]\\[aA\\]\\[fF\\] "
    reset_state
    run -- é-01
    expect_eq "é-01 → café-01 (filter -01)" "$(shown_ids | tr '\n' ' ')" "$S10 "
    expect_match "filter -01" "$(calls)" "--name=-01 "
    reset_state
    run -- É
    expect_eq "É → café-01 (daftar lengkap)" "$(shown_ids | tr '\n' ' ')" "$S10 "
    expect_no_match "É: tanpa --name" "$(calls)" "--name"
    expect_match "pemberitahuan daftar lengkap" "$OUT" "Query tanpa huruf/angka ASCII"
    reset_state
    scenario db pg
    run -- CAFÉ
    expect_eq "pg: CAFÉ → café-01" "$(shown_ids | tr '\n' ' ')" "$S10 "
}

t_limit() {
    begin "hasil melebihi --limit" || return 0
    run -- --csv --ids "$WORK/out/bulk.ids" bulk
    expect_eq "exit 0" "$RC" 0
    expect_eq "50 ditampilkan" "$(shown_ids | wc -l)" 50
    expect_match "pesan terpotong" "$OUT" "Ditampilkan 50 dari 60 hasil; CSV/.ids hanya memuat 50"
    local csv
    csv="$(find "$WORK/out" -name 'search-instance-*.csv')"
    expect_eq "CSV 50 baris" "$(csv_rows "$csv")" 50
    expect_no_match "CSV tanpa baris komentar" "$(cat "$csv")" "(^|"$'\n'")#"
    expect_eq ".ids 50 ID" "$(head -n 1 <<< "$(parse_with_live_migrate "$WORK/out/bulk.ids")")" "50 0 0"
    expect_match "log count/shown/truncated" "$(log_text)" "RESULT resource=servers action=lookup result=SUCCESS mode=substring count=60 shown=50 truncated=1"
    expect_match "log SEARCH_SUMMARY" "$(log_text)" "SEARCH_SUMMARY search=1 mode=substring total=60 shown=50 truncated=1"
    reset_state
    run -- --limit 5 bulk
    expect_match "--limit 5" "$OUT" "Ditampilkan 5 dari 60 hasil"
    reset_state
    run -- --limit 0 bulk
    expect_eq "--limit 0 ditolak" "$RC" 1
}

t_batch() {
    begin "batch device_id/port_id panjang (OSOPS_SEARCH_BATCH=7)" || return 0
    run OSOPS_SEARCH_BATCH=7 -- --limit 60 --csv bulk
    expect_eq "exit 0" "$RC" 0
    local pr fr maxn
    pr="$(grep -c '/v2.0/ports?' "$WORK/state/curl.log")"
    fr="$(grep -c '/v2.0/floatingips?' "$WORK/state/curl.log")"
    expect_eq "ports: 9 request (60/7)" "$pr" 9
    expect_eq "floatingips: 9 request" "$fr" 9
    maxn="$(grep '/v2.0/ports?' "$WORK/state/curl.log" | awk -F'device_id=' '{print NF-1}' | sort -n | tail -n 1)"
    expect_eq "maks 7 device_id per request" "$maxn" 7
    expect_no_match "tanpa port list CLI" "$(calls)" "port list"
    expect_no_match "tanpa server show" "$(calls)" "server show"
    local csv
    csv="$(find "$WORK/out" -name 'search-instance-*.csv')"
    expect_eq "CSV 60 baris" "$(csv_rows "$csv")" 60
    expect_match "floating IP bulk-060 lewat batch terakhir" "$(cat "$csv")" '"bulk-060",.*"10.9.0.60","203.0.113.60"'
    expect_eq "token tidak pernah di argumen curl" "$(grep -c "$TOKEN" "$WORK/state/curl.log" || true)" 0
    expect_no_match "semua request curl membawa token (stdin)" "$(cat "$WORK/state/curl_auth.log")" "missing"
}

t_lookup() {
    begin "project/domain terhapus dan lookup gagal" || return 0
    run -- ghost
    expect_eq "project terhapus: exit 0" "$RC" 0
    expect_eq "ghost ditemukan" "$(shown_ids | tr '\n' ' ')" "$S08 "
    expect_match "project (not found)" "$OUT" "Project     : \\(not found: a0000000000000000000000000000009\\)"
    expect_match "domain -" "$OUT" "Domain      : -"
    reset_state
    run -- orphan-dom
    expect_match "domain (not found)" "$OUT" "Domain      : \\(not found: d0000000000000000000000000000099\\)"
    expect_eq "domain terhapus: exit 0" "$RC" 0
    expect_eq "orphan-dom ditemukan" "$(shown_ids | tr '\n' ' ')" "$S09 "
    reset_state
    scenario projects fail
    run -- web.01
    expect_eq "project list gagal: exit 1" "$RC" 1
    expect_match "lookup failed" "$OUT" "\\(lookup failed: $P1\\)"
    expect_match "peringatan" "$OUT" "Gagal mengambil projects"
    expect_match "log RESULT projects FAILED" "$(log_text)" "RESULT resource=projects action=lookup result=FAILED"
    reset_state
    scenario domains fail
    run -- web.01
    expect_eq "domain list gagal: exit 1" "$RC" 1
    expect_match "domain lookup failed" "$OUT" "\\(lookup failed: default\\)"
}

t_csv() {
    begin "CSV: escape, satu baris per fixed IP, permission 600" || return 0
    run -- --csv="$WORK/out/r.csv" zzz-tidak-ada
    expect_match "tanpa hasil" "$OUT" "Tidak ada instance yang cocok"
    expect_match "pesan tanpa file" "$OUT" "tidak ada file yang dibuat"
    expect_eq "tanpa hasil: tidak ada file" "$(out_files | wc -l)" 0
    reset_state
    run -- --csv="$WORK/out/r.csv" --detail --regex '^(db|multi|\[test\])'
    expect_eq "exit 0" "$RC" 0
    local f="$WORK/out/r.csv"
    expect_eq "header" "$(head -n 1 "$f")" "$HEADER"
    expect_eq "permission 600" "$(stat -c %a "$f")" 600
    expect_eq "baris: db 1 + multi 4 + [test] 1" "$(csv_rows "$f")" 6
    expect_match "escape nama dan project" "$(cat "$f")" "\"$S11\",\"db, \"\"main\"\"\",\"ACTIVE\",\"compute-a\",\"$P1\",\"Acme, \"\"Prod\"\"\",\"default\",\"Default\",\"private-a\",\"f0000000-0000-4000-8000-000000000011\",\"10.0.0.20\",\"-\""
    if command -v python3 >/dev/null 2>&1; then
        expect_eq "parser CSV: Instance Name" "$(csv_field "$f" 2 1)" 'db, "main"'
        expect_eq "parser CSV: Domain Name beta" "$(csv_field "$f" 3 7)" 'Cust, "Dom"'
    fi
    expect_match "tanpa port: -" "$(cat "$f")" "\"$S05\",\"\\[test\\]\",\"SHUTOFF\",.*,\"-\",\"-\",\"-\",\"-\""
    expect_match "dual-stack IPv6 kanonik" "$(cat "$f")" "\"dual-net\",\"f0000000-0000-4000-8000-000000000072\",\"2001:db8::10\",\"-\""
    expect_match "FIP hanya di satu fixed IP" "$(cat "$f")" "\"10.0.0.10\",\"203.0.113.10\""
    expect_match "10.0.0.11 tanpa FIP" "$(cat "$f")" "\"10.0.0.11\",\"-\""
    expect_match "--detail dengan banyak hasil" "$OUT" "── multi"

    reset_state
    : > "$WORK/out/exists.csv"
    run -- --csv="$WORK/out/exists.csv" web
    expect_eq "file sudah ada: exit 1" "$RC" 1
    expect_match "tidak ditimpa" "$OUT" "file sudah ada \\(tidak ditimpa\\)"
    expect_no_match "tanpa pencarian" "$(calls)" "server list"
    reset_state
    run -- --csv "$WORK/out/x.csv" web
    expect_eq "--csv PATH (spasi) = query kedua → ditolak" "$RC" 1
    expect_match "pesan satu argumen" "$OUT" "QUERY harus satu argumen"
}

t_ids() {
    begin "file .ids kompatibel dengan live-migrate.sh --file" || return 0
    run -- --ids="$WORK/out/w.ids" web
    local f="$WORK/out/w.ids" parsed
    expect_eq "permission 600" "$(stat -c %a "$f")" 600
    expect_match "komentar" "$(head -n 1 "$f")" "^# query=web mode=substring generated=[0-9T:+-]+ count=3 source=search-instance$"
    parsed="$(parse_with_live_migrate "$f")"
    expect_eq "parser live-migrate: 3 ID, 0 invalid, 0 duplikat" "$(head -n 1 <<< "$parsed")" "3 0 0"
    expect_eq "urutan = tampilan" "$(tail -n +2 <<< "$parsed" | tr '\n' ' ')" "$(shown_ids | tr '\n' ' ')"
    expect_match "petunjuk live-migrate" "$OUT" "servers/live-migrate.sh --file $f"
}

t_cli_fallback() {
    begin "fallback CLI: port list per instance, maks 4 paralel" || return 0
    run -- --csv="$WORK/api.csv" --limit 30 bulk
    reset_state
    scenario catalog fail
    run -- --csv="$WORK/out/cli.csv" --limit 30 bulk
    expect_eq "exit 0" "$RC" 0
    expect_match "pemberitahuan fallback" "$OUT" "Mode fallback CLI: port list per instance untuk 30 instance \\(maks 4 paralel\\)"
    expect_match "peringatan > 20" "$OUT" "Lebih dari 20 instance"
    expect_eq "30 port list (hanya hasil yang ditampilkan)" "$(grep -c '^port list --device-id' "$WORK/state/calls.log")" 30
    expect_eq "satu subnet list" "$(grep -c '^subnet list' "$WORK/state/calls.log")" 1
    expect_eq "satu floating ip list" "$(grep -c '^floating ip list' "$WORK/state/calls.log")" 1
    local maxc
    maxc="$(sort -n "$WORK/state/concurrency.log" | tail -n 1)"
    if (( maxc >= 1 && maxc <= 4 )); then ok "konkurensi maks $maxc (≤ 4)"; else bad "konkurensi $maxc > 4"; fi
    # Hasil identik dengan metode api (kolom Network dari subnet → network)
    expect_eq "CSV cli = CSV api" "$(cat "$WORK/out/cli.csv")" "$(cat "$WORK/api.csv")"

    reset_state
    scenario catalog fail
    run -- --csv="$WORK/out/m.csv" multi
    expect_match "fallback ≤ 20: tanpa peringatan lambat" "$OUT" "Mode fallback CLI"
    expect_no_match "fallback ≤ 20: tanpa peringatan lambat (2)" "$OUT" "Lebih dari 20"
    expect_match "fallback: IPv6 kanonik + network" "$(cat "$WORK/out/m.csv")" '"dual-net","f0000000-0000-4000-8000-000000000072","2001:db8::10","-"'

    reset_state
    scenario catalog fail
    scenario portcli_fail "$S01"
    run -- web.01
    expect_eq "port list gagal: exit 1" "$RC" 1
    expect_match "lookup failed untuk instance itu" "$OUT" "$S01  web.01 .*\\(lookup failed\\)  \\(lookup failed\\)"
    expect_match "instance lain tetap lengkap" "$OUT" "$S12  WEB.01 .* 10.0.0.5 "

    reset_state
    scenario api fail
    run -- multi
    expect_match "request API gagal → fallback" "$OUT" "Request Neutron API gagal"
    expect_match "fallback dipakai" "$OUT" "Mode fallback CLI"
    expect_eq "exit 0" "$RC" 0
}

t_osc55() {
    begin "OSC 5.5.2: tanpa Created At; microversion maksimum < 2.47" || return 0
    scenario osc 55
    run -- --detail web.01
    expect_match "Created -" "$OUT" "Created     : -"
    expect_match "Power State teks" "$OUT" "Power State : Running"
    reset_state
    scenario maxmv 2.38
    run -- web.01
    expect_match "peringatan microversion" "$OUT" "Compute API maksimum 2.38 < 2.47: memakai 2.1"
    expect_eq "server list memakai 2.1" "$(cat "$WORK/state/last_mv")" "2.1"
}

t_project() {
    begin "--project" || return 0
    run -- --project beta web.01
    expect_eq "nama di 2 domain: exit 1" "$RC" 1
    expect_match "pesan pakai ID" "$OUT" "ada di lebih dari satu domain; pakai ID: $P2 \\(domain d0000000000000000000000000000002\\), a0000000000000000000000000000004 \\(domain default\\)"
    reset_state
    run -- --project "$P2" web.01
    expect_eq "by ID: WEB.01 saja" "$(shown_ids | tr '\n' ' ')" "$S12 "
    expect_match "server list --project" "$(calls)" "--project $P2 "
    reset_state
    run -- --project 'Acme, "Prod"' web
    expect_eq "by nama: 2 instance Acme" "$(shown_ids | sort | tr '\n' ' ')" "$S01 $S02 "
    reset_state
    run -- --project tidak-ada web
    expect_eq "project tidak ada: exit 1" "$RC" 1
    reset_state
    run -- --project "$P1" "$S07"
    expect_match "uuid di project lain" "$OUT" "ada, tetapi tidak di project $P1"
}

t_args() {
    begin "validasi argumen" || return 0
    run -- '   '
    expect_eq "query spasi: exit 1" "$RC" 1
    expect_match "pesan kosong" "$OUT" "Query tidak boleh kosong"
    reset_state
    run -- --exact --regex x
    expect_eq "--exact + --regex: exit 1" "$RC" 1
    reset_state
    run -- a b
    expect_eq "dua query: exit 1" "$RC" 1
    reset_state
    run --
    expect_eq "tanpa query dan tanpa tty: exit 1" "$RC" 1
    expect_match "pesan tty" "$OUT" "Tidak ada terminal"
    reset_state
    run -- --help
    expect_match "--help" "$OUT" "Usage: search-instance.sh"
    expect_eq "--help: exit 0" "$RC" 0
    reset_state
    run -- -- --help
    expect_match "-- lalu query yang diawali -" "$OUT" "Mencari \\(substring\\): --help"
}

t_interactive() {
    begin "interaktif (tmux): beberapa pencarian, file -2" || return 0
    run_tmux "" --csv="$WORK/out/i.csv" --ids "$WORK/out/i.ids"
    answer "Nama atau ID instance" 1 "web.01"
    answer "Cari lagi" 1 "multi"
    answer "Cari lagi" 2 "zzz-tidak-ada"
    answer "Cari lagi" 3 ""
    expect_eq "exit 0" "$(tmux_exit)" 0
    expect_eq "file: i.csv i.ids i-2.csv i-2.ids (tanpa hasil: tanpa file)" \
        "$(out_files | xargs -n1 basename | tr '\n' ' ')" "i-2.csv i-2.ids i.csv i.ids "
    expect_eq "i-2.csv: multi 4 baris" "$(csv_rows "$WORK/out/i-2.csv")" 4
    expect_match "log 3 pencarian" "$(log_text)" "SUMMARY region=RegionTest searches=3 failed=0"

    reset_state
    run_tmux ""
    answer "Nama atau ID instance" 1 "   "
    expect_eq "spasi = keluar: exit 0" "$(tmux_exit)" 0
    expect_match "tanpa pencarian" "$(log_text)" "searches=0"

    reset_state
    scenario projects fail
    run_tmux ""
    answer "Nama atau ID instance" 1 "web.01"
    answer "Cari lagi" 1 "q"
    expect_eq "lookup gagal di mode interaktif: exit 1" "$(tmux_exit)" 1
}

t_volumes() {
    begin "volume: detail, kolom tabel, pagination Cinder, fallback, n/a" || return 0
    run -- multi
    expect_eq "exit 0" "$RC" 0
    expect_match "volume 1 = root /dev/vda" "$OUT" "Volume 1    : 70000000-0000-4000-8000-000000000001.*Name        : multi-root.*Device      : /dev/vda.*Size        : 20 GB.*Type        : ceph-ssd.*Status      : in-use.*Bootable    : true"
    expect_match "volume 2 nama dengan koma/kutip" "$OUT" 'Volume 2    : 70000000-0000-4000-8000-000000000002.*Name        : data, "x".*Device      : /dev/vdb'
    expect_match "volume tanpa nama: -" "$OUT" "Volume 3    : 70000000-0000-4000-8000-000000000007.*Name        : -.*Device      : /dev/vdc"
    expect_no_match "volume lain tidak ikut" "$OUT" "other-vm|free"
    local n
    n="$(grep -c 'cinder.test:8776/v3/0123456789abcdef0123456789abcdef/volumes/detail?all_tenants=1' "$WORK/state/curl.log")"
    expect_eq "pagination: 3 halaman (7 volume / 3)" "$n" 3
    expect_no_match "link next lewat endpoint catalog (bukan proxy)" "$(cat "$WORK/state/curl.log")" "proxy-internal"
    expect_no_match "metode api: tanpa volume list CLI" "$(calls)" "volume list"
    expect_match "log volumes api" "$(log_text)" "RESULT resource=volumes action=lookup result=SUCCESS method=api service=volumev3 count=7"
    expect_no_match "nama volume tidak di log" "$(log_text)" "multi-root"

    reset_state
    run -- web
    expect_match "tabel: header Volumes" "$OUT" "Floating IP  Volumes"
    expect_match "tabel: web.01 2 volume (multiattach)" "$OUT" "$S01  web.01 .*203.0.113.5  2"
    expect_match "tabel: WEB.01 1 volume (multiattach)" "$OUT" "$S12  WEB.01 .* -  +1"
    expect_match "tabel: webX01 tanpa volume" "$OUT" "$S02  webX01 .* -  +-"

    reset_state
    run -- "[test]"
    expect_match "instance tanpa volume: Volume -" "$OUT" "  Volume      : -"

    reset_state
    scenario volsvc blockstorage
    run -- multi
    expect_match "service block-storage" "$(log_text)" "method=api service=block-storage count=7"
    expect_match "block-storage: volume tampil" "$OUT" "Volume 1    : 70000000-0000-4000-8000-000000000001"

    reset_state
    scenario volapi fail
    run -- multi
    expect_eq "Cinder API gagal: exit 0" "$RC" 0
    expect_match "peringatan fallback" "$OUT" "Cinder API tidak bisa dipakai .*memakai volume list CLI"
    expect_match "CLI: volume list --all-projects --long" "$(calls)" "volume list --all-projects --long -f json"
    expect_match "CLI: volume tetap tampil" "$OUT" "Volume 2    : 70000000-0000-4000-8000-000000000002.*Size        : 100 GB"

    reset_state
    scenario volsvc missing
    run -- web
    expect_eq "tanpa Cinder: exit 0" "$RC" 0
    expect_match "pemberitahuan n/a" "$OUT" "Layanan volume \\(Cinder\\) tidak ada di catalog"
    expect_no_match "tanpa peringatan fallback" "$OUT" "Cinder API tidak bisa dipakai"
    expect_match "kolom n/a" "$OUT" "$S01  web.01 .*203.0.113.5  n/a"
    expect_match "log SKIPPED" "$(log_text)" "RESULT resource=volumes action=lookup result=SKIPPED"

    reset_state
    scenario volsvc fail
    scenario volapi fail
    run -- web
    expect_eq "volume lookup gagal: exit 1" "$RC" 1
    expect_match "kolom (lookup failed)" "$OUT" "$S01  web.01 .*203.0.113.5  \\(lookup failed\\)"
    expect_match "log FAILED" "$(log_text)" "RESULT resource=volumes action=lookup result=FAILED"
}

t_interrupt() {
    begin "Ctrl-C saat fallback paralel: worker berhenti, temp dihapus" || return 0
    scenario catalog fail
    scenario portcli_sleep 5
    run_tmux "" --limit 30 bulk
    wait_for "port list: [0-9]+/30" 1 20
    sleep 0.5
    keys C-c
    expect_eq "exit 130" "$(tmux_exit 30)" 130
    sleep 0.5
    expect_eq "tidak ada proses stub port list tersisa" "$(pgrep -fc "$STUB port list" || true)" 0
    expect_eq "direktori sementara dihapus" "$(find "$WORK/tmp" -mindepth 1 -maxdepth 1 | wc -l)" 0
    expect_match "log END rc=130" "$(log_text)" "END rc=130"
}

t_logs() {
    begin "log: tanpa IP, tanpa secret" || return 0
    # Semua log dari tes sebelumnya dikumpulkan di reset_state
    reset_state
    local all
    all="$(cat "$WORK/all-logs.txt" 2>/dev/null || true)"
    if [[ -z "$all" ]]; then
        ok "tidak ada log (tes difilter)"
        return 0
    fi
    expect_no_match "tanpa fixed IP" "$all" "10\\.(0|2|9)\\.0\\.[0-9]+"
    expect_no_match "tanpa IPv6" "$all" "2001:db8"
    expect_no_match "tanpa floating IP" "$all" "203\\.0\\.113\\."
    expect_no_match "tanpa password" "$all" "$SECRET_PW"
    expect_no_match "tanpa token" "$all" "$TOKEN"
    expect_eq "token tidak pernah di argv openstack" "$(grep -c "$TOKEN" "$WORK/all-calls.log" || true)" 0
}

t_uuid
t_uuid_notfound
t_regex_chars
t_case
t_exact
t_regex
t_nonascii
t_limit
t_batch
t_lookup
t_csv
t_ids
t_cli_fallback
t_osc55
t_project
t_args
t_volumes
t_interactive
t_interrupt
t_logs

echo
echo "========================================"
echo "Lulus: $PASS  Gagal: $FAIL"
if (( FAIL > 0 )); then
    printf '  - %s\n' "${FAILED_TESTS[@]}"
    exit 1
fi
