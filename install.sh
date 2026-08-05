#!/usr/bin/env bash
# Run ON THE PI, as root: sudo ./install.sh
# Idempotent - safe to re-run (e.g. after `git pull`) to pick up changes.
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo ./install.sh" >&2
  exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NETSEL_DIR=/etc/netsel
BOOT_DIR=/boot/firmware
[[ -d "$BOOT_DIR" ]] || BOOT_DIR=/boot

echo "== 1. USB ethernet gadget mode =="
if [[ -f "$BOOT_DIR/config.txt" ]]; then
  grep -q '^dtoverlay=dwc2' "$BOOT_DIR/config.txt" || echo 'dtoverlay=dwc2' >> "$BOOT_DIR/config.txt"
  if ! grep -q 'modules-load=dwc2,g_ether' "$BOOT_DIR/cmdline.txt"; then
    sed -i 's/\brootwait\b/rootwait modules-load=dwc2,g_ether/' "$BOOT_DIR/cmdline.txt"
  fi
  touch "$BOOT_DIR/ssh"
else
  echo "warning: $BOOT_DIR/config.txt not found, skipping gadget mode setup" >&2
fi

echo "== 2. Installing packages =="
apt-get update
apt-get install -y hostapd dnsmasq python3 wpasupplicant
apt-get install -y dhcpcd5 2>/dev/null || apt-get install -y dhcpcd || true

echo "== 3. Disabling NetworkManager (we drive wpa_supplicant/hostapd directly) =="
if systemctl list-unit-files 2>/dev/null | grep -q '^NetworkManager\.service'; then
  systemctl disable --now NetworkManager NetworkManager-wait-online 2>/dev/null || true
  systemctl mask NetworkManager 2>/dev/null || true
fi

echo "== 4. Preparing hostapd/dnsmasq (started on demand by netsel, not always-on) =="
systemctl unmask hostapd 2>/dev/null || true
systemctl disable --now hostapd dnsmasq 2>/dev/null || true

if [[ -f /etc/dhcpcd.conf ]] && ! grep -q '^nohook wpa_supplicant' /etc/dhcpcd.conf; then
  echo 'nohook wpa_supplicant' >> /etc/dhcpcd.conf
fi

echo "== 5. Fallback AP credentials =="
mkdir -p "$NETSEL_DIR"
RECONFIGURE=y
if [[ -f "$NETSEL_DIR/ap-config.env" ]]; then
  read -r -p "AP config already exists. Reconfigure SSID/password/country? [y/N] " ans
  RECONFIGURE=${ans:-N}
fi

if [[ "$RECONFIGURE" =~ ^[Yy] ]]; then
  read -r -p "Fallback AP SSID [tini]: " AP_SSID
  AP_SSID=${AP_SSID:-tini}
  read -r -p "Wi-Fi regulatory country code (e.g. US, GB, DE) [US]: " COUNTRY
  COUNTRY=${COUNTRY:-US}
  while true; do
    read -r -s -p "Fallback AP password (min 8 chars, never stored in git): " AP_PASS
    echo
    read -r -s -p "Confirm password: " AP_PASS2
    echo
    if [[ "$AP_PASS" != "$AP_PASS2" ]]; then
      echo "Passwords did not match, try again."
      continue
    fi
    if [[ ${#AP_PASS} -lt 8 ]]; then
      echo "Password must be at least 8 characters (WPA2 minimum), try again."
      continue
    fi
    break
  done
  cat > "$NETSEL_DIR/ap-config.env" <<EOF
AP_SSID=$AP_SSID
AP_PASS=$AP_PASS
COUNTRY=$COUNTRY
EOF
  chmod 600 "$NETSEL_DIR/ap-config.env"
  echo "Saved to $NETSEL_DIR/ap-config.env (root-only, not part of this git repo)."
else
  echo "Keeping existing AP config."
fi

echo "== 6. Rendering hostapd config from template =="
# shellcheck disable=SC1091
source "$NETSEL_DIR/ap-config.env"
sed -e "s/{{AP_SSID}}/$AP_SSID/" \
    -e "s/{{AP_PASS}}/$AP_PASS/" \
    -e "s/{{COUNTRY}}/$COUNTRY/" \
    "$REPO_DIR/etc/netsel/hostapd.conf.template" > "$NETSEL_DIR/hostapd.conf"
chmod 600 "$NETSEL_DIR/hostapd.conf"

cp "$REPO_DIR/etc/netsel/dnsmasq-ap.conf" "$NETSEL_DIR/dnsmasq-ap.conf"
[[ -f "$NETSEL_DIR/networks.json" ]] || echo '[]' > "$NETSEL_DIR/networks.json"

echo "== 7. Installing scripts =="
install -m 755 "$REPO_DIR/usr/local/sbin/netsel-netd.sh" /usr/local/sbin/netsel-netd.sh
install -m 755 "$REPO_DIR/usr/local/sbin/netsel-web.py" /usr/local/sbin/netsel-web.py

echo "== 8. Installing systemd units =="
cp "$REPO_DIR/etc/systemd/system/netsel-net.service" /etc/systemd/system/
cp "$REPO_DIR/etc/systemd/system/netsel-web.service" /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now netsel-net.service netsel-web.service

echo
echo "Done."
echo "Reboot for USB gadget mode to fully take effect: sudo reboot"
echo "After reboot: no saved networks yet -> the Pi will broadcast '$AP_SSID'."
echo "Connect to it and visit http://10.66.0.1/ or http://tini/ to add real Wi-Fi networks."
