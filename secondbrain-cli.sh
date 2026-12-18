#!/usr/bin/env bash
# =====================================================================
#  SecondBrain Host-CLI (Proxmox VE Host)
#  Wird vom Installer nach /usr/local/bin/secondbrain installiert.
#  Aufruf: secondbrain status|doctor [VMID]
# =====================================================================
# SecondBrain Host-CLI
set -u

CLI_VERSION="1.0.0"
PROG="secondbrain"

usage() {
  cat <<EOF
SecondBrain Host-CLI v${CLI_VERSION}

Aufruf:
  ${PROG} status [VMID]    Kurzer Status des SecondBrain-Containers
  ${PROG} doctor [VMID]    Ausfuehrlicher Gesundheitscheck mit Details
  ${PROG} --help           Diese Hilfe
  ${PROG} --version        Version anzeigen

Ohne VMID wird der SecondBrain-Container automatisch erkannt
(pct-Description enthaelt "SecondBrain").
EOF
}

err() { printf '[FEHLER] %s\n' "$*" >&2; }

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
  local dir="${SECONDBRAIN_LXC_DIR:-/etc/pve/lxc}" f id
  if [ -d "$dir" ]; then
    for f in "$dir"/*.conf; do
      [ -e "$f" ] || continue
      if grep -qE '^(description:|#[[:space:]]*).*SecondBrain' "$f" 2>/dev/null; then
        id="$(basename "$f" .conf)"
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
    if ! pct status "$id" >/dev/null 2>&1; then
      err "Container $id existiert nicht."
      return 1
    fi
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
    host="$(pct config "$id" 2>/dev/null | awk -F': ' '/^hostname:/{print $2; exit}' || true)"
    printf '  - VMID %s (%s)\n' "$id" "${host:-?}" >&2
  done <<< "$cts"
  err "Bitte VMID angeben, z. B.: ${PROG} status <VMID>"
  return 1
}

run_ctl() {
  local cmd="$1" vm="$2" st
  st="$(pct status "$vm" 2>/dev/null | awk '{print $2}' || true)"
  if [ "$st" != "running" ]; then
    printf '[FAIL] Container %s laeuft nicht (Status: %s)\n' "$vm" "${st:-unbekannt}"
    printf '       Tipp: pct start %s\n' "$vm"
    return 1
  fi
  if ! pct exec "$vm" -- test -x /usr/local/bin/secondbrain-ctl >/dev/null 2>&1; then
    printf '[FAIL] Helfer secondbrain-ctl fehlt in Container %s.\n' "$vm"
    printf '       Tipp: Installer mit --update %s erneut ausfuehren.\n' "$vm"
    return 1
  fi
  pct exec "$vm" -- /usr/local/bin/secondbrain-ctl "$cmd"
}

main() {
  local cmd="" vm_arg="" vm

  case "${1:-}" in
    ""|-h|--help|help)
      usage
      exit 0
      ;;
    -V|--version)
      printf 'SecondBrain Host-CLI v%s\n' "$CLI_VERSION"
      exit 0
      ;;
    status|doctor)
      cmd="$1"
      shift
      ;;
    *)
      err "Unbekannter Befehl: $1"
      usage >&2
      exit 2
      ;;
  esac

  if [ $# -gt 1 ]; then
    err "Zu viele Argumente."
    exit 2
  fi
  vm_arg="${1:-}"
  if [ -n "$vm_arg" ]; then
    case "$vm_arg" in
      *[!0-9]*)
        err "VMID muss numerisch sein: $vm_arg"
        exit 2
        ;;
    esac
  fi

  require_pve
  if ! vm="$(resolve_ctid "$vm_arg")"; then
    exit 1
  fi
  run_ctl "$cmd" "$vm"
}

main "$@"
