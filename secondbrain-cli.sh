#!/usr/bin/env bash
# =====================================================================
#  SecondBrain Host-CLI (Proxmox VE Host)
#  Wird vom Installer nach /usr/local/bin/secondbrain installiert.
#  Aufruf: secondbrain <befehl> [VMID] (siehe --help)
# =====================================================================
# SecondBrain Host-CLI
set -u

CLI_VERSION="2.0.1"
PROG="secondbrain"
CTL_BIN="/usr/local/bin/secondbrain-ctl"
INSTALLER_URL="${SECONDBRAIN_INSTALLER_URL:-https://raw.githubusercontent.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/main/install-obsidian-llm-wiki.sh}"
LXC_DIR="${SECONDBRAIN_LXC_DIR:-/etc/pve/lxc}"
JOBS_CFG="${SECONDBRAIN_JOBS_CFG:-/etc/pve/jobs.cfg}"

HOST_STORAGE=""
HOST_STORAGE_WARN=0
HOST_BACKUP=""
HOST_BACKUP_OK=""
NEW_PASS="${SECONDBRAIN_NEW_PASS:-}"

TMPFILES=()
cleanup() {
  local f
  for f in ${TMPFILES[@]+"${TMPFILES[@]}"}; do
    rm -f "$f" 2>/dev/null || true
  done
}
trap cleanup EXIT

usage() {
  cat <<EOF
SecondBrain Host-CLI v${CLI_VERSION}

Aufruf:
  ${PROG} status [VMID] [--json]          Kurzer Gesundheitscheck (inkl. Host-Speicher)
  ${PROG} doctor [VMID] [--json]          Ausfuehrlicher Check mit Details + Backup-Job
  ${PROG} info [VMID]                     Zugangsdaten, Device-ID, Folder, Version
  ${PROG} pair [VMID]                     Pairing-Infos (Server-Device-ID + Anleitung)
  ${PROG} passwd [VMID] [--password PW]   Web-UI-Passwort neu setzen (sonst generiert)
  ${PROG} pending [VMID]                  Pending-Inbox sofort aktualisieren + anzeigen
  ${PROG} rescan [VMID]                   Syncthing-Rescan beider Vaults anstossen
  ${PROG} device list [VMID]              Geraete + ausstehende Anfragen auflisten
  ${PROG} device add <ID> --name N --vault work|private|both [VMID]
  ${PROG} device approve <ID> --name N --vault work|private|both [VMID]
  ${PROG} device remove <ID> [VMID]
  ${PROG} agent status|enable|disable [VMID]
  ${PROG} tls status|on|off [VMID]        Web-UI-TLS (selbstsigniert) schalten
  ${PROG} backup [VMID] [--storage S]     Proxmox-Backup (vzdump, snapshot, zstd)
  ${PROG} update [VMID]                   Installer-Update ausfuehren
  ${PROG} --help                          Diese Hilfe
  ${PROG} --version                       Version anzeigen

Ohne VMID wird der SecondBrain-Container automatisch erkannt
(/etc/pve/lxc/*.conf bzw. pct-Description enthaelt "SecondBrain").
Alternativ: --vmid <ID> oder Umgebungsvariable SECONDBRAIN_VMID.
Alle Befehle benoetigen root auf dem Proxmox-Host.
EOF
}

err() { printf '[FEHLER] %s\n' "$*" >&2; }
warn() { printf '[WARN] %s\n' "$*"; }
info() { printf '[INFO] %s\n' "$*"; }

require_pve() {
  if [ "$(id -u)" -ne 0 ]; then
    err "Bitte als root auf dem Proxmox-Host ausfuehren (z.B. sudo ${PROG} status)."
    exit 1
  fi
  if ! command -v pct >/dev/null 2>&1; then
    err "pct nicht gefunden - laeuft das auf einem Proxmox-VE-Host?"
    exit 1
  fi
}

find_secondbrain_cts() {
  local dir="$LXC_DIR" f id
  if [ -d "$dir" ]; then
    for f in "$dir"/*.conf; do
      [ -e "$f" ] || continue
      if grep -qE '^(description:|#[[:space:]]*).*SecondBrain' "$f" 2>/dev/null; then
        id="$(basename "$f" .conf)"
        case "$id" in
          *[!0-9]*) continue ;;
        esac
        printf '%s\n' "$id"
      fi
    done
    return 0
  fi
  pct list 2>/dev/null | awk 'NR>1 && $1 ~ /^[0-9]+$/ {print $1}' | while read -r id; do
    if pct config "$id" 2>/dev/null | grep -q '^description:.*SecondBrain'; then
      printf '%s\n' "$id"
    fi
  done
}

resolve_ctid() {
  local id="${1:-}" cts count host
  if [ -n "$id" ]; then
    printf '%s' "$id"
    return 0
  fi
  cts="$(find_secondbrain_cts)"
  count="$(printf '%s\n' "$cts" | grep -c '^[0-9]' || true)"
  if [ "$count" -eq 0 ]; then
    err "Kein SecondBrain-Container gefunden."
    err "Tipp: VMID angeben, z. B.: ${PROG} status 122"
    return 1
  fi
  if [ "$count" -eq 1 ]; then
    printf '%s' "$cts"
    return 0
  fi
  err "Mehrere SecondBrain-Container gefunden:"
  while read -r id; do
    [ -n "$id" ] || continue
    host="$(awk -F': ' '/^hostname:/{print $2; exit}' "$LXC_DIR/$id.conf" 2>/dev/null || true)"
    if [ -z "$host" ]; then
      host="$(pct config "$id" 2>/dev/null | awk -F': ' '/^hostname:/{print $2; exit}' || true)"
    fi
    printf '  - VMID %s (%s)\n' "$id" "${host:-?}" >&2
  done <<< "$cts"
  err "Bitte VMID angeben, z. B.: ${PROG} status <VMID>"
  return 1
}

validate_vmid() {
  case "$1" in
    "") return 0 ;;
    *[!0-9]*) err "VMID muss numerisch sein: $1"; return 2 ;;
  esac
  return 0
}

valid_device_id() {
  [[ "$1" =~ ^[A-Z0-9]{7}(-[A-Z0-9]{7}){7}$ ]]
}

backup_job_covers() {
  local vm="$1"
  [ -r "$JOBS_CFG" ] || return 1
  awk -v id="$vm" '
    function finish() { if (injob && matched && !disabled) found = 1 }
    /^[A-Za-z0-9_-]+:/ {
      if (injob) finish()
      injob = ($0 ~ /^vzdump:/)
      matched = 0
      disabled = 0
      next
    }
    injob && /^[ \t]+all[ \t]+/ { if ($2 == "1") matched = 1 }
    injob && /^[ \t]+vmid[ \t]+/ {
      n = split($2, a, ",")
      for (i = 1; i <= n; i++) {
        gsub(/[^0-9]/, "", a[i])
        if (a[i] == id) matched = 1
      }
    }
    injob && /^[ \t]+enabled[ \t]+0/ { disabled = 1 }
    END { if (injob) finish(); exit(found ? 0 : 1) }
  ' "$JOBS_CFG"
}

collect_host_checks() {
  local vm="$1" mode="$2" rootfs="" store line stype savail spct pct_val avail_gib
  HOST_STORAGE=""
  HOST_STORAGE_WARN=0
  HOST_BACKUP=""
  HOST_BACKUP_OK=""

  if [ -f "$LXC_DIR/$vm.conf" ]; then
    rootfs="$(awk -F': ' '/^rootfs:/{print $2; exit}' "$LXC_DIR/$vm.conf" 2>/dev/null || true)"
  fi
  if [ -z "$rootfs" ]; then
    rootfs="$(pct config "$vm" 2>/dev/null | awk -F': ' '/^rootfs:/{print $2; exit}' || true)"
  fi
  store="${rootfs%%:*}"
  if [ -n "$store" ] && [ "$store" != "$rootfs" ]; then
    # pvesm status: Name Type Status Total Used Available % (Groessen in KiB)
    line="$(pvesm status 2>/dev/null | awk -v s="$store" '
      $1 == s && $3 == "active" { print $2 "\t" $5 "\t" $6 "\t" $7 }
    ' || true)"
    if [ -n "$line" ]; then
      IFS=$'\t' read -r stype _ savail spct <<< "$line"
      pct_val="${spct%\%}"
      if [[ "$savail" =~ ^[0-9]+$ ]]; then
        avail_gib=$((savail / 1048576))
      else
        avail_gib=0
      fi
      HOST_STORAGE="Host-Speicher ($store, $stype): ${spct} belegt, ${avail_gib} GiB frei"
      if [[ "$pct_val" =~ ^[0-9]+([.][0-9]+)?$ ]] && awk -v p="$pct_val" 'BEGIN { exit !(p + 0 >= 90) }'; then
        HOST_STORAGE_WARN=1
        HOST_STORAGE="$HOST_STORAGE - Thin-Pool fast voll (bitte aufraeumen)"
      fi
    fi
  fi

  if [ "$mode" = "doctor" ]; then
    if backup_job_covers "$vm"; then
      HOST_BACKUP="Proxmox-Backup-Job deckt Container $vm ab"
      HOST_BACKUP_OK=1
    else
      HOST_BACKUP="Kein Proxmox-Backup-Job fuer Container $vm gefunden (Tipp: secondbrain backup $vm)"
      HOST_BACKUP_OK=0
    fi
  fi
}

run_ctl() {
  local vm="$1"
  shift
  local st_out st errf rc
  if ! st_out="$(pct status "$vm" 2>/dev/null)"; then
    printf '[FAIL] Container %s existiert nicht.\n' "$vm"
    return 1
  fi
  st="$(printf '%s' "$st_out" | awk '{print $2}')"
  if [ "$st" != "running" ]; then
    printf '[FAIL] Container %s laeuft nicht (Status: %s)\n' "$vm" "${st:-unbekannt}"
    printf '       Tipp: pct start %s\n' "$vm"
    return 1
  fi
  errf="$(mktemp)"
  TMPFILES+=("$errf")
  pct exec "$vm" -- env \
    SB_HOST_STORAGE="$HOST_STORAGE" \
    SB_HOST_STORAGE_WARN="$HOST_STORAGE_WARN" \
    SB_HOST_BACKUP="$HOST_BACKUP" \
    SB_HOST_BACKUP_OK="$HOST_BACKUP_OK" \
    SB_NEW_PASS="$NEW_PASS" \
    "$CTL_BIN" "$@" 2>"$errf"
  rc=$?
  if [ "$rc" -eq 127 ]; then
    printf '[FAIL] Helfer secondbrain-ctl fehlt in Container %s.\n' "$vm"
    printf '       Tipp: Installer mit --update %s erneut ausfuehren.\n' "$vm"
    rm -f "$errf"
    return 1
  fi
  if [ -s "$errf" ]; then
    cat "$errf" >&2
  fi
  rm -f "$errf"
  return "$rc"
}

parse_simple_vm_args() {
  # Setzt SIMPLE_VM_ARG aus Args: optional --vmid ID, -h, oder eine Position.
  SIMPLE_VM_ARG=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --vmid)
        [ $# -ge 2 ] || { err "--vmid braucht eine ID"; exit 2; }
        SIMPLE_VM_ARG="$2"; shift 2 ;;
      --vmid=*)
        SIMPLE_VM_ARG="${1#*=}"; shift ;;
      -h|--help)
        usage; exit 0 ;;
      -*)
        err "Unbekannte Option: $1"; exit 2 ;;
      *)
        if [ -z "$SIMPLE_VM_ARG" ]; then
          SIMPLE_VM_ARG="$1"; shift
        else
          err "Zu viele Argumente."; exit 2
        fi ;;
    esac
  done
  if [ -z "$SIMPLE_VM_ARG" ] && [ -n "${SECONDBRAIN_VMID:-}" ]; then
    SIMPLE_VM_ARG="$SECONDBRAIN_VMID"
  fi
  validate_vmid "$SIMPLE_VM_ARG" || exit 2
}

cmd_status() {
  local mode="$1"
  shift
  local vm_arg="" json_flag=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json_flag="--json"; shift ;;
      --vmid)
        [ $# -ge 2 ] || { err "--vmid braucht eine ID"; exit 2; }
        vm_arg="$2"; shift 2 ;;
      --vmid=*) vm_arg="${1#*=}"; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) err "Unbekannte Option: $1"; exit 2 ;;
      *)
        if [ -z "$vm_arg" ]; then
          vm_arg="$1"; shift
        else
          err "Zu viele Argumente."; exit 2
        fi ;;
    esac
  done
  if [ -z "$vm_arg" ] && [ -n "${SECONDBRAIN_VMID:-}" ]; then
    vm_arg="$SECONDBRAIN_VMID"
  fi
  validate_vmid "$vm_arg" || exit 2
  local vm
  vm="$(resolve_ctid "$vm_arg")" || exit 1
  collect_host_checks "$vm" "$mode"
  if [ -n "$json_flag" ]; then
    run_ctl "$vm" "$mode" --json
  else
    run_ctl "$vm" "$mode"
  fi
  exit $?
}

cmd_simple_vm() {
  local sub="$1"
  shift
  parse_simple_vm_args "$@"
  local vm
  vm="$(resolve_ctid "$SIMPLE_VM_ARG")" || exit 1
  run_ctl "$vm" "$sub"
  exit $?
}

cmd_passwd() {
  local vm_arg="" pw="$NEW_PASS"
  while [ $# -gt 0 ]; do
    case "$1" in
      --password)
        [ $# -ge 2 ] || { err "--password braucht einen Wert"; exit 2; }
        pw="$2"; shift 2 ;;
      --password=*) pw="${1#*=}"; shift ;;
      --vmid)
        [ $# -ge 2 ] || { err "--vmid braucht eine ID"; exit 2; }
        vm_arg="$2"; shift 2 ;;
      --vmid=*) vm_arg="${1#*=}"; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) err "Unbekannte Option: $1"; exit 2 ;;
      *)
        if [ -z "$vm_arg" ]; then
          vm_arg="$1"; shift
        else
          err "Zu viele Argumente."; exit 2
        fi ;;
    esac
  done
  if [ -z "$vm_arg" ] && [ -n "${SECONDBRAIN_VMID:-}" ]; then
    vm_arg="$SECONDBRAIN_VMID"
  fi
  validate_vmid "$vm_arg" || exit 2
  NEW_PASS="$pw"
  local vm
  vm="$(resolve_ctid "$vm_arg")" || exit 1
  run_ctl "$vm" passwd
  exit $?
}

cmd_device() {
  local sub="${1:-}"
  [ $# -gt 0 ] && shift || true
  case "$sub" in
    list)
      local vm_arg="" vm
      while [ $# -gt 0 ]; do
        case "$1" in
          --vmid)
            [ $# -ge 2 ] || { err "--vmid braucht eine ID"; exit 2; }
            vm_arg="$2"; shift 2 ;;
          --vmid=*) vm_arg="${1#*=}"; shift ;;
          -h|--help) usage; exit 0 ;;
          -*) err "Unbekannte Option: $1"; exit 2 ;;
          *)
            if [ -z "$vm_arg" ]; then vm_arg="$1"; shift; else err "Zu viele Argumente."; exit 2; fi ;;
        esac
      done
      if [ -z "$vm_arg" ] && [ -n "${SECONDBRAIN_VMID:-}" ]; then vm_arg="$SECONDBRAIN_VMID"; fi
      validate_vmid "$vm_arg" || exit 2
      vm="$(resolve_ctid "$vm_arg")" || exit 1
      run_ctl "$vm" device list
      exit $?
      ;;
    add|approve)
      local id="" name="" vault="" vm_arg=""
      while [ $# -gt 0 ]; do
        case "$1" in
          --name)
            [ $# -ge 2 ] || { err "--name braucht einen Wert"; exit 2; }
            name="$2"; shift 2 ;;
          --name=*) name="${1#*=}"; shift ;;
          --vault)
            [ $# -ge 2 ] || { err "--vault braucht einen Wert"; exit 2; }
            vault="$2"; shift 2 ;;
          --vault=*) vault="${1#*=}"; shift ;;
          --vmid)
            [ $# -ge 2 ] || { err "--vmid braucht eine ID"; exit 2; }
            vm_arg="$2"; shift 2 ;;
          --vmid=*) vm_arg="${1#*=}"; shift ;;
          -h|--help) usage; exit 0 ;;
          -*)
            err "Unbekannte Option: $1"; exit 2 ;;
          *)
            if [ -z "$id" ]; then
              id="$1"; shift
            elif [ -z "$vm_arg" ]; then
              vm_arg="$1"; shift
            else
              err "Zu viele Argumente."; exit 2
            fi ;;
        esac
      done
      [ -n "$id" ] || { err "Device-ID fehlt."; exit 2; }
      id="$(printf '%s' "$id" | tr '[:lower:]' '[:upper:]')"
      if ! valid_device_id "$id"; then
        err "Ungueltige Device-ID: '$id' (Format: 8 Gruppen aus 7 Zeichen)."
        exit 2
      fi
      case "$vault" in
        work|private|both) ;;
        "") err "Bitte --vault work|private|both angeben."; exit 2 ;;
        *) err "Ungueltiger Vault: '$vault' (work|private|both)"; exit 2 ;;
      esac
      if [ -z "$vm_arg" ] && [ -n "${SECONDBRAIN_VMID:-}" ]; then vm_arg="$SECONDBRAIN_VMID"; fi
      validate_vmid "$vm_arg" || exit 2
      local vm
      vm="$(resolve_ctid "$vm_arg")" || exit 1
      run_ctl "$vm" device "$sub" "$id" --name "$name" --vault "$vault"
      exit $?
      ;;
    remove)
      local id="" vm_arg="" vm
      while [ $# -gt 0 ]; do
        case "$1" in
          --vmid)
            [ $# -ge 2 ] || { err "--vmid braucht eine ID"; exit 2; }
            vm_arg="$2"; shift 2 ;;
          --vmid=*) vm_arg="${1#*=}"; shift ;;
          -h|--help) usage; exit 0 ;;
          -*) err "Unbekannte Option: $1"; exit 2 ;;
          *)
            if [ -z "$id" ]; then id="$1"; shift
            elif [ -z "$vm_arg" ]; then vm_arg="$1"; shift
            else err "Zu viele Argumente."; exit 2; fi ;;
        esac
      done
      [ -n "$id" ] || { err "Device-ID fehlt."; exit 2; }
      id="$(printf '%s' "$id" | tr '[:lower:]' '[:upper:]')"
      if ! valid_device_id "$id"; then
        err "Ungueltige Device-ID: '$id'."
        exit 2
      fi
      if [ -z "$vm_arg" ] && [ -n "${SECONDBRAIN_VMID:-}" ]; then vm_arg="$SECONDBRAIN_VMID"; fi
      validate_vmid "$vm_arg" || exit 2
      vm="$(resolve_ctid "$vm_arg")" || exit 1
      run_ctl "$vm" device remove "$id"
      exit $?
      ;;
    ""|-h|--help|help)
      usage
      exit 0 ;;
    *)
      err "Unbekannter device-Befehl: $sub (list|add|approve|remove)"
      exit 2 ;;
  esac
}

cmd_mode_sub() {
  local kind="$1"
  shift
  local sub="" vm_arg="" allow
  case "$kind" in
    agent) allow="status enable disable" ;;
    tls) allow="status on off" ;;
    *) err "Interner Fehler: $kind"; exit 2 ;;
  esac
  while [ $# -gt 0 ]; do
    case "$1" in
      --vmid)
        [ $# -ge 2 ] || { err "--vmid braucht eine ID"; exit 2; }
        vm_arg="$2"; shift 2 ;;
      --vmid=*) vm_arg="${1#*=}"; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) err "Unbekannte Option: $1"; exit 2 ;;
      *)
        if [ -z "$sub" ] && printf '%s\n' $allow | grep -qxF -- "$1"; then
          sub="$1"; shift
        elif [ -z "$vm_arg" ]; then
          vm_arg="$1"; shift
        else
          err "Unerwartetes Argument: $1"; exit 2
        fi ;;
    esac
  done
  [ -n "$sub" ] || sub="status"
  if [ -z "$vm_arg" ] && [ -n "${SECONDBRAIN_VMID:-}" ]; then vm_arg="$SECONDBRAIN_VMID"; fi
  validate_vmid "$vm_arg" || exit 2
  local vm
  vm="$(resolve_ctid "$vm_arg")" || exit 1
  run_ctl "$vm" "$kind" "$sub"
  exit $?
}

cmd_backup() {
  local vm_arg="" storage=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --storage)
        [ $# -ge 2 ] || { err "--storage braucht einen Wert"; exit 2; }
        storage="$2"; shift 2 ;;
      --storage=*) storage="${1#*=}"; shift ;;
      --vmid)
        [ $# -ge 2 ] || { err "--vmid braucht eine ID"; exit 2; }
        vm_arg="$2"; shift 2 ;;
      --vmid=*) vm_arg="${1#*=}"; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) err "Unbekannte Option: $1"; exit 2 ;;
      *)
        if [ -z "$vm_arg" ]; then vm_arg="$1"; shift; else err "Zu viele Argumente."; exit 2; fi ;;
    esac
  done
  if [ -z "$vm_arg" ] && [ -n "${SECONDBRAIN_VMID:-}" ]; then vm_arg="$SECONDBRAIN_VMID"; fi
  validate_vmid "$vm_arg" || exit 2
  local vm
  vm="$(resolve_ctid "$vm_arg")" || exit 1
  if ! command -v vzdump >/dev/null 2>&1; then
    err "vzdump nicht gefunden - laeuft das auf einem Proxmox-VE-Host?"
    exit 1
  fi
  if ! pct status "$vm" >/dev/null 2>&1; then
    err "Container $vm existiert nicht."
    exit 1
  fi
  local args=("$vm" --mode snapshot --compress zstd)
  if [ -n "$storage" ]; then
    args+=(--storage "$storage")
  fi
  info "Starte Proxmox-Backup fuer Container $vm (vzdump --mode snapshot --compress zstd${storage:+ --storage $storage}) ..."
  local rc
  vzdump "${args[@]}"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '[ OK ] Backup abgeschlossen.\n'
  else
    err "vzdump fehlgeschlagen (Exit $rc)."
  fi
  exit "$rc"
}

cmd_update() {
  local vm_arg=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --vmid)
        [ $# -ge 2 ] || { err "--vmid braucht eine ID"; exit 2; }
        vm_arg="$2"; shift 2 ;;
      --vmid=*) vm_arg="${1#*=}"; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) err "Unbekannte Option: $1"; exit 2 ;;
      *)
        if [ -z "$vm_arg" ]; then vm_arg="$1"; shift; else err "Zu viele Argumente."; exit 2; fi ;;
    esac
  done
  if [ -z "$vm_arg" ] && [ -n "${SECONDBRAIN_VMID:-}" ]; then vm_arg="$SECONDBRAIN_VMID"; fi
  validate_vmid "$vm_arg" || exit 2
  local vm
  vm="$(resolve_ctid "$vm_arg")" || exit 1
  local tmp downloaded=0 i
  tmp="$(mktemp)"
  TMPFILES+=("$tmp")
  for i in 1 2 3; do
    if command -v curl >/dev/null 2>&1; then
      if curl -fsSL --max-time 30 "$INSTALLER_URL" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        downloaded=1
        break
      fi
    elif command -v wget >/dev/null 2>&1; then
      if wget -qO "$tmp" --timeout=30 "$INSTALLER_URL" 2>/dev/null && [ -s "$tmp" ]; then
        downloaded=1
        break
      fi
    else
      err "Weder curl noch wget gefunden."
      exit 1
    fi
    warn "Download des Installers fehlgeschlagen (Versuch $i/3) ..."
    sleep 2
  done
  if [ "$downloaded" != "1" ]; then
    err "Installer konnte nicht geladen werden: $INSTALLER_URL"
    exit 1
  fi
  info "Starte Installer-Update fuer Container $vm ..."
  bash "$tmp" --update "$vm" --non-interactive
  exit $?
}

main() {
  local cmd="${1:-}"
  if [ $# -gt 0 ]; then
    shift
  fi
  case "$cmd" in
    ""|-h|--help|help)
      usage
      exit 0 ;;
    -V|--version)
      printf 'SecondBrain Host-CLI v%s\n' "$CLI_VERSION"
      exit 0 ;;
    status|doctor)
      require_pve
      cmd_status "$cmd" "$@" ;;
    info|pending|rescan|pair)
      require_pve
      cmd_simple_vm "$cmd" "$@" ;;
    passwd)
      require_pve
      cmd_passwd "$@" ;;
    device)
      require_pve
      cmd_device "$@" ;;
    agent|tls)
      require_pve
      cmd_mode_sub "$cmd" "$@" ;;
    backup)
      require_pve
      cmd_backup "$@" ;;
    update)
      require_pve
      cmd_update "$@" ;;
    *)
      err "Unbekannter Befehl: $cmd"
      usage >&2
      exit 2 ;;
  esac
}

main "$@"
