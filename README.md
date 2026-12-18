# 📊 DockViewHTMLServer

One-Click-Installer für [DeckView](https://github.com/DiegoHeer/deckview) (`DiegoHeer/deckview`, AGPL-3.0): selbstgehosteter Viewer und Sharing-Dienst für HTML-, PowerPoint- und PDF-Präsentationen mit Kurzlinks, QR-Code, Handy-Fernbedienung, Team-Freigabe, Versionen, Kommentaren und Analytics – als unprivilegierter LXC-Container auf Proxmox VE.

Repo: `HatchetMan111/DockViewHTMLServer` · Installer v1.0.0 · Image `ghcr.io/diegoheer/deckview:1` (amd64/arm64)

**Wichtig vorab:** DeckView hat keine eigenen Passwörter. Für den Betrieb braucht es zwingend einen OIDC-Login. Zwei Wege:

- **Eigener OIDC-Provider** (Authelia, Pocket ID, Authentik, Keycloak, Zitadel, Tinyauth …) mit einem Client für DeckView; dazu eine öffentliche `APP_URL` (HTTPS, eigene Domain/Subdomain, kein Unterpfad) und Redirect-URI `<APP_URL>/api/auth/callback/oidc` (Client-Typ confidential, `client_secret_post`, Scopes `openid email profile`, PKCE `S256`).
- **Lokaler Login mit Dex** (`--local-login`): Der Installer setzt einen kleinen Dex-Container in denselben LXC; Login mit E-Mail + Passwort über HTTP im LAN – **ohne Domain/HTTPS und ohne externen Provider**. Details unter [Lokaler Login mit Dex](#lokaler-login-mit-dex-ohne-eigenen-oidc-provider).

Ohne `OIDC_*` startet DeckView trotzdem (Health `/api/health` bleibt 200), alle Seiten antworten aber mit HTTP 503. Die Konfiguration kann jederzeit in `/opt/deckview/.env` nachgetragen und mit `--update` übernommen werden.

## Installation

Auf dem Proxmox-Host als root:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockViewHTMLServer/main/install/deckview.sh)"
```

Mit Domain (Caddy holt das HTTPS-Zertifikat automatisch) und OIDC-Konfiguration direkt bei der Installation:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockViewHTMLServer/main/install/deckview.sh)" -- \
  --domain deck.example.com \
  --oidc-issuer https://auth.example.com \
  --oidc-client-id deckview \
  --oidc-client-secret 'dein-client-secret'
```

Der Installer fragt interaktiv nach ID, CPU, RAM, Disk, Unprivileged, optionaler statischer IP, Root-Passwort sowie Domain/APP_URL und den OIDC-Werten (leer = später konfigurieren). Komplett ohne Rückfragen:

```bash
CTID=160 CORES=2 RAM=2048 DISK=8 DOMAIN=deck.example.com \
OIDC_ISSUER=https://auth.example.com OIDC_CLIENT_ID=deckview OIDC_CLIENT_SECRET='…' \
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockViewHTMLServer/main/install/deckview.sh)" -- --non-interactive
```

## Was das Script tut

1. Prüft `pveam`-Templates (Debian 13, Fallback Debian 12) **passend zur Host-Architektur** (`amd64`/`arm64`) und lädt sie bei Bedarf in den Template-Storage.
2. Wählt den Rootfs-Storage automatisch: Thin-Pools (`lvmthin`/`zfs`/`btrfs`) bevorzugt, berücksichtigt dabei den freien Platz für die gewünschte Disk-Größe; sonst `dir`/`lvm` mit Warnung. Alternativ `--storage <name>`.
3. Erstellt unprivilegierten LXC (`--unprivileged 1`, `nesting=1,keyctl=1`, `onboot=1`, `start=1`) inkl. DNS-/Race-Schutz (belegte IDs werden nie gelöscht).
4. Installiert im CT Docker CE + Compose-Plugin (`download.docker.com`-Repo, passend zum Debian-Codename).
5. Schreibt `/opt/deckview/.env` (0600): `DECKVIEW_DOMAIN`, `APP_URL`, `OIDC_*`, optional `SMTP_*`, `DEX_*`, `DECKVIEW_IMAGE_TAG`, `HOST_PORT`, `TZ`.
6. Erzeugt `/opt/deckview/docker-compose.yml`:
   - **Basic** (kein `--domain`): DeckView auf `${HOST_PORT}:3000` – für eigenen Reverse Proxy, Tunnel oder LAN/VPN-Betrieb.
   - **Caddy** (mit `--domain`): DeckView nur auf `127.0.0.1:${HOST_PORT}` + `caddy:2.11.9-alpine` auf Ports 80/443 (443/udp für HTTP/3) mit `/opt/deckview/Caddyfile`.
   - **Dex** (mit `--local-login`): zusätzlich `ghcr.io/dexidp/dex:v2.46.1` auf `${DEX_PORT}:5556` (Default 3001) mit `/opt/deckview/dex/config.yaml` (bcrypt-Hash, Redirect-URI aus `APP_URL`); `OIDC_*` zeigen automatisch auf `http://<CT-IP>:<DEX_PORT>/dex`.
7. Schreibt die systemd-Unit `deckview.service` (oneshot + `RemainAfterExit`, `docker compose up -d --remove-orphans --pull=missing`).
8. Zieht die Images, startet den Stack, wartet auf `/api/health` (HTTP 200) – mit Dex zusätzlich auf dessen Discovery-Endpunkt – und prüft die Startseite (503 = OIDC/APP_URL fehlen noch).
9. Verifiziert vom Host aus: Docker aktiv, erwartete Container laufen, Health-Check 200 (inkl. Dex-Container + Discovery-200); im Caddy-Modus zusätzlich Warnung, falls die Domain noch nicht per HTTPS erreichbar ist.
10. Gibt URL, CT-ID, Ressourcen, Root-Passwort (einmalig), OIDC-Redirect-URI, ggf. Dex-Logindaten und die Verwaltungsbefehle aus.

## Betriebsmodi

| Modus | Aktivierung | Ports | Was du tun musst |
|---|---|---|---|
| **Basic** | ohne `--domain` | `HOST_PORT:3000` (Default 3000) | Reverse Proxy/Tunnel auf den CT-Port zeigen oder LAN/VPN-Zugriff; `APP_URL` muss die öffentliche Adresse sein |
| **Caddy** | `--domain deck.example.com` | 80, 443, 443/udp | DNS-A/AAAA-Record der Domain auf die CT-IP, Ports 80/443 zur CT-IP freigeben; Caddy holt/erneuert Let's-Encrypt-Zertifikate automatisch |

Modus wechseln: `--update --domain deck.example.com` schaltet auf Caddy um; zurück auf Basic per `.env`-Bearbeitung im CT (`DECKVIEW_DOMAIN=` leeren, `APP_URL` anpassen) und `--update`.

Zum Testen eigener Reverse Proxy (nginx/ Traefik/Caddy außerhalb des CT) siehe Upstream-Doku: <https://diegoheer.github.io/deckview/getting-started/reverse-proxy/>. Wichtig sind `Host`-Header, `X-Forwarded-For`, `X-Forwarded-Proto`, Upload-Body > 25 MB (30 MB) und kein Buffering für `/api/remote/` (SSE; DeckView sendet `X-Accel-Buffering: no`).

## Lokaler Login mit Dex (ohne eigenen OIDC-Provider)

DeckView kann statt an einen externen OIDC-Provider an einen kleinen **Dex**-Container im selben LXC angebunden werden. Login dann per E-Mail + Passwort über HTTP im LAN – kein DNS/HTTPS nötig.

```bash
# Neuinstallation mit lokalem Login (E-Mail optional, Default admin@deckview.local)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockViewHTMLServer/main/install/deckview.sh)" -- \
  --local-login --dex-email du@example.com --dex-password 'mindestens-8-zeichen'

# Bestehende Installation (z. B. CT 127) auf lokalen Login umstellen – Passwort wird generiert und angezeigt
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockViewHTMLServer/main/install/deckview.sh)" --update --local-login
```

- Ohne `--dex-password` generiert der Installer ein Passwort (20 Hex-Zeichen) und zeigt es **einmal** in der Summary (`Login-Daten: … Passwort=… (einmalig!)`).
- Der Installer setzt automatisch: `OIDC_ISSUER=http://<CT-IP>:3001/dex`, `OIDC_CLIENT_ID=deckview`, `OIDC_CLIENT_SECRET=<generiertes Secret>`, `OIDC_PROVIDER_NAME=Dex`. `DEX_ENABLED=1` aktiviert den Container.
- **Anmeldung:** URL öffnen → „Sign in with Dex“ → auf der Dex-Seite **E-Mail-Adresse** (`#login`, Default `admin@deckview.local`) und Passwort eingeben → zurück zu DeckView; die erste Anmeldung wird Admin.
- **Verwalten:** Passwort ändern mit `--update --dex-password '…'`, E-Mail mit `--update --dex-email …`, Dex abschalten mit `--update --no-local-login` (danach eigenen OIDC-Provider konfigurieren). Port ändern mit `--dex-port <PORT>`.
- **Grenzen:** Nur für LAN/VPN gedacht (Issuer läuft über `http://<CT-IP>:3001/dex`; im öffentlichen Betrieb mit HTTPS-Domain eigenen OIDC-Provider nutzen). Dex nutzt Memory-Storage: nach einem Neustart des Dex-Containers ist eine neue Dex-Anmeldung nötig (DeckView-Sitzungen bleiben); Login-Nutzer/Konfiguration stehen in `/opt/deckview/dex/config.yaml`. Ein statischer Benutzer `admin`; für mehrere Personen mit zentralem SSO eigenen Provider (Authelia/Pocket ID/…) anbinden.
- **Sicherheit:** In `.env` (0600) stehen Client-Secret und **bcrypt-Hash** (`DEX_PASSWORD_HASH`, kein Klartext-Passwort); `dex/config.yaml` ist 0644 (enthält nur den Hash). Das Installer-Log/Summary zeigt nur ein generiertes Passwort einmalig.

## Nach der Installation

1. Beim OIDC-Provider prüfen: Redirect-URI `https://<APP_URL>/api/auth/callback/oidc` (exakt), Client-Auth `client_secret_post`, Scopes `openid email profile`, PKCE `S256`.
2. `APP_URL`/Domain öffnen → **die erste Anmeldung wird Admin**; weitere Nutzer werden im Admin-Bereich eingeladen.
3. Ohne SMTP (Einladungen/Kommentar-Mails) nutzt man „Copy sign-in link“ auf der Users-Seite und verschickt den Link selbst.
4. **Empfehlung:** Beim Provider einstellen, dass Nutzer ihre E-Mail nicht selbst ändern können (DeckView ordnet Anmeldungen über die E-Mail zu). Alternativ `OIDC_REQUIRE_VERIFIED_EMAIL=true` setzen (nicht bei Authentik-Default, das `email_verified: false` sendet).

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| Standard (empfohlen, bis ~20 Nutzer, etwas PPTX) | 2 | 2048 MB | 8 GB |
| Viele Uploads / große Decks (25 MB/Datei, ZIP bis 2.000 Dateien/100 MB) | 2 | 2048–4096 MB | 16–32 GB |
| Kleiner Test / Einzelperson | 1 | 1024 MB | 8 GB |

Docker-Daemon + Image (~132 MB komprimiert) brauchen ca. 1–1,5 GB Disk; Decks wachsen mit. Swap default 1024 MB.

## Optionen

```
--id, --ctid <ID>        CT-ID (Default: nächste freie via pvesh nextid)
--hostname <NAME>        CT-Hostname (Default: deckview)
--cores <N>              vCPU (Default: 2)
--memory <MB>            RAM in MB (Default: 2048)
--swap <MB>              Swap in MB (Default: 1024)
--rootfs, --disk <GB>    Disk in GB (Default: 8)
--storage <NAME>         Rootfs-Storage (Default: automatisch, Thin-Pool mit Platz)
--template-storage <S>   Storage für vztmpl-Templates (Default: automatisch)
--template <REF>         Template-Referenz erzwingen
--bridge <BRIDGE>        Netzwerk-Bridge (Default: vmbr0)
--vlan <TAG>             VLAN-Tag (optional)
--ip <CIDR>              Statische IP inkl. Prefix, z. B. 10.0.0.5/24 (leer = DHCP)
--gateway <IP>           Gateway (nötig bei --ip)
--password <PW>          Root-Passwort des CT (leer = generieren)
--privileged             Privilegierter CT (Default: unprivileged; nur bei Bedarf)
--port <PORT>            Port im Basic-Modus (Default: 3000)
--tz <TZ>                Zeitzone (Default: Europe/Berlin)
--domain <HOST>          Domain für Caddy-HTTPS (z. B. deck.example.com)
--app-url <URL>          Öffentliche APP_URL (Default: https://<domain> bzw. http://<CT-IP>:<PORT>)
--oidc-issuer <URL>      OIDC-Issuer (z. B. https://auth.example.com)
--oidc-client-id <ID>    OIDC Client-ID
--oidc-client-secret <S> OIDC Client-Secret
--oidc-provider-name <N> Label auf dem Login-Button (Default: SSO)
--oidc-logout-url <URL>  Logout-Weiterleitung des Providers (optional)
--oidc-require-verified-email [=true|false]  Nur verifizierte E-Mails zulassen
--version <TAG>          Image-Tag ghcr.io/diegoheer/deckview (Default: 1; z. B. 1.1.0)
--smtp-host <HOST>       SMTP (optional, zusammen mit --smtp-from)
--smtp-port <PORT>       Default 587; 465 = implizites TLS
--smtp-user <USER>       SMTP-Login
--smtp-password <PW>     SMTP-Passwort
--smtp-from <FROM>       Absender, z. B. "DeckView <deckview@example.com>"
--local-login            Dex als lokalen OIDC-Login im CT einrichten (ohne Domain/HTTPS)
--no-local-login         Dex deaktivieren (dann wieder eigener OIDC-Provider nötig)
--dex-email <MAIL>       Dex-Login-E-Mail (Default: admin@deckview.local)
--dex-password <PW>      Dex-Login-Passwort (Default: generieren; mind. 8 Zeichen)
--dex-port <PORT>        Port des Dex-Containers auf der CT-IP (Default: 3001)
--update | --status | --uninstall [--yes]
--non-interactive        Keine Rückfragen (Defaults + Umgebungsvariablen)
--debug                  Vollständiger bash -x-Trace (Log: /tmp/deckview-install.log)
-h, --help               Hilfe
```

Update, Status, Deinstall:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockViewHTMLServer/main/install/deckview.sh)" --update
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockViewHTMLServer/main/install/deckview.sh)" --status
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockViewHTMLServer/main/install/deckview.sh)" --uninstall --yes
```

`--update` zieht das Image neu, übernimmt geänderte `.env`-Werte und lässt Daten (Volume `deckview-data`) und Secrets unangetastet. Update mit geänderten Werten (nur übergebene Werte ändern sich): `… --update --oidc-client-secret 'neu'` oder `… --update --version 1.1.0`.

## Konfiguration

Datei: `/opt/deckview/.env` im CT (root, 0600; Compose `env_file`). Nach Änderungen `--update` ausführen.

| Variable | Pflicht | Bedeutung |
|---|---|---|
| `APP_URL` | ja | Öffentliche Basis-URL (für OIDC-Redirect und Kurzlinks), z. B. `https://deck.example.com` |
| `OIDC_ISSUER` | ja | Issuer-URL des Providers (Discovery unter `<ISSUER>/.well-known/openid-configuration`) |
| `OIDC_CLIENT_ID` / `OIDC_CLIENT_SECRET` | ja | Client-Zugangsdaten |
| `OIDC_PROVIDER_NAME` | nein | Text des Login-Buttons, Default `SSO` |
| `OIDC_LOGOUT_URL` | nein | Ziel nach „Sign out“ (z. B. Authelia `/logout`, Pocket ID `/logout`) |
| `OIDC_REQUIRE_VERIFIED_EMAIL` | nein | `true` → nur `email_verified: true` |
| `AUTH_SECRET` | nein | 32+ Zeichen; ohne Angabe legt DeckView `/data/auth-secret` im Volume an |
| `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD`, `SMTP_FROM` | nein | E-Mail für Einladungen/Kommentare; nur aktiv, sobald `SMTP_HOST` gesetzt ist |
| `DECKVIEW_IMAGE_TAG` | nein | Image-Tag, Default `1` |
| `DECKVIEW_DOMAIN` | nein | leer = Basic-Modus; gesetzt = Caddy-HTTPS für diese Domain |
| `HOST_PORT` | nein | Host-Port im CT, Default `3000` |
| `TZ` | nein | Zeitzone, Default `Europe/Berlin` |
| `DEX_ENABLED` | nein | `1` = lokaler Login-Provider Dex aktiv (sonst leer) |
| `DEX_PORT` | nein | Port des Dex-Containers auf der CT-IP, Default `3001` |
| `DEX_EMAIL` | nein | Dex-Login-E-Mail, Default `admin@deckview.local` |
| `DEX_PASSWORD_HASH` | nein | bcrypt-Hash des Dex-Passworts (von `--dex-password` erzeugt) |
| `DEX_CLIENT_SECRET` | nein | Client-Secret zwischen DeckView und Dex (automatisch erzeugt) |

Weitere Upstream-Variablen (`LOG_LEVEL`, `LOG_FORMAT`, …) können in `.env` ergänzt werden; unbekannte Zeilen bleiben bei `--update` erhalten. Kompletter Upstream-Katalog: <https://diegoheer.github.io/deckview/reference/environment-variables/>.

## Daten & Backup

Alles liegt im Docker-Volume `deckview-data` (`/data`): SQLite-DB (`app.db` + WAL/SHM), hochgeladene Decks (`decks/`), Auth-Secret (`auth-secret`). Ein Backup (empfohlen: `docker compose stop deckview`, Volume per `tar` sichern, `docker compose start deckview`) beschreibt die Upstream-Doku: <https://diegoheer.github.io/deckview/server/backup-and-upgrade/>.

## Bekannte Stolpersteine (LXC / DeckView)

- **OIDC ist Pflicht:** keine lokalen Passwörter, kein Weg ohne OIDC. Der erste erfolgreiche Login wird Admin, alle weiteren brauchen eine Einladung.
- **OIDC-Provider muss aus dem CT erreichbar sein:** DeckView holt Discovery/Tokens selbst. Bei internem Provider: Hostname muss auch im Container auflösen (ggf. `extra_hosts` in `/opt/deckview/docker-compose.yml`); Hairpin-NAT vermeiden.
- **Eigene Domain/Subdomain, kein Unterpfad:** `https://example.com/deckview` funktioniert nicht; ein Unterpfad bricht Redirects/Assets.
- **Ein Exemplar betreiben:** Phone-Fernbedienungen und Rate-Limits leben im Speicher der einen Instanz; ein Restart beendet laufende Fernbedienungen.
- **Upload-Limit 25 MB fix** (ZIP max. 2.000 Dateien / 100 MB entpackt); PPTX wird beim Upload per `office2pdf` in PDF gewandelt (Animationen/Video/Ton entfallen; nur die Schriften Carlito/Caladea – Calibri/Cambria-metrisch – sind im Image).
- **Caddy hinter Router:** Ports 80/443 müssen von außen zum CT durchgereicht sein; ein _einfacher_ DNS-Record reicht nur im gleichen Netz. Cloudflare-Proxy davor? Dann sieht der CT die Proxy-IP (Rate-Limits teilen) – Upstream empfiehlt „DNS only“ oder eigenen Tunnel.
- **LXC + Docker:** Installer setzt `nesting=1,keyctl=1` (unprivileged). Kein GPU/PCI-Passthrough nötig.
- **Host-Platte voll?** Der Installer wählt Thin-Pools nur mit genug freiem Platz für `DISK`; ist keiner frei, weicht er mit Warnung auf `dir` aus oder bricht mit klarer Meldung ab.

## Tests

- Mock-Harness: `bash harness/run.sh` → **473/473 Assertions grün** (Mocks für `pct`/`pveam`/`pvesm`/`pvesh`/`qm`/`docker`/`systemctl`/`curl`/`apt-get`/`getent`; Inner-Script läuft echt mit Pfad-Umschreibung).
- Abgedeckt u. a.: Basic- und Caddy-Modus, OIDC/SMTP-Overrides, lokaler Dex-Login (Passwort gesetzt/generiert/geändert, E-Mail-Wechsel, Deaktivierung, Discovery-Fehler, Hash-Extraktion trotz htpasswd-/apt-Noise), Secret-Persistenz über Updates, Moduswechsel, Domain-/URL-/Tag-Validierung, Storage-Platzprüfung & Auswahl, Template-Arch-Filter + Fallback/Debian-12/Download, DNS-Fallback, apt-Sandbox/Retries, Docker-Neuinstall vs. vorhanden, Pull-/Health-Fehlerdiagnose, Spawn-Fail, Race-/„already exists“-Schutz (fremde CTs werden nie gelöscht), `--status`, `--uninstall` mit/ohne `--yes`, `--debug`, `--`-Trenner und `bash -c`-`$0`-Fallback.
- **Original-One-Liner vom GitHub-Raw-Pfad** (18.12.2026, `HatchetMan111/DockViewHTMLServer`): `bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DockViewHTMLServer/main/install/deckview.sh)" -- --non-interactive --rootfs 4` → CT 127 @ 10.120.1.138 (Debian 13, 2 vCPU / 2048 MB / 4 GB `local-lvm`), Docker CE 29.10.2 + Compose-Plugin, Image-Pull, Container healthy, `/api/health` 200, `/` 503 (OIDC noch leer); Reboot-Test ✔ (Unit active, healthy, Health 200). Die dokumentierten Raw-Befehle (`--status`, `--update`, `--uninstall --yes`) nutzen denselben Pfad.
- **Echter Proxmox-Lauf** (ProxSmartHome, PVE 9.1.1, Host-Debian, 18.12.2026) auf CT 130 (Debian 13, 2 vCPU / 2048 MB / 4 GB `local`; `local-lvm` war zu 98 % voll → Speicherprüfung wich korrekt mit Warnung auf `local` aus):
  - Installation: `pct create` (nesting+keyctl, unprivileged, onboot=1), Docker CE 29.10.2 + Compose-Plugin 5.8.1, Image `ghcr.io/diegoheer/deckview:1` (132 MB) gepullt, Container healthy, `/api/health` = 200, `/` = 503 (OIDC noch leer) wie dokumentiert.
  - `--update` mit OIDC-/APP_URL-Werten: Container neu erstellt, `/api/health` 200, `/` 200 (konfiguriert), Summary mit tatsächlichen CT-Ressourcen (4 GB `local`).
  - **Reboot-Test** (`pct reboot 130`): `onboot=1`, Unit `deckview.service` active+enabled, `docker ps` healthy, `/api/health` 200, `/` 307 → Autostart nach Neustart funktioniert.
  - `--status` zeigte URL/Container/Health/Webseite; `--uninstall --yes` entfernte Stack und CT sauber (`--purge`). Test-CT danach gelöscht.
  - Hinweis: Beim ersten Versuch lief zeitgleich ein anderer Prozess auf dem Host, der die ID 125 belegte; der „already exists“-Schutz hat ein Löschen des fremden CT verhindert (und wurde danach zusätzlich gehärtet/getestet).
- **Lokaler Login mit Dex auf CT 127 live getestet** (18.12.2026): `--update --local-login` per Raw-One-Liner → `ghcr.io/dexidp/dex:v2.46.1` läuft als `deckview-dex`, Discovery `http://10.120.1.138:3001/dex/.well-known/openid-configuration` = 200, `OIDC_*` automatisch gesetzt, `/` = 307 (konfiguriert). **Browser-Test mit Playwright:** `/` → `/onboarding` → „Sign in with Dex“ → Dex-Login mit `admin@deckview.local` + Passwort → zurück zu DeckView → Onboarding „You are the admin“ → Dashboard „Your decks“ (Admin angemeldet). Live-Bug dabei gefunden/gefixt: `htpasswd`-/`apt`-Ausgaben landeten zunächst im bcrypt-Hash (YAML-Control-Zeichen → Dex startete nicht); jetzt stderr + Regex-Extraktion, kaputte Hashes werden bei `--update` automatisch durch ein neu generiertes Passwort ersetzt (Harness-Fall C57).

## Lizenz

Installer-Skripte: MIT (`LICENSE`). DeckView selbst: AGPL-3.0-or-later – wer eine geänderte Version als Dienst für andere betreibt, muss den Quellcode anbieten.
