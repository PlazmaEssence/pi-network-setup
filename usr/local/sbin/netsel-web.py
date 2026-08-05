#!/usr/bin/env python3
"""Minimal port-80 Wi-Fi config UI for the netsel state machine.

stdlib only (http.server) - no Flask/FastAPI/Node - to stay light on a
Pi Zero W. Reads/writes /etc/netsel/networks.json, which netsel-netd.sh
turns into a wpa_supplicant config with native priority handling.
"""
import html
import json
import os
import re
import subprocess
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NETSEL_DIR = "/etc/netsel"
NETWORKS_JSON = os.path.join(NETSEL_DIR, "networks.json")
IFACE = "wlan0"
HOSTAPD_PID = "/run/netsel-hostapd.pid"

SSID_RE = re.compile(r"^[\x20-\x7e]{1,32}$")


def load_networks():
    try:
        with open(NETWORKS_JSON) as f:
            return json.load(f)
    except (FileNotFoundError, json.JSONDecodeError):
        return []


def save_networks(nets):
    tmp = NETWORKS_JSON + ".tmp"
    with open(tmp, "w") as f:
        json.dump(nets, f, indent=2)
    os.replace(tmp, NETWORKS_JSON)


def hash_psk(ssid, password):
    out = subprocess.run(
        ["wpa_passphrase", ssid, password],
        capture_output=True, text=True, check=True,
    ).stdout
    m = re.search(r"^\s*psk=([0-9a-f]{64})\s*$", out, re.MULTILINE)
    if not m:
        raise ValueError("failed to hash passphrase")
    return m.group(1)


def reconfigure():
    subprocess.run(["wpa_cli", "-i", IFACE, "reconfigure"], capture_output=True)


def in_ap_mode():
    return os.path.exists(HOSTAPD_PID)


def current_status():
    try:
        out = subprocess.run(
            ["wpa_cli", "-i", IFACE, "status"],
            capture_output=True, text=True, timeout=3,
        ).stdout
        state = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
        if state.get("wpa_state") == "COMPLETED":
            return f"Connected to {html.escape(state.get('ssid', '?'))} ({html.escape(state.get('ip_address', '?'))})"
    except Exception:
        pass
    if in_ap_mode():
        return "Broadcasting fallback access point"
    return "Not connected"


def scan_networks():
    if in_ap_mode():
        return None  # radio is owned by hostapd, can't scan
    try:
        subprocess.run(["wpa_cli", "-i", IFACE, "scan"], capture_output=True, timeout=5)
        out = subprocess.run(
            ["wpa_cli", "-i", IFACE, "scan_results"],
            capture_output=True, text=True, timeout=5,
        ).stdout
        ssids = []
        for line in out.splitlines()[1:]:
            parts = line.split("\t")
            if len(parts) >= 5 and parts[4]:
                ssids.append(parts[4])
        return sorted(set(ssids))
    except Exception:
        return []


PAGE = """<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>netsel</title>
<style>
body{{font-family:system-ui,sans-serif;max-width:520px;margin:2rem auto;padding:0 1rem;background:#111;color:#eee}}
h1{{font-size:1.2rem}} h2{{font-size:1rem}}
.card{{background:#1c1c1c;border-radius:8px;padding:1rem;margin-bottom:1rem}}
input,button{{font-size:1rem;padding:.4rem;margin:.2rem 0;width:100%;box-sizing:border-box}}
label{{font-size:.85rem;color:#aaa}}
button{{background:#3a6;border:0;color:#fff;border-radius:6px;padding:.6rem;cursor:pointer}}
.net{{display:flex;justify-content:space-between;align-items:center;padding:.4rem 0;border-bottom:1px solid #333}}
.net form{{width:auto;margin:0}} .net button{{width:auto;background:#a33;padding:.3rem .6rem}}
.status{{color:#8f8}}
</style></head><body>
<h1>netsel &mdash; {hostname}</h1>
<div class="card"><div class="status">{status}</div></div>
<div class="card"><h2>Saved networks</h2>
{network_rows}
</div>
<div class="card"><h2>Add / update network</h2>
<form method="post" action="/networks">
<label>SSID</label>
<input list="scanned" name="ssid" required maxlength="32">
<datalist id="scanned">{scan_options}</datalist>
<label>Password</label>
<input name="password" type="password" minlength="8" required>
<label>Priority (higher = preferred)</label>
<input name="priority" type="number" value="10">
<button type="submit">Save &amp; connect</button>
</form>
{scan_note}
</div>
</body></html>"""


def render():
    nets = sorted(load_networks(), key=lambda n: -n.get("priority", 0))
    rows = "".join(
        '<div class="net"><span>{ssid} (priority {prio})</span>'
        '<form method="post" action="/networks/delete">'
        '<input type="hidden" name="ssid" value="{ssid_attr}">'
        '<button type="submit">Remove</button></form></div>'.format(
            ssid=html.escape(n["ssid"]),
            ssid_attr=html.escape(n["ssid"], quote=True),
            prio=int(n.get("priority", 0)),
        )
        for n in nets
    ) or "<p>No saved networks yet.</p>"

    ssids = scan_networks()
    if ssids is None:
        scan_note = (
            "<p><em>Live scan unavailable while the fallback access point "
            "is active &mdash; enter the SSID manually.</em></p>"
        )
        scan_options = ""
    else:
        scan_note = ""
        scan_options = "".join(f'<option value="{html.escape(s, quote=True)}">' for s in ssids)

    return PAGE.format(
        hostname=html.escape(os.uname().nodename),
        status=current_status(),
        network_rows=rows,
        scan_options=scan_options,
        scan_note=scan_note,
    )


class Handler(BaseHTTPRequestHandler):
    server_version = "netsel/1.0"

    def _send(self, code, body, ctype="text/html; charset=utf-8"):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _redirect_home(self):
        self.send_response(303)
        self.send_header("Location", "/")
        self.end_headers()

    def do_GET(self):
        if self.path == "/":
            self._send(200, render())
        else:
            self._send(404, "not found")

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(length).decode()
        params = urllib.parse.parse_qs(body)

        if self.path == "/networks":
            ssid = params.get("ssid", [""])[0].strip()
            password = params.get("password", [""])[0]
            try:
                priority = int(params.get("priority", ["10"])[0] or 10)
            except ValueError:
                priority = 10

            if not SSID_RE.match(ssid) or len(password) < 8:
                self._send(400, "Invalid SSID or password (password needs 8+ characters).")
                return

            try:
                psk_hash = hash_psk(ssid, password)
            except (subprocess.CalledProcessError, ValueError):
                self._send(500, "Failed to process password.")
                return

            nets = [n for n in load_networks() if n["ssid"] != ssid]
            nets.append({"ssid": ssid, "psk_hash": psk_hash, "priority": priority})
            save_networks(nets)
            reconfigure()
            self._redirect_home()

        elif self.path == "/networks/delete":
            ssid = params.get("ssid", [""])[0]
            nets = [n for n in load_networks() if n["ssid"] != ssid]
            save_networks(nets)
            reconfigure()
            self._redirect_home()

        else:
            self._send(404, "not found")

    def log_message(self, fmt, *args):
        pass  # keep it quiet; systemd journal covers process lifecycle only


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 80), Handler).serve_forever()
