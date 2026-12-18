#!/usr/bin/env bash
# =============================================================================
#  Mock-Harness fuer den SecondBrain-Installer
#  Testet den Outer-Installer gegen gemockte Proxmox-Befehle (pct, pvesm,
#  pveam, pvesh, qm, whiptail, curl, ip) - ohne echten Proxmox-Host.
#
#  Aufruf:  bash harness/run.sh
#           HARNESS_KEEP=1 bash harness/run.sh    (Sandbox behalten)
# =============================================================================
set -uo pipefail

REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
OUTER="$REPO/install-obsidian-llm-wiki.sh"
INNER_SRC="$REPO/setup-inner.sh"

if [[ $EUID -ne 0 ]]; then
  exec unshare -rm bash "$0" "$@"
fi

PASS=0
FAIL=0
FAILED_MSGS=""
CASE=""
MKROOT="${MKROOT:-$(mktemp -d /tmp/secondbrain-harness.XXXXXX)}"
BIN="$MKROOT/bin"
SB="$MKROOT/sb"
STATE="$MKROOT/state"
LOG="$MKROOT/last.log"
OUT=""
RC=0
CASE_ENV=()
CASE_ARGS=()
CASE_NO_INNER=0
CASE_VIA_STDIN=0

cleanup() {
  if [[ "${HARNESS_KEEP:-0}" == "1" ]]; then
    echo "HARNESS_KEEP=1 - Sandbox behalten: $MKROOT"
  else
    rm -rf "$MKROOT"
  fi
}
trap cleanup EXIT

mkdir -p "$BIN" "$SB/root" "$SB/tmp" "$STATE/logs"

#--- Reale Tools in die Mock-PATH verlinken (env -i umgeht Profil-Aliase) ----
link_real() {
  local tool="$1" real
  real="$(env -i bash -c "PATH=/usr/bin:/bin command -v '$tool'" 2>/dev/null || true)"
  if [[ -n "$real" && "$real" != "$tool" && -f "$real" ]]; then
    ln -sf "$real" "$BIN/$tool"
  fi
}
REAL_TOOLS=(bash cat grep sed awk head tail sort tr cut wc cp mv rm mkdir rmdir mktemp
  chmod readlink dirname basename tee seq date touch env id stat ls uname printf)
for t in "${REAL_TOOLS[@]}"; do
  link_real "$t"
done

#--- Mocks -------------------------------------------------------------------
write_mock() { # $1 = Name, stdin = Inhalt
  local name="$1"
  rm -f "$BIN/$name"
  cat > "$BIN/$name"
  chmod +x "$BIN/$name"
}

write_mock sleep <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

write_mock pveversion <<'MOCK'
#!/usr/bin/env bash
echo "pve-manager/8.4.1/abcdef12 (running kernel: 6.8.12-pve)"
MOCK

write_mock dpkg <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == "--print-architecture" ]]; then
  echo "${MOCK_ARCH:-amd64}"
  exit 0
fi
exit 0
MOCK

write_mock pvesh <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
if [[ "$*" == *"nextid"* ]]; then
  printf '%s\n' "${MOCK_NEXTID:-150}"
  exit 0
fi
exit 0
MOCK

write_mock ip <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
if [[ "$*" == *"link show dev"* ]]; then
  dev="${@: -1}"
  if [[ -f "$ST/bridges.txt" ]]; then
    grep -qxF -- "$dev" "$ST/bridges.txt"
    exit $?
  fi
  [[ "$dev" == "vmbr0" ]] && exit 0 || exit 1
fi
exit 0
MOCK

write_mock timedatectl <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
printf 'timedatectl %s\n' "$*" >> "$ST/timedatectl-calls.txt"
case "${1:-}" in
  show) echo "${MOCK_HOST_TZ:-Europe/Berlin}" ;;
  *) printf '               Time zone: %s\n' "${MOCK_HOST_TZ:-Europe/Berlin}" ;;
esac
MOCK

write_mock pvesm <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
args="$*"
case "$args" in
  *"-content rootdir"*)
    if [[ -f "$ST/pvesm-rootdir.txt" ]]; then
      cat "$ST/pvesm-rootdir.txt"
    else
      cat <<'EOF'
Name             Type     Status           Total            Used       Available        %
local             dir     active        98497780        46610528        51887252   47.32%
local-lvm     lvmthin     active       794820608               0       794820608    0.00%
EOF
    fi
    ;;
  *"-content vztmpl"*)
    cat <<'EOF'
Name             Type     Status           Total            Used       Available        %
local             dir     active        98497780        46610528        51887252   47.32%
EOF
    ;;
  status)
    if [[ -f "$ST/pvesm-status.txt" ]]; then
      cat "$ST/pvesm-status.txt"
    else
      cat <<'EOF'
Name                    Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local                    dir     active        71126168        43556288        23911128   61.24%
local-lvm            lvmthin     active       165195776       138731412        26464363   83.98%
EOF
    fi
    ;;
  *)
    exit 0
    ;;
esac
MOCK

write_mock pveam <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
cmd="${1:-}"
shift || true
case "$cmd" in
  available)
    if [[ -f "$ST/pveam-available.txt" ]]; then
      cat "$ST/pveam-available.txt"
    else
      cat <<'EOF'
system  debian-12-standard_12.7-1_amd64.tar.zst
system  debian-12-standard_12.9-1_amd64.tar.zst
system  debian-13-standard_13.1-1_amd64.tar.zst
EOF
    fi
    ;;
  list)
    store="${1:-local}"
    if [[ -f "$ST/pveam-list-${store}.txt" ]]; then
      cat "$ST/pveam-list-${store}.txt"
    fi
    ;;
  download)
    store="${1:-local}"
    name="${2:-}"
    printf '%s %s\n' "$store" "$name" >> "$ST/pveam-download.txt"
    if [[ "${MOCK_FAIL_TEMPLATE:-0}" == "1" ]]; then
      echo "mock: pveam download fehlgeschlagen" >&2
      exit 1
    fi
    printf '%s:vztmpl/%s\n' "$store" "$name" >> "$ST/pveam-list-${store}.txt"
    ;;
  update)
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
MOCK

write_mock qm <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
cmd="${1:-}"
id="${2:-}"
case "$cmd" in
  status)
    if [[ -f "$ST/qm-list.txt" ]] && awk -v id="$id" '$1==id {f=1} END{exit !f}' "$ST/qm-list.txt"; then
      echo "status: stopped"
      exit 0
    fi
    echo "Configuration file 'nodes/pve/qemu-server/${id}.conf' does not exist" >&2
    exit 2
    ;;
  *)
    exit 0
    ;;
esac
MOCK

write_mock pct <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
cmd="${1:-}"
shift || true
printf 'pct %s %s\n' "$cmd" "$*" >> "$ST/pct-calls.txt"

list_row() {
  awk -v id="$1" '$1==id {print; exit}' "$ST/pct-list.txt" 2>/dev/null || true
}

case "$cmd" in
  status)
    id="${1:-}"
    row="$(list_row "$id")"
    if [[ -z "$row" ]]; then
      echo "Configuration file 'nodes/pve/lxc/${id}.conf' does not exist" >&2
      exit 2
    fi
    st="$(printf '%s' "$row" | awk '{print $2}')"
    printf 'status: %s\n' "${st:-running}"
    ;;
  config)
    id="${1:-}"
    row="$(list_row "$id")"
    if [[ -z "$row" ]]; then
      echo "Configuration file 'nodes/pve/lxc/${id}.conf' does not exist" >&2
      exit 2
    fi
    name="$(printf '%s' "$row" | awk '{print $3}')"
    [[ -n "$name" ]] || name="ct${id}"
    printf 'hostname: %s\n' "$name"
    printf 'rootfs: local-lvm:vm-%s-disk-0,size=16G\n' "$id"
    if [[ -f "$ST/pct-desc-${id}.txt" ]]; then
      printf 'description: %s\n' "$(cat "$ST/pct-desc-${id}.txt")"
    fi
    if [[ -f "$ST/pct-net-${id}.txt" ]]; then
      cat "$ST/pct-net-${id}.txt"
    else
      printf 'net0: name=eth0,bridge=vmbr0,ip=dhcp\n'
    fi
    ;;
  create)
    printf '%s\n' "$*" >> "$ST/pct-create-args.txt"
    id="${1:-}"
    if [[ "${MOCK_FAIL_CREATE:-0}" == "1" ]]; then
      if [[ "${MOCK_CREATE_PARTIAL:-0}" == "1" ]]; then
        printf '%s stopped  partial\n' "$id" >> "$ST/pct-list.txt"
      fi
      echo "mock: pct create fehlgeschlagen (simuliert)" >&2
      exit 255
    fi
    hostname="ct"
    net0=""
    desc=""
    args=("$@")
    i=1
    while (( i < ${#args[@]} )); do
      case "${args[$i]}" in
        --hostname)    hostname="${args[$((i+1))]:-ct}"; i=$((i+2)) ;;
        --net0)        net0="${args[$((i+1))]:-}"; i=$((i+2)) ;;
        --description) desc="${args[$((i+1))]:-}"; i=$((i+2)) ;;
        *)             i=$((i+1)) ;;
      esac
    done
    printf '%s running %s\n' "$id" "$hostname" >> "$ST/pct-list.txt"
    printf 'net0: %s\n' "$net0" > "$ST/pct-net-${id}.txt"
    if [[ -n "$desc" ]]; then
      printf '%s' "$desc" > "$ST/pct-desc-${id}.txt"
    fi
    ;;
  push)
    printf '%s\n' "$*" >> "$ST/pct-push.txt"
    if [[ "${MOCK_FAIL_PUSH:-0}" == "1" ]]; then
      echo "mock: pct push fehlgeschlagen" >&2
      exit 1
    fi
    src="${2:-}"
    dest="${3:-}"
    case "$dest" in
      /root/setup.env)               cp "$src" "$ST/pushed-setup.env" 2>/dev/null || true ;;
      /root/inner-setup.sh)          cp "$src" "$ST/pushed-inner.sh"  2>/dev/null || true ;;
      /usr/local/bin/secondbrain-ctl) cp "$src" "$ST/pushed-ctl.sh"   2>/dev/null || true ;;
    esac
    ;;
  exec)
    id="${1:-}"
    shift || true
    if [[ "${1:-}" == "--" ]]; then shift; fi
    cmdline="$*"
    printf '%s %s\n' "$id" "$cmdline" >> "$ST/pct-exec.txt"
    case "$cmdline" in
      *"hostname -I"*)
        if [[ "${MOCK_NO_IP:-0}" != "1" ]]; then
          echo "${MOCK_CT_IP:-10.0.0.150}"
        fi
        ;;
      *"cat /root/setup.env"*)
        cat "$ST/ct-setup-env.txt" 2>/dev/null || true
        ;;
      *"cat /root/DEVICE-SETUP.md"*)
        printf '# SecondBrain - Geraete-Einrichtung\n\n(Mock DEVICE-SETUP)\n'
        ;;
      *"systemctl status"*|*"journalctl"*)
        echo "mock: active (running)"
        ;;
      *"secondbrain-ctl "*)
        if [[ "${MOCK_NO_CTL_HELPER:-0}" == "1" ]]; then
          echo "lxc-attach: mock: Failed to exec /usr/local/bin/secondbrain-ctl" >&2
          exit 127
        fi
        if [[ -f "$ST/secondbrain-ctl.out" ]]; then
          cat "$ST/secondbrain-ctl.out"
        else
          printf 'SecondBrain Status (mock)\n'
        fi
        exit "$(cat "$ST/secondbrain-ctl.rc" 2>/dev/null || echo 0)"
        ;;
      *"inner-setup.sh"*)
        if [[ "${MOCK_FAIL_INNER:-0}" == "1" ]]; then
          echo ">>> FEHLER: simuliertes Setup-Problem"
          exit 1
        fi
        echo ">>> [1/9] Mock-Setup"
        ;;
      *)
        exit 0
        ;;
    esac
    ;;
  start)
    id="${1:-}"
    printf '%s\n' "$id" >> "$ST/pct-start.txt"
    if [[ -f "$ST/pct-list.txt" ]]; then
      awk -v id="$id" '$1==id {$2="running"} {print}' "$ST/pct-list.txt" > "$ST/.pcttmp"
      mv "$ST/.pcttmp" "$ST/pct-list.txt"
    fi
    ;;
  list)
    printf 'VMID       Status     Lock         Name\n'
    cat "$ST/pct-list.txt" 2>/dev/null || true
    ;;
  destroy)
    printf '%s %s\n' "${1:-}" "$*" >> "$ST/pct-destroy.txt"
    id="${1:-}"
    if [[ -f "$ST/pct-list.txt" ]]; then
      awk -v id="$id" '$1!=id' "$ST/pct-list.txt" > "$ST/.pcttmp"
      mv "$ST/.pcttmp" "$ST/pct-list.txt"
    fi
    ;;
  *)
    exit 0
    ;;
esac
MOCK

write_mock curl <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
printf 'curl %s\n' "$*" >> "$ST/curl-calls.txt"
out=""
wfmt=""
args=("$@")
i=0
while (( i < ${#args[@]} )); do
  case "${args[$i]}" in
    -o|--output)
      out="${args[$((i+1))]:-}"
      i=$((i+2))
      ;;
    -w|--write-out)
      wfmt="${args[$((i+1))]:-}"
      i=$((i+2))
      ;;
    --max-time|-H|--data-binary|-d|-u|--user)
      i=$((i+2))
      ;;
    *)
      i=$((i+1))
      ;;
  esac
done
if [[ -n "$wfmt" ]]; then
  printf '%s' "${MOCK_WEB_CODE:-401}"
  exit 0
fi
if [[ -n "$out" && "$out" != "/dev/null" ]]; then
  if [[ "$*" == *"install-obsidian-llm-wiki.sh"* && -n "${MOCK_INSTALLER_FETCH_FILE:-}" ]]; then
    cp "$MOCK_INSTALLER_FETCH_FILE" "$out"
  elif [[ "$*" == *"setup-inner.sh"* && -n "${MOCK_INNER_FETCH_FILE:-}" ]]; then
    cp "$MOCK_INNER_FETCH_FILE" "$out"
  elif [[ "$*" == *"secondbrain-ctl.sh"* && -n "${MOCK_CTL_FETCH_FILE:-}" ]]; then
    cp "$MOCK_CTL_FETCH_FILE" "$out"
  elif [[ "$*" == *"secondbrain-cli.sh"* && -n "${MOCK_CLI_FETCH_FILE:-}" ]]; then
    cp "$MOCK_CLI_FETCH_FILE" "$out"
  else
    : > "$out"
  fi
fi
exit "${MOCK_CURL_RC:-0}"
MOCK

write_mock vzdump <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
printf 'vzdump %s\n' "$*" >> "$ST/vzdump-calls.txt"
if [[ "${MOCK_VZDUMP_FAIL:-0}" == "1" ]]; then
  echo "mock: vzdump fehlgeschlagen" >&2
  exit 1
fi
echo "mock: vzdump ok"
exit 0
MOCK

write_mock whiptail <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
printf '%s\n' "$*" >> "$ST/whiptail-calls.txt"
mode=""
text=""
args=("$@")
i=0
while (( i < ${#args[@]} )); do
  a="${args[$i]}"
  case "$a" in
    --backtitle|--title|--default-item|--ok-button|--cancel-button|--yes-button|--no-button|--separator)
      i=$((i+2))
      ;;
    --inputbox|--passwordbox|--msgbox|--yesno|--menu)
      mode="${a#--}"
      i=$((i+1))
      ;;
    *)
      if [[ -z "$text" ]]; then text="$a"; fi
      i=$((i+1))
      ;;
  esac
done
ansfile="$ST/whiptail-answers.txt"
pop_answer() {
  if [[ ! -s "$ansfile" ]]; then
    printf ''
    return 0
  fi
  local a
  a="$(sed -n '1p' "$ansfile")"
  sed -i '1d' "$ansfile"
  printf '%s' "$a"
}
case "$mode" in
  msgbox)
    printf '%s\n' "$text" >> "$ST/whiptail-msg.txt"
    exit 0
    ;;
  yesno)
    a="$(pop_answer)"
    if [[ "${a:-no}" == "yes" ]]; then exit 0; else exit 1; fi
    ;;
  inputbox|passwordbox)
    a="$(pop_answer)"
    if [[ "$a" == "__CANCEL__" ]]; then exit 1; fi
    # whiptail gibt das Ergebnis auf stderr aus (--output-fd Default stderr)
    printf '%s' "$a" >&2
    exit 0
    ;;
  menu)
    a="$(pop_answer)"
    if [[ "$a" == "__CANCEL__" ]]; then exit 1; fi
    printf '%s' "$a" >&2
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
MOCK

#--- Zustand / Helfer --------------------------------------------------------
reset_state() {
  rm -rf "$STATE" "$SB"
  mkdir -p "$STATE/logs" "$SB/root" "$SB/tmp"
  : > "$STATE/pct-list.txt"
  : > "$STATE/qm-list.txt"
  : > "$STATE/pveam-list-local.txt"
  : > "$STATE/whiptail-calls.txt"
  : > "$STATE/timedatectl-calls.txt"
  rm -f "$STATE/secondbrain-ctl.out" "$STATE/secondbrain-ctl.rc" "$STATE"/pct-desc-*.txt
  rm -f "$STATE/vzdump-calls.txt" "$STATE/pvesm-status.txt" "$STATE/pushed-ctl.sh"
  CLI_ENV=()
  CLI_LXC_DIR=""
  CLI_JOBS_CFG=""
  echo vmbr0 > "$STATE/bridges.txt"
  cat > "$STATE/pvesm-rootdir.txt" <<'EOF'
Name             Type     Status           Total            Used       Available        %
local             dir     active        98497780        46610528        51887252   47.32%
local-lvm     lvmthin     active       794820608               0       794820608    0.00%
EOF
  cat > "$STATE/pveam-available.txt" <<'EOF'
system  debian-12-standard_12.7-1_amd64.tar.zst
system  debian-12-standard_12.9-1_amd64.tar.zst
system  debian-12-standard_12.9-1_arm64.tar.zst
system  debian-13-standard_13.1-1_amd64.tar.zst
EOF
  CASE_ENV=()
  CASE_ARGS=()
  CASE_NO_INNER=0
  CASE_VIA_STDIN=0
}

run_outer() {
  local extra_args=() script_src
  if [[ "$CASE_NO_INNER" != "1" ]]; then
    extra_args=(--inner-file "$INNER_SRC")
  fi
  if [[ "$CASE_VIA_STDIN" == "1" ]]; then
    # Simuliert den One-Liner: bash -c "$(wget ...)" (ohne BASH_SOURCE)
    script_src="$(cat "$OUTER")"
    OUT="$(env -i PATH="$BIN" HOME="$SB/root" TMPDIR="$SB/tmp" \
      SECONDBRAIN_LOG_DIR="$STATE/logs" SECONDBRAIN_HOST_BIN_DIR="$SB/hostbin" MOCK_STATE="$STATE" MOCK_SB="$SB" \
      ${CASE_ENV[@]+"${CASE_ENV[@]}"} \
      bash -c "$script_src" secondbrain ${CASE_ARGS[@]+"${CASE_ARGS[@]}"} ${extra_args[@]+"${extra_args[@]}"} 2>&1)"
  else
    OUT="$(env -i PATH="$BIN" HOME="$SB/root" TMPDIR="$SB/tmp" \
      SECONDBRAIN_LOG_DIR="$STATE/logs" SECONDBRAIN_HOST_BIN_DIR="$SB/hostbin" MOCK_STATE="$STATE" MOCK_SB="$SB" \
      ${CASE_ENV[@]+"${CASE_ENV[@]}"} \
      bash "$OUTER" ${CASE_ARGS[@]+"${CASE_ARGS[@]}"} ${extra_args[@]+"${extra_args[@]}"} 2>&1)"
  fi
  RC=$?
  printf '%s\n' "$OUT" > "$LOG"
}

run_outer_interactive() {
  local cmd env_prefix
  env_prefix="env -i PATH='$BIN' HOME='$SB/root' TMPDIR='$SB/tmp' TERM='xterm' SECONDBRAIN_LOG_DIR='$STATE/logs' SECONDBRAIN_HOST_BIN_DIR='$SB/hostbin' MOCK_STATE='$STATE' MOCK_SB='$SB'"
  if [[ ${#CASE_ENV[@]} -gt 0 ]]; then
    env_prefix+=" ${CASE_ENV[*]}"
  fi
  cmd="$env_prefix bash '$OUTER' ${CASE_ARGS[*]:-}"
  OUT="$(script -q -e -c "$cmd" /dev/null 2>&1 | tr -d '\r')"
  RC=${PIPESTATUS[0]}
  printf '%s\n' "$OUT" > "$LOG"
}

begin() {
  CASE="$1"
  echo
  echo "== $CASE"
}

pass() { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
fail() {
  FAIL=$((FAIL+1))
  FAILED_MSGS+="  FAIL [$CASE] $1"$'\n'
  printf '  FAIL %s\n' "$1"
}

assert_rc() {
  if [[ "$RC" -eq "$1" ]]; then pass "$2"; else fail "$2 (rc=$RC, erwartet $1)"; fi
}
assert_rc_nonzero() {
  if [[ "$RC" -ne 0 ]]; then pass "$1"; else fail "$1 (rc=0)"; fi
}
assert_out_has() {
  if printf '%s' "$OUT" | grep -qF -- "$1"; then pass "$2"; else fail "$2 (Ausgabe ohne: $1)"; fi
}
assert_out_lacks() {
  if printf '%s' "$OUT" | grep -qF -- "$1"; then fail "$2 (Ausgabe enthaelt: $1)"; else pass "$2"; fi
}
assert_file_has() {
  if [[ -f "$1" ]] && grep -qF -- "$2" "$1"; then pass "$3"; else fail "$3 (Datei $1 ohne: $2)"; fi
}
assert_file_lacks() {
  if [[ -f "$1" ]] && grep -qF -- "$2" "$1"; then fail "$3 (Datei $1 enthaelt: $2)"; else pass "$3"; fi
}
assert_file_exists() {
  if [[ -f "$1" ]]; then pass "$2"; else fail "$2 (Datei fehlt: $1)"; fi
}
assert_no_file() {
  if [[ ! -e "$1" ]]; then pass "$2"; else fail "$2 (Datei existiert: $1)"; fi
}
assert_file_empty() {
  if [[ ! -s "$1" ]]; then pass "$2"; else fail "$2 (Datei nicht leer: $1)"; fi
}

expect_fail() { # desc pattern env...
  local desc="$1" pattern="$2"
  shift 2
  reset_state
  CASE_ENV=("$@")
  CASE_ARGS=(--non-interactive)
  begin "Validierung: $desc"
  run_outer
  if [[ "$RC" -ne 0 ]] && printf '%s' "$OUT" | grep -qF -- "$pattern"; then
    pass "abgelehnt (rc=$RC, Meldung passt)"
  else
    fail "erwartet rc!=0 + Meldung '$pattern' (rc=$RC)"
  fi
}

# =============================================================================
# Tests
# =============================================================================

begin "Statik: Syntax + kein Base64-Altblock"
if bash -n "$OUTER" && bash -n "$INNER_SRC" && bash -n "$REPO/secondbrain-cli.sh" && bash -n "$REPO/secondbrain-ctl.sh"; then pass "bash -n fuer alle Scripts"; else fail "bash -n"; fi
if grep -q "INNER_SETUP_START" "$OUTER"; then fail "Base64-Altblock noch im Installer"; else pass "kein Base64-Altblock im Installer"; fi
if grep -q "syncthing generate" "$INNER_SRC"; then pass "inner nutzt syncthing generate"; else fail "inner generate fehlt"; fi

begin "CLI: --version / --help / unbekannte Option"
reset_state
CASE_ARGS=(--version)
run_outer
assert_rc 0 "Version rc=0"
assert_out_has "Installer v3.2.0" "Version ausgegeben"
reset_state
CASE_ARGS=(--help)
run_outer
assert_rc 0 "Hilfe rc=0"
assert_out_has "--update" "Hilfe nennt --update"
assert_out_has "--non-interactive" "Hilfe nennt --non-interactive"
assert_out_has "CT_STORAGE" "Hilfe nennt CT_STORAGE"
assert_out_has "CT_TIMEZONE" "Hilfe nennt CT_TIMEZONE"
assert_out_has "secondbrain status" "Hilfe nennt Host-CLI"
assert_out_has "CT_TEMPLATE" "Hilfe nennt CT_TEMPLATE"
assert_out_has "device" "Hilfe nennt device-Befehle"
reset_state
CASE_ARGS=(--bogus)
run_outer
assert_rc 2 "Unbekannte Option rc=2"
assert_out_has "Unbekannte Option" "Fehlermeldung bei unbekannter Option"

begin "Non-interaktiv: statische IP, kompletter Create-Pfad"
reset_state
CASE_ENV=(CT_ID=150 CT_HOSTNAME=testbrain CT_BRIDGE=vmbr0 CT_IP=192.168.1.50/24
  CT_GW=192.168.1.1 CT_NS=1.1.1.1 CT_STORAGE=local-lvm CT_DISK=16G CT_RAM=2048
  CT_CORES=2 SYNC_USER=admin SYNC_PASS=supersecret)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create erfolgreich"
assert_out_has "Fertig! Container 150 (testbrain)" "Abschlussmeldung"
assert_out_has "http://10.0.0.150:8384" "Web-UI-URL"
assert_out_has "User: admin" "Web-UI-User"
assert_out_has "Web-UI erreichbar (HTTP 401)" "HTTP-Verifikation"
assert_file_lacks "$STATE/pct-create-args.txt" "create 150" "pct create: kein doppeltes 'create'"
assert_file_has "$STATE/pct-create-args.txt" "--onboot 1" "pct create: onboot=1"
assert_file_has "$STATE/pct-create-args.txt" "--features nesting=1,keyctl=1" "pct create: features"
assert_file_has "$STATE/pct-create-args.txt" "--unprivileged 1" "pct create: unprivileged"
assert_file_has "$STATE/pct-create-args.txt" "--rootfs local-lvm:16" "pct create: rootfs ohne G-Einheit"
assert_file_has "$STATE/pct-create-args.txt" "--memory 2048" "pct create: RAM"
assert_file_has "$STATE/pct-create-args.txt" "--cores 2" "pct create: Cores"
assert_file_has "$STATE/pct-create-args.txt" "--net0 name=eth0,bridge=vmbr0,ip=192.168.1.50/24,gw=192.168.1.1" "pct create: net0 statisch"
assert_file_has "$STATE/pct-create-args.txt" "--nameserver 1.1.1.1" "pct create: Nameserver"
assert_file_has "$STATE/pct-create-args.txt" "--start 1" "pct create: start=1"
assert_file_has "$STATE/pct-create-args.txt" "--hostname testbrain" "pct create: Hostname"
assert_file_has "$STATE/pct-create-args.txt" "local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst" "Template gewaehlt (Debian 13, neueste, amd64)"
assert_file_lacks "$STATE/pct-create-args.txt" "--ssh-public-keys" "kein SSH-Key uebergeben"
assert_file_has "$STATE/pveam-download.txt" "debian-13-standard_13.1-1_amd64.tar.zst" "Template heruntergeladen"
assert_file_has "$STATE/pct-push.txt" "/root/inner-setup.sh" "inner-setup.sh gepusht"
assert_file_has "$STATE/pct-push.txt" "/root/setup.env" "setup.env gepusht"
assert_file_has "$STATE/pushed-setup.env" "SYNC_GUI_PASS=supersecret" "Passwort in setup.env"
assert_file_has "$STATE/pct-exec.txt" "INNER_UPDATE=0" "inner mit INNER_UPDATE=0"
assert_file_has "$STATE/pct-exec.txt" "INNER_CTID=150" "inner mit INNER_CTID=150"
assert_file_has "$STATE/pct-exec.txt" "INNER_TIMEZONE=Europe/Berlin" "inner mit INNER_TIMEZONE=Europe/Berlin"
assert_file_has "$STATE/pct-exec.txt" "INNER_VERSION=3.2.0" "inner mit INNER_VERSION=3.2.0"
assert_file_has "$STATE/pct-push.txt" "/usr/local/bin/secondbrain-ctl" "secondbrain-ctl gepusht"
assert_file_exists "$STATE/pushed-ctl.sh" "secondbrain-ctl Inhalt uebertragen"
assert_file_has "$STATE/pushed-ctl.sh" "SecondBrain Container-Helfer" "gepushte ctl ist neu"
assert_out_has "Zeitzone: Europe/Berlin" "Zeitzone in Ausgabe"
assert_file_exists "$SB/hostbin/secondbrain" "Host-CLI installiert"
assert_file_has "$SB/hostbin/secondbrain" "SecondBrain Host-CLI" "Host-CLI Inhalt"
assert_file_has "$SB/hostbin/secondbrain" "CLI_VERSION=\"2.0.1\"" "Host-CLI Version 2.0.1"
if [[ -x "$SB/hostbin/secondbrain" ]]; then pass "Host-CLI ausfuehrbar"; else fail "Host-CLI nicht ausfuehrbar"; fi
assert_out_has "Host-CLI installiert: secondbrain status|doctor [VMID]" "Host-CLI-Meldung"
assert_file_has "$STATE/pct-exec.txt" "bash /root/inner-setup.sh" "inner ausgefuehrt"
assert_file_has "$STATE/pct-exec.txt" "cat /root/DEVICE-SETUP.md" "DEVICE-SETUP angezeigt"
assert_file_exists "$STATE/logs/secondbrain-setup-150.log" "Setup-Log auf Host"
assert_no_file "$STATE/pct-destroy.txt" "kein pct destroy"
assert_file_empty "$STATE/whiptail-calls.txt" "keine whiptail-Dialoge im non-interactive Modus"

begin "Non-interaktiv: DHCP, SSH-Key, generiertes Passwort"
reset_state
printf 'ssh-ed25519 AAAAC3Nza test@host\n' > "$SB/id.pub"
CASE_ENV=(CT_ID=151 CT_IP=dhcp CT_SSH_KEY="$SB/id.pub")
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create erfolgreich"
assert_file_has "$STATE/pct-create-args.txt" "--net0 name=eth0,bridge=vmbr0,ip=dhcp" "net0 DHCP"
assert_file_lacks "$STATE/pct-create-args.txt" "--nameserver" "kein Nameserver bei DHCP"
assert_file_has "$STATE/pct-create-args.txt" "--ssh-public-keys $SB/id.pub" "SSH-Key uebergeben"
assert_out_has "generiert" "Passwort generiert gemeldet"
if [[ -f "$STATE/pushed-setup.env" ]]; then
  PW="$(sed -n 's/^SYNC_GUI_PASS=//p' "$STATE/pushed-setup.env" | head -n1)"
  if [[ ${#PW} -eq 16 ]]; then pass "generiertes Passwort hat 16 Zeichen"; else fail "Passwortlaenge ${#PW} != 16"; fi
else
  fail "setup.env fehlt"
fi

begin "Storage-Auto: Thin-Pool vor dir/local"
reset_state
cat > "$STATE/pvesm-rootdir.txt" <<'EOF'
Name             Type     Status           Total            Used       Available        %
local             dir     active        98497780        46610528        51887252   47.32%
local-lvm     lvmthin     active       794820608               0       794820608    0.00%
tank          zfspool     active       500000000               0       500000000    0.00%
daten             dir     active       500000000               0       500000000    0.00%
EOF
CASE_ENV=(CT_ID=152 CT_IP=dhcp SYNC_PASS=x)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create erfolgreich"
assert_file_has "$STATE/pct-create-args.txt" "--rootfs local-lvm:16" "lvmthin bevorzugt"
assert_file_has "$STATE/pct-create-args.txt" "--storage local-lvm" "Storage local-lvm"

begin "Storage-Auto: dir (nicht local) vor local"
reset_state
cat > "$STATE/pvesm-rootdir.txt" <<'EOF'
Name             Type     Status           Total            Used       Available        %
local             dir     active        98497780        46610528        51887252   47.32%
daten             dir     active       500000000               0       500000000    0.00%
EOF
CASE_ENV=(CT_ID=152 CT_IP=dhcp SYNC_PASS=x)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create erfolgreich"
assert_file_has "$STATE/pct-create-args.txt" "--rootfs daten:16" "daten (dir) vor local bevorzugt"

begin "Template: nur Debian 13 + Custom Disk"
reset_state
cat > "$STATE/pveam-available.txt" <<'EOF'
system  debian-13-standard_13.1-1_amd64.tar.zst
system  debian-13-standard_13.1-1_arm64.tar.zst
EOF
CASE_ENV=(CT_ID=153 CT_IP=dhcp SYNC_PASS=x CT_DISK=8G)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create erfolgreich"
assert_file_has "$STATE/pct-create-args.txt" "local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst" "Debian 13 gewaehlt"
assert_file_has "$STATE/pct-create-args.txt" "--rootfs local-lvm:8" "Disk 8G -> 8"

begin "Template: nur Debian 12 verfuegbar -> Fallback 12"
reset_state
cat > "$STATE/pveam-available.txt" <<'EOF'
system  debian-12-standard_12.7-1_amd64.tar.zst
system  debian-12-standard_12.9-1_amd64.tar.zst
EOF
CASE_ENV=(CT_ID=153 CT_IP=dhcp SYNC_PASS=x)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create mit Debian 12 erfolgreich"
assert_file_has "$STATE/pct-create-args.txt" "local:vztmpl/debian-12-standard_12.9-1_amd64.tar.zst" "Debian-12-Fallback"

begin "Template: CT_TEMPLATE=debian-12 erzwingt Debian 12"
reset_state
CASE_ENV=(CT_ID=153 CT_IP=dhcp SYNC_PASS=x CT_TEMPLATE=debian-12)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create mit CT_TEMPLATE=debian-12"
assert_file_has "$STATE/pct-create-args.txt" "local:vztmpl/debian-12-standard_12.9-1_amd64.tar.zst" "Debian 12 trotz 13-Verfuegbarkeit"

begin "Template: CT_TEMPLATE=debian-12 ohne 12-Template -> Fehler"
reset_state
cat > "$STATE/pveam-available.txt" <<'EOF'
system  debian-13-standard_13.1-1_amd64.tar.zst
EOF
CASE_ENV=(CT_ID=153 CT_IP=dhcp SYNC_PASS=x CT_TEMPLATE=debian-12)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc_nonzero "Fehler bei fehlendem Wunsch-Template"
assert_out_has "Kein passendes Debian-Template gefunden" "klare Meldung"

expect_fail "CT_TEMPLATE ungueltig" "Ungueltiges CT_TEMPLATE" CT_ID=150 CT_IP=dhcp SYNC_PASS=x CT_TEMPLATE=ubuntu

begin "Template: vorhandenes Template wird nicht erneut geladen"
reset_state
printf 'local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst\n' > "$STATE/pveam-list-local.txt"
CASE_ENV=(CT_ID=154 CT_IP=dhcp SYNC_PASS=x)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create erfolgreich"
assert_no_file "$STATE/pveam-download.txt" "kein erneuter Download"

# --- Zeitzone / Speicherwarnung / Host-CLI ---
begin "Zeitzone: CT_TIMEZONE ueberschreibt Host-Zeitzone"
reset_state
CASE_ENV=(CT_ID=160 CT_IP=dhcp SYNC_PASS=x CT_TIMEZONE=America/New_York)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create mit CT_TIMEZONE erfolgreich"
assert_file_has "$STATE/pct-exec.txt" "INNER_TIMEZONE=America/New_York" "CT_TIMEZONE an inner uebergeben"
assert_out_has "Zeitzone: America/New_York" "Zeitzone in Ausgabe"

expect_fail "CT_TIMEZONE ungueltig" "Ungueltige Zeitzone" CT_ID=150 CT_IP=dhcp SYNC_PASS=x CT_TIMEZONE="../etc/passwd"

begin "Zeitzone: Fallback ohne timedatectl-Ergebnis"
reset_state
cat > "$STATE/pvesm-rootdir.txt" <<'EOF'
Name             Type     Status           Total            Used       Available        %
local-lvm     lvmthin     active       794820608               0       794820608    0.00%
EOF
CASE_ENV=(CT_ID=161 CT_IP=dhcp SYNC_PASS=x MOCK_HOST_TZ="")
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create mit leerer Host-Zeitzone"
assert_file_has "$STATE/pct-exec.txt" "INNER_TIMEZONE=Europe/Berlin" "Fallback Europe/Berlin"

begin "Speicherwarnung non-interaktiv: Disk groesser als frei"
reset_state
cat > "$STATE/pvesm-rootdir.txt" <<'EOF'
Name             Type     Status           Total            Used       Available        %
local-lvm     lvmthin     active       794820608               0         3145728    99.60%
EOF
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x CT_STORAGE=local-lvm CT_DISK=16G)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create trotz Warnung erfolgreich"
assert_out_has "hat nur 3 GiB frei, angefragt sind 16G" "Warnung ausgegeben"
assert_out_has "Thin-Provisioning" "Hinweis Thin-Provisioning"
assert_file_has "$STATE/pct-create-args.txt" "--rootfs local-lvm:16" "Disk trotzdem 16G"

begin "Speicherwarnung non-interaktiv: genug Platz -> keine Warnung"
reset_state
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x CT_STORAGE=local-lvm CT_DISK=16G)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create erfolgreich"
assert_out_lacks "Wenig Speicherplatz" "keine Low-Space-Warnung"

begin "Host-CLI: bestehende fremde Datei wird gesichert"
reset_state
mkdir -p "$SB/hostbin"
printf '#!/bin/sh\necho fremd\n' > "$SB/hostbin/secondbrain"
chmod 755 "$SB/hostbin/secondbrain"
CASE_ENV=(CT_ID=162 CT_IP=dhcp SYNC_PASS=x)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create erfolgreich"
assert_file_exists "$SB/hostbin/secondbrain.bak" "Backup .bak angelegt"
assert_file_has "$SB/hostbin/secondbrain.bak" "echo fremd" "Backup enthaelt alte Datei"
assert_file_has "$SB/hostbin/secondbrain" "SecondBrain Host-CLI" "neue Host-CLI installiert"
assert_out_has "gesichert nach" "Backup-Hinweis in Ausgabe"

begin "Host-CLI: Download im One-Liner-Pfad"
reset_state
CASE_NO_INNER=1
CASE_VIA_STDIN=1
CASE_ENV=(CT_ID=163 CT_IP=dhcp SYNC_PASS=x MOCK_INNER_FETCH_FILE="$INNER_SRC" MOCK_CTL_FETCH_FILE="$REPO/secondbrain-ctl.sh" MOCK_CLI_FETCH_FILE="$REPO/secondbrain-cli.sh")
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "One-Liner erfolgreich"
assert_file_exists "$SB/hostbin/secondbrain" "Host-CLI per Download installiert"
assert_file_has "$SB/hostbin/secondbrain" "SecondBrain Host-CLI" "geladene Host-CLI geprueft"

begin "Host-CLI: One-Liner ohne CLI-Download (Warnung, kein Abbruch)"
reset_state
CASE_NO_INNER=1
CASE_VIA_STDIN=1
CASE_ENV=(CT_ID=164 CT_IP=dhcp SYNC_PASS=x MOCK_INNER_FETCH_FILE="$INNER_SRC" MOCK_CTL_FETCH_FILE="$REPO/secondbrain-ctl.sh")
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create trotz CLI-Download-Fehler erfolgreich"
assert_out_has "Host-CLI secondbrain konnte nicht geladen werden" "Warnung bei CLI-Download-Fehler"
assert_no_file "$SB/hostbin/secondbrain" "keine Host-CLI installiert"

# --- Host-CLI secondbrain-cli.sh (status/doctor + Komfortbefehle) ---
begin "Host-CLI: Auto-Erkennung und Befehle"
reset_state
printf '150 running secondbrain\n' > "$STATE/pct-list.txt"
printf 'SecondBrain (LLM-Wiki): Syncthing + Obsidian-Vaults\n' > "$STATE/pct-desc-150.txt"
printf 'SecondBrain Status (status)\n[ OK ] Test\n' > "$STATE/secondbrain-ctl.out"
echo 0 > "$STATE/secondbrain-ctl.rc"

run_cli() {
  OUT="$(env -i PATH="$BIN" HOME="$SB/root" TMPDIR="$SB/tmp" \
    MOCK_STATE="$STATE" MOCK_SB="$SB" MOCK_NO_CTL_HELPER="${MOCK_NO_CTL_HELPER:-0}" \
    SECONDBRAIN_LXC_DIR="${CLI_LXC_DIR:-}" SECONDBRAIN_JOBS_CFG="${CLI_JOBS_CFG:-}" \
    ${CLI_ENV[@]+"${CLI_ENV[@]}"} \
    bash "$REPO/secondbrain-cli.sh" "$@" 2>&1)"
  RC=$?
}

run_cli status
assert_rc 0 "secondbrain status rc=0"
assert_out_has "SecondBrain Status (status)" "Ausgabe des Container-Helfers"
assert_file_has "$STATE/pct-exec.txt" "150 env " "pct exec mit VMID 150 und env"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl status" "pct exec secondbrain-ctl status (absoluter Pfad)"
assert_file_has "$STATE/pct-exec.txt" "SB_HOST_STORAGE=Host-Speicher (local-lvm, lvmthin): 83.98% belegt, 25 GiB frei" "Host-Speicher berechnet"
assert_file_has "$STATE/pct-exec.txt" "SB_HOST_STORAGE_WARN=0" "Host-Speicher-Warnung aus"

: > "$STATE/pct-exec.txt"
run_cli doctor 150
assert_rc 0 "secondbrain doctor 150 rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl doctor" "pct exec secondbrain-ctl doctor (absoluter Pfad)"
assert_file_has "$STATE/pct-exec.txt" "SB_HOST_BACKUP_OK=0" "Backup-Job fehlt gemeldet"
assert_file_has "$STATE/pct-exec.txt" "Kein Proxmox-Backup-Job fuer Container 150 gefunden" "Backup-Hinweis durchgereicht"

: > "$STATE/pct-exec.txt"
run_cli status 150 --json
assert_rc 0 "secondbrain status 150 --json rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl status --json" "json-Flag durchgereicht"

run_cli --help
assert_rc 0 "secondbrain --help rc=0"
assert_out_has "secondbrain status [VMID]" "Hilfe nennt status"
assert_out_has "secondbrain doctor [VMID]" "Hilfe nennt doctor"
assert_out_has "secondbrain device add" "Hilfe nennt device add"
assert_out_has "secondbrain backup" "Hilfe nennt backup"
assert_out_has "secondbrain update" "Hilfe nennt update"
run_cli --version
assert_rc 0 "secondbrain --version rc=0"
assert_out_has "Host-CLI v2.0.1" "Version ausgegeben"

begin "Host-CLI: Host-Speicher-Warnung und Backup-Job"
reset_state
printf '150 running secondbrain\n' > "$STATE/pct-list.txt"
printf 'SecondBrain\n' > "$STATE/pct-desc-150.txt"
cat > "$STATE/pvesm-status.txt" <<'EOF'
Name                    Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local                    dir     active        71126168        43556288        23911128   61.24%
local-lvm            lvmthin     active       165195776       162100000         3145728   98.10%
EOF
run_cli status 150
assert_rc 0 "status mit vollem Thin-Pool rc=0"
assert_file_has "$STATE/pct-exec.txt" "SB_HOST_STORAGE_WARN=1" "Speicher-Warnung gesetzt"
assert_file_has "$STATE/pct-exec.txt" "Host-Speicher (local-lvm, lvmthin): 98.10% belegt, 3 GiB frei - Thin-Pool fast voll" "Warnung mit Details"

cat > "$STATE/jobs.cfg" <<'EOF'
vzdump: backup-1
	all 0
	vmid 100,150
	enabled 1

vzdump: backup-2
	vmid 200
EOF
: > "$STATE/pct-exec.txt"
CLI_JOBS_CFG="$STATE/jobs.cfg" run_cli doctor 150
assert_rc 0 "doctor mit Backup-Job rc=0"
assert_file_has "$STATE/pct-exec.txt" "SB_HOST_BACKUP_OK=1" "Backup-Job erkannt"
assert_file_has "$STATE/pct-exec.txt" "Proxmox-Backup-Job deckt Container 150 ab" "Backup-Job Meldung"

cat > "$STATE/jobs.cfg" <<'EOF'
vzdump: backup-all
	all 1
	enabled 1
EOF
: > "$STATE/pct-exec.txt"
CLI_JOBS_CFG="$STATE/jobs.cfg" run_cli doctor 150
assert_file_has "$STATE/pct-exec.txt" "SB_HOST_BACKUP_OK=1" "Backup-Job all=1 erkannt"

cat > "$STATE/jobs.cfg" <<'EOF'
vzdump: backup-disabled
	all 0
	vmid 150
	enabled 0
EOF
: > "$STATE/pct-exec.txt"
CLI_JOBS_CFG="$STATE/jobs.cfg" run_cli doctor 150
assert_file_has "$STATE/pct-exec.txt" "SB_HOST_BACKUP_OK=0" "deaktivierter Backup-Job zaehlt nicht"

begin "Host-CLI: Fehlerfaelle (Auswahl, gestoppt, Helfer fehlt, Exit-Code)"
reset_state
run_cli status
assert_rc 1 "kein Container -> rc=1"
assert_out_has "Kein SecondBrain-Container gefunden" "Meldung kein Container"
assert_out_has "secondbrain status 122" "Tipp mit Beispiel-VMID"

reset_state
printf '150 running sb1\n151 running sb2\n' > "$STATE/pct-list.txt"
printf 'SecondBrain eins\n' > "$STATE/pct-desc-150.txt"
printf 'SecondBrain zwei\n' > "$STATE/pct-desc-151.txt"
run_cli status
assert_rc 1 "mehrere Container ohne VMID -> rc=1"
assert_out_has "Mehrere SecondBrain-Container gefunden" "Mehrdeutigkeit gemeldet"
assert_out_has "VMID 150" "Kandidat 150 gelistet"
assert_out_has "VMID 151" "Kandidat 151 gelistet"
run_cli status 151
assert_rc 0 "explizite VMID bei Mehrdeutigkeit"
assert_file_has "$STATE/pct-exec.txt" "151 env " "VMID 151 verwendet"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl status" "VMID 151 ctl-Aufruf"

reset_state
printf '150 stopped secondbrain\n' > "$STATE/pct-list.txt"
printf 'SecondBrain\n' > "$STATE/pct-desc-150.txt"
run_cli status
assert_rc 1 "gestoppter Container -> rc=1"
assert_out_has "Container 150 laeuft nicht" "Meldung laeuft nicht"
assert_out_has "pct start 150" "Hinweis pct start"

reset_state
run_cli status 999
assert_rc 1 "nicht existierender Container -> rc=1"
assert_out_has "Container 999 existiert nicht" "Meldung existiert nicht"

reset_state
printf '150 running secondbrain\n' > "$STATE/pct-list.txt"
printf 'SecondBrain\n' > "$STATE/pct-desc-150.txt"
printf 'SecondBrain Status (status)\n[FAIL] Test\n' > "$STATE/secondbrain-ctl.out"
echo 1 > "$STATE/secondbrain-ctl.rc"
run_cli status
assert_rc 1 "Exit-Code des Helfers wird durchgereicht"

reset_state
printf '150 running secondbrain\n' > "$STATE/pct-list.txt"
printf 'SecondBrain\n' > "$STATE/pct-desc-150.txt"
MOCK_NO_CTL_HELPER=1 run_cli status
assert_rc 1 "fehlender Helfer -> rc=1"
assert_out_has "Helfer secondbrain-ctl fehlt" "Meldung Helfer fehlt"
assert_out_has "--update 150" "Hinweis --update"

reset_state
printf '150 running other\n' > "$STATE/pct-list.txt"
printf 'Ganz anderer Container\n' > "$STATE/pct-desc-150.txt"
run_cli status
assert_rc 1 "fremder Container wird nicht erkannt"
assert_out_has "Kein SecondBrain-Container gefunden" "fremde Description ignoriert"

run_cli bogus
assert_rc 2 "unbekannter Befehl -> rc=2"
assert_out_has "Unbekannter Befehl" "Meldung unbekannter Befehl"
run_cli status abc
assert_rc 2 "nicht-numerische VMID -> rc=2"
assert_out_has "VMID muss numerisch sein" "Meldung VMID numerisch"

begin "Host-CLI: schnelle Auto-Erkennung ueber /etc/pve/lxc"
reset_state
mkdir -p "$STATE/pve-lxc"
printf '#SecondBrain (LLM-Wiki nach Karpathy)%%3A Syncthing + Obsidian-Vaults (work/private)\nhostname: secondbrain\nrootfs: local-lvm:vm-123-disk-0,size=16G\n' > "$STATE/pve-lxc/123.conf"
printf '#irgendwas\nhostname: other\nrootfs: local:vm-124-disk-0,size=8G\n' > "$STATE/pve-lxc/124.conf"
printf '123 running secondbrain\n' > "$STATE/pct-list.txt"
printf 'SecondBrain Status (status)\n[ OK ] Schnell\n' > "$STATE/secondbrain-ctl.out"
echo 0 > "$STATE/secondbrain-ctl.rc"
CLI_LXC_DIR="$STATE/pve-lxc" run_cli status
assert_rc 0 "Auto-Erkennung ueber conf-Dateien rc=0"
assert_file_has "$STATE/pct-exec.txt" "123 env " "VMID 123 aus conf erkannt"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl status" "ctl-Aufruf VMID 123"
assert_file_lacks "$STATE/pct-calls.txt" "pct config" "kein pct config pro Container"

begin "Host-CLI: info/pair/pending/rescan/passwd"
reset_state
printf '150 running secondbrain\n' > "$STATE/pct-list.txt"
printf 'SecondBrain\n' > "$STATE/pct-desc-150.txt"
run_cli info 150
assert_rc 0 "info rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl info" "info durchgereicht"
run_cli pair 150
assert_rc 0 "pair rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl pair" "pair durchgereicht"
run_cli pending 150
assert_rc 0 "pending rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl pending" "pending durchgereicht"
run_cli rescan 150
assert_rc 0 "rescan rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl rescan" "rescan durchgereicht"
: > "$STATE/pct-exec.txt"
run_cli passwd 150 --password 'NeuPass123!'
assert_rc 0 "passwd rc=0"
assert_file_has "$STATE/pct-exec.txt" "SB_NEW_PASS=NeuPass123!" "Passwort per env"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl passwd" "passwd durchgereicht"
if grep -q 'secondbrain-ctl passwd.*NeuPass123' "$STATE/pct-exec.txt"; then
  fail "Passwort steht in der Kommandozeile"
else
  pass "Passwort nicht in Kommandozeilen-Args"
fi

begin "Host-CLI: device-Befehle"
reset_state
printf '150 running secondbrain\n' > "$STATE/pct-list.txt"
printf 'SecondBrain\n' > "$STATE/pct-desc-150.txt"
DEV_ID="AAAAAAA-BBBBBBB-CCCCCCC-DDDDDDD-EEEEEEE-FFFFFFF-GGGGGGG-HHHHHHH"
: > "$STATE/pct-exec.txt"
run_cli device add "$DEV_ID" --name "Mein Laptop" --vault work --vmid 150
assert_rc 0 "device add rc=0"
assert_file_has "$STATE/pct-exec.txt" "device add $DEV_ID --name Mein Laptop --vault work" "device add durchgereicht"
: > "$STATE/pct-exec.txt"
run_cli device add aaaaaaa-bbbbbbb-ccccccc-ddddddd-eeeeeee-fffffff-ggggggg-hhhhhhh --name Handy --vault private --vmid 150
assert_file_has "$STATE/pct-exec.txt" "device add $DEV_ID --name Handy --vault private" "Device-ID normalisiert"
run_cli device list 150
assert_rc 0 "device list rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl device list" "device list durchgereicht"
run_cli device approve "$DEV_ID" --name Handy --vault both --vmid 150
assert_rc 0 "device approve rc=0"
assert_file_has "$STATE/pct-exec.txt" "device approve $DEV_ID --name Handy --vault both" "device approve durchgereicht"
run_cli device remove "$DEV_ID" --vmid 150
assert_rc 0 "device remove rc=0"
assert_file_has "$STATE/pct-exec.txt" "device remove $DEV_ID" "device remove durchgereicht"
: > "$STATE/pct-exec.txt"
run_cli device add "$DEV_ID" --name "Pos VMID" --vault private 150
assert_rc 0 "device add mit positionaler VMID rc=0"
assert_file_has "$STATE/pct-exec.txt" "150 env " "positionale VMID verwendet"
assert_file_has "$STATE/pct-exec.txt" "device add $DEV_ID --name Pos VMID --vault private" "device add positional durchgereicht"
run_cli device add "kaputt" --vault work --vmid 150
assert_rc 2 "ungueltige Device-ID -> rc=2"
assert_out_has "Ungueltige Device-ID" "Meldung Device-ID"
run_cli device add "$DEV_ID" --vmid 150
assert_rc 2 "fehlendes --vault -> rc=2"
assert_out_has "Bitte --vault" "Meldung Vault-Pflicht"
run_cli device add "$DEV_ID" --vault geheim --vmid 150
assert_rc 2 "ungueltiger Vault -> rc=2"
assert_out_has "Ungueltiger Vault" "Meldung Vault ungueltig"
run_cli device remove kaputt --vmid 150
assert_rc 2 "remove ungueltige ID -> rc=2"
run_cli device bogus
assert_rc 2 "device bogus -> rc=2"

begin "Host-CLI: agent/tls/backup"
reset_state
printf '150 running secondbrain\n' > "$STATE/pct-list.txt"
printf 'SecondBrain\n' > "$STATE/pct-desc-150.txt"
run_cli agent status 150
assert_rc 0 "agent status rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl agent status" "agent status durchgereicht"
run_cli agent enable 150
assert_rc 0 "agent enable rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl agent enable" "agent enable durchgereicht"
run_cli agent disable 150
assert_rc 0 "agent disable rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl agent disable" "agent disable durchgereicht"
run_cli tls status 150
assert_rc 0 "tls status rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl tls status" "tls status durchgereicht"
run_cli tls on 150
assert_rc 0 "tls on rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl tls on" "tls on durchgereicht"
run_cli tls off 150
assert_rc 0 "tls off rc=0"
assert_file_has "$STATE/pct-exec.txt" "/usr/local/bin/secondbrain-ctl tls off" "tls off durchgereicht"

run_cli backup 150 --storage local
assert_rc 0 "backup rc=0"
assert_file_has "$STATE/vzdump-calls.txt" "150 --mode snapshot --compress zstd --storage local" "vzdump-Argumente"
assert_out_has "Backup abgeschlossen" "backup Erfolgsmeldung"
CLI_ENV=(MOCK_VZDUMP_FAIL=1)
run_cli backup 150
assert_rc_nonzero "backup Fehler -> rc!=0"
assert_out_has "vzdump fehlgeschlagen" "backup Fehlermeldung"
CLI_ENV=()

begin "Host-CLI: update startet Installer-Update"
reset_state
printf '150 running secondbrain\n' > "$STATE/pct-list.txt"
mkdir -p "$SB/cli-hostbin"
CLI_ENV=(SECONDBRAIN_HOST_BIN_DIR="$SB/cli-hostbin" SECONDBRAIN_LOG_DIR="$STATE/logs" \
  MOCK_INSTALLER_FETCH_FILE="$OUTER" MOCK_INNER_FETCH_FILE="$INNER_SRC" \
  MOCK_CTL_FETCH_FILE="$REPO/secondbrain-ctl.sh" MOCK_CLI_FETCH_FILE="$REPO/secondbrain-cli.sh")
run_cli update 150
assert_rc 0 "secondbrain update rc=0"
assert_out_has "Starte Installer-Update fuer Container 150" "update Info"
assert_file_has "$STATE/pct-exec.txt" "INNER_UPDATE=1" "Update-Modus ausgefuehrt"
assert_file_has "$STATE/pct-exec.txt" "INNER_CTID=150" "CTID 150 aktualisiert"
assert_file_has "$STATE/pct-exec.txt" "INNER_VERSION=3.2.0" "Version uebergeben"
assert_file_has "$STATE/pct-push.txt" "/usr/local/bin/secondbrain-ctl" "ctl gepusht"
assert_file_exists "$SB/cli-hostbin/secondbrain" "Host-CLI durch Installer aktualisiert"
assert_out_has "Update abgeschlossen: Container 150" "Update-Abschluss"
CLI_ENV=()
run_cli update
assert_rc 1 "update ohne Container -> rc=1"

# --- Validierung / Fehleingaben ---
expect_fail "VMID nicht numerisch" "Container-ID darf nur Ziffern" CT_ID=abc CT_IP=dhcp SYNC_PASS=x
expect_fail "VMID unter 100" "zwischen 100 und 999999999" CT_ID=42 CT_IP=dhcp SYNC_PASS=x

reset_state
printf '150 running obsidian\n' > "$STATE/pct-list.txt"
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x)
CASE_ARGS=(--non-interactive)
begin "Validierung: belegte Container-ID"
run_outer
assert_rc_nonzero "CT belegt -> Fehler"
assert_out_has "existiert bereits" "Meldung existiert bereits"
assert_out_has "--update" "Hinweis auf --update"

reset_state
printf '150\n' > "$STATE/qm-list.txt"
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x)
CASE_ARGS=(--non-interactive)
begin "Validierung: VMID durch VM belegt"
run_outer
assert_rc_nonzero "VM belegt -> Fehler"
assert_out_has "durch eine VM belegt" "Meldung VM belegt"

expect_fail "Disk 512M" "Disk-Groesse" CT_ID=150 CT_IP=dhcp SYNC_PASS=x CT_DISK=512M
expect_fail "Disk 2G zu klein" "Disk-Groesse" CT_ID=150 CT_IP=dhcp SYNC_PASS=x CT_DISK=2G
expect_fail "IP ohne CIDR" "CIDR-Notation" CT_ID=150 CT_IP=192.168.1.50 SYNC_PASS=x
expect_fail "IP Oktett >255" "Ungueltige IP/CIDR" CT_ID=150 CT_IP=192.168.1.999/24 SYNC_PASS=x
expect_fail "Gateway ungueltig" "Ungueltiges Gateway" CT_ID=150 CT_IP=192.168.1.50/24 CT_GW=foo SYNC_PASS=x
expect_fail "RAM zu klein" "RAM muss" CT_ID=150 CT_IP=dhcp SYNC_PASS=x CT_RAM=100
expect_fail "Cores 0" "CPU-Cores" CT_ID=150 CT_IP=dhcp SYNC_PASS=x CT_CORES=0
expect_fail "SSH-Key fehlt" "SSH-Key-Datei" CT_ID=150 CT_IP=dhcp SYNC_PASS=x CT_SSH_KEY=/nonexistent/key.pub
expect_fail "Storage unbekannt" "nicht aktiv" CT_ID=150 CT_IP=dhcp SYNC_PASS=x CT_STORAGE=ghost
expect_fail "Sync-User ungueltig" "Web-UI-Benutzer" CT_ID=150 CT_IP=dhcp SYNC_PASS=x "SYNC_USER=bad user!"
expect_fail "Bridge unbekannt" "existiert nicht" CT_ID=150 CT_IP=dhcp SYNC_PASS=x CT_BRIDGE=br999

begin "Fehler: pct create schlaegt fehl (Teil-Container wird aufgeraeumt)"
reset_state
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x MOCK_FAIL_CREATE=1 MOCK_CREATE_PARTIAL=1)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc_nonzero "Create-Fehler -> rc!=0"
assert_out_has "pct create fehlgeschlagen" "Fehlermeldung pct create"
assert_file_has "$STATE/pct-destroy.txt" "150" "Teil-Container destroyed"
assert_no_file "$STATE/pct-push.txt" "nichts gepusht"

begin "Fehler: pct push schlaegt fehl"
reset_state
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x MOCK_FAIL_PUSH=1)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc_nonzero "Push-Fehler -> rc!=0"
assert_out_has "Uebertragung nach /root/inner-setup.sh fehlgeschlagen" "Push-Fehlermeldung"
assert_file_lacks "$STATE/pct-exec.txt" "inner-setup.sh" "inner nicht gestartet"

begin "Fehler: inneres Setup schlaegt fehl (Diagnose)"
reset_state
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x MOCK_FAIL_INNER=1)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc_nonzero "Inner-Fehler -> rc!=0"
assert_out_has "Einrichtung im Container fehlgeschlagen" "Fehlermeldung inner"
assert_out_has "simuliertes Setup-Problem" "Logauszug in Ausgabe"
assert_file_has "$STATE/pct-exec.txt" "systemctl status syncthing@syncthing.service" "systemctl status abgefragt"
assert_file_has "$STATE/pct-exec.txt" "journalctl -u syncthing@syncthing.service" "journalctl abgefragt"
assert_file_has "$STATE/logs/secondbrain-setup-150.log" "simuliertes Setup-Problem" "Log auf Host gespeichert"

begin "Template-Download-Fehler"
reset_state
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x MOCK_FAIL_TEMPLATE=1)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc_nonzero "Template-Fehler -> rc!=0"
assert_out_has "Template-Download fehlgeschlagen" "Fehlermeldung Template"

# --- Update-Pfad ---
begin "Update: CT_ID + --update (kein Create, setup.env bleibt)"
reset_state
printf '105 running obsidian\n' > "$STATE/pct-list.txt"
printf 'SYNC_GUI_USER=admin\nSYNC_GUI_PASS=alt\n' > "$STATE/ct-setup-env.txt"
CASE_ENV=(CT_ID=105)
CASE_ARGS=(--update --non-interactive)
run_outer
assert_rc 0 "Update erfolgreich"
assert_no_file "$STATE/pct-create-args.txt" "kein pct create"
assert_file_has "$STATE/pct-push.txt" "/root/inner-setup.sh" "inner gepusht"
assert_file_lacks "$STATE/pct-push.txt" "/root/setup.env" "setup.env nicht ueberschrieben"
assert_no_file "$STATE/pushed-setup.env" "setup.env unveraendert"
assert_file_has "$STATE/pct-exec.txt" "INNER_UPDATE=1" "inner mit INNER_UPDATE=1"
assert_file_has "$STATE/pct-exec.txt" "INNER_CTID=105" "inner mit INNER_CTID=105"
assert_file_has "$STATE/pct-exec.txt" "INNER_TIMEZONE=Europe/Berlin" "Update: INNER_TIMEZONE uebergeben"
assert_file_exists "$SB/hostbin/secondbrain" "Host-CLI bei Update installiert"
assert_file_has "$STATE/pct-exec.txt" "INNER_VERSION=3.2.0" "Update: INNER_VERSION uebergeben"
assert_file_has "$STATE/pct-push.txt" "/usr/local/bin/secondbrain-ctl" "Update: ctl gepusht"
assert_file_has "$STATE/pct-exec.txt" "cat /root/DEVICE-SETUP.md" "DEVICE-SETUP angezeigt"
assert_out_has "Update abgeschlossen: Container 105" "Abschlussmeldung Update"
assert_out_has "User: admin" "bestehender Web-UI-User uebernommen"

begin "Update: Positional --update 106, gestoppter Container wird gestartet"
reset_state
printf '106 stopped obsidian\n' > "$STATE/pct-list.txt"
CASE_ENV=(MOCK_CT_IP=10.0.0.106)
CASE_ARGS=(--update 106 --non-interactive)
run_outer
assert_rc 0 "Update erfolgreich"
assert_file_has "$STATE/pct-start.txt" "106" "Container gestartet"
assert_no_file "$STATE/pct-create-args.txt" "kein pct create"
assert_file_has "$STATE/pct-exec.txt" "INNER_UPDATE=1" "Update-Modus"
assert_out_has "Update abgeschlossen: Container 106" "Abschlussmeldung"

begin "Update: nicht existierender Container"
reset_state
CASE_ENV=()
CASE_ARGS=(--update 999 --non-interactive)
run_outer
assert_rc_nonzero "rc!=0"
assert_out_has "existiert nicht" "Meldung existiert nicht"

begin "Update: VMID ist VM, kein Container"
reset_state
printf '106\n' > "$STATE/qm-list.txt"
CASE_ENV=()
CASE_ARGS=(--update 106 --non-interactive)
run_outer
assert_rc_nonzero "rc!=0"
assert_out_has "ist eine VM, kein Container" "VM-Meldung"

begin "Update: ohne CT_ID non-interaktiv"
reset_state
CASE_ENV=()
CASE_ARGS=(--update --non-interactive)
run_outer
assert_rc_nonzero "rc!=0"
assert_out_has "CT_ID setzen" "Hinweis CT_ID"

begin "Inner-Download-Fallback: One-Liner (bash -c), kaputte URL"
reset_state
CASE_NO_INNER=1
CASE_VIA_STDIN=1
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x SECONDBRAIN_INNER_URL=http://invalid.invalid/setup-inner.sh)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc_nonzero "Download-Fehler -> rc!=0"
assert_out_has "setup-inner.sh konnte nicht" "Fehlermeldung Download"

begin "Inner-Download: One-Liner laedt setup-inner.sh per curl"
reset_state
CASE_NO_INNER=1
CASE_VIA_STDIN=1
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x MOCK_INNER_FETCH_FILE="$INNER_SRC" MOCK_CTL_FETCH_FILE="$REPO/secondbrain-ctl.sh")
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create ueber Download-Pfad"
assert_file_has "$STATE/pushed-inner.sh" "SecondBrain - Einrichtung im LXC-Container" "heruntergeladenes inner gepusht"

begin "Inner-Download: One-Liner ohne secondbrain-ctl.sh -> Fehler"
reset_state
CASE_NO_INNER=1
CASE_VIA_STDIN=1
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x MOCK_INNER_FETCH_FILE="$INNER_SRC")
CASE_ARGS=(--non-interactive)
run_outer
assert_rc_nonzero "fehlende ctl -> rc!=0"
assert_out_has "secondbrain-ctl.sh konnte nicht" "Fehlermeldung ctl-Download"

begin "Inner-Autodetection: Geschwisterdatei setup-inner.sh"
reset_state
CASE_NO_INNER=1
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x)
CASE_ARGS=(--non-interactive)
run_outer
assert_rc 0 "Create mit Auto-Erkennung"
assert_file_has "$STATE/pushed-inner.sh" "SecondBrain - Einrichtung im LXC-Container" "echtes setup-inner.sh gepusht"

begin "Debug: --debug aktiviert Trace"
reset_state
CASE_ENV=(CT_ID=150 CT_IP=dhcp SYNC_PASS=x)
CASE_ARGS=(--non-interactive --debug)
run_outer
assert_rc 0 "Create mit --debug"
assert_out_has "+ " "Bash-Trace in Ausgabe"

# --- Interaktive Fluesse (whiptail-Mock unter PTY) ---
begin "Interaktiv: Create-Dialoge komplett"
reset_state
cat > "$STATE/whiptail-answers.txt" <<'EOF'
150
intbrain
vmbr0
dhcp
local-lvm
16G
2048
2

syncthing
geheimpass
geheimpass
yes
EOF
CASE_ARGS=()
run_outer_interactive
assert_rc 0 "Interactiv Create erfolgreich"
assert_out_has "Fertig! Container 150 (intbrain)" "Abschlussmeldung"
assert_file_has "$STATE/pct-create-args.txt" "--hostname intbrain" "Hostname uebernommen"
assert_file_has "$STATE/pct-create-args.txt" "--rootfs local-lvm:16" "Storage aus Menue"
assert_file_has "$STATE/pushed-setup.env" "SYNC_GUI_PASS=geheimpass" "Passwort uebernommen"
assert_file_has "$STATE/whiptail-calls.txt" "Zusammenfassung" "Zusammenfassung angezeigt"
assert_file_has "$STATE/whiptail-calls.txt" "Zeitzone:     Europe/Berlin" "Zusammenfassung zeigt Zeitzone"
assert_file_has "$STATE/whiptail-calls.txt" "--menu" "Storage-Menue genutzt"
assert_file_exists "$SB/hostbin/secondbrain" "Host-CLI auch interaktiv installiert"

begin "Interaktiv: Speicherwarnung mit Nein-Schleife und Ja"
reset_state
cat > "$STATE/pvesm-rootdir.txt" <<'EOF'
Name             Type     Status           Total            Used       Available        %
local-lvm     lvmthin     active       794820608               0         2097152    99.70%
EOF
cat > "$STATE/whiptail-answers.txt" <<'EOF'
150
intbrain
vmbr0
dhcp
16G
no
8G
yes
2048
2

syncthing
pw
pw
yes
EOF
CASE_ARGS=()
run_outer_interactive
assert_rc 0 "Create nach Low-Space-Bestaetigung erfolgreich"
if [[ "$(grep -cF 'Wenig Speicherplatz' "$STATE/whiptail-calls.txt")" -eq 2 ]]; then
  pass "Warnung zweimal angezeigt (Nein -> erneut gefragt)"
else
  fail "Warnung nicht zweimal angezeigt"
fi
assert_file_has "$STATE/whiptail-calls.txt" "Storage 'local-lvm' hat nur 2 GiB frei" "Warnung nennt freien Platz"
assert_file_has "$STATE/whiptail-calls.txt" "Hinweis: Storage 'local-lvm' hat nur 2 GiB frei (Disk 8G, Thin-Provisioning)." "Zusammenfassung mit Speicher-Hinweis"
assert_file_has "$STATE/pct-create-args.txt" "--rootfs local-lvm:8" "zweite Disk-Eingabe 8G verwendet"
assert_file_has "$STATE/pct-exec.txt" "INNER_TIMEZONE=Europe/Berlin" "Zeitzone auch interaktiv uebergeben"

begin "Interaktiv: Low-Space-Warnung mit Nein und Abbruch"
reset_state
cat > "$STATE/pvesm-rootdir.txt" <<'EOF'
Name             Type     Status           Total            Used       Available        %
local-lvm     lvmthin     active       794820608               0         2097152    99.70%
EOF
cat > "$STATE/whiptail-answers.txt" <<'EOF'
150
intbrain
vmbr0
dhcp
16G
no
__CANCEL__
EOF
CASE_ARGS=()
run_outer_interactive
assert_rc 1 "Abbruch in der Schleife -> rc=1"
assert_file_has "$STATE/whiptail-calls.txt" "Wenig Speicherplatz" "Warnung erschien"
assert_no_file "$STATE/pct-create-args.txt" "nichts angelegt"

begin "Interaktiv: ungueltige VMID wird erneut abgefragt"
reset_state
cat > "$STATE/whiptail-answers.txt" <<'EOF'
abc
150
intbrain
vmbr0
dhcp
local-lvm
16G
2048
2

syncthing
pw
pw
yes
EOF
CASE_ARGS=()
run_outer_interactive
assert_rc 0 "Create nach Korrektur erfolgreich"
assert_file_has "$STATE/whiptail-msg.txt" "darf nur Ziffern" "Fehlermeldung als Dialog"
assert_file_has "$STATE/pct-create-args.txt" "--hostname intbrain" "zweiter Versuch verwendet"

begin "Interaktiv: Passwort-Wiederholung mit Fehlversuch"
reset_state
cat > "$STATE/whiptail-answers.txt" <<'EOF'
150
intbrain
vmbr0
dhcp
local-lvm
16G
2048
2

syncthing
pass1
pass2
pass3
pass3
yes
EOF
CASE_ARGS=()
run_outer_interactive
assert_rc 0 "Create trotz Fehleingabe erfolgreich"
assert_file_has "$STATE/whiptail-msg.txt" "stimmen nicht ueberein" "Mismatch gemeldet"
assert_file_has "$STATE/pushed-setup.env" "SYNC_GUI_PASS=pass3" "korrektes Passwort verwendet"

begin "Interaktiv: Abbruch im ersten Dialog"
reset_state
printf '__CANCEL__\n' > "$STATE/whiptail-answers.txt"
CASE_ARGS=()
run_outer_interactive
assert_rc 1 "Abbruch rc=1"
assert_out_has "Abbruch durch Benutzer" "Abbruchmeldung"
assert_no_file "$STATE/pct-create-args.txt" "nichts angelegt"

begin "Interaktiv: existierender CT bietet Update an"
reset_state
printf '150 running obsidian\n' > "$STATE/pct-list.txt"
cat > "$STATE/whiptail-answers.txt" <<'EOF'
150
yes
EOF
CASE_ARGS=()
run_outer_interactive
assert_rc 0 "Update statt Neuanlage"
assert_no_file "$STATE/pct-create-args.txt" "kein pct create"
assert_file_has "$STATE/pct-exec.txt" "INNER_UPDATE=1" "Update-Modus ausgefuehrt"
assert_out_has "Update abgeschlossen: Container 150" "Update-Abschluss"

begin "Interaktiv: --update mit Container-Menue"
reset_state
printf '105 running obsidian\n106 running arbeit\n' > "$STATE/pct-list.txt"
cat > "$STATE/whiptail-answers.txt" <<'EOF'
105
yes
EOF
CASE_ARGS=(--update)
run_outer_interactive
assert_rc 0 "Update ueber Menue erfolgreich"
assert_file_has "$STATE/whiptail-calls.txt" "Update: Container waehlen" "Auswahlmenue angezeigt"
assert_file_has "$STATE/pct-exec.txt" "INNER_UPDATE=1" "Update-Modus"
assert_out_has "Update abgeschlossen: Container 105" "Container 105 aktualisiert"

# =============================================================================
# Ergebnis
# =============================================================================
echo
echo "============================================================"
echo "  Ergebnis: $PASS bestanden, $FAIL fehlgeschlagen"
echo "============================================================"
if [[ "$FAIL" -gt 0 ]]; then
  echo
  echo "Fehlgeschlagen:"
  printf '%s' "$FAILED_MSGS"
  echo
  echo "Letztes Log: $LOG"
  if [[ "${HARNESS_KEEP:-0}" != "1" ]]; then
    rm -rf "$MKROOT"
  fi
  exit 1
fi
exit 0
