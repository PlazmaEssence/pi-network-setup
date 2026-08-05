# netsel

Lightweight headless network setup for a Raspberry Pi Zero W: boots up as a
USB ethernet gadget, joins a saved Wi-Fi network (tried in priority order),
and falls back to broadcasting its own access point if none are reachable —
with a tiny web UI on port 80 to manage saved networks. Built to be light
enough for a single-core, 512MB Pi Zero W: no NetworkManager, no Node,
no Flask/FastAPI — just `wpa_supplicant`/`hostapd`/`dnsmasq` driven by a
small bash state machine, and a config page written against Python's stdlib
`http.server`. Idle footprint is roughly 15-20MB total.

Inspired by [momir-basic](https://github.com/PlazmaEssence/momir-basic)'s
network panel, reimplemented from scratch for constrained hardware.

**The Wi-Fi AP fallback password is never stored in this repo.** `install.sh`
prompts for it interactively on the Pi and writes it only to
`/etc/netsel/ap-config.env` (root-only, `chmod 600`), outside the cloned
repo path.

## How it works

- `netsel-net.service` runs `netsel-netd.sh`, a state machine that:
  1. Tries to associate with a saved network via `wpa_supplicant`
     (multiple networks with `priority=` are native wpa_supplicant
     features — no custom retry logic needed).
  2. If nothing connects within ~30s, brings up `hostapd` + a scoped
     `dnsmasq` to broadcast the fallback AP.
  3. While in fallback mode, briefly retries Wi-Fi every few minutes and
     switches back automatically if a saved network becomes reachable.
- `netsel-web.service` runs `netsel-web.py`, a stdlib-only HTTP server on
  port 80 that's always up (regardless of Wi-Fi state) so you can always
  reach the config page over the USB link, and reads/writes the saved
  network list.
- The USB ethernet gadget (`dwc2`/`g_ether`) is independent of all of the
  above — it's your always-available fallback path into the Pi even if
  Wi-Fi and the AP are both misbehaving.

See [`../plans`](#) or ask for the design writeup if you want the full
rationale (NetworkManager vs. wpa_supplicant tradeoffs, etc.) — this
README just covers usage.

## Repository layout

```
install.sh                          # run on the Pi: sets everything up
bootstrap/apply-boot-config.sh      # run on your Mac: preps a fresh SD card
etc/netsel/hostapd.conf.template    # AP config template (no password baked in)
etc/netsel/dnsmasq-ap.conf          # AP-mode DHCP scope
etc/systemd/system/*.service        # systemd units installed by install.sh
usr/local/sbin/netsel-netd.sh       # the STA/AP state machine
usr/local/sbin/netsel-web.py        # the port-80 config UI
```

## Quick start (new Pi Zero W, fully headless)

### 1. Flash the SD card

Use [Raspberry Pi Imager](https://www.raspberrypi.com/software/), choose
**Raspberry Pi OS Lite (32-bit)**. In the settings gear icon, set a
hostname, username, and SSH public key. You can skip Wi-Fi entirely.

### 2. Prep the boot partition for USB access (still on your Mac)

Before ejecting the card, run the bootstrap helper against the mounted
boot volume (usually `/Volumes/bootfs`):

```bash
./bootstrap/apply-boot-config.sh /Volumes/bootfs
```

This enables SSH and USB ethernet gadget mode so you can reach the Pi over
USB with zero Wi-Fi setup. (Manual alternative: add `dtoverlay=dwc2` to
`config.txt`, insert ` modules-load=dwc2,g_ether` after `rootwait` in
`cmdline.txt`, and `touch ssh` in the boot partition.)

### 3. Boot it and connect

Insert the SD card, plug the Pi into your Mac via a **data-capable**
micro-USB cable into the port labeled **USB** (not `PWR IN`). Wait ~60-90s:

```bash
ssh <user>@<hostname>.local
```

### 4. Clone and install

```bash
git clone <this-repo-url>
cd netsel
sudo ./install.sh
```

You'll be prompted for:
- The fallback AP's SSID (default `tini`)
- The fallback AP's password (min 8 chars — **not saved anywhere in git**)
- Your Wi-Fi regulatory country code (e.g. `US`, `GB`, `DE`)

Then:

```bash
sudo reboot
```

### 5. Add a real Wi-Fi network

On first boot there are no saved networks yet, so the Pi will broadcast
your fallback AP. Connect to it from your phone or laptop and visit
`http://10.66.0.1/` (or `http://tini/`) to add one. Once added, the Pi
switches over and the fallback AP stops broadcasting.

You can always reach the same config page over the USB link too
(`http://<hostname>.local/` once connected via USB), regardless of
Wi-Fi/AP state.

## Adding another Pi later

Repeat steps 1-4 above (or just re-run `install.sh` after `git pull` on a
Pi you're re-provisioning — it's idempotent and will ask before
overwriting an existing AP password).

## Managing saved networks

- Multiple networks can be saved with a priority (higher = preferred);
  wpa_supplicant handles picking the best reachable one and reconnecting
  automatically.
- Re-adding an SSID that's already saved updates its password/priority in
  place.
- Removing a network deletes it immediately and reconfigures
  `wpa_supplicant` live.
- Live network scanning in the UI only works while the Pi is *not*
  currently broadcasting the fallback AP (a Zero W has one radio and can't
  scan and host an AP at the same time) — enter the SSID manually in that
  case.

## Known limitations

- No authentication on the port-80 config page. Anyone on the fallback AP
  or on a joined network can view/change saved networks while reachable.
  Fine for personal/trusted-network use; add HTTP Basic Auth if this Pi
  will ever sit somewhere semi-public.
- AP-mode DHCP range is `10.66.0.10-10.66.0.50` on `10.66.0.1/24` — edit
  `etc/netsel/dnsmasq-ap.conf` before running `install.sh` if that
  conflicts with something on your network.

## Troubleshooting

- **Can't SSH after flashing**: confirm you used the **USB** port (not
  `PWR IN`) and a cable that actually carries data.
- **Stuck without any access**: the USB gadget link is independent of
  Wi-Fi/AP state and should always work — SSH in over USB and check
  `systemctl status netsel-net netsel-web` and `journalctl -u netsel-net -f`.
- **AP never appears / never switches back**: check
  `journalctl -u netsel-net -f` for state transitions; verify
  `/etc/netsel/networks.json` has valid entries and
  `wpa_cli -i wlan0 status` reports what you expect.
- **`cmdline.txt` changes ignored**: it must stay a single line — no line
  breaks.
