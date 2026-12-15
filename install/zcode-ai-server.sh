#!/usr/bin/env bash
# =============================================================================
#  ⚡ ZCode AI Server – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/ZCodeAI-Server
#
#  Erstellt einen unprivilegierten LXC-Container und baut/installiert darin das
#  ECHTE ZCode-Harness (Open-Source-Repo zai-org/ZCode, Apache 2.0) im
#  Web-Server-Modus: Browser-UI fürs ganze LAN, Z.ai-Konto-Login im Web-UI
#  (KEIN API-Key nötig), LAN-Zugriff per Access-Token.
#  Optional mit --https (eingebauter Caddy-Reverse-Proxy, TLS-Terminierung vor
#  dem Backend): nötig für iPhone Safari / ZCodeConnect (WKWebView), weil iOS
#  Web-Apps nur über vertrauenswürdiges HTTPS + wss:// laufen.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ZCodeAI-Server/main/install/zcode-ai-server.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 210 --memory 16384 --port 8090
#
#  Update / Deinstall / Status / Debug:
#    ... " --update        |  ... " --uninstall  |  ... " --status  |  ... " --debug
#
#  Hinweis: Der erste Lauf klont und baut die Agent-CLI (Node 24, pnpm) im
#  Container – das dauert je nach Leitung ~10–20 Minuten. --update wiederholt
#  denselben Lauf für die gepinnte Version (Daten bleiben erhalten).
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
APP_NAME="zcode-ai-server"
REPO_OWNER="HatchetMan111"
REPO_NAME="ZCodeAI-Server"
REPO_BRANCH="main"
ZCODE_VERSION="3.17.2"      # gepinnter Tag des offiziellen Repos zai-org/ZCode
NODE_VERSION="24.14.0"      # vom Harness geforderte Node-Version (mise.toml) – NICHT die ZCode-Version!
CT_ID=""                    # leer = automatisch nächste freie ID ab ID_SCAN_START
ID_SCAN_START=200
CT_HOSTNAME="zcode-ai-server"
INSTANCE_NAME=""            # --instance NAME: Hostname wird zcode-ai-server-NAME (zweite Instanz)
HOSTNAME_EXPLICIT=false     # --hostname/--instance angegeben? (Auto-Suffix der 2. Instanz nur ohne explizite Wahl)
RESOLVED_CT_ID=""           # Ziel-CT aus resolve_target_ct (--update/--uninstall/--status)
CT_STORAGE="local-lvm"
CT_ROOTFS=32                # GB – Repo + node_modules + Dist + Workspaces
CT_CORES=4                  # Build im CT (vite/rolldown/tsc)
CT_MEMORY=8192              # MB – Build braucht Luft
CT_SWAP=0
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""               # nur bei statischer IP nötig, z. B. 192.168.1.1
CT_PASSWORD=""              # leer = automatisch generieren
PORT=8090                   # Web-UI-Port im Container (Backend, hinter Caddy nur lokal)
HTTPS_ENABLED=false         # --https: Caddy-Reverse-Proxy mit TLS vor dem Backend
HTTPS_PORT=""               # leer = 443 (Domain-Modus) bzw. 8443 (LAN/CA-Modus)
HTTPS_DOMAIN=""             # --domain: öffentliche Domain → Caddy holt Let's-Encrypt-Zertifikat
TLS_CERT=""                 # --tls-cert / --tls-key: eigenes Zertifikat (Dateien auf dem Proxmox-Host)
TLS_KEY=""
HTTP_LAN=false              # --http-lan: mit --https zusätzlich http://<IP>:PORT direkt aufs Backend
NO_HTTPS=false              # --no-https: HTTPS explizit ausschalten (Update deaktiviert dann Caddy)
HTTPS_FLAGS_GIVEN=false     # true, sobald eine HTTPS-Option kam (--update erbt sonst den CT-Zustand)
CADDY_VERSION="2.9.1"       # gepinnte Caddy-Version (GitHub-Release, SHA256 s. u.)
CADDY_SHA256="0542edbb5ce0d6987de6a37caa2bbc52a42445ec094fb9ba3e605534af5dd898"  # SHA256 des Release-Tarballs v2.9.1 (linux/amd64) – die checksums.txt des Releases passt NICHT zum ausgelieferten Tarball (beide Downloads identisch geprüft)
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar (Optionen
# hinter dem schließenden Anführungszeichen; der Installer erkennt sie via $0-Fallback)
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ZCodeAI-Server/main/install/zcode-ai-server.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerem TMP_DIR Exit-Code 1
    # zurück und überschreibt den eigentlichen Exit-Status des Scripts.
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

# Gibt bei Fehlern die KOMPLETTE Fehlerkette aus: Zeile, Befehl, Exit-Code,
# letzte Logzeilen sowie Container-Logs (Build + Service), falls schon
# ein Container existiert.
on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Build + Service):"
        pct exec "$CT_ID" -- sh -c '
            tail -n 40 /var/log/zcode-ai-setup.log 2>/dev/null
            echo "--- journalctl -u zcode-ai-server ---"
            journalctl -u zcode-ai-server --no-pager 2>/dev/null | tail -n 25
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
# (Vor parse_args, damit --debug selbst noch mitgetraced wird.)
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
ct_exists() {
    # if statt [[ ]] && … – Rückgabewert sauber halten.
    # Name ist in `pct list` IMMER die letzte Spalte (Lock kann leer sein).
    if pct list 2>/dev/null | awk '{print $NF}' | grep -qx "${1:-}"; then
        return 0
    fi
    return 1
}

find_free_id() {
    local id="$ID_SCAN_START"
    while pct list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; do
        id=$((id + 1))
    done
    echo "$id"
}

find_ct_id_by_hostname() {
    pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}'
}

# Alle CT-IDs mit exakt diesem Hostnamen (eine pro Zeile)
ct_ids_by_hostname() {
    pct list 2>/dev/null | awk -v h="$1" '$NF==h {print $1}'
}

hostname_taken() {
    [[ -n "$(ct_ids_by_hostname "$1" | head -1)" ]]
}

# Nächster freier Hostname zur Basis: <basis>-2, <basis>-3, ... (für die Auto-Instanz)
next_free_hostname() {
    local n=2 cand
    while true; do
        cand="${1}-${n}"
        if ! hostname_taken "$cand"; then
            printf '%s' "$cand"
            return 0
        fi
        n=$((n + 1))
    done
}

# Alle Kandidaten einer Basis: exakter Hostname + Instanzen <basis>-*
# (nur ohne explizite Hostname-Wahl sinnvoll – s. resolve_target_ct)
instance_candidate_ids() {
    pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h || index($NF, h"-")==1 {print $1}'
}

# Ziel-CT für --update/--uninstall(/--status mit --id) auflösen → RESOLVED_CT_ID.
# Explizites --id gewinnt; explizites --hostname/--instance zählt exakt; sonst
# exakt+Instanzen der Basis. Rückgabe 1 = nichts gefunden (Aufrufer meldet).
# Bei Mehrdeutigkeit bricht die Funktion mit Auswahl-Hinweis ab.
resolve_target_ct() {
    local label="${1:-Update}"
    if [[ -n "$CT_ID" ]]; then
        local found_host
        found_host=$(pct list 2>/dev/null | awk -v id="$CT_ID" '$1==id {print $NF; exit}')
        if [[ -z "$found_host" ]]; then
            die "Container-ID $CT_ID existiert nicht (pct list prüfen)."
        fi
        RESOLVED_CT_ID="$CT_ID"
        CT_HOSTNAME="$found_host"
        return 0
    fi
    local -a candidates=()
    if $HOSTNAME_EXPLICIT; then
        mapfile -t candidates < <(ct_ids_by_hostname "$CT_HOSTNAME")
    else
        # Exakter Default-Hostname gewinnt (plain --update trifft die
        # Standard-Instanz, auch wenn weitere Instanzen existieren).
        # Prefix-Kandidaten zählen nur, wenn es keinen exakten Treffer gibt.
        local -a exact=()
        mapfile -t exact < <(ct_ids_by_hostname "$CT_HOSTNAME")
        if [[ ${#exact[@]} -ge 1 ]]; then
            candidates=("${exact[@]}")
        else
            mapfile -t candidates < <(instance_candidate_ids)
        fi
    fi
    if [[ ${#candidates[@]} -eq 0 ]]; then
        return 1
    fi
    if [[ ${#candidates[@]} -gt 1 ]]; then
        local listing=""
        local cid chost
        for cid in "${candidates[@]}"; do
            chost=$(pct list 2>/dev/null | awk -v id="$cid" '$1==id {print $NF; exit}')
            listing+="  CT $cid ($chost)
"
        done
        die "Mehrere Server-Instanzen gefunden – bitte gezielt wählen:\n${listing}  Diese Instanz gezielt ansprechen:  ${ONE_LINER} --${label} --instance NAME   oder   --id <CT-ID>"
    fi
    RESOLVED_CT_ID="${candidates[0]}"
    # Echten Hostnamen übernehmen (z. B. Auto-Instanz zcode-ai-server-2)
    local real_host
    real_host=$(pct list 2>/dev/null | awk -v id="$RESOLVED_CT_ID" '$1==id {print $NF; exit}')
    if [[ -n "$real_host" && "$real_host" != "$CT_HOSTNAME" ]]; then
        info "Instanz '$real_host' (CT $RESOLVED_CT_ID) gewählt."
        CT_HOSTNAME="$real_host"
    fi
    return 0
}

get_ct_ip() {
    # Grube (pipefail): bei pct-exec-Fehlschlag stirbt die Substitution –
    # deshalb || true INNERHALB von $().
    local ip=""
    ip=$(pct exec "$1" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
    echo "$ip"
}

ensure_ct_running() {
    # Verwaltungs-Pfade (--update/--status) müssen einen GESTOPPTEN CT selbst
    # starten – pct exec auf gestopptem CT → Exit 255.
    local id="$1"
    if pct status "$id" 2>/dev/null | grep -q "status: running"; then
        return 0
    fi
    info "Container ist gestoppt – starte ihn ..."
    pct start "$id"
    wait_for_ct_network "$id"
}

wait_for_ct_network() {
    # Nach pct create --start nicht blind sleep 3 (DHCP/DNS-Race) – aktiv pollen.
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(get_ct_ip "$id")
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    # IP allein reicht nicht – Clone (github.com), Node-Download (nodejs.org)
    # und pnpm (registry.npmjs.org) brauchen Namensauflösung. DNS kann FLAKY
    # sein: 3 Erfolge in Folge verlangen; eine Störung → Fallback + Freeze.
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    # Fallback: DNS des Hosts (falls nicht loopback) + öffentliche Resolver eintragen
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    # Dauerhaft: dhclient-Hook (verhindert das Überschreiben durch Lease-Renewals —
    # chattr +i funktioniert in unprivilegierten LXCs nicht) + nochmal prüfen.
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- getent hosts github.com nodejs.org registry.npmjs.org\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde
    # still geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --id)            CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)      CT_HOSTNAME="${args[$((i+1))]:-}"; HOSTNAME_EXPLICIT=true; i=$((i+2)) ;;
            --instance)      INSTANCE_NAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)       CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)        CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)         CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)        CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)          CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)        CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)            CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)       CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)      CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)          PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --https)         HTTPS_ENABLED=true; HTTPS_FLAGS_GIVEN=true; i=$((i+1)) ;;
            --https-port)    HTTPS_PORT="${args[$((i+1))]:-}"; HTTPS_FLAGS_GIVEN=true; i=$((i+2)) ;;
            --domain)        HTTPS_DOMAIN="${args[$((i+1))]:-}"; HTTPS_FLAGS_GIVEN=true; i=$((i+2)) ;;
            --tls-cert)      TLS_CERT="${args[$((i+1))]:-}"; HTTPS_FLAGS_GIVEN=true; i=$((i+2)) ;;
            --tls-key)       TLS_KEY="${args[$((i+1))]:-}"; HTTPS_FLAGS_GIVEN=true; i=$((i+2)) ;;
            --http-lan)      HTTP_LAN=true; i=$((i+1)) ;;
            --no-https)      NO_HTTPS=true; HTTPS_ENABLED=false; HTTPS_FLAGS_GIVEN=true; i=$((i+1)) ;;
            --force)         FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)        ASSUME_YES=true; i=$((i+1)) ;;
            --update)        UPDATE=true; i=$((i+1)) ;;
            --uninstall)     UNINSTALL=true; i=$((i+1)) ;;
            --status)        STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)         set -x; i=$((i+1)) ;;
            --help|-h)       print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (–help zeigt alle Optionen)" ;;
        esac
    done
    # --instance NAME → Hostname zcode-ai-server-NAME (bereinigt, klein, nur [a-z0-9-])
    if [[ -n "$INSTANCE_NAME" ]]; then
        local clean_inst
        if ! clean_inst=$(sanitize_instance_name "$INSTANCE_NAME"); then
            die "--instance '$INSTANCE_NAME' ist ungültig (nach Bereinigung leer – Buchstaben/Ziffern/- erlaubt)."
        fi
        CT_HOSTNAME="zcode-ai-server-${clean_inst}"
        HOSTNAME_EXPLICIT=true
        if [[ ${#CT_HOSTNAME} -gt 63 ]]; then
            die "Hostname '$CT_HOSTNAME' ist zu lang (max. 63 Zeichen) – kürzeren --instance-Namen wählen."
        fi
    fi
}

# Instanzname für --instance bereinigen: klein, nur [a-z0-9-], Bindestriche am Rand weg.
# Gibt den bereinigten Namen aus; Exit 1, wenn danach nichts übrig ist.
sanitize_instance_name() {
    local clean
    clean=$(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' \
        | LC_ALL=C sed -e 's/[^a-z0-9-]/-/g' -e 's/-\{2,\}/-/g' -e 's/^-//' -e 's/-$//')
    [[ -n "$clean" ]] || return 1
    printf '%s' "$clean"
}

print_help() {
    cat <<EOF
⚡ ZCode AI Server – Proxmox-Installer (echtes ZCode-Harness im Web-Modus)

Installation:   bash -c "\$(wget -qLO - https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/main/install/zcode-ai-server.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID          Container-ID (Default: nächste freie ab 200)
  --hostname NAME  Container-Hostname (Default: zcode-ai-server)
  --instance NAME  Benannte Instanz: Hostname wird zcode-ai-server-NAME (zweite Instanz,
                   eigener CT/Token/Workspaces; bei --update/--status/--uninstall mitgeben)
  --storage NAME   Storage für rootfs (Default: local-lvm)
  --rootfs GB      Disk-Größe (Default: 32 – Repo + node_modules + Workspaces)
  --cores N        vCPUs (Default: 4 – Build im Container!)
  --memory MB      RAM (Default: 8192 – Build braucht Luft)
  --bridge BR      Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR        Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW     Gateway für statische IP
  --password PW    Root-Passwort (Default: automatisch generiert)
  --port PORT      Web-UI-Port im Container (Default: 8090)
  --https          HTTPS über eingebauten Caddy-Reverse-Proxy (für iPhone Safari / ZCodeConnect)
  --https-port N   HTTPS-Port (Default: 443 mit --domain, sonst 8443)
  --domain NAME    Öffentliche Domain, Caddy holt automatisch ein Let's-Encrypt-Zertifikat
                   (DNS muss auf den CT zeigen, Ports 80 + 443 vom Internet erreichbar)
  --tls-cert FILE  Eigenes Zertifikat (mit --tls-key; Dateien liegen auf dem Proxmox-Host)
  --tls-key FILE   Privater Schlüssel zum eigenen Zertifikat
  --http-lan       Mit --https: zusätzlich http://<CT-IP>:<PORT> ohne TLS offen halten
                   (ohne --https ist HTTP-LAN immer aktiv)
  --no-https       HTTPS explizit ausschalten (beim --update wird Caddy dann deaktiviert)
  --force          Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y       Rückfragen überspringen
  --update         Harness im bestehenden Container neu bauen (Daten + Token bleiben)
  --uninstall      Container stoppen und löschen (inkl. Workspaces!)
  --status         Status anzeigen
  --debug          Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug
EOF
}

# ── HTTPS-Optionen prüfen/normalisieren ────────────────────────────────────
# --domain/--tls-cert implizieren --https. --https-port bekommt seinen Default
# (443 im Domain-/ACME-Modus, sonst 8443). Schlägt fehl, bevor irgendwas gebaut wird.
validate_tls_options() {
    if $NO_HTTPS && { [[ -n "$HTTPS_DOMAIN" ]] || [[ -n "$TLS_CERT" ]]; }; then
        die "--no-https widerspricht --domain/--tls-cert – nur eins von beiden angeben."
    fi
    if [[ -n "$TLS_CERT" || -n "$TLS_KEY" ]]; then
        if [[ -z "$TLS_CERT" || -z "$TLS_KEY" ]]; then
            die "--tls-cert und --tls-key gehören zusammen (beide oder keins)."
        fi
        if [[ ! -f "$TLS_CERT" ]]; then
            die "TLS-Zertifikat nicht gefunden: $TLS_CERT (Pfad auf dem Proxmox-Host)."
        fi
        if [[ ! -f "$TLS_KEY" ]]; then
            die "TLS-Schlüssel nicht gefunden: $TLS_KEY (Pfad auf dem Proxmox-Host)."
        fi
        HTTPS_ENABLED=true
    fi
    if [[ -n "$HTTPS_DOMAIN" ]]; then
        HTTPS_ENABLED=true
        if ! [[ "$HTTPS_DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]]; then
            die "Ungültige Domain '$HTTPS_DOMAIN' – nur Hostname angeben (ohne Scheme/Port), z. B. zcode.example.de."
        fi
        if [[ -n "$TLS_CERT" ]]; then
            warn "Eigenes Zertifikat angegeben – Caddy nutzt es für '$HTTPS_DOMAIN' und holt KEIN Let's-Encrypt-Zertifikat."
        fi
    fi
    if $NO_HTTPS; then
        HTTPS_ENABLED=false
    fi
    if $HTTPS_ENABLED; then
        if [[ -z "$HTTPS_PORT" ]]; then
            if [[ -n "$HTTPS_DOMAIN" && -z "$TLS_CERT" ]]; then
                HTTPS_PORT=443
            else
                HTTPS_PORT=8443
            fi
        fi
        if ! [[ "$HTTPS_PORT" =~ ^[0-9]+$ ]] || [[ "$HTTPS_PORT" -lt 1 || "$HTTPS_PORT" -gt 65535 ]]; then
            die "Ungültiger --https-port '$HTTPS_PORT'."
        fi
        if [[ "$HTTPS_PORT" == "$PORT" ]]; then
            die "--https-port ($HTTPS_PORT) darf nicht gleich dem Backend-Port (--port $PORT) sein."
        fi
    fi
}

# Öffentliche HTTPS-Basis-URL des CT (Domain-Modus ohne Portangabe bei 443).
https_base_url() {
    local ip="$1"
    if [[ -n "$HTTPS_DOMAIN" ]]; then
        if [[ "$HTTPS_PORT" == "443" ]]; then
            echo "https://${HTTPS_DOMAIN}"
        else
            echo "https://${HTTPS_DOMAIN}:${HTTPS_PORT}"
        fi
    else
        echo "https://${ip}:${HTTPS_PORT}"
    fi
}

# Host für die HTTPS-Probe (muss zur Site im Caddyfile passen).
# Im LAN-Modus bewusst der CT-HOSTNAME statt der IP: Das curl im Container
# scheitert mit IP-literal-SNI am TLS-Handshake (GnuTLS-Alert, Live-Lauf
# CT 200), obwohl IP-HTTPS von außen (Safari/WebKit, Host-curl) einwandfrei
# funktioniert. Hostname steht in interner wie Cert-Site immer mit drin.
https_probe_host() {
    local fallback_host="${2:-}"
    if [[ -n "$HTTPS_DOMAIN" ]]; then
        echo "$HTTPS_DOMAIN"
    elif [[ -n "$fallback_host" ]]; then
        echo "$fallback_host"
    else
        echo "$CT_HOSTNAME"
    fi
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<INNEREOF
#!/usr/bin/env bash
# =============================================================================
# ZCode AI Server In-Container-Setup (idempotent – safe für Update & Re-Run)
# Baut das ECHTE ZCode-Harness aus zai-org/ZCode (Tag ${ZCODE_VERSION}) und
# installiert es als systemd-Web-Service.
# =============================================================================
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C   # verhindert perl/locale-Warnungen im frischen Debian-CT

echo ">>> Basis-Pakete (git, curl, xz, openssl, build-essential) ..."
apt-get update -qq
# build-essential: node-pty (Workspace) hat kein linux-x64-Prebuild im
# npm-Release → pnpm-Postinstall kompiliert per node-gyp (make/g++ nötig);
# ebenso cpu-features (ssh2). python3 ist im Debian-Template enthalten.
# xdg-utils: Das Harness öffnet beim Web-Start mit Localhost-Bind (HTTPS-Modus,
# Backend auf 127.0.0.1) den Browser per 'xdg-open' – fehlt das Binary, crasht
# der Prozess mit unhandled ENOENT in eine Restart-Schleife (Live-Lauf CT 200).
apt-get install -y -qq git curl ca-certificates xz-utils tar openssl procps build-essential xdg-utils >/dev/null

echo ">>> Installer-Tarball laden (systemd-Unit aus diesem Repo) ..."
# Erst NACH dem apt-install – das nackte Debian-Template hat kein curl!
curl -fsSL --retry 3 "https://codeload.github.com/${REPO_OWNER}/${REPO_NAME}/tar.gz/refs/heads/${REPO_BRANCH}" -o /tmp/zcode-ai-installer.tar.gz
rm -rf /tmp/zcode-ai-src && mkdir -p /tmp/zcode-ai-src
tar -xzf /tmp/zcode-ai-installer.tar.gz -C /tmp/zcode-ai-src --strip-components=1

echo ">>> Nameserver festschreiben (DHCP-DNS des Netzes kann flaky sein) ..."
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# ZCode AI Server: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
printf 'domain home.arpa\nsearch home.arpa\nnameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\n' "${HOST_DNS:-1.1.1.1}" > /etc/resolv.conf

echo ">>> Node.js ${NODE_VERSION} installieren (offizielles Binary nach /opt/node24) ..."
if [[ ! -x /opt/node24/bin/node ]] || ! /opt/node24/bin/node --version 2>/dev/null | grep -q "^v${NODE_VERSION}"; then
    curl -fSL --retry 3 "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" -o "/tmp/node-v${NODE_VERSION}-linux-x64.tar.xz"
    curl -fsSL --retry 3 "https://nodejs.org/dist/v${NODE_VERSION}/SHASUMS256.txt" -o /tmp/node-SHASUMS.txt
    # sha256sum -c löst Namen RELATIV ZUM CWD auf (inner läuft in /root, Datei
    # liegt in /tmp) → Ziel-Pfad direkt in die Checksummen-Zeile schreiben.
    NODE_SUM=\$(awk -v f="node-v${NODE_VERSION}-linux-x64.tar.xz" '\$2==f {print \$1}' /tmp/node-SHASUMS.txt)
    if [[ -z "\$NODE_SUM" ]]; then
        echo "FEHLER: node-v${NODE_VERSION}-linux-x64.tar.xz fehlt in SHASUMS256.txt"; exit 9
    fi
    echo "\${NODE_SUM}  /tmp/node-v${NODE_VERSION}-linux-x64.tar.xz" | sha256sum -c -
    rm -rf /opt/node24
    mkdir -p /opt/node24
    tar -xJf "/tmp/node-v${NODE_VERSION}-linux-x64.tar.xz" -C /opt/node24 --strip-components=1
    rm -f "/tmp/node-v${NODE_VERSION}-linux-x64.tar.xz" /tmp/node-SHASUMS.txt
fi
export PATH="/opt/node24/bin:\$PATH"
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
/opt/node24/bin/node --version
corepack enable --install-directory /opt/node24/bin
corepack prepare pnpm@10.33.2 --activate
pnpm --version

echo ">>> ZCode-Quelle klonen (zai-org/ZCode @ v${ZCODE_VERSION}) ..."
rm -rf /opt/zcode-ai/src
# GitHub-Tags tragen ein v-Prefix: ZCODE_VERSION=3.17.2 → Tag v3.17.2
git clone --depth 1 --branch "v${ZCODE_VERSION}" https://github.com/zai-org/ZCode.git /opt/zcode-ai/src
cd /opt/zcode-ai/src

echo ">>> Installer-Patches anwenden (Web-Modus-Fixes aus diesem Repo) ..."
# Warum Patches statt Upstream-PR: v${ZCODE_VERSION} ist gepinnt; ohne diese Fixes
# ist der Web-Modus nicht benutzbar (Projektordner anlegen, System-Info, Senden).
# Details: patches/README.md. Ein nicht passender Patch bricht den Build ab –
# still weiterzubauen würde genau die kaputte UI ausliefern.
patch_list=(/tmp/zcode-ai-src/patches/*.patch)
if [[ \${#patch_list[@]} -eq 0 || ! -e "\${patch_list[0]}" ]]; then
    echo "FEHLER: keine Patches in /tmp/zcode-ai-src/patches gefunden"; exit 10
fi
for patch_file in "\${patch_list[@]}"; do
    echo "    → \$(basename "\$patch_file")"
    if ! git apply --whitespace=nowarn "\$patch_file"; then
        echo "FEHLER: Patch \$(basename "\$patch_file") passt nicht auf v${ZCODE_VERSION}."
        echo "        Upstream hat die betroffenen Dateien geändert – Patch erneuern oder ZCODE_VERSION umstellen."
        exit 11
    fi
done
# Marker: beweisen, dass die Fixes im Quellbaum angekommen sind (nicht nur "apply ok").
grep -q "localProjectHost" packages/server/src/entry-http.ts
grep -q "insecureContextCryptoPolyfill" packages/web/src/main.tsx
grep -q "createDirectory" packages/services/src/project/contract.ts
grep -q "isSecureLiteRequest" packages/server/src/http.ts
grep -q "viewport-fit=cover" packages/web/index.html
grep -q "window.innerWidth >= 768" packages/ui/src/hooks/useAppPanels.ts
grep -q "web-sidebar-toggle" packages/ui/src/DesktopTopOverlay.tsx
echo "    Patches angewendet und geprüft"

echo ">>> Workspace-Abhängigkeiten installieren (gefiltert – ohne Desktop/Electron) ..."
pnpm install \
    --filter "@zcode/cli..." \
    --filter "@zcode/server" \
    --filter "@zcode/web" \
    --filter "@zcode/services..." \
    --filter "@zcode/ui..." \
    --filter "@zcode/client..." \
    --filter @zcode/zcode-cua \
    --filter . \
    --config.confirmModulesPurge=false

echo ">>> @zcode/shared-Dist erzeugen (benötigt vom TUI-Staging) ..."
./node_modules/.bin/tsc -p packages/shared/tsconfig.json

echo ">>> ZCode-CLI-Dist bauen (Web + Server + Agent) – dauert einige Minuten ..."
node scripts/build-zcode.mjs --base-url http://localhost/zcode/ --version "${ZCODE_VERSION}"

echo ">>> Runtime installieren (Layout wie das offizielle install.sh) ..."
mkdir -p /opt/zcode-ai/runtime/releases /opt/zcode-ai/{data,workspaces}
# Startordner für neue Projekte: der Verzeichnis-Dialog startet in \$HOME (/opt/zcode-ai);
# mit dem Patch darf dort auch direkt ein neuer Ordner angelegt werden.
mkdir -p /opt/zcode-ai/workspaces/default
REL_DIR="/opt/zcode-ai/runtime/releases/${ZCODE_VERSION}"
rm -rf "\${REL_DIR}.new" && mkdir -p "\${REL_DIR}.new"
tar -xzf "dist/zcode/releases/${ZCODE_VERSION}/zcode-${ZCODE_VERSION}.tar.gz" -C "\${REL_DIR}.new"
rm -rf "\$REL_DIR"
mv "\${REL_DIR}.new/zcode" "\$REL_DIR"
rmdir "\${REL_DIR}.new"
ln -sfn "\$REL_DIR" /opt/zcode-ai/runtime/current
cat > /usr/local/bin/zcode <<'WRAP'
#!/usr/bin/env sh
exec /opt/node24/bin/node /opt/zcode-ai/runtime/current/bin/zcode.mjs "$@"
WRAP
chmod +x /usr/local/bin/zcode
/opt/node24/bin/node /opt/zcode-ai/runtime/current/bin/zcode.mjs --version

echo ">>> Access-Token sicherstellen (bleibt über Updates/Reboots stabil) ..."
if [[ ! -s /opt/zcode-ai/data/access-token ]]; then
    openssl rand -hex 16 > /opt/zcode-ai/data/access-token
fi
chmod 600 /opt/zcode-ai/data/access-token
printf '%s\n' "${PORT}" > /opt/zcode-ai/data/backend-port
ACCESS_TOKEN=\$(cat /opt/zcode-ai/data/access-token)

# Backend-Bind: mit HTTPS (ohne --http-lan) nur lokal – der einzige Eingang ist
# dann Caddy (TLS). Ohne HTTPS bleibt alles beim alten LAN-Verhalten (0.0.0.0).
BACKEND_HOST="0.0.0.0"
if [[ "${HTTPS_ENABLED}" == "true" && "${HTTP_LAN}" != "true" ]]; then
    BACKEND_HOST="127.0.0.1"
fi

echo ">>> systemd-Unit installieren (aus dem Installer-Tarball) ..."
install -m 600 /tmp/zcode-ai-src/app/zcode-ai-server.service /etc/systemd/system/zcode-ai-server.service
sed -i "s/^ExecStart=.*/ExecStart=\/opt\/node24\/bin\/node \/opt\/zcode-ai\/runtime\/current\/bin\/zcode.mjs --web --host \${BACKEND_HOST} --port ${PORT} --workspace \/opt\/zcode-ai\/workspaces --token \${ACCESS_TOKEN}/" /etc/systemd/system/zcode-ai-server.service
systemctl daemon-reload

echo ">>> HTTPS-Modus: ${HTTPS_ENABLED} (Caddy-Proxy vor Backend-Port ${PORT}) ..."
if [[ "${HTTPS_ENABLED}" == "true" ]]; then
    echo ">>> Caddy ${CADDY_VERSION} installieren (offizielles GitHub-Release, gepinnte SHA256) ..."
    # Die mitgelieferte checksums.txt wird NICHT verwendet: sie passt nachweislich
    # nicht zum ausgelieferten Tarball (Release-Assets wurden neu gepackt).
    # Stattdessen: im Installer gepinnte SHA256 + Versions-Check des Binarys.
    CADDY_TARBALL="caddy_${CADDY_VERSION}_linux_amd64.tar.gz"
    curl -fSL --retry 3 "https://github.com/caddyserver/caddy/releases/download/v${CADDY_VERSION}/\${CADDY_TARBALL}" -o "/tmp/\${CADDY_TARBALL}"
    echo "${CADDY_SHA256}  /tmp/\${CADDY_TARBALL}" | sha256sum -c - || { echo "FEHLER: SHA256-Prüfung für \${CADDY_TARBALL} fehlgeschlagen (Release-Asset geändert? CADDY_SHA256-Pin im Installer aktualisieren)"; exit 12; }
    rm -rf /tmp/caddy-extract && mkdir -p /tmp/caddy-extract
    tar -xzf "/tmp/\${CADDY_TARBALL}" -C /tmp/caddy-extract caddy
    install -m 0755 /tmp/caddy-extract/caddy /usr/local/bin/caddy
    rm -rf /tmp/caddy-extract "/tmp/\${CADDY_TARBALL}"
    /usr/local/bin/caddy version | grep -q "^v${CADDY_VERSION} " || { echo "FEHLER: installierte Caddy-Version ist nicht v${CADDY_VERSION}"; exit 12; }

    echo ">>> Caddyfile erzeugen (Site abhängig vom TLS-Modus) ..."
    install -m 0644 /tmp/zcode-ai-src/app/caddy.service /etc/systemd/system/caddy.service
    mkdir -p /etc/caddy /var/log/caddy
    # Modus internal = Caddy-eigene CA (LAN-IP/Hostname als SAN). Modus cert =
    # eigenes Zertifikat (Dateien kamen per pct push nach /root/tls.*). Modus
    # domain = Caddy holt selbst ein Let's-Encrypt-Zertifikat (ACME, Port 80/443).
    CT_IP_ADDR=\$(hostname -I | awk '{print \$1}')
    HTTPS_MODE="internal"; TLS_LINE="tls internal"; SITE=""
    if [[ -f /root/tls.crt && -f /root/tls.key ]]; then
        HTTPS_MODE="cert"
        TLS_LINE="tls /etc/caddy/tls.crt /etc/caddy/tls.key"
        install -m 0644 /root/tls.crt /etc/caddy/tls.crt
        install -m 0600 /root/tls.key /etc/caddy/tls.key
    fi
    if [[ -n "${HTTPS_DOMAIN}" ]]; then
        SITE="${HTTPS_DOMAIN}"
        if [[ "${HTTPS_PORT}" != "443" ]]; then
            SITE="${HTTPS_DOMAIN}:${HTTPS_PORT}"
        fi
        if [[ "\$HTTPS_MODE" == "internal" ]]; then
            HTTPS_MODE="domain"; TLS_LINE=""
        fi
    else
        SITE="\$(hostname):${HTTPS_PORT}, \${CT_IP_ADDR}:${HTTPS_PORT}"
    fi
    sed -e "s|__SITE__|\${SITE}|" \
        -e "s|__TLS_LINE__|\${TLS_LINE}|" \
        -e "s|__BACKEND__|127.0.0.1:${PORT}|" \
        /tmp/zcode-ai-src/app/Caddyfile.template > /etc/caddy/Caddyfile
    # Low Ports (80/443 im Domain-Modus) im unprivilegierten LXC freischalten –
    # schlägt im CT fehl, deckt die Unit es über CAP_NET_BIND_SERVICE ab.
    sysctl -w net.ipv4.ip_unprivileged_port_start=0 >/dev/null 2>&1 || true
    /usr/local/bin/caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
    printf 'mode=%s port=%s domain=%s\n' "\$HTTPS_MODE" "${HTTPS_PORT}" "${HTTPS_DOMAIN}" > /opt/zcode-ai/data/https-mode
    systemctl daemon-reload
    systemctl enable --now caddy.service
    echo ">>> HTTPS aktiv (Modus: \$HTTPS_MODE, Site: \${SITE})"
else
    # --update ohne HTTPS-Flags: einen früher aktivierten Proxy sauber abschalten.
    if systemctl cat caddy.service >/dev/null 2>&1; then
        echo ">>> Deaktiviere vorhandenen Caddy (diese Installation läuft ohne --https) ..."
        systemctl disable --now caddy.service || true
    fi
    rm -f /opt/zcode-ai/data/https-mode
fi

# Aufräumen erst NACH allen installs
rm -rf /tmp/zcode-ai-src /tmp/zcode-ai-installer.tar.gz

echo ">>> Service aktivieren ..."
systemctl enable --now zcode-ai-server.service

echo ">>> Setup abgeschlossen."
INNEREOF
}

run_inner_setup() {
    local ct_id="$1"
    header "⚙️  Klonen + Bauen im Container $ct_id (Node 24 + pnpm + vite – ca. 10–20 min)"
    # DNS des Hosts in den Container bringen (dort resolvert das Setup garantiert –
    # der DHCP-DNS des Zielnetzes kann flaky sein, siehe verify_ct_dns)
    HOST_DNS=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    # Eigenes TLS-Zertifikat (falls angegeben) – das Inner-Script installiert
    # die Dateien erst nach /etc/caddy (mit Berechtigungen 644/600).
    if [[ -n "$TLS_CERT" && -n "$TLS_KEY" ]]; then
        pct push "$ct_id" "$TLS_CERT" /root/tls.crt
        pct push "$ct_id" "$TLS_KEY" /root/tls.key
        info "Eigenes TLS-Zertifikat in den Container kopiert ($TLS_CERT + Schlüssel)"
    fi
    # ALLES läuft im inner-Script (inkl. curl-Install + Tarball-Download) –
    # das nackte Debian-Template hat kein curl, pct exec curl → Exit 127!
    # Grube (tee-Pipe): ohne exit ${PIPESTATUS[0]} frisst die Pipe den inner-
    # Exit-Code (Fehler im inner liefen als "erfolgreich" durch!).
    pct exec "$ct_id" -- bash -c "bash /root/setup-inner.sh 2>&1 | tee /var/log/zcode-ai-setup.log; exit \${PIPESTATUS[0]}"
}

# ── Verifikation ───────────────────────────────────────────────────────────
# Echtes Health-Signal statt SPA-Fallback (der Server hat KEINE /health-Route:
# jeder unbekannte Pfad liefert index.html mit 200 – ein 200 auf /health beweist
# also nichts). Geprüft wird, was das UI wirklich braucht:
#   1. index.html wird ausgeliefert (SPA-Root vorhanden)
#   2. /api/server-info MIT Token → 200 + workspaces
#   3. /api/server-info OHNE Token → 401 (Token-Schutz aktiv)
#   4. WebSocket-Handshake auf /ws → 101 (sonst kommt keine Agent-Antwort)
WEB_PROBE_SCRIPT='#!/usr/bin/env bash
set -u
PORT="${1:-8090}"
BASE="http://127.0.0.1:${PORT}"
TOKEN="$(cat /opt/zcode-ai/data/access-token 2>/dev/null || true)"
fails=0
report() { if [ "$1" = "ok" ]; then echo "  ✔ $2"; else echo "  ✘ $2"; fails=$((fails + 1)); fi; }

ui_code=$(curl -s -o /tmp/zcode-probe-index.html -w "%{http_code}" --max-time 10 "$BASE/" || true)
if [ "$ui_code" = "200" ] && grep -q "id=\"root\"" /tmp/zcode-probe-index.html 2>/dev/null; then
    report ok "Web-UI liefert index.html (HTTP ${ui_code})"
else
    report fail "Web-UI liefert kein vollständiges index.html (HTTP ${ui_code:-000})"
fi

noauth=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "$BASE/api/server-info" || true)
if [ "$noauth" = "401" ]; then
    report ok "API ohne Token gesperrt (HTTP 401)"
else
    report fail "API ohne Token antwortet mit ${noauth:-000} statt 401"
fi

api_code=$(curl -s -o /tmp/zcode-probe-info.json -w "%{http_code}" --max-time 10 \
    -H "Authorization: Bearer ${TOKEN}" "$BASE/api/server-info" || true)
if [ "$api_code" = "200" ] && grep -q "\"workspaces\"" /tmp/zcode-probe-info.json 2>/dev/null; then
    report ok "API mit Token liefert Server-Info inkl. workspaces (HTTP ${api_code})"
else
    report fail "API mit Token liefert keine Server-Info (HTTP ${api_code:-000})"
fi

ws_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    -H "Connection: Upgrade" -H "Upgrade: websocket" \
    -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" \
    "$BASE/ws?token=${TOKEN}" || true)
if [ "$ws_code" = "101" ]; then
    report ok "WebSocket-Handshake erfolgreich (HTTP 101)"
else
    report fail "WebSocket-Handshake fehlgeschlagen (HTTP ${ws_code:-000})"
fi

exit "$fails"'

# Führt die Probe im Container aus; Rückgabe != 0, sobald ein Check fehlt.
web_stack_probe() {
    local ct_id="$1"
    printf '%s\n' "$WEB_PROBE_SCRIPT" > "$TMP_DIR/webprobe.sh"
    if ! pct push "$ct_id" "$TMP_DIR/webprobe.sh" /tmp/zcode-webprobe.sh >/dev/null 2>&1; then
        err "Probe-Script konnte nicht in den Container kopiert werden"
        return 1
    fi
    pct exec "$ct_id" -- bash /tmp/zcode-webprobe.sh "$PORT" || return 1
    return 0
}

# HTTPS-Probe durch den Caddy-Proxy: UI (200 + id="root"), API ohne Token (401)
# und wss-Handshake (101). Der WS-Check erzwingt HTTP/1.1 – per HTTP/2
# verhandelt curl das Upgrade anders und bekommt 404 statt 101 (Live-Lauf).
# Läuft IM Container gegen 127.0.0.1, zwingt per
# --resolve den Site-Namen (Domain bzw. CT-IP), damit SNI/Site-Auswahl stimmt.
HTTPS_PROBE_SCRIPT='#!/usr/bin/env bash
set -u
PORT="${1:-8443}"
URL_HOST="${2:-127.0.0.1}"
BASE="https://${URL_HOST}:${PORT}"
RESOLVE="${URL_HOST}:${PORT}:127.0.0.1"
TOKEN="$(cat /opt/zcode-ai/data/access-token 2>/dev/null || true)"
fails=0
report() { if [ "$1" = "ok" ]; then echo "  ✔ $2"; else echo "  ✘ $2"; fails=$((fails + 1)); fi; }

ui_code=$(curl -sk --resolve "$RESOLVE" -o /tmp/zcode-https-probe-index.html -w "%{http_code}" --max-time 10 "$BASE/" || true)
if [ "$ui_code" = "200" ] && grep -q "id=\"root\"" /tmp/zcode-https-probe-index.html 2>/dev/null; then
    report ok "HTTPS-UI liefert index.html (HTTP ${ui_code})"
else
    report fail "HTTPS-UI liefert kein vollständiges index.html (HTTP ${ui_code:-000})"
fi

noauth=$(curl -sk --resolve "$RESOLVE" -o /dev/null -w "%{http_code}" --max-time 10 "$BASE/api/server-info" || true)
if [ "$noauth" = "401" ]; then
    report ok "API ohne Token auch über HTTPS gesperrt (HTTP 401)"
else
    report fail "API ohne Token über HTTPS antwortet mit ${noauth:-000} statt 401"
fi

ws_code=$(curl -sk --http1.1 --resolve "$RESOLVE" -o /dev/null -w "%{http_code}" --max-time 5 \
    -H "Connection: Upgrade" -H "Upgrade: websocket" \
    -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" \
    "$BASE/ws?token=${TOKEN}" || true)
if [ "$ws_code" = "101" ]; then
    report ok "WebSocket-Handshake über HTTPS (wss) erfolgreich (HTTP 101)"
else
    report fail "WebSocket-Handshake über HTTPS fehlgeschlagen (HTTP ${ws_code:-000})"
fi

exit "$fails"'

https_stack_probe() {
    local ct_id="$1" url_host="$2"
    printf '%s\n' "$HTTPS_PROBE_SCRIPT" > "$TMP_DIR/httpsprobe.sh"
    if ! pct push "$ct_id" "$TMP_DIR/httpsprobe.sh" /tmp/zcode-https-probe.sh >/dev/null 2>&1; then
        err "HTTPS-Probe-Script konnte nicht in den Container kopiert werden"
        return 1
    fi
    pct exec "$ct_id" -- bash /tmp/zcode-https-probe.sh "$HTTPS_PORT" "$url_host" || return 1
    return 0
}

verify_installation() {
    local ct_id="$1" tries=0 out=""

    header "✅ Verifikation"

    # Service aktiv?
    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet zcode-ai-server.service 2>/dev/null; then
            ok "Service zcode-ai-server.service läuft"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Service zcode-ai-server.service läuft nicht.\n  Debug: pct exec $ct_id -- journalctl -u zcode-ai-server -e"
        fi
        sleep 1
    done

    # UI + API + WebSocket prüfen (Agent-Start kann beim ersten Lauf etwas dauern).
    tries=0
    while true; do
        if out=$(web_stack_probe "$ct_id" 2>&1); then
            echo "$out"
            ok "Web-Stack vollständig: UI, API (nur mit Token), WebSocket"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            echo "$out"
            die "Web-Stack antwortet nicht vollständig (siehe ✘-Zeilen oben).\n  Debug: pct exec $ct_id -- journalctl -u zcode-ai-server -e"
        fi
        sleep 2
    done

    # HTTPS-Stack (Caddy vor dem Backend) gesondert prüfen – im Domain-Modus
    # kann die erste Let's-Encrypt-Ausstellung etwas dauern → großzügig pollen.
    if [[ "$HTTPS_ENABLED" == "true" ]]; then
        local https_host https_tries=0
        https_host=$(https_probe_host "$(get_ct_ip "$ct_id")" "$CT_HOSTNAME")
        while true; do
            if out=$(https_stack_probe "$ct_id" "$https_host" 2>&1); then
                echo "$out"
                ok "HTTPS-Stack vollständig: UI + API (nur mit Token) + wss über Caddy"
                break
            fi
            https_tries=$((https_tries + 1))
            if [[ $https_tries -ge 90 ]]; then
                echo "$out"
                local hint=""
                if [[ -n "$HTTPS_DOMAIN" && -z "$TLS_CERT" ]]; then
                    hint="  Domain-Modus: zeigt DNS auf den Container und sind Ports 80 + ${HTTPS_PORT} aus dem Internet erreichbar? (Let's Encrypt braucht Port 80 zur Ausstellung.)\n"
                fi
                die "HTTPS-Stack antwortet nicht vollständig (siehe ✘-Zeilen oben).\n${hint}  Debug: pct exec $ct_id -- journalctl -u caddy -e"
            fi
            sleep 2
        done
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "⚡  ZCode AI Server ist bereit!"

    local ct_ip access_token
    ct_ip=$(get_ct_ip "$CT_ID")
    if [[ -z "$ct_ip" ]]; then
        ct_ip="<IP-ADRESSE>"
    fi
    access_token=$(pct exec "$CT_ID" -- cat /opt/zcode-ai/data/access-token 2>/dev/null || true)
    if [[ -z "$access_token" ]]; then
        access_token="<TOKEN-SIEHE-CONTAINER: cat /opt/zcode-ai/data/access-token>"
    fi

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🖥 Instanz:   ${CT_HOSTNAME} (CT ${CT_ID})${NC}"
    if [[ "$HTTPS_ENABLED" == "true" ]]; then
        echo -e "  ${GREEN}${BOLD}══ HTTPS aktiv (Caddy-Proxy) ══════════════════════════════${NC}"
        echo -e "  ${GREEN}  🔐 Web-UI:    $(https_base_url "$ct_ip")/?token=${access_token}${NC}"
        echo -e "  ${GREEN}  📱 iPhone:    obige URL in Safari oder ZCodeConnect öffnen (inkl. ?token=…)"
        if [[ -z "$HTTPS_DOMAIN" && -z "$TLS_CERT" ]]; then
            echo -e "  ${GREEN}  🔑 CA-Zert.:  pct exec ${CT_ID} -- cat /root/.local/share/caddy/pki/authorities/local/root.crt"
            echo -e "                Datei aufs iPhone übertragen (AirDrop/Mail), Profil installieren und unter"
            echo -e "                Einstellungen → Allgemein → Info → Zertifikatvertrauen aktivieren."
        fi
        if [[ "$HTTP_LAN" == "true" ]]; then
            echo -e "  ${GREEN}  🌐 HTTP-LAN:  http://${ct_ip}:${PORT}/?token=${access_token} (zusätzlich aktiv, --http-lan)${NC}"
        else
            echo -e "  ${GREEN}  🌐 HTTP-LAN:  aus (Backend nur lokal hinter Caddy – für HTTP-LAN: Update mit --https --http-lan)${NC}"
        fi
    else
        echo -e "  ${GREEN}  🌐 Web-UI:    http://${ct_ip}:${PORT}/?token=${access_token}${NC}"
    fi
    echo -e "  ${GREEN}  🔑 Token:     ${access_token}${NC}"
    echo -e "  ${GREEN}  🐚 Terminal:  pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔒 Root-PW:   ${CT_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  💾 Workspaces: /opt/zcode-ai/workspaces  (im Container)${NC}"
    echo -e "  ${GREEN}  🧬 Harness:    zai-org/ZCode @ ${ZCODE_VERSION} (Apache 2.0)${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}So geht's weiter (KEIN API-Key nötig):${NC}"
    echo "  1. Web-UI-URL (mit ?token=…) im Browser öffnen"
    echo "  2. „Connect to Z.ai“ wählen und mit deinem Z.ai-Konto anmelden"
    echo "  3. Projekt anlegen: „Select project“ → „Create project“ → „Choose folder“"
    echo "     → im Ordner-Dialog „New folder“ (Ordner anlegen geht direkt im Browser)"
    echo "  4. Aufgabe beschreiben – der Agent läuft im Container, UI im Browser"
    echo ""
    echo -e "  ${CYAN}Wichtig für LAN-Zugriff über http://<IP>:${NC}"
    echo "  Agent, Chat und Ordner-Anlegen funktionieren normal. Nur Datei-Anhänge"
    echo "  (Upload/Einfügen) brauchen einen „sicheren Kontext“ – also HTTPS oder"
    echo "  localhost. Workaround: SSH-Tunnel vom eigenen Rechner:"
    echo "    ssh -N -L 8090:<CT-IP>:${PORT} root@<PROXMOX-IP>"
    echo "    danach http://localhost:8090/?token=<TOKEN> öffnen"
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Token:     pct exec ${CT_ID} -- cat /opt/zcode-ai/data/access-token"
    echo "  Logs:      pct exec ${CT_ID} -- journalctl -u zcode-ai-server -f"
    echo ""
    if [[ "$CT_HOSTNAME" != "zcode-ai-server" ]]; then
        warn "Instanz '$CT_HOSTNAME' ist ein eigener Container (CPU/RAM/IP/Token/Workspaces getrennt) – Hostkapazität beachten."
    fi
    warn "Hinweis: der Agent führt Befehle IM CONTAINER aus (Isolation durch LXC)."
    warn "Port ${PORT} nicht ohne Absicherung ins Internet exposen."
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "⚡ Installiere ZCode AI Server (LXC, echtes Harness @ ${ZCODE_VERSION})"
    validate_tls_options

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    # Bereits vorhanden? ALLE Treffer listen (doppelte Hostnamen = Warnfall).
    # Zweite Instanz ist ausdrücklich erwünscht: ohne explizit gewählten Hostnamen
    # bekommt die neue Instanz automatisch die nächste freie Nummer
    # (zcode-ai-server-2, -3, ...). Explizit per --hostname/--instance gewählt und
    # schon vorhanden → abbrechen und --update/--force anbieten.
    local all_ids existing
    all_ids=$(ct_ids_by_hostname "$CT_HOSTNAME" | tr '\n' ' ' | sed 's/ $//')
    if [[ -n "$all_ids" ]]; then
        existing=${all_ids%% *}
        if [[ "$all_ids" == *" "* ]]; then
            warn "MEHRERE Container mit Hostname '$CT_HOSTNAME': $all_ids"
            warn "--force löscht nur $existing – überzählige vorher manuell räumen:"
            warn "  pct stop <ID> && pct destroy <ID> --purge   (für jede doppelte ID)"
        fi
        if $FORCE_RECREATE; then
            warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an (nächste freie ID)."
            warn "ALLE Workspaces/Sessions in diesem Container gehen verloren!"
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        elif $HOSTNAME_EXPLICIT; then
            die "Container $all_ids mit Hostname '$CT_HOSTNAME' existiert bereits.\n  Update dieser Instanz (Daten bleiben):  ${ONE_LINER} --update --hostname $CT_HOSTNAME\n  Andere Instanz anlegen:            ${ONE_LINER} --instance NAME\n  Neu aufsetzen (löscht CT $existing):   ${ONE_LINER} --force --hostname $CT_HOSTNAME"
        else
            local new_hostname
            new_hostname=$(next_free_hostname "$CT_HOSTNAME")
            info "Container $existing ('$CT_HOSTNAME') existiert schon – lege eine weitere Instanz als '$new_hostname' an."
            info "Die neue Instanz bekommt eigene CT-ID, IP, Token und Workspaces."
            info "Tipp: gezielt benennen mit --instance NAME (z. B. --instance kunde2); dann auch für --update/--status/--uninstall mitgeben."
            CT_HOSTNAME="$new_hostname"
        fi
    fi

    # Debian-Template sicherstellen
    header "🧱 Container-Template"
    local template=""
    template=$(pveam list local 2>/dev/null | awk '{print $1}' | grep -o 'debian-12-standard[^ ]*' | sort -rV | head -1 || true)
    if [[ -z "$template" ]]; then
        info "Kein Debian-12-Template vorhanden – lade es herunter ..."
        pveam update
        template=$(pveam available --section system 2>/dev/null | grep -o 'debian-12-standard[^ ]*' | sort -rV | head -1 || true)
        if [[ -z "$template" ]]; then
            die "Kein debian-12-standard-Template gefunden (pveam available leer?)."
        fi
        pveam download local "$template"
    fi
    ok "Template: $template"

    # ID & Passwort
    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="zc-$(date +%s)"
        fi
    fi

    # Container anlegen
    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP},firewall=0"
    if [[ -n "$CT_GATEWAY" ]]; then
        net0+=",gateway=${CT_GATEWAY}"
    fi
    pct create "$CT_ID" "local:vztmpl/${template}" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged 1 \
        --features nesting=1 \
        --onboot 1 \
        --start 1 \
        --password "$CT_PASSWORD"
    ok "Container $CT_ID erstellt und gestartet"

    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update ZCode AI Server (neu bauen @ ${ZCODE_VERSION})"

    local ct_id
    if ! resolve_target_ct "update"; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' (oder Instanz davon) gefunden.\n  Erst installieren:  ${ONE_LINER}   |   gezielt:  --instance NAME / --hostname NAME / --id CT-ID"
    fi
    ct_id="$RESOLVED_CT_ID"
    CT_ID="$ct_id"

    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    # Keine HTTPS-Flags angegeben → bisherigen Modus aus dem CT übernehmen
    # (Marker /opt/zcode-ai/data/https-mode). Mit Flags gilt der neue Aufruf;
    # eigenes Zertifikat wird dann frisch in den CT kopiert.
    if ! $HTTPS_FLAGS_GIVEN; then
        local https_marker=""
        https_marker=$(pct exec "$ct_id" -- cat /opt/zcode-ai/data/https-mode 2>/dev/null || true)
        if [[ -n "$https_marker" ]]; then
            HTTPS_ENABLED=true
            HTTPS_PORT=$(printf '%s' "$https_marker" | awk '{for(i=1;i<=NF;i++) if($i ~ /^port=/) {sub(/^port=/,"",$i); print $i}}')
            HTTPS_DOMAIN=$(printf '%s' "$https_marker" | awk '{for(i=1;i<=NF;i++) if($i ~ /^domain=/) {sub(/^domain=/,"",$i); print $i}}')
            info "HTTPS-Modus aus dem Container übernommen (Port ${HTTPS_PORT}${HTTPS_DOMAIN:+, Domain ${HTTPS_DOMAIN}})."
        fi
    fi
    validate_tls_options

    run_inner_setup "$ct_id"
    verify_installation "$ct_id"

    ok "Update abgeschlossen – workspaces/, data/ (inkl. Access-Token) blieben erhalten."
    print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere ZCode AI Server"

    local ct_id
    if ! resolve_target_ct "uninstall"; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' (oder Instanz davon) gefunden – nichts zu tun."
        return 0
    fi
    ct_id="$RESOLVED_CT_ID"
    CT_ID="$ct_id"

    warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "Darin: alle Workspaces (/opt/zcode-ai/workspaces), Sessions und der Access-Token!"
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
# Status einer einzelnen Instanz. Der Backend-Port kommt – falls vorhanden –
# aus dem Marker des CT (Instanzen können mit --port abweichen), sonst Default.
print_ct_status() {
    local ct_id="$1" inst_host="${2:-$CT_HOSTNAME}"
    CT_ID="$ct_id"
    info "Instanz '$inst_host' (CT $ct_id):"

    local PORT="$PORT"
    local bp=""
    bp=$(pct exec "$ct_id" -- cat /opt/zcode-ai/data/backend-port 2>/dev/null || true)
    if [[ "$bp" =~ ^[0-9]+$ ]]; then
        PORT="$bp"
    fi

    pct list 2>/dev/null | awk -v id="$ct_id" '$1==id {print "Container:  " $1 " (" $2 ") – " $3 " – " $4 " – " $5}'
    # --status startet einen gestoppten Container NICHT – nur melden.
    if ! pct status "$ct_id" 2>/dev/null | grep -q "status: running"; then
        warn "Container ist gestoppt – Web-UI/Service nicht erreichbar."
        info "Starten:  pct start $ct_id   |   Update inkl. Start:  ${ONE_LINER} --update --hostname $inst_host"
        return 0
    fi
    if pct exec "$ct_id" -- systemctl is-active --quiet zcode-ai-server.service 2>/dev/null; then
        ok "Service:   zcode-ai-server.service läuft"
    else
        err "Service:   zcode-ai-server.service läuft NICHT"
        info "Logs:      pct exec $ct_id -- journalctl -u zcode-ai-server -e"
    fi

    local ip out
    ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ip" ]]; then
        ok "Web-UI:    http://${ip}:${PORT}  (Zugriff mit ?token=…)"
        # Gleiche Probe wie bei der Installation – nicht der SPA-Fallback.
        if out=$(web_stack_probe "$ct_id" 2>&1); then
            echo "$out"
            ok "Web-Stack:  UI + API (nur mit Token) + WebSocket in Ordnung"
        else
            echo "$out"
            err "Web-Stack:  unvollständig (siehe ✘-Zeilen; Logs: pct exec $ct_id -- journalctl -u zcode-ai-server -e)"
        fi
        local token
        token=$(pct exec "$ct_id" -- cat /opt/zcode-ai/data/access-token 2>/dev/null || true)
        if [[ -n "$token" ]]; then
            info "Token-URL: http://${ip}:${PORT}/?token=${token}"
        fi
        # HTTPS-Zustand steht im Marker des CT (vom Inner-Setup geschrieben) –
        # so zeigt --status auch ohne HTTPS-Flags im Aufruf den echten Stand.
        local https_marker_saved marker_port marker_domain
        https_marker_saved=$(pct exec "$ct_id" -- cat /opt/zcode-ai/data/https-mode 2>/dev/null || true)
        if [[ -n "$https_marker_saved" ]]; then
            marker_port=$(printf '%s' "$https_marker_saved" | awk '{for(i=1;i<=NF;i++) if($i ~ /^port=/) {sub(/^port=/,"",$i); print $i}}')
            marker_domain=$(printf '%s' "$https_marker_saved" | awk '{for(i=1;i<=NF;i++) if($i ~ /^domain=/) {sub(/^domain=/,"",$i); print $i}}')
            local saved_enabled="$HTTPS_ENABLED" saved_port="$HTTPS_PORT" saved_domain="$HTTPS_DOMAIN"
            HTTPS_PORT="${marker_port:-8443}"; HTTPS_DOMAIN="$marker_domain"
            if pct exec "$ct_id" -- systemctl is-active --quiet caddy.service 2>/dev/null; then
                ok "HTTPS:       Caddy läuft – $(https_base_url "$ip")  (Token-URL: $(https_base_url "$ip")/?token=${token})"
            else
                err "HTTPS:       Caddy läuft NICHT (Logs: pct exec $ct_id -- journalctl -u caddy -e)"
            fi
            if out=$(https_stack_probe "$ct_id" "$(https_probe_host "$ip" "$inst_host")" 2>&1); then
                echo "$out"
                ok "HTTPS-Stack: UI + API (nur mit Token) + wss in Ordnung"
            else
                echo "$out"
                err "HTTPS-Stack: unvollständig (siehe ✘-Zeilen oben)"
            fi
            HTTPS_ENABLED="$saved_enabled"; HTTPS_PORT="$saved_port"; HTTPS_DOMAIN="$saved_domain"
        fi
    else
        warn "Container hat keine IP (läuft er?)."
    fi

    local harness
    harness=$(pct exec "$ct_id" -- sh -c '/opt/node24/bin/node /opt/zcode-ai/runtime/current/bin/zcode.mjs --version 2>/dev/null || echo unbekannt' 2>/dev/null || true)
    info "Harness:   zcode ${harness:-unbekannt} (zai-org/ZCode)"
}

do_status() {
    header "📊 Status ZCode AI Server"

    # Ziele sammeln: explizites --id/--hostname/--instance → genau diese Instanz;
    # sonst alle Instanzen der Basis (Standard + Auto-/Named-Instanzen) nacheinander.
    local -a targets=()
    if [[ -n "$CT_ID" ]]; then
        if resolve_target_ct "status"; then
            targets=("$RESOLVED_CT_ID")
        fi
    elif $HOSTNAME_EXPLICIT; then
        mapfile -t targets < <(ct_ids_by_hostname "$CT_HOSTNAME")
    else
        mapfile -t targets < <(instance_candidate_ids)
    fi
    if [[ ${#targets[@]} -eq 0 ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' (oder Instanz davon) gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    if [[ ${#targets[@]} -gt 1 ]]; then
        info "${#targets[@]} Instanzen gefunden – Status pro Instanz (gezielt: --instance NAME oder --id <CT-ID>)."
        echo ""
    fi
    local tid thost
    for tid in "${targets[@]}"; do
        thost=$(pct list 2>/dev/null | awk -v id="$tid" '$1==id {print $NF; exit}')
        print_ct_status "$tid" "${thost:-$CT_HOSTNAME}"
        echo ""
    done
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
