#!/usr/bin/env bash
# =====================================================================
#  SecondBrain Installer fuer Proxmox VE
#  Obsidian Vaults + Syncthing nach dem LLM-Wiki-Pattern (Karpathy)
#  Work und Private werden als zwei getrennte Vaults gefuehrt.
#
#  Repo: https://github.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox
#
#  Ausfuehren (auf dem Proxmox-Host, als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/main/install-obsidian-llm-wiki.sh)"
#  Update eines bestehenden Containers:
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/main/install-obsidian-llm-wiki.sh)" _ --update 105
# =====================================================================
# shellcheck disable=SC1090

INSTALLER_VERSION="3.2.0"
RAW_INSTALL_URL="https://raw.githubusercontent.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/main/install-obsidian-llm-wiki.sh"
INNER_URL="${SECONDBRAIN_INNER_URL:-https://raw.githubusercontent.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/main/setup-inner.sh}"
CTL_URL="${SECONDBRAIN_CTL_URL:-https://raw.githubusercontent.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/main/secondbrain-ctl.sh}"
CLI_URL="${SECONDBRAIN_CLI_URL:-https://raw.githubusercontent.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/main/secondbrain-cli.sh}"

set -Eeuo pipefail

# ---------------------------------------------------------------------
# Farben / Ausgaben
# ---------------------------------------------------------------------
GREEN=$'\e[32m'
RED=$'\e[31m'
YELLOW=$'\e[33m'
BLUE=$'\e[36m'
RESET=$'\e[0m'

msg_info()  { printf '%s[INFO]%s %s\n' "$BLUE" "$RESET" "$*"; }
msg_ok()    { printf '%s[ OK ]%s %s\n' "$GREEN" "$RESET" "$*"; }
msg_warn()  { printf '%s[WARN]%s %s\n' "$YELLOW" "$RESET" "$*"; }
msg_error() { printf '%s[FEHLER]%s %s\n' "$RED" "$RESET" "$*" >&2; }

# ---------------------------------------------------------------------
# Globale Zustandsvariablen
# ---------------------------------------------------------------------
PHASE="Start"
DEBUG=0
UPDATE_MODE=0
NONINTERACTIVE=0
INNER_FILE=""
INNER_SCRIPT=""
CTL_SCRIPT=""
HOST_CLI_SCRIPT=""
CLI_VMID=""
CREATED_CT=0

VM_ID=""
HOSTNAME="secondbrain"
BRIDGE=""
CT_IP_ADDR=""
CT_GATEWAY=""
CT_NAMESERVER=""
DISK_GB=""
RAM_MB=""
CPU_CORES=""
SSH_KEY=""
SYNC_GUI_USER="syncthing"
SYNC_GUI_PASS=""
SYNC_PASS_GENERATED=0
TEMPLATE_VOL=""
TIMEZONE=""
SPACE_NOTE=""

BACKTITLE="SecondBrain Installer v${INSTALLER_VERSION}"
CLEANUP_FILES=()

add_cleanup() { CLEANUP_FILES+=("$1"); }
cleanup_files() {
  local f
  for f in ${CLEANUP_FILES[@]+"${CLEANUP_FILES[@]}"}; do
    [ -n "$f" ] && rm -f "$f" 2>/dev/null || true
  done
}

on_error() {
  local rc="$1" line="$2" cmd="$3"
  trap - ERR
  msg_error "Abgebrochen in Phase '${PHASE}' (Zeile $line, Exit-Code $rc)"
  msg_error "Befehl: $cmd"
  if [ "$CREATED_CT" = "1" ] && [ -n "${VM_ID:-}" ]; then
    msg_warn "Container $VM_ID wurde angelegt, aber nicht fertig eingerichtet."
    msg_warn "Erneut einrichten:  Installer mit --update $VM_ID starten (oder erneut starten und Update waehlen)."
  fi
  exit "$rc"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR
trap cleanup_files EXIT

header() {
  if [ -t 1 ]; then
    clear 2>/dev/null || true
  fi
  cat <<"EOF"
==========================================================
  SecondBrain Installer (LLM-Wiki-Pattern nach Karpathy)
  Obsidian-Vaults + Syncthing auf Proxmox VE (LXC)
  Work & Private - getrennte Vaults
==========================================================
EOF
  msg_info "Installer-Version: ${INSTALLER_VERSION}"
}

usage() {
  cat <<EOF
SecondBrain Installer fuer Proxmox VE (v${INSTALLER_VERSION})

Legt einen unprivilegierten LXC-Container mit Syncthing und zwei
Obsidian-Vaults (work / private) nach dem LLM-Wiki-Pattern an.

Aufruf:
  install-obsidian-llm-wiki.sh [OPTIONEN]

Optionen:
  (ohne Optionen)       Interaktive Installation per whiptail-Dialoge
  --update [VMID]       Bestehenden Container aktualisieren (Skripte, Cron,
                        fehlende Schema-Dateien, Rechte). Ohne VMID wird
                        interaktiv ein Container gewaehlt (oder CT_ID genutzt).
  --non-interactive     Keine Dialoge; Werte aus Umgebungsvariablen/Defaults
  --debug               Bash-Trace aktivieren (set -x)
  --inner-file PFAD     Lokales setup-inner.sh verwenden (Entwicklung/Test)
  -V, --version         Version anzeigen
  -h, --help            Diese Hilfe

Umgebungsvariablen fuer --non-interactive (alle optional):
  CT_ID=100             Container-ID (Default: naechste freie ID)
  CT_HOSTNAME=sb        Hostname (Default: secondbrain)
  CT_BRIDGE=vmbr0       Netzwerk-Bridge (Default: erkannte vmbr)
  CT_IP=dhcp            IP/CIDR oder dhcp (Default: dhcp)
  CT_GW=192.168.1.1     Gateway (nur bei statischer IP)
  CT_NS=1.1.1.1         Nameserver (nur bei statischer IP, Default 1.1.1.1)
  CT_STORAGE=local-lvm  Storage fuer rootfs (Default: Thin-Pool bevorzugt)
  CT_TEMPLATE=auto      Debian-Template: auto (13, dann 12), debian-13, debian-12
  CT_DISK=16G           Disk-Groesse in ganzen GB, 4-10000 (Default: 16G)
  CT_RAM=2048           RAM in MB, 512-131072 (Default: 2048)
  CT_CORES=2            CPU-Cores, 1-64 (Default: 2)
  CT_SSH_KEY=           Pfad zum oeffentlichen SSH-Key auf dem Host (optional)
  CT_TIMEZONE=Europe/Berlin  Zeitzone (Default: Zeitzone des Hosts)
  SYNC_USER=syncthing   Benutzername fuer das Syncthing-Web-UI
  SYNC_PASS=...         Passwort fuers Web-UI (leer = zufaellig generiert)
  CT_ID=105 --update    Update eines bestehenden Containers

Beispiele:
  # Interaktiv (Standard)
  bash -c "\$(wget -qLO - ${RAW_INSTALL_URL})"

  # Automatisiert (DHCP, Defaults, naechste freie VMID)
  CT_ID=105 CT_IP=dhcp SYNC_PASS=geheim \\
    bash -c "\$(wget -qLO - ${RAW_INSTALL_URL})" _ --non-interactive

  # Update eines bestehenden Containers
  bash -c "\$(wget -qLO - ${RAW_INSTALL_URL})" _ --update 105

Host-CLI (wird bei Installation/Update nach /usr/local/bin/secondbrain installiert):
  secondbrain status [VMID]    Kurzer Gesundheitscheck (inkl. Host-Speicher)
  secondbrain doctor [VMID]    Ausfuehrlicher Check mit Details + Backup-Job
  secondbrain info [VMID]      Zugangsdaten, Device-ID, Folder, Version
  secondbrain pair [VMID]      Pairing-Anleitung
  secondbrain device ...       Geraete hinzufuegen/entfernen/freigeben
  secondbrain pending|rescan   Pending-Inbox/Rescan sofort
  secondbrain passwd [VMID]    Web-UI-Passwort neu setzen
  secondbrain backup [VMID]    vzdump-Snapshot
  secondbrain update [VMID]    Installer-Update
EOF
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      -V|--version)
        printf 'SecondBrain Installer v%s\n' "$INSTALLER_VERSION"
        exit 0
        ;;
      --debug)
        DEBUG=1
        shift
        ;;
      --update|-u)
        UPDATE_MODE=1
        shift
        ;;
      --update=*)
        UPDATE_MODE=1
        CLI_VMID="${1#*=}"
        shift
        ;;
      --non-interactive|-n)
        NONINTERACTIVE=1
        shift
        ;;
      --inner-file)
        if [ $# -lt 2 ]; then
          msg_error "--inner-file braucht einen Pfad."
          exit 2
        fi
        INNER_FILE="$2"
        shift 2
        ;;
      --inner-file=*)
        INNER_FILE="${1#*=}"
        shift
        ;;
      --)
        shift
        break
        ;;
      -*)
        msg_error "Unbekannte Option: $1"
        echo
        usage
        exit 2
        ;;
      *)
        if [ "$UPDATE_MODE" = "1" ] && [ -z "$CLI_VMID" ]; then
          CLI_VMID="$1"
          shift
        else
          msg_error "Unerwartetes Argument: $1"
          echo
          usage
          exit 2
        fi
        ;;
    esac
  done
}

# ---------------------------------------------------------------------
# Pruefungen
# ---------------------------------------------------------------------
root_check() {
  if [ "$(id -u)" -ne 0 ]; then
    msg_error "Bitte als root ausfuehren (z.B. sudo -i)."
    exit 1
  fi
}

check_pve() {
  local missing=() c
  for c in pveversion pct pvesh pvesm pveam qm; do
    if ! command -v "$c" >/dev/null 2>&1; then
      missing+=("$c")
    fi
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    msg_error "Dieses Script muss direkt auf dem Proxmox-Host laufen (fehlt: ${missing[*]})."
    exit 1
  fi
  msg_ok "Proxmox VE erkannt: $(pveversion 2>/dev/null | awk '{print $1}' || true)"
}

ensure_whiptail() {
  if command -v whiptail >/dev/null 2>&1; then
    return 0
  fi
  msg_info "whiptail fehlt - installiere Paket ..."
  if ! apt-get update -qq >/dev/null 2>&1 || ! apt-get install -y -qq whiptail >/dev/null 2>&1; then
    msg_error "whiptail konnte nicht installiert werden. Alternativ: --non-interactive mit Umgebungsvariablen."
    exit 1
  fi
  msg_ok "whiptail installiert."
}

# ---------------------------------------------------------------------
# Kleine Helfer / Validierung
# ---------------------------------------------------------------------
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

abort_user() {
  msg_error "Abbruch durch Benutzer."
  exit 1
}

gen_password() {
  LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16 || true
}

valid_vmid() {
  local v="$1"
  case "$v" in
    ''|*[!0-9]*)
      printf '%s' "Die Container-ID darf nur Ziffern enthalten."
      return 1
      ;;
  esac
  if [ "$((10#$v))" -lt 100 ] || [ "$((10#$v))" -gt 999999999 ]; then
    printf '%s' "Die Container-ID muss zwischen 100 und 999999999 liegen."
    return 1
  fi
  return 0
}

valid_ipv4() {
  local ip="$1" o
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  local parts=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}")
  for o in "${parts[@]}"; do
    o=$((10#$o))
    [ "$o" -le 255 ] || return 1
  done
  return 0
}

valid_ct_ip() {
  local v="$1" ip prefix
  case "$v" in
    ''|dhcp)
      return 0
      ;;
  esac
  if [[ "$v" == */* ]]; then
    ip="${v%%/*}"
    prefix="${v##*/}"
    if valid_ipv4 "$ip" && [[ "$prefix" =~ ^[0-9]{1,2}$ ]] \
        && [ "$((10#$prefix))" -ge 1 ] && [ "$((10#$prefix))" -le 32 ]; then
      return 0
    fi
    printf '%s' "Ungueltige IP/CIDR: $v (Beispiel: 192.168.1.100/24)."
    return 1
  fi
  printf '%s' "Statische IP bitte in CIDR-Notation angeben (z.B. 192.168.1.100/24) oder 'dhcp'."
  return 1
}

valid_gw_or_empty() {
  local v="$1"
  [ -z "$v" ] && return 0
  if valid_ipv4 "$v"; then
    return 0
  fi
  printf '%s' "Ungueltiges Gateway: $v (IPv4 erwartet, z.B. 192.168.1.1)."
  return 1
}

valid_ns_or_empty() {
  local v="$1"
  [ -z "$v" ] && return 0
  if valid_ipv4 "$v"; then
    return 0
  fi
  printf '%s' "Ungueltiger Nameserver: $v (IPv4 erwartet, z.B. 1.1.1.1)."
  return 1
}

valid_hostname() {
  local v="$1"
  if [[ ! "$v" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
    printf '%s' "Ungueltiger Hostname: '$v' (nur a-z, 0-9 und Bindestrich; nicht am Anfang/Ende; max. 63 Zeichen)."
    return 1
  fi
  return 0
}

valid_bridge() {
  local v="$1" avail c
  if [ -z "$v" ] || [[ ! "$v" =~ ^[A-Za-z0-9._-]{1,15}$ ]]; then
    printf '%s' "Ungueltiger Bridge-Name: '$v' (max. 15 Zeichen: a-z, 0-9, . _ -)."
    return 1
  fi
  if ! ip link show dev "$v" >/dev/null 2>&1; then
    avail=""
    for c in /sys/class/net/vmbr*; do
      if [ -e "$c" ]; then
        avail+="$(basename "$c") "
      fi
    done
    printf '%s' "Bridge '$v' existiert nicht.${avail:+ Verfuegbar: ${avail% }}"
    return 1
  fi
  return 0
}

valid_disk_size() {
  local s="$1" n
  if [[ "$s" =~ ^([0-9]+)[Gg]?$ ]]; then
    n=$((10#${BASH_REMATCH[1]}))
    if [ "$n" -ge 4 ] && [ "$n" -le 10000 ]; then
      return 0
    fi
  fi
  printf '%s' "Ungueltige Disk-Groesse: '$s' (ganze GB zwischen 4G und 10000G, z.B. 16G; M/K werden nicht unterstuetzt)."
  return 1
}

disk_to_gb() {
  local s="$1"
  s="${s%[Gg]}"
  printf '%s' "$((10#$s))"
}

valid_ram() {
  local v="$1"
  if [[ ! "$v" =~ ^[0-9]+$ ]] || [ "$((10#$v))" -lt 512 ] || [ "$((10#$v))" -gt 131072 ]; then
    printf '%s' "RAM muss eine ganze Zahl zwischen 512 und 131072 MB sein."
    return 1
  fi
  return 0
}

valid_cores() {
  local v="$1"
  if [[ ! "$v" =~ ^[0-9]+$ ]] || [ "$((10#$v))" -lt 1 ] || [ "$((10#$v))" -gt 64 ]; then
    printf '%s' "CPU-Cores muessen eine ganze Zahl zwischen 1 und 64 sein."
    return 1
  fi
  return 0
}

valid_sshkey() {
  local v="$1"
  [ -z "$v" ] && return 0
  if [ ! -f "$v" ] || [ ! -r "$v" ]; then
    printf '%s' "SSH-Key-Datei nicht gefunden oder nicht lesbar: $v"
    return 1
  fi
  return 0
}

valid_sync_user() {
  local v="$1"
  if [[ ! "$v" =~ ^[A-Za-z0-9._-]{1,32}$ ]]; then
    printf '%s' "Web-UI-Benutzer: 1-32 Zeichen, nur A-Z a-z 0-9 . _ -"
    return 1
  fi
  return 0
}

must_valid() {
  local validator="$1" value="$2" err
  if ! err="$("$validator" "$value")"; then
    msg_error "${err:-Ungueltiger Wert: $value}"
    exit 1
  fi
}

# ---------------------------------------------------------------------
# whiptail-Helfer
# ---------------------------------------------------------------------
wt_input() {
  whiptail --backtitle "$BACKTITLE" --title "$1" --inputbox "$2" 14 74 "${3:-}" 3>&1 1>&2 2>&3
}

wt_msgbox() {
  whiptail --backtitle "$BACKTITLE" --title "$1" --msgbox "$2" 14 74 || true
}

wt_yesno() {
  whiptail --backtitle "$BACKTITLE" --title "$1" --yesno "$2" 16 78
}

prompt_valid() {
  local title="$1" text="$2" default="$3" validator="$4" outvar="$5"
  local val err
  while true; do
    if ! val="$(wt_input "$title" "$text" "$default")"; then
      abort_user
    fi
    val="$(trim "$val")"
    if err="$("$validator" "$val")"; then
      printf -v "$outvar" '%s' "$val"
      return 0
    fi
    wt_msgbox "Ungueltige Eingabe" "$err"
  done
}

ask_hostname() {
  local def="$1" val err
  while true; do
    if ! val="$(wt_input "Hostname" $'Hostname des Containers\n(nur a-z, 0-9 und Bindestrich):' "$def")"; then
      abort_user
    fi
    val="$(lower "$(trim "$val")")"
    if err="$(valid_hostname "$val")"; then
      HOSTNAME="$val"
      return 0
    fi
    wt_msgbox "Ungueltige Eingabe" "$err"
  done
}

# ---------------------------------------------------------------------
# Proxmox-Erkennung
# ---------------------------------------------------------------------
default_vmid() {
  local id
  id="$(pvesh get /cluster/nextid 2>/dev/null | tr -cd '0-9' || true)"
  [ -n "$id" ] || id="100"
  printf '%s' "$id"
}

detect_bridge() {
  local c
  if [ -e /sys/class/net/vmbr0 ]; then
    printf '%s' "vmbr0"
    return 0
  fi
  for c in /sys/class/net/vmbr*; do
    if [ -e "$c" ]; then
      basename "$c"
      return 0
    fi
  done
  printf '%s' "vmbr0"
}

valid_timezone() {
  local tz="$1"
  case "$tz" in
    ""|*..*|/*|*/|*[!A-Za-z0-9_+./-]*) return 1 ;;
  esac
  [[ "$tz" =~ ^[A-Za-z0-9_+.-]+(/[A-Za-z0-9_+.-]+)*$ ]]
}

detect_host_timezone() {
  local tz=""
  if command -v timedatectl >/dev/null 2>&1; then
    tz="$(timedatectl show -p Timezone --value 2>/dev/null | tr -d '[:space:]' || true)"
    if [ -z "$tz" ]; then
      tz="$(timedatectl 2>/dev/null | awk -F': ' '/Time zone:/{print $2; exit}' | awk '{print $1}' || true)"
    fi
  fi
  if [ -z "$tz" ] && [ -r /etc/timezone ]; then
    tz="$(tr -d '[:space:]' < /etc/timezone || true)"
  fi
  printf '%s' "$tz"
}

prepare_timezone() {
  local tz=""
  if [ -n "${CT_TIMEZONE:-}" ]; then
    tz="$(trim "$CT_TIMEZONE")"
    if ! valid_timezone "$tz"; then
      msg_error "Ungueltige Zeitzone: '$CT_TIMEZONE' (Beispiel: Europe/Berlin)."
      exit 1
    fi
  else
    tz="$(detect_host_timezone)"
    if [ -z "$tz" ]; then
      tz="Europe/Berlin"
      msg_warn "Host-Zeitzone nicht ermittelbar - verwende $tz."
    elif ! valid_timezone "$tz"; then
      msg_warn "Host-Zeitzone '$tz' sieht ungewoehnlich aus - verwende Europe/Berlin."
      tz="Europe/Berlin"
    fi
  fi
  TIMEZONE="$tz"
  msg_info "Zeitzone: $TIMEZONE"
}

# Aktive rootdir-Storages, Thin-Pools zuerst; Ausgabe: prio<TAB>name<TAB>type<TAB>avail<TAB>pct
rootdir_storages() {
  pvesm status -content rootdir 2>/dev/null | awk 'NR>1 && $3=="active" {
    p = 9
    if ($2 == "lvmthin") p = 1
    else if ($2 == "zfspool") p = 2
    else if ($2 == "btrfs") p = 3
    else if ($2 == "dir" && $1 != "local") p = 4
    else if ($2 == "dir") p = 7
    else p = 6
    printf "%d\t%s\t%s\t%s\t%s\n", p, $1, $2, $6, $7
  }' | sort -t$'\t' -k1,1n -k2,2 || true
}

detect_storage() {
  rootdir_storages | head -n1 | cut -f2
}

storage_available() {
  rootdir_storages | cut -f2 | grep -qxF -- "$1"
}

storage_available_kib() {
  rootdir_storages | awk -F'\t' -v n="$1" '$2 == n { print $4; exit }'
}

ask_storage() {
  local name type avail pct first="" val avail_gb
  local entries=()
  while IFS=$'\t' read -r _ name type avail pct; do
    [ -n "$name" ] || continue
    avail="${avail:-0}"
    if [[ "$avail" =~ ^[0-9]+$ ]]; then
      avail_gb=$((avail / 1048576))
    else
      avail_gb=0
    fi
    entries+=("$name" "$type, ${avail_gb} GiB frei (${pct:-?})")
    [ -n "$first" ] || first="$name"
  done < <(rootdir_storages)

  if [ "${#entries[@]}" -eq 0 ]; then
    msg_error "Kein aktiver Storage mit Content 'rootdir' gefunden."
    msg_error "Bitte in Proxmox unter Datacenter -> Storage einen Storage mit Content 'Container' (rootdir) aktivieren."
    exit 1
  fi
  if [ "${#entries[@]}" -eq 2 ]; then
    CT_STORAGE="$first"
    msg_info "Storage: $first (einziger aktiver rootdir-Storage)"
    return 0
  fi
  if ! val="$(whiptail --backtitle "$BACKTITLE" --title "Storage" --default-item "$first" \
      --menu $'Storage fuer die Container-Disk waehlen\n(Thin-Pools werden bevorzugt):' \
      18 78 10 "${entries[@]}" 3>&1 1>&2 2>&3)"; then
    abort_user
  fi
  CT_STORAGE="$val"
}

vm_exists() {
  qm status "$1" >/dev/null 2>&1
}

container_exists() {
  pct status "$1" >/dev/null 2>&1
}

# ---------------------------------------------------------------------
# Eingaben: interaktiv
# ---------------------------------------------------------------------
collect_interactive() {
  local raw err p2 bridge_default summary avail_kib avail_gib
  bridge_default="$(detect_bridge)"

  while true; do
    prompt_valid "Container-ID" \
      $'Container-ID (VMID):\n\nBereits vorhandene Container werden zum Update angeboten.' \
      "$(default_vmid)" valid_vmid raw
    VM_ID="$raw"
    if vm_exists "$VM_ID"; then
      wt_msgbox "Container-ID belegt" "Die VMID $VM_ID ist bereits durch eine VM belegt. Bitte eine andere ID waehlen."
      continue
    fi
    if container_exists "$VM_ID"; then
      if wt_yesno "Container existiert" \
        "Container $VM_ID existiert bereits.\n\nDiesen Container aktualisieren?\n(Nein = andere Container-ID waehlen)"; then
        run_update_flow "$VM_ID" no-confirm
        exit 0
      fi
      continue
    fi
    break
  done

  ask_hostname "secondbrain"

  prompt_valid "Netzwerk-Bridge" \
    $'Netzwerk-Bridge des Containers:\n(z.B. vmbr0)' \
    "$bridge_default" valid_bridge BRIDGE

  prompt_valid "IP-Adresse" \
    $'IP-Adresse + CIDR des Containers\n(leer oder "dhcp" = DHCP):\n\nBeispiel: 192.168.1.100/24' \
    "dhcp" valid_ct_ip CT_IP_ADDR
  [ -n "$CT_IP_ADDR" ] || CT_IP_ADDR="dhcp"
  CT_GATEWAY=""
  CT_NAMESERVER=""
  if [ "$CT_IP_ADDR" != "dhcp" ]; then
    prompt_valid "Gateway" \
      $'Gateway (z.B. 192.168.1.1):\n\nLeer = kein Gateway (nur lokales Netz erreichbar).' \
      "" valid_gw_or_empty CT_GATEWAY
    prompt_valid "Nameserver" \
      $'Nameserver (z.B. 1.1.1.1):\n\nLeer = kein Nameserver.' \
      "1.1.1.1" valid_ns_or_empty CT_NAMESERVER
  fi

  while true; do
    ask_storage

    prompt_valid "Disk" \
      $'Disk-Groesse in GB (ganze Zahl, z.B. 16G):\n\nMinimum: 4G' \
      "16G" valid_disk_size raw
    DISK_GB="$(disk_to_gb "$raw")"

    SPACE_NOTE=""
    avail_kib="$(storage_available_kib "$CT_STORAGE")"
    if [[ "$avail_kib" =~ ^[0-9]+$ ]] && [ $((DISK_GB * 1048576)) -gt "$avail_kib" ]; then
      avail_gib=$((avail_kib / 1048576))
      if ! wt_yesno "Wenig Speicherplatz" \
        "Storage '$CT_STORAGE' hat nur ${avail_gib} GiB frei,\nangefragt sind ${DISK_GB}G.\n\nThin-Provisioning kann trotzdem funktionieren -\nbeim Volllaufen des Storage kann der Container\njedoch stoppen.\n\nTrotzdem fortfahren?\n(Nein = Storage/Disk erneut waehlen)"; then
        continue
      fi
      SPACE_NOTE="Hinweis: Storage '$CT_STORAGE' hat nur ${avail_gib} GiB frei (Disk ${DISK_GB}G, Thin-Provisioning)."
    fi
    break
  done

  prompt_valid "RAM (MB)" \
    $'RAM in MB (512-131072):' \
    "2048" valid_ram RAM_MB
  RAM_MB=$((10#$RAM_MB))

  prompt_valid "CPU-Cores" \
    $'Anzahl CPU-Cores (1-64):' \
    "2" valid_cores CPU_CORES
  CPU_CORES=$((10#$CPU_CORES))

  prompt_valid "SSH-Key (optional)" \
    $'Pfad zum oeffentlichen SSH-Schluessel auf dem Host\n(leer = kein SSH-Key):' \
    "" valid_sshkey SSH_KEY

  prompt_valid "Syncthing-Web-UI User" \
    $'Benutzername fuer das Syncthing-Web-UI:' \
    "syncthing" valid_sync_user SYNC_GUI_USER

  while true; do
    if ! SYNC_GUI_PASS="$(whiptail --backtitle "$BACKTITLE" --title "Syncthing-Web-UI Passwort" \
        --passwordbox $'Passwort fuer das Syncthing-Web-UI:\n\nLeer = zufaelliges Passwort wird generiert.' \
        14 74 "" 3>&1 1>&2 2>&3)"; then
      abort_user
    fi
    if [ -z "$SYNC_GUI_PASS" ]; then
      SYNC_GUI_PASS="$(gen_password)"
      SYNC_PASS_GENERATED=1
      msg_warn "Kein Passwort eingegeben - zufaellig generiert: $SYNC_GUI_PASS"
      break
    fi
    if ! p2="$(whiptail --backtitle "$BACKTITLE" --title "Passwort wiederholen" \
        --passwordbox $'Passwort zur Bestaetigung erneut eingeben:' \
        12 70 "" 3>&1 1>&2 2>&3)"; then
      abort_user
    fi
    if [ "$SYNC_GUI_PASS" = "$p2" ]; then
      break
    fi
    wt_msgbox "Passwoerter unterschiedlich" "Die beiden Passwoerter stimmen nicht ueberein. Bitte erneut eingeben."
  done

  summary="$(printf 'Container-ID: %s\nHostname:     %s\nBridge:       %s\nIP:           %s\nGateway:      %s\nNameserver:   %s\nStorage:      %s\nDisk:         %s GB\nRAM:          %s MB\nCores:        %s\nZeitzone:     %s\nSSH-Key:      %s\nWeb-UI-User:  %s\nPasswort:     %s' \
    "$VM_ID" "$HOSTNAME" "$BRIDGE" "$CT_IP_ADDR" "${CT_GATEWAY:-(keins)}" "${CT_NAMESERVER:-(keiner)}" \
    "$CT_STORAGE" "$DISK_GB" "$RAM_MB" "$CPU_CORES" "$TIMEZONE" "${SSH_KEY:-(keiner)}" "$SYNC_GUI_USER" \
    "$([ "$SYNC_PASS_GENERATED" = "1" ] && echo '(generiert)' || echo '(wie eingegeben)')")"
  if [ -n "$SPACE_NOTE" ]; then
    summary="${summary}"$'\n'"$SPACE_NOTE"
  fi
  if ! whiptail --backtitle "$BACKTITLE" --title "Zusammenfassung" --yesno \
      "${summary}"$'\n\nContainer jetzt anlegen?' 26 78; then
    msg_info "Abgebrochen - es wurde nichts angelegt."
    exit 0
  fi
}

# ---------------------------------------------------------------------
# Eingaben: nicht-interaktiv (Env-Variablen/Defaults)
# ---------------------------------------------------------------------
collect_noninteractive() {
  local disk_raw err avail_kib avail_gib

  VM_ID="${CT_ID:-$(default_vmid)}"
  must_valid valid_vmid "$VM_ID"
  if vm_exists "$VM_ID"; then
    msg_error "VMID $VM_ID ist bereits durch eine VM belegt."
    exit 1
  fi
  if container_exists "$VM_ID"; then
    msg_error "Container $VM_ID existiert bereits. Zum Aktualisieren: --update mit CT_ID=$VM_ID."
    exit 1
  fi

  HOSTNAME="$(lower "${CT_HOSTNAME:-secondbrain}")"
  must_valid valid_hostname "$HOSTNAME"

  BRIDGE="${CT_BRIDGE:-$(detect_bridge)}"
  if ! err="$(valid_bridge "$BRIDGE")"; then
    msg_error "$err"
    exit 1
  fi

  CT_IP_ADDR="${CT_IP:-dhcp}"
  [ -n "$CT_IP_ADDR" ] || CT_IP_ADDR="dhcp"
  must_valid valid_ct_ip "$CT_IP_ADDR"

  CT_GATEWAY=""
  CT_NAMESERVER=""
  if [ "$CT_IP_ADDR" != "dhcp" ]; then
    CT_GATEWAY="${CT_GW:-}"
    must_valid valid_gw_or_empty "$CT_GATEWAY"
    CT_NAMESERVER="${CT_NS:-1.1.1.1}"
    must_valid valid_ns_or_empty "$CT_NAMESERVER"
  fi

  if [ -n "${CT_STORAGE:-}" ]; then
    if ! storage_available "$CT_STORAGE"; then
      msg_error "Storage '$CT_STORAGE' ist nicht aktiv oder erlaubt kein rootdir."
      msg_error "Verfuegbar: $(rootdir_storages | cut -f2 | tr '\n' ' ')"
      exit 1
    fi
  else
    CT_STORAGE="$(detect_storage)"
  fi
  if [ -z "$CT_STORAGE" ]; then
    msg_error "Kein aktiver Storage mit Content 'rootdir' gefunden."
    exit 1
  fi

  disk_raw="${CT_DISK:-16G}"
  must_valid valid_disk_size "$disk_raw"
  DISK_GB="$(disk_to_gb "$disk_raw")"

  SPACE_NOTE=""
  avail_kib="$(storage_available_kib "$CT_STORAGE")"
  if [[ "$avail_kib" =~ ^[0-9]+$ ]] && [ $((DISK_GB * 1048576)) -gt "$avail_kib" ]; then
    avail_gib=$((avail_kib / 1048576))
    msg_warn "Storage '$CT_STORAGE' hat nur ${avail_gib} GiB frei, angefragt sind ${DISK_GB}G (Thin-Provisioning)."
    SPACE_NOTE="Hinweis: Storage '$CT_STORAGE' hat nur ${avail_gib} GiB frei (Disk ${DISK_GB}G, Thin-Provisioning)."
  fi

  RAM_MB="${CT_RAM:-2048}"
  must_valid valid_ram "$RAM_MB"
  RAM_MB=$((10#$RAM_MB))

  CPU_CORES="${CT_CORES:-2}"
  must_valid valid_cores "$CPU_CORES"
  CPU_CORES=$((10#$CPU_CORES))

  SSH_KEY="${CT_SSH_KEY:-}"
  must_valid valid_sshkey "$SSH_KEY"

  SYNC_GUI_USER="${SYNC_USER:-syncthing}"
  must_valid valid_sync_user "$SYNC_GUI_USER"

  SYNC_GUI_PASS="${SYNC_PASS:-}"
  if [ -z "$SYNC_GUI_PASS" ]; then
    SYNC_GUI_PASS="$(gen_password)"
    SYNC_PASS_GENERATED=1
  fi

  msg_info "Erstelle Container $VM_ID ($HOSTNAME) auf $CT_STORAGE mit ${DISK_GB}G Disk, ${RAM_MB} MB RAM, ${CPU_CORES} Cores, Zeitzone $TIMEZONE ..."
}

# ---------------------------------------------------------------------
# Template
# ---------------------------------------------------------------------
template_store_for_download() {
  local st
  st="$(pvesm status -content vztmpl 2>/dev/null \
    | awk 'NR>1 && $3=="active" {print $1}' \
    | { if grep -qxF local; then echo local; else head -n1; fi; } || true)"
  [ -n "$st" ] || st="local"
  printf '%s' "$st"
}

pick_template_name() {
  local arch avail major candidates
  arch="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
  avail="$(pveam available -section system 2>/dev/null || true)"
  if [ -z "$avail" ]; then
    pveam update >/dev/null 2>&1 || true
    avail="$(pveam available -section system 2>/dev/null || true)"
  fi
  [ -n "$avail" ] || return 1

  local pref="${CT_TEMPLATE:-auto}" majors major
  case "$pref" in
    auto|"") majors="13 12" ;;
    debian-13) majors="13" ;;
    debian-12) majors="12" ;;
    *) return 1 ;;
  esac
  for major in $majors; do
    candidates="$(printf '%s\n' "$avail" | awk '{print $NF}' \
      | grep -E "^debian-${major}-standard_[0-9.]+-[0-9]+_${arch}\\.tar\\.(zst|xz)$" \
      | sort -V | tail -n1 || true)"
    if [ -n "$candidates" ]; then
      printf '%s' "$candidates"
      return 0
    fi
  done
  if [ "$pref" = "auto" ] || [ -z "$pref" ]; then
    candidates="$(printf '%s\n' "$avail" | awk '{print $NF}' \
      | grep -E "^debian-[0-9]+-standard_[0-9.]+-[0-9]+_${arch}\\.tar\\.(zst|xz)$" \
      | sort -V | tail -n1 || true)"
    if [ -n "$candidates" ]; then
      printf '%s' "$candidates"
      return 0
    fi
  fi
  return 1
}

prepare_template() {
  local tpl_store tpl_name out
  tpl_store="$(template_store_for_download)"
  if ! tpl_name="$(pick_template_name)"; then
    msg_error "Kein passendes Debian-Template gefunden (pveam available --section system)."
    msg_error "Bitte Internetzugang des Proxmox-Hosts pruefen."
    exit 1
  fi
  if ! pveam list "$tpl_store" 2>/dev/null | grep -qF "$tpl_name"; then
    msg_info "Lade Template $tpl_name nach $tpl_store ..."
    if ! out="$(pveam download "$tpl_store" "$tpl_name" 2>&1)"; then
      msg_error "Template-Download fehlgeschlagen: $tpl_name -> $tpl_store"
      printf '%s\n' "$out" | tail -n 10 | sed 's/^/    /'
      exit 1
    fi
  fi
  if ! pveam list "$tpl_store" 2>/dev/null | grep -qF "$tpl_name"; then
    msg_error "Template $tpl_name ist nach dem Download nicht in Storage '$tpl_store' vorhanden."
    exit 1
  fi
  TEMPLATE_VOL="${tpl_store}:vztmpl/${tpl_name}"
  msg_ok "Template: $TEMPLATE_VOL"
}

# ---------------------------------------------------------------------
# Container anlegen / warten / Setup ausfuehren
# ---------------------------------------------------------------------
create_container() {
  local net_conf tmp_log rc create_out
  local create_args=()

  if [ "$CT_IP_ADDR" = "dhcp" ]; then
    net_conf="name=eth0,bridge=${BRIDGE},ip=dhcp"
  else
    net_conf="name=eth0,bridge=${BRIDGE},ip=${CT_IP_ADDR}"
    if [ -n "$CT_GATEWAY" ]; then
      net_conf+=",gw=${CT_GATEWAY}"
    else
      msg_warn "Kein Gateway angegeben - Container wird ohne Gateway angelegt (nur lokale Netze erreichbar)."
    fi
    if [ -z "$CT_NAMESERVER" ]; then
      msg_warn "Kein Nameserver angegeben - DNS-Aufloesung im Container funktioniert evtl. nicht."
    fi
  fi

  msg_info "Lege Container $VM_ID an (Hostname: $HOSTNAME) ..."
  create_args=("$VM_ID" "$TEMPLATE_VOL"
    --hostname "$HOSTNAME"
    --storage "$CT_STORAGE"
    --rootfs "${CT_STORAGE}:${DISK_GB}"
    --memory "$RAM_MB"
    --cores "$CPU_CORES"
    --net0 "$net_conf"
    --unprivileged 1
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --description "SecondBrain (LLM-Wiki nach Karpathy): Syncthing + Obsidian-Vaults (work/private)")
  if [ -n "$SSH_KEY" ]; then
    create_args+=(--ssh-public-keys "$SSH_KEY")
  fi
  if [ "$CT_IP_ADDR" != "dhcp" ] && [ -n "$CT_NAMESERVER" ]; then
    create_args+=(--nameserver "$CT_NAMESERVER")
  fi

  tmp_log="$(mktemp)"
  add_cleanup "$tmp_log"
  trap - ERR
  set +e
  pct create "${create_args[@]}" >"$tmp_log" 2>&1
  rc=$?
  set -e
  trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR
  if [ "$rc" -ne 0 ]; then
    create_out="$(cat "$tmp_log" 2>/dev/null || true)"
    rm -f "$tmp_log"
    msg_error "pct create fehlgeschlagen (Exit $rc). Ausgabe von pct:"
    printf '%s\n' "$create_out" | sed 's/^/    /'
    msg_error "Haeufige Ursachen:"
    msg_error "  - VMID $VM_ID ist belegt oder ungueltig"
    msg_error "  - Storage '${CT_STORAGE}' ist voll oder erlaubt kein rootdir"
    msg_error "  - Template-Datei fehlt oder ist beschaedigt"
    msg_error "  - Netzwerkangaben (Bridge/IP/Gateway) pruefen"
    if pct config "$VM_ID" >/dev/null 2>&1; then
      msg_warn "Raeume unvollstaendig angelegten Container $VM_ID auf ..."
      pct destroy "$VM_ID" --purge >/dev/null 2>&1 || true
    fi
    exit 1
  fi
  rm -f "$tmp_log"
  CREATED_CT=1
  msg_ok "Container $VM_ID angelegt."
}

wait_ct_exec() {
  local id="$1" tries="$2" i
  for i in $(seq 1 "$tries"); do
    if pct exec "$id" -- true >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

wait_ct_ip() {
  local id="$1" tries="$2" i ip
  for i in $(seq 1 "$tries"); do
    ip="$(pct exec "$id" -- sh -c "hostname -I 2>/dev/null | awk '{print \$1}'" 2>/dev/null | tr -d '\r\n' || true)"
    if [ -n "$ip" ]; then
      printf '%s' "$ip"
      return 0
    fi
    sleep 2
  done
  return 1
}

push_to_ct() {
  local src="$1" dest="$2" errf rc
  errf="$(mktemp)"
  add_cleanup "$errf"
  trap - ERR
  set +e
  pct push "$VM_ID" "$src" "$dest" >/dev/null 2>"$errf"
  rc=$?
  set -e
  trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR
  if [ "$rc" -ne 0 ]; then
    msg_error "Uebertragung nach $dest fehlgeschlagen (Exit $rc):"
    cat "$errf" 2>/dev/null | sed 's/^/    /' || true
    msg_error "Tipp: pct status $VM_ID pruefen und Installer erneut ausfuehren."
    exit 1
  fi
  rm -f "$errf"
}

run_inner_setup() {
  local envfile inner_log log_dir rc
  log_dir="${SECONDBRAIN_LOG_DIR:-/root}"
  inner_log="${log_dir}/secondbrain-setup-${VM_ID}.log"

  push_to_ct "$INNER_SCRIPT" /root/inner-setup.sh
  push_to_ct "$CTL_SCRIPT" /usr/local/bin/secondbrain-ctl
  pct exec "$VM_ID" -- chmod 755 /usr/local/bin/secondbrain-ctl >/dev/null 2>&1 || true
  if [ "$UPDATE_MODE" != "1" ]; then
    envfile="$(mktemp)"
    add_cleanup "$envfile"
    printf 'SYNC_GUI_USER=%q\nSYNC_GUI_PASS=%q\n' "$SYNC_GUI_USER" "$SYNC_GUI_PASS" > "$envfile"
    push_to_ct "$envfile" /root/setup.env
    rm -f "$envfile"
    pct exec "$VM_ID" -- chmod 600 /root/setup.env >/dev/null 2>&1 || true
  fi

  msg_info "Richte Container ein (Syncthing, Vaults, Backups) - das dauert einige Minuten ..."
  msg_info "Setup-Log auf dem Host: $inner_log"
  trap - ERR
  set +e
  pct exec "$VM_ID" -- env INNER_UPDATE="$UPDATE_MODE" INNER_CTID="$VM_ID" INNER_TIMEZONE="$TIMEZONE" INNER_VERSION="$INSTALLER_VERSION" bash /root/inner-setup.sh 2>&1 | tee "$inner_log"
  rc=${PIPESTATUS[0]}
  set -e
  trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR
  if [ "$rc" -ne 0 ]; then
    msg_error "Einrichtung im Container fehlgeschlagen (Exit $rc)."
    msg_error "Letzte Logzeilen ($inner_log):"
    tail -n 20 "$inner_log" 2>/dev/null | sed 's/^/    /' || true
    msg_info "Syncthing-Status im Container:"
    pct exec "$VM_ID" -- systemctl status syncthing@syncthing.service --no-pager -l 2>&1 || true
    msg_info "Letzte Syncthing-Logzeilen:"
    pct exec "$VM_ID" -- journalctl -u syncthing@syncthing.service -n 40 --no-pager 2>&1 || true
    msg_error "Tipp: pct enter $VM_ID   und dann:  bash /root/inner-setup.sh"
    exit 1
  fi
  msg_ok "Einrichtung im Container abgeschlossen."
}

# ---------------------------------------------------------------------
# Update bestehender Container
# ---------------------------------------------------------------------
ask_update_target() {
  local entries=() id desc
  while IFS=$'\t' read -r id desc; do
    [ -n "$id" ] || continue
    entries+=("$id" "$desc")
  done < <(pct list 2>/dev/null | awk 'NR>1 && $1 ~ /^[0-9]+$/ { name=$NF; printf "%s\t%s (%s)\n", $1, name, $2 }')

  if [ "${#entries[@]}" -eq 0 ]; then
    msg_error "Keine Container gefunden (pct list)."
    exit 1
  fi
  if [ "${#entries[@]}" -eq 2 ]; then
    VM_ID="${entries[0]}"
    return 0
  fi
  if ! VM_ID="$(whiptail --backtitle "$BACKTITLE" --title "Update: Container waehlen" \
      --menu $'Welchen Container aktualisieren?' 18 78 10 "${entries[@]}" 3>&1 1>&2 2>&3)"; then
    abort_user
  fi
}

run_update_flow() {
  local target="${1:-}" confirm_mode="${2:-}" ct_hostname st

  PHASE="Update vorbereiten"
  if [ -z "$target" ]; then
    if [ -n "$CLI_VMID" ]; then
      target="$CLI_VMID"
    elif [ -n "${CT_ID:-}" ]; then
      target="$CT_ID"
    fi
  fi
  if [ -z "$target" ]; then
    if [ "$NONINTERACTIVE" = "1" ]; then
      msg_error "Fuer --update im nicht-interaktiven Modus CT_ID setzen (z.B. CT_ID=105) oder: --update 105"
      exit 1
    fi
    ask_update_target
    target="$VM_ID"
  fi

  must_valid valid_vmid "$target"
  VM_ID="$target"

  if vm_exists "$VM_ID" && ! container_exists "$VM_ID"; then
    msg_error "VMID $VM_ID ist eine VM, kein Container - Update abgebrochen."
    exit 1
  fi
  if ! container_exists "$VM_ID"; then
    msg_error "Container $VM_ID existiert nicht - Update abgebrochen."
    exit 1
  fi

  UPDATE_MODE=1
  ct_hostname="$(pct config "$VM_ID" 2>/dev/null | awk -F': ' '/^hostname:/{print $2; exit}' || true)"

  if [ "$NONINTERACTIVE" != "1" ] && [ "$confirm_mode" != "no-confirm" ]; then
    if ! whiptail --backtitle "$BACKTITLE" --title "Update" --yesno \
        "Container $VM_ID${ct_hostname:+ ($ct_hostname)} aktualisieren?\n\nAktualisiert Skripte, Cronjobs, Rechte, Zeitzone und fehlende Schema-Dateien.\nBestehende Vault-Dateien und Syncthing-Zugangsdaten bleiben erhalten." 16 78; then
      msg_info "Abgebrochen."
      exit 0
    fi
  fi

  # Web-UI-Benutzer aus der bestehenden Installation lesen (fuer die Ausgabe)
  local ct_env ct_user
  ct_env="$(pct exec "$VM_ID" -- cat /root/setup.env 2>/dev/null || true)"
  if [ -n "$ct_env" ]; then
    ct_user="$(printf '%s\n' "$ct_env" | sed -n 's/^SYNC_GUI_USER=//p' | head -n1)"
    if [ -n "$ct_user" ]; then
      SYNC_GUI_USER="$ct_user"
    fi
  fi

  msg_info "Aktualisiere Container $VM_ID ..."
  st="$(pct status "$VM_ID" 2>/dev/null | awk '{print $2}' || true)"
  if [ "$st" != "running" ]; then
    msg_info "Starte Container $VM_ID ..."
    if ! pct start "$VM_ID" >/dev/null; then
      msg_error "Container $VM_ID konnte nicht gestartet werden."
      exit 1
    fi
  fi

  PHASE="Warten auf Container"
  if ! wait_ct_exec "$VM_ID" 45; then
    msg_error "Container $VM_ID ist nach 90s nicht erreichbar. Bitte pruefen:"
    msg_error "  pct status $VM_ID"
    msg_error "  pct config $VM_ID | grep net0"
    exit 1
  fi

  run_inner_setup
  finalize
}

# ---------------------------------------------------------------------
# Abschluss
# ---------------------------------------------------------------------
finalize() {
  local ct_ip_final net0 http_code

  ct_ip_final="$(pct exec "$VM_ID" -- sh -c "hostname -I 2>/dev/null | awk '{print \$1}'" 2>/dev/null | tr -d '\r\n' || true)"
  if [ -z "$ct_ip_final" ] && [ -n "${CT_IP_ADDR:-}" ] && [ "$CT_IP_ADDR" != "dhcp" ]; then
    ct_ip_final="${CT_IP_ADDR%%/*}"
  fi
  if [ -z "$ct_ip_final" ]; then
    net0="$(pct config "$VM_ID" 2>/dev/null | awk -F': ' '/^net0:/{print $2; exit}' || true)"
    case "$net0" in
      *ip=dhcp*)
        : ;;
      *ip=*)
        ct_ip_final="${net0#*ip=}"
        ct_ip_final="${ct_ip_final%%,*}"
        ct_ip_final="${ct_ip_final%%/*}"
        ;;
    esac
  fi
  if [ -z "$ct_ip_final" ]; then
    msg_warn "Keine Container-IP ermittelt - pruefe das Netzwerk:"
    msg_warn "  pct config $VM_ID | grep net0"
    msg_warn "  pct exec $VM_ID -- ip a"
    msg_warn "  (Statische IP mit CIDR verwenden, falls kein DHCP existiert)"
    ct_ip_final="<Container-IP>"
  fi

  if [ "$ct_ip_final" != "<Container-IP>" ]; then
    http_code=""
    for _ in 1 2 3 4 5; do
      http_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 "http://${ct_ip_final}:8384/" 2>/dev/null || true)"
      if [ "$http_code" = "200" ] || [ "$http_code" = "401" ] || [ "$http_code" = "302" ]; then
        break
      fi
      sleep 2
    done
    case "$http_code" in
      200|401|302)
        msg_ok "Web-UI erreichbar (HTTP $http_code)."
        ;;
      *)
        msg_warn "Web-UI unter http://${ct_ip_final}:8384/ nicht erreichbar (HTTP ${http_code:-keine Antwort})."
        msg_warn "Firewall/Netz pruefen: pct exec $VM_ID -- systemctl status syncthing@syncthing.service"
        ;;
    esac
  fi

  echo
  if [ "$UPDATE_MODE" = "1" ]; then
    msg_ok "Update abgeschlossen: Container $VM_ID."
  else
    msg_ok "Fertig! Container $VM_ID ($HOSTNAME) laeuft."
  fi
  msg_ok "Syncthing-Web-UI:  http://${ct_ip_final}:8384   (User: ${SYNC_GUI_USER})"
  if [ "$SYNC_PASS_GENERATED" = "1" ] && [ -n "$SYNC_GUI_PASS" ]; then
    msg_ok "Web-UI-Passwort (generiert): ${SYNC_GUI_PASS}"
  else
    msg_info "Passwort: wie eingegeben (gespeichert in /root/setup.env im Container)."
  fi
  echo
  msg_info "Status pruefen:  secondbrain status ${VM_ID}   (ausfuehrlich: secondbrain doctor ${VM_ID})"
  msg_info "Zugang/Pairing:  secondbrain info ${VM_ID}     (Geraet verbinden: secondbrain pair ${VM_ID})"
  echo
  msg_info "Update spaeter: Installer erneut starten (bietet Update an) oder:"
  msg_info "  bash -c \"\$(wget -qLO - ${RAW_INSTALL_URL})\" _ --update ${VM_ID}"
  echo
  msg_info "So verbindest du dein erstes Geraet (Kurzfassung):"
  msg_info "  1) Syncthing auf dem Geraet installieren und starten"
  msg_info "  2) Geraet + Server gegenseitig hinzufuegen (Server-Device-ID unten)"
  msg_info "  3) Auf dem Server: 'Ordner teilen' - work ODER private mit deinem Geraet teilen"
  msg_info "  4) Der Vault erscheint lokal als normaler Ordner -> in Obsidian als"
  msg_info "     'Ordner als Vault oeffnen' auswaehlen"
  echo
  msg_info "Details, Zugangsdaten und Geraete-Anleitung:"
  echo
  pct exec "$VM_ID" -- cat /root/DEVICE-SETUP.md 2>/dev/null || {
    msg_warn "DEVICE-SETUP.md im Container fehlt (Setup evtl. unvollstaendig)."
    msg_warn "Zugangsdaten/Anleitung liegen unter /root/DEVICE-SETUP.md."
  }
  echo
  msg_info "Die Anleitung liegt auch im Container unter /root/DEVICE-SETUP.md"
  msg_info "Auszug auf dem Host:  pct pull $VM_ID /root/DEVICE-SETUP.md ."
}

# ---------------------------------------------------------------------
# Ablauf
# ---------------------------------------------------------------------
resolve_inner_script() {
  local self_dir="" tmp i

  if [ -n "$INNER_FILE" ]; then
    if [ ! -r "$INNER_FILE" ]; then
      msg_error "Inner-Script nicht lesbar: $INNER_FILE"
      exit 1
    fi
    INNER_SCRIPT="$(readlink -f "$INNER_FILE")"
    return 0
  fi

  if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    self_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
  fi
  if [ -n "$self_dir" ] && [ -r "$self_dir/setup-inner.sh" ]; then
    INNER_SCRIPT="$self_dir/setup-inner.sh"
    return 0
  fi

  tmp="$(mktemp)"
  add_cleanup "$tmp"
  for i in 1 2 3; do
    if command -v curl >/dev/null 2>&1; then
      if curl -fsSL --max-time 30 "$INNER_URL" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        INNER_SCRIPT="$tmp"
        return 0
      fi
    elif command -v wget >/dev/null 2>&1; then
      if wget -qO "$tmp" --timeout=30 "$INNER_URL" 2>/dev/null && [ -s "$tmp" ]; then
        INNER_SCRIPT="$tmp"
        return 0
      fi
    else
      msg_error "Weder curl noch wget auf dem Host gefunden."
      exit 1
    fi
    msg_warn "Download von setup-inner.sh fehlgeschlagen (Versuch $i/3) ..."
    sleep 2
  done
  msg_error "setup-inner.sh konnte nicht von $INNER_URL geladen werden."
  msg_error "Netzwerk pruefen oder mit --inner-file einen lokalen Pfad angeben."
  exit 1
}

resolve_ctl_script() {
  local self_dir="" tmp i

  if [ -n "${SECONDBRAIN_CTL_FILE:-}" ]; then
    if [ -r "$SECONDBRAIN_CTL_FILE" ]; then
      CTL_SCRIPT="$(readlink -f "$SECONDBRAIN_CTL_FILE")"
      return 0
    fi
    msg_error "SECONDBRAIN_CTL_FILE nicht lesbar: $SECONDBRAIN_CTL_FILE"
    exit 1
  fi

  if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    self_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
  fi
  if [ -n "$self_dir" ] && [ -r "$self_dir/secondbrain-ctl.sh" ]; then
    CTL_SCRIPT="$self_dir/secondbrain-ctl.sh"
    return 0
  fi

  tmp="$(mktemp)"
  add_cleanup "$tmp"
  for i in 1 2 3; do
    if command -v curl >/dev/null 2>&1; then
      if curl -fsSL --max-time 20 "$CTL_URL" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        CTL_SCRIPT="$tmp"
        return 0
      fi
    elif command -v wget >/dev/null 2>&1; then
      if wget -qO "$tmp" --timeout=20 "$CTL_URL" 2>/dev/null && [ -s "$tmp" ]; then
        CTL_SCRIPT="$tmp"
        return 0
      fi
    else
      msg_error "Weder curl noch wget auf dem Host gefunden."
      exit 1
    fi
    msg_warn "Download von secondbrain-ctl.sh fehlgeschlagen (Versuch $i/3) ..."
    sleep 2
  done
  msg_error "secondbrain-ctl.sh konnte nicht von $CTL_URL geladen werden."
  msg_error "Netzwerk pruefen oder mit SECONDBRAIN_CTL_FILE einen lokalen Pfad angeben."
  exit 1
}

resolve_cli_script() {
  local self_dir="" tmp i

  if [ -n "${SECONDBRAIN_CLI_FILE:-}" ]; then
    if [ -r "$SECONDBRAIN_CLI_FILE" ]; then
      HOST_CLI_SCRIPT="$(readlink -f "$SECONDBRAIN_CLI_FILE")"
      return 0
    fi
    msg_warn "SECONDBRAIN_CLI_FILE nicht lesbar: $SECONDBRAIN_CLI_FILE"
  fi

  if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    self_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
  fi
  if [ -n "$self_dir" ] && [ -r "$self_dir/secondbrain-cli.sh" ]; then
    HOST_CLI_SCRIPT="$self_dir/secondbrain-cli.sh"
    return 0
  fi

  tmp="$(mktemp)"
  add_cleanup "$tmp"
  for i in 1 2 3; do
    if command -v curl >/dev/null 2>&1; then
      if curl -fsSL --max-time 20 "$CLI_URL" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        HOST_CLI_SCRIPT="$tmp"
        return 0
      fi
    elif command -v wget >/dev/null 2>&1; then
      if wget -qO "$tmp" --timeout=20 "$CLI_URL" 2>/dev/null && [ -s "$tmp" ]; then
        HOST_CLI_SCRIPT="$tmp"
        return 0
      fi
    fi
    msg_warn "Download von secondbrain-cli.sh fehlgeschlagen (Versuch $i/3) ..."
    sleep 2
  done
  msg_warn "Host-CLI secondbrain konnte nicht geladen werden - Installer laeuft ohne Host-CLI weiter."
  HOST_CLI_SCRIPT=""
  return 0
}

install_host_cli() {
  local bindir target tmp bak
  [ -n "$HOST_CLI_SCRIPT" ] && [ -r "$HOST_CLI_SCRIPT" ] || return 0
  bindir="${SECONDBRAIN_HOST_BIN_DIR:-/usr/local/bin}"
  target="$bindir/secondbrain"
  if ! mkdir -p "$bindir" 2>/dev/null; then
    msg_warn "Host-CLI: Verzeichnis $bindir nicht anlegbar - uebersprungen."
    return 0
  fi
  tmp="$(mktemp "$bindir/.secondbrain.XXXXXX" 2>/dev/null || true)"
  if [ -z "$tmp" ]; then
    msg_warn "Host-CLI: Temp-Datei in $bindir nicht anlegbar - uebersprungen."
    return 0
  fi
  if ! cp "$HOST_CLI_SCRIPT" "$tmp" 2>/dev/null || ! chmod 755 "$tmp" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    msg_warn "Host-CLI: Kopieren nach $target fehlgeschlagen - uebersprungen."
    return 0
  fi
  if [ -e "$target" ] && ! grep -q 'SecondBrain Host-CLI' "$target" 2>/dev/null; then
    bak="${target}.bak"
    if cp -p "$target" "$bak" 2>/dev/null; then
      msg_warn "Vorhandene Datei $target gesichert nach $bak."
    fi
  fi
  if ! mv -f "$tmp" "$target" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    msg_warn "Host-CLI: Installieren nach $target fehlgeschlagen - uebersprungen."
    return 0
  fi
  msg_ok "Host-CLI installiert: secondbrain status|doctor [VMID]"
}

run_create_flow() {
  PHASE="Eingaben"
  if [ "$NONINTERACTIVE" = "1" ]; then
    collect_noninteractive
  else
    collect_interactive
  fi

  PHASE="Template"
  prepare_template

  PHASE="Container anlegen"
  create_container

  PHASE="Warten auf Container"
  msg_info "Warte auf Container-Start ..."
  if ! wait_ct_exec "$VM_ID" 45; then
    msg_error "Container $VM_ID ist nach 90s nicht erreichbar. Bitte pruefen:"
    msg_error "  pct status $VM_ID        (Status muss 'running' sein)"
    msg_error "  pct start $VM_ID"
    msg_error "  pct config $VM_ID | grep net0"
    exit 1
  fi

  if [ "$CT_IP_ADDR" = "dhcp" ]; then
    msg_info "Warte auf IPv4-Adresse (DHCP) ..."
    if ! wait_ct_ip "$VM_ID" 30 >/dev/null; then
      msg_warn "Container hat nach 60s keine IPv4-Adresse (DHCP). Setup laeuft trotzdem - apt braucht Netzwerk."
    fi
  fi

  run_inner_setup
  finalize
}

main() {
  parse_args "$@"
  if [ "$DEBUG" = "1" ]; then
    PS4='+ ${LINENO}: '
    set -x
  fi
  header
  root_check
  check_pve
  case "${CT_TEMPLATE:-auto}" in
    auto|debian-13|debian-12) : ;;
    *)
      msg_error "Ungueltiges CT_TEMPLATE: '${CT_TEMPLATE}' (erlaubt: auto, debian-13, debian-12)."
      exit 2
      ;;
  esac
  prepare_timezone

  if [ "$NONINTERACTIVE" != "1" ]; then
    if [ ! -t 0 ] && [ ! -t 1 ]; then
      msg_error "Kein interaktives Terminal. Nutze --non-interactive mit Umgebungsvariablen (siehe --help)."
      exit 1
    fi
    ensure_whiptail
  fi

  resolve_inner_script
  resolve_ctl_script
  resolve_cli_script
  install_host_cli

  if [ "$UPDATE_MODE" = "1" ]; then
    run_update_flow
  else
    run_create_flow
  fi
}

main "$@"
