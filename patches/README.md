# Patches für zai-org/ZCode v3.17.2

Der Installer klont upstream **exakt** `v3.17.2` und wendet danach diese fünf
Patches an (`git apply`, direkt nach dem Clone). Sie beheben Fehler, ohne
die der Web-Modus nicht benutzbar ist – die ersten drei wurden reproduziert und nach
dem Fix im echten Browser (Playwright, LAN-IP **und** `127.0.0.1`) gegengeprüft;
0004 ist für den HTTPS-/iOS-Betrieb (Caddy-Proxy + iPhone Safari/ZCodeConnect).

Reihenfolge ist relevant; die Dateien werden alphabetisch angewendet.

## 0001-local-project-host.patch

**Symptom:** Ordner-Dialog zeigt „Failed to get system info“, „Create project“
scheitert, Chat-Senden scheitert mit einer Meldung zum Projekt-Kontext.

**Ursache:** `createServerHostServices()` speichert Projekte im Standalone-Web-
Server unter der synthetischen Host-ID `remote:server:<serverId>`. Die Web-UI
sendet aber immer `hostId: "local"`. Ergebnis:

- `project.host-offline` → Verzeichnisliste/System-Info schlägt fehl
- `project.host-immutable` → Projekt anlegen schlägt fehl
- `project.remote-project-required` → Draft-Session/Senden schlägt fehl

**Fix:** Neue Option `localProjectHost` (nutzt `"local"` als
`projectStorageHostId`); `packages/server/src/entry-http.ts` setzt sie.

## 0002-insecure-context-crypto.patch

**Symptom:** Senden im LAN (`http://<IP>:8090`) scheitert mit „Failed to send.
Try again later.“; Details: „草稿会话创建失败，请重试“. Auf
`http://127.0.0.1:8090` funktioniert dasselbe.

**Ursache:** `http://<IP>` ist kein *Secure Context*. Dort ist
`crypto.randomUUID` im Browser `undefined`; der Composer/Command-Pfad ruft es
ungeschützt auf, wodurch die Draft-Session schon clientseitig scheitert.

**Fix:** `packages/web/src/insecureContextCryptoPolyfill.ts` definiert
`crypto.randomUUID` aus `getRandomValues` (auch unsicher verfügbar) und wird als
erstes Modul in `packages/web/src/main.tsx` geladen.

> `crypto.subtle` ist nicht polyfillbar. Anhang-Upload/-Einfügen braucht deshalb
> weiterhin HTTPS oder `localhost` (SSH-Tunnel). Siehe Haupt-README.

## 0003-create-directory.patch

**Symptom:** Es gibt im Ordner-Dialog keine Möglichkeit, einen Ordner anzulegen –
also auch kein Projekt, wenn im Container noch kein passender Ordner existiert.

**Fix:**

- `IProjectService.createDirectory({ hostId?, path, name })` (eine Ebene,
  `EEXIST` → `project.directory-exists`, keine Pfad-Separatoren/`..`)
- Implementierung in `createProjectService` (+ Weiterleitung in
  `bindRemoteProjectIdentities`, Read-only-Fehler im Legacy-Service)
- „New folder“-Button + Inline-Formular in `DirectoryBrowser`, verdrahtet über
  `useProjectDirectoryServices` (Projekt-Editor, Remote-Folder-Auswahl) und
  `Root.tsx`
- i18n: `en-US`, `zh-CN` (`directoryBrowser.newFolder*`)

Der Dialog springt nach dem Anlegen direkt in den neuen Ordner, damit „Choose
folder“ keine zweite Suche braucht. Ein doppelter Name wird abgelehnt statt
still wiederverwendet.

## 0004-ios-https.patch

**Symptom:** Hinter einem TLS-terminierenden Reverse-Proxy (Caddy, `--https`
des Installers) läuft die Web-UI auf dem iPhone nur eingeschränkt: Das
Token-Cookie wird ohne `Secure`-Flag gesetzt, iOS Safari zoomt beim Tippen
ins Chat-Feld automatisch herein (Schrift < 16px), und der Start über
„Zum Home-Bildschirm" verhält sich nicht wie eine Web-App.

**Ursachen:**

- `hasValidLiteToken()` setzt das Cookie immer als
  `Path=/; HttpOnly; SameSite=Lax` – über HTTPS fehlt `Secure`, d. h. das
  Cookie würde auch über Klartext-HTTP gesendet (und WKWebView-Apps wie
  ZCodeConnect behandeln es nicht als reines HTTPS-Cookie).
- Der Node-Server sieht hinter Caddy nur `http://127.0.0.1` – ob die
  ursprüngliche Anfrage per HTTPS kam, steht nur im `X-Forwarded-Proto`-Header,
  den Caddy automatisch setzt.
- `packages/web/index.html` hatte kein `viewport-fit=cover`, keine
  Apple-Web-App-Metas und kein Manifest; Eingabefelder sind in der UI
  kleiner als 16px (iOS-Auto-Zoom).

**Fix:**

- `isSecureLiteRequest(c)` in `packages/server/src/http.ts`: `Secure` wird
  gesetzt, wenn die Request-URL `https://` ist **oder** `X-Forwarded-Proto`
  auf `https` zeigt (erster Eintrag bei Komma-Listen). Reines HTTP-LAN bleibt
  unverändert (kein `Secure`, Cookie funktioniert weiter).
- `packages/web/index.html`: `viewport-fit=cover`,
  `apple-mobile-web-app-capable`/`mobile-web-app-capable`,
  `apple-mobile-web-app-status-bar-style`, `apple-mobile-web-app-title`,
  Manifest-Link + `apple-touch-icon`; CSS: `overscroll-behavior: none` und
  auf Touch-Geräten (`pointer: coarse`) 16px-Mindestschrift für
  `input`/`textarea`/`select` gegen den iOS-Fokus-Zoom.
- `packages/web/public/manifest.json` (neu): minimaler Web-App-Manifest
  (`display: standalone`, Theme-Farben) für „Zum Home-Bildschirm".

Die WebSocket-URL der UI ist bereits protokollbewusst (`wss://` bei
HTTPS-Seiten) – über den Caddy-Proxy terminiert der Upgrade dann auf `wss`.
Der Installer verifiziert das (101 über HTTPS) und prüft die Patch-Marker
`isSecureLiteRequest` / `viewport-fit=cover` wie bei den anderen Patches.

## 0005-mobile-sidebar.patch

**Symptom:** Auf dem iPhone (Safari wie ZCodeConnect) steht die linke Sidebar
(„New task"/Aufgabenliste, mind. 264px breit) immer offen – bei ~390px
Display bleiben nur ~126px für den Chat: tippen und absenden ist praktisch
unmöglich. Ein-/Ausblend-Button fehlt im Web-Modus komplett.

**Ursachen:**

- `useAppPanels` initialisiert `isSidebarVisible` hart mit `true`. Die
  vorhandene Auto-Einklapp-Logik in `WorkspaceShellLayout` läuft nur im
  Fenster-Resize-Handler (debounced), **nicht** beim ersten Laden.
- In `DesktopTopOverlay` wird der PanelLeft-Toggle nur für macOS
  (`isMacDesktop`) und Windows/Linux-Caption-Areas gerendert; im Web-Modus
  (`isDesktop` falsch) gibt es gar keinen Button, um die Sidebar zu steuern.

**Fix:**

- `packages/ui/src/hooks/useAppPanels.ts`: Lazy Initializer –
  `window.innerWidth >= 768` entscheidet den Startwert (Desktop unverändert
  offen, Handy startet eingeklappt; bei fehlendem `window` offen).
- `packages/ui/src/DesktopTopOverlay.tsx`: zusätzlicher Toggle-Button
  (`testId="web-sidebar-toggle"`) für den Fall, dass weder macOS- noch
  Custom-Caption-Zweig greift (Web/Mobile) – Sidebar lässt sich damit
  jederzeit ein-/ausblenden.

Der Installer prüft die Marker `window.innerWidth >= 768` und
`web-sidebar-toggle` wie bei den anderen Patches.

## Patch erneuern (neue ZCODE_VERSION)

```bash
git clone --depth 1 --branch v<NEUE_VERSION> https://github.com/zai-org/ZCode.git /tmp/zcode-upstream
cd /tmp/zcode-upstream
for p in /pfad/zu/ZCodeAI-Server/patches/*.patch; do git apply "$p"; done   # Konflikte hier lösen
# Änderungen anpassen, dann:
git diff -- <betroffene Pfade> > /pfad/zu/ZCodeAI-Server/patches/000X-....patch
```

Der Installer prüft nach dem Anwenden Marker-Strings in den Zieldateien und
bricht bei einem nicht passenden Patch mit Exit 11 ab – statt eine halb
gepatchte, kaputte UI auszuliefern.
