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

### Wi-Fi input uplink (Scenario 5)

When you have two wireless adapters and want one as the internet **input** and
the other as the **AP**, set the input network credentials so `hotspot` can
connect the input adapter via NetworkManager:

```ini
HOTSPOT_STA_SSID="MyHomeWiFi"
HOTSPOT_STA_PASSWORD="wifipass"
```

Then run:

```bash
sudo hotspot start --uplink wlan0 --iface wlan1   # wlan0=input, wlan1=AP
```

## Scenarios

1. **Concurrent STA+AP** — one adapter shares its own radio as a virtual AP
   (most Intel, many MediaTek). `hotspot` creates `wlan0-ap0`.
2. **Ethernet uplink → Wi-Fi AP** — simplest and most reliable. The Wi-Fi
   adapter is used purely as the hotspot; internet comes in over Ethernet.
3. **USB Wi-Fi uplink → internal Wi-Fi AP**.
4. **Internal Wi-Fi uplink → USB Wi-Fi AP**.
5. **Two Wi-Fi adapters (input + AP)** — one wireless interface connects to an
   existing Wi-Fi network as the internet **input** (STA), while the other
   wireless interface is the **access point**. Use `--uplink <input> --iface <ap>`.
   `hotspot` connects the input adapter via NetworkManager automatically; set
   `HOTSPOT_STA_SSID` / `HOTSPOT_STA_PASSWORD` (or connect it yourself first).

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

## Adapter selection & reliability

`hotspot` works with any adapter that supports AP mode, but reliability varies:

- **Auto-preference:** when more than one wireless adapter is available, the
  access point is automatically placed on the most reliable adapter
  (Atheros / MediaTek / Intel score higher; fragile USB drivers such as
  Realtek `rtw88` score lower). In the two-adapter case, roles are swapped if
  needed so the better adapter becomes the AP.
- **Explicit choice:** `--iface IFACE` is always honored. If you point it at a
  fragile adapter, `hotspot` warns but proceeds; if that adapter cannot be
  brought up, `start` fails with a clear, adapter-specific message instead of
  hanging.
- **No hangs:** every external `ip` / `nmcli` / `iw` call is wrapped in
  `timeout` (default 15s, `HOTSPOT_CMD_TIMEOUT`). A wedged driver or
  unresponsive NetworkManager can never freeze `start`.
- **Clean revert:** if startup fails partway, `hotspot` automatically tears
  down what it created (hostapd/dnsmasq/firewall/interface state), so adapters
  are never left in a broken or unmanaged state.

## Single adapter

A single wireless adapter can still create a hotspot, with these rules:

- **Single Wi‑Fi + Ethernet uplink** — Scenario 2, fully supported and most
  reliable. The lone Wi‑Fi adapter is the AP; internet comes via Ethernet.
- **Single Wi‑Fi, no Ethernet** — the adapter shares its own radio as a virtual
  AP (Scenario 1, concurrent STA+AP). This works when the adapter/driver
  supports concurrent mode **and** the uplink is on a usable channel. If the
  uplink is a self‑managed radio associated on a 5 GHz NO‑IR channel, concurrent
  mode is blocked and `start` fails with a clear message telling you to either
  connect the Wi‑Fi to a 2.4 GHz network (channels 1/6/11) or add a second
  adapter.
- **Only one adapter total (and it is the Wi‑Fi)** with no internet yet — connect
  it to a network first (or use concurrent STA+AP by connecting it), then run
  `hotspot start`.
- **Ethernet‑only host, no Wi‑Fi** — a hotspot cannot be created; add a Wi‑Fi
  adapter.

When you explicitly pass `--iface X` and `X` is also the only/default uplink,
`hotspot` verifies concurrent STA+AP is possible up front and fails fast with
guidance instead of a confusing hostapd error.

## License

MIT — see [LICENSE](LICENSE).
