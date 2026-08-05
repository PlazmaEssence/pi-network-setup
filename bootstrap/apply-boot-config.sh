#!/usr/bin/env bash
# Run this on your MAC against a freshly-flashed SD card's boot partition,
# before the Pi's first boot. Sets up USB ethernet gadget mode + SSH so you
# can reach the Pi over a USB cable with no Wi-Fi and no monitor at all.
#
# Usage: ./apply-boot-config.sh /Volumes/bootfs
set -euo pipefail

BOOT="${1:?Usage: $0 /Volumes/bootfs}"

if [[ ! -f "$BOOT/config.txt" ]]; then
  echo "error: $BOOT doesn't look like a Raspberry Pi boot partition (no config.txt)" >&2
  exit 1
fi

if ! grep -q '^dtoverlay=dwc2' "$BOOT/config.txt"; then
  echo 'dtoverlay=dwc2' >> "$BOOT/config.txt"
  echo "added dtoverlay=dwc2 to config.txt"
fi

if ! grep -q 'modules-load=dwc2,g_ether' "$BOOT/cmdline.txt"; then
  sed -i '' 's/\brootwait\b/rootwait modules-load=dwc2,g_ether/' "$BOOT/cmdline.txt"
  echo "added modules-load=dwc2,g_ether to cmdline.txt"
fi

touch "$BOOT/ssh"
echo "SSH enabled (ssh file created)"

echo
echo "Done. Eject the card, put it in the Pi, and connect a DATA-capable"
echo "micro-USB cable to the port labeled USB (not PWR IN)."
echo "After ~60-90s: ssh <user>@<hostname>.local"
