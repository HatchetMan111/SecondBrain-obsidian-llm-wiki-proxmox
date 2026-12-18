# SecondBrain – Obsidian + Syncthing auf Proxmox (LLM-Wiki-Pattern)

![ShellCheck](https://github.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/actions/workflows/shellcheck.yml/badge.svg)
![License: MIT](https://img.shields.io/badge/license-MIT-green.svg)

Ein **Second Brain** nach dem **LLM-Wiki-Pattern** von Andrej Karpathy – gehostet auf
**Proxmox VE**. Der Installer legt einen LXC-Container an, richtet **Syncthing** für
die Synchronisation ein und erzeugt zwei getrennte Obsidian-Vaults: **Work** und
**Private**.

Das Besondere am LLM-Wiki-Pattern: Du sammelst Quellen, und ein LLM-Agent (z.B.
**OpenCode**) pflegt daraus eine verlinkte, sich ständig weiterentwickelnde Wissensdatenbank –
mit Seiten, Querverweisen, Index und einer Lint-Pass gegen Widersprüche. Obsidian ist
dabei die "IDE", der LLM der "Programmierer", das Wiki die "Codebasis".

## Features

- 🚀 **Ein-Befehl-Install**: erstellt Container, installiert Syncthing, legt die Vault-Struktur an
- 🔁 **Update-Modus (`--update`)**: bestehende Container aktualisieren, ohne Vault-Inhalte,
  Syncthing-Zugangsdaten oder Folder-IDs anzutasten
- 🤖 **Automatisierung**: `--non-interactive` mit Umgebungsvariablen, `--debug`, `--help`
- 🩺 **Host-CLI `secondbrain`**: `status`/`doctor` (inkl. Host-Speicher + Backup-Job),
  `info`, `pair`, `passwd`, `pending`, `rescan`, `device list/add/approve/remove`,
  `agent status/enable/disable`, `tls on/off`, `backup`, `update`, `--json`
  (automatische Container-Erkennung, Exit-Code für Scripts/Monitoring)
- 🔗 **Geräte-Pairing per CLI**: Device-ID mit `--vault work|private|both` freigeben,
  ausstehende Anfragen annehmen, Geräte entfernen – ohne manuelles Klicken in der Web-UI
- 📦 **Debian 13 als Default**: neueres Syncthing (1.29 statt 1.19), `CT_TEMPLATE` erlaubt
  `auto` (13 → 12), `debian-13` oder `debian-12`
- 🕒 **Zeitzone vom Host**: der Container übernimmt die Zeitzone des Proxmox-Hosts
  (per `CT_TIMEZONE` überschreibbar) – Git-, Pending- und Log-Zeitstempel passen
- 📁 **Zwei getrennte Vaults**: `work` und `private` – als getrennte Syncthing-Folder, sodass
  privater Inhalt nie auf Arbeitsgeräten landet (und umgekehrt)
- 🔄 **Syncthing**: jeder Vault hat auf jedem Gerät eine lokale Kopie, offline nutzbar,
  Konflikte werden gelöst (Staggered File Versioning 30 Tage)
- 🧠 **LLM-Wiki-Schema (v2)**: `AGENTS.md` (OpenCode/Codex) und `CLAUDE.md` (Claude Code)
  im Vault-Root definieren die Regeln für Ingest / Query / Lint (nach Karpathys Gist)
  – inkl. **Confidence-Scoring, Supersession, Self-Healing-Lint, Typed Relationships,
  Privacy-Filter und Digest** (Erweiterungen aus "LLM Wiki v2" von rohitg00)
  – funktioniert mit beliebigen KI-Agenten
- 💾 **Mehrfach-Backups**: Syncthing-Versionierung, Git-Auto-Commit (alle 2h) je Vault,
  ZFS-Snapshots über den Proxmox-Backup-Job
- 📱 **Alle Geräte**: Windows, Linux, macOS, Android (Syncthing-App) und iOS (Möbius Sync)

## Architektur

```
Proxmox VE Host
└── LXC-Container "secondbrain" (Debian 12/13, unprivileged, Thin-Pool bevorzugt)
    ├── /srv/vaults/work/       ── Syncthing-Folder "work"
    ├── /srv/vaults/private/    ── Syncthing-Folder "private"
    ├── Syncthing (immer an, GUI auf http://<IP>:8384)
    ├── Git-Auto-Commit-Cron (alle 2h je Vault, als User syncthing)
    ├── secondbrain-ctl        (Status/Doctor im Container)
    └── Proxmox VZDump-Backup (ZFS-Snapshot)

Geräte (im LAN):
├── Windows / Linux / macOS : Syncthing + Obsidian (lokal)
├── Android                 : Syncthing-App + Obsidian
└── iOS / iPadOS            : Möbius Sync + Obsidian
     (Arbeitsgeräte teilen nur "work", private Geräte nur "private")
```

> **Hinweis**: "Obsidian als Server" gibt es nicht – Obsidian ist eine lokale App.
> Der Server hostet die Vaults + Syncthing, Obsidian läuft nativ auf jedem Gerät und
> greift auf die lokale Syncthing-Kopie zu. Das ist die robusteste Architektur.

## Voraussetzungen

- **Proxmox VE** (7.x oder neuer), als Root per SSH erreichbar
- **Thin-Pool-Storage** (`lvmthin`, `zfspool`, `btrfs`) empfohlen – der Installer bevorzugt
  Thin-Pools automatisch vor `dir`/`local` (Host-Root-Platte)
- Internetzugang auf dem Host (für Template-Download; im Container für Pakete)
- Dein Proxmox-Host und deine Geräte im selben **LAN** (Zugriff von außen ist absichtlich
  nicht eingerichtet; Web-UI läuft ohne TLS auf Port 8384)

## Schnellstart

Auf dem Proxmox-Host (als root) ausführen:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/main/install-obsidian-llm-wiki.sh)"
```

oder mit curl:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/main/install-obsidian-llm-wiki.sh)"
```

Das Script fragt die Parameter per whiptail-Dialog ab (VMID, Hostname, Bridge, IP,
Storage, Disk, RAM, Cores, SSH-Key optional, Syncthing-Benutzer/-Passwort). Alle Werte
haben sinnvolle Standardwerte – nur auf "Enter" zu drücken funktioniert. Eingaben werden
sofort geprüft (ungültige Werte werden mit Hinweis erneut abgefragt), vor dem Anlegen
zeigt der Installer eine Zusammenfassung zur Bestätigung. Die Zeitzone wird automatisch
vom Host übernommen. Ist die angefragte Disk größer als der freie Platz des gewählten
Storages, warnt der Installer (Thin-Provisioning) und fragt nach: „Nein“ führt zurück
zur Storage-/Disk-Auswahl.

Der Installer lädt das Container-Setup (`setup-inner.sh`), den Container-Helfer
(`secondbrain-ctl.sh`) und die Host-CLI (`secondbrain-cli.sh`) aus diesem Repo und
überträgt Setup/Helfer per `pct push` in den Container; die Host-CLI landet unter
`/usr/local/bin/secondbrain`. Bei lokalen Starts aus einem Checkout werden die
Geschwisterdateien verwendet.

## Optionen & nicht-interaktiver Betrieb

```
install-obsidian-llm-wiki.sh [OPTIONEN]

  (ohne Optionen)       Interaktive Installation per whiptail-Dialoge
  --update [VMID]       Bestehenden Container aktualisieren (ohne VMID: Auswahlmenü
                        bzw. CT_ID aus der Umgebung)
  --non-interactive     Keine Dialoge; Werte aus Umgebungsvariablen/Defaults
  --debug               Bash-Trace aktivieren (set -x)
  --inner-file PFAD     Lokales setup-inner.sh verwenden (Entwicklung/Test)
  -V, --version         Version anzeigen
  -h, --help            Hilfe anzeigen
```

Nach der Installation/Update steht auf dem Host die CLI `secondbrain` bereit
(`secondbrain --help`).

Umgebungsvariablen für `--non-interactive` (alle optional, mit Defaults):

| Variable | Default | Bedeutung |
|---|---|---|
| `CT_ID` | nächste freie ID (`pvesh get /cluster/nextid`) | Container-ID (100–999999999) |
| `CT_HOSTNAME` | `secondbrain` | Hostname (a–z, 0–9, Bindestrich) |
| `CT_BRIDGE` | erkannte `vmbr*` (sonst `vmbr0`) | Netzwerk-Bridge |
| `CT_IP` | `dhcp` | `dhcp` oder statische IP/CIDR, z. B. `192.168.1.50/24` |
| `CT_GW` | leer | Gateway (nur bei statischer IP) |
| `CT_NS` | `1.1.1.1` | Nameserver (nur bei statischer IP) |
| `CT_STORAGE` | Thin-Pool bevorzugt | Storage mit `rootdir`-Content |
| `CT_TEMPLATE` | `auto` (Debian 13, dann 12) | Template-Wahl: `auto`, `debian-13`, `debian-12` |
| `CT_DISK` | `16G` | Disk-Größe, ganze GB zwischen 4 und 10000 |
| `CT_TIMEZONE` | Zeitzone des Hosts (Fallback `Europe/Berlin`) | Zeitzone im Container, z. B. `Europe/Berlin` |
| `CT_RAM` | `2048` | RAM in MB (512–131072) |
| `CT_CORES` | `2` | CPU-Cores (1–64) |
| `CT_SSH_KEY` | leer | Pfad zum öffentlichen SSH-Key auf dem Host |
| `SYNC_USER` | `syncthing` | Benutzername für das Syncthing-Web-UI |
| `SYNC_PASS` | leer = zufällig generiert | Passwort fürs Syncthing-Web-UI |

Beispiel (DHCP, Defaults, nächste freie VMID):

```bash
CT_ID=105 CT_IP=dhcp SYNC_PASS='MeinGeheimesPasswort' \
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/main/install-obsidian-llm-wiki.sh)" _ --non-interactive
```

> Das `_` nach dem `bash -c "…"` ist `$0` für die Subshell und dafür da, dass
> `--non-interactive` / `--update` als Argumente an das Script durchgereicht werden.

### Update eines bestehenden Containers

Einfach den Installer erneut starten und bei der Container-ID die bestehende ID eingeben –
der Installer bietet dann das Update an. Oder direkt:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/SecondBrain-obsidian-llm-wiki-proxmox/main/install-obsidian-llm-wiki.sh)" _ --update 105
```

Nicht-interaktiv: `CT_ID=105 bash -c "…" _ --update --non-interactive`

Was das Update macht:
- überträgt das aktuelle `setup-inner.sh` und richtet Dienst, Rechte und Cronjobs neu ein
- ergänzt **fehlende** Schema-Dateien (`AGENTS.md`, `CLAUDE.md`, `index.md`, `log.md`, …)
- lässt bestehende Vault-Inhalte, `pending.md`, `.meta/ingested.txt` und Git-Historien unangetastet
- lässt Syncthing-Zugangsdaten, Folder-Konfiguration (inkl. Folder-IDs) und `/root/setup.env` unverändert
- erzeugt keinen Auto-Commit über ungespeicherte Nutzeränderungen (das übernimmt der 2h-Cron)
- startet einen gestoppten Container vorher und schreibt `/root/DEVICE-SETUP.md` neu
- setzt die Zeitzone erneut (vom Host bzw. `CT_TIMEZONE`) und aktualisiert
  `/usr/local/bin/secondbrain-ctl`, die Host-CLI `/usr/local/bin/secondbrain`,
  `/etc/logrotate.d/secondbrain` und `/etc/secondbrain/version`
- komfortabel direkt auf dem Host: `secondbrain update <VMID>`

## Host-CLI `secondbrain` (Status, Pairing, Betrieb)

Der Installer legt auf dem Proxmox-Host `/usr/local/bin/secondbrain` ab (bei Create und
Update; eine fremde Datei gleichen Namens wird vorher nach `secondbrain.bak` gesichert).
Ohne VMID wird der SecondBrain-Container automatisch erkannt (`/etc/pve/lxc/*.conf`
bzw. `pct`-Description enthält „SecondBrain“); alternativ `--vmid <ID>` oder
`SECONDBRAIN_VMID`. Alle Befehle benötigen root auf dem Proxmox-Host.

| Befehl | Zweck |
|---|---|
| `secondbrain status [VMID] [--json]` | Kompakter Gesundheitscheck inkl. Host-Speicher |
| `secondbrain doctor [VMID] [--json]` | Ausführlich: Details, Vault-Größen, Host-Speicher, Backup-Job |
| `secondbrain info [VMID]` | Version, Web-UI-URL/User/Passwort, Device-ID, Sync-Adresse, Folder |
| `secondbrain pair [VMID]` | Pairing-Anleitung + Server-Device-ID + Sync-Adresse |
| `secondbrain passwd [VMID] [--password PW]` | Neues Web-UI-Passwort (sonst generiert), aktualisiert `setup.env` |
| `secondbrain pending [VMID]` | `track-pending.sh` sofort ausführen + offene Quellen anzeigen |
| `secondbrain rescan [VMID]` | Syncthing-Rescan beider Vaults anstoßen |
| `secondbrain device list [VMID]` | Konfigurierte Geräte + ausstehende Anfragen |
| `secondbrain device add <ID> --name "Laptop" --vault work\|private\|both [--vmid VMID]` | Gerät hinzufügen/aktualisieren und Ordner teilen |
| `secondbrain device approve <ID> --name "Handy" --vault …` | Ausstehende Geräteanfrage annehmen (Adresse wird übernommen) |
| `secondbrain device remove <ID> [--vmid VMID]` | Gerät aus Config und Ordnern entfernen |
| `secondbrain agent status\|enable\|disable [VMID]` | Autonome Wartung steuern (prüft installierten Agenten) |
| `secondbrain tls status\|on\|off [VMID]` | Web-UI-TLS (selbstsigniert) schalten |
| `secondbrain backup [VMID] [--storage S]` | Proxmox-Backup (`vzdump --mode snapshot --compress zstd`) |
| `secondbrain update [VMID]` | Installer-Update ausführen |
| `secondbrain --help` / `--version` | Hilfe / CLI-Version |

**Was `status`/`doctor` prüfen** (Container-Helfer `/usr/local/bin/secondbrain-ctl`):
Dienste (`syncthing@syncthing`, `cron`), Syncthing-API/Version/Device-ID, Web-UI-Login mit
den Zugangsdaten aus `/root/setup.env`, Folder `work`/`private` inkl. Sync-Status und
Fehlern, Automation-Dateien (Cron, Git-Auto-Commit, Pending-Inbox), autonome Wartung,
Logrotation, TLS-Status, Container-Speicher, Vault-/Git-/Pending-Status. Die Host-CLI
ergänzt die Belegung des Proxmox-Storages (Thin-Pool-Warnung ab 90 %) und – bei `doctor` –
ob ein Proxmox-Backup-Job den Container erfasst. Ausgabe mit `[ OK ]`, `[WARN]`, `[FAIL]`;
Exit-Code `0` = kein FAIL, `1` = mindestens ein FAIL (z. B. Dienst gestoppt).
`--json` liefert maschinenlesbares JSON (`ok`, `fails`, `warns`, `host`, `webui`, `user`,
`timezone`, `version`, `checks[]`) für Monitoring/HA/Uptime Kuma.

**Hinweise:**
- Meldet `doctor` „Web-UI-Login fehlgeschlagen“, wurde das Passwort evtl. in der Web-UI
  geändert → `secondbrain passwd <VMID>` setzt es neu und aktualisiert `/root/setup.env`.
- **Work/Private-Trennung beim Pairing:** `--vault` ist Pflicht (`work`, `private` oder
  `both`), damit private Vaults nicht versehentlich auf Arbeitsgeräten landen.
- **Passwort:** `secondbrain info` zeigt es nur als root; `passwd` schreibt `setup.env`
  mit Rechten `600`. Ohne `--password` wird ein 16-stelliges Passwort generiert.
- **TLS:** `secondbrain tls on` aktiviert HTTPS der Syncthing-Web-UI mit selbstsigniertem
  Zertifikat (Browser-Warnung bestätigen). Für Zugriff außerhalb des LAN ist ein
  Reverse-Proxy (Caddy/nginx) mit eigenem Zertifikat die bessere Wahl; Standard bleibt
  HTTP im LAN.
- **Backup:** `secondbrain backup <VMID>` startet einen Snapshot-Backup-Lauf; für
  regelmäßige Backups zusätzlich einen Proxmox-Backup-Job unter *Datacenter → Backups*
  anlegen (wird von `doctor` geprüft).
- Ist der Helfer im Container noch nicht vorhanden (alte Installation), hilft ein
  Installer-Lauf mit `--update <VMID>`.

## Was das Script Schritt für Schritt macht## Was das Script Schritt für Schritt macht

1. **Prüfungen**: läuft auf einem Proxmox-Host? als root? (prüft `pveversion`, `pct`, `pvesh`, `pvesm`, `pveam`, `qm`); ermittelt die Host-Zeitzone (`timedatectl`, Fallback `/etc/timezone`, überschreibbar per `CT_TIMEZONE`)
2. **Parameter**: whiptail-Dialoge mit Defaults, Sofort-Validierung, Speicherwarnung bei zu großer Disk (Nein = zurück zur Auswahl) und Zusammenfassung mit Zeitzone
3. **Template**: wählt das neueste passende `debian-13-standard` (Fallback: `debian-12-standard`; per `CT_TEMPLATE` überschreibbar) für die Host-Architektur und lädt es bei Bedarf in den `vztmpl`-Storage
4. **Container**: `pct create` – unprivilegiert, `--onboot 1`, `--features nesting=1,keyctl=1`,
   Thin-Pool-Storage bevorzugt, `--start 1`
5. **Software im Container**: installiert `syncthing`, `git`, `jq`, `curl`, `cron`,
   `logrotate`, `ca-certificates` (mit Retry für `apt-get update`) und setzt die Zeitzone
   (`timedatectl set-timezone`, Fallback `/usr/share/zoneinfo`-Symlink + `/etc/timezone`)
6. **Syncthing**: eigener Systembenutzer `syncthing`, systemd-Drop-in, Web-UI mit Auth auf
   `0.0.0.0:8384` (Passwort wird über die Syncthing-Config-API gesetzt – Syncthing hasht es
   selbst – und der Login sofort per Basic-Auth-Check gegen `GET /` verifiziert),
   beide Folder `work`/`private` mit Staggered File Versioning (30 Tage) vorkonfiguriert,
   IDs `work`/`private` (bestehende Folder werden anhand des Pfads erkannt und nicht dupliziert)
7. **Vaults**: legt für `work` und `private` je die Karpathy-Struktur an:
   ```
   <vault>/
   ├── raw/        ← immutable Quellen (append-only)
   ├── wiki/       ← LLM-generierte Seiten
   ├── pending.md  ← Inbox: neue Quellen (automatisch gepflegt)
   ├── index.md    ← Katalog aller Seiten
   ├── log.md      ← append-only Chronik
   ├── AGENTS.md   ← Schema für OpenCode / Codex (Ingest/Query/Lint)
   ├── CLAUDE.md   ← Schema für Claude Code
   ├── .meta/      ← interner Verarbeitungsstand (ingested.txt)
   └── .stignore   ← Syncthing: .git wird nicht synchronisiert
   ```
   Git-Initial-Commit läuft als User `syncthing` (konsistente Ownership).
8. **Inbox (Pending)**: `pending.md` je Vault + stündlicher Cron (`track-pending.sh`, läuft als
   `syncthing`), der neue Quellen aus `raw/` automatisch als To-do-Liste einträgt
9. **Backups + Automation**: Git-Auto-Commit (alle 2h, als `syncthing`), Logrotation
   (`/etc/logrotate.d/secondbrain`), Installationsversion (`/etc/secondbrain/version`),
   optionale tägliche autonome Wartung (Lint/Digest per KI-Agent-Cron, standardmäßig
   deaktiviert; steuerbar mit `secondbrain agent enable|disable <VMID>`)
10. **Abschluss**: installiert den Container-Helfer `/usr/local/bin/secondbrain-ctl` und
    die Host-CLI `/usr/local/bin/secondbrain`, prüft die Web-UI vom Host aus (HTTP-Check),
    zeigt Syncthing-URL, Zugangsdaten, Server-Device-ID, Folder-IDs und eine vollständige
    Geräte-Anleitung (inkl. Host-Befehlsübersicht)
    (liegt im Container unter `/root/DEVICE-SETUP.md`, Rechte `600`,
    Abruf mit `pct pull <VMID> /root/DEVICE-SETUP.md .`)

## Nach der Installation – Geräte anbinden

### Was der Installer am Ende ausgibt

Zum Abschluss zeigt das Script:

- **Syncthing-Web-UI-URL**: `http://<Container-IP>:8384` (mit User/Passwort)
  – hier verwaltest du Geräte und Ordner des Servers
- **Server-Device-ID** und die **IDs beider Folder** (`work` / `private`)
- eine **Kurzfassung** mit den nächsten Schritten
- die **vollständige Anleitung** (`/root/DEVICE-SETUP.md`, Abruf auch per
  `pct pull <VMID> /root/DEVICE-SETUP.md .`)

Ein ohne Eingabe generiertes Web-UI-Passwort wird am Ende noch einmal deutlich angezeigt.

### Wie dein Vault auf deine Geräte kommt (die "geteilte Ordner"-Frage)

Es gibt **keine einzelne Vault-URL** – und das ist beabsichtigt. Syncthing
synchronisiert Ordner direkt **Gerät-zu-Gerät** (ähnlich wie Git). Der Server
ist der immer-auf-Knoten: Web-UI auf Port `8384`, Übertragungen auf Port `22000`.

Sobald du auf einem Gerät einmal die **Device-IDs ausgetauscht** und den
Folder per **"Ordner teilen"** verbunden hast, erscheint der Vault dort als
ganz **normaler lokaler Ordner**. Obsidian öffnet genau diesen Ordner
("Ordner als Vault öffnen"). Alles Schreiben passiert lokal, Syncthing
hält alle Geräte automatisch auf demselben Stand – das ist das Syncthing-
Modell, nicht ein Cloud-Link.

Kurzfassung pro Gerät:

```text
1. Syncthing installieren und starten
2. Gerät + Server gegenseitig hinzufügen (Server-Device-ID; optional Adresse tcp://<IP>:22000)
3. Auf dem Server "Ordner teilen" → work ODER private mit dem Gerät teilen
4. Der Vault liegt nun lokal → in Obsidian als Vault öffnen
```

## Work / Private-Trennung

- Zwei **komplett getrennte** Vaults und Syncthing-Folders – sie mischen sich nie.
- **Arbeitsgeräte** teilen nur `work`, **private Geräte** nur `private`.
  Dadurch liegen private Dateien physisch nie auf einem Arbeitsgerät.
- Der Server hält beide Vaults (z. B. für Backups) – er sollte entsprechend geschützt sein.

## KI-Agenten anbinden (OpenCode, Claude Code, Codex, ...)

Das Herz des Patterns: **ein LLM-Agent pflegt das Wiki**, du kuratierst Quellen.
Jeder Vault enthält dafür zwei Schema-Dateien, die der jeweilige Agent beim
Start automatisch liest:

| Agent              | Datei im Vault | Hinweis |
|--------------------|----------------|---------|
| OpenCode           | `AGENTS.md`    | Agent im Vault-Ordner starten |
| Codex / Codex CLI  | `AGENTS.md`    | wird automatisch eingelesen |
| Claude Code        | `CLAUDE.md`    | wird automatisch eingelesen |
| Andere Agenten     | `AGENTS.md`    | versteht AGENTS.md i.d.R. nativ; sonst Vault-Ordner als Kontext angeben |

### So startest du deinen Agenten

Der Agent läuft ganz normal auf einem Gerät **in dem synchronisierten Vault-Ordner**
(also demselben Ordner, den Obsidian als Vault öffnet):

```bash
# Work-Vault (z.B. auf deinem PC)
cd <dein-syncthing-ordner>/work

# OpenCode
opencode

# Claude Code
claude

# Codex CLI
codex
```

Ohne CLI, für beliebige Agenten: einfach den Vault-Ordner als Projekt/Arbeitsverzeichnis
oder Kontext angeben – die `AGENTS.md`/`CLAUDE.md` sagt dem Agenten, wie die
Struktur ist und welche Workflows gelten.

> Du kannst den Agenten auch direkt auf dem Server ausführen (per SSH):
> `cd /srv/vaults/work && opencode` – egal wo er läuft, der Vault ist über
> Syncthing immer aktuell.

### Was die Agenten tun (aus der AGENTS.md/CLAUDE.md)

- **Ingest**: Quelle ablegen → der Agent liest, schreibt wiki-Seiten,
  aktualisiert `index.md` und `log.md`, verknüpft Querverweise
- **Query**: Fragen gegen das Wiki beantworten, wertvolle Antworten wieder
  als neue Seiten ablegen (das Wissen kompoundiert!)
- **Lint**: Widersprüche finden und auflösen, verwaiste Seiten, veraltete Claims,
  Qualitätsprobleme – und selbst heilen, was heilbar ist (self-healing)

Tipp: Mit dem **Obsidian Web Clipper** lassen sich Webartikel direkt als `.md`
in `raw/` ablegen – so bleibt der Ingest-Workflow denkbar einfach.

## Qualitätssicherung (Erweiterungen aus "LLM Wiki v2")

Das generierte Schema baut auf Karpathys v1 auf und übernimmt die Mechaniken,
die [rohitg00s "LLM Wiki v2"](https://gist.github.com/rohitg00/2067ab416f7bbe447c1977edaaa681e2)
aus dem Betrieb mit `agentmemory` beigesteuert hat – damit das Wiki nicht "verrottet":

- **Confidence-Scoring**: Jede wiki-Seite trägt im Frontmatter `confidence`, `sources`,
  `last_confirmed`. Der Agent schätzt die Zuverlässigkeit ein und `lint` senkt sie,
  wenn nichts die Behauptung kürzlich bestätigt hat.
- **Supersession**: Neue Informationen markieren die alte Seite als `superseded_by`
  (statt sie zu überschreiben oder zu löschen) – Versionierung für Wissen.
- **Self-Healing-Lint**: Der Lint-Pass repariert Verwaiste, fehlende Links und
  unstrukturierte Seiten automatisch und löst Widersprüche (Quell-Alter + Autorität + Belege).
- **Typed Relationships**: `relationships: [{relation, target}]` mit Typen wie
  `uses`, `depends-on`, `contradicts`, `supersedes` – der Agent kann bei
  Beziehungsfragen den Graphen durchlaufen statt nur zu suchen.
- **Privacy-Filter**: Beim Ingest werden API-Keys, Tokens, Passwörter und PII
  entfernt; `log.md` dient als Audit-Trail aller Änderungen.
- **Digest/Kristallisation**: Abgeschlossene Recherche-/Debug-Sessions werden zu
  komprimierten `digest`-Seiten (Frage, Erkenntnisse, Lehren) verdichtet.

Alles ist modular – wer's schlank will, nutzt nur v1. Die v2-Mechaniken stecken
bewusst in der Schema-Datei (`AGENTS.md`/`CLAUDE.md`) und lassen sich bei Bedarf
an- und ausbauen.

## Täglicher Workflow & Automatisierung

So sieht der alltägliche Ablauf aus – der Agent verdaut die Informationen, die
immer wieder dazukommen, in einem festen Kreislauf:

```text
CAPTURE → INBOX → INGEST → PFLEGE
  │         │        │        │
  │         │        │        └─ Lint + Digest (manuell ODER autonom)
  │         │        └────────── Agent ordnet ein: Confidence, Relationships,
  │         │                     wiki-Seiten, index.md, log.md
  │         └─────────────────── pending.md listet offene Quellen (stündlich)
  └───────────────────────────── Quelle in raw/ ablegen (Web Clipper, PDF, Datei)
```

1. **Capture (du):** Neue Quelle ablegen – Artikel per Obsidian Web Clipper
   (wird als `.md` + lokale Bilder gespeichert), PDF oder Notiz direkt in `raw/`.
2. **Inbox (automatisch):** Der Cron-Job `track-pending.sh` (stündlich) vergleicht
   `raw/` mit `.meta/ingested.txt` und schreibt neue, unverarbeitete Dateien als
   Checkboxen in `pending.md`. In Obsidian siehst du jederzeit, was wartet.
3. **Ingest (du + Agent):** Du startest den Agenten im Vault und sagst
   `Ingest alle offenen Punkte aus pending.md`. Der Agent liest die Quellen,
   extrahiert Entities, vergibt Confidence, schreibt/aktualisiert wiki-Seiten,
   `index.md` und `log.md`, und trägt die Dateinamen in `.meta/ingested.txt` ein –
   danach verschwinden sie automatisch aus `pending.md`.
4. **Pflege (periodisch):** `Führe Lint aus` findet Widersprüche, verwaiste Seiten
   und Stale Claims und heilt, was heilbar ist. Nach großen Sessions einen
   Digest anlegen lassen (Kristallisation).
5. **Autonom (optional):** Soll der Server ohne Zutun täglich um 03:15
   Lint + Digest fahren, installierst du deinen Agenten zusätzlich im Container
   und aktivierst es mit einem Befehl:

   ```bash
   # im Container (ggf. Docker/Komplett-Install nötig, z. B. opencode):
   curl -fsSL https://opencode.ai/install | bash
   touch /etc/secondbrain/autonomous        # aktiviert den täglichen Cron
   tail -f /var/log/secondbrain-maintain.log
   ```

   Ingest bleibt bewusst **manuell** – Kuratieren und Ausrichten soll am Menschen
   hängen (wie von Karpathy empfohlen); nur die Wartung (Lint/Digest) ist
   automatisierbar. Der Cron erkennt automatisch, welcher Agent installiert ist
   (opencode / claude / codex) und nutzt dessen Headless-Modus. Vom Agenten als
   root erzeugte Dateien werden danach wieder auf `syncthing:syncthing` umgestellt.

## Obsidian & Agenten produktiv nutzen

### Zugangsdaten (aus der Installation)

| Womit | Zugang |
|---|---|
| Syncthing-Web-UI (Server) | `http://<Container-IP>:8384` – User/Passwort wie im Install-Prompt gewählt |
| Web-UI-Passwort vergessen? | `pct exec <VMID> -- cat /root/setup.env` zeigt `SYNC_GUI_PASS=…`, ändern unter Web-UI → **Einstellungen → GUI** |
| Server-Device-ID | wird am Install-Ende ausgegeben, steht auch in `/root/DEVICE-SETUP.md` |
| Vault-Ordner am Server | `/srv/vaults/work` und `/srv/vaults/private` |
| In den Container | `pct enter <VMID>` (vom Proxmox-Host) |
| Setup-Log auf dem Host | `/root/secondbrain-setup-<VMID>.log` |

### Obsidian: Vault öffnen (einmalig je Gerät)

1. **Obsidian** installieren (desktop: <https://obsidian.md>, mobil: App-/Play-Store).
2. **„Ordner als Vault öffnen"** und den **synchronisierten Ordner** wählen
   (auf dem Gerät dort, wo Syncthing `work` ablegt).
3. Obsidian zeigt dann `raw/`, `wiki/`, `pending.md`, `index.md`, `log.md` –
   inkl. Suche, Mermaid-Diagramme, Backlinks. Alles Schreiben passiert lokal;
   Syncthing hält Server und andere Geräte automatisch aktuell.

Hinweis: Work- und Private-Vault öffnest du als **zwei getrennte Vaults** in Obsidian
("Work" und "Privat" als unterschiedliche Ordner/Fenster) – sie bleiben strikt getrennt.

### Der erste Ingest (Schnellstart)

1. **Quelle ablegen:** Artikel per **Obsidian Web Clipper** (Browser-Erweiterung)
   als Markdown in `raw/` speichern, oder PDF/Datei in den `raw/`-Ordner ziehen.
2. **Warten:** `track-pending.sh` (stündlich) listet die neue Datei als Checkbox
   in `pending.md` – in Obsidian direkt sichtbar.
3. **Agent starten** im Vault-Ordner (Terminal):

   ```bash
   cd <dein-syncthing-ordner>/work
   opencode        # oder: claude  /  codex
   ```

   und sagen: **„Ingest alle offenen Punkte aus pending.md."**
   Der Agent liest die Quellen, schreibt/aktualisiert `wiki/`-Seiten
   (inkl. Confidence + Relationships), aktualisiert `index.md` und `log.md`
   und trägt die Dateinamen in `.meta/ingested.txt` ein – danach verschwinden
   sie automatisch aus `pending.md`. Die neuen Seiten erscheinen in Obsidian
   nach dem nächsten Syncthing-Sync.
4. **Pflegen:** regelmäßig **„Führe Lint aus"** (Agent heilt Widersprüche,
   Orphans, Stale Claims) und nach großen Sessions einen **Digest** anlegen lassen.

### Agent direkt auf dem Server?

Auch möglich: `cd /srv/vaults/work && opencode` (per SSH bzw. `pct enter` in den
Container). Egal wo er läuft – der Vault ist über Syncthing immer auf demselben Stand.
Für Automatik (täglich 03:15 Lint+Digest) einen Agenten im Container installieren
und `/etc/secondbrain/autonomous` anlegen (Details siehe DEVICE-SETUP.md bzw. Schritt 5
im täglichen Workflow).

## Backups

Drei unabhängige Schichten:

1. **Syncthing "Staggered File Versioning"** (30 Tage, aktiviert) – gelöschte/überschriebene
   Dateien sind im Syncthing-Web-UI wiederherstellbar.
2. **Git-Auto-Commit** (alle 2h) je Vault – History ansehen mit
   `git -C /srv/vaults/work log --oneline`. Log: `/var/log/secondbrain-vault-git.log`.
3. **Proxmox-Backup** (Snapshot): Backup-Job unter *Datacenter → Backups* anlegen
   (wird von `secondbrain doctor <VMID>` geprüft) oder direkt auf dem Host:
   `secondbrain backup <VMID>` (bzw. `secondbrain backup <VMID> --storage <storage>`).

## Ressourcen-Empfehlung

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| leicht (nur wenige Quellen, kleines Wiki) | 1 | 1024 MB | 8 GB |
| Standard (empfohlen, wie Default) | 2 | 2048 MB | 16 GB |
| viele Quellen/PDFs + autonomer Agent | 2–4 | 4096 MB | 32 GB+ |

Der Installer-Default ist 2 vCPU / 2048 MB / 16 GB (`--onboot 1`, unprivileged,
`nesting=1,keyctl=1`). Der Disk-Bedarf wächst mit `raw/` (PDFs!), Git-Historie und
Syncthing-Versionen.

## Bekannte Stolpersteine

- **Storage-Auswahl**: Der Installer bevorzugt `lvmthin` → `zfspool` → `btrfs` →
  `dir` (nicht `local`) → `local`. `local` liegt auf der Host-Root-Platte und kann
  diese füllen – in der Storage-Auswahl wird Typ und freier Platz angezeigt.
- **Wenig Speicherplatz**: Ist die Disk größer als der freie Platz des Storages, zeigt
  der Installer eine Warnung mit Bestätigung (Thin-Provisioning kann funktionieren, der
  Container kann aber bei vollem Storage stoppen). Im nicht-interaktiven Modus erscheint
  die Warnung ohne Rückfrage; die Zusammenfassung enthält den Hinweis ebenfalls.
- **Zeitzone**: Der Container erhält die Zeitzone des Hosts (Fallback `Europe/Berlin`),
  z. B. `CT_TIMEZONE=Europe/Berlin`. Ungültige Werte werden abgelehnt; eine unbekannte
  Zone im Container führt nur zu einer Warnung.
- **Debian-Template**: Standard ist `debian-13-standard` (Syncthing 1.29, Config unter
  `~/.local/state/syncthing`), Fallback `debian-12-standard` (Syncthing 1.19, Config unter
  `~/.config/syncthing`). Mit `CT_TEMPLATE=debian-12` bzw. `debian-13` lässt sich die Wahl
  festlegen. Der Installer ermittelt den aktiven Config-Pfad über `syncthing serve --paths`
  und kommt mit beiden Varianten zurecht.
- **Firewall/Netz**: Web-UI `8384/tcp`, Syncthing-Sync `22000/tcp` (und `22000/udp` für QUIC,
  Discovery `21027/udp`). Ohne TLS ist die Web-UI nur für das LAN gedacht.
- **Statische IP**: nur mit CIDR (`192.168.1.50/24`); Gateway/Nameserver werden separat
  abgefragt. Bei DHCP werden Gateway/Nameserver nicht an `pct create` übergeben.
- **SSH-Key**: Der Pfad muss auf dem **Proxmox-Host** existieren (wird per `pct create
  --ssh-public-keys` gesetzt).
- **Unprivileged LXC**: Container läuft unprivilegiert; `/srv/vaults` gehört dem
  Systembenutzer `syncthing`. Git-Commits und Pending-Cron laufen aus Ownership-Gründen
  als `syncthing`, die optionale Wartung als root mit anschließendem `chown`.
- **Autonome Wartung**: `secondbrain agent enable <VMID>` aktiviert den täglichen
  Lint/Digest-Cron – nur sinnvoll, wenn im Container ein Agent (`opencode`, `claude` oder
  `codex`) installiert und angemeldet ist. `doctor` warnt, wenn die Wartung ohne Agent
  aktiv ist. Logs: `/var/log/secondbrain-maintain.log` (logrotiert).
- **Web-UI-TLS**: Standard ist HTTP nur im LAN. `secondbrain tls on <VMID>` schaltet
  selbstsigniertes HTTPS der Syncthing-Web-UI (Port 8384); Browser zeigen dann eine
  Zertifikatswarnung. `secondbrain info`/`status` zeigen die aktive URL an.

## Tests & Entwicklung

Zwei Mock-Harnesses testen die Scripts ohne echten Proxmox-Host:

```bash
bash harness/run.sh        # Outer-Installer (Mocks für pct/pvesm/pveam/whiptail/curl/ip)
bash harness/inner-run.sh  # Container-Setup in Sandbox (gemockte Syncthing-REST-API u. a.)
```

`harness/run.sh` (319 Prüfungen) deckt CLI/Flags, Validierung, Storage-/Template-Auswahl
(Debian 13/12, `CT_TEMPLATE`), Create- und Update-Pfade, Fehlerfälle, die interaktiven
whiptail-Dialoge (unter PTY) sowie die Host-CLI `secondbrain` ab: Auto-Erkennung,
Mehrdeutigkeit, gestoppter Container, Exit-Codes, Host-Speicher-/Backup-Job-Checks,
`info/pair/pending/rescan/passwd`, `device add/list/approve/remove`, `agent`, `tls`,
`backup` (vzdump) und `update` (Installer-Aufruf).
`harness/inner-run.sh` (244 Prüfungen) prüft Erstinstallation, Update-Idempotenz,
GUI-Login (Bcrypt `$2a$`), Folder-API, Scaffolding, Cron-Dateien, Zeitzone, Logrotation,
Version-Datei, `DEVICE-SETUP.md` sowie `secondbrain-ctl`: `status/doctor` (gesund +
Fehlerfall, JSON, Host-Hinweise, Login-Hinweis), `info`, `pair`, `passwd`, `pending`,
`rescan`, `device`-Befehle, `agent` und `tls`.

ShellCheck (`.github/workflows/shellcheck.yml`) prüft `install-obsidian-llm-wiki.sh`,
`setup-inner.sh`, `secondbrain-cli.sh`, `secondbrain-ctl.sh` und die Harness-Scripts bei
jedem Push.

## Änderungen in v3.2.0 (Alltag, Pairing & Betrieb)

- **Host-CLI erweitert** (`secondbrain-cli.sh` → `/usr/local/bin/secondbrain`, v2.0.1):
  `info`, `pair`, `passwd`, `pending`, `rescan`, `device list/add/approve/remove`,
  `agent status|enable|disable`, `tls status|on|off`, `backup`, `update`, `--json`,
  `--vmid` / `SECONDBRAIN_VMID`; `run_ctl` prüft den Helfer ohne zusätzlichen `pct exec`
  (schneller auf belasteten Hosts) und reicht Host-Checks per `env` in den Container.
- **Container-Helfer als eigene Datei** (`secondbrain-ctl.sh`, v2.0.0, shellcheck-geprüft):
  vom Installer nach `/usr/local/bin/secondbrain-ctl` gepusht statt im `setup-inner.sh`-
  Heredoc; neue Befehle `info`, `passwd`, `pending`, `rescan`, `pair`, `device …`,
  `agent …`, `tls …` sowie `--json` für `status`/`doctor`.
- **Geräte-Pairing**: `device add`/`approve` mit Pflicht-`--vault work|private|both`
  (Schutz vor versehentlicher Private-Freigabe), Pending-Adresse wird übernommen,
  Konfiguration wird zurückgelesen und verifiziert; `device remove` bereinigt Gerät und
  Ordner; `device list` zeigt Geräte + ausstehende Anfragen inkl. Approve-Befehl.
- **Passwort & Info**: `secondbrain passwd` generiert/übernimmt ein neues Web-UI-Passwort,
  verifiziert den Login und aktualisiert `/root/setup.env` (Rechte 600); `doctor` weist
  bei Login-Fehler auf ein evtl. in der Web-UI geändertes Passwort hin.
- **Host-Speicher & Backup**: `status`/`doctor` prüfen die Belegung des CT-Storages via
  `pvesm status` und warnen ab 90 % (Thin-Pool); `doctor` prüft, ob ein Proxmox-Backup-Job
  den Container erfasst; `secondbrain backup <VMID>` startet `vzdump` (snapshot, zstd).
- **Automation**: `secondbrain agent status|enable|disable`; `doctor`/`status` warnen,
  wenn autonome Wartung ohne installierten Agenten aktiv ist; Logrotation für
  `/var/log/secondbrain-*.log` (`/etc/logrotate.d/secondbrain`, Paket `logrotate`).
- **TLS**: `secondbrain tls on|off|status` schaltet die Syncthing-Web-UI auf
  selbstsigniertes HTTPS um (per Config-`PATCH` mit `useTLS`, ohne Passwort-Hash
  anzufassen); `info`/`status`/`pair` zeigen die aktive URL. Die Login-Prüfung
  akzeptiert nur Anmeldungen mit `Set-Cookie: sessionid-…` (Syncthing 1.29 liefert bei
  falschem Passwort HTTP 200 statt 401 wie in 1.19).
- **Pending/Rescan**: `secondbrain pending` führt `track-pending.sh` sofort aus und listet
  offene Quellen; `secondbrain rescan` stößt den Syncthing-Rescan beider Vaults an.
- **Debian 13 als Default**: Template-Wahl `debian-13` → `debian-12` (vorher umgekehrt);
  `CT_TEMPLATE=auto|debian-13|debian-12` (ungültige Werte werden abgelehnt).
- **Version & Update**: Installer schreibt `/etc/secondbrain/version` (in `info`/`status`/
  `doctor` sichtbar); `secondbrain update <VMID>` lädt den Installer und führt
  `--update <VMID> --non-interactive` aus.
- **Doku & Tests**: README, `DEVICE-SETUP.md`, ShellCheck-Workflow um `secondbrain-ctl.sh`
  erweitert; Outer-Harness **319/319**, Inner-Harness **244/244**.

## Änderungen in v3.1.0 (Komfort & Diagnose)

- **Host-CLI `secondbrain`** (`secondbrain-cli.sh` → `/usr/local/bin/secondbrain`):
  `secondbrain status [VMID]` und `secondbrain doctor [VMID]` mit automatischer
  Container-Erkennung über die `pct`-Description; fremde Dateien gleichen Namens werden
  nach `secondbrain.bak` gesichert; bei fehlendem Helfer Hinweis auf `--update`
- **Container-Helfer `secondbrain-ctl`** (von `setup-inner.sh` geschrieben): Dienste,
  Syncthing-API/Version/Device-ID, Web-UI-Login, Folder-Status inkl. Fehler,
  Automation-Dateien, Speicher, Vault-/Git-/Pending-Status; `[ OK ]`/`[WARN]`/`[FAIL]`
  und Exit-Code 1 bei mindestens einem FAIL
- **Zeitzone vom Host**: `timedatectl`-Abfrage (Fallback `/etc/timezone`), optional
  `CT_TIMEZONE`; im Container per `timedatectl set-timezone` bzw. Symlink-Fallback,
  Cron-Neustart, Warnung bei unbekannter Zone; Update setzt sie erneut; DEVICE-SETUP
  und Zusammenfassung zeigen die Zeitzone
- **Speicherwarnung**: wenn die angefragte Disk größer als der freie Storage-Platz ist,
  interaktive Warnung mit Bestätigung („Nein“ → zurück zur Storage-/Disk-Auswahl),
  non-interaktiv `[WARN]` + Hinweis in der Zusammenfassung (Thin-Provisioning)
- **Hilfe/Doku**: `--help` nennt `CT_TIMEZONE` und die Status-Befehle; ShellCheck-Workflow
  prüft `secondbrain-cli.sh`; Harnesses auf 222 (Outer) und 129 (Inner) Prüfungen erweitert

## Änderungen in v3.0.1 (Bug- & UI-Fixes)

- Eingebettetes Base64-Setup entfernt → separates, lesbares `setup-inner.sh` (der alte
  sichtbare `INNER_BLOCK` war veraltet gegenüber dem Base64-Block)
- `pct create`: `--onboot 1` und `--features nesting=1,keyctl=1` ergänzt; kein doppeltes
  `create`-Argument mehr; Fehlerpfad räumt nur tatsächlich angelegte Teil-Container auf
- Storage-Auswahl: Thin-Pools vor `dir`/`local`; Menü mit Typ und freiem Platz;
  kein stilles Ausweichen auf die Host-Root-Platte
- Disk-Größen-Parsing: `512M`/`2G` werden sauber abgelehnt statt zu 512/2 GB zu werden
- Template: architektur-abhängig, Debian 12 bevorzugt, 13 als Fallback, vorhandene
  Templates werden erkannt
- Syncthing-Folder per REST: JSON korrigiert (Versioning-Params als Strings, gültige
  jq-Keys, `label`-Variable umbenannt) – vorher schlug die Folder-Anlage fehl
- Web-UI-Login: Passwort wird als Klartext an die Syncthing-Config-API übergeben und von
  Syncthing gehasht (Syncthing 1.19 hasht einen übergebenen Bcrypt-Hash sonst erneut →
  Login unmöglich); Login-Check gegen `GET /` statt `/rest/system/status` (dort blockt
  Syncthing ohne CSRF-Token mit 403); GUI-Konfiguration wird nach dem PUT zurückgelesen
  und bei leerer Antwort (Listener-Neustart) wiederholt
- Debian-13/Syncthing-1.29-Kompatibilität: Config-Pfad wird dynamisch ermittelt
- Update-Modus (`--update`) mit Idempotenz: keine Überschreibung von Vault-Inhalten,
  Zugangsdaten oder Folder-IDs; Git-Init committet nur neue Repos
- Cronjobs für Git-Commit und Pending-Inbox laufen als User `syncthing` (keine
  Ownership-Konflikte); `/etc/secondbrain` wird angelegt
- Nicht-interaktiver Modus, `--debug`, `--help`, ERR-Trap mit Phase/Zeile/Befehl,
  Logfile auf dem Host und Diagnose bei Fehlern
- UI: mehrzeilige Dialogtexte (echte Zeilenumbrüche), Sofort-Validierung mit
  erneuter Abfrage statt Abbruch, Passwort-Wiederholung, Storage-Menü,
  Zusammenfassung vor dem Anlegen, generiertes Passwort am Ende sichtbar
- DEVICE-SETUP.md mit Update-Hinweis, Rechte `600`, enthält CT-ID und IP

## Lizenz & Danksagungen

**Lizenz:** MIT (siehe [LICENSE](LICENSE)). Copyright © 2026 HatchetMan111.

**Idee & Muster:** Dieses Projekt implementiert das *LLM-Wiki-Pattern* von
**Andrej Karpathy** – veröffentlicht als öffentliches Gist
(["LLM Wiki"](https://gist.github.com/karpathy/442a6bf555914e8939891c11519de94f)).
Das Gist beschreibt die Idee (drei Ebenen: raw sources / wiki / schema; Operationen:
Ingest, Query, Lint; Index & Log). Dieses Repo setzt das Muster für Proxmox + Syncthing +
Obsidian um. Karpathys Gist steht unter keiner expliziten Lizenz; wir übernehmen keinen
Text, sondern referenzieren das Pattern und verdanken ihm die Architektur.

**v2-Erweiterungen:** Das Schema übernimmt zudem Mechanismen aus
**rohitg00s "LLM Wiki v2"** (["LLM Wiki v2"](https://gist.github.com/rohitg00/2067ab416f7bbe447c1977edaaa681e2),
Confidence-Scoring, Supersession, Self-Healing-Lint, Typed Relationships,
Privacy-Filter, Digest), das die Erfahrungen aus
[agentmemory](https://github.com/rohitg00/agentmemory) dokumentiert.
Auch dieses Gist steht ohne explizite Lizenz – wir übernehmen keine Texte,
sondern setzen die Ideen als eigene Schema-Regeln um.

**Script-Stil:** Der Installer folgt dem Stil der Proxmox-Community-Install-Scripts
([community-scripts](https://github.com/community-scripts/ProxmoxVE) / ursprünglich tteck).

**KI-Agenten:** Als Wiki-Maintainer kommen beliebige AGENTS.md-/CLAUDE.md-fähige
Agenten in Frage, z. B. [OpenCode](https://opencode.ai) (open-source),
[Claude Code](https://docs.anthropic.com/en/docs/claude-code) oder
[OpenAI Codex](https://developers.openai.com/codex/). Die Schema-Dateien in
den Vaults legen fest, wie sie arbeiten.

**Obsidian & Syncthing** sind unabhängige Open-Source-Projekte:
[obsidian.md](https://obsidian.md) · [syncthing.net](https://syncthing.net)

---

*Dieses Projekt ist nicht mit Obsidian, Syncthing, Proxmox oder Andrej Karpathy verbunden
oder von diesen gesponsert. Alle Markennamen gehören ihren jeweiligen Inhabern.*
