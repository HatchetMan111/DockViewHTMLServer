#!/usr/bin/env bash
# =============================================================================
#  DeckView – Inner-Setup (läuft INNERHALB des LXC)
#  MARKER: DECKVIEW-INNER-VERSION 1.0.0
# -----------------------------------------------------------------------------
#  Wird vom Outer-Script (install/deckview.sh) per pct push + pct exec
#  ausgeführt. Modus/Parameter kommen als Umgebungsvariablen (MODE, APP_DIR,
#  CONF_FILE); die DeckView-Einstellungen stehen in CONF_FILE (shell-Quoting,
#  von root gepusht) bzw. bereits in /opt/deckview/.env.
#
#  Idempotent: Install == Update. Vorhandene .env-Werte bleiben erhalten,
#  sofern keine nicht-leeren CONF_*-Werte übergeben wurden. Der Modus
#  (Basic vs. Caddy-HTTPS) ergibt sich aus DECKVIEW_DOMAIN:
#    - DECKVIEW_DOMAIN leer  -> Basic: DeckView auf ${HOST_PORT}:3000
#    - DECKVIEW_DOMAIN gesetzt -> Caddy davor (80/443, Let's Encrypt)
# =============================================================================
set -euo pipefail

export PATH="${PATH:-/usr/bin:/bin}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

MODE="${MODE:-install}"
APP_DIR="${APP_DIR:-/opt/deckview}"
CONF_FILE="${CONF_FILE:-/root/deckview-install.conf}"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
ENV_FILE="${APP_DIR}/.env"
CADDYFILE="${APP_DIR}/Caddyfile"
UNIT_FILE="/etc/systemd/system/deckview.service"
LOG_FILE="/var/log/deckview-setup.log"
LOGIN_URL=""        # zuletzt bekanntes APP_URL (nur für Ausgabe)

# Übergebene Overrides (nur nicht-leere Werte überschreiben bestehende .env)
CONF_DECKVIEW_DOMAIN=""
CONF_APP_URL=""
CONF_DECKVIEW_IMAGE_TAG=""
CONF_HOST_PORT=""
CONF_TZ=""
CONF_OIDC_ISSUER=""
CONF_OIDC_CLIENT_ID=""
CONF_OIDC_CLIENT_SECRET=""
CONF_OIDC_PROVIDER_NAME=""
CONF_OIDC_LOGOUT_URL=""
CONF_OIDC_REQUIRE_VERIFIED_EMAIL=""
CONF_OIDC_SCOPES=""
CONF_SMTP_HOST=""
CONF_SMTP_PORT=""
CONF_SMTP_USER=""
CONF_SMTP_PASSWORD=""
CONF_SMTP_FROM=""
CONF_DEX_ENABLED=""      # "1" = lokaler Dex-Login, "" = aus; "0" = explizit aus
CONF_DEX_PORT=""
CONF_DEX_EMAIL=""
CONF_DEX_PASSWORD=""     # Klartext nur zum Hashen (wird NIE gespeichert)

#--- Ausgabe-Helper (VOR dem ersten Aufruf definieren) ------------------------
C_INFO='\033[1;36m'; C_OK='\033[1;32m'; C_WARN='\033[1;33m'; C_ERR='\033[1;31m'; C_0='\033[0m'
info() { printf "${C_INFO}ℹ${C_0}  %b\n" "$*"; }
ok()   { printf "${C_OK}✔${C_0}  %b\n" "$*"; }
warn() { printf "${C_WARN}⚠${C_0}  %b\n" "$*" >&2; }
err()  { printf "${C_ERR}✖${C_0}  %b\n" "$*" >&2; }
die()  { err "$*"; exit 1; }

#--- Overrides laden ----------------------------------------------------------
load_conf() {
  if [[ -f "$CONF_FILE" ]]; then
    # shellcheck disable=SC1090  # Pfad kommt vom Outer (root, 0600)
    source "$CONF_FILE"
    info "Konfigurations-Overrides geladen (${CONF_FILE})."
  fi
}

#--- .env lesen/schreiben -----------------------------------------------------
# Wert eines Schlüssels aus einer .env-Datei (letzte Zeile gewinnt; einfache
# oder doppelte Anführungszeichen werden entfernt).
dotenv_get() {
  local key=$1 file=${2:-$ENV_FILE} line="" val=""
  [[ -f "$file" ]] || return 0
  line="$(grep -m1 "^${key}=" "$file" 2>/dev/null | tail -n1 || true)"
  [[ -n "$line" ]] || return 0
  val="${line#*=}"
  if [[ ${#val} -ge 2 && "$val" == \'*\' ]]; then
    val="${val:1:${#val}-2}"
  elif [[ ${#val} -ge 2 && "$val" == \"*\" ]]; then
    val="${val:1:${#val}-2}"
  fi
  printf '%s' "$val"
}

# Wert für die .env kodieren: einfache Werte roh, alles mit Leerzeichen/#/$
# in einfache Anführungszeichen (Compose-env_file-kompatibel, bash-unabhängig).
dotenv_encode() {
  local v=$1
  v="${v//$'\r'/}"
  v="${v//$'\n'/ }"
  [[ -n "$v" ]] || { printf ''; return 0; }
  if [[ "$v" =~ ^[A-Za-z0-9_./:@%+=,~!-]+$ ]]; then
    printf '%s' "$v"
  elif [[ "$v" != *"'"* ]]; then
    # einfache Anführungszeichen: literal (auch $ und # bleiben unangetastet)
    printf "'%s'" "$v"
  elif [[ "$v" != *'"'* ]]; then
    printf '"%s"' "$v"
  else
    # Sonderfall: beide Anführungszeichen im Wert -> roh (Compose nimmt
    # unquoted bis Zeilenende); nur Zeilenumbrüche wurden oben entfernt.
    printf '%s' "$v"
  fi
}

#--- DNS/apt-Härtung ----------------------------------------------------------
verify_dns_or_fix() {
  local ok_count=0 tries=0
  while (( tries < 10 )); do
    if getent hosts deb.debian.org >/dev/null 2>&1; then
      ok_count=$((ok_count+1))
      if (( ok_count >= 3 )); then
        ok "DNS-Auflösung stabil (3 aufeinanderfolgende Erfolge)."
        return 0
      fi
    else
      ok_count=0
    fi
    sleep 2
    tries=$((tries+1))
  done
  warn "DNS flaky – schreibe Fallback-Nameserver nach /etc/resolv.conf ..."
  {
    if [[ -n "${HOST_NS:-}" ]]; then echo "nameserver ${HOST_NS}"; fi
    echo "nameserver 1.1.1.1"
    echo "nameserver 8.8.8.8"
  } > /etc/resolv.conf
  chmod 0644 /etc/resolv.conf 2>/dev/null || true
  ok_count=0
  tries=0
  while (( tries < 5 )); do
    if getent hosts deb.debian.org >/dev/null 2>&1; then
      ok_count=$((ok_count+1))
      if (( ok_count >= 3 )); then
        ok "DNS-Fallback wirksam."
        return 0
      fi
    else
      ok_count=0
    fi
    sleep 2
    tries=$((tries+1))
  done
  die "DNS endgültig defekt – im CT prüfen: 'cat /etc/resolv.conf' und 'getent hosts deb.debian.org'."
}

fix_dns() {
  info "DNS/Rechte-Härtung (resolv.conf 0644, nsswitch.conf 0644, apt-Sandbox-Test) ..."
  local f
  for f in /etc/resolv.conf /etc/nsswitch.conf /etc/hosts; do
    if [[ -e "$f" ]]; then chmod 0644 "$f" 2>/dev/null || true; fi
  done
  local sandbox_ok=0
  if command -v runuser >/dev/null 2>&1 && id _apt >/dev/null 2>&1; then
    if runuser -u _apt -- getent hosts deb.debian.org >/dev/null 2>&1; then
      sandbox_ok=1
    fi
  fi
  if (( sandbox_ok != 1 )); then
    warn "apt-Sandbox (_apt) löst DNS nicht selbst auf – setze APT::Sandbox::User=root."
    mkdir -p /etc/apt/apt.conf.d
    printf 'APT::Sandbox::User "root";\n' > /etc/apt/apt.conf.d/99deckview-sandbox
  fi
  verify_dns_or_fix
}

#--- curl/openssl sicherstellen, BEVOR heruntergeladen wird -------------------
ensure_tools() {
  if command -v curl >/dev/null 2>&1 && command -v openssl >/dev/null 2>&1; then
    ok "curl + openssl vorhanden."
    return 0
  fi
  info "curl/openssl fehlt auf dem nackten Template – installiere ..."
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates openssl; then
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates openssl
  fi
  ok "curl + openssl installiert."
}

apt_update_with_retries() {
  local attempt=1
  while (( attempt <= 5 )); do
    if apt-get update -qq; then
      ok "apt-get update erfolgreich."
      return 0
    fi
    warn "apt-get update Versuch ${attempt}/5 fehlgeschlagen – Retry in 5 s ..."
    sleep 5
    attempt=$((attempt+1))
  done
  die "apt-get update endgültig fehlgeschlagen (5 Versuche) – DNS prüfen: 'getent hosts deb.debian.org'."
}

base_packages() {
  info "Installiere Basis-Pakete (ca-certificates, curl, gnupg, openssl, tzdata) ..."
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates curl gnupg openssl tzdata
  ok "Basis-Pakete installiert."
}

#--- Docker CE + Compose ------------------------------------------------------
install_docker() {
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    local ver
    ver="$(docker --version 2>/dev/null | awk '{print $3}' | tr -d ',' || true)"
    ok "Docker + Compose bereits installiert (${ver:-unbekannt})."
    systemctl enable --now docker >/dev/null 2>&1 || true
    return 0
  fi
  info "Installiere Docker CE (download.docker.com) ..."
  local codename="" arch
  if [[ -r /etc/os-release ]]; then
    codename="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}")"
  fi
  if [[ -z "$codename" ]]; then codename="trixie"; fi
  arch="$(dpkg --print-architecture)"
  mkdir -p /etc/apt/keyrings /etc/apt/sources.list.d
  curl -fsSL --proto '=https' --tlsv1.2 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian %s stable\n' "$arch" "$codename" > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  apt-get clean >/dev/null 2>&1 || true
  systemctl enable --now docker
  if ! docker --version >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    die "Docker nach Installation nicht funktionsfähig ('docker --version' / 'docker compose version' schlägt fehl)."
  fi
  ok "Docker CE + Compose-Plugin installiert."
}

#--- Konfiguration zusammenführen ---------------------------------------------
pick() { # default override existing -> non-empty override > existing > default
  local def=${1:-} over=${2:-} old=${3:-}
  if [[ -n "$over" ]]; then printf '%s' "$over"
  elif [[ -n "$old" ]]; then printf '%s' "$old"
  else printf '%s' "$def"; fi
}

normalize_bool() { # true/false/yes/no/1/0/j/n -> true|false (leer bleibt leer)
  local v="${1:-}" lc=""
  lc="$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]')"
  case "$lc" in
    true|yes|1|j|ja) printf 'true' ;;
    false|no|0|n|nein) printf 'false' ;;
    "") printf '' ;;
    *) die "Ungültiger Wahrheitswert für OIDC_REQUIRE_VERIFIED_EMAIL: '${v}' (erlaubt: true/false)." ;;
  esac
}

#--- Dex (lokaler OIDC-Provider) ----------------------------------------------
ensure_htpasswd() {
  if command -v htpasswd >/dev/null 2>&1; then return 0; fi
  # WICHTIG: alle Ausgaben auf stderr – hash_password wird in $(...) aufgerufen!
  info "Installiere apache2-utils (htpasswd für bcrypt-Hash) ..." >&2
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq apache2-utils >&2; then
    apt-get update -qq >&2
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq apache2-utils >&2
  fi
}

# bcrypt-Hash ($2a$10$...) für Dex-staticPasswords erzeugen
hash_password() {
  local pw=$1 out="" hash=""
  ensure_htpasswd >&2
  out="$(htpasswd -nbBC 10 "" "$pw" 2>/dev/null || true)"
  # Nur den bcrypt-Hash extrahieren (robust gegen evtl. Noise davor/danach)
  hash="$(printf '%s\n' "$out" | grep -oE '[$]2[aby][$][0-9]{2}[$][./A-Za-z0-9]+' | tail -n1 || true)"
  # htpasswd liefert $2y$; Go-bcrypt/Dex erwartet $2a$/$2b$ (kompatibel)
  case "$hash" in
    \$2y\$*) hash="\$2a\$${hash#\$2y\$}" ;;
  esac
  case "$hash" in
    \$2a\$*|\$2b\$*) ;;
    *) die "bcrypt-Hash konnte nicht erzeugt werden (htpasswd-Ausgabe unbrauchbar)." ;;
  esac
  printf '%s' "$hash"
}

write_env_and_compose() {
  mkdir -p "$APP_DIR"
  local ct_ip="" img domain host_port tz app_url auth_secret
  local oidc_issuer oidc_client_id oidc_client_secret oidc_provider_name oidc_logout_url oidc_require_verified oidc_scopes
  local smtp_host smtp_port smtp_user smtp_password smtp_from
  local old_domain old_url old_tag old_port old_tz
  local dex_enabled dex_port dex_email dex_hash dex_client_id dex_client_secret dex_user_id dex_issuer

  ct_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  [[ -n "$ct_ip" ]] || ct_ip="127.0.0.1"

  old_domain="$(dotenv_get DECKVIEW_DOMAIN)"
  old_url="$(dotenv_get APP_URL)"
  old_tag="$(dotenv_get DECKVIEW_IMAGE_TAG)"
  old_port="$(dotenv_get HOST_PORT)"
  old_tz="$(dotenv_get TZ)"

  img="$(pick 1 "$CONF_DECKVIEW_IMAGE_TAG" "$old_tag")"
  host_port="$(pick 3000 "$CONF_HOST_PORT" "$old_port")"
  tz="$(pick Europe/Berlin "$CONF_TZ" "$old_tz")"
  domain="$(pick "" "$CONF_DECKVIEW_DOMAIN" "$old_domain")"

  # APP_URL-Logik: explizites Override > (Domain-Override -> https://domain) >
  # bestehender Wert > Domain vorhanden -> https://domain > LAN-Fallback.
  if [[ -n "$CONF_APP_URL" ]]; then
    app_url="$CONF_APP_URL"
  elif [[ -n "$CONF_DECKVIEW_DOMAIN" ]]; then
    app_url="https://${domain}"
  elif [[ -n "$old_url" ]]; then
    app_url="$old_url"
  elif [[ -n "$domain" ]]; then
    app_url="https://${domain}"
  else
    app_url="http://${ct_ip}:${host_port}"
  fi

  auth_secret="$(dotenv_get AUTH_SECRET)"
  oidc_issuer="$(pick "" "$CONF_OIDC_ISSUER" "$(dotenv_get OIDC_ISSUER)")"
  oidc_client_id="$(pick "" "$CONF_OIDC_CLIENT_ID" "$(dotenv_get OIDC_CLIENT_ID)")"
  oidc_client_secret="$(pick "" "$CONF_OIDC_CLIENT_SECRET" "$(dotenv_get OIDC_CLIENT_SECRET)")"
  oidc_provider_name="$(pick "" "$CONF_OIDC_PROVIDER_NAME" "$(dotenv_get OIDC_PROVIDER_NAME)")"
  oidc_logout_url="$(pick "" "$CONF_OIDC_LOGOUT_URL" "$(dotenv_get OIDC_LOGOUT_URL)")"
  oidc_require_verified="$(pick "" "$(normalize_bool "$CONF_OIDC_REQUIRE_VERIFIED_EMAIL")" "$(dotenv_get OIDC_REQUIRE_VERIFIED_EMAIL)")"
  oidc_scopes="$(pick "" "$CONF_OIDC_SCOPES" "$(dotenv_get OIDC_SCOPES)")"
  smtp_host="$(pick "" "$CONF_SMTP_HOST" "$(dotenv_get SMTP_HOST)")"
  smtp_port="$(pick "" "$CONF_SMTP_PORT" "$(dotenv_get SMTP_PORT)")"
  smtp_user="$(pick "" "$CONF_SMTP_USER" "$(dotenv_get SMTP_USER)")"
  smtp_password="$(pick "" "$CONF_SMTP_PASSWORD" "$(dotenv_get SMTP_PASSWORD)")"
  smtp_from="$(pick "" "$CONF_SMTP_FROM" "$(dotenv_get SMTP_FROM)")"

  # ── Dex (lokaler Login-Provider) ──────────────────────────────────────────
  dex_enabled="$(pick "" "$CONF_DEX_ENABLED" "$(dotenv_get DEX_ENABLED)")"
  case "$dex_enabled" in
    1|true|yes|on) dex_enabled="1" ;;
    *) dex_enabled="" ;;
  esac
  dex_port="$(pick 3001 "$CONF_DEX_PORT" "$(dotenv_get DEX_PORT)")"
  dex_email="$(pick admin@deckview.local "$CONF_DEX_EMAIL" "$(dotenv_get DEX_EMAIL)")"
  dex_hash="$(dotenv_get DEX_PASSWORD_HASH)"
  if [[ -n "$CONF_DEX_PASSWORD" ]]; then
    dex_hash="$(hash_password "$CONF_DEX_PASSWORD")"
  fi
  dex_client_id="deckview"
  dex_client_secret="$(dotenv_get DEX_CLIENT_SECRET)"
  dex_user_id="$(dotenv_get DEX_USER_ID)"
  dex_issuer="http://${ct_ip}:${dex_port}/dex"
  if [[ "$dex_enabled" == "1" ]]; then
    [[ -n "$dex_client_secret" ]] || dex_client_secret="$(openssl rand -hex 24)"
    [[ -n "$dex_user_id" ]] || dex_user_id="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || openssl rand -hex 16)"
    if [[ -z "$dex_hash" ]]; then
      die "DEX_ENABLED=1, aber kein Login-Passwort-Hash vorhanden – '--update --dex-password <pw>' ausführen."
    fi
    # OIDC zeigt auf den lokalen Dex (explizite OIDC-Overrides in diesem Lauf gewinnen)
    oidc_issuer="${CONF_OIDC_ISSUER:-$dex_issuer}"
    oidc_client_id="${CONF_OIDC_CLIENT_ID:-$dex_client_id}"
    oidc_client_secret="${CONF_OIDC_CLIENT_SECRET:-$dex_client_secret}"
    if [[ -z "$CONF_OIDC_PROVIDER_NAME" && -z "$oidc_provider_name" ]]; then
      oidc_provider_name="Dex"
    fi
  fi

  LOGIN_URL="$app_url"

  info "Schreibe ${ENV_FILE} (APP_URL=${app_url}, Image-Tag=${img}, Modus=$([[ -n "$domain" ]] && echo caddy || echo basic)) ..."

  # Bestehende, nicht verwaltete Zusatzzeilen (z. B. LOG_LEVEL) erhalten.
  local -a extra=()
  if [[ -f "$ENV_FILE" ]]; then
    local line key
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ -z "$line" || "$line" == \#* ]] && continue
      key="${line%%=*}"
      case "$key" in
        DECKVIEW_IMAGE_TAG|DECKVIEW_DOMAIN|HOST_PORT|TZ|APP_URL|AUTH_SECRET|\
        OIDC_ISSUER|OIDC_CLIENT_ID|OIDC_CLIENT_SECRET|OIDC_PROVIDER_NAME|\
        OIDC_LOGOUT_URL|OIDC_REQUIRE_VERIFIED_EMAIL|OIDC_SCOPES|\
        SMTP_HOST|SMTP_PORT|SMTP_USER|SMTP_PASSWORD|SMTP_FROM|\
        DEX_ENABLED|DEX_PORT|DEX_EMAIL|DEX_PASSWORD_HASH|DEX_CLIENT_ID|DEX_CLIENT_SECRET|DEX_USER_ID) ;;
        *) extra+=("$line") ;;
      esac
    done < "$ENV_FILE"
  fi

  local tmp_env="${ENV_FILE}.tmp.$$"
  {
    echo "# DeckView – Konfiguration (verwaltet vom DockViewHTMLServer-Installer)"
    echo "# Änderungen hier eintragen und danach im Host '--update' ausführen."
    echo "# OIDC-Client beim Provider braucht Redirect-URI: <APP_URL>/api/auth/callback/oidc"
    printf 'DECKVIEW_IMAGE_TAG=%s\n' "$(dotenv_encode "$img")"
    printf 'DECKVIEW_DOMAIN=%s\n' "$(dotenv_encode "$domain")"
    printf 'HOST_PORT=%s\n' "$(dotenv_encode "$host_port")"
    printf 'TZ=%s\n' "$(dotenv_encode "$tz")"
    printf 'APP_URL=%s\n' "$(dotenv_encode "$app_url")"
    printf 'AUTH_SECRET=%s\n' "$(dotenv_encode "$auth_secret")"
    printf 'OIDC_ISSUER=%s\n' "$(dotenv_encode "$oidc_issuer")"
    printf 'OIDC_CLIENT_ID=%s\n' "$(dotenv_encode "$oidc_client_id")"
    printf 'OIDC_CLIENT_SECRET=%s\n' "$(dotenv_encode "$oidc_client_secret")"
    printf 'OIDC_PROVIDER_NAME=%s\n' "$(dotenv_encode "$oidc_provider_name")"
    printf 'OIDC_LOGOUT_URL=%s\n' "$(dotenv_encode "$oidc_logout_url")"
    printf 'OIDC_REQUIRE_VERIFIED_EMAIL=%s\n' "$(dotenv_encode "$oidc_require_verified")"
    printf 'OIDC_SCOPES=%s\n' "$(dotenv_encode "$oidc_scopes")"
    printf 'SMTP_HOST=%s\n' "$(dotenv_encode "$smtp_host")"
    printf 'SMTP_PORT=%s\n' "$(dotenv_encode "$smtp_port")"
    printf 'SMTP_USER=%s\n' "$(dotenv_encode "$smtp_user")"
    printf 'SMTP_PASSWORD=%s\n' "$(dotenv_encode "$smtp_password")"
    printf 'SMTP_FROM=%s\n' "$(dotenv_encode "$smtp_from")"
    printf 'DEX_ENABLED=%s\n' "$(dotenv_encode "$dex_enabled")"
    printf 'DEX_PORT=%s\n' "$(dotenv_encode "$dex_port")"
    printf 'DEX_EMAIL=%s\n' "$(dotenv_encode "$dex_email")"
    printf 'DEX_PASSWORD_HASH=%s\n' "$(dotenv_encode "$dex_hash")"
    printf 'DEX_CLIENT_ID=%s\n' "$(dotenv_encode "$dex_client_id")"
    printf 'DEX_CLIENT_SECRET=%s\n' "$(dotenv_encode "$dex_client_secret")"
    printf 'DEX_USER_ID=%s\n' "$(dotenv_encode "$dex_user_id")"
    if ((${#extra[@]})); then
      echo "# Eigene Zusatzwerte"
      printf '%s\n' "${extra[@]}"
    fi
  } > "$tmp_env"
  mv "$tmp_env" "$ENV_FILE"
  chmod 0600 "$ENV_FILE"
  ok ".env geschrieben (0600)."

  # Hinweis auf unvollständige OIDC-Konfiguration (App antwortet dann 503)
  if [[ -z "$app_url" || -z "$oidc_issuer" || -z "$oidc_client_id" || -z "$oidc_client_secret" ]]; then
    warn "DeckView ist noch unvollständig konfiguriert (APP_URL/OIDC_* fehlen) – Webseiten antworten bis dahin mit HTTP 503."
  fi

  # ── Dex-Konfiguration (nur im lokalen Login-Modus) ────────────────────────
  local dex_block=""
  if [[ "$dex_enabled" == "1" ]]; then
    mkdir -p "${APP_DIR}/dex"
    cat > "${APP_DIR}/dex/config.yaml" <<DEXEOF
# Verwaltet vom DockViewHTMLServer-Installer – lokaler OIDC-Provider (Dex)
issuer: ${dex_issuer}
storage:
  type: memory
web:
  http: 0.0.0.0:5556
oauth2:
  responseTypes: ["code"]
  skipApprovalScreen: true
  passwordConnector: local
  pkce:
    enforce: false
    codeChallengeMethodsSupported: ["S256"]
enablePasswordDB: true
staticClients:
  - idEnv: DEX_CLIENT_ID
    secretEnv: DEX_CLIENT_SECRET
    redirectURIs:
      - "${app_url}/api/auth/callback/oidc"
    name: DeckView
staticPasswords:
  - email: "${dex_email}"
    hash: "${dex_hash}"
    emailVerified: true
    username: "admin"
    userID: "${dex_user_id}"
DEXEOF
    chmod 0644 "${APP_DIR}/dex/config.yaml"
    dex_block="
  dex:
    image: ghcr.io/dexidp/dex:v2.46.1
    container_name: deckview-dex
    restart: unless-stopped
    env_file:
      - .env
    ports:
      - \"${dex_port}:5556\"
    volumes:
      - ./dex/config.yaml:/etc/dex/config.docker.yaml:ro
"
  else
    rm -f "${APP_DIR}/dex/config.yaml"
  fi

  # ── Compose-Datei ──────────────────────────────────────────────────────────
  local deckview_ports="\"${host_port}:3000\""
  local caddy_block="" volume_block=""
  if [[ -n "$domain" ]]; then
    # Caddy erreicht deckview über das Compose-Netz; Loopback-Port für Health/Debug
    deckview_ports="\"127.0.0.1:${host_port}:3000\""
    caddy_block="
  caddy:
    image: caddy:2.11.9-alpine
    container_name: deckview-caddy
    restart: unless-stopped
    depends_on:
      - deckview
    ports:
      - \"80:80\"
      - \"443:443\"
      - \"443:443/udp\"
    environment:
      DECKVIEW_DOMAIN: \"\${DECKVIEW_DOMAIN}\"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - deckview-caddy-data:/data
      - deckview-caddy-config:/config
"
    volume_block="
  deckview-caddy-data:
    name: deckview-caddy-data
  deckview-caddy-config:
    name: deckview-caddy-config"
    cat > "$CADDYFILE" <<CADDYEOF
# Verwaltet vom DockViewHTMLServer-Installer
{\$DECKVIEW_DOMAIN} {
	reverse_proxy deckview:3000
}
CADDYEOF
  else
    rm -f "$CADDYFILE"
  fi

  info "Schreibe ${COMPOSE_FILE} ..."
  cat > "$COMPOSE_FILE" <<COMPEOF
# Verwaltet vom DockViewHTMLServer-Installer – Einstellungen in ${ENV_FILE}, danach \`--update\`.
name: deckview

services:
  deckview:
    image: ghcr.io/diegoheer/deckview:\${DECKVIEW_IMAGE_TAG}
    container_name: deckview
    restart: unless-stopped
    env_file:
      - .env
    ports:
      - ${deckview_ports}
    volumes:
      - deckview-data:/data
    healthcheck:
      test:
        - CMD
        - node
        - -e
        - "fetch('http://localhost:3000/api/health').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))"
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 30s
${caddy_block}${dex_block}
volumes:
  deckview-data:
    name: deckview-data${volume_block}
COMPEOF
  ok "Compose-Datei geschrieben."
}

#--- systemd-Unit -------------------------------------------------------------
write_unit() {
  info "Schreibe systemd-Unit ${UNIT_FILE} (detached, oneshot+RemainAfterExit) ..."
  mkdir -p "$(dirname "$UNIT_FILE")"
  cat > "$UNIT_FILE" <<UNIT
[Unit]
Description=DeckView (Docker Compose)
Wants=network-online.target
After=network-online.target docker.service
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=900
WorkingDirectory=${APP_DIR}
ExecStart=/usr/bin/docker compose -f ${COMPOSE_FILE} --project-directory ${APP_DIR} up -d --remove-orphans --pull=missing
ExecStop=/usr/bin/docker compose -f ${COMPOSE_FILE} --project-directory ${APP_DIR} stop
TimeoutStopSec=90

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  ok "Unit geschrieben."
}

#--- Stack --------------------------------------------------------------------
compose_cmd() {
  docker compose -f "$COMPOSE_FILE" --project-directory "$APP_DIR" "$@"
}

stack_up() {
  info "Ziehe DeckView-Image (ghcr.io/diegoheer/deckview:$(dotenv_get DECKVIEW_IMAGE_TAG)) ..."
  if ! compose_cmd pull; then
    warn "Image-Pull fehlgeschlagen – fahre mit lokalem Image fort (falls vorhanden)."
  fi
  info "Starte Stack (docker compose up -d) ..."
  compose_cmd up -d --remove-orphans
  ok "Stack gestartet."
}

wait_health() {
  local tries=0 code=""
  local port
  port="$(dotenv_get HOST_PORT)"
  [[ -n "$port" ]] || port=3000
  info "Warte auf DeckView (Health: http://127.0.0.1:${port}/api/health) ..."
  while (( tries < 90 )); do
    code="$(curl -sL -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:${port}/api/health" || true)"
    if [[ "$code" == "200" ]]; then
      ok "DeckView-Health antwortet (HTTP 200)."
      return 0
    fi
    sleep 2
    tries=$((tries+1))
  done
  return 1
}

wait_dex() {
  local port tries=0 code=""
  port="$(dotenv_get DEX_PORT)"
  [[ -n "$port" ]] || port=3001
  info "Warte auf Dex (http://127.0.0.1:${port}/dex/.well-known/openid-configuration) ..."
  while (( tries < 30 )); do
    code="$(curl -sL -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:${port}/dex/.well-known/openid-configuration" || true)"
    if [[ "$code" == "200" ]]; then
      ok "Dex-Discovery antwortet (HTTP 200)."
      return 0
    fi
    sleep 2
    tries=$((tries+1))
  done
  err "Dex antwortet nicht (Discovery-Check fehlgeschlagen)."
  err "--- Container-Status (lock-frei) ---"
  timeout 15 docker ps -a --filter label=com.docker.compose.project=deckview --format 'table {{.Names}}\t{{.Status}}' 2>/dev/null || true
  err "--- Letzte 40 Zeilen Dex-Logs ---"
  timeout 20 docker compose -f "$COMPOSE_FILE" --project-directory "$APP_DIR" logs --tail 40 dex 2>&1 || true
  die "Dex-Container nicht erreichbar – Logs oben lesen. Danach Outer erneut ausführen: --update"
}

die_diagnostics() {
  err "DeckView antwortet nicht (Health-Check fehlgeschlagen)."
  err "--- Container-Status (lock-frei) ---"
  timeout 15 docker ps -a --filter label=com.docker.compose.project=deckview --format 'table {{.Names}}\t{{.Status}}' 2>/dev/null || true
  err "--- Letzte 40 Zeilen der Stack-Logs ---"
  timeout 20 docker compose -f "$COMPOSE_FILE" --project-directory "$APP_DIR" logs --tail 40 2>&1 || true
  die "Stack nicht erreichbar – Logs oben lesen. Danach Outer erneut ausführen: --update"
}

check_root_page() {
  local port code=""
  port="$(dotenv_get HOST_PORT)"
  [[ -n "$port" ]] || port=3000
  code="$(curl -sL -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:${port}/" || true)"
  if [[ "$code" == "503" ]]; then
    warn "Webseite / antwortet mit HTTP 503 – DeckView ist noch nicht vollständig konfiguriert (APP_URL/OIDC_* in ${ENV_FILE})."
  elif [[ "$code" =~ ^(2|3)[0-9][0-9]$ ]]; then
    ok "Webseite / antwortet (HTTP ${code})."
  else
    warn "Webseite / antwortet unerwartet (HTTP ${code:-keine Antwort})."
  fi
}

stack_status() {
  info "Container-Status:"
  docker ps --filter label=com.docker.compose.project=deckview --format '  {{.Names}}: {{.Status}}' || true
}

print_inner_summary() {
  echo ""
  ok "${MODE} abgeschlossen: DeckView läuft im CT."
  ok "APP_URL: ${LOGIN_URL}"
  ok "Konfig:  ${ENV_FILE} (0600)"
  ok "Log:     ${LOG_FILE}"
  echo ""
}

#--- Main ---------------------------------------------------------------------
assert_root() {
  if [[ $EUID -ne 0 ]]; then
    die "Inner-Script muss als root laufen (Outer ruft es per pct exec als root auf)."
  fi
}

main() {
  assert_root
  info "DeckView-Inner-Setup (Modus: ${MODE}) gestartet."
  load_conf
  fix_dns
  ensure_tools
  apt_update_with_retries
  base_packages
  install_docker

  if ! command -v timedatectl >/dev/null 2>&1 || ! timedatectl set-timezone "$(pick Europe/Berlin "$CONF_TZ" "$(dotenv_get TZ)")" >/dev/null 2>&1; then
    warn "Zeitzone konnte nicht per timedatectl gesetzt werden (nicht kritisch)."
  fi

  write_env_and_compose
  write_unit
  stack_up
  systemctl enable deckview.service >/dev/null 2>&1 || true
  if ! wait_health; then
    die_diagnostics
  fi
  if [[ "$(dotenv_get DEX_ENABLED)" == "1" ]]; then
    wait_dex
  fi
  check_root_page
  stack_status
  print_inner_summary

  # Konfigurationsdatei mit Secret nach erfolgreichem Setup entfernen
  rm -f "$CONF_FILE"
}

main
