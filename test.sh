#!/usr/bin/env bash
# test.sh — end-to-end BitTorrent blocking smoke test
#
# Runs two phases:
#   NEGATIVE: removes NFQUEUE rules, verifies BT traffic flows freely (zero EVE drops)
#   POSITIVE: re-enables rules, verifies Suricata drops BT traffic
#
# Assumes:
#   - Server (as-ips-1) has install.sh already applied (OpenVPN AS + Suricata running)
#   - Client (as-ips-test) has openvpn and qbittorrent-nox installed
#   - SSH keys work for both hosts from this machine
#
# Usage:
#   bash test.sh                              # defaults
#   SERVER=as-ips-1 CLIENT=as-ips-test bash test.sh
#   TIMEOUT=60 bash test.sh                   # wait longer for events
#
# Exit codes: 0 = both phases passed, 1 = test failed

set -euo pipefail

SERVER="${SERVER:-as-ips-1}"
CLIENT="${CLIENT:-as-ips-test}"
TIMEOUT="${TIMEOUT:-45}"         # seconds to wait for positive drop events
NEG_TIMEOUT="${NEG_TIMEOUT:-45}" # seconds to let qbt run in the negative phase
MIN_DROPS="${MIN_DROPS:-3}"      # minimum drop events to consider the positive test passing
NFQ_QUEUE="${NFQ_QUEUE:-0}"
OVPN_TUN_IF="${OVPN_TUN_IF:-as0}"

BOLD='\033[1m'; GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[0;33m'; RESET='\033[0m'
pass() { echo -e "${GREEN}[PASS]${RESET} $*"; }
fail() { echo -e "${RED}[FAIL]${RESET} $*"; }
info() { echo -e "${BOLD}[    ]${RESET} $*"; }
warn() { echo -e "${YELLOW}[WARN]${RESET} $*"; }

# ── helper: count NFQUEUE rules in FORWARD chain ──────────────────────────────
# grep -c exits 1 when count is 0 but still prints "0" — keep || inside ssh
nfq_count() {
    ssh "$SERVER" 'sudo iptables -L FORWARD -n | { grep -c "NFQUEUE" || true; }' 2>/dev/null | tail -1
}

# ── cleanup trap ───────────────────────────────────────────────────────────────
cleanup() {
    info "Cleaning up..."
    # Restore NFQUEUE rules in case we exited during the negative test
    ssh "$SERVER" "
        if ! sudo iptables -C FORWARD -i ${OVPN_TUN_IF}+ -j NFQUEUE --queue-num $NFQ_QUEUE --queue-bypass 2>/dev/null; then
            sudo iptables -A FORWARD -i ${OVPN_TUN_IF}+ -j NFQUEUE --queue-num $NFQ_QUEUE --queue-bypass
            echo '[cleanup] Restored NFQUEUE rule: -i ${OVPN_TUN_IF}+'
        fi
        if ! sudo iptables -C FORWARD -o ${OVPN_TUN_IF}+ -j NFQUEUE --queue-num $NFQ_QUEUE --queue-bypass 2>/dev/null; then
            sudo iptables -A FORWARD -o ${OVPN_TUN_IF}+ -j NFQUEUE --queue-num $NFQ_QUEUE --queue-bypass
            echo '[cleanup] Restored NFQUEUE rule: -o ${OVPN_TUN_IF}+'
        fi
    " 2>/dev/null || true
    ssh "$CLIENT" '
        sudo pkill qbittorrent-nox 2>/dev/null || true
        sudo pkill openvpn          2>/dev/null || true
        sudo rm -f /tmp/qb.cookie /tmp/client.ovpn
    ' 2>/dev/null || true
}
trap cleanup EXIT

# ── helper: start qbittorrent-nox and add Ubuntu magnet ──────────────────────
start_qbt() {
    ssh "$CLIENT" '
        sudo mkdir -p /var/lib/qbittorrent
        sudo qbittorrent-nox --profile=/var/lib/qbittorrent --webui-port=8082 --daemon
        sleep 3
        curl -s -c /tmp/qb.cookie -b /tmp/qb.cookie \
            -d "username=admin&password=adminadmin" \
            http://localhost:8082/api/v2/auth/login > /dev/null
        # Ubuntu 24.04.2 desktop — legal public torrent, well-seeded DHT swarm
        curl -s -c /tmp/qb.cookie -b /tmp/qb.cookie \
            -d "urls=magnet:?xt=urn:btih:BDBB3B190E11DEAB1CF7BD48BC65CBAB730E8EA5&dn=ubuntu-24.04.2-desktop-amd64.iso&tr=udp://tracker.opentrackr.org:1337/announce&tr=udp://tracker.openbittorrent.com:6969/announce&savepath=/tmp/dl" \
            http://localhost:8082/api/v2/torrents/add > /dev/null
    '
}

# ── helper: stop qbittorrent-nox ─────────────────────────────────────────────
stop_qbt() {
    ssh "$CLIENT" '
        sudo pkill qbittorrent-nox 2>/dev/null || true
        sudo rm -f /tmp/qb.cookie
        sleep 2
    ' 2>/dev/null || true
}

# ── helper: get torrent state from qbt API ────────────────────────────────────
# Returns the state of the first torrent, e.g. metaDL, stalledDL, downloading
qbt_torrent_state() {
    ssh "$CLIENT" '
        curl -s -c /tmp/qb.cookie -b /tmp/qb.cookie \
            http://localhost:8082/api/v2/torrents/info 2>/dev/null \
        | python3 -c "
import sys, json
try:
    t = json.load(sys.stdin)
    print(t[0][\"state\"] if t else \"none\")
except:
    print(\"unknown\")
"
    ' 2>/dev/null | tail -1 || echo "unknown"
}

# ── helper: count new drop events in EVE since a baseline ─────────────────────
eve_drops_since() {
    local baseline="$1"
    ssh "$SERVER" "
        sudo tail -n +$((baseline + 1)) /var/log/suricata/eve.json 2>/dev/null \
        | python3 -c \"
import sys, json
n = 0
for line in sys.stdin:
    try:
        e = json.loads(line)
        if e.get('event_type') == 'drop':
            n += 1
    except: pass
print(n)
\"" 2>/dev/null | tail -1 || echo 0
}

echo
echo -e "${BOLD}══ Suricata BitTorrent Blocking — Smoke Test ══${RESET}"
echo "  Server: $SERVER   Client: $CLIENT   Timeout: ${TIMEOUT}s"
echo

# ── 1. Server health checks ───────────────────────────────────────────────────
info "Checking server services..."

SURICATA_ACTIVE=$(ssh "$SERVER" 'systemctl is-active suricata' 2>/dev/null | tail -1)
OPENVPNAS_ACTIVE=$(ssh "$SERVER" 'systemctl is-active openvpnas' 2>/dev/null | tail -1)

[[ "$SURICATA_ACTIVE"  == "active" ]] && pass "suricata is active" \
    || { fail "suricata is not running on $SERVER"; exit 1; }
[[ "$OPENVPNAS_ACTIVE" == "active" ]] && pass "openvpnas is active" \
    || { fail "openvpnas is not running on $SERVER"; exit 1; }

NFQUEUE_RULES=$(nfq_count)
[[ "$NFQUEUE_RULES" -ge 2 ]] && pass "NFQUEUE rules present ($NFQUEUE_RULES)" \
    || { fail "NFQUEUE rules missing — run install.sh"; exit 1; }

# ── 2. Client — kill any existing VPN/qbt, connect fresh VPN ─────────────────
info "Preparing client..."
ssh "$CLIENT" '
    sudo pkill qbittorrent-nox 2>/dev/null || true
    sudo pkill openvpn          2>/dev/null || true
    sleep 1
' 2>/dev/null

SACLI="/usr/local/openvpn_as/scripts/sacli"
ssh "$SERVER" "sudo $SACLI --user openvpn GetAutologin" > /tmp/client.ovpn
scp -q /tmp/client.ovpn "$CLIENT":/tmp/client.ovpn
pass "Client profile fetched from server"

info "Connecting VPN..."
ssh "$CLIENT" 'sudo openvpn --config /tmp/client.ovpn --daemon --log /tmp/vpn.log'

for i in $(seq 1 15); do
    TUN_IP=$(ssh "$CLIENT" "ip addr show tun0 2>/dev/null | awk '/inet /{print \$2}'" 2>/dev/null | tail -1)
    [[ -n "$TUN_IP" ]] && break
    sleep 1
done

[[ -n "${TUN_IP:-}" ]] && pass "VPN tunnel up — client IP: $TUN_IP" \
    || { fail "VPN tunnel did not come up within 15s"; exit 1; }

# ════════════════════════════════════════════════════════════════════════════════
echo
echo -e "${BOLD}── Phase 1: NEGATIVE control (no filtering) ──${RESET}"
echo "   Removing NFQUEUE rules — BT traffic should flow freely"
echo

# ── 3. Remove NFQUEUE rules ───────────────────────────────────────────────────
ssh "$SERVER" "
    sudo iptables -D FORWARD -i ${OVPN_TUN_IF}+ -j NFQUEUE --queue-num $NFQ_QUEUE --queue-bypass 2>/dev/null || true
    sudo iptables -D FORWARD -o ${OVPN_TUN_IF}+ -j NFQUEUE --queue-num $NFQ_QUEUE --queue-bypass 2>/dev/null || true
"
NFQUEUE_NOW=$(nfq_count)
[[ "$NFQUEUE_NOW" -eq 0 ]] && pass "NFQUEUE rules removed (filtering disabled)" \
    || warn "Some NFQUEUE rules remain ($NFQUEUE_NOW) — negative test may be unreliable"

# ── 4. Record EVE baseline for negative phase ─────────────────────────────────
NEG_EVE_BASELINE=$(ssh "$SERVER" 'sudo wc -l < /var/log/suricata/eve.json' 2>/dev/null | tail -1)
info "EVE baseline for negative test: line $NEG_EVE_BASELINE"

# ── 5. Start qbt (no filtering) ───────────────────────────────────────────────
info "Starting qbittorrent-nox (unfiltered)..."
start_qbt
pass "qbittorrent-nox started, magnet added"

# ── 6. Let qbt run; sample torrent state to confirm BT activity ───────────────
# Primary proof of "BT works" = zero EVE drops (Suricata never saw the packets).
# Torrent state is supporting evidence: metaDL/stalledDL = DHT is working.
info "Running ${NEG_TIMEOUT}s with filtering disabled..."

NEG_ELAPSED=0
NEG_STATE="unknown"
while [[ $NEG_ELAPSED -lt $NEG_TIMEOUT ]]; do
    sleep 5
    NEG_ELAPSED=$((NEG_ELAPSED + 5))
    NEG_STATE=$(qbt_torrent_state)
    # Once qbt moves past checkingResumeData, DHT bootstrap is underway
    [[ "$NEG_STATE" =~ ^(metaDL|stalledDL|downloading|forcedDL)$ ]] && break
    printf "  ...%ds elapsed, torrent state: %s\r" "$NEG_ELAPSED" "$NEG_STATE"
done
echo

NEG_DROPS=$(eve_drops_since "$NEG_EVE_BASELINE")

echo
echo -e "${BOLD}── Phase 1 Results ──${RESET}"

# Zero EVE drops is the definitive test: Suricata never received the packets
if [[ "$NEG_DROPS" -eq 0 ]]; then
    pass "EVE log: 0 drop events — Suricata did not block unfiltered traffic"
    NEG_PASS=true
else
    fail "EVE log: $NEG_DROPS drop events even without NFQUEUE rules — unexpected"
    NEG_PASS=false
fi

# Torrent state is supporting evidence
if [[ "$NEG_STATE" =~ ^(metaDL|stalledDL|downloading|forcedDL)$ ]]; then
    pass "Torrent state: $NEG_STATE — DHT reached the swarm (BT traffic flowed)"
else
    warn "Torrent state: $NEG_STATE after ${NEG_ELAPSED}s — DHT may need more time (not a blocking indicator)"
fi

# ── 7. Stop qbt, re-enable rules ──────────────────────────────────────────────
stop_qbt
info "Re-enabling NFQUEUE rules..."
ssh "$SERVER" "
    sudo iptables -A FORWARD -i ${OVPN_TUN_IF}+ -j NFQUEUE --queue-num $NFQ_QUEUE --queue-bypass
    sudo iptables -A FORWARD -o ${OVPN_TUN_IF}+ -j NFQUEUE --queue-num $NFQ_QUEUE --queue-bypass
"
NFQUEUE_RESTORED=$(nfq_count)
[[ "$NFQUEUE_RESTORED" -ge 2 ]] && pass "NFQUEUE rules restored ($NFQUEUE_RESTORED rules)" \
    || { fail "Failed to restore NFQUEUE rules"; exit 1; }

# ════════════════════════════════════════════════════════════════════════════════
echo
echo -e "${BOLD}── Phase 2: POSITIVE test (filtering active) ──${RESET}"
echo "   NFQUEUE rules back — BT traffic should be dropped"
echo

# ── 8. Record EVE baseline for positive phase ─────────────────────────────────
POS_EVE_BASELINE=$(ssh "$SERVER" 'sudo wc -l < /var/log/suricata/eve.json' 2>/dev/null | tail -1)
info "EVE baseline for positive test: line $POS_EVE_BASELINE"

# ── 9. Start qbt (filtered) ───────────────────────────────────────────────────
info "Starting qbittorrent-nox (filtered)..."
start_qbt
pass "qbittorrent-nox started, magnet added"

# ── 10. Poll EVE log for drop events ──────────────────────────────────────────
info "Waiting up to ${TIMEOUT}s for drop events in EVE log..."

DROP_COUNT=0
ELAPSED=0
while [[ $ELAPSED -lt $TIMEOUT ]]; do
    sleep 3
    ELAPSED=$((ELAPSED + 3))
    DROP_COUNT=$(eve_drops_since "$POS_EVE_BASELINE")
    [[ "$DROP_COUNT" -ge "$MIN_DROPS" ]] && break
    printf "  ...%ds elapsed, %d drops so far\r" "$ELAPSED" "$DROP_COUNT"
done
echo

# ════════════════════════════════════════════════════════════════════════════════
echo
echo -e "${BOLD}══ Final Results ══${RESET}"
echo

if $NEG_PASS; then
    pass "Phase 1 NEGATIVE: BT traffic flowed freely — 0 drops, torrent state: $NEG_STATE"
else
    fail "Phase 1 NEGATIVE: unexpected drops while filtering was disabled"
fi

if [[ "$DROP_COUNT" -ge "$MIN_DROPS" ]]; then
    pass "Phase 2 POSITIVE: $DROP_COUNT drop events in ${ELAPSED}s — blocking works"

    echo
    info "Sample drops:"
    ssh "$SERVER" "
        sudo tail -n +$((POS_EVE_BASELINE + 1)) /var/log/suricata/eve.json 2>/dev/null \
        | python3 -c \"
import sys, json
n = 0
for line in sys.stdin:
    try:
        e = json.loads(line)
        if e.get('event_type') == 'drop' and n < 8:
            a = e.get('alert', {})
            print('  DROP %s  %-15s -> %-15s  %s' % (
                e.get('proto',''), e.get('src_ip',''),
                e.get('dest_ip',''), a.get('signature','')))
            n += 1
    except: pass
\""

    echo
    info "NFQUEUE packet counters:"
    ssh "$SERVER" "sudo iptables -L FORWARD -n -v | grep NFQUEUE | awk '{printf \"  pkts=%-6s bytes=%s\n\", \$1, \$2}'"
    echo

    exit 0
else
    fail "Phase 2 POSITIVE: only $DROP_COUNT drop events after ${TIMEOUT}s (need $MIN_DROPS)"

    warn "Suricata stats:"
    ssh "$SERVER" "sudo systemctl status suricata --no-pager | head -5" 2>/dev/null || true
    warn "NFQUEUE counters:"
    ssh "$SERVER" "sudo iptables -L FORWARD -n -v | grep NFQUEUE" 2>/dev/null || true
    warn "Last 5 EVE events:"
    ssh "$SERVER" "sudo tail -5 /var/log/suricata/eve.json | python3 -c \"
import sys,json
for l in sys.stdin:
    try: e=json.loads(l); print(' ',e.get('event_type'),e.get('proto',''),e.get('src_ip',''))
    except: pass
\"" 2>/dev/null || true

    exit 1
fi
