# Suricata + OpenVPN AS — BitTorrent Blocking PoC

Blocks BitTorrent traffic flowing through an OpenVPN Access Server tunnel using
Suricata running in NFQ (inline IPS) mode on Ubuntu 24.04.

## Architecture

```
VPN client (qBittorrent)
        │  encrypted OpenVPN tunnel
        ▼
  OpenVPN AS (as0 TUN iface)
        │  decapsulated IP packets
        ▼
  iptables FORWARD → NFQUEUE 0
        │
        ▼
  Suricata (NFQ mode, -q 0)
   app-layer-protocol:bittorrent → DROP
        │  verdict back to kernel
        ▼
  internet (or blocked)
```

Traffic path:
- Encrypted VPN packets arrive on the physical NIC and are decapsulated by OpenVPN AS.
- Plain IP packets hit the `FORWARD` chain on their way to the internet.
- Two NFQUEUE rules (on `-i as0` and `-o as0`) send both directions through Suricata.
- Suricata runs its app-layer BitTorrent parser; matching flows receive a DROP verdict.
- Non-VPN host traffic is unaffected.

## Requirements

- Debian 12 (bookworm) VM — originally scoped for Ubuntu 24.04 but Suricata 8
  is not packaged for either; source build works cleanly on Debian 12
- 2+ vCPUs, 2 GB RAM minimum (build takes ~5 min on 4 vCPUs)
- Outbound internet access for apt, rustup, and GitHub
- Root / sudo access

## Quick start

```bash
git clone <repo> suricata-ovpn-poc
cd suricata-ovpn-poc
sudo bash install.sh
```

The script is idempotent — safe to re-run after changes.

### Override defaults

```bash
# Different TUN interface or NFQ queue number
sudo OVPN_TUN_IF=tun0 NFQ_QUEUE=1 bash install.sh
```

## File layout

```
suricata-ovpn-poc/
├── install.sh              # idempotent installer
├── suricata/
│   ├── local.rules         # drop rules: BT app-layer, DHT, tracker HTTP
│   └── suricata.yaml       # minimal NFQ config (replaces /etc/suricata/suricata.yaml)
├── nfq/
│   └── nfqueue.rules       # iptables commands (reference + manual restore script)
└── README.md
```

## Verifying the block

### On the server

```bash
# Watch alerts in real-time
tail -f /var/log/suricata/eve.json | jq 'select(.event_type=="alert" or .event_type=="drop")'

# Confirm NFQ queue is active
cat /proc/net/netfilter/nfnetlink_queue

# Confirm Suricata is in inline mode
suricata --build-info | grep NFQ
```

### On the VPN client

1. Connect to OpenVPN AS in **full-tunnel** mode.
2. Open qBittorrent → Preferences → BitTorrent → **disable** protocol obfuscation.
3. Add a legal torrent (e.g. an Ubuntu ISO via a public tracker).
4. Expected: connections are established then immediately reset; download stalls.
5. On the server: `fast.log` and `eve.json` should show `drop` events with
   `app-layer-protocol:bittorrent` or the relevant SID.

### Checking drop counters

```bash
# Suricata stats
tail -1 /var/log/suricata/stats.log | grep -i drop

# Or via EVE
jq 'select(.event_type=="stats") | .stats.detect.engines[0].filters' \
    /var/log/suricata/eve.json | tail -1
```

## Scope / known limitations

| What is blocked | What is NOT blocked |
|---|---|
| BitTorrent TCP (app-layer) | Encrypted/obfuscated BT (MSE/PE) |
| uTP/UDP (app-layer) | HTTPS tracker announcements |
| DHT Kademlia messages | I2P/Tor-tunnelled BT |
| Plain HTTP tracker requests | Any VPN traffic not on `as0` |

## Operational notes

- **Fail-open**: `--queue-bypass` means if Suricata dies, traffic passes. Remove the
  flag in `nfqueue.rules` and re-apply for fail-closed.
- **ET Open rules**: `suricata-update` fetches ET Open on install. Re-run periodically:
  `sudo suricata-update && sudo systemctl reload suricata`
- **Logs**: EVE JSON in `/var/log/suricata/eve.json`, rotated by the package's logrotate config.
- **OpenVPN AS interface**: defaults to `as0`. Verify with `ip link show | grep tun` after
  AS starts. Set `OVPN_TUN_IF` if different.
