# ⚡ ZCode AI Server – Proxmox-Installer (echtes ZCode-Harness)

Das **echte ZCode-Harness** (das Open-Source-Repo [zai-org/ZCode](https://github.com/zai-org/ZCode), Apache 2.0) als **Server-Anwendung** auf Proxmox VE – installiert mit einem Einzeiler im Stil der [Proxmox VE Community Scripts](https://community-scripts.github.io/ProxmoxVE).

**Kein API-Key nötig:** der Modell-Zugang läuft über den **Z.ai-Konto-Login** direkt im Web-UI („Connect to Z.ai"), wie in der Desktop-App. Der LAN-Zugriff ist per **Access-Token** geschützt, den der Installer ausgibt.

**Optional mit HTTPS** (`--https`, eingebauter Caddy-Reverse-Proxy): nötig, damit die Web-UI auch auf dem **iPhone (Safari)** und in **ZCodeConnect** (iOS-App, WKWebView) läuft – iOS verlangt für Web-Apps vertrauenswürdiges HTTPS + `wss://`, und nur im Secure Context gehen Datei-Anhänge, Clipboard & Co. Der Installer prüft den kompletten HTTPS-Stack (UI + API + WebSocket) selbst mit.

> Was das ist: die Agent-CLI des offiziellen ZCode-Repos im Web-Server-Modus
> (`zcode --web --host 0.0.0.0`) – dasselbe Harness wie in der Desktop-App
> (Agent, Terminal, Git, Datei-Tools), nur mit Browser-UI. Die CLI wird im
> LXC aus dem gepinnten Tag gebaut (Node 24 + pnpm, gefiltert ohne
> Desktop/Electron-Ballast) und als systemd-Service betrieben.
>
> Historie: `legacy/` enthält die frühere selbst gebaute Agent-Web-App
> (Klon-Experiment) – ersetzt durch dieses echte Harness.

---

## 🚀 Installation (auf dem Proxmox-Host als root)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ZCodeAI-Server/main/install/zcode-ai-server.sh)"
```

Das Script:

- nimmt die **nächste freie CT-ID ab 200** (bzw. `--id N`)
- erstellt einen **unprivilegierten LXC** (`zcode-ai-server`, Debian 12, **4 vCPU / 8 GB RAM / 32 GB Disk**, `onboot=1`)
- installiert Node 24.14.0 (offizielles Binary + SHA256-Prüfung) und klont `zai-org/ZCode` @ **v3.17.2**
- wendet die **Web-Modus-Patches** aus `patches/` an (Ordner anlegen, Projekt-Host, Senden im LAN) – schlägt ein Patch fehl, bricht der Installer ab
- baut die CLI-Dist im Container (gefilterte Workspace-Install **ohne Electron**) – dauert ~10–20 min
- richtet den **systemd-Service** ein (`Restart=always`, reboot-sicher, fixer Access-Token)
- prüft selbst: Service aktiv, `index.html` wird ausgeliefert, API nur mit Token
  (`/api/server-info` → 200 + `workspaces`, ohne Token → 401) und
  WebSocket-Handshake `/ws` → 101
- gibt die **fertige URL inkl. `?token=…`** aus

**Optionen** (hinter dem schließenden Anführungszeichen anhängen):

```bash
... " --id 210 --port 8090 --memory 16384 --rootfs 64 --ip 192.168.1.50/24 --gateway 192.168.1.1
```

**Mit HTTPS** (für iPhone Safari / ZCodeConnect) – drei Modi, `--https` allein genügt für den LAN-Modus:

```bash
# LAN mit Caddy-eigener CA auf https://<CT-IP>:8443 (iPhone muss die CA einmal vertrauen, s. u.)
... " --https

# Öffentliche Domain mit automatischem Let's-Encrypt-Zertifikat (DNS → CT, Ports 80+443 offen)
... " --https --domain zcode.example.de

# Eigenes Zertifikat (Dateien auf dem Proxmox-Host) – z. B. fürs Heimnetz mit interner CA
... " --https --tls-cert /etc/ssl/zcode.crt --tls-key /etc/ssl/zcode.key
```

Mit `--https` bindet das Backend nur noch auf `127.0.0.1` im Container, der einzige Eingang ist Caddy. Wer zusätzlich das alte `http://<IP>:8090` offen halten will, nimmt `--http-lan` dazu. Details: Abschnitt [HTTPS-Modus](#-https-modus-iphone-safari--zcodeconnect) unten.

## 🔑 Erste Schritte (ohne API-Key)

1. Die ausgegebene URL öffnen: `http://<CT-IP>:8090/?token=<ACCESS-TOKEN>`
2. **„Connect to Z.ai"** wählen und mit dem Z.ai-Konto anmelden (wie in der Desktop-App; alternativ „Use API key")
3. Projekt anlegen: **„Select project" → „Create project" → „Choose folder"**
   – im Ordner-Dialog gibt es **„New folder"**: Ordner direkt im Browser anlegen,
   der Dialog springt hinein, danach „Choose folder" bestätigen
   (der Dialog startet im Container-Home `/opt/zcode-ai`; dort liegt
   `workspaces/default` als fertiger Startordner)
4. Aufgabe beschreiben – der Agent läuft im Container, UI im Browser

Der Access-Token liegt im Container unter `/opt/zcode-ai/data/access-token` (chmod 600), bleibt über Updates und Reboots stabil und schützt die API/WebSocket-Schicht. Ohne gültigen Token lädt zwar die Seite, aber die Agent-Kommunikation ist blockiert (`/api/server-info` → 401).

### LAN über `http://<IP>` = kein „sicherer Kontext"

Chat, Agent, Projekt- und Ordnerverwaltung funktionieren normal. Was **nicht**
geht: Browser-Funktionen, die einen Secure Context verlangen – konkret
Datei-Anhänge (Upload/Einfügen), weil `crypto.subtle` fehlt. Zwei Wege:

- **HTTPS-Modus des Installers** (`--https`, Caddy im Container – siehe nächster Abschnitt), oder
- **SSH-Tunnel** vom eigenen Rechner (dann ist `localhost` Secure Context):
  `ssh -N -L 8090:<CT-IP>:8090 root@<PROXMOX-IP>` und
  `http://localhost:8090/?token=<TOKEN>` öffnen

`crypto.randomUUID` (nötig fürs Senden) wird vom Patch auch ohne HTTPS
bereitgestellt – deshalb funktioniert Chatten im LAN trotzdem.

## 🔐 HTTPS-Modus (iPhone Safari & ZCodeConnect)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ZCodeAI-Server/main/install/zcode-ai-server.sh)" --https
```

Der Installer installiert zusätzlich [Caddy](https://caddyserver.com) (gepinnte Version + SHA256-Prüfung) im Container. Caddy terminiert TLS und reicht alles – Seite, API und WebSocket-Upgrades (`/ws` wird zu `wss://`) – ans Backend auf `127.0.0.1` durch. Das Backend ist dann von außen **nicht** mehr direkt erreichbar. Drei TLS-Modi:

| Modus | So geht's | Zertifikat | Fürs iPhone nötig |
| --- | --- | --- | --- |
| **LAN-CA** (Default) | `--https` | Caddy-eigene CA für CT-IP + Hostname, Port **8443** | CA-Profil einmalig installieren + vertrauen (Schritte unten) |
| **Domain/ACME** | `--https --domain zcode.example.de` | Let's Encrypt automatisch, Port **443** | nichts – öffentlich vertrauenswürdig |
| **Eigenes Zertifikat** | `--https --tls-cert DATEI --tls-key DATEI` | dein Zertifikat (Dateien auf dem Proxmox-Host) | nur wenn deine CA privat ist: diese einmal vertrauen |

Optionen: `--https-port N` (Default 443 im Domain-Modus, sonst 8443), `--domain NAME`, `--tls-cert/--tls-key`, `--http-lan` (zusätzlich `http://<IP>:<PORT>` offen halten). Wichtig: `--update` übernimmt den HTTPS-Modus aus dem Container, wenn im Aufruf **keine** HTTPS-Option steht; mit Optionen gilt der neue Aufruf.

### 📱 iPhone: ZCode in Safari öffnen

1. Installer-Zusammenfassung zeigt die `https://…/?token=…`-URL – diese URL (mit Token!) im **Safari** öffnen.
2. Im **LAN-CA-Modus** warnt Safari zuerst („Nicht sicher"/Zertifikat unbekannt) – das ist der Punkt, wo die Caddy-CA einmal aufs iPhone muss:
   ```bash
   pct exec <CT-ID> -- cat /root/.local/share/caddy/pki/authorities/local/root.crt > caddy-root.crt
   ```
   Die Datei aufs iPhone übertragen (AirDrop/Mail/Dateien-App), tippen → Profil installieren, danach **Einstellungen → Allgemein → Info → Zertifikatvertrauens-Einstellungen** und dort die neue CA auf „voll vertraut" stellen. Danach lädt Safari die Seite ohne Warnung.
3. Im **Domain-Modus** ist nichts davon nötig – Safari vertraut Let's Encrypt ab Werk.

### 📲 ZCodeConnect (iOS-App)

In der App als Server-URL die **HTTPS-URL inkl. `?token=<ACCESS-TOKEN>`** aus der Installer-Zusammenfassung eintragen (nicht `http://`). Die App ist eine WebView (WKWebView) und verhält sich wie Safari: Im LAN-CA-Modus muss die Caddy-CA wie oben im iOS-Profil installiert **und** unter „Zertifikatvertrauens-Einstellungen" aktiviert sein, sonst verweigert die WebView den TLS-Handshake. Mit Domain-Zertifikat läuft sie ohne Zusatzschritte.

Was der HTTPS-Modus auf dem iPhone konkret repariert:

- **Secure Context:** `crypto.subtle` (Anhänge), Clipboard und Kamera-/Dateizugriff funktionieren.
- **WebSocket:** Die UI baut die URL protokollbewusst (`wss://` bei HTTPS-Seiten) – über Caddy kommt der Upgrade sauber durch (der Installer prüft 101).
- **Session-Cookie:** Das Token-Cookie bekommt hinter dem Proxy das `Secure`-Flag (Patch 0004) – iOS sendet es nur noch über TLS.
- **Layout:** `viewport-fit=cover` + 16px-Mindestschrift in Eingabefeldern auf Touch-Geräten – kein Auto-Zoom beim Tippen ins Chat-Feld, kein Sprung unter Notch/Dynamic Island; „Zum Home-Bildschirm" startet als Standalone-Web-App.

## 🖥️ Zweite (und weitere) Instanz aufsetzen

Jede Instanz ist ein eigener Container mit eigener CT-ID, IP, eigenem Access-Token, eigenen Workspaces und (mit `--https`) eigener Caddy-CA – nichts wird zwischen Instanzen geteilt oder überschrieben.

**Einfachster Weg:** den Einzeiler ein zweites Mal laufen lassen (ohne `--force`). Existiert `zcode-ai-server` schon, legt der Installer die neue Instanz automatisch als `zcode-ai-server-2` an (weiter: `-3`, `-4`, …):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ZCodeAI-Server/main/install/zcode-ai-server.sh)" --https
```

**Mit eigenem Namen** (`--instance NAME` → Hostname `zcode-ai-server-NAME`, wird auf Kleinbuchstaben/`a-z0-9-` bereinigt; alternativ freier `--hostname NAME`):

```bash
... " --instance kunde2 --https
... " --instance kunde2 --memory 4096 --cores 2
```

**Verwalten:** `--update`, `--status` und `--uninstall` sprechen genau die Instanz an, die per `--instance`/`--hostname`/`--id <CT-ID>` gewählt wird:

```bash
... " --instance kunde2 --status      # nur diese Instanz
... " --status                        # ohne Auswahl: Status aller Instanzen
... " --instance kunde2 --update
... " --instance kunde2 --uninstall
```

Ohne Auswahl und mit mehreren Instanzen fordern `--update`/`--uninstall` eine gezielte Wahl (`--instance` oder `--id`) und listen die vorhandenen Instanzen – damit nichts versehentlich im falschen Container passiert. `--force` löscht nur weiterhin den Container mit *genau* dem gewählten Hostnamen.

> Ressourcen: Jede Instanz belegt die vollen Container-Ressourcen (Default 4 vCPU / 8 GB / 32 GB). Für weitere Instanzen `--cores`/`--memory`/`--rootfs` entsprechend kleiner wählen. Im Domain-Modus braucht jede Instanz ihre eigene Domain (eigenes Let's-Encrypt-Zertifikat).

## 🩹 Was die Patches beheben

Der Installer klont upstream `v3.17.2` unverändert und wendet danach
`patches/0001`–`0005` an (Details: [`patches/README.md`](patches/README.md)):

| Patch | Vorher (im Browser reproduziert) |
| --- | --- |
| `0001-local-project-host` | „Failed to get system info", Projekt anlegen scheitert (`project.host-offline`/`host-immutable`) |
| `0002-insecure-context-crypto` | LAN: „Failed to send. Try again later." (Draft-Session scheitert an fehlendem `crypto.randomUUID`) |
| `0003-create-directory` | Kein Weg, im Ordner-Dialog einen Ordner anzulegen |
| `0004-ios-https` | Token-Cookie ohne `Secure`-Flag hinter HTTPS-Proxy; iOS-Safari zoomt beim Tippen ins Chat-Feld, Home-Screen-Start ohne Standalone-Verhalten |
| `0005-mobile-sidebar` | Linke Sidebar (≥264px) verdeckt auf dem iPhone den Chat – Eingabefeld/Senden unbenutzbar; kein Ein-/Ausblend-Button im Web-Modus |

Der Installer prüft nach dem Anwenden Marker in den Zieldateien und bricht bei
einem nicht passenden Patch mit Exit 11 ab, statt eine kaputte UI auszuliefern.

## 🔧 Verwaltung

```bash
# Status (Container, Service, Web-Stack-Probe: UI/API/WebSocket, Harness-Version, Token-URL)
... " --status

# Update: Harness für die gepinnte Version neu bauen – Workspaces/Daten/Token bleiben
# (neue ZCode-Version: ZCODE_VERSION oben im Installer ändern, dann --update)
... " --update

# Deinstall (Container stoppen + löschen, Rückfrage mit --yes überspringbar)
... " --uninstall

# Debug: komplettes bash -x-Trace (bei Fehlern wird zusätzlich die volle
# Fehlerkette mit Log-Tail + Container-Logs ausgegeben)
... " --debug
```

Exakt kopierbare Langform (Modus hinter dem schließenden Anführungszeichen):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ZCodeAI-Server/main/install/zcode-ai-server.sh)" --update
```

## 🧱 Architektur

```
Browser (LAN) ──http──▶ LXC "zcode-ai-server" (Debian 12, unprivileged, 4 vCPU/8 GB, onboot=1)
   optional: ──https──▶ Caddy-Reverse-Proxy (systemd: caddy.service, TLS-Terminierung,
                          wss-Upgrades) ──http──▶ 127.0.0.1:8090 (Backend nur lokal)
                          ├─ systemd: zcode-ai-server.service
                          │    ExecStart: /opt/node24/bin/node
                          │      /opt/zcode-ai/runtime/current/bin/zcode.mjs
                          │      --web --host 0.0.0.0 --port 8090
                          │      --workspace /opt/zcode-ai/workspaces --token <ACCESS-TOKEN>
                          ├─ /opt/zcode-ai/runtime  – gebaute Dist (web/, server/, agent/)
                          ├─ /opt/zcode-ai/src      – Clone zai-org/ZCode @ v3.17.2 + patches/
                          ├─ /opt/zcode-ai/data     – Sessions/Config + access-token
                          └─ /opt/zcode-ai/workspaces – Agent-Arbeitsverzeichnisse (default/ vorbereitet)
```

- **Quelle:** [zai-org/ZCode](https://github.com/zai-org/ZCode) (Apache 2.0), Tag `v3.17.2` gepinnt (`ZCODE_VERSION` oben im Installer)
- **HTTPS (optional):** Caddy 2.9.1 als systemd-Service im Container (`app/Caddyfile.template` + `app/caddy.service`), TLS per eigener CA (LAN), Let's Encrypt (`--domain`) oder eigenem Zertifikat (`--tls-cert/--tls-key`); gepinnte SHA256-Prüfung des Release-Tarballs
- **Patches:** `patches/*.patch` werden nach dem Clone per `git apply` eingespielt (siehe oben)
- **Build im CT:** `pnpm install --filter …` (ohne `@zcode/desktop` → kein Electron) + `tsc -p packages/shared` + `node scripts/build-zcode.mjs`
- **Runtime:** eigenes node_modules (inkl. `@lydell/node-pty-linux-x64`-Prebuilds), nur System-Node nötig
- **Reboot-sicher:** CT `onboot=1`, Service `Restart=always`, `After=network-online.target`
- **Sicherheit:** Agent läuft im unprivilegierten LXC; Token schützt API + WebSocket (statische Dateien sind ohne Token lesbar, sie enthalten keine Daten); Port nicht ohne Absicherung ins Internet exposen

## 🐞 Debugging

- Install-Fehler: der Installer gibt die **komplette Fehlerkette** aus (Zeile, Befehl, Exit-Code, Log-Tail, Container-Logs) und löscht den Container nicht – Inspektion per `pct enter <ID>`
- Build-Log im Container: `pct exec <ID> -- tail -n 100 /var/log/zcode-ai-setup.log`
- Service-Logs: `pct exec <ID> -- journalctl -u zcode-ai-server -f`
- Health (echte Checks, kein SPA-Fallback):
  - `curl -s -H "Authorization: Bearer $(pct exec <ID> -- cat /opt/zcode-ai/data/access-token)" http://<CT-IP>:8090/api/server-info`
  - ohne Token muss `401` kommen; WebSocket: `curl -i -H "Connection: Upgrade" -H "Upgrade: websocket" -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" "http://<CT-IP>:8090/ws?token=<TOKEN>"`
- Neustart mit vollem Trace: `... " --debug`

### Bekannte Stolpersteine

| Anzeige im UI | Ursache / Lösung |
| --- | --- |
| „Failed to get system info" | Alter Stand ohne Patch 0001 → `--update` ausführen |
| „Failed to send. Try again later." | Alter Stand ohne Patch 0002 (LAN-HTTP, `crypto.randomUUID` fehlt) → `--update` |
| Ordner-Dialog ohne „New folder" | Alter Stand ohne Patch 0003 → `--update` |
| „Provider authentication failed." | Kein/abgelaufener Z.ai-Login – im UI neu anmelden (kein Installer-Problem) |
| Anhänge lassen sich nicht hochladen/einfügen | `http://<IP>` ist kein Secure Context → Installer mit `--https` installieren oder SSH-Tunnel auf `localhost` (siehe oben) |
| Nach Reload ist kein Projekt ausgewählt | Der Composer zeigt „Select project" – Projekt einmal im Menü wählen |
| Service startet endlos neu, UI antwortet 000 (HTTPS-Modus) | Harness ruft beim Localhost-Start `xdg-open` auf – fehlte im CT → Crash-Loop (`spawn xdg-open ENOENT` im Journal). Fix im Installer (xdg-utils wird installiert); bei Altinstallationen: `pct exec <ID> -- apt-get install -y xdg-utils && pct exec <ID> -- systemctl restart zcode-ai-server` |
| Auf dem iPhone verdeckt die linke Sidebar den Chat / kein Panel-Button | Stand vor Patch 0005 → `--update` ausführen (Sidebar startet mobil eingeklappt, PanelLeft-Button oben links blendet sie ein/aus). Danach Safari-Tab komplett schließen und neu öffnen (Cache) |
| iPhone/Safari: Zertifikatswarnung oder Seite lädt nicht (LAN-CA-Modus) | Caddy-CA ist auf dem iPhone noch nicht vertraut → `root.crt` aus `/root/.local/share/caddy/pki/authorities/local/` übertragen, Profil installieren **und** in Einstellungen → Allgemein → Info → Zertifikatvertrauen aktivieren |
| ZCodeConnect lädt nicht / bleibt weiß | In der App muss die **https**-URL inkl. `?token=…` stehen (nicht `http://`). Im LAN-CA-Modus zusätzlich die Caddy-CA im iOS-Profil vertrauen (s. o.). Logs: `pct exec <ID> -- journalctl -u caddy -e` |
| Domain-Modus: Zertifikat kommt nicht, `--verify` meldet HTTPS-Fehler | DNS zeigt nicht auf den CT oder Port 80/443 ist aus dem Internet nicht erreichbar (Let's Encrypt braucht Port 80). Logs: `pct exec <ID> -- journalctl -u caddy -e` |
| `--update` fragt nach einer Auswahl / „Mehrere Instanzen" | Es laufen mehrere ZCodeAI-Server-CTs – gezielt mit `--instance NAME` oder `--id <CT-ID>` auswählen (die Meldung listet alle Instanzen) |
| Nach `--update` ist HTTPS weg | `--update` ohne HTTPS-Optionen übernimmt den Modus aus dem CT (Marker-Datei). Sobald eine HTTPS-Option im Aufruf steht, gilt der neue Aufruf; zum Abschalten explizit `--no-https` angeben (Caddy wird dann deaktiviert, HTTP-LAN wieder aktiv) |

## ⚠️ Haftung

Privates Hobby-Tool ohne Garantie. Der Agent kann Code im Container ausführen.
Nutzung des ZCode-Harness unterliegt den Z.ai-Nutzungsbedingungen (GLM-Plan/Konto).

## Lizenz

MIT für diese Installer-Repos-Dateien – das Harness selbst: Apache 2.0 ([zai-org/ZCode](https://github.com/zai-org/ZCode)). Siehe [LICENSE](LICENSE).
