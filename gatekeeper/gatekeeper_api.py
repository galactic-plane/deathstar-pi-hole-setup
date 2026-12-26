#!/usr/bin/env python3
"""Gatekeeper API for the Bridge: vitals/software/updates plus
allowlisted maintenance actions (cleanup, restarts, reboot, Update
Everything). Bearer-token auth, LAN/tailnet source check, stdlib
only. Actions run the root-owned /usr/local/sbin/gatekeeper-maintenance
helper through scoped sudo + systemd-run; request text never reaches
a shell and only the fixed action names below exist."""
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

def run_rc(cmd, timeout=8):
    """(returncode, stdout, stderr); failure is data, not empty output."""
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout.strip(), r.stderr.strip()
    except Exception as e:
        return 1, "", "%s: %s" % (type(e).__name__, e)

def parse_ufw_enabled(conf_text):
    """ENABLED= from /etc/ufw/ufw.conf -> True/False, None if unreadable.

    That file is world-readable, unlike the live ruleset. The service
    runs NoNewPrivileges=true, so `sudo -n ufw status` can never
    elevate there and its empty output read as a false INACTIVE.
    `ufw enable`/`ufw disable` maintain ENABLED=, so it is the
    truthful unprivileged source; anything else is unknown.
    """
    for line in (conf_text or "").splitlines():
        k, sep, v = line.partition("=")
        if sep and k.strip().upper() == "ENABLED":
            v = v.strip().strip('"').strip("'").lower()
            if v in ("yes", "true", "1"):
                return True
            if v in ("no", "false", "0"):
                return False
            return None
    return None

def ufw_state(enabled, service_state):
    """(active, detail): active is True/False, or None when unproven.

    ENABLED=no is decisive (the oneshot unit can still read
    active/exited after `ufw disable`). ENABLED=yes only proves
    active when ufw.service also ran; enabled-but-unit-not-active
    cannot be verified without root, so it reads unknown, never a
    guessed active or INACTIVE.
    """
    if enabled is False:
        return False, "ufw.conf ENABLED=no"
    if enabled is True and service_state == "active":
        return True, "ufw.conf ENABLED=yes; ufw.service active"
    if enabled is True:
        return None, ("ufw.conf ENABLED=yes but ufw.service is %s; "
                      "live ruleset unverified" % (service_state or "unknown"))
    return None, "ufw.conf ENABLED unreadable; firewall state unknown"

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
    apt_rc, apt_out, apt_err = run_rc(["apt", "list", "--upgradable"],
                                      timeout=30)
    if apt_rc != 0 or not apt_out:
        # A failed apt check proved nothing: null/error, never an
        # empty list the UI would read as UP TO DATE.
        detail = next((l.strip() for l in (apt_err + "\n" + apt_out).splitlines()
                       if l.strip() and "stable CLI" not in l), "")
        upgradable = None
        apt_error = ("apt list --upgradable failed (exit %d)%s"
                     % (apt_rc, ": " + detail[:200] if detail else ""))
    else:
        upgradable = []
        apt_error = None
        for line in apt_out.splitlines():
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
                "gatekeeper-unlock", "unattended-upgrades",
                "apt-daily.timer"):
        services[svc] = run(["systemctl", "is-active", svc]) or "unknown"
    failed = [l.split()[0] for l in
              run(["systemctl", "--failed", "--no-legend", "--plain"]).splitlines() if l.strip()]
    listening = []
    for line in run(["ss", "-tlnH"]).splitlines():
        parts = line.split()
        if len(parts) >= 4: listening.append(parts[3])
    ufw_enabled = parse_ufw_enabled(read("/etc/ufw/ufw.conf"))
    ufw_active, ufw_detail = ufw_state(ufw_enabled, services.get("ufw"))
    out = {
        "os": osrel.get("PRETTY_NAME"), "kernel": os.uname().release,
        "arch": os.uname().machine,
        "packages": int(run(["bash", "-c", "dpkg -l | grep -c '^ii'"]) or 0) or None,
        "python": run(["python3", "--version"]).replace("Python ", ""),
        "tailscale_version": (run(["tailscale", "version"]).splitlines() or [None])[0],
        "openssl": run(["openssl", "version"]).replace("OpenSSL ", "").split()[0] if run(["openssl","version"]) else None,
        "systemd": (run(["systemctl", "--version"]).split() or [None, None])[1],
        "upgradable": upgradable,
        "upgradable_count": (len(upgradable)
                             if upgradable is not None else None),
        "apt_error": apt_error,
        "apt_lists_age_s": lists_age,
        "reboot_required": Path("/var/run/reboot-required").exists(),
        "services": services, "failed_units": failed,
        "listening": sorted(set(listening)),
        "ufw_active": ufw_active, "ufw_enabled": ufw_enabled,
        "ufw_detail": ufw_detail,
        "checked_at": now,
    }
    with _lock:
        _cache["software"], _cache["software_at"] = out, now
    return out

# --- Maintenance actions ---------------------------------------------------
# Public action name -> fixed helper argument. Cleanup categories are
# validated against CLEAN_CATEGORIES; dry_run appends the helper's
# -dry variant. The sudoers rule enumerates these exact command
# lines, so nothing outside this table can run.
HELPER = "/usr/local/sbin/gatekeeper-maintenance"
CLEAN_CATEGORIES = ("all", "apt_cache", "journal", "tmp",
                    "user_cache", "autoremove")
SIMPLE_ACTIONS = ("restart-unlock", "restart-api", "reboot",
                  "update-everything")
JOB_FILE = Path("/var/lib/gatekeeper-maintenance/job.json")

def helper_arg(action, category, dry_run):
    if action == "clean":
        if category not in CLEAN_CATEGORIES:
            return None
        arg = "clean-" + category
    elif action in SIMPLE_ACTIONS:
        arg = action
    else:
        return None
    return arg + "-dry" if dry_run else arg

def run_helper(arg, timeout=300):
    cmd = ["sudo", "-n", "/usr/bin/systemd-run", "--wait", "--collect",
           "--pipe", "--quiet", "--unit=gatekeeper-maint-" + arg,
           HELPER, arg]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True,
                           timeout=timeout)
    except Exception as e:
        return {"ok": False,
                "error": "maintenance helper failed: %s: %s"
                         % (type(e).__name__, e)}
    for line in reversed(r.stdout.strip().splitlines()):
        try:
            return json.loads(line)
        except Exception:
            continue
    return {"ok": False,
            "error": "maintenance helper gave no result (exit %d): %s"
                     % (r.returncode, (r.stderr or r.stdout)[-300:])}

def maintenance_job():
    try:
        return json.loads(JOB_FILE.read_text())
    except Exception:
        return None

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers(); self.wfile.write(body)
    def _authorized(self):
        """None if the request may proceed, else (code, error dict)."""
        try: src = ipaddress.ip_address(self.client_address[0])
        except Exception: src = None
        if src is None or not any(src in n for n in ALLOWED):
            return 403, {"ok": False, "error": "source not allowed"}
        try: token = TOKEN_FILE.read_text().strip()
        except Exception: token = ""
        given = self.headers.get("Authorization", "")
        if not token or not hmac.compare_digest(given, "Bearer " + token):
            return 401, {"ok": False, "error": "unauthorized"}
        return None
    def do_GET(self):
        denied = self._authorized()
        if denied:
            return self._send(*denied)
        if self.path == "/health":
            return self._send(200, {"ok": True, "hostname": socket.gethostname()})
        if self.path == "/api/v1/status":
            job = maintenance_job()
            # A finished update makes the cached software snapshot
            # stale; drop it so upgradable/reboot state is truthful.
            if job and job.get("finished_at") and \
                    job["finished_at"] > _cache["software_at"]:
                with _lock:
                    _cache["software"] = None
            return self._send(200, {"ok": True, "vitals": vitals(),
                                    "tailscale": tailscale(),
                                    "software": software(),
                                    "maintenance": {"job": job}})
        if self.path == "/api/v1/cleanup":
            return self._send(200, run_helper("inventory", timeout=120))
        return self._send(404, {"ok": False, "error": "not found"})
    def do_POST(self):
        denied = self._authorized()
        if denied:
            return self._send(*denied)
        if self.path != "/api/v1/actions":
            return self._send(404, {"ok": False, "error": "not found"})
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length <= 0 or length > 4096:
            return self._send(400, {"ok": False, "error": "bad request"})
        try:
            body = json.loads(self.rfile.read(length).decode())
        except Exception:
            return self._send(400, {"ok": False, "error": "bad request"})
        if not isinstance(body, dict):
            return self._send(400, {"ok": False, "error": "bad request"})
        arg = helper_arg(body.get("action"), body.get("category"),
                         body.get("dry_run") is True)
        if arg is None:
            return self._send(400, {"ok": False, "error": "unknown action"})
        timeout = 600 if arg.startswith("clean-") else 300
        result = run_helper(arg, timeout=timeout)
        if not arg.endswith("-dry"):
            with _lock:
                _cache["software"] = None
        return self._send(200 if result.get("ok") else 502, result)

if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
