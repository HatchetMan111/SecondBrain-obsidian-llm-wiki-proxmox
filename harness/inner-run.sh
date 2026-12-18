#!/usr/bin/env bash
# =============================================================================
#  Sandbox-Harness fuer setup-inner.sh
#  Fuehrt das Container-Setupscript mit Pfad-Umschreibung in einer Sandbox aus.
#  Gemockt: apt-get, systemctl, journalctl, runuser, syncthing, curl (REST-API),
#  htpasswd, useradd/groupadd/getent/id, chown, hostname, git(--system).
#  Echt: git, jq, Dateisystem-Logik, Scaffolding, Cron-Dateien, DEVICE-SETUP.
#
#  Aufruf: bash harness/inner-run.sh
# =============================================================================
set -uo pipefail

REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
INNER_SRC="$REPO/setup-inner.sh"

PASS=0
FAIL=0
FAILED_MSGS=""
CASE=""
MKROOT="${MKROOT:-$(mktemp -d /tmp/secondbrain-inner.XXXXXX)}"
IBIN="$MKROOT/bin"
SB="$MKROOT/sb"
STATE="$MKROOT/state"
OUT=""
RC=0
INNER_ENV=()
REAL_GIT="$(env -i bash -c 'PATH=/usr/bin:/bin command -v git' 2>/dev/null || true)"

cleanup() {
  if [[ "${HARNESS_KEEP:-0}" == "1" ]]; then
    echo "HARNESS_KEEP=1 - Sandbox behalten: $MKROOT"
  else
    rm -rf "$MKROOT"
  fi
}
trap cleanup EXIT

mkdir -p "$IBIN"

link_real() {
  local tool="$1" real
  real="$(env -i bash -c "PATH=/usr/bin:/bin command -v '$tool'" 2>/dev/null || true)"
  if [[ -n "$real" && "$real" != "$tool" && -f "$real" ]]; then
    ln -sf "$real" "$IBIN/$tool"
  fi
}
REAL_TOOLS=(bash cat grep sed awk head tail sort tr cut wc cp mv rm mkdir rmdir mktemp
  chmod find dirname basename tee seq date touch env ls printf base64 jq stat diff readlink df du)
for t in "${REAL_TOOLS[@]}"; do
  link_real "$t"
done

write_mock() {
  local name="$1"
  rm -f "$IBIN/$name"
  cat > "$IBIN/$name"
  chmod +x "$IBIN/$name"
}

#--- Mocks -------------------------------------------------------------------
write_mock sleep <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

write_mock apt-get <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
printf 'apt-get %s\n' "$*" >> "$ST/apt-calls.txt"
if [[ "$*" == *"install"* && "${MOCK_APT_FAIL:-0}" == "1" ]]; then
  echo "mock: apt-get install fehlgeschlagen" >&2
  exit 100
fi
exit 0
MOCK

write_mock systemctl <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
printf 'systemctl %s\n' "$*" >> "$ST/systemctl-calls.txt"
if [[ "${1:-}" == "status" ]]; then
  echo "mock: active (running)"
fi
if [[ "${1:-}" == "is-active" ]]; then
  svc="${*: -1}"
  if [[ -f "$ST/inactive-services.txt" ]] && grep -qxF -- "$svc" "$ST/inactive-services.txt" 2>/dev/null; then
    [[ "$*" == *"--quiet"* ]] || echo "inactive"
    exit 3
  fi
  [[ "$*" == *"--quiet"* ]] || echo "active"
  exit 0
fi
if [[ "${1:-}" == "is-enabled" ]]; then
  [[ "$*" == *"--quiet"* ]] || echo "enabled"
  exit 0
fi
exit 0
MOCK

write_mock journalctl <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
printf 'journalctl %s\n' "$*" >> "$ST/journalctl-calls.txt"
echo "mock: journal"
exit 0
MOCK

write_mock chown <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

write_mock useradd <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
printf 'useradd %s\n' "$*" >> "$ST/useradd-calls.txt"
touch "$ST/user-exists"
exit 0
MOCK

write_mock groupadd <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
printf 'groupadd %s\n' "$*" >> "$ST/groupadd-calls.txt"
exit 0
MOCK

write_mock getent <<'MOCK'
#!/usr/bin/env bash
# Gruppe syncthing existiert anfangs nicht
if [[ "${1:-}" == "group" ]]; then
  HS="$(dirname "$(readlink -f "$0")")"
  MK="$(dirname "$HS")"
  ST="$MK/state"
  [[ -f "$ST/group-exists" ]] && exit 0
  exit 1
fi
exit 0
MOCK

write_mock id <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
if [[ "${1:-}" == "-u" && "${2:-}" == "syncthing" ]]; then
  [[ -f "$ST/user-exists" ]] && exit 0
  exit 1
fi
echo 1000
exit 0
MOCK

write_mock runuser <<'MOCK'
#!/usr/bin/env bash
# runuser -u USER -- CMD...  (im Test ohne echten Userwechsel)
while [[ $# -gt 0 ]]; do
  case "$1" in
    -u) shift 2 ;;
    --) shift; break ;;
    -l|-g|-G) shift 2 ;;
    *) break ;;
  esac
done
exec "$@"
MOCK

write_mock hostname <<'MOCK'
#!/usr/bin/env bash
case "${1:-}" in
  -I) echo "${MOCK_CT_IP:-10.0.0.150}" ;;
  -s) echo "secondbrain" ;;
  *) echo "secondbrain" ;;
esac
MOCK

write_mock timedatectl <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
printf 'timedatectl %s\n' "$*" >> "$ST/timedatectl-calls.txt"
case "${1:-}" in
  set-timezone)
    printf '%s\n' "${2:-}" > "$ST/timezone.txt"
    exit 0
    ;;
  show)
    if [[ -f "$ST/timezone.txt" ]]; then
      cat "$ST/timezone.txt"
    else
      echo "${MOCK_HOST_TZ:-Europe/Berlin}"
    fi
    exit 0
    ;;
  *)
    printf '               Time zone: %s\n' "$(cat "$ST/timezone.txt" 2>/dev/null || echo Europe/Berlin)"
    exit 0
    ;;
esac
MOCK

write_mock syncthing <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
printf 'syncthing %s\n' "$*" >> "$ST/syncthing-calls.txt"
home="${HOME:-}"
[ -n "$home" ] || home="$MK/sb/home/syncthing"
base="$home/.local/state/syncthing"
if [[ "${MOCK_SYNC_OLD_PATH:-0}" == "1" ]]; then
  base="$home/.config/syncthing"
fi
case "${1:-}" in
  serve)
    if [[ "$*" == *"--paths"* ]]; then
      printf 'Configuration file:\n\t%s\n\n' "$base/config.xml"
      printf 'Device private key & certificate files:\n\t%s\n\t%s\n\n' "$base/cert.pem" "$base/key.pem"
      exit 0
    fi
    exit 0
    ;;
  generate)
    mkdir -p "$base"
    if [[ ! -f "$base/config.xml" ]]; then
      cat > "$base/config.xml" <<XML
<configuration version="37">
    <device id="TESTDEVICEID-AAAA-BBBB" name="test"></device>
    <gui enabled="true" tls="false">
        <address>127.0.0.1:8384</address>
        <apikey>TESTAPIKEY</apikey>
        <theme>default</theme>
    </gui>
</configuration>
XML
    fi
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
MOCK

write_mock htpasswd <<'MOCK'
#!/usr/bin/env bash
# unterstuetzt: htpasswd -niB -C 10 USER (Passwort stdin) und -nbB USER PASS
user=""
pass=""
stdin_mode=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -C) shift 2 ;;
    -*i*) stdin_mode=1; shift ;;
    -*) shift ;;
    *)
      if [[ -z "$user" ]]; then user="$1"; else pass="$1"; fi
      shift
      ;;
  esac
done
if [[ "$stdin_mode" == "1" || -z "$pass" ]]; then
  IFS= read -r pass || true
fi
printf '%s:$2y$10$%s\n' "$user" "$(printf '%s' "$pass" | base64 -w0)"
MOCK

write_mock git <<'MOCK'
#!/usr/bin/env bash
for a in "$@"; do
  if [[ "$a" == "--system" ]]; then
    for b in "$@"; do
      if [[ "$b" == "--get-all" ]]; then exit 1; fi
    done
    exit 0
  fi
done
exec "$MOCK_REAL_GIT" "$@"
MOCK

write_mock curl <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
printf 'curl %s\n' "$*" >> "$ST/curl-calls.txt"

method="GET"
url=""
out=""
wfmt=""
datafile=""
headers=()
userpass=""
dump_headers=0
args=("$@")
i=0
while (( i < ${#args[@]} )); do
  a="${args[$i]}"
  case "$a" in
    -o|--output) out="${args[$((i+1))]:-}"; i=$((i+2)) ;;
    -w|--write-out) wfmt="${args[$((i+1))]:-}"; i=$((i+2)) ;;
    -H|--header) headers+=("${args[$((i+1))]:-}"); i=$((i+2)) ;;
    -X|--request) method="${args[$((i+1))]:-}"; i=$((i+2)) ;;
    --data-binary|-d|--data) datafile="${args[$((i+1))]:-}"; i=$((i+2)) ;;
    -D|--dump-header)
      if [[ "${args[$((i+1))]:-}" == "-" ]]; then dump_headers=1; fi
      i=$((i+2)) ;;
    -u|--user) userpass="${args[$((i+1))]:-}"; i=$((i+2)) ;;
    --max-time|-m) i=$((i+2)) ;;
    http://*|https://*) url="$a"; i=$((i+1)) ;;
    *) i=$((i+1)) ;;
  esac
done
path="${url#http://127.0.0.1:8384}"
path="${path#https://127.0.0.1:8384}"
path="${path#http://10.0.0.150:8384}"
path="${path#https://10.0.0.150:8384}"

code=200
body=""
resp_file=""

if [[ -n "$userpass" ]]; then
  u="${userpass%%:*}"
  p="${userpass#*:}"
  expected="\$2a\$10\$$(printf '%s' "$p" | base64 -w0)"
  if [[ "${MOCK_LOGIN_COOKIELESS:-0}" == "1" ]]; then
    code=200
  elif [[ "${MOCK_LOGIN_FAIL:-0}" == "1" ]]; then
    code=401
  elif [[ -f "$ST/gui.json" ]] && jq -e --arg u "$u" --arg pw "$expected" \
      '.user == $u and .password == $pw' "$ST/gui.json" >/dev/null 2>&1; then
    code=200
  else
    code=401
  fi
  if [[ "$code" == "200" && "$path" == "/rest/system/status" ]]; then
    body='{"myID":"TESTDEVICEID-AAAA-BBBB"}'
  fi
else
  key=""
  for h in "${headers[@]}"; do
    case "$h" in
      "X-API-Key:"*) key="${h#X-API-Key:}"; key="${key# }" ;;
    esac
  done
  if [[ "${#headers[@]}" -gt 0 && "$key" != "TESTAPIKEY" ]]; then
    code=403
    body="bad api key"
  elif [[ "${MOCK_API_DOWN:-0}" == "1" && "$path" == "/rest/system/version" ]]; then
    exit 7
  else
    case "${method}:${path}" in
      GET:/rest/system/version)
        body='{"version":"1.29.5"}'
        ;;
      GET:/rest/system/status)
        body='{"myID":"TESTDEVICEID-AAAA-BBBB"}'
        ;;
      GET:/rest/db/status*)
        body='{"state":"idle","errors":0}'
        ;;
      GET:/rest/config/gui)
        if [[ -f "$ST/gui.json" ]]; then
          resp_file="$ST/gui.json"
        else
          body='{"enabled":true,"address":"127.0.0.1:8384","apiKey":"TESTAPIKEY","theme":"default"}'
        fi
        ;;
      PUT:/rest/config/gui)
        df="${datafile#@}"
        if [[ "${MOCK_GUI_PUT_FAIL:-0}" == "1" ]]; then
          code=500
          body="mock put fail"
        elif [[ -f "$df" ]] && jq -e '.user and (.password | length > 0)' "$df" >/dev/null 2>&1; then
          # Syncthing-Verhalten nachbilden: Klartext-Passwort wird beim
          # Speichern gehasht (ein bereits gehashter Wert wuerde erneut gehasht).
          cp "$df" "$ST/gui-put.json"
          plain="$(jq -r '.password' "$df")"
          jq --arg h "\$2a\$10\$$(printf '%s' "$plain" | base64 -w0)" '.password = $h' "$df" > "$ST/gui.json"
          cfg="$(find "$MK/sb/home/syncthing" -name config.xml 2>/dev/null | head -n1 || true)"
          if [[ -n "$cfg" && -f "$cfg" ]]; then
            tlsval="$(jq -r '.useTLS // .tls // "false"' "$ST/gui.json")"
            sed -i -E "s/(<gui[^>]*tls=\")[a-z]+/\1${tlsval}/" "$cfg"
          fi
          if [[ "${MOCK_GUI_PUT_EMPTY:-0}" == "1" ]]; then
            echo "curl: (52) Empty reply from server" >&2
            exit 52
          fi
        else
          code=400
          body="invalid gui json"
        fi
        ;;
      PATCH:/rest/config/gui)
        df="${datafile#@}"
        if [[ -f "$df" ]] && jq -e 'type == "object"' "$df" >/dev/null 2>&1; then
          [[ -f "$ST/gui.json" ]] || echo '{}' > "$ST/gui.json"
          jq --slurpfile p "$df" '. * $p[0]' "$ST/gui.json" > "$ST/gui.json.tmp" && mv "$ST/gui.json.tmp" "$ST/gui.json"
          cfg="$(find "$MK/sb/home/syncthing" -name config.xml 2>/dev/null | head -n1 || true)"
          if [[ -n "$cfg" && -f "$cfg" ]]; then
            tlsval="$(jq -r '.useTLS // .tls // "false"' "$ST/gui.json")"
            sed -i -E "s/(<gui[^>]*tls=\")[a-z]+/\1${tlsval}/" "$cfg"
          fi
        else
          code=400
          body="invalid gui patch"
        fi
        ;;
      GET:/rest/config/folders)
        if [[ -f "$ST/folders.json" ]]; then
          resp_file="$ST/folders.json"
        else
          body='[]'
        fi
        ;;
      POST:/rest/config/folders)
        df="${datafile#@}"
        if [[ "${MOCK_FOLDER_REJECT:-0}" == "1" ]]; then
          code=400
          body="mock folder reject"
        elif [[ -f "$df" ]] && jq -e '.id and .label and .path and (.versioning.params | to_entries | all(.value | type == "string"))' "$df" >/dev/null 2>&1; then
          cur="$ST/folders.json"
          [[ -f "$cur" ]] || echo '[]' > "$cur"
          jq --slurpfile new "$df" '. + $new' "$cur" > "$cur.tmp" && mv "$cur.tmp" "$cur"
        else
          code=400
          body="invalid folder json"
        fi
        ;;
      GET:/rest/config/folders/*)
        fid="${path#/rest/config/folders/}"
        if [[ -f "$ST/folders.json" ]] && jq -e --arg id "$fid" 'type == "array" and (map(select(.id == $id)) | length > 0)' "$ST/folders.json" >/dev/null 2>&1; then
          body="$(jq -c --arg id "$fid" 'map(select(.id == $id))[0]' "$ST/folders.json")"
        else
          code=404
          body="not found"
        fi
        ;;
      PUT:/rest/config/folders/*)
        fid="${path#/rest/config/folders/}"
        df="${datafile#@}"
        if [[ -f "$df" && -f "$ST/folders.json" ]]; then
          jq --arg id "$fid" --slurpfile new "$df" 'map(if .id == $id then $new[0] else . end)' "$ST/folders.json" > "$ST/folders.json.tmp" && mv "$ST/folders.json.tmp" "$ST/folders.json"
        else
          code=404
          body="not found"
        fi
        ;;
      GET:/rest/config/devices)
        if [[ -f "$ST/devices.json" ]]; then
          resp_file="$ST/devices.json"
        else
          body='[]'
        fi
        ;;
      POST:/rest/config/devices)
        df="${datafile#@}"
        if [[ -f "$df" ]] && jq -e '.deviceID' "$df" >/dev/null 2>&1; then
          [[ -f "$ST/devices.json" ]] || echo '[]' > "$ST/devices.json"
          jq --slurpfile new "$df" '. + [$new[0]]' "$ST/devices.json" > "$ST/devices.json.tmp" && mv "$ST/devices.json.tmp" "$ST/devices.json"
        else
          code=400
          body="invalid device json"
        fi
        ;;
      PUT:/rest/config/devices/*)
        did="${path#/rest/config/devices/}"
        df="${datafile#@}"
        if [[ -f "$df" && -f "$ST/devices.json" ]]; then
          jq --arg id "$did" --slurpfile new "$df" 'map(if .deviceID == $id then $new[0] else . end)' "$ST/devices.json" > "$ST/devices.json.tmp" && mv "$ST/devices.json.tmp" "$ST/devices.json"
        else
          code=404
          body="not found"
        fi
        ;;
      DELETE:/rest/config/devices/*)
        did="${path#/rest/config/devices/}"
        if [[ -f "$ST/devices.json" ]]; then
          jq --arg id "$did" 'map(select(.deviceID != $id))' "$ST/devices.json" > "$ST/devices.json.tmp" && mv "$ST/devices.json.tmp" "$ST/devices.json"
        fi
        ;;
      GET:/rest/cluster/pending/devices)
        if [[ -f "$ST/pending.json" ]]; then
          resp_file="$ST/pending.json"
        else
          body='{}'
        fi
        ;;
      POST:/rest/db/scan*)
        body=''
        ;;
      *)
        code=404
        body="not found"
        ;;
    esac
  fi
fi

if [[ "$dump_headers" == "1" ]]; then
  printf 'HTTP/1.1 %s Mock\r\n' "$code"
  if [[ -n "$userpass" && "$code" == "200" && "${MOCK_LOGIN_COOKIELESS:-0}" != "1" ]]; then
    printf 'Set-Cookie: sessionid-TEST=mocksession; Path=/\r\n'
  else
    printf 'Set-Cookie: CSRF-Token-TEST=abc; Path=/\r\n'
  fi
  printf '\r\n'
fi
if [[ -n "$wfmt" ]]; then
  printf '%s' "$wfmt" | sed "s/%{http_code}/${code}/"
  exit 0
fi
if (( code >= 400 )); then
  [[ -n "$body" ]] && printf '%s' "$body" >&2
  exit 22
fi
if [[ -n "$resp_file" ]]; then
  if [[ -n "$out" && "$out" != "/dev/null" ]]; then
    cp "$resp_file" "$out"
  else
    cat "$resp_file"
  fi
elif [[ -n "$out" && "$out" != "/dev/null" ]]; then
  [[ -n "$body" ]] && printf '%s' "$body" > "$out"
else
  [[ -n "$body" ]] && printf '%s' "$body"
fi
exit 0
MOCK

#--- Sandbox / Helfer --------------------------------------------------------
reset_inner() {
  rm -rf "$SB" "$STATE" "$MKROOT/inner-sandbox.sh"
  mkdir -p "$SB/root" "$SB/tmp" "$SB/home/root" "$SB/srv/vaults" \
    "$SB/etc/systemd/system" "$SB/usr/local/bin" "$SB/etc/cron.d" "$SB/etc/logrotate.d" "$SB/var/log" \
    "$SB/usr/share/zoneinfo/Europe" "$STATE"
  touch "$SB/usr/share/zoneinfo/Europe/Berlin"
  echo '[]' > "$STATE/folders.json"
  : > "$STATE/curl-calls.txt"
  : > "$STATE/systemctl-calls.txt"
  : > "$STATE/timedatectl-calls.txt"
  rm -f "$STATE/timezone.txt" "$STATE/inactive-services.txt"

  # Absolute Pfade ins Sandbox-Verzeichnis umschreiben (fuer Tests)
  rewrite_paths() {
    sed -e "s|/tmp/|$SB/tmp/|g" \
        -e "s|/srv/vaults|$SB/srv/vaults|g" \
        -e "s|/home/syncthing|$SB/home/syncthing|g" \
        -e "s|/root/|$SB/root/|g" \
        -e "s|/etc/systemd/system|$SB/etc/systemd/system|g" \
        -e "s|/usr/local/bin|$SB/usr/local/bin|g" \
        -e "s|/etc/cron.d|$SB/etc/cron.d|g" \
        -e "s|/etc/logrotate.d|$SB/etc/logrotate.d|g" \
        -e "s|/etc/secondbrain|$SB/etc/secondbrain|g" \
        -e "s|/usr/share/zoneinfo|$SB/usr/share/zoneinfo|g" \
        -e "s|/etc/localtime|$SB/etc/localtime|g" \
        -e "s|/etc/timezone|$SB/etc/timezone|g" \
        -e "s|/var/log|$SB/var/log|g" \
        "$1"
  }
  rewrite_paths "$INNER_SRC" > "$MKROOT/inner-sandbox.sh"
  rewrite_paths "$REPO/secondbrain-ctl.sh" > "$SB/usr/local/bin/secondbrain-ctl"
  rewrite_paths "$REPO/secondbrain-cli.sh" > "$SB/usr/local/bin/secondbrain"
  chmod 755 "$SB/usr/local/bin/secondbrain-ctl" "$SB/usr/local/bin/secondbrain"
  INNER_ENV=()
}

run_inner() {
  OUT="$(env -i PATH="$IBIN" HOME="$SB/home/root" TMPDIR="$SB/tmp" \
    MOCK_STATE="$STATE" MOCK_SB="$SB" MOCK_REAL_GIT="$REAL_GIT" \
    MOCK_CT_IP="${MOCK_CT_IP:-10.0.0.150}" \
    ${INNER_ENV[@]+"${INNER_ENV[@]}"} \
    bash "$MKROOT/inner-sandbox.sh" 2>&1)"
  RC=$?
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
assert_file_exists() {
  if [[ -f "$1" ]]; then pass "$2"; else fail "$2 (Datei fehlt: $1)"; fi
}
assert_dir_exists() {
  if [[ -d "$1" ]]; then pass "$2"; else fail "$2 (Verzeichnis fehlt: $1)"; fi
}

# =============================================================================
# Test 1: Erstinstallation (Debian-13-Pfad .local/state/syncthing)
# =============================================================================
begin "Inner: Erstinstallation (Syncthing 1.29-Pfad)"
reset_inner
printf 'SYNC_GUI_USER=admin\nSYNC_GUI_PASS=geheim123\n' > "$SB/root/setup.env"
INNER_ENV=(INNER_UPDATE=0 INNER_CTID=150 INNER_TIMEZONE=Europe/Berlin INNER_VERSION=3.2.0)
run_inner
assert_rc 0 "Setup erfolgreich"
assert_out_has "Zeitzone setzen: Europe/Berlin" "Zeitzone gesetzt"
assert_out_has "Web-UI-Login verifiziert (User: admin)" "GUI-Login verifiziert"
assert_out_has "[9/9] Geraete-Anleitung schreiben" "letzter Schritt erreicht"
assert_out_lacks "FEHLER" "keine Fehlerausgabe"
assert_dir_exists "$SB/home/syncthing/.local/state/syncthing" "Config im State-Pfad (Debian 13)"
assert_file_has "$SB/etc/systemd/system/syncthing@syncthing.service.d/override.conf" "ReadWritePaths=$SB/srv/vaults" "systemd-Override"
assert_file_has "$SB/etc/systemd/system/syncthing@syncthing.service.d/override.conf" "[Service]" "Override-Sektion"
for vault in work private; do
  assert_file_exists "$SB/srv/vaults/$vault/index.md" "$vault/index.md"
  assert_file_exists "$SB/srv/vaults/$vault/log.md" "$vault/log.md"
  assert_file_exists "$SB/srv/vaults/$vault/AGENTS.md" "$vault/AGENTS.md"
  assert_file_exists "$SB/srv/vaults/$vault/CLAUDE.md" "$vault/CLAUDE.md"
  assert_file_exists "$SB/srv/vaults/$vault/pending.md" "$vault/pending.md"
  assert_file_exists "$SB/srv/vaults/$vault/.meta/ingested.txt" "$vault/.meta/ingested.txt"
  assert_file_exists "$SB/srv/vaults/$vault/.stignore" "$vault/.stignore"
  assert_dir_exists "$SB/srv/vaults/$vault/raw" "$vault/raw"
  assert_dir_exists "$SB/srv/vaults/$vault/wiki" "$vault/wiki"
done
if [[ -d "$SB/srv/vaults/work/.git" ]]; then
  commits="$(git -C "$SB/srv/vaults/work" log --oneline 2>/dev/null | wc -l)"
  if [[ "$commits" -eq 1 ]]; then pass "Git-Initial-Commit vorhanden"; else fail "Git-Commits: $commits"; fi
  if [[ "$(git -C "$SB/srv/vaults/work" status --porcelain | wc -l)" -eq 0 ]]; then pass "Arbeitsbaum sauber"; else fail "Arbeitsbaum nicht sauber"; fi
else
  fail "Git-Repo work fehlt"
fi
assert_file_has "$STATE/gui.json" '"address": "0.0.0.0:8384"' "GUI-Adresse 0.0.0.0:8384"
if jq -e '.user == "admin" and (.password | startswith("$2a$10$"))' "$STATE/gui.json" >/dev/null 2>&1; then
  pass "GUI-Passwort als \$2a\$ gespeichert"
else
  fail "GUI-Passwort nicht korrekt normalisiert: $(jq -r '.password' "$STATE/gui.json" 2>/dev/null | cut -c1-12)"
fi
if jq -e '.password == "geheim123"' "$STATE/gui-put.json" >/dev/null 2>&1; then
  pass "GUI-PUT sendet Klartext-Passwort an Syncthing (kein Doppel-Hash)"
else
  fail "GUI-PUT-Payload enthaelt nicht das Klartext-Passwort"
fi
if jq -e '.password | startswith("$2a$10$")' "$STATE/gui.json" >/dev/null 2>&1; then
  pass "gespeicherter Hash ist \$2a\$ (von Syncthing gehasht)"
else
  fail "gespeicherter Hash nicht \$2a\$"
fi
if jq -e 'length == 2' "$STATE/folders.json" >/dev/null 2>&1; then pass "2 Syncthing-Folder angelegt"; else fail "Folder-Anzahl != 2"; fi
assert_file_has "$STATE/folders.json" "\"label\": \"work\"" "Folder work"
assert_file_has "$STATE/folders.json" "\"label\": \"private\"" "Folder private"
assert_file_has "$STATE/folders.json" '"id": "work"' "Folder-ID work deterministisch"
if jq -e '[.[] | select(.versioning.params.cleanInterval | type != "string")] | length == 0' "$STATE/folders.json" >/dev/null 2>&1; then
  pass "Versioning-Params sind Strings"
else
  fail "Versioning-Params nicht als Strings"
fi
assert_file_exists "$SB/etc/cron.d/vault-git" "Cron vault-git"
assert_file_exists "$SB/etc/cron.d/secondbrain-maintain" "Cron secondbrain-maintain"
assert_file_has "$SB/etc/cron.d/vault-git" "runuser -u syncthing" "Git-Cron laeuft als syncthing"
assert_file_has "$SB/etc/cron.d/secondbrain-maintain" "track-pending.sh" "Pending-Cron"
assert_file_has "$SB/etc/cron.d/secondbrain-maintain" "secondbrain-maintain-cron" "Wartungs-Cron"
assert_file_exists "$SB/usr/local/bin/vault-git-commit" "vault-git-commit"
assert_file_exists "$SB/usr/local/bin/track-pending.sh" "track-pending.sh"
assert_file_exists "$SB/usr/local/bin/secondbrain-maintain-cron" "secondbrain-maintain-cron"
assert_dir_exists "$SB/etc/secondbrain" "Verzeichnis /etc/secondbrain (autonomous anlegbar)"
assert_file_has "$SB/root/DEVICE-SETUP.md" "10.0.0.150" "DEVICE-SETUP: IP"
assert_file_has "$SB/root/DEVICE-SETUP.md" "TESTDEVICEID-AAAA-BBBB" "DEVICE-SETUP: Device-ID"
assert_file_has "$SB/root/DEVICE-SETUP.md" "--update 150" "DEVICE-SETUP: Update-Hinweis mit CTID"
assert_file_has "$SB/root/DEVICE-SETUP.md" "(User: \`admin\`)" "DEVICE-SETUP: Web-UI-User"
assert_file_has "$SB/root/DEVICE-SETUP.md" "-> \`work\`" "DEVICE-SETUP: Folder work"
if [[ "$(stat -c '%a' "$SB/root/DEVICE-SETUP.md")" == "600" ]]; then pass "DEVICE-SETUP Rechte 600"; else fail "DEVICE-SETUP Rechte: $(stat -c '%a' "$SB/root/DEVICE-SETUP.md")"; fi
assert_file_has "$STATE/curl-calls.txt" "-X PUT" "GUI-Config per PUT gesetzt"
assert_file_has "$STATE/curl-calls.txt" "-u admin:geheim123 http://127.0.0.1:8384/" "Login-Check gegen GET /"
assert_file_has "$STATE/curl-calls.txt" "/rest/config/folders" "Folder-API genutzt"
assert_file_has "$STATE/systemctl-calls.txt" "enable syncthing@syncthing.service" "Dienst enabled"
assert_file_has "$STATE/systemctl-calls.txt" "restart syncthing@syncthing.service" "Dienst gestartet"
assert_file_has "$STATE/timedatectl-calls.txt" "set-timezone Europe/Berlin" "timedatectl set-timezone"
assert_file_has "$STATE/timezone.txt" "Europe/Berlin" "Zeitzone gespeichert"
assert_file_has "$SB/etc/timezone" "Europe/Berlin" "/etc/timezone mitgeschrieben"
assert_file_has "$STATE/systemctl-calls.txt" "restart cron" "Cron nach Zeitzone neu gestartet"
assert_file_has "$SB/root/DEVICE-SETUP.md" "- Zeitzone:         \`Europe/Berlin\`" "DEVICE-SETUP: Zeitzone"
assert_file_has "$SB/root/DEVICE-SETUP.md" "Installer-Version: \`3.2.0\`" "DEVICE-SETUP: Version"
assert_file_has "$SB/root/DEVICE-SETUP.md" "secondbrain device add" "DEVICE-SETUP: Host-Befehle"
assert_file_has "$STATE/apt-calls.txt" "logrotate" "logrotate installiert"
assert_file_has "$SB/etc/logrotate.d/secondbrain" "$SB/var/log/secondbrain-*.log" "Logrotate konfiguriert"
assert_file_has "$SB/etc/logrotate.d/secondbrain" "rotate 8" "Logrotate Rotation"
assert_file_has "$SB/etc/secondbrain/version" "3.2.0" "Version-Datei geschrieben"
assert_file_exists "$SB/usr/local/bin/secondbrain-ctl" "secondbrain-ctl vorhanden"
if [[ -x "$SB/usr/local/bin/secondbrain-ctl" ]]; then pass "secondbrain-ctl ausfuehrbar"; else fail "secondbrain-ctl nicht ausfuehrbar"; fi
assert_file_has "$SB/usr/local/bin/secondbrain-ctl" "SecondBrain Container-Helfer" "secondbrain-ctl Inhalt"

# =============================================================================
# Test 1b: secondbrain-ctl status/doctor (gesund + Fehlerfall)
# =============================================================================
begin "Inner: secondbrain-ctl status/doctor"
run_ctl() {
  OUT="$(env -i PATH="$IBIN" HOME="$SB/home/root" TMPDIR="$SB/tmp" \
    MOCK_STATE="$STATE" MOCK_SB="$SB" MOCK_REAL_GIT="$REAL_GIT" \
    MOCK_CT_IP="${MOCK_CT_IP:-10.0.0.150}" MOCK_LOGIN_FAIL="${MOCK_LOGIN_FAIL:-0}" MOCK_LOGIN_COOKIELESS="${MOCK_LOGIN_COOKIELESS:-0}" \
    SB_HOST_STORAGE="${SB_HOST_STORAGE:-}" SB_HOST_STORAGE_WARN="${SB_HOST_STORAGE_WARN:-0}" \
    SB_HOST_BACKUP="${SB_HOST_BACKUP:-}" SB_HOST_BACKUP_OK="${SB_HOST_BACKUP_OK:-0}" \
    SB_NEW_PASS="${SB_NEW_PASS:-}" \
    bash "$SB/usr/local/bin/secondbrain-ctl" "$@" 2>&1)"
  RC=$?
}
run_ctl status
assert_rc 0 "status: Exit 0 bei gesunder Installation"
assert_out_has "SecondBrain Status (status)" "status: Kopfzeile"
assert_out_has "Zeitzone:    Europe/Berlin" "status: Zeitzone angezeigt"
assert_out_has "[ OK ] Dienst syncthing@syncthing.service laeuft" "status: Syncthing aktiv"
assert_out_has "[ OK ] Dienst cron laeuft" "status: Cron aktiv"
assert_out_has "[ OK ] Syncthing-API erreichbar (Version 1.29.5)" "status: API erreichbar"
assert_out_has "[ OK ] Device-ID: TESTDEVICEID-AAAA-BBBB" "status: Device-ID"
assert_out_has "[ OK ] Web-UI-Login funktioniert (User: admin)" "status: Login ok"
assert_out_has "[ OK ] Folder 'work' (work): idle, Fehler 0" "status: Folder work idle"
assert_out_has "[ OK ] Folder 'private' (private): idle, Fehler 0" "status: Folder private idle"
assert_out_has "[ OK ] Automation vollstaendig" "status: Automation vollstaendig"
assert_out_has "[ OK ] Container-Speicher:" "status: Speicher"
assert_out_has "[ OK ] Vault work: letzter Commit" "status: Vault work Commit"
assert_out_has "[ OK ] Vault private: letzter Commit" "status: Vault private Commit"
assert_out_has "Ergebnis: alles OK" "status: Ergebnis ok"
assert_out_lacks "[FAIL]" "status: keine FAILs"
assert_out_lacks "offene Quellen in pending.md" "status: doctor-Details nur bei doctor"

run_ctl doctor
assert_rc 0 "doctor: Exit 0 bei gesunder Installation"
assert_out_has "Vault work: Groesse" "doctor: Vault-Groesse"
assert_out_has "uncommittete Aenderungen" "doctor: Git-Aenderungen"
assert_out_has "offene Quellen in pending.md" "doctor: Pending-Anzahl"
assert_out_has "Folder 'work': Pfad $SB/srv/vaults/work" "doctor: Folder-Pfad"
assert_out_lacks "[FAIL]" "doctor: keine FAILs"

echo "syncthing@syncthing.service" > "$STATE/inactive-services.txt"
run_ctl status
assert_rc 1 "status: Exit 1 bei inaktivem Dienst"
assert_out_has "[FAIL] Dienst syncthing@syncthing.service ist NICHT aktiv" "status: Syncthing FAIL"
assert_out_has "Ergebnis: 1 FAIL" "status: FAIL gezaehlt"
rm -f "$STATE/inactive-services.txt"
run_ctl status
assert_rc 0 "status: wieder gruen nach Dienststart"
if compgen -G "$SB/tmp/tmp.*" >/dev/null 2>&1; then
  fail "status: Temp-Dateien in /tmp uebrig geblieben"
else
  pass "status: keine Temp-Dateien in /tmp uebrig"
fi


# =============================================================================
# Test 1c: secondbrain-ctl Komfortbefehle (info, passwd, pending, rescan, device, agent, tls, json)
# =============================================================================
begin "Inner: secondbrain-ctl info/pair/version"
run_ctl info
assert_rc 0 "info: rc=0"
assert_out_has "Version:          3.2.0" "info: Version"
assert_out_has "Web-UI:           http://10.0.0.150:8384" "info: Web-UI"
assert_out_has "Web-UI-User:      admin" "info: User"
assert_out_has "Web-UI-Passwort:  geheim123" "info: Passwort"
assert_out_has "Server-Device-ID: TESTDEVICEID-AAAA-BBBB" "info: Device-ID"
assert_out_has "Folder:           work (Label: work)" "info: Folder work"
run_ctl pair
assert_rc 0 "pair: rc=0"
assert_out_has "Server-Device-ID: TESTDEVICEID-AAAA-BBBB" "pair: Server-ID"
assert_out_has "Sync-Adresse:     tcp://10.0.0.150:22000" "pair: Sync-Adresse"
assert_out_has "secondbrain device add" "pair: Anleitung"
run_ctl version
assert_rc 0 "version: rc=0"
assert_out_has "Installer 3.2.0" "version: Installer-Version"

begin "Inner: secondbrain-ctl pending/rescan"
echo "Notiz" > "$SB/srv/vaults/work/raw/neu.md"
run_ctl pending
assert_rc 0 "pending: rc=0"
assert_out_has "Vault work: 1 offene Quelle(n)" "pending: Quelle gezaehlt"
assert_out_has "neu.md" "pending: Datei gelistet"
rm -f "$SB/srv/vaults/work/raw/neu.md"
run_ctl pending
assert_rc 0 "pending leer: rc=0"
assert_out_has "Vault work: keine offenen Quellen" "pending: wieder leer"
: > "$STATE/curl-calls.txt"
run_ctl rescan
assert_rc 0 "rescan: rc=0"
assert_out_has "Rescan angestossen: work" "rescan: work"
assert_out_has "Rescan angestossen: private" "rescan: private"
assert_file_has "$STATE/curl-calls.txt" "folder=work" "rescan: API work"
assert_file_has "$STATE/curl-calls.txt" "folder=private" "rescan: API private"

begin "Inner: secondbrain-ctl device list/add/approve/remove"
PENDING_ID="AAAAAAA-BBBBBBB-CCCCCCC-DDDDDDD-EEEEEEE-FFFFFFF-GGGGGGG-HHHHHHH"
ADD_ID="2222222-3333333-4444444-5555555-6666666-7777777-2222222-3333333"
printf '%s\n' '[{"deviceID":"TESTDEVICEID-AAAA-BBBB","name":"secondbrain","addresses":["dynamic"]}]' > "$STATE/devices.json"
printf '{"%s":{"name":"Handy","address":"192.168.1.50:22000"}}\n' "$PENDING_ID" > "$STATE/pending.json"
run_ctl device list
assert_rc 0 "device list: rc=0"
assert_out_has "Server-Device: TESTDEVICEID-AAAA-BBBB" "device list: Server-ID"
assert_out_has "(keine weiteren Geraete)" "device list: keine Geraete"
assert_out_has "$PENDING_ID" "device list: Pending-ID"
assert_out_has "secondbrain device approve $PENDING_ID" "device list: Approve-Hinweis"

run_ctl device add "$ADD_ID" --name Laptop --vault work
assert_rc 0 "device add: rc=0"
assert_out_has "Geraet hinzugefuegt: Laptop ($ADD_ID)" "device add: Ausgabe"
assert_out_has "Geteilte Ordner: work" "device add: Ordner"
if jq -e --arg id "$ADD_ID" 'map(select(.deviceID == $id)) | length == 1' "$STATE/devices.json" >/dev/null 2>&1; then
  pass "device add: Geraet gespeichert"
else
  fail "device add: Geraet fehlt in devices.json"
fi
if jq -e --arg id "$ADD_ID" 'map(select(.id == "work"))[0].devices | map(.deviceID) | index($id) != null' "$STATE/folders.json" >/dev/null 2>&1; then
  pass "device add: work geteilt"
else
  fail "device add: work nicht geteilt"
fi
if jq -e --arg id "$ADD_ID" 'map(select(.id == "private"))[0].devices // [] | map(.deviceID) | index($id) == null' "$STATE/folders.json" >/dev/null 2>&1; then
  pass "device add: private NICHT geteilt"
else
  fail "device add: private faelschlich geteilt"
fi

run_ctl device list
assert_rc 0 "device list nach add: rc=0"
assert_out_has "$ADD_ID" "device list: neues Geraet"
assert_out_has "Name: Laptop" "device list: Name"
assert_out_has "Ordner: work" "device list: Ordner"

run_ctl device approve "$PENDING_ID" --name Handy --vault private
assert_rc 0 "device approve: rc=0"
if jq -e --arg id "$PENDING_ID" 'map(select(.deviceID == $id))[0].addresses == ["192.168.1.50:22000"]' "$STATE/devices.json" >/dev/null 2>&1; then
  pass "device approve: Pending-Adresse uebernommen"
else
  fail "device approve: Adresse nicht uebernommen"
fi
if jq -e --arg id "$PENDING_ID" 'map(select(.id == "work"))[0].devices | map(.deviceID) | index($id) == null' "$STATE/folders.json" >/dev/null 2>&1; then
  pass "device approve: work NICHT geteilt"
else
  fail "device approve: work faelschlich geteilt"
fi
run_ctl device list
assert_rc 0 "device list nach approve: rc=0"
assert_out_has "Name: Handy" "device list: Handy"

run_ctl device remove "$PENDING_ID"
assert_rc 0 "device remove: rc=0"
if jq -e --arg id "$PENDING_ID" 'map(select(.deviceID == $id)) | length == 0' "$STATE/devices.json" >/dev/null 2>&1; then
  pass "device remove: aus Geraeteliste entfernt"
else
  fail "device remove: noch in devices.json"
fi
if jq -e --arg id "$PENDING_ID" 'map(select(.id == "private"))[0].devices | map(.deviceID) | index($id) == null' "$STATE/folders.json" >/dev/null 2>&1; then
  pass "device remove: aus private entfernt"
else
  fail "device remove: noch in private"
fi
run_ctl device remove "$PENDING_ID"
assert_rc 1 "device remove unbekannt: rc=1"

run_ctl device add "$ADD_ID" --name X --vault foo
assert_rc_nonzero "device add ungueltiger Vault -> Fehler"
assert_out_has "Ungueltiger Vault" "device add: Vault-Meldung"
run_ctl device add "$ADD_ID" --name X
assert_rc_nonzero "device add ohne Vault -> Fehler"
assert_out_has "Bitte --vault" "device add: Vault-Pflicht"
run_ctl device add "kein-gueltiger-id" --name X --vault work
assert_rc_nonzero "device add ungueltige ID -> Fehler"
assert_out_has "Ungueltige Device-ID" "device add: ID-Meldung"

begin "Inner: secondbrain-ctl agent"
run_ctl agent status
assert_rc 0 "agent status: rc=0"
assert_out_has "Autonome Wartung: aus" "agent: aus"
run_ctl agent enable
assert_rc 0 "agent enable: rc=0"
assert_out_has "aktiviert" "agent: enable Ausgabe"
assert_out_has "kein Agent (opencode/claude/codex)" "agent: Warnung ohne Agent"
assert_file_exists "$SB/etc/secondbrain/autonomous" "agent: autonomous angelegt"
run_ctl agent status
assert_rc 0 "agent status aktiv: rc=0"
assert_out_has "Autonome Wartung: aktiv" "agent: aktiv"
assert_out_has "kein Agent" "agent: Warnung im Status"
run_ctl status
assert_rc 0 "status mit autonomous: rc=0"
assert_out_lacks "[FAIL]" "status: kein FAIL trotz fehlendem Agent"
run_ctl agent disable
assert_rc 0 "agent disable: rc=0"
assert_out_has "deaktiviert" "agent: disable Ausgabe"
assert_no_file "$SB/etc/secondbrain/autonomous" "agent: autonomous entfernt"

begin "Inner: secondbrain-ctl tls"
run_ctl tls status
assert_rc 0 "tls status: rc=0"
assert_out_has "Web-UI-TLS: aus" "tls: initial aus"
run_ctl tls on
assert_rc 0 "tls on: rc=0"
assert_out_has "Web-UI-TLS aktiviert" "tls: on Ausgabe"
assert_out_has "https://10.0.0.150:8384" "tls: https URL"
if jq -e '.useTLS == true' "$STATE/gui.json" >/dev/null 2>&1; then pass "tls: gui.json useTLS=true"; else fail "tls: gui.json nicht umgestellt"; fi
assert_file_has "$SB/home/syncthing/.local/state/syncthing/config.xml" 'tls="true"' "tls: config.xml"
run_ctl status
assert_rc 0 "status mit TLS: rc=0"
assert_out_has "Web-UI:      https://10.0.0.150:8384" "status: https URL"
assert_out_lacks "[FAIL]" "status mit TLS: kein FAIL"
run_ctl tls off
assert_rc 0 "tls off: rc=0"
assert_out_has "Web-UI-TLS deaktiviert" "tls: off Ausgabe"
if jq -e '.useTLS == false' "$STATE/gui.json" >/dev/null 2>&1; then pass "tls: gui.json useTLS=false"; else fail "tls: gui.json nicht zurueckgestellt"; fi
assert_file_has "$SB/home/syncthing/.local/state/syncthing/config.xml" 'tls="false"' "tls: config.xml zurueck"
run_ctl status
assert_rc 0 "status nach TLS off: rc=0"
assert_out_has "Web-UI:      http://10.0.0.150:8384" "status: wieder http"

begin "Inner: secondbrain-ctl JSON, Host-Hinweise, Login-Hinweis"
run_ctl status --json
assert_rc 0 "json status: rc=0"
if printf '%s' "$OUT" | jq -e '.ok == true and .version == "3.2.0" and .timezone == "Europe/Berlin" and (.checks | length) > 5' >/dev/null 2>&1; then
  pass "json status: Felder ok"
else
  fail "json status: unerwartetes JSON: $(printf '%s' "$OUT" | head -c 200)"
fi
run_ctl doctor --json
assert_rc 0 "json doctor: rc=0"
if printf '%s' "$OUT" | jq -e '[.checks[] | select(.status == "info")] | length > 0' >/dev/null 2>&1; then
  pass "json doctor: info-Checks enthalten"
else
  fail "json doctor: keine info-Checks"
fi

SB_HOST_STORAGE="Host-Speicher (local-lvm, lvmthin): 98.00% belegt, 3 GiB frei - Thin-Pool fast voll"
SB_HOST_STORAGE_WARN=1
run_ctl status
SB_HOST_STORAGE=""
SB_HOST_STORAGE_WARN=0
assert_rc 0 "Host-Speicher-Warnung: rc=0"
assert_out_has "[WARN] Host-Speicher (local-lvm, lvmthin): 98.00% belegt" "Host-Speicher: WARN"

SB_HOST_BACKUP="Kein Proxmox-Backup-Job fuer Container 150 gefunden (Tipp: secondbrain backup 150)"
SB_HOST_BACKUP_OK=0
run_ctl doctor
SB_HOST_BACKUP=""
SB_HOST_BACKUP_OK=0
assert_rc 0 "Backup-Hinweis: rc=0"
assert_out_has "[WARN] Kein Proxmox-Backup-Job" "Backup: WARN"
assert_out_has "secondbrain backup 150" "Backup: Tipp"

MOCK_LOGIN_FAIL=1 run_ctl doctor
MOCK_LOGIN_FAIL=0
assert_rc 1 "Login-Fehler: rc=1"
assert_out_has "[FAIL] Web-UI-Login fehlgeschlagen" "Login-Fehler: FAIL"
assert_out_has "secondbrain passwd" "Login-Fehler: Hinweis auf passwd"

MOCK_LOGIN_COOKIELESS=1 run_ctl doctor
MOCK_LOGIN_COOKIELESS=0
assert_rc 1 "Login ohne Session-Cookie (1.29-Fall): rc=1"
assert_out_has "Web-UI-Login fehlgeschlagen (HTTP 200-ohne-session)" "Login ohne Cookie erkannt"

echo "syncthing@syncthing.service" > "$STATE/inactive-services.txt"
run_ctl status --json
rm -f "$STATE/inactive-services.txt"
assert_rc 1 "json FAIL: rc=1"
if printf '%s' "$OUT" | jq -e '.ok == false and .fails >= 1' >/dev/null 2>&1; then
  pass "json FAIL: ok=false"
else
  fail "json FAIL: falsches JSON"
fi

begin "Inner: secondbrain-ctl passwd"
run_ctl passwd --password newpass123
assert_rc 0 "passwd: rc=0"
assert_out_has "Web-UI-Passwort gesetzt" "passwd: OK"
assert_file_has "$SB/root/setup.env" "SYNC_GUI_PASS=newpass123" "passwd: setup.env aktualisiert"
expected_hash="\$2a\$10\$$(printf '%s' 'newpass123' | base64 -w0)"
if jq -e --arg pw "$expected_hash" '.user == "admin" and .password == $pw' "$STATE/gui.json" >/dev/null 2>&1; then
  pass "passwd: neues Passwort in Syncthing-Config"
else
  fail "passwd: gui.json nicht aktualisiert"
fi
run_ctl status
assert_rc 0 "status nach passwd: rc=0"
run_ctl passwd
assert_rc 0 "passwd generiert: rc=0"
assert_out_has "Neues Passwort (generiert):" "passwd: generiertes Passwort ausgegeben"
run_ctl status
assert_rc 0 "status nach generiertem Passwort: rc=0"
run_ctl passwd --password geheim123
assert_rc 0 "passwd zuruecksetzen: rc=0"
assert_file_has "$SB/root/setup.env" "SYNC_GUI_PASS=geheim123" "passwd: zurueckgesetzt"

# =============================================================================
# Test 2: track-pending.sh arbeitet korrekt
# =============================================================================
begin "Inner: track-pending.sh (Inbox + ingested.txt)"
echo "Artikel" > "$SB/srv/vaults/work/raw/artikel.md"
TMPDIR="$SB/tmp" bash "$SB/usr/local/bin/track-pending.sh"
assert_file_has "$SB/srv/vaults/work/pending.md" "- [ ] artikel.md" "neue Quelle gelistet"
assert_file_has "$SB/srv/vaults/work/pending.md" "entdeckt:" "Entdeckungsdatum"
echo "artikel.md" >> "$SB/srv/vaults/work/.meta/ingested.txt"
TMPDIR="$SB/tmp" bash "$SB/usr/local/bin/track-pending.sh"
assert_file_has "$SB/srv/vaults/work/pending.md" "Alle Quellen verarbeitet" "verarbeitete Quelle verschwunden"
if grep -qF "artikel.md" "$SB/srv/vaults/work/pending.md"; then fail "artikel.md noch in pending.md"; else pass "artikel.md nicht mehr in pending.md"; fi

# =============================================================================
# Test 3: Update-Modus (idempotent, erhaelt Vaults + GUI + Folder-IDs)
# =============================================================================
begin "Inner: Update-Modus idempotent"
# Bestehende Daten simulieren
printf '# Mein Index\n\nEigener Inhalt.\n' > "$SB/srv/vaults/work/index.md"
mkdir -p "$SB/srv/vaults/work/wiki"
printf '# Notiz\n' > "$SB/srv/vaults/work/wiki/notiz.md"
rm -f "$SB/srv/vaults/private/CLAUDE.md"
jq '.user = "bestehend" | .password = "$2a$10$UNVERAENDERT"' "$STATE/gui.json" > "$STATE/gui.json.tmp" && mv "$STATE/gui.json.tmp" "$STATE/gui.json"
: > "$STATE/curl-calls.txt"
: > "$STATE/useradd-calls.txt"
: > "$STATE/timedatectl-calls.txt"
INNER_ENV=(INNER_UPDATE=1 INNER_CTID=150 INNER_TIMEZONE=Europe/Berlin)
run_inner
assert_rc 0 "Update erfolgreich"
assert_out_has "Zeitzone setzen: Europe/Berlin" "Update setzt Zeitzone erneut"
assert_file_has "$STATE/timedatectl-calls.txt" "set-timezone Europe/Berlin" "timedatectl im Update"
assert_out_has "bestehende Anmeldung bleibt unveraendert" "GUI-Auth uebersprungen"
assert_out_lacks "Web-UI-Login verifiziert" "keine erneute Login-Pruefung"
assert_file_has "$SB/srv/vaults/work/index.md" "Eigener Inhalt." "index.md erhalten"
assert_file_has "$SB/srv/vaults/work/wiki/notiz.md" "# Notiz" "eigene Wiki-Seite erhalten"
assert_file_exists "$SB/srv/vaults/private/CLAUDE.md" "fehlende Schema-Datei ergaenzt"
assert_file_has "$SB/srv/vaults/work/pending.md" "Alle Quellen verarbeitet" "pending.md nicht ueberschrieben"
assert_file_has "$SB/srv/vaults/work/.meta/ingested.txt" "artikel.md" "ingested.txt erhalten"
if jq -e 'length == 2' "$STATE/folders.json" >/dev/null 2>&1; then pass "weiterhin genau 2 Folder (keine Duplikate)"; else fail "Folder-Anzahl nach Update != 2"; fi
if jq -e '.user == "bestehend" and .password == "$2a$10$UNVERAENDERT"' "$STATE/gui.json" >/dev/null 2>&1; then
  pass "bestehende GUI-Zugangsdaten unveraendert"
else
  fail "GUI-Zugangsdaten wurden im Update ueberschrieben"
fi
if grep -qF "PUT" "$STATE/curl-calls.txt"; then fail "Update hat GUI-Config per PUT geschrieben"; else pass "kein GUI-PUT im Update"; fi
if [[ -f "$STATE/useradd-calls.txt" ]]; then
  if [[ -s "$STATE/useradd-calls.txt" ]]; then fail "useradd erneut aufgerufen"; else pass "kein erneutes useradd"; fi
fi
commits_after="$(git -C "$SB/srv/vaults/work" log --oneline 2>/dev/null | wc -l)"
if [[ "$commits_after" -eq 1 ]]; then pass "Update erzeugt keinen ungewollten Commit"; else fail "Commit-Anzahl nach Update: $commits_after"; fi
assert_file_has "$SB/root/DEVICE-SETUP.md" "-> \`work\`" "DEVICE-SETUP weiterhin mit Folder-IDs"
assert_file_has "$SB/root/DEVICE-SETUP.md" "--update 150" "DEVICE-SETUP Update-Hinweis erhalten"

# =============================================================================
# Test 4: Alte Debian-12-Pfadvariante (.config/syncthing)
# =============================================================================
begin "Inner: Erstinstallation mit altem Config-Pfad (Debian 12)"
reset_inner
printf 'SYNC_GUI_USER=admin\nSYNC_GUI_PASS=geheim123\n' > "$SB/root/setup.env"
INNER_ENV=(INNER_UPDATE=0 INNER_CTID=151 MOCK_SYNC_OLD_PATH=1)
run_inner
assert_rc 0 "Setup erfolgreich"
assert_dir_exists "$SB/home/syncthing/.config/syncthing" "Config im .config-Pfad (Debian 12)"
assert_out_has "Web-UI-Login verifiziert" "Login verifiziert (alter Pfad)"

# =============================================================================
# Test 5: Login-Fehlschlag ist Warnung, Setup laeuft weiter
# =============================================================================
begin "Inner: Login-Test schlaegt fehl (Warnung, kein Abbruch)"
reset_inner
printf 'SYNC_GUI_USER=admin\nSYNC_GUI_PASS=geheim123\n' > "$SB/root/setup.env"
INNER_ENV=(INNER_UPDATE=0 INNER_CTID=152 MOCK_LOGIN_FAIL=1)
run_inner
assert_rc 0 "Setup trotz Login-Warnung erfolgreich"
assert_out_has "WARNUNG: Web-UI-Login-Test fehlgeschlagen" "Warnung ausgegeben"
assert_file_has "$STATE/systemctl-calls.txt" "restart syncthing@syncthing.service" "Neustart versucht"

# =============================================================================
# Test 6: Syncthing-API nicht erreichbar -> harter Abbruch mit Diagnose
# =============================================================================
begin "Inner: API nicht erreichbar -> Abbruch"
reset_inner
printf 'SYNC_GUI_USER=admin\nSYNC_GUI_PASS=geheim123\n' > "$SB/root/setup.env"
INNER_ENV=(INNER_UPDATE=0 INNER_CTID=153 MOCK_API_DOWN=1)
run_inner
assert_rc_nonzero "Abbruch bei API-Fehler"
assert_out_has "Syncthing-API ist unter 127.0.0.1:8384 nicht erreichbar" "klare Fehlermeldung"
assert_file_exists "$STATE/journalctl-calls.txt" "journalctl genutzt"

# =============================================================================
# Test 7: GUI-PUT schlaegt fehl -> Abbruch
# =============================================================================
begin "Inner: GUI-PUT schlaegt fehl -> Abbruch"
reset_inner
printf 'SYNC_GUI_USER=admin\nSYNC_GUI_PASS=geheim123\n' > "$SB/root/setup.env"
INNER_ENV=(INNER_UPDATE=0 INNER_CTID=154 MOCK_GUI_PUT_FAIL=1)
run_inner
assert_rc_nonzero "Abbruch bei GUI-PUT-Fehler"
assert_out_has "GUI-Konfiguration konnte nicht gespeichert werden (HTTP 500)" "GUI-PUT-Fehlermeldung"
assert_file_exists "$SB/root/setup.env" "setup.env unberuehrt"

# =============================================================================
# Test 7b: GUI-PUT bricht ohne Antwort ab (Listener-Neustart) -> Retry/Verifikation
# =============================================================================
begin "Inner: GUI-PUT mit leerer Antwort (Listener-Neustart)"
reset_inner
printf 'SYNC_GUI_USER=admin\nSYNC_GUI_PASS=geheim123\n' > "$SB/root/setup.env"
INNER_ENV=(INNER_UPDATE=0 INNER_CTID=156 MOCK_GUI_PUT_EMPTY=1)
run_inner
assert_rc 0 "Setup trotz leerer PUT-Antwort erfolgreich"
assert_out_has "Web-UI-Login verifiziert" "Login nach Retry verifiziert"
assert_file_has "$STATE/gui-put.json" '"address": "0.0.0.0:8384"' "GUI-Konfiguration kam an"

# =============================================================================
# Test 8: Folder-API lehnt ab -> Abbruch
# =============================================================================
begin "Inner: Folder-API lehnt ab -> Abbruch"
reset_inner
printf 'SYNC_GUI_USER=admin\nSYNC_GUI_PASS=geheim123\n' > "$SB/root/setup.env"
INNER_ENV=(INNER_UPDATE=0 INNER_CTID=155 MOCK_FOLDER_REJECT=1)
run_inner
assert_rc_nonzero "Abbruch bei Folder-Fehler"
assert_out_has "Folder 'work' konnte nicht angelegt werden" "Folder-Fehlermeldung"

echo
echo "============================================================"
echo "  Inner-Ergebnis: $PASS bestanden, $FAIL fehlgeschlagen"
echo "============================================================"
if [[ "$FAIL" -gt 0 ]]; then
  echo
  echo "Fehlgeschlagen:"
  printf '%s' "$FAILED_MSGS"
  echo
  echo "Letzte Ausgabe ($CASE):"
  printf '%s\n' "$OUT" | tail -n 30
  if [[ "${HARNESS_KEEP:-0}" != "1" ]]; then
    rm -rf "$MKROOT"
  fi
  exit 1
fi
exit 0
