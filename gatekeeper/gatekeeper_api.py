#!/usr/bin/env python3
"""Gatekeeper status API: read-only vitals/software/updates for the Bridge.
Bearer-token auth, LAN/tailnet source check, stdlib only. Never acts."""
import hmac, ipaddress, json, os, shutil, socket, subprocess, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOKEN_FILE = HERE / "token"
PORT = 8787
ALLOWED = [ipaddress.ip_network(n) for n in
           ("127.0.0.0/8", "::1/128", "192.168.0.0/24",
            "100.64.0.0/10", "fd7a:115c:a1e0::/48")]
_cache = {"software": None, "software_at": 0, "tailscale": None, "tailscale_at": 0}
_lock = threading.Lock()

def run(cmd, timeout=8):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.stdout.strip()
    except Exception:
        return ""

def read(path, default=""):
    try: return Path(path).read_text().strip("\x00\n ")
    except Exception: return default

def meminfo():
    d = {}
    for line in read("/proc/meminfo").splitlines():
        k, _, v = line.partition(":")
        try: d[k] = int(v.split()[0]) * 1024
        except Exception: pass
    return d

def throttled_now():
    try:
        raw = run(["vcgencmd", "get_throttled"]).split("=")[1]
        # Bits 0-3 are live conditions; bits 16-19 are since-boot history.
        return bool(int(raw, 16) & 0xF)
    except Exception:
        return None

def vitals():
    m = meminfo()
    st = shutil.disk_usage("/")
    temp = None
    try: temp = int(read("/sys/class/thermal/thermal_zone0/temp")) / 1000
    except Exception: pass
    load = [float(x) for x in read("/proc/loadavg").split()[:3]] or [None]*3
    uptime = None
    try: uptime = float(read("/proc/uptime").split()[0])
    except Exception: pass
    freq = None
    try: freq = int(read("/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq")) // 1000
    except Exception: pass
    net = {}
    for iface in ("eth0", "tailscale0"):
        base = Path("/sys/class/net") / iface
        if base.exists():
            net[iface] = {"state": read(base/"operstate"),
                          "rx_bytes": int(read(base/"statistics/rx_bytes", "0") or 0),
                          "tx_bytes": int(read(base/"statistics/tx_bytes", "0") or 0)}
    ips = {}
    for line in run(["ip", "-j", "addr"]).splitlines():
        pass
    try:
        for dev in json.loads(run(["ip", "-j", "addr"]) or "[]"):
            addrs = [a["local"] for a in dev.get("addr_info", [])
                     if a.get("family") == "inet"]
            if addrs: ips[dev["ifname"]] = addrs[0]
    except Exception: pass
    return {
        "hostname": socket.gethostname(),
        "fqdn": socket.getfqdn(),
        "model": read("/proc/device-tree/model"),
        "temp_c": temp,
        "throttled": throttled_now(),
        "load": load, "cpu_mhz": freq, "cpus": os.cpu_count(),
        "mem_total": m.get("MemTotal"), "mem_avail": m.get("MemAvailable"),
        "swap_total": m.get("SwapTotal"), "swap_free": m.get("SwapFree"),
        "disk_total": st.total, "disk_used": st.used, "disk_free": st.free,
        "uptime_s": uptime, "ips": ips, "net": net,
        "time": time.time(),
    }

def tailscale():
    now = time.time()
    with _lock:
        if _cache["tailscale"] and now - _cache["tailscale_at"] < 30:
            return _cache["tailscale"]
    out = {"state": None, "ip": None, "hostname": None, "peers_online": None, "peers_total": None}
    try:
        j = json.loads(run(["tailscale", "status", "--json"]) or "{}")
        out["state"] = j.get("BackendState")
        self_ = j.get("Self") or {}
        out["hostname"] = self_.get("HostName")
        out["ip"] = (self_.get("TailscaleIPs") or [None])[0]
        peers = list((j.get("Peer") or {}).values())
        out["peers_total"] = len(peers)
        out["peers_online"] = sum(1 for p in peers if p.get("Online"))
    except Exception: pass
    with _lock:
        _cache["tailscale"], _cache["tailscale_at"] = out, now
    return out

def software():
    now = time.time()
    with _lock:
        if _cache["software"] and now - _cache["software_at"] < 300:
            return _cache["software"]
    osrel = {}
    for line in read("/etc/os-release").splitlines():
        k, _, v = line.partition("=")
        osrel[k] = v.strip('"')
    upgradable = []
    for line in run(["apt", "list", "--upgradable"], timeout=30).splitlines():
        if "/" in line and "upgradable" in line:
            name = line.split("/")[0]
            parts = line.split()
            upgradable.append({"name": name,
                               "candidate": parts[1] if len(parts) > 1 else None})
    lists_age = None
    try:
        newest = max(p.stat().st_mtime for p in Path("/var/lib/apt/lists").glob("*_Packages*"))
        lists_age = now - newest
    except Exception: pass
    services = {}
    for svc in ("ssh", "tailscaled", "ufw", "gatekeeper-api",
                "unattended-upgrades", "apt-daily.timer"):
        services[svc] = run(["systemctl", "is-active", svc]) or "unknown"
    failed = [l.split()[0] for l in
              run(["systemctl", "--failed", "--no-legend", "--plain"]).splitlines() if l.strip()]
    listening = []
    for line in run(["ss", "-tlnH"]).splitlines():
        parts = line.split()
        if len(parts) >= 4: listening.append(parts[3])
    ufw = run(["sudo", "-n", "ufw", "status"], timeout=8)
    out = {
        "os": osrel.get("PRETTY_NAME"), "kernel": os.uname().release,
        "arch": os.uname().machine,
        "packages": int(run(["bash", "-c", "dpkg -l | grep -c '^ii'"]) or 0) or None,
        "python": run(["python3", "--version"]).replace("Python ", ""),
        "tailscale_version": (run(["tailscale", "version"]).splitlines() or [None])[0],
        "openssl": run(["openssl", "version"]).replace("OpenSSL ", "").split()[0] if run(["openssl","version"]) else None,
        "systemd": (run(["systemctl", "--version"]).split() or [None, None])[1],
        "upgradable": upgradable, "upgradable_count": len(upgradable),
        "apt_lists_age_s": lists_age,
        "reboot_required": Path("/var/run/reboot-required").exists(),
        "services": services, "failed_units": failed,
        "listening": sorted(set(listening)),
        "ufw_active": "Status: active" in ufw,
        "checked_at": now,
    }
    with _lock:
        _cache["software"], _cache["software_at"] = out, now
    return out

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        try: src = ipaddress.ip_address(self.client_address[0])
        except Exception: src = None
        if src is None or not any(src in n for n in ALLOWED):
            return self._send(403, {"ok": False, "error": "source not allowed"})
        try: token = TOKEN_FILE.read_text().strip()
        except Exception: token = ""
        given = self.headers.get("Authorization", "")
        if not token or not hmac.compare_digest(given, "Bearer " + token):
            return self._send(401, {"ok": False, "error": "unauthorized"})
        if self.path == "/health":
            return self._send(200, {"ok": True, "hostname": socket.gethostname()})
        if self.path == "/api/v1/status":
            return self._send(200, {"ok": True, "vitals": vitals(),
                                    "tailscale": tailscale(), "software": software()})
        return self._send(404, {"ok": False, "error": "not found"})

if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
