#!/usr/bin/env python3
"""Gatekeeper API for the Bridge: vitals/software/updates plus
allowlisted maintenance actions (cleanup, restarts, reboot, Update
Everything). Bearer-token auth, LAN/tailnet source check, stdlib
only. Actions run the root-owned /usr/local/sbin/gatekeeper-maintenance
helper through scoped sudo + systemd-run; request text never reaches
a shell and only the fixed action names below exist."""
import hmac, ipaddress, json, os, shutil, socket, sqlite3, subprocess, threading, time
from datetime import datetime, timezone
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
# Per-source auth failure throttling: AUTH_MAX_FAILURES bad tokens
# inside AUTH_WINDOW_S earns 429s until the window slides past.
_auth_failures = {}
_auth_lock = threading.Lock()
AUTH_MAX_FAILURES = 10
AUTH_WINDOW_S = 60

def _auth_throttled(src):
    now = time.time()
    with _auth_lock:
        fails = [t for t in _auth_failures.get(src, [])
                 if now - t < AUTH_WINDOW_S]
        if fails:
            _auth_failures[src] = fails
        else:
            _auth_failures.pop(src, None)
        return len(fails) >= AUTH_MAX_FAILURES

def _record_auth_failure(src):
    now = time.time()
    with _auth_lock:
        fails = [t for t in _auth_failures.get(src, [])
                 if now - t < AUTH_WINDOW_S]
        fails.append(now)
        _auth_failures[src] = fails
        # Bound memory under a spray of source addresses.
        if len(_auth_failures) > 1024:
            for k in [k for k, v in _auth_failures.items()
                      if not v or now - v[-1] >= AUTH_WINDOW_S]:
                _auth_failures.pop(k, None)

def _clear_auth_failures(src):
    with _auth_lock:
        _auth_failures.pop(src, None)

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

def _unit_state(unit):
    return run(["systemctl", "is-active", unit]) or "unknown"

def run_helper(arg, timeout=300):
    unit = "gatekeeper-maint-" + arg
    cmd = ["sudo", "-n", "/usr/bin/systemd-run", "--wait", "--collect",
           "--pipe", "--quiet", "--unit=" + unit,
           HELPER, arg]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True,
                           timeout=timeout)
    except subprocess.TimeoutExpired:
        # Killing the --wait client does NOT stop the transient
        # unit: the action may still be running. Report running/
        # unknown with the unit (and job, for updates), never a
        # plain failure the UI would show while work continues.
        state = _unit_state(unit)
        still = state in ("active", "activating")
        result = {"ok": False, "timed_out": True,
                  "state": "running" if still else "unknown",
                  "still_running": still, "unit": unit,
                  "unit_state": state,
                  "error": "timed out after %ds waiting for %s; the "
                           "action %s — check status before retrying"
                           % (timeout, arg,
                              "is still running" if still
                              else "may still be running")}
        if arg == "update-everything":
            result["job"] = maintenance_job()
        return result
    except Exception as e:
        return {"ok": False, "state": "unknown", "unit": unit,
                "error": "maintenance helper failed: %s: %s"
                         % (type(e).__name__, e)}
    for line in reversed(r.stdout.strip().splitlines()):
        try:
            return json.loads(line)
        except Exception:
            continue
    state = _unit_state(unit)
    still = state in ("active", "activating")
    return {"ok": False, "state": "running" if still else "unknown",
            "still_running": still, "unit": unit, "unit_state": state,
            "error": "maintenance helper gave no result (exit %d): %s"
                     % (r.returncode, (r.stderr or r.stdout)[-300:])}

def result_status(result):
    """HTTP status for a helper result: 202 while an action is
    still running after a timeout, 409 for lock/already-running
    refusals, 502 for real failures."""
    if result.get("ok"):
        return 200
    if result.get("timed_out") or result.get("still_running"):
        return 202
    if result.get("already_running"):
        return 409
    return 502

JOB_STALE_AFTER_S = 120

def maintenance_job():
    """Missing file = no job (None). Corrupt/unreadable = unknown,
    never 'no job'. A starting/running job whose unit is dead and
    which is past the start grace is unknown (stale), not running
    forever."""
    try:
        raw = JOB_FILE.read_text()
    except FileNotFoundError:
        return None
    except OSError as e:
        return {"state": "unknown", "stale": True,
                "error": "job file unreadable: %s" % e}
    try:
        job = json.loads(raw)
    except Exception as e:
        return {"state": "unknown", "stale": True,
                "error": "job file corrupt: %s" % e}
    if not isinstance(job, dict):
        return {"state": "unknown", "stale": True,
                "error": "job file corrupt: not a JSON object"}
    if job.get("state") in ("starting", "running"):
        try:
            age = time.time() - float(job.get("started_at"))
        except (TypeError, ValueError):
            age = None
        if age is not None and age < -300:
            job = dict(job, previous_state=job["state"],
                       state="unknown", stale=True,
                       error="job started_at is in the future; "
                             "state unknown")
        elif _unit_state("gatekeeper-update") not in ("active",
                                                      "activating") \
                and (age is None or age > JOB_STALE_AFTER_S):
            job = dict(job, previous_state=job["state"],
                       state="unknown", stale=True,
                       error="update unit is not active and the job "
                             "has not finished; outcome unknown")
    return job


# --- Enrolled devices (unlock page) --------------------------------------
# enrolled.db in ~/unlock is the sole source of truth for which
# devices may load the unlock page. This API lists/mutates it under
# the same bearer-token + source-network auth as every other route.
# It never creates the database: missing/corrupt/wrong-schema is a
# 500, and the unlock server independently fails closed on it.
# Every mutation first takes a SQLite backup-API copy (mode 600)
# beside the database; the unit's ReadWritePaths covers ~/unlock.
ENROLLED_DB = Path.home() / "unlock" / "enrolled.db"
_ENROLLED_COLUMNS = ["id", "ip", "label", "enabled", "source",
                     "created_at", "updated_at"]

def _canonical_enroll_ip(value):
    addr = ipaddress.ip_address(str(value).strip())
    mapped = getattr(addr, "ipv4_mapped", None)
    if mapped is not None:
        addr = mapped
    if addr.is_loopback or addr.is_unspecified or addr.is_multicast:
        raise ValueError("loopback/unspecified/multicast cannot enroll")
    return str(addr)

def _valid_enroll_label(value):
    label = str(value).strip()
    if not 1 <= len(label) <= 64:
        raise ValueError("label must be 1-64 characters")
    if any(ord(c) < 32 or ord(c) == 127 for c in label):
        raise ValueError("label contains control characters")
    return label

def _enrolled_connect(readonly=False):
    if readonly:
        conn = sqlite3.connect("file:%s?mode=ro" % ENROLLED_DB,
                               uri=True, timeout=5)
    else:
        if not ENROLLED_DB.exists():
            raise FileNotFoundError("enrolled database missing")
        conn = sqlite3.connect(str(ENROLLED_DB), timeout=5)
    conn.row_factory = sqlite3.Row
    try:
        if conn.execute("PRAGMA user_version").fetchone()[0] != 1:
            raise ValueError("enrolled schema version mismatch")
        columns = [row[1] for row in
                   conn.execute("PRAGMA table_info(enrolled_devices)")]
        if columns != _ENROLLED_COLUMNS:
            raise ValueError("enrolled schema columns mismatch")
        if conn.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
            raise ValueError("enrolled database integrity check failed")
    except Exception:
        conn.close()
        raise
    return conn

def _enrolled_backup(action):
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    dest = ENROLLED_DB.with_name(
        "%s.bak-%s-%s" % (ENROLLED_DB.name, stamp, action))
    counter = 1
    while dest.exists():
        dest = ENROLLED_DB.with_name(
            "%s.bak-%s-%s-%d" % (ENROLLED_DB.name, stamp, action, counter))
        counter += 1
    fd = os.open(str(dest), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    os.close(fd)
    try:
        with _enrolled_connect(readonly=True) as src, \
                sqlite3.connect(str(dest)) as dst:
            src.backup(dst)
        os.chmod(str(dest), 0o600)
    except Exception:
        dest.unlink(missing_ok=True)
        raise
    return dest

def enrolled_list():
    with _enrolled_connect(readonly=True) as conn:
        rows = conn.execute(
            "SELECT label, ip, enabled, source, created_at"
            " FROM enrolled_devices ORDER BY label, ip").fetchall()
    devices = [{"label": r["label"], "ip": r["ip"],
                "enabled": bool(r["enabled"]), "source": r["source"],
                "created_at": r["created_at"]} for r in rows]
    return {"ok": True, "count": len(devices), "devices": devices}

def enrolled_mutate(action, ip, label):
    """Returns (status, payload). Validation errors are 400, an
    absent device 404, database trouble a generic 500 (error class
    logged only)."""
    if action not in ("enroll", "revoke", "disable", "enable"):
        return 400, {"ok": False, "error": "unknown action"}
    try:
        canonical = _canonical_enroll_ip(ip)
        if action == "enroll":
            label = _valid_enroll_label(label)
    except Exception:
        return 400, {"ok": False, "error": "invalid ip or label"}
    try:
        with _enrolled_connect(readonly=True) as conn:
            existing = conn.execute(
                "SELECT * FROM enrolled_devices WHERE ip = ?",
                (canonical,)).fetchone()
        if action != "enroll" and existing is None:
            return 404, {"ok": False, "error": "device not enrolled"}
        _enrolled_backup(action)
        stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        with _enrolled_connect() as conn:
            conn.execute("BEGIN IMMEDIATE")
            if action == "enroll":
                conn.execute(
                    "INSERT INTO enrolled_devices"
                    " (ip, label, enabled, source, created_at, updated_at)"
                    " VALUES (?, ?, 1, 'api', ?, ?)"
                    " ON CONFLICT(ip) DO UPDATE SET label = excluded.label,"
                    " enabled = 1, source = excluded.source,"
                    " updated_at = excluded.updated_at",
                    (canonical, label, stamp, stamp))
            elif action == "revoke":
                cur = conn.execute(
                    "DELETE FROM enrolled_devices WHERE ip = ?",
                    (canonical,))
                if cur.rowcount != 1:
                    conn.rollback()
                    return 404, {"ok": False, "error": "device not enrolled"}
            else:
                cur = conn.execute(
                    "UPDATE enrolled_devices SET enabled = ?,"
                    " updated_at = ? WHERE ip = ?",
                    (1 if action == "enable" else 0, stamp, canonical))
                if cur.rowcount != 1:
                    conn.rollback()
                    return 404, {"ok": False, "error": "device not enrolled"}
            row = conn.execute(
                "SELECT label, ip, enabled, source, created_at"
                " FROM enrolled_devices WHERE ip = ?",
                (canonical,)).fetchone()
            conn.commit()
        os.chmod(str(ENROLLED_DB), 0o600)
    except Exception as exc:
        print("enrolled db error: %s" % type(exc).__name__, flush=True)
        return 500, {"ok": False, "error": "enrolled database unavailable"}
    device = ({"label": row["label"], "ip": row["ip"],
               "enabled": bool(row["enabled"]), "source": row["source"],
               "created_at": row["created_at"]}
              if row is not None else
              {"label": existing["label"], "ip": existing["ip"],
               "enabled": bool(existing["enabled"]),
               "source": existing["source"],
               "created_at": existing["created_at"]})
    return 200, {"ok": True, "action": action, "device": device}

class BoundedThreadingHTTPServer(ThreadingHTTPServer):
    """Threading server with a hard worker cap (slowloris guard).

    ThreadingHTTPServer alone spawns one unbounded thread per
    connection and BaseHTTPRequestHandler has no read deadline, so
    partial requests could pin the unlock appliance forever. Excess
    connections get an immediate 503; accepted sockets time out via
    Handler.timeout."""
    daemon_threads = True
    request_queue_size = 32
    max_workers = 16

    def __init__(self, *args, **kwargs):
        self._worker_slots = threading.BoundedSemaphore(self.max_workers)
        super().__init__(*args, **kwargs)

    def process_request(self, request, client_address):
        if not self._worker_slots.acquire(blocking=False):
            try:
                request.sendall(b"HTTP/1.1 503 Service Unavailable\r\n"
                                b"Content-Length: 0\r\n"
                                b"Connection: close\r\n\r\n")
            except OSError:
                pass
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self._worker_slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._worker_slots.release()


class Handler(BaseHTTPRequestHandler):
    # Socket read/write deadline: a partial/slow request cannot pin
    # a worker indefinitely. Normal Bridge calls complete in <1s;
    # long maintenance work happens after the request is read.
    timeout = 15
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
        if _auth_throttled(str(src)):
            return 429, {"ok": False,
                         "error": "too many failed auth attempts; "
                                  "retry later"}
        try: token = TOKEN_FILE.read_text().strip()
        except Exception: token = ""
        given = self.headers.get("Authorization", "")
        # Bytes compare: compare_digest(str, str) raises TypeError on
        # a non-ASCII header, which used to crash the handler.
        if not token or not hmac.compare_digest(
                given.encode("utf-8", "surrogatepass"),
                ("Bearer " + token).encode("utf-8", "surrogatepass")):
            _record_auth_failure(str(src))
            return 401, {"ok": False, "error": "unauthorized"}
        _clear_auth_failures(str(src))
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
            result = run_helper("inventory", timeout=120)
            # Inventory with an unknown category is still data
            # (ok:false + per-category error), not a gateway error;
            # only a timeout/still-running maps to 202.
            code = 202 if result.get("timed_out") or \
                result.get("still_running") else 200
            return self._send(code, result)
        if self.path == "/api/v1/enrolled":
            try:
                return self._send(200, enrolled_list())
            except Exception as exc:
                print("enrolled db error: %s" % type(exc).__name__,
                      flush=True)
                return self._send(500, {"ok": False,
                                        "error": "enrolled database unavailable"})
        return self._send(404, {"ok": False, "error": "not found"})
    def do_POST(self):
        denied = self._authorized()
        if denied:
            return self._send(*denied)
        if self.path not in ("/api/v1/actions", "/api/v1/enrolled"):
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
        if self.path == "/api/v1/enrolled":
            code, payload = enrolled_mutate(body.get("action"),
                                            body.get("ip"),
                                            body.get("label"))
            return self._send(code, payload)
        arg = helper_arg(body.get("action"), body.get("category"),
                         body.get("dry_run") is True)
        if arg is None:
            return self._send(400, {"ok": False, "error": "unknown action"})
        timeout = 600 if arg.startswith("clean-") else 300
        result = run_helper(arg, timeout=timeout)
        if not arg.endswith("-dry"):
            with _lock:
                _cache["software"] = None
        return self._send(result_status(result), result)

if __name__ == "__main__":
    BoundedThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
