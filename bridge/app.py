#!/usr/bin/env python3
"""Death Star Bridge - live network dashboard for deathstar-core.

Serves the dashboard on :8080 and a JSON API fed by local Prometheus,
docker, tailscale and the Fing agent's local API. Stdlib only.
Run as r2-d2; no sudo needed.

Fing: the local API key lives in fing_api_key next to this file (0600).
It is read server-side only and never sent to the browser, logged, or
included in any served response.
"""
import glob
import gzip
import http.cookiejar
import ipaddress
import json
import os
import xml.etree.ElementTree as ET
import re
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import cleanup
import gatekeeper_tab
try:
    import command_tab
except Exception:  # Command Center must never take the Bridge down
    command_tab = None
import eye
import reactor
import versions_tab

HERE = Path(__file__).resolve().parent
# Machine-specific values (LAN addresses, Cast device UUID) live in
# local_config.json next to this file (0600, untracked), never in source.
# Missing or invalid config yields safe empty/loopback defaults.
LOCAL_CONFIG_FILE = HERE / "local_config.json"

def _load_local_config():
    try:
        data = json.loads(LOCAL_CONFIG_FILE.read_text())
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}

LOCAL_CONFIG = _load_local_config()
PROM = "http://127.0.0.1:9090/api/v1"
REFRESH_SECONDS = 10
PORT = 8080
# HTTPS on 8443 uses a self-signed cert (cert.pem / key.pem next to this
# file) so the page is a secure context and the browser allows the
# microphone for Push to Talk. HTTP on 8080 keeps working as before.
HTTPS_PORT = 8443
CERT_FILE = HERE / "cert.pem"
KEY_FILE = HERE / "key.pem"

FING_URL = "http://127.0.0.1:49090/1/devices"
FING_KEY_FILE = HERE / "fing_api_key"
FING_CACHE_SECONDS = 30

NTOPNG_URL = "http://127.0.0.1:3000"
NTOPNG_PASS_FILE = HERE / "ntopng_password"
NTOPNG_CACHE_SECONDS = 10

CACHE = {"updated": None, "data": {}, "error": None}
LOCK = threading.Lock()
FING_CACHE = {"updated": 0, "data": None}

QUERIES = {
    "temp_c": "max(node_hwmon_temp_celsius)",
    "load1": "node_load1",
    "mem_avail": "node_memory_MemAvailable_bytes",
    "mem_total": "node_memory_MemTotal_bytes",
    "disk_avail": 'node_filesystem_avail_bytes{mountpoint="/"}',
    "disk_total": 'node_filesystem_size_bytes{mountpoint="/"}',
    "uptime_s": "node_time_seconds - node_boot_time_seconds",
    "queries_today": "pihole_dns_queries_today",
    "ads_today": "pihole_ads_blocked_today",
    "blocked_pct": "pihole_ads_percentage_today",
    "clients": "pihole_unique_clients",
    "domains_blocked": "pihole_domains_being_blocked",
    "pihole_status": "pihole_status",
    "queries_10m": "pihole_queries_last_10min",
    "ads_10m": "pihole_ads_last_10min",
    # Speedtest is scraped hourly; instant series go stale after ~5m.
    # last_over_time keeps the latest hourly result visible between runs.
    "dl_bps": "last_over_time(speedtest_download_bits_per_second[2h])",
    "ul_bps": "last_over_time(speedtest_upload_bits_per_second[2h])",
    "ping_ms": "last_over_time(speedtest_ping_latency_milliseconds[2h])",
    "speedtest_at": "last_over_time(timestamp(speedtest_download_bits_per_second)[2h:])",
}

LABEL_QUERIES = {
    "probes": "probe_success",
    "services": "up",
    "top_blocked": "topk(10, pihole_top_ads)",
    "top_queried": "topk(10, pihole_top_queries)",
    "top_clients": "topk(10, pihole_top_sources)",
    "query_types": "pihole_querytypes",
    "destinations": "pihole_forward_destinations",
}


def prom_query(expr):
    url = PROM + "/query?query=" + urllib.request.quote(expr)
    with urllib.request.urlopen(url, timeout=8) as r:
        return json.load(r)["data"]["result"]


def scalar(result):
    if not result:
        return None
    try:
        return float(result[0]["value"][1])
    except (KeyError, IndexError, TypeError, ValueError):
        return None


def labeled(result):
    out = []
    for item in result or []:
        try:
            out.append({"labels": item["metric"], "value": float(item["value"][1])})
        except (KeyError, IndexError, TypeError, ValueError):
            continue
    return out


def run(cmd, timeout=8):
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return out.stdout.strip()
    except Exception:
        return ""


_VITALS_CACHE = {"at": 0, "data": None}

def core_vitals():
    """deathstar.core vitals matching the Gatekeeper tab's extra rows:
    CPU cores/MHz and throttled state (memory/disk bytes already ride
    in the Prometheus stats). Cached 4s; read-only, never acts."""
    now = time.time()
    if _VITALS_CACHE["data"] and now - _VITALS_CACHE["at"] < 4:
        return _VITALS_CACHE["data"]
    cpu_mhz = None
    try:
        cpu_mhz = round(int(Path(
            "/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq"
        ).read_text()) / 1000)
    except Exception:
        pass
    throttled = None
    try:
        out = run(["sudo", "-n", "vcgencmd", "get_throttled"], timeout=3)
        # Bits 0-3 are live conditions; bits 16-19 are since-boot history.
        throttled = bool(int(out.split("=")[1], 16) & 0xF)
    except Exception:
        pass
    data = {"cpus": os.cpu_count(), "cpu_mhz": cpu_mhz,
            "throttled": throttled}
    _VITALS_CACHE["at"], _VITALS_CACHE["data"] = now, data
    return data

def docker_status():
    out = run(["docker", "ps", "--format", "{{.Names}}|{{.Status}}"])
    rows = []
    for line in out.splitlines():
        if "|" not in line:
            continue
        name, status = line.split("|", 1)
        rows.append({"name": name, "status": status, "up": "Up" in status})
    return rows


def _short_date(iso):
    try:
        from datetime import datetime
        # fromisoformat handles fractional seconds; "Z" needs +00:00 pre-3.11.
        dt = datetime.fromisoformat(iso.replace("Z", "+00:00"))
        return dt.strftime("%b %-d")
    except Exception:
        return ""


def tailnet():
    """Tailnet peers, enriched via `tailscale status --json`.

    Falls back to the plain-text parser if JSON is unavailable.
    Each peer: name, ip, ipv6, os, dns, status, online, last_seen, self.
    """
    out = run(["tailscale", "status", "--json"])
    if out:
        try:
            data = json.loads(out)

            def peer_row(node, self_node=False):
                ips = node.get("TailscaleIPs") or []
                last = node.get("LastSeen") or ""
                if last.startswith("0001-"):
                    last = ""
                online = bool(node.get("Online"))
                name = node.get("HostName") or (node.get("DNSName") or "").split(".")[0]
                if online:
                    status = "active"
                else:
                    status = "offline" + (" · last seen " + _short_date(last) if last else "")
                return {
                    "name": name,
                    "ip": ips[0] if ips else "",
                    "ipv6": ips[1] if len(ips) > 1 else "",
                    "os": node.get("OS") or "",
                    "dns": (node.get("DNSName") or "").rstrip("."),
                    "status": status,
                    "online": online,
                    "last_seen": last,
                    "self": self_node,
                }

            peers = []
            if data.get("Self"):
                peers.append(peer_row(data["Self"], True))
            for node in (data.get("Peer") or {}).values():
                peers.append(peer_row(node))
            return peers
        except Exception:
            pass
    out = run(["tailscale", "status"])
    peers = []
    for line in out.splitlines():
        parts = line.split()
        if len(parts) < 2 or not parts[0][0].isdigit():
            continue
        ip, name = parts[0], parts[1]
        rest = [p for p in parts[2:] if "@" not in p]
        status = " ".join(rest)
        peers.append({
            "ip": ip,
            "ipv6": "",
            "os": "",
            "dns": "",
            "name": name,
            "status": status,
            "online": "offline" not in status.lower(),
            "last_seen": "",
            "self": False,
        })
    return peers


def firing_alerts():
    """Firing/pending Prometheus alerts, or None if unknown.

    B-033 G7: failure used to return [], which the Overview read
    as ALL CLEAR. Failure/corrupt shape is None = UNKNOWN, never
    an empty all-clear.
    """
    try:
        with urllib.request.urlopen(PROM + "/alerts", timeout=8) as r:
            data = json.load(r)["data"]["alerts"]
        if not isinstance(data, list):
            return None
        return [
            {
                "name": (a.get("labels") or {}).get("alertname", "?"),
                "state": a.get("state"),
                "summary": (a.get("annotations") or {}).get("summary", ""),
            }
            for a in data
            if isinstance(a, dict)
            and a.get("state") in ("firing", "pending")
        ]
    except Exception:
        return None


def _fing_key():
    try:
        return FING_KEY_FILE.read_text().strip()
    except Exception:
        return ""


def fing_devices():
    """Fetch discovered devices from the Fing agent's local API.

    Cached ~30s so the agent is not hammered. The API key is read from
    fing_api_key and never appears in any returned data, error string
    or log line.
    """
    now = time.time()
    if FING_CACHE["data"] is not None and now - FING_CACHE["updated"] < FING_CACHE_SECONDS:
        return FING_CACHE["data"]
    result = {"ok": False, "error": None, "total": 0, "up": 0, "down": 0, "devices": []}
    key = _fing_key()
    if not key:
        result["error"] = "Fing API key not configured"
    else:
        try:
            url = FING_URL + "?auth=" + urllib.request.quote(key)
            with urllib.request.urlopen(url, timeout=8) as r:
                payload = json.load(r)
            devices = []
            for d in payload.get("devices", []) or []:
                ips = d.get("ip") or []
                ip = ips[0] if ips else ""
                name = (d.get("name") or "").strip() or ip or (d.get("mac") or "?")
                make = (d.get("make") or "").strip()
                model = (d.get("model") or "").strip()
                make_model = " ".join(x for x in (make, model) if x)
                state = (d.get("state") or "").upper()
                devices.append({
                    "name": name,
                    "ip": ip,
                    "mac": d.get("mac") or "",
                    "make_model": make_model,
                    "type": d.get("type") or "",
                    "state": state,
                    "first_seen": d.get("first_seen") or "",
                    "last_changed": d.get("last_changed") or "",
                })
            devices.sort(key=lambda x: (0 if x["state"] == "UP" else 1, x["name"].lower()))
            result.update({
                "ok": True,
                "total": len(devices),
                "up": sum(1 for x in devices if x["state"] == "UP"),
                "down": sum(1 for x in devices if x["state"] != "UP"),
                "devices": devices,
            })
        except urllib.error.HTTPError as e:
            result["error"] = "Fing API returned HTTP %s" % e.code
        except Exception:
            result["error"] = "Fing API unreachable"
    FING_CACHE["data"] = result
    FING_CACHE["updated"] = now
    return result


def fing_agent_status():
    """FingAgent container state from docker (no sudo needed)."""
    out = run(["docker", "inspect", "-f",
               "{{.State.Status}}|{{.State.StartedAt}}", "FingAgent"])
    state, started = "", ""
    if "|" in out:
        state, started = out.split("|", 1)
    uptime = None
    if started:
        try:
            from datetime import datetime
            dt = datetime.fromisoformat(started.replace("Z", "+00:00"))
            uptime = max(0, time.time() - dt.timestamp())
        except Exception:
            uptime = None
    return {"state": state or "unknown", "started": started, "uptime_s": uptime}


# ---------------- Fing per-device actions (POST /api/fing) ----------------
# The Fing local API is READ-ONLY (it only lists devices), so these act
# on the Pi around it: Wake-on-LAN and ping run from deathstar-core.
# The target MAC must be well-formed AND present in the current Fing
# device list. Nothing user-supplied ever reaches a shell.
_MAC_RE = re.compile(r"^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$")


def _fing_lookup(mac):
    """Return the Fing device for a MAC, or None if not listed."""
    if not isinstance(mac, str) or not _MAC_RE.match(mac.strip()):
        return None
    mac = mac.strip().lower()
    for d in fing_devices().get("devices", []):
        if (d.get("mac") or "").lower() == mac:
            return d
    return None


def _fing_ping(mac):
    dev = _fing_lookup(mac)
    if dev is None:
        return False, "Unknown device — not in the Fing device list."
    ip = dev.get("ip") or ""
    try:
        ipaddress.ip_address(ip)
    except ValueError:
        return False, "Device has no valid IP address."
    ok, out = _cmd(["ping", "-c", "3", "-W", "2", ip], timeout=15)
    loss, avg = None, None
    m = re.search(r"(\d+)% packet loss", out)
    if m:
        loss = int(m.group(1))
    m = re.search(r"rtt min/avg/max/mdev = [\d.]+/([\d.]+)/", out)
    if m:
        avg = m.group(1)
    if loss is None:
        return False, "Ping failed: " + (out or "no output")
    if loss >= 100:
        return False, "%s (%s): no reply — 100%% packet loss." % (dev["name"], ip)
    return True, "%s (%s): %d%% packet loss, avg %s ms." % (
        dev["name"], ip, loss, avg or "?")


def _fing_wake(mac):
    dev = _fing_lookup(mac)
    if dev is None:
        return False, "Unknown device — not in the Fing device list."
    try:
        raw = bytes.fromhex(dev["mac"].replace(":", ""))
        packet = b"\xff" * 6 + raw * 16
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            sock.sendto(packet, ("255.255.255.255", 9))
        finally:
            sock.close()
    except Exception as e:
        return False, "Could not send Wake-on-LAN packet: %s" % e
    return True, ("Wake-on-LAN packet sent to %s (%s). "
                  "It may take a moment to wake — watch its state on the next refresh."
                  % (dev["name"], dev["mac"]))


FING_ACTIONS = {
    "ping": _fing_ping,
    "wake": _fing_wake,
}


# ---------------- ntopng traffic (GET /api/ntopng) ----------------
# ntopng 7.1 community runs in Docker (internet-monitoring-ntopng-1),
# capturing on eth0, its web UI bound to 127.0.0.1:3000 only. The Bridge
# logs in server-side with the admin password from ntopng_password
# (0600, next to this file) and never sends it to the browser.
# Visibility limit, stated honestly on the tab: the Pi is the LAN's DNS
# server but NOT its gateway, so ntopng sees traffic to and from the Pi
# itself (DNS, Tailscale, monitoring) plus broadcasts — not every
# device's internet traffic. A full LAN view would need a mirror port
# or the Pi as gateway, neither of which is in place.
NTOPNG_CACHE = {"updated": 0, "data": None}
# Security tab (Suricata, nmap, Unbound, Alertmanager). Cached ~15s.
SECURITY_CACHE_SECONDS = 15
SECURITY_CACHE = {"updated": 0, "data": None}
SURICATA_LOG_DIR = Path("/home/r2-d2/internet-monitoring/suricata/log")
NETSCAN_DIR = Path("/home/r2-d2/netscan")
ALERTMANAGER_API = "http://127.0.0.1:9093/api/v2"
_NTOPNG = {"opener": None, "logged_in": 0}
_PI_IP = str(LOCAL_CONFIG.get("pi_lan_ip") or "")
try:
    _LAN = ipaddress.ip_network(str(LOCAL_CONFIG.get("lan_network") or "127.0.0.0/8"))
except ValueError:
    _LAN = ipaddress.ip_network("127.0.0.0/8")
_IGNORED_DEVICE_IPS = tuple(str(v) for v in LOCAL_CONFIG.get("ignored_device_ips") or [])
_DNS_CHECK_SERVER = str(LOCAL_CONFIG.get("dns_check_server") or _PI_IP or "127.0.0.1")

try:
    from zoneinfo import ZoneInfo
    _ET = ZoneInfo("America/New_York")
except Exception:
    _ET = None


def _ntopng_password():
    try:
        return NTOPNG_PASS_FILE.read_text().strip()
    except Exception:
        return ""


def _ntopng_login():
    """Log in to ntopng; return an opener with a live session, or None.

    The login form posts user=<lowercased name> (not username) to
    /authorize.html. The admin password is forced to change on first
    login, so this only works once the password has been set to a
    non-default value (done once, server-side, at install time).
    """
    pw = _ntopng_password()
    if not pw:
        return None
    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
    try:
        data = urllib.parse.urlencode(
            {"user": "admin", "password": pw, "referer": ""}).encode()
        req = urllib.request.Request(NTOPNG_URL + "/authorize.html", data=data)
        with opener.open(req, timeout=8) as r:
            r.read()
        if not any(c.name.startswith("session_") and c.value for c in jar):
            return None
        _NTOPNG["opener"] = opener
        _NTOPNG["logged_in"] = time.time()
        return opener
    except Exception:
        return None


def _ntopng_get(path):
    """GET a ntopng REST path, returning parsed JSON or None.

    Re-logs in once if the session has gone stale (ntopng answers a
    logged-out request with a redirect to the login page).
    """
    for attempt in (0, 1):
        opener = _NTOPNG["opener"]
        if opener is None or time.time() - _NTOPNG["logged_in"] > 1500:
            opener = _ntopng_login()
            if opener is None:
                return None
        try:
            with opener.open(NTOPNG_URL + path, timeout=10) as r:
                url = r.geturl()
                if "/lua/login.lua" in url or "change_password" in url:
                    raise ValueError("not logged in")
                return json.load(r)
        except ValueError:
            _NTOPNG["opener"] = None
            if attempt == 0:
                continue
            return None
        except Exception:
            return None
    return None


def _bstr(n):
    try:
        n = float(n)
    except (TypeError, ValueError):
        return "—"
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return ("%d %s" % (n, unit)) if unit == "B" else ("%.1f %s" % (n, unit))
        n /= 1024
    return "—"


def _et(epoch):
    """(hour, 'Dec 5, 4:31 PM') in America/New_York for an epoch, or (None, '—')."""
    try:
        from datetime import datetime
        dt = datetime.fromtimestamp(float(epoch), tz=_ET)
        return dt.hour, dt.strftime("%b %-d, %-I:%M %p")
    except Exception:
        return None, "—"


def _is_local(ip):
    try:
        return ipaddress.ip_address(ip) in _LAN
    except ValueError:
        return False


_CLEARTEXT_L7 = ("FTP", "FTP-Data", "Telnet", "SMTP", "POP3", "IMAP")


def _is_cleartext(l7):
    if not l7:
        return False
    return l7 in _CLEARTEXT_L7 or l7 == "HTTP" or l7.startswith("HTTP.")


def _ntopng_flags(iface, hosts, flows):
    """Suspicious-activity flags, plain language. Warn first, then info.

    This is behaviour worth a look, not a vulnerability scan. A flag can
    be a normal thing (a scheduled backup at night looks like an
    overnight upload); marking flags known/expected is a later step,
    not built here.
    """
    flags = []

    def add(level, title, device, detail, when, why):
        flags.append({"level": level, "title": title, "device": device,
                      "detail": detail, "when": when, "why": why})

    # ntopng's own engaged alerts.
    eng = iface.get("engaged") or 0
    if eng:
        add("warn", "ntopng has %d engaged alert%s" % (eng, "s" if eng != 1 else ""),
            "ntopng / eth0",
            "%s warning, %s error, %s notice" % (
                iface.get("engaged_warning") or 0,
                iface.get("engaged_error") or 0,
                iface.get("engaged_notice") or 0),
            "now",
            "ntopng's own checks raised these. Most turn out to be noise, "
            "but they are the first thing to look at.")

    # Known devices, from Fing (MACs). The Pi itself is always known.
    try:
        known_macs = {(d.get("mac") or "").lower()
                      for d in fing_devices().get("devices", []) if d.get("mac")}
    except Exception:
        known_macs = set()
    # "New device" only means something once ntopng has been running a
    # while; after a restart every host looks newly seen.
    uptime = iface.get("uptime_s") or 0
    for h in hosts:
        if not h["local"] or not h["mac"]:
            continue
        if h["ip"] == _PI_IP:
            continue
        if h["mac"] in ("ff:ff:ff:ff:ff:ff", "00:00:00:00:00:00"):
            continue
        if h["ip"] in _IGNORED_DEVICE_IPS:
            continue
        hour, when = _et(h["first_seen"])
        if h["mac"] not in known_macs:
            add("warn", "Unknown device on the LAN",
                "%s (%s)" % (h["name"], h["ip"]),
                "MAC %s, first seen %s, %s exchanged so far"
                % (h["mac"], when, _bstr(h["bytes"])),
                when,
                "ntopng sees this device talking, but Fing has never "
                "listed it, so it may be new or unrecognised.")
        elif (uptime > 86400 and h["first_seen"]
                and time.time() - float(h["first_seen"]) < 86400):
            add("info", "New device joined in the last day",
                "%s (%s)" % (h["name"], h["ip"]),
                "First seen %s" % when, when,
                "It is in Fing's list, so it is probably a known device "
                "that only just came online.")
        if h["blacklisted"]:
            add("warn", "Device talking to a flagged address",
                "%s (%s)" % (h["name"], h["ip"]),
                "ntopng has this host on a threat list", when,
                "The address appears on ntopng's threat feeds.")
        if (h["alerts"] or 0) > 0:
            add("warn", "ntopng raised alerts on this device",
                "%s (%s)" % (h["name"], h["ip"]),
                "%s alerts on this host, risk score %s" % (h["alerts"], h["score"]),
                when,
                "ntopng's checks flagged this device's behaviour directly, "
                "not just a score. (Scores alone are noisy here: the Pi "
                "itself scores near 1,000 just for doing its job.)")

    # Flow-derived flags. The Pi itself is excluded from the behaviour
    # rules: it legitimately talks to many servers, answers DNS, and
    # keeps tunnels open. Cleartext, night transfers and flagged
    # addresses still count for it.
    from collections import Counter, defaultdict
    dns_total = Counter()
    dns_bypass = Counter()
    ports_by_pair = defaultdict(set)
    servers_by_client = defaultdict(set)
    beacon_groups = defaultdict(list)
    shown = {"cleartext": 0, "dest": 0, "night": 0, "blacklisted": 0}
    seen_clear = set()
    for f in flows:
        c_ip, s_ip = f["client_ip"], f["server_ip"]
        s_port = f["server_port"]
        c_local = _is_local(c_ip)
        c_pi = c_ip == _PI_IP
        hour, when = _et(f["last_seen"])
        if c_local and s_port == 53:
            dns_total[c_ip] += 1
            if s_ip != _PI_IP and not c_pi:
                dns_bypass[c_ip] += 1
        if c_local and not c_pi:
            if isinstance(s_port, int):
                ports_by_pair[(c_ip, s_ip)].add(s_port)
            if s_ip:
                servers_by_client[c_ip].add(s_ip)
        if c_local and not c_pi and isinstance(s_port, int) and s_port not in (53, 123):
            beacon_groups[(c_ip, s_ip, s_port)].append(f)
        if _is_cleartext(f["l7"]) and shown["cleartext"] < 4:
            # Dedupe by server name, not IP: one site resolves to many IPs.
            key = (f["l7"], f["client_ip"], f["server"])
            if key in seen_clear:
                pass
            else:
                seen_clear.add(key)
                add("warn", "Cleartext %s traffic (not encrypted)" % f["l7"],
                    "%s" % f["client"],
                    "%s to %s, %s" % (f["l7"], f["server"], _bstr(f["bytes"])),
                    when,
                    "This protocol sends data, sometimes passwords, in the "
                    "open. Anyone on the path can read it.")
                shown["cleartext"] += 1
        if (f["server_country"] not in ("", "US")
                and (f["bytes"] or 0) >= 1000000 and shown["dest"] < 4):
            add("info", "Traffic to an unusual destination",
                "%s" % f["client"],
                "%s to %s (%s)" % (_bstr(f["bytes"]), f["server"], f["server_country"]),
                when,
                "Most of this network's traffic stays in the US. A big "
                "exchange with another country is worth knowing about.")
            shown["dest"] += 1
        if (f["bytes"] or 0) >= 50000000 and hour is not None and hour < 5 \
                and shown["night"] < 3:
            add("warn", "Large transfer overnight",
                "%s" % f["client"],
                "%s to %s at %s" % (_bstr(f["bytes"]), f["server"], when),
                when,
                "Big transfers between midnight and 5am are often a "
                "scheduled backup — but they are also what data leaving "
                "the network looks like, so they are flagged either way.")
            shown["night"] += 1
        if (f["client_blacklisted"] or f["server_blacklisted"]) \
                and shown["blacklisted"] < 3:
            add("warn", "Flow to or from a flagged address",
                "%s -> %s" % (f["client"], f["server"]),
                "%s, %s" % (f["l7"], _bstr(f["bytes"])), when,
                "One end of this flow is on ntopng's threat lists.")
            shown["blacklisted"] += 1
    for c_ip, n in dns_bypass.items():
        if n:
            add("warn", "DNS bypassing Pi-hole",
                "%s" % c_ip,
                "%d DNS %s in this sample went to an outside server "
                "instead of the Pi-hole" % (n, "query" if n == 1 else "queries"),
                "in the current flow sample",
                "LAN devices should ask the Pi-hole for DNS. Asking an "
                "outside server directly skips your blocking and logging.")
    for c_ip, n in dns_total.items():
        if n >= 25 and c_ip != _PI_IP:
            add("info", "Very high DNS volume from one device",
                "%s" % c_ip,
                "%d DNS flows in this sample" % n,
                "in the current flow sample",
                "One device asking for names far more than the rest can "
                "be a chatty app — or something resolving names in bulk.")
    for (c_ip, s_ip), ports in ports_by_pair.items():
        if len(ports) >= 20:
            add("warn", "Port-scan-like behaviour",
                "%s" % c_ip,
                "Talked to %d different ports on %s" % (len(ports), s_ip),
                "in the current flow sample",
                "Hitting many ports on one machine is what a scan looks "
                "like; a normal device talks to one or two.")
    for c_ip, servers in servers_by_client.items():
        if len(servers) >= 25:
            add("info", "Talking to an unusual number of servers",
                "%s" % c_ip,
                "%d different servers in the current flow sample" % len(servers),
                "in the current flow sample",
                "Most devices talk to a handful of servers; dozens at "
                "once is worth a glance.")
    for (c_ip, s_ip, s_port), group in beacon_groups.items():
        if len(group) >= 5 and sum(g["bytes"] for g in group) < 51200:
            add("info", "Regular small check-ins (possible beaconing)",
                "%s" % c_ip,
                "%d tiny flows to %s:%s, %s in total"
                % (len(group), s_ip, s_port, _bstr(sum(g["bytes"] for g in group))),
                "in the current flow sample",
                "Many small, repeated connections to one place look like "
                "a heartbeat or beacon. Scheduled updates and telemetry "
                "do this too, so it is a look, not a verdict.")
    flags.sort(key=lambda x: 0 if x["level"] == "warn" else 1)
    return flags[:12]


def ntopng_summary():
    """Traffic + suspicious-activity summary from ntopng. Cached ~10s."""
    now = time.time()
    if NTOPNG_CACHE["data"] is not None and now - NTOPNG_CACHE["updated"] < NTOPNG_CACHE_SECONDS:
        return NTOPNG_CACHE["data"]
    result = {"ok": False, "error": None, "updated": now,
              "interface": None, "hosts": [], "flows": [],
              "protocols": [], "flags": [], "alerts": [],
              "sampled_flows": 0, "total_flows": 0}
    iface = _ntopng_get("/lua/rest/v2/get/interface/data.lua?ifid=0")
    if not iface or iface.get("rc") != 0:
        result["error"] = "ntopng is not answering — check the ntopng container."
        NTOPNG_CACHE["data"] = result
        NTOPNG_CACHE["updated"] = now
        return result
    rsp = iface.get("rsp") or {}
    result["interface"] = {
        "ifname": rsp.get("ifname") or "eth0",
        "local_hosts": rsp.get("num_local_hosts"),
        "flows": rsp.get("num_flows"),
        "throughput_bps": rsp.get("throughput_bps"),
        "down": rsp.get("bytes_download_since_reset"),
        "up": rsp.get("bytes_upload_since_reset"),
        "uptime_s": rsp.get("uptime_sec"),
        "engaged": rsp.get("engaged_alerts"),
        "engaged_warning": rsp.get("engaged_alerts_warning"),
        "engaged_error": rsp.get("engaged_alerts_error"),
        "engaged_notice": rsp.get("engaged_alerts_notice"),
    }
    alerts = _ntopng_get("/lua/rest/v2/get/all/alert/list.lua?ifid=0&status=engaged")
    if alerts and alerts.get("rc") == 0:
        for rec in (alerts.get("rsp") or {}).get("records", []) or []:
            sev = rec.get("severity") or {}
            label = re.sub("<[^>]*>", "", str(sev.get("label") or "")).strip()
            result["alerts"].append({
                "type": (rec.get("alert_id") or {}).get("label") or "?",
                "severity": label or sev.get("value"),
                "count": rec.get("count") or 0,
            })
    hosts = _ntopng_get(
        "/lua/rest/v2/get/host/active.lua?ifid=0&sortColumn=bytes&sortOrder=desc&perPage=50")
    host_rows = []
    if hosts and hosts.get("rc") == 0:
        for h in (hosts.get("rsp") or {}).get("data", []) or []:
            b = h.get("bytes") or {}
            t = h.get("thpt") or {}
            nf = h.get("num_flows") or {}
            sc = h.get("score") or {}
            host_rows.append({
                "name": h.get("name") or h.get("ip") or "?",
                "ip": h.get("ip") or "",
                "mac": (h.get("mac") or "").lower(),
                "country": h.get("country") or "",
                "bytes": b.get("total") or 0,
                "sent": b.get("sent") or 0,
                "recvd": b.get("recvd") or 0,
                "bps": t.get("bps") or 0,
                "flows": nf.get("total") or 0,
                "score": sc.get("total") or 0,
                "alerts": h.get("num_alerts") or 0,
                "blacklisted": bool(h.get("is_blacklisted")),
                "local": _is_local(h.get("ip") or ""),
                "first_seen": h.get("first_seen"),
                "last_seen": h.get("last_seen"),
            })
    result["hosts"] = sorted(host_rows, key=lambda x: -x["bytes"])[:15]
    flows = _ntopng_get("/lua/rest/v2/get/flow/active.lua?ifid=0&perPage=100")
    flow_rows = []
    if flows and flows.get("rc") == 0:
        result["total_flows"] = (flows.get("rsp") or {}).get("totalRows") or 0
        for f in (flows.get("rsp") or {}).get("data", []) or []:
            p = f.get("protocol") or {}
            c = f.get("client") or {}
            s = f.get("server") or {}
            flow_rows.append({
                "l7": p.get("l7") or "?",
                "l4": p.get("l4") or "",
                "client": c.get("name") or c.get("ip") or "?",
                "client_ip": c.get("ip") or "",
                "server": s.get("name") or s.get("ip") or "?",
                "server_ip": s.get("ip") or "",
                "server_port": s.get("port"),
                "server_country": s.get("country") or "",
                "bytes": f.get("bytes") or 0,
                "duration": f.get("duration") or 0,
                "first_seen": f.get("first_seen"),
                "last_seen": f.get("last_seen"),
                "client_blacklisted": bool(c.get("is_blacklisted")),
                "server_blacklisted": bool(s.get("is_blacklisted")),
            })
    flow_rows.sort(key=lambda x: -x["bytes"])
    result["sampled_flows"] = len(flow_rows)
    result["flows"] = flow_rows[:25]
    proto = {}
    for f in flow_rows:
        proto[f["l7"]] = proto.get(f["l7"], 0) + f["bytes"]
    total = sum(proto.values()) or 1
    result["protocols"] = [
        {"name": name, "bytes": b, "share": round(b / total * 100, 1)}
        for name, b in sorted(proto.items(), key=lambda kv: -kv[1])[:8]
    ]
    result["flags"] = _ntopng_flags(result["interface"], host_rows, flow_rows)
    result["ok"] = True
    NTOPNG_CACHE["data"] = result
    NTOPNG_CACHE["updated"] = now
    return result


# ---------------- Security tab (GET /api/security) ----------------
# Suricata IDS alerts, nightly nmap scan, Unbound DNS, Alertmanager.
# All reads are local and server-side; nothing here reaches the browser
# with credentials. Cached ~15s.


def _read_tail(path, max_bytes=300000):
    try:
        size = path.stat().st_size
        with path.open("rb") as f:
            if size > max_bytes:
                f.seek(size - max_bytes)
                f.readline()  # drop a partial first line
            return f.read().decode("utf-8", "replace")
    except Exception:
        return ""


def _suricata_section():
    out = {"running": False, "status": "", "rules_loaded": None,
           "rules_failed": None, "alerts": [], "total_alerts": 0}
    for row in docker_status():
        if row["name"] == "internet-monitoring-suricata-1":
            out["running"] = row["up"]
            out["status"] = row["status"]
    log = _read_tail(SURICATA_LOG_DIR / "suricata.log", 200000)
    if "rules successfully loaded" not in log:
        # Rotation can remove/empty suricata.log while the engine keeps
        # running; the newest rotated log still carries the load count.
        for gz in sorted(SURICATA_LOG_DIR.glob("suricata.log.*.gz"),
                         key=lambda x: x.stat().st_mtime, reverse=True)[:3]:
            try:
                with gzip.open(gz, "rt", errors="replace") as f:
                    rotated = f.read()
            except Exception:
                continue
            if "rules successfully loaded" in rotated:
                log = rotated
                break
    for line in log.splitlines():
        mm = re.search(r"(\d+) rules successfully loaded, (\d+) rules failed", line)
        if mm:
            out["rules_loaded"] = int(mm.group(1))
            out["rules_failed"] = int(mm.group(2))
    eve = _read_tail(SURICATA_LOG_DIR / "eve.json")
    alerts = []
    for line in eve.splitlines():
        try:
            rec = json.loads(line)
        except Exception:
            continue
        if rec.get("event_type") != "alert":
            continue
        a = rec.get("alert") or {}
        alerts.append({
            "time": rec.get("timestamp"),
            "sig": a.get("signature") or "?",
            "severity": a.get("severity"),
            "category": a.get("category") or "",
            "src": rec.get("src_ip"),
            "src_port": rec.get("src_port"),
            "dst": rec.get("dest_ip"),
            "dst_port": rec.get("dest_port"),
            "proto": rec.get("proto") or "",
        })
    alerts.reverse()
    out["total_alerts"] = len(alerts)
    out["alerts"] = alerts[:25]
    return out


def _nmap_section():
    out = {"scan": None, "scan_error": False, "hosts": [],
           "diff": None, "diff_date": None}
    scans = sorted(NETSCAN_DIR.glob("scans/scan-*.xml"))
    if not scans:
        return out
    latest = scans[-1]
    out["scan"] = latest.name
    try:
        tree = ET.parse(str(latest))
        for h in tree.getroot().findall("host"):
            st = h.find("status")
            if st is None or st.get("state") != "up":
                continue
            addrs = [a.get("addr") for a in h.findall("address")
                     if a.get("addrtype") == "ipv4"]
            macs = [a.get("addr") for a in h.findall("address")
                    if a.get("addrtype") == "mac"]
            hn = h.find("hostnames/hostname")
            ports = []
            pnode = h.find("ports")
            if pnode is not None:
                for pp in pnode.findall("port"):
                    ps = pp.find("state")
                    if ps is not None and ps.get("state") == "open":
                        svc = pp.find("service")
                        ports.append({
                            "port": pp.get("portid"),
                            "service": svc.get("name") if svc is not None else "",
                        })
            out["hosts"].append({
                "ip": addrs[0] if addrs else "",
                "mac": macs[0] if macs else "",
                "name": hn.get("name") if hn is not None else "",
                "ports": ports,
            })
    except Exception:
        out["scan_error"] = True
    diffs = sorted(NETSCAN_DIR.glob("diffs/diff-*.txt"))
    if diffs:
        d = diffs[-1]
        out["diff_date"] = d.name
        try:
            out["diff"] = d.read_text()[:4000]
        except Exception:
            out["diff"] = None
    return out


def _unbound_section():
    out = {"running": False, "status": "", "upstream": None, "dns_check": None}
    for row in docker_status():
        if row["name"] == "internet-monitoring-unbound-1":
            out["running"] = row["up"]
            out["status"] = row["status"]
    up = run(["docker", "exec", "pihole", "pihole-FTL",
              "--config", "dns.upstreams"], timeout=10)
    out["upstream"] = up or None
    dig = run(["dig", f"@{_DNS_CHECK_SERVER}", "example.com", "+time=5", "+short"],
              timeout=10)
    out["dns_check"] = dig.splitlines()[:3] if dig else None
    return out


def _alertmanager_section():
    # B-033: each sub-check failure is explicit unknown. firing=[]
    # alone used to render ALL CLEAR / OK on the Security tab even
    # when Alertmanager/Prometheus never answered.
    out = {"running": False, "status": "", "version": None,
           "uptime": None, "rules": None, "firing": [],
           "status_ok": False, "alerts_ok": False, "rules_ok": False,
           "unknown": True,
           "error": "Alertmanager/Prometheus alert state unknown, "
                    "not all-clear"}
    for row in docker_status():
        if row["name"] == "internet-monitoring-alertmanager-1":
            out["running"] = row["up"]
            out["status"] = row["status"]
    try:
        req = urllib.request.Request(ALERTMANAGER_API + "/status", method="GET")
        with urllib.request.urlopen(req, timeout=5) as r:
            st = json.loads(r.read().decode("utf-8", "replace"))
        vi = st.get("versionInfo") or {}
        out["version"] = vi.get("version")
        out["uptime"] = st.get("uptime")
        out["status_ok"] = True
    except Exception:
        pass
    try:
        req = urllib.request.Request(ALERTMANAGER_API + "/alerts", method="GET")
        with urllib.request.urlopen(req, timeout=5) as r:
            alerts = json.loads(r.read().decode("utf-8", "replace"))
        if not isinstance(alerts, list):
            raise ValueError("alertmanager alerts not a list")
        for a in alerts:
            if not isinstance(a, dict):
                continue
            labels = a.get("labels") or {}
            ann = a.get("annotations") or {}
            out["firing"].append({
                "name": labels.get("alertname") or "?",
                "severity": labels.get("severity") or "",
                "summary": ann.get("summary") or "",
                "state": (a.get("status") or {}).get("state") or "",
            })
        out["alerts_ok"] = True
    except Exception:
        out["firing"] = []
    try:
        req = urllib.request.Request(PROM + "/rules", method="GET")
        with urllib.request.urlopen(req, timeout=5) as r:
            rules = json.loads(r.read().decode("utf-8", "replace"))
        total = 0
        states = {}
        for group in (rules.get("data") or {}).get("groups") or []:
            for rule in group.get("rules") or []:
                total += 1
                stt = rule.get("state") or "?"
                states[stt] = states.get(stt, 0) + 1
        out["rules"] = {"total": total, "states": states}
        out["rules_ok"] = True
    except Exception:
        pass
    out["unknown"] = not (out["alerts_ok"] and out["rules_ok"])
    out["error"] = ("Alertmanager/Prometheus alert state unknown, "
                    "not all-clear" if out["unknown"] else None)
    return out


def security_summary():
    """Security tab data: Suricata, nmap, Unbound, Alertmanager. Cached ~15s."""
    now = time.time()
    if SECURITY_CACHE["data"] is not None and now - SECURITY_CACHE["updated"] < SECURITY_CACHE_SECONDS:
        return SECURITY_CACHE["data"]
    _vp = versions_tab.versions_payload()
    _vd = _vp.get("data") or {}
    _am = _alertmanager_section()
    result = {"ok": True, "error": None, "updated": now,
              "alerts_unknown": bool(_am.get("unknown")),
              "security_updates": _vd.get("security_updates") or [],
              "image_scan": _vd.get("image_scan"),
              "local_images": _vd.get("local_images") or [],
              "suricata": _suricata_section(),
              "nmap": _nmap_section(),
              "unbound": _unbound_section(),
              "alertmanager": _am}
    SECURITY_CACHE["data"] = result
    SECURITY_CACHE["updated"] = now
    return result


# ---------------- Google Cast control (GET /api/cast/*, POST /api/cast) ----------------
# pychromecast lives in a venv (/home/r2-d2/cast-venv) because the system
# pip is PEP 668 locked. The Bridge runs under system python3, so the
# venv's site-packages are added to sys.path for this import only. If the
# import fails, the Cast endpoints report that Cast is unavailable and
# the rest of the Bridge keeps working.
CAST_VENV_SITE = None
for _p in glob.glob("/home/r2-d2/cast-venv/lib/python*/site-packages"):
    CAST_VENV_SITE = _p
    break
CAST_AVAILABLE = False
if CAST_VENV_SITE:
    sys.path.insert(0, CAST_VENV_SITE)
    try:
        import pychromecast
        CAST_AVAILABLE = True
    except Exception:
        CAST_AVAILABLE = False

CAST_LOCK = threading.Lock()
CAST_STATE = {
    "devices": [],          # [{uuid, name, model, host, manufacturer}]
    "devices_updated": 0,
    "selected": None,       # uuid of the device being controlled
    "status": None,
    "status_updated": 0,
}
CAST_DEVICE_CACHE_SECONDS = 60

# One persistent Cast connection for the selected device. Status polls
# and actions reuse it, so the speaker only chimes once when the
# connection is first made instead of on every 5s poll. The announce
# path keeps its own fresh connection (it plays audio anyway).
# last_used tracks the most recent poll/action so a background reaper
# can close the connection after CAST_IDLE_SECONDS of no Cast activity
# (e.g. the browser was closed or the tab left), instead of leaving
# it open forever.
_CAST_CONN = {"cc": None, "uuid": None, "last_used": 0}
CAST_IDLE_SECONDS = 60

# Friendly names -> Cast receiver app IDs (well-known, public).
CAST_APPS = {
    "youtube_music": "2DB7CC49",
    "spotify": "CC32E753",
    "youtube": "233637DE",
    "netflix": "CA5E8412",
    "disney": "E8C28D3C",
    "plex": "9AC194DC",
}


def _cast_discover(force=False):
    """Discover Cast devices on the LAN; cache ~60s. Returns (ok, error)."""
    if not CAST_AVAILABLE:
        return False, "Cast control is not installed on the Pi."
    now = time.time()
    if (not force and CAST_STATE["devices"]
            and now - CAST_STATE["devices_updated"] < CAST_DEVICE_CACHE_SECONDS):
        return True, ""
    try:
        # Discovery only: mDNS metadata, no Cast protocol connection.
        # get_chromecasts() constructs connected Chromecast objects and
        # can make speakers beep merely because the tab was opened.
        infos, browser = pychromecast.discovery.discover_chromecasts()
        devices = []
        for info in infos:
            devices.append({
                "uuid": str(info.uuid),
                "name": info.friendly_name or "",
                "model": info.model_name or "",
                "host": info.host or "",
                "manufacturer": info.manufacturer or "",
            })
        pychromecast.discovery.stop_discovery(browser)
        devices.sort(key=lambda d: d["name"].lower())
        CAST_STATE["devices"] = devices
        CAST_STATE["devices_updated"] = now
        uuids = {d["uuid"] for d in devices}
        if CAST_STATE["selected"] not in uuids:
            CAST_STATE["selected"] = None
            for d in devices:
                if d["name"].lower() == "office speaker":
                    CAST_STATE["selected"] = d["uuid"]
                    break
            if CAST_STATE["selected"] is None and devices:
                CAST_STATE["selected"] = devices[0]["uuid"]
        return True, ""
    except Exception as e:
        return False, "Cast discovery failed: %s" % e


def _cast_get_selected():
    """Return a freshly connected Chromecast for the selected device.

    Only the announce path uses this now: a fresh connection per
    announcement, handed to a waiter thread that disconnects once the
    clip finishes. Status polls and actions use _cast_get_conn()
    instead, so they do not reconnect (and do not chime) each time.
    Caller must call .disconnect() on the returned object. Returns
    (Chromecast, '') or (None, error).
    """
    ok, err = _cast_discover()
    if not ok:
        return None, err
    sel_uuid = CAST_STATE["selected"]
    if not sel_uuid:
        return None, "No Cast device found on the network."
    dev = None
    for d in CAST_STATE["devices"]:
        if d["uuid"] == sel_uuid:
            dev = d
            break
    if dev is None:
        return None, "Selected Cast device is no longer available. Refresh devices."
    try:
        host_tuple = (dev["host"], 8009, uuid.UUID(dev["uuid"]),
                      dev.get("model") or None, dev.get("name") or None)
        cc = pychromecast.get_chromecast_from_host(host_tuple)
        cc.wait(timeout=10)
    except Exception as e:
        return None, "Could not connect to the Cast device: %s" % e
    return cc, ""


def _cast_drop_conn():
    """Close the persistent Cast connection, if any. Caller holds CAST_LOCK."""
    cc = _CAST_CONN["cc"]
    _CAST_CONN["cc"] = None
    _CAST_CONN["uuid"] = None
    _CAST_CONN["last_used"] = 0
    if cc is not None:
        try:
            cc.disconnect()
        except Exception:
            pass


def _cast_reaper():
    """Close the persistent Cast connection after a period of no use.

    The Bridge is a server and cannot tell when the browser closed the
    tab; the polls simply stop. This thread wakes every 30s and closes
    the connection once it has been idle for CAST_IDLE_SECONDS, so a
    connection is never left open forever. The next poll or action
    reconnects (one chime) if the tab is used again.
    """
    while True:
        time.sleep(30)
        try:
            with CAST_LOCK:
                cc = _CAST_CONN["cc"]
                if cc is not None and _CAST_CONN["last_used"]:
                    if time.time() - _CAST_CONN["last_used"] > CAST_IDLE_SECONDS:
                        _cast_drop_conn()
        except Exception:
            pass


def _cast_get_conn():
    """Return the persistent Chromecast connection for the selected device.

    The connection is made once (the speaker chimes once) and reused
    for every status poll and action after that, so the tab stays quiet.
    If the socket died, or the selected device changed, it reconnects.
    Caller must NOT disconnect the returned object. Returns
    (Chromecast, '') or (None, error). Caller holds CAST_LOCK.
    """
    ok, err = _cast_discover()
    if not ok:
        return None, err
    sel_uuid = CAST_STATE["selected"]
    if not sel_uuid:
        return None, "No Cast device found on the network."
    dev = None
    for d in CAST_STATE["devices"]:
        if d["uuid"] == sel_uuid:
            dev = d
            break
    if dev is None:
        return None, "Selected Cast device is no longer available. Refresh devices."
    cc = _CAST_CONN["cc"]
    if cc is not None and _CAST_CONN["uuid"] == sel_uuid:
        try:
            if cc.socket_client.is_connected:
                _CAST_CONN["last_used"] = time.time()
                return cc, ""
        except Exception:
            pass
        _cast_drop_conn()
    try:
        host_tuple = (dev["host"], 8009, uuid.UUID(dev["uuid"]),
                      dev.get("model") or None, dev.get("name") or None)
        cc = pychromecast.get_chromecast_from_host(host_tuple)
        cc.wait(timeout=10)
    except Exception as e:
        return None, "Could not connect to the Cast device: %s" % e
    _CAST_CONN["cc"] = cc
    _CAST_CONN["uuid"] = sel_uuid
    _CAST_CONN["last_used"] = time.time()
    return cc, ""


def _cast_connect_uuid(target_uuid):
    """Return a fresh connection for one specific device uuid.

    Used when an action targets a device other than the selected one
    (e.g. the nightly volume job for the Office speaker). The caller
    owns the connection and must disconnect it. Does not touch the
    selection or the persistent connection. Returns (Chromecast, '')
    or (None, error). Caller holds CAST_LOCK.
    """
    ok, err = _cast_discover()
    if not ok:
        return None, err
    dev = None
    for d in CAST_STATE["devices"]:
        if d["uuid"] == target_uuid:
            dev = d
            break
    if dev is None:
        return None, "Unknown Cast device."
    try:
        host_tuple = (dev["host"], 8009, uuid.UUID(dev["uuid"]),
                      dev.get("model") or None, dev.get("name") or None)
        cc = pychromecast.get_chromecast_from_host(host_tuple)
        cc.wait(timeout=10)
    except Exception as e:
        return None, "Could not connect to the Cast device: %s" % e
    return cc, ""


def _cast_do_action(cc, action, params):
    """Run one action on an already-connected Chromecast.

    Returns (True, '') or (False, error). Does not touch the
    connection itself; the caller decides whether to keep or close it.
    """
    mc = cc.media_controller
    if action == "play":
        mc.play()
    elif action == "pause":
        mc.pause()
    elif action == "stop":
        mc.stop()
    elif action == "seek":
        sec = float(params.get("seconds", 0))
        mc.seek(max(0.0, sec))
    elif action == "volume":
        level = float(params.get("level", 0))
        cc.set_volume(max(0, min(100, level)) / 100.0)
    elif action == "volume_up":
        cc.volume_up()
    elif action == "volume_down":
        cc.volume_down()
    elif action == "mute":
        cc.set_volume_muted(bool(params.get("muted", True)))
    elif action == "play_url":
        url = (params.get("url") or "").strip()
        if not url.startswith(("http://", "https://")):
            return False, "URL must start with http:// or https://."
        ctype = (params.get("content_type") or "").strip() or _guess_content_type(url)
        title = (params.get("title") or "").strip() or None
        mc.play_media(url, ctype, title=title)
    elif action == "launch_app":
        key = (params.get("app") or "").strip().lower()
        app_id = CAST_APPS.get(key)
        if not app_id:
            return False, "Unknown app."
        cc.start_app(app_id)
    elif action == "quit":
        cc.quit_app()
    else:
        return False, "Unknown Cast action."
    return True, ""


def _cast_status_dict(cc):
    """Snapshot of the selected device: app, volume, now playing.

    update_status() errors propagate so a dead socket is noticed and
    the persistent connection can be dropped and remade.
    """
    mc = cc.media_controller
    mc.update_status()
    time.sleep(0.5)
    st = mc.status
    cs = cc.status
    media = None
    if st:
        media = {
            "player_state": st.player_state,
            "title": st.title,
            "artist": st.artist,
            "album": st.album_name,
            "album_artist": st.album_artist,
            "duration": st.duration,
            "position": st.current_time,
            "content_id": st.content_id,
            "content_type": st.content_type,
            "image": st.images[0].url if st.images else None,
            "supports_pause": st.supports_pause,
            "supports_seek": st.supports_seek,
        }
    return {
        "name": cc.cast_info.friendly_name,
        "model": cc.cast_info.model_name,
        "host": cc.cast_info.host,
        "uuid": str(cc.cast_info.uuid),
        "app": cs.display_name if cs else None,
        "app_id": cs.app_id if cs else None,
        "volume": round(cs.volume_level, 2) if cs else None,
        "muted": bool(cs.volume_muted) if cs else False,
        "media": media,
    }


def _cast_status():
    """Status of the selected device (for GET /api/cast/status).

    Never connects: opening/polling the Cast tab must not make a speaker
    beep. Live status is read only from a connection an explicit control
    or announce action already opened; otherwise cached/no status is
    returned with connected=False.
    """
    with CAST_LOCK:
        if not CAST_AVAILABLE:
            return {"ok": False, "error": "Cast control is not installed on the Pi.",
                    "devices": [], "selected": None, "connected": False}
        cc = _CAST_CONN["cc"]
        connected = False
        if cc is not None and _CAST_CONN["uuid"] == CAST_STATE["selected"]:
            try:
                connected = bool(cc.socket_client.is_connected)
            except Exception:
                connected = False
            if connected:
                try:
                    CAST_STATE["status"] = _cast_status_dict(cc)
                    CAST_STATE["status_updated"] = time.time()
                    _CAST_CONN["last_used"] = time.time()
                except Exception:
                    _cast_drop_conn()
                    connected = False
            else:
                _cast_drop_conn()
        status = CAST_STATE["status"] if connected else None
        return {"ok": True, "status": status, "connected": connected,
                "devices": CAST_STATE["devices"], "selected": CAST_STATE["selected"]}


def _guess_content_type(url):
    u = url.lower().split("?")[0]
    if u.endswith(".mp3"):
        return "audio/mpeg"
    if u.endswith(".m4a"):
        return "audio/mp4"
    if u.endswith(".ogg"):
        return "audio/ogg"
    if u.endswith(".wav"):
        return "audio/wav"
    if u.endswith(".flac"):
        return "audio/flac"
    if u.endswith(".mp4"):
        return "video/mp4"
    if u.endswith(".m3u8"):
        return "application/x-mpegURL"
    if u.endswith(".mpd"):
        return "application/dash+xml"
    return "audio/mpeg"


def _cast_action(action, params):
    """Run one Cast action; returns (ok, error, data). All under CAST_LOCK.

    params may carry a "uuid" to target a specific device (the nightly
    volume job uses it for the Office speaker). When the uuid is not
    the selected device, a fresh connection is made for that device
    only and closed after, leaving the selection and the persistent
    connection untouched. Otherwise the persistent connection is used.
    """
    with CAST_LOCK:
        if action == "refresh_devices":
            ok, err = _cast_discover(force=True)
            return ok, err, {"devices": CAST_STATE["devices"],
                             "selected": CAST_STATE["selected"]}
        if action == "select":
            uuid = params.get("uuid") if isinstance(params, dict) else None
            ok, err = _cast_discover()
            if not ok:
                return False, err, None
            if uuid not in {d["uuid"] for d in CAST_STATE["devices"]}:
                return False, "Unknown Cast device.", None
            CAST_STATE["selected"] = uuid
            _cast_drop_conn()
            CAST_STATE["status"] = None
            CAST_STATE["status_updated"] = 0
            # Selecting is not a control action: do not connect/beep.
            # The first explicit playback/volume/app action connects.
            return True, "", {"status": None, "connected": False,
                              "devices": CAST_STATE["devices"],
                              "selected": CAST_STATE["selected"]}
        target_uuid = params.get("uuid") if isinstance(params, dict) else None
        if target_uuid and target_uuid != CAST_STATE["selected"]:
            cc, err = _cast_connect_uuid(target_uuid)
            if cc is None:
                return False, err, None
            try:
                ok, err = _cast_do_action(cc, action, params)
                if not ok:
                    return False, err, None
                time.sleep(0.6)
                try:
                    st = _cast_status_dict(cc)
                except Exception:
                    st = None
                return True, "", {"status": st}
            except Exception as e:
                return False, "Cast action failed: %s" % e, None
            finally:
                try:
                    cc.disconnect()
                except Exception:
                    pass
        cc, err = _cast_get_conn()
        if cc is None:
            return False, err, None
        try:
            ok, err = _cast_do_action(cc, action, params)
            if not ok:
                _cast_drop_conn()
                return False, err, None
        except Exception as e:
            _cast_drop_conn()
            return False, "Cast action failed: %s" % e, None
        time.sleep(0.6)
        try:
            CAST_STATE["status"] = _cast_status_dict(cc)
            CAST_STATE["status_updated"] = time.time()
        except Exception:
            _cast_drop_conn()
        return True, "", {"status": CAST_STATE["status"]}


def _cast_prediscover():
    """Warm the device cache shortly after startup so the tab is fast."""
    time.sleep(5)
    try:
        _cast_discover()
    except Exception:
        pass


# ---------------- Push to Talk (POST /api/cast/announce) ----------------
# The browser records a short voice clip (webm/opus) while the button is
# held, uploads it here on release, and the Pi plays it on the selected
# Cast device. The speaker fetches the file from the Pi over the LAN, so
# the playback URL uses the Pi's LAN address, not localhost.
def _lan_ip():
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect(("8.8.8.8", 80))
            return s.getsockname()[0]
        finally:
            s.close()
    except Exception:
        return str(LOCAL_CONFIG.get("lan_ip_fallback") or _PI_IP or "127.0.0.1")


LAN_IP = _lan_ip()
# Legacy shared file, still served for a bare /cast-announce.mp3 (or
# the old ?t=<epoch> form). New announcements each get a unique
# announce-<token>.mp3 and the speaker is handed that token: with a
# single shared file, a second announcement could replace the audio
# after play_media but before the speaker fetched the first one.
ANNOUNCE_FILE = HERE / "announce.mp3"
_ANNOUNCE_LOCK = threading.Lock()  # serialize transcode + play_media
ANNOUNCE_MAX_BYTES = 5 * 1024 * 1024
_ANNOUNCE_TOKEN_RE = re.compile(r"^[0-9a-f]{32}$")


def _announce_path(token):
    return HERE / ("announce-%s.mp3" % token)


def _announce_prune(keep):
    """Delete old per-announcement files, never `keep` and never a
    young file a speaker may still be about to fetch (fetch can lag
    play_media by minutes on a slow receiver). Age is the primary
    bound; the count cap only trims files already 10+ minutes old."""
    try:
        files = sorted(HERE.glob("announce-*.mp3"),
                       key=lambda q: q.stat().st_mtime)
    except OSError:
        return
    now = time.time()
    for i, q in enumerate(files):
        if q == keep:
            continue
        try:
            age = now - q.stat().st_mtime
        except OSError:
            continue
        if age > 3600 or (age > 600 and i < len(files) - 20):
            try:
                q.unlink()
            except OSError:
                pass
    try:
        uploads = list(HERE.glob("announce-upload-*.webm"))
    except OSError:
        uploads = []
    for q in uploads:
        try:
            if now - q.stat().st_mtime > 3600:
                q.unlink()
        except OSError:
            pass


def _cast_announce_waiter(cc, duration):
    """Stay connected while an announcement plays, then disconnect.

    The Default Media Receiver ends the media session when its sender
    disconnects, so an immediate disconnect cuts the clip off. This
    runs in the background: it waits for the clip to finish (or a
    cap), then closes the connection.
    """
    try:
        # Give the clip time to start before trusting an IDLE reading.
        time.sleep(2.0)
        wait_s = (duration or 10.0) + 3.0
        deadline = time.time() + min(wait_s, 60.0)
        mc = cc.media_controller
        while time.time() < deadline:
            try:
                mc.update_status()
                time.sleep(0.5)
                st = mc.status
                if st is not None and st.player_state == "IDLE":
                    break
            except Exception:
                break
            time.sleep(0.5)
    finally:
        try:
            cc.disconnect()
        except Exception:
            pass


def _cast_play_announce(token):
    """Play one announcement file (by token) on the Cast device.

    The file is always MP3: the browser records webm/opus, which the
    Cast receiver would not play, so the upload is transcoded with
    ffmpeg first. Returns (ok, error, data). A fresh Cast connection
    is made per call, matching the rest of the Cast code. The
    connection is handed to a background thread that disconnects once
    the clip finishes, because disconnecting right away ends the
    playback.
    """
    with CAST_LOCK:
        if not CAST_AVAILABLE:
            return False, "Cast control is not installed on the Pi.", None
        cc, err = _cast_get_selected()
        if cc is None:
            return False, err, None
        try:
            url = "http://%s:%d/cast-announce.mp3?t=%s" % (
                LAN_IP, PORT, token)
            mc = cc.media_controller
            mc.play_media(url, "audio/mpeg", title="Bridge announcement")
            time.sleep(1.0)
            try:
                CAST_STATE["status"] = _cast_status_dict(cc)
                CAST_STATE["status_updated"] = time.time()
            except Exception:
                pass
            dur = None
            try:
                m = (CAST_STATE["status"].get("media") or {})
                dur = m.get("duration")
            except Exception:
                dur = None
            threading.Thread(target=_cast_announce_waiter, args=(cc, dur), daemon=True).start()
            return True, "", {"status": CAST_STATE["status"]}
        except Exception as e:
            try:
                cc.disconnect()
            except Exception:
                pass
            return False, "Could not play announcement: %s" % e, None


def refresh():
    data = {}
    try:
        for key, expr in QUERIES.items():
            data[key] = scalar(prom_query(expr))
        for key, expr in LABEL_QUERIES.items():
            data[key] = labeled(prom_query(expr))
        data["alerts"] = firing_alerts()
        data["alerts_unknown"] = data["alerts"] is None
        if data["alerts_unknown"]:
            data["alerts_error"] = ("Prometheus alerts check failed; "
                                    "alert state unknown, not all-clear")
        data["containers"] = docker_status()
        data["peers"] = tailnet()
        data["ok"] = True
        err = None
    except Exception as e:
        err = str(e)
        data["ok"] = False
    try:
        data["fing"] = fing_devices()
    except Exception:
        data["fing"] = {"ok": False, "error": "Fing API unreachable",
                        "total": 0, "up": 0, "down": 0, "devices": []}
    data["fing"]["agent"] = fing_agent_status()
    data["fing"]["fetched_at"] = FING_CACHE["updated"]
    with LOCK:
        CACHE["data"] = data
        CACHE["updated"] = time.time()
        CACHE["error"] = err


# ---------------- Pi Admin (POST /api/admin) ----------------
# Fixed server-side command lists only. No user-supplied text ever
# reaches a shell. Every action runs with a timeout and returns
# (ok, message). The Bridge runs as r2-d2 with no sudo, so anything
# needing root (reboot) fails gracefully with instructions instead
# of pretending it worked.
REBOOT_SUDOERS = (
    "Reboot needs a one-time sudoers rule on the Pi.\n"
    "Run this once as r2-d2 (it will ask for the r2-d2 password):\n"
    "  echo 'r2-d2 ALL=(ALL) NOPASSWD: /sbin/reboot, /usr/bin/systemctl reboot' "
    "| sudo tee /etc/sudoers.d/r2d2-reboot\n"
    "  sudo visudo -cf /etc/sudoers.d/r2d2-reboot\n"
    "Then this button will work."
)

COMPOSE_FILE = "/home/r2-d2/internet-monitoring/docker-compose.yml"
RESTARTABLE_CONTAINERS = {
    "grafana": "internet-monitoring-grafana-1",
    "prometheus": "internet-monitoring-prometheus-1",
    "nodeexp": "internet-monitoring-nodeexp-1",
    "ping": "internet-monitoring-ping-1",
    "speedtest": "internet-monitoring-speedtest-1",
    "pihole-exporter": "pihole-exporter",
    "fing": "FingAgent",
}


def _cmd(cmd, timeout=60):
    """Run a fixed command list; return (ok, combined output)."""
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        text = (out.stdout + out.stderr).strip()
        return out.returncode == 0, text or ("exit %d" % out.returncode)
    except subprocess.TimeoutExpired:
        return False, "timed out after %ds" % timeout
    except Exception as e:
        return False, str(e)


def _pihole_toggle(enable):
    verb = "enable" if enable else "disable"
    ok, out = _cmd(["docker", "exec", "pihole", "pihole", verb], timeout=30)
    if not ok:
        return False, out
    _, st = _cmd(["docker", "exec", "pihole", "pihole", "status"], timeout=30)
    if "blocking is enabled" in st:
        state = "enabled"
    elif "blocking is disabled" in st:
        state = "disabled"
    else:
        state = "unknown"
    return True, out + "\nBlocking is now " + state + "."


def _container_restart(name):
    ok, out = _cmd(["docker", "restart", name], timeout=60)
    if not ok:
        return False, out
    time.sleep(2)
    _, st = _cmd(["docker", "inspect", "-f", "{{.State.Status}}", name], timeout=15)
    state = st.strip()
    if state == "running":
        return True, out + "\nContainer is running again."
    return False, out + "\nContainer state after restart: " + (state or "unknown")


def _stack_restart():
    ok, out = _cmd(["docker", "compose", "-f", COMPOSE_FILE, "restart"], timeout=120)
    msgs = [out]
    ok2, out2 = _cmd(["docker", "restart", "pihole-exporter", "FingAgent"], timeout=60)
    msgs.append(out2)
    return ok and ok2, "\n".join(msgs)


def _bridge_restart():
    # Delayed so this HTTP response is flushed before restart.sh kills us.
    try:
        subprocess.Popen(
            ["bash", "-c", "sleep 3; exec /home/r2-d2/network-dashboard/restart.sh"],
            start_new_session=True,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return True, "Bridge restarting — the page will reconnect in a few seconds."
    except Exception as e:
        return False, str(e)


def _bridge_log_clear():
    try:
        (HERE / "app.log").open("w").close()
        return True, "Bridge log cleared."
    except Exception as e:
        return False, str(e)


def _pi_reboot():
    ok, out = _cmd(["sudo", "-n", "/sbin/reboot"], timeout=15)
    if ok:
        return True, "Reboot command accepted — the Pi is rebooting."
    return False, "Reboot needs sudo, which this Bridge does not have.\n" + REBOOT_SUDOERS


ADMIN_ACTIONS = {
    "pihole_flush": lambda: _cmd(["docker", "exec", "pihole", "pihole", "-f"], timeout=60),
    "pihole_gravity": lambda: _cmd(["docker", "exec", "pihole", "pihole", "-g"], timeout=300),
    "pihole_disable": lambda: _pihole_toggle(False),
    "pihole_enable": lambda: _pihole_toggle(True),
    "pihole_restart": lambda: _container_restart("pihole"),
    "stack_restart": _stack_restart,
    "bridge_restart": _bridge_restart,
    "bridge_log_clear": _bridge_log_clear,
    "pi_reboot": _pi_reboot,
}
for _key, _cname in RESTARTABLE_CONTAINERS.items():
    ADMIN_ACTIONS["restart_" + _key] = (lambda cname=_cname: _container_restart(cname))


def refresher():
    while True:
        refresh()
        time.sleep(REFRESH_SECONDS)


# --- Passkey (WebAuthn) login (2026-12-14) -------------------------------
# Dashboard/APIs on HTTPS require a passkey session. Localhost is exempt
# (Pi scripts, Vader over SSH) and a bearer backdoor token in
# auth_backdoor_token (0600) is accepted for API access. Credentials in
# auth_credentials.json (0600); sessions hashed in auth_sessions.json.
import base64 as _b64
import hashlib as _hashlib
import hmac as _hmac
import os as _os
import secrets as _secrets
import struct as _struct

AUTH_CRED_FILE = HERE / "auth_credentials.json"
AUTH_SESSION_FILE = HERE / "auth_sessions.json"
AUTH_BACKDOOR_FILE = HERE / "auth_backdoor_token"
AUTH_RP_IDS = ("bridge.empire", "bridge.deathstar.core")
AUTH_SESSION_DAYS = 30
AUTH_STEPUP_SECONDS = 300
_AUTH_LOCK = threading.Lock()
_AUTH_CHALLENGES = {}  # id -> (challenge bytes, expiry, purpose)
_AUTH_CHALLENGE_MAX = 128  # B-033 pre-auth DoS cap


class _AuthChallengeLimit(Exception):
    """Too many outstanding pre-auth challenges; answer 429."""


def _b64u_enc(raw):
    return _b64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def _b64u_dec(s):
    return _b64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def _auth_load(path, default):
    try:
        data = json.loads(path.read_text())
    except Exception:
        return default
    return data if isinstance(data, type(default)) else default


def _auth_save(path, data):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data))
    _os.chmod(tmp, 0o600)
    tmp.replace(path)
    _os.chmod(path, 0o600)


class _AuthCredentialError(Exception):
    """Credential store exists but cannot be trusted; fail closed."""


def _auth_credentials():
    """Enrolled passkey credentials.

    A genuinely missing file (or a valid empty list, i.e. an explicit
    reset) is first-run and returns []. Anything else that cannot be
    trusted -- unreadable, empty/truncated file (_auth_save never
    writes one), corrupt JSON, wrong shape, malformed entries --
    raises _AuthCredentialError instead of looking like first-run,
    so enrollment stays closed and the store is never overwritten.
    """
    try:
        raw = AUTH_CRED_FILE.read_text()
    except FileNotFoundError:
        return []
    except OSError as e:
        raise _AuthCredentialError("credential store unreadable") from e
    try:
        creds = json.loads(raw)
    except ValueError as e:
        raise _AuthCredentialError("credential store corrupt") from e
    if not isinstance(creds, list) or any(
            not isinstance(c, dict)
            or not isinstance(c.get("id"), str) or not c["id"]
            or not isinstance(c.get("public_key_pem"), str)
            or not c["public_key_pem"]
            for c in creds):
        raise _AuthCredentialError("credential store corrupt")
    return creds


def _auth_backdoor_ok(header):
    if not header or not isinstance(header, str) \
            or not header.startswith("Bearer "):
        return False
    try:
        token = AUTH_BACKDOOR_FILE.read_text().strip()
    except Exception:
        return False
    if not token:
        return False
    try:
        # B-033: compare_digest on str raises TypeError for
        # non-ASCII header values, crashing the handler instead
        # of a clean 401. Compare bytes; any oddity is just False.
        return _hmac.compare_digest(
            header[7:].strip().encode("utf-8", "surrogatepass"),
            token.encode("utf-8"))
    except Exception:
        return False


def _auth_session(cookie_header):
    if not cookie_header:
        return None
    token = None
    for part in cookie_header.split(";"):
        part = part.strip()
        if part.startswith("bridge_session="):
            token = part.split("=", 1)[1]
    if not token:
        return None
    digest = _hashlib.sha256(token.encode()).hexdigest()
    with _AUTH_LOCK:
        sessions = _auth_load(AUTH_SESSION_FILE, {})
        sess = sessions.get(digest)
        if not sess or sess.get("expires", 0) < time.time():
            if sess:
                sessions.pop(digest, None)
                _auth_save(AUTH_SESSION_FILE, sessions)
            return None
        sess["_digest"] = digest
        return sess


def _auth_new_session():
    token = _secrets.token_urlsafe(32)
    digest = _hashlib.sha256(token.encode()).hexdigest()
    now = time.time()
    with _AUTH_LOCK:
        sessions = _auth_load(AUTH_SESSION_FILE, {})
        sessions = {k: v for k, v in sessions.items()
                    if v.get("expires", 0) > now}
        sessions[digest] = {"created": now, "last_uv": now,
                            "expires": now + AUTH_SESSION_DAYS * 86400}
        _auth_save(AUTH_SESSION_FILE, sessions)
    return token


def _auth_touch_uv(sess):
    with _AUTH_LOCK:
        sessions = _auth_load(AUTH_SESSION_FILE, {})
        if sess["_digest"] in sessions:
            sessions[sess["_digest"]]["last_uv"] = time.time()
            _auth_save(AUTH_SESSION_FILE, sessions)


def _cbor_decode(data, pos=0):
    """Minimal CBOR decoder: ints, bytes, text, arrays, maps, bool/null."""
    if pos >= len(data):
        raise ValueError("cbor eof")
    ib = data[pos]
    pos += 1
    major, ai = ib >> 5, ib & 0x1F
    if ai < 24:
        val = ai
    elif ai == 24:
        val = data[pos]; pos += 1
    elif ai == 25:
        val = _struct.unpack(">H", data[pos:pos + 2])[0]; pos += 2
    elif ai == 26:
        val = _struct.unpack(">I", data[pos:pos + 4])[0]; pos += 4
    elif ai == 27:
        val = _struct.unpack(">Q", data[pos:pos + 8])[0]; pos += 8
    else:
        raise ValueError("cbor indefinite/reserved")
    if major == 0:
        return val, pos
    if major == 1:
        return -1 - val, pos
    if major == 2:
        return data[pos:pos + val], pos + val
    if major == 3:
        return data[pos:pos + val].decode(), pos + val
    if major == 4:
        out = []
        for _ in range(val):
            item, pos = _cbor_decode(data, pos)
            out.append(item)
        return out, pos
    if major == 5:
        out = {}
        for _ in range(val):
            k, pos = _cbor_decode(data, pos)
            v, pos = _cbor_decode(data, pos)
            out[k] = v
        return out, pos
    if major == 7:
        if ai == 20:
            return False, pos
        if ai == 21:
            return True, pos
        if ai == 22:
            return None, pos
    raise ValueError("cbor unsupported major %d" % major)


def _cose_public_key(cose):
    from cryptography.hazmat.primitives.asymmetric import ec, rsa, ed25519
    alg = cose.get(3)
    if alg == -7:  # ES256
        x = int.from_bytes(cose[-2], "big")
        y = int.from_bytes(cose[-3], "big")
        return ec.EllipticCurvePublicNumbers(x, y, ec.SECP256R1()).public_key()
    if alg == -257:  # RS256
        n = int.from_bytes(cose[-1], "big")
        e = int.from_bytes(cose[-2], "big")
        return rsa.RSAPublicNumbers(e, n).public_key()
    if alg == -8:  # EdDSA
        return ed25519.Ed25519PublicKey.from_public_bytes(cose[-2])
    raise ValueError("unsupported COSE alg %r" % alg)


def _auth_verify_signature(pubkey, alg, signature, signed):
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import ec, padding
    if alg == -7:
        pubkey.verify(signature, signed, ec.ECDSA(hashes.SHA256()))
    elif alg == -257:
        pubkey.verify(signature, signed, padding.PKCS1v15(), hashes.SHA256())
    elif alg == -8:
        pubkey.verify(signature, signed)
    else:
        raise ValueError("unsupported alg")


def _auth_parse_client_data(raw, expect_type, challenge, rp_id):
    cd = json.loads(raw.decode())
    if cd.get("type") != expect_type:
        raise ValueError("clientData type")
    if _b64u_dec(cd.get("challenge", "")) != challenge:
        raise ValueError("challenge mismatch")
    origin = cd.get("origin", "")
    allowed = {"https://%s:8443" % r for r in AUTH_RP_IDS}
    if origin not in allowed or not origin.startswith("https://%s:" % rp_id):
        raise ValueError("origin mismatch")
    return cd


def _auth_parse_auth_data(auth_data, rp_id):
    if len(auth_data) < 37:
        raise ValueError("authData short")
    if auth_data[:32] != _hashlib.sha256(rp_id.encode()).digest():
        raise ValueError("rpIdHash mismatch")
    flags = auth_data[32]
    if not (flags & 0x01):
        raise ValueError("user presence missing")
    if not (flags & 0x04):
        raise ValueError("user verification missing")
    counter = _struct.unpack(">I", auth_data[33:37])[0]
    return flags, counter


FAVICON_SVG = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><defs><radialGradient id="g" cx="38%" cy="30%" r="80%"><stop offset="0" stop-color="#c9ccd4"/><stop offset=".5" stop-color="#666c78"/><stop offset="1" stop-color="#111418"/></radialGradient></defs><circle cx="32" cy="32" r="29" fill="url(#g)"/><rect x="3" y="30" width="58" height="4" fill="#090a0c"/><circle cx="43" cy="23" r="8" fill="#15171c" stroke="#8a8f98"/><circle cx="43" cy="23" r="2.6" fill="#ff2e3f"/></svg>"""

LOGIN_PAGE = """<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Death Star Bridge - Sign in</title><link rel="icon" type="image/svg+xml" href="/favicon.svg"><meta name="theme-color" content="#000000">
<style>body{font-family:system-ui,sans-serif;background:#000000;color:#ffffff;font-family:"Segoe UI",system-ui,sans-serif;
display:flex;min-height:100vh;align-items:center;justify-content:center;margin:0}
.card{background:#000000;border:1px solid #8f1220;box-shadow:0 8px 16px rgba(0,0,0,.42);padding:2rem;border-radius:8px;max-width:340px;width:90%;
text-align:center}button{background:#c8102e;color:#fff;border:0;padding:.8rem 1.4rem;
border-radius:4px;font-size:1rem;cursor:pointer;width:100%;margin-top:.6rem}
#msg{color:#f0a35e;min-height:1.2em;font-size:.9rem}</style></head><body>
<div class="card"><h1>Death Star Bridge</h1><p>Sign in with your passkey.</p>
<button id="login">Sign in with passkey</button>
<button id="enroll" style="display:none;background:#000000;border:1px solid #8f1220;color:#ffb3b8">Enroll this device</button>
<p id="msg"></p></div><script>
const b64u=s=>Uint8Array.from(atob(s.replace(/-/g,'+').replace(/_/g,'/')+
'='.repeat((4-s.length%4)%4)),c=>c.charCodeAt(0));
const enc=b=>btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\\+/g,'-')
.replace(/\\//g,'_').replace(/=+$/,'');
const msg=t=>document.getElementById('msg').textContent=t;
async function post(u,b){const r=await fetch(u,{method:'POST',
headers:{'Content-Type':'application/json'},body:JSON.stringify(b||{})});
const j=await r.json().catch(()=>({}));if(!r.ok)throw new Error(j.error||r.status);return j;}
async function enroll(){try{msg('Follow your device prompt...');
const o=await post('/auth/register/options');
o.publicKey.challenge=b64u(o.publicKey.challenge);
o.publicKey.user.id=b64u(o.publicKey.user.id);
o.publicKey.excludeCredentials=(o.publicKey.excludeCredentials||[])
.map(c=>({type:c.type,id:b64u(c.id)}));
const cred=await navigator.credentials.create({publicKey:o.publicKey});
await post('/auth/register/verify',{challenge_id:o.challenge_id,
id:cred.id,response:{clientDataJSON:enc(cred.response.clientDataJSON),
attestationObject:enc(cred.response.attestationObject)}});
msg('Enrolled. Signing you in...');await login();
}catch(e){msg('Enroll failed: '+e.message);}}
async function login(){try{msg('Follow your device prompt...');
const o=await post('/auth/login/options');
o.publicKey.challenge=b64u(o.publicKey.challenge);
o.publicKey.allowCredentials=(o.publicKey.allowCredentials||[])
.map(c=>({type:c.type,id:b64u(c.id)}));
const cred=await navigator.credentials.get({publicKey:o.publicKey});
await post('/auth/login/verify',{challenge_id:o.challenge_id,id:cred.id,
response:{clientDataJSON:enc(cred.response.clientDataJSON),
authenticatorData:enc(cred.response.authenticatorData),
signature:enc(cred.response.signature)}});
location.href='/';
}catch(e){msg('Sign-in failed: '+e.message);}}
document.getElementById('login').onclick=login;
document.getElementById('enroll').onclick=enroll;
fetch('/auth/status').then(r=>r.json()).then(s=>{
if(s.can_enroll)document.getElementById('enroll').style.display='block';
if(!s.enrolled)msg('No passkey enrolled yet. Enroll this device first.');
}).catch(()=>{});
if(!window.PublicKeyCredential)msg('This browser does not support passkeys.');
</script></body></html>"""


class Handler(BaseHTTPRequestHandler):
    # B-033: bound slow/stalled request reads (pre-auth included).
    # Socket timeouts bound blocking reads/writes, not handler
    # compute time, so long gatekeeper actions still complete.
    timeout = 30

    def log_message(self, *args):
        if "cast-announce" in (self.path or ""):
            print("ANNOUNCE-FETCH", self.client_address, self.command, self.path, flush=True)

    def _send(self, body, ctype):
        raw = body.encode() if isinstance(body, str) else body
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        self.wfile.write(raw)


    def _lan_http_blocked(self):
        # Plain HTTP (8080) is LAN-facing only so Cast devices can fetch
        # the announcement MP3; everything else on it is localhost-only.
        # The Bridge UI and APIs stay HTTPS-only on 8443 (2026-12-14).
        if self.server.server_address[1] != PORT:
            return False
        if self.client_address[0] in ("127.0.0.1", "::1"):
            return False
        if self.command == "GET" and self.path.startswith("/cast-announce.mp3"):
            return False
        self.send_response(403)
        self.end_headers()
        return True

    # --- passkey auth ---
    def _is_localhost(self):
        return self.client_address[0] in ("127.0.0.1", "::1")

    def _rp_id(self):
        host = (self.headers.get("Host") or "").split(":")[0].lower()
        return host if host in AUTH_RP_IDS else "bridge.empire"

    def _auth_state(self):
        """('local'|'backdoor'|'session'|None, session-or-None)"""
        if self._is_localhost():
            return "local", None
        if _auth_backdoor_ok(self.headers.get("Authorization")):
            return "backdoor", None
        sess = _auth_session(self.headers.get("Cookie"))
        if sess:
            return "session", sess
        return None, None

    def _send_json(self, obj, code=200, cookie=None):
        raw = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        if cookie:
            self.send_header("Set-Cookie", cookie)
        self.end_headers()
        self.wfile.write(raw)

    def _read_json(self, limit=65536):
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length <= 0 or length > limit:
            raise ValueError("bad request size")
        return json.loads(self.rfile.read(length).decode())

    def _new_challenge(self, purpose):
        challenge = _secrets.token_bytes(32)
        cid = _secrets.token_urlsafe(16)
        with _AUTH_LOCK:
            now = time.time()
            for k in [k for k, v in _AUTH_CHALLENGES.items() if v[1] < now]:
                _AUTH_CHALLENGES.pop(k, None)
            if len(_AUTH_CHALLENGES) >= _AUTH_CHALLENGE_MAX:
                raise _AuthChallengeLimit(
                    "too many outstanding sign-in challenges; "
                    "try again shortly")
            _AUTH_CHALLENGES[cid] = (challenge, now + 300, purpose)
        return cid, challenge

    def _take_challenge(self, cid, purpose):
        with _AUTH_LOCK:
            entry = _AUTH_CHALLENGES.pop(cid, None)
        if not entry or entry[1] < time.time() or entry[2] != purpose:
            raise ValueError("challenge expired; try again")
        return entry[0]

    def _can_enroll(self, state):
        try:
            creds = _auth_credentials()
        except _AuthCredentialError:
            # Fail closed for everyone: enrolling over an unreadable/
            # corrupt store would destroy the existing credentials.
            return False
        if state in ("local", "backdoor", "session") or not creds:
            return True
        # Vader-opened enrollment window: file holds an expiry epoch.
        try:
            return float(open(HERE / "auth_enroll_until").read().strip()) > time.time()
        except Exception:
            return False

    def _handle_auth(self):
        """Handle /login and /auth/*; return True if handled."""
        path = self.path.split("?")[0]
        state, sess = self._auth_state()
        try:
            if self.command == "GET" and path == "/login":
                if state:
                    self.send_response(302)
                    self.send_header("Location", "/")
                    self.end_headers()
                else:
                    self._send(LOGIN_PAGE, "text/html; charset=utf-8")
                return True
            if self.command == "GET" and path == "/auth/status":
                try:
                    enrolled = bool(_auth_credentials())
                    store_ok = True
                except _AuthCredentialError:
                    # Never advertise first-run enrollment on a bad store.
                    enrolled, store_ok = True, False
                self._send_json({
                    "enrolled": enrolled,
                    "authenticated": bool(state),
                    "can_enroll": self._can_enroll(state),
                    "credential_store_ok": store_ok})
                return True
            if self.command != "POST" or not path.startswith("/auth/"):
                return False
            rp_id = self._rp_id()
            if path == "/auth/logout":
                if sess:
                    with _AUTH_LOCK:
                        sessions = _auth_load(AUTH_SESSION_FILE, {})
                        sessions.pop(sess["_digest"], None)
                        _auth_save(AUTH_SESSION_FILE, sessions)
                self._send_json({"ok": True}, cookie=(
                    "bridge_session=; Path=/; Max-Age=0; HttpOnly; Secure; "
                    "SameSite=Strict"))
                return True
            if path == "/auth/register/options":
                if not self._can_enroll(state):
                    self._send_json({"error": "enrollment is closed; sign in first"}, 403)
                    return True
                cid, challenge = self._new_challenge("register")
                exclude = [{"type": "public-key", "id": c["id"]}
                           for c in _auth_credentials() if c.get("rp_id") == rp_id]
                self._send_json({"challenge_id": cid, "publicKey": {
                    "challenge": _b64u_enc(challenge),
                    "rp": {"id": rp_id, "name": "Death Star Bridge"},
                    "user": {"id": _b64u_enc(b"daniel-bridge-user"),
                             "name": "daniel", "displayName": "Daniel"},
                    "pubKeyCredParams": [{"type": "public-key", "alg": -7},
                                         {"type": "public-key", "alg": -257},
                                         {"type": "public-key", "alg": -8}],
                    "authenticatorSelection": {
                        "residentKey": "preferred",
                        "userVerification": "required"},
                    "attestation": "none",
                    "excludeCredentials": exclude,
                    "timeout": 120000}})
                return True
            if path == "/auth/register/verify":
                if not self._can_enroll(state):
                    self._send_json({"error": "enrollment is closed; sign in first"}, 403)
                    return True
                body = self._read_json()
                challenge = self._take_challenge(body.get("challenge_id"), "register")
                resp = body["response"]
                client_raw = _b64u_dec(resp["clientDataJSON"])
                _auth_parse_client_data(client_raw, "webauthn.create",
                                        challenge, rp_id)
                att, _ = _cbor_decode(_b64u_dec(resp["attestationObject"]))
                auth_data = att["authData"]
                flags, counter = _auth_parse_auth_data(auth_data, rp_id)
                if not (flags & 0x40):
                    raise ValueError("attested credential data missing")
                cred_len = _struct.unpack(">H", auth_data[53:55])[0]
                cred_id = auth_data[55:55 + cred_len]
                cose, _ = _cbor_decode(auth_data, 55 + cred_len)
                pubkey = _cose_public_key(cose)  # validates key parses
                from cryptography.hazmat.primitives import serialization
                pem = pubkey.public_bytes(
                    serialization.Encoding.PEM,
                    serialization.PublicFormat.SubjectPublicKeyInfo).decode()
                cred = {"id": _b64u_enc(cred_id), "rp_id": rp_id,
                        "alg": cose.get(3), "public_key_pem": pem,
                        "counter": counter, "created": time.time()}
                with _AUTH_LOCK:
                    # Re-check under the lock: the store may have been
                    # enrolled (or become unreadable) since the check
                    # at the top, and first-run enrollment must not
                    # race a second unauthenticated enrollment in.
                    denied = not self._can_enroll(state)
                    if not denied:
                        creds = [c for c in _auth_credentials()
                                 if c["id"] != cred["id"]]
                        creds.append(cred)
                        _auth_save(AUTH_CRED_FILE, creds)
                if denied:
                    self._send_json(
                        {"error": "enrollment is closed; sign in first"}, 403)
                    return True
                self._send_json({"ok": True})
                return True
            if path == "/auth/login/options":
                cid, challenge = self._new_challenge("login")
                allow = [{"type": "public-key", "id": c["id"]}
                         for c in _auth_credentials() if c.get("rp_id") == rp_id]
                self._send_json({"challenge_id": cid, "publicKey": {
                    "challenge": _b64u_enc(challenge),
                    "rpId": rp_id,
                    "allowCredentials": allow,
                    "userVerification": "required",
                    "timeout": 120000}})
                return True
            if path == "/auth/login/verify":
                body = self._read_json()
                challenge = self._take_challenge(body.get("challenge_id"), "login")
                cred_id = body.get("id", "")
                cred = next((c for c in _auth_credentials()
                             if c["id"] == cred_id and c.get("rp_id") == rp_id),
                            None)
                if not cred:
                    raise ValueError("unknown credential")
                resp = body["response"]
                client_raw = _b64u_dec(resp["clientDataJSON"])
                _auth_parse_client_data(client_raw, "webauthn.get",
                                        challenge, rp_id)
                auth_data = _b64u_dec(resp["authenticatorData"])
                flags, counter = _auth_parse_auth_data(auth_data, rp_id)
                from cryptography.hazmat.primitives import serialization
                pubkey = serialization.load_pem_public_key(
                    cred["public_key_pem"].encode())
                signed = auth_data + _hashlib.sha256(client_raw).digest()
                _auth_verify_signature(pubkey, cred["alg"],
                                       _b64u_dec(resp["signature"]), signed)
                if counter and cred.get("counter") and counter <= cred["counter"]:
                    raise ValueError("sign counter did not increase")
                with _AUTH_LOCK:
                    creds = _auth_credentials()
                    for c in creds:
                        if c["id"] == cred_id:
                            c["counter"] = counter
                    _auth_save(AUTH_CRED_FILE, creds)
                if state == "session" and sess:
                    _auth_touch_uv(sess)  # step-up refresh
                    self._send_json({"ok": True, "step_up": True})
                else:
                    token = _auth_new_session()
                    self._send_json({"ok": True}, cookie=(
                        "bridge_session=%s; Path=/; Max-Age=%d; HttpOnly; "
                        "Secure; SameSite=Strict"
                        % (token, AUTH_SESSION_DAYS * 86400)))
                return True
            self._send_json({"error": "unknown auth route"}, 404)
            return True
        except _AuthChallengeLimit as e:
            self._send_json({"error": str(e)}, 429)
            return True
        except Exception as e:
            self._send_json({"error": str(e)}, 400)
            return True

    def _auth_gate(self):
        """True if request may proceed to normal routes."""
        if self._handle_auth():
            return False
        path = self.path.split("?")[0]
        if path.startswith("/cast-announce.mp3"):
            return True
        state, sess = self._auth_state()
        if state in ("local", "backdoor"):
            return True
        if state == "session":
            # Passkey session is enough (2026-12-14): the 5-minute step-up
            # prompt was swallowed by the browser after confirm dialogs.
            return True
        if self.command == "GET" and path in ("/", "/index.html"):
            self.send_response(302)
            self.send_header("Location", "/login")
            self.end_headers()
        else:
            self._send_json({"ok": False, "error": "sign in required"}, 401)
        return False

    def do_POST(self):
        if self._lan_http_blocked():
            return
        if not self._auth_gate():
            return
        if self.path == "/api/reactor":
            # Reactor Core terminal. Auth already enforced by
            # _auth_gate above, same as every other API. Commands are
            # fixed read-only actions in reactor.py; free text chats
            # with the local Ollama model. Browser never talks to
            # Ollama directly.
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            if length <= 0 or length > 16384:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            try:
                body = json.loads(self.rfile.read(length).decode())
            except Exception:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            if not isinstance(body, dict):
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            with LOCK:
                ctx = {"peers": CACHE["data"].get("peers") or [],
                       "fing": CACHE["data"].get("fing") or {}}
            out = reactor.handle(body.get("message"),
                                 body.get("history"), ctx)
            self._send(json.dumps(out), "application/json")
            return
        if self.path == "/api/eye/session":
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            body = {}
            if 0 < length <= 4096:
                try:
                    body = json.loads(self.rfile.read(length).decode())
                except Exception:
                    body = {}
            action = body.get("action") if isinstance(body, dict) else None
            if action == "start":
                eye.touch("start"); out = {"ok": True, "active": True}
            elif action == "heartbeat":
                eye.touch("heartbeat"); out = {"ok": True, "active": True}
            elif action == "end":
                out = eye.end_session(str(body.get("reason") or "exit")[:40])
            else:
                out = {"ok": False, "error": "unknown action"}
            self._send(json.dumps(out), "application/json")
            return
        if self.path in ("/api/eye/detect", "/api/eye/describe"):
            # The Eye: camera frames from the viewing device, processed
            # in memory on the Pi, never stored. Auth via _auth_gate.
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            if length <= 0 or length > 3000000:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            ctype = (self.headers.get("Content-Type") or "").lower()
            if self.path == "/api/eye/detect" and ctype.startswith("image/"):
                # Binary JPEG frame: avoids base64/JSON overhead.
                out = eye.detect(self.rfile.read(length))
                self._send(json.dumps(out), "application/json")
                return
            try:
                body = json.loads(self.rfile.read(length).decode())
            except Exception:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            if not isinstance(body, dict):
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            if self.path == "/api/eye/detect":
                out = eye.detect(body.get("image"))
            else:
                out = eye.describe(body.get("image"), body.get("label"),
                                   body.get("confidence"))
            self._send(json.dumps(out), "application/json")
            return
        if self.path == "/api/cleanup":
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            if length <= 0 or length > 4096:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            try:
                body = json.loads(self.rfile.read(length).decode())
            except Exception:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            if not isinstance(body, dict):
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            out = cleanup.clean(body.get("category"), dry_run=body.get("dry_run") is True)
            self._send(json.dumps(out), "application/json")
            return
        if self.path == "/api/gatekeeper/action":
            # Gatekeeper cleanup/command/update. Auth already enforced
            # by _auth_gate above, same as /api/cleanup; the action
            # allowlist lives in gatekeeper_tab and again on
            # gatekeeper itself.
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            if length <= 0 or length > 4096:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            try:
                body = json.loads(self.rfile.read(length).decode())
            except Exception:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            if not isinstance(body, dict):
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            out = gatekeeper_tab.action(body.get("action"),
                                        body.get("category"),
                                        dry_run=body.get("dry_run") is True)
            self._send(json.dumps(out), "application/json")
            return
        if self.path == "/api/gatekeeper/enroll":
            # Enrolled unlock-device allowlist proxy. Auth already
            # enforced by _auth_gate above; action/IP/label allowlist
            # validation lives in gatekeeper_tab (and again on
            # gatekeeper itself). Token never leaves the Bridge.
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            if length <= 0 or length > 4096:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            try:
                body = json.loads(self.rfile.read(length).decode())
            except Exception:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            if not isinstance(body, dict):
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            out = gatekeeper_tab.enroll_action(body.get("action"),
                                               body.get("ip"),
                                               body.get("label"))
            if isinstance(out, dict) and out.get("ok") is True \
                    and command_tab is not None:
                command_tab.invalidate()
            self._send(json.dumps(out), "application/json")
            return
        if self.path == "/api/versions/refresh":
            started = versions_tab.start_refresh()
            self._send(json.dumps({"ok": True, "checking": True, "started": started}),
                       "application/json")
            return
        if self.path == "/api/fing":
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            if length <= 0 or length > 4096:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            try:
                body = json.loads(self.rfile.read(length).decode())
            except Exception:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            action = body.get("action") if isinstance(body, dict) else None
            mac = body.get("mac") if isinstance(body, dict) else None
            fn = FING_ACTIONS.get(action) if isinstance(action, str) else None
            if fn is None:
                self._send(json.dumps({"ok": False, "error": "unknown action"}), "application/json")
                return
            try:
                ok, output = fn(mac)
            except Exception as e:
                ok, output = False, str(e)
            self._send(json.dumps({"ok": ok, "action": action,
                                   "output": str(output or "")[-2000:]}),
                       "application/json")
            return
        if self.path == "/api/cast/announce":
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            if length <= 0 or length > ANNOUNCE_MAX_BYTES:
                self._send(json.dumps({"ok": False, "error": "audio too large or empty (max 5 MB)"}), "application/json")
                return
            ctype = (self.headers.get("Content-Type") or "").split(";")[0].strip()
            if not ctype.startswith("audio/"):
                self._send(json.dumps({"ok": False, "error": "expected an audio recording"}), "application/json")
                return
            try:
                data = self.rfile.read(length)
            except Exception:
                self._send(json.dumps({"ok": False, "error": "could not read audio"}), "application/json")
                return
            # Serialize transcode + play_media, but each announcement
            # gets unique upload/mp3 files: the lock is released long
            # before the speaker necessarily fetches the audio, so a
            # shared file would let announcement two replace
            # announcement one's audio mid-fetch-window.
            token = uuid.uuid4().hex
            upload = HERE / ("announce-upload-%s.webm" % token)
            announce_file = _announce_path(token)
            with _ANNOUNCE_LOCK:
                try:
                    try:
                        upload.write_bytes(data)
                    except Exception as e:
                        self._send(json.dumps({"ok": False, "error": "could not save audio: %s" % e}), "application/json")
                        return
                    # The browser records webm/opus, which the Cast
                    # receiver will not play, so transcode to MP3 with
                    # ffmpeg. (An MP3 upload is used as-is.)
                    try:
                        if ctype == "audio/mpeg":
                            announce_file.write_bytes(data)
                        else:
                            r = subprocess.run(
                                ["ffmpeg", "-y", "-v", "error", "-i", str(upload),
                                 "-c:a", "libmp3lame", "-q:a", "4", str(announce_file)],
                                capture_output=True, text=True, timeout=30)
                            if r.returncode != 0 or not announce_file.exists() \
                                    or announce_file.stat().st_size == 0:
                                self._send(json.dumps({"ok": False, "error": "could not convert audio: %s" % (r.stderr or "ffmpeg failed")}), "application/json")
                                return
                    except Exception as e:
                        self._send(json.dumps({"ok": False, "error": "could not convert audio: %s" % e}), "application/json")
                        return
                    _announce_prune(keep=announce_file)
                    try:
                        ok, err, result = _cast_play_announce(token)
                    except Exception as e:
                        ok, err, result = False, str(e), None
                    out = {"ok": ok}
                    if err:
                        out["error"] = err
                    if result:
                        out.update(result)
                    self._send(json.dumps(out), "application/json")
                    return
                finally:
                    try:
                        upload.unlink()
                    except OSError:
                        pass
        if self.path == "/api/cast":
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            if length <= 0 or length > 8192:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            try:
                body = json.loads(self.rfile.read(length).decode())
            except Exception:
                self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
                return
            action = body.get("action") if isinstance(body, dict) else None
            if not isinstance(action, str) or not action:
                self._send(json.dumps({"ok": False, "error": "unknown action"}), "application/json")
                return
            try:
                ok, err, data = _cast_action(action, body if isinstance(body, dict) else {})
            except Exception as e:
                ok, err, data = False, str(e), None
            out = {"ok": ok, "action": action}
            if err:
                out["error"] = err
            if data:
                out.update(data)
            self._send(json.dumps(out), "application/json")
            return
        if self.path != "/api/admin":
            self.send_response(404)
            self.end_headers()
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length <= 0 or length > 4096:
            self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
            return
        try:
            body = json.loads(self.rfile.read(length).decode())
        except Exception:
            self._send(json.dumps({"ok": False, "error": "bad request"}), "application/json")
            return
        action = body.get("action") if isinstance(body, dict) else None
        fn = ADMIN_ACTIONS.get(action) if isinstance(action, str) else None
        if fn is None:
            self._send(json.dumps({"ok": False, "error": "unknown action"}), "application/json")
            return
        try:
            ok, output = fn()
        except Exception as e:
            ok, output = False, str(e)
        output = str(output or "")[-2000:]
        self._send(json.dumps({"ok": ok, "action": action, "output": output}),
                   "application/json")

    def do_GET(self):
        if self._lan_http_blocked():
            return
        if self.path in ("/favicon.svg", "/favicon.ico"):
            self._send(FAVICON_SVG, "image/svg+xml")
            return
        if not self._auth_gate():
            return
        if self.path in ("/", "/index.html"):
            self._send((HERE / "index.html").read_text(), "text/html; charset=utf-8")
        elif self.path.startswith("/cast-announce.mp3"):
            # ?t=<32-hex token> serves that announcement's own file;
            # bare or legacy ?t=<epoch> serves the old shared file.
            # Anything else is a 404, never a path from the request.
            token = urllib.parse.parse_qs(
                urllib.parse.urlparse(self.path).query).get("t", [""])[0]
            if _ANNOUNCE_TOKEN_RE.match(token):
                announce_file = _announce_path(token)
            elif token == "" or token.isdigit():
                announce_file = ANNOUNCE_FILE
            else:
                self.send_response(404)
                self.end_headers()
                return
            try:
                data = announce_file.read_bytes()
            except Exception:
                self.send_response(404)
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Content-Type", "audio/mpeg")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            self.wfile.write(data)
        elif self.path == "/api/stats":
            with LOCK:
                payload = {
                    "updated": CACHE["updated"],
                    "error": CACHE["error"],
                    "data": CACHE["data"],
                    "vitals": core_vitals(),
                }
            self._send(json.dumps(payload), "application/json")
        elif self.path == "/api/cast/devices":
            with CAST_LOCK:
                if not CAST_AVAILABLE:
                    payload = {"ok": False, "error": "Cast control is not installed on the Pi.",
                               "devices": [], "selected": None}
                else:
                    ok, err = _cast_discover()
                    payload = {"ok": ok, "error": err if not ok else None,
                               "devices": CAST_STATE["devices"],
                               "selected": CAST_STATE["selected"]}
            self._send(json.dumps(payload), "application/json")
        elif self.path == "/api/cast/status":
            self._send(json.dumps(_cast_status()), "application/json")
        elif self.path == "/api/ntopng":
            self._send(json.dumps(ntopng_summary()), "application/json")
        elif self.path == "/api/security":
            self._send(json.dumps(security_summary()), "application/json")
        elif self.path == "/api/eye/vitals":
            self._send(json.dumps(eye.vitals()), "application/json")
        elif self.path == "/api/cleanup":
            self._send(json.dumps(cleanup.inventory()), "application/json")
        elif self.path == "/api/gatekeeper":
            self._send(json.dumps(gatekeeper_tab.payload()), "application/json")
        elif self.path == "/api/gatekeeper/cleanup":
            self._send(json.dumps(gatekeeper_tab.cleanup_inventory()),
                       "application/json")
        elif self.path == "/api/versions":
            self._send(json.dumps(versions_tab.versions_payload()), "application/json")
        elif self.path == "/api/command":
            if command_tab is None:
                self._send(json.dumps({"ok": False,
                                       "error": "Command Center unavailable"}),
                           "application/json")
            else:
                self._send(json.dumps(command_tab.payload()),
                           "application/json")
        elif self.path == "/api/health":
            self._send(json.dumps({"ok": True}), "application/json")
        else:
            self.send_response(404)
            self.end_headers()


class BridgeHTTPServer(ThreadingHTTPServer):
    """HTTP server with a deep accept queue and a connection cap.

    The socketserver default queue is only 5. A burst of browser
    connections (or a few stalled ones) can fill it, after which new
    connections time out even though the handler threads are idle.

    B-033 pre-auth DoS: ThreadingHTTPServer otherwise spawns an
    unbounded thread per connection, and a silent connection held
    its thread forever (no read timeout on 8080). Now: at most
    max_connections concurrent (and per-IP) connection threads per
    listener, excess sockets are closed immediately, and every
    connection socket gets a read/write timeout. Cast MP3 fetches
    and passkey login use a handful of connections, far under cap.
    """

    daemon_threads = True
    request_queue_size = 128
    max_connections = 64
    max_connections_per_ip = 32
    connection_timeout = 30

    def __init__(self, server_address, handler_class):
        self._conn_lock = threading.Lock()
        self._conn_active = 0
        self._conn_by_ip = {}
        super().__init__(server_address, handler_class)

    def process_request(self, request, client_address):
        ip = client_address[0] if client_address else "?"
        with self._conn_lock:
            if (self._conn_active >= self.max_connections
                    or self._conn_by_ip.get(ip, 0)
                    >= self.max_connections_per_ip):
                try:
                    request.close()
                except Exception:
                    pass
                return
            self._conn_active += 1
            self._conn_by_ip[ip] = self._conn_by_ip.get(ip, 0) + 1
        thread = threading.Thread(
            target=self._run_connection, args=(request, client_address),
            daemon=True)
        thread.start()

    def _run_connection(self, request, client_address):
        ip = client_address[0] if client_address else "?"
        try:
            self.process_request_thread(request, client_address)
        finally:
            with self._conn_lock:
                self._conn_active -= 1
                left = self._conn_by_ip.get(ip, 1) - 1
                if left > 0:
                    self._conn_by_ip[ip] = left
                else:
                    self._conn_by_ip.pop(ip, None)

    def process_request_thread(self, request, client_address):
        try:
            request.settimeout(self.connection_timeout)
        except Exception:
            pass
        super().process_request_thread(request, client_address)


class BridgeHTTPSServer(BridgeHTTPServer):
    """HTTPS server that handshakes in the per-connection thread.

    Wrapping the listening socket makes accept() perform the TLS
    handshake in the single accept loop: one client that connects and
    then stalls (flaky remote network, port scan, dead phone) blocks
    every other HTTPS connection until it goes away. Here the raw
    socket is accepted first, ThreadingMixIn spawns the connection
    thread, and only that thread handshakes, with a hard timeout.
    """

    handshake_timeout = 10
    connection_timeout = 30

    def __init__(self, server_address, handler_class, ssl_context):
        self.ssl_context = ssl_context
        super().__init__(server_address, handler_class)

    def process_request_thread(self, request, client_address):
        try:
            request.settimeout(self.handshake_timeout)
            tls_request = self.ssl_context.wrap_socket(request, server_side=True)
        except Exception as e:
            print(f"TLS handshake failed from {client_address}: {e}", flush=True)
            try:
                request.close()
            except Exception:
                pass
            return
        tls_request.settimeout(self.connection_timeout)
        super().process_request_thread(tls_request, client_address)


if __name__ == "__main__":
    # B-056: keep the Versions cache fresh without a page view.
    versions_tab.ensure_periodic_refresher()
    threading.Thread(target=refresher, daemon=True).start()
    if CAST_AVAILABLE:
        threading.Thread(target=_cast_prediscover, daemon=True).start()
        threading.Thread(target=_cast_reaper, daemon=True).start()
    refresh()
    if CERT_FILE.exists() and KEY_FILE.exists():
        def _serve_https():
            try:
                ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                ctx.load_cert_chain(str(CERT_FILE), str(KEY_FILE))
                https = BridgeHTTPSServer(("0.0.0.0", HTTPS_PORT), Handler, ctx)
                print(f"Death Star Bridge listening on :{HTTPS_PORT} (https)", flush=True)
                https.serve_forever()
            except Exception as e:
                print(f"HTTPS server failed to start: {e}", flush=True)
        threading.Thread(target=_serve_https, daemon=True).start()
    # Plain HTTP is localhost-only now (2026-12-06): the network-facing
    # Bridge is HTTPS on 8443 only. Local Pi scripts (speaker volume,
    # announcements) still reach it at 127.0.0.1:8080, and Cast devices
    # fetch /cast-announce.mp3 over the LAN; _lan_http_blocked refuses
    # every other non-localhost HTTP request.
    server = BridgeHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"Death Star Bridge listening on :{PORT}", flush=True)
    server.serve_forever()
