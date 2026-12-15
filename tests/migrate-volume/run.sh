#!/bin/bash
# ============================================================
# Tes volumes/migrate-volume.sh dengan stub openstack/cinder/curl/fzf (tanpa cloud).
#
#   bash tests/migrate-volume/run.sh            # semua tes
#   bash tests/migrate-volume/run.sh paste      # hanya tes yang namanya cocok
#   KEEP=1 bash tests/migrate-volume/run.sh     # simpan direktori kerja
#
# Butuh: bash, jq, tmux, flock, setsid, pgrep. Script dijalankan di tmux
# karena semua prompt membaca dari /dev/tty.
# ============================================================

set -o errexit
set -o nounset
set -o pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$ROOT/volumes/migrate-volume.sh"
STUB="$HERE/stub/openstack"
CINDER="$HERE/stub/cinder"
CURL="$HERE/stub/curl"
FZF="$HERE/stub/fzf"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mv-test.XXXXXX")"
TM=(tmux -L "mv-test-$$")
FILTER="${1:-}"
PASS=0
FAIL=0
FAILED_TESTS=()

P1="hostgroup@tripleo_ceph#tripleo_ceph"
P5="hostgroup@tripleo_ceph2#ceph2"
P2="hostgroup@netapp_a#pool_a"
P3="hostgroup@netapp_b#pool_b"
P4="hostgroup@lvm#lvm"

for tool in jq tmux flock setsid pgrep; do
    command -v "$tool" >/dev/null 2>&1 || { echo "❌ $tool dibutuhkan untuk tes"; exit 1; }
done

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
    if [[ "$2" =~ $3 ]]; then ok "$1"; else bad "$1" "dapat: '$2'  pola: '$3'"; fi
}

expect_true() {
    local desc="$1"
    shift
    if "$@"; then ok "$desc"; else bad "$desc"; fi
}

vid() {
    printf '44444444-0000-4000-8000-0000000000%s' "$1"
}

reset_state() {
    "${TM[@]}" kill-server 2>/dev/null || true
    rm -rf "$WORK/state" "$WORK/log"
    mkdir -p "$WORK/state/volumes" "$WORK/state/snaps" "$WORK/state/scen" "$WORK/state/cscen" \
        "$WORK/state/servers" "$WORK/state/messages" "$WORK/log"
    : > "$WORK/state/calls.log"
    : > "$WORK/state/cinder.log"
}

# mk_vol NN NAME TYPE HOST [JQ-FILTER] — volume available, 10 GB
mk_vol() {
    local id
    id="$(vid "$1")"
    jq --arg id "$id" --arg n "$2" --arg t "$3" --arg h "$4" \
        ".id = \$id | .name = \$n | .type = \$t | .\"os-vol-host-attr:host\" = \$h | ${5:-.}" \
        "$HERE/fixtures/volume.json" > "$WORK/state/volumes/$id.json"
}

# mk_inuse NN NAME TYPE HOST VM_STATE [JQ] — volume in-use, attached ke satu server
mk_inuse() {
    local sid="55555555-0000-4000-8000-0000000000$1"
    mk_vol "$1" "$2" "$3" "$4" ".status = \"in-use\" | .attachments = [{\"server_id\": \"$sid\", \"attachment_id\": \"a$1\"}] | ${6:-.}"
    jq --arg id "$sid" --arg st "$5" '.id = $id | ."OS-EXT-STS:vm_state" = $st' \
        "$HERE/fixtures/server.json" > "$WORK/state/servers/$sid.json"
}

mk_snap() {
    echo '[{"ID":"s1","Name":"snap1","Status":"available","Size":10}]' > "$WORK/state/snaps/$(vid "$1").json"
}

scenario() {
    echo "$2 ${3:-2}" > "$WORK/state/scen/$(vid "$1")"
}

cscenario() {
    echo "$2" > "$WORK/state/cscen/$(vid "$1")"
}

ENV_BASE() {
    printf 'STUB_STATE=%q OSOPS_OS_CMD=%q OSOPS_CINDER_CMD=%q OSOPS_CURL=%q OSOPS_FZF=%q OSOPS_LOG_DIR=%q OS_AUTH_URL=https://keystone.example:13000 OS_REGION_NAME=RegionOne' \
        "$WORK/state" "$STUB" "$CINDER" "$CURL" "$FZF" "$WORK/log"
}

# run_tmux "ENV..." ARGS... — jalankan script di tmux. TMUX diset agar tidak
# ada peringatan tmux/screen, kecuali NO_TMUX=1.
run_tmux() {
    local envs="$1" cmd="" session="-u STY TMUX=mv-test"
    shift
    (( $# > 0 )) && printf -v cmd '%q ' "$@"
    [[ -n "${NO_TMUX:-}" ]] && session="-u TMUX -u STY"
    "${TM[@]}" kill-server 2>/dev/null || true
    "${TM[@]}" new-session -d -s t -x 250 -y 60 \
        "env $session $(ENV_BASE) $envs bash $(printf '%q' "$SCRIPT") $cmd; echo __EXIT=\$?; sleep 3600"
}

# run_direct [ENV=..]... -- ARGS... — tanpa tty; output di $OUT, exit code di $RC
run_direct() {
    local -a envs=()
    while (( $# > 0 )) && [[ "$1" != "--" ]]; do envs+=("$1"); shift; done
    shift
    RC=0
    OUT="$(env STUB_STATE="$WORK/state" OSOPS_OS_CMD="$STUB" OSOPS_CINDER_CMD="$CINDER" \
        OSOPS_CURL="$CURL" OSOPS_FZF="$FZF" OSOPS_LOG_DIR="$WORK/log" \
        OS_AUTH_URL=https://keystone.example:13000 OS_REGION_NAME=RegionOne "${envs[@]}" \
        setsid -w bash "$SCRIPT" "$@" < /dev/null 2>&1)" || RC=$?
}

screen_text() {
    "${TM[@]}" capture-pane -p -J -t t -S -5000 2>/dev/null
}

count_of() {
    screen_text | grep -cE -- "$1" || true
}

# wait_for PATTERN [N] [DETIK]
wait_for() {
    local pat="$1" n="${2:-1}" secs="${3:-30}" i
    for (( i = 0; i < secs * 5; i++ )); do
        (( $(count_of "$pat") >= n )) && return 0
        sleep 0.2
    done
    bad "timeout menunggu '$pat' (x$n)"
    screen_text | tail -n 20 | sed 's/^/     | /'
    return 1
}

keys() {
    "${TM[@]}" send-keys -t t "$@"
}

answer() {
    wait_for "$1" "$2" && keys "$3" Enter
}

tmux_exit() {
    wait_for '__EXIT=' 1 "${1:-60}" || { echo "?"; return 0; }
    screen_text | grep -o '__EXIT=[0-9]*' | tail -n 1 | cut -d= -f2
}

report_file() {
    local f=("$WORK"/log/volumes/migrate-volume-*-results.tsv)
    [[ -f "${f[0]}" ]] && printf '%s' "${f[0]}"
}

# tsv FIELD ID — 1=id 2=name 3=size 4=type 5=src 6=dst 7=result 8=dur 9=reason
tsv() {
    local f
    f="$(report_file)" || return 0
    awk -F'\t' -v id="$2" -v col="$1" '$1 == id { print $col }' "$f"
}

log_text() {
    cat "$WORK"/log/volumes/migrate-volume-*.log 2>/dev/null || true
}

no_migrate_called() {
    ! grep -q 'migrate' "$WORK/state/cinder.log"
}

migrate_calls() {
    grep -c ' migrate ' "$WORK/state/cinder.log" || true
}

want() {
    [[ -z "$FILTER" || "$1" == *"$FILTER"* ]]
}

begin() {
    CURRENT="$1"
    echo
    echo "▶ $1"
    reset_state
}

# ============================================================
# Tes: discovery, matriks, input
# ============================================================

t_list_pools() {
    begin list_pools
    run_direct -- --list-pools
    expect_eq "exit 0" "$RC" 0
    expect_match "sumber pool API" "$OUT" "sumber: api"
    expect_match "ceph: P1 OK, T5 ?" "$OUT" "tripleo_ceph#tripleo_ceph +OK +- +- +- +\\? +- +- +OK"
    expect_match "P5: fast tidak pasti (iops tidak dilaporkan)" "$OUT" "ceph2 +OK +- +- +\\? +\\? +- +- +OK"
    expect_match "P2: <is> True vs false = tidak cocok, thick OK" "$OUT" "pool_a +- +- +\\? +\\? +\\? +- +OK +OK"
    expect_match "P3: <is>, >=, <or> list cocok; scope vendor ?" "$OUT" "pool_b +- +OK +\\? +OK +OK +- +- +OK"
    expect_match "P4 tanpa volume_backend_name: semua ? kecuali plain" "$OUT" "lvm#lvm +\\? +\\? +\\? +\\? +\\? +\\? +\\? +OK"
    expect_match "alasan scope vendor" "$OUT" "netapp:raid_type: scope netapp tidak dievaluasi"
    expect_match "alasan tanpa volume_backend_name" "$OUT" "lvm#lvm: pool tidak melaporkan volume_backend_name"
    expect_true "migrate tidak dipanggil" no_migrate_called
    expect_true "token tidak di argumen curl" bash -c "! grep -q gAAAA '$WORK/state/curl.log'"
    expect_true "cinder tidak dipanggil sama sekali" bash -c "[[ ! -s '$WORK/state/cinder.log' ]]"
    expect_match "microversion volume diteruskan" "$(cat "$WORK/state/versions.log")" "--os-volume-api-version 3.48"
}

t_pools_fallback() {
    begin pools_fallback
    echo fail > "$WORK/state/scen/pools"
    run_direct -- --list-pools
    expect_eq "API gagal: exit 0" "$RC" 0
    expect_match "fallback ke CLI" "$OUT" "sumber: cli"
    expect_match "CLI OSC 7: matriks sama" "$OUT" "pool_b +- +OK +\\? +OK +OK +- +- +OK"

    begin pools_fallback_old
    echo cli-old > "$WORK/state/scen/pools"
    run_direct -- --list-pools
    expect_match "OSC lama: peringatan data tidak lengkap" "$OUT" "tidak lengkap"
    expect_match "OSC lama: tanpa volume_backend_name => ?" "$OUT" "tripleo_ceph#tripleo_ceph +\\? "
    expect_match "OSC lama: free tidak tersedia ditampilkan -" "$OUT" "pool_a +- +nfs +thick +- "

    begin pools_none
    echo none > "$WORK/state/scen/pools"
    run_direct -- --list-pools
    expect_eq "API gagal + CLI tanpa perintah: exit 1" "$RC" 1
    expect_match "pesan memuat alasan API dan CLI" "$OUT" "Gagal mengambil daftar pool. API: .*500.*; CLI: openstack: 'volume backend pool list"

    begin types_string
    echo 1 > "$WORK/state/scen/types_string"
    run_direct -- --list-pools
    expect_match "Properties string: fallback type show" "$(cat "$WORK/state/calls.log")" "volume type show ceph -f json"
    expect_match "matriks tetap benar" "$OUT" "pool_b +- +OK +\\? +OK +OK +- +- +OK"
}

t_input_paste() {
    begin input_paste
    mk_vol 01 v01 ceph "$P1"
    mk_vol 02 v02 ceph "$P1"
    mk_vol 03 v03 ceph "$P1"
    mk_vol 04 v04 ceph "$P1"
    run_tmux "" --dry-run --auto-pool
    wait_for "Akhiri dengan baris kosong" || return 0
    keys "$(vid 01)" Enter
    keys "$(vid 02),$(vid 03) , not-a-uuid" Enter
    keys "  $(vid 01 | tr 'a-f' 'A-F')   # duplikat" Enter
    keys "$(vid 04)"$'\r' Enter
    keys "# komentar saja" Enter
    keys "" Enter
    local rc
    rc="$(tmux_exit)"
    expect_eq "exit 0" "$rc" 0
    expect_match "5 unik, 4 valid, 1 tidak valid, 1 duplikat" "$(screen_text)" "5 unik \\(4 valid, 1 tidak valid\\), 1 duplikat"
    expect_match "ID tidak valid dilewati dengan alasan" "$(screen_text)" "not-a-uuid +.*invalid id"
    expect_match "4 volume direncanakan ke P5" "$(screen_text)" "Akan dimigrasi : 4 volume, 40 GB"
    expect_true "dry-run: migrate tidak dipanggil" no_migrate_called

    begin input_paste_ctrld
    mk_vol 01 v01 ceph "$P1"
    run_tmux "" --dry-run --auto-pool
    wait_for "Akhiri dengan baris kosong" || return 0
    keys "$(vid 01)"
    keys C-d
    keys C-d
    rc="$(tmux_exit)"
    expect_eq "Ctrl-D: exit 0" "$rc" 0
    expect_match "Ctrl-D: baris terakhir tanpa newline diproses" "$(screen_text)" "1 unik \\(1 valid"
}

t_input_file() {
    begin input_file
    mk_vol 01 v01 ceph "$P1"
    mk_vol 02 v02 ceph "$P1"
    local f="$WORK/ids.txt"
    {
        echo "# daftar"
        printf '%s,%s\r\n' "$(vid 01)" "$(vid 02)"
        printf '  %s  \r\n' "$(vid 02)"
        echo "bukan-uuid # komentar"
        echo ""
    } > "$f"
    run_direct -- --file "$f" --dry-run --auto-pool
    expect_eq "exit 0" "$RC" 0
    expect_match "3 unik (2 valid, 1 tidak valid), 1 duplikat" "$OUT" "3 unik \\(2 valid, 1 tidak valid\\), 1 duplikat"

    begin input_args
    mk_vol 01 v01 ceph "$P1"
    run_direct -- --volumes "$(vid 01), xyz ,$(vid 01)" --dry-run --auto-pool
    expect_match "--volumes: koma, spasi, duplikat" "$OUT" "2 unik \\(1 valid, 1 tidak valid\\), 1 duplikat"
    run_direct -- --volumes "$(vid 01)" --file "$f" --dry-run
    expect_eq "--volumes + --file ditolak" "$RC" 1
}

# ============================================================
# Tes: pre-check dan rencana
# ============================================================

t_precheck() {
    begin precheck
    mk_vol 01 snap ceph "$P1"; mk_snap 01
    mk_inuse 02 inuse-no ceph "$P1" active
    mk_vol 03 multi ceph "$P1" '.multiattach = true'
    mk_vol 04 err ceph "$P1" '.status = "error"'
    mk_vol 05 migrating ceph "$P1" '.migration_status = "migrating"'
    mk_vol 06 repl ceph "$P1" '.replication_status = "enabled"'
    mk_vol 07 group ceph "$P1" '.group_id = "g1"'
    mk_vol 08 lvmtype lvm "$P4"
    mk_vol 09 good ceph "$P1"
    mk_vol 10 enc ceph "$P1" '.encrypted = true'
    mk_vol 11 prevok ceph "$P1" '.migration_status = "success"'
    mkdir -p "$WORK/state/volerr"
    printf 'Unable to establish connection to https://admin:s3cr3t@cinder:8776/v3/x?X-Auth-Token=tok123: (HTTP 503)\n' \
        > "$WORK/state/volerr/$(vid 98)"
    run_direct -- --volumes "$(for i in 01 02 03 04 05 06 07 08 09 10 11 98 99; do printf '%s,' "$(vid "$i")"; done)" --dry-run --auto-pool
    expect_eq "exit 0" "$RC" 0
    expect_match "snapshot" "$OUT" "snap .*punya 1 snapshot"
    expect_match "in-use tanpa --allow-in-use" "$OUT" "inuse-no .*in-use \\(butuh --allow-in-use\\)"
    expect_match "multiattach" "$OUT" "multi .*multiattach volume"
    expect_match "status error" "$OUT" "err .*status=error"
    expect_match "migration_status migrating" "$OUT" "migrating .*migration_status=migrating"
    expect_match "replikasi aktif" "$OUT" "repl .*replication_status=enabled"
    expect_match "group" "$OUT" "group .*anggota group g1"
    expect_match "type tanpa kandidat" "$OUT" "lvmtype .*tidak ada pool kandidat"
    expect_match "not found + pesan API" "$OUT" "$(vid 99) .*not found: No volume with a name or ID of '$(vid 99)' exists"
    expect_match "not found: pesan API di log" "$(log_text)" "plan=SKIP reason=\"not found: No volume with a name or ID of '$(vid 99)' exists"
    expect_match "lookup failed + pesan API" "$OUT" "$(vid 98) .*lookup failed: Unable to establish connection .*\\(HTTP 503\\)"
    expect_match "lookup failed: kredensial URL dimasker" "$OUT" "https://\\*\\*\\*@cinder:8776/v3/x\\?X-Auth-Token=\\*\\*\\*"
    expect_true "kredensial URL tidak tampil/tercatat" bash -c "! grep -qE 's3cr3t|tok123' <<< \"\$1\" && ! grep -rqE 's3cr3t|tok123' '$WORK/log'" _ "$OUT"
    expect_match "encrypted available: peringatan" "$OUT" "volume encrypted"
    expect_match "rencana: good, enc, prevok" "$OUT" "Akan dimigrasi : 3 volume"
    expect_match "pool tujuan auto = P5" "$OUT" "good .*$P1 → $P5"
    expect_true "snapshot dicek dengan --all-projects" bash -c "[[ ! -s '$WORK/state/errors.log' ]] || ! grep -q tanpa-all-projects '$WORK/state/errors.log'"
    expect_true "dry-run: migrate tidak dipanggil" no_migrate_called
    expect_match "log PLAN dry_run" "$(log_text)" "PLAN dry_run=true resource=$(vid 09)"
}

t_inuse() {
    begin inuse
    mk_inuse 01 inuse-ok ceph "$P1" active
    mk_inuse 02 inuse-stopped ceph "$P1" stopped
    mk_inuse 03 inuse-enc ceph "$P1" active '.encrypted = true'
    mk_vol 04 twoatt ceph "$P1" '.status = "in-use" | .attachments = [{"server_id":"x1"},{"server_id":"x2"}]'
    run_direct -- --volumes "$(vid 01),$(vid 02),$(vid 03),$(vid 04)" --dry-run --auto-pool --allow-in-use
    expect_match "in-use active direncanakan" "$OUT" "inuse-ok .*in-use .*$P1 → $P5"
    expect_match "info instance" "$OUT" "instance vm-app .* vm_state=active"
    expect_match "vm_state stopped ditolak" "$OUT" "inuse-stopped .*vm_state=stopped"
    expect_match "in-use encrypted ditolak" "$OUT" "inuse-enc .*in-use \\+ encrypted"
    expect_match "2 attachment ditolak" "$OUT" "twoatt .*2 attachment"
    expect_match "1 volume in-use" "$OUT" "Akan dimigrasi : 1 volume, 10 GB \\(1 in-use\\)"
}

t_pool_arg() {
    begin pool_arg
    mk_vol 01 c1 ceph "$P1"
    mk_vol 02 g1 netapp-gold "$P3"
    mk_vol 03 c5 ceph "$P5"
    mk_vol 04 fast1 fast "$P1"
    run_direct -- --volumes "$(vid 01),$(vid 02),$(vid 03),$(vid 04)" --dry-run --pool "$P5"
    expect_match "type cocok" "$OUT" "c1 .*$P1 → $P5"
    expect_match "--pool tidak cocok dengan type" "$OUT" "g1 .*type netapp-gold tidak cocok dengan pool: volume_backend_name"
    expect_match "pool tujuan = pool asal" "$OUT" "c5 .*pool tujuan = pool asal"
    expect_match "tidak pasti tanpa --include-uncertain" "$OUT" "fast1 .*tidak pasti: pool tidak melaporkan iops \\(gunakan --include-uncertain\\)"

    run_direct -- --volumes "$(vid 04)" --dry-run --pool "$P5" --include-uncertain
    expect_match "--include-uncertain: diizinkan dengan peringatan" "$OUT" "kecocokan tidak pasti: pool tidak melaporkan iops"
    expect_match "--include-uncertain: direncanakan" "$OUT" "Akan dimigrasi : 1 volume"

    run_direct -- --volumes "$(vid 01)" --dry-run --pool "hostgroup@nope#x"
    expect_eq "pool tidak dikenal: exit 1" "$RC" 1
    expect_match "pool tidak dikenal: pesan" "$OUT" "tidak ada di daftar pool"
}

t_capacity() {
    begin capacity
    # P2 thick: free 50, total 100, allocated 40 => tersedia min(50, 60) = 50 GB
    mk_vol 01 t1 thick "$P3" '.size = 30'
    mk_vol 02 t2 thick "$P3" '.size = 30'
    mk_vol 03 t3 thick "$P3" '.size = 10'
    # P3 thin: (500 - 0) * 2 - 100 = 900 GB virtual
    mk_vol 04 big netapp-gold "$P2" '.size = 950'
    mk_vol 05 mid netapp-gold "$P2" '.size = 800'
    run_direct -- --volumes "$(vid 01),$(vid 02),$(vid 03),$(vid 04),$(vid 05)" --dry-run --auto-pool
    expect_match "volume pertama muat" "$OUT" "t1 .*$P3 → $P2"
    expect_match "akumulasi batch tidak cukup" "$OUT" "t2 .*kapasitas pool tujuan tidak cukup: butuh 60 GB \\(termasuk 30 GB dari batch\\), tersedia 50 GB"
    expect_match "volume kecil setelahnya masih muat" "$OUT" "t3 .*$P3 → $P2"
    expect_match "thin over-subscription: 950 > 900" "$OUT" "big .*tidak ada pool kandidat|big .*tersedia 900"
    expect_match "thin 800 muat" "$OUT" "mid .*$P2 → $P3"
}

t_picker() {
    begin picker
    mk_vol 01 c1 ceph "$P1"
    mk_vol 02 f1 fast "$P1"
    run_tmux "STUB_FZF_1=ceph2 STUB_FZF_2=pool_b" --volumes "$(vid 01),$(vid 02)" --dry-run --include-uncertain
    local rc
    rc="$(tmux_exit)"
    expect_eq "exit 0" "$rc" 0
    expect_match "picker type ceph: P1 (asal) tidak ditawarkan" "$(cat "$WORK/state/fzf1.in")" "^hostgroup@tripleo_ceph2#ceph2"
    expect_true "picker ceph tanpa pool asal" bash -c "! grep -q 'tripleo_ceph#tripleo_ceph' '$WORK/state/fzf1.in'"
    expect_match "picker fast: pool cocok (P3) pertama" "$(head -n 1 "$WORK/state/fzf2.in")" "^hostgroup@netapp_b#pool_b"
    expect_match "picker fast: tidak pasti urut kapasitas (infinite dulu)" "$(sed -n 2p "$WORK/state/fzf2.in")" "^hostgroup@lvm#lvm +free~ *infinite"
    expect_match "picker fast: label TIDAK PASTI" "$(cat "$WORK/state/fzf2.in")" "TIDAK PASTI"
    expect_match "hasil picker dipakai" "$(screen_text)" "f1 .*$P1 → $P3"
}

# ============================================================
# Tes: eksekusi
# ============================================================

t_success() {
    begin success
    mk_vol 01 ok1 ceph "$P1"
    scenario 01 ok 3
    run_tmux "" --volumes "$(vid 01)" --auto-pool --interval 1
    answer "Migrate volume ini" 1 y
    local rc
    rc="$(tmux_exit 60)"
    expect_eq "exit 0" "$rc" 0
    expect_match "output cinder ditampilkan" "$(screen_text)" "Request to migrate volume $(vid 01) has been accepted"
    expect_match "SUCCESS" "$(screen_text)" "ok1: SUCCESS"
    expect_match "region ditampilkan" "$(screen_text)" "Region  : RegionOne \\(auth keystone.example:13000\\)"
    expect_eq "TSV result" "$(tsv 7 "$(vid 01)")" SUCCESS
    expect_eq "TSV src" "$(tsv 5 "$(vid 01)")" "$P1"
    expect_eq "TSV dst" "$(tsv 6 "$(vid 01)")" "$P5"
    expect_eq "TSV size/type" "$(tsv 3 "$(vid 01)")/$(tsv 4 "$(vid 01)")" "10/ceph"
    expect_eq "TSV header" "$(head -n 1 "$(report_file)")" $'volume_id\tname\tsize_gb\ttype\tsrc_pool\tdst_pool\tresult\tduration_s\treason'
    expect_eq "TSV permission 600" "$(stat -c %a "$(report_file)")" 600
    expect_match "perintah cinder migrate" "$(cat "$WORK/state/cinder.log")" "migrate $(vid 01) $P5"
    expect_match "VOLUME_INFO sebelum migrasi" "$(log_text)" "VOLUME_INFO resource=$(vid 01)"
    expect_match "log_result SUCCESS" "$(log_text)" "RESULT resource=$(vid 01) action=migrate-volume result=SUCCESS"
    expect_match "CMD dicatat" "$(log_text)" "CMD .*migrate $(vid 01)"
}

t_failures() {
    begin failures
    mk_vol 01 err1 ceph "$P1";   scenario 01 error 2
    mk_vol 02 nohost ceph "$P1"; scenario 02 nohost 2
    mk_vol 03 rej ceph "$P1";    cscenario 03 reject
    mk_vol 04 garb ceph "$P1";   cscenario 04 garbage
    mk_vol 05 nodet ceph "$P1";  scenario 05 nodetect
    mk_vol 06 ex1 ceph "$P1";    cscenario 06 exit1
    echo '{"messages":[{"id":"m1","user_message":"migrate volume: No valid backend was found.","created_at":"2026-12-15T10:00:01"}]}' \
        > "$WORK/state/messages/$(vid 01).json"
    run_tmux "OSOPS_MIGRATE_DETECT_TIMEOUT=3" --volumes "$(for i in 01 02 03 04 05 06; do printf '%s,' "$(vid "$i")"; done)" \
        --auto-pool --interval 1 --no-confirm
    answer "Ketik jumlah volume" 1 6
    local rc
    rc="$(tmux_exit 90)"
    expect_eq "exit 1 (ada FAILED)" "$rc" 1
    expect_match "migration_status error + pesan API" "$(tsv 9 "$(vid 01)")" "migration_status=error.*pesan: migrate volume: No valid backend"
    expect_match "success tapi host tidak berubah = FAILED" "$(tsv 7 "$(vid 02)") $(tsv 9 "$(vid 02)")" "FAILED migration_status=success tetapi host=$P1"
    expect_match "cinder exit 0 + 'failed' = FAILED" "$(tsv 7 "$(vid 03)") $(tsv 9 "$(vid 03)")" "FAILED migrate ditolak: Invalid volume"
    expect_match "output tidak dikenali = FAILED" "$(tsv 7 "$(vid 04)") $(tsv 9 "$(vid 04)")" "FAILED output cinder migrate tidak dikenali"
    expect_match "tidak terdeteksi berjalan = FAILED" "$(tsv 7 "$(vid 05)") $(tsv 9 "$(vid 05)")" "FAILED migrasi tidak terdeteksi berjalan dalam 3 detik"
    expect_match "cinder exit non-zero = FAILED" "$(tsv 7 "$(vid 06)") $(tsv 9 "$(vid 06)")" "FAILED cinder migrate exit 1"
    expect_match "ringkasan: tabel TIDAK dimigrasi" "$(screen_text)" "Volume yang TIDAK dimigrasi \\(6\\)"
    expect_true "messages dengan microversion 3.3" bash -c "! grep -q messages-tanpa-microversion '$WORK/state/errors.log' 2>/dev/null"
}

t_timeout() {
    begin timeout
    mk_vol 01 slow1 ceph "$P1"
    scenario 01 stuck
    run_tmux "" --volumes "$(vid 01)" --auto-pool --interval 1 --timeout 3
    answer "Migrate volume ini" 1 y
    local rc
    rc="$(tmux_exit 60)"
    expect_eq "exit 1 (TIMEOUT)" "$rc" 1
    expect_eq "TSV TIMEOUT" "$(tsv 7 "$(vid 01)")" TIMEOUT
    expect_match "alasan timeout + status terakhir" "$(tsv 9 "$(vid 01)")" "pemantauan dihentikan setelah 3 detik.*migration=migrating"
    expect_match "log: ABORTED + TIMEOUT" "$(log_text)" "result=ABORTED .*msg=\"TIMEOUT: "
    expect_match "masih berjalan + perintah cek" "$(screen_text)" "cek: openstack volume show $(vid 01)"
}

t_interrupt() {
    begin interrupt
    mk_vol 01 run1 ceph "$P1"; scenario 01 stuck
    mk_vol 02 next2 ceph "$P1"
    run_tmux "" --volumes "$(vid 01),$(vid 02)" --auto-pool --interval 1
    answer "Migrate volume ini" 1 y
    wait_for "migration=migrating" || return 0
    keys C-c
    local rc
    rc="$(tmux_exit 30)"
    expect_eq "exit 130" "$rc" 130
    expect_match "volume masih bermigrasi ditampilkan" "$(screen_text)" "$(vid 01) +run1 +MASIH BERJALAN"
    expect_match "perintah cek" "$(screen_text)" "cek: openstack volume show $(vid 01) -c status -c migration_status"
    expect_eq "TSV ABORTED (in-flight)" "$(tsv 7 "$(vid 01)")" ABORTED
    expect_match "alasan: migrasi tetap berjalan" "$(tsv 9 "$(vid 01)")" "migrasi tetap berjalan di Cinder"
    expect_eq "volume berikut tidak diproses" "$(tsv 7 "$(vid 02)")" ABORTED
    expect_match "log IN_FLIGHT" "$(log_text)" "IN_FLIGHT resource=$(vid 01)"
    expect_eq "migrate dipanggil sekali" "$(migrate_calls)" 1

    begin interrupt_during_cmd
    mk_vol 01 slowcmd ceph "$P1"; cscenario 01 slow
    run_tmux "" --volumes "$(vid 01)" --auto-pool --interval 1
    answer "Migrate volume ini" 1 y
    wait_for "🚀 Migrate slowcmd" || return 0
    sleep 1
    keys C-c
    rc="$(tmux_exit 30)"
    expect_eq "exit 130" "$rc" 130
    expect_match "status permintaan tidak diketahui + cek" "$(tsv 9 "$(vid 01)")" "saat perintah migrate berjalan, status permintaan tidak diketahui; cek: openstack volume show"
    expect_match "ikut daftar sudah diminta" "$(screen_text)" "$(vid 01) +slowcmd +MASIH BERJALAN"
    expect_match "log IN_FLIGHT request=unknown" "$(log_text)" "IN_FLIGHT resource=$(vid 01) .*request=unknown"
}

t_dry_run() {
    begin dry_run
    mk_vol 01 d1 ceph "$P1"
    run_direct -- --volumes "$(vid 01)" --auto-pool --dry-run
    expect_eq "exit 0" "$RC" 0
    expect_true "dry-run: migrate tidak pernah dipanggil" no_migrate_called
    expect_true "dry-run: tanpa file laporan" bash -c "! ls '$WORK'/log/volumes/*-results.tsv >/dev/null 2>&1"
    expect_match "dry-run: cinder auth dicek" "$OUT" "cinder  : OK"

    begin dry_run_oscloud
    mk_vol 01 d1 ceph "$P1"
    run_direct OS_AUTH_URL= OS_CLOUD=overcloud -- --volumes "$(vid 01)" --auto-pool --dry-run
    expect_eq "OS_CLOUD saja, dry-run: tetap jalan" "$RC" 0
    expect_match "peringatan clouds.yaml" "$OUT" "cinder tidak membaca clouds.yaml"

    begin oscloud_real
    mk_vol 01 d1 ceph "$P1"
    run_direct OS_AUTH_URL= OS_CLOUD=overcloud -- --volumes "$(vid 01)" --auto-pool
    expect_eq "OS_CLOUD saja, migrasi: exit 1" "$RC" 1
    expect_match "pesan jelas" "$OUT" "RC file hanya berisi OS_CLOUD"
    expect_true "tidak ada migrate" no_migrate_called

    begin cinder_auth_fail
    mk_vol 01 d1 ceph "$P1"
    echo fail > "$WORK/state/scen/cinder_auth"
    run_direct -- --volumes "$(vid 01)" --auto-pool
    expect_eq "cinder auth gagal: exit 1" "$RC" 1
    expect_match "pesan auth" "$OUT" "cinder tidak bisa autentikasi"
}

t_no_confirm() {
    begin no_confirm_mismatch
    mk_vol 01 n1 ceph "$P1"
    mk_vol 02 n2 ceph "$P1"
    mk_vol 03 n3 ceph "$P1"; mk_snap 03
    run_tmux "" --volumes "$(vid 01),$(vid 02),$(vid 03)" --auto-pool --no-confirm --interval 1
    answer "Ketik jumlah volume" 1 3
    local rc
    rc="$(tmux_exit 30)"
    expect_eq "mismatch: exit 0" "$rc" 0
    expect_true "mismatch: migrate tidak dipanggil" no_migrate_called
    expect_eq "mismatch: DECLINED" "$(tsv 7 "$(vid 01)")" DECLINED
    expect_eq "mismatch: snapshot tetap SKIPPED" "$(tsv 7 "$(vid 03)")" SKIPPED

    begin no_confirm_ok
    mk_vol 01 n1 ceph "$P1"
    mk_vol 02 n2 ceph "$P1"
    mk_inuse 04 iu ceph "$P1" active
    run_tmux "" --volumes "$(vid 01),$(vid 02),$(vid 04)" --auto-pool --no-confirm --allow-in-use --interval 1
    answer "Ketik jumlah volume" 1 3
    answer "Sertakan volume in-use" 1 n
    rc="$(tmux_exit 60)"
    expect_eq "ok: exit 0" "$rc" 0
    expect_eq "ok: 2 migrate" "$(migrate_calls)" 2
    expect_eq "in-use ditolak operator: DECLINED" "$(tsv 7 "$(vid 04)")" DECLINED
    expect_eq "n1 SUCCESS" "$(tsv 7 "$(vid 01)")" SUCCESS
    expect_match "log batch-confirm" "$(log_text)" "decision=batch-confirm count=3"
}

t_per_volume() {
    begin per_volume
    mk_vol 01 a1 ceph "$P1"
    mk_vol 02 a2 fast "$P1"
    mk_vol 03 a3 ceph "$P1"
    mk_inuse 04 a4 ceph "$P1" active
    run_tmux "STUB_FZF_1=ceph2 STUB_FZF_2=pool_b STUB_FZF_3=lvm" --volumes "$(vid 01),$(vid 02),$(vid 04),$(vid 03)" --interval 1 \
        --include-uncertain --allow-in-use
    answer "Migrate volume ini" 1 n
    # a2 (fast -> pool_b): ganti pool ke lvm (tidak pasti) lewat c, lalu y
    answer "Migrate volume ini" 2 c
    answer "Migrate volume ini" 3 y
    # a4 in-use: konfirmasi tambahan ditolak
    answer "Migrate volume ini" 4 y
    answer "Lanjutkan migrasi volume in-use" 1 n
    answer "Migrate volume ini" 5 q
    local rc
    rc="$(tmux_exit 60)"
    expect_eq "exit 0" "$rc" 0
    expect_eq "n = DECLINED" "$(tsv 7 "$(vid 01)")" DECLINED
    expect_eq "c: pool diganti" "$(tsv 6 "$(vid 02)")" "$P4"
    expect_eq "c: SUCCESS" "$(tsv 7 "$(vid 02)")" SUCCESS
    expect_match "in-use tidak dikonfirmasi" "$(tsv 7 "$(vid 04)") $(tsv 9 "$(vid 04)")" "DECLINED in-use tidak dikonfirmasi"
    expect_match "q: sisa ABORTED" "$(tsv 7 "$(vid 03)") $(tsv 9 "$(vid 03)")" "ABORTED tidak diproses"
    expect_match "log change-pool" "$(log_text)" "decision=change-pool dst=$P4"
}

t_options() {
    begin options
    mk_vol 01 o1 ceph "$P1"
    run_tmux "" --volumes "$(vid 01)" --auto-pool --interval 1 --force-host-copy --lock-volume
    answer "Migrate volume ini" 1 y
    tmux_exit 60 >/dev/null
    expect_match "opsi diteruskan" "$(grep ' migrate ' "$WORK/state/cinder.log")" "migrate --force-host-copy True --lock-volume True $(vid 01) $P5"
    expect_match "opsi di ringkasan" "$(screen_text)" "force-host-copy=True, lock-volume=True"

    begin options_unsupported
    mk_vol 01 o1 ceph "$P1"
    echo old > "$WORK/state/scen/cinder_help"
    run_direct -- --volumes "$(vid 01)" --auto-pool --lock-volume
    expect_eq "client lama: exit 1" "$RC" 1
    expect_match "client lama: pesan" "$OUT" "tidak mendukung --lock-volume"
}

t_parallel() {
    begin parallel
    mk_vol 01 p1 ceph "$P1"; scenario 01 ok 4
    mk_vol 02 p2 ceph "$P1"; scenario 02 ok 4
    mk_vol 03 p3 ceph "$P1"; scenario 03 ok 2
    run_tmux "" --volumes "$(vid 01),$(vid 02),$(vid 03)" --auto-pool --no-confirm --parallel 2 --interval 1
    answer "Ketik jumlah volume" 1 3
    local rc
    rc="$(tmux_exit 90)"
    expect_eq "exit 0" "$rc" 0
    expect_eq "3 SUCCESS" "$(tsv 7 "$(vid 01)")$(tsv 7 "$(vid 02)")$(tsv 7 "$(vid 03)")" SUCCESSSUCCESSSUCCESS
    expect_eq "maks. 2 bersamaan" "$(cat "$WORK/state/maxactive")" 2
    expect_match "peringatan beban storage" "$(screen_text)" "membebani storage"

    run_direct -- --volumes "$(vid 01)" --auto-pool --parallel 4 --dry-run
    expect_eq "--parallel 4 ditolak" "$RC" 1

    begin parallel_interrupt
    mk_vol 01 p1 ceph "$P1"; scenario 01 stuck
    mk_vol 02 p2 ceph "$P1"; scenario 02 stuck
    mk_vol 03 p3 ceph "$P1"
    mk_vol 04 p4 ceph "$P1"; cscenario 04 slow
    mk_vol 05 p5 ceph "$P1"
    run_tmux "" --volumes "$(vid 01),$(vid 02),$(vid 04),$(vid 05)" --auto-pool --no-confirm --parallel 3 --interval 1
    answer "Ketik jumlah volume" 1 4
    wait_for "migration=migrating" 2 || return 0
    wait_for "Mulai p4" || return 0
    sleep 1
    keys C-c
    rc="$(tmux_exit 30)"
    expect_eq "exit 130" "$rc" 130
    expect_match "p1 masih berjalan + cek" "$(screen_text)" "$(vid 01) +p1 +MASIH BERJALAN"
    expect_match "p2 masih berjalan + cek" "$(screen_text)" "$(vid 02) +p2 +MASIH BERJALAN"
    expect_match "p4 (perintah migrate belum selesai) ikut dilaporkan" "$(screen_text)" "$(vid 04) +p4 +MASIH BERJALAN"
    expect_match "p4: status permintaan tidak diketahui" "$(tsv 9 "$(vid 04)")" "status permintaan tidak diketahui"
    expect_match "p5 tidak diproses" "$(tsv 7 "$(vid 05)") $(tsv 9 "$(vid 05)")" "ABORTED tidak diproses"
    expect_eq "migrate dipanggil 3x" "$(migrate_calls)" 3
    sleep 1
    # [s]: pola tidak mencocokkan command line pgrep/bash -c ini sendiri
    # Proses stub berjalan sebagai "bash <stub>" (shebang); server tmux tes hanya
    # memuat path stub di variabel env
    expect_true "tidak ada stub tersisa" bash -c "! pgrep -f 'bash ${HERE}/[s]tub/' >/dev/null"
    expect_true "tidak ada worker/script tersisa" bash -c "! pgrep -f '^bash ${SCRIPT%.sh}[.]sh' >/dev/null"
}

t_no_tmux_lock() {
    begin no_tmux
    mk_vol 01 x1 ceph "$P1"
    NO_TMUX=1 run_tmux "" --volumes "$(vid 01)" --auto-pool
    answer "Tetap lanjut" 1 n
    local rc
    rc="$(tmux_exit 30)"
    expect_eq "tanpa tmux, jawab n: exit 0" "$rc" 0
    expect_true "tidak ada migrate" no_migrate_called

    begin lock
    mk_vol 01 x1 ceph "$P1"
    mkdir -p "$WORK/log/volumes"
    : > "$WORK/log/volumes/migrate-volume.lock"
    exec 8>>"$WORK/log/volumes/migrate-volume.lock"
    flock -n 8
    run_tmux "" --volumes "$(vid 01)" --auto-pool
    rc="$(tmux_exit 30)"
    exec 8>&-
    expect_eq "lock dipegang: exit 1" "$rc" 1
    expect_match "pesan lock" "$(screen_text)" "Migrate volume lain sedang berjalan"
}

t_secrets() {
    begin secrets
    mk_vol 01 s1 ceph "$P1"
    run_tmux "OS_PASSWORD=FakeMvPw-9" --volumes "$(vid 01)" --auto-pool --interval 1
    answer "Migrate volume ini" 1 y
    tmux_exit 60 >/dev/null
    expect_true "password tidak ada di log" bash -c "! grep -rq FakeMvPw-9 '$WORK/log'"
    expect_true "token tidak ada di log" bash -c "! grep -rq gAAAAAstub '$WORK/log'"
}

# ============================================================
# Main
# ============================================================

for t in t_list_pools t_pools_fallback t_input_paste t_input_file t_precheck t_inuse t_pool_arg \
         t_capacity t_picker t_success t_failures t_timeout t_interrupt t_dry_run t_no_confirm \
         t_per_volume t_options t_parallel t_no_tmux_lock t_secrets; do
    want "$t" && "$t"
done

echo
echo "========================================"
echo "Lulus: $PASS  Gagal: $FAIL"
if (( FAIL > 0 )); then
    printf '  - %s\n' "${FAILED_TESTS[@]}"
    exit 1
fi
