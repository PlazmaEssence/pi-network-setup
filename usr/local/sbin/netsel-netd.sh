#!/usr/bin/env bash
# netsel state machine: tries saved Wi-Fi networks (priority order, via
# wpa_supplicant natively), falls back to broadcasting a configured AP when
# none are reachable, and periodically retries Wi-Fi while in fallback mode.
set -uo pipefail

IFACE=wlan0
NETSEL_DIR=/etc/netsel
NETWORKS_JSON="$NETSEL_DIR/networks.json"
WPA_CONF="/etc/wpa_supplicant/wpa_supplicant-$IFACE.conf"
HOSTAPD_CONF="$NETSEL_DIR/hostapd.conf"
DNSMASQ_CONF="$NETSEL_DIR/dnsmasq-ap.conf"
AP_ADDR="10.66.0.1/24"

STA_CONNECT_TIMEOUT=30      # seconds to wait for association at boot
STA_MONITOR_INTERVAL=10     # seconds between connection health checks
STA_LOST_GRACE=45           # seconds of lost connection before falling back
AP_RETRY_INTERVAL=180       # seconds between Wi-Fi retry attempts while in AP mode
AP_RETRY_STA_WINDOW=20      # seconds given to each retry attempt

WPA_PID=/run/netsel-wpa.pid
HOSTAPD_PID=/run/netsel-hostapd.pid
DNSMASQ_PID=/run/netsel-dnsmasq.pid

log() { echo "[netsel-netd] $*"; }

wait_for_iface() {
  while ! ip link show "$IFACE" &>/dev/null; do
    log "waiting for $IFACE to appear..."
    sleep 2
  done
  rfkill unblock wifi 2>/dev/null || true
  ip link set "$IFACE" up
}

has_networks() {
  [[ -s "$NETWORKS_JSON" ]] || return 1
  python3 -c "import json,sys; sys.exit(0 if json.load(open('$NETWORKS_JSON')) else 1)"
}

regen_wpa_conf() {
  local country="US"
  [[ -f "$NETSEL_DIR/ap-config.env" ]] && source "$NETSEL_DIR/ap-config.env"
  {
    echo "ctrl_interface=/var/run/wpa_supplicant"
    echo "update_config=1"
    echo "country=${COUNTRY:-$country}"
    python3 - "$NETWORKS_JSON" <<'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    nets = json.load(f)
for n in nets:
    print("network={")
    print(f'    ssid="{n["ssid"]}"')
    print(f'    psk={n["psk_hash"]}')
    print(f'    priority={int(n.get("priority", 0))}')
    print("}")
PYEOF
  } > "$WPA_CONF"
  chmod 600 "$WPA_CONF"
}

start_wpa() {
  regen_wpa_conf
  wpa_supplicant -B -i "$IFACE" -c "$WPA_CONF" -D nl80211 -P "$WPA_PID" &>/dev/null
}

stop_wpa() {
  if [[ -f "$WPA_PID" ]]; then
    kill "$(cat "$WPA_PID")" 2>/dev/null
    rm -f "$WPA_PID"
    sleep 1
  fi
}

wpa_state() {
  wpa_cli -i "$IFACE" status 2>/dev/null | awk -F= '/^wpa_state=/{print $2}'
}

try_sta() {
  local timeout="$1" waited=0
  start_wpa
  while (( waited < timeout )); do
    if [[ "$(wpa_state)" == "COMPLETED" ]]; then
      dhcpcd -n "$IFACE" &>/dev/null || true
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done
  stop_wpa
  return 1
}

start_ap() {
  stop_wpa
  ip addr flush dev "$IFACE"
  ip addr add "$AP_ADDR" dev "$IFACE"
  hostapd -B "$HOSTAPD_CONF" -P "$HOSTAPD_PID" &>/dev/null
  dnsmasq -C "$DNSMASQ_CONF" -x "$DNSMASQ_PID"
  log "broadcasting fallback AP"
}

stop_ap() {
  [[ -f "$HOSTAPD_PID" ]] && kill "$(cat "$HOSTAPD_PID")" 2>/dev/null
  [[ -f "$DNSMASQ_PID" ]] && kill "$(cat "$DNSMASQ_PID")" 2>/dev/null
  rm -f "$HOSTAPD_PID" "$DNSMASQ_PID"
  ip addr flush dev "$IFACE"
  sleep 1
}

wait_for_iface

while true; do
  if has_networks && try_sta "$STA_CONNECT_TIMEOUT"; then
    log "connected"
    lost_for=0
    while true; do
      sleep "$STA_MONITOR_INTERVAL"
      if [[ "$(wpa_state)" == "COMPLETED" ]]; then
        lost_for=0
      else
        lost_for=$((lost_for + STA_MONITOR_INTERVAL))
        if (( lost_for >= STA_LOST_GRACE )); then
          log "connection lost, falling back to AP"
          stop_wpa
          break
        fi
      fi
    done
  else
    log "no reachable saved network, starting AP fallback"
    start_ap
    while true; do
      sleep "$AP_RETRY_INTERVAL"
      log "retry window: checking for saved networks"
      stop_ap
      if has_networks && try_sta "$AP_RETRY_STA_WINDOW"; then
        log "reconnected during retry window"
        break
      fi
      start_ap
    done
  fi
done
