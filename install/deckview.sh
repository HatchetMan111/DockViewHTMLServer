#!/usr/bin/env bash
# =============================================================================
#  DeckView – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/DockViewHTMLServer
#
#  Erstellt einen unprivilegierten LXC-Container (Debian 13, Fallback 12) und
#  installiert darin DeckView (https://github.com/DiegoHeer/deckview, AGPL-3.0):
#  selbstgehosteter Viewer für HTML-/PowerPoint-/PDF-Decks mit Kurzlinks, QR-
#  Code, Team-Freigabe, Versionen, Kommentaren und Analytics.
#
#  Architektur im Container: Docker CE + offizielles Image
#  ghcr.io/diegoheer/deckview:1 (kein Build im CT). SQLite + Decks liegen im
#  Docker-Volume deckview-data (/data). Zwei Betriebsmodi:
#    - Basic:  DeckView auf Port 3000 (eigener Reverse Proxy oder LAN/VPN)
#    - Caddy:  mit --domain <host> automatisch HTTPS auf 80/443 (Let's Encrypt)
#
#  WICHTIG: DeckView braucht zwingend einen OIDC-Provider (Authelia, Pocket ID,
#  Authentik, Keycloak, Zitadel, Tinyauth …) und eine öffentliche APP_URL.
#  Ohne OIDC_* antworten die Seiten mit HTTP 503 (/api/health bleibt 200);
#  die Konfiguration kann später in /opt/deckview/.env nachgetragen werden.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockViewHTMLServer/main/install/deckview.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --domain deck.example.com --oidc-issuer https://auth.example.com \
#          --oidc-client-id deckview --oidc-client-secret '...'
#
#  Update / Status / Deinstall / Debug:
#    ... " --update | ... " --status | ... " --uninstall --yes | ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_DISPLAY="DeckView"
APP_DIR="/opt/deckview"
CT_HOSTNAME="${CT_HOSTNAME:-deckview}"
CT_ID="${CT_ID:-${CTID:-}}"
CORES="${CORES:-${CPU:-2}}"
RAM="${RAM:-2048}"
SWAP="${SWAP:-1024}"
DISK="${DISK:-${ROOTFS:-8}}"
STORAGE="${STORAGE:-}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"
TEMPLATE="${TEMPLATE:-}"
BRIDGE="${BRIDGE:-vmbr0}"
VLAN="${VLAN:-}"
UNPRIVILEGED="${UNPRIVILEGED:-${UNPRIV:-1}}"
STATIC_IP="${STATIC_IP:-}"
GATEWAY="${GATEWAY:-}"
CT_PASSWORD="${CT_PASSWORD:-}"
PORT_EXPLICIT=0
if [[ -n "${HOST_PORT:-}" ]]; then
  PORT_EXPLICIT=1
elif [[ -n "${PORT:-}" ]]; then
  HOST_PORT="$PORT"; PORT_EXPLICIT=1
else
  HOST_PORT=3000
fi
TZ_EXPLICIT=0
if [[ -n "${TZ:-}" ]]; then TZ_ARG="$TZ"; TZ_EXPLICIT=1; else TZ_ARG="Europe/Berlin"; fi
VERSION_EXPLICIT=0
if [[ -z "${DECKVIEW_VERSION:-}" ]]; then DECKVIEW_VERSION=""; else VERSION_EXPLICIT=1; fi

# DeckView-Konfiguration (nur nicht-leere Werte werden an den CT übergeben)
DOMAIN="${DOMAIN:-}"
APP_URL="${APP_URL:-}"
OIDC_ISSUER="${OIDC_ISSUER:-}"
OIDC_CLIENT_ID="${OIDC_CLIENT_ID:-}"
OIDC_CLIENT_SECRET="${OIDC_CLIENT_SECRET:-}"
OIDC_PROVIDER_NAME="${OIDC_PROVIDER_NAME:-}"
OIDC_LOGOUT_URL="${OIDC_LOGOUT_URL:-}"
OIDC_REQUIRE_VERIFIED_EMAIL="${OIDC_REQUIRE_VERIFIED_EMAIL:-}"
SMTP_HOST="${SMTP_HOST:-}"
SMTP_PORT="${SMTP_PORT:-}"
SMTP_USER="${SMTP_USER:-}"
SMTP_PASSWORD="${SMTP_PASSWORD:-}"
SMTP_FROM="${SMTP_FROM:-}"
# Lokaler Login-Provider Dex (optional, statt eigenem OIDC-Provider)
DEX_ENABLED="${DEX_ENABLED:-}"       # "" = aus, "1" = Dex im CT, "0" = explizit aus
DEX_EMAIL="${DEX_EMAIL:-}"
DEX_PASSWORD="${DEX_PASSWORD:-}"     # Klartext nur an Inner (Hashen); nie in .env/Logs
DEX_PORT="${DEX_PORT:-}"
DEX_PASSWORD_GENERATED=0

# ── Modi / Laufzeit ─────────────────────────────────────────────────────────
MODE="install"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
INTERACTIVE=0
YES=0
DEBUG="${DEBUG:-0}"
LOG_FILE="${LOG_FILE:-/tmp/deckview-install.log}"
CURRENT_STAGE="Initialisierung"
STAGING_DIR=""
CT_ID_AUTO=0
CT_IP=""
SHOW_PASSWORD=0
ARGS=()

ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockViewHTMLServer/main/install/deckview.sh)"'
RAW_BASE="https://raw.githubusercontent.com/HatchetMan111/DockViewHTMLServer/main"
INNER_URL="${RAW_BASE}/install/deckview-inner.sh"

# ── Farben & Logging ────────────────────────────────────────────────────────
C_INFO='\033[1;36m'; C_OK='\033[1;32m'; C_WARN='\033[1;33m'; C_ERR='\033[1;31m'; C_HDR='\033[1;35m'; C_0='\033[0m'
info() { printf "${C_INFO}ℹ${C_0}  %b\n" "$*"; }
ok()   { printf "${C_OK}✔${C_0}  %b\n" "$*"; }
warn() { printf "${C_WARN}⚠${C_0}  %b\n" "$*" >&2; }
err()  { printf "${C_ERR}✖${C_0}  %b\n" "$*" >&2; }
die()  { err "$*"; exit 1; }
header() { printf "\n${C_HDR}═══ %b ═══${C_0}\n\n" "$*"; }

cleanup() {
  if [[ -n "${STAGING_DIR:-}" && -d "$STAGING_DIR" ]]; then
    rm -rf "$STAGING_DIR"
  fi
}
trap cleanup EXIT

# Fehlerkette: Exit-Code, Zeile, Befehl, Phase, CTID + Container-Diagnose
on_error() {
  local rc=$1 line=$2 cmd=$3
  err "Fehlerkette – Exit-Code ${rc} in Zeile ${line}"
  err "Fehlgeschlagener Befehl: ${cmd}"
  err "Phase: ${CURRENT_STAGE} | CTID: ${CT_ID:-<noch nicht gesetzt>}"
  if [[ -n "${STAGING_DIR:-}" && -d "$STAGING_DIR" ]]; then :; fi
  if [[ -n "${CT_ID:-}" ]] && ct_exists "$CT_ID" && ct_running "$CT_ID"; then
    err "--- Letzte Zeilen Setup-Log (CT ${CT_ID}: /var/log/deckview-setup.log) ---"
    pct exec "$CT_ID" -- tail -n 20 /var/log/deckview-setup.log 2>/dev/null | sed 's/^/    /' || true
    err "--- docker ps -a (Compose-Label, lock-frei) ---"
    pct exec "$CT_ID" -- timeout 15 docker ps -a --filter label=com.docker.compose.project=deckview 2>/dev/null | sed 's/^/    /' || true
    err "--- docker compose logs (letzte 30 Zeilen) ---"
    pct exec "$CT_ID" -- timeout 20 docker compose --project-directory "$APP_DIR" logs --tail 30 2>/dev/null | sed 's/^/    /' || true
    err "Container ${CT_ID} wurde NICHT gelöscht – Inspektion: pct enter ${CT_ID}"
  fi
  err "Vollständiges bash -x-Log: ${ONE_LINER} --debug   (Log: ${LOG_FILE})"
  exit "$rc"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

apply_debug() {
  if [[ "$DEBUG" == "1" ]]; then
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    exec > >(tee "$LOG_FILE") 2>&1
    set -x
  fi
}

# ── Hilfe ───────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
${APP_DISPLAY} — Proxmox-VE-Installer (v${INSTALLER_VERSION})

Verwendung:
  bash deckview.sh [OPTIONEN]

Container:
  --id, --ctid <ID>        CT-ID (Default: nächste freie via pvesh nextid)
  --hostname <NAME>        CT-Hostname (Default: ${CT_HOSTNAME})
  --cores <N>              vCPU (Default: ${CORES})
  --memory <MB>            RAM in MB (Default: ${RAM})
  --swap <MB>              Swap in MB (Default: ${SWAP})
  --rootfs, --disk <GB>    Disk in GB (Default: ${DISK})
  --storage <NAME>         Rootfs-Storage (Default: automatisch, Thin-Pool mit Platz)
  --template-storage <S>   Storage für vztmpl-Templates (Default: automatisch)
  --template <REF>         Template-Referenz erzwingen (z. B. local:vztmpl/…)
  --bridge <BRIDGE>        Netzwerk-Bridge (Default: ${BRIDGE})
  --vlan <TAG>             VLAN-Tag (optional)
  --ip <CIDR>              Statische IP inkl. Prefix, z. B. 10.0.0.5/24 (leer = DHCP)
  --gateway <IP>           Gateway (nötig bei --ip)
  --password <PW>          Root-Passwort des CT (leer = generieren)
  --privileged             Privilegierter CT (Default: unprivileged; nur bei Bedarf)
  --port <PORT>            Port im Basic-Modus (Default: ${HOST_PORT})
  --tz <TZ>                Zeitzone (Default: Europe/Berlin)

DeckView:
  --domain <HOST>          Domain für Caddy-HTTPS (z. B. deck.example.com);
                           ohne --domain läuft DeckView auf Port ${HOST_PORT} (eigener Proxy/LAN)
  --app-url <URL>          Öffentliche APP_URL (Default: https://<domain> bzw. http://<CT-IP>:<PORT>)
  --oidc-issuer <URL>      OIDC-Issuer (z. B. https://auth.example.com)
  --oidc-client-id <ID>    OIDC Client-ID
  --oidc-client-secret <S> OIDC Client-Secret
  --oidc-provider-name <N> Label auf dem Login-Button (Default: SSO)
  --oidc-logout-url <URL>  Logout-Weiterleitung des Providers (optional)
  --oidc-require-verified-email [=true|false]  Nur verifizierte E-Mails zulassen
  --version <TAG>          Image-Tag ghcr.io/diegoheer/deckview (Default: 1; z. B. 1.1.0)
  --smtp-host <HOST>       SMTP für Einladungen/Kommentar-Mails (optional, mit From)
  --smtp-port <PORT>       SMTP-Port (Default: 587, 465 = implizites TLS)
  --smtp-user <USER>       SMTP-Login
  --smtp-password <PW>     SMTP-Passwort
  --smtp-from <FROM>       Absender, z. B. "DeckView <deckview@example.com>"

Lokaler Login (Dex, ohne eigenen OIDC-Provider):
  --local-login            Dex-Container im CT einrichten (Benutzername/Passwort, ohne
                           Domain/HTTPS; OIDC_* werden automatisch auf Dex gesetzt)
  --no-local-login         Dex deaktivieren (dann wieder eigener OIDC-Provider nötig)
  --dex-email <MAIL>       Login-E-Mail für Dex (Default: admin@deckview.local)
  --dex-password <PW>      Login-Passwort für Dex (Default: generieren; mind. 8 Zeichen)
  --dex-port <PORT>        Port des Dex-Containers auf der CT-IP (Default: 3001)

Modi:
  --update                 DeckView im bestehenden CT aktualisieren
  --status                 Status von CT, Stack, Health und Konfiguration zeigen
  --uninstall              CT samt Daten löschen (nur mit --yes)
  --yes, --force           Bestätigung für --uninstall überspringen
  --non-interactive        Keine Rückfragen, Defaults + Umgebungsvariablen nutzen
  --debug                  Vollständiger bash -x-Trace (Log: ${LOG_FILE})
  -h, --help               Diese Hilfe

Umgebungsvariablen (Auswahl):
  CTID/CT_ID, HOSTNAME, CORES/CPU, RAM, SWAP, DISK/ROOTFS, STORAGE,
  TEMPLATE_STORAGE, TEMPLATE, BRIDGE, VLAN, STATIC_IP, GATEWAY, CT_PASSWORD,
  DOMAIN, APP_URL, OIDC_ISSUER, OIDC_CLIENT_ID, OIDC_CLIENT_SECRET,
  OIDC_PROVIDER_NAME, OIDC_LOGOUT_URL, OIDC_REQUIRE_VERIFIED_EMAIL,
  SMTP_HOST, SMTP_PORT, SMTP_USER, SMTP_PASSWORD, SMTP_FROM,
  DEX_ENABLED, DEX_EMAIL, DEX_PASSWORD, DEX_PORT,
  DECKVIEW_VERSION, HOST_PORT/PORT, TZ
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
parse_args() {
  if [[ "${0:-}" == -* ]]; then
    ARGS=("${0:-}" "$@")
  else
    ARGS=("$@")
  fi
  local i=0 a v
  while (( i < ${#ARGS[@]} )); do
    a="${ARGS[$i]}"
    case "$a" in
      --) ;;
      -h|--help) usage; exit 0 ;;
      --update) MODE="update" ;;
      --status) MODE="status" ;;
      --uninstall) MODE="uninstall" ;;
      --yes|--force) YES=1 ;;
      --non-interactive) NON_INTERACTIVE=1 ;;
      --debug|-x) DEBUG=1 ;;
      --privileged) UNPRIVILEGED=0 ;;
      --unprivileged) UNPRIVILEGED=1 ;;
      --oidc-require-verified-email) OIDC_REQUIRE_VERIFIED_EMAIL="true" ;;
      --oidc-require-verified-email=*) OIDC_REQUIRE_VERIFIED_EMAIL="${a#*=}" ;;
      --local-login) DEX_ENABLED="1" ;;
      --no-local-login) DEX_ENABLED="0" ;;
      --dex-email=*) DEX_EMAIL="${a#*=}" ;;
      --dex-password=*) DEX_PASSWORD="${a#*=}" ;;
      --dex-port=*) DEX_PORT="${a#*=}" ;;
      --id=*|--ctid=*|--ct-id=*) CT_ID="${a#*=}" ;;
      --hostname=*) CT_HOSTNAME="${a#*=}" ;;
      --cores=*) CORES="${a#*=}" ;;
      --memory=*) RAM="${a#*=}" ;;
      --swap=*) SWAP="${a#*=}" ;;
      --rootfs=*|--disk=*) DISK="${a#*=}" ;;
      --storage=*) STORAGE="${a#*=}" ;;
      --template-storage=*) TEMPLATE_STORAGE="${a#*=}" ;;
      --template=*) TEMPLATE="${a#*=}" ;;
      --bridge=*) BRIDGE="${a#*=}" ;;
      --vlan=*) VLAN="${a#*=}" ;;
      --ip=*) STATIC_IP="${a#*=}" ;;
      --gateway=*) GATEWAY="${a#*=}" ;;
      --password=*) CT_PASSWORD="${a#*=}" ;;
      --port=*) HOST_PORT="${a#*=}"; PORT_EXPLICIT=1 ;;
      --tz=*) TZ_ARG="${a#*=}"; TZ_EXPLICIT=1 ;;
      --domain=*) DOMAIN="${a#*=}" ;;
      --app-url=*) APP_URL="${a#*=}" ;;
      --oidc-issuer=*) OIDC_ISSUER="${a#*=}" ;;
      --oidc-client-id=*) OIDC_CLIENT_ID="${a#*=}" ;;
      --oidc-client-secret=*) OIDC_CLIENT_SECRET="${a#*=}" ;;
      --oidc-provider-name=*) OIDC_PROVIDER_NAME="${a#*=}" ;;
      --oidc-logout-url=*) OIDC_LOGOUT_URL="${a#*=}" ;;
      --version=*) DECKVIEW_VERSION="${a#*=}"; VERSION_EXPLICIT=1 ;;
      --smtp-host=*) SMTP_HOST="${a#*=}" ;;
      --smtp-port=*) SMTP_PORT="${a#*=}" ;;
      --smtp-user=*) SMTP_USER="${a#*=}" ;;
      --smtp-password=*) SMTP_PASSWORD="${a#*=}" ;;
      --smtp-from=*) SMTP_FROM="${a#*=}" ;;
      --id|--ctid|--ct-id|--hostname|--cores|--memory|--swap|--rootfs|--disk|\
      --storage|--template-storage|--template|--bridge|--vlan|--ip|--gateway|\
      --password|--port|--tz|--domain|--app-url|--oidc-issuer|--oidc-client-id|\
      --oidc-client-secret|--oidc-provider-name|--oidc-logout-url|--version|\
      --smtp-host|--smtp-port|--smtp-user|--smtp-password|--smtp-from|\
      --dex-email|--dex-password|--dex-port)
        i=$((i+1))
        if (( i >= ${#ARGS[@]} )); then die "Option '${a}' erwartet einen Wert."; fi
        v="${ARGS[$i]}"
        case "$a" in
          --id|--ctid|--ct-id) CT_ID="$v" ;;
          --hostname) CT_HOSTNAME="$v" ;;
          --cores) CORES="$v" ;;
          --memory) RAM="$v" ;;
          --swap) SWAP="$v" ;;
          --rootfs|--disk) DISK="$v" ;;
          --storage) STORAGE="$v" ;;
          --template-storage) TEMPLATE_STORAGE="$v" ;;
          --template) TEMPLATE="$v" ;;
          --bridge) BRIDGE="$v" ;;
          --vlan) VLAN="$v" ;;
          --ip) STATIC_IP="$v" ;;
          --gateway) GATEWAY="$v" ;;
          --password) CT_PASSWORD="$v" ;;
          --port) HOST_PORT="$v"; PORT_EXPLICIT=1 ;;
          --tz) TZ_ARG="$v"; TZ_EXPLICIT=1 ;;
          --domain) DOMAIN="$v" ;;
          --app-url) APP_URL="$v" ;;
          --oidc-issuer) OIDC_ISSUER="$v" ;;
          --oidc-client-id) OIDC_CLIENT_ID="$v" ;;
          --oidc-client-secret) OIDC_CLIENT_SECRET="$v" ;;
          --oidc-provider-name) OIDC_PROVIDER_NAME="$v" ;;
          --oidc-logout-url) OIDC_LOGOUT_URL="$v" ;;
          --version) DECKVIEW_VERSION="$v"; VERSION_EXPLICIT=1 ;;
          --smtp-host) SMTP_HOST="$v" ;;
          --smtp-port) SMTP_PORT="$v" ;;
          --smtp-user) SMTP_USER="$v" ;;
          --smtp-password) SMTP_PASSWORD="$v" ;;
          --smtp-from) SMTP_FROM="$v" ;;
          --dex-email) DEX_EMAIL="$v" ;;
          --dex-password) DEX_PASSWORD="$v" ;;
          --dex-port) DEX_PORT="$v" ;;
        esac
        ;;
      *) die "Unbekanntes Argument: '${a}' – Hilfe: ${ONE_LINER} --help" ;;
    esac
    i=$((i+1))
  done
}

# ── Host-Prüfungen ──────────────────────────────────────────────────────────
require_host_prereqs() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    die "Bitte als root ausführen (SSH auf den Proxmox-Host, sudo -i)."
  fi
  local tool
  for tool in pct pveam pvesm pvesh curl openssl; do
    command -v "$tool" >/dev/null 2>&1 || die "'${tool}' nicht gefunden – dieses Script muss AUF dem Proxmox-Host laufen."
  done
  if command -v ip >/dev/null 2>&1 && ! ip link show "$BRIDGE" >/dev/null 2>&1; then
    warn "Bridge '${BRIDGE}' nicht gefunden – falls pct create am Netzwerk scheitert: --bridge <name> setzen."
  fi
}

# ── Interaktion ─────────────────────────────────────────────────────────────
ask() { # <prompt> <default> <zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if [[ "$INTERACTIVE" != "1" ]]; then
    printf -v "$__var" '%s' "$default"
    return 0
  fi
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer || true
  else
    read -erp "${prompt}: " answer || true
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default: y|n>
  local prompt=$1 default=${2:-n} answer="" hint="[j/N]"
  if [[ "$default" == "y" ]]; then hint="[J/n]"; fi
  if [[ "$INTERACTIVE" != "1" ]]; then
    [[ "$default" == "y" ]]
    return $?
  fi
  read -r -p "${prompt} ${hint}: " answer || true
  answer="${answer:-$default}"
  [[ "$answer" =~ ^[jJyY]$ ]]
}

ask_secret() { # <prompt> <default> <zielvariable> – Default (gesetzt) nicht anzeigen
  local prompt=$1 default=$2 __var=$3 answer=""
  if [[ "$INTERACTIVE" != "1" || -n "$default" ]]; then
    printf -v "$__var" '%s' "$default"
    return 0
  fi
  read -rsp "${prompt} (wird nicht angezeigt): " answer || true
  echo
  printf -v "$__var" '%s' "${answer:-$default}"
}

# ── Validierung ─────────────────────────────────────────────────────────────
is_uint() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }
is_url()  { [[ "${1:-}" =~ ^https?://[^[:space:]]+$ ]]; }

is_ipv4() {
  local ip=${1:-} o
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
    (( 10#$o <= 255 )) || return 1
  done
  return 0
}

is_cidr() {
  local cidr=${1:-} ip mask
  [[ "$cidr" == */* ]] || return 1
  ip="${cidr%/*}"; mask="${cidr#*/}"
  is_ipv4 "$ip" || return 1
  [[ "$mask" =~ ^[0-9]{1,2}$ ]] || return 1
  (( 10#$mask <= 32 )) || return 1
  return 0
}

normalize_bool_host() {
  local lc=""
  lc="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  case "$lc" in
    true|yes|1|j|ja) printf 'true' ;;
    false|no|0|n|nein) printf 'false' ;;
    "") printf '' ;;
    *) return 1 ;;
  esac
}

validate_settings() {
  if [[ -n "$CT_ID" ]]; then
    is_uint "$CT_ID" || die "CT-ID muss numerisch sein (erhalten: '${CT_ID}')."
    (( 10#$CT_ID >= 100 && 10#$CT_ID <= 999999999 )) || die "CT-ID muss zwischen 100 und 999999999 liegen."
  fi
  [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "Ungültiger Hostname '${CT_HOSTNAME}' (kleine Buchstaben/Ziffern/Bindestrich)."
  is_uint "$CORES" && (( 10#$CORES >= 1 && 10#$CORES <= 128 )) || die "CPU-Kerne ungültig: '${CORES}' (1–128)."
  is_uint "$RAM" && (( 10#$RAM >= 512 && 10#$RAM <= 1048576 )) || die "RAM ungültig: '${RAM}' MB (mind. 512)."
  is_uint "$SWAP" && (( 10#$SWAP <= 1048576 )) || die "SWAP ungültig: '${SWAP}' MB."
  is_uint "$DISK" && (( 10#$DISK >= 4 && 10#$DISK <= 4096 )) || die "Disk ungültig: '${DISK}' GB (mind. 4)."
  is_uint "$HOST_PORT" && (( 10#$HOST_PORT >= 1 && 10#$HOST_PORT <= 65535 )) || die "Port ungültig: '${HOST_PORT}'."
  [[ -n "$BRIDGE" ]] || die "Bridge darf nicht leer sein."
  if [[ -n "$VLAN" ]]; then
    is_uint "$VLAN" && (( 10#$VLAN >= 1 && 10#$VLAN <= 4094 )) || die "VLAN-Tag ungültig: '${VLAN}' (1–4094)."
  fi
  [[ "$UNPRIVILEGED" == "0" || "$UNPRIVILEGED" == "1" ]] || die "UNPRIVILEGED muss 0 oder 1 sein."

  if [[ -n "$STATIC_IP" ]]; then
    is_cidr "$STATIC_IP" || die "Statische IP ungültig: '${STATIC_IP}' (Format z. B. 10.0.0.5/24)."
    [[ -n "$GATEWAY" ]] || die "Bei statischer IP (--ip) ist --gateway nötig."
  fi
  if [[ -n "$GATEWAY" ]]; then
    is_ipv4 "$GATEWAY" || die "Gateway ungültig: '${GATEWAY}'."
  fi

  if [[ -n "$DOMAIN" ]]; then
    [[ "$DOMAIN" =~ ^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}$ ]] || die "Domain ungültig: '${DOMAIN}' (nur Hostname, z. B. deck.example.com – kein https:// oder Pfad)."
  fi
  if [[ -n "$APP_URL" ]]; then
    is_url "$APP_URL" || die "APP_URL ungültig: '${APP_URL}' (Format http(s)://…)."
  fi
  if [[ -n "$OIDC_ISSUER" ]]; then
    is_url "$OIDC_ISSUER" || die "OIDC_ISSUER ungültig: '${OIDC_ISSUER}' (Format http(s)://…)."
  fi
  if [[ -n "$OIDC_LOGOUT_URL" ]]; then
    is_url "$OIDC_LOGOUT_URL" || die "OIDC_LOGOUT_URL ungültig: '${OIDC_LOGOUT_URL}'."
  fi
  if [[ -n "$OIDC_REQUIRE_VERIFIED_EMAIL" ]]; then
    local nb=""
    nb="$(normalize_bool_host "$OIDC_REQUIRE_VERIFIED_EMAIL")" || die "OIDC_REQUIRE_VERIFIED_EMAIL ungültig: '${OIDC_REQUIRE_VERIFIED_EMAIL}' (true/false)."
    OIDC_REQUIRE_VERIFIED_EMAIL="$nb"
  fi
  if [[ -n "$SMTP_PORT" ]]; then
    is_uint "$SMTP_PORT" && (( 10#$SMTP_PORT >= 1 && 10#$SMTP_PORT <= 65535 )) || die "SMTP_PORT ungültig: '${SMTP_PORT}'."
  fi
  if [[ -n "$SMTP_USER" && -z "$SMTP_PASSWORD" ]] || [[ -z "$SMTP_USER" && -n "$SMTP_PASSWORD" ]]; then
    warn "SMTP_USER und SMTP_PASSWORD sollten zusammen gesetzt sein – DeckView ignoriert sonst die E-Mail-Konfiguration."
  fi
  if [[ -n "$SMTP_HOST" && -z "$SMTP_FROM" ]]; then
    warn "SMTP_HOST ohne SMTP_FROM – DeckView benötigt beides für E-Mail (E-Mail bleibt sonst aus)."
  fi
  if [[ -n "$DECKVIEW_VERSION" ]]; then
    [[ "$DECKVIEW_VERSION" =~ ^[A-Za-z0-9._-]+$ ]] || die "Image-Tag ungültig: '${DECKVIEW_VERSION}'."
  fi
  case "${DEX_ENABLED:-}" in
    ""|0|1) ;;
    *) die "DEX_ENABLED muss 0 oder 1 sein (erhalten: '${DEX_ENABLED}')." ;;
  esac
  if [[ -n "${DEX_PORT:-}" ]]; then
    is_uint "$DEX_PORT" && (( 10#$DEX_PORT >= 1 && 10#$DEX_PORT <= 65535 )) || die "Dex-Port ungültig: '${DEX_PORT}'."
  fi
  if [[ -n "${DEX_EMAIL:-}" ]]; then
    [[ "$DEX_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "Dex-E-Mail ungültig: '${DEX_EMAIL}'."
  fi
  if [[ -n "${DEX_PASSWORD:-}" && ${#DEX_PASSWORD} -lt 8 ]]; then
    die "Dex-Passwort muss mindestens 8 Zeichen lang sein."
  fi
  [[ "$TZ_ARG" =~ ^[A-Za-z0-9_+/-]+$ ]] || die "Zeitzone ungültig: '${TZ_ARG}'."
  return 0
}

# ── Storage / Template / IDs ────────────────────────────────────────────────
pick_storage() {
  local disk_kib=$(( DISK * 1024 * 1024 ))
  if [[ -n "$STORAGE" ]]; then
    local line avail=""
    line="$(pvesm status --content rootdir 2>/dev/null | awk -v s="$STORAGE" 'NR>1 && $1==s {print; exit}' || true)"
    [[ -n "$line" ]] || die "Storage '${STORAGE}' existiert nicht oder unterstützt kein rootdir (pvesm status --content rootdir)."
    avail="$(printf '%s\n' "$line" | awk '{print $6}')"
    if is_uint "$avail" && (( avail > 0 && avail < disk_kib )); then
      warn "Storage '${STORAGE}' hat nur $(( avail / 1024 / 1024 )) GB frei – ${DISK} GB angefordert (pct create könnte scheitern)."
    fi
    return 0
  fi
  local -a thin=() dirs=()
  local name type status avail
  while read -r name type status _ _ avail _; do
    [[ -n "${name:-}" && "$status" == "active" ]] || continue
    is_uint "$avail" || avail=0
    (( avail >= disk_kib )) || continue
    case "$type" in
      lvmthin|zfspool|btrfs) thin+=("$name") ;;
      dir|lvm) dirs+=("$name") ;;
    esac
  done < <(pvesm status --content rootdir 2>/dev/null || true)
  if (( ${#thin[@]} > 0 )); then
    STORAGE="${thin[0]}"
    info "Storage automatisch gewählt: ${STORAGE} (Thin-Pool, genug Platz für ${DISK} GB)"
  elif (( ${#dirs[@]} > 0 )); then
    STORAGE="${dirs[0]}"
    warn "Kein Thin-Pool mit ≥ ${DISK} GB frei – nutze '${STORAGE}' (${dirs[0]}). Host-Platte/Platz prüfen!"
  else
    die "Kein Storage mit rootdir und ≥ ${DISK} GB frei (pvesm status --content rootdir) – --storage <name> setzen oder --rootfs verkleinern."
  fi
}

template_arch() {
  local arch
  arch="$(dpkg --print-architecture 2>/dev/null || true)"
  case "$arch" in
    amd64|arm64) ;;
    *)
      case "$(uname -m 2>/dev/null || true)" in
        x86_64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *) arch="amd64" ;;
      esac
      ;;
  esac
  printf '%s' "$arch"
}

pick_template_storage() {
  if [[ -n "$TEMPLATE_STORAGE" ]]; then
    printf '%s' "$TEMPLATE_STORAGE"
    return 0
  fi
  local s=""
  s="$(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 && $1=="local" && $3=="active" {print $1; exit}' || true)"
  if [[ -z "$s" ]]; then
    s="$(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 && $3=="active" {print $1; exit}' || true)"
  fi
  [[ -n "$s" ]] || die "Kein Storage für Templates (vztmpl) gefunden – --template-storage <name> setzen."
  printf '%s' "$s"
}

pick_template() {
  if [[ -n "$TEMPLATE" ]]; then
    local ref="$TEMPLATE"
    if [[ "$ref" != *:* ]]; then ref="local:${ref}"; fi
    printf '%s' "$ref"
    return 0
  fi
  local ts arch t=""
  ts="$(pick_template_storage)"
  arch="$(template_arch)"
  t="$(pveam list "$ts" 2>/dev/null | grep -oE "vztmpl/debian-13-standard[^[:space:]]*_${arch}\.tar\.zst" | LC_ALL=C sort -rV | head -n1 || true)"
  if [[ -z "$t" ]]; then
    t="$(pveam list "$ts" 2>/dev/null | grep -oE "vztmpl/debian-12-standard[^[:space:]]*_${arch}\.tar\.zst" | LC_ALL=C sort -rV | head -n1 || true)"
    if [[ -n "$t" ]]; then info "Debian 13 nicht lokal – nutze Debian 12 (${t})." >&2; fi
  fi
  if [[ -z "$t" ]]; then
    info "Kein Debian-12/13-Template für '${arch}' auf '${ts}' – lade es via pveam ..." >&2
    pveam update >/dev/null 2>&1 || true
    t="$(pveam available --section system 2>/dev/null | grep -oE "debian-13-standard[^[:space:]]*_${arch}\.tar\.zst" | LC_ALL=C sort -rV | head -n1 || true)"
    if [[ -z "$t" ]]; then
      t="$(pveam available --section system 2>/dev/null | grep -oE "debian-12-standard[^[:space:]]*_${arch}\.tar\.zst" | LC_ALL=C sort -rV | head -n1 || true)"
    fi
    [[ -n "$t" ]] || die "Kein Debian-12/13-Template für Architektur '${arch}' verfügbar (pveam available) – 'pveam update' / Netz prüfen."
    pveam download "$ts" "$t" >&2 || die "Template-Download fehlgeschlagen: ${t} auf '${ts}'."
    t="vztmpl/${t}"
  fi
  ok "Template (${arch}): ${ts}:${t}" >&2
  printf '%s' "${ts}:${t}"
}

# ── CT-Helfer ───────────────────────────────────────────────────────────────
ct_exists() {
  pct list 2>/dev/null | awk -v id="$1" 'NR>1 && $1==id {found=1} END {exit found?0:1}'
}

ct_running() {
  local st
  st="$(pct status "$1" 2>/dev/null | awk '{print $NF}' || true)"
  [[ "$st" == "running" ]]
}

ct_hostname_of() {
  pct config "$1" 2>/dev/null | awk -F': ' '$1=="hostname" {print $2; exit}' || true
}

ct_cfg() { # <ctid> <key> – Wert aus pct config (z. B. cores, memory, rootfs)
  pct config "$1" 2>/dev/null | awk -F': ' -v k="$2" '$1==k {print $2; exit}' || true
}

find_ct_by_hostname() {
  # Name steht in `pct list` immer in der letzten Spalte (auch bei leerer
  # Lock-Spalte). KEIN pct-config-Fallback über alle CTs: auf Hosts mit vielen
  # Containern dauert das pro Aufruf Minuten (jeder pct-Aufruf ~1–3 s).
  local id=""
  id="$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" 'NR>1 && $NF==h {print $1; exit}' || true)"
  if [[ -n "$id" ]]; then
    printf '%s' "$id"
  fi
  return 0
}

id_in_use() {
  local id=$1
  ct_exists "$id" && return 0
  if command -v qm >/dev/null 2>&1 && qm status "$id" &>/dev/null; then
    return 0
  fi
  return 1
}

find_free_id() {
  local id="" used
  if command -v pvesh >/dev/null 2>&1; then
    id="$(pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]"' || true)"
  fi
  if is_uint "$id" && (( 10#$id >= 100 )); then
    while id_in_use "$id"; do id=$(( 10#$id + 1 )); done
    printf '%s' "$id"
    return 0
  fi
  used="$({ pct list 2>/dev/null; if command -v qm >/dev/null 2>&1; then qm list 2>/dev/null; fi; } | awk 'NR>1 {print $1}' || true)"
  id=200
  while printf '%s\n' "$used" | awk -v i="$id" '$1==i {found=1} END {exit found?0:1}'; do
    id=$((id + 1))
  done
  printf '%s' "$id"
}

get_ct_ip() {
  pct exec "$1" -- hostname -I 2>/dev/null | awk '{print $1}' || true
}

wait_ct_network() {
  local id=$1 tries=0 ip=""
  info "Warte auf Netzwerk im CT ${id} ..." >&2
  while (( tries < 45 )); do
    ip="$(get_ct_ip "$id")"
    if [[ -n "$ip" ]]; then
      ok "CT-IP: ${ip}" >&2
      printf '%s' "$ip"
      return 0
    fi
    sleep 2
    tries=$((tries + 1))
  done
  die "CT ${id} hat nach 90 s keine IP – DHCP/Bridge/statische IP prüfen ('pct exec ${id} -- ip a')."
}

verify_ct_started() {
  local id=$1 tries=0 st=""
  info "Prüfe, ob CT ${id} wirklich läuft ..."
  while (( tries < 15 )); do
    st="$(pct status "$id" 2>/dev/null | awk '{print $NF}' || true)"
    if [[ "$st" == "running" ]]; then
      ok "CT ${id} läuft."
      return 0
    fi
    sleep 2
    tries=$((tries + 1))
  done
  die "CT ${id} läuft NICHT, obwohl der Start erfolgreich gemeldet wurde (Spawn-Fail – meist Arch-Mismatch des Templates). Aufräumen: pct stop ${id} && pct destroy ${id} --purge"
}

ensure_ct_running() {
  local id=$1
  if ct_running "$id"; then
    return 0
  fi
  warn "CT ${id} ist gestoppt – starte ihn ..."
  pct start "$id" || die "CT ${id} lässt sich nicht starten – pct status ${id} / pct config ${id} prüfen."
  verify_ct_started "$id"
  wait_ct_network "$id" >/dev/null
}

# ── CT erstellen ────────────────────────────────────────────────────────────
create_ct() {
  local template_ref=$1 net0
  if [[ -n "$STATIC_IP" ]]; then
    net0="name=eth0,bridge=${BRIDGE},ip=${STATIC_IP},gw=${GATEWAY}"
  else
    net0="name=eth0,bridge=${BRIDGE},ip=dhcp"
  fi
  if [[ -n "$VLAN" ]]; then net0="${net0},tag=${VLAN}"; fi
  local -a extra=()
  if [[ "$UNPRIVILEGED" == "0" ]]; then
    warn "Privilegierter Container gewählt: mehr Rechte im Host-Kernel (nur wenn nötig)."
  fi
  [[ -n "$CT_PASSWORD" ]] && extra+=(--password "$CT_PASSWORD")
  info "Erstelle LXC ${CT_ID}: Hostname '${CT_HOSTNAME}', ${CORES} vCPU / ${RAM} MB RAM / ${DISK} GB @ ${STORAGE}, unprivileged=${UNPRIVILEGED}, onboot=1 ..."
  local create_out=""
  if ! create_out="$(pct create "$CT_ID" "$template_ref" \
       --hostname "$CT_HOSTNAME" \
       --cores "$CORES" --memory "$RAM" --swap "$SWAP" \
       --rootfs "${STORAGE}:${DISK}" \
       --net0 "$net0" \
       --features "nesting=1,keyctl=1" \
       --unprivileged "$UNPRIVILEGED" \
       --onboot 1 \
       --start 1 \
       "${extra[@]}" \
       --description "${APP_DISPLAY} (DockViewHTMLServer-Installer)" 2>&1)"; then
    [[ -n "$create_out" ]] && printf '%s\n' "$create_out" >&2
    # SICHERHEIT: Nur einen WIRKLICH von uns halb angelegten CT aufräumen.
    # Bei "already exists" (Race durch parallelen CT) oder fremder Konfiguration
    # NIE löschen – sonst wird ein fremder Container zerstört!
    if ct_exists "$CT_ID" && [[ "$create_out" != *"already exists"* ]]; then
      local hn_chk desc_chk
      hn_chk="$(ct_hostname_of "$CT_ID")"
      desc_chk="$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '$1=="description" {print $2; exit}' || true)"
      if [[ "$hn_chk" == "$CT_HOSTNAME" && "$desc_chk" == *"DockViewHTMLServer-Installer"* ]]; then
        warn "pct create fehlgeschlagen, halbfertigen CT ${CT_ID} aufräumen ..."
        pct destroy "$CT_ID" --purge 2>/dev/null || pct destroy "$CT_ID" 2>/dev/null || true
      else
        warn "CT ${CT_ID} gehört nicht zu diesem Installer – wird NICHT gelöscht."
      fi
    fi
    die "pct create fehlgeschlagen – Fehler oben lesen (Storage/Template/ID/Netz prüfen). Erneut versuchen: ${ONE_LINER}"
  fi
  ok "CT ${CT_ID} erstellt."
}

# ── Inner-Setup vorbereiten + ausführen ─────────────────────────────────────
fetch_inner() {
  local dest=$1
  if [[ -n "${DECKVIEW_ASSET_DIR:-}" && -f "${DECKVIEW_ASSET_DIR}/deckview-inner.sh" ]]; then
    cp "${DECKVIEW_ASSET_DIR}/deckview-inner.sh" "$dest"
  elif ! curl -fsSL --proto '=https' --tlsv1.2 -o "$dest" "$INNER_URL"; then
    rm -f "$dest"
    die "Download fehlgeschlagen (Inner-Script): ${INNER_URL} – Host-DNS/Netz prüfen, dann erneut: ${ONE_LINER}"
  fi
  if ! grep -q 'DECKVIEW-INNER-VERSION' "$dest"; then
    rm -f "$dest"
    die "Inner-Script ohne Versions-Marker geladen (Raw-CDN-Lag?) – 1–2 Minuten warten, dann erneut: ${ONE_LINER}"
  fi
}

write_conf_file() { # <outfile> <run_mode> – nur explizit gesetzte Werte
  local out=$1 run_mode=$2 local_url="$APP_URL"
  : > "$out"
  _conf_put() { # name value
    local name=$1 value=$2
    [[ -n "$value" ]] || return 0
    printf 'CONF_%s=%q\n' "$name" "$value" >> "$out"
  }
  _conf_put DECKVIEW_DOMAIN "$DOMAIN"
  if [[ -z "$local_url" && "$run_mode" == "install" && -z "$DOMAIN" && -n "$CT_IP" ]]; then
    local_url="http://${CT_IP}:${HOST_PORT}"
  fi
  _conf_put APP_URL "$local_url"
  if [[ -n "$OIDC_ISSUER" ]]; then _conf_put OIDC_ISSUER "$OIDC_ISSUER"; fi
  if [[ -n "$OIDC_CLIENT_ID" ]]; then _conf_put OIDC_CLIENT_ID "$OIDC_CLIENT_ID"; fi
  if [[ -n "$OIDC_CLIENT_SECRET" ]]; then _conf_put OIDC_CLIENT_SECRET "$OIDC_CLIENT_SECRET"; fi
  if [[ -n "$OIDC_PROVIDER_NAME" ]]; then _conf_put OIDC_PROVIDER_NAME "$OIDC_PROVIDER_NAME"; fi
  if [[ -n "$OIDC_LOGOUT_URL" ]]; then _conf_put OIDC_LOGOUT_URL "$OIDC_LOGOUT_URL"; fi
  if [[ -n "$OIDC_REQUIRE_VERIFIED_EMAIL" ]]; then _conf_put OIDC_REQUIRE_VERIFIED_EMAIL "$OIDC_REQUIRE_VERIFIED_EMAIL"; fi
  if [[ -n "$SMTP_HOST" ]]; then _conf_put SMTP_HOST "$SMTP_HOST"; fi
  if [[ -n "$SMTP_PORT" ]]; then _conf_put SMTP_PORT "$SMTP_PORT"; fi
  if [[ -n "$SMTP_USER" ]]; then _conf_put SMTP_USER "$SMTP_USER"; fi
  if [[ -n "$SMTP_PASSWORD" ]]; then _conf_put SMTP_PASSWORD "$SMTP_PASSWORD"; fi
  if [[ -n "$SMTP_FROM" ]]; then _conf_put SMTP_FROM "$SMTP_FROM"; fi
  if [[ -n "${DEX_ENABLED:-}" ]]; then _conf_put DEX_ENABLED "$DEX_ENABLED"; fi
  if [[ -n "${DEX_EMAIL:-}" ]]; then _conf_put DEX_EMAIL "$DEX_EMAIL"; fi
  if [[ -n "${DEX_PASSWORD:-}" ]]; then _conf_put DEX_PASSWORD "$DEX_PASSWORD"; fi
  if [[ -n "${DEX_PORT:-}" ]]; then _conf_put DEX_PORT "$DEX_PORT"; fi
  if [[ "$VERSION_EXPLICIT" == "1" ]]; then _conf_put DECKVIEW_IMAGE_TAG "$DECKVIEW_VERSION"; fi
  if [[ "$PORT_EXPLICIT" == "1" ]]; then _conf_put HOST_PORT "$HOST_PORT"; fi
  if [[ "$TZ_EXPLICIT" == "1" ]]; then _conf_put TZ "$TZ_ARG"; fi
  chmod 0600 "$out"
}

prepare_and_run_inner() {
  local run_mode=$1
  [[ -n "$STAGING_DIR" && -d "$STAGING_DIR" ]] || STAGING_DIR="$(mktemp -d /tmp/deckview-staging.XXXXXX)"
  local inner_local="${STAGING_DIR}/deckview-inner.sh"
  local conf_local="${STAGING_DIR}/deckview-install.conf"

  CURRENT_STAGE="Inner-Setup vorbereiten"
  info "Lade Installer-Bestandteile (Inner-Script) ..."
  fetch_inner "$inner_local"

  # Dex-Passwort: nur generieren, wenn kein Passwort übergeben wurde UND im CT
  # noch kein Hash existiert (Update mit bestehendem Dex-Login erhält den Hash).
  DEX_PASSWORD_GENERATED=0
  if [[ "${DEX_ENABLED:-}" == "1" && -z "${DEX_PASSWORD:-}" ]]; then
    local existing_hash=""
    if [[ "$run_mode" == "update" ]]; then
      existing_hash="$(env_val "$(read_ct_env_for "$CT_ID")" DEX_PASSWORD_HASH)"
    fi
    # Nur einen echten bcrypt-Hash akzeptieren (53 Zeichen nach $2a$10$);
    # kaputte/verschmutzte Werte führen zu einem neu generierten Passwort.
    local hash_re='^\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}$'
    if [[ -z "$existing_hash" || ! "$existing_hash" =~ $hash_re ]]; then
      DEX_PASSWORD="$(openssl rand -hex 10)"
      DEX_PASSWORD_GENERATED=1
    fi
  fi

  write_conf_file "$conf_local" "$run_mode"

  info "Schiebe Bestandteile in CT ${CT_ID} ..."
  pct exec "$CT_ID" -- mkdir -p "$APP_DIR" /root
  pct push "$CT_ID" "$inner_local" /root/deckview-inner.sh --perms 0700
  pct push "$CT_ID" "$conf_local" /root/deckview-install.conf --perms 0600

  CURRENT_STAGE="Inner-Setup"
  info "Führe Inner-Setup im CT aus (Modus: ${run_mode}) – Docker/Image-Pull können einige Minuten dauern ..."
  if ! pct exec "$CT_ID" -- env \
       MODE="$run_mode" APP_DIR="$APP_DIR" CONF_FILE="/root/deckview-install.conf" \
       bash -c 'set -o pipefail; bash /root/deckview-inner.sh 2>&1 | tee /var/log/deckview-setup.log'; then
    die "Inner-Setup fehlgeschlagen – Log im CT: 'pct exec ${CT_ID} -- tail -n 100 /var/log/deckview-setup.log'"
  fi
  ok "Inner-Setup abgeschlossen."
}

# ── CT-.env lesen ───────────────────────────────────────────────────────────
read_ct_env_for() { # <ctid>
  pct exec "$1" -- cat "${APP_DIR}/.env" 2>/dev/null || true
}

env_val() { # <content> <key>
  local content=$1 key=$2 val="" line=""
  line="$(printf '%s\n' "$content" | awk -v k="$key" 'index($0, k "=")==1 {v=substr($0, length(k)+2)} END {if (v!="") print v}')"
  val="$line"
  if [[ ${#val} -ge 2 && "$val" == \'*\' ]]; then val="${val:1:${#val}-2}"; fi
  if [[ ${#val} -ge 2 && "$val" == \"*\" ]]; then val="${val:1:${#val}-2}"; fi
  printf '%s' "$val"
}

# ── Verifikation ────────────────────────────────────────────────────────────
verify_installation() {
  local id=$1 ip=$2
  CURRENT_STAGE="Verifikation"
  ensure_ct_running "$id"

  if [[ "$(pct exec "$id" -- systemctl is-active docker 2>/dev/null || true)" != "active" ]]; then
    die "Docker-Daemon im CT ${id} nicht aktiv ('systemctl is-active docker' ≠ active)."
  fi

  local running=""
  running="$(pct exec "$id" -- docker ps --filter label=com.docker.compose.project=deckview --filter status=running --format '{{.Names}}' 2>/dev/null || true)"
  if ! printf '%s\n' "$running" | grep -qx 'deckview'; then
    die "DeckView-Container läuft nicht (docker ps: '${running:-leer}') – Logs: 'pct exec ${id} -- docker compose -f ${APP_DIR}/docker-compose.yml logs'"
  fi

  local content domain app_url port code
  content="$(read_ct_env_for "$id")"
  domain="$(env_val "$content" DECKVIEW_DOMAIN)"
  app_url="$(env_val "$content" APP_URL)"
  port="$(env_val "$content" HOST_PORT)"
  [[ -n "$port" ]] || port=3000

  if [[ -n "$domain" ]]; then
    if ! printf '%s\n' "$running" | grep -qx 'deckview-caddy'; then
      die "Caddy-Container läuft nicht (docker ps: '${running:-leer}') – Logs: 'pct exec ${id} -- docker compose -f ${APP_DIR}/docker-compose.yml logs caddy'"
    fi
    code="$(pct exec "$id" -- curl -sL -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:${port}/api/health" || true)"
    [[ "$code" == "200" ]] || die "Health-Check im CT fehlgeschlagen (HTTP '${code:-keine Antwort}' auf 127.0.0.1:${port}/api/health)."
    ok "Health-Check im CT ok (HTTP 200)."
    code="$(curl -sL -o /dev/null -m 8 -w '%{http_code}' "https://${domain}/api/health" || true)"
    if [[ "$code" == "200" ]]; then
      ok "HTTPS-Health über https://${domain}/api/health (HTTP 200)."
    else
      warn "https://${domain}/api/health noch nicht erreichbar (HTTP ${code:-keine Antwort}): DNS A/AAAA auf ${ip} zeigen und Ports 80/443 zum CT freigeben – Caddy holt das Zertifikat dann automatisch."
    fi
  else
    code="$(curl -sL -o /dev/null -m 8 -w '%{http_code}' "http://${ip}:${port}/api/health" || true)"
    [[ "$code" == "200" ]] || die "Health-Check vom Host fehlgeschlagen (HTTP '${code:-keine Antwort}' auf http://${ip}:${port}/api/health)."
    ok "Health-Check vom Host ok (HTTP 200 auf Port ${port})."
  fi

  # Lokaler Dex-Login: Container läuft + Discovery vom Host erreichbar
  local dex_enabled dex_port dex_code
  dex_enabled="$(env_val "$content" DEX_ENABLED)"
  if [[ "$dex_enabled" == "1" ]]; then
    if ! printf '%s\n' "$running" | grep -qx 'deckview-dex'; then
      die "Dex-Container läuft nicht (docker ps: '${running:-leer}') – Logs: 'pct exec ${id} -- docker compose -f ${APP_DIR}/docker-compose.yml logs dex'"
    fi
    dex_port="$(env_val "$content" DEX_PORT)"
    [[ -n "$dex_port" ]] || dex_port=3001
    dex_code="$(curl -sL -o /dev/null -m 8 -w '%{http_code}' "http://${ip}:${dex_port}/dex/.well-known/openid-configuration" || true)"
    if [[ "$dex_code" == "200" ]]; then
      ok "Dex-OIDC-Provider erreichbar: http://${ip}:${dex_port}/dex (HTTP 200)."
    else
      die "Dex-Discovery vom Host nicht erreichbar (HTTP '${dex_code:-keine Antwort}' auf http://${ip}:${dex_port}/dex/.well-known/openid-configuration)."
    fi
  fi

  # Root-Seite: 503 bedeutet nur, dass APP_URL/OIDC_* noch fehlen (kein Install-Fehler)
  code="$(pct exec "$id" -- curl -sL -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:${port}/" || true)"
  if [[ "$code" == "503" ]]; then
    warn "Webseite / liefert HTTP 503 – DeckView ist noch nicht vollständig konfiguriert (APP_URL/OIDC_*)."
  elif [[ "$code" =~ ^(2|3)[0-9][0-9]$ ]]; then
    ok "Webseite / antwortet (HTTP ${code})."
  else
    warn "Webseite / antwortet unerwartet (HTTP ${code:-keine Antwort})."
  fi
  ok "Verifikation bestanden – Docker aktiv, Container laufen, Health ist 200."
}

# ── Zusammenfassung ─────────────────────────────────────────────────────────
print_summary() {
  local ip=$1 action=$2
  local content domain app_url port tag issuer client_id secret provider callback missing=""
  local dex_enabled="" dex_port="" dex_email=""
  # Tatsächliche CT-Ressourcen aus pct config lesen (bei --update sonst falsch)
  local summ_cores="$CORES" summ_ram="$RAM" summ_disk="$DISK" summ_storage="$STORAGE" c_cfg="" c_rootfs="" dsz=""
  c_cfg="$(ct_cfg "$CT_ID" cores)"
  if [[ -n "$c_cfg" ]]; then summ_cores="$c_cfg"; fi
  c_cfg="$(ct_cfg "$CT_ID" memory)"
  if [[ -n "$c_cfg" ]]; then summ_ram="$c_cfg"; fi
  c_rootfs="$(ct_cfg "$CT_ID" rootfs)"
  if [[ -n "$c_rootfs" ]]; then
    summ_storage="${c_rootfs%%:*}"
    dsz="$(printf '%s' "$c_rootfs" | sed -n 's/.*size=\([0-9][0-9]*\)G.*/\1/p' || true)"
    if [[ -n "$dsz" ]]; then summ_disk="$dsz"; fi
  fi

  content="$(read_ct_env_for "$CT_ID")"
  domain="$(env_val "$content" DECKVIEW_DOMAIN)"
  app_url="$(env_val "$content" APP_URL)"
  port="$(env_val "$content" HOST_PORT)"; [[ -n "$port" ]] || port=3000
  tag="$(env_val "$content" DECKVIEW_IMAGE_TAG)"; [[ -n "$tag" ]] || tag=1
  issuer="$(env_val "$content" OIDC_ISSUER)"
  client_id="$(env_val "$content" OIDC_CLIENT_ID)"
  secret="$(env_val "$content" OIDC_CLIENT_SECRET)"
  provider="$(env_val "$content" OIDC_PROVIDER_NAME)"; [[ -n "$provider" ]] || provider="SSO"
  dex_enabled="$(env_val "$content" DEX_ENABLED)"
  dex_port="$(env_val "$content" DEX_PORT)"; [[ -n "$dex_port" ]] || dex_port=3001
  dex_email="$(env_val "$content" DEX_EMAIL)"; [[ -n "$dex_email" ]] || dex_email="admin@deckview.local"

  if [[ -z "$app_url" || -z "$issuer" || -z "$client_id" || -z "$secret" ]]; then
    missing="ja"
    [[ -z "$app_url" ]] && missing="${missing} APP_URL"
    [[ -z "$issuer" ]] && missing="${missing} OIDC_ISSUER"
    [[ -z "$client_id" ]] && missing="${missing} OIDC_CLIENT_ID"
    [[ -z "$secret" ]] && missing="${missing} OIDC_CLIENT_SECRET"
  fi
  callback="${app_url%/}/api/auth/callback/oidc"

  echo ""
  echo "╔══════════════════════════════════════════════════════════════════╗"
  echo "║  ${APP_DISPLAY} — ${action} abgeschlossen (Installer v${INSTALLER_VERSION})"
  echo "╠══════════════════════════════════════════════════════════════════╣"
  if [[ -n "$domain" ]]; then
    echo "║  URL:         https://${domain}   (Caddy HTTPS, Ports 80/443)"
  else
    echo "║  URL:         ${app_url:-http://${ip}:${port}}"
  fi
  echo "║  CT:          ${CT_ID} (Hostname: ${CT_HOSTNAME}, IP: ${ip}, onboot=1)"
  echo "║  Ressourcen:  ${summ_cores} vCPU, ${summ_ram} MB RAM, ${summ_disk} GB Disk${summ_storage:+ (${summ_storage})}"
  echo "║  Image:       ghcr.io/diegoheer/deckview:${tag}"
  if [[ "$SHOW_PASSWORD" == "1" && -n "$CT_PASSWORD" ]]; then
    echo "║  Root-PW:     ${CT_PASSWORD}   (einmalig angezeigt – danach ändern!)"
  fi
  echo "║  Daten:       Docker-Volume deckview-data (/data: app.db, decks, auth-secret)"
  echo "║  Konfig:      ${APP_DIR}/.env (0600)  |  Log: /var/log/deckview-setup.log"
  echo "║  OIDC:        Issuer=${issuer:-LEER}  Client-ID=${client_id:-LEER}  Secret=$([[ -n "$secret" ]] && echo gesetzt || echo LEER)"
  echo "║  Login-Button: ${provider}"
  if [[ "$dex_enabled" == "1" ]]; then
    echo "║  Lokaler Login: Dex (http://${ip}:${dex_port}/dex) – Anmeldung mit E-Mail"
    if [[ "$DEX_PASSWORD_GENERATED" == "1" ]]; then
      echo "║  Login-Daten:  E-Mail=${dex_email}  Benutzer=admin  Passwort=${DEX_PASSWORD}  (einmalig!)"
    else
      echo "║  Login-Daten:  E-Mail=${dex_email}  Benutzer=admin  Passwort=(gesetzt/unverändert)"
    fi
  fi
  if [[ -n "$missing" ]]; then
    echo "╠══════════════════════════════════════════════════════════════════╣"
    echo "║  ⚠ NOCH NICHT KONFIGURIERT:${missing#ja}"
    echo "║    Die Webseiten antworten bis dahin mit HTTP 503 (/api/health = 200)."
    echo "║    Variante A (Flags):  ${ONE_LINER} --update \\"
    echo "║        --app-url https://deck.example.com --oidc-issuer https://auth.example.com \\"
    echo "║        --oidc-client-id deckview --oidc-client-secret '…'"
    echo "║    Variante B (im CT):  pct exec ${CT_ID} -- nano ${APP_DIR}/.env"
    echo "║        → Werte eintragen, danach:  ${ONE_LINER} --update"
    echo "║    OIDC-Redirect-URI beim Provider: ${callback}"
  else
    echo "╠══════════════════════════════════════════════════════════════════╣"
    echo "║  Nächste Schritte:"
    echo "║   1. Beim OIDC-Provider Client prüfen:"
    echo "║        Redirect-URI: ${callback}"
    echo "║        Client-Auth:  client_secret_post | Scopes: openid email profile | PKCE S256"
    if [[ "$dex_enabled" == "1" ]]; then
      echo "║   2. ${app_url} öffnen → 'Sign in' → bei Dex mit E-Mail ${dex_email} und"
      echo "║      Passwort anmelden → die erste Anmeldung wird Admin."
      echo "║      Passwort ändern: ${ONE_LINER} --update --dex-password '…'"
    else
      echo "║   2. ${app_url} öffnen → die erste Anmeldung wird Admin."
    fi
    echo "║   3. Weitere Nutzer werden im Admin-Bereich eingeladen (ohne SMTP:"
    echo "║      'Copy sign-in link')."
  fi
  echo "╠══════════════════════════════════════════════════════════════════╣"
  echo "║  Verwaltung (kopierfertig):"
  echo "║   Update:      ${ONE_LINER} --update"
  echo "║   Status:      ${ONE_LINER} --status"
  echo "║   Deinstall:   ${ONE_LINER} --uninstall --yes"
  echo "╟──────────────────────────────────────────────────────────────────╢"
  echo "║  Tipp: Docker-Volume deckview-data regelmäßig sichern (app.db, WAL,"
  echo "║  decks/, auth-secret): https://diegoheer.github.io/deckview/server/backup-and-upgrade/"
  echo "╚══════════════════════════════════════════════════════════════════╝"
}

# ── Installations-Konfiguration erfragen ────────────────────────────────────
prompt_install() {
  if [[ "$INTERACTIVE" != "1" ]]; then
    return 0
  fi
  header "${APP_DISPLAY} – Konfiguration"
  local input="$CT_ID"
  while true; do
    ask "Container-ID" "$input" input
    if is_uint "$input" && (( 10#$input >= 100 && 10#$input <= 999999999 )); then
      if id_in_use "$input"; then
        warn "ID ${input} ist bereits belegt (CT/VM)."
        continue
      fi
      CT_ID="$input"
      break
    fi
    warn "CT-ID muss numerisch (100–999999999) sein."
  done
  ask "CPU-Kerne" "$CORES" CORES
  ask "RAM in MB" "$RAM" RAM
  ask "Disk in GB" "$DISK" DISK
  if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
    UNPRIVILEGED=1
  else
    UNPRIVILEGED=0
    warn "Privileged Container: mehr Angriffsfläche im Host-Kernel – nur wenn nötig."
  fi
  ask "Statische IP (CIDR, leer = DHCP)" "$STATIC_IP" STATIC_IP
  if [[ -n "$STATIC_IP" ]]; then
    ask "Gateway" "$GATEWAY" GATEWAY
  fi
  ask "Root-Passwort für den Container (leer = generieren)" "$CT_PASSWORD" CT_PASSWORD
  if [[ -z "$CT_PASSWORD" ]]; then CT_PASSWORD="$(openssl rand -hex 12)"; fi

  echo ""
  info "DeckView-Konfiguration (kann leer bleiben und später nachgetragen werden):"
  ask "Domain für Caddy-HTTPS (z. B. deck.example.com; leer = eigener Proxy/LAN)" "$DOMAIN" DOMAIN
  if [[ -z "$DOMAIN" ]]; then
    ask "Öffentliche APP_URL (leer = http://<CT-IP>:${HOST_PORT})" "$APP_URL" APP_URL
  fi
  ask "OIDC Issuer URL (z. B. https://auth.example.com)" "$OIDC_ISSUER" OIDC_ISSUER
  ask "OIDC Client ID" "$OIDC_CLIENT_ID" OIDC_CLIENT_ID
  ask_secret "OIDC Client Secret" "$OIDC_CLIENT_SECRET" OIDC_CLIENT_SECRET
  ask "OIDC Provider-Name (Login-Button, leer = SSO)" "$OIDC_PROVIDER_NAME" OIDC_PROVIDER_NAME
  ask "OIDC Logout-URL (optional)" "$OIDC_LOGOUT_URL" OIDC_LOGOUT_URL
  if [[ -z "$OIDC_REQUIRE_VERIFIED_EMAIL" ]]; then
    if ask_yes_no "Nur verifizierte E-Mails zulassen (OIDC_REQUIRE_VERIFIED_EMAIL=true)?" n; then
      OIDC_REQUIRE_VERIFIED_EMAIL="true"
    else
      OIDC_REQUIRE_VERIFIED_EMAIL=""
    fi
  fi
  if [[ -z "$OIDC_ISSUER" && -z "$DEX_ENABLED" ]]; then
    if ask_yes_no "Lokalen Login mit Dex einrichten (Benutzername/Passwort, ohne Domain)?" y; then
      DEX_ENABLED="1"
      ask "Dex-Login-E-Mail" "admin@deckview.local" DEX_EMAIL
      ask_secret "Dex-Login-Passwort (leer = generieren)" "$DEX_PASSWORD" DEX_PASSWORD
    fi
  fi
}

# ── Modi ────────────────────────────────────────────────────────────────────
do_install() {
  require_host_prereqs
  header "${APP_DISPLAY} — Installation auf Proxmox VE (v${INSTALLER_VERSION})"

  CURRENT_STAGE="Vorprüfung"
  if [[ -z "$CT_ID" ]]; then
    local existing
    existing="$(find_ct_by_hostname)"
    if [[ -n "$existing" ]]; then
      warn "CT mit Hostname '${CT_HOSTNAME}' existiert bereits (ID ${existing}) – Update-Modus."
      CT_ID="$existing"
      MODE="update"
      do_update
      return 0
    fi
    CT_ID="$(find_free_id)"
    CT_ID_AUTO=1
    info "Nächste freie CT-ID: ${CT_ID}"
  elif ct_exists "$CT_ID"; then
    local hn
    hn="$(ct_hostname_of "$CT_ID")"
    if [[ "$hn" == "$CT_HOSTNAME" ]]; then
      info "CT ${CT_ID} existiert bereits (Hostname '${CT_HOSTNAME}') – Update-Modus."
      MODE="update"
      do_update
      return 0
    fi
    die "CT-ID ${CT_ID} ist bereits belegt (Hostname: '${hn:-unbekannt}') – andere --id wählen."
  elif command -v qm >/dev/null 2>&1 && qm status "$CT_ID" &>/dev/null; then
    die "CT-ID ${CT_ID} ist bereits durch eine VM belegt – andere --id wählen."
  fi

  if [[ "$INTERACTIVE" == "1" ]]; then
    prompt_install
    CT_ID_AUTO=0
  fi
  if [[ -z "$CT_PASSWORD" ]]; then
    CT_PASSWORD="$(openssl rand -hex 12)"
  fi
  SHOW_PASSWORD=1

  CURRENT_STAGE="Validierung"
  validate_settings
  if id_in_use "$CT_ID"; then
    die "CT-ID ${CT_ID} ist inzwischen belegt – andere --id wählen."
  fi

  # Race-Schutz: ID unmittelbar vor pct create erneut prüfen (parallele CTs)
  local race=0
  while id_in_use "$CT_ID"; do
    if [[ "$CT_ID_AUTO" == "1" && $race -lt 5 ]]; then
      race=$((race + 1))
      CT_ID="$(find_free_id)"
      warn "CT-ID inzwischen belegt – nächste freie: ${CT_ID}"
    else
      die "CT-ID ${CT_ID} ist inzwischen belegt – andere --id wählen."
    fi
  done

  CURRENT_STAGE="Storage/Template"
  pick_storage
  local template_ref=""
  template_ref="$(pick_template)"
  [[ -n "$template_ref" ]] || die "Kein Template ermittelt (pveam prüfen)."

  CURRENT_STAGE="Container-Erstellung"
  create_ct "$template_ref"
  verify_ct_started "$CT_ID"
  CT_IP="$(wait_ct_network "$CT_ID")"

  prepare_and_run_inner "install"
  verify_installation "$CT_ID" "$CT_IP"
  print_summary "$CT_IP" "Installation"
}

do_update() {
  require_host_prereqs
  header "${APP_DISPLAY} — Update"
  CURRENT_STAGE="Update"
  if [[ -z "$CT_ID" ]]; then
    CT_ID="$(find_ct_by_hostname)"
    if [[ -z "$CT_ID" ]]; then
      die "Kein CT mit Hostname '${CT_HOSTNAME}' gefunden – erst installieren: ${ONE_LINER}"
    fi
  fi
  ct_exists "$CT_ID" || die "CT ${CT_ID} existiert nicht – Installation: ${ONE_LINER}"
  validate_settings
  ensure_ct_running "$CT_ID"
  CT_IP="$(get_ct_ip "$CT_ID")"
  if [[ -z "$CT_IP" ]]; then
    CT_IP="$(wait_ct_network "$CT_ID")"
  fi
  info "Aktualisiere DeckView in CT ${CT_ID} (IP ${CT_IP}) ..."
  prepare_and_run_inner "update"
  verify_installation "$CT_ID" "$CT_IP"
  print_summary "$CT_IP" "Update"
}

do_status() {
  require_host_prereqs
  header "${APP_DISPLAY} — Status"
  if [[ -z "$CT_ID" ]]; then
    CT_ID="$(find_ct_by_hostname)"
    if [[ -z "$CT_ID" ]]; then
      die "Kein CT mit Hostname '${CT_HOSTNAME}' gefunden – erst installieren: ${ONE_LINER}"
    fi
  fi
  ct_exists "$CT_ID" || die "CT ${CT_ID} existiert nicht."
  info "CT ${CT_ID}: $(pct status "$CT_ID" 2>/dev/null || true)"
  if ! ct_running "$CT_ID"; then
    warn "CT ${CT_ID} läuft nicht – Start: 'pct start ${CT_ID}' oder ${ONE_LINER} --update"
    return 0
  fi
  CT_IP="$(get_ct_ip "$CT_ID")"
  local content domain app_url port tag issuer client_id secret
  # Tatsächliche CT-Ressourcen aus pct config lesen (bei --update sonst falsch)
  local summ_cores="$CORES" summ_ram="$RAM" summ_disk="$DISK" summ_storage="$STORAGE" c_cfg="" c_rootfs="" dsz=""
  c_cfg="$(ct_cfg "$CT_ID" cores)"
  if [[ -n "$c_cfg" ]]; then summ_cores="$c_cfg"; fi
  c_cfg="$(ct_cfg "$CT_ID" memory)"
  if [[ -n "$c_cfg" ]]; then summ_ram="$c_cfg"; fi
  c_rootfs="$(ct_cfg "$CT_ID" rootfs)"
  if [[ -n "$c_rootfs" ]]; then
    summ_storage="${c_rootfs%%:*}"
    dsz="$(printf '%s' "$c_rootfs" | sed -n 's/.*size=\([0-9][0-9]*\)G.*/\1/p' || true)"
    if [[ -n "$dsz" ]]; then summ_disk="$dsz"; fi
  fi

  content="$(read_ct_env_for "$CT_ID")"
  domain="$(env_val "$content" DECKVIEW_DOMAIN)"
  app_url="$(env_val "$content" APP_URL)"
  port="$(env_val "$content" HOST_PORT)"; [[ -n "$port" ]] || port=3000
  tag="$(env_val "$content" DECKVIEW_IMAGE_TAG)"; [[ -n "$tag" ]] || tag=1
  issuer="$(env_val "$content" OIDC_ISSUER)"
  client_id="$(env_val "$content" OIDC_CLIENT_ID)"
  secret="$(env_val "$content" OIDC_CLIENT_SECRET)"
  local dex_enabled="" dex_email="" dex_port=""
  dex_enabled="$(env_val "$content" DEX_ENABLED)"
  dex_email="$(env_val "$content" DEX_EMAIL)"; [[ -n "$dex_email" ]] || dex_email="admin@deckview.local"
  dex_port="$(env_val "$content" DEX_PORT)"; [[ -n "$dex_port" ]] || dex_port=3001
  info "IP: ${CT_IP:-unbekannt} | URL: $([[ -n "$domain" ]] && echo "https://${domain}" || echo "${app_url:-http://${CT_IP}:${port}}") | Image-Tag: ${tag}"
  info "OIDC: Issuer=${issuer:-LEER} Client-ID=${client_id:-LEER} Secret=$([[ -n "$secret" ]] && echo gesetzt || echo LEER)"
  if [[ "$dex_enabled" == "1" ]]; then
    info "Lokaler Login: Dex auf http://${CT_IP}:${dex_port}/dex (E-Mail=${dex_email}, Benutzer=admin)"
  fi
  info "Container:"
  pct exec "$CT_ID" -- docker ps --filter label=com.docker.compose.project=deckview --format '  {{.Names}}: {{.Status}}' 2>/dev/null || true
  local code
  code="$(pct exec "$CT_ID" -- curl -sL -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:${port}/api/health" || true)"
  if [[ "$code" == "200" ]]; then
    ok "Health /api/health antwortet (HTTP 200)."
  else
    warn "Health /api/health antwortet nicht (HTTP '${code:-keine Antwort}') – Logs: 'pct exec ${CT_ID} -- docker compose -f ${APP_DIR}/docker-compose.yml logs'"
  fi
  code="$(pct exec "$CT_ID" -- curl -sL -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:${port}/" || true)"
  if [[ "$code" == "503" ]]; then
    warn "Webseite / liefert HTTP 503 – Konfiguration unvollständig (${APP_DIR}/.env)."
  elif [[ "$code" =~ ^(2|3)[0-9][0-9]$ ]]; then
    ok "Webseite / antwortet (HTTP ${code})."
  else
    warn "Webseite / antwortet unerwartet (HTTP ${code:-keine Antwort})."
  fi
}

do_uninstall() {
  require_host_prereqs
  header "${APP_DISPLAY} — Deinstallation"
  if [[ -z "$CT_ID" ]]; then
    CT_ID="$(find_ct_by_hostname)"
    if [[ -z "$CT_ID" ]]; then
      die "Kein CT mit Hostname '${CT_HOSTNAME}' gefunden – nichts zu deinstallieren."
    fi
  fi
  ct_exists "$CT_ID" || die "CT ${CT_ID} existiert nicht – nichts zu deinstallieren."
  if [[ "$YES" != "1" ]]; then
    err "Achtung: CT ${CT_ID} samt aller DeckView-Daten (Volume deckview-data: app.db, decks, Auth-Secret) wird gelöscht!"
    die "Zur Bestätigung exakt ausführen: ${ONE_LINER} --uninstall --yes"
  fi
  warn "Stoppe DeckView-Stack in CT ${CT_ID} ..."
  if ct_running "$CT_ID"; then
    pct exec "$CT_ID" -- env APP_DIR="$APP_DIR" timeout 60 docker compose -f "${APP_DIR}/docker-compose.yml" --project-directory "$APP_DIR" down 2>/dev/null || true
  fi
  pct stop "$CT_ID" 2>/dev/null || true
  pct destroy "$CT_ID" --purge 2>/dev/null || pct destroy "$CT_ID"
  ok "CT ${CT_ID} gelöscht."
}

# ── Main ────────────────────────────────────────────────────────────────────
main() {
  parse_args "$@"
  apply_debug
  if [[ "$NON_INTERACTIVE" != "1" && -t 0 && -t 1 ]]; then
    INTERACTIVE=1
  fi
  case "$MODE" in
    install)   do_install ;;
    update)    do_update ;;
    status)    do_status ;;
    uninstall) do_uninstall ;;
  esac
}

main "$@"
