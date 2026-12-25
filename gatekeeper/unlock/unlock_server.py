#!/usr/bin/env python3
"""Gatekeeper unlock page: HTTPS, device-allowlisted, rate-limited.

The LUKS passphrase exists only in request memory and the SSH pty feed.
It is never written to disk, logs, argv, environment, or temp files.
Request logging is disabled entirely.
"""
import ipaddress, json, os, pty, select, socket, ssl, subprocess, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
PORT = 8443
CERT = HERE / "cert.pem"
KEY = HERE / "key.pem"
SSH_KEY = Path.home() / ".ssh" / "id_ed25519_unlock"
KNOWN_HOSTS = HERE / "initramfs_known_hosts"
FAVICON_SVG = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><defs><radialGradient id="g" cx="38%" cy="30%" r="80%"><stop offset="0" stop-color="#c9ccd4"/><stop offset=".5" stop-color="#666c78"/><stop offset="1" stop-color="#111418"/></radialGradient></defs><circle cx="32" cy="32" r="29" fill="url(#g)"/><rect x="3" y="30" width="58" height="4" fill="#090a0c"/><circle cx="43" cy="23" r="8" fill="#15171c" stroke="#8a8f98"/><circle cx="43" cy="23" r="2.6" fill="#ff2e3f"/></svg>"""
def _load_local_config():
    """Machine values live only in local_config.json (600, never in repo).

    Missing/invalid config fails closed: loopback only, no targets.
    """
    try:
        data = json.loads((HERE / "local_config.json").read_text())
        initramfs = [str(x) for x in data.get("initramfs_targets", [])]
        core = [(str(h), int(port)) for h, port in data.get("core_targets", [])]
        allowed = {str(x) for x in data.get("allowed_ips", [])}
    except Exception:
        initramfs, core, allowed = [], [], set()
    return initramfs, core, allowed | {"127.0.0.1", "::1"}


INITRAMFS_TARGETS, CORE_TARGETS, ALLOWED_IPS = _load_local_config()

_attempts = {}          # ip -> [timestamps]
_attempts_lock = threading.Lock()
_unlock_lock = threading.Lock()
RATE_MAX = 5
RATE_WINDOW = 600       # 5 attempts / 10 min / device


def allowed(ip):
    return ip in ALLOWED_IPS


def rate_limited(ip):
    now = time.time()
    with _attempts_lock:
        lst = [t for t in _attempts.get(ip, []) if now - t < RATE_WINDOW]
        _attempts[ip] = lst
        return len(lst) >= RATE_MAX


def record_attempt(ip):
    with _attempts_lock:
        _attempts.setdefault(ip, []).append(time.time())


def tcp_open(host, port, timeout=2.0):
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def status():
    """up = core booted; waiting = initramfs SSH answering; down = neither."""
    for host, port in CORE_TARGETS:
        if tcp_open(host, port, 1.5):
            # Core SSH and initramfs SSH share LAN IP; distinguish by tailnet node.
            if tcp_open(INITRAMFS_TARGETS[0], 22, 1.5):
                return "waiting"
            return "up"
    if tcp_open(INITRAMFS_TARGETS[0], 22, 1.5):
        return "waiting"
    return "down"


def ssh_unlock(passphrase: bytearray):
    """Feed passphrase to cryptroot-unlock over a pty. Memory only."""
    last_err = "initramfs unreachable"
    for target in INITRAMFS_TARGETS:
        if not tcp_open(target, 22, 3):
            continue
        cmd = ["ssh", "-i", str(SSH_KEY),
               "-o", "BatchMode=yes",
               "-o", "StrictHostKeyChecking=yes",
               "-o", f"UserKnownHostsFile={KNOWN_HOSTS}",
               "-o", "ConnectTimeout=8",
               "-o", "LogLevel=ERROR",
               f"root@{target}", "cryptroot-unlock"]
        master, slave = pty.openpty()
        try:
            proc = subprocess.Popen(cmd, stdin=slave, stdout=slave,
                                    stderr=slave, close_fds=True)
        finally:
            os.close(slave)
        out = bytearray()
        sent = False
        deadline = time.time() + 90
        try:
            while time.time() < deadline:
                if proc.poll() is not None:
                    # drain
                    while True:
                        r, _, _ = select.select([master], [], [], 0.2)
                        if not r:
                            break
                        try:
                            chunk = os.read(master, 4096)
                        except OSError:
                            chunk = b""
                        if not chunk:
                            break
                        out += chunk
                    break
                r, _, _ = select.select([master], [], [], 0.5)
                if r:
                    try:
                        chunk = os.read(master, 4096)
                    except OSError:
                        chunk = b""
                    if chunk:
                        out += chunk
                if not sent and (b"passphrase" in out.lower() or b"password" in out.lower()
                                 or time.time() > deadline - 80):
                    os.write(master, bytes(passphrase) + b"\n")
                    sent = True
            else:
                proc.kill()
        finally:
            try:
                os.close(master)
            except OSError:
                pass
            # Scrub any echo of the passphrase from captured output before use.
            text = bytes(out).replace(bytes(passphrase), b"***").decode(errors="replace")
            out[:] = b"\x00" * len(out)
        low = text.lower()
        if "cryptroot set up successfully" in low or "set up successfully" in low:
            return True, "unlocked"
        if "no key available" in low or "incorrect" in low or "failed" in low:
            return False, "passphrase rejected"
        # Session dropping as boot proceeds also means success; confirm via status.
        for _ in range(10):
            time.sleep(3)
            if status() == "up":
                return True, "unlocked"
            if status() == "down":
                return True, "unlock accepted, core booting"
        last_err = "unlock result unconfirmed"
    return False, last_err


class Handler(BaseHTTPRequestHandler):
    server_version = "Gatekeeper"
    sys_version = ""

    def log_message(self, *args):  # never log requests
        pass

    def _send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate, private")
        self.send_header("Pragma", "no-cache")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; script-src 'self' 'unsafe-inline'; "
                         "style-src 'self' 'unsafe-inline'; img-src 'self' data:; "
                         "connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'")
        self.end_headers()
        self.wfile.write(data)

    def _gate(self):
        ip = self.client_address[0]
        if not allowed(ip):
            print(f"denied device {ip}", flush=True)  # IP only, never credentials
            self._send(403, json.dumps({"ok": False, "error": "device not enrolled"}))
            return None
        return ip

    def do_GET(self):
        if self._gate() is None:
            return
        if self.path in ("/", "/index.html"):
            self._send(200, (HERE / "index.html").read_bytes(), "text/html; charset=utf-8")
        elif self.path == "/three.min.js":
            self._send(200, (HERE / "three.min.js").read_bytes(), "text/javascript")
        elif self.path == "/api/status":
            self._send(200, json.dumps({"ok": True, "state": status()}))
        elif self.path in ("/favicon.svg", "/favicon.ico"):
            self._send(200, FAVICON_SVG, "image/svg+xml")
        else:
            self._send(404, json.dumps({"ok": False}))

    def do_POST(self):
        ip = self._gate()
        if ip is None:
            return
        if self.path != "/api/unlock":
            self._send(404, json.dumps({"ok": False}))
            return
        if rate_limited(ip):
            self._send(429, json.dumps({"ok": False, "error": "too many attempts, wait 10 minutes"}))
            return
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > 4096:
            self._send(400, json.dumps({"ok": False, "error": "bad request"}))
            return
        raw = bytearray(self.rfile.read(length))
        passphrase = bytearray()
        try:
            data = json.loads(bytes(raw))
            passphrase = bytearray(str(data.get("passphrase", "")).encode())
        except Exception:
            self._send(400, json.dumps({"ok": False, "error": "bad request"}))
            return
        finally:
            raw[:] = b"\x00" * len(raw)
        try:
            if not passphrase:
                self._send(400, json.dumps({"ok": False, "error": "empty passphrase"}))
                return
            state = status()
            if state == "up":
                self._send(200, json.dumps({"ok": True, "state": "up",
                                            "message": "deathstar.core is already up"}))
                return
            if state == "down":
                self._send(503, json.dumps({"ok": False, "state": "down",
                                            "error": "core is not waiting for unlock yet"}))
                return
            if not _unlock_lock.acquire(blocking=False):
                self._send(409, json.dumps({"ok": False, "error": "unlock already in progress"}))
                return
            try:
                record_attempt(ip)
                ok, message = ssh_unlock(passphrase)
                print(f"unlock attempt from {ip}: {'ok' if ok else 'rejected'}", flush=True)
            finally:
                _unlock_lock.release()
            self._send(200 if ok else 401,
                       json.dumps({"ok": ok, "state": status(), "message": message}))
        finally:
            passphrase[:] = b"\x00" * len(passphrase)


def main():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(CERT, KEY)
    httpd = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    httpd.daemon_threads = True
    httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
