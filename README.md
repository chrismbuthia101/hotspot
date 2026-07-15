# Hotspot — Bash Wi-Fi Hotspot Utility

Turn a Linux machine with a Wi-Fi adapter into a secure access point. `hotspot`
auto-detects the internet uplink and the best AP-capable interface, verifies
driver capabilities at runtime, coexists with NetworkManager, and isolates
clients with nftables/iptables NAT.

## Requirements

- `iw`, `ip` (iproute2), `hostapd`, `dnsmasq`, `sysctl`
- A firewall backend: `nftables` or `iptables`
- Root privileges
- A Wi-Fi adapter that supports AP mode (two adapters, or one concurrent
  STA+AP adapter, if your internet uplink is also Wi-Fi)
- `network-manager` (`nmcli`) recommended; `wireless-tools`, `rfkill`,
  `python3` optional

`install.sh` installs everything for you on apt/dnf/pacman/zypper systems.

## Install

```bash
sudo ./install.sh
```

Installs to `/usr/local/lib/hotspot` (lib, configs, templates) and
`/usr/local/bin/hotspot`.

## Quick start

```bash
sudo hotspot start      # auto-detect topology and bring up the AP
sudo hotspot status     # running state, clients, uplink
sudo hotspot clients    # list connected clients
sudo hotspot stop       # graceful shutdown + restore network state
```

Overrides:

```bash
sudo hotspot start --uplink eth0 --iface wlan1
sudo hotspot start --no-monitor          # run without the background monitor
sudo hotspot --config /path/custom.conf start
```

## Commands

| Command | Purpose |
|---------|---------|
| `start` | Detect topology, configure, start the AP |
| `stop` | Graceful shutdown + restore network state |
| `restart` | `stop` then `start` |
| `status` | Running state, clients, uplink, logs summary |
| `diagnose` | Full capability/hardware report |
| `clients` | List connected DHCP/Wi-Fi clients |
| `logs` | Tail application logs |
| `help` | Usage |

**Global options:** `--config PATH`, `--debug`, `--trace`, `--dry-run`,
`--no-monitor`, `--iface IFACE`, `--uplink IFACE`.

## Configuration

Edit `/usr/local/lib/hotspot/configs/defaults.conf` to set SSID, password,
country, DHCP range, DNS, etc. Your edits are **preserved across reinstalls**
(`install.sh` only writes defaults when no config exists, and keeps a
`defaults.conf.example` reference).

For config that also survives `uninstall.sh`, keep a copy outside the install
tree and pass it explicitly:

```bash
cp /usr/local/lib/hotspot/configs/defaults.conf ~/hotspot.conf
# edit ~/hotspot.conf, then:
hotspot --config ~/hotspot.conf start
```

## Scenarios

1. **Concurrent STA+AP** — one adapter shares its own radio as a virtual AP
   (most Intel, many MediaTek). `hotspot` creates `wlan0-ap0`.
2. **Ethernet uplink → Wi-Fi AP** — simplest and most reliable.
3. **USB Wi-Fi uplink → internal Wi-Fi AP**.
4. **Internal Wi-Fi uplink → USB Wi-Fi AP**.

If no concurrent combo and no second adapter exist, `start` fails with exit
code `4` and explains the alternatives.

## Troubleshooting

- **Realtek USB adapters** often advertise AP mode but reject it at runtime;
  `diagnose` flags these and suggests Atheros/MediaTek alternatives.
- **NetworkManager conflict** — if NM reclaims the AP interface, the monitor
  re-applies `unmanaged` automatically.
- **DFS channels** (52–144) may require a CAC wait; `hotspot` prefers non-DFS
  5 GHz and falls back to 2.4 GHz.

## Regulatory domain

Wi-Fi channels depend on the regulatory domain. `start` sets it automatically
to `HOTSPOT_COUNTRY` (default `US`). To make it persist across reboots:

```bash
sudo iw reg set US
```

## Uninstall

```bash
sudo ./uninstall.sh
```

Removes only `/usr/local/bin/hotspot` and `/usr/local/lib/hotspot`. It never
touches `/etc/hostapd.conf`, NetworkManager profiles, or your firewall rules.

## License

MIT — see [LICENSE](LICENSE).
