#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

BASE="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="/opt/tproxy-panel"
DATA_DIR="/var/lib/tproxy-panel"
DATA_FILE="${DATA_DIR}/data.json"
SERVICE_FILE="/etc/systemd/system/tproxy-panel.service"
FIREWALL_SERVICE_FILE="/etc/systemd/system/web-proxy-panel-firewall.service"
APP_FILE="${APP_DIR}/panel.py"
LOGO_SOURCE="${BASE}/panel-logo.png"
LOGO_FILE="${APP_DIR}/panel-logo.png"
AWG_GUIDE_SOURCE="${BASE}/assets/awg-routing-guide.mp4"
AWG_GUIDE_FILE="${APP_DIR}/awg-routing-guide.mp4"
PRESET_ASSETS=(preset-cars.webp preset-car-graphite.webp preset-car-silver.webp preset-car-white.webp preset-car-blue.webp preset-car-red.webp preset-car-black.webp preset-coffee.webp)
PORT=8090
DOMAIN="${WEB_PANEL_PROXY_DOMAIN:-$(sed -n 's/^Environment=TPROXY_HOSTNAME=//p' /etc/systemd/system/caddy.service.d/tproxy.conf 2>/dev/null | head -n1 || true)}"
ACME_EMAIL="${WEB_PANEL_PROXY_ACME_EMAIL:-$(sed -n 's/^Environment=ACME_EMAIL=//p' /etc/systemd/system/caddy.service.d/tproxy.conf 2>/dev/null | head -n1 || true)}"
MTPROTO_HOST="$(cat /etc/web-proxy-panel/mtproto-host 2>/dev/null || true)"
MTPROTO_HOST="${MTPROTO_HOST:-$DOMAIN}"
PANEL_PATH="/panel-$(openssl rand -hex 16)"
UPDATING="${WEB_PANEL_PROXY_UPDATE:-0}"
MANIFEST="/etc/web-proxy-panel/manifest"
PRIMARY_SECRET="/etc/web-proxy-panel/primary-secret"
USERS_FILE="/etc/web-proxy-panel/users.json"
SECRETS_FILE="/etc/web-proxy-panel/mtproxy-secrets"
MANAGER="/usr/local/sbin/web-proxy-panelctl"
QR_BIN="/usr/bin/qrencode"
XRAY_ROOT="/opt/web-panel-proxy/xray"
XRAY_BIN="${XRAY_ROOT}/xray"
XRAY_CONFIG_DIR="/etc/web-panel-proxy-xray"
XRAY_CONFIG="${XRAY_CONFIG_DIR}/config.json"
XRAY_PATH_FILE="/etc/web-proxy-panel/xray-path"
XRAY_VERSION="26.7.28"
XRAY_SHA256="8195d909f1109b8f3d99eefe401a3c451d7bf4af71f24d3815420f77e5dd2a40"
HYSTERIA_PORT=8443
OPENFLUX_ROOT="/opt/web-panel-proxy/openflux"
OPENFLUX_BIN="${OPENFLUX_ROOT}/openflux"
OPENFLUX_VERSION="0.13.0"
OPENFLUX_SHA256="709236d17f3104cba07b156e183ebfaa0e708902e35d0c1678e72eac1a64b350"
OPENFLUX_BUNDLED="${BASE}/assets/OpenFlux-linux-amd64"
# v2.3.6 was published with the bundled binary at the repository root while
# the installer expected assets/. Accept both layouts so an in-place update
# never falls back to a large external download solely because of packaging.
if [[ ! -s "$OPENFLUX_BUNDLED" && -s "${BASE}/OpenFlux-linux-amd64" ]]; then
    OPENFLUX_BUNDLED="${BASE}/OpenFlux-linux-amd64"
fi
AWG_GO_VERSION="v3.1.20260828"
AWG_GO_COMMIT="b5928efb6ca19f0153958460c3d141f04abc5c2e"
AWG_GO_BUNDLED="${BASE}/assets/amneziawg-go-linux-amd64"
AWG_GO_SHA256="9b8912d203ba7142c1957913047bb9efd6e02c173c1f3bf852c652b16aada60f"
AWG_TOOLS_VERSION="v3.1.20260812"
AWG_TOOLS_SHA256="919e9d0a367c7c72f9c16b7d0a9e4840b943628353b2210a33cb4b582785ba56"
AWG_BIN_BUNDLED="${BASE}/assets/awg-linux-amd64"
AWG_BIN_SHA256="23d29323258166183eeeb288c1f9f08b879f3707e54591b1bfb2402413f6d8d8"
AWG_QUICK_BUNDLED="${BASE}/assets/awg-quick-linux-amd64"
AWG_QUICK_SHA256="f4bb0f5d63665ade87f0cb9f2185c43515cff09868637eb311f98f65a318722c"
NAIVE_BUNDLED="${BASE}/assets/caddy-forwardproxy-naive-v2.11.7-naive2.tar.xz"
NAIVE_SHA256="c273dc07dd79c5919f97639cbdcb559d40ce90475dbd8aac80641b0a8c8065ff"
MIERU_BUNDLED="${BASE}/assets/mita-v3.39.0-linux-amd64.tar.gz"
MIERU_SHA256="ea35fdef84bef1378f32b74a2d5a883d508a49dd4e64dba9a3a8363beed5798c"

die(){ echo "ERROR: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "Run as root."
. /etc/os-release
case "${ID:-}" in
    ubuntu)
        dpkg --compare-versions "${VERSION_ID:-0}" ge "22.04" ||
            die "Ubuntu 22.04 or newer is required."
        ;;
    debian)
        dpkg --compare-versions "${VERSION_ID:-0}" ge "12" ||
            die "Debian 12 or newer is required."
        ;;
    *)
        die "Supported systems: Ubuntu 22.04+ or Debian 12+."
        ;;
esac
echo "Platform: ${PRETTY_NAME:-${ID} ${VERSION_ID}}"
command -v python3 >/dev/null || die "python3 required."
command -v openssl >/dev/null || die "openssl required."
[[ "$(uname -m)" == "x86_64" ]] || die "x86_64 is required."

# Older releases did not always retain the Caddy systemd drop-in. Recover the
# hostname from other authoritative project files before asking the operator.
DOMAIN="${DOMAIN#http://}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"; DOMAIN="${DOMAIN,,}"
if ! [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && "$DOMAIN" == *.* ]]; then
    DOMAIN="$(sed -n 's/^Environment=WEBPROXY_DOMAIN=//p' "$SERVICE_FILE" 2>/dev/null | head -n1 || true)"
fi
if ! [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && "$DOMAIN" == *.* ]] && [[ -s /etc/tproxy-server/config.json ]]; then
    DOMAIN="$(python3 - /etc/tproxy-server/config.json <<'PY' 2>/dev/null || true
import json,sys
try:
    value=json.load(open(sys.argv[1],encoding="utf-8")).get("public_hostname","")
    print(value if isinstance(value,str) else "")
except Exception:
    pass
PY
)"
fi
if ! [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && "$DOMAIN" == *.* ]] && [[ -s /etc/caddy/Caddyfile ]]; then
    DOMAIN="$(sed -n 's/^[[:space:]]*\([a-z0-9][a-z0-9.-]*\)[[:space:]]*{[[:space:]]*$/\1/p' /etc/caddy/Caddyfile |
        grep -vE '^(http|https|localhost)$' | head -n1 || true)"
fi
if ! [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && "$DOMAIN" == *.* ]]; then
    [[ -t 0 ]] || die "The domain could not be recovered. Re-run with WEB_PANEL_PROXY_DOMAIN=proxy.example.com."
    echo "Домен старой установки не найден автоматически."
    while true; do
        read -r -p "Введите действующий домен WEB PANEL PROXY: " DOMAIN
        DOMAIN="${DOMAIN#http://}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"; DOMAIN="${DOMAIN,,}"
        [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && "$DOMAIN" == *.* ]] && break
        echo "Некорректный домен. Пример: proxy.example.com"
    done
fi
MTPROTO_HOST="${MTPROTO_HOST:-$DOMAIN}"
[[ -s "$PRIMARY_SECRET" ]] || die "Primary install-time secret not found."
[[ -s "$LOGO_SOURCE" ]] || die "Panel logo file is missing: panel-logo.png"
[[ -s "$AWG_GUIDE_SOURCE" ]] || die "AWG video guide is missing: assets/awg-routing-guide.mp4"
for module in wpp_subscriptions.py wpp_external_subscriptions.py wpp_subscription_dashboard.py wpp_panel_extras.py wpp_ui.py wpp_metrics.py wpp_update.py wpp_nodes.py wpp_openflux.py wpp_awg.py wpp_awg_bridge.py wpp_ip_mode.py wpp_domain_web.py wpp_extra_protocols.py wpp_firewall.py wpp_components.py wpp_cdn.py wpp_cdn_doctor.py wpp_connections.py wpp_backup.py wpp_routing.py wpp_presets.py wpp_cascade.py wpp_cascade_ui.py wpp_ssh_cascade.py wpp_ssh_cascade_ui.py wpp_ssh_relay_agent.py wpp_cascade_ops.py wpp_cascade_ops_ui.py wpp_access.py wpp_update_data.py; do
    [[ -s "$BASE/$module" ]] || die "Missing panel module: $module; extract the complete archive."
done
FLAG_ARCHIVE="$BASE/wpp-panel/flags.tar.gz"
for asset in editor.css editor.html production.js methods.css methods.html methods.js; do
    [[ -s "$BASE/frontend/cascade/$asset" ]] || die "Missing cascade UI asset: $asset."
done
[[ -s "$FLAG_ARCHIVE" ]] ||
    die "Panel flag bundle is missing; extract the complete archive."

# An update keeps the existing private panel address.  A new address would
# make an otherwise successful update look like a broken panel to its owner.
if [[ "$UPDATING" == "1" ]]; then
    [[ -s "$DATA_FILE" ]] || die "Existing panel data was not found. Run the full installer instead."
    EXISTING_PATH="$(sed -n 's/^Environment=WEBPROXY_PANEL_PATH=//p' "$SERVICE_FILE" 2>/dev/null | head -n1 || true)"
    [[ "$EXISTING_PATH" =~ ^/panel-[a-z0-9-]{3,64}$ ]] || die "Existing panel address was not found. Run the full installer instead."
    PANEL_PATH="$EXISTING_PATH"
fi

echo "      Preparing AmneziaWG 2.0 / 3.1..."
AWG_INSTALLED_NOW=0
if ! command -v ip >/dev/null 2>&1; then
    apt-get -o DPkg::Lock::Timeout=600 update
    apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends iproute2
fi
if [[ ! -x /usr/local/bin/amneziawg-go ]] || ! /usr/local/bin/amneziawg-go --version 2>&1 | grep -Fq "$AWG_GO_VERSION"; then
    if [[ -s "$AWG_GO_BUNDLED" ]] && echo "${AWG_GO_SHA256}  ${AWG_GO_BUNDLED}" | sha256sum -c - >/dev/null; then
        install -o root -g root -m 0755 "$AWG_GO_BUNDLED" /usr/local/bin/amneziawg-go
    else
        if ! command -v git >/dev/null 2>&1 || ! command -v make >/dev/null 2>&1 || ! command -v gcc >/dev/null 2>&1; then
            apt-get -o DPkg::Lock::Timeout=600 update
            apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends git build-essential
        fi
        GO_BIN="$(find /opt -maxdepth 3 -type f -path '/opt/go*/bin/go' -print -quit 2>/dev/null || true)"
        [[ -x "$GO_BIN" ]] || GO_BIN="$(command -v go || true)"
        [[ -x "$GO_BIN" ]] || die "Bundled AmneziaWG binary is missing or damaged and the Go compiler is unavailable."
        AWG_GO_SOURCE="$(mktemp -d "${TMPDIR:-/var/tmp}/wpp-awg-go.XXXXXX")"
        git -C "$AWG_GO_SOURCE" init -q
        git -C "$AWG_GO_SOURCE" remote add origin https://github.com/amnezia-vpn/amneziawg-go.git
        git -C "$AWG_GO_SOURCE" fetch -q --depth 1 origin tag "$AWG_GO_VERSION"
        git -C "$AWG_GO_SOURCE" checkout -q --detach FETCH_HEAD
        [[ "$(git -C "$AWG_GO_SOURCE" rev-parse HEAD)" == "$AWG_GO_COMMIT" ]] || die "AmneziaWG Go source verification failed."
        (cd "$AWG_GO_SOURCE" && PATH="$(dirname "$GO_BIN"):$PATH" make amneziawg-go)
        install -o root -g root -m 0755 "$AWG_GO_SOURCE/amneziawg-go" /usr/local/bin/amneziawg-go
        rm -rf "$AWG_GO_SOURCE"
    fi
    AWG_INSTALLED_NOW=1
fi
if [[ ! -x /usr/local/bin/awg ]] || ! /usr/local/bin/awg --version 2>&1 | grep -Fq "${AWG_TOOLS_VERSION#v}"; then
    if [[ -s "$AWG_BIN_BUNDLED" && -s "$AWG_QUICK_BUNDLED" ]] && \
       echo "${AWG_BIN_SHA256}  ${AWG_BIN_BUNDLED}" | sha256sum -c - >/dev/null && \
       echo "${AWG_QUICK_SHA256}  ${AWG_QUICK_BUNDLED}" | sha256sum -c - >/dev/null; then
        install -o root -g root -m 0755 "$AWG_BIN_BUNDLED" /usr/local/bin/awg
        install -o root -g root -m 0755 "$AWG_QUICK_BUNDLED" /usr/local/bin/awg-quick
    else
        if ! command -v unzip >/dev/null 2>&1; then
            apt-get -o DPkg::Lock::Timeout=600 update
            apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends unzip
        fi
        AWG_TOOLS_ARCHIVE="$(mktemp "${TMPDIR:-/var/tmp}/wpp-awg-tools.XXXXXX.zip")"
        AWG_TOOLS_DIR="$(mktemp -d "${TMPDIR:-/var/tmp}/wpp-awg-tools.XXXXXX")"
        curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --tlsv1.2 \
            --retry 3 --retry-all-errors --connect-timeout 20 --output "$AWG_TOOLS_ARCHIVE" \
            "https://github.com/amnezia-vpn/amneziawg-tools/releases/download/${AWG_TOOLS_VERSION}/ubuntu-22.04-amneziawg-tools.zip"
        echo "${AWG_TOOLS_SHA256}  ${AWG_TOOLS_ARCHIVE}" | sha256sum -c - >/dev/null || die "AmneziaWG tools checksum verification failed."
        unzip -q "$AWG_TOOLS_ARCHIVE" -d "$AWG_TOOLS_DIR"
        AWG_TOOLS_UNPACKED="$AWG_TOOLS_DIR/ubuntu-22.04-amneziawg-tools"
        (cd "$AWG_TOOLS_UNPACKED" && sha256sum -c awg.sha256 >/dev/null && sha256sum -c awg-quick.sha256 >/dev/null) || die "AmneziaWG tools files verification failed."
        install -o root -g root -m 0755 "$AWG_TOOLS_UNPACKED/awg" /usr/local/bin/awg
        install -o root -g root -m 0755 "$AWG_TOOLS_UNPACKED/awg-quick" /usr/local/bin/awg-quick
        rm -f "$AWG_TOOLS_ARCHIVE"
        rm -rf "$AWG_TOOLS_DIR"
    fi
    AWG_INSTALLED_NOW=1
fi
/usr/local/bin/awg --version >/dev/null || die "AmneziaWG tools verification failed."
if [[ "$AWG_INSTALLED_NOW" == 1 ]]; then
    : > /etc/web-proxy-panel/awg-owned
    chmod 0600 /etc/web-proxy-panel/awg-owned
fi
install -d -o root -g root -m 0700 /etc/web-proxy-panel/awg
cat > /usr/local/sbin/web-panel-proxy-awg-run <<'AWGRUN'
#!/usr/bin/env python3
import json,os,re,sys
uid=sys.argv[1] if len(sys.argv)>1 else ""
if not re.fullmatch(r"[a-f0-9]{16}",uid): raise SystemExit("invalid AWG profile id")
with open("/etc/web-proxy-panel/awg/"+uid+".json",encoding="ascii") as handle: meta=json.load(handle)
iface=str(meta.get("interface",""))
if not re.fullmatch(r"wa[a-f0-9]{11}",iface): raise SystemExit("invalid AWG interface")
os.execv("/usr/local/bin/amneziawg-go",["amneziawg-go","-f",iface])
AWGRUN
cat > /usr/local/sbin/web-panel-proxy-awg-up <<'AWGUP'
#!/usr/bin/env python3
import errno,json,re,socket,subprocess,sys,time
uid=sys.argv[1] if len(sys.argv)>1 else ""
if not re.fullmatch(r"[a-f0-9]{16}",uid): raise SystemExit("invalid AWG profile id")
base="/etc/web-proxy-panel/awg/"+uid
with open(base+".json",encoding="ascii") as handle: meta=json.load(handle)
iface=str(meta.get("interface","")); address=str(meta.get("address","")); mtu=int(meta.get("mtu",1280))
if not re.fullmatch(r"wa[a-f0-9]{11}",iface): raise SystemExit("invalid AWG interface")
if not 1024 <= mtu <= 1420: raise SystemExit("invalid AWG MTU")
# The daemon creates the TUN device before opening UAPI. If awg is called
# first, it can fall back to the unsupported kernel interface. A socket path
# alone is not sufficient either: a stale socket does not accept connections.
socket_path="/var/run/amneziawg/"+iface+".sock"
deadline=time.monotonic()+8
while True:
    remaining=deadline-time.monotonic()
    if remaining<=0:
        raise SystemExit("AWG userspace control socket did not become ready for "+iface)
    with socket.socket(socket.AF_UNIX,socket.SOCK_STREAM) as control:
        control.settimeout(min(.2,remaining))
        try:
            control.connect(socket_path)
        except OSError as error:
            if not isinstance(error,TimeoutError) and error.errno not in (errno.ENOENT,errno.ECONNREFUSED,errno.EAGAIN,errno.EINTR):
                raise
        else:
            break
    time.sleep(max(0,min(.1,deadline-time.monotonic())))
subprocess.run(["/usr/local/bin/awg","setconf",iface,base+".conf"],check=True,timeout=10)
subprocess.run(["/usr/sbin/ip","address","replace",address,"dev",iface],check=True)
subprocess.run(["/usr/sbin/ip","link","set","mtu",str(mtu),"up","dev",iface],check=True)
AWGUP
chmod 0755 /usr/local/sbin/web-panel-proxy-awg-run /usr/local/sbin/web-panel-proxy-awg-up
cat > /etc/systemd/system/web-panel-proxy-awg@.service <<'EOF'
[Unit]
Description=WEB PANEL PROXY independent AmneziaWG profile %i
After=network-online.target web-proxy-panel-firewall.service
Wants=network-online.target
Requires=web-proxy-panel-firewall.service

[Service]
Type=simple
User=root
Group=root
UMask=0077
Environment=WG_PROCESS_FOREGROUND=1
Environment=LOG_LEVEL=error
ExecStartPre=-/usr/local/sbin/web-panel-proxy-awg-down %i
ExecStart=/usr/local/sbin/web-panel-proxy-awg-run %i
ExecStartPost=/usr/local/sbin/web-panel-proxy-awg-up %i
ExecStopPost=-/usr/local/sbin/web-panel-proxy-awg-down %i
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
cat > /usr/local/sbin/web-panel-proxy-awg-down <<'AWGDOWN'
#!/usr/bin/env python3
import json,os,re,subprocess,sys
uid=sys.argv[1] if len(sys.argv)>1 else ""
if not re.fullmatch(r"[a-f0-9]{16}",uid): raise SystemExit(0)
try:
    with open("/etc/web-proxy-panel/awg/"+uid+".json",encoding="ascii") as handle: iface=str(json.load(handle).get("interface",""))
except Exception: iface="wa"+uid[:11]
if re.fullmatch(r"wa[a-f0-9]{11}",iface): subprocess.run(["/usr/sbin/ip","link","delete",iface],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
AWGDOWN
chmod 0755 /usr/local/sbin/web-panel-proxy-awg-down
# Retire the shared-interface AWG preview. Existing records are migrated by
# panelctl init to independent profiles with new ports and fingerprints.
for legacy in web-panel-proxy-awg20.service web-panel-proxy-awg31.service; do
    systemctl disable --now "$legacy" 2>/dev/null || true
    rm -f -- "/etc/systemd/system/$legacy"
done
cat > /etc/sysctl.d/90-web-panel-proxy-awg.conf <<'EOF'
net.ipv4.ip_forward=1
EOF
chmod 0644 /etc/sysctl.d/90-web-panel-proxy-awg.conf
/usr/sbin/sysctl -p /etc/sysctl.d/90-web-panel-proxy-awg.conf >/dev/null
systemctl daemon-reload

echo "      Preparing NaiveProxy and Mieru..."
if ! command -v tar >/dev/null 2>&1 || ! command -v xz >/dev/null 2>&1; then
    apt-get -o DPkg::Lock::Timeout=600 update
    apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends tar xz-utils
fi
echo "${NAIVE_SHA256}  ${NAIVE_BUNDLED}" | sha256sum -c - >/dev/null || die "Bundled NaiveProxy component is missing or damaged."
echo "${MIERU_SHA256}  ${MIERU_BUNDLED}" | sha256sum -c - >/dev/null || die "Bundled Mieru component is missing or damaged."
EXTRA_TMP="$(mktemp -d "${TMPDIR:-/var/tmp}/wpp-extra.XXXXXX")"
tar -xJf "$NAIVE_BUNDLED" -C "$EXTRA_TMP"
tar -xzf "$MIERU_BUNDLED" -C "$EXTRA_TMP"
install -o root -g root -m 0755 "$EXTRA_TMP/caddy-forwardproxy-naive/caddy" /usr/local/bin/caddy-naive
install -o root -g root -m 0755 "$EXTRA_TMP/mita" /usr/local/bin/mita-wpp
rm -rf -- "$EXTRA_TMP"
if ! getent group mita >/dev/null 2>&1; then
    groupadd --system mita
    touch /etc/web-proxy-panel/mita-group-owned
fi
if ! id -u mita >/dev/null 2>&1; then
    useradd --system --gid mita --home-dir /var/lib/mita --create-home --shell /usr/sbin/nologin mita
    touch /etc/web-proxy-panel/mita-user-owned
fi
install -d -o root -g root -m 0755 /etc/web-proxy-panel/extra-protocols
cat > /etc/systemd/system/web-panel-proxy-naive.service <<'EOF'
[Unit]
Description=WEB PANEL PROXY NaiveProxy
After=network-online.target web-proxy-panel-firewall.service
Wants=network-online.target
Requires=web-proxy-panel-firewall.service

[Service]
Type=simple
User=caddy
Group=caddy
ExecStart=/usr/local/bin/caddy-naive run --config /etc/web-proxy-panel/extra-protocols/Caddyfile.naive --adapter caddyfile
RuntimeDirectory=web-panel-proxy-naive
RuntimeDirectoryMode=0750
# The old process can have open tunnels and no Caddy grace period yet.
TimeoutStopSec=15s
TimeoutStartSec=15s
Restart=on-failure
RestartSec=2
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict

[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/web-panel-proxy-mieru.service <<'EOF'
[Unit]
Description=WEB PANEL PROXY Mieru
After=network-online.target web-proxy-panel-firewall.service
Wants=network-online.target
Requires=web-proxy-panel-firewall.service

[Service]
Type=simple
User=mita
Group=mita
UMask=0077
Environment=MITA_CONFIG_JSON_FILE=/etc/web-proxy-panel/extra-protocols/mieru-server.json
Environment=MITA_UDS_PATH=/run/mita-wpp/mita.sock
Environment=MITA_LOG_NO_TIMESTAMP=true
ExecStart=/usr/local/bin/mita-wpp run
Restart=on-failure
RestartSec=2
LimitNOFILE=1048576
RuntimeDirectory=mita-wpp
RuntimeDirectoryMode=0750
StateDirectory=mita
StateDirectoryMode=0750
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict

[Install]
WantedBy=multi-user.target
EOF
for unit in $(systemctl list-units --all 'web-panel-proxy-mieru@*.service' --no-legend 2>/dev/null | awk '{print $1}'); do
    systemctl disable --now "$unit" 2>/dev/null || true
done
rm -f /etc/systemd/system/web-panel-proxy-mieru@.service \
    /etc/systemd/system/multi-user.target.wants/web-panel-proxy-mieru@*.service
chmod 0644 /etc/systemd/system/web-panel-proxy-naive.service /etc/systemd/system/web-panel-proxy-mieru.service
systemctl daemon-reload

if ! [[ "$ACME_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] && [[ -s /etc/caddy/Caddyfile ]]; then
    ACME_EMAIL="$(sed -n 's/^[[:space:]]*email[[:space:]][[:space:]]*\([^[:space:]]*\)[[:space:]]*$/\1/p' /etc/caddy/Caddyfile | head -n1 || true)"
fi
if ! [[ "$ACME_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
    echo "Caddy ACME email is missing or invalid."
    read -r -p "ACME email: " ACME_EMAIL
    [[ "$ACME_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] ||
        die "Invalid ACME email."
fi

# Keep one canonical source for the menu, future updates and Caddy itself.
install -d -m 0755 /etc/systemd/system/caddy.service.d
cat > /etc/systemd/system/caddy.service.d/tproxy.conf <<EOF
[Service]
Environment=TPROXY_HOSTNAME=$DOMAIN
Environment=TPROXY_SITE_ROOT=/srv/tproxy-site
Environment=ACME_EMAIL=$ACME_EMAIL
ReadWritePaths=/etc/caddy
EOF
chmod 0644 /etc/systemd/system/caddy.service.d/tproxy.conf

export DEBIAN_FRONTEND=noninteractive
if ! python3 -c 'import paramiko' >/dev/null 2>&1; then
    apt-get -o DPkg::Lock::Timeout=600 update
    apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends python3-paramiko
fi
if ! command -v qrencode >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1 || ! command -v xz >/dev/null 2>&1; then
    apt-get -o DPkg::Lock::Timeout=600 update
    apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends qrencode unzip xz-utils
fi

install -d -m 0755 "$APP_DIR" /etc/web-proxy-panel
install -d -m 0700 "$DATA_DIR"
install -o root -g root -m 0644 "$LOGO_SOURCE" "$LOGO_FILE"
install -o root -g root -m 0644 "$AWG_GUIDE_SOURCE" "$AWG_GUIDE_FILE"
chmod 0600 "$PRIMARY_SECRET"

echo "      Preparing Xray ${XRAY_VERSION}..."
if ! getent group xray >/dev/null 2>&1; then
    groupadd --system xray
    : > /etc/web-proxy-panel/xray-group-owned
    chmod 0600 /etc/web-proxy-panel/xray-group-owned
fi
if ! id xray >/dev/null 2>&1; then
    useradd --system --gid xray --home /var/lib/web-panel-proxy-xray --create-home --shell /usr/sbin/nologin xray
    : > /etc/web-proxy-panel/xray-user-owned
    chmod 0600 /etc/web-proxy-panel/xray-user-owned
else
    usermod -a -G xray xray
fi
install -d -o root -g root -m 0755 "$XRAY_ROOT"
install -d -o root -g xray -m 0750 "$XRAY_CONFIG_DIR"
install -d -o root -g xray -m 0750 "${XRAY_CONFIG_DIR}/tls"
install -d -o xray -g xray -m 0750 /var/lib/web-panel-proxy-xray
XRAY_BASE_INSTALLED=0
if [[ ! -x "$XRAY_BIN" ]] || ! "$XRAY_BIN" version >/dev/null 2>&1; then
    XRAY_ARCHIVE="$(mktemp "${TMPDIR:-/var/tmp}/web-panel-proxy-xray.XXXXXX.zip")"
    XRAY_UNPACK="$(mktemp -d "${TMPDIR:-/var/tmp}/web-panel-proxy-xray.XXXXXX")"
    curl --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --retry 3 --retry-all-errors --connect-timeout 20 \
        --output "$XRAY_ARCHIVE" \
        "https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/Xray-linux-64.zip"
    echo "${XRAY_SHA256}  ${XRAY_ARCHIVE}" | sha256sum -c - >/dev/null || die "Xray checksum verification failed."
    unzip -q "$XRAY_ARCHIVE" xray -d "$XRAY_UNPACK"
    install -o root -g root -m 0755 "$XRAY_UNPACK/xray" "$XRAY_BIN"
    XRAY_BASE_INSTALLED=1
    rm -f "$XRAY_ARCHIVE"
    rm -rf "$XRAY_UNPACK"
fi

echo "      Preparing OpenFlux ${OPENFLUX_VERSION}..."
if ! id wpp-openflux >/dev/null 2>&1; then
    if [[ -d /var/lib/wpp-openflux ]]; then
        useradd --system --home-dir /var/lib/wpp-openflux --no-create-home --shell /usr/sbin/nologin wpp-openflux
    else
        useradd --system --home-dir /var/lib/wpp-openflux --create-home --shell /usr/sbin/nologin wpp-openflux
    fi
fi
install -d -o root -g root -m 0755 "$OPENFLUX_ROOT"
OPENFLUX_BASE_INSTALLED=0
if [[ ! -x "$OPENFLUX_BIN" ]]; then
    if [[ -s "$OPENFLUX_BUNDLED" ]]; then
        OPENFLUX_DOWNLOAD="$OPENFLUX_BUNDLED"
        echo "      Using OpenFlux included with this release."
    else
        OPENFLUX_DOWNLOAD="$(mktemp "${TMPDIR:-/var/tmp}/web-panel-proxy-openflux.XXXXXX")"
        curl --fail --silent --show-error --location \
            --proto '=https' --proto-redir '=https' --tlsv1.2 \
            --retry 3 --retry-all-errors --connect-timeout 20 \
            --output "$OPENFLUX_DOWNLOAD" \
            "https://github.com/p1neappleXpress/OpenFlux/releases/download/v${OPENFLUX_VERSION}/openflux-linux-amd64"
    fi
    echo "${OPENFLUX_SHA256}  ${OPENFLUX_DOWNLOAD}" | sha256sum -c - >/dev/null || die "OpenFlux checksum verification failed."
    install -o root -g root -m 0755 "$OPENFLUX_DOWNLOAD" "$OPENFLUX_BIN"
    OPENFLUX_BASE_INSTALLED=1
    [[ "$OPENFLUX_DOWNLOAD" == "$OPENFLUX_BUNDLED" ]] || rm -f "$OPENFLUX_DOWNLOAD"
fi
install -d -o root -g root -m 0700 /var/lib/web-panel-proxy-components
if [[ "$XRAY_BASE_INSTALLED" == 1 ]]; then
    printf '%s\n' "$XRAY_VERSION" > /var/lib/web-panel-proxy-components/xray.version
    chmod 0600 /var/lib/web-panel-proxy-components/xray.version
fi
if [[ "$OPENFLUX_BASE_INSTALLED" == 1 || ! -s /var/lib/web-panel-proxy-components/openflux.version ]]; then
    # Bundled builds predate the upstream version ledger. Mark them below every
    # published upstream release so the immediate component check replaces them.
    printf '%s\n' '0.0.0' > /var/lib/web-panel-proxy-components/openflux.version
    chmod 0600 /var/lib/web-panel-proxy-components/openflux.version
fi

# Remove only blocks managed by the former experimental NaiveProxy integration.
# The distribution Caddy binary is retained and used again after this migration.
if [[ -s /etc/caddy/Caddyfile ]]; then
    python3 - /etc/caddy/Caddyfile "$DOMAIN" <<'PY'
from pathlib import Path
import re,sys
p=Path(sys.argv[1]); domain=sys.argv[2]; source=p.read_text(encoding="utf-8")
source=re.sub(r"\n?[ \t]*# WPP NAIVE GLOBAL BEGIN\n.*?\n[ \t]*# WPP NAIVE GLOBAL END\n?","\n",source,flags=re.S)
source=re.sub(r"\n?[ \t]*# WPP NAIVE BEGIN\n.*?\n[ \t]*# WPP NAIVE END\n?","\n",source,flags=re.S)
legacy_address = re.compile(
    r"(?m)^(?P<indent>\s*)(?:"
    r":443\s*,\s*" + re.escape(domain) +
    r"|" + re.escape(domain) + r"\s*,\s*:443"
    r"|https://" + re.escape(domain) + r"(?::443)?"
    r"|" + re.escape(domain) + r":443)\s*\{\s*$"
)
source=legacy_address.sub(lambda m:m.group("indent")+domain+" {",source,count=1)
tmp=p.with_suffix(".wpp-stable.tmp"); tmp.write_text(source,encoding="utf-8")
tmp.chmod(0o640); tmp.replace(p)
PY
    chown root:caddy /etc/caddy/Caddyfile
fi
command -v caddy >/dev/null 2>&1 || die "Caddy is missing. Run the full installer to restore it."
cat > /etc/systemd/system/caddy.service.d/tproxy.conf <<EOF
[Service]
Environment=TPROXY_HOSTNAME=$DOMAIN
Environment=TPROXY_SITE_ROOT=/srv/tproxy-site
Environment=ACME_EMAIL=$ACME_EMAIL
ReadWritePaths=/etc/caddy
EOF
chmod 0644 /etc/systemd/system/caddy.service.d/tproxy.conf
if [[ ! -s "$XRAY_PATH_FILE" ]]; then
    printf '/assets/%s/%s\n' "$(openssl rand -hex 6)" "$(openssl rand -hex 6)" > "$XRAY_PATH_FILE"
fi
chmod 0600 "$XRAY_PATH_FILE"
XRAY_PATH="$(cat "$XRAY_PATH_FILE")"
[[ "$XRAY_PATH" =~ ^/vless-[a-f0-9]{24}$ || "$XRAY_PATH" =~ ^/assets/[a-f0-9]{12}/[a-f0-9]{12}$ ]] || die "Stored VLESS path is invalid."

if [[ "$UPDATING" == "1" ]]; then
    echo "Updating WEB PANEL PROXY V 3.0.3..."
else
    echo "Configuring WEB PANEL PROXY V 3.0.3..."
fi
INSTALL_CREDENTIALS="/etc/web-proxy-panel/install-credentials"
if [[ "$UPDATING" == "1" ]]; then
    ADMIN="$(python3 - "$DATA_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    d=json.load(f)
admin=d.get("admin",{})
if not isinstance(admin.get("user"),str) or not admin.get("user") or not isinstance(admin.get("hash"),str) or not admin.get("hash"):
    raise SystemExit(1)
print(admin["user"])
PY
)" || die "Existing administrator data is invalid. Run the full installer instead."
    PASS=""
elif [[ -s "$INSTALL_CREDENTIALS" ]]; then
    ADMIN="$(sed -n '1p' "$INSTALL_CREDENTIALS")"
    PASS="$(sed -n '2p' "$INSTALL_CREDENTIALS")"
    rm -f "$INSTALL_CREDENTIALS"
    [[ -n "$ADMIN" && -n "$PASS" ]] || die "Panel credentials are invalid."
else
    read -r -p "Логин администратора [admin]: " ADMIN
    ADMIN="${ADMIN:-admin}"
    while true; do
        read -r -s -p "Пароль администратора: " PASS
        echo
        [[ ${#PASS} -ge 3 ]] || { echo "Пароль должен содержать минимум 3 символа."; continue; }
        break
    done
fi

echo "[1/6] Writing manager..."

for module in wpp_subscriptions.py wpp_external_subscriptions.py wpp_subscription_dashboard.py wpp_panel_extras.py wpp_ui.py wpp_metrics.py wpp_update.py wpp_nodes.py wpp_openflux.py wpp_awg.py wpp_awg_bridge.py wpp_ip_mode.py wpp_domain_web.py wpp_extra_protocols.py wpp_firewall.py wpp_components.py wpp_cdn.py wpp_cdn_doctor.py wpp_connections.py wpp_backup.py wpp_routing.py wpp_presets.py wpp_cascade.py wpp_cascade_ui.py wpp_ssh_cascade.py wpp_ssh_cascade_ui.py wpp_ssh_relay_agent.py wpp_cascade_ops.py wpp_cascade_ops_ui.py wpp_access.py wpp_update_data.py; do
    [[ -s "$BASE/$module" ]] || die "Package is incomplete: $module is missing."
    install -o root -g root -m 0644 "$BASE/$module" "$APP_DIR/$module"
done
install -d -o root -g root -m 0755 "$APP_DIR/cascade-ui"
for asset in editor.css editor.html production.js methods.css methods.html methods.js; do
    install -o root -g root -m 0644 "$BASE/frontend/cascade/$asset" "$APP_DIR/cascade-ui/$asset"
done
install -d -o root -g tproxy -m 0750 /srv/tproxy-site
for asset in "${PRESET_ASSETS[@]}"; do
    [[ -s "$BASE/assets/$asset" ]] || die "Package is incomplete: assets/$asset is missing."
    install -o root -g tproxy -m 0640 "$BASE/assets/$asset" "/srv/tproxy-site/$asset"
done
command -v tar >/dev/null 2>&1 || die "tar is required to install panel assets."
FLAG_ENTRIES="$(tar -tzf "$FLAG_ARCHIVE")" || die "Panel flag bundle cannot be read."
if grep -Eq '(^|/)\.\.(/|$)|^/' <<<"$FLAG_ENTRIES"; then
    die "Panel flag bundle contains an unsafe path."
fi
rm -rf -- "$APP_DIR/flags"
tar -xzf "$FLAG_ARCHIVE" -C "$APP_DIR" --no-same-owner
[[ -s "$APP_DIR/flags/fi.svg" && -s "$APP_DIR/flags/un.svg" ]] ||
    die "Panel flag bundle is incomplete."
chown -R root:root "$APP_DIR/flags"
find "$APP_DIR/flags" -type d -exec chmod 0755 {} +
find "$APP_DIR/flags" -type f -exec chmod 0644 {} +

# The service is enabled once and guarded by ConditionPathExists. Until the
# administrator saves a document URL it stays inactive and opens no ports.
python3 - "$APP_DIR" <<'PY'
import sys
sys.path.insert(0,sys.argv[1])
import wpp_openflux
wpp_openflux.install_service()
wpp_openflux.restore_if_configured()
PY
systemctl enable web-panel-proxy-openflux.service >/dev/null

# Detect the VPS country once for a new/default location. A failed
# HTTPS lookup is non-fatal and preserves the existing administrator value.
python3 - "$APP_DIR" "${DATA_DIR}/location.json" <<'PY'
import os,sys
sys.path.insert(0,sys.argv[1])
import wpp_nodes
path=sys.argv[2]
current=wpp_nodes.load_location(path)
placeholder=current.get("country_code")=="UN" or current.get("name") in ("Основная локация","Локация","Сервер")
if not os.path.exists(path) or placeholder:
    wpp_nodes.save_location(path,wpp_nodes.detect_location(current))
PY

cat > "$MANAGER" <<'PY'
#!/usr/bin/env python3
import copy, fcntl, grp, hashlib, json, os, re, secrets, shutil, subprocess, sys, time, uuid
from pathlib import Path
sys.path.insert(0,"/opt/tproxy-panel")
from wpp_subscriptions import (mutate as mutate_subscription, issue as issue_subscription, SubscriptionError,
                               IMPORT_PROTOCOLS, MANUAL_PROTOCOLS, SUBSCRIPTION_PROTOCOLS)
import wpp_awg
import wpp_extra_protocols
import wpp_firewall
import wpp_ip_mode
import wpp_routing
import wpp_cdn
import wpp_connections
import wpp_cdn_doctor
import wpp_cascade
import wpp_ssh_cascade
import wpp_cascade_ops
import wpp_access
import wpp_openflux
import wpp_nodes

USERS="/etc/web-proxy-panel/users.json"
CONNECTIONS="/etc/web-proxy-panel/connections.json"
PROFILES="/etc/tproxy-server/profiles.json"
PRIMARY_SECRET="/etc/web-proxy-panel/primary-secret"
MT_ENV="/etc/mtproxy/mtproxy.env"
UNIT_DIR="/etc/systemd/system"
FIREWALL_SCRIPT="/usr/local/sbin/web-proxy-panel-user-firewall"
MT_BIN="/opt/MTProxy/objs/bin/mtproto-proxy"
MT_AES="/etc/mtproxy/proxy-secret"
MT_CONF="/etc/mtproxy/proxy-multi.conf"
XRAY_BIN="/opt/web-panel-proxy/xray/xray"
XRAY_CONFIG="/etc/web-panel-proxy-xray/config.json"
XRAY_PATH_FILE="/etc/web-proxy-panel/xray-path"
XRAY_CERT="/etc/web-panel-proxy-xray/tls/domain.crt"
XRAY_KEY="/etc/web-panel-proxy-xray/tls/domain.key"
XRAY_SERVICE="web-panel-proxy-xray.service"
XRAY_TLS_SYNC="/usr/local/sbin/web-panel-proxy-sync-tls"
XRAY_VLESS_PORT=10000
XRAY_VLESS_CDN_PORT=10001
XRAY_VLESS_BEGET_PORT=10002
XRAY_VLESS_SELECTEL_PORT=10003
XRAY_VLESS_VK_PORT=10004
XRAY_VLESS_TIMEWEB_PORT=10005
XRAY_API="127.0.0.1:10085"
HYSTERIA_PORT=8443
CADDYFILE="/etc/caddy/Caddyfile"
TRAFFIC_FILE="/var/lib/tproxy-panel/traffic.json"
TRAFFIC_LOCK="/var/lib/tproxy-panel/traffic.lock"
CASCADE_STATE="/etc/web-proxy-panel/cascades.json"
SSH_CASCADE_STATE="/etc/web-proxy-panel/ssh-cascades.json"
CASCADE_NODES="/var/lib/tproxy-panel/nodes.json"
UFW_HYSTERIA_MARKER="/etc/web-proxy-panel/hysteria-ufw-owned"
UFW_MTPROTO_MARKER="/etc/web-proxy-panel/mtproto-ufw-owned"
UFW_AWG_MARKER="/etc/web-proxy-panel/awg-ufw-owned"
UFW_AWG_ROUTE_MARKER="/etc/web-proxy-panel/awg-route-ufw-owned"
MTPROXY_ECONOMY="/etc/web-proxy-panel/mtproxy-economy"
BASE_PORT=2399
BASE_STATS=8889
MAX_USERS=32
AWG_AVAILABLE=True

def run(*args, check=False, timeout=60):
    p=subprocess.run(args,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,timeout=timeout)
    if check and p.returncode:
        raise RuntimeError(p.stderr.strip() or "command failed")
    return p

def load():
    try:
        with open(USERS,encoding="utf-8") as f:
            d=json.load(f)
            d.setdefault("users",[])
            d.setdefault("traffic",{})
            d.setdefault("subscriptions",[])
            d.pop("issued_key_limit", None)
            for sub in d["subscriptions"]:
                supported=[p for p in sub.get("protocols",[]) if p in SUBSCRIPTION_PROTOCOLS]
                if sub.get("connections")==[] and (sub.get("external_links") or sub.get("external_feeds")):
                    sub["protocols"]=[]
                else:
                    sub["protocols"]=supported or ["vless","hysteria"]
            valid_web={(sub.get("id"),spec.get("id")) for sub in d["subscriptions"]
                       for spec in sub.get("connections",[]) if isinstance(spec,dict) and spec.get("protocol")=="web"}
            d["users"]=[u for u in d["users"] if not (u.get("subscription_id") and u.get("protocol")=="web"
                       and (u.get("subscription_id"),u.get("connection_id")) not in valid_web)]
            for u in d["users"]:
                protocol=u.setdefault("protocol","web")
                # V2.2 briefly exposed experimental per-profile transports and
                # ports.  Stable V2.1 deliberately has one tested VLESS XHTTP
                # listener behind Caddy/443 and one Hysteria2 UDP/8443 listener.
                # Normalize those records while preserving IDs and secrets.
                if protocol=="vless":
                    u["backend_port"]=443
                    for key in ("transport","path","xray_port","xhttp_mode","fingerprint","legacy_shared"):
                        u.pop(key,None)
                elif protocol=="hysteria":
                    u["backend_port"]=HYSTERIA_PORT
                    for key in ("udp_idle_timeout","masquerade"):
                        u.pop(key,None)
            wpp_extra_protocols.upgrade_users(d["users"])
            return d
    except FileNotFoundError:
        return {"users":[],"traffic":{},"subscriptions":[]}

def save(d):
    tmp=USERS+".tmp"
    with open(tmp,"w",encoding="utf-8") as f:
        json.dump(d,f,ensure_ascii=True,indent=2)
    os.chmod(tmp,0o600)
    os.replace(tmp,USERS)

def atomic_text(path,value,mode,group="root"):
    tmp=path+".tmp"
    try:
        with open(tmp,"w",encoding="utf-8") as f:
            f.write(value); f.flush(); os.fsync(f.fileno())
        os.chown(tmp,0,grp.getgrnam(group).gr_gid if group!="root" else 0)
        os.chmod(tmp,mode)
        os.replace(tmp,path)
    except Exception:
        try: os.unlink(tmp)
        except FileNotFoundError: pass
        raise

def normalize_proxy_secret(value):
    value=str(value or "").strip().lower()
    if not re.fullmatch(r"(?:dd)?[0-9a-f]{32}",value):
        raise ValueError("Секрет должен содержать 32 шестнадцатеричных символа; префикс dd допускается.")
    return value[2:] if len(value)==34 else value

def port_in_use(port):
    # Do not rely solely on users.json: a stopped/old installation can still
    # have an MTProxy process listening on a port that is absent from the file.
    sockets=run("ss","-lntu").stdout or ""
    return re.search(r"[:.]%d\b" % int(port),sockets) is not None

def alloc_ports(d,requested_port=None,retiring_port=None):
    used={int(u.get("backend_port",0)) for u in d["users"] if u.get("backend_port")}
    used_stats={int(u.get("stats_port",0)) for u in d["users"] if u.get("stats_port")}
    if requested_port not in (None,""):
        try: p=int(requested_port)
        except (TypeError,ValueError): raise ValueError("Порт MTProto должен быть числом от 1024 до 65535.")
        if p<1024 or p>65535:
            raise ValueError("Порт MTProto должен быть в диапазоне 1024–65535.")
        if p in {2398,443,8080,8081,8090} or p in used or p in used_stats or (p!=retiring_port and port_in_use(p)):
            raise ValueError("Этот порт уже занят. Выберите другой порт MTProto.")
    else:
        p=BASE_PORT
        while p in used or p in used_stats or port_in_use(p): p+=1
        if p>=BASE_PORT+MAX_USERS:
            raise RuntimeError("Maximum panel users reached")
    s=BASE_STATS
    while s==p or s in used or s in used_stats or port_in_use(s): s+=1
    if s>65535: raise RuntimeError("Не удалось подобрать служебный порт MTProto.")
    return p,s

def mtproto_secrets(u):
    values=u.get("device_secrets")
    if not isinstance(values,list) or not values: values=[u.get("secret","")]
    result=[]
    for value in values:
        try: value=normalize_proxy_secret(value)
        except ValueError: continue
        if value not in result: result.append(value)
    if not result: result=[normalize_proxy_secret(u.get("secret",""))]
    return result

def direct_secrets(u):
    values=u.get("device_secrets")
    if isinstance(values,list) and values:
        return [str(value) for value in values if value]
    return [str(u.get("secret",""))]

def write_unit(u):
    if u.get("protocol","web") not in ("web","mtproto"):
        return
    path=os.path.join(UNIT_DIR,f"web-proxy-user-{u['id']}.service")
    secret_args=" ".join("-S "+value for value in (mtproto_secrets(u) if u.get("protocol")=="mtproto" else direct_secrets(u)))
    content=f"""[Unit]
Description=WEB Proxy User {u['id']}
After=network-online.target web-proxy-panel-firewall.service
Wants=network-online.target
Requires=web-proxy-panel-firewall.service

[Service]
Type=simple
User=root
Group=root
ExecStart={MT_BIN} -u nobody -p {int(u['stats_port'])} -H {int(u['backend_port'])} {secret_args} --aes-pwd {MT_AES} {MT_CONF} -M 1
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
"""
    tmp=path+".tmp"
    with open(tmp,"w",encoding="utf-8") as f: f.write(content)
    os.chmod(tmp,0o644)
    os.replace(tmp,path)

def sync_firewall(d):
    # Preserve the last counters before recreating the nftables table.
    try: collect_traffic(d)
    except Exception: pass
    web_ports=[int(u["backend_port"]) for u in d["users"] if u.get("enabled",True) and u.get("protocol","web")=="web"]
    mtproto_ports=[int(u["backend_port"]) for u in d["users"] if u.get("enabled",True) and u.get("protocol","web")=="mtproto"]
    stats=[int(u["stats_port"]) for u in d["users"] if u.get("enabled",True) and u.get("protocol","web") in ("web","mtproto") and u.get("stats_port")]
    hysteria_enabled=any(u.get("enabled",True) and u.get("protocol")=="hysteria" for u in d["users"])
    awg_users=[u for u in d["users"] if u.get("enabled",True) and u.get("protocol") in wpp_awg.PROTOCOLS]
    connection_registry=wpp_connections.ensure(CONNECTIONS,d["users"],persist=False)
    if not hysteria_enabled:
        hysteria_enabled=bool(wpp_cascade.hysteria_probe_clients(wpp_cascade.load(CASCADE_STATE),connection_registry))
    hysteria_port=wpp_connections.hysteria_port(connection_registry,HYSTERIA_PORT)
    enabled_extra_connections={str(item.get("id","")):item for item in connection_registry.get("connections",[])
        if item.get("enabled",True) and item.get("protocol") in wpp_extra_protocols.PROTOCOLS}
    extra_users=[u for u in d["users"] if u.get("enabled",True) and u.get("protocol") in wpp_extra_protocols.PROTOCOLS
        and str(u.get("connection_id","")) in enabled_extra_connections]
    lines=[
        "#!/usr/bin/env bash",
        "set -e",
        "nft list table inet web_proxy_panel >/dev/null 2>&1 && nft delete table inet web_proxy_panel || true",
        "nft add table inet web_proxy_panel",
        "nft 'add chain inet web_proxy_panel input { type filter hook input priority -20; policy accept; }'",
        "nft 'add chain inet web_proxy_panel output { type filter hook output priority -20; policy accept; }'",
        "nft 'add rule inet web_proxy_panel output oifname \"lo\" tcp dport 2398 counter comment \"wpp:primary:up\"'",
        "nft 'add rule inet web_proxy_panel input iifname \"lo\" tcp sport 2398 counter comment \"wpp:primary:down\"'"
    ]
    for u in d["users"]:
        if u.get("enabled",True) and u.get("protocol","web")=="web":
            uid=u["id"]
            port=int(u["backend_port"])
            lines.append("nft 'add rule inet web_proxy_panel output oifname \"lo\" tcp dport %d counter comment \"wpp:%s:up\"'"%(port,uid))
            lines.append("nft 'add rule inet web_proxy_panel input iifname \"lo\" tcp sport %d counter comment \"wpp:%s:down\"'"%(port,uid))
        elif u.get("enabled",True) and u.get("protocol")=="mtproto":
            uid=u["id"]
            port=int(u["backend_port"])
            # Keep MTProto rules compatible with both Ubuntu 22.04 and 24.04
            # nftables. Earlier packet-fingerprint expressions were rejected
            # by some nft versions and made client creation roll back.
            lines.append("nft 'add rule inet web_proxy_panel input iifname != \"lo\" tcp dport %d counter accept comment \"wpp:%s:up\"'"%(port,uid))
            lines.append("nft 'add rule inet web_proxy_panel output oifname != \"lo\" tcp sport %d counter accept comment \"wpp:%s:down\"'"%(port,uid))
    if web_ports:
        lines.append("nft 'add rule inet web_proxy_panel input iifname != \"lo\" tcp dport { %s } counter drop'" % ",".join(map(str,sorted(web_ports))))
    if stats:
        lines.append("nft 'add rule inet web_proxy_panel input iifname != \"lo\" tcp dport { %s } counter drop'" % ",".join(map(str,sorted(stats))))
    if hysteria_enabled:
        lines.append("nft 'add rule inet web_proxy_panel input udp dport %d counter accept'" % hysteria_port)
        if hysteria_port != 443:
            # Keep the legacy listener and its credentials. Redirect only packets
            # addressed to this server, never transit traffic through an AWG peer.
            for chain, hook in (("hysteria_ingress", "prerouting"), ("hysteria_local", "output")):
                lines.append("nft 'add chain inet web_proxy_panel %s { type nat hook %s priority dstnat; policy accept; }'" % (chain, hook))
                lines.append("nft 'add rule inet web_proxy_panel %s fib daddr type local udp dport 443 counter redirect to :%d'" % (chain, hysteria_port))
    for u in awg_users:
        uid=u["id"]; port=int(u["backend_port"])
        lines.append("nft 'add rule inet web_proxy_panel input iifname != \"lo\" udp dport %d counter accept comment \"wpp:%s:up\"'"%(port,uid))
        lines.append("nft 'add rule inet web_proxy_panel output oifname != \"lo\" udp sport %d counter accept comment \"wpp:%s:down\"'"%(port,uid))
    # Naive/Mieru can host several credentials on one connection port. Port
    # counters therefore cannot be attributed safely to one user.
    extra_bindings=set()
    for u in extra_users:
        connection=enabled_extra_connections[str(u.get("connection_id",""))]
        config=connection.get("config") if isinstance(connection.get("config"),dict) else {}
        transport="udp" if u.get("protocol")=="mieru" and str(config.get("transport","TCP")).upper()=="UDP" else "tcp"
        extra_bindings.add((transport,int(u["backend_port"])))
    for transport,port in sorted(extra_bindings):
        lines.append("nft 'add rule inet web_proxy_panel input iifname != \"lo\" %s dport %d counter accept comment \"wpp-extra:%s:%d:up\"'"%(transport,port,transport,port))
        lines.append("nft 'add rule inet web_proxy_panel output oifname != \"lo\" %s sport %d counter accept comment \"wpp-extra:%s:%d:down\"'"%(transport,port,transport,port))
    lines.extend([
        "nft list table ip web_proxy_awg >/dev/null 2>&1 && nft delete table ip web_proxy_awg || true",
        "nft add table ip web_proxy_awg",
        "nft 'add chain ip web_proxy_awg forward { type filter hook forward priority -20; policy accept; }'",
        "nft 'add chain ip web_proxy_awg postrouting { type nat hook postrouting priority srcnat; policy accept; }'"
    ])
    for u in awg_users:
        iface=u["awg_interface"]; network=u["awg_network"]
        lines.append("nft 'add rule ip web_proxy_awg forward iifname \"%s\" counter accept'" % iface)
        lines.append("nft 'add rule ip web_proxy_awg forward oifname \"%s\" ct state related,established counter accept'" % iface)
        lines.append("nft 'add rule ip web_proxy_awg postrouting ip saddr %s oifname != \"%s\" counter masquerade'" % (network,iface))
    tmp=FIREWALL_SCRIPT+".tmp"
    with open(tmp,"w",encoding="utf-8") as f: f.write("\n".join(lines)+"\n")
    os.chmod(tmp,0o750)
    os.replace(tmp,FIREWALL_SCRIPT)
    run(FIREWALL_SCRIPT,check=True)
    # UFW output is localized on many VPS images, so all UFW state management
    # lives in wpp_firewall and reads /etc/ufw/ufw.conf instead.  Fixed HTTPS
    # ports and every dynamic client port are reconciled in one transaction.
    route=run("ip","-4","route","show","default").stdout or ""
    match=re.search(r"\bdev\s+([A-Za-z0-9_.:-]+)",route)
    external_if=match.group(1) if match else ""
    wpp_firewall.reconcile(
        tcp={443,*mtproto_ports} | wpp_ip_mode.active_ports(connection_registry,d["users"]) | {int(u["backend_port"]) for u in extra_users if u.get("protocol")=="naive" or str(u.get("transport","TCP")).upper()=="TCP"},
        udp=({443,hysteria_port} if hysteria_enabled else set()) | {int(u["backend_port"]) for u in awg_users} | {int(u["backend_port"]) for u in extra_users if str(u.get("transport","TCP")).upper()=="UDP"},
        routes={(u["awg_interface"],external_if) for u in awg_users if external_if},
    )

def maintain_firewall(d):
    """Repair forwarding after an external UFW/nftables reload."""
    forward=run("sysctl","-n","net.ipv4.ip_forward")
    if forward.returncode or (forward.stdout or "").strip()!="1":
        run("sysctl","-w","net.ipv4.ip_forward=1",check=True)
    mtproto_ports={int(u["backend_port"]) for u in d["users"] if u.get("enabled",True) and u.get("protocol")=="mtproto"}
    hysteria_enabled=any(u.get("enabled",True) and u.get("protocol")=="hysteria" for u in d["users"])
    awg_users=[u for u in d["users"] if u.get("enabled",True) and u.get("protocol") in wpp_awg.PROTOCOLS]
    connection_registry=wpp_connections.ensure(CONNECTIONS,d["users"],persist=False)
    if not hysteria_enabled:
        hysteria_enabled=bool(wpp_cascade.hysteria_probe_clients(wpp_cascade.load(CASCADE_STATE),connection_registry))
    hysteria_port=wpp_connections.hysteria_port(connection_registry,HYSTERIA_PORT)
    enabled_extra_connections={str(item.get("id","")) for item in connection_registry.get("connections",[])
        if item.get("enabled",True) and item.get("protocol") in wpp_extra_protocols.PROTOCOLS}
    extra_users=[u for u in d["users"] if u.get("enabled",True) and u.get("protocol") in wpp_extra_protocols.PROTOCOLS
        and str(u.get("connection_id","")) in enabled_extra_connections]
    inet=run("nft","list","table","inet","web_proxy_panel")
    awg_table=run("nft","list","table","ip","web_proxy_awg")
    healthy=inet.returncode==0 and awg_table.returncode==0
    if not healthy:
        sync_firewall(d)
        return
    route=run("ip","-4","route","show","default").stdout or ""
    match=re.search(r"\bdev\s+([A-Za-z0-9_.:-]+)",route)
    external_if=match.group(1) if match else ""
    wpp_firewall.reconcile(
        tcp={443,*mtproto_ports} | wpp_ip_mode.active_ports(connection_registry,d["users"]) | {int(u["backend_port"]) for u in extra_users if u.get("protocol")=="naive" or str(u.get("transport","TCP")).upper()=="TCP"},
        udp=({443,hysteria_port} if hysteria_enabled else set()) | {int(u["backend_port"]) for u in awg_users} | {int(u["backend_port"]) for u in extra_users if str(u.get("transport","TCP")).upper()=="UDP"},
        routes={(u["awg_interface"],external_if) for u in awg_users if external_if},
    )

def sync_profiles(d):
    with open(PROFILES,encoding="utf-8") as f:
        old=json.load(f)
    keep=[p for p in old.get("profiles",[]) if not str(p.get("name","")).startswith("panel:")]
    for u in d["users"]:
        if u.get("enabled",True) and u.get("protocol","web")=="web":
            for index,secret in enumerate(direct_secrets(u),1):
                keep.append({
                    "name":"panel:"+u["id"]+":"+str(index),
                    "secret":secret,
                    "backend":"127.0.0.1:%d"%int(u["backend_port"]),
                    "carrier_mode":"https"
                })
    tmp=PROFILES+".tmp"
    with open(tmp,"w",encoding="utf-8") as f:
        json.dump({"profiles":keep},f,ensure_ascii=True,indent=2)
    os.chmod(tmp,0o400)
    c=run("/usr/local/bin/tproxy-server","-config","/etc/tproxy-server/config.json","-profiles-file",tmp,"-check")
    if c.returncode:
        try: os.unlink(tmp)
        except FileNotFoundError: pass
        raise RuntimeError("tproxy-server config check failed: "+(c.stderr or c.stdout)[-2000:])
    os.replace(tmp,PROFILES)

def activate_xray_config(config, caddy_text=None, validation_inbounds=None):
    """Validate both candidates, activate together, restore both on failure."""
    previous=None
    if os.path.exists(XRAY_CONFIG):
        with open(XRAY_CONFIG,"rb") as stream: previous=stream.read()
    with open(CADDYFILE,encoding="utf-8") as stream: old_caddy=stream.read()
    caddy_changed=caddy_text is not None and caddy_text!=old_caddy
    active=run("systemctl","is-active","--quiet",XRAY_SERVICE).returncode==0
    enabled=run("systemctl","is-enabled","--quiet",XRAY_SERVICE).returncode==0
    tmp=os.path.splitext(XRAY_CONFIG)[0]+".tmp.json"
    caddy_tmp=CADDYFILE+".xray-tmp"
    replaced=False
    try:
        candidate=copy.deepcopy(config)
        candidate["inbounds"]=candidate.get("inbounds",[])+list(validation_inbounds or [])
        with open(tmp,"w",encoding="utf-8") as stream: json.dump(candidate,stream,indent=2,allow_nan=False)
        os.chown(tmp,0,grp.getgrnam("xray").gr_gid); os.chmod(tmp,0o640)
        result=run(XRAY_BIN,"run","-test","-config",tmp,timeout=60)
        if result.returncode: raise ValueError("Xray не принял JSON: "+(result.stderr or result.stdout)[-3000:])
        if validation_inbounds:
            with open(tmp,"w",encoding="utf-8") as stream: json.dump(config,stream,indent=2,allow_nan=False)
        if caddy_changed:
            with open(caddy_tmp,"w",encoding="utf-8") as stream: stream.write(caddy_text)
            shutil.copystat(CADDYFILE,caddy_tmp)
            shutil.chown(caddy_tmp,user="root",group="caddy")
            result=run("caddy","validate","--config",caddy_tmp,"--adapter","caddyfile",timeout=30)
            if result.returncode: raise ValueError("Caddy не принял настройки: "+(result.stderr or result.stdout)[-2000:])
        os.replace(tmp,XRAY_CONFIG); replaced=True
        if caddy_changed: os.replace(caddy_tmp,CADDYFILE)
        if config.get("inbounds"):
            run("systemctl","enable",XRAY_SERVICE,check=True)
            run("systemctl","restart",XRAY_SERVICE,check=True,timeout=45)
            for attempt in range(3):
                if run("systemctl","is-active","--quiet",XRAY_SERVICE).returncode:
                    raise RuntimeError("Xray не запустился. Возвращена предыдущая конфигурация.")
                if attempt<2: time.sleep(0.5)
        else: run("systemctl","disable","--now",XRAY_SERVICE,check=True)
        # Some supported Caddy units do not define ExecReload. Let systemd
        # restart those units instead of failing an otherwise valid update.
        if caddy_changed: run("systemctl","reload-or-restart","caddy.service",check=True,timeout=30)
    except Exception:
        if replaced:
            if previous is not None:
                with open(tmp,"wb") as stream: stream.write(previous)
                os.chown(tmp,0,grp.getgrnam("xray").gr_gid); os.chmod(tmp,0o640)
                os.replace(tmp,XRAY_CONFIG)
            else:
                try: os.unlink(XRAY_CONFIG)
                except FileNotFoundError: pass
            if caddy_changed:
                wpp_cdn_doctor.restore_caddyfile(CADDYFILE,old_caddy)
                run("systemctl","reload-or-restart","caddy.service",timeout=30)
            run("systemctl","enable" if enabled else "disable",XRAY_SERVICE)
            result=run("systemctl","restart" if active and previous is not None else "stop",XRAY_SERVICE,timeout=45)
            if result.returncode: raise RuntimeError("Конфигурация восстановлена, но службу Xray необходимо проверить через SSH.")
        raise
    finally:
        for temporary in (tmp,caddy_tmp):
            try: os.unlink(temporary)
            except FileNotFoundError: pass


def sync_xray(d):
    with open(XRAY_PATH_FILE,encoding="utf-8") as f:
        xray_path=f.read().strip()
    if not wpp_cdn.valid_path_root(xray_path):
        raise RuntimeError("Invalid stored VLESS path")
    cascade_state=wpp_cascade.load(CASCADE_STATE)
    vless=wpp_cascade.relay_clients(cascade_state)
    vless_reality=[]
    vless_cdn=[]
    vless_beget=[]
    vless_selectel=[]
    vless_vk=[]
    vless_timeweb=[]
    registry=wpp_connections.ensure(CONNECTIONS,d["users"],persist=False)
    reality_ids=wpp_ip_mode.reality_clients(registry)
    hysteria=wpp_cascade.hysteria_probe_clients(cascade_state,registry)
    advanced_by_bucket={}
    advanced_owner={}
    def remember_advanced(bucket,user):
        connection=wpp_connections.get(registry,str(user.get("connection_id","")))
        value=connection.get("advanced",{}) if isinstance(connection,dict) else {}
        canonical=json.dumps(value,sort_keys=True,separators=(",",":"),ensure_ascii=True)
        if bucket in advanced_by_bucket and advanced_by_bucket[bucket][0]!=canonical:
            first=advanced_owner.get(bucket,"другое подключение")
            current=str(connection.get("name") or user.get("name") or "подключение") if isinstance(connection,dict) else str(user.get("name") or "подключение")
            raise RuntimeError("Подключения «"+first+"» и «"+current+"» используют один Xray inbound, но имеют разные экспертные настройки.")
        advanced_by_bucket[bucket]=(canonical,value)
        advanced_owner[bucket]=str(connection.get("name") or user.get("name") or bucket) if isinstance(connection,dict) else str(user.get("name") or bucket)
    def customize(inbound,bucket,protocol):
        template=next((item for item in registry.get("connections",[]) if wpp_connections._xray_bucket(item)==bucket),{})
        value=advanced_by_bucket.get(bucket,("",template.get("advanced",{})))[1]
        return wpp_connections.apply_server_advanced(inbound,value,protocol)
    for u in d["users"]:
        if not u.get("enabled",True):
            continue
        protocol=u.get("protocol","web")
        if protocol=="vless":
            connection_id=u.get("connection_id")
            if wpp_ip_mode.is_reality(wpp_connections.get(registry,connection_id)):
                if connection_id in reality_ids:
                    for index,secret in enumerate(direct_secrets(u),1):
                        vless_reality.append({"id":secret,"email":"panel:"+u["id"]+":"+str(index),"level":0})
                continue
            profile=u.get("cdn") if isinstance(u.get("cdn"),dict) else {}
            if profile.get("enabled") and profile.get("provider")=="beget":
                target=vless_beget
                bucket="beget"
            elif profile.get("enabled") and profile.get("provider")=="selectel":
                target=vless_selectel
                bucket="selectel"
            elif profile.get("enabled") and profile.get("provider")=="vk":
                target=vless_vk
                bucket="vk"
            elif profile.get("enabled") and profile.get("provider")=="timeweb":
                target=vless_timeweb
                bucket="timeweb"
            elif profile.get("enabled"):
                target=vless_cdn
                bucket="cdn"
            else:
                target=vless
                bucket="direct"
            remember_advanced(bucket,u)
            for index,secret in enumerate(direct_secrets(u),1):
                target.append({"id":secret,"email":"panel:"+u["id"]+":"+str(index),"level":0})
        elif protocol=="hysteria":
            remember_advanced("hysteria",u)
            for index,secret in enumerate(direct_secrets(u),1):
                hysteria.append({"auth":secret,"email":"panel:"+u["id"]+":"+str(index),"level":0})
    inbounds=[]
    vless_reality.extend(wpp_ip_mode.reality_probe_clients(registry))
    if vless_reality:
        reality=wpp_ip_mode.ensure_reality(wpp_ip_mode.host(),xray=XRAY_BIN)
        inbounds.append(wpp_ip_mode.inbound(reality,vless_reality))
    if vless:
        inbounds.append({
            "tag":"vless-xhttp",
            "listen":"127.0.0.1",
            "port":XRAY_VLESS_PORT,
            "protocol":"vless",
            "settings":{"clients":vless,"decryption":"none"},
            "streamSettings":{
                # Xray's JSON stream selector is named "network".
                "network":"xhttp",
                "security":"none",
                "xhttpSettings":wpp_cdn.server_xhttp(wpp_cdn.endpoint_path(xray_path,"direct"))
            },
            "sniffing":{"enabled":True,"destOverride":["http","tls","quic"],"routeOnly":True}
        })
        inbounds[-1]=customize(inbounds[-1],"direct","vless")
    if vless_cdn:
        inbounds.append({
            "tag":"vless-xhttp-cdn",
            "listen":"127.0.0.1",
            "port":XRAY_VLESS_CDN_PORT,
            "protocol":"vless",
            "settings":{"clients":vless_cdn,"decryption":"none"},
            "streamSettings":{
                "network":"xhttp",
                "security":"none",
                "xhttpSettings":wpp_cdn.server_xhttp(wpp_cdn.endpoint_path(xray_path,"cdn"),True)
            },
            "sniffing":{"enabled":True,"destOverride":["http","tls","quic"],"routeOnly":True}
        })
        inbounds[-1]=customize(inbounds[-1],"cdn","vless")
    if vless_beget:
        inbounds.append({
            "tag":"vless-xhttp-beget",
            "listen":"127.0.0.1",
            "port":XRAY_VLESS_BEGET_PORT,
            "protocol":"vless",
            "settings":{"clients":vless_beget,"decryption":"none","encryption":"none"},
            "streamSettings":{
                "network":"xhttp",
                "security":"none",
                "xhttpSettings":wpp_cdn.server_xhttp(wpp_cdn.endpoint_path(xray_path,"beget"),"beget")
            },
            "sniffing":{"enabled":True,"destOverride":["http","tls","quic"],"routeOnly":True}
        })
        inbounds[-1]=customize(inbounds[-1],"beget","vless")
    if vless_selectel:
        inbounds.append({
            "tag":"vless-xhttp-selectel",
            "listen":"127.0.0.1",
            "port":XRAY_VLESS_SELECTEL_PORT,
            "protocol":"vless",
            "settings":{"clients":vless_selectel,"decryption":"none","encryption":"none"},
            "streamSettings":{
                "network":"xhttp",
                "security":"none",
                "xhttpSettings":wpp_cdn.server_xhttp(wpp_cdn.endpoint_path(xray_path,"selectel"),"selectel")
            },
            "sniffing":{"enabled":True,"destOverride":["http","tls","quic"],"routeOnly":True}
        })
        inbounds[-1]=customize(inbounds[-1],"selectel","vless")
    if vless_vk:
        inbounds.append({
            "tag":"vless-xhttp-vk",
            "listen":"127.0.0.1",
            "port":XRAY_VLESS_VK_PORT,
            "protocol":"vless",
            "settings":{"clients":vless_vk,"decryption":"none","encryption":"none"},
            "streamSettings":{
                "network":"xhttp",
                "security":"none",
                "xhttpSettings":wpp_cdn.server_xhttp(wpp_cdn.endpoint_path(xray_path,"vk"),"vk")
            },
            "sniffing":{"enabled":True,"destOverride":["http","tls","quic"],"routeOnly":True}
        })
        inbounds[-1]=customize(inbounds[-1],"vk","vless")
    if vless_timeweb:
        inbounds.append({
            "tag":"vless-xhttp-timeweb",
            "listen":"127.0.0.1",
            "port":XRAY_VLESS_TIMEWEB_PORT,
            "protocol":"vless",
            "settings":{"clients":vless_timeweb,"decryption":"none","encryption":"none"},
            "streamSettings":{
                "network":"xhttp",
                "security":"none",
                "xhttpSettings":wpp_cdn.server_xhttp(wpp_cdn.endpoint_path(xray_path,"timeweb"),"timeweb")
            },
            "sniffing":{"enabled":True,"destOverride":["http","tls","quic"],"routeOnly":True}
        })
        inbounds[-1]=customize(inbounds[-1],"timeweb","vless")
    if hysteria:
        if not (os.path.isfile(XRAY_CERT) and os.path.isfile(XRAY_KEY)):
            raise RuntimeError("TLS certificate for Hysteria 2 is not ready")
        inbounds.append({
            "tag":"hysteria2",
            "listen":"0.0.0.0",
            "port":HYSTERIA_PORT,
            "protocol":"hysteria",
            "settings":{"version":2,"clients":hysteria},
            "streamSettings":{
                "network":"hysteria",
                "security":"tls",
                "tlsSettings":{
                    "alpn":["h3"],
                    "minVersion":"1.3",
                    "certificates":[{"certificateFile":XRAY_CERT,"keyFile":XRAY_KEY}]
                },
                "hysteriaSettings":{"version":2,"udpIdleTimeout":60}
            },
            "sniffing":{"enabled":True,"destOverride":["http","tls","quic"],"routeOnly":True}
        })
        inbounds[-1]=customize(inbounds[-1],"hysteria","hysteria")
    config={
        "log":{"loglevel":"warning"},
        "api":{"tag":"api","listen":XRAY_API,"services":["StatsService"]},
        "stats":{},
        # The panel reads per-user counters only. Inbound-wide counters add
        # accounting work inside Xray without being displayed anywhere.
        "policy":{"levels":{"0":{"statsUserUplink":True,"statsUserDownlink":True}}},
        "inbounds":inbounds,
        "outbounds":[{"tag":"direct","protocol":"freedom"}]
    }
    config=wpp_cascade.overlay(config,cascade_state,registry,d["users"],direct_secrets)
    direct_connection=next((item for item in registry["connections"] if wpp_connections._xray_bucket(item)=="direct"),{})
    wpp_cascade.check_relay_listener(config,cascade_state,wpp_connections.inbound_tag(direct_connection) if direct_connection else "vless-xhttp")
    with open(CADDYFILE,encoding="utf-8") as stream: caddy_text=stream.read()
    caddy_text=wpp_cdn_doctor.connection_routes(caddy_text,xray_path,registry)
    inactive=[]
    active_tags={item.get("tag") for item in inbounds}
    for item in registry.get("connections",[]):
        override=item.get("advanced",{}).get("inbound")
        if override and override.get("tag") not in active_tags:
            inactive.append(copy.deepcopy(override))
            inactive[-1].setdefault("settings",{})["clients"]=[]
            active_tags.add(override.get("tag"))
    activate_xray_config(config,caddy_text,inactive)

def _load_traffic():
    try:
        with open(TRAFFIC_FILE,encoding="utf-8") as f:
            value=json.load(f)
            return value if isinstance(value,dict) else {}
    except Exception:
        return {}

def _save_traffic(value):
    os.makedirs(os.path.dirname(TRAFFIC_FILE),mode=0o700,exist_ok=True)
    tmp=TRAFFIC_FILE+".tmp"
    with open(tmp,"w",encoding="utf-8") as f:
        json.dump(value,f,ensure_ascii=True,separators=(",",":"))
        f.write("\n")
    os.chmod(tmp,0o600)
    os.replace(tmp,TRAFFIC_FILE)

def _nft_traffic():
    result={}
    p=run("nft","-j","list","table","inet","web_proxy_panel",timeout=10)
    if p.returncode: return result
    try: doc=json.loads(p.stdout)
    except Exception: return result
    for item in doc.get("nftables",[]):
        rule=item.get("rule",{})
        comment=str(rule.get("comment", ""))
        m=re.fullmatch(r"wpp:([A-Za-z0-9_-]+):(up|down)",comment)
        if not m: continue
        count=0
        for expr in rule.get("expr",[]):
            if "counter" in expr:
                count=int(expr["counter"].get("bytes",0)); break
        result.setdefault(m.group(1),{"up":0,"down":0})[m.group(2)]=count
    return result

def _xray_traffic():
    result={}
    p=run(XRAY_BIN,"api","statsquery","--server="+XRAY_API,timeout=15)
    if p.returncode: return result
    try:
        start=p.stdout.find("{")
        doc=json.loads(p.stdout[start:])
    except Exception:
        return result
    for stat in doc.get("stat",[]):
        m=re.fullmatch(r"user>>>panel:([a-f0-9]+)(?::\d+)?>>>traffic>>>(uplink|downlink)",str(stat.get("name","")))
        if not m: continue
        key="up" if m.group(2)=="uplink" else "down"
        bucket=result.setdefault(m.group(1),{"up":0,"down":0})
        bucket[key]+=int(stat.get("value",0))
    return result

def _collect_traffic_unlocked(d=None):
    d=d or load()
    now=int(time.time())
    current=_nft_traffic()
    if any(u.get("enabled",True) and u.get("protocol") in ("vless","hysteria")
           for u in d.get("users",[])):
        current.update(_xray_traffic())
    current.update(wpp_awg.traffic(d.get("users",[])))
    state=_load_traffic()
    targets={"primary":{"protocol":"web","enabled":True}}
    targets.update({u["id"]:u for u in d.get("users",[])})
    connection_registry=wpp_connections.ensure(CONNECTIONS,d.get("users",[]),persist=False)
    enabled_extra_connections={str(item.get("id","")) for item in connection_registry.get("connections",[])
        if item.get("enabled",True) and item.get("protocol") in wpp_extra_protocols.PROTOCOLS}
    def target_unit(uid,u):
        protocol=u.get("protocol","web")
        if uid=="primary": return "mtproxy.service"
        if protocol in ("web","mtproto"): return "web-proxy-user-"+uid+".service"
        if protocol in ("vless","hysteria"): return XRAY_SERVICE
        if protocol in wpp_awg.PROTOCOLS: return wpp_awg.service_for(u)
        if protocol in wpp_extra_protocols.PROTOCOLS:
            return wpp_extra_protocols.service_for(u) if str(u.get("connection_id","")) in enabled_extra_connections else ""
        return ""
    unit_by_uid={uid:target_unit(uid,u) for uid,u in targets.items()}
    units=sorted({unit for unit in unit_by_uid.values() if unit})
    service_states={}
    if units:
        # One systemctl process for all profiles instead of one process per
        # profile. Large installations previously caused continuous CPU churn.
        status=run("systemctl","is-active",*units,timeout=10)
        values=[line.strip()=="active" for line in status.stdout.splitlines()]
        service_states={unit:(values[index] if index<len(values) else False)
                        for index,unit in enumerate(units)}
    for uid,u in targets.items():
        raw=current.get(uid)
        entry=state.setdefault(uid,{"up":0,"down":0,"raw_up":0,"raw_down":0,"last_change":0})
        changed=False
        for direction in ("up","down"):
            # A missing API/counter sample is not a reset to zero. Keeping the
            # baseline prevents counting all historical bytes again next time.
            if raw is None: continue
            value=max(0,int(raw.get(direction,0)))
            previous=max(0,int(entry.get("raw_"+direction,0)))
            delta=value-previous if value>=previous else value
            if delta>0:
                entry[direction]=max(0,int(entry.get(direction,0)))+delta
                changed=True
            entry["raw_"+direction]=value
        if changed: entry["last_change"]=now
        protocol=u.get("protocol","web")
        unit=unit_by_uid[uid]
        entry["service_active"]=service_states.get(unit,False) and u.get("enabled",True)
        if raw is not None: entry["updated_at"]=now
        entry["protocol"]=protocol
    _save_traffic(state)
    return state

def collect_traffic(d=None):
    os.makedirs(os.path.dirname(TRAFFIC_LOCK),mode=0o700,exist_ok=True)
    with open(TRAFFIC_LOCK,"a+",encoding="ascii") as lock:
        os.chmod(TRAFFIC_LOCK,0o600)
        fcntl.flock(lock.fileno(),fcntl.LOCK_EX)
        return _collect_traffic_unlocked(d)

def enforce_traffic_limits(state):
    before=load();after=wpp_access.enforce(before,state)
    if after==before:return []
    runtime_changed={u['id']:u.get('enabled',True) for u in before['users']}!={u['id']:u.get('enabled',True) for u in after['users']}
    try:
        if runtime_changed:apply(after,False,before)
        save(after)
    except Exception:
        if runtime_changed:
            try:apply(before,False,after)
            except Exception:pass
        raise
    return [u['id'] for u in after['users'] if not u.get('enabled',True)]


def remove_old_units(d):
    keep={"web-proxy-user-"+u["id"]+".service" for u in d["users"] if u.get("enabled",True) and u.get("protocol","web") in ("web","mtproto")}
    for name in os.listdir(UNIT_DIR):
        if name.startswith("web-proxy-user-") and name.endswith(".service") and name not in keep:
            run("systemctl","disable","--now",name,check=False)
            try: os.remove(os.path.join(UNIT_DIR,name))
            except FileNotFoundError: pass

def enabled_direct_proxy_users(d):
    return [u for u in d.get("users",[]) if u.get("enabled",True)
            and u.get("protocol","web") in ("web","mtproto")]

def mtproxy_economy_state(d=None):
    d=load() if d is None else d
    users=enabled_direct_proxy_users(d)
    economy=os.path.exists(MTPROXY_ECONOMY)
    return {"ok":True,"enabled":economy,"direct_users":len(users),
            "mtproxy_active":run("systemctl","is-active","--quiet","mtproxy.service").returncode==0,
            "relay_active":run("systemctl","is-active","--quiet","tproxy-server.service").returncode==0}

def set_mtproxy_economy(request):
    enabled=request.get("enabled") is True
    d=load()
    users=enabled_direct_proxy_users(d)
    if enabled and users:
        raise ValueError("Сначала выключите WEB Proxy и MTProto у клиентов. Активных подключений: "+str(len(users))+".")
    if enabled:
        atomic_text(MTPROXY_ECONOMY,"enabled\n",0o600)
        run("systemctl","disable","--now","tproxy-server.service",check=False)
        run("systemctl","disable","--now","mtproxy.service",check=False)
    else:
        try: os.unlink(MTPROXY_ECONOMY)
        except FileNotFoundError: pass
        run("systemctl","enable","--now","mtproxy.service",check=True)
        run("systemctl","enable","--now","tproxy-server.service",check=True)
    return mtproxy_economy_state(d)

def wake_primary_proxy_if_needed(d):
    # Creating or enabling a WEB Proxy/MTProto client must never leave it behind
    # a sleeping primary service. This makes economy mode self-disabling.
    if enabled_direct_proxy_users(d) and os.path.exists(MTPROXY_ECONOMY):
        os.unlink(MTPROXY_ECONOMY)
        run("systemctl","enable","--now","mtproxy.service",check=True)
        run("systemctl","enable","--now","tproxy-server.service",check=True)

def apply(d,restart=True,previous=None):
    with open(PROFILES,encoding="utf-8") as f:
        old_profiles=f.read()
    if os.path.exists(XRAY_CONFIG):
        with open(XRAY_CONFIG,encoding="utf-8") as f:
            old_xray=f.read()
    else:
        old_xray=None
    with open(CADDYFILE,encoding="utf-8") as f:
        old_caddy=f.read()
    old_users=copy.deepcopy(previous) if previous is not None else load()
    force=previous is None
    old_by_id={u.get("id"):u for u in old_users.get("users",[])}
    new_by_id={u.get("id"):u for u in d.get("users",[])}
    changed_ids={uid for uid in set(old_by_id)|set(new_by_id) if old_by_id.get(uid)!=new_by_id.get(uid)}
    def protocol_changed(*protocols):
        return force or any((old_by_id.get(uid) or new_by_id.get(uid) or {}).get("protocol","web") in protocols for uid in changed_ids)
    direct_changed=protocol_changed("web","mtproto")
    web_changed=protocol_changed("web")
    xray_changed=protocol_changed("vless","hysteria")
    awg_changed=protocol_changed(*wpp_awg.PROTOCOLS)
    extra_changed=protocol_changed(*wpp_extra_protocols.PROTOCOLS)
    try:
        wake_primary_proxy_if_needed(d)
        for u in d["users"]:
            if u.get("enabled",True): write_unit(u)
        remove_old_units(d)
        if web_changed: sync_profiles(d)
        sync_firewall(d)
        if direct_changed: run("systemctl","daemon-reload",check=True)
        if xray_changed: sync_xray(d)
        if awg_changed: wpp_awg.sync(d["users"])
        if extra_changed:
            registry=wpp_connections.ensure(CONNECTIONS,d["users"],persist=False)
            wpp_extra_protocols.sync(d["users"],registry.get("connections",[]),os.environ.get("WEBPROXY_DOMAIN","") or os.environ.get("TPROXY_HOSTNAME","") or "localhost",XRAY_CERT,XRAY_KEY)
        if restart:
            for u in d["users"]:
                if (u.get("id") in changed_ids or force) and u.get("enabled",True) and u.get("protocol","web") in ("web","mtproto"):
                    unit="web-proxy-user-"+u["id"]+".service"
                    run("systemctl","enable",unit,check=True)
                    run("systemctl","restart",unit,check=True)
                    if run("systemctl","is-active","--quiet",unit).returncode:
                        st=run("systemctl","status",unit,"--no-pager","--full")
                        log=run("journalctl","-u",unit,"-n","30","--no-pager")
                        detail=((st.stdout or st.stderr)+"\n"+(log.stdout or log.stderr))[-3500:]
                        raise RuntimeError("User MTProxy failed: "+detail)
                    # Verify the actual WEB backend listener on its loopback port.
                    chk=run("bash","-lc",f"ss -lnt | grep -Eq ':{int(u['backend_port'])}\\b'")
                    if chk.returncode:
                        st=run("systemctl","status",unit,"--no-pager","--full")
                        raise RuntimeError("User MTProxy is active but backend port is not listening: "+(st.stdout or st.stderr)[-2000:])
            if web_changed and not os.path.exists(MTPROXY_ECONOMY):
                run("systemctl","restart","tproxy-server.service",check=True)
    except Exception:
        with open(PROFILES,"w",encoding="utf-8") as f: f.write(old_profiles)
        os.chmod(PROFILES,0o400)
        save(old_users)
        if old_xray is None:
            try: os.unlink(XRAY_CONFIG)
            except FileNotFoundError: pass
        else:
            with open(XRAY_CONFIG,"w",encoding="utf-8") as f: f.write(old_xray)
            os.chmod(XRAY_CONFIG,0o640)
        if old_xray is None:
            run("systemctl","disable","--now",XRAY_SERVICE,check=False)
        else:
            run("systemctl","restart",XRAY_SERVICE,check=False)
        with open(CADDYFILE,"w",encoding="utf-8") as f: f.write(old_caddy)
        try: shutil.chown(CADDYFILE,user="root",group="caddy")
        except Exception: pass
        os.chmod(CADDYFILE,0o640)
        run("systemctl","reload-or-restart","caddy.service",check=False)
        try:
            sync_firewall(old_users)
            if awg_changed: wpp_awg.sync(old_users.get("users",[]))
            if extra_changed:
                registry=wpp_connections.ensure(CONNECTIONS,old_users.get("users",[]),persist=False)
                wpp_extra_protocols.sync(old_users.get("users",[]),registry.get("connections",[]),os.environ.get("WEBPROXY_DOMAIN","") or os.environ.get("TPROXY_HOSTNAME","") or "localhost",XRAY_CERT,XRAY_KEY)
        except Exception:
            pass
        raise

def add(protocol,name,requested_port=None,device_count=1,options=None):
    device_count=direct_key_count(device_count,protocol)
    d=load()
    before=copy.deepcopy(d)
    options=options or {}
    # A failed request from an older manager can leave a systemd unit in an
    # auto-restart loop even though it is absent from users.json. Remove such
    # orphan units before choosing ports for the next user.
    remove_old_units(d)
    run("systemctl","daemon-reload",check=True)
    if protocol not in ("web","mtproto","vless","hysteria",*wpp_awg.PROTOCOLS,*wpp_extra_protocols.PROTOCOLS):
        raise RuntimeError("Unknown proxy protocol")
    if wpp_ip_mode.ip_mode() and protocol=="naive":
        raise ValueError("NaiveProxy требует свой домен.")
    if sum(not u.get("subscription_id") for u in d["users"])>=MAX_USERS:
        raise RuntimeError("Maximum panel users reached")
    if protocol in (*wpp_awg.PROTOCOLS,*wpp_extra_protocols.PROTOCOLS) and device_count != 1:
        raise ValueError("Для этого протокола один профиль предназначен для одного устройства.")
    try: traffic_limit_gb=float(str(options.get("traffic_limit_gb",0) or 0).replace(",","."))
    except (TypeError,ValueError): raise ValueError("Лимит трафика должен быть числом.")
    if traffic_limit_gb<0 or traffic_limit_gb>100000:
        raise ValueError("Лимит трафика должен быть от 0 до 100000 ГБ.")
    if protocol in wpp_extra_protocols.PROTOCOLS:
        # These listeners are shared by every credential on the selected
        # connection, so nft cannot safely attribute bytes to one client.
        traffic_limit_gb=0
    u={"id":secrets.token_hex(8),"name":name.strip(),"protocol":protocol,"enabled":True,"created_at":int(time.time()),
       "max_devices":device_count,"traffic_limit_bytes":int(traffic_limit_gb*1024**3)}
    wpp_access.update(u,options,{"up":0,"down":0},[protocol])
    connection_id=str(options.get("connection_id","")).strip()
    if connection_id:
        if not re.fullmatch(r"[a-z0-9][a-z0-9_-]{2,63}",connection_id): raise ValueError("Некорректное подключение.")
        if protocol in wpp_awg.PROTOCOLS and (any(
                other.get("protocol") in wpp_awg.PROTOCOLS and other.get("connection_id")==connection_id
                for other in d["users"]) or any(spec.get("id")==connection_id for sub in d["subscriptions"]
                for spec in sub.get("connections",[]) if isinstance(spec,dict))):
            raise ValueError("Это AWG-подключение уже занято другим пользователем. Создайте или скопируйте отдельное AWG-подключение.")
        u["connection_id"]=connection_id
    if protocol in ("web","mtproto"):
        port,stats=alloc_ports(d,requested_port if protocol=="mtproto" else None)
        device_secrets=[secrets.token_hex(16) for _ in range(device_count)]
        u.update({"secret":device_secrets[0],"backend_port":port,"stats_port":stats,"device_secrets":device_secrets})
    elif protocol=="vless":
        device_secrets=[str(uuid.uuid4()) for _ in range(device_count)]
        u.update({"secret":device_secrets[0],"device_secrets":device_secrets,"backend_port":443})
        if wpp_ip_mode.ip_mode():
            if str(options.get("vless_route","direct"))=="cdn":
                raise ValueError("CDN требует свой домен.")
            u.setdefault("connection_id","vless-direct")
        cdn_profile=wpp_cdn.profile_from_request(options)
        if cdn_profile is not None:
            u["cdn"]=cdn_profile
    elif protocol=="hysteria":
        device_secrets=[str(uuid.uuid4()) for _ in range(device_count)]
        u.update({"secret":device_secrets[0],"device_secrets":device_secrets,"backend_port":HYSTERIA_PORT})
        tls=run(XRAY_TLS_SYNC)
        if tls.returncode:
            raise RuntimeError("Hysteria 2 TLS certificate is not ready: "+(tls.stderr or tls.stdout)[-1500:])
    elif protocol in wpp_awg.PROTOCOLS:
        u.update(wpp_awg.new_user(protocol,d["users"],u["id"],requested_port))
    elif protocol in wpp_extra_protocols.PROTOCOLS:
        if not connection_id: raise ValueError("Выберите подключение Naive/Mieru.")
        registry=wpp_connections.ensure(CONNECTIONS,d["users"],persist=False)
        connection=wpp_connections.get(registry,connection_id)
        if not connection or connection.get("protocol")!=protocol: raise ValueError("Подключение не найдено.")
        connection_port=int(connection["config"]["port"])
        if not any(other.get("connection_id")==connection_id for other in d["users"]) and port_in_use(connection_port):
            raise ValueError("Порт %d уже занят другим сервисом. Измените порт подключения."%connection_port)
        u.update(wpp_extra_protocols.new_user(protocol,u["id"]))
        u["backend_port"]=connection_port
        u["transport"]=str(connection["config"].get("transport","TCP")).upper()
    d["users"].append(u)
    save(d)
    try:
        apply(d,True,before)
    except Exception:
        # Re-apply the saved state so that a failed new unit is stopped and
        # deleted. Without this rollback a restart loop holds the same port
        # and every following attempt to create a user fails as well.
        save(before)
        try: apply(before,True,d)
        except Exception: pass
        raise
    print(json.dumps(u,ensure_ascii=True))

def add_json(request):
    if not isinstance(request,dict): raise ValueError("Некорректный запрос.")
    protocol=str(request.get("protocol",""))
    name=str(request.get("name","")).strip()
    if not name or len(name)>80 or any(ord(c)<32 for c in name):
        raise ValueError("Укажите имя длиной от 1 до 80 символов.")
    add(protocol,name,request.get("port"),request.get("devices",1),request)

def federation_sync(request):
    external_id=str(request.get("external_id", ""))
    name=str(request.get("name", "")).strip()
    protocols=request.get("protocols", [])
    if not re.fullmatch(r"[a-f0-9]{32,64}",external_id):
        raise ValueError("Invalid federation id")
    if not name or len(name)>80 or any(ord(c)<32 for c in name):
        raise ValueError("Invalid federation profile name")
    if not isinstance(protocols,list) or not protocols or any(p not in ("vless","hysteria") for p in protocols):
        raise ValueError("Federation supports VLESS and Hysteria2")
    protocols=list(dict.fromkeys(protocols))
    before=load(); d=copy.deepcopy(before)
    d["users"]=[u for u in d["users"] if u.get("federation_id")!=external_id or u.get("protocol") in protocols]
    for user in d["users"]:
        if user.get("federation_id")==external_id:
            user["name"]=name+" · "+("VLESS" if user["protocol"]=="vless" else "Hysteria2")
            user["enabled"]=True
    for protocol in protocols:
        if any(u.get("federation_id")==external_id and u.get("protocol")==protocol for u in d["users"]):
            continue
        if protocol=="hysteria":
            tls=run(XRAY_TLS_SYNC)
            if tls.returncode: raise RuntimeError("Hysteria2 TLS certificate is not ready")
        d["users"].append({"id":secrets.token_hex(8),"name":name+" · "+("VLESS" if protocol=="vless" else "Hysteria2"),
            "protocol":protocol,"enabled":True,"secret":str(uuid.uuid4()),
            "backend_port":443 if protocol=="vless" else HYSTERIA_PORT,
            "federation_id":external_id,"created_at":int(time.time())})
    save(d)
    try: apply(d,True,before)
    except Exception:
        save(before)
        try: apply(before,True,d)
        except Exception: pass
        raise
    print(json.dumps({"ok":True,"profiles":[u for u in d["users"] if u.get("federation_id")==external_id]},ensure_ascii=True))

def federation_delete(external_id):
    if not re.fullmatch(r"[a-f0-9]{32,64}",external_id): raise ValueError("Invalid federation id")
    before=load(); d=copy.deepcopy(before)
    d["users"]=[u for u in d["users"] if u.get("federation_id")!=external_id]
    if d==before:
        print(json.dumps({"ok":True,"deleted":False})); return
    save(d)
    try: apply(d,True,before)
    except Exception:
        save(before)
        try: apply(before,True,d)
        except Exception: pass
        raise
    print(json.dumps({"ok":True,"deleted":True}))

def federation_purge():
    before=load(); d=copy.deepcopy(before)
    removed=sum(1 for u in d["users"] if u.get("federation_id"))
    d["users"]=[u for u in d["users"] if not u.get("federation_id")]
    if not removed:
        print(json.dumps({"ok":True,"deleted":0})); return
    save(d)
    try: apply(d,True,before)
    except Exception:
        save(before)
        try: apply(before,True,d)
        except Exception: pass
        raise
    print(json.dumps({"ok":True,"deleted":removed}))

def delete(uid):
    before=load()
    if any(u.get("id")==uid and u.get("subscription_id") for u in before["users"]):
        raise RuntimeError("Управляйте этим профилем через вкладку Подписки.")
    try: collect_traffic(before)
    except Exception: pass
    d=copy.deepcopy(before)
    if not any(u.get("id")==uid for u in d["users"]):
        # Deletion may be repeated after a browser refresh or after a prior
        # successful request.  Treat that situation as an already-completed
        # deletion instead of returning a traceback to the panel.
        return False
    d["users"]=[u for u in d["users"] if u.get("id")!=uid]
    save(d)
    try:
        apply(d,True,before)
    except Exception:
        save(before)
        try: apply(before,True,d)
        except Exception: pass
        raise
    return True

def edit_user(uid,enabled=None,name=None,policy=None):
    before=load()
    target=next((u for u in before['users'] if u['id']==uid),None)
    if uid=='primary' or target is None or target.get('subscription_id'):
        raise ValueError('Отдельный пользователь не найден или недоступен для изменения.')
    if enabled is not None and not isinstance(enabled,bool): raise ValueError('Некорректное состояние доступа.')
    if name is not None and (not name.strip() or len(name.strip())>80 or any(ord(c)<32 for c in name)):
        raise ValueError('Имя должно содержать от 1 до 80 символов.')
    after=copy.deepcopy(before)
    user=next(u for u in after['users'] if u['id']==uid)
    traffic_state=collect_traffic(before) if policy else _load_traffic()
    total=wpp_access.totals([uid],traffic_state)
    if enabled is not None:wpp_access.set_enabled(user,enabled,total)
    if policy:wpp_access.update(user,policy,total,[user.get('protocol','web')])
    if name is not None: user['name']=name.strip()
    if after==before: return
    runtime_changed=user.get('enabled',True)!=target.get('enabled',True)
    if runtime_changed: collect_traffic(before)
    try:
        if runtime_changed:apply(after,False,before)
        save(after)
    except Exception:
        if runtime_changed:
            try:apply(before,False,after)
            except Exception:raise RuntimeError('Не удалось восстановить службы. Проверьте VPS через SSH.')
        raise


def direct_key_count(value, protocol):
    # Stock MTProxy supports only 16 -S secrets per process.
    maximum = 16 if protocol in ("web", "mtproto") else 20
    raw = str(value).strip()
    if not re.fullmatch(r"[0-9]{1,2}", raw) or not 1 <= int(raw) <= maximum:
        raise ValueError(f"Укажите количество ключей от 1 до {maximum}.")
    return int(raw)


def direct_key_owner(data, uid):
    target = next((u for u in data["users"] if u.get("id") == uid), None)
    if uid == "primary" or target is None or target.get("subscription_id") or target.get("federation_id"):
        raise ValueError("Отдельный клиент не найден или недоступен для изменения.")
    return target


def edit_direct_key_count(uid, requested_count, current_count):
    before = load()
    target = direct_key_owner(before, uid)
    protocol = target.get("protocol", "web")
    if protocol not in ("web", "mtproto", "vless", "hysteria"):
        raise ValueError("У этого подключения один ключ или профиль на клиента.")
    count = direct_key_count(requested_count,protocol)
    current = direct_secrets(target)
    if count == len(current):
        return
    if str(current_count) != str(len(current)):
        raise ValueError("Количество ключей уже изменилось. Обновите список клиентов и повторите попытку.")

    keys = current[:count]
    for _ in range(len(keys), count):
        keys.append(secrets.token_hex(16) if protocol in ("web", "mtproto") else str(uuid.uuid4()))
    save_direct_keys(before, uid, keys)


def web_key_owner(data, uid):
    target = direct_key_owner(data, uid)
    if target.get("protocol", "web") != "web":
        raise ValueError("Эта операция доступна только для отдельных ключей WEB Proxy.")
    return target


def web_key_name(value):
    if not isinstance(value, str):
        raise ValueError("Некорректное имя ключа.")
    name = value.strip()
    if len(name) > 40 or any(ord(c) < 32 or 127 <= ord(c) <= 159 for c in name):
        raise ValueError("Имя ключа должно содержать до 40 символов без управляющих знаков.")
    return name


def web_key_names(user):
    names = user.get("web_key_names")
    return names.copy() if isinstance(names, dict) else {}


def rename_web_key(uid, key_id, value):
    name = web_key_name(value)
    data = load()
    target = web_key_owner(data, uid)
    if not any(hashlib.sha256(key.encode()).hexdigest() == key_id for key in direct_secrets(target)):
        raise ValueError("Ключ уже отозван или заменён. Обновите список клиентов.")
    names = web_key_names(target)
    if names.get(key_id, "") == name:
        return
    if name:
        names[key_id] = name
    else:
        names.pop(key_id, None)
    if names:
        target["web_key_names"] = names
    else:
        target.pop("web_key_names", None)
    save(data)


def add_web_key(uid, current_count, value):
    name = web_key_name(value)
    before = load()
    target = web_key_owner(before, uid)
    current = direct_secrets(target)
    if str(current_count) != str(len(current)):
        raise ValueError("Количество ключей уже изменилось. Обновите список клиентов и повторите попытку.")
    direct_key_count(len(current) + 1, "web")
    key = secrets.token_hex(16)
    names = web_key_names(target)
    if name:
        names[hashlib.sha256(key.encode()).hexdigest()] = name
    save_direct_keys(before, uid, current + [key], names)


def revoke_web_key(uid, key_id):
    if not isinstance(key_id,str) or not re.fullmatch(r"[0-9a-f]{64}",key_id):
        raise ValueError("Некорректный идентификатор ключа.")
    before = load()
    target = web_key_owner(before, uid)
    current = direct_secrets(target)
    remaining = [key for key in current if hashlib.sha256(key.encode()).hexdigest() != key_id]
    if len(remaining) == len(current):
        raise ValueError("Ключ уже отозван или заменён. Обновите список клиентов.")
    if not remaining:
        raise ValueError("Последний ключ можно отозвать, отключив или удалив подключение.")
    save_direct_keys(before, uid, remaining)


def save_direct_keys(before, uid, keys, key_names=None):
    after = copy.deepcopy(before)
    user = next(u for u in after["users"] if u["id"] == uid)
    user.update(secret=keys[0], device_secrets=keys, max_devices=len(keys))
    if user.get("protocol", "web") == "web":
        names = web_key_names(user) if key_names is None else key_names
        user.pop("web_key_names", None)
        current_ids = {hashlib.sha256(key.encode()).hexdigest() for key in keys}
        retained = {key_id: name for key_id, name in names.items() if key_id in current_ids}
        if retained:
            user["web_key_names"] = retained
    if not user.get("enabled", True):
        save(after)
        return

    collect_traffic(before)
    save(after)
    try:
        apply(after, True, before)
    except Exception:
        save(before)
        try:
            apply(before, True, after)
        except Exception:
            raise RuntimeError("Не удалось восстановить службы. Проверьте VPS через SSH.")
        raise


def edit_primary_secret(secret):
    secret=normalize_proxy_secret(secret)
    with open(PRIMARY_SECRET,encoding="ascii") as f: old_secret=f.read().strip()
    if secret==old_secret: return
    d=load()
    if any(secret in (mtproto_secrets(u) if u.get("protocol")=="mtproto" else [normalize_proxy_secret(u.get("secret",""))])
           for u in d["users"] if u.get("protocol","web") in ("web","mtproto")):
        raise ValueError("Этот секрет уже используется другим подключением.")
    with open(PROFILES,encoding="utf-8") as f: old_profiles=f.read()
    with open(MT_ENV,encoding="utf-8") as f: old_env=f.read()
    profiles=json.loads(old_profiles)
    candidates=[p for p in profiles.get("profiles",[]) if not str(p.get("name","")).startswith("panel:")]
    target=next((p for p in candidates if p.get("name")=="default"),None)
    if target is None:
        target=next((p for p in candidates if str(p.get("backend",""))=="127.0.0.1:2398"),None)
    if target is None:
        raise RuntimeError("Основной профиль WEB Proxy не найден.")
    target["secret"]=secret
    new_profiles=json.dumps(profiles,ensure_ascii=True,indent=2)+"\n"
    if re.search(r"(?m)^MTPROXY_SECRET=.*$",old_env):
        new_env=re.sub(r"(?m)^MTPROXY_SECRET=.*$","MTPROXY_SECRET="+secret,old_env)
    else:
        new_env="MTPROXY_SECRET="+secret+"\n"+old_env
    check_path=PROFILES+".check"
    try:
        atomic_text(check_path,new_profiles,0o400,"tproxy")
        checked=run("/usr/local/bin/tproxy-server","-config","/etc/tproxy-server/config.json",
                    "-profiles-file",check_path,"-check")
        if checked.returncode:
            raise RuntimeError("Новый секрет отклонён relay: "+(checked.stderr or checked.stdout)[-1200:])
        os.unlink(check_path)
        atomic_text(PRIMARY_SECRET,secret+"\n",0o600)
        atomic_text(PROFILES,new_profiles,0o400,"tproxy")
        atomic_text(MT_ENV,new_env,0o640,"mtproxy")
        try: os.unlink(MTPROXY_ECONOMY)
        except FileNotFoundError: pass
        run("systemctl","enable","mtproxy.service","tproxy-server.service",check=True)
        run("systemctl","restart","mtproxy.service",check=True)
        run("systemctl","restart","tproxy-server.service",check=True)
        for service in ("mtproxy.service","tproxy-server.service"):
            if run("systemctl","is-active","--quiet",service).returncode:
                raise RuntimeError(service+" не запустилась после смены секрета.")
    except Exception:
        try: os.unlink(check_path)
        except FileNotFoundError: pass
        atomic_text(PRIMARY_SECRET,old_secret+"\n",0o600)
        atomic_text(PROFILES,old_profiles,0o400,"tproxy")
        atomic_text(MT_ENV,old_env,0o640,"mtproxy")
        run("systemctl","restart","mtproxy.service",check=False)
        run("systemctl","restart","tproxy-server.service",check=False)
        raise

def edit_direct_secret(uid,secret):
    before=load()
    target=next((u for u in before["users"] if u.get("id")==uid),None)
    if target is None or target.get("subscription_id") or target.get("protocol","web") != "mtproto":
        raise ValueError("Секрет можно изменить только у отдельного подключения MTProto.")
    secret=normalize_proxy_secret(secret)
    with open(PRIMARY_SECRET,encoding="ascii") as f: primary=normalize_proxy_secret(f.read())
    occupied=set()
    for other in before["users"]:
        if other.get("id")==uid or other.get("protocol","web") not in ("web","mtproto"): continue
        occupied.update(mtproto_secrets(other) if other.get("protocol")=="mtproto" else [normalize_proxy_secret(other.get("secret",""))])
    occupied.update(mtproto_secrets(target)[1:])
    if secret==primary or secret in occupied:
        raise ValueError("Этот секрет уже используется другим подключением.")
    if secret==normalize_proxy_secret(target.get("secret","")): return
    after=copy.deepcopy(before)
    edited=next(u for u in after["users"] if u.get("id")==uid)
    edited["secret"]=secret
    if edited.get("protocol")=="mtproto":
        current=mtproto_secrets(edited)
        current[0]=secret
        edited["device_secrets"]=current
        edited["max_devices"]=len(current)
    collect_traffic(before)
    save(after)
    try:
        apply(after,True,before)
    except Exception:
        save(before)
        try: apply(before,True,after)
        except Exception: raise RuntimeError("Не удалось восстановить службы. Проверьте VPS через SSH.")
        raise

def set_secret(request):
    if not isinstance(request,dict): raise ValueError("Некорректный запрос.")
    uid=str(request.get("id",""))
    if uid=="primary": edit_primary_secret(request.get("secret",""))
    elif re.fullmatch(r"[a-f0-9]{16}",uid): edit_direct_secret(uid,request.get("secret",""))
    else: raise ValueError("Подключение не найдено.")
    print(json.dumps({"ok":True}))

def init():
    d=load()
    wpp_awg.upgrade_users(d["users"])
    registry=wpp_connections.ensure(CONNECTIONS,d["users"])
    wpp_connections.sync_subscriptions(registry,d.get("subscriptions",[]))
    save(d)
    for u in d["users"]:
        if u.get("enabled",True): write_unit(u)
    remove_old_units(d)
    sync_profiles(d)
    sync_firewall(d)
    run("systemctl","daemon-reload",check=True)
    sync_xray(d)
    wpp_awg.sync(d["users"])
    wpp_extra_protocols.sync(d["users"],registry.get("connections",[]),os.environ.get("WEBPROXY_DOMAIN","") or os.environ.get("TPROXY_HOSTNAME","") or "localhost",XRAY_CERT,XRAY_KEY)
    collect_traffic(d)

def refresh_connections():
    before=load(); d=copy.deepcopy(before)
    registry=wpp_connections.ensure(CONNECTIONS,d["users"])
    transport_changed=wpp_connections.sync_users(registry,d["users"])
    subscriptions_changed=wpp_connections.sync_subscriptions(registry,d.get("subscriptions",[]))
    if transport_changed or subscriptions_changed or d["users"]!=before["users"]:
        save(d)
        try: apply(d,True,before)
        except Exception:
            save(before)
            try: apply(before,True,d)
            except Exception: pass
            raise
    # Connection enable/disable may not mutate a user record, but it must
    # still start or stop its dedicated Naive/Mieru listener immediately.
    if not (transport_changed or subscriptions_changed or d["users"]!=before["users"]):
        sync_xray(d)
    wpp_extra_protocols.sync(d["users"],registry.get("connections",[]),os.environ.get("WEBPROXY_DOMAIN","") or os.environ.get("TPROXY_HOSTNAME","") or "localhost",XRAY_CERT,XRAY_KEY)
    sync_firewall(d)
    print(json.dumps({"ok":True},ensure_ascii=True))

def delete_connection(request):
    if not isinstance(request,dict): raise ValueError("Некорректный запрос.")
    cid=str(request.get("id","")).strip()
    before=load(); after=copy.deepcopy(before)
    previous_registry=wpp_connections.load(CONNECTIONS)
    try:
        result=wpp_connections.remove(CONNECTIONS,cid,after["users"],after.get("subscriptions",[]))
        collect_traffic(before)
        apply(after,True,before)
        save(after)
    except Exception:
        wpp_connections.save(CONNECTIONS,previous_registry)
        save(before)
        try: apply(before,True,after)
        except Exception: pass
        raise
    if os.path.exists(CASCADE_STATE): result["cleanup_pending"]=cascade_controller().detach(cid)
    if os.path.exists(SSH_CASCADE_STATE): result["cleanup_pending"]=ssh_cascade_controller().detach(cid) or result.get("cleanup_pending",False)
    print(json.dumps(result,ensure_ascii=True))

def cascade_domain():
    value=os.environ.get("WEBPROXY_DOMAIN","") or os.environ.get("TPROXY_HOSTNAME","")
    if not value:
        with open("/etc/systemd/system/caddy.service.d/tproxy.conf",encoding="utf-8") as stream:
            match=re.search(r"(?m)^Environment=TPROXY_HOSTNAME=([^\s]+)$",stream.read())
        value=match.group(1) if match else ""
    return value if wpp_ip_mode.is_ip(value) else wpp_cascade.hostname(value)

def cascade_description():
    registry=wpp_connections.load(CONNECTIONS)
    connection=next((item for item in registry["connections"] if wpp_connections._xray_bucket(item)=="direct"),{})
    with open(XRAY_PATH_FILE,encoding="utf-8") as stream: root=stream.read().strip()
    base={"tag":"vless-xhttp","listen":"127.0.0.1","port":10000,"protocol":"vless",
          "settings":{"clients":[],"decryption":"none"},
          "streamSettings":{"network":"xhttp","security":"none","xhttpSettings":wpp_cdn.server_xhttp(wpp_cdn.endpoint_path(root,"direct"))}}
    inbound=wpp_connections.apply_server_advanced(base,connection.get("advanced",{}),"vless")
    transport=inbound.get("streamSettings",{})
    settings=transport.get("xhttpSettings",{})
    if transport.get("network")!="xhttp" or settings.get("uplinkHTTPMethod","POST")!="POST":
        raise ValueError("Служебный вход каскада требует стандартный VLESS XHTTP с методом POST.")
    return {"ok":True,"capabilities":[wpp_cascade.CAPABILITY],
            "listener_hash":wpp_cascade.listener_hash(inbound),
            "endpoint":wpp_cascade.endpoint({"host":cascade_domain(),"path":settings.get("path")},with_key=False)}

def cascade_apply_runtime():
    data=load()
    # A health key can start or stop the Hysteria2 listener before there are
    # any client keys. Keep UDP 443 in sync when that happens.
    registry=wpp_connections.ensure(CONNECTIONS,data["users"],persist=False)
    probe_active=bool(wpp_cascade.hysteria_probe_clients(wpp_cascade.load(CASCADE_STATE),registry))
    had_hysteria=False
    try:
        with open(XRAY_CONFIG,encoding="utf-8") as stream:
            had_hysteria=any(row.get("protocol")=="hysteria" for row in json.load(stream).get("inbounds",[]))
    except FileNotFoundError:
        pass
    collect_traffic(data)
    sync_xray(data)
    if had_hysteria!=probe_active and not any(u.get("enabled",True) and u.get("protocol")=="hysteria" for u in data["users"]):
        sync_firewall(data)

def cascade_controller():
    return wpp_cascade.Controller(CASCADE_STATE,CONNECTIONS,CASCADE_NODES,cascade_domain(),
        cascade_apply_runtime,lambda target:wpp_cascade.probe(XRAY_BIN,target,details=True),
        verify_entry=cascade_hysteria_probe)

def ssh_exit_ip():
    import socket
    address=cascade_domain()
    if wpp_ip_mode.is_ip(address):
        return address
    try:
        value=Path('/etc/web-proxy-panel/mtproto-host').read_text().strip()
        return wpp_ssh_cascade.public_ip(value)
    except (OSError,ValueError):
        for item in socket.getaddrinfo(cascade_domain(),443,socket.AF_INET,socket.SOCK_STREAM):
            try:return wpp_ssh_cascade.public_ip(item[4][0])
            except ValueError:continue
    raise ValueError('Укажите публичный IPv4 зарубежного сервера.')

def ssh_cascade_probe(connection,host,port):
    if wpp_ip_mode.is_reality(connection):
        data=load()
        registry=wpp_connections.ensure(CONNECTIONS,data["users"],persist=False)
        def apply_probe():
            sync_xray(data)
            sync_firewall(data)
        reality,key=wpp_ip_mode.ensure_probe(registry,connection['id'],apply_probe)
        uri=wpp_ip_mode.link(reality,key,'',{'address':host,'port':port})
        outbound=wpp_routing._vless_outbound(uri)
        return wpp_cascade.probe(XRAY_BIN,None,client_outbound=outbound,details=True)
    if connection['protocol'] in wpp_awg.PROTOCOLS:
        import wpp_awg_bridge
        return wpp_awg_bridge.probe(connection,load()['users'],host,port)
    if connection['protocol']=='hysteria':
        return cascade_hysteria_probe(connection,host=host,port=port)
    return wpp_cascade_ops.stable_probe(CASCADE_STATE,connection,cascade_domain(),cascade_description(),
        cascade_apply_runtime,XRAY_BIN,host,port)


def cascade_hysteria_probe(connection,target=None,host=None,port=443):
    domain=cascade_domain()
    if target is not None:
        return wpp_cascade_ops.tentative_hysteria_probe(CASCADE_STATE,connection,domain,cascade_apply_runtime,XRAY_BIN,target)
    return wpp_cascade_ops.stable_probe(CASCADE_STATE,connection,domain,{},cascade_apply_runtime,XRAY_BIN,host or domain,port)


def cascade_local_health():
    services={}
    for unit in ('caddy.service','web-panel-proxy-xray.service'):
        try:services[unit]=run('systemctl','is-active','--quiet',unit,timeout=3).returncode==0
        except Exception:services[unit]=False
    transport=wpp_cascade_ops.transport_status(cascade_domain(),connect_to='127.0.0.1')
    if not all(services.values()):transport['problem']='Не запущены службы: '+', '.join(unit for unit,active in services.items() if not active)
    return {'service_ok':all(services.values()),'services':services,**transport}


def cascade_probe_current(connection):
    if not connection.get('enabled',True):raise ValueError('Подключение отключено.')
    kind=wpp_cascade_ops.route_kind(connection)
    if kind=='panel':
        state=wpp_cascade.load(CASCADE_STATE);entry=state['entries'].get(connection['id'],{})
        if entry.get('plan_hash')!=wpp_cascade.plan_hash(connection['config']['cascade']):
            raise ValueError('Сохранённая цепочка не применена.')
    if kind=='panel':
        return ssh_cascade_probe(connection,cascade_domain(),443)
    entry=connection.get('config',{}).get('ssh_entry',{})
    if wpp_ip_mode.is_reality(connection):
        address=wpp_ip_mode.load_reality()['address']
        return ssh_cascade_probe(connection,entry.get('host',address),entry.get('port',wpp_ip_mode.PORT))
    return ssh_cascade_probe(connection,entry.get('host',cascade_domain()),entry.get('port',443))


def cascade_operations():
    return wpp_cascade_ops.Operations(wpp_cascade_ops.Inspector(CONNECTIONS,cascade_controller(),
        ssh_cascade_controller(),cascade_probe_current,cascade_local_health))


def ssh_cascade_controller():
    return wpp_ssh_cascade.Controller(SSH_CASCADE_STATE,CONNECTIONS,cascade_domain(),ssh_exit_ip,ssh_cascade_probe,users=lambda:load()["users"])


def provision_subscription_key(data, profile, previous):
    protocol=profile["protocol"]
    cid=profile["connection_id"]
    registry=wpp_connections.load(CONNECTIONS)
    connection=wpp_connections.get(registry,cid)
    if not connection or not connection.get("enabled") or connection.get("protocol")!=protocol:
        raise SubscriptionError("Подключение для отдельного ключа отключено или удалено.")
    # Rotation can replace a live key at the same dedicated port. apply()
    # stops the retired unit before it starts the replacement.
    live_ids={user["id"] for user in data["users"]}
    retiring_port=next((int(user["backend_port"]) for user in previous["users"]
        if user.get("enabled",True) and user["id"] not in live_ids and user.get("protocol")==protocol
        and user.get("subscription_id")==profile["subscription_id"] and user.get("connection_id")==cid),None)
    if protocol in ("web","mtproto"):
        requested=(connection["config"].get("port") or None) if protocol=="mtproto" else None
        port,stats=alloc_ports(data,requested,retiring_port)
        secret=secrets.token_hex(16)
        return dict(secret=secret,device_secrets=[secret],backend_port=port,stats_port=stats)
    if protocol in wpp_awg.PROTOCOLS:
        connection=wpp_connections.claim_awg_port(CONNECTIONS,cid,data["users"])
        return wpp_awg.new_user(protocol,data["users"],profile["id"],connection["config"]["port"],retiring_port)
    connection=wpp_connections.claim_external_port(CONNECTIONS,cid)
    port=int(connection["config"]["port"])
    if port!=retiring_port and not any(user.get("connection_id")==cid for user in data["users"]) and port_in_use(port):
        raise SubscriptionError("Порт %d уже занят другим сервисом."%port)
    return dict(wpp_extra_protocols.new_user(protocol,profile["id"]),backend_port=port,
                transport=str(connection["config"].get("transport","TCP")).upper())


def subscription_command():
    try:
        raw=sys.stdin.read(131073)
        if len(raw)>131072: raise SubscriptionError("Request too large")
        request=json.loads(raw)
        if not isinstance(request,dict): raise SubscriptionError("Invalid request")
        before=load()
        def provision_key(data,profile):
            return provision_subscription_key(data,profile,before)
        operation=request.get("operation")
        if operation=="fetch":
            after,result=issue_subscription(before,request,provision_key)
        else:
            state=collect_traffic(before) if request.get("access_policy_present") else _load_traffic()
            after,result=mutate_subscription(before,request,state,provision_key)
        if request.get('operation') in ('create','update'):
            sub=next(s for s in after.get('subscriptions',[]) if s['id']==result['id'])
            if wpp_access.has_policy(sub) and any(n.get('enabled',True) for n in wpp_nodes.load_nodes('/var/lib/tproxy-panel/nodes.json')):
                raise SubscriptionError('Ограничения подписки пока доступны только на этой панели. При подключённых удалённых нодах используйте отдельное подключение или подписку без этих ограничений.')
        if operation in ('create','update','rotate','toggle','set-enabled'):
            sub=next(s for s in after['subscriptions'] if s['id']==result['id'])
            draft=request.get('initial_keys',{}) if operation=='create' else {}
            if draft:
                if not isinstance(draft,dict) or not sub.get('enabled') or sub['max_devices']:
                    raise SubscriptionError('Предварительные ключи доступны для активной подписки без HWID.')
                if any(spec['protocol']=='mtproto' and spec['id'] in draft for spec in sub['connections']):
                    with open(PRIMARY_SECRET,encoding='ascii') as stream:
                        if normalize_proxy_secret(stream.read()) in draft.values():
                            raise SubscriptionError('Ключ уже используется. Сгенерируйте новый.')
            if sub.get('enabled') and not sub['max_devices'] and (operation=='create'
                    or any(p in MANUAL_PROTOCOLS for p in sub['protocols'])):
                if not any(not device.get('revoked') for device in sub['devices']):
                    after,_=issue_subscription(after,{'token':sub['token']},provision_key,draft_keys=draft or None)
        changed=before["users"]!=after["users"]
        if changed:
            if any(u.get("enabled",True) and u.get("protocol")=="hysteria" for u in after["users"]):
                run(XRAY_TLS_SYNC,check=True)
            collect_traffic(before)
            before_keys={u["id"]:u for u in before["users"] if u.get("protocol") in MANUAL_PROTOCOLS}
            after_keys={u["id"]:u for u in after["users"] if u.get("protocol") in MANUAL_PROTOCOLS}
            try:
                if before_keys!=after_keys:
                    save(after)
                    apply(after,True,before)
                else:
                    sync_firewall(after)
                    sync_xray(after)
                    save(after)
            except Exception:
                # Database remains unchanged until both runtime components pass.
                # Restore only managed Xray/firewall; never restart WEB backends.
                try:
                    if before_keys!=after_keys:
                        save(before)
                        apply(before,True,after)
                    else:
                        sync_firewall(before)
                        sync_xray(before)
                except Exception:
                    raise RuntimeError("Не удалось восстановить службы после ошибки; требуется диагностика VPS.")
                raise
        elif after!=before:
            save(after)
        print(json.dumps(result,ensure_ascii=True))
    except (SubscriptionError,wpp_access.AccessError) as exc:
        print(json.dumps({"ok":False,"status":exc.status,"code":exc.code,"message":str(exc)},ensure_ascii=True))
    except (wpp_connections.ConnectionError,ValueError) as exc:
        print(json.dumps({"ok":False,"status":400,"code":"invalid","message":str(exc)},ensure_ascii=True))
    except Exception:
        print(json.dumps({"ok":False,"status":503,"code":"backend","message":"Не удалось применить подписку. Проверьте Xray и TLS на сервере."}))

cmd=sys.argv[1] if len(sys.argv)>1 else "init"
# Serialize state changes, including slot allocation, with CLI and the panel.
# Traffic has its own lock and only reads users.json via atomic replacement.
if cmd not in ("users",):
    manager_lock=open("/etc/web-proxy-panel/manager.lock","a+")
    os.chmod(manager_lock.name,0o600)
    deadline=time.monotonic()+15
    while True:
        try:
            fcntl.flock(manager_lock.fileno(),fcntl.LOCK_EX|fcntl.LOCK_NB)
            break
        except BlockingIOError:
            if time.monotonic()>deadline: raise SystemExit("Менеджер занят. Повторите запрос позже.")
            time.sleep(0.1)
if os.path.exists(CASCADE_STATE+".transaction") and cmd!="users": cascade_controller().recover()
if os.path.exists(SSH_CASCADE_STATE+".transaction") and cmd!="users": ssh_cascade_controller().recover()
if cmd=="init": init()
elif cmd in ('cascade-ops','cascade-monitor','cascade-health'):
    try:
        result=(cascade_local_health() if cmd=='cascade-health' else
                cascade_operations().tick() if cmd=='cascade-monitor' else cascade_operations().execute(json.load(sys.stdin)))
        print(json.dumps(result,ensure_ascii=True))
    except (wpp_cascade_ops.OperationsError,wpp_ssh_cascade.SSHError,wpp_cascade.CascadeError) as exc:
        print(json.dumps({'ok':False,'message':str(exc)},ensure_ascii=True))
    except Exception:
        print(json.dumps({'ok':False,'message':'Диагностика не завершена. Проверьте настройки и доступность служб.'},ensure_ascii=True))
elif cmd=="cascade-status": print(json.dumps(cascade_description()))
elif cmd=="cascade-cleanup": print(json.dumps({"ok":True,"cleanup_pending":cascade_controller().cleanup()}))
elif cmd=="ssh-cascade":
    try: print(json.dumps(ssh_cascade_controller().execute(json.load(sys.stdin)),ensure_ascii=True))
    except (wpp_ssh_cascade.SSHError,wpp_cascade.CascadeError) as exc:
        print(json.dumps({'ok':False,'message':str(exc)},ensure_ascii=True))
elif cmd=="ssh-cascade-cleanup":print(json.dumps({'ok':True,'cleanup_pending':ssh_cascade_controller().cleanup()}))
elif cmd in ("cascade-save","cascade-check"):
    print(json.dumps(cascade_controller().execute(json.load(sys.stdin),check_only=cmd=="cascade-check")))
elif cmd in ("cascade-prepare","cascade-delete"):
    description=cascade_description() if cmd=="cascade-prepare" else {}
    print(json.dumps(wpp_cascade.mutate_relay(CASCADE_STATE,json.load(sys.stdin),cascade_domain(),cascade_apply_runtime,
        delete=cmd=="cascade-delete",local_endpoint=description.get("endpoint"),local_listener_hash=description.get("listener_hash"))))
elif cmd=="subscription": subscription_command()
elif cmd=="add": add(sys.argv[2]," ".join(sys.argv[3:]))
elif cmd=="add-json": add_json(json.load(sys.stdin))
elif cmd=="connections-refresh": refresh_connections()
elif cmd=="connections-delete": delete_connection(json.load(sys.stdin))
elif cmd=="federation-sync": federation_sync(json.load(sys.stdin))
elif cmd=="federation-delete": federation_delete(json.load(sys.stdin).get("external_id",""))
elif cmd=="federation-purge": federation_purge()
elif cmd=="delete": print(json.dumps({"deleted":delete(sys.argv[2])}))
elif cmd=="set-user":
    if sys.argv[3] not in ('0','1'): raise SystemExit('Invalid enabled state')
    edit_user(sys.argv[2],enabled=sys.argv[3]=='1')
    print(json.dumps({'ok':True}))
elif cmd=="rename-user":
    edit_user(sys.argv[2],name=sys.argv[3])
    print(json.dumps({'ok':True}))
elif cmd=="update-user":
    request=json.load(sys.stdin)
    edit_user(request.get('id',''),name=request.get('name'),policy=request)
    print(json.dumps({'ok':True}))
elif cmd=="direct-key-count":
    request = json.load(sys.stdin)
    edit_direct_key_count(request.get("id", ""), request.get("count"), request.get("current_count"))
    print(json.dumps({"ok": True}))
elif cmd=="revoke-web-key":
    request = json.load(sys.stdin)
    revoke_web_key(request.get("id", ""), request.get("key_id"))
    print(json.dumps({"ok": True}))
elif cmd=="rename-web-key":
    request = json.load(sys.stdin)
    rename_web_key(request.get("id", ""), request.get("key_id"), request.get("key_name", ""))
    print(json.dumps({"ok": True}))
elif cmd=="add-web-key":
    request = json.load(sys.stdin)
    add_web_key(request.get("id", ""), request.get("current_count"), request.get("key_name", ""))
    print(json.dumps({"ok": True}))
elif cmd=="set-secret": set_secret(json.load(sys.stdin))
elif cmd=="mtproxy-economy": print(json.dumps(set_mtproxy_economy(json.load(sys.stdin)),ensure_ascii=True))
elif cmd=="mtproxy-economy-status": print(json.dumps(mtproxy_economy_state(),ensure_ascii=True))
elif cmd=="sync": apply(load(),True)
elif cmd=="firewall": sync_firewall(load())
elif cmd=="firewall-maintain": maintain_firewall(load())
elif cmd=="traffic":
    traffic_state=collect_traffic()
    enforce_traffic_limits(traffic_state)
    wpp_openflux.enforce_access_deadlines()
    print(json.dumps(traffic_state,ensure_ascii=True))
elif cmd=="users": print(json.dumps(load(),ensure_ascii=True))
else: raise SystemExit("usage: init|add|delete|set-user|rename-user|set-secret|mtproxy-economy|mtproxy-economy-status|sync|firewall|firewall-maintain|traffic|users")

PY

chmod 0755 "$MANAGER"

cat > "$FIREWALL_SERVICE_FILE" <<'EOF'
[Unit]
Description=WEB PANEL PROXY persistent user-port firewall
After=nftables.service
PartOf=nftables.service
Before=network-online.target tproxy-panel.service

[Service]
Type=oneshot
RemainAfterExit=true
ExecStart=/usr/local/sbin/web-proxy-panelctl firewall
ExecReload=/usr/local/sbin/web-proxy-panelctl firewall
ExecStop=/bin/sh -c '/usr/sbin/nft delete table inet web_proxy_panel 2>/dev/null || true; /usr/sbin/nft delete table ip web_proxy_awg 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "$FIREWALL_SERVICE_FILE"

# Retire the experimental firewall monitor used by post-2.4.2 RC builds. The
# restored 2.4.2 AWG stack applies its rules transactionally during changes.
systemctl disable --now web-proxy-panel-firewall-maintenance.timer \
    web-proxy-panel-firewall-maintenance.service 2>/dev/null || true
rm -f /etc/systemd/system/web-proxy-panel-firewall-maintenance.timer \
    /etc/systemd/system/web-proxy-panel-firewall-maintenance.service

cat > /etc/systemd/system/web-proxy-panel-traffic.service <<'EOF'
[Unit]
Description=WEB PANEL PROXY traffic collector
After=network-online.target web-proxy-panel-firewall.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/web-proxy-panelctl traffic
TimeoutStartSec=60
Nice=10
EOF

cat > /etc/systemd/system/web-proxy-panel-traffic.timer <<'EOF'
[Unit]
Description=Collect WEB PANEL PROXY traffic every 60 seconds

[Timer]
OnActiveSec=15s
OnUnitInactiveSec=60s
AccuracySec=10s
Unit=web-proxy-panel-traffic.service

[Install]
WantedBy=timers.target
EOF
chmod 0644 /etc/systemd/system/web-proxy-panel-traffic.service /etc/systemd/system/web-proxy-panel-traffic.timer

# Resource metrics must not depend on the success of the proxy Stats API.
cat > /etc/systemd/system/web-panel-proxy-metrics.service <<'EOF'
[Unit]
Description=WEB PANEL PROXY VPS metrics

[Service]
Type=oneshot
User=root
Group=root
UMask=0077
ExecStart=/usr/bin/python3 /opt/tproxy-panel/wpp_metrics.py collect
TimeoutStartSec=20
Nice=10
EOF
cat > /etc/systemd/system/web-panel-proxy-metrics.timer <<'EOF'
[Unit]
Description=Collect WEB PANEL PROXY VPS metrics every 60 seconds

[Timer]
OnActiveSec=20s
OnUnitInactiveSec=60s
AccuracySec=10s
Unit=web-panel-proxy-metrics.service

[Install]
WantedBy=timers.target
EOF
chmod 0644 /etc/systemd/system/web-panel-proxy-metrics.service /etc/systemd/system/web-panel-proxy-metrics.timer

cat > /usr/local/sbin/web-panel-proxy-sync-tls <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
MODE="${1:-sync}"
[[ "$MODE" == "sync" || "$MODE" == "--maintain" || "$MODE" == "--force" ]] || {
    echo "Usage: web-panel-proxy-sync-tls [--maintain|--force]" >&2
    exit 2
}
exec 8>/run/lock/web-panel-proxy-tls.lock
flock -w 15 8 || { echo "Another TLS check is still running" >&2; exit 1; }
DOMAIN="$(sed -n 's/^Environment=TPROXY_HOSTNAME=//p' /etc/systemd/system/caddy.service.d/tproxy.conf 2>/dev/null | head -n1 || true)"
[[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { echo "Invalid WEB Proxy domain" >&2; exit 1; }
DEST_DIR="/etc/web-panel-proxy-xray/tls"
DEST_CERT="$DEST_DIR/domain.crt"
DEST_KEY="$DEST_DIR/domain.key"
LIVE_CERT="$(mktemp "${TMPDIR:-/var/tmp}/wpp-live-certificate.XXXXXX")"
trap 'rm -f "$LIVE_CERT"' EXIT

read_live_certificate() {
    : > "$LIVE_CERT"
    timeout 12 openssl s_client -connect 127.0.0.1:443 -servername "$DOMAIN" </dev/null 2>/dev/null |
        openssl x509 -outform PEM -out "$LIVE_CERT" 2>/dev/null
}

if [[ "$MODE" != "sync" ]]; then
    needs_attention=0
    renew_check=1209600
    if python3 /opt/tproxy-panel/wpp_ip_mode.py is-ip "$DOMAIN"; then renew_check=86400; fi
    if ! read_live_certificate || ! openssl x509 -in "$LIVE_CERT" -noout -checkend "$renew_check" >/dev/null 2>&1; then
        needs_attention=1
    fi
    if [[ "$MODE" == "--force" || "$needs_attention" == 1 ]]; then
        caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
        # The canonical Caddyfile intentionally has `admin off`; SIGUSR1 is
        # Caddy's supported config reload signal for `caddy run` in this mode.
        if ! systemctl kill --signal=SIGUSR1 --kill-who=main caddy.service >/dev/null 2>&1; then
            systemctl restart caddy.service
        fi
        renewed=0
        for _ in $(seq 1 24); do
            if read_live_certificate && openssl x509 -in "$LIVE_CERT" -noout -checkend 0 >/dev/null 2>&1; then
                renewed=1
                break
            fi
            sleep 5
        done
        [[ "$renewed" == 1 ]] || { echo "Caddy did not provide a valid TLS certificate for $DOMAIN" >&2; exit 1; }
    fi
    read_live_certificate || { echo "Could not read the active TLS certificate for $DOMAIN" >&2; exit 1; }
    echo "TLS certificate: $(openssl x509 -in "$LIVE_CERT" -noout -enddate | cut -d= -f2-)"
fi

CADDY_USER="$(systemctl show -p User --value caddy.service 2>/dev/null || true)"
CADDY_USER="${CADDY_USER:-caddy}"
CADDY_HOME="$(getent passwd "$CADDY_USER" | cut -d: -f6 || true)"
SEARCH_ROOTS=(
    "${CADDY_HOME:-/var/lib/caddy}/.local/share/caddy/certificates"
    "/etc/caddy/caddy/.local/share/caddy/certificates"
    "/var/lib/caddy/.local/share/caddy/certificates"
    "/root/.local/share/caddy/certificates"
)
SOURCE_CERT=""
SOURCE_KEY=""
[[ "$MODE" == "sync" ]] || echo "Searching the Caddy certificate store..."
for root in "${SEARCH_ROOTS[@]}"; do
    [[ -d "$root" ]] || continue
    while IFS= read -r candidate; do
        key="${candidate%.crt}.key"
        [[ -s "$key" ]] || continue
        if openssl x509 -in "$candidate" -noout -checkend 86400 >/dev/null 2>&1; then
            SOURCE_CERT="$candidate"
            SOURCE_KEY="$key"
            break 2
        fi
    done < <(timeout 12 find "$root" -xdev -type f -path "*/${DOMAIN}/${DOMAIN}.crt" -print 2>/dev/null || true)
done
# Caddy can be started with a custom HOME/XDG_DATA_HOME by a pre-existing
# service.  Search only the known Caddy state directories as a bounded
# fallback; never scan the whole VPS.
if [[ -z "$SOURCE_CERT" ]]; then
    for root in /etc/caddy /var/lib/caddy /root/.local/share/caddy; do
        [[ -d "$root" ]] || continue
        while IFS= read -r candidate; do
            key="${candidate%.crt}.key"
            [[ -s "$key" ]] || continue
            if openssl x509 -in "$candidate" -noout -checkend 86400 >/dev/null 2>&1; then
                SOURCE_CERT="$candidate"
                SOURCE_KEY="$key"
                break 2
            fi
        done < <(timeout 12 find "$root" -xdev -type f -path "*/${DOMAIN}/${DOMAIN}.crt" -print 2>/dev/null || true)
    done
fi
[[ -n "$SOURCE_CERT" && -n "$SOURCE_KEY" ]] || { echo "Caddy TLS certificate for $DOMAIN was not found" >&2; exit 1; }
CERT_PUB="$(timeout 10 openssl x509 -in "$SOURCE_CERT" -pubkey -noout | openssl sha256)"
KEY_PUB="$(timeout 10 openssl pkey -in "$SOURCE_KEY" -pubout 2>/dev/null | openssl sha256)"
[[ -n "$CERT_PUB" && "$CERT_PUB" == "$KEY_PUB" ]] || { echo "Caddy certificate/private key mismatch" >&2; exit 1; }
install -d -o root -g xray -m 0750 "$DEST_DIR"
changed=0
if ! cmp -s "$SOURCE_CERT" "$DEST_CERT" 2>/dev/null; then
    install -o root -g xray -m 0640 "$SOURCE_CERT" "$DEST_CERT"
    changed=1
fi
if ! cmp -s "$SOURCE_KEY" "$DEST_KEY" 2>/dev/null; then
    install -o root -g xray -m 0640 "$SOURCE_KEY" "$DEST_KEY"
    changed=1
fi
if [[ "$changed" == 1 ]] && systemctl is-active --quiet web-panel-proxy-xray.service; then
    [[ "$MODE" == "sync" ]] || echo "Applying the renewed certificate to Hysteria2..."
    timeout 45 systemctl try-restart web-panel-proxy-xray.service || {
        echo "Xray did not restart within 45 seconds" >&2
        exit 1
    }
fi
if [[ -s /etc/web-proxy-panel/extra-protocols/Caddyfile.naive ]]; then
    NAIVE_TLS_DIR=/etc/web-proxy-panel/extra-protocols
    # This directory also holds Mieru's root:mita/0640 config. Preserve
    # traversal for both service users; individual files restrict access.
    install -d -o root -g root -m 0755 "$NAIVE_TLS_DIR"
    naive_changed=0
    if ! cmp -s "$SOURCE_CERT" "$NAIVE_TLS_DIR/naive-domain.crt" 2>/dev/null; then
        install -o root -g caddy -m 0640 "$SOURCE_CERT" "$NAIVE_TLS_DIR/naive-domain.crt"
        naive_changed=1
    fi
    if ! cmp -s "$SOURCE_KEY" "$NAIVE_TLS_DIR/naive-domain.key" 2>/dev/null; then
        install -o root -g caddy -m 0640 "$SOURCE_KEY" "$NAIVE_TLS_DIR/naive-domain.key"
        naive_changed=1
    fi
    if [[ "$naive_changed" == 1 ]] && systemctl is-active --quiet web-panel-proxy-naive.service; then
        timeout 45 systemctl try-restart web-panel-proxy-naive.service || {
            echo "NaiveProxy did not restart with the renewed certificate" >&2
            exit 1
        }
    fi
fi
[[ "$MODE" == "sync" ]] || echo "TLS maintenance completed."
SH
chmod 0750 /usr/local/sbin/web-panel-proxy-sync-tls

cat > /etc/systemd/system/web-panel-proxy-sync-tls.service <<'EOF'
[Unit]
Description=Synchronize Caddy certificate for WEB PANEL PROXY Xray
After=caddy.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/web-panel-proxy-sync-tls --maintain
TimeoutStartSec=180
EOF

cat > /etc/systemd/system/web-panel-proxy-sync-tls.timer <<'EOF'
[Unit]
Description=Refresh WEB PANEL PROXY Xray TLS certificate

[Timer]
OnCalendar=*-*-* 00/6:00:00
RandomizedDelaySec=15min
AccuracySec=1min
Persistent=true

[Install]
WantedBy=timers.target
EOF

cat > /etc/systemd/system/web-panel-proxy-xray.service <<EOF
[Unit]
Description=WEB PANEL PROXY Xray (VLESS and Hysteria 2)
After=network-online.target caddy.service
Wants=network-online.target

[Service]
Type=simple
User=xray
Group=xray
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ExecStart=$XRAY_BIN run -config $XRAY_CONFIG
Restart=on-failure
RestartSec=2
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/var/lib/web-panel-proxy-xray

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/web-panel-proxy-sync-tls.service /etc/systemd/system/web-panel-proxy-sync-tls.timer /etc/systemd/system/web-panel-proxy-xray.service

systemctl daemon-reload
systemctl enable --now web-panel-proxy-sync-tls.timer
if ! /usr/local/sbin/web-panel-proxy-sync-tls; then
    echo "      NOTE: Caddy certificate is not available to Xray yet; VLESS remains available, while Hysteria 2 can be created after certificate issuance."
fi

python3 - "$APP_DIR" "$DOMAIN" "$XRAY_BIN" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import wpp_ip_mode
if wpp_ip_mode.is_ip(sys.argv[2]):
    wpp_ip_mode.ensure_reality(sys.argv[2], xray=sys.argv[3])
PY

cat > /usr/local/sbin/web-panel-proxy-domain <<'SH'
#!/usr/bin/env bash
if [[ $# != 1 ]]; then echo "Usage: web-panel-proxy-domain example.com" >&2; exit 2; fi
exec /usr/bin/python3 -B /opt/tproxy-panel/wpp_ip_mode.py attach-domain "$1"
SH
chmod 0750 /usr/local/sbin/web-panel-proxy-domain

echo "[2/6] Writing panel..."

cat > "$APP_FILE" <<'PY'
#!/usr/bin/env python3
import base64
import copy
import hashlib
import hmac
import html
import ipaddress
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import grp
import threading
import time
from http import cookies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, urlencode, urlparse
from collections import defaultdict, deque
from wpp_subscriptions import (PREFIX as SUB_PREFIX, IMPORT_PROTOCOLS, SUBSCRIPTION_PROTOCOLS,
                               public_url as subscription_public_url, public_locator, active_public_subscription)
from wpp_subscription_dashboard import render as subscription_dashboard
import wpp_external_subscriptions as external_subs
from wpp_panel_extras import preview_document, thumbnail_document
from wpp_ui import CSS as PANEL_CSS, COMMON_JS as PANEL_COMMON_JS, page_layout, login_ui, dashboard_body, dashboard_page, users_ui, editor_ui, openflux_ui, client_records, nodes_ui, updates_ui, openflux_import_uri, cdn_doctor_ui, connections_ui, routing_ui, client_editor
from wpp_ui import happ_import_link
from wpp_presets import presets as preset_library
import wpp_metrics as server_metrics
import wpp_update as web_updates
import wpp_components as components
import wpp_nodes as node_api
import wpp_openflux as openflux
import wpp_awg as awg
import wpp_extra_protocols as extra_protocols
import wpp_cdn as cdn
import wpp_cdn_doctor as cdn_doctor
import wpp_connections as connection_store
import wpp_domain_web
from wpp_ui import domain_settings, domain_progress
import wpp_ip_mode
import wpp_backup as backup_store
import wpp_routing as routing_store
import wpp_access as access_store
import wpp_cascade_ops as cascade_ops_store
import wpp_cascade_ui as cascade_ui_store
import wpp_cascade as cascade_store

HOST="127.0.0.1"
PORT=8090
DATA="/var/lib/tproxy-panel/data.json"
KEY="/var/lib/tproxy-panel/session.key"
DOMAIN=os.environ.get("WEBPROXY_DOMAIN","")
MTPROTO_HOST=os.environ.get("WEBPROXY_MTPROTO_HOST",DOMAIN)
PANEL_PATH=os.environ.get("WEBPROXY_PANEL_PATH","")
PRIMARY="/etc/web-proxy-panel/primary-secret"
PROFILES="/etc/tproxy-server/profiles.json"
USERS="/etc/web-proxy-panel/users.json"
CONNECTIONS_FILE="/etc/web-proxy-panel/connections.json"
CASCADE_STATE_FILE="/etc/web-proxy-panel/cascades.json"
AWG_BRIDGE_STATE="/etc/web-proxy-panel/ssh-cascades.json"
ROUTING_FILE="/var/lib/tproxy-panel/routing.json"
OPENCCK_RU_CACHE="/var/lib/tproxy-panel/opencck-ru-amnezia.json"
XRAY_RUNTIME_CONFIG="/etc/web-panel-proxy-xray/config.json"
TRAFFIC="/var/lib/tproxy-panel/traffic.json"
XRAY_PATH_FILE="/etc/web-proxy-panel/xray-path"
CADDYFILE="/etc/caddy/Caddyfile"
TLS_SYNC="/usr/local/sbin/web-panel-proxy-sync-tls"
HYSTERIA_PORT=8443
AWG_AVAILABLE=True
MANAGER="/usr/local/sbin/web-proxy-panelctl"
QR="/usr/bin/qrencode"
LOGO="/opt/tproxy-panel/panel-logo.png"
AWG_GUIDE="/opt/tproxy-panel/awg-routing-guide.mp4"
FLAGS="/opt/tproxy-panel/flags"
SITE_INDEX="/srv/tproxy-site/index.html"
SITE_BACKUP="/var/lib/tproxy-panel/index.html.bak"
SITE_SOURCE="/var/lib/tproxy-panel/site-source.html"
SITE_SOURCE_BACKUP="/var/lib/tproxy-panel/site-source.html.bak"
SITE_CSS="/srv/tproxy-site/panel-site.css"
SITE_CSS_BACKUP="/var/lib/tproxy-panel/panel-site.css.bak"
SITE_JS="/srv/tproxy-site/panel-site.js"
SITE_JS_BACKUP="/var/lib/tproxy-panel/panel-site.js.bak"
MAX_HTML_BYTES=1024*1024
SITE_DRAFT="/var/lib/tproxy-panel/site-draft.html"
CUSTOM_PRESETS_FILE="/var/lib/tproxy-panel/custom-presets.json"
API_KEY_FILE="/var/lib/tproxy-panel/api.key"
NODES_FILE="/var/lib/tproxy-panel/nodes.json"
LOCATION_FILE="/var/lib/tproxy-panel/location.json"
API_KEY=node_api.ensure_api_key(API_KEY_FILE)
SUB_FETCH_SLOTS=threading.BoundedSemaphore(4)
SUB_RATE_LOCK=threading.Lock()
SUB_REQUESTS={}
DIRECT_PROFILE_PREFIX="/wpp-direct/"

# Presets are deliberately standalone at authoring time: no CDN and no icon
# font. On publication the panel moves executable CSS/JS into immutable local
# files because the public relay uses a strict Content-Security-Policy.
PRESETS=[
 {"id":"countdown","name":"Обратный отсчёт","description":"Светлая страница с живым таймером и адаптацией для телефона.","html":'''<!doctype html>
<html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="theme-color" content="#101b46"><title>Скоро открытие</title>
<style>*{box-sizing:border-box}body{margin:0;min-height:100vh;display:grid;place-items:center;padding:24px;color:#111936;font-family:Inter,ui-sans-serif,system-ui,sans-serif;background:radial-gradient(circle at 12% 12%,#bce7ff,transparent 34%),radial-gradient(circle at 88% 92%,#d9c8ff,transparent 36%),#f5f7ff}.card{width:min(780px,100%);padding:clamp(32px,7vw,70px);text-align:center;border:1px solid #fff;border-radius:34px;background:#fffffff0;box-shadow:0 25px 70px #344f8b27}.mark{width:68px;height:68px;margin:0 auto 22px;display:grid;place-items:center;border-radius:22px;background:linear-gradient(135deg,#2868ff,#7b4dff);color:#fff;font-size:32px;box-shadow:0 14px 28px #4168ce55}h1{margin:0;font-size:clamp(34px,7vw,62px);letter-spacing:-.06em}h1 span{color:#2868ff}p{max-width:530px;margin:18px auto 0;color:#56637e;font-size:clamp(16px,2.5vw,20px);line-height:1.6}.timer{display:grid;grid-template-columns:repeat(4,1fr);gap:12px;max-width:510px;margin:38px auto}.unit{padding:17px 8px;border-radius:20px;background:#f6f8ff;border:1px solid #e7ebfa}.n{display:block;font-size:clamp(28px,5vw,45px);font-weight:800;line-height:1}.l{display:block;margin-top:8px;color:#77829b;font-size:11px;font-weight:700;letter-spacing:.08em;text-transform:uppercase}.note{display:inline-flex;align-items:center;gap:9px;padding:12px 16px;border-radius:99px;background:#eef3ff;color:#3c568d;font-size:14px}.dot{width:8px;height:8px;border-radius:50%;background:#2ccf91;box-shadow:0 0 0 5px #2ccf9128}@media(max-width:440px){.card{padding:35px 18px;border-radius:26px}.timer{gap:7px}.unit{padding:14px 4px;border-radius:15px}.l{font-size:9px}}</style></head>
<body><main class="card"><div class="mark">✦</div><h1><span>Скоро</span> открытие</h1><p>Мы готовим что-то особенное. Оставьте эту страницу открытой — запуск уже близко.</p><section class="timer" aria-label="Обратный отсчёт"><div class="unit"><b class="n" id="d">00</b><i class="l">дней</i></div><div class="unit"><b class="n" id="h">00</b><i class="l">часов</i></div><div class="unit"><b class="n" id="m">00</b><i class="l">минут</i></div><div class="unit"><b class="n" id="s">00</b><i class="l">секунд</i></div></section><div class="note"><span class="dot"></span> Следите за обновлениями</div></main><script>const end=Date.now()+14*864e5;function tick(){let x=Math.max(0,end-Date.now());const v=[Math.floor(x/864e5),Math.floor(x/36e5)%24,Math.floor(x/6e4)%60,Math.floor(x/1e3)%60];['d','h','m','s'].forEach((id,i)=>document.getElementById(id).textContent=String(v[i]).padStart(2,'0'))}tick();setInterval(tick,1000)</script></body></html>'''},
 {"id":"cars","name":"Продажа авто","description":"Тёмная автомобильная витрина с акцентом на заявки.","html":'''<!doctype html>
<html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="theme-color" content="#0b0d14"><title>Автомобили скоро</title><style>*{box-sizing:border-box}body{margin:0;min-height:100vh;overflow:hidden;font-family:Inter,ui-sans-serif,system-ui,sans-serif;color:#f8f9fc;background:#0b0d14}.glow{position:fixed;inset:0;background:radial-gradient(ellipse at 18% 15%,#ef4f5d36,transparent 32%),radial-gradient(ellipse at 82% 84%,#ffbb5a22,transparent 35%)}main{position:relative;min-height:100vh;display:grid;align-content:center;max-width:1100px;margin:auto;padding:36px}.tag{display:inline-flex;width:max-content;padding:8px 12px;border:1px solid #ffffff22;border-radius:99px;background:#ffffff0b;color:#ffb861;font-size:12px;font-weight:800;letter-spacing:.1em;text-transform:uppercase}.hero{display:grid;grid-template-columns:1.1fr .9fr;gap:34px;align-items:center;margin-top:22px}.kicker{color:#ffb861;font-weight:700;letter-spacing:.08em;text-transform:uppercase}h1{margin:12px 0 16px;font-size:clamp(44px,8vw,86px);line-height:.95;letter-spacing:-.07em}p{margin:0;max-width:560px;color:#afb6c8;font-size:18px;line-height:1.7}.car{min-height:285px;display:grid;place-items:center;border:1px solid #ffffff14;border-radius:30px;background:linear-gradient(145deg,#1c2132,#10131d);box-shadow:0 26px 70px #0007;font-size:clamp(130px,22vw,230px);transform:rotate(-4deg)}.action{display:inline-block;margin-top:30px;padding:15px 21px;border-radius:14px;background:#f4f6ff;color:#121621;text-decoration:none;font-weight:800;box-shadow:0 12px 28px #0005}.foot{margin-top:42px;padding-top:20px;border-top:1px solid #ffffff14;color:#71798e;font-size:13px}@media(max-width:700px){main{padding:24px}.hero{grid-template-columns:1fr}.car{min-height:190px;order:-1}p{font-size:16px}}</style></head><body><div class="glow"></div><main><span class="tag">Новая коллекция</span><section class="hero"><div><div class="kicker">Премиальный выбор</div><h1>Авто,<br>которые<br>ждут вас.</h1><p>Готовим каталог автомобилей с прозрачной историей, честными ценами и персональным подбором.</p><a class="action" href="mailto:info@example.com">Получить уведомление →</a></div><div class="car" aria-label="Автомобиль">🏎️</div></section><div class="foot">СКОРО ОТКРЫТИЕ · ПОДБОР · ПРОВЕРКА · ДОСТАВКА</div></main></body></html>'''},
 {"id":"cats-repair","name":"Технические работы","description":"Дружелюбная страница обслуживания с анимацией, прогрессом и интерактивной кнопкой.","html":'''<!doctype html>
<html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="theme-color" content="#1a1a2e"><title>Технические работы</title><style>
*{box-sizing:border-box}html,body{margin:0;min-height:100%}body{min-height:100vh;display:flex;align-items:center;justify-content:center;overflow:hidden;padding:24px;color:#f0ece6;font-family:Inter,ui-sans-serif,system-ui,-apple-system,"Segoe UI",sans-serif;background:radial-gradient(ellipse at 20% 50%,#ffc86414,transparent 60%),radial-gradient(ellipse at 80% 50%,#ff649614,transparent 60%),#1a1a2e}.stars{position:fixed;inset:0;pointer-events:none;overflow:hidden}.star{position:absolute;opacity:.3;font-size:1.5rem;animation:floatStar 8s ease-in-out infinite}.star:nth-child(1){top:10%;left:5%}.star:nth-child(2){top:20%;right:8%;animation-delay:1.5s}.star:nth-child(3){bottom:25%;left:10%;animation-delay:3s;font-size:2rem}.star:nth-child(4){right:5%;bottom:15%;animation-delay:4.5s}.star:nth-child(5){top:50%;left:2%;animation-delay:2s}.star:nth-child(6){top:40%;right:3%;animation-delay:3.5s}.box{position:relative;z-index:1;width:min(700px,100%);padding:48px 40px;text-align:center;border:1px solid #ffffff10;border-radius:48px;background:#ffffff0a;box-shadow:0 40px 80px #0006;backdrop-filter:blur(12px)}.cats{display:flex;justify-content:center;gap:24px;margin-bottom:28px;flex-wrap:wrap}.cat{display:inline-block;font-size:4.5rem;filter:drop-shadow(0 8px 24px #ffc86426);cursor:pointer;user-select:none;animation:catDance 1.8s ease-in-out infinite}.cat:nth-child(2){font-size:5rem;animation-delay:.3s}.cat:nth-child(3){animation-delay:.6s}.cat:nth-child(4){font-size:4.8rem;animation-delay:.9s}.cat:hover{animation-play-state:paused}.title{margin:0 0 8px;font-size:clamp(32px,7vw,44px);font-weight:900;letter-spacing:-.04em}.title span{color:#fbbf24}.subtitle{margin:0 0 28px;color:#a09088;font-size:17px;line-height:1.6}.track{height:8px;overflow:hidden;border-radius:8px;background:#ffffff0f}.bar{width:0;height:100%;border-radius:inherit;background:linear-gradient(90deg,#fbbf24,#f59e0b,#fbbf24);transition:width .08s linear}.progress-text{display:flex;justify-content:space-between;margin-top:10px;color:#756861;font-size:13px}.paws{color:#fbbf24;letter-spacing:2px}.status{min-height:72px;margin:24px 0 28px;padding:18px;display:flex;align-items:center;justify-content:center;gap:12px;flex-wrap:wrap;border:1px solid #ffffff0a;border-radius:20px;background:#ffffff08}.status-emoji{font-size:2rem;animation:pop 1s ease-in-out infinite}.message{font-size:17px}.message span{color:#fbbf24}.fun{display:inline-flex;align-items:center;justify-content:center;gap:10px;padding:15px 38px;border:0;border-radius:60px;color:#1a1a2e;background:linear-gradient(135deg,#fbbf24,#f59e0b);box-shadow:0 8px 24px #fbbf2433;font:700 17px inherit;cursor:pointer;transition:transform .2s,box-shadow .2s}.fun:hover{transform:scale(1.04);box-shadow:0 12px 32px #fbbf244d}.counter{margin-top:22px;color:#756861;font-size:14px}.counter b{color:#fbbf24;font-size:18px}@keyframes floatStar{50%{transform:translateY(-30px) rotate(180deg);opacity:.8}}@keyframes catDance{0%,100%{transform:rotate(-8deg)}25%{transform:rotate(8deg) translateY(-8px)}50%{transform:rotate(-5deg)}75%{transform:rotate(10deg) translateY(-5px)}}@keyframes pop{50%{transform:scale(1.2)}}@media(max-width:600px){.box{padding:32px 24px;border-radius:32px}.cats{gap:12px}.cat,.cat:nth-child(2),.cat:nth-child(4){font-size:3.2rem}.subtitle{font-size:15px}.message{font-size:14px}.fun{width:100%;padding:14px}.stars{display:none}}@media(max-width:400px){.cat,.cat:nth-child(2),.cat:nth-child(4){font-size:2.6rem}.box{padding:28px 16px}.status{padding:14px}}
</style></head><body><div class="stars"><span class="star">✨</span><span class="star">⭐</span><span class="star">🌟</span><span class="star">✨</span><span class="star">⭐</span><span class="star">🌟</span></div><main class="box"><div class="cats"><span class="cat">🐱</span><span class="cat">😺</span><span class="cat">😸</span><span class="cat">🐈</span></div><h1 class="title"><span>Сайт</span> на обслуживании</h1><p class="subtitle">🐾 Мяу-инженеры уже в пути! Подождите немного… 🐾</p><section><div class="track"><div class="bar" id="progressBar"></div></div><div class="progress-text"><span class="paws">🐾🐾🐾</span><span id="progressPercent">0%</span><span class="paws">🐾🐾🐾</span></div></section><div class="status"><span class="status-emoji" id="statusEmoji">🔧</span><span class="message" id="statusMessage"><span>Котики</span> настраивают сервер…</span></div><button class="fun" id="funButton">🐾 Погладить котика 🐾</button><div class="counter">Котиков погладили: <b id="clickCount">0</b> раз</div></main><script>
(function(){const statuses=[['🔧','<span>Котики</span> настраивают сервер…'],['🐱','Один котик <span>залип</span> в клавиатуре…'],['💻','<span>Кот-программист</span> пишет мяу-код…'],['☕','Котики <span>пьют</span> кофе…'],['🐾','Котики <span>топчут</span> сервер лапками…'],['😹','Котики <span>смеются</span> над багами…'],['🍕','Котики <span>едят</span> пиццу…'],['✨','Котики <span>колдуют</span> над сайтом…'],['🛠️','<span>Главный кот</span> чинит провода…']];const emoji=document.getElementById('statusEmoji'),message=document.getElementById('statusMessage'),bar=document.getElementById('progressBar'),percent=document.getElementById('progressPercent'),button=document.getElementById('funButton'),countNode=document.getElementById('clickCount');let statusIndex=0,progress=0,count=0;function changeStatus(){const item=statuses[statusIndex++%statuses.length];emoji.textContent=item[0];message.innerHTML=item[1]}function pet(){countNode.textContent=++count;emoji.textContent='🐱';message.innerHTML='<span>Котик</span> мурлычет от счастья!';const old=button.textContent;button.textContent='😻 Котик доволен!';setTimeout(function(){button.textContent=old;changeStatus()},900)}button.addEventListener('click',pet);document.querySelectorAll('.cat').forEach(function(cat){cat.addEventListener('click',pet)});changeStatus();setInterval(changeStatus,2500);setInterval(function(){progress=(progress+.8)%100;bar.style.width=progress+'%';percent.textContent=Math.round(progress)+'%'},80)})();
</script></body></html>'''},
 {"id":"loading","name":"Загрузка","description":"Минималистичный экран статуса для технического запуска.","html":'''<!doctype html>
<html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="theme-color" content="#070a12"><title>Подготовка сервиса</title><style>*{box-sizing:border-box}body{margin:0;min-height:100vh;display:grid;place-items:center;color:#edf1ff;font-family:Inter,ui-sans-serif,system-ui,sans-serif;background:#070a12}.grid{position:fixed;inset:0;opacity:.3;background-image:linear-gradient(#ffffff0a 1px,transparent 1px),linear-gradient(90deg,#ffffff0a 1px,transparent 1px);background-size:34px 34px;mask-image:radial-gradient(circle at center,#000,transparent 75%)}main{position:relative;width:min(540px,calc(100% - 40px));padding:44px 38px;border:1px solid #ffffff19;border-radius:28px;background:#111726cc;box-shadow:0 28px 90px #0008}.icon{display:grid;place-items:center;width:58px;height:58px;border-radius:18px;background:#78f0cf;color:#07120f;font-size:25px;box-shadow:0 0 35px #78f0cf55}h1{margin:25px 0 10px;font-size:34px;letter-spacing:-.05em}p{margin:0;color:#aab4c9;line-height:1.6}.bar{height:9px;margin:30px 0 15px;overflow:hidden;border-radius:20px;background:#ffffff12}.bar i{display:block;width:42%;height:100%;border-radius:inherit;background:linear-gradient(90deg,#78f0cf,#78b5ff);animation:load 1.8s ease-in-out infinite}.row{display:flex;justify-content:space-between;color:#8d99b0;font-size:12px}@keyframes load{0%{transform:translateX(-100%)}100%{transform:translateX(340%)}}</style></head><body><div class="grid"></div><main><div class="icon">↻</div><h1>Почти готово</h1><p>Сервис запускается и проверяет безопасное соединение. Это займёт совсем немного времени.</p><div class="bar"><i></i></div><div class="row"><span>Подготовка</span><span id="status">Проверяем систему…</span></div></main><script>const s=['Проверяем систему…','Настраиваем доступ…','Завершаем запуск…'];let i=0;setInterval(()=>document.getElementById('status').textContent=s[i++%s.length],2200)</script></body></html>'''}
]
PRESETS=preset_library()

os.makedirs(os.path.dirname(DATA),exist_ok=True)
if not os.path.exists(KEY):
    with open(KEY,"wb") as f: f.write(secrets.token_bytes(32))
with open(KEY,"rb") as f: SESSION_KEY=f.read()
os.chmod(KEY,0o600)
STATE_LOCK=threading.RLock()
LOGIN_LOCK=threading.RLock()
LOGIN_FAILURES=defaultdict(deque)
LOGIN_FAILURES_GLOBAL=deque()
LOGIN_WINDOW=10*60
LOGIN_LIMIT=8
LOGIN_GLOBAL_LIMIT=200

def esc(x): return html.escape(str(x),quote=True)
def hash_password(p):
    salt=secrets.token_bytes(16)
    d=hashlib.scrypt(p.encode(),salt=salt,n=16384,r=8,p=1,dklen=32)
    return base64.b64encode(salt+d).decode()
def check_password(p,h):
    try:
        raw=base64.b64decode(h); salt,exp=raw[:16],raw[16:]
        got=hashlib.scrypt(p.encode(),salt=salt,n=16384,r=8,p=1,dklen=32)
        return secrets.compare_digest(exp,got)
    except Exception:
        return False
def sign(x): return x+"."+hmac.new(SESSION_KEY,x.encode(),hashlib.sha256).hexdigest()
def rotate_session_key():
    global SESSION_KEY
    fresh=secrets.token_bytes(32)
    tmp=KEY+".tmp"
    with open(tmp,"wb") as f:
        f.write(fresh); f.flush(); os.fsync(f.fileno())
    os.chmod(tmp,0o600)
    os.replace(tmp,KEY)
    SESSION_KEY=fresh
def client_id(handler):
    forwarded=handler.headers.get("X-Forwarded-For","")
    candidate=forwarded.split(",")[-1].strip() if forwarded else handler.client_address[0]
    try: return str(ipaddress.ip_address(candidate))
    except ValueError: return "unknown"
def login_blocked(client):
    now=time.monotonic(); cutoff=now-LOGIN_WINDOW
    with LOGIN_LOCK:
        bucket=LOGIN_FAILURES[client]
        while bucket and bucket[0]<cutoff: bucket.popleft()
        while LOGIN_FAILURES_GLOBAL and LOGIN_FAILURES_GLOBAL[0]<cutoff: LOGIN_FAILURES_GLOBAL.popleft()
        if not LOGIN_FAILURES_GLOBAL:
            LOGIN_FAILURES.clear()
            bucket=LOGIN_FAILURES[client]
        return len(bucket)>=LOGIN_LIMIT or len(LOGIN_FAILURES_GLOBAL)>=LOGIN_GLOBAL_LIMIT
def login_failed(client):
    now=time.monotonic()
    with LOGIN_LOCK:
        LOGIN_FAILURES[client].append(now)
        LOGIN_FAILURES_GLOBAL.append(now)
def login_succeeded(client):
    with LOGIN_LOCK: LOGIN_FAILURES.pop(client,None)
def load():
    try:
        with open(DATA,encoding="utf-8") as f: return json.load(f)
    except Exception:
        return {"admin":{"user":"admin","hash":""}}
def save(d):
    t=DATA+".tmp"
    with open(t,"w",encoding="utf-8") as f: json.dump(d,f,ensure_ascii=True,indent=2)
    os.chmod(t,0o600); os.replace(t,DATA)
def primary():
    try:
        with open(PRIMARY,encoding="utf-8") as f: return f.read().strip()
    except Exception: return ""
def users():
    try:
        with open(USERS,encoding="utf-8") as f: return json.load(f).get("users",[])
    except Exception: return []
def selected_connection_specs(form, allow_empty=False):
    registry=connection_store.ensure(CONNECTIONS_FILE,users())
    country=node_api.location_prefix(node_api.load_location(LOCATION_FILE))
    selected=[]
    for item in registry.get("connections",[]):
        if not connection_store.selectable(item): continue
        cid=str(item.get("id",""))
        if form.get("connection_"+cid)!="1": continue
        if not item.get("enabled") or item.get("protocol") not in SUBSCRIPTION_PROTOCOLS:
            continue
        connection_name=str(item.get("name","Подключение"))
        display_name=connection_name if connection_name.startswith(country+" · ") else country+" · "+connection_name
        spec=connection_store.subscription_spec(item)
        spec["name"]=display_name
        selected.append(spec)
    if not selected and not allow_empty: raise connection_store.ConnectionError("Выберите подключение или добавьте внешнюю ссылку.")
    return selected
def traffic():
    try:
        with open(TRAFFIC,encoding="utf-8") as f:
            value=json.load(f)
            return value if isinstance(value,dict) else {}
    except Exception: return {}
def human_bytes(value):
    value=max(0,int(value or 0))
    units=("Б","КБ","МБ","ГБ","ТБ")
    size=float(value)
    for unit in units:
        if size<1024 or unit==units[-1]:
            return ("%.0f"%size if unit=="Б" else "%.1f"%size)+" "+unit
        size/=1024
def traffic_info(uid,state=None):
    state=state or traffic()
    item=state.get(uid,{})
    up=max(0,int(item.get("up",0)))
    down=max(0,int(item.get("down",0)))
    last=max(0,int(item.get("last_change",0)))
    active=bool(item.get("service_active")) and last>0 and time.time()-last<=90
    return {"up":up,"down":down,"total":up+down,"last":last,"active":active,"service":bool(item.get("service_active"))}
def read_site_html():
    try:
        # Keep the author source separate from the generated public files.
        # Reading index.html here used to make the next edit depend on the
        # previous preset's CSS/JS files.
        if os.path.exists(SITE_SOURCE):
            with open(SITE_SOURCE,encoding="utf-8") as f: return f.read()
        with open(SITE_INDEX,encoding="utf-8") as f: return hydrate_legacy_assets(f.read())
    except Exception as e:
        raise RuntimeError("Не удалось прочитать index.html: "+str(e))
def install_public_file(path,raw):
    tmp=path+".tmp"
    try:
        with open(tmp,"wb") as f:
            f.write(raw); f.flush(); os.fsync(f.fileno())
        os.chown(tmp,0,grp.getgrnam("tproxy").gr_gid)
        os.chmod(tmp,0o640)
        os.replace(tmp,path)
    except Exception:
        try: os.unlink(tmp)
        except FileNotFoundError: pass
        raise
def install_private_file(path,raw):
    tmp=path+".tmp"
    try:
        with open(tmp,"wb") as f:
            f.write(raw); f.flush(); os.fsync(f.fileno())
        os.chown(tmp,0,0)
        os.chmod(tmp,0o600)
        os.replace(tmp,path)
    except Exception:
        try: os.unlink(tmp)
        except FileNotFoundError: pass
        raise
def restart_public_site():
    r=subprocess.run(["systemctl","restart","tproxy-server.service"],stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,timeout=30)
    if r.returncode or subprocess.run(["systemctl","is-active","--quiet","tproxy-server.service"],timeout=10).returncode:
        raise RuntimeError((r.stderr or r.stdout or "tproxy-server failed to restart").strip())
    # systemd considers the process active before both HTTP listeners have
    # completed their startup. Wait for the local health endpoint instead of
    # racing the first landing-page request.
    for _ in range(30):
        health=subprocess.run(["curl","-fsS","--noproxy","*","--max-time","2",
                               "http://127.0.0.1:8081/healthz"],
                              stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=4)
        if health.returncode==0: break
        time.sleep(0.5)
    else:
        raise RuntimeError("Relay health endpoint did not become ready after restart")
def fetch_published(path):
    # Resolve the real HTTPS hostname to loopback. This validates Caddy and the
    # relay without depending on public DNS, IPv6 routing or hairpin NAT.
    commands=(
        ["curl","-kfsS","--noproxy","*","--resolve",DOMAIN+":443:127.0.0.1",
         "--connect-timeout","2","--max-time","5","https://"+DOMAIN+path],
        ["curl","-fsS","--noproxy","*","-H","Host: "+DOMAIN,
         "--connect-timeout","2","--max-time","5","http://127.0.0.1:8080"+path],
    )
    last=""
    for attempt in range(12):
        for command in commands:
            result=subprocess.run(command,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,timeout=8)
            if result.returncode==0: return result.stdout
            last=(result.stderr or result.stdout or "relay request failed").strip()
        time.sleep(min(0.5+attempt*0.15,1.5))
    raise RuntimeError("Relay did not publish the landing page after restart: "+last[-300:])
def verify_public_asset(path, marker):
    body=fetch_published(path)
    if marker not in body:
        raise RuntimeError("Relay did not publish "+path+" after restart")
def verify_public_page(css_name,js_name):
    # A query forces the relay's no-store path, avoiding a false success from
    # the five-minute public index cache while a new design is being published.
    stamp=hashlib.sha256(((css_name or "")+(js_name or "")).encode()).hexdigest()[:12]
    body=fetch_published("/?wpp-site-check="+stamp)
    if css_name and ('/'+css_name) not in body:
        raise RuntimeError("Published landing page does not reference its stylesheet")
    if js_name and ('/'+js_name) not in body:
        raise RuntimeError("Published landing page does not reference its script")
def insert_into_head(document,tag):
    """Insert an asset without placing anything before <!doctype html>."""
    closing=re.search(r"</head\s*>",document,flags=re.I)
    if closing:
        return document[:closing.start()]+tag+document[closing.start():]
    opening=re.search(r"<html\b[^>]*>",document,flags=re.I)
    if opening:
        return document[:opening.end()]+"<head>"+tag+"</head>"+document[opening.end():]
    doctype=re.match(r"\s*<!doctype\b[^>]*>",document,flags=re.I)
    position=doctype.end() if doctype else 0
    return document[:position]+"<head>"+tag+"</head>"+document[position:]
def externalize_inline_assets(source):
    # Static public pages intentionally block inline CSS/JS. Keep generated
    # assets at local paths that tproxy-server can serve from public_dir. Data
    # scripts (JSON-LD, import maps and other non-executable payloads) must stay
    # in the HTML exactly where the author put them.
    styles=[]
    def replace_style(match):
        css=match.group(1).strip()
        if not css: return ""
        styles.append(css)
        return '<link rel="stylesheet" href="/panel-site.css">' if len(styles)==1 else ""
    rendered=re.sub(r"<style\b[^>]*>(.*?)</style\s*>",replace_style,source,flags=re.I|re.S)
    scripts=[]
    def replace_script(match):
        attributes=match.group(1) or ""
        type_match=re.search(r'\btype\s*=\s*(["\'])(.*?)\1',attributes,flags=re.I|re.S)
        script_type=(type_match.group(2).strip().lower() if type_match else "")
        executable_types={"","module","text/javascript","application/javascript","text/ecmascript","application/ecmascript"}
        if script_type not in executable_types:
            return match.group(0)
        code=match.group(2).strip()
        if not code: return ""
        scripts.append(code)
        return '<script src="/panel-site.js" defer></script>' if len(scripts)==1 else ""
    rendered=re.sub(r"<script\b(?![^>]*\bsrc\s*=)([^>]*)>(.*?)</script\s*>",replace_script,rendered,flags=re.I|re.S)
    # The relay CSP intentionally rejects style="..." attributes. Convert
    # them to same-origin stylesheet rules so standalone HTML pasted into the
    # editor keeps its layout without enabling unsafe-inline globally.
    inline_styles=[]
    def replace_inline_style(match):
        value=match.group(2).strip()
        if not value: return ""
        index=len(inline_styles)
        marker="wpp-%d"%index
        inline_styles.append('[data-wpp-style="%s"]{%s}'%(marker,value))
        return ' data-wpp-style="'+marker+'"'
    rendered=re.sub(r'\sstyle\s*=\s*(["\'])(.*?)\1',replace_inline_style,rendered,flags=re.I|re.S)
    if inline_styles:
        styles.append("\n".join(inline_styles))
    css="/* WEB PANEL PROXY public CSS */\n"+"\n\n".join(styles) if styles else ""
    javascript="/* WEB PANEL PROXY public JS */\n"+"\n\n".join(scripts) if scripts else ""
    css_name="panel-site-"+hashlib.sha256(css.encode()).hexdigest()[:12]+".css" if css else ""
    js_name="panel-site-"+hashlib.sha256(javascript.encode()).hexdigest()[:12]+".js" if javascript else ""
    if css_name:
        rendered=rendered.replace('/panel-site.css','/'+css_name)
        if '/'+css_name not in rendered:
            rendered=insert_into_head(rendered,'<link rel="stylesheet" href="/'+css_name+'">')
    if js_name:
        rendered=rendered.replace('/panel-site.js','/'+js_name)
    # Never keep a reference to a generated asset unless we generated it in
    # this exact save. It prevents a stale link from a damaged old page.
    if not styles:
        rendered=re.sub(r'<link\b[^>]*\bhref\s*=\s*(["\'])/panel-site(?:-[a-f0-9]{12})?\.css\1[^>]*>\s*',"",rendered,flags=re.I)
    if not scripts:
        rendered=re.sub(r'<script\b[^>]*\bsrc\s*=\s*(["\'])/panel-site(?:-[a-f0-9]{12})?\.js\1[^>]*>\s*</script\s*>\s*',"",rendered,flags=re.I|re.S)
    return rendered,css,javascript,css_name,js_name
def hydrate_legacy_assets(source):
    """Convert pages saved by older panel versions back to one HTML file."""
    css_ref=re.search(r'/((?:panel-site)(?:-[a-f0-9]{12})?\.css)',source,flags=re.I)
    js_ref=re.search(r'/((?:panel-site)(?:-[a-f0-9]{12})?\.js)',source,flags=re.I)
    try:
        css_path=os.path.join(os.path.dirname(SITE_INDEX),css_ref.group(1)) if css_ref else SITE_CSS
        with open(css_path,encoding="utf-8") as f: css=f.read()
    except Exception: css=""
    try:
        js_path=os.path.join(os.path.dirname(SITE_INDEX),js_ref.group(1)) if js_ref else SITE_JS
        with open(js_path,encoding="utf-8") as f: javascript=f.read()
    except Exception: javascript=""
    if css:
        source=re.sub(
            r'<link\b[^>]*\bhref\s*=\s*(["\'])/panel-site(?:-[a-f0-9]{12})?\.css\1[^>]*>',
            '<style>\n'+css+'\n</style>', source, flags=re.I)
    if javascript:
        source=re.sub(
            r'<script\b[^>]*\bsrc\s*=\s*(["\'])/panel-site(?:-[a-f0-9]{12})?\.js\1[^>]*>\s*</script\s*>',
            '<script>\n'+javascript+'\n</script>', source, flags=re.I|re.S)
    return source
def write_site_html(source):
    # Preserve the author's original document in SITE_SOURCE. The public copy
    # references same-origin immutable assets so the relay's strict CSP does
    # not strip the design. JSON-LD, SEO and verification markup stay inline.
    rendered,css,javascript,css_name,js_name=externalize_inline_assets(source)
    raw=rendered.encode("utf-8")
    if not source.strip(): raise ValueError("HTML не может быть пустым")
    if len(source.encode("utf-8"))>MAX_HTML_BYTES: raise ValueError("HTML превышает лимит 1 МБ")
    with STATE_LOCK:
        had_index_backup=os.path.exists(SITE_INDEX)
        had_source_backup=os.path.exists(SITE_SOURCE)
        had_css_backup=os.path.exists(SITE_CSS)
        had_js_backup=os.path.exists(SITE_JS)
        if had_index_backup:
            shutil.copy2(SITE_INDEX,SITE_BACKUP)
            os.chmod(SITE_BACKUP,0o600)
        if had_source_backup:
            shutil.copy2(SITE_SOURCE,SITE_SOURCE_BACKUP)
            os.chmod(SITE_SOURCE_BACKUP,0o600)
        if had_css_backup:
            shutil.copy2(SITE_CSS,SITE_CSS_BACKUP)
            os.chmod(SITE_CSS_BACKUP,0o600)
        if had_js_backup:
            shutil.copy2(SITE_JS,SITE_JS_BACKUP)
            os.chmod(SITE_JS_BACKUP,0o600)
        try:
            css_path=os.path.join(os.path.dirname(SITE_INDEX),css_name) if css_name else ""
            js_path=os.path.join(os.path.dirname(SITE_INDEX),js_name) if js_name else ""
            if css:
                install_public_file(css_path,css.encode("utf-8"))
            if javascript:
                install_public_file(js_path,javascript.encode("utf-8"))
            install_public_file(SITE_INDEX,raw)
            # tproxy-server serves public_dir from memory; a successful
            # restart makes the edited landing page visible immediately.
            restart_public_site()
            if css: verify_public_asset("/"+css_name,"WEB PANEL PROXY public CSS")
            if javascript: verify_public_asset("/"+js_name,"WEB PANEL PROXY public JS")
            verify_public_page(css_name,js_name)
            install_private_file(SITE_SOURCE,source.encode("utf-8"))
            # Keep a few prior immutable assets for rollback/open browser tabs.
            generated=[]
            for name in os.listdir(os.path.dirname(SITE_INDEX)):
                if re.fullmatch(r"panel-site-[a-f0-9]{12}\.(?:css|js)",name):
                    path=os.path.join(os.path.dirname(SITE_INDEX),name)
                    generated.append((os.path.getmtime(path),path))
            for _,path in sorted(generated,reverse=True)[12:]:
                try: os.unlink(path)
                except FileNotFoundError: pass
        except Exception:
            if had_index_backup and os.path.exists(SITE_BACKUP):
                try:
                    install_public_file(SITE_INDEX,open(SITE_BACKUP,"rb").read())
                    if had_css_backup and os.path.exists(SITE_CSS_BACKUP):
                        install_public_file(SITE_CSS,open(SITE_CSS_BACKUP,"rb").read())
                    elif os.path.exists(SITE_CSS):
                        os.unlink(SITE_CSS)
                    if had_js_backup and os.path.exists(SITE_JS_BACKUP):
                        install_public_file(SITE_JS,open(SITE_JS_BACKUP,"rb").read())
                    elif os.path.exists(SITE_JS):
                        os.unlink(SITE_JS)
                    if had_source_backup and os.path.exists(SITE_SOURCE_BACKUP):
                        install_private_file(SITE_SOURCE,open(SITE_SOURCE_BACKUP,"rb").read())
                    elif os.path.exists(SITE_SOURCE):
                        os.unlink(SITE_SOURCE)
                    restart_public_site()
                except Exception: pass
            raise
def custom_presets():
    try:
        with open(CUSTOM_PRESETS_FILE,encoding="utf-8") as stream: value=json.load(stream)
        if not isinstance(value,list): return []
        return [item for item in value if isinstance(item,dict) and
                isinstance(item.get("id"),str) and item["id"].startswith("custom-") and
                isinstance(item.get("name"),str) and isinstance(item.get("description"),str) and
                isinstance(item.get("html"),str)]
    except (OSError,ValueError,TypeError,json.JSONDecodeError):
        return []
def save_custom_presets(items):
    install_private_file(CUSTOM_PRESETS_FILE,json.dumps(items,ensure_ascii=False,indent=2).encode("utf-8"))
def all_presets():
    return PRESETS+custom_presets()
def get_preset(preset_id):
    for preset in all_presets():
        if preset.get("id")==preset_id: return preset
    raise ValueError("Пресет не найден")

def ctl(*args):
    r=subprocess.run([MANAGER,*args],stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,timeout=60)
    if r.returncode:
        if "AccessError: " in r.stderr:raise ValueError(r.stderr.rsplit("AccessError: ",1)[-1].strip())
        raise RuntimeError(r.stderr.strip() or "manager failed")
    return json.loads(r.stdout) if r.stdout.strip() else None
def repair_local_cdn(xray_path):
    """Rebuild WPP-owned local components, validating Caddy before activation."""
    actions=[]
    warnings=[]
    tls=subprocess.run([TLS_SYNC,"--maintain"],stdout=subprocess.PIPE,stderr=subprocess.PIPE,
                       text=True,timeout=90)
    if tls.returncode:
        warnings.append("TLS не синхронизирован: "+((tls.stderr or tls.stdout).strip()[-300:] or "неизвестная ошибка"))
    else:
        actions.append("TLS-сертификаты синхронизированы")
    ctl("sync")
    actions.append("конфигурация Xray и локальные inbound пересобраны")
    original,changed=cdn_doctor.repair_caddyfile(CADDYFILE,xray_path,connection_store.load(CONNECTIONS_FILE))
    try:
        for command in (["caddy","validate","--config",CADDYFILE,"--adapter","caddyfile"],
                        ["systemctl","reload-or-restart","caddy.service"]):
            result=subprocess.run(command,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,timeout=45)
            if result.returncode:
                raise RuntimeError((result.stderr or result.stdout).strip() or "Не удалось применить Caddyfile.")
    except Exception:
        cdn_doctor.restore_caddyfile(CADDYFILE,original)
        subprocess.run(["systemctl","reload-or-restart","caddy.service"],stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL,timeout=30)
        raise
    actions.append("маршруты Caddy восстановлены" if changed else "маршруты Caddy проверены")
    active=subprocess.run(["systemctl","is-active","--quiet","web-panel-proxy-xray.service"],timeout=15)
    caddy_active=subprocess.run(["systemctl","is-active","--quiet","caddy.service"],timeout=15)
    if active.returncode or caddy_active.returncode:
        raise RuntimeError("После ремонта одна из локальных служб не запустилась.")
    actions.append("службы Xray и Caddy работают")
    return actions,warnings
def subscription_registry():
    try:
        with open(USERS,encoding="utf-8") as f:
            return json.load(f).get("subscriptions",[])
    except FileNotFoundError:
        return []
def subscription_dashboard_token(token):
    return hmac.new(SESSION_KEY,b"subscription-dashboard:"+str(token).encode(),hashlib.sha256).hexdigest()
def direct_profile_token(user_id,secret):
    # A regular vless:// or hysteria2:// URI cannot carry Xray DNS/routing
    # rules.  This opaque, stable URL serves one complete client profile.
    value=str(user_id)+"\0"+str(secret)
    return hashlib.sha256(value.encode()).hexdigest()
def direct_profile_url(user,secret=None):
    selected=str(secret if secret is not None else user.get("secret", ""))
    return "https://"+DOMAIN+DIRECT_PROFILE_PREFIX+direct_profile_token(user.get("id", ""),selected)
def direct_profile_config(user,secret):
    # Older standalone users may lack connection_id on disk. Resolve them the
    # same way as the users page before looking up per-connection routing.
    selected=copy.deepcopy(user)
    registry=connection_store.ensure(CONNECTIONS_FILE,[selected],persist=False)
    connection=connection_store.get(registry,str(selected.get("connection_id","")))
    if connection is None or not connection.get("enabled",True):
        raise LookupError("Connection is unavailable")
    labels={"vless":"VLESS","hysteria":"Hysteria2"}
    name=str(connection.get("name") or labels[selected["protocol"]])
    link=proxy_link(selected["protocol"],secret,selected.get("backend_port",443),name,selected.get("username",""))
    # A broken routing store must not silently downgrade a routed profile to a
    # plain VLESS link: surface a retryable error instead.
    profiles=routing_store.load(ROUTING_FILE).get("profiles",{})
    profile=profiles.get(str(connection["id"]))
    title=str(selected.get("name") or name)
    if isinstance(profile,dict) and profile.get("enabled",True):
        return routing_store.xray_config(link,profile,title)
    return routing_store.plain_xray_config(link,title)
def subscription_device_name(user_agent):
    value=str(user_agent or "").lower()
    if "android" in value: return "Android"
    if any(x in value for x in ("iphone","ipad","ios")): return "iPhone / iPad"
    if "windows" in value: return "Windows"
    if any(x in value for x in ("macintosh","mac os")): return "macOS"
    if "linux" in value: return "Linux"
    return "Устройство"
def ctl_subscription(request):
    # Tokens and hardware identifiers never appear in process arguments.
    try:
        r=subprocess.run([MANAGER,"subscription"],input=json.dumps(request),stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE,text=True,timeout=180)
        if not r.returncode:
            value=json.loads(r.stdout)
            if isinstance(value,dict): return value
    except (OSError,subprocess.TimeoutExpired,ValueError):
        pass
    return {"ok":False,"status":503,"message":"Менеджер занят или недоступен. Повторите позже."}
def ctl_manager_json(command,request):
    r=subprocess.run([MANAGER,command],input=json.dumps(request),stdout=subprocess.PIPE,
                     stderr=subprocess.PIPE,text=True,timeout=600 if command.startswith("cascade-") or command == "ssh-cascade" else 180)
    if r.returncode:
        message=r.stderr.strip() or "manager failed"
        marker="ServiceError: "
        if marker in message:
            raise extra_protocols.ServiceError(message.rsplit(marker,1)[-1].strip())
        for marker in ("ValueError: ","AccessError: ","ConnectionError: ","CascadeError: "):
            if marker in message: raise ValueError(message.rsplit(marker,1)[-1].strip())
        raise RuntimeError(message)
    value=json.loads(r.stdout)
    if not isinstance(value,dict): raise RuntimeError("manager returned invalid JSON")
    return value
def federation_id(subscription_id,device_id):
    return hashlib.sha256((DOMAIN+":"+subscription_id+":"+device_id).encode()).hexdigest()
def purge_remote_profiles(subscription,device_id=None):
    if not subscription: return
    devices=[d for d in subscription.get("devices",[]) if device_id is None or d.get("id")==device_id]
    for node in node_api.load_nodes(NODES_FILE):
        if not node.get("enabled",True): continue
        for device in devices:
            try: node_api.delete_profile(node,federation_id(subscription.get("id",""),device.get("id","")))
            except node_api.NodeError as exc:
                print("node profile cleanup failed:",node.get("url"),str(exc),file=sys.stderr,flush=True)
def purge_remote_profiles_async(subscription,device_id=None):
    if not subscription: return
    threading.Thread(target=purge_remote_profiles,args=(subscription,device_id),
                     name="wpp-node-cleanup",daemon=True).start()
def allow_subscription_request(client):
    now=time.monotonic()
    with SUB_RATE_LOCK:
        for key in list(SUB_REQUESTS):
            if SUB_REQUESTS[key][0]<now-60: del SUB_REQUESTS[key]
        if client not in SUB_REQUESTS:
            if len(SUB_REQUESTS)>=2048: return False
            SUB_REQUESTS[client]=[now,0]
        SUB_REQUESTS[client][1]+=1
        return SUB_REQUESTS[client][1]<=30
def validate_html(source):
    if not source.strip(): raise ValueError("HTML не может быть пустым")
    if len(source.encode("utf-8"))>MAX_HTML_BYTES: raise ValueError("HTML превышает лимит 1 МБ")
    return source
def web_link(secret):
    return "https://t.me/webproxy?server="+DOMAIN+"&secret="+secret
def mtproto_link(secret,port):
    # Keep the 32-hex server secret unchanged, but request Telegram's random
    # packet-padding mode on the client. This makes MTProxy substantially less
    # likely to be rejected by networks that identify its packet sizes.
    client_secret=secret if secret.startswith("dd") else "dd"+secret
    return "https://t.me/proxy?server="+MTPROTO_HOST+"&port="+str(int(port))+"&secret="+client_secret
def xray_path():
    with open(XRAY_PATH_FILE,encoding="utf-8") as f: value=f.read().strip()
    if not cdn.valid_path_root(value): raise RuntimeError("Некорректный путь VLESS")
    return value
def proxy_user(protocol,secret):
    return next((u for u in users() if u.get("protocol")==protocol and any(
        secrets.compare_digest(str(candidate),str(secret)) for candidate in
        (u.get("device_secrets") if isinstance(u.get("device_secrets"),list) else [u.get("secret","")]))),None)
def proxy_connection(user):
    if not user: return None
    try:
        registry=connection_store.load(CONNECTIONS_FILE)
        return connection_store.get(registry,user.get("connection_id",""))
    except Exception:
        return None
def awg_config_for(user,name):
    if os.path.isfile(AWG_BRIDGE_STATE+".transaction"):
        raise connection_store.ssh_cascade.SSHError("Мост сейчас сохраняется. Повторите скачивание после завершения.")
    registry=connection_store.load(CONNECTIONS_FILE)
    if not user.get("connection_id"):
        matches=[row for row in registry["connections"] if row.get("protocol")==user["protocol"]
                 and row.get("config",{}).get("port")==int(user["backend_port"])]
        if len(matches)==1:
            user={**user,"connection_id":matches[0]["id"]}
    connection=connection_store.get(registry,user.get("connection_id",""))
    if connection is None or connection.get("protocol")!=user["protocol"]:
        raise connection_store.ssh_cascade.SSHError("Подключение для этого AWG-профиля не найдено.")
    if connection.get("config",{}).get("port") not in (0,None,int(user["backend_port"])):
        raise connection_store.ssh_cascade.SSHError("UDP-порт клиента расходится с настройками подключения AWG.")
    state=connection_store.ssh_cascade.load(AWG_BRIDGE_STATE)
    connection_store.ssh_cascade.awg_entry(connection,state,int(user["backend_port"]))
    try: route_state=routing_store.load(ROUTING_FILE)
    except routing_store.RoutingError: route_state={"profiles":{},"awg_profiles":{}}
    routes=routing_store.awg_allowed_ips(route_state,connection["id"])
    return awg.client_config(user,DOMAIN,name,routes,connection=connection)

def proxy_connection_name(user,fallback):
    if not user: return fallback
    connection=proxy_connection(user)
    return str(connection.get("name") or fallback) if connection else fallback
def connections_with_runtime(connections):
    """Attach the currently applied inbound for the authenticated editor UI."""
    result=copy.deepcopy(connections)
    try: cascade_entries=cascade_store.load(CASCADE_STATE_FILE)["entries"]
    except cascade_store.CascadeError: cascade_entries={}
    try:
        with open(XRAY_RUNTIME_CONFIG,encoding="utf-8") as stream: runtime=json.load(stream)
        by_tag={str(item.get("tag","")):item for item in runtime.get("inbounds",[]) if isinstance(item,dict)}
    except (OSError,ValueError): by_tag={}
    try: routing_profiles=routing_store.load(ROUTING_FILE).get("profiles",{})
    except routing_store.RoutingError: routing_profiles={}
    for item in result:
        protocol=item.get("protocol")
        cfg=item.get("config") if isinstance(item.get("config"),dict) else {}
        if wpp_ip_mode.is_reality(item):
            # The public editor must never receive the private REALITY key.
            item["runtime_inbound"]={}
            item["runtime_routing"]={}
            continue
        tag=connection_store.inbound_tag(item) if protocol in ("vless","hysteria") else ""
        if tag and tag in by_tag:
            item["runtime_inbound"]=copy.deepcopy(by_tag[tag])
            settings=item["runtime_inbound"].get("settings",{})
            if isinstance(settings.get("clients"),list):
                settings["clients"]=[client for client in settings["clients"] if not str(client.get("email","")).startswith("cascade:")]
        elif tag:
            bucket=connection_store._xray_bucket(item)
            if protocol=="vless":
                ports={"direct":10000,"cdn":10001,"beget":10002,"selectel":10003,"vk":10004,"timeweb":10005}
                base={"tag":tag,"listen":"127.0.0.1","port":ports[bucket],"protocol":"vless",
                      "settings":{"clients":[],"decryption":"none"},
                      "streamSettings":{"network":"xhttp","security":"none","xhttpSettings":cdn.server_xhttp(cdn.endpoint_path(xray_path(),bucket),True if bucket=="cdn" else bucket)},
                      "sniffing":{"enabled":True,"destOverride":["http","tls","quic"],"routeOnly":True}}
            else:
                base={"tag":tag,"listen":"0.0.0.0","port":8443,"protocol":"hysteria",
                      "settings":{"version":2,"clients":[]},
                      "streamSettings":{"network":"hysteria","security":"tls","tlsSettings":{"alpn":["h3"],"minVersion":"1.3","certificates":[{"certificateFile":"/etc/web-panel-proxy-xray/tls/domain.crt","keyFile":"/etc/web-panel-proxy-xray/tls/domain.key"}]},"hysteriaSettings":{"version":2,"udpIdleTimeout":60}},
                      "sniffing":{"enabled":True,"destOverride":["http","tls","quic"],"routeOnly":True}}
            item["runtime_inbound"]=connection_store.apply_server_advanced(base,item.get("advanced",{}),protocol)
        item["shared_inbound_names"]=[other.get("name",other.get("id","")) for other in result
            if other.get("id")!=item.get("id") and tag and connection_store._xray_bucket(other)==connection_store._xray_bucket(item)]
        cascade=cascade_store.clean_plan(cfg.get("cascade"))
        item["cascade_ready"]=cascade_entries.get(item.get("id"),{}).get("plan_hash")==cascade_store.plan_hash(cascade)
        profile=routing_profiles.get(str(item.get("id","")))
        if isinstance(profile,dict) and profile.get("enabled",True):
            try:
                item["runtime_routing"]={"dns":routing_store.dns_config(profile),
                                         "routing":routing_store.routing_config(profile)}
            except routing_store.RoutingError:
                item["runtime_routing"]={}
        else: item["runtime_routing"]={}
    return result
def proxy_link(protocol,secret,port=443,name="Proxy",username=""):
    if protocol=="mtproto": return mtproto_link(secret,port)
    if protocol=="web": return web_link(secret)
    protocol_label={"vless":"VLESS","hysteria":"Hysteria2","awg20":"AWG 2.0","awg31":"AWG 3.1"}.get(protocol,protocol)
    user=proxy_user(protocol,secret)
    if not (name.startswith("🌐") or (name and 0x1F1E6 <= ord(name[0]) <= 0x1F1FF)):
        name=node_api.node_connection_label(node_api.load_location(LOCATION_FILE),proxy_connection_name(user,protocol_label))
    label=quote(name or "Proxy",safe="")
    if protocol=="vless":
        connection=proxy_connection(user)
        if wpp_ip_mode.is_reality(connection):
            reality=wpp_ip_mode.load_reality()
            route=connection_store.ssh_cascade.apply_client({"address":reality["address"],"port":wpp_ip_mode.PORT},connection)
            return wpp_ip_mode.link(reality,secret,label,route)
        route=cdn.vless_route(DOMAIN,user.get("cdn") if user else None)
        if connection:
            route=connection_store.apply_client_advanced(route,connection.get("advanced",{}))
            route=connection_store.ssh_cascade.apply_client(route,connection)
        route_path=cdn.client_endpoint_path(xray_path(),route.get("path_variant","cdn" if route["enabled"] else "direct"))
        if connection:
            xhttp=connection.get("advanced",{}).get("inbound",{}).get("streamSettings",{}).get("xhttpSettings",{})
            route_path=connection_store.client_path(connection,xray_path())
            if xhttp.get("mode") and xhttp["mode"]!="auto":
                route["mode"]=xhttp["mode"]
                if route.get("extra") and "mode" in route["extra"]: route["extra"]["mode"]=xhttp["mode"]
            route["extra"]={**(route.get("extra") or {}),**{key:value for key,value in xhttp.items() if key not in ("path","mode","host")}}
        query_values={"encryption":"none","security":"tls","sni":route["sni"],"fp":route["fingerprint"],"type":"xhttp","host":route["host"],"path":route_path,"mode":route["mode"],"alpn":",".join(route.get("alpn") or ["h2"])}
        if route.get("extra"):
            query_values["extra"]=json.dumps(route["extra"],ensure_ascii=True,separators=(",",":"))
        query=urlencode(query_values)
        return "vless://"+quote(secret,safe="-")+"@"+route["address"]+":"+str(route.get("port",443))+"?"+query+"#"+label
    if protocol=="hysteria":
        route=connection_store.ssh_cascade.apply_client({"address":DOMAIN,"port":443},proxy_connection(user))
        query=urlencode({"sni":DOMAIN,"alpn":"h3"})
        return "hysteria2://"+quote(secret,safe="-")+"@"+route["address"]+":"+str(route["port"])+"/?"+query+"#"+label
    if protocol in awg.PROTOCOLS:
        user=next((u for u in users() if u.get("protocol")==protocol and secrets.compare_digest(str(u.get("secret","")),str(secret))),None)
        if user is None: raise RuntimeError("Профиль AWG не найден")
        try: return awg_config_for(user,name)
        except connection_store.ssh_cascade.SSHError: return ""
    if protocol in extra_protocols.PROTOCOLS:
        user=proxy_user(protocol,secret)
        connection=proxy_connection(user)
        if user is None or connection is None: raise RuntimeError("Профиль Naive/Mieru не найден")
        return extra_protocols.client_link(user,connection,DOMAIN,name)
    raise RuntimeError("Неизвестный протокол")
def qr_png_bytes(link):
    return subprocess.run([QR,"-o","-","-t","PNG","-s","8","-m","2",link],
                          stdout=subprocess.PIPE,stderr=subprocess.PIPE,check=True,timeout=10).stdout
def layout(title,body,active=""):
    return page_layout(title,body,PANEL_PATH,active,DOMAIN)

class Handler(BaseHTTPRequestHandler):
    timeout=20
    def log_message(self,*a): pass
    def send_html(self,s,code=200,*,connect_origin=""):
        b=s.encode(); self.send_response(code); self.send_header("Content-Type","text/html; charset=utf-8"); self.send_header("Content-Length",str(len(b))); self.send_header("Cache-Control","no-store"); self.send_header("X-Frame-Options","DENY"); self.send_header("X-Content-Type-Options","nosniff"); self.send_header("Referrer-Policy","no-referrer")
        # srcdoc is inline content. Deny network frame navigations as well as
        # requests from within the sandbox, including location/meta refresh.
        self.send_header("Content-Security-Policy","default-src 'none'; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; media-src 'self'; connect-src 'self'"+(" "+connect_origin if connect_origin else "")+"; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'")
        self.end_headers(); self.wfile.write(b)
    def send_data(self,body,code=200,mime="text/plain; charset=utf-8",headers=None):
        raw=body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type",mime)
        self.send_header("Content-Length",str(len(raw)))
        self.send_header("Cache-Control","no-store, private")
        self.send_header("X-Content-Type-Options","nosniff")
        self.send_header("Referrer-Policy","no-referrer")
        for key,value in (headers or {}).items(): self.send_header(key,str(value))
        self.end_headers()
        self.wfile.write(raw)
    def send_static_text(self,body,mime):
        raw=body.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type",mime)
        self.send_header("Content-Length",str(len(raw)))
        self.send_header("Cache-Control","public, max-age=31536000, immutable")
        self.send_header("X-Content-Type-Options","nosniff")
        self.send_header("Referrer-Policy","no-referrer")
        self.end_headers()
        self.wfile.write(raw)
    def send_json(self,value,code=200):
        self.send_data(json.dumps(value,ensure_ascii=True),code,"application/json")
    def send_png(self,b):
        self.send_response(200); self.send_header("Content-Type","image/png"); self.send_header("Cache-Control","no-store"); self.send_header("Content-Length",str(len(b))); self.end_headers(); self.wfile.write(b)
    def send_download(self,b,filename):
        self.send_response(200); self.send_header("Content-Type","application/zip")
        self.send_header("Content-Disposition",'attachment; filename="'+filename+'"')
        self.send_header("Cache-Control","no-store, private"); self.send_header("Pragma","no-cache")
        self.send_header("X-Content-Type-Options","nosniff"); self.send_header("Content-Length",str(len(b)))
        self.end_headers(); self.wfile.write(b)
    def send_logo(self,b):
        self.send_response(200); self.send_header("Content-Type","image/png"); self.send_header("Cache-Control","public, max-age=86400"); self.send_header("Content-Length",str(len(b))); self.end_headers(); self.wfile.write(b)
    def send_mp4(self,path):
        try: size=os.path.getsize(path)
        except OSError:
            self.send_html("Video not found",404); return
        start,end=0,size-1
        partial=False
        value=self.headers.get("Range","")
        if value:
            match=re.fullmatch(r"bytes=(\d*)-(\d*)",value.strip())
            if not match:
                self.send_response(416); self.send_header("Content-Range",f"bytes */{size}"); self.end_headers(); return
            if match.group(1): start=int(match.group(1))
            elif match.group(2): start=max(0,size-int(match.group(2)))
            if match.group(2) and match.group(1): end=min(size-1,int(match.group(2)))
            if start<0 or start>=size or end<start:
                self.send_response(416); self.send_header("Content-Range",f"bytes */{size}"); self.end_headers(); return
            partial=True
        length=end-start+1
        with open(path,"rb") as stream:
            stream.seek(start); data=stream.read(length)
        self.send_response(206 if partial else 200)
        self.send_header("Content-Type","video/mp4")
        self.send_header("Accept-Ranges","bytes")
        if partial: self.send_header("Content-Range",f"bytes {start}-{end}/{size}")
        self.send_header("Cache-Control","public, max-age=86400")
        self.send_header("Content-Length",str(len(data)))
        self.send_header("X-Content-Type-Options","nosniff")
        self.end_headers(); self.wfile.write(data)
    def send_svg(self,b):
        self.send_response(200); self.send_header("Content-Type","image/svg+xml"); self.send_header("Cache-Control","public, max-age=604800, immutable"); self.send_header("Content-Length",str(len(b))); self.send_header("X-Content-Type-Options","nosniff"); self.end_headers(); self.wfile.write(b)
    def redirect(self,p):
        self.send_response(303); self.send_header("Location",PANEL_PATH+p if p.startswith("/") else p); self.end_headers()
    def form(self,max_bytes=MAX_HTML_BYTES*3+8192):
        try: n=int(self.headers.get("Content-Length","0"))
        except ValueError: n=0
        if n < 0 or n > max_bytes: raise ValueError("Invalid form size")
        return {k:v[-1] for k,v in parse_qs(self.rfile.read(n).decode("utf-8"),max_num_fields=48).items()}
    def auth(self):
        c=cookies.SimpleCookie(self.headers.get("Cookie","")); v=c.get("sid")
        if not v:return False
        try:
            x,_=v.value.rsplit(".",1)
            issued=int(x.split("-",1)[0])
            return secrets.compare_digest(sign(x),v.value) and 0 <= time.time()-issued < 86400
        except Exception:
            return False
    def require_panel_session(self,path):
        if not PANEL_PATH or not (path==PANEL_PATH or path.startswith(PANEL_PATH+"/")):
            self.send_data("Not found",404)
            return False
        if not self.auth():
            self.redirect("/login")
            return False
        return True
    def session_cookie(self,value,max_age):
        # Caddy supplies this header for public requests.  Keeping Secure for
        # HTTPS prevents accidental exposure, while loopback diagnostics still
        # receive a usable cookie.
        secure="; Secure" if self.headers.get("X-Forwarded-Proto","").lower()=="https" else ""
        return f"sid={value}; Path={PANEL_PATH}; Max-Age={max_age}; HttpOnly{secure}; SameSite=Lax"
    def csrf(self):
        c=cookies.SimpleCookie(self.headers.get("Cookie","")); v=c.get("sid")
        if not v: return ""
        return hmac.new(SESSION_KEY,b"csrf:"+v.value.encode(),hashlib.sha256).hexdigest()
    def valid_csrf(self,form):
        return secrets.compare_digest(form.get("csrf",""),self.csrf())
    def api_auth(self):
        if node_api.bearer_valid(self.headers.get("Authorization",""),API_KEY): return True
        self.send_response(401); self.send_header("WWW-Authenticate",'Bearer realm="WPP API"')
        self.send_header("Content-Type","application/json"); body=b'{"ok":false,"message":"Unauthorized"}'
        self.send_header("Content-Length",str(len(body))); self.send_header("Cache-Control","no-store"); self.end_headers(); self.wfile.write(body)
        return False
    def json_request(self,maximum=65536):
        try: length=int(self.headers.get("Content-Length","0"))
        except ValueError: raise ValueError("Invalid content length")
        if length<2 or length>maximum: raise ValueError("Invalid JSON size")
        value=json.loads(self.rfile.read(length).decode("utf-8"))
        if not isinstance(value,dict): raise ValueError("JSON object required")
        return value
    def send_domain_progress(self,job):
        body,origin=domain_progress(PANEL_PATH,job)
        self.send_html(layout("Подключение домена",body,"settings"),connect_origin=origin)

    def do_GET(self):
        path=urlparse(self.path).path
        if path.startswith(node_api.API_PREFIX+"/"):
            if not self.api_auth(): return
            if path==node_api.API_PREFIX+"/status":
                loc=node_api.load_location(LOCATION_FILE)
                self.send_json({"ok":True,"api_version":1,"version":"3.0.3","domain":DOMAIN,
                    "location":loc,"capabilities":["vless","hysteria","federation",cascade_store.CAPABILITY]}); return
            if path==node_api.API_PREFIX+"/cascade/health":
                try:self.send_json(ctl_manager_json('cascade-health',{}))
                except Exception:self.send_json({'ok':False,'message':'Диагностика служб недоступна.'},503)
                return
            if path==node_api.API_PREFIX+"/cascade/status":
                try: self.send_json(ctl_manager_json("cascade-status",{}))
                except Exception: self.send_json({"ok":False,"message":"Служебный вход VLESS недоступен."},503)
                return
            if path==node_api.API_PREFIX+"/profiles":
                result=[]
                for user in users():
                    if user.get("subscription_id"): continue
                    result.append({"id":user["id"],"name":user["name"],"protocol":user["protocol"],
                        "enabled":user.get("enabled",True),"link":proxy_link(user["protocol"],user["secret"],user.get("backend_port",443),user["name"],user.get("username",""))})
                self.send_json({"ok":True,"profiles":result}); return
            self.send_json({"ok":False,"message":"Not found"},404); return
        if path.startswith(SUB_PREFIX):
            self.serve_subscription(path[len(SUB_PREFIX):]); return
        if path.startswith(DIRECT_PROFILE_PREFIX):
            self.serve_direct_profile(path[len(DIRECT_PROFILE_PREFIX):]); return
        if path==PANEL_PATH+"/__assets/app.css":
            self.send_static_text(PANEL_CSS,"text/css; charset=utf-8")
            return
        if path==PANEL_PATH+"/__assets/app.js":
            script=PANEL_COMMON_JS.strip()
            if script.startswith("<script>"): script=script[8:]
            if script.endswith("</script>"): script=script[:-9]
            self.send_static_text(script,"application/javascript; charset=utf-8")
            return
        if path==PANEL_PATH+"/__assets/awg-routing-guide.mp4":
            self.send_mp4(AWG_GUIDE)
            return
        if path.startswith(PANEL_PATH+"/domain-ready/"):
            origin=self.headers.get("Origin","")
            job_id=path.rsplit("/",1)[1]
            if wpp_domain_web.ready(job_id,origin,DOMAIN):
                self.send_data('{"ready":true}',mime="application/json",headers={
                    "Access-Control-Allow-Origin":origin,"Vary":"Origin"})
            else:
                self.send_data("",404)
            return
        if path==PANEL_PATH+"/__health":
            self.send_response(200)
            self.send_header("Content-Type","text/plain; charset=utf-8")
            self.send_header("Cache-Control","no-store")
            body=b"OK"
            self.send_header("Content-Length",str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path==PANEL_PATH+"/__logo":
            try:
                with open(LOGO,"rb") as f: logo=f.read()
                self.send_logo(logo)
            except OSError:
                self.send_html("Logo not found",404)
            return

        flag_match=re.fullmatch(re.escape(PANEL_PATH)+r"/__flag/([a-z]{2})\.svg",path)
        if flag_match:
            flag_path=os.path.join(FLAGS,flag_match.group(1)+".svg")
            if not os.path.isfile(flag_path): flag_path=os.path.join(FLAGS,"un.svg")
            try:
                with open(flag_path,"rb") as stream: flag_data=stream.read(131073)
                if len(flag_data)>131072: raise OSError("flag is too large")
                self.send_svg(flag_data)
            except OSError:
                self.send_html("Flag not found",404)
            return

        if path==PANEL_PATH+"/login":
            self.send_html(login_ui(PANEL_PATH)); return
        if path==PANEL_PATH+"/logout":
            self.send_response(303); self.send_header("Set-Cookie",self.session_cookie("",0)); self.send_header("Location",PANEL_PATH+"/login"); self.end_headers(); return
        if not self.require_panel_session(path): return

        if wpp_ip_mode.is_ip(DOMAIN) and path in {PANEL_PATH+name for name in ("/nodes","/cdn-doctor","/smartdns","/smartdns-status","/smartdns-access","/smartdns-profile","/smartdns-installer")}:
            self.send_html(layout("Требуется домен",'<p class="note">Этот раздел будет доступен после добавления домена.</p>',"settings"),403);return

        if path==PANEL_PATH or path==PANEL_PATH+"/":
            self.redirect("/dashboard"); return

        if path in (PANEL_PATH+"/dashboard",PANEL_PATH+"/dashboard-data"):
            try: hours=int(parse_qs(urlparse(self.path).query).get("hours",["1"])[0])
            except ValueError: hours=1
            if hours not in (1,6,24): hours=1
            profiles=[{"id":"primary","name":"Основной WEB Proxy","secret":primary(),"protocol":"web","enabled":True,"backend_port":443}]+users()
            body=dashboard_body(server_metrics.dashboard_data(hours),subscription_registry(),profiles,traffic(),
                                PANEL_PATH,DOMAIN,self.csrf(),proxy_link,web_updates.current_version(),hours)
            if path.endswith("/dashboard-data"):
                self.send_json({"html":body,"update":web_updates.get_status()})
            else:
                self.send_html(layout("Дашборд",dashboard_page(body,PANEL_PATH,self.csrf()),"dashboard"))
            return

        if path==PANEL_PATH+'/clients-state':
            profiles=[{'id':'primary','name':'Основной WEB Proxy','secret':primary(),'protocol':'web','enabled':True,'backend_port':443}]+users()
            records=client_records(subscription_registry(),profiles,traffic(),DOMAIN,proxy_link)
            clients=[{'id':r['id'],'name':r['name'],'kind':r['kind'],'enabled':r['enabled'],
                'protocols':r['protocols'],'devices':r['devices'],'limit':r['limit'],**r['totals']} for r in records]
            clients.extend({'id':'openflux-'+p['id'],'name':p.get('name','OpenFlux'),'kind':'openflux',
                'enabled':bool(p.get('enabled',True)),'protocols':['openflux'],'devices':0,'limit':0,
                'up':0,'down':0,'active':bool(p.get('active',False))} for p in openflux.profile_states())
            self.send_json({'clients':clients})
            return

        if path==PANEL_PATH+'/cascade-monitor':
            try:self.send_json(cascade_ops_store.public_view())
            except Exception:self.send_json({'ok':False,'message':'Не удалось прочитать мониторинг.'},503)
            return

        if path==PANEL_PATH+'/preset-preview':
            preset_id=parse_qs(urlparse(self.path).query).get('id',[''])[0]
            if not re.fullmatch(r'custom-[0-9a-f]{16}',preset_id):
                self.send_json({'ok':False,'message':'Заглушка не найдена.'},404);return
            try: preset=get_preset(preset_id)
            except ValueError:
                self.send_json({'ok':False,'message':'Заглушка не найдена.'},404);return
            self.send_json({'ok':True,'document':thumbnail_document(preset['html'])});return

        if path==PANEL_PATH+'/client-editor':
            uid=parse_qs(urlparse(self.path).query).get('id',[''])[0]
            if uid!='primary' and not re.fullmatch(r'[0-9a-f]{16}',uid):
                self.send_json({'ok':False,'message':'Клиент не найден.'},404);return
            current_users=users()
            registry=connection_store.ensure(CONNECTIONS_FILE,current_users)
            profiles=[{'id':'primary','name':'Основной WEB Proxy','secret':primary(),'protocol':'web','enabled':True,'backend_port':443}]+current_users
            try:routing_profiles=routing_store.load(ROUTING_FILE).get('profiles',{})
            except routing_store.RoutingError:routing_profiles={}
            counters=traffic()
            records=client_records(subscription_registry(),profiles,counters,DOMAIN,proxy_link,routing_profiles,direct_profile_url)
            record=next((row for row in records if str(row['id'])==uid),None)
            if record is None:self.send_json({'ok':False,'message':'Клиент не найден.'},404);return
            markup=client_editor(record,profiles,PANEL_PATH,DOMAIN,self.csrf(),counters,proxy_link,registry['connections'],routing_profiles,direct_profile_url)
            self.send_json({'ok':True,'html':markup});return
        if path==PANEL_PATH+"/users":
            current_users=users()
            registry=connection_store.ensure(CONNECTIONS_FILE,current_users)
            profiles=[{"id":"primary","name":"Основной WEB Proxy","secret":primary(),"protocol":"web","enabled":True,"backend_port":443}]+current_users
            try: routing_profiles=routing_store.load(ROUTING_FILE).get("profiles",{})
            except routing_store.RoutingError: routing_profiles={}
            body=users_ui(subscription_registry(),profiles,traffic(),PANEL_PATH,DOMAIN,self.csrf(),proxy_link,
                          openflux.profile_states(),registry["connections"],
                          node_api.location_prefix(node_api.load_location(LOCATION_FILE)),
                          routing_profiles,direct_profile_url,lazy_editor_url=PANEL_PATH+'/client-editor')
            self.send_html(layout("Клиенты",body,"users")); return
        if path==PANEL_PATH+"/connections":
            current_users=users()
            registry=connection_store.ensure(CONNECTIONS_FILE,current_users)
            body=connections_ui(connections_with_runtime(registry["connections"]),current_users,PANEL_PATH,self.csrf(),subscription_registry(),openflux.profile_states(),
                cascade_options={"nodes":[node_api.public_node(n) for n in node_api.load_nodes(NODES_FILE)],"local":node_api.load_location(LOCATION_FILE),"domain":DOMAIN})
            self.send_html(layout("Подключения",body,"connections")); return
        if path in (PANEL_PATH+'/monitoring',PANEL_PATH+'/cascade'):
            current_users=users()
            registry=connection_store.ensure(CONNECTIONS_FILE,current_users)
            nodes=[node_api.public_node(node) for node in node_api.load_nodes(NODES_FILE)]
            if path.endswith('/monitoring'):
                body=cascade_ui_store.monitoring_page(registry['connections'],nodes,DOMAIN,PANEL_PATH,self.csrf())
                self.send_html(layout('Мониторинг',body,'monitoring'))
            else:
                body=cascade_ui_store.page(registry['connections'],nodes,node_api.load_location(LOCATION_FILE),DOMAIN,PANEL_PATH,self.csrf())
                self.send_html(layout('Каскад',body,'cascade'))
            return
        if path==PANEL_PATH+"/routing":
            current_users=users()
            registry=connection_store.ensure(CONNECTIONS_FILE,current_users)
            try: routing_state=routing_store.load(ROUTING_FILE)
            except routing_store.RoutingError: routing_state={"schema":1,"profiles":{},"awg_profiles":{}}
            body=routing_ui(registry["connections"],routing_state,PANEL_PATH,self.csrf())
            self.send_html(layout("Маршрутизация",body,"routing")); return
        if path==PANEL_PATH+"/cdn-doctor":
            body=cdn_doctor_ui(users(),PANEL_PATH,self.csrf())
            self.send_html(layout("CDN Doctor",body,"cdn-doctor")); return
        if path==PANEL_PATH+"/nodes":
            body=nodes_ui([node_api.public_node(n) for n in node_api.load_nodes(NODES_FILE)],
                          node_api.load_location(LOCATION_FILE),node_api.make_connection_token(DOMAIN,API_KEY),PANEL_PATH,self.csrf())
            self.send_html(layout("Ноды",body,"nodes")); return
        if path==PANEL_PATH+"/updates":
            self.send_html(layout("Обновления",updates_ui(PANEL_PATH,self.csrf(),web_updates.current_version()),"updates")); return
        if path==PANEL_PATH+"/subscriptions":
            self.redirect("/users"); return
        if path==PANEL_PATH+"/update-status":
            self.send_json(web_updates.get_status()); return
        if path==PANEL_PATH+"/component-status":
            self.send_json(components.status()); return
        if path==PANEL_PATH+"/openflux-qr":
            profile_id=parse_qs(urlparse(self.path).query).get("id",[""])[0]
            profile=next((item for item in openflux.profile_states() if item.get("id")==profile_id),None)
            if profile is None: self.send_html("Not found",404); return
            try: self.send_png(qr_png_bytes(openflux_import_uri(profile)))
            except (OSError,subprocess.SubprocessError):
                self.send_json({'message':'Не удалось сформировать QR OpenFlux. Проверьте qrencode на сервере.'},503)
            return
        if path==PANEL_PATH+"/subscription-qr":
            sid=parse_qs(urlparse(self.path).query).get("id",[""])[0]
            sub=next((s for s in subscription_registry() if s["id"]==sid),None)
            if sub is None: self.send_html("Not found",404); return
            try: self.send_png(qr_png_bytes(subscription_public_url(DOMAIN,sub)))
            except (OSError,subprocess.SubprocessError): self.send_json({'message':'Не удалось сформировать QR. Проверьте qrencode на сервере.'},503)
            return

        if path==PANEL_PATH+"/direct-profile-qr":
            query=parse_qs(urlparse(self.path).query)
            uid=query.get("id",[""])[0]; secret=query.get("secret",[""])[0]
            matching=next((item for item in users() if item.get("id")==uid and not item.get("subscription_id")
                           and item.get("protocol") in ("vless","hysteria") and any(
                               secrets.compare_digest(str(candidate),secret) for candidate in
                               (item.get("device_secrets") if isinstance(item.get("device_secrets"),list)
                                 and item.get("device_secrets") else [item.get("secret","")]))),None)
            if matching is None: self.send_html("Not found",404); return
            try:
                link=direct_profile_url(matching,secret)
                if query.get("import",[""])[0]=="happ": link=happ_import_link(link)
                self.send_png(qr_png_bytes(link))
            except (OSError,subprocess.SubprocessError):
                self.send_json({'message':'Не удалось сформировать QR. Проверьте qrencode на сервере.'},503)
            return

        if path==PANEL_PATH+"/__qr":
            query=parse_qs(urlparse(self.path).query)
            q=query.get("secret",[""])[0]; protocol=query.get("protocol",["web"])[0]
            port=query.get("port",["443"])[0]
            uid=query.get("id",[""])[0]
            current_users=users()
            matching=(next((x for x in current_users if x.get("id")==uid and x.get("protocol") in awg.PROTOCOLS),None)
                      if uid else next((x for x in current_users if x.get("secret")==q or
                          q in (x.get("device_secrets") if isinstance(x.get("device_secrets"),list) else [])),None))
            if uid and matching:
                q=matching.get("secret",""); protocol=matching.get("protocol",""); port=str(matching.get("backend_port",0))
            if q==primary(): matching={"protocol":"web","backend_port":443,"name":"Основной WEB Proxy"}
            if matching and matching.get("protocol") in awg.PROTOCOLS and not AWG_AVAILABLE:
                self.send_html("Not found",404); return
            if not matching or protocol!=matching.get("protocol","web"):
                self.send_html("Not found",404); return
            try:
                expected=str(int(matching.get("backend_port",443)))
                if protocol in ("mtproto","hysteria","awg20","awg31","naive","mieru") and port!=expected:
                    self.send_html("Not found",404); return
                if protocol in ("web","vless") and port!="443":
                    self.send_html("Not found",404); return
                if protocol in awg.PROTOCOLS:
                    link=awg_config_for(matching,matching.get("name","AWG"))
                elif protocol=="mieru" and query.get("format",[""])[0]=="native":
                    link=extra_protocols.native_client_link(matching,proxy_connection(matching),DOMAIN)
                else:
                    link=proxy_link(protocol,q,expected,matching.get("name","Proxy"),matching.get("username",""))
                self.send_png(qr_png_bytes(link))
            except connection_store.ssh_cascade.SSHError as error:
                self.send_json({"message":str(error)},409)
            except Exception:self.send_json({'message':'Не удалось сформировать QR. Проверьте qrencode на сервере.'},503)
            return

        if path==PANEL_PATH+"/awg-config":
            if not AWG_AVAILABLE:
                self.send_html("Not found",404); return
            uid=parse_qs(urlparse(self.path).query).get("id",[""])[0]
            user=next((u for u in users() if u.get("id")==uid and u.get("protocol") in awg.PROTOCOLS),None)
            if user is None: self.send_html("Not found",404); return
            try:
                config=awg_config_for(user,user.get("name","AWG"))
                self.send_data(config,mime="text/plain; charset=utf-8",
                    headers={"Content-Disposition":"attachment; filename=\"wpp-%s.conf\""%uid})
            except connection_store.ssh_cascade.SSHError as error:
                self.send_html(esc(str(error)),409)
            except Exception:
                self.send_html("Не удалось сформировать конфигурацию AWG.",503)
            return

        if path==PANEL_PATH+"/awg-ru-direct-list":
            try:
                payload=routing_store.opencck_amnezia_list(OPENCCK_RU_CACHE)
                self.send_data(payload,mime="application/json; charset=utf-8",headers={
                    "Content-Disposition":"attachment; filename=\"wpp-russian-sites-direct-amnezia.json\""
                })
            except routing_store.RoutingError as exc:
                self.send_html("Не удалось подготовить список российских сайтов: "+esc(str(exc)),503)
            return

        if path==PANEL_PATH+"/backup-download":
            try:
                version=open("/etc/web-proxy-panel/version",encoding="ascii").read().strip()
            except OSError: version=""
            try:
                with STATE_LOCK:
                    payload=backup_store.export_bytes(version)
                stamp=time.strftime("%Y%m%d-%H%M%S",time.gmtime())
                self.send_download(payload,"wpp-settings-"+stamp+".zip")
            except (OSError,backup_store.BackupError) as exc:
                self.send_html("Не удалось создать резервную копию: "+esc(str(exc)),503)
            return


        if path==PANEL_PATH+"/domain-progress":
            job=wpp_domain_web.status()
            if wpp_ip_mode.is_ip(DOMAIN) and job.get("previous")==DOMAIN:
                self.send_domain_progress(job)
            else:
                self.redirect("/settings")
            return
        if path.startswith(PANEL_PATH+"/domain-status/"):
            job=wpp_domain_web.status()
            job_id=path.rsplit("/",1)[1]
            if job.get("id")==job_id and job.get("previous")==DOMAIN:
                self.send_json({"state":job["state"],"message":job["message"]})
            else:
                self.send_json({},404)
            return
        if path==PANEL_PATH+"/settings":
            token=esc(self.csrf())
            has_draft=os.path.exists(SITE_DRAFT)
            try:
                if has_draft:
                    with open(SITE_DRAFT,encoding="utf-8") as f: site_html=f.read()
                else: site_html=read_site_html()
            except Exception: site_html="<!-- Не удалось прочитать исходник -->"
            editor=editor_ui(site_html,PANEL_PATH,self.csrf(),all_presets(),has_draft)
            domain_card=domain_settings(PANEL_PATH,self.csrf(),DOMAIN,wpp_domain_web.status())
            body=f'''<div class="page-head"><div><span class="eyebrow">WPP / STUDIO</span><h1>Настройки</h1><p>Оформление сайта, резервная копия и доступ к панели</p></div></div>
{domain_card}
{editor}
<div class="card"><div class="card-title"><div><h2>Резервная копия настроек</h2><p class="muted">Клиенты, подписки, ключи, подключения, ноды, OpenFlux, сайт и учётная запись панели</p></div><span class="pill">Хранится на вашем компьютере</span></div><div class="note"><b>Архив содержит пароль и секретные ключи.</b> Храните его в безопасном месте. После восстановления действуют логин и пароль из архива. На VPS постоянные копии не создаются.</div><div class="actions" style="margin-top:16px"><a class="btn primary" href="{PANEL_PATH}/backup-download">Скачать резервную копию</a><label class="btn" for="backupFile">Выбрать архив</label><input id="backupFile" type="file" accept=".zip,application/zip" hidden><button type="button" id="restoreBackup" disabled>Установить копию</button><small id="backupStatus" role="status"></small></div></div>
<div class=card><h2>Пароль администратора</h2><form method=post action="{PANEL_PATH}/password"><input type=hidden name=csrf value="{token}"><label for="adminNewPassword">Новый пароль</label><input id="adminNewPassword" type=password name=a minlength=3 required autocomplete=new-password><div class="actions" style="margin-top:16px"><button class="btn primary">Сохранить пароль</button><small>Минимум 3 символа · смена пароля завершит все сессии панели</small></div></form></div>'''
            body+=f'''<script>(()=>{{const input=document.getElementById('backupFile'),button=document.getElementById('restoreBackup'),status=document.getElementById('backupStatus');input.addEventListener('change',()=>{{button.disabled=!input.files.length;status.textContent=input.files.length?'Выбран: '+input.files[0].name:''}});button.addEventListener('click',async()=>{{const file=input.files[0];if(!file||!confirm('Заменить текущие настройки данными из резервной копии? Подключения кратковременно перезапустятся.'))return;button.disabled=true;status.textContent='Проверяем и устанавливаем резервную копию…';try{{const response=await fetch('{PANEL_PATH}/backup-restore',{{method:'POST',headers:{{'Content-Type':'application/zip','X-WPP-CSRF':'{token}'}},body:file}});let result;try{{result=await response.json()}}catch(e){{throw new Error('Панель вернула некорректный ответ.')}}if(!response.ok||!result.ok)throw new Error(result.message||'Не удалось установить резервную копию.');status.textContent='Готово. Восстановлено файлов: '+result.files+'. Перезагружаем страницу…';setTimeout(()=>location.reload(),1200)}}catch(error){{status.textContent=error.message;button.disabled=false}}}})}})();</script>'''
            self.send_html(layout("Настройки",body,"settings")); return

        self.redirect("/")

    def do_POST(self):
        path=urlparse(self.path).path

        if path.startswith(node_api.API_PREFIX+"/"):
            if not self.api_auth(): return
            try:
                request=self.json_request()
                if path in (node_api.API_PREFIX+"/cascade/prepare",node_api.API_PREFIX+"/cascade/delete"):
                    result=ctl_manager_json("cascade-prepare" if path.endswith("/prepare") else "cascade-delete",request)
                    self.send_json(result); return
                if path==node_api.API_PREFIX+"/federation/sync":
                    result=ctl_manager_json("federation-sync",request)
                    profiles=[{"id":u["id"],"protocol":u["protocol"],
                        "link":proxy_link(u["protocol"],u["secret"],u.get("backend_port",443),u.get("name",request.get("name","")),u.get("username",""))}
                        for u in result.get("profiles",[])]
                    self.send_json({"ok":True,"profiles":profiles}); return
                if path==node_api.API_PREFIX+"/federation/delete":
                    result=ctl_manager_json("federation-delete",request)
                    self.send_json({"ok":True,"deleted":bool(result.get("deleted"))}); return
                if path==node_api.API_PREFIX+"/federation/purge":
                    result=ctl_manager_json("federation-purge",{})
                    self.send_json({"ok":True,"deleted":int(result.get("deleted",0))}); return
                if path==node_api.API_PREFIX+"/profiles/create":
                    protocol=str(request.get("protocol","")); name=str(request.get("name","")).strip()
                    if protocol not in ("web","mtproto","vless","hysteria") or not name or len(name)>80:
                        self.send_json({"ok":False,"message":"Invalid profile"},400); return
                    user=(ctl_manager_json("add-json",{"protocol":protocol,"name":name,
                        "port":request.get("port"),"devices":request.get("devices",1)})
                        if protocol=="mtproto" else ctl("add",protocol,name))
                    self.send_json({"ok":True,"profile":{"id":user["id"],"name":user["name"],"protocol":protocol,
                        "link":proxy_link(protocol,user["secret"],user.get("backend_port",443),name,user.get("username",""))}},201); return
                if path==node_api.API_PREFIX+"/profiles/delete":
                    uid=str(request.get("id",""))
                    if not re.fullmatch(r"[a-f0-9]{16}",uid): self.send_json({"ok":False,"message":"Invalid profile id"},400); return
                    ctl("delete",uid); self.send_json({"ok":True}); return
                self.send_json({"ok":False,"message":"Not found"},404)
            except (ValueError,json.JSONDecodeError) as exc: self.send_json({"ok":False,"message":str(exc)},400)
            except Exception as exc:
                print("API request failed:",type(exc).__name__,file=sys.stderr,flush=True)
                self.send_json({"ok":False,"message":"Node operation failed"},503)
            return

        # Login does not require an authenticated session.
        if path==PANEL_PATH+"/login":
            client=client_id(self)
            if login_blocked(client):
                body="Слишком много попыток входа. Повторите позже.".encode("utf-8")
                self.send_response(429)
                self.send_header("Retry-After",str(LOGIN_WINDOW))
                self.send_header("Content-Type","text/html; charset=utf-8")
                self.send_header("Content-Length",str(len(body)))
                self.end_headers(); self.wfile.write(body)
                return
            try: form=self.form(8192)
            except (ValueError,UnicodeDecodeError):
                self.send_html("Некорректный запрос.",400); return
            d=load()
            username=form.get("user","")
            password=form.get("password","")
            if username==d.get("admin",{}).get("user","admin") and check_password(password,d.get("admin",{}).get("hash","")):
                # A cookie-safe token: the old ':' separator was accepted by
                # most browsers but is rejected/rewritten by some proxies.
                token=str(int(time.time()))+"-"+secrets.token_hex(16)
                sid=sign(token)
                login_succeeded(client)
                self.send_response(303)
                self.send_header("Set-Cookie",self.session_cookie(sid,86400))
                self.send_header("Location",PANEL_PATH+"/dashboard")
                self.end_headers()
            else:
                login_failed(client)
                self.send_html("""<!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
<style>body{margin:0;min-height:100vh;display:grid;place-items:center;background:#060910;color:#fff;font:15px system-ui}.b{width:min(420px,90vw);padding:28px;border:1px solid #223148;border-radius:22px;background:#0d1520}a{color:#8edcff}</style>
<div class=b><h2>Неверный логин или пароль</h2><p>Попробуйте войти ещё раз.</p><a href="%s/login">Вернуться</a></div>""" % esc(PANEL_PATH),401)
            return

        public_device=re.fullmatch(re.escape(SUB_PREFIX)+r"([a-f0-9]{64})/device-action",path)
        if public_device:
            token=public_device.group(1)
            if self.headers.get("X-WPP-Dashboard","")!="1" or self.headers.get("Sec-Fetch-Site","") not in ("","none","same-origin"):
                self.send_json({"ok":False,"message":"Недействительный запрос. Обновите страницу."},403); return
            try: form=self.form(4096)
            except (ValueError,UnicodeDecodeError):
                self.send_json({"ok":False,"message":"Некорректный запрос."},400); return
            if not secrets.compare_digest(form.get("token",""),subscription_dashboard_token(token)):
                self.send_json({"ok":False,"message":"Срок действия страницы завершён. Обновите её."},403); return
            subscription=next((s for s in subscription_registry()
                               if s.get("enabled") and secrets.compare_digest(str(s.get("token","")),token)),None)
            if subscription is None:
                self.send_json({"ok":False,"message":"Подписка недоступна."},404); return
            if not int(subscription.get("max_devices",0) or 0):
                self.send_json({"ok":False,"message":"У общей подписки нет отдельных устройств."},400); return
            operation=form.get("operation","")
            if operation not in ("rename-device","revoke"):
                self.send_json({"ok":False,"message":"Недопустимая операция."},400); return
            request={"operation":operation,"id":subscription.get("id",""),"device_id":form.get("device_id","")}
            if operation=="rename-device": request["name"]=form.get("name","")
            result=ctl_subscription(request)
            if result.get("ok"):
                if operation=="revoke": purge_remote_profiles_async(subscription,request["device_id"])
                self.send_json({"ok":True}); return
            self.send_json({"ok":False,"message":result.get("message","Изменение не применено.")},int(result.get("status",400))); return

        # Everything below requires an authenticated session.
        if not self.require_panel_session(path): return

        if path==PANEL_PATH+"/domain-action":
            try: form=self.form(4096)
            except (ValueError,UnicodeDecodeError):
                self.send_html("Некорректный запрос.",400);return
            if not self.valid_csrf(form):
                self.send_html("Недействительный запрос. Обновите страницу.",403);return
            try:
                job=wpp_domain_web.start(form.get("domain",""),DOMAIN)
            except (OSError,ValueError,subprocess.SubprocessError) as error:
                message=str(error) if isinstance(error,ValueError) else "Не удалось начать подключение. Повторите попытку."
                body=f'<p class="note">{esc(message)}</p>'+domain_settings(PANEL_PATH,self.csrf(),DOMAIN,wpp_domain_web.status())
                self.send_html(layout("Домен панели",body,"settings"),400 if isinstance(error,ValueError) else 503)
            else:
                self.send_domain_progress(job)
            return

        if path==PANEL_PATH+"/backup-restore":
            if not secrets.compare_digest(self.headers.get("X-WPP-CSRF",""),self.csrf()):
                self.send_json({"ok":False,"message":"Недействительный запрос. Обновите страницу."},403); return
            try: length=int(self.headers.get("Content-Length","0"))
            except ValueError: length=0
            if length<1 or length>backup_store.MAX_ARCHIVE:
                self.send_json({"ok":False,"message":"Архив пуст или превышает лимит 16 МБ."},413); return
            raw=self.rfile.read(length)
            def apply_restored_state():
                # The XHTTP root is portable state because existing client links
                # must survive a reinstall.  Keep Caddy in lockstep whenever a
                # backup installs (or rolls back) that root.
                with open(CADDYFILE,encoding="utf-8") as stream:
                    old_caddy=stream.read()
                new_caddy=cdn.rewrite_caddy_xhttp_routes(old_caddy,xray_path())
                if new_caddy!=old_caddy:
                    caddy_stat=os.stat(CADDYFILE)
                    caddy_tmp=CADDYFILE+".restore-tmp"
                    try:
                        with open(caddy_tmp,"w",encoding="utf-8") as stream:
                            stream.write(new_caddy)
                        os.chmod(caddy_tmp,caddy_stat.st_mode & 0o7777)
                        os.chown(caddy_tmp,caddy_stat.st_uid,caddy_stat.st_gid)
                        subprocess.run(["caddy","validate","--config",caddy_tmp,"--adapter","caddyfile"],
                                       check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=30)
                        os.replace(caddy_tmp,CADDYFILE)
                    finally:
                        try: os.unlink(caddy_tmp)
                        except FileNotFoundError: pass
                ctl("sync")
                openflux.restore_if_configured()
                restarted=subprocess.run(["systemctl","try-restart","tproxy-server.service","mtproxy.service",
                                          "web-panel-proxy-xray.service","web-panel-proxy-openflux.service",
                                          "caddy.service"],stdout=subprocess.DEVNULL,
                                         stderr=subprocess.DEVNULL,timeout=45)
                if restarted.returncode:
                    raise RuntimeError("Не удалось перезапустить службы после восстановления.")
            try:
                with STATE_LOCK:
                    result=backup_store.restore_bytes(raw,apply_restored_state)
                self.send_json({"ok":True,**result})
            except backup_store.BackupError as exc:
                self.send_json({"ok":False,"message":str(exc)},400)
            except (OSError,subprocess.SubprocessError,RuntimeError) as exc:
                print("backup restore failed:",type(exc).__name__,file=sys.stderr,flush=True)
                self.send_json({"ok":False,"message":"Восстановление отменено, прежние настройки возвращены."},503)
            return

        try: form=self.form()
        except (ValueError,UnicodeDecodeError) as e:
            self.send_html(esc(e),400); return
        d=load()

        if not self.valid_csrf(form):
            self.send_html("Недействительный запрос. Обновите страницу и попробуйте снова.",403)
            return

        if wpp_ip_mode.is_ip(DOMAIN) and path in {PANEL_PATH+name for name in ("/node-action","/cascade-action","/smartdns-action","/cdn-doctor-run","/cdn-doctor-repair")}:
            self.send_json({"ok":False,"message":"Этот раздел требует свой домен."},403);return

        if path==PANEL_PATH+"/mtproxy-economy":
            try:
                enabled=form.get("enabled","")
                if enabled not in ("0","1"): raise ValueError("Некорректное состояние экономии.")
                ctl_manager_json("mtproxy-economy",{"enabled":enabled=="1"})
                self.redirect("/settings")
            except ValueError as exc: self.send_html(esc(str(exc)),400)
            except Exception:
                self.send_html("Не удалось изменить режим MTProxy. Проверьте службы через SSH.",503)
            return

        if path in (PANEL_PATH+"/update-check",PANEL_PATH+"/update-start",PANEL_PATH+"/update-auto"):
            try:
                if path.endswith("/update-start"):
                    result=web_updates.start_update(form.get("target",""))
                elif path.endswith("/update-auto"):
                    enabled=form.get("enabled","")
                    if enabled not in ("0","1"): raise ValueError("Некорректное состояние автообновления.")
                    web_updates.set_auto_update(enabled=="1")
                    result=web_updates.get_status()
                else:
                    result=web_updates.check_release()
                self.send_json(result)
            except ValueError as exc: self.send_json({"message":str(exc)},400)
            except (OSError,subprocess.TimeoutExpired): self.send_json({"message":"Служба обновления недоступна. Проверьте VPS через SSH."},503)
            return

        if path==PANEL_PATH+"/cdn-doctor-run":
            uid=form.get("id","")
            profile=next((item for item in users() if item.get("id")==uid and item.get("protocol")=="vless"),None)
            cdn_profile=profile.get("cdn") if profile and isinstance(profile.get("cdn"),dict) else {}
            if not profile or not cdn_profile.get("enabled"):
                self.send_json({"message":"CDN-подключение не найдено."},404); return
            try:
                with open(XRAY_PATH_FILE,encoding="utf-8") as stream: xray_path=stream.read().strip()
                if not cdn.valid_path_root(xray_path): raise ValueError("Некорректный путь XHTTP на сервере.")
                self.send_json(cdn_doctor.run(cdn_profile,DOMAIN,xray_path,connection=proxy_connection(profile)))
            except ValueError as exc:
                self.send_json({"message":str(exc)},400)
            except Exception as exc:
                print("CDN Doctor failed:",type(exc).__name__,file=sys.stderr,flush=True)
                self.send_json({"message":"Диагностика прервана. Проверьте DNS и сетевое подключение VPS."},503)
            return

        if path==PANEL_PATH+"/cdn-doctor-repair":
            uid=form.get("id","")
            profile=next((item for item in users() if item.get("id")==uid and item.get("protocol")=="vless"),None)
            cdn_profile=profile.get("cdn") if profile and isinstance(profile.get("cdn"),dict) else {}
            if not profile or not cdn_profile.get("enabled"):
                self.send_json({"message":"CDN-подключение не найдено."},404); return
            try:
                with open(XRAY_PATH_FILE,encoding="utf-8") as stream: xray_path=stream.read().strip()
                if not cdn.valid_path_root(xray_path): raise ValueError("Некорректный путь XHTTP на сервере.")
                actions,warnings=repair_local_cdn(xray_path)
                report=cdn_doctor.run(cdn_profile,DOMAIN,xray_path,connection=proxy_connection(profile))
                report["repair_actions"]=actions
                report["repair_warnings"]=warnings
                report["repair_message"]="Локальная часть WPP восстановлена. Внешние настройки CDN не изменялись."
                self.send_json(report)
            except ValueError as exc:
                self.send_json({"message":str(exc)},400)
            except (OSError,subprocess.TimeoutExpired,RuntimeError) as exc:
                print("CDN repair failed:",type(exc).__name__,str(exc),file=sys.stderr,flush=True)
                self.send_json({"message":"Автовосстановление не завершено: "+str(exc)},503)
            return

        if path==PANEL_PATH+'/cascade-ops':
            try:
                request=json.loads(form.get('request','{}'))
                if not isinstance(request,dict) or request.get('operation') not in ('inspect','forget','reserve','restore','settings','test'):
                    raise ValueError('Неизвестная операция мониторинга.')
                result=ctl_manager_json('cascade-ops',request)
                self.send_json(result,200 if result.get('ok') else 400)
            except ValueError as exc:self.send_json({'ok':False,'message':str(exc)},400)
            except Exception:self.send_json({'ok':False,'message':'Не удалось выполнить операцию. Повторите диагностику.'},503)
            return

        if path==PANEL_PATH+"/ssh-cascade-action":
            try:
                operation=form.get('operation','')
                if operation not in ('inspect','provision','check','remove'):raise ValueError('Неизвестная операция SSH-каскада.')
                request={key:form.get(key,'') for key in ('operation','id','host','ssh_port','listen_port','exit_ip','fingerprint','password')}
                if form.get('middle'):request['middle']=json.loads(form['middle'])
                result=ctl_manager_json('ssh-cascade',request)
                self.send_json(result,200 if result.get('ok') else 400)
            except ValueError as exc:self.send_json({'ok':False,'message':str(exc)},400)
            except Exception as exc:
                print('SSH cascade action failed:',type(exc).__name__,file=sys.stderr,flush=True)
                self.send_json({'ok':False,'message':'Не удалось настроить RU-вход. Пароль не сохранён; проверьте SSH и повторите проверку.'},503)
            return

        if path==PANEL_PATH+"/cascade-action":
            try:
                operation=form.get("operation","")
                if operation not in ("save","check"): raise ValueError("Неизвестная операция каскада.")
                request={"id":form.get("id",""),"name":form.get("name",""),"cascade":json.loads(form.get("cascade","{}"))}
                self.send_json(ctl_manager_json("cascade-"+operation,request))
            except ValueError as exc: self.send_json({"ok":False,"message":str(exc)},400)
            except Exception as exc:
                print("cascade action failed:",type(exc).__name__,file=sys.stderr,flush=True)
                self.send_json({"ok":False,"message":"Не удалось применить цепочку. Проверьте доступность нод и повторите попытку."},503)
            return

        if path==PANEL_PATH+"/connection-action":
            previous_registry=None
            async_request=self.headers.get("X-WPP-Async","")=="1"
            result_enabled=None
            try:
                operation=form.get("operation","")
                if operation=="save":
                    previous_registry=connection_store.load(CONNECTIONS_FILE)
                    protocol=form.get("protocol","")
                    connection_id=form.get("id","").strip()
                    if wpp_ip_mode.is_ip(DOMAIN) and protocol=="naive":
                        raise connection_store.ConnectionError("NaiveProxy требует свой домен.")
                    existing=connection_store.get(previous_registry,connection_id) if connection_id else None
                    existing_config=dict(existing.get("config",{})) if isinstance(existing,dict) and isinstance(existing.get("config"),dict) else {}
                    existing_advanced=dict(existing.get("advanced",{})) if isinstance(existing,dict) and isinstance(existing.get("advanced"),dict) else {}
                    advanced_value=form.get("advanced",json.dumps(existing_advanced,ensure_ascii=False))
                    if protocol in ("vless","hysteria") and form.get("xray_json","").strip():
                        if not existing: raise connection_store.ConnectionError("Сначала создайте подключение, затем откройте его настройки карандашом.")
                        current=connections_with_runtime([existing])[0].get("runtime_inbound",{})
                        advanced_value=connection_store.advanced_from_inbound(
                            form.get("xray_json",""),protocol,existing_advanced.get("client",{}),current=current)
                    raw={"id":form.get("id","").strip(),"name":form.get("name",""),"protocol":protocol,
                         "enabled":existing.get("enabled",True) if existing else True,"config":{},"advanced":advanced_value}
                    if not raw["id"]: raw.pop("id")
                    if protocol=="vless":
                        provider=form.get("provider","custom")
                        transport=cdn.transport_defaults(provider) if form.get("route","direct")=="cdn" else {"mode":"auto","uplink_method":"post"}
                        raw["config"]={**existing_config,"route":form.get("route","direct"),"provider":provider,
                            "public_host":form.get("public_host",""),"sni":form.get("sni",""),
                            "host_header":form.get("host_header",""),"fingerprint":form.get("fingerprint","chrome"),
                            "mode":transport["mode"],"uplink_method":transport["uplink_method"].upper(),
                            "padding":existing_config.get("padding","100-1000"),
                            "xmux":provider in ("beget","selectel","timeweb"),
                            "no_sse_header":bool(existing_config.get("no_sse_header",False))}
                    else:
                        raw["config"]={**existing_config,"port":form.get("port",existing_config.get("port",0))}
                        if protocol=="mieru": raw["config"]["transport"]=form.get("extra_transport",existing_config.get("transport","TCP"))
                    if existing and protocol=="vless" and connection_store._xray_bucket(existing)!=connection_store._xray_bucket(raw):
                        if form.get("xray_json","").strip() and json.loads(form["xray_json"])!=current:
                            raise connection_store.ConnectionError("Измените маршрут и сохраните подключение, затем откройте карандаш заново для редактирования JSON нового маршрута.")
                        raw["advanced"]={"client":existing_advanced.get("client",{})}
                    saved_connection=connection_store.upsert(CONNECTIONS_FILE,raw)
                    if protocol in ("awg20","awg31"):
                        connection_store.claim_awg_port(CONNECTIONS_FILE,saved_connection["id"],users())
                    elif protocol in ("naive","mieru"):
                        connection_store.claim_external_port(CONNECTIONS_FILE,saved_connection["id"])
                    ctl_manager_json("connections-refresh",{})
                elif operation=="clone": connection_store.clone(CONNECTIONS_FILE,form.get("id",""),users())
                elif operation=="toggle":
                    previous_registry=connection_store.load(CONNECTIONS_FILE)
                    connection_id=form.get("id","").strip()
                    existing=connection_store.get(previous_registry,connection_id)
                    if not isinstance(existing,dict):
                        raise connection_store.ConnectionError("Подключение не найдено.")
                    updated=dict(existing)
                    updated["enabled"]=not bool(existing.get("enabled",True))
                    plan=cascade_store.clean_plan(existing.get("config",{}).get("cascade"))
                    if updated["enabled"] and plan["mode"]!="direct":
                        entry=cascade_store.load(CASCADE_STATE_FILE)["entries"].get(connection_id,{})
                        if entry.get("plan_hash")!=cascade_store.plan_hash(plan):
                            raise connection_store.ConnectionError("Сначала откройте карандаш и примените цепочку серверов для этого подключения.")
                    result_enabled=updated["enabled"]
                    connection_store.upsert(CONNECTIONS_FILE,updated)
                    ctl_manager_json("connections-refresh",{})
                elif operation=="delete":
                    deleted_id=form.get("id","")
                    ctl_manager_json("connections-delete",{"id":deleted_id})
                    routing_store.delete_profile(ROUTING_FILE,deleted_id)
                else: raise connection_store.ConnectionError("Неизвестная операция с подключением.")
                if async_request:
                    self.send_json({"ok":True,"operation":operation,"enabled":result_enabled})
                else:
                    self.redirect("/connections")
            except (connection_store.ConnectionError,ValueError) as exc:
                if previous_registry is not None:
                    try: connection_store.save(CONNECTIONS_FILE,previous_registry)
                    except Exception: pass
                if async_request: self.send_json({"ok":False,"message":str(exc)},400)
                else: self.send_html(esc(str(exc)),400)
            except Exception as exc:
                if previous_registry is not None:
                    try:
                        connection_store.save(CONNECTIONS_FILE,previous_registry)
                        ctl_manager_json("connections-refresh",{})
                    except Exception: pass
                print("connection action failed:",type(exc).__name__,file=sys.stderr,flush=True)
                message="Не удалось применить подключение. Предыдущая рабочая конфигурация сохранена."
                if async_request: self.send_json({"ok":False,"message":message},503)
                else: self.send_html(message,503)
            return

        if path==PANEL_PATH+"/routing-action":
            try:
                connection_id=form.get("connection_id","")
                registry=connection_store.ensure(CONNECTIONS_FILE,users())
                selected=connection_store.get(registry,connection_id)
                if selected is None or not connection_store.selectable(selected) or selected.get("protocol") not in ("vless","hysteria","awg20","awg31"):
                    raise routing_store.RoutingError("Выбранное подключение не поддерживает маршрутизацию.")
                operation=form.get("operation","")
                is_awg=selected.get("protocol") in ("awg20","awg31")
                if operation=="add-selected" and is_awg: routing_store.update_awg_selected(ROUTING_FILE,connection_id,form)
                elif operation=="remove-selected" and is_awg: routing_store.update_awg_selected(ROUTING_FILE,connection_id,form,remove=True)
                elif operation=="add-selected": routing_store.update_selected(ROUTING_FILE,connection_id,form)
                elif operation=="remove-selected": routing_store.update_selected(ROUTING_FILE,connection_id,form,remove=True)
                else: raise routing_store.RoutingError("Неизвестная операция маршрутизации.")
                self.redirect("/routing#routing-"+connection_id)
            except (routing_store.RoutingError,connection_store.ConnectionError) as exc:
                self.send_html(esc(str(exc)),400)
            except OSError:
                self.send_html("Не удалось сохранить маршрутизацию на сервере.",503)
            return

        if path in (PANEL_PATH+"/component-check",PANEL_PATH+"/component-install",PANEL_PATH+"/component-auto"):
            try:
                if path.endswith("/component-install"):
                    result=components.start(form.get("component",""),form.get("target",""))
                elif path.endswith("/component-auto"):
                    enabled=form.get("enabled","")
                    if enabled not in ("0","1"): raise ValueError("Некорректное состояние автообновления компонентов.")
                    components.set_auto_update(enabled=="1")
                    result=components.status()
                else:
                    result=components.catalog(force=True)
                self.send_json(result)
            except ValueError as exc:
                self.send_json({"message":str(exc)},400)
            except (OSError,subprocess.TimeoutExpired):
                self.send_json({"message":"Не удалось связаться с сервисом релизов или службой обновления."},503)
            return

        if path==PANEL_PATH+"/node-action":
            try:
                operation=form.get("operation","")
                if operation=="add":
                    if any(access_store.has_policy(s) for s in subscription_registry()):
                        raise node_api.NodeError('Сначала уберите ограничения срока/трафика у локальных подписок: общий учёт ограничений с удалёнными нодами пока не поддерживается.')
                    bundled=node_api.parse_connection_token(form.get("connection_token",""))
                    candidate=bundled["url"]
                    if urlparse(candidate).hostname==DOMAIN:
                        raise node_api.NodeError("Нельзя добавить эту же панель как удалённую ноду.")
                    node_api.add_node(NODES_FILE,form)
                elif operation=="replace-token":
                    node_api.replace_node_token(NODES_FILE,form.get("id",""),form.get("connection_token",""))
                elif operation in ("delete","forget-local"):
                    nodes=node_api.load_nodes(NODES_FILE); uid=form.get("id","")
                    registry=connection_store.load(CONNECTIONS_FILE)
                    if any(uid in cascade_store.clean_plan(item.get("config",{}).get("cascade"))["nodes"] for item in registry["connections"]):
                        raise node_api.NodeError("Эта нода используется в каскаде. Сначала измените цепочку подключения.")
                    selected=next((n for n in nodes if n.get("id")==uid),None)
                    if selected is None: raise node_api.NodeError("Нода не найдена.")
                    if operation=="delete":
                        # Keep the credential if remote profile cleanup fails.
                        try: node_api.purge_profiles(selected)
                        except node_api.NodeError:
                            raise node_api.NodeError("Нода не подтвердила удаление профилей. Обновите токен и повторите удаление или выберите «Отвязать только здесь».") from None
                    node_api.save_nodes(NODES_FILE,[n for n in nodes if n.get("id")!=uid])
                elif operation=="location":
                    node_api.save_location(LOCATION_FILE,form)
                elif operation=="rename":
                    node_api.rename_node(NODES_FILE,form.get("id",""),form.get("alias",""))
                else: raise node_api.NodeError("Неизвестная операция с нодой.")
                self.redirect("/nodes")
            except node_api.NodeError as exc:
                self.send_html(esc(str(exc))+f'<p><a href="{esc(PANEL_PATH)}/nodes">Вернуться к нодам</a></p>',400)
            return

        if path==PANEL_PATH+"/create-account":
            async_create=self.headers.get("X-WPP-Async","")=="1"
            created_id=""
            def create_error(message,status=400):
                if async_create: self.send_json({"ok":False,"message":str(message)},status)
                else: self.send_html(esc(str(message)),status)
            name=form.get("name","").strip()
            kind=form.get("kind","")
            if not name or len(name)>80 or any(ord(c)<32 for c in name):
                create_error("Укажите имя длиной от 1 до 80 символов."); return
            if kind=="subscription":
                try:
                    sources=external_subs.form_request(form,DOMAIN)
                    connection_specs=selected_connection_specs(form,external_subs.configured(sources))
                except (connection_store.ConnectionError,external_subs.ExternalError) as exc:
                    create_error(str(exc)); return
                try:
                    draft=json.loads(form.get("initial_credentials","{}"))
                    if not isinstance(draft,dict) or not isinstance(draft.get("keys",{}),dict):
                        raise ValueError()
                except ValueError:
                    create_error("Некорректные учётные данные."); return
                result=ctl_subscription({"operation":"create","name":name,"max_devices":form.get("max_devices","0"),
                                         "connections":connection_specs,
                                         "initial_token":draft.get("token",""),"initial_keys":draft.get("keys",{}),
                                         "custom_id":form.get("custom_id",""),
                                         **sources,**access_store.form_request(form)})
                if not result.get("ok"):
                    create_error(result.get("message","Ошибка создания подписки"),int(result.get("status",400))); return
            elif kind in ("web","mtproto","vless","hysteria","awg20","awg31","naive","mieru"):
                try:
                    common={"protocol":kind,"name":name,
                        "devices":form.get("direct_devices","1"),
                        "traffic_limit_gb":form.get("traffic_limit_gb","0")}
                    connection_id=form.get("connection_id","").strip()
                    if connection_id:
                        registry=connection_store.ensure(CONNECTIONS_FILE,users())
                        selected=connection_store.get(registry,connection_id)
                        if selected is None or not connection_store.selectable(selected):
                            raise connection_store.ConnectionError("Выбранное подключение не найдено.")
                        if selected.get("protocol") in ("awg20","awg31"):
                            selected=connection_store.claim_awg_port(CONNECTIONS_FILE,connection_id,users())
                        elif selected.get("protocol") in ("naive","mieru"):
                            selected=connection_store.claim_external_port(CONNECTIONS_FILE,connection_id)
                        common={**connection_store.request_for_connection(selected),"name":name,
                            "devices":form.get("direct_devices","1"),"traffic_limit_gb":form.get("traffic_limit_gb","0")}
                        kind=common["protocol"]
                    common.update(access_store.form_request(form))
                    if kind=="mtproto":
                        if not connection_id: common.update({"port":form.get("mtproto_port","")})
                        ctl_manager_json("add-json",common)
                    elif kind=="vless":
                        request=common if connection_id else {**common,
                            "vless_route":form.get("vless_route","direct"),
                            "vless_cdn_provider":form.get("vless_cdn_provider","yandex"),
                            "vless_cdn_public_host":form.get("vless_cdn_public_host",""),
                            "vless_cdn_sni":form.get("vless_cdn_sni",""),
                            "vless_cdn_host_header":form.get("vless_cdn_host_header",""),
                            "vless_cdn_fingerprint":form.get("vless_cdn_fingerprint","chrome")}
                        cdn.profile_from_request(request)
                        ctl_manager_json("add-json",request)
                    else: created_id=ctl_manager_json("add-json",common).get("id","")
                except ValueError as exc:
                    create_error(str(exc)); return
                except extra_protocols.ServiceError as exc:
                    create_error(str(exc),503); return
                except Exception as exc:
                    print("create connection failed:",type(exc).__name__,file=sys.stderr,flush=True)
                    create_error("Не удалось создать подключение. Проверьте службы через SSH и повторите попытку.",503); return
            else:
                create_error("Неизвестный тип доступа"); return
            if async_create: self.send_json({"ok":True,"id":created_id})
            else: self.redirect("/users")
            return

        if path==PANEL_PATH+"/openflux":
            operation=form.get("operation","")
            try:
                if operation=="save":
                    openflux.configure(form.get("url",""),form.get("ios_compatible","")=="1")
                elif operation=="enable": openflux.set_enabled(True)
                elif operation=="disable": openflux.set_enabled(False)
                elif operation=="rotate": openflux.rotate_key()
                else: raise openflux.OpenFluxError("Неизвестная операция OpenFlux.")
                self.redirect("/settings")
            except openflux.OpenFluxError as exc:
                self.send_html("Ошибка OpenFlux: "+esc(str(exc)),400)
            return

        if path==PANEL_PATH+"/openflux-profile":
            async_action=self.headers.get("X-WPP-Async","")=="1"
            operation=form.get("operation","")
            try:
                if operation=="create":
                    created=openflux.create_profile(
                        form.get("name",""), form.get("url",""), form.get("platform",""),
                        form.get("transport","yandex"), form.get("max_server_token",""),
                        form.get("max_client_token",""), form.get("max_uid",""),access_policy=access_store.form_request(form)
                    )
                elif operation=="update":
                    openflux.profile_update(
                        form.get("id",""), form.get("name",""), form.get("url",""),
                        form.get("platform",""), form.get("transport","yandex"),
                        form.get("max_server_token",""), form.get("max_client_token",""),
                        form.get("max_uid",""),access_policy=access_store.form_request(form)
                    )
                elif operation=="enable": openflux.profile_set_enabled(form.get("id",""),True)
                elif operation=="disable": openflux.profile_set_enabled(form.get("id",""),False)
                elif operation=="rotate": openflux.profile_rotate(form.get("id",""))
                elif operation=="delete": openflux.delete_profile(form.get("id",""))
                else: raise openflux.OpenFluxError("Неизвестная операция OpenFlux.")
                if async_action:
                    warning=(created.get("startup_warning","") if operation=="create" else "")
                    self.send_json({"ok":True,"warning":warning})
                else: self.redirect("/users")
            except (openflux.OpenFluxError,access_store.AccessError) as exc:
                if async_action: self.send_json({"ok":False,"message":str(exc)},400)
                else: self.send_html("Ошибка OpenFlux: "+esc(str(exc)),400)
            except Exception as exc:
                print("openflux profile operation failed:",type(exc).__name__,file=sys.stderr,flush=True)
                message="Не удалось создать или изменить профиль OpenFlux. Проверьте службу OpenFlux и повторите попытку."
                if async_action: self.send_json({"ok":False,"message":message},500)
                else: self.send_html("Ошибка OpenFlux: "+esc(message),500)
            return

        if path==PANEL_PATH+"/client-action":
            uid=form.get('id',''); kind=form.get('kind',''); operation=form.get('operation','')
            if uid!='primary' and not re.fullmatch(r'[A-Za-z0-9_-]{1,64}',uid):
                self.send_json({'message':'Подключение не найдено.'},400); return
            if uid=='primary' and operation!='secret':
                self.send_json({'message':'У основного подключения можно изменить только секрет.'},400); return
            if operation=='state' and form.get('enabled') not in ('0','1'):
                self.send_json({'message':'Некорректное состояние доступа.'},400); return
            web_key_ops=('revoke-web-key','rename-web-key','add-web-key')
            if kind not in ('subscription','direct') or operation not in ('state','rename','secret','update','key-count',*web_key_ops):
                self.send_json({'message':'Недопустимая операция.'},400); return
            if operation=='key-count' and kind!='direct':
                self.send_json({'message':'Настройка количества ключей доступна для отдельного клиента.'},400); return
            if operation in web_key_ops and (kind!='direct' or
                    (operation!='add-web-key' and not re.fullmatch(r'[0-9a-f]{64}',form.get('key_id','')))):
                self.send_json({'message':'Отдельный ключ WEB Proxy не найден.'},400); return
            if operation=='secret' and (kind!='direct' or not re.fullmatch(r'(?:dd)?[0-9A-Fa-f]{32}',form.get('secret','').strip())):
                self.send_json({'message':'Секрет должен содержать 32 символа 0–9, a–f; префикс dd допускается.'},400); return
            if operation in ('rename','update') and (not form.get('name','').strip() or len(form['name'].strip())>80 or any(ord(c)<32 for c in form['name'])):
                self.send_json({'message':'Имя должно содержать от 1 до 80 символов без управляющих знаков.'},400); return
            try:
                if kind=='subscription':
                    previous=next((s for s in subscription_registry() if s.get('id')==uid),None)
                    request={'id':uid,'operation':'set-enabled' if operation=='state' else 'update'}
                    if operation=='state': request['enabled']=form['enabled']=='1'
                    else: request['name']=form.get('name','')
                    if operation=='update':request.update(access_store.form_request(form))
                    result=ctl_subscription(request)
                    if not result.get('ok'):
                        self.send_json({'message':result.get('message','Изменение не применено.')},int(result.get('status',400))); return
                    if operation=='rename' or (operation=='state' and form['enabled']=='0'):
                        purge_remote_profiles_async(previous)
                else:
                    if operation=='state': ctl('set-user',uid,form['enabled'])
                    elif operation=='update': ctl_manager_json('update-user',{'id':uid,'name':form.get('name',''),**access_store.form_request(form)})
                    elif operation=='rename': ctl('rename-user',uid,form.get('name',''))
                    elif operation=='key-count':
                        ctl_manager_json('direct-key-count',{'id':uid,'count':form.get('count'),
                                                            'current_count':form.get('current_count')})
                    elif operation in web_key_ops:
                        request={key:form[key] for key in ('key_id','key_name','current_count') if key in form}
                        ctl_manager_json(operation,{'id':uid,**request})
                    else: ctl_manager_json('set-secret',{'id':uid,'secret':form.get('secret','')})
                self.send_json({'ok':True})
            except ValueError as exc:
                self.send_json({'ok':False,'message':str(exc)},400)
            except Exception:
                self.send_json({'message':'Изменение не применено. Проверьте службы через SSH и обновите список.'},503)
            return

        if path==PANEL_PATH+"/subscription-action":
            async_action=self.headers.get("X-WPP-Async","")=="1"
            request={k:form[k] for k in ("operation","id","device_id","profile_id","name","email","max_devices","custom_id") if k in form}
            if request.get("operation") not in ("create","update","toggle","rotate","rotate-key","set-custom-id","delete","revoke","allow"):
                self.send_html("Недопустимая операция",400); return
            if request["operation"] in ("create","update"):
                request.update(access_store.form_request(form))
                if request["operation"]=="create" or form.get("failover_present")=="1":
                    request["failover_enabled"]=form.get("failover_enabled","1" if request["operation"]=="create" else "0")=="1"
                previous=next((s for s in subscription_registry() if s.get("id")==request.get("id")),None)
                try:
                    sources=external_subs.form_request(form,DOMAIN)
                    request.update(sources)
                    if request["operation"]=="update" and form.get("connections_present")=="1":
                        request["connections"]=selected_connection_specs(
                            form,external_subs.configured(sources if sources else previous or {}))
                        request["primary_connection"]=form.get("primary_connection","")
                    elif previous and "connections" in previous:
                        request["connections"]=previous["connections"]
                    else:
                        request["protocols"]=[p for p in ("vless","hysteria") if form.get(p)=="1"]
                except (connection_store.ConnectionError,external_subs.ExternalError) as exc:
                    if async_action: self.send_json({"ok":False,"message":str(exc)},400)
                    else: self.send_html(esc(str(exc)),400)
                    return
            previous=next((s for s in subscription_registry() if s.get("id")==request.get("id")),None)
            result=ctl_subscription(request)
            if result.get("ok"):
                if request["operation"] in ("delete","rotate","toggle") or (
                        request["operation"]=="update" and result.get("purge_remote_profiles",True)):
                    purge_remote_profiles_async(previous)
                elif request["operation"]=="revoke":
                    purge_remote_profiles_async(previous,request.get("device_id"))
                if async_action: self.send_json({"ok":True})
                else: self.redirect("/users")
            elif async_action: self.send_json({"ok":False,"message":result.get("message","Ошибка подписки")},int(result.get("status",400)))
            else: self.send_html(esc(result.get("message","Ошибка подписки")),int(result.get("status",400)))
            return

        if path==PANEL_PATH+"/custom-preset":
            try:
                operation=form.get("operation","")
                items=custom_presets()
                if operation=="create":
                    name=form.get("name","").strip()
                    description=form.get("description","").strip() or "Пользовательская заглушка"
                    if not 1<=len(name)<=80: raise ValueError("Название должно содержать от 1 до 80 символов.")
                    if len(description)>180: raise ValueError("Описание не должно превышать 180 символов.")
                    if len(items)>=20: raise ValueError("Можно сохранить не более 20 своих заглушек.")
                    source=validate_html(form.get("html",""))
                    items.append({"id":"custom-"+secrets.token_hex(8),"name":name,
                                  "description":description,"html":source,"custom":True})
                    save_custom_presets(items)
                elif operation=="delete":
                    preset_id=form.get("preset","")
                    if not preset_id.startswith("custom-"): raise ValueError("Встроенный пресет удалить нельзя.")
                    retained=[item for item in items if item.get("id")!=preset_id]
                    if len(retained)==len(items): raise ValueError("Заглушка не найдена.")
                    save_custom_presets(retained)
                else:
                    raise ValueError("Неизвестная операция.")
                self.redirect("/settings")
            except ValueError as exc:
                self.send_html("Ошибка сохранения заглушки: "+esc(exc),400)
            except OSError as exc:
                print("custom preset failed:",type(exc).__name__,file=sys.stderr,flush=True)
                self.send_html("Не удалось сохранить заглушку на сервере.",503)
            return

        if path in (PANEL_PATH+"/preview-html",PANEL_PATH+"/save-draft",PANEL_PATH+"/draft-preset",PANEL_PATH+"/discard-draft"):
            try:
                if path.endswith("/discard-draft"):
                    with STATE_LOCK:
                        if os.path.exists(SITE_DRAFT): os.unlink(SITE_DRAFT)
                else:
                    source=validate_html(get_preset(form.get("preset",""))["html"] if path.endswith("/draft-preset") else form.get("html",""))
                    if path.endswith("/preview-html"):
                        self.send_json({"document":preview_document(source,externalize_inline_assets)}); return
                    with STATE_LOCK: install_private_file(SITE_DRAFT,source.encode("utf-8"))
                self.redirect("/settings")
            except ValueError as exc:
                self.send_json({"message":str(exc)},400)
            except (RuntimeError,OSError) as exc:
                print("landing draft failed:",type(exc).__name__,file=sys.stderr,flush=True)
                self.send_json({"message":"Не удалось обработать черновик. Проверьте службы через SSH."},503)
            return

        if path==PANEL_PATH+"/add-user":
            name=form.get("name","").strip()
            protocol=form.get("protocol","web").strip().lower()
            if not name or len(name)>80:
                self.send_html("Имя пользователя обязательно.",400); return
            if protocol not in ("web","mtproto","vless","hysteria","awg20","awg31"):
                self.send_html("Неизвестный протокол подключения.",400); return
            try:
                result=ctl("add",protocol,name)
                self.redirect("/users")
            except Exception as exc:
                print("create user failed:",type(exc).__name__,file=sys.stderr,flush=True)
                self.send_html("Не удалось создать пользователя. Проверьте службы через SSH и повторите попытку.",503)
            return

        if path==PANEL_PATH+"/delete-user":
            async_action=self.headers.get("X-WPP-Async","")=="1"
            uid=form.get("id","")
            if not uid:
                if async_action: self.send_json({"ok":False,"message":"Пользователь не найден."},400)
                else: self.send_html("Пользователь не найден.",400)
                return
            try:
                ctl("delete",uid)
                if async_action: self.send_json({"ok":True})
                else: self.redirect("/users")
            except Exception as exc:
                print("delete user failed:",type(exc).__name__,file=sys.stderr,flush=True)
                if async_action: self.send_json({"ok":False,"message":"Не удалось удалить пользователя. Обновите список и повторите попытку."},503)
                else: self.send_html("Не удалось удалить пользователя. Обновите список и повторите попытку.",503)
            return

        if path==PANEL_PATH+"/site-html":
            try:
                with STATE_LOCK:
                    source=validate_html(form.get("html",""))
                    install_private_file(SITE_DRAFT,source.encode("utf-8"))
                    write_site_html(source)
                    if os.path.exists(SITE_DRAFT): os.unlink(SITE_DRAFT)
                self.redirect("/settings")
            except ValueError as exc:
                self.send_html("Ошибка сохранения HTML: "+esc(exc),400)
            except (RuntimeError,OSError) as exc:
                print("landing publish failed:",type(exc).__name__,file=sys.stderr,flush=True)
                self.send_html("Не удалось опубликовать HTML. Предыдущая страница сохранена; проверьте службы через SSH.",503)
            return

        if path==PANEL_PATH+"/apply-preset":
            try:
                preset=get_preset(form.get("preset",""))
                # Applying a bundled preset is an explicit publish operation.
                # Remove a stale custom draft so it cannot overwrite the
                # selected preset on the next save.
                with STATE_LOCK:
                    write_site_html(preset["html"])
                    if os.path.exists(SITE_DRAFT): os.unlink(SITE_DRAFT)
                self.redirect("/settings")
            except ValueError as exc:
                self.send_html("Ошибка применения пресета: "+esc(exc),400)
            except (RuntimeError,OSError) as exc:
                print("landing preset failed:",type(exc).__name__,file=sys.stderr,flush=True)
                self.send_html("Не удалось применить пресет. Предыдущая страница сохранена; проверьте службы через SSH.",503)
            return

        if path==PANEL_PATH+"/password":
            a=form.get("a","")
            if len(a)<3:
                self.send_html("Пароль должен содержать минимум 3 символа.",400)
                return
            d["admin"]["hash"]=hash_password(a)
            save(d)
            rotate_session_key()
            self.send_response(303)
            self.send_header("Set-Cookie",self.session_cookie("",0))
            self.send_header("Location",PANEL_PATH+"/login")
            self.end_headers()
            return

        self.send_html("Not found",404)

    def serve_subscription(self,locator):
        parsed=public_locator(locator)
        if parsed is None:
            self.send_data("Not found",404); return
        token,custom=parsed
        if not allow_subscription_request(client_id(self)):
            self.send_data("Слишком много запросов. Повторите через минуту.",429,headers={"Retry-After":"60"}); return
        if not SUB_FETCH_SLOTS.acquire(blocking=False):
            self.send_data("Сервис занят. Повторите позже.",503,headers={"Retry-After":"15"}); return
        try:
            # Reject unknown URLs before spawning any privileged helper.
            subscription=active_public_subscription(subscription_registry(),token,custom)
            if subscription is None:
                self.send_data("Not found",404); return
            if subscription.get("expires_at") and time.time()>=int(subscription["expires_at"]):
                self.send_data("Срок действия подписки истёк.",403);return
            if "text/html" in self.headers.get("Accept",""):
                subscription_url=subscription_public_url(DOMAIN,subscription)
                try:
                    qr_data="data:image/png;base64,"+base64.b64encode(qr_png_bytes(subscription_url)).decode()
                except Exception:
                    qr_data=""
                dashboard_profiles=users()
                config_items=[]
                if not int(subscription.get("max_devices",0) or 0):
                    labels={"vless":"VLESS","hysteria":"Hysteria2","web":"WEB Proxy","mtproto":"MTProto",
                            "awg20":"AWG 2.0","awg31":"AWG 3.1","naive":"NaiveProxy","mieru":"Mieru"}
                    local=node_api.load_location(LOCATION_FILE)
                    seen_connections=set()
                    for profile in dashboard_profiles:
                        connection_id=str(profile.get("connection_id",""))
                        protocol=profile.get("protocol")
                        if (profile.get("subscription_id")!=subscription.get("id") or not profile.get("enabled",True)
                                or protocol not in labels or not connection_id or connection_id in seen_connections):
                            continue
                        try:
                            name=node_api.node_connection_label(local,proxy_connection_name(profile,labels[protocol]))
                            link=proxy_link(protocol,profile["secret"],profile["backend_port"],name,profile.get("username",""))
                            config_qr="data:image/png;base64,"+base64.b64encode(qr_png_bytes(link)).decode()
                            config_items.append({"connection_id":connection_id,"link":link,"qr":config_qr})
                            seen_connections.add(connection_id)
                        except Exception:
                            continue
                try:
                    with open(LOGO,"rb") as logo_stream:
                        logo_data="data:image/png;base64,"+base64.b64encode(logo_stream.read()).decode()
                except OSError:
                    logo_data=""
                action_url=SUB_PREFIX+token+"/device-action"
                action_token=subscription_dashboard_token(token)
                self.send_html(subscription_dashboard(subscription,dashboard_profiles,traffic(),subscription_url,qr_data,config_items,logo_data,action_url,action_token)); return
            if not external_subs.configured(subscription) and subscription.get("connections") and not any(
                    item.get("protocol") in IMPORT_PROTOCOLS for item in subscription["connections"] if isinstance(item,dict)):
                self.send_data("В этой подписке только отдельные ключи. Откройте ссылку в браузере и перейдите в «Конфиги».",409); return
            result=ctl_subscription({"operation":"fetch","token":token,"hwid":self.headers.get("X-HWID",""),
                                     "device_name":subscription_device_name(self.headers.get("User-Agent",""))})
            if not result.get("ok"):
                headers={"X-Hwid-Active":"true","subscription-always-hwid-enable":"true"}
                if result.get("code")=="hwid_required": headers["X-Hwid-Not-Supported"]="true"
                if result.get("code")=="device_limit": headers.update({"X-Hwid-Limit":"true","X-Hwid-Max-Devices-Reached":"true"})
                self.send_data(result.get("message","Подписка недоступна"),int(result.get("status",503)),headers=headers); return
            subscription=active_public_subscription(subscription_registry(),token,custom)
            if subscription is None:
                self.send_data("Not found",404); return
            labels={"vless":"VLESS","hysteria":"Hysteria2"}
            local=node_api.load_location(LOCATION_FILE)
            import_users=[u for u in result["users"] if u.get("protocol") in IMPORT_PROTOCOLS]
            lines=[proxy_link(u["protocol"],u["secret"],u["backend_port"],
                node_api.node_connection_label(local,proxy_connection_name(u,labels[u["protocol"]])),u.get("username",""))
                for u in import_users]
            if import_users:
                first=import_users[0]
                remote_id=federation_id(first.get("subscription_id",""),first.get("device_id",""))
                wanted=[u["protocol"] for u in import_users]
                for node in ([] if access_store.has_policy(subscription) else node_api.load_nodes(NODES_FILE)):
                    if not node.get("enabled",True): continue
                    try:
                        remote=node_api.sync_profile(node,remote_id,node_api.location_prefix(node),wanted)
                        lines.extend(node_api.relabel_node_link(node,p["link"],p.get("protocol")) for p in remote.get("profiles",[])
                                     if isinstance(p,dict) and isinstance(p.get("link"),str))
                    except node_api.NodeError as exc:
                        print("node subscription sync failed:",node.get("url"),str(exc),file=sys.stderr,flush=True)
            state=traffic()
            up=sum(int(state.get(u["id"],{}).get("up",0)) for u in result["users"])
            down=sum(int(state.get(u["id"],{}).get("down",0)) for u in result["users"])
            policy=result.get('access_policy',{})
            account_ids=access_store.subscription_ids({'users':users()},subscription)
            period=access_store.period_totals(policy,access_store.totals(account_ids,state))
            up=period['up'];down=period['down'];quota=int(policy.get('traffic_limit_bytes',0));expiry=int(policy.get('expires_at',0))
            headers={"profile-title":"base64:"+base64.b64encode(result["name"].encode()).decode(),"profile-update-interval":"6",
                     "profile-web-page-url":subscription_public_url(DOMAIN,subscription),
                     "subscription-userinfo":f"upload={up}; download={down}; total={quota}; expire={expiry}"}
            if result["limited"]: headers.update({"X-Hwid-Active":"true","subscription-always-hwid-enable":"true"})
            try: routing_profiles=routing_store.load(ROUTING_FILE).get("profiles",{})
            except routing_store.RoutingError: routing_profiles={}
            for user in import_users:
                user["connection_name"]=proxy_connection_name(user,labels[user["protocol"]])
            local_routing=[routing_profiles.get(str(user.get("connection_id",""))) for user in import_users]
            local_routing=[item if isinstance(item,dict) and item.get("enabled",True) else None for item in local_routing]
            selected_routing=[item for item in local_routing if item is not None]
            subscription_agent=self.headers.get("User-Agent","").lower()
            happ="happ" in subscription_agent
            hiddify="hiddify" in subscription_agent
            requested_format=parse_qs(urlparse(self.path).query).get("format",[""])[0].lower()
            has_external=external_subs.configured(subscription)
            failover=bool(subscription.get("failover_enabled",True)) and len(lines)>1
            explicit_json=requested_format in ("xray","xray-json","json")
            if explicit_json or (requested_format!="links" and not has_external and happ and (selected_routing or failover)):
                local_count=len(import_users)
                merged_remote=routing_store.merge_profiles(selected_routing)
                routing_entries=list(zip(lines[:local_count],local_routing))
                routing_entries.extend((line,merged_remote) for line in lines[local_count:])
                xray_configs=routing_store.subscription_xray_configs_by_link(routing_entries)
                if failover:
                    try:
                        auto_config=routing_store.failover_xray_config(lines,merged_remote,result["name"]+" · Автовыбор")
                        xray_configs.insert(0,auto_config)
                    except routing_store.RoutingError: pass
                if not xray_configs:
                    self.send_data("В подписке нет VLESS или Hysteria2 для Xray-маршрутизации.",409,headers=headers); return
                self.send_data(json.dumps(xray_configs,ensure_ascii=False,separators=(",",":")),mime="application/json; charset=utf-8",headers=headers); return
            if has_external:
                imported=external_subs.combined_links(subscription,DOMAIN)
                latest=active_public_subscription(subscription_registry(),token,custom)
                if latest is None:
                    self.send_data("Not found",404); return
                if all(latest.get(key)==subscription.get(key) for key in ("external_links","external_feeds")):
                    lines=list(dict.fromkeys([*lines,*imported]))
                if not lines:
                    self.send_data("Внешние подписки пока недоступны. Обновите подписку позже.",503,
                                   headers={**headers,"Retry-After":"45"}); return
            if hiddify:
                compatible_lines=routing_store.hiddify_compatible_links(lines)
                if not compatible_lines:
                    self.send_data("В этой подписке нет подключений, совместимых с Hiddify. Добавьте Hysteria2 или используйте Happ для VLESS XHTTP.",409,headers=headers); return
                lines=compatible_lines
                headers["X-WPP-Compatibility"]="hiddify-safe"
            self.send_data(base64.b64encode(("\n".join(lines)+"\n").encode()).decode(),headers=headers)
        except Exception:
            self.send_data("Подписка временно недоступна.",503)
        finally:
            SUB_FETCH_SLOTS.release()

    def serve_direct_profile(self,token):
        if not re.fullmatch(r"[a-f0-9]{64}",token):
            self.send_data("Not found",404); return
        if not allow_subscription_request(client_id(self)):
            self.send_data("Слишком много запросов. Повторите через минуту.",429,headers={"Retry-After":"60"}); return
        if not SUB_FETCH_SLOTS.acquire(blocking=False):
            self.send_data("Сервис занят. Повторите позже.",503,headers={"Retry-After":"15"}); return
        try:
            matched=None; matched_secret=""
            for user in users():
                if (user.get("subscription_id") or not user.get("enabled",True)
                        or user.get("protocol") not in ("vless","hysteria")):
                    continue
                candidates=(user.get("device_secrets") if isinstance(user.get("device_secrets"),list)
                            and user.get("device_secrets") else [user.get("secret","")])
                for candidate in candidates:
                    if candidate and secrets.compare_digest(direct_profile_token(user.get("id",""),candidate),token):
                        matched=user; matched_secret=str(candidate); break
                if matched is not None: break
            if matched is None:
                self.send_data("Not found",404); return
            config=direct_profile_config(matched,matched_secret)
            title=str(config.get("remarks") or "VLESS")
            headers={"profile-title":"base64:"+base64.b64encode(title.encode()).decode(),
                     "profile-update-interval":"6",
                     "profile-web-page-url":direct_profile_url(matched,matched_secret)}
            query=parse_qs(urlparse(self.path).query)
            if query.get("download",[""])[0]=="1":
                headers["Content-Disposition"]='attachment; filename="wpp-routing.json"'
            payload=config if query.get("format",[""])[0]=="single" else [config]
            self.send_data(json.dumps(payload,ensure_ascii=False,separators=(",",":")),
                           mime="application/json; charset=utf-8",headers=headers)
        except LookupError:
            self.send_data("Not found",404)
        except (KeyError,TypeError,ValueError,RuntimeError,OSError,routing_store.RoutingError):
            self.send_data("Профиль временно недоступен.",503)
        finally:
            SUB_FETCH_SLOTS.release()

def serialize_connection_changes(method):
    def wrapped(self):
        path=urlparse(self.path).path
        if path in {PANEL_PATH+suffix for suffix in ("/connection-action","/cascade-action","/cascade-ops","/ssh-cascade-action","/node-action","/backup-restore")}:
            with STATE_LOCK: return method(self)
        return method(self)
    return wrapped

Handler.do_POST=serialize_connection_changes(Handler.do_POST)

def main():
    ThreadingHTTPServer((HOST,PORT),Handler).serve_forever()

if __name__=="__main__":
    if len(sys.argv)==2 and sys.argv[1]=="--repair-site":
        write_site_html(read_site_html())
        print("Public landing page assets repaired.")
    else:
        main()



PY

if [[ "$UPDATING" != "1" ]]; then
python3 - "${DATA_FILE}" "${ADMIN}" "${PASS}" <<'PY'
import base64,hashlib,json,os,secrets,sys

data_file,admin,password=sys.argv[1],sys.argv[2],sys.argv[3]
salt=secrets.token_bytes(16)
digest=hashlib.scrypt(password.encode(),salt=salt,n=16384,r=8,p=1,dklen=32)
data={
    "admin":{"user":admin,"hash":base64.b64encode(salt+digest).decode()},
    "site":{"html":"<!doctype html><html lang=\"ru\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Система подключения</title><style>body{margin:0;min-height:100vh;display:grid;place-items:center;background:#05070b;color:#fff;font:16px system-ui}.card{width:min(700px,88vw);padding:48px;text-align:center;border:1px solid #ffffff14;border-radius:28px;background:#101722e8;box-shadow:0 30px 100px #0009}.ok{color:#65efad}h1{font-size:clamp(34px,6vw,58px)}</style></head><body><div class=\"card\"><div class=\"ok\">● ONLINE</div><h1>Система подключения</h1><p>Безопасное соединение активно.</p></div></body></html>"}
}
tmp=data_file+".tmp"
with open(tmp,"w",encoding="utf-8") as f: json.dump(data,f,ensure_ascii=True,indent=2)
os.chmod(tmp,0o600)
os.replace(tmp,data_file)
PY
fi

python3 -m py_compile "$APP_FILE"
python3 -m py_compile "$APP_DIR/wpp_subscriptions.py" "$APP_DIR/wpp_external_subscriptions.py" "$APP_DIR/wpp_subscription_dashboard.py" "$APP_DIR/wpp_panel_extras.py" "$APP_DIR/wpp_ui.py" "$APP_DIR/wpp_metrics.py" "$APP_DIR/wpp_update.py" "$APP_DIR/wpp_nodes.py" "$APP_DIR/wpp_openflux.py" "$APP_DIR/wpp_awg.py" "$APP_DIR/wpp_awg_bridge.py" "$APP_DIR/wpp_ip_mode.py" "$APP_DIR/wpp_domain_web.py" "$APP_DIR/wpp_extra_protocols.py" "$APP_DIR/wpp_firewall.py" "$APP_DIR/wpp_components.py" "$APP_DIR/wpp_cdn.py" "$APP_DIR/wpp_cdn_doctor.py" "$APP_DIR/wpp_connections.py" "$APP_DIR/wpp_backup.py" "$APP_DIR/wpp_routing.py" "$APP_DIR/wpp_cascade.py" "$APP_DIR/wpp_cascade_ui.py" "$APP_DIR/wpp_ssh_cascade.py" "$APP_DIR/wpp_ssh_cascade_ui.py" "$APP_DIR/wpp_ssh_relay_agent.py" "$APP_DIR/wpp_cascade_ops.py" "$APP_DIR/wpp_cascade_ops_ui.py" "$APP_DIR/wpp_access.py" "$APP_DIR/wpp_update_data.py"


# ---- Finish installation: service, Caddy route, permissions, start ----
echo "[3/6] Creating data..."
python3 - <<PY
import json
with open("${DATA_FILE}", encoding="utf-8") as f:
    json.load(f)
PY
chown root:root "$DATA_FILE"
chmod 0600 "$DATA_FILE"

echo "[3.5/6] Verifying administrator credentials..."
if [[ "$UPDATING" == "1" ]]; then
python3 - "$DATA_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    d=json.load(f)
assert d["admin"]["user"] and d["admin"]["hash"]
print("      Existing administrator credentials retained.")
PY
else
python3 - "$DATA_FILE" "$ADMIN" "$PASS" <<'PY'
import base64, hashlib, json, secrets, sys
p, user, password = sys.argv[1], sys.argv[2], sys.argv[3]
with open(p, encoding="utf-8") as f:
    d=json.load(f)
assert d["admin"]["user"] == user
raw=base64.b64decode(d["admin"]["hash"])
salt, expected = raw[:16], raw[16:]
actual=hashlib.scrypt(password.encode(),salt=salt,n=16384,r=8,p=1,dklen=32)
assert secrets.compare_digest(expected, actual)
print("      Administrator credentials verified.")
PY
fi

echo "[4/6] Creating systemd service..."
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=WEB PANEL PROXY V 3.0.3
After=network-online.target caddy.service tproxy-server.service mtproxy.service web-proxy-panel-firewall.service
Wants=network-online.target
Requires=web-proxy-panel-firewall.service

[Service]
Type=simple
User=root
Group=root
WorkingDirectory=$APP_DIR
ExecStart=/usr/bin/python3 $APP_FILE
Environment=WEBPROXY_DOMAIN=$DOMAIN
Environment=WEBPROXY_MTPROTO_HOST=$MTPROTO_HOST
Environment=WEBPROXY_PANEL_PATH=$PANEL_PATH
Restart=always
RestartSec=2
NoNewPrivileges=true
PrivateTmp=true
ReadWritePaths=$DATA_DIR /etc/web-proxy-panel /etc/caddy /etc/systemd/system /srv/tproxy-site
[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "$SERVICE_FILE"

echo "[4.2/6] Installing WPP console menu..."
install -o root -g root -m 0755 "$BASE/update.sh" /usr/local/sbin/web-panel-proxy-update
cat > /etc/systemd/system/web-panel-proxy-web-update.service <<'UNIT'
[Unit]
Description=WEB PANEL PROXY administrator-requested update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=root
Group=root
UMask=0077
ExecStart=/usr/bin/python3 /opt/tproxy-panel/wpp_update.py run
TimeoutStartSec=infinity
# Separate cgroup: stopping tproxy-panel during an update must not kill this job.
# No Install section: this unit runs only after an authenticated admin request.
UNIT
chmod 0644 /etc/systemd/system/web-panel-proxy-web-update.service
cat > /etc/systemd/system/web-panel-proxy-auto-update.service <<'UNIT'
[Unit]
Description=WEB PANEL PROXY automatic stable release check
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=root
Group=root
UMask=0077
ExecStart=/usr/bin/python3 /opt/tproxy-panel/wpp_update.py auto
TimeoutStartSec=180
UNIT
cat > /etc/systemd/system/web-panel-proxy-auto-update.timer <<'UNIT'
[Unit]
Description=Check for a stable WEB PANEL PROXY release every 6 hours

[Timer]
OnBootSec=20min
OnUnitActiveSec=6h
RandomizedDelaySec=30min
AccuracySec=5min
Persistent=true
Unit=web-panel-proxy-auto-update.service

[Install]
WantedBy=timers.target
UNIT
chmod 0644 /etc/systemd/system/web-panel-proxy-auto-update.service /etc/systemd/system/web-panel-proxy-auto-update.timer
cat > /etc/systemd/system/web-panel-proxy-component-update.service <<'UNIT'
[Unit]
Description=WEB PANEL PROXY component version manager
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=root
Group=root
UMask=0077
ExecStart=/usr/bin/python3 /opt/tproxy-panel/wpp_components.py run
TimeoutStartSec=infinity
UNIT
chmod 0644 /etc/systemd/system/web-panel-proxy-component-update.service
cat > /etc/systemd/system/web-panel-proxy-component-auto-update.service <<'UNIT'
[Unit]
Description=WEB PANEL PROXY automatic Xray and OpenFlux update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=root
Group=root
UMask=0077
ExecStart=/usr/bin/python3 /opt/tproxy-panel/wpp_components.py auto
TimeoutStartSec=900
UNIT
cat > /etc/systemd/system/web-panel-proxy-component-auto-update.timer <<'UNIT'
[Unit]
Description=Check stable Xray and OpenFlux releases every 6 hours

[Timer]
OnBootSec=25min
OnUnitActiveSec=6h
RandomizedDelaySec=35min
AccuracySec=5min
Persistent=true
Unit=web-panel-proxy-component-auto-update.service

[Install]
WantedBy=timers.target
UNIT
chmod 0644 /etc/systemd/system/web-panel-proxy-component-auto-update.service /etc/systemd/system/web-panel-proxy-component-auto-update.timer
cat > /usr/local/sbin/WPP <<'WPP'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

SERVICE="/etc/systemd/system/tproxy-panel.service"
DATA="/var/lib/tproxy-panel/data.json"
CADDYFILE="/etc/caddy/Caddyfile"
DROPIN="/etc/systemd/system/caddy.service.d/tproxy.conf"
LOCK="/run/lock/web-panel-proxy.lock"

die(){ echo "ОШИБКА: $*" >&2; exit 1; }
[[ ${EUID:-1} -eq 0 ]] || die "Запустите меню от root: sudo WPP"
[[ -s "$SERVICE" && -s "$DATA" ]] || die "WEB PANEL PROXY не установлен полностью."

domain(){ sed -n 's/^Environment=TPROXY_HOSTNAME=//p' "$DROPIN" 2>/dev/null | head -n1; }
panel_path(){ sed -n 's/^Environment=WEBPROXY_PANEL_PATH=//p' "$SERVICE" 2>/dev/null | head -n1; }
admin_name(){ python3 - "$DATA" <<'PY'
import json,sys
print(json.load(open(sys.argv[1],encoding="utf-8")).get("admin",{}).get("user","не задан"))
PY
}
service_state(){ systemctl is-active "$1" 2>/dev/null || echo "не найден"; }
ssl_expiry(){
    local d
    d="$(domain)"
    timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$d" </dev/null 2>/dev/null |
        openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2- || echo "не удалось прочитать"
}
port_80_state(){
    if ss -lntp 2>/dev/null | grep -Eq '(^|[[:space:]])[^[:space:]]*:80[[:space:]]'; then
        if ss -lntp 2>/dev/null | grep -E ':80[[:space:]]' | grep -q 'caddy'; then
            echo "занят Caddy — перезапустите службу"
        else
            echo "занят другой программой — конфликт"
        fi
    else
        echo "свободен (нормально, сертификат через TCP/443)"
    fi
}
pause(){ echo; read -r -p "Нажмите Enter, чтобы вернуться в меню..." _; }
lock_changes(){ exec 9>"$LOCK"; flock -n 9 || die "Установка, обновление или удаление уже выполняется."; }
unlock_changes(){ flock -u 9 2>/dev/null || true; exec 9>&-; }

show_info(){
    local d p version
    d="$(domain)"; p="$(panel_path)"; version="$(cat /etc/web-proxy-panel/version 2>/dev/null || echo '3.0.3')"
    echo
    echo "============================================================"
    echo "                 WEB PANEL PROXY"
    echo "============================================================"
    printf 'Версия:          %s\n' "$version"
    printf 'Домен:           %s\n' "$d"
    printf 'URL панели:      https://%s%s/login\n' "$d" "$p"
    printf 'Логин:           %s\n' "$(admin_name)"
    echo  "Пароль:          не хранится в открытом виде; его можно сменить"
    echo
    printf 'Панель:          %s\n' "$(service_state tproxy-panel.service)"
    printf 'Caddy:           %s\n' "$(service_state caddy.service)"
    printf 'WEB Proxy:       %s\n' "$(service_state tproxy-server.service)"
    printf 'MTProxy:         %s\n' "$(service_state mtproxy.service)"
    printf 'Xray:            %s\n' "$(service_state web-panel-proxy-xray.service)"
    printf 'OpenFlux:        %s\n' "$(service_state web-panel-proxy-openflux.service)"
    printf 'SSL действует до:%s\n' " $(ssl_expiry)"
    printf 'TCP/80:          %s\n' "$(port_80_state)"
    echo "============================================================"
}

change_credentials(){
    local current new_user new_pass
    current="$(admin_name)"
    echo
    read -r -p "Новый логин [$current]: " new_user
    new_user="${new_user:-$current}"
    [[ ${#new_user} -ge 1 && ${#new_user} -le 64 ]] || { echo "Логин должен содержать от 1 до 64 символов."; return 1; }
    read -r -s -p "Новый пароль (минимум 3 символа): " new_pass
    echo
    [[ ${#new_pass} -ge 3 ]] || { echo "Пароль должен содержать минимум 3 символа."; return 1; }
    lock_changes
    if ! WPP_NEW_USER="$new_user" WPP_NEW_PASS="$new_pass" python3 - "$DATA" <<'PY'
import base64,hashlib,json,os,secrets,sys,tempfile
p=sys.argv[1]
user=os.environ.pop("WPP_NEW_USER","")
password=os.environ.pop("WPP_NEW_PASS","")
if not user or len(user)>64 or len(password)<3:
    raise SystemExit("Некорректные учётные данные")
with open(p,encoding="utf-8") as f: d=json.load(f)
salt=secrets.token_bytes(16)
digest=hashlib.scrypt(password.encode(),salt=salt,n=16384,r=8,p=1,dklen=32)
d["admin"]={"user":user,"hash":base64.b64encode(salt+digest).decode()}
fd,tmp=tempfile.mkstemp(prefix="data.json.",dir=os.path.dirname(p))
try:
    with os.fdopen(fd,"w",encoding="utf-8") as f:
        json.dump(d,f,ensure_ascii=True,indent=2); f.flush(); os.fsync(f.fileno())
    os.chmod(tmp,0o600); os.replace(tmp,p)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
PY
    then
        unlock_changes
        echo "Не удалось сохранить учётные данные."
        return 1
    fi
    systemctl restart tproxy-panel.service
    unlock_changes
    echo "Логин и пароль изменены. Все старые сессии завершены."
}

change_path(){
    local old suffix new backup service_backup d
    old="$(panel_path)"; d="$(domain)"
    echo
    echo "Текущий путь: $old"
    read -r -p "Новый суффикс после panel- (пусто = создать случайный): " suffix
    if [[ -z "$suffix" ]]; then suffix="$(openssl rand -hex 16)"; fi
    suffix="${suffix,,}"
    [[ "$suffix" =~ ^[a-z0-9][a-z0-9-]{2,58}[a-z0-9]$ ]] || {
        echo "Используйте 4–60 символов: латинские буквы, цифры и дефис; без дефиса по краям."
        return 1
    }
    new="/panel-$suffix"
    [[ "$new" != "$old" ]] || { echo "Этот путь уже используется."; return 1; }
    lock_changes
    backup="$(mktemp "${TMPDIR:-/var/tmp}/wpp-Caddyfile.XXXXXX")"
    service_backup="$(mktemp "${TMPDIR:-/var/tmp}/wpp-panel-service.XXXXXX")"
    cp -a "$CADDYFILE" "$backup"; cp -a "$SERVICE" "$service_backup"
    rollback_path(){
        cp -a "$backup" "$CADDYFILE"; cp -a "$service_backup" "$SERVICE"
        systemctl daemon-reload
        systemctl restart tproxy-panel.service caddy.service 2>/dev/null || true
        rm -f "$backup" "$service_backup"
        unlock_changes
    }
    if ! python3 - "$CADDYFILE" "$SERVICE" "$old" "$new" <<'PY'
import re,sys
caddy,service,old,new=sys.argv[1:]
s=open(caddy,encoding="utf-8").read()
pattern=r'\n\s*handle(?:_path)?\s+'+re.escape(old)+r'/\*\s*\{\s*reverse_proxy\s+127\.0\.0\.1:8090\s*\}\s*'
s,n=re.subn(pattern,'\n',s,count=1,flags=re.S)
if n!=1: raise SystemExit("Не найден текущий маршрут панели в Caddy")
m=re.search(r'(?m)^\s*reverse_proxy 127\.0\.0\.1:8080\s*\{',s)
if not m: raise SystemExit("Не найден маршрут WEB Proxy в Caddy")
route="    handle "+new+"/* {\n        reverse_proxy 127.0.0.1:8090\n    }\n\n"
s=s[:m.start()]+route+s[m.start():]
open(caddy,"w",encoding="utf-8").write(s)
u=open(service,encoding="utf-8").read()
u,n=re.subn(r'(?m)^Environment=WEBPROXY_PANEL_PATH=.*$',"Environment=WEBPROXY_PANEL_PATH="+new,u,count=1)
if n!=1: raise SystemExit("Не найден путь панели в systemd-службе")
open(service,"w",encoding="utf-8").write(u)
PY
    then
        rollback_path; echo "Смена пути отменена."; return 1
    fi
    caddy fmt --overwrite "$CADDYFILE" >/dev/null 2>&1 || true
    if ! caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1; then
        rollback_path; echo "Новая конфигурация Caddy не прошла проверку. Старый путь восстановлен."; return 1
    fi
    systemctl daemon-reload
    if ! systemctl restart tproxy-panel.service caddy.service ||
       ! curl -fsS --max-time 5 "http://127.0.0.1:8090${new}/__health" >/dev/null ||
       ! curl -kfsS --max-time 10 "https://${d}${new}/__health" >/dev/null; then
        rollback_path; echo "Проверка нового URL не прошла. Старый путь восстановлен."; return 1
    fi
    rm -f "$backup" "$service_backup"
    unlock_changes
    echo "Новый URL панели: https://${d}${new}/login"
}

run_update(){
    echo
    echo "Запускается безопасное обновление до последней опубликованной версии..."
    exec /usr/local/sbin/web-panel-proxy-update
}

maintain_ssl(){
    echo
    echo "Проверяю HTTPS-сертификат и запускаю обслуживание Caddy..."
    lock_changes
    if /usr/local/sbin/web-panel-proxy-sync-tls --force; then
        unlock_changes
        echo "SSL-сертификат действителен; копия для Hysteria2 синхронизирована."
        echo "TCP/80 не требуется; сертификат обновляется через TLS на TCP/443: $(port_80_state)"
    else
        unlock_changes
        echo "Не удалось подтвердить обновление SSL. Проверьте DNS, TCP/443 и журнал Caddy."
        return 1
    fi
}

run_remove(){
    echo
    echo "Запускается полное удаление WEB PANEL PROXY..."
    exec /usr/local/sbin/web-panel-proxy-uninstall
}

while true; do
    clear 2>/dev/null || true
    echo "============================================================"
    echo "              WEB PANEL PROXY — WPP MENU"
    echo "============================================================"
    echo "  1) Информация"
    echo "  2) Обновить"
    echo "  3) Сменить логин и пароль"
    echo "  4) Сменить URL-путь панели"
    echo "  5) Проверить SSL-сертификат"
    echo "  6) Удалить"
    echo "  0) Выход"
    echo "============================================================"
    read -r -p "Выберите пункт: " choice
    case "$choice" in
        1) show_info; pause ;;
        2) run_update ;;
        3) change_credentials || true; pause ;;
        4) change_path || true; pause ;;
        5) maintain_ssl || true; pause ;;
        6) run_remove ;;
        0) exit 0 ;;
        *) echo "Неизвестный пункт."; sleep 1 ;;
    esac
done
WPP
chmod 0755 /usr/local/sbin/WPP
ln -sfn /usr/local/sbin/WPP /usr/local/sbin/wpp

echo "[4.5/6] Configuring Caddy panel route..."
CADDYFILE="/etc/caddy/Caddyfile"
test -s "$CADDYFILE" || die "Caddyfile is missing."

python3 - "$CADDYFILE" "$PANEL_PATH" "$DOMAIN" "$ACME_EMAIL" "$XRAY_PATH" <<'PY'
import re, sys
from pathlib import Path
sys.path.insert(0, "/opt/tproxy-panel")
import wpp_cdn_doctor
p, path, domain, email, xray_path = sys.argv[1:]
s = Path(p).read_text(encoding="utf-8")
if re.fullmatch(r"/vless-[a-f0-9]{24}", xray_path):
    direct_path = xray_path
    cdn_path = xray_path + "-cdn"
    vk_path = xray_path + "-vk/media/hls/playlist.m3u8"
    beget_path = xray_path + "-beget/segment0.ts"
    selectel_path = xray_path + "-selectel/upload.m3u8"
    timeweb_path = xray_path + "-timeweb/api/v2/sync/stream"
elif re.fullmatch(r"/assets/[a-f0-9]{12}/[a-f0-9]{12}", xray_path):
    direct_path = xray_path + "/index.html"
    cdn_path = xray_path + "/config.json"
    vk_path = xray_path + "/media/hls/playlist.m3u8"
    beget_path = xray_path + "/segment0.ts"
    selectel_path = xray_path + "/upload.m3u8"
    timeweb_path = xray_path + "/api/v2/sync/stream"
else:
    raise SystemExit("Stored VLESS path is invalid")
legacy_address = re.compile(
    r"(?m)^(?P<indent>\s*)(?:"
    r":443\s*,\s*" + re.escape(domain) +
    r"|" + re.escape(domain) + r"\s*,\s*:443"
    r"|https://" + re.escape(domain) + r"(?::443)?"
    r"|" + re.escape(domain) + r":443)\s*\{\s*$"
)
s = legacy_address.sub(lambda m:m.group("indent")+domain+" {",s,count=1)

# Materialize the core Caddyfile placeholders before validation.
s = s.replace("{$TPROXY_HOSTNAME}", domain)
s = s.replace("{$ACME_EMAIL}", email)
s = wpp_cdn_doctor.remove_caddy_probe(s)
s = re.sub(
    r'\n\s*handle /wpp-sub/\*\s*\{\s*reverse_proxy 127\.0\.0\.1:8090\s*\}[ \t]*\n?',
    '\n', s, flags=re.S,
)
s = re.sub(
    r'\n\s*handle /wpp-direct/\*\s*\{\s*reverse_proxy 127\.0\.0\.1:8090\s*\}[ \t]*\n?',
    '\n', s, flags=re.S,
)
s = re.sub(
    r'\n\s*handle /wpp-api/\*\s*\{\s*reverse_proxy 127\.0\.0\.1:8090\s*\}[ \t]*\n?',
    '\n', s, flags=re.S,
)
s = re.sub(
    r'\n\s*handle(?:_path)? /panel-[a-z0-9-]{3,64}/\*\s*\{\s*reverse_proxy 127\.0\.0\.1:8090\s*\}[ \t]*\n?',
    '\n',
    s,
    flags=re.S,
)
# Remove the complete managed block written by the experimental V2.2 router
# before installing the single stable VLESS XHTTP route.
s = re.sub(
    r'\n?\s*# WPP XRAY ROUTES BEGIN\n.*?\n\s*# WPP XRAY ROUTES END\n?',
    '\n',
    s,
    flags=re.S,
)
s = re.sub(
    r'\n\s*@web_panel_vless\s+path\s+/vless-[a-f0-9]{24}(?:\s+/vless-[a-f0-9]{24}/\*)?\s*\n\s*reverse_proxy\s+@web_panel_vless\s+h2c://127\.0\.0\.1:10000\s*\{\s*flush_interval\s+-1\s*\}\s*',
    '\n',
    s,
    flags=re.S,
)
s = re.sub(
    r'\n\s*@web_panel_vless\s+path\s+/vless-[a-f0-9]{24}(?:\s+/vless-[a-f0-9]{24}/\*)?\s*\n\s*handle\s+@web_panel_vless\s*\{\s*reverse_proxy\s+127\.0\.0\.1:10000\s*\{\s*transport\s+http\s*\{\s*versions\s+h2c\s*\}\s*flush_interval\s+-1\s*\}\s*\}\s*',
    '\n',
    s,
    flags=re.S,
)
s = re.sub(
    r'(?m)^([ \t]*' + re.escape(domain) + r'[ \t]*\{)[ \t]*\n(?:[ \t]*\n)*',
    r'\1\n\n',
    s,
    count=1,
)
s = re.sub(r'\n{3,}(?=[ \t]*reverse_proxy 127\.0\.0\.1:8080)', '\n\n', s)
m = re.search(r'(?m)^[ \t]*reverse_proxy 127\.0\.0\.1:8080[ \t]*\{', s)
if not m:
    raise SystemExit("Could not locate tproxy relay reverse_proxy in Caddyfile")
route = (
    "    handle /wpp-api/* {\n"
    "        reverse_proxy 127.0.0.1:8090\n"
    "    }\n\n"
    "    handle /wpp-sub/* {\n"
    "        reverse_proxy 127.0.0.1:8090\n"
    "    }\n\n"
    "    handle /wpp-direct/* {\n"
    "        reverse_proxy 127.0.0.1:8090\n"
    "    }\n\n"
    + wpp_cdn_doctor.caddy_probe_route()
    + "    # WPP XRAY ROUTES BEGIN\n"
    "    @web_panel_vless_direct path " + direct_path + " " + direct_path + "/*\n"
    "    handle @web_panel_vless_direct {\n"
    "        reverse_proxy 127.0.0.1:10000 {\n"
    "            transport http {\n"
    "                versions h2c\n"
    "            }\n"
    "            flush_interval -1\n"
    "        }\n"
    "    }\n\n"
    "    @web_panel_vless_cdn path " + cdn_path + " " + cdn_path + "/*\n"
    "    handle @web_panel_vless_cdn {\n"
    "        header Cache-Control \"no-store, no-cache\"\n"
    "        header CDN-Cache-Control \"no-store\"\n"
    "        header X-Accel-Buffering \"no\"\n"
    "        reverse_proxy 127.0.0.1:10001 {\n"
    "            transport http {\n"
    "                versions h2c\n"
    "            }\n"
    "            flush_interval -1\n"
    "        }\n"
    "    }\n"
    "\n"
    "    @web_panel_vless_beget path " + beget_path + " " + beget_path + "/*\n"
    "    handle @web_panel_vless_beget {\n"
    "        header Cache-Control \"no-store, no-cache\"\n"
    "        header CDN-Cache-Control \"no-store\"\n"
    "        header X-Accel-Buffering \"no\"\n"
    "        reverse_proxy 127.0.0.1:10002 {\n"
    "            transport http {\n"
    "                versions h2c\n"
    "            }\n"
    "            flush_interval -1\n"
    "        }\n"
    "    }\n"
    "\n"
    "    @web_panel_vless_vk path " + vk_path + " " + vk_path + "/*\n"
    "    handle @web_panel_vless_vk {\n"
    "        header Cache-Control \"no-store, no-cache\"\n"
    "        header CDN-Cache-Control \"no-store\"\n"
    "        header X-Accel-Buffering \"no\"\n"
    "        reverse_proxy 127.0.0.1:10004 {\n"
    "            transport http {\n"
    "                versions h2c\n"
    "            }\n"
    "            flush_interval -1\n"
    "        }\n"
    "    }\n"
    "\n"
    "    @web_panel_vless_selectel path " + selectel_path + " " + selectel_path + "/*\n"
    "    handle @web_panel_vless_selectel {\n"
    "        header Cache-Control \"no-store, no-cache\"\n"
    "        header CDN-Cache-Control \"no-store\"\n"
    "        header X-Accel-Buffering \"no\"\n"
    "        header Accept-Ranges \"none\"\n"
    "        reverse_proxy 127.0.0.1:10003 {\n"
    "            transport http {\n"
    "                versions h2c\n"
    "            }\n"
    "            flush_interval -1\n"
    "        }\n"
    "    }\n"
    "\n"
    "    @web_panel_vless_timeweb path " + timeweb_path + " " + timeweb_path + "/*\n"
    "    handle @web_panel_vless_timeweb {\n"
    "        header Cache-Control \"no-store, no-cache\"\n"
    "        header CDN-Cache-Control \"no-store\"\n"
    "        header X-Accel-Buffering \"no\"\n"
    "        reverse_proxy 127.0.0.1:10005 {\n"
    "            transport http {\n"
    "                versions h2c\n"
    "            }\n"
    "            flush_interval -1\n"
    "        }\n"
    "    }\n"
    "    # WPP XRAY ROUTES END\n\n"
    "    handle " + path + "/* {\n"
    "        reverse_proxy 127.0.0.1:8090\n"
    "    }\n\n"
)
s = s[:m.start()] + route + s[m.start():]

# Keep TCP/80 free. Certificates use TLS-ALPN-01 on TCP/443 and Caddy does
# not create the automatic HTTP redirect listener.
s = re.sub(
    r'\n?\s*# WPP HTTP REDIRECT BEGIN\n.*?\n\s*# WPP HTTP REDIRECT END\n?',
    '\n', s, flags=re.S,
)
s = re.sub(
    r'\n?\s*# WPP TLS WITHOUT PORT 80 BEGIN\n.*?\n\s*# WPP TLS WITHOUT PORT 80 END\n?',
    '\n', s, flags=re.S,
)
def block_end(lines, start):
    depth = 0
    for index in range(start, len(lines)):
        depth += lines[index].count("{") - lines[index].count("}")
        if depth == 0:
            return index
    raise SystemExit("Unclosed Caddy block")
lines = s.splitlines(keepends=True)
global_start = next((i for i,line in enumerate(lines) if line.strip() == "{"), None)
if global_start is None:
    lines[0:0] = ["{\n", "\tauto_https disable_redirects\n", "}\n", "\n"]
else:
    global_end = block_end(lines,global_start)
    body = [line for line in lines[global_start+1:global_end]
            if not re.match(r'^\s*auto_https\b',line)]
    lines[global_start+1:global_end] = ["\tauto_https disable_redirects\n"] + body
site_pattern = re.compile(r"^\s*"+re.escape(domain)+r"\s*\{\s*$")
site_start = next((i for i,line in enumerate(lines) if site_pattern.match(line)),None)
if site_start is None:
    raise SystemExit("WEB PANEL PROXY Caddy site block was not found")
tls_block = [
    "\t# WPP TLS WITHOUT PORT 80 BEGIN\n",
    "\ttls {\n",
    "\t\tissuer acme {\n",
    "\t\t\tdisable_http_challenge\n",
    "\t\t}\n",
    "\t}\n",
    "\t# WPP TLS WITHOUT PORT 80 END\n",
    "\n",
]
lines[site_start+1:site_start+1] = tls_block
Path(p).write_text("".join(lines),encoding="utf-8")
PY

if grep -Eq '\{\$(TPROXY_HOSTNAME|ACME_EMAIL)\}' "$CADDYFILE"; then
    echo "ERROR: unresolved Caddy environment placeholders remain."
    sed -n '1,100p' "$CADDYFILE" || true
    exit 1
fi

python3 - "$CADDYFILE" "$DOMAIN" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0,'/opt/tproxy-panel')
from wpp_extra_protocols import render_direct_ingress, write_caddy
path=Path(sys.argv[1])
write_caddy(path,render_direct_ingress(path.read_text(encoding='utf-8'),sys.argv[2]))
PY
python3 - "$CADDYFILE" "$DOMAIN" <<'PY'
from pathlib import Path
import sys
sys.path.insert(0, '/opt/tproxy-panel')
from wpp_ip_mode import atomic, cert_settings
path=Path(sys.argv[1])
text=path.read_text(encoding='utf-8')
updated=cert_settings(text,sys.argv[2])
if updated!=text:
    atomic(path,updated.encode())
PY
caddy fmt --overwrite "$CADDYFILE" >/dev/null 2>&1 || true

if ! caddy validate --config "$CADDYFILE" --adapter caddyfile; then
    echo
    echo "ERROR: Caddy validation failed."
    sed -n '1,100p' "$CADDYFILE" || true
    exit 1
fi

cat > /etc/systemd/system/web-panel-proxy-cascade-monitor.service <<'UNIT'
[Unit]
Description=WEB PANEL PROXY cascade health and failover
After=network-online.target tproxy-panel.service
[Service]
Type=oneshot
User=root
UMask=0077
Nice=10
ExecStart=/usr/local/sbin/web-proxy-panelctl cascade-monitor
TimeoutStartSec=600
UNIT
cat > /etc/systemd/system/web-panel-proxy-cascade-monitor.timer <<'UNIT'
[Unit]
Description=WEB PANEL PROXY cascade monitoring schedule
[Timer]
OnActiveSec=45
OnUnitInactiveSec=60
AccuracySec=10
Unit=web-panel-proxy-cascade-monitor.service
[Install]
WantedBy=timers.target
UNIT

systemctl daemon-reload
echo "      Activating Caddy..."
if ! systemctl restart caddy.service; then
    systemctl --no-pager --full status caddy.service >&2 || true
    journalctl -u caddy.service -n 60 --no-pager >&2 || true
    die "Caddy failed to start."
fi
systemctl enable web-proxy-panel-firewall.service
if ! systemctl restart web-proxy-panel-firewall.service; then
    systemctl --no-pager --full status web-proxy-panel-firewall.service >&2 || true
    journalctl -u web-proxy-panel-firewall.service -n 40 --no-pager >&2 || true
    die "The panel firewall failed to start."
fi
systemctl enable web-proxy-panel-traffic.timer web-panel-proxy-metrics.timer
systemctl enable --now web-panel-proxy-auto-update.timer
systemctl enable --now web-panel-proxy-component-auto-update.timer
systemctl stop web-proxy-panel-traffic.timer web-panel-proxy-metrics.timer
systemctl reset-failed web-proxy-panel-traffic.service web-panel-proxy-metrics.service 2>/dev/null || true
systemctl enable tproxy-panel.service
systemctl restart tproxy-panel.service

echo "      Initializing user/secret manager..."
"$MANAGER" init

echo "      Checking initial traffic collection..."
systemctl restart web-proxy-panel-traffic.service || {
    journalctl -u web-proxy-panel-traffic.service -n 30 --no-pager >&2 || true
    die "Traffic collection failed; update cannot be considered successful."
}
echo "      Checking initial VPS metrics..."
systemctl restart web-panel-proxy-metrics.service || {
    journalctl -u web-panel-proxy-metrics.service -n 30 --no-pager >&2 || true
    die "VPS metrics failed; update cannot be considered successful."
}
systemctl restart web-proxy-panel-traffic.timer web-panel-proxy-metrics.timer
systemctl is-active --quiet web-panel-proxy-auto-update.timer || die "Automatic update timer did not start."
systemctl is-active --quiet web-panel-proxy-component-auto-update.timer || die "Component update timer did not start."
for timer in web-proxy-panel-traffic.timer web-panel-proxy-metrics.timer; do
    systemctl is-active --quiet "$timer" || die "Collector timer did not start: $timer"
    timer_state="$(systemctl show --property=SubState --value "$timer")"
    case "$timer_state" in
        waiting|running) ;;
        *) die "Collector timer has no future trigger: $timer ($timer_state)" ;;
    esac
done

chown -R root:tproxy /srv/tproxy-site
find /srv/tproxy-site -type d -exec chmod 0750 {} +
find /srv/tproxy-site -type f -exec chmod 0640 {} +

echo "[5/6] Starting service..."
systemctl restart caddy.service
if [[ -f /etc/web-proxy-panel/mtproxy-economy ]]; then
    systemctl disable --now tproxy-server.service mtproxy.service >/dev/null 2>&1 || true
else
    systemctl restart tproxy-server.service
    systemctl restart mtproxy.service
fi

# Re-publish the retained author source through the current CSP-safe renderer.
# This automatically repairs pages saved by the affected release where the
# HTML loaded but its inline styles and scripts were blocked by the browser.
WEBPROXY_DOMAIN="$DOMAIN" \
WEBPROXY_MTPROTO_HOST="$MTPROTO_HOST" \
WEBPROXY_PANEL_PATH="$PANEL_PATH" \
    python3 "$APP_FILE" --repair-site

# Ensure no stale copy of this exact panel occupies 127.0.0.1:8090.
systemctl stop tproxy-panel.service 2>/dev/null || true
pkill -f '[/]opt/tproxy-panel/panel\.py' 2>/dev/null || true
sleep 0.3

if ss -lntp 2>/dev/null | grep -Eq ':8090\\b'; then
    echo "ERROR: 127.0.0.1:8090 is still occupied before starting the panel."
    ss -lntp 2>/dev/null | grep -E ':8090\\b' || true
    exit 1
fi

systemctl start tproxy-panel.service
sleep 1

required_units=(caddy.service tproxy-panel.service)
if [[ ! -f /etc/web-proxy-panel/mtproxy-economy ]]; then
    required_units+=(tproxy-server.service mtproxy.service)
fi
for unit in "${required_units[@]}"; do
    systemctl is-active --quiet "$unit" || {
        echo "ERROR: $unit failed to become active."
        systemctl --no-pager --full status "$unit" || true
        if [[ "$unit" == "tproxy-panel.service" ]]; then
            echo "--- Current panel journal ---"
            journalctl -u tproxy-panel.service --since "2 minutes ago" -n 120 --no-pager || true
        fi
        exit 1
    }
done

if ss -lntp 2>/dev/null | grep -E ':80[[:space:]]' | grep -q 'caddy'; then
    echo "ERROR: Caddy still occupies TCP/80 after applying the HTTPS-only configuration."
    ss -lntp 2>/dev/null | grep -E ':(80|443)[[:space:]]' || true
    exit 1
fi
if ! /usr/local/sbin/web-panel-proxy-sync-tls --force; then
    echo "ERROR: TLS certificate validation failed after switching ACME to TCP/443."
    journalctl -u caddy.service -n 80 --no-pager >&2 || true
    exit 1
fi

echo "[6/6] Checking panel service and route..."
if ! systemctl is-active --quiet tproxy-panel.service; then
    echo "ERROR: tproxy-panel.service is not active."
    systemctl --no-pager --full status tproxy-panel.service || true
    journalctl -u tproxy-panel.service --since "10 minutes ago" -n 80 --no-pager || true
    exit 1
fi

if ! curl -fsS --max-time 5 "http://127.0.0.1:8090${PANEL_PATH}/__health" >/dev/null; then
    echo "ERROR: panel is not answering on 127.0.0.1:8090."
    ss -lntp 2>/dev/null | grep -E ':8090\b' || true
    journalctl -u tproxy-panel.service --since "10 minutes ago" -n 80 --no-pager || true
    exit 1
fi

# Check the local HTTPS route with the real hostname for HTTP and TLS SNI.
# Public DNS availability is independent of this installation check.
if ! caddy_health="$(curl -q --noproxy '*' -kfsS --max-time 10 \
    --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}${PANEL_PATH}/__health")" ||
    [[ "$caddy_health" != OK ]]; then
    echo "ERROR: Local Caddy panel route did not return the panel health response."
    echo "--- Caddy route ---"
    grep -n -A4 -B2 "${PANEL_PATH}" "$CADDYFILE" || true
    echo "--- panel service ---"
    systemctl --no-pager --full status tproxy-panel.service || true
    journalctl -u tproxy-panel.service --since "10 minutes ago" -n 50 --no-pager || true
    exit 1
fi

if ! timeout 5s getent ahosts "$DOMAIN" >/dev/null 2>&1; then
    printf 'WARNING: Local Caddy route passed, but this VPS could not resolve %s. Check public DNS and the VPS resolver.\n' "$DOMAIN" >&2
fi

systemctl enable --now web-panel-proxy-cascade-monitor.timer

# Retire components owned by the withdrawn experimental integrations only
# after the stable panel, Caddy and proxy services have passed health checks.
if [[ -e /etc/web-proxy-panel/mieru-ufw-owned ]]; then
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
        while read -r old_port; do
            [[ "$old_port" =~ ^[0-9]+$ ]] || continue
            (( old_port >= 1 && old_port <= 65535 )) || continue
            ufw --force delete allow "${old_port}/tcp" >/dev/null 2>&1 || true
        done < /etc/web-proxy-panel/mieru-ufw-owned
    fi
    rm -f /etc/web-proxy-panel/mieru-ufw-owned
fi
if [[ -e /etc/web-proxy-panel/mita-package-owned ]]; then
    command -v mita >/dev/null 2>&1 && mita stop >/dev/null 2>&1 || true
    apt-get -o DPkg::Lock::Timeout=600 remove -y mita >/dev/null || die "Could not remove the WPP-owned Mieru package."
    rm -f /etc/web-proxy-panel/mita-package-owned
    if ! getent group mita >/dev/null 2>&1; then
        groupadd --system mita
        touch /etc/web-proxy-panel/mita-group-owned
    fi
    if ! id -u mita >/dev/null 2>&1; then
        useradd --system --gid mita --home-dir /var/lib/mita --create-home --shell /usr/sbin/nologin mita
        touch /etc/web-proxy-panel/mita-user-owned
    fi
fi
rm -f /etc/web-proxy-panel/mieru-server.json /etc/web-proxy-panel/mieru-port
if [[ -e /etc/web-proxy-panel/naive-caddy-owned ]]; then
    rm -rf -- /opt/web-panel-proxy/caddy-naive
    rm -f /etc/web-proxy-panel/naive-caddy-owned
fi

echo
echo "============================================================"
if [[ "$UPDATING" == "1" ]]; then
echo "          WEB PANEL PROXY V 3.0.3 UPDATED"
else
echo "         WEB PANEL PROXY V 3.0.3 IS READY"
fi
echo "============================================================"
echo
echo "Panel URL:"
echo "  https://${DOMAIN}${PANEL_PATH}/login"
echo
NODE_API_TOKEN="$(python3 - "$DOMAIN" <<'PY'
import sys
sys.path.insert(0,"/opt/tproxy-panel")
import wpp_nodes
try:
    key=open("/var/lib/tproxy-panel/api.key",encoding="ascii").read().strip()
    print(wpp_nodes.make_connection_token(sys.argv[1],key))
except (OSError,ValueError):
    pass
PY
)"
if [[ "$UPDATING" != "1" && "$NODE_API_TOKEN" == wppnode1_* ]]; then
echo "Node API token:"
echo "  ${NODE_API_TOKEN}"
echo
fi
echo "Administrator login:"
echo "  ${ADMIN}"
echo
if [[ "$UPDATING" == "1" ]]; then
echo "Administrator password: retained (unchanged)"
echo
else
echo "Administrator password:"
echo "  ${PASS}"
echo
fi
echo "YouTube:"
echo "  https://www.youtube.com/@POLESNIESOVETI12"
echo
echo "GitHub:"
echo "  https://github.com/POLESNIESOVETI12/web-panel-proxy"
echo "============================================================"
