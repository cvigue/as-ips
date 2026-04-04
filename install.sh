#!/usr/bin/env bash
# install.sh — Suricata 8 NFQ + OpenVPN AS PoC
# Target: Debian 12 (bookworm). Safe to re-run; every step is idempotent.
#
# Sections (run in order):
#   1. System prep          — forwarding, base packages
#   2. OpenVPN Access Server — repo + package
#   3. Suricata 8 build     — deps → rustup → source build (8.0.4)
#   4. Config + rules       — deploy yaml / local.rules, run suricata-update
#   5. Systemd override     — NFQ mode (-q 0), drop-in unit
#   6. iptables NFQUEUE     — FORWARD rules on as0, persist via nftables-persistent
#   7. Start services
#
# Overrideable env vars:
#   SURICATA_VERSION   default: 8.0.4
#   OVPN_TUN_IF        default: as0      (OpenVPN AS TUN interface)
#   NFQ_QUEUE          default: 0        (must match -q flag and --queue-num)
#   BUILD_JOBS         default: nproc
#
# Usage:
#   sudo bash install.sh

set -euo pipefail

BOLD='\033[1m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; RESET='\033[0m'
info()    { echo -e "${GREEN}[+]${RESET} $*"; }
warn()    { echo -e "${YELLOW}[!]${RESET} $*"; }
fatal()   { echo -e "\033[0;31m[✗]${RESET} $*" >&2; exit 1; }
section() { echo; echo -e "${BOLD}══ $* ══${RESET}"; }

[[ $EUID -ne 0 ]] && fatal "Run as root (sudo bash $0)"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SURICATA_VERSION="${SURICATA_VERSION:-8.0.4}"
OVPN_TUN_IF="${OVPN_TUN_IF:-as0}"
NFQ_QUEUE="${NFQ_QUEUE:-0}"
BUILD_JOBS="${BUILD_JOBS:-$(nproc)}"
BUILD_DIR="/tmp/suricata-build"
SURICATA_BIN="/usr/bin/suricata"

# ── 1. System prep ─────────────────────────────────────────────────────────────
section "System prep"

# IP forwarding — needed for VPN traffic to transit the server
if [[ ! -f /etc/sysctl.d/99-ovpn-poc.conf ]]; then
    cat > /etc/sysctl.d/99-ovpn-poc.conf <<EOF
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
EOF
    /usr/sbin/sysctl -p /etc/sysctl.d/99-ovpn-poc.conf
    info "IP forwarding enabled"
else
    info "IP forwarding already configured"
fi

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl gnupg lsb-release \
    iptables iptables-persistent netfilter-persistent \
    jq python3-pip

# ── 2. OpenVPN Access Server ───────────────────────────────────────────────────
section "OpenVPN Access Server"

if dpkg -l openvpn-as 2>/dev/null | grep -q '^ii'; then
    info "openvpn-as already installed — skipping"
else
    info "Adding OpenVPN AS repository (Debian bookworm)"
    # Reference: https://openvpn.net/as-docs/debian.html
    OVPN_GPG_DST="/etc/apt/keyrings/as-repository.asc"
    OVPN_SOURCES="/etc/apt/sources.list.d/openvpn-as.list"

    mkdir -p /etc/apt/keyrings
    if [[ ! -f "$OVPN_GPG_DST" ]]; then
        curl -fsSL "https://as-repository.openvpn.net/as-repo-public.asc" \
            -o "$OVPN_GPG_DST"
    fi
    if [[ ! -f "$OVPN_SOURCES" ]]; then
        echo "deb [arch=$(dpkg --print-architecture) signed-by=${OVPN_GPG_DST}] http://packages.openvpn.net/as/debian bookworm main" \
            > "$OVPN_SOURCES"
    fi

    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y openvpn-as
    info "openvpn-as installed"
    echo
    warn "OpenVPN AS first-run credentials printed above."
    warn "Admin UI: https://$(hostname -I | awk '{print $1}'):943/admin"
fi

# ── 3. Suricata 8 — build from source ─────────────────────────────────────────
section "Suricata ${SURICATA_VERSION} — build from source"

suricata_installed_version() {
    # Suricata 8: "This is Suricata version 8.0.4 RELEASE"
    "$SURICATA_BIN" --build-info 2>/dev/null \
        | awk '/This is Suricata version/ {print $5}' || true
}

INSTALLED_VER="$(suricata_installed_version)"
if [[ "$INSTALLED_VER" == "$SURICATA_VERSION" ]]; then
    info "Suricata ${SURICATA_VERSION} already installed — skipping build"
else
    # 3a. Build-time apt dependencies (all from bookworm; no sid needed)
    # cbindgen NOT installed via apt — bookworm's 0.24.3 is too old; cargo handles it below
    info "Installing build dependencies"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential pkg-config git autoconf automake libtool \
        libpcre2-dev libyaml-dev libjansson-dev libpcap-dev \
        libnet1-dev libmagic-dev libnetfilter-queue-dev libcap-ng-dev \
        libssl-dev zlib1g-dev libnspr4-dev libnss3-dev \
        libmaxminddb-dev libluajit-5.1-dev \
        python3 python3-dev

    # 3b. Rust — bookworm ships 1.63 which is too old; use rustup for stable
    RUST_MIN="1.74"   # minimum Rust version Suricata 8 requires
    RUSTUP_HOME="/root/.rustup"
    CARGO_HOME="/root/.cargo"
    export RUSTUP_HOME CARGO_HOME
    export PATH="$CARGO_HOME/bin:$PATH"

    need_rustup=false
    if command -v rustc &>/dev/null; then
        RUST_VER="$(rustc --version | awk '{print $2}')"
        info "Found rustc ${RUST_VER}"
        if ! printf '%s\n%s' "$RUST_MIN" "$RUST_VER" | sort -V -C; then
            warn "Rust ${RUST_VER} < ${RUST_MIN} required; installing via rustup"
            need_rustup=true
        fi
    else
        warn "rustc not found; installing via rustup"
        need_rustup=true
    fi

    if $need_rustup; then
        curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --no-modify-path
        source "$CARGO_HOME/env"
        info "Rust installed: $(rustc --version)"
    fi

    # 3c. cbindgen — Debian bookworm ships 0.24.3; Suricata 8 needs ≥ 0.26.
    #     Always install via cargo so we get a recent version regardless of distro.
    CBINDGEN_MIN="0.26"
    CBINDGEN_VER="$(cbindgen --version 2>/dev/null | awk '{print $2}' || echo 0)"
    if ! printf '%s\n%s' "$CBINDGEN_MIN" "$CBINDGEN_VER" | sort -V -C; then
        info "Installing cbindgen via cargo (apt version ${CBINDGEN_VER} < ${CBINDGEN_MIN})"
        cargo install --quiet cbindgen
    else
        info "cbindgen ${CBINDGEN_VER} OK"
    fi

    # 3d. Download source tarball
    TARBALL="suricata-${SURICATA_VERSION}.tar.gz"
    # OISF does not publish release assets on GitHub; use the API tarball endpoint
    TARBALL_URL="https://api.github.com/repos/OISF/suricata/tarball/suricata-${SURICATA_VERSION}"
    TARBALL_PATH="/tmp/${TARBALL}"

    if [[ ! -f "$TARBALL_PATH" ]]; then
        info "Downloading Suricata ${SURICATA_VERSION}"
        curl -fsSL --progress-bar "$TARBALL_URL" -o "$TARBALL_PATH"
    else
        info "Tarball already cached at ${TARBALL_PATH}"
    fi

    # 3e. Extract and build
    rm -rf "$BUILD_DIR"
    mkdir -p "$BUILD_DIR"
    tar -xzf "$TARBALL_PATH" -C "$BUILD_DIR" --strip-components=1

    pushd "$BUILD_DIR" >/dev/null

    # GitHub API tarballs are raw git archives — configure is not pre-generated.
    # autogen.sh runs autoconf/automake to produce it.
    if [[ ! -f configure ]]; then
        info "Running ./autogen.sh  (generates configure from configure.ac)"
        ./autogen.sh 2>&1 | tail -3
    fi

    info "Running ./configure  (this takes ~1 min)"
    ./configure \
        --prefix=/usr \
        --sysconfdir=/etc \
        --localstatedir=/var \
        --enable-nfqueue \
        --enable-nss \
        --enable-geoip \
        --disable-gccmarch-native \
        --with-libpcre2-includes=/usr/include \
        --with-systemdsystemunitdir=/lib/systemd/system \
        2>&1 | tail -5

    info "Building Suricata ${SURICATA_VERSION} (using ${BUILD_JOBS} jobs)"
    make -j"$BUILD_JOBS" 2>&1 | tail -5

    info "Installing"
    make install install-conf 2>&1 | tail -5
    ldconfig

    popd >/dev/null
    rm -rf "$BUILD_DIR"

    # Verify
    NEW_VER="$(suricata_installed_version)"
    if [[ "$NEW_VER" != "$SURICATA_VERSION" ]]; then
        fatal "Build succeeded but version mismatch: got '${NEW_VER}', expected '${SURICATA_VERSION}'"
    fi
    info "Suricata ${NEW_VER} installed at ${SURICATA_BIN}"
    "$SURICATA_BIN" --build-info | grep "Features:" || true
fi

# suricata-update — use pip if not available via apt (common on Debian 12)
if ! command -v suricata-update &>/dev/null; then
    info "Installing suricata-update via pip"
    pip3 install --quiet --break-system-packages suricata-update
fi

# ── 4. Deploy config + rules ───────────────────────────────────────────────────
section "Suricata config + rules"

mkdir -p /etc/suricata/rules /var/log/suricata /var/run/suricata

# suricata.yaml — back up the original exactly once, then always deploy ours
YAML_DST="/etc/suricata/suricata.yaml"
if [[ -f "$YAML_DST" && ! -f "${YAML_DST}.orig" ]]; then
    cp "$YAML_DST" "${YAML_DST}.orig"
    info "Backed up original config to ${YAML_DST}.orig"
fi
cp "$SCRIPT_DIR/suricata/suricata.yaml" "$YAML_DST"
info "Deployed suricata.yaml"

# local.rules
cp "$SCRIPT_DIR/suricata/local.rules" /etc/suricata/rules/local.rules
info "Deployed local.rules"

# Deploy disable.conf — suppresses ICS/SCADA rules (modbus, DNP3, ENIP) that
# require app-layer parsers we intentionally leave disabled in suricata.yaml
cp "$SCRIPT_DIR/suricata/suricata-update-disable.conf" /etc/suricata/disable.conf

# Fetch ET Open rules (non-fatal; local.rules works standalone)
info "Running suricata-update (ET Open rules)"
suricata-update --no-reload --suricata-conf "$YAML_DST" \
    --disable-conf /etc/suricata/disable.conf 2>&1 | tail -5 \
    || warn "suricata-update failed — ET Open rules not loaded; local.rules still active"

# Validate config before touching services
info "Validating config (suricata -T)"
if "$SURICATA_BIN" -T -c "$YAML_DST" 2>/dev/null; then
    info "Config OK"
else
    warn "suricata -T failed — check /var/log/suricata/suricata.log for details"
    grep -E "(Error|Warning|error)" /var/log/suricata/suricata.log 2>/dev/null | tail -5 || true
fi

# ── 5. Systemd — NFQ mode drop-in ─────────────────────────────────────────────
section "Systemd override (NFQ mode)"

# If the build installed a unit file, it may reference different paths or use
# af-packet by default. Our drop-in clears ExecStart and sets -q for NFQ.
UNIT_FILE="/lib/systemd/system/suricata.service"
if [[ ! -f "$UNIT_FILE" ]]; then
    info "Writing systemd unit (not provided by build)"
    cat > "$UNIT_FILE" <<EOF
[Unit]
Description=Suricata Intrusion Detection Service
After=network.target

[Service]
Type=simple
User=root
ExecStart=$SURICATA_BIN -c /etc/suricata/suricata.yaml -q ${NFQ_QUEUE} --pidfile /var/run/suricata/suricata.pid -vv
ExecReload=/bin/kill -USR2 \$MAINPID
Restart=on-failure
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
else
    # Unit exists (from build or previous install) — patch via drop-in
    DROPIN_DIR="/etc/systemd/system/suricata.service.d"
    mkdir -p "$DROPIN_DIR"
    cat > "$DROPIN_DIR/nfq.conf" <<EOF
# Generated by suricata-ovpn-poc/install.sh — switches from af-packet to NFQ
[Service]
ExecStart=
ExecStart=$SURICATA_BIN -c /etc/suricata/suricata.yaml -q ${NFQ_QUEUE} --pidfile /var/run/suricata/suricata.pid -vv
EOF
    info "Drop-in written: ${DROPIN_DIR}/nfq.conf"
fi

systemctl daemon-reload
systemctl enable suricata

# ── 6. iptables NFQUEUE rules ──────────────────────────────────────────────────
section "iptables NFQUEUE rules (FORWARD on ${OVPN_TUN_IF})"

# Queue both directions on the VPN TUN interface so Suricata sees complete flows.
# --queue-bypass: pass traffic if Suricata is not running (fail-open).
add_ipt_rule() {
    if ! /usr/sbin/iptables -C "$@" &>/dev/null; then
        /usr/sbin/iptables -A "$@"
        info "Added: iptables -A $*"
    else
        info "Exists (skip): iptables -A $*"
    fi
}

add_ipt_rule FORWARD -i "${OVPN_TUN_IF}+" -j NFQUEUE --queue-num "$NFQ_QUEUE" --queue-bypass
add_ipt_rule FORWARD -o "${OVPN_TUN_IF}+" -j NFQUEUE --queue-num "$NFQ_QUEUE" --queue-bypass

# Persist across reboots
netfilter-persistent save
info "iptables rules persisted"

# Deploy our rules reference file
cp "$SCRIPT_DIR/nfq/nfqueue.rules" /etc/iptables/nfqueue.rules

# ── 7. Start services ──────────────────────────────────────────────────────────
section "Start services"

# OpenVPN AS
if systemctl list-unit-files openvpnas.service &>/dev/null; then
    systemctl enable --now openvpnas
    systemctl is-active --quiet openvpnas && info "openvpnas running" \
        || warn "openvpnas did not start — check: journalctl -u openvpnas -n 30"
else
    warn "openvpnas.service not found — is openvpn-as installed correctly?"
fi

# OpenVPN AS — configure full-tunnel mode and generate client profile
# sacli needs the service to be running; give it a moment after first start
SACLI="/usr/local/openvpn_as/scripts/sacli"
if [[ -x "$SACLI" ]]; then
    sleep 3
    info "Configuring full-tunnel mode"
    "$SACLI" --key "vpn.client.routing.reroute_gw"  --value "true" ConfigPut
    "$SACLI" --key "vpn.client.routing.reroute_dns" --value "true" ConfigPut
    "$SACLI" start 2>&1 | grep -E "(ERROR|WILL_RESTART)" || true

    info "Enabling autologin for 'openvpn' user and generating client profile"
    "$SACLI" --user openvpn --new_pass "VpnTest123!" SetLocalPassword 2>/dev/null || true
    "$SACLI" --user openvpn --key "prop_autologin" --value "true" UserPropPut
    "$SACLI" --user openvpn GetAutologin > /tmp/client.ovpn
    info "Client profile written to /tmp/client.ovpn"
else
    warn "sacli not found — configure full-tunnel and download client profile manually"
fi

# Suricata
systemctl restart suricata
sleep 2
if systemctl is-active --quiet suricata; then
    info "suricata running in NFQ mode (queue ${NFQ_QUEUE})"
else
    warn "suricata failed to start — check: journalctl -u suricata -n 40"
fi

# ── Done ───────────────────────────────────────────────────────────────────────
section "Done"
echo
info "Watch alerts:  tail -f /var/log/suricata/eve.json | jq 'select(.event_type==\"alert\")'"
info "Watch drops:   tail -f /var/log/suricata/eve.json | jq 'select(.event_type==\"drop\")'"
info "Fast log:      tail -f /var/log/suricata/fast.log"
info "Service:       systemctl status suricata"
info "Admin UI:      https://$(hostname -I | awk '{print $1}'):943/admin"
echo
warn "Client profile: scp root@<server>:/tmp/client.ovpn . && sudo openvpn --config client.ovpn"
warn "On client:     sudo apt install qbittorrent-nox && qbittorrent-nox --webui-port=8082"
warn "Watch drops:   ssh <server> 'tail -f /var/log/suricata/eve.json | jq select(.event_type==\"drop\")'"
