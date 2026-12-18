#!/usr/bin/env bash
# =====================================================================
#  SecondBrain Container-Helfer (im LXC-Container)
#  Wird vom Host-Installer nach /usr/local/bin/secondbrain-ctl gepusht.
#  Aufruf ueber Host-CLI: secondbrain <befehl> [VMID]
# =====================================================================
set -u

CTL_VERSION="2.0.0"
CT_SYNC_USER="syncthing"
CT_SYNC_HOME="/home/syncthing"
VAULT_BASE="/srv/vaults"
GUI_PORT="8384"

usage() {
  cat <<'EOF'
SecondBrain Container-Helfer

Aufruf:
  secondbrain-ctl status [--json]
  secondbrain-ctl doctor [--json]
  secondbrain-ctl info
  secondbrain-ctl passwd [--password PW]
  secondbrain-ctl pending
  secondbrain-ctl rescan
  secondbrain-ctl device list
  secondbrain-ctl device add <ID> --name NAME --vault work|private|both
  secondbrain-ctl device approve <ID> --name NAME --vault work|private|both
  secondbrain-ctl device remove <ID>
  secondbrain-ctl agent status|enable|disable
  secondbrain-ctl tls status|on|off
  secondbrain-ctl pair
  secondbrain-ctl version
EOF
}

err() { printf '[FEHLER] %s\n' "$*" >&2; }

TMPFILES=()
cleanup() {
  local f
  for f in ${TMPFILES[@]+"${TMPFILES[@]}"}; do
    rm -f "$f" 2>/dev/null || true
  done
}
trap cleanup EXIT

# Legt eine Temp-Datei an und merkt sie zur Bereinigung beim EXIT.
# Kein Command-Substitution-Aufruf (sonst ginge TMPFILES in der Subshell verloren).
new_tmp() {
  local __var="$1" __f
  __f="$(mktemp)"
  TMPFILES+=("$__f")
  printf -v "$__var" '%s' "$__f"
}

# --- Konfiguration / Zugangsdaten -------------------------------------
SYNC_GUI_USER="syncthing"
SYNC_GUI_PASS=""
if [ -f /root/setup.env ]; then
  # shellcheck disable=SC1091
  . /root/setup.env
fi
SYNC_GUI_USER="${SYNC_GUI_USER:-syncthing}"
SYNC_GUI_PASS="${SYNC_GUI_PASS:-}"

CONFIG_XML=""
API_KEY=""
GUI_TLS=0
GUI_SCHEME="http"
GUI_BASE="http://127.0.0.1:${GUI_PORT}"
IP_SHOW=""
WEBUI_URL=""

detect_gui_tls() {
  if [ -n "$CONFIG_XML" ] && [ -f "$CONFIG_XML" ] && grep -q '<gui[^>]*tls="true"' "$CONFIG_XML" 2>/dev/null; then
    GUI_TLS=1
    GUI_SCHEME="https"
  else
    GUI_TLS=0
    GUI_SCHEME="http"
  fi
  GUI_BASE="${GUI_SCHEME}://127.0.0.1:${GUI_PORT}"
  WEBUI_URL="${GUI_SCHEME}://${IP_SHOW:-<IP>}:${GUI_PORT}"
}

detect_config() {
  local paths_out cand
  paths_out="$(runuser -u "$CT_SYNC_USER" -- env HOME="$CT_SYNC_HOME" syncthing serve --paths 2>/dev/null || true)"
  CONFIG_XML="$(printf '%s\n' "$paths_out" | awk '/Configuration file:/{getline; gsub(/^[ \t]+/, ""); print; exit}')"
  if [ -z "$CONFIG_XML" ] || [ ! -f "$CONFIG_XML" ]; then
    for cand in "$CT_SYNC_HOME/.local/state/syncthing/config.xml" "$CT_SYNC_HOME/.config/syncthing/config.xml"; do
      if [ -f "$cand" ]; then
        CONFIG_XML="$cand"
        break
      fi
    done
  fi
  API_KEY=""
  if [ -n "$CONFIG_XML" ] && [ -f "$CONFIG_XML" ]; then
    API_KEY="$(sed -n 's|.*<apikey>\(.*\)</apikey>.*|\1|p' "$CONFIG_XML" | head -n1)"
  fi
  detect_gui_tls
}

curl_gui() {
  if [ "$GUI_TLS" = "1" ]; then
    curl -k "$@"
  else
    curl "$@"
  fi
}

api_get() {
  [ -n "$API_KEY" ] || return 1
  curl_gui -fsS --max-time 10 -H "X-API-Key: $API_KEY" "${GUI_BASE}$1" 2>/dev/null
}

# api_send METHOD PATH [DATAFILE] -> gibt HTTP-Code aus, 0 bei 2xx
api_send() {
  local method="$1" path="$2" df="${3:-}" code
  [ -n "$API_KEY" ] || { printf '000'; return 1; }
  if [ -n "$df" ]; then
    code="$(curl_gui -sS --max-time 10 -X "$method" -H "X-API-Key: $API_KEY" \
      -H "Content-Type: application/json" --data-binary @"$df" -o /dev/null \
      -w '%{http_code}' "${GUI_BASE}${path}" 2>/dev/null || true)"
  else
    code="$(curl_gui -sS --max-time 10 -X "$method" -H "X-API-Key: $API_KEY" \
      -o /dev/null -w '%{http_code}' "${GUI_BASE}${path}" 2>/dev/null || true)"
  fi
  printf '%s' "$code"
  case "$code" in
    2*) return 0 ;;
    *) return 1 ;;
  esac
}

# GET / mit HTTP-Basic-Auth: Syncthing 1.19 liefert bei falschem Passwort 401,
# Syncthing 1.29 dagegen 200 (Login-Seite). Nur bei erfolgreicher Anmeldung
# setzt Syncthing das Session-Cookie "sessionid-...".
gui_login_test() {
  local u="${1:-$SYNC_GUI_USER}" p="${2:-$SYNC_GUI_PASS}" out code
  out="$(curl_gui -s -D - -o /dev/null -w '\n__CODE__%{http_code}' --max-time 5 -u "${u}:${p}" "${GUI_BASE}/" 2>/dev/null || true)"
  case "$out" in
    *__CODE__*) code="${out##*__CODE__}" ;;
    *) printf '000'; return 0 ;;
  esac
  case "$code" in
    200|302|303)
      if printf '%s\n' "$out" | grep -qi '^set-cookie: sessionid-'; then
        printf '%s' "$code"
      else
        printf '%s-ohne-session' "$code"
      fi
      ;;
    *) printf '%s' "$code" ;;
  esac
}

gui_login_ok() {
  case "$1" in 200|302|303) return 0 ;; *) return 1 ;; esac
}

gen_password() {
  local pw=""
  while [ "${#pw}" -lt 16 ]; do
    pw="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c 16 || true)"
  done
  printf '%s' "$pw"
}

valid_device_id() {
  [[ "$1" =~ ^[A-Z0-9]{7}(-[A-Z0-9]{7}){7}$ ]]
}

is_self_device() {
  local id="$1" self="${DEVICE_ID:-}"
  [ -n "$self" ] && [ "$id" = "$self" ]
}

get_device_id() {
  DEVICE_ID=""
  if [ -n "$API_KEY" ]; then
    DEVICE_ID="$(api_get /rest/system/status | jq -r '.myID // empty' 2>/dev/null || true)"
  fi
  if [ -z "$DEVICE_ID" ] && [ -n "$CONFIG_XML" ] && [ -f "$CONFIG_XML" ]; then
    DEVICE_ID="$(sed -n 's:.*<device id="\([^"]*\)".*:\1:p' "$CONFIG_XML" | head -n1 || true)"
  fi
}

detect_config

INSTALLER_VERSION="$(head -n1 /etc/secondbrain/version 2>/dev/null | tr -d '[:space:]' || true)"
[ -n "$INSTALLER_VERSION" ] || INSTALLER_VERSION="unbekannt"
HOST_NAME="$(hostname 2>/dev/null || echo secondbrain)"
IP_SHOW="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
WEBUI_URL="${GUI_SCHEME}://${IP_SHOW:-<IP>}:${GUI_PORT}"
TZ_SHOW="$(timedatectl show -p Timezone --value 2>/dev/null | tr -d '[:space:]' || true)"
if [ -z "$TZ_SHOW" ] && [ -r /etc/timezone ]; then
  TZ_SHOW="$(tr -d '[:space:]' < /etc/timezone 2>/dev/null || true)"
fi
[ -n "$TZ_SHOW" ] || TZ_SHOW="unbekannt"

# =====================================================================
#  Status / Doctor
# =====================================================================
cmd_status() {
  local JSON=0 DETAIL=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) JSON=1 ;;
      -h|--help) usage; return 0 ;;
      *) err "Unbekannte Option: $1"; return 2 ;;
    esac
    shift
  done
  if [ "$CMD_MODE" = "doctor" ]; then DETAIL=1; fi

  FAILS=0
  WARNS=0
  new_tmp CHECKS_FILE

  record() { printf '%s\t%s\n' "$1" "$2" >> "$CHECKS_FILE"; }
  ok() {
    if [ "$JSON" = "1" ]; then record ok "$*"; else printf '[ OK ] %s\n' "$*"; fi
  }
  warn() {
    WARNS=$((WARNS + 1))
    if [ "$JSON" = "1" ]; then record warn "$*"; else printf '[WARN] %s\n' "$*"; fi
  }
  fail() {
    FAILS=$((FAILS + 1))
    if [ "$JSON" = "1" ]; then record fail "$*"; else printf '[FAIL] %s\n' "$*"; fi
  }
  detail() {
    if [ "$JSON" = "1" ]; then
      [ "$DETAIL" = "1" ] && record info "$*"
    elif [ "$DETAIL" = "1" ]; then
      printf '       %s\n' "$*"
    fi
    return 0
  }

  get_device_id

  if [ "$JSON" != "1" ]; then
    printf 'SecondBrain Status (%s)\n' "$CMD_MODE"
    printf 'Version:     %s\n' "$INSTALLER_VERSION"
    printf 'Host:        %s\n' "$HOST_NAME"
    printf 'Web-UI:      %s (User: %s)\n' "$WEBUI_URL" "$SYNC_GUI_USER"
    printf 'Zeitzone:    %s   Datum: %s\n' "$TZ_SHOW" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo
  fi

  # --- Host-Checks (vom Host durchgereicht) ---
  if [ -n "${SB_HOST_STORAGE:-}" ]; then
    if [ "${SB_HOST_STORAGE_WARN:-0}" = "1" ]; then
      warn "$SB_HOST_STORAGE"
    else
      ok "$SB_HOST_STORAGE"
    fi
  fi
  if [ -n "${SB_HOST_BACKUP:-}" ]; then
    if [ "${SB_HOST_BACKUP_OK:-0}" = "1" ]; then
      ok "$SB_HOST_BACKUP"
    else
      warn "$SB_HOST_BACKUP"
    fi
  fi

  # --- Dienste ---
  if systemctl is-active --quiet syncthing@syncthing.service; then
    ok "Dienst syncthing@syncthing.service laeuft"
  else
    fail "Dienst syncthing@syncthing.service ist NICHT aktiv (systemctl status syncthing@syncthing.service)"
  fi
  if systemctl is-enabled --quiet syncthing@syncthing.service 2>/dev/null; then
    detail "Dienst syncthing@syncthing.service ist fuer Autostart aktiviert"
  else
    warn "Dienst syncthing@syncthing.service ist nicht fuer Autostart aktiviert (systemctl enable syncthing@syncthing.service)"
  fi
  if systemctl is-active --quiet cron; then
    ok "Dienst cron laeuft (Auto-Commit/Inbox)"
  else
    fail "Dienst cron ist NICHT aktiv (systemctl status cron)"
  fi

  # --- API / Version / Device-ID ---
  if [ -z "$API_KEY" ]; then
    fail "API-Key nicht in $CONFIG_XML gefunden"
  else
    api_ver="$(api_get /rest/system/version | jq -r '.version // empty' 2>/dev/null || true)"
    if [ -n "$api_ver" ]; then
      ok "Syncthing-API erreichbar (Version $api_ver)"
    else
      fail "Syncthing-API nicht erreichbar (${GUI_BASE})"
    fi
    if [ -n "${DEVICE_ID:-}" ]; then
      ok "Device-ID: $DEVICE_ID"
    else
      warn "Device-ID nicht ermittelbar (API)"
    fi
  fi

  # --- Web-UI-Login ---
  http_code="$(gui_login_test)"
  if gui_login_ok "$http_code"; then
    ok "Web-UI-Login funktioniert (User: $SYNC_GUI_USER)"
  else
    fail "Web-UI-Login fehlgeschlagen (HTTP ${http_code:-keine Antwort})"
    detail "Passwort evtl. in der Web-UI geaendert? -> secondbrain passwd setzt es neu und aktualisiert setup.env."
  fi

  # --- Syncthing-Folder ---
  folders_json="$(api_get /rest/config/folders || true)"
  if [ -n "$folders_json" ] && printf '%s' "$folders_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
    folder_count="$(printf '%s' "$folders_json" | jq 'length' 2>/dev/null || echo 0)"
    if [ "${folder_count:-0}" -ge 2 ]; then
      ok "Syncthing-Folder konfiguriert: $folder_count"
    else
      warn "Nur ${folder_count:-0} Syncthing-Folder konfiguriert (erwartet: 2)"
    fi
    while IFS=$'\t' read -r fid label path; do
      [ -n "$fid" ] || continue
      db="$(api_get "/rest/db/status?folder=$fid" || true)"
      state="$(printf '%s' "$db" | jq -r '.state // "unknown"' 2>/dev/null || echo unknown)"
      errs="$(printf '%s' "$db" | jq -r '.errors // 0' 2>/dev/null || echo 0)"
      detail "Folder '$label': Pfad $path"
      if [ "${errs:-0}" != "0" ]; then
        fail "Folder '$label' ($fid): Fehler=$errs, Status=$state"
      elif [ "$state" = "idle" ]; then
        ok "Folder '$label' ($fid): $state, Fehler 0"
      elif [ "$state" = "scanning" ] || [ "$state" = "syncing" ] || [ "$state" = "sync-preparing" ]; then
        ok "Folder '$label' ($fid): $state (laeuft)"
      else
        warn "Folder '$label' ($fid): Status=$state, Fehler=${errs:-0}"
      fi
      if [ ! -d "$path" ]; then
        fail "Vault-Verzeichnis fehlt: $path"
      fi
    done < <(printf '%s' "$folders_json" | jq -r '.[] | [.id, (.label // .id), .path] | @tsv' 2>/dev/null)
  else
    fail "Syncthing-Folder nicht abfragbar (API)"
  fi

  # --- Automation (Cron + Skripte) ---
  auto_missing=0
  for f in /etc/cron.d/vault-git /etc/cron.d/secondbrain-maintain /usr/local/bin/vault-git-commit /usr/local/bin/track-pending.sh; do
    if [ -e "$f" ]; then
      detail "vorhanden: $f"
    else
      auto_missing=$((auto_missing + 1))
      fail "Datei fehlt: $f (Installer mit --update ausfuehren)"
    fi
  done
  if [ "$auto_missing" -eq 0 ]; then
    ok "Automation vollstaendig (Cron, Git-Auto-Commit, Pending-Inbox)"
  fi

  # --- Autonome Wartung ---
  agent_found=""
  for c in opencode claude codex; do
    if command -v "$c" >/dev/null 2>&1; then
      agent_found="$c"
      break
    fi
  done
  if [ -f /etc/secondbrain/autonomous ]; then
    if [ -n "$agent_found" ]; then
      ok "Autonome Wartung aktiv (Agent: $agent_found)"
    else
      warn "Autonome Wartung aktiv, aber kein Agent (opencode/claude/codex) installiert"
    fi
  else
    detail "Autonome Wartung aus (secondbrain agent enable)"
  fi
  if [ -f /etc/logrotate.d/secondbrain ]; then
    detail "Logrotation konfiguriert (/etc/logrotate.d/secondbrain)"
  else
    detail "Logrotation fehlt (/etc/logrotate.d/secondbrain)"
  fi

  # --- TLS / Speicher ---
  if [ "$GUI_TLS" = "1" ]; then
    detail "Web-UI-TLS: an (selbstsigniertes Zertifikat)"
  else
    detail "Web-UI-TLS: aus (nur fuer LAN geeignet; secondbrain tls on)"
  fi
  if [ -d "$VAULT_BASE" ]; then
    use_pct="$(df -Pk "$VAULT_BASE" 2>/dev/null | awk 'NR==2 {gsub(/%/,"",$5); print $5}' || true)"
    avail_mb="$(df -Pm "$VAULT_BASE" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
    if [[ "$use_pct" =~ ^[0-9]+$ ]]; then
      if [ "$use_pct" -ge 90 ]; then
        warn "Container-Speicher fast voll: ${use_pct}% belegt (${avail_mb:-?} MB frei)"
      else
        ok "Container-Speicher: ${use_pct}% belegt (${avail_mb:-?} MB frei)"
      fi
    else
      warn "Container-Speicherbelegung nicht ermittelbar"
    fi
  fi

  # --- Vaults / Git / Pending ---
  for v in work private; do
    d="$VAULT_BASE/$v"
    if [ ! -d "$d" ]; then
      fail "Vault fehlt: $d"
      continue
    fi
    if [ "$DETAIL" = "1" ]; then
      v_size="$(du -sh "$d" 2>/dev/null | awk '{print $1}' || true)"
      detail "Vault $v: Groesse ${v_size:-?}"
    fi
    if [ -d "$d/.git" ]; then
      last="$(runuser -u "$CT_SYNC_USER" -- env HOME="$CT_SYNC_HOME" git -C "$d" log -1 --format='%h %ad' --date=format:'%Y-%m-%d %H:%M' 2>/dev/null || true)"
      changed="$(runuser -u "$CT_SYNC_USER" -- env HOME="$CT_SYNC_HOME" git -C "$d" status --porcelain 2>/dev/null | wc -l | tr -d ' ' || true)"
      if [ -n "$last" ]; then
        ok "Vault $v: letzter Commit $last"
        detail "Vault $v: ${changed:-0} uncommittete Aenderungen (Auto-Commit alle 2h)"
      else
        warn "Vault $v: Git-Repo ohne Commit/History"
      fi
    else
      warn "Vault $v: kein Git-Repo (git init fehlt)"
    fi
    if [ -f "$d/pending.md" ]; then
      open_count="$(grep -c '^- \[ \]' "$d/pending.md" 2>/dev/null || true)"
      detail "Vault $v: ${open_count:-0} offene Quellen in pending.md"
    else
      detail "Vault $v: pending.md fehlt (wird von track-pending.sh angelegt)"
    fi
  done

  if [ "$JSON" = "1" ]; then
    checks_json="$(jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {status: .[0], message: (.[1:] | join("\t"))})' "$CHECKS_FILE")"
    jq -n --argjson fails "$FAILS" --argjson warns "$WARNS" \
      --arg host "$HOST_NAME" --arg webui "$WEBUI_URL" --arg user "$SYNC_GUI_USER" \
      --arg timezone "$TZ_SHOW" --arg version "$INSTALLER_VERSION" \
      --argjson checks "$checks_json" \
      '{ok: ($fails == 0), fails: $fails, warns: $warns, host: $host, webui: $webui, user: $user, timezone: $timezone, version: $version, checks: $checks}'
  else
    echo
    if [ "$FAILS" -gt 0 ]; then
      printf 'Ergebnis: %d FAIL, %d WARN\n' "$FAILS" "$WARNS"
    else
      printf 'Ergebnis: alles OK (%d WARN)\n' "$WARNS"
    fi
  fi
  if [ "$FAILS" -gt 0 ]; then
    return 1
  fi
  return 0
}

# =====================================================================
#  Info / Pair
# =====================================================================
cmd_info() {
  local dev_id folders_list fid label vpath
  get_device_id
  dev_id="${DEVICE_ID:-unbekannt}"
  printf 'SecondBrain Info\n'
  printf 'Version:          %s\n' "$INSTALLER_VERSION"
  printf 'Hostname:         %s\n' "$HOST_NAME"
  printf 'Zeitzone:         %s\n' "$TZ_SHOW"
  printf 'Web-UI:           %s\n' "$WEBUI_URL"
  printf 'Web-UI-User:      %s\n' "$SYNC_GUI_USER"
  printf 'Web-UI-Passwort:  %s\n' "${SYNC_GUI_PASS:-(nicht gesetzt)}"
  printf 'Server-Device-ID: %s\n' "$dev_id"
  printf 'Sync-Adresse:     tcp://%s:22000\n' "${IP_SHOW:-<IP>}"
  printf 'Web-UI-TLS:       %s\n' "$([ "$GUI_TLS" = 1 ] && echo "an (selbstsigniert)" || echo "aus")"
  folders_list="$(api_get /rest/config/folders || true)"
  if [ -n "$folders_list" ] && printf '%s' "$folders_list" | jq -e 'type == "array"' >/dev/null 2>&1; then
    while IFS=$'\t' read -r fid label vpath; do
      [ -n "$fid" ] || continue
      printf 'Folder:           %s (Label: %s) -> %s\n' "$fid" "$label" "$vpath"
    done < <(printf '%s' "$folders_list" | jq -r '.[] | [.id, (.label // .id), .path] | @tsv' 2>/dev/null)
  fi
  printf 'Geraete-Anleitung: /root/DEVICE-SETUP.md (im Container)\n'
  return 0
}

cmd_pair() {
  local dev_id pending_json pending_count
  get_device_id
  dev_id="${DEVICE_ID:-unbekannt}"
  pending_json="$(api_get /rest/cluster/pending/devices 2>/dev/null || true)"
  pending_count=0
  if [ -n "$pending_json" ] && printf '%s' "$pending_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
    pending_count="$(printf '%s' "$pending_json" | jq 'length' 2>/dev/null || echo 0)"
  fi
  printf 'SecondBrain Pairing\n'
  printf 'Server-Device-ID: %s\n' "$dev_id"
  printf 'Sync-Adresse:     tcp://%s:22000\n' "${IP_SHOW:-<IP>}"
  printf 'Web-UI:           %s (User: %s)\n' "$WEBUI_URL" "$SYNC_GUI_USER"
  printf 'Ausstehende Anfragen: %s (Details: secondbrain device list)\n' "${pending_count:-0}"
  echo
  printf 'So verbindest du ein Geraet:\n'
  printf '  1) Syncthing auf dem Geraet installieren/starten und dort die Geraete-ID kopieren\n'
  printf '  2) Auf dem Server: secondbrain device add <geraete-id> --name "Name" --vault work|private|both\n'
  printf '  3) Auf dem Geraet die Server-Device-ID und tcp://%s:22000 eintragen, Ordner annehmen\n' "${IP_SHOW:-<IP>}"
  printf '  Eingehende Anfragen: secondbrain device approve <geraete-id> --name "Name" --vault ...\n'
  return 0
}

# =====================================================================
#  Passwort setzen
# =====================================================================
cmd_passwd() {
  local newpw="${SB_NEW_PASS:-}" generated=0 tmp gui cur_user code lc applied=0 envtmp
  while [ $# -gt 0 ]; do
    case "$1" in
      --password)
        [ $# -ge 2 ] || { err "--password braucht einen Wert."; return 2; }
        newpw="$2"; shift 2 ;;
      --password=*)
        newpw="${1#*=}"; shift ;;
      -h|--help) usage; return 0 ;;
      *) err "Unbekannte Option: $1"; return 2 ;;
    esac
  done
  if [ -z "$newpw" ]; then
    newpw="$(gen_password)"
    generated=1
  fi
  gui="$(api_get /rest/config/gui || true)"
  if ! printf '%s' "$gui" | jq -e 'type == "object"' >/dev/null 2>&1; then
    err "GUI-Konfiguration nicht abfragbar (API)."
    return 1
  fi
  cur_user="$(printf '%s' "$gui" | jq -r '.user // empty')"
  [ -n "$cur_user" ] || cur_user="$SYNC_GUI_USER"
  new_tmp tmp
  printf '%s' "$gui" | jq --arg pw "$newpw" --arg u "$cur_user" '.user = $u | .password = $pw' > "$tmp"
  for _ in 1 2 3; do
    code="$(curl_gui -sS --max-time 10 -X PUT -H "X-API-Key: $API_KEY" \
      -H "Content-Type: application/json" --data-binary @"$tmp" -o /dev/null \
      -w '%{http_code}' "${GUI_BASE}/rest/config/gui" 2>/dev/null || true)"
    sleep 1
    lc="$(gui_login_test "$cur_user" "$newpw")"
    if gui_login_ok "$lc"; then
      applied=1
      break
    fi
    case "$code" in 2*) : ;; esac
  done
  if [ "$applied" != "1" ]; then
    err "Passwort aendern fehlgeschlagen (Login-Test HTTP ${lc:-keine Antwort})."
    return 1
  fi
  new_tmp envtmp
  printf 'SYNC_GUI_USER=%q\nSYNC_GUI_PASS=%q\n' "$cur_user" "$newpw" > "$envtmp"
  chmod 600 "$envtmp"
  if mv -f "$envtmp" /root/setup.env; then
    chmod 600 /root/setup.env 2>/dev/null || true
  else
    err "setup.env konnte nicht aktualisiert werden."
    return 1
  fi
  SYNC_GUI_USER="$cur_user"
  SYNC_GUI_PASS="$newpw"
  printf '[ OK ] Web-UI-Passwort gesetzt und /root/setup.env aktualisiert (User: %s)\n' "$cur_user"
  if [ "$generated" = "1" ]; then
    printf 'Neues Passwort (generiert): %s\n' "$newpw"
  else
    printf 'Neues Passwort: gesetzt (wie angegeben)\n'
  fi
  return 0
}

# =====================================================================
#  Pending / Rescan
# =====================================================================
cmd_pending() {
  local v f items count rc=0
  if [ ! -x /usr/local/bin/track-pending.sh ]; then
    err "track-pending.sh fehlt im Container."
    return 1
  fi
  if ! runuser -u "$CT_SYNC_USER" -- env HOME="$CT_SYNC_HOME" /usr/local/bin/track-pending.sh >/dev/null 2>&1; then
    err "track-pending.sh ist fehlgeschlagen."
    rc=1
  fi
  for v in work private; do
    f="$VAULT_BASE/$v/pending.md"
    if [ ! -f "$f" ]; then
      printf '[WARN] Vault %s: pending.md fehlt\n' "$v"
      continue
    fi
    items="$(grep '^- \[ \]' "$f" 2>/dev/null || true)"
    if [ -n "$items" ]; then
      count="$(printf '%s\n' "$items" | grep -c '^- \[ \]' || true)"
      printf '[ OK ] Vault %s: %s offene Quelle(n)\n' "$v" "${count:-0}"
      printf '%s\n' "$items" | sed 's/^/  /'
    else
      printf '[ OK ] Vault %s: keine offenen Quellen\n' "$v"
    fi
  done
  return "$rc"
}

cmd_rescan() {
  local fid code fails=0
  for fid in work private; do
    code="$(curl_gui -sS --max-time 10 -X POST -H "X-API-Key: $API_KEY" \
      -o /dev/null -w '%{http_code}' "${GUI_BASE}/rest/db/scan?folder=$fid" 2>/dev/null || true)"
    case "$code" in
      2*) printf '[ OK ] Rescan angestossen: %s\n' "$fid" ;;
      *) printf '[FAIL] Rescan fehlgeschlagen: %s (HTTP %s)\n' "$fid" "${code:-keine Antwort}"; fails=1 ;;
    esac
  done
  return "$fails"
}

# =====================================================================
#  Geraete
# =====================================================================
cmd_device() {
  local sub="${1:-}"
  shift || true
  case "$sub" in
    list)
      [ $# -eq 0 ] || { err "Zu viele Argumente."; return 2; }
      device_cmd_list ;;
    add|approve)
      device_cmd_add "$sub" "$@" ;;
    remove)
      device_cmd_remove "$@" ;;
    -h|--help|help|"")
      usage; return 0 ;;
    *)
      err "Unbekannter device-Befehl: $sub (list|add|approve|remove)"
      return 2 ;;
  esac
}

device_cmd_list() {
  local dev_json folders_json pending_json configured_ids dev self_id shared addrs pending_id p_name p_addr
  local actual_found=0 pending_lines=0
  dev_json="$(api_get /rest/config/devices || true)"
  folders_json="$(api_get /rest/config/folders || true)"
  if ! printf '%s' "$dev_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
    err "Geraeteliste nicht abfragbar (API)."
    return 1
  fi
  if ! printf '%s' "$folders_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
    folders_json='[]'
  fi
  get_device_id
  self_id="${DEVICE_ID:-}"
  configured_ids="$(printf '%s' "$dev_json" | jq -r '.[].deviceID' 2>/dev/null || true)"
  if [ -n "$self_id" ]; then
    printf 'Server-Device: %s\n' "$self_id"
  fi
  printf 'Konfigurierte Geraete:\n'
  while IFS= read -r dev; do
    [ -n "$dev" ] || continue
    if [ -n "$self_id" ] && [ "$dev" = "$self_id" ]; then
      continue
    fi
    actual_found=$((actual_found + 1))
    p_name="$(printf '%s' "$dev_json" | jq -r --arg id "$dev" 'map(select(.deviceID == $id))[0] | .name // "-"' 2>/dev/null || echo -)"
    addrs="$(printf '%s' "$dev_json" | jq -r --arg id "$dev" 'map(select(.deviceID == $id))[0] | ((.addresses // []) | join(","))' 2>/dev/null || true)"
    [ -n "$addrs" ] || addrs="-"
    shared="$(printf '%s' "$folders_json" | jq -r --arg id "$dev" '[.[] | select((.devices // []) | map(.deviceID) | index($id)) | (.label // .id)] | join(",")' 2>/dev/null || true)"
    [ -n "$shared" ] || shared="-"
    printf '  - %s\n    Name: %s\n    Ordner: %s\n    Adressen: %s\n' "$dev" "$p_name" "$shared" "$addrs"
  done <<< "$configured_ids"
  if [ "$actual_found" -eq 0 ]; then
    printf '  (keine weiteren Geraete)\n'
  fi

  pending_json="$(api_get /rest/cluster/pending/devices 2>/dev/null || true)"
  printf 'Ausstehende Geraeteanfragen:\n'
  if [ -n "$pending_json" ] && printf '%s' "$pending_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
    while IFS=$'\t' read -r pending_id p_name p_addr; do
      [ -n "$pending_id" ] || continue
      if printf '%s\n' "$configured_ids" | grep -qxF -- "$pending_id"; then
        continue
      fi
      pending_lines=$((pending_lines + 1))
      [ -n "$p_name" ] || p_name="-"
      [ -n "$p_addr" ] || p_addr="-"
      printf '  - %s\n    Name: %s\n    Adresse: %s\n    Annehmen: secondbrain device approve %s --name "%s" --vault work|private|both\n' \
        "$pending_id" "$p_name" "$p_addr" "$pending_id" "$p_name"
    done < <(printf '%s' "$pending_json" | jq -r 'to_entries[] | [.key, (.value.name // "-"), (.value.address // "-")] | @tsv' 2>/dev/null)
    if [ "$pending_lines" -eq 0 ]; then
      printf '  (keine)\n'
    fi
  else
    printf '  (keine)\n'
  fi
  return 0
}

# Geraet anlegen/aktualisieren und Ordner teilen.
# $1=ID $2=Name $3=vault $4=optionale Adresse
device_upsert() {
  local id="$1" name="$2" vault="$3" addr_hint="${4:-}"
  local dev_json existing tmp code pending_json addr name_from_pending targets v fjson ftmp

  dev_json="$(api_get /rest/config/devices || true)"
  if ! printf '%s' "$dev_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
    err "Geraeteliste nicht abfragbar (API)."
    return 1
  fi
  get_device_id
  if is_self_device "$id"; then
    err "Das ist die Server-Device-ID selbst."
    return 1
  fi

  pending_json="$(api_get /rest/cluster/pending/devices 2>/dev/null || true)"
  addr="$addr_hint"
  if [ -z "$addr" ] && [ -n "$pending_json" ] && printf '%s' "$pending_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
    addr="$(printf '%s' "$pending_json" | jq -r --arg id "$id" '.[$id].address // empty' 2>/dev/null || true)"
  fi
  [ -n "$addr" ] || addr="dynamic"
  if [ -z "$name" ] && [ -n "$pending_json" ] && printf '%s' "$pending_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
    name="$(printf '%s' "$pending_json" | jq -r --arg id "$id" '.[$id].name // empty' 2>/dev/null || true)"
  fi
  name_from_pending=0
  if [ -z "$name" ]; then
    name="${id%%-*}"
    name_from_pending=1
  fi

  existing="$(printf '%s' "$dev_json" | jq -c --arg id "$id" 'map(select(.deviceID == $id))[0] // empty' 2>/dev/null || true)"
  new_tmp tmp
  if [ -n "$existing" ]; then
    printf '%s' "$existing" | jq --arg name "$name" --arg addr "$addr" \
      '.name = $name | .addresses = (if $addr == "dynamic" then (.addresses // ["dynamic"]) else [$addr] end)' > "$tmp"
    code="$(api_send PUT "/rest/config/devices/$id" "$tmp" || true)"
    if [ -z "$code" ] || [ "${code#2}" = "$code" ]; then
      err "Geraet '$id' konnte nicht aktualisiert werden (HTTP ${code:-keine Antwort})."
      return 1
    fi
  else
    printf '%s' "$dev_json" | jq --arg id "$id" --arg name "$name" --arg addr "$addr" '
      (map(select(.deviceID == $id))[0]) //
      ((map(select(.deviceID != null))[0] // {
          deviceID: "", name: "", addresses: ["dynamic"], compression: "dynamic",
          introducer: false, skipIntroductionRemovals: false, introducedBy: "",
          paused: false, allowedNetworks: [], autoAcceptFolders: false,
          maxSendKbps: 0, maxRecvKbps: 0, maxRequestKiB: 0, untrusted: false, remoteGUIPort: 0
        })
        | .deviceID = $id | .name = $name | .addresses = [$addr]
        | .introducer = false | .introducedBy = "" | .paused = false | .autoAcceptFolders = false)
    ' > "$tmp"
    code="$(api_send POST /rest/config/devices "$tmp" || true)"
    if [ -z "$code" ] || [ "${code#2}" = "$code" ]; then
      err "Geraet '$id' konnte nicht angelegt werden (HTTP ${code:-keine Antwort})."
      return 1
    fi
  fi

  case "$vault" in
    both) targets="work private" ;;
    work) targets="work" ;;
    private) targets="private" ;;
    *) err "Ungueltiger Vault: '$vault' (work|private|both)"; return 1 ;;
  esac
  for v in $targets; do
    fjson="$(api_get "/rest/config/folders/$v" || true)"
    if ! printf '%s' "$fjson" | jq -e 'type == "object"' >/dev/null 2>&1; then
      err "Folder '$v' nicht abfragbar (API)."
      return 1
    fi
    if printf '%s' "$fjson" | jq -e --arg id "$id" '((.devices // []) | map(.deviceID) | index($id)) != null' >/dev/null 2>&1; then
      continue
    fi
    new_tmp ftmp
    printf '%s' "$fjson" | jq --arg id "$id" '.devices = ((.devices // []) + [{deviceID: $id}])' > "$ftmp"
    code="$(api_send PUT "/rest/config/folders/$v" "$ftmp" || true)"
    if [ -z "$code" ] || [ "${code#2}" = "$code" ]; then
      err "Folder '$v' konnte nicht geteilt werden (HTTP ${code:-keine Antwort})."
      return 1
    fi
  done

  # Verifikation: Geraet und Ordnerfreigaben zuruecklesen
  if ! api_get /rest/config/devices | jq -e --arg id "$id" 'map(select(.deviceID == $id)) | length == 1' >/dev/null 2>&1; then
    err "Verifikation fehlgeschlagen: Geraet '$id' nicht in Konfiguration."
    return 1
  fi
  for v in $targets; do
    if ! api_get "/rest/config/folders/$v" | jq -e --arg id "$id" '((.devices // []) | map(.deviceID) | index($id)) != null' >/dev/null 2>&1; then
      err "Verifikation fehlgeschlagen: Folder '$v' enthaelt Geraet '$id' nicht."
      return 1
    fi
  done

  printf '[ OK ] Geraet hinzugefuegt: %s (%s)\n' "$name" "$id"
  printf '       Geteilte Ordner: %s\n' "$targets"
  printf '       Adresse: %s\n' "$addr"
  if [ "$name_from_pending" = "1" ]; then
    printf '       Hinweis: Kein Name angegeben - bitte mit --name setzen (secondbrain device add ...).\n'
  fi
  return 0
}

device_cmd_add() {
  local sub="$1"
  shift
  local id="" name="" vault=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --name)
        [ $# -ge 2 ] || { err "--name braucht einen Wert."; return 2; }
        name="$2"; shift 2 ;;
      --name=*)
        name="${1#*=}"; shift ;;
      --vault)
        [ $# -ge 2 ] || { err "--vault braucht einen Wert."; return 2; }
        vault="$2"; shift 2 ;;
      --vault=*)
        vault="${1#*=}"; shift ;;
      -h|--help) usage; return 0 ;;
      -*) err "Unbekannte Option: $1"; return 2 ;;
      *)
        if [ -z "$id" ]; then
          id="$1"; shift
        else
          err "Zu viele Argumente."; return 2
        fi ;;
    esac
  done
  [ -n "$id" ] || { err "Device-ID fehlt."; return 2; }
  id="$(printf '%s' "$id" | tr '[:lower:]' '[:upper:]')"
  if ! valid_device_id "$id"; then
    err "Ungueltige Device-ID: '$id' (Format: 8 Gruppen aus 7 Zeichen, z. B. XXXXXXX-XXXXXXX-...)."
    return 2
  fi
  case "$vault" in
    work|private|both) ;;
    "") err "Bitte --vault work|private|both angeben."; return 2 ;;
    *) err "Ungueltiger Vault: '$vault' (work|private|both)"; return 2 ;;
  esac

  if [ "$sub" = "approve" ]; then
    local pending_json
    pending_json="$(api_get /rest/cluster/pending/devices 2>/dev/null || true)"
    if ! printf '%s' "$pending_json" | jq -e --arg id "$id" 'type == "object" and (has($id))' >/dev/null 2>&1; then
      local dev_exists=0
      if api_get /rest/config/devices | jq -e --arg id "$id" 'map(select(.deviceID == $id)) | length > 0' >/dev/null 2>&1; then
        dev_exists=1
      fi
      if [ "$dev_exists" != "1" ]; then
        err "Geraet '$id' ist nicht in den ausstehenden Anfragen."
        return 1
      fi
    fi
    local paddr
    paddr="$(printf '%s' "$pending_json" | jq -r --arg id "$id" '.[$id].address // empty' 2>/dev/null || true)"
    device_upsert "$id" "$name" "$vault" "$paddr"
  else
    device_upsert "$id" "$name" "$vault"
  fi
}

device_cmd_remove() {
  local id="" dev_json folders_json tmp code v fjson ftmp removed=0
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help) usage; return 0 ;;
      -*) err "Unbekannte Option: $1"; return 2 ;;
      *)
        if [ -z "$id" ]; then id="$1"; shift; else err "Zu viele Argumente."; return 2; fi ;;
    esac
  done
  [ -n "$id" ] || { err "Device-ID fehlt."; return 2; }
  id="$(printf '%s' "$id" | tr '[:lower:]' '[:upper:]')"
  if ! valid_device_id "$id"; then
    err "Ungueltige Device-ID: '$id'."
    return 2
  fi
  get_device_id
  if is_self_device "$id"; then
    err "Die Server-Device-ID kann nicht entfernt werden."
    return 1
  fi
  dev_json="$(api_get /rest/config/devices || true)"
  if ! printf '%s' "$dev_json" | jq -e --arg id "$id" 'map(select(.deviceID == $id)) | length > 0' >/dev/null 2>&1; then
    err "Geraet '$id' nicht gefunden."
    return 1
  fi
  folders_json="$(api_get /rest/config/folders || true)"
  if printf '%s' "$folders_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
    while IFS= read -r v; do
      [ -n "$v" ] || continue
      fjson="$(api_get "/rest/config/folders/$v" || true)"
      if ! printf '%s' "$fjson" | jq -e --arg id "$id" '((.devices // []) | map(.deviceID) | index($id)) != null' >/dev/null 2>&1; then
        continue
      fi
      new_tmp ftmp
      printf '%s' "$fjson" | jq --arg id "$id" '.devices = ((.devices // []) | map(select(.deviceID != $id)))' > "$ftmp"
      code="$(api_send PUT "/rest/config/folders/$v" "$ftmp" || true)"
      if [ -z "$code" ] || [ "${code#2}" = "$code" ]; then
        err "Folder '$v' konnte nicht aktualisiert werden (HTTP ${code:-keine Antwort})."
        return 1
      fi
    done < <(printf '%s' "$folders_json" | jq -r --arg id "$id" '.[] | select((.devices // []) | map(.deviceID) | index($id)) | .id' 2>/dev/null)
  fi
  code="$(api_send DELETE "/rest/config/devices/$id" || true)"
  if [ -z "$code" ] || [ "${code#2}" = "$code" ]; then
    err "Geraet '$id' konnte nicht entfernt werden (HTTP ${code:-keine Antwort})."
    return 1
  fi
  if api_get /rest/config/devices | jq -e --arg id "$id" 'map(select(.deviceID == $id)) | length == 0' >/dev/null 2>&1; then
    removed=1
  fi
  if [ "$removed" != "1" ]; then
    err "Verifikation fehlgeschlagen: Geraet '$id' noch vorhanden."
    return 1
  fi
  printf '[ OK ] Geraet entfernt: %s (aus Geraeteliste und Ordnern)\n' "$id"
  return 0
}

# =====================================================================
#  Agent / TLS
# =====================================================================
cmd_agent() {
  local sub="${1:-status}" agent_found="" active
  case "$sub" in
    status)
      for c in opencode claude codex; do
        if command -v "$c" >/dev/null 2>&1; then agent_found="$c"; break; fi
      done
      if [ -f /etc/secondbrain/autonomous ]; then active="an"; else active="aus"; fi
      if [ "$active" = "an" ]; then
        if [ -n "$agent_found" ]; then
          printf '[ OK ] Autonome Wartung: aktiv (Agent: %s)\n' "$agent_found"
        else
          printf '[WARN] Autonome Wartung: aktiv, aber kein Agent (opencode/claude/codex) installiert\n'
        fi
      else
        printf '[ OK ] Autonome Wartung: aus (aktivieren: secondbrain agent enable)\n'
      fi
      if [ -n "$agent_found" ]; then
        printf '       Agent gefunden: %s\n' "$agent_found"
      else
        printf '       Kein Agent gefunden (opencode/claude/codex im PATH)\n'
      fi
      if [ -f /var/log/secondbrain-maintain.log ]; then
        printf '       Letzte Logzeilen (/var/log/secondbrain-maintain.log):\n'
        tail -n 3 /var/log/secondbrain-maintain.log 2>/dev/null | sed 's/^/         /' || true
      fi
      ;;
    enable)
      for c in opencode claude codex; do
        if command -v "$c" >/dev/null 2>&1; then agent_found="$c"; break; fi
      done
      mkdir -p /etc/secondbrain
      : > /etc/secondbrain/autonomous
      if [ -n "$agent_found" ]; then
        printf '[ OK ] Autonome Wartung aktiviert (Agent: %s)\n' "$agent_found"
      else
        printf '[WARN] Autonome Wartung aktiviert, aber kein Agent (opencode/claude/codex) installiert\n'
      fi
      ;;
    disable)
      rm -f /etc/secondbrain/autonomous
      printf '[ OK ] Autonome Wartung deaktiviert\n'
      ;;
    -h|--help|help)
      usage ;;
    *)
      err "Unbekannter agent-Befehl: $sub (status|enable|disable)"
      return 2 ;;
  esac
  return 0
}

cmd_tls() {
  local sub="${1:-status}" want="false" tmp applied=0
  case "$sub" in
    status)
      if [ "$GUI_TLS" = "1" ]; then
        printf '[ OK ] Web-UI-TLS: an (%s, selbstsigniertes Zertifikat)\n' "$WEBUI_URL"
      else
        printf '[ OK ] Web-UI-TLS: aus (%s - nur fuer LAN geeignet)\n' "$WEBUI_URL"
      fi
      return 0
      ;;
    on|off)
      [ "$sub" = "on" ] && want="true"
      new_tmp tmp
      for _ in 1 2 3 4 5; do
        # Nur useTLS per PATCH aendern - das Passwort-Hash in der GUI-Config bleibt unberuehrt.
        printf '{"useTLS": %s}' "$want" > "$tmp"
        curl_gui -sS --max-time 10 -X PATCH -H "X-API-Key: $API_KEY" \
          -H "Content-Type: application/json" --data-binary @"$tmp" -o /dev/null \
          -w '%{http_code}' "${GUI_BASE}/rest/config/gui" >/dev/null 2>&1 || true
        sleep 1
        detect_gui_tls
        if { [ "$want" = "true" ] && [ "$GUI_TLS" = "1" ]; } || { [ "$want" = "false" ] && [ "$GUI_TLS" = "0" ]; }; then
          if api_get /rest/system/version >/dev/null 2>&1; then
            applied=1
            break
          fi
        fi
      done
      if [ "$applied" != "1" ]; then
        err "TLS-Umschaltung fehlgeschlagen."
        return 1
      fi
      if [ "$want" = "true" ]; then
        printf '[ OK ] Web-UI-TLS aktiviert: %s\n' "$WEBUI_URL"
        printf '       Selbstsigniertes Zertifikat: Browser zeigt eine Sicherheitswarnung (Ausnahme bestaetigen).\n'
      else
        printf '[ OK ] Web-UI-TLS deaktiviert: %s\n' "$WEBUI_URL"
      fi
      return 0
      ;;
    -h|--help|help)
      usage
      return 0 ;;
    *)
      err "Unbekannter tls-Befehl: $sub (status|on|off)"
      return 2 ;;
  esac
}

# =====================================================================
#  Hauptprogramm
# =====================================================================
if [ $# -eq 0 ]; then
  CMD_MODE="status"
  cmd_status
  exit $?
fi
CMD_MODE="$1"
shift
case "$CMD_MODE" in
  status|doctor)
    cmd_status "$@"
    exit $? ;;
  info)
    [ $# -le 1 ] || { err "Zu viele Argumente."; exit 2; }
    cmd_info ;;
  pair)
    [ $# -le 1 ] || { err "Zu viele Argumente."; exit 2; }
    cmd_pair ;;
  passwd)
    cmd_passwd "$@"
    exit $? ;;
  pending)
    [ $# -le 1 ] || { err "Zu viele Argumente."; exit 2; }
    cmd_pending
    exit $? ;;
  rescan)
    [ $# -le 1 ] || { err "Zu viele Argumente."; exit 2; }
    cmd_rescan
    exit $? ;;
  device)
    cmd_device "$@"
    exit $? ;;
  agent)
    cmd_agent "$@"
    exit $? ;;
  tls)
    cmd_tls "$@"
    exit $? ;;
  version|-V|--version)
    printf 'SecondBrain Container-Helfer v%s (Installer %s)\n' "$CTL_VERSION" "$INSTALLER_VERSION"
    exit 0 ;;
  -h|--help|help)
    usage
    exit 0 ;;
  *)
    err "Unbekannter Befehl: $CMD_MODE"
    usage >&2
    exit 2 ;;
esac
