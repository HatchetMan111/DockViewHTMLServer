#!/usr/bin/env bash
#=============================================================================
# 🧪 Harness für DockViewHTMLServer
#-----------------------------------------------------------------------------
# Outer läuft gegen Mocks (pct/pveam/pvesm/pvesh/qm/ip/curl), das Inner-Script
# läuft ECHT mit Pfad-Umschreibung (SB-Pfade). Läuft unter `unshare -rm`, damit
# die Root-Prüfung des Production-Scripts greift.
#
# Aufruf: bash harness/run.sh
#         HARNESS_KEEP=1 bash harness/run.sh   (Mock-Root behalten)
#=============================================================================
set -uo pipefail
unset -f grep 2>/dev/null || true

REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
OUTER="$REPO/install/deckview.sh"
INNER_SRC="$REPO/install/deckview-inner.sh"

if [[ $EUID -ne 0 ]]; then
  exec unshare -rm bash "$0" "$@"
fi

PASS=0
FAIL=0
FAILED_MSGS=""
MKROOT="${MKROOT:-$(mktemp -d /tmp/deckview-harness.XXXXXX)}"
BIN_OUTER="$MKROOT/bin-outer"
BIN_INNER="$MKROOT/bin-inner"
SB="$MKROOT/sb"
STATE="$MKROOT/state"
ASSETS="$MKROOT/assets"
LOG="$MKROOT/last.log"
RC=0
ARGS=()
CASE=""
HARCH="$(dpkg --print-architecture 2>/dev/null || echo amd64)"

cleanup() {
  if [[ "${HARNESS_KEEP:-0}" == "1" ]]; then
    echo "HARNESS_KEEP=1 — Mock-Root behalten: $MKROOT"
  else
    rm -rf "$MKROOT"
  fi
}
trap cleanup EXIT

mkdir -p "$BIN_OUTER" "$BIN_INNER" "$STATE" "$ASSETS" "$MKROOT/home"

#--- Reale Tools verlinken ----------------------------------------------------
link_real() {
  local dir=$1 tool=$2 real
  real="$(env -i bash -c "PATH=/usr/bin:/bin:/usr/sbin:/sbin command -v '$tool'" 2>/dev/null || true)"
  if [[ -n "$real" && "$real" != "$tool" && -f "$real" ]]; then
    ln -sf "$real" "$dir/$tool"
  fi
}
REAL_TOOLS=(bash cat grep sed awk head tail sort tr cp rm mkdir mktemp chmod install
  basename dirname env tee timeout dpkg readlink uname id stat touch sleep openssl mv ls
  cut wc seq date printf)
for t in "${REAL_TOOLS[@]}"; do
  link_real "$BIN_OUTER" "$t"
  link_real "$BIN_INNER" "$t"
done
# sleep als No-op (schnelle Läufe) — VORHER rm -f, sonst wird das REAL-Binary trunciert!
for dir in "$BIN_OUTER" "$BIN_INNER"; do
  rm -f "$dir/sleep"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/sleep"
  chmod +x "$dir/sleep"
done

write_mock() { # $1 = dir, $2 = name, stdin = Inhalt
  local dir=$1 name=$2
  rm -f "$dir/$name"
  cat > "$dir/$name"
  chmod +x "$dir/$name"
}

#--- pct-Mock (Outer) ---------------------------------------------------------
write_mock "$BIN_OUTER" pct <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
SB="$MK/sb"
BIN_INNER="$MK/bin-inner"
mkdir -p "$ST"
rw() {
  local a=$1
  a="${a//\/opt\/deckview/$SB/opt/deckview}"
  a="${a//\/var\/log\/deckview-setup.log/$SB/var/log/deckview-setup.log}"
  a="${a//\/etc\/systemd\/system/$SB/etc/systemd/system}"
  a="${a//\/etc\/apt/$SB/etc/apt}"
  a="${a//\/etc\/resolv.conf/$SB/etc/resolv.conf}"
  a="${a//\/etc\/nsswitch.conf/$SB/etc/nsswitch.conf}"
  a="${a//\/etc\/hosts/$SB/etc/hosts}"
  a="${a//\/etc\/os-release/$SB/etc/os-release}"
  a="${a//\/root\/deckview-inner.sh/$SB/root/deckview-inner.sh}"
  a="${a//\/root\/deckview-install.conf/$SB/root/deckview-install.conf}"
  if [[ "$a" == "/root" ]]; then a="$SB/root"; fi
  printf '%s' "$a"
}
cmd="${1:-}"; shift 2>/dev/null || true
printf '%s %s\n' "$cmd" "$*" >> "$ST/pct-calls.txt"
case "$cmd" in
  list)
    cat "$ST/pct-list.txt" 2>/dev/null || printf 'VMID Status Lock Name\n'
    ;;
  config)
    id="${1:-}"
    row="$(awk -v id="$id" '$1==id {print $NF}' "$ST/pct-list.txt" 2>/dev/null || true)"
    printf 'hostname: %s\n' "${row:-unknown}"
    if [[ "${row:-}" == "deckview" ]]; then
      printf 'description: DeckView (DockViewHTMLServer-Installer)\n'
    fi
    if [[ -f "$ST/ct-cfg-$id" ]]; then cat "$ST/ct-cfg-$id"; fi
    ;;
  create)
    printf '%s\n' "$*" >> "$ST/pct-create-args.txt"
    id="${1:-}"
    hn="deckview"
    prev=""
    for a in "$@"; do
      if [[ "$prev" == "--hostname" ]]; then hn="$a"; fi
      prev="$a"
    done
    if [[ "${DECKVIEW_RACE_EXISTS:-0}" == "1" ]]; then
      # Race simulieren: ein anderer Prozess hat die ID kurz zuvor belegt
      if ! awk -v id="$id" '$1==id {f=1} END{exit f?0:1}' "$ST/pct-list.txt" 2>/dev/null; then
        printf '%s running  other-app\n' "$id" >> "$ST/pct-list.txt"
      fi
      echo "CT ${id} already exists on node 'ProxSmartHome'" >&2
      exit 1
    fi
    if [[ "${DECKVIEW_FAIL_CREATE:-0}" == "1" ]]; then
      echo "mock: pct create fehlgeschlagen" >&2
      if ! awk -v id="$id" '$1==id {f=1} END{exit f?0:1}' "$ST/pct-list.txt" 2>/dev/null; then
        printf '%s stopped  %s\n' "$id" "$hn" >> "$ST/pct-list.txt"
      fi
      exit 1
    fi
    if ! awk -v id="$id" '$1==id {f=1} END{exit f?0:1}' "$ST/pct-list.txt" 2>/dev/null; then
      if [[ "${DECKVIEW_FAIL_SPAWN:-0}" == "1" ]]; then
        printf '%s stopped  %s\n' "$id" "$hn" >> "$ST/pct-list.txt"
      else
        printf '%s running  %s\n' "$id" "$hn" >> "$ST/pct-list.txt"
      fi
    fi
    cores=""; mem=""; rootfs=""; prev=""
    for a in "$@"; do
      case "$prev" in
        --cores) cores="$a" ;;
        --memory) mem="$a" ;;
        --rootfs) rootfs="$a" ;;
      esac
      prev="$a"
    done
    if [[ -n "$rootfs" ]]; then
      st="${rootfs%%:*}"; sz="${rootfs##*:}"
      printf 'cores: %s\nmemory: %s\nrootfs: %s:%s/vm-%s-disk-0.raw,size=%sG\n' \
        "$cores" "$mem" "$st" "$id" "$id" "$sz" > "$ST/ct-cfg-$id"
    fi
    exit 0
    ;;
  push)
    src="${2:-}"; dest="${3:-}"
    d="$(rw "$dest")"
    mkdir -p "$(dirname "$d")"
    if [[ "$dest" == *deckview-inner.sh* ]]; then
      sed -e "s|/opt/deckview|$SB/opt/deckview|g" \
          -e "s|/root/deckview-inner.sh|$SB/root/deckview-inner.sh|g" \
          -e "s|/root/deckview-install.conf|$SB/root/deckview-install.conf|g" \
          -e "s|/var/log/deckview-setup.log|$SB/var/log/deckview-setup.log|g" \
          -e "s|/etc/systemd/system|$SB/etc/systemd/system|g" \
          -e "s|/etc/apt|$SB/etc/apt|g" \
          -e "s|/etc/resolv.conf|$SB/etc/resolv.conf|g" \
          -e "s|/etc/nsswitch.conf|$SB/etc/nsswitch.conf|g" \
          -e "s|/etc/hosts|$SB/etc/hosts|g" \
          -e "s|/etc/os-release|$SB/etc/os-release|g" \
          "$src" > "$d"
    else
      cp "$src" "$d"
    fi
    if [[ "${DECKVIEW_FAIL_PUSH:-0}" == "1" ]]; then
      echo "mock: pct push fehlgeschlagen" >&2
      exit 1
    fi
    exit 0
    ;;
  status)
    id="${1:-}"
    row="$(awk -v id="$id" '$1==id {print $2}' "$ST/pct-list.txt" 2>/dev/null || true)"
    printf 'status: %s\n' "${row:-unknown}"
    ;;
  start)
    id="${1:-}"
    if [[ -f "$ST/pct-list.txt" ]]; then
      awk -v id="$id" 'BEGIN{OFS=" "} $1==id {$2="running"; print $1,$2,"",$NF; next} {print}' \
        "$ST/pct-list.txt" > "$ST/pct-list.tmp" && mv "$ST/pct-list.tmp" "$ST/pct-list.txt"
    fi
    exit 0
    ;;
  stop)
    id="${1:-}"
    if [[ -f "$ST/pct-list.txt" ]]; then
      awk -v id="$id" 'BEGIN{OFS=" "} $1==id {$2="stopped"; print $1,$2,"",$NF; next} {print}' \
        "$ST/pct-list.txt" > "$ST/pct-list.tmp" && mv "$ST/pct-list.tmp" "$ST/pct-list.txt"
    fi
    exit 0
    ;;
  destroy)
    id="${1:-}"
    if [[ -f "$ST/pct-list.txt" ]]; then
      grep -v "^$id " "$ST/pct-list.txt" > "$ST/pct-list.tmp" || true
      mv "$ST/pct-list.tmp" "$ST/pct-list.txt"
    fi
    exit 0
    ;;
  exec)
    id="${1:-}"; shift || true
    if [[ "${1:-}" == "--" ]]; then shift; fi
    if [[ "${1:-}" == "env" ]]; then
      shift
      while [[ $# -gt 0 && "$1" == *=* ]]; do
        k="${1%%=*}"; v="${1#*=}"
        export "$k=$(rw "$v")"
        shift
      done
    fi
    cmdword="${1:-}"; shift 2>/dev/null || true
    case "$cmdword" in
      bash)
        script="${2:-}"
        if [[ "$script" == *deckview-inner.sh* ]]; then
          printf 'exec-inner\n' >> "$ST/pct-calls.txt"
          if [[ ! -f "$SB/root/deckview-inner.sh" ]]; then
            echo "HARNESS: Inner fehlt unter $SB/root/deckview-inner.sh (push fehlgeschlagen?)" >&2
            exit 1
          fi
          exec env PATH="$BIN_INNER" bash "$SB/root/deckview-inner.sh"
        fi
        echo "HARNESS: unerwartetes bash -c: $script" >&2
        exit 2
        ;;
      hostname)
        printf '10.0.0.42 '
        exit 0
        ;;
      mkdir)
        mm=(); for a in "$@"; do mm+=("$(rw "$a")"); done
        /usr/bin/mkdir -p "${mm[@]}"
        exit 0
        ;;
      cat)
        mm=(); for a in "$@"; do mm+=("$(rw "$a")"); done
        /usr/bin/cat "${mm[@]}" 2>/dev/null
        exit 0
        ;;
      tail)
        mm=(); for a in "$@"; do mm+=("$(rw "$a")"); done
        /usr/bin/tail "${mm[@]}" 2>/dev/null
        exit 0
        ;;
      systemctl|docker|curl)
        exec env PATH="$BIN_INNER" "$cmdword" "$@"
        ;;
      timeout)
        shift || true
        exec env PATH="$BIN_INNER" "$@"
        ;;
      *)
        echo "HARNESS: unbekannter exec-Befehl: $cmdword $*" >&2
        exit 2
        ;;
    esac
    ;;
  *) exit 0 ;;
esac
MOCK

#--- pveam-Mock (Outer) -------------------------------------------------------
write_mock "$BIN_OUTER" pveam <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
ST="$(dirname "$HS")/state"
mkdir -p "$ST"
cmd="${1:-}"; shift 2>/dev/null || true
case "$cmd" in
  list)
    if [[ "${DECKVIEW_PVEAM_EMPTY:-0}" == "1" ]]; then exit 0; fi
    if [[ "${DECKVIEW_PVEAM_ONLY12:-0}" == "1" ]]; then
      printf 'local  vztmpl/debian-12-standard_12.12-1_amd64.tar.zst  118.00MB\n'
      printf 'local  vztmpl/debian-12-standard_12.12-1_arm64.tar.zst  117.00MB\n'
      exit 0
    fi
    printf 'local  vztmpl/debian-13-standard_13.6-1_amd64.tar.zst  123.93MB\n'
    printf 'local  vztmpl/debian-13-standard_13.6-1_arm64.tar.zst  123.48MB\n'
    printf 'local  vztmpl/debian-12-standard_12.12-1_amd64.tar.zst  118.00MB\n'
    exit 0
    ;;
  available)
    printf 'system          debian-13-standard_13.6-1_amd64.tar.zst  123.93MB\n'
    printf 'system          debian-13-standard_13.6-1_arm64.tar.zst  123.48MB\n'
    printf 'system          debian-12-standard_12.12-1_amd64.tar.zst  118.00MB\n'
    exit 0
    ;;
  update) exit 0 ;;
  download)
    printf 'download %s\n' "$*" >> "$ST/pveam-calls.txt"
    exit 0
    ;;
  *) exit 0 ;;
esac
MOCK

#--- pvesh-Mock (Outer) -------------------------------------------------------
write_mock "$BIN_OUTER" pvesh <<'MOCK'
#!/usr/bin/env bash
cmd="${1:-}"; path="${2:-}"
if [[ "$cmd" == "get" && "$path" == "/cluster/nextid" ]]; then
  if [[ "${DECKVIEW_PVEH_FAIL:-0}" == "1" ]]; then exit 1; fi
  echo "150"
  exit 0
fi
exit 0
MOCK

#--- qm-Mock (Outer) ----------------------------------------------------------
write_mock "$BIN_OUTER" qm <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
ST="$(dirname "$HS")/state"
case "${1:-}" in
  status)
    if [[ -f "$ST/vm-ids" ]] && grep -qx "${2:-}" "$ST/vm-ids"; then
      printf 'status: running\n'; exit 0
    fi
    printf 'Configuration file "qm/%s.conf" does not exist\n' "${2:-}" >&2
    exit 2
    ;;
  list)
    printf '  VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID\n'
    if [[ -f "$ST/vm-ids" ]]; then
      while read -r vid; do [[ -n "$vid" ]] && printf '  %s mockvm running 1024 10 0\n' "$vid"; done < "$ST/vm-ids"
    fi
    exit 0
    ;;
  *) exit 0 ;;
esac
MOCK

#--- pvesm-Mock (Outer; rootdir- und vztmpl-Storage getrennt, PVE9-%-Spalte) ---
write_mock "$BIN_OUTER" pvesm <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
ST="$(dirname "$HS")/state"
case "$*" in
  *vztmpl*)
    printf 'Name Type Status Total Used Available %%\n'
    printf 'local dir active 8589934592 1073741824 7516192768 12.5%%\n'
    ;;
  *)
    printf 'Name Type Status Total Used Available %%\n'
    if [[ "${DECKVIEW_PVESM_THIN_FULL:-0}" == "1" ]]; then
      printf 'local-lvm lvmthin active 165195776 161891860 3303915 98.0%%\n'
    elif [[ "${DECKVIEW_PVESM_ALL_FULL:-0}" == "1" ]]; then
      printf 'local-lvm lvmthin active 165195776 161891860 3303915 98.0%%\n'
    elif [[ "${DECKVIEW_PVESM_NO_THIN:-0}" != "1" ]]; then
      printf 'local-lvm lvmthin active 8589934592 1073741824 7516192768 12.5%%\n'
    fi
    if [[ "${DECKVIEW_PVESM_ALL_FULL:-0}" == "1" ]]; then
      printf 'local dir active 71126168 70000000 1100000 98.5%%\n'
    else
      printf 'local dir active 71126168 49556972 17910444 69.67%%\n'
    fi
    ;;
esac
exit 0
MOCK

#--- ip-Mock (Outer) ----------------------------------------------------------
write_mock "$BIN_OUTER" ip <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == "link" ]]; then
  printf '3: %s: <BROADCAST,MULTICAST,UP,LOWER_UP>\n' "${3:-vmbr0}"
fi
exit 0
MOCK

#--- curl-Mock (Outer + Inner) -------------------------------------------------
write_mock "$BIN_OUTER" curl <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
mkdir -p "$ST"
printf '%s\n' "$*" >> "$ST/curl-calls.txt"
dest=""; url=""; prev_o=0
for a in "$@"; do
  if [[ "$prev_o" == "1" ]]; then dest="$a"; prev_o=0; continue; fi
  case "$a" in
    -o) prev_o=1 ;;
    http:*|https:*) url="$a" ;;
  esac
done
case "$url" in
  *raw.githubusercontent.com*)
    if [[ "${DECKVIEW_CURL_LAG:-0}" == "1" ]]; then
      printf '<html>502 Bad Gateway</html>\n' > "$dest"
      exit 0
    fi
    src="$MK/assets/$(basename "$url")"
    if [[ -f "$src" ]]; then cp "$src" "$dest"; exit 0; fi
    exit 22
    ;;
  *download.docker.com*)
    printf 'MOCK-GPG-KEY\n' > "$dest"
    exit 0
    ;;
  *localhost*|*127.0.0.1*|*10.0.0.42*|*deck.example.com*)
    if [[ -f "$ST/healthy" ]]; then
      if [[ "${DECKVIEW_FAIL_HTTPS:-0}" == "1" && "$url" == https://* ]]; then printf '000'; exit 7; fi
      if [[ "$url" == *"/.well-known/openid-configuration"* ]]; then
        if [[ "${DECKVIEW_FAIL_DEX:-0}" == "1" ]]; then printf '000'; exit 7; fi
        printf '200'
        exit 0
      fi
      if [[ "$url" == *"/api/health"* ]]; then
        if [[ "${DECKVIEW_FAIL_HEALTH:-0}" == "1" ]]; then printf '000'; exit 7; fi
        printf '200'
        exit 0
      fi
      if [[ -f "$ST/root-configured" ]]; then printf '200'; else printf '503'; fi
      exit 0
    fi
    printf '000'
    exit 7
    ;;
  *) printf '200'; exit 0 ;;
esac
MOCK
cp "$BIN_OUTER/curl" "$BIN_INNER/curl"

#--- apt-get-Mock (Inner) -------------------------------------------------------
write_mock "$BIN_INNER" apt-get <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
ST="$(dirname "$HS")/state"
mkdir -p "$ST"
sub=""
for a in "$@"; do
  case "$a" in
    -*) continue ;;
    *) if [[ -z "$sub" ]]; then sub="$a"; break; fi ;;
  esac
done
case "$sub" in
  update)
    cnt="$(cat "$ST/apt-update-count" 2>/dev/null || echo 0)"
    cnt=$((cnt+1))
    printf '%s\n' "$cnt" > "$ST/apt-update-count"
    if [[ "${DECKVIEW_FAIL_APT_UPDATE:-0}" == "1" ]]; then exit 1; fi
    if [[ -n "${DECKVIEW_FAIL_APT_UPDATE_N:-}" ]] && [[ "$cnt" -le "${DECKVIEW_FAIL_APT_UPDATE_N}" ]]; then exit 1; fi
    exit 0
    ;;
  install)
    printf '%s\n' "$*" >> "$ST/apt-calls.txt"
    if printf '%s\n' "$*" | grep -q docker-ce; then touch "$ST/docker-installed"; fi
    if [[ "${DECKVIEW_FAIL_DOCKER_INSTALL:-0}" == "1" ]] && printf '%s\n' "$*" | grep -q docker-ce; then
      echo "mock: apt-get install docker-ce fehlgeschlagen" >&2
      exit 1
    fi
    exit 0
    ;;
  *) exit 0 ;;
esac
MOCK

#--- docker-Mock (Inner) ---------------------------------------------------------
write_mock "$BIN_INNER" docker <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
mkdir -p "$ST"
if [[ "${DECKVIEW_DOCKER_PREINSTALLED:-0}" != "1" && ! -f "$ST/docker-installed" ]]; then
  case "$*" in
    --version|"compose version") exit 127 ;;
  esac
fi
printf '%s\n' "$*" >> "$ST/docker-calls.txt"
case "${1:-}" in
  --version) printf 'Docker version 27.3.1, mock\n'; exit 0 ;;
  ps)
    if [[ -f "$ST/healthy" ]]; then
      if [[ "$*" == *'{{.Status}}'* ]]; then
        printf '  deckview: Up 2 minutes\n'
        if [[ -f "$ST/caddy-running" ]]; then printf '  deckview-caddy: Up 2 minutes\n'; fi
        if [[ -f "$ST/dex-running" ]]; then printf '  deckview-dex: Up 2 minutes\n'; fi
      else
        printf 'deckview\n'
        if [[ -f "$ST/caddy-running" ]]; then printf 'deckview-caddy\n'; fi
        if [[ -f "$ST/dex-running" ]]; then printf 'deckview-dex\n'; fi
      fi
    fi
    exit 0
    ;;
  images) printf 'ghcr.io/diegoheer/deckview:1  512MB\n'; exit 0 ;;
  logs) exit 0 ;;
  compose)
    shift
    compose_file=""; projdir=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -f) compose_file="$2"; shift 2 ;;
        --project-directory) projdir="$2"; shift 2 ;;
        *) break ;;
      esac
    done
    sub="${1:-}"; shift 2>/dev/null || true
    case "$sub" in
      version) printf 'Docker Compose version v2.39.1 (mock)\n'; exit 0 ;;
      config) exit 0 ;;
      pull)
        printf 'compose pull\n' >> "$ST/docker-compose-calls.txt"
        if [[ "${DECKVIEW_FAIL_PULL:-0}" == "1" ]]; then
          echo "mock: pull fehlgeschlagen" >&2
          exit 1
        fi
        exit 0
        ;;
      up)
        if [[ " $* " == *" -d "* ]]; then
          printf 'compose up -d\n' >> "$ST/docker-compose-calls.txt"
          touch "$ST/healthy"
          cfile="${compose_file:-$projdir/docker-compose.yml}"
          if grep -q 'container_name: deckview-caddy' "$cfile" 2>/dev/null; then
            touch "$ST/caddy-running"
          else
            rm -f "$ST/caddy-running"
          fi
          if grep -q 'container_name: deckview-dex' "$cfile" 2>/dev/null; then
            touch "$ST/dex-running"
          else
            rm -f "$ST/dex-running"
          fi
          envfile="$(dirname "$cfile")/.env"
          if grep -q '^OIDC_CLIENT_SECRET=.\+' "$envfile" 2>/dev/null \
             && grep -q '^OIDC_ISSUER=.\+' "$envfile" 2>/dev/null \
             && grep -q '^OIDC_CLIENT_ID=.\+' "$envfile" 2>/dev/null \
             && grep -q '^APP_URL=.\+' "$envfile" 2>/dev/null; then
            touch "$ST/root-configured"
          else
            rm -f "$ST/root-configured"
          fi
        fi
        exit 0
        ;;
      down)
        printf 'compose down\n' >> "$ST/docker-compose-calls.txt"
        rm -f "$ST/healthy" "$ST/caddy-running" "$ST/dex-running" "$ST/root-configured"
        exit 0
        ;;
      ps) printf 'deckview  Up\n'; exit 0 ;;
      logs) exit 0 ;;
      *) exit 0 ;;
    esac
    ;;
  *) exit 0 ;;
esac
MOCK

#--- systemctl-Mock (Inner) ------------------------------------------------------
write_mock "$BIN_INNER" systemctl <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
ST="$(dirname "$HS")/state"
mkdir -p "$ST"
printf '%s\n' "$*" >> "$ST/systemctl-calls.txt"
case "$*" in
  *"is-active docker"*)
    if [[ "${DECKVIEW_FAIL_DOCKER_ACTIVE:-0}" == "1" ]]; then echo "activating"; exit 3; fi
    echo "active"; exit 0
    ;;
  *"daemon-reload"*) exit 0 ;;
  *"enable deckview.service"*) touch "$ST/unit-enabled"; exit 0 ;;
  *"enable --now docker"*) exit 0 ;;
  *) exit 0 ;;
esac
MOCK

#--- getent-Mock (Inner; DNS-3er-Fenster) ----------------------------------------
write_mock "$BIN_INNER" getent <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
ST="$(dirname "$HS")/state"
mkdir -p "$ST"
cnt="$(cat "$ST/getent-count" 2>/dev/null || echo 0)"
cnt=$((cnt+1))
printf '%s\n' "$cnt" > "$ST/getent-count"
if [[ -n "${DECKVIEW_DNS_FAIL_FIRST_N:-}" ]] && [[ "$cnt" -le "${DECKVIEW_DNS_FAIL_FIRST_N}" ]]; then
  exit 1
fi
exit 0
MOCK

#--- runuser-Mock (Inner; apt-Sandbox-Fallback) ----------------------------------
write_mock "$BIN_INNER" runuser <<'MOCK'
#!/usr/bin/env bash
if [[ "${DECKVIEW_FAIL_RUNUSER:-0}" == "1" ]]; then
  echo "mock: runuser _apt schlägt fehl" >&2
  exit 1
fi
exit 0
MOCK

#--- id-Mock (Inner: _apt existiert) ---------------------------------------------
write_mock "$BIN_INNER" id <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

#--- hostname-Mock (Inner) -------------------------------------------------------
write_mock "$BIN_INNER" hostname <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == "-I" ]]; then printf '10.0.0.42 '; else printf 'deckview\n'; fi
exit 0
MOCK

#--- timedatectl-Mock (Inner) ----------------------------------------------------
write_mock "$BIN_INNER" timedatectl <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

#--- htpasswd-Mock (Inner; bcrypt-Ersatz, Hash enthält das Passwort) ------------
write_mock "$BIN_INNER" htpasswd <<'MOCK'
#!/usr/bin/env bash
pw="${!#}"
if [[ "${DECKVIEW_HTPASSWD_NOISY:-0}" == "1" ]]; then
  echo "Preparing to unpack .../apache2-utils.deb ..."
  echo "(Reading database ... 100%)"
fi
prefix="MOCK${pw}"
pad="abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
need=$((53 - ${#prefix}))
[[ $need -lt 0 ]] && need=0
printf ':$2y$10$%s%s\n' "$prefix" "${pad:0:$need}"
MOCK

#--- Harness-Infrastruktur -------------------------------------------------------
reset_case() {
  rm -rf "$SB" "$STATE"
  mkdir -p "$SB/root" "$SB/opt" \
    "$SB/etc/systemd/system" "$SB/etc/apt/apt.conf.d" "$SB/etc/apt/keyrings" \
    "$SB/etc/apt/sources.list.d" "$SB/var/log" "$SB/etc" "$STATE"
  printf 'NAME="Debian GNU/Linux"\nVERSION_ID="13"\nVERSION_CODENAME="trixie"\nID=debian\n' > "$SB/etc/os-release"
  printf 'nameserver 192.168.178.111\n' > "$SB/etc/resolv.conf"
  printf '127.0.0.1 localhost\n' > "$SB/etc/hosts"
  printf 'hosts: files dns\n' > "$SB/etc/nsswitch.conf"
  printf 'VMID Status Lock Name\n' > "$STATE/pct-list.txt"
  cp "$INNER_SRC" "$ASSETS/deckview-inner.sh"
  ARGS=()
  RC=0
}

set_list() { # $@ = CT-Zeilen "VMID Status Lock Name"
  printf 'VMID Status Lock Name\n' > "$STATE/pct-list.txt"
  local row
  for row in "$@"; do
    printf '%s\n' "$row" >> "$STATE/pct-list.txt"
  done
}

run_outer() { # $@ = zusätzliche Umgebungsvariablen (KEY=VALUE)
  env -i PATH="$BIN_OUTER" HOME="$MKROOT/home" DECKVIEW_STATE="$STATE" DECKVIEW_ASSET_DIR="$ASSETS" "$@" \
    bash "$OUTER" "${ARGS[@]}" > "$LOG" 2>&1
  RC=$?
  cp "$LOG" "$MKROOT/log-$CASE.log" 2>/dev/null || true
}

run_outer_download() { # ohne DECKVIEW_ASSET_DIR → fetch_inner über curl-Mock
  env -i PATH="$BIN_OUTER" HOME="$MKROOT/home" DECKVIEW_STATE="$STATE" "$@" \
    bash "$OUTER" "${ARGS[@]}" > "$LOG" 2>&1
  RC=$?
  cp "$LOG" "$MKROOT/log-$CASE.log" 2>/dev/null || true
}

run_outer_bashc() { # simuliert: bash -c "$(wget ...)" <arg0> → $0=arg0 (Grube 8)
  local arg0="${1:-}"; shift || true
  env -i PATH="$BIN_OUTER" HOME="$MKROOT/home" DECKVIEW_STATE="$STATE" DECKVIEW_ASSET_DIR="$ASSETS" \
    bash -c "$(cat "$OUTER")" "$arg0" > "$LOG" 2>&1
  RC=$?
  cp "$LOG" "$MKROOT/log-$CASE.log" 2>/dev/null || true
}

ok_a() { PASS=$((PASS + 1)); }
fail_a() {
  FAIL=$((FAIL + 1))
  FAILED_MSGS+="  ✖ [$CASE] $1
"
  echo "  ✖ [$CASE] $1"
}
a() { # Muster (grep -F) in Datei/Log erwarten
  local p=$1 f="${2:-$LOG}"
  if [[ ! -f "$f" ]]; then fail_a "Datei fehlt (grep unmöglich): $f"; return 0; fi
  if grep -Fq -- "$p" "$f"; then ok_a; else fail_a "erwartet in $f: '$p'"; fi
}
a_re() { # Regex (grep -E) in Datei/Log
  local p=$1 f="${2:-$LOG}"
  if [[ ! -f "$f" ]]; then fail_a "Datei fehlt (grep unmöglich): $f"; return 0; fi
  if grep -Eq -- "$p" "$f"; then ok_a; else fail_a "erwartet (re) in $f: '$p'"; fi
}
a_no() {
  local p=$1 f="${2:-$LOG}"
  if [[ ! -f "$f" ]]; then ok_a; return 0; fi
  if grep -Fq -- "$p" "$f"; then fail_a "unerwartet gefunden in $f: '$p'"; else ok_a; fi
}
a_file() { if [[ -f "$1" ]]; then ok_a; else fail_a "Datei fehlt: $1"; fi; }
a_no_file() { if [[ -f "$1" ]]; then fail_a "Datei sollte fehlen: $1"; else ok_a; fi; }
a_perms() { # file expected (stat -c %a)
  local p=""
  p="$(stat -c %a "$1" 2>/dev/null || echo 0)"
  if [[ "$p" == "$2" ]]; then ok_a; else fail_a "Perms $1 = $p (erwartet $2)"; fi
}
a_count() { # count pattern file
  local want=$1 pat=$2 f=${3:-$LOG} got
  if [[ ! -f "$f" ]]; then fail_a "Datei fehlt: $f"; return 0; fi
  got="$(grep -cE -- "$pat" "$f" 2>/dev/null || true)"
  if [[ "$got" == "$want" ]]; then ok_a; else fail_a "Zähler '$pat' in $f = $got (erwartet $want)"; fi
}
a_exit0() {
  if [[ "$RC" == "0" ]]; then ok_a; else fail_a "Exit=$RC (erwartet 0) — Log-Auszug:"; tail -n 30 "$LOG" | sed 's/^/      /'; fi
}
a_fail() {
  if [[ "$RC" != "0" ]]; then ok_a; else fail_a "erwartete Fehler-Exit, aber Exit=0"; fi
}
section() { echo "▶ $*"; }

# =============================================================================
# C01: Frisch-Installation (Einzeiler ohne Argumente, non-interactive)
# =============================================================================
section "C01: Frisch-Installation (Basic, unkonfiguriert)"
CASE="C01-frisch"; reset_case
run_outer
a_exit0
A="$STATE/pct-create-args.txt"
a "--hostname deckview" "$A"
a "nesting=1,keyctl=1" "$A"
a "--onboot 1" "$A"
a "--unprivileged 1" "$A"
a "--memory 2048" "$A"
a "--cores 2" "$A"
a "--swap 1024" "$A"
a "local-lvm:8" "$A"
a "ip=dhcp" "$A"
a "150 local:vztmpl/debian-13-standard" "$A"
a "_${HARCH}.tar.zst" "$A"
a_no "_arm64" "$A"
a "push" "$STATE/pct-calls.txt"
a "exec-inner" "$STATE/pct-calls.txt"
a "docker ps" "$STATE/pct-calls.txt"
a_file "$SB/root/deckview-inner.sh"
a_no_file "$SB/root/deckview-install.conf"
a_file "$SB/opt/deckview/docker-compose.yml"
a_file "$SB/opt/deckview/.env"
a_perms "$SB/opt/deckview/.env" 600
a "APP_URL=http://10.0.0.42:3000" "$SB/opt/deckview/.env"
a "DECKVIEW_IMAGE_TAG=1" "$SB/opt/deckview/.env"
a "HOST_PORT=3000" "$SB/opt/deckview/.env"
a "TZ=Europe/Berlin" "$SB/opt/deckview/.env"
a "OIDC_ISSUER=" "$SB/opt/deckview/.env"
ENVF="$SB/opt/deckview/.env"
a "ghcr.io/diegoheer/deckview:\${DECKVIEW_IMAGE_TAG}" "$SB/opt/deckview/docker-compose.yml"
a "container_name: deckview" "$SB/opt/deckview/docker-compose.yml"
a '"3000:3000"' "$SB/opt/deckview/docker-compose.yml"
a "env_file:" "$SB/opt/deckview/docker-compose.yml"
a "deckview-data:/data" "$SB/opt/deckview/docker-compose.yml"
a "restart: unless-stopped" "$SB/opt/deckview/docker-compose.yml"
a_no "caddy:" "$SB/opt/deckview/docker-compose.yml"
a_no_file "$SB/opt/deckview/Caddyfile"
a "Type=oneshot" "$SB/etc/systemd/system/deckview.service"
a "RemainAfterExit=yes" "$SB/etc/systemd/system/deckview.service"
a "--pull=missing" "$SB/etc/systemd/system/deckview.service"
a "WantedBy=multi-user.target" "$SB/etc/systemd/system/deckview.service"
a "/usr/bin/docker compose" "$SB/etc/systemd/system/deckview.service"
a "compose pull" "$STATE/docker-compose-calls.txt"
a "compose up -d" "$STATE/docker-compose-calls.txt"
a "enable deckview.service" "$STATE/systemctl-calls.txt"
a "daemon-reload" "$STATE/systemctl-calls.txt"
a "docker-compose-plugin" "$STATE/apt-calls.txt"
a "-sL" "$STATE/curl-calls.txt"
a "Nächste freie CT-ID: 150"
a "curl + openssl vorhanden"
a "DNS-Auflösung stabil"
a "noch unvollständig konfiguriert"
a "Verifikation bestanden"
a "Installation abgeschlossen"
a "http://10.0.0.42:3000"
a "NOCH NICHT KONFIGURIERT"
a "http://10.0.0.42:3000/api/auth/callback/oidc"
a "Ressourcen:  2 vCPU, 2048 MB RAM, 8 GB Disk (local-lvm)"
a "Root-PW:"
a "Update:" "$LOG"
a "Deinstall:" "$LOG"

# =============================================================================
# C02: Domain + Caddy + vollständige OIDC/SMTP-Konfiguration
# =============================================================================
section "C02: Domain-Modus (Caddy) + OIDC + SMTP"
CASE="C02-domain"; reset_case
ARGS=(--domain deck.example.com --oidc-issuer https://auth.example.com --oidc-client-id deckview \
  --oidc-client-secret 's3cr3t-value' --oidc-provider-name PocketID \
  --oidc-logout-url https://auth.example.com/logout --oidc-require-verified-email \
  --version 1.1.0 --smtp-host smtp.example.com --smtp-port 587 --smtp-user deckview@example.com \
  --smtp-password smtp-pass --smtp-from 'DeckView <deck@example.com>')
run_outer
a_exit0
a "APP_URL=https://deck.example.com" "$ENVF"
a "DECKVIEW_DOMAIN=deck.example.com" "$ENVF"
a "DECKVIEW_IMAGE_TAG=1.1.0" "$ENVF"
a "OIDC_ISSUER=https://auth.example.com" "$ENVF"
a "OIDC_CLIENT_ID=deckview" "$ENVF"
a "OIDC_CLIENT_SECRET=s3cr3t-value" "$ENVF"
a "OIDC_PROVIDER_NAME=PocketID" "$ENVF"
a "OIDC_LOGOUT_URL=https://auth.example.com/logout" "$ENVF"
a "OIDC_REQUIRE_VERIFIED_EMAIL=true" "$ENVF"
a "SMTP_HOST=smtp.example.com" "$ENVF"
a "SMTP_PORT=587" "$ENVF"
a "SMTP_FROM='DeckView <deck@example.com>'" "$ENVF"
a "caddy:" "$SB/opt/deckview/docker-compose.yml"
a "container_name: deckview-caddy" "$SB/opt/deckview/docker-compose.yml"
a 'image: caddy:2.11.9-alpine' "$SB/opt/deckview/docker-compose.yml"
a '"80:80"' "$SB/opt/deckview/docker-compose.yml"
a '"443:443"' "$SB/opt/deckview/docker-compose.yml"
a '"443:443/udp"' "$SB/opt/deckview/docker-compose.yml"
a '"127.0.0.1:3000:3000"' "$SB/opt/deckview/docker-compose.yml"
a "DECKVIEW_DOMAIN:" "$SB/opt/deckview/docker-compose.yml"
a_file "$SB/opt/deckview/Caddyfile"
a '{$DECKVIEW_DOMAIN}' "$SB/opt/deckview/Caddyfile"
a 'reverse_proxy deckview:3000' "$SB/opt/deckview/Caddyfile"
a "HTTPS-Health über https://deck.example.com/api/health (HTTP 200)"
a "Verifikation bestanden"
a "https://deck.example.com   (Caddy HTTPS"
a "Nächste Schritte"
a "Redirect-URI: https://deck.example.com/api/auth/callback/oidc"
a_no "NOCH NICHT KONFIGURIERT"
a_no "s3cr3t-value" "$LOG"
a "exec-inner" "$STATE/pct-calls.txt"
a_perms "$ENVF" 600

# =============================================================================
# C03: --app-url ohne Domain (eigener Reverse Proxy)
# =============================================================================
section "C03: Basic + eigene APP_URL"
CASE="C03-appurl"; reset_case
ARGS=(--app-url https://deck.example.com --oidc-issuer https://id.example.com --oidc-client-id dv --oidc-client-secret sec)
run_outer
a_exit0
a "APP_URL=https://deck.example.com" "$ENVF"
a "DECKVIEW_DOMAIN=" "$ENVF"
a '"3000:3000"' "$SB/opt/deckview/docker-compose.yml"
a_no "caddy:" "$SB/opt/deckview/docker-compose.yml"
a "Nächste Schritte"
a "Redirect-URI: https://deck.example.com/api/auth/callback/oidc"

# =============================================================================
# C04: Domain ohne OIDC → APP_URL abgeleitet, Warnung, Exit 0
# =============================================================================
section "C04: Domain ohne OIDC (deferred)"
CASE="C04-domain-nooidc"; reset_case
ARGS=(--domain deck.example.com)
run_outer
a_exit0
a "APP_URL=https://deck.example.com" "$ENVF"
a "NOCH NICHT KONFIGURIERT"
a "OIDC_ISSUER"
a "OIDC-Redirect-URI beim Provider: https://deck.example.com/api/auth/callback/oidc"
a "noch unvollständig konfiguriert"
a_file "$SB/opt/deckview/Caddyfile"

# =============================================================================
# C05: CT-ID belegt (anderer CT) → Fehler, kein create
# =============================================================================
section "C05: CT-ID belegt"
CASE="C05-belegt"; reset_case
set_list "150 running  other"
ARGS=(--id 150)
run_outer
a_fail
a "bereits belegt"
a_no_file "$STATE/pct-create-args.txt"

# =============================================================================
# C06: CT-ID belegt durch VM → Fehler
# =============================================================================
section "C06: CT-ID durch VM belegt"
CASE="C06-vm-belegt"; reset_case
printf '150\n' > "$STATE/vm-ids"
ARGS=(--id 150)
run_outer
a_fail
a "durch eine VM belegt"

# =============================================================================
# C07: Existierender CT mit Hostname → automatisch Update-Modus
# =============================================================================
section "C07: Re-Run → Update-Modus (Hostname-Treffer)"
CASE="C07-rerun"; reset_case
set_list "105 running  deckview"
run_outer
a_exit0
a_no "create" "$STATE/pct-calls.txt"
a "Update-Modus"
a "compose pull" "$STATE/docker-compose-calls.txt"
a "compose up -d" "$STATE/docker-compose-calls.txt"
a "Verifikation bestanden"
a "Update abgeschlossen"
a_file "$SB/opt/deckview/.env"

# =============================================================================
# C08: Explizite existierende ID mit passendem Hostname → Update
# =============================================================================
section "C08: Explizite ID → Update"
CASE="C08-id-update"; reset_case
set_list "150 running  deckview"
ARGS=(--id 150)
run_outer
a_exit0
a_no "create" "$STATE/pct-calls.txt"
a "Update-Modus"
a "Update abgeschlossen"

# =============================================================================
# C09: --update auf gestopptem CT → startet ihn selbst
# =============================================================================
section "C09: --update auf gestopptem CT"
CASE="C09-update-stopped"; reset_case
set_list "105 stopped  deckview"
ARGS=(--update)
run_outer
a_exit0
a "ist gestoppt"
a "start 105" "$STATE/pct-calls.txt"
a "compose pull" "$STATE/docker-compose-calls.txt"
a "compose up -d" "$STATE/docker-compose-calls.txt"
a "Verifikation bestanden"

# =============================================================================
# C10: Secrets/Config überleben --update
# =============================================================================
section "C10: Persistenz über --update"
CASE="C10-persist"; reset_case
ARGS=(--domain deck.example.com --oidc-issuer https://auth.example.com --oidc-client-id deckview \
  --oidc-client-secret 'keep-this-secret' --version 1.1.0)
run_outer
a_exit0
ARGS=(--update)
run_outer
a_exit0
a "OIDC_CLIENT_SECRET=keep-this-secret" "$ENVF"
a "OIDC_ISSUER=https://auth.example.com" "$ENVF"
a "OIDC_CLIENT_ID=deckview" "$ENVF"
a "DECKVIEW_DOMAIN=deck.example.com" "$ENVF"
a "APP_URL=https://deck.example.com" "$ENVF"
a "DECKVIEW_IMAGE_TAG=1.1.0" "$ENVF"
a_count 1 "^OIDC_CLIENT_SECRET=" "$ENVF"
a_file "$SB/opt/deckview/Caddyfile"
a "compose pull" "$STATE/docker-compose-calls.txt"
a "Ressourcen:  2 vCPU, 2048 MB RAM, 8 GB Disk (local-lvm)"
a "Update abgeschlossen"
a_no "Root-PW:" "$LOG"

# =============================================================================
# C11: Update mit partiellem Override → nur ein Wert ändert sich
# =============================================================================
section "C11: Partieller Override"
CASE="C11-override"; reset_case
ARGS=(--oidc-issuer https://auth.example.com --oidc-client-id old-id --oidc-client-secret keep-secret)
run_outer
a_exit0
ARGS=(--update --oidc-client-id new-id)
run_outer
a_exit0
a "OIDC_CLIENT_ID=new-id" "$ENVF"
a "OIDC_ISSUER=https://auth.example.com" "$ENVF"
a "OIDC_CLIENT_SECRET=keep-secret" "$ENVF"
a "APP_URL=http://10.0.0.42:3000" "$ENVF"
a_count 1 "^OIDC_CLIENT_ID=" "$ENVF"
a_count 1 "^OIDC_CLIENT_SECRET=" "$ENVF"

# =============================================================================
# C12: Update ohne --version lässt gepinnten Tag stehen; --version ändert ihn
# =============================================================================
section "C12: Image-Tag pinnen"
CASE="C12-tag"; reset_case
ARGS=(--version 1.1.0)
run_outer
a_exit0
a "DECKVIEW_IMAGE_TAG=1.1.0" "$ENVF"
ARGS=(--update)
run_outer
a_exit0
a "DECKVIEW_IMAGE_TAG=1.1.0" "$ENVF"
ARGS=(--update --version 1.2.0)
run_outer
a_exit0
a "DECKVIEW_IMAGE_TAG=1.2.0" "$ENVF"
a "ghcr.io/diegoheer/deckview:\${DECKVIEW_IMAGE_TAG}" "$SB/opt/deckview/docker-compose.yml"

# =============================================================================
# C13: Moduswechsel basic → caddy per --domain, zurück per .env-Bearbeitung
# =============================================================================
section "C13: Moduswechsel"
CASE="C13-modus"; reset_case
run_outer
a_exit0
ARGS=(--update --domain deck.example.com)
run_outer
a_exit0
a "DECKVIEW_DOMAIN=deck.example.com" "$ENVF"
a "APP_URL=https://deck.example.com" "$ENVF"
a_file "$SB/opt/deckview/Caddyfile"
a "container_name: deckview-caddy" "$SB/opt/deckview/docker-compose.yml"
a "HTTPS-Health über https://deck.example.com/api/health (HTTP 200)"
# zurück auf basic: .env editieren (Domain leeren, APP_URL anpassen)
sed -i 's/^DECKVIEW_DOMAIN=.*/DECKVIEW_DOMAIN=/' "$ENVF"
sed -i 's|^APP_URL=.*|APP_URL=http://10.0.0.42:3000|' "$ENVF"
ARGS=(--update)
run_outer
a_exit0
a_no "caddy:" "$SB/opt/deckview/docker-compose.yml"
a_no_file "$SB/opt/deckview/Caddyfile"
a '"3000:3000"' "$SB/opt/deckview/docker-compose.yml"
a "APP_URL=http://10.0.0.42:3000" "$ENVF"

# =============================================================================
# C14: --status (läuft, konfiguriert)
# =============================================================================
section "C14: --status"
CASE="C14-status"; reset_case
set_list "105 running  deckview"
ARGS=(--oidc-issuer https://auth.example.com --oidc-client-id dv --oidc-client-secret sec)
run_outer
a_exit0
ARGS=(--status)
run_outer
a_exit0
a "CT 105: status: running"
a "Health /api/health antwortet (HTTP 200)"
a "Webseite / antwortet (HTTP 200)"
a "  deckview: Up 2 minutes"
a "OIDC: Issuer=https://auth.example.com Client-ID=dv Secret=gesetzt"
a "URL: http://10.0.0.42:3000"

# =============================================================================
# C15: --status auf gestopptem CT → Hinweis, Exit 0
# =============================================================================
section "C15: --status gestoppt"
CASE="C15-status-stopped"; reset_case
set_list "105 stopped  deckview"
ARGS=(--status)
run_outer
a_exit0
a "läuft nicht"
a "pct start 105"
a_no "Health /api/health antwortet"

# =============================================================================
# C16: --status ohne CT → Fehler mit Hinweis
# =============================================================================
section "C16: --status ohne CT"
CASE="C16-status-none"; reset_case
ARGS=(--status)
run_outer
a_fail
a "Kein CT mit Hostname 'deckview' gefunden"

# =============================================================================
# C17: --uninstall ohne --yes → verweigert
# =============================================================================
section "C17: --uninstall ohne --yes"
CASE="C17-uninstall-guard"; reset_case
set_list "105 running  deckview"
ARGS=(--uninstall)
run_outer
a_fail
a "Zur Bestätigung exakt ausführen"
a_no "destroy" "$STATE/pct-calls.txt"

# =============================================================================
# C18: --uninstall --yes → down, stop, destroy
# =============================================================================
section "C18: --uninstall --yes"
CASE="C18-uninstall"; reset_case
set_list "105 running  deckview"
ARGS=(--uninstall --yes)
run_outer
a_exit0
a "compose down" "$STATE/docker-compose-calls.txt"
a "stop 105" "$STATE/pct-calls.txt"
a "destroy 105" "$STATE/pct-calls.txt"
a "gelöscht"

# =============================================================================
# C19: --help
# =============================================================================
section "C19: --help"
CASE="C19-help"; reset_case
ARGS=(--help)
run_outer
a_exit0
a "Verwendung"
a "--oidc-client-secret"
a "--domain"
a_no "pct " "$STATE/pct-calls.txt"

# =============================================================================
# C20: Unbekanntes Argument
# =============================================================================
section "C20: Unbekanntes Argument"
CASE="C20-unknown"; reset_case
ARGS=(--gibtsnicht)
run_outer
a_fail
a "Unbekanntes Argument"

# =============================================================================
# C21: Validierungsfehler
# =============================================================================
section "C21: Validierung"
CASE="C21-valid-ctid"; reset_case
ARGS=(--id abc); run_outer
a_fail; a "CT-ID muss numerisch"
CASE="C21-valid-ctid-small"; reset_case
ARGS=(--id 99); run_outer
a_fail; a "zwischen 100 und 999999999"
CASE="C21-valid-cores"; reset_case
ARGS=(--cores 0); run_outer
a_fail; a "CPU-Kerne ungültig"
CASE="C21-valid-ram"; reset_case
ARGS=(--memory 100); run_outer
a_fail; a "RAM ungültig"
CASE="C21-valid-disk"; reset_case
ARGS=(--rootfs 2); run_outer
a_fail; a "Disk ungültig"
CASE="C21-valid-port"; reset_case
ARGS=(--port 99999); run_outer
a_fail; a "Port ungültig"
CASE="C21-valid-domain"; reset_case
ARGS=(--domain 'https://deck.example.com/x'); run_outer
a_fail; a "Domain ungültig"
CASE="C21-valid-url"; reset_case
ARGS=(--oidc-issuer 'auth.example.com'); run_outer
a_fail; a "OIDC_ISSUER ungültig"
CASE="C21-valid-appurl"; reset_case
ARGS=(--app-url 'deck.example.com'); run_outer
a_fail; a "APP_URL ungültig"
CASE="C21-valid-ipnogw"; reset_case
ARGS=(--ip 10.0.0.50/24); run_outer
a_fail; a "ist --gateway nötig"
CASE="C21-valid-ip"; reset_case
ARGS=(--ip 10.0.0.300/24 --gateway 10.0.0.1); run_outer
a_fail; a "Statische IP ungültig"
CASE="C21-valid-gw"; reset_case
ARGS=(--ip 10.0.0.50/24 --gateway nope); run_outer
a_fail; a "Gateway ungültig"
CASE="C21-valid-vlan"; reset_case
ARGS=(--vlan 5000); run_outer
a_fail; a "VLAN-Tag ungültig"
CASE="C21-valid-hostname"; reset_case
ARGS=(--hostname 'Bad_Host'); run_outer
a_fail; a "Ungültiger Hostname"
CASE="C21-valid-smtpport"; reset_case
ARGS=(--smtp-port 70000); run_outer
a_fail; a "SMTP_PORT ungültig"
CASE="C21-valid-tag"; reset_case
ARGS=(--version '1/../../x'); run_outer
a_fail; a "Image-Tag ungültig"
CASE="C21-valid-bool"; reset_case
ARGS=(--oidc-require-verified-email=maybe); run_outer
a_fail; a "OIDC_REQUIRE_VERIFIED_EMAIL ungültig"

# =============================================================================
# C22: Statische IP + VLAN → net0
# =============================================================================
section "C22: Statische IP + VLAN"
CASE="C22-static"; reset_case
ARGS=(--ip 10.0.0.50/24 --gateway 10.0.0.1 --vlan 20)
run_outer
a_exit0
a "ip=10.0.0.50/24,gw=10.0.0.1" "$STATE/pct-create-args.txt"
a "tag=20" "$STATE/pct-create-args.txt"
a "APP_URL=http://10.0.0.42:3000" "$ENVF"

# =============================================================================
# C23: Privilegierter CT + Warnung
# =============================================================================
section "C23: --privileged"
CASE="C23-privileged"; reset_case
ARGS=(--privileged)
run_outer
a_exit0
a "--unprivileged 0" "$STATE/pct-create-args.txt"
a "Privilegierter Container gewählt"

# =============================================================================
# C24: Storage-Auswahl
# =============================================================================
section "C24: Storage"
CASE="C24-storage-default"; reset_case
run_outer
a_exit0
a "local-lvm:8" "$STATE/pct-create-args.txt"
a "Storage automatisch gewählt: local-lvm (Thin-Pool"
CASE="C24-storage-explicit"; reset_case
ARGS=(--storage local); run_outer
a_exit0
a "local:8" "$STATE/pct-create-args.txt"
CASE="C24-storage-unknown"; reset_case
ARGS=(--storage nope); run_outer
a_fail
a "existiert nicht oder unterstützt kein rootdir"
CASE="C24-storage-thinfull"; reset_case
run_outer DECKVIEW_PVESM_THIN_FULL=1
a_exit0
a "local:8" "$STATE/pct-create-args.txt"
a "Kein Thin-Pool mit ≥ 8 GB frei"
CASE="C24-storage-allfull"; reset_case
run_outer DECKVIEW_PVESM_ALL_FULL=1
a_fail
a "Kein Storage mit rootdir und ≥ 8 GB frei"
CASE="C24-storage-nothin"; reset_case
run_outer DECKVIEW_PVESM_NO_THIN=1
a_exit0
a "local:8" "$STATE/pct-create-args.txt"
a "Kein Thin-Pool mit ≥ 8 GB frei"

# =============================================================================
# C25: Template-Auswahl (Arch-Filter, Fallback 12, Download, Override)
# =============================================================================
section "C25: Template"
CASE="C25-template-12"; reset_case
run_outer DECKVIEW_PVEAM_ONLY12=1
a_exit0
a "local:vztmpl/debian-12-standard" "$STATE/pct-create-args.txt"
a "Debian 13 nicht lokal – nutze Debian 12"
CASE="C25-template-download"; reset_case
run_outer DECKVIEW_PVEAM_EMPTY=1
a_exit0
a "download" "$STATE/pveam-calls.txt"
a "_${HARCH}.tar.zst" "$STATE/pveam-calls.txt"
a "local:vztmpl/debian-13-standard" "$STATE/pct-create-args.txt"
CASE="C25-template-override"; reset_case
ARGS=(--template local:vztmpl/debian-12-standard_12.12-1_amd64.tar.zst); run_outer
a_exit0
a "local:vztmpl/debian-12-standard_12.12-1_amd64.tar.zst" "$STATE/pct-create-args.txt"
if [[ -f "$STATE/pveam-calls.txt" ]]; then a_no "download" "$STATE/pveam-calls.txt"; else ok_a; fi

# =============================================================================
# C26: pct create schlägt fehl → halbfertiger CT weggeräumt
# =============================================================================
section "C26: Create-Fail-Cleanup"
CASE="C26-create-fail"; reset_case
run_outer DECKVIEW_FAIL_CREATE=1
a_fail
a "halbfertigen CT 150 aufräumen"
a "destroy 150" "$STATE/pct-calls.txt"
a_no "150 running" "$STATE/pct-list.txt"

# =============================================================================
# C27: Spawn-Fail — create Exit 0, CT startet aber nie
# =============================================================================
section "C27: Spawn-Fail-Erkennung"
CASE="C27-spawn"; reset_case
run_outer DECKVIEW_FAIL_SPAWN=1
a_fail
a "Spawn-Fail"
a "Arch-Mismatch"
a_no "exec-inner" "$STATE/pct-calls.txt"

# =============================================================================
# C27b: Auto-ID überspringt belegte ID (pvesh nextid liefert belegte 150)
# =============================================================================
section "C27b: Auto-ID überspringt Belegung"
CASE="C27b-auto-id"; reset_case
set_list "150 running  other"
run_outer
a_exit0
a "Nächste freie CT-ID: 151"
a "151 local:vztmpl" "$STATE/pct-create-args.txt"

# =============================================================================
# C27c: Race — ID wird zwischen Prüfung und create von anderem CT belegt:
#       NIEMALS fremden CT löschen!
# =============================================================================
section "C27c: Race-Schutz (already exists)"
CASE="C27c-race"; reset_case
run_outer DECKVIEW_RACE_EXISTS=1
a_fail
a "already exists" || true
a "pct create fehlgeschlagen"
a_no "destroy" "$STATE/pct-calls.txt"
a_no "aufräumen" "$LOG"
a "150 running  other-app" "$STATE/pct-list.txt"

# =============================================================================
# C28: Docker-Neuinstallation (trixie-Repo + Pakete)
# =============================================================================
section "C28: Docker-Installation"
CASE="C28-docker-install"; reset_case
run_outer
a_exit0
a "trixie stable" "$SB/etc/apt/sources.list.d/docker.list"
a "docker-compose-plugin" "$STATE/apt-calls.txt"
a "Docker CE + Compose-Plugin installiert"
a "enable --now docker" "$STATE/systemctl-calls.txt"
a "docker-ce docker-ce-cli containerd.io" "$STATE/apt-calls.txt"
CASE="C28-docker-preinstalled"; reset_case
run_outer DECKVIEW_DOCKER_PREINSTALLED=1
a_exit0
a "Docker + Compose bereits installiert"
if [[ -f "$STATE/apt-calls.txt" ]]; then a_no "docker-ce" "$STATE/apt-calls.txt"; else ok_a; fi
a_no "trixie stable" "$SB/etc/apt/sources.list.d/docker.list"

# =============================================================================
# C29: Docker-Installation schlägt fehl → Inner-Fehler
# =============================================================================
section "C29: Docker-Install-Fehler"
CASE="C29-docker-fail"; reset_case
run_outer DECKVIEW_FAIL_DOCKER_INSTALL=1
a_fail
a "Inner-Setup fehlgeschlagen"
a "docker-ce"

# =============================================================================
# C30: Pull-Fehler toleriert
# =============================================================================
section "C30: Pull-Fail toleriert"
CASE="C30-pull-fail"; reset_case
run_outer DECKVIEW_FAIL_PULL=1
a_exit0
a "fahre mit lokalem Image fort"
a "compose up -d" "$STATE/docker-compose-calls.txt"

# =============================================================================
# C31: Health-Check schlägt fehl → Diagnose + Abbruch
# =============================================================================
section "C31: Health-Fail"
CASE="C31-health-fail"; reset_case
run_outer DECKVIEW_FAIL_HEALTH=1
a_fail
a "Inner-Setup fehlgeschlagen"
a "DeckView antwortet nicht"
a "Container-Status (lock-frei)"
a_no "Verifikation bestanden" 

# =============================================================================
# C32: Docker-Daemon nicht aktiv → Verifikation schlägt fehl
# =============================================================================
section "C32: Docker inaktiv"
CASE="C32-docker-inactive"; reset_case
run_outer DECKVIEW_FAIL_DOCKER_ACTIVE=1
a_fail
a "Docker-Daemon im CT 150 nicht aktiv"

# =============================================================================
# C33: CDN-Lag-Guard (Inner ohne Versions-Marker)
# =============================================================================
section "C33: CDN-Lag-Guard"
CASE="C33-cdn-lag"; reset_case
run_outer_download DECKVIEW_CURL_LAG=1
a_fail
a "Versions-Marker"
a_no "compose up -d" "$STATE/docker-compose-calls.txt"

# =============================================================================
# C34: Download-Pfad über curl-Mock (ohne Asset-Dir)
# =============================================================================
section "C34: Download-Pfad"
CASE="C34-download"; reset_case
run_outer_download
a_exit0
a "Verifikation bestanden"
a_file "$SB/opt/deckview/docker-compose.yml"

# =============================================================================
# C35: Fehlerkette (ERR-Trap)
# =============================================================================
section "C35: Fehlerkette"
CASE="C35-error-chain"; reset_case
run_outer DECKVIEW_FAIL_PUSH=1
a_fail
a "Fehlerkette"
a "Phase:"
a "CTID: 150"
a "--debug"
a "bash -x-Log"

# =============================================================================
# C36: DNS-Fallback (3er-Fenster)
# =============================================================================
section "C36: DNS-Fallback"
CASE="C36-dns"; reset_case
run_outer DECKVIEW_DNS_FAIL_FIRST_N=12
a_exit0
a "nameserver 1.1.1.1" "$SB/etc/resolv.conf"
a "DNS-Fallback wirksam"

# =============================================================================
# C37: apt-Sandbox-Fallback (_apt kann DNS nicht)
# =============================================================================
section "C37: apt-Sandbox-Fallback"
CASE="C37-apt-sandbox"; reset_case
run_outer DECKVIEW_FAIL_RUNUSER=1
a_exit0
a 'APT::Sandbox::User "root"' "$SB/etc/apt/apt.conf.d/99deckview-sandbox"
a "APT::Sandbox::User=root"

# =============================================================================
# C38: apt-get update retries
# =============================================================================
section "C38: apt-Retries"
CASE="C38-apt-retry"; reset_case
run_outer DECKVIEW_FAIL_APT_UPDATE_N=2
a_exit0
a "Versuch 1/5"
a "apt-get update erfolgreich"

# =============================================================================
# C39: HTTPS-Domain noch nicht erreichbar → Warnung, Exit 0
# =============================================================================
section "C39: HTTPS nicht erreichbar"
CASE="C39-https-warn"; reset_case
ARGS=(--domain deck.example.com --oidc-issuer https://auth.example.com --oidc-client-id dv --oidc-client-secret sec)
run_outer DECKVIEW_FAIL_HTTPS=1
a_exit0
a "noch nicht erreichbar"
a "DNS A/AAAA auf 10.0.0.42"
a "Verifikation bestanden"

# =============================================================================
# C40: Sonderzeichen im Secret → Quoting + Persistenz
# =============================================================================
section "C40: Secret mit Sonderzeichen"
CASE="C40-special"; reset_case
ARGS=(--oidc-issuer https://auth.example.com --oidc-client-id dv --oidc-client-secret 'ab$cd#e f')
run_outer
a_exit0
a "OIDC_CLIENT_SECRET='ab\$cd#e f'" "$ENVF"
ARGS=(--update)
run_outer
a_exit0
a "OIDC_CLIENT_SECRET='ab\$cd#e f'" "$ENVF"
a_count 1 "^OIDC_CLIENT_SECRET=" "$ENVF"

# =============================================================================
# C41: Env-Variablen + --non-interactive
# =============================================================================
section "C41: Env-Overrides"
CASE="C41-env"; reset_case
run_outer CTID=200 CPU=1 RAM=1024 DISK=4 PORT=9000 DOMAIN=deck.example.com
a_exit0
a "200 local:vztmpl" "$STATE/pct-create-args.txt"
a "--cores 1" "$STATE/pct-create-args.txt"
a "--memory 1024" "$STATE/pct-create-args.txt"
a "local-lvm:4" "$STATE/pct-create-args.txt"
a "HOST_PORT=9000" "$ENVF"
a "APP_URL=https://deck.example.com" "$ENVF"

# =============================================================================
# C42: Root-Passwort (Flag → Summary einmalig; Update zeigt es nicht)
# =============================================================================
section "C42: Root-Passwort"
CASE="C42-password"; reset_case
ARGS=(--password 'MyRootPw123')
run_outer
a_exit0
a "Root-PW:     MyRootPw123"
ARGS=(--update --password 'MyRootPw123')
run_outer
a_exit0
a_no "Root-PW:"

# =============================================================================
# C43: -- Trenner (bash -c "<script>" -- --status)
# =============================================================================
section "C43: -- Trenner"
CASE="C43-dashdash"; reset_case
set_list "105 running  deckview"
touch "$STATE/healthy"
ARGS=(--status)
run_outer
a_exit0
ARGS=(-- --status)
run_outer
a_exit0
a "Health /api/health antwortet (HTTP 200)"

# =============================================================================
# C44: $0-Fallback (bash -c "<script>" --status)
# =============================================================================
section "C44: bash -c $0-Fallback"
CASE="C44-bashc"; reset_case
set_list "105 running  deckview"
touch "$STATE/healthy"
ARGS=()
# status braucht bestehende .env nicht zwingend (LEER-Ausgabe ok)
run_outer_bashc --status
a_exit0
a "DeckView — Status"
a "Health /api/health antwortet (HTTP 200)"

# =============================================================================
# C45: --debug schreibt bash -x-Log
# =============================================================================
section "C45: --debug"
CASE="C45-debug"; reset_case
set_list "105 running  deckview"
ARGS=(--status --debug)
run_outer LOG_FILE="$MKROOT/debug.log"
a_exit0
a_file "$MKROOT/debug.log"
a "+ " "$MKROOT/debug.log"
a "require_host_prereqs" "$MKROOT/debug.log"

# =============================================================================
# C46: ID-Fallback ohne pvesh (nächste freie aus pct list)
# =============================================================================
section "C46: ID-Fallback"
CASE="C46-id-fallback"; reset_case
set_list "101 running  foo" "104 running  bar"
run_outer DECKVIEW_PVEH_FAIL=1
a_exit0
a "Nächste freie CT-ID: 200"
a "200 local:" "$STATE/pct-create-args.txt"

# =============================================================================
# C47: Quelltext-Regeln (Lock-frei, Fehlerkette, Marker, Pflicht-Flags)
# =============================================================================
section "C47: Quelltext-Regeln"
CASE="C47-source"; reset_case
a_no "compose ps" "$OUTER"
a "docker ps --filter label=com.docker.compose.project=deckview" "$OUTER"
a "set -Eeuo pipefail" "$OUTER"
a "set -euo pipefail" "$INNER_SRC"
a "DECKVIEW-INNER-VERSION" "$INNER_SRC"
a "Type=oneshot" "$INNER_SRC"
a "RemainAfterExit=yes" "$INNER_SRC"
a "--purge" "$OUTER"
a "openssl rand -hex" "$OUTER"
a "api/health" "$INNER_SRC"
a "caddy:2.11.9-alpine" "$INNER_SRC"
a "ghcr.io/diegoheer/deckview:" "$INNER_SRC"
a "deckview-data:/data" "$INNER_SRC"
a "nesting=1,keyctl=1" "$OUTER"
a "onboot 1" "$OUTER"
a "api/auth/callback/oidc" "$OUTER"
a "ghcr.io/dexidp/dex:v2.46.1" "$INNER_SRC"
a "--local-login" "$OUTER"
a "DEX_PASSWORD_HASH" "$INNER_SRC"

# =============================================================================
# C48: Lokaler Login mit Dex (Passwort vorgegeben)
# =============================================================================
section "C48: Dex lokaler Login (Passwort gesetzt)"
CASE="C48-dex"; reset_case
ARGS=(--local-login --dex-email admin@example.com --dex-password 'LoginPw123x')
run_outer
a_exit0
a "DEX_ENABLED=1" "$ENVF"
a "DEX_EMAIL=admin@example.com" "$ENVF"
a "DEX_PORT=3001" "$ENVF"
a "DEX_PASSWORD_HASH='\$2a\$10\$MOCKLoginPw123x" "$ENVF"
a_no '\$2y\$' "$ENVF"
a "DEX_CLIENT_ID=deckview" "$ENVF"
a "OIDC_ISSUER=http://10.0.0.42:3001/dex" "$ENVF"
a "OIDC_CLIENT_ID=deckview" "$ENVF"
a "OIDC_PROVIDER_NAME=Dex" "$ENVF"
CS1="$(grep '^DEX_CLIENT_SECRET=' "$ENVF" | cut -d= -f2-)"
OIDC_CS1="$(grep '^OIDC_CLIENT_SECRET=' "$ENVF" | cut -d= -f2-)"
if [[ -n "$CS1" && "$CS1" == "$OIDC_CS1" ]]; then ok_a; else fail_a "DEX_CLIENT_SECRET und OIDC_CLIENT_SECRET unterschiedlich/leer"; fi
a "image: ghcr.io/dexidp/dex:v2.46.1" "$SB/opt/deckview/docker-compose.yml"
a "container_name: deckview-dex" "$SB/opt/deckview/docker-compose.yml"
a '"3001:5556"' "$SB/opt/deckview/docker-compose.yml"
a "./dex/config.yaml:/etc/dex/config.docker.yaml:ro" "$SB/opt/deckview/docker-compose.yml"
DEXCFG="$SB/opt/deckview/dex/config.yaml"
a_file "$DEXCFG"
a "issuer: http://10.0.0.42:3001/dex" "$DEXCFG"
a "redirectURIs:" "$DEXCFG"
a "http://10.0.0.42:3000/api/auth/callback/oidc" "$DEXCFG"
a 'email: "admin@example.com"' "$DEXCFG"
a "hash: \"\$2a\$10\$MOCKLoginPw123x" "$DEXCFG"
a 'username: "admin"' "$DEXCFG"
a "enablePasswordDB: true" "$DEXCFG"
a "idEnv: DEX_CLIENT_ID" "$DEXCFG"
a "secretEnv: DEX_CLIENT_SECRET" "$DEXCFG"
a "type: memory" "$DEXCFG"
a "passwordConnector: local" "$DEXCFG"
a 'codeChallengeMethodsSupported: ["S256"]' "$DEXCFG"
a "Dex-Discovery antwortet (HTTP 200)"
a "Dex-OIDC-Provider erreichbar: http://10.0.0.42:3001/dex (HTTP 200)."
a "Lokaler Login: Dex (http://10.0.0.42:3001/dex)"
a "E-Mail=admin@example.com"
a "Benutzer=admin"
a_no "NOCH NICHT KONFIGURIERT"
a_no "LoginPw123x" "$LOG"
a "Verifikation bestanden"
a_perms "$ENVF" 600

# =============================================================================
# C49: Dex ohne Passwortangabe → generiertes Passwort in Summary + Hash in .env
# =============================================================================
section "C49: Dex Passwort generiert"
CASE="C49-dex-gen"; reset_case
ARGS=(--local-login)
run_outer
a_exit0
a "DEX_ENABLED=1" "$ENVF"
a "DEX_EMAIL=admin@deckview.local" "$ENVF"
a "Passwort="
a "(einmalig!)"
GENPW="$(grep -oE 'Passwort=[0-9a-f]+' "$LOG" | head -1 | cut -d= -f2)"
if [[ -n "$GENPW" && ${#GENPW} -ge 12 ]]; then ok_a; else fail_a "Generiertes Dex-Passwort nicht in Summary gefunden"; fi
a "DEX_PASSWORD_HASH='\$2a\$10\$MOCK${GENPW}" "$ENVF"
a_no "Passwort gesetzt" "$LOG"

# =============================================================================
# C50: Update erhält Dex-Hash/Secret/E-Mail, zeigt kein Passwort
# =============================================================================
section "C50: Dex Persistenz über --update"
CASE="C50-dex-persist"; reset_case
ARGS=(--local-login --dex-password 'FirstPass123x')
run_outer
a_exit0
HASH1="$(grep '^DEX_PASSWORD_HASH=' "$ENVF")"
SEC1="$(grep '^DEX_CLIENT_SECRET=' "$ENVF")"
ARGS=(--update)
run_outer
a_exit0
a "DEX_ENABLED=1" "$ENVF"
a "DEX_PASSWORD_HASH='\$2a\$10\$MOCKFirstPass123x" "$ENVF"
if [[ "$HASH1" == "$(grep '^DEX_PASSWORD_HASH=' "$ENVF")" ]]; then ok_a; else fail_a "Dex-Hash wurde bei --update verändert"; fi
if [[ "$SEC1" == "$(grep '^DEX_CLIENT_SECRET=' "$ENVF")" ]]; then ok_a; else fail_a "Dex-Client-Secret wurde bei --update rotiert"; fi
a_no "einmalig!" "$LOG"
a "container_name: deckview-dex" "$SB/opt/deckview/docker-compose.yml"
a "Passwort=(gesetzt/unverändert)"

# =============================================================================
# C51: --dex-password ändert nur den Hash
# =============================================================================
section "C51: Dex Passwort ändern"
CASE="C51-dex-pw"; reset_case
ARGS=(--local-login --dex-email admin@example.com --dex-password 'OldPass123x')
run_outer
a_exit0
ARGS=(--update --dex-password 'NewPass456x')
run_outer
a_exit0
a "DEX_PASSWORD_HASH='\$2a\$10\$MOCKNewPass456x" "$ENVF"
a "DEX_EMAIL=admin@example.com" "$ENVF"
a "hash: \"\$2a\$10\$MOCKNewPass456x" "$DEXCFG"
a_no "NewPass456x" "$LOG"
a_no "OldPass123x" "$ENVF"

# =============================================================================
# C52: --dex-email ändert nur die E-Mail (Hash bleibt)
# =============================================================================
section "C52: Dex E-Mail ändern"
CASE="C52-dex-email"; reset_case
ARGS=(--local-login --dex-password 'KeepPass123x')
run_outer
a_exit0
ARGS=(--update --dex-email neu@example.com)
run_outer
a_exit0
a "DEX_EMAIL=neu@example.com" "$ENVF"
a 'email: "neu@example.com"' "$DEXCFG"
a "DEX_PASSWORD_HASH='\$2a\$10\$MOCKKeepPass123x" "$ENVF"

# =============================================================================
# C53: --no-local-login entfernt Dex wieder
# =============================================================================
section "C53: Dex deaktivieren"
CASE="C53-dex-off"; reset_case
ARGS=(--local-login --dex-password 'SomePass123x')
run_outer
a_exit0
ARGS=(--update --no-local-login)
run_outer
a_exit0
a "DEX_ENABLED=" "$ENVF"
a_no "container_name: deckview-dex" "$SB/opt/deckview/docker-compose.yml"
a_no_file "$SB/opt/deckview/dex/config.yaml"
a_no "Lokaler Login: Dex" "$LOG"

# =============================================================================
# C54: Dex-Discovery kaputt → Inner-Abbruch mit Dex-Diagnose
# =============================================================================
section "C54: Dex-Discovery-Fehler"
CASE="C54-dex-fail"; reset_case
ARGS=(--local-login --dex-password 'SomePass123x')
run_outer DECKVIEW_FAIL_DEX=1
a_fail
a "Dex antwortet nicht"
a "Inner-Setup fehlgeschlagen"
a_no "Verifikation bestanden"

# =============================================================================
# C55: Dex-Validierung
# =============================================================================
section "C55: Dex-Validierung"
CASE="C55-dex-email"; reset_case
ARGS=(--local-login --dex-email 'keine-mail'); run_outer
a_fail; a "Dex-E-Mail ungültig"
CASE="C55-dex-port"; reset_case
ARGS=(--local-login --dex-port 99999); run_outer
a_fail; a "Dex-Port ungültig"
CASE="C55-dex-pw"; reset_case
ARGS=(--local-login --dex-password 'short'); run_outer
a_fail; a "mindestens 8 Zeichen"
CASE="C55-dex-env"; reset_case
run_outer DEX_ENABLED=maybe
a_fail; a "DEX_ENABLED muss 0 oder 1 sein"

# =============================================================================
# C56: --status zeigt Dex-Info
# =============================================================================
section "C56: Status mit Dex"
CASE="C56-dex-status"; reset_case
ARGS=(--local-login --dex-password 'StatusPw123x')
run_outer
a_exit0
ARGS=(--status)
run_outer
a_exit0
a "Lokaler Login: Dex auf http://10.0.0.42:3001/dex (E-Mail=admin@deckview.local, Benutzer=admin)"
a "  deckview-dex: Up 2 minutes"
a "Health /api/health antwortet (HTTP 200)"

# =============================================================================
# C57: htpasswd-Noise (z. B. apt-Ausgabe) darf den Hash nicht verschmutzen
# =============================================================================
section "C57: Hash-Extraktion robust gegen Noise"
CASE="C57-dex-noise"; reset_case
ARGS=(--local-login --dex-password 'NoisePw123x')
run_outer DECKVIEW_HTPASSWD_NOISY=1
a_exit0
a "DEX_PASSWORD_HASH='\$2a\$10\$MOCKNoisePw123x" "$ENVF"
a_no "Preparing to unpack" "$ENVF"
a_no "Reading database" "$ENVF"
a 'hash: "$2a$10$MOCKNoisePw123x' "$SB/opt/deckview/dex/config.yaml"
a_no "Preparing to unpack" "$SB/opt/deckview/dex/config.yaml"
H="$(grep '^DEX_PASSWORD_HASH=' "$ENVF" | cut -d= -f2- | tr -d "'")"
if [[ "$H" =~ ^\$2a\$10\$[./A-Za-z0-9]{53}$ ]]; then ok_a; else fail_a "Hash nicht im bcrypt-Format (53 Zeichen): '${H}'"; fi

# =============================================================================
# Summary
# =============================================================================
echo ""
echo "════════════════════════════════════════════════"
echo "  Harness-Ergebnis: $PASS bestanden, $FAIL fehlgeschlagen"
echo "════════════════════════════════════════════════"
if [[ "$FAIL" -gt 0 ]]; then
  echo "Fehlgeschlagene Assertions:"
  printf '%b' "$FAILED_MSGS"
  exit 1
fi
echo "ALLE GRÜN ✔"
exit 0
