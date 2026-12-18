#!/usr/bin/env bash
# =====================================================================
#  SecondBrain - Einrichtung im LXC-Container
#  Wird vom Installer nach /root/inner-setup.sh gepusht und dort
#  ausgefuehrt. Exportierte Eingaben (nur Erstinstallation):
#    /root/setup.env  -> SYNC_GUI_USER, SYNC_GUI_PASS
#  Umgebungsvariable:
#    INNER_UPDATE=1   -> Update-Modus: bestehende Vaults, Ordner und
#                        Zugangsdaten bleiben erhalten; nur fehlende
#                        Dateien/Skripte/Rechte werden ergaenzt.
# =====================================================================
# shellcheck disable=SC1091,SC2016
set -Eeuo pipefail

CT_SYNC_USER="syncthing"
CT_SYNC_HOME="/home/syncthing"
VAULT_BASE="/srv/vaults"
GUI_PORT="8384"
INNER_UPDATE="${INNER_UPDATE:-0}"
INNER_CTID="${INNER_CTID:-<CTID>}"
INNER_TIMEZONE="${INNER_TIMEZONE:-}"

PHASE="Start"
on_err() {
  local rc="$1" line="$2" cmd="$3"
  trap - ERR
  echo ">>> FEHLER (Exit $rc) in Zeile $line: $cmd" >&2
  exit "$rc"
}
trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR

log() { printf '>>> %s\n' "$*"; }
die() { printf '>>> FEHLER: %s\n' "$*" >&2; exit 1; }

# --- Zugangsdaten aus dem Installer laden (fehlt bei sehr alten Installationen) ---
# Wichtig: unterscheiden, ob das Passwort ausdruecklich per Umgebung kam
# (z. B. Neuinstallation) oder nur aus setup.env stammt. Im Update-Modus
# darf die bestehende Web-UI-Anmeldung nicht ueberschrieben werden.
SYNC_GUI_PASS_ENV="${SYNC_GUI_PASS:-}"
if [ -f /root/setup.env ]; then
  # shellcheck disable=SC1091
  . /root/setup.env
fi
SYNC_GUI_USER="${SYNC_GUI_USER:-syncthing}"
SYNC_GUI_PASS="${SYNC_GUI_PASS:-}"

run_as_sync() {
  runuser -u "$CT_SYNC_USER" -- env HOME="$CT_SYNC_HOME" "$@"
}

# =====================================================================
# [1/9] Pakete
# =====================================================================
PHASE="Pakete"
log "[1/9] Pakete aktualisieren und installieren"
apt_ok=0
for i in $(seq 1 10); do
  if apt-get update -y >/dev/null 2>&1; then
    apt_ok=1
    break
  fi
  log "apt-get update fehlgeschlagen (Versuch $i/10), warte 5s ..."
  sleep 5
done
[ "$apt_ok" = "1" ] || die "apt-get update ist nach 10 Versuchen fehlgeschlagen (Netzwerk/DNS pruefen)."

if ! apt-get install -y --no-install-recommends \
    curl git jq syncthing cron ca-certificates >/tmp/apt-install.log 2>&1; then
  tail -n 30 /tmp/apt-install.log || true
  die "Paketinstallation fehlgeschlagen (apt-get install)."
fi
rm -f /tmp/apt-install.log
command -v syncthing >/dev/null 2>&1 || die "syncthing wurde nicht installiert."
command -v jq >/dev/null 2>&1 || die "jq wurde nicht installiert."

# =====================================================================
# [1b/9] Zeitzone setzen (vom Host uebernommen)
# =====================================================================
PHASE="Zeitzone"
if [ -n "$INNER_TIMEZONE" ]; then
  if [ -e "/usr/share/zoneinfo/$INNER_TIMEZONE" ]; then
    log "Zeitzone setzen: $INNER_TIMEZONE"
    tz_ok=0
    if command -v timedatectl >/dev/null 2>&1 && timedatectl set-timezone "$INNER_TIMEZONE" >/dev/null 2>&1; then
      tz_ok=1
    fi
    if [ "$tz_ok" != "1" ]; then
      ln -sf "/usr/share/zoneinfo/$INNER_TIMEZONE" /etc/localtime
    fi
    # /etc/timezone (Debian-Konvention) immer mitfuehren
    printf '%s\n' "$INNER_TIMEZONE" > /etc/timezone
    systemctl restart cron >/dev/null 2>&1 || true
  else
    log "WARNUNG: Zeitzone '$INNER_TIMEZONE' nicht gefunden - Zeitzone bleibt unveraendert."
  fi
fi

# =====================================================================
# [2/9] Syncthing-Systembenutzer
# =====================================================================
PHASE="Syncthing-Benutzer"
log "[2/9] Syncthing-Benutzer anlegen"
if ! getent group "$CT_SYNC_USER" >/dev/null; then
  groupadd -r "$CT_SYNC_USER"
fi
if ! id -u "$CT_SYNC_USER" >/dev/null 2>&1; then
  useradd -r -g "$CT_SYNC_USER" -d "$CT_SYNC_HOME" -m -s /usr/sbin/nologin "$CT_SYNC_USER"
fi
mkdir -p "$CT_SYNC_HOME"
chown "$CT_SYNC_USER":"$CT_SYNC_USER" "$CT_SYNC_HOME"
chmod 700 "$CT_SYNC_HOME"

# =====================================================================
# [3/9] Vault-Verzeichnisse
# =====================================================================
PHASE="Vault-Verzeichnisse"
log "[3/9] Vault-Verzeichnisse anlegen (work / private)"
mkdir -p "$VAULT_BASE/work/raw" "$VAULT_BASE/work/wiki"
mkdir -p "$VAULT_BASE/private/raw" "$VAULT_BASE/private/wiki"
chown -R "$CT_SYNC_USER":"$CT_SYNC_USER" "$VAULT_BASE"

# =====================================================================
# [4/9] Syncthing-Konfiguration und systemd-Dienst
# =====================================================================
PHASE="Syncthing-Konfiguration"
log "[4/9] Syncthing-Konfiguration und Dienst"

mkdir -p /etc/systemd/system/syncthing@syncthing.service.d
cat > /etc/systemd/system/syncthing@syncthing.service.d/override.conf <<'EOF'
[Service]
ReadWritePaths=/srv/vaults
EOF
systemctl daemon-reload

# Aktiven Konfigurationspfad ermitteln (Debian 12: ~/.config/syncthing,
# Debian 13 / Syncthing >=1.27: ~/.local/state/syncthing).
SYNC_BIN="$(command -v syncthing || true)"
[ -n "$SYNC_BIN" ] || die "syncthing-Binary nicht gefunden."
CONFIG_XML="$(run_as_sync "$SYNC_BIN" serve --paths 2>/dev/null \
  | awk '/^Configuration file:/{getline; gsub(/^[ \t]+/, ""); print; exit}' || true)"
[ -n "$CONFIG_XML" ] || die "Konfigurationspfad konnte nicht ermittelt werden (syncthing serve --paths)."

if [ ! -f "$CONFIG_XML" ]; then
  log "Erzeuge Syncthing-Konfiguration unter $(dirname "$CONFIG_XML") ..."
  if ! run_as_sync "$SYNC_BIN" generate --no-default-folder >/tmp/syncthing-generate.log 2>&1; then
    cat /tmp/syncthing-generate.log || true
    die "syncthing generate ist fehlgeschlagen."
  fi
  rm -f /tmp/syncthing-generate.log
fi
[ -f "$CONFIG_XML" ] || die "Syncthing config.xml fehlt: $CONFIG_XML"
log "Konfiguration: $CONFIG_XML"

systemctl enable syncthing@syncthing.service >/dev/null 2>&1 || true
if ! systemctl restart syncthing@syncthing.service; then
  systemctl status syncthing@syncthing.service --no-pager -l || true
  journalctl -u syncthing@syncthing.service -n 40 --no-pager || true
  die "Syncthing-Dienst konnte nicht gestartet werden."
fi

API_KEY="$(sed -n 's:.*<apikey>\([^<]*\)</apikey>.*:\1:p' "$CONFIG_XML" | head -n1 || true)"
if [ -z "$API_KEY" ]; then
  API_KEY="$(grep -oP '(?<=<apikey>)[^<]+' "$CONFIG_XML" 2>/dev/null | head -n1 || true)"
fi
[ -n "$API_KEY" ] || die "API-Key konnte nicht aus $CONFIG_XML gelesen werden."

wait_syncthing_api() {
  local tries="$1" i
  for i in $(seq 1 "$tries"); do
    if curl -fsS --max-time 2 -H "X-API-Key: $API_KEY" \
        "http://127.0.0.1:${GUI_PORT}/rest/system/version" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

log "Warte auf Syncthing-API ..."
if ! wait_syncthing_api 45; then
  systemctl status syncthing@syncthing.service --no-pager -l || true
  journalctl -u syncthing@syncthing.service -n 40 --no-pager || true
  die "Syncthing-API ist unter 127.0.0.1:${GUI_PORT} nicht erreichbar."
fi

DEVICE_ID="$(curl -fsS -H "X-API-Key: $API_KEY" \
  "http://127.0.0.1:${GUI_PORT}/rest/system/status" | jq -r '.myID // empty' || true)"
if [ -z "$DEVICE_ID" ]; then
  DEVICE_ID="$(sed -n 's:.*<device id="\([^"]*\)".*:\1:p' "$CONFIG_XML" | head -n1 || true)"
fi
[ -n "$DEVICE_ID" ] || die "Device-ID konnte nicht ermittelt werden."

# =====================================================================
# [5/9] Web-UI-Zugang (nur Erstinstallation oder wenn Passwort mitgegeben)
# =====================================================================
PHASE="Web-UI-Zugang"
if [ "$INNER_UPDATE" = "1" ] && [ -z "$SYNC_GUI_PASS_ENV" ]; then
  log "[5/9] Web-UI-Zugang: Update-Modus - bestehende Anmeldung bleibt unveraendert."
else
  log "[5/9] Web-UI-Zugang einrichten (User: $SYNC_GUI_USER)"
  [ -n "$SYNC_GUI_PASS" ] || die "SYNC_GUI_PASS fehlt (setup.env)."

  # Wichtig: Die Syncthing-Config-API erwartet das Passwort im Klartext und
  # hasht es beim Speichern selbst (Syncthing 1.19 hasht auch einen bereits
  # uebergebenen Bcrypt-Hash erneut -> Login unmoeglich). Daher hier Klartext
  # senden; die temporaere Datei ist nur fuer root lesbar (600) und wird
  # sofort geloescht.
  #
  # Der Wechsel der GUI-Adresse (127.0.0.1 -> 0.0.0.0) startet den GUI-Listener
  # neu; dabei kann die PUT-Verbindung ohne Antwort abbrechen ("Empty reply").
  # Deshalb nach dem PUT die Konfiguration zurueckslesen und ggf. wiederholen.
  GUI_LAST_HTTP=""
  apply_gui_config() {
    local attempt tmp code
    for attempt in 1 2 3; do
      tmp="$(mktemp)"
      chmod 600 "$tmp"
      if ! curl -fsS -H "X-API-Key: $API_KEY" \
          "http://127.0.0.1:${GUI_PORT}/rest/config/gui" \
        | jq --arg user "$SYNC_GUI_USER" --arg pass "$SYNC_GUI_PASS" --arg key "$API_KEY" \
            '. + {enabled:true, address:"0.0.0.0:8384", user:$user, password:$pass, useTLS:false, sendBasicAuthPrompt:false, insecureAdminAccess:false, apiKey:$key}' \
          > "$tmp"; then
        rm -f "$tmp"
        log "GUI-Konfiguration konnte nicht gelesen werden (REST /rest/config/gui)."
        return 1
      fi
      code="$(curl -sS -o /tmp/gui-put.response -w '%{http_code}' \
        -H "X-API-Key: $API_KEY" -H 'Content-Type: application/json' \
        -X PUT --data-binary @"$tmp" \
        "http://127.0.0.1:${GUI_PORT}/rest/config/gui" 2>/dev/null || true)"
      rm -f "$tmp" /tmp/gui-put.response
      GUI_LAST_HTTP="${code:-000}"
      wait_syncthing_api 15 || true
      if curl -fsS -H "X-API-Key: $API_KEY" \
          "http://127.0.0.1:${GUI_PORT}/rest/config/gui" 2>/dev/null \
        | jq -e --arg user "$SYNC_GUI_USER" --arg key "$API_KEY" \
            '.user == $user and .address == "0.0.0.0:8384" and .apiKey == $key and ((.password // "") | length > 0)' \
          >/dev/null 2>&1; then
        return 0
      fi
      log "GUI-Konfiguration noch nicht aktiv (Versuch $attempt/3, HTTP ${GUI_LAST_HTTP}) - wiederhole ..."
      sleep 2
    done
    return 1
  }

  if ! apply_gui_config; then
    die "GUI-Konfiguration konnte nicht gespeichert werden (HTTP ${GUI_LAST_HTTP:-keine Antwort})."
  fi

  # Login sofort verifizieren, damit falsche Zugangsdaten nicht erst vom
  # Nutzer bemerkt werden. Geprueft wird GET / (GUI) mit HTTP-Basic-Auth:
  # /rest/* ist CSRF-geschuetzt und liefert ohne CSRF-Token auch bei
  # korrekten Zugangsdaten 403, daher ist GET / der passende Auth-Test.
  gui_login_code() {
    curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
      -u "$SYNC_GUI_USER:$SYNC_GUI_PASS" \
      "http://127.0.0.1:${GUI_PORT}/" 2>/dev/null || true
  }
  gui_login_ok() {
    case "$1" in
      200|302|303) return 0 ;;
      *) return 1 ;;
    esac
  }
  GUI_TEST=""
  for _ in 1 2 3 4 5 6 7 8; do
    GUI_TEST="$(gui_login_code)"
    if gui_login_ok "$GUI_TEST"; then
      break
    fi
    sleep 2
  done
  if ! gui_login_ok "$GUI_TEST"; then
    log "Login-Test fehlgeschlagen (HTTP ${GUI_TEST:-keine Antwort}) - Neustart und zweiter Versuch ..."
    systemctl restart syncthing@syncthing.service || true
    wait_syncthing_api 20 || true
    sleep 2
    GUI_TEST="$(gui_login_code)"
  fi
  if gui_login_ok "$GUI_TEST"; then
    log "Web-UI-Login verifiziert (User: $SYNC_GUI_USER)."
  else
    log "WARNUNG: Web-UI-Login-Test fehlgeschlagen (HTTP ${GUI_TEST:-keine Antwort})."
    log "Manuell pruefen: $CONFIG_XML (gui/user + gui/password) oder Web-UI-Einstellungen."
  fi
fi

# =====================================================================
# [6/9] Syncthing-Folder work + private
# =====================================================================
PHASE="Syncthing-Folder"
log "[6/9] Syncthing-Folder work + private einrichten"
: > /root/folder-ids.txt
chmod 600 /root/folder-ids.txt

api_get() {
  curl -fsS -H "X-API-Key: $API_KEY" "http://127.0.0.1:${GUI_PORT}$1"
}

add_or_get_folder() {
  local label="$1" path="$2" existing fid tmp code body
  existing="$(api_get /rest/config/folders \
    | jq -r --arg p "$path" '.[] | select(.path == $p) | .id' | head -n1 || true)"

  if [ -n "$existing" ]; then
    fid="$existing"
    log "Folder '$label' existiert bereits (ID: $fid) - bleibt unveraendert."
  else
    fid="$label"
    if api_get /rest/config/folders \
        | jq -e --arg id "$fid" '.[] | select(.id == $id)' >/dev/null 2>&1; then
      fid="$(cat /proc/sys/kernel/random/uuid)"
    fi
    tmp="$(mktemp)"
    chmod 600 "$tmp"
    jq -n --arg id "$fid" --arg lbl "$label" --arg path "$path" --arg dev "$DEVICE_ID" '{
      "id": $id,
      "label": $lbl,
      "path": $path,
      "type": "sendreceive",
      "rescanIntervalS": 60,
      "fsWatcherEnabled": true,
      "fsWatcherDelayS": 10,
      "ignorePerms": true,
      "autoNormalize": true,
      "devices": [ { "deviceID": $dev } ],
      "versioning": {
        "type": "staggered",
        "params": { "cleanInterval": "3600", "maxAge": "2592000" }
      }
    }' > "$tmp"

    code="$(curl -sS -o "${tmp}.resp" -w '%{http_code}' \
      -H "X-API-Key: $API_KEY" -H 'Content-Type: application/json' \
      -X POST --data-binary @"$tmp" \
      "http://127.0.0.1:${GUI_PORT}/rest/config/folders" || true)"
    if [ "$code" != "200" ] && [ "$code" != "201" ] && [ "$code" != "204" ]; then
      body="$(cat "${tmp}.resp" 2>/dev/null || true)"
      rm -f "$tmp" "${tmp}.resp"
      die "Folder '$label' konnte nicht angelegt werden (HTTP ${code:-keine Antwort}): $body"
    fi
    rm -f "$tmp" "${tmp}.resp"
    log "Folder '$label' angelegt (ID: $fid)."
  fi
  printf '%s:%s\n' "$label" "$fid" >> /root/folder-ids.txt
}

add_or_get_folder "work" "$VAULT_BASE/work"
add_or_get_folder "private" "$VAULT_BASE/private"

systemctl restart syncthing@syncthing.service
if ! wait_syncthing_api 30; then
  die "Syncthing-API nach Neustart nicht erreichbar."
fi
# Verifizieren, dass beide Folder wirklich in der Konfiguration stehen.
for vault in work private; do
  if ! api_get /rest/config/folders \
      | jq -e --arg p "$VAULT_BASE/$vault" '.[] | select(.path == $p)' >/dev/null 2>&1; then
    die "Folder '$vault' fehlt nach dem Neustart in der Syncthing-Konfiguration."
  fi
done

# =====================================================================
# [7/9] Vault-Scaffolding + Git-Versionierung
# =====================================================================
PHASE="Vault-Scaffolding"
log "[7/9] Vault-Scaffolding + Git-Versionierung"

# Git >=2.35 verweigert Repos mit anderem Owner (z. B. root vs. syncthing).
if ! git config --system --get-all safe.directory 2>/dev/null | grep -qxF '*'; then
  git config --system --add safe.directory '*' || log "WARNUNG: safe.directory konnte nicht gesetzt werden."
fi

# Datei nur anlegen, wenn sie noch nicht existiert (Update-sicher).
write_if_missing() {
  local path="$1"
  if [ -e "$path" ]; then
    log "behalte vorhandene $(basename "$path")"
    cat >/dev/null
  else
    cat > "$path"
  fi
}

scaffold_vault() {
  local v="$1"
  local base="$VAULT_BASE/$v"

  write_if_missing "$base/index.md" <<'EOF'
# Index

> Dieser Index wird vom LLM-Wiki-Maintainer (OpenCode) gepflegt.

## Wiki

_Noch keine Seiten. Nach dem ersten Ingest legt der LLM hier die Artikel an._

## Struktur

- `raw/` - immutable Quellen (append-only)
- `wiki/` - LLM-generierte Seiten (entities, concepts, synthesis)
EOF

  write_if_missing "$base/log.md" <<'EOF'
# Log

> Append-only Chronik. Format: `## [YYYY-MM-DD] operation | Titel`
> (nutzbar mit: `grep "^## \[" log.md | tail -5`)

EOF

  write_if_missing "$base/AGENTS.md" <<'EOF'
# AGENTS.md - LLM-Wiki-Schema v2 (OpenCode)

Du bist der Wiki-Maintainer dieses Vaults nach dem LLM-Wiki-Pattern von
Andrej Karpathy (v1) mit den Erweiterungen aus "LLM Wiki v2" von rohitg00
(Confidence, Supersession, Self-Healing-Lint, Typed Relationships).
Du schreibst und pflegst das Wiki; der Nutzer kuratiert Quellen und Richtung.

## Struktur

- `raw/` - immutable Quellen, append-only. Nie bearbeiten.
- `wiki/` - von dir gepflegte Markdown-Seiten (entities, concepts, decisions, digests).
- `pending.md` - automatisch gepflegte Inbox: neue Quellen aus `raw/`
  warten hier auf Ingest (wird stuendlich aktualisiert).
- `index.md` - Katalog aller wiki-Seiten, bei jedem Ingest aktualisieren.
- `log.md` - append-only Chronik UND Audit-Trail (siehe unten).
- `.meta/ingested.txt` - Dateinamen der bereits verarbeiteten Quellen
  (eine pro Zeile). Nach dem Ingest eintragen, damit die Quelle aus
  `pending.md` verschwindet.

## Frontmatter-Konvention (jede wiki-Seite)

    title, type (entity|concept|decision|digest), summary,
    sources: [], confidence: 0.0-1.0, last_confirmed: YYYY-MM-DD,
    supersedes: [], superseded_by: [],
    relationships: [{relation, target}]

Relationstypen: uses, depends-on, contradicts, supersedes, caused, fixed.

## Operationen

### Ingest
1. Quelle lesen. Vor dem Schreiben SENSIBLE DATEN entfernen (API-Keys,
   Tokens, Passwoerter, PII) - nie ins Wiki uebernehmen.
2. Kern-Takeaways kurz mit dem Nutzer besprechen.
3. Entities extrahieren (Person/Projekt/Library/Konzept/Datei/Entscheidung)
   mit Typ, Attributen und Beziehungen.
4. Zusammenfassungs-Seite + Entity-/Concept-Seiten schreiben/aktualisieren.
5. Confidence vergeben: Anzahl Quellen + Aktualitaet + Widersprueche.
6. `index.md` aktualisieren.
7. Dateiname der Quelle in `.meta/ingested.txt` eintragen (eine pro Zeile) -
   danach verschwindet sie automatisch aus `pending.md`.
8. Eintrag in `log.md` anfuegen.

### Query
- Zuerst `index.md`, dann die relevanten Seiten.
- Antworten mit Quellenverweisen (`[[quelle]]`) formulieren.
- Wertvolle Antworten als neue `wiki/`-Seite ablegen (Kompendium!).
- Bei Beziehungsfragen ("Was haengt von X ab?") ueber die
  `relationships`-Eintraege wandern, nicht nur Stichwortsuche.

### Supersession
- Neue Info widerspricht/aktualisiert alte: NEUE Seite schreiben, alte
  Seite mit `superseded_by: [[neue]]` markieren (nicht loeschen),
  in `log.md` vermerken (wann/warum).

### Lint (health check, self-healing)
Regelmaessig ausfuehren:
- Widersprueche finden UND aufloesen (Quell-Alter, Quell-Autoritaet,
  Anzahl Belege); der Nutzer kann ueberstimmen.
- Superseded/stale Claims markieren.
- Verwaiste Seiten verlinken oder als orphan flaggen.
- Fehlende Verlinkungen reparieren.
- Retention: Seiten ohne Bestaetigung >90 Tage fuer Review flaggen
  (nicht loeschen!).
- Qualitaet: unstrukturierte/unkontierte Seiten ueberarbeiten.
- Datenluecken vorschlagen, die per Websuche fuellbar sind.

### Digest / Kristallisation
Nach abgeschlossener Recherche-/Debugging-Session einen Digest anlegen:
Frage, Erkenntnisse, beteiligte Dateien/Entities, Lehren. Lehren als
Standalone-Fakten ins Wiki uebernehmen.

## Konventionen

- Kein `raw/` aendern. Keine Geheimnisse ins Wiki.
- `log.md` = Audit-Trail: jeder Ingest/Lint/Supersession mit Zeitstempel
  und Grund. Format: `## [YYYY-MM-DD] operation | Titel`
- Wenn unsicher: lieber fragen als raten.
EOF

  write_if_missing "$base/CLAUDE.md" <<'EOF'
# CLAUDE.md - Erinnerung fuer Claude Code

Dieser Vault folgt dem LLM-Wiki-Pattern von Andrej Karpathy (v1) mit den
Erweiterungen aus "LLM Wiki v2" von rohitg00 (Confidence, Supersession,
Self-Healing-Lint). Das vollstaendige Schema steht in AGENTS.md - lies
es und handle nach dessen Regeln.

## Kernregeln

- `raw/` ist immutable (append-only), nie bearbeiten.
- Wiki-Seiten in `wiki/` schreiben, mit Frontmatter und Quellenverweisen.
- `index.md` bei jedem Ingest aktualisieren, `log.md`-Eintrag anfuegen.
- Ingest / Query / Lint genau wie in AGENTS.md beschrieben durchfuehren.
EOF

  write_if_missing "$base/.gitignore" <<'EOF'
.trash/
.obsidian/workspace*
EOF

  mkdir -p "$base/.meta"
  if [ ! -f "$base/.meta/ingested.txt" ]; then
    : > "$base/.meta/ingested.txt"
  fi
  write_if_missing "$base/.stignore" <<'EOF'
.git/
EOF
  write_if_missing "$base/pending.md" <<'EOF'
# Pending-Inbox

_Noch keine Quellen. Neue Dateien in `raw/` werden hier automatisch gelistet._
EOF

  chown -R "$CT_SYNC_USER":"$CT_SYNC_USER" "$base"

  local fresh_git=0
  if [ ! -d "$base/.git" ]; then
    if ! run_as_sync git -C "$base" init -q; then
      log "GIT-INIT-FEHLER in $base:"
      ls -la "$base" || true
      git --version || true
      die "git init in $base fehlgeschlagen."
    fi
    fresh_git=1
  fi
  if [ -z "$(git -C "$base" config user.name 2>/dev/null || true)" ]; then
    git -C "$base" config user.name "Obsidian"
  fi
  if [ -z "$(git -C "$base" config user.email 2>/dev/null || true)" ]; then
    git -C "$base" config user.email "obsidian@local"
  fi
  chown -R "$CT_SYNC_USER":"$CT_SYNC_USER" "$base"

  if [ "$fresh_git" = "1" ]; then
    run_as_sync git -C "$base" add -A || die "git add in $base fehlgeschlagen."
    if [ -n "$(git -C "$base" status --porcelain)" ]; then
      if ! run_as_sync git -C "$base" commit -qm "Initial"; then
        log "GIT-COMMIT-FEHLER in $base:"
        git -C "$base" status || true
        ls -la "$base" || true
        die "git commit in $base fehlgeschlagen."
      fi
      log "Git-Initial-Commit in $base ok."
    else
      log "Hinweis: in $base gibt es nichts zu committen (no-op)."
    fi
  else
    log "Git-Repo in $base existiert bereits - kein Auto-Commit im Scaffolding."
  fi
  chown -R "$CT_SYNC_USER":"$CT_SYNC_USER" "$base"
}

scaffold_vault "work"
scaffold_vault "private"

# =====================================================================
# [8/9] Automation: Git-Auto-Commit, Pending-Inbox, optionale Wartung
# =====================================================================
PHASE="Automation"
log "[8/9] Automatik einrichten (Git-Commit, Pending-Inbox, optionale Wartung)"
mkdir -p /etc/secondbrain

cat > /usr/local/bin/vault-git-commit <<'EOF'
#!/bin/bash
# Laeuft als User syncthing (Cron). Committet Aenderungen je Vault.
for v in work private; do
  d=/srv/vaults/$v
  [ -d "$d/.git" ] || continue
  if [ -n "$(git -C "$d" status --porcelain 2>/dev/null)" ]; then
    git -C "$d" add -A
    git -C "$d" commit -qm "auto: $(date '+%Y-%m-%d %H:%M')"
  fi
done
EOF
chmod 755 /usr/local/bin/vault-git-commit

cat > /etc/cron.d/vault-git <<'EOF'
# Git-Auto-Commit alle 2h je Vault (als syncthing, damit die Ownership stimmt)
0 */2 * * * root runuser -u syncthing -- env HOME=/home/syncthing /usr/local/bin/vault-git-commit >>/var/log/secondbrain-vault-git.log 2>&1
EOF

cat > /usr/local/bin/track-pending.sh <<'EOF'
#!/bin/bash
# Pending-Inbox je Vault aktualisieren: listet neue Dateien aus raw/,
# die noch nicht in .meta/ingested.txt stehen. Laeuft als User syncthing.
for v in work private; do
  dir=/srv/vaults/$v
  [ -d "$dir/raw" ] || continue
  state="$dir/.meta/ingested.txt"
  if [ ! -f "$state" ]; then
    mkdir -p "$dir/.meta"
    : > "$state"
  fi
  tmp="$(mktemp)"
  : > "$tmp"
  while IFS= read -r -d '' f; do
    base="$(basename "$f")"
    if ! grep -qxF -- "$base" "$state" 2>/dev/null; then
      printf -- '- [ ] %s  _(entdeckt: %s)_\n' "$base" "$(date +%F)" >> "$tmp"
    fi
  done < <(find "$dir/raw" -maxdepth 1 -type f -print0 | sort -z)
  if [ -s "$tmp" ]; then
    { printf '# Pending-Inbox\n\nNeue Quellen in `raw/` warten auf Ingest:\n\n'; cat "$tmp"; } > "$dir/pending.md"
  else
    printf '# Pending-Inbox\n\n_Alle Quellen verarbeitet - nichts zu tun._\n' > "$dir/pending.md"
  fi
  rm -f "$tmp"
done
EOF
chmod 755 /usr/local/bin/track-pending.sh

cat > /usr/local/bin/secondbrain-maintain-cron <<'EOF'
#!/bin/bash
# Optionale taegliche Wartung: Lint + Digest durch einen KI-Agenten.
# Aktivieren: mkdir -p /etc/secondbrain && touch /etc/secondbrain/autonomous
# Der Agent muss im Container installiert sein (z. B. opencode/claude/codex).
LOG=/var/log/secondbrain-maintain.log
agent=""
for c in opencode claude codex; do
  if command -v "$c" >/dev/null 2>&1; then agent="$c"; break; fi
done
[ -n "$agent" ] || exit 0
for v in work private; do
  dir=/srv/vaults/$v
  [ -d "$dir/.git" ] || continue
  cd "$dir" || continue
  echo "=== $(date '+%Y-%m-%d %H:%M') : $v via $agent ===" >> "$LOG"
  case "$agent" in
    opencode) opencode run "Fuehre Lint und optional einen Digest gemaess AGENTS.md aus. Protokolliere die Aenderungen." >> "$LOG" 2>&1 ;;
    claude)   claude -p "Fuehre Lint und optional einen Digest gemaess CLAUDE.md aus. Protokolliere die Aenderungen." >> "$LOG" 2>&1 ;;
    codex)    codex exec "Fuehre Lint und optional einen Digest gemaess AGENTS.md aus. Protokolliere die Aenderungen." >> "$LOG" 2>&1 ;;
  esac
  # Vom Agenten als root erzeugte Dateien wieder auf syncthing umstellen.
  chown -R syncthing:syncthing "$dir" 2>/dev/null || true
done
EOF
chmod 755 /usr/local/bin/secondbrain-maintain-cron

cat > /etc/cron.d/secondbrain-maintain <<'EOF'
# Stuendlich: Pending-Inbox aktualisieren (kein Token-Verbrauch).
7 * * * * root runuser -u syncthing -- env HOME=/home/syncthing /usr/local/bin/track-pending.sh >/dev/null 2>&1
# Optional taeglich 03:15: Auto-Lint/Digest durch KI-Agent.
# Aktivieren mit: touch /etc/secondbrain/autonomous
15 3 * * * root test -f /etc/secondbrain/autonomous && /usr/local/bin/secondbrain-maintain-cron >/dev/null 2>&1
EOF
chmod 644 /etc/cron.d/vault-git /etc/cron.d/secondbrain-maintain

# Status-/Diagnose-Helfer im Container (Aufruf ueber Host-CLI 'secondbrain')
cat > /usr/local/bin/secondbrain-ctl <<'CTLEOF'
#!/usr/bin/env bash
# SecondBrain Container-Helfer (Status/Doctor)
set -u

MODE="${1:-status}"
DETAIL=0
case "$MODE" in
  status) DETAIL=0 ;;
  doctor) DETAIL=1 ;;
  -h|--help|help)
    cat <<'EOF'
SecondBrain Container-Helfer

Aufruf:
  secondbrain-ctl status    Kompakter Gesundheitscheck
  secondbrain-ctl doctor    Ausfuehrlicher Check mit Details

Exit-Code: 0 = alles OK, 1 = mindestens ein FAIL
EOF
    exit 0
    ;;
  *)
    printf 'Unbekannter Befehl: %s (status|doctor)\n' "$MODE" >&2
    exit 2
    ;;
esac
[ $# -le 1 ] || { printf 'Zu viele Argumente.\n' >&2; exit 2; }

FAILS=0
WARNS=0
ok()     { printf '[ OK ] %s\n' "$*"; }
warn()   { WARNS=$((WARNS + 1)); printf '[WARN] %s\n' "$*"; }
fail()   { FAILS=$((FAILS + 1)); printf '[FAIL] %s\n' "$*"; }
detail() { [ "$DETAIL" = "1" ] && printf '       %s\n' "$*"; return 0; }

CT_SYNC_USER="syncthing"
CT_SYNC_HOME="/home/syncthing"
VAULT_BASE="/srv/vaults"
GUI_PORT="8384"

SYNC_GUI_USER="syncthing"
SYNC_GUI_PASS=""
if [ -f /root/setup.env ]; then
  # shellcheck disable=SC1091
  . /root/setup.env
fi
SYNC_GUI_USER="${SYNC_GUI_USER:-syncthing}"
SYNC_GUI_PASS="${SYNC_GUI_PASS:-}"

CONFIG_XML=""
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

api_get() {
  [ -n "$API_KEY" ] || return 1
  curl -fsS --max-time 5 -H "X-API-Key: $API_KEY" "http://127.0.0.1:${GUI_PORT}$1" 2>/dev/null
}

TZ_SHOW="$(timedatectl show -p Timezone --value 2>/dev/null | tr -d '[:space:]' || true)"
if [ -z "$TZ_SHOW" ] && [ -r /etc/timezone ]; then
  TZ_SHOW="$(tr -d '[:space:]' < /etc/timezone 2>/dev/null || true)"
fi
[ -n "$TZ_SHOW" ] || TZ_SHOW="unbekannt"
HOST_NAME="$(hostname 2>/dev/null || echo secondbrain)"
IP_SHOW="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"

printf 'SecondBrain Status (%s)\n' "$MODE"
printf 'Host:        %s\n' "$HOST_NAME"
printf 'Web-UI:      http://%s:%s (User: %s)\n' "${IP_SHOW:-<IP>}" "$GUI_PORT" "$SYNC_GUI_USER"
printf 'Zeitzone:    %s   Datum: %s\n' "$TZ_SHOW" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
echo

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
    fail "Syncthing-API nicht erreichbar (http://127.0.0.1:${GUI_PORT})"
  fi
  dev_id="$(api_get /rest/system/status | jq -r '.myID // empty' 2>/dev/null || true)"
  if [ -n "$dev_id" ]; then
    ok "Device-ID: $dev_id"
  else
    warn "Device-ID nicht ermittelbar (API)"
  fi
fi

# --- Web-UI-Login ---
http_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -u "${SYNC_GUI_USER}:${SYNC_GUI_PASS}" "http://127.0.0.1:${GUI_PORT}/" 2>/dev/null || true)"
case "$http_code" in
  200|302|303) ok "Web-UI-Login funktioniert (User: $SYNC_GUI_USER)" ;;
  *) fail "Web-UI-Login fehlgeschlagen (HTTP ${http_code:-keine Antwort})" ;;
esac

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

# --- Speicher ---
if [ -d "$VAULT_BASE" ]; then
  use_pct="$(df -Pk "$VAULT_BASE" 2>/dev/null | awk 'NR==2 {gsub(/%/,"",$5); print $5}' || true)"
  avail_mb="$(df -Pm "$VAULT_BASE" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
  if [[ "$use_pct" =~ ^[0-9]+$ ]]; then
    if [ "$use_pct" -ge 90 ]; then
      warn "Speicher fast voll: ${use_pct}% belegt (${avail_mb:-?} MB frei)"
    else
      ok "Speicher: ${use_pct}% belegt (${avail_mb:-?} MB frei)"
    fi
  else
    warn "Speicherbelegung nicht ermittelbar"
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

echo
if [ "$FAILS" -gt 0 ]; then
  printf 'Ergebnis: %d FAIL, %d WARN\n' "$FAILS" "$WARNS"
  exit 1
fi
printf 'Ergebnis: alles OK (%d WARN)\n' "$WARNS"
exit 0
CTLEOF
chmod 755 /usr/local/bin/secondbrain-ctl

chown -R "$CT_SYNC_USER":"$CT_SYNC_USER" "$VAULT_BASE"

# =====================================================================
# [9/9] Geräte-Anleitung schreiben
# =====================================================================
# shellcheck disable=SC2034
PHASE="Geraete-Anleitung"
log "[9/9] Geraete-Anleitung schreiben"
IP_ADDR="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
[ -n "$IP_ADDR" ] || IP_ADDR="<Container-IP>"
TZ_SHOW="$(timedatectl show -p Timezone --value 2>/dev/null | tr -d '[:space:]' || true)"
if [ -z "$TZ_SHOW" ] && [ -r /etc/timezone ]; then
  TZ_SHOW="$(tr -d '[:space:]' < /etc/timezone 2>/dev/null || true)"
fi
[ -n "$TZ_SHOW" ] || TZ_SHOW="${INNER_TIMEZONE:-unbekannt}"

{
  printf '# SecondBrain - Geraete-Einrichtung\n\n'
  printf '## Zugangsdaten / IDs\n\n'
  printf -- '- Server-IP:        `%s`\n' "$IP_ADDR"
  printf -- '- Syncthing-Web-UI: `http://%s:8384`  (User: `%s`)\n' "$IP_ADDR" "$SYNC_GUI_USER"
  printf -- '- Server-Device-ID: `%s`\n' "$DEVICE_ID"
  printf -- '- Zeitzone:         `%s`\n' "$TZ_SHOW"
  printf -- '- Syncthing-Folders (Server):\n'
  while IFS=: read -r label fid; do
    [ -n "$label" ] || continue
    printf -- '  - `%s` -> `%s`\n' "$label" "$fid"
  done < /root/folder-ids.txt
  cat <<'EOF'

Die Vaults liegen auf dem Server unter:
- Work:    /srv/vaults/work
- Private: /srv/vaults/private

Jeder Vault hat die Struktur: raw/ (Quellen), wiki/ (LLM-Seiten),
index.md, log.md, AGENTS.md (Schema fuer OpenCode/Codex), CLAUDE.md
(Schema fuer Claude Code).

## Update

Skripte, Cronjobs, Rechte und fehlende Schema-Dateien aktualisieren
(bestehende Vault-Dateien und Zugangsdaten bleiben erhalten):

    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/main/install-obsidian-llm-wiki.sh)" _ --update @CTID@

Alternativ denselben Installer erneut starten und das Update-Angebot
bestaetigen. Das Installationslog liegt auf dem Host unter
/root/secondbrain-setup-@CTID@.log.

## Wie dein Vault auf deine Geraete kommt

Es gibt keine "Vault-URL": Syncthing synchronisiert Ordner direkt
Geraet-zu-Geraet (aehnlich wie Git-Repos). Der Server ist dabei der
immer-auf-Knoten:

- Web-UI (Server):  http://@IP@:8384   - hier verwaltest du Geraete und Folder
- Sync-Port:        tcp://@IP@:22000   - hier laufen die Uebertragungen

Sobald du (1) dein Geraet per Device-ID verbunden und (2) den Ordner auf
dem Server mit deinem Geraet geteilt hast, erscheint der Vault auf deinem
Geraet als ganz normaler lokaler Ordner. Diesen oeffnest du in Obsidian
("Ordner als Vault oeffnen") - derselbe Ordner, den auch dein KI-Agent
liest und schreibt.

## Grundprinzip der Trennung

Arbeitsgeraete teilen NUR den Folder "work", private Geraete NUR den
Folder "private". Der Server haelt beide. So landet privater Inhalt nie
auf einem Arbeitsgeraet und umgekehrt.

---

## 1) Desktop (Windows / Linux / Mac)

1. Syncthing installieren (https://syncthing.net) und starten.
2. Web-UI deines Geraets oeffnen (http://127.0.0.1:8384).
3. "Remote-Geraet hinzufuegen": Server-Device-ID oben eintragen.
   Tipp: Als Adresse optional `tcp://@IP@:22000` eintragen, damit
   die Verbindung ohne Discovery sofort aufgebaut wird.
4. Auf dem SERVER (Web-UI http://@IP@:8384):
   - "Remote-Geraet hinzufuegen" -> Device-ID deines Geraets eintragen.
   - Die Geraete muessen sich gegenseitig kennen und die Verbindung akzeptieren.
5. Auf dem Server: "Ordner teilen" -> den passenden Folder (work ODER private)
   mit deinem Geraet teilen.
6. Auf deinem Geraet: Der geteilte Ordner wird angelegt. Fertig.

## 2) Android

1. "Syncthing" aus dem Play Store installieren.
2. Gleiches Verfahren wie Desktop: Geraet + Server verbinden (Device-IDs
   tauschen), den passenden Ordner (work/private) teilen.
3. In Syncthing den Sync-Ordner an einen gut erreichbaren Ort legen
   (z.B. /storage/emulated/0/Sync/...).

## 3) iOS / iPadOS (iPhone / iPad)

iOS hat kein natives Syncthing. Loesung: "Moebius Sync" (App Store,
Syncthing-kompatibel).
1. Moebius Sync installieren.
2. Server als Remote-Geraet hinzufuegen (Server-Device-ID).
3. Auf dem Server den passenden Ordner mit diesem Geraet teilen.
4. Moebius Sync in "On My iPhone" synchronisieren lassen.
5. Obsidian installieren und diesen lokalen Ordner als Vault oeffnen.

## 4) Obsidian nutzen

1. Obsidian installieren (Desktop oder mobil).
2. "Ordner als Vault oeffnen" und den synchronisierten Ordner waehlen.
3. Obsidian liest/schreibt lokal; Syncthing haelt alle Geraete + Server
   auf demselben Stand. Auch mobil kannst du schreiben - es wird
   zuruecksynchronisiert.

## 5) LLM-Maintainer (OpenCode)

Das Herz des Patterns: der Agent pflegt das Wiki, du kuratierst Quellen.

1. Auf einem Geraet (oder via SSH auf den Server) in den Vault wechseln:
   `cd /srv/vaults/work`   (oder `.../private`)
2. Agent starten (opencode / claude / codex). Die `AGENTS.md` bzw.
   `CLAUDE.md` im Vault-Root definieren die Regeln.
3. Quellen einfach in `raw/` ablegen (z.B. mit dem Obsidian Web Clipper) -
   und dem Agent einfach sagen: "Ingest die offenen Punkte aus pending.md".

## 6) Taeglicher Workflow - wie ordnet der Agent neue Infos zu?

Der Kreislauf: CAPTURE -> INBOX -> INGEST -> PFLEGE

1. CAPTURE (du): Neue Quelle ablegen - Artikel per Obsidian Web Clipper
   (speichert als .md), PDF oder Datei einfach in `raw/` ziehen.
2. INBOX (automatisch, stuendlich): `track-pending.sh` listet neue Dateien
   aus `raw/` in `pending.md` (als Checkboxen). In Obsidian siehst du
   jederzeit, was noch wartet.
3. INGEST (du + Agent): Agent im Vault starten und sagen:
   "Ingest alle offenen Punkte aus pending.md". Der Agent liest die Quellen,
   ordnet sie ein (Confidence, Relationships), schreibt/aktualisiert
   wiki-Seiten + `index.md` + `log.md` und traegt die Dateinamen in
   `.meta/ingested.txt` ein. Danach verschwinden sie aus `pending.md`.
4. PFLEGE (periodisch): "Fuehre Lint aus" - der Agent findet Widersprueche,
   verwaiste Seiten, Stale Claims und heilt, was heilbar ist. Nach grossen
   Sessions einen Digest anlegen lassen.
5. AUTONOM (optional): Soll der Server selbst taeglich um 03:15 Lint+Digest
   fahren (ohne dass du startest), installiere deinen Agenten ZUSAETZLICH
   im Container (z.B. `curl -fsSL https://opencode.ai/install | bash`) und:
     touch /etc/secondbrain/autonomous
   Log: /var/log/secondbrain-maintain.log

## 7) Backups

Mehrere Schichten aktiv:

1. Syncthing "Staggered File Versioning" (30 Tage) - ist bereits pro
   Folder aktiviert: geloeschte/ueberschriebene Dateien sind im Web-UI
   unter Ordner -> "Versionierung" wiederherstellbar.
2. Git-Auto-Commit alle 2h je Vault (Cron: /etc/cron.d/vault-git).
   History ansehen: `git -C /srv/vaults/work log --oneline`.
3. Proxmox-Backup des Containers (ZFS-Snapshots) - auf dem HOST anlegen:
   `vzdump @CTID@ --mode snapshot --compress zstd`
   oder besser: Backup-Job in der Proxmox-GUI unter
   "Datacenter -> Backups" einrichten (Mode: snapshot, zstd).
EOF
} > /root/DEVICE-SETUP.md

sed -i -e "s|@IP@|$IP_ADDR|g" -e "s|@CTID@|$INNER_CTID|g" /root/DEVICE-SETUP.md
chmod 600 /root/DEVICE-SETUP.md

log "Einrichtung abgeschlossen."
