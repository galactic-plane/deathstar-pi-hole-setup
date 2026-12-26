#!/usr/bin/env python3
"""Gatekeeper unlock page: HTTPS, device-allowlisted, rate-limited.

The LUKS passphrase exists only in request memory and the SSH pty feed.
It is never written to disk, logs, argv, environment, or temp files.
Copies are kept to the minimum Python allows: the request body, the
passphrase, and captured SSH output live in bytearrays that are zeroed
after use, and no bytes/str copy of them is made for parsing, feeding
SSH, scrubbing echo, or classifying the result. (The JSON parser's own
str for the value is dropped immediately after encoding.)
Request logging is disabled entirely.
"""
import json, os, pty, re, select, socket, ssl, subprocess, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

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
CONFIRM_POLLS = 10      # after an inconclusive SSH session, poll for "up"
CONFIRM_INTERVAL = 3    # seconds between confirmation polls
HANDSHAKE_TIMEOUT = 10  # a silent/stalled TLS client must not wedge the page
CONNECTION_TIMEOUT = 30  # per socket read/write once handshaken (slowloris bound)
MAX_CONNECTIONS = 32    # concurrent handshake+handler threads; excess closed


def allowed(ip):
    return ip in ALLOWED_IPS


def _prune_attempts(ip, now):
    """Drop attempts outside the window. Caller holds _attempts_lock."""
    lst = [t for t in _attempts.get(ip, []) if now - t < RATE_WINDOW]
    _attempts[ip] = lst
    return lst


def rate_limited(ip):
    """Advisory early check only. The authoritative gate is
    try_record_attempt() at the moment an attempt is actually made:
    a check here and a record later (after body read, status probes,
    and the unlock lock) let staggered concurrent requests all pass
    the check before any of them recorded, exceeding the limit."""
    with _attempts_lock:
        return len(_prune_attempts(ip, time.time())) >= RATE_MAX


def try_record_attempt(ip, now=None):
    """Atomically check the rate limit and record this attempt.

    Prune, count, and append happen under one lock acquisition, so
    concurrent or staggered requests can never collectively exceed
    RATE_MAX recorded attempts per window. Returns True if the
    attempt may proceed (and has been recorded)."""
    if now is None:
        now = time.time()
    with _attempts_lock:
        lst = _prune_attempts(ip, now)
        if len(lst) >= RATE_MAX:
            return False
        lst.append(now)
        return True


def _zero(buf):
    """Overwrite a bytearray in place. Length is preserved so any
    other reference to the same buffer also sees zeroes."""
    if buf:
        buf[:] = b"\x00" * len(buf)


def _scrub(buf, secret):
    """Overwrite every occurrence of secret in buf, in place.

    Searches the bytearray directly: no bytes(secret) copy and no
    decoded/lowered copy of the captured output is ever made."""
    if not buf or not secret:
        return
    start = 0
    while True:
        idx = buf.find(secret, start)
        if idx < 0:
            return
        buf[idx:idx + len(secret)] = b"\x00" * len(secret)
        start = idx + len(secret)


def tcp_open(host, port, timeout=2.0):
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def ssh_banner(host, port, timeout=1.5):
    """SSH banner bytes if the port answers, b"" if open but silent,
    None if unreachable. Never sends anything."""
    try:
        with socket.create_connection((host, port), timeout=timeout) as sock:
            sock.settimeout(timeout)
            try:
                return sock.recv(128)
            except OSError:
                return b""
    except OSError:
        return None


def _banner_state(banner):
    """Classify an SSH banner: dropbear only runs in the initramfs;
    OpenSSH/Tailscale SSH only run on the booted core. None = unknown."""
    low = banner.lower()
    if b"dropbear" in low:
        return "waiting"
    if b"openssh" in low or b"tailscale" in low:
        return "up"
    return None


def status():
    """up = core booted; waiting = initramfs SSH answering; down = neither.

    The tailnet nodes are distinct (initramfs node vs core node), so they
    are authoritative. The LAN address is shared: dropbear answers there
    in the initramfs and OpenSSH answers there once booted, so a bare
    TCP-open on the LAN must never read as "up" -- that refused unlock
    whenever the initramfs answered on LAN but not on the tailnet.
    The SSH banner tells the two apart; an unrecognised banner with
    neither tailnet node answering reads as "waiting" so the LAN unlock
    path stays available. Feeding the passphrase there is still guarded
    by StrictHostKeyChecking against the initramfs host key, which the
    booted core does not match.
    """
    core_hosts = {host for host, _port in CORE_TARGETS}
    initramfs_hosts = set(INITRAMFS_TARGETS)
    # Distinct initramfs node first: if it answers, core is not up yet,
    # even if a core target also answers during a transition.
    for host in INITRAMFS_TARGETS:
        if host not in core_hosts and tcp_open(host, 22, 1.5):
            return "waiting"
    for host, port in CORE_TARGETS:
        if host not in initramfs_hosts and tcp_open(host, port, 1.5):
            return "up"
    # Only the shared address(es) are left to ask.
    for host, port in CORE_TARGETS:
        if host in initramfs_hosts:
            banner = ssh_banner(host, port, 1.5)
            if banner is None:
                continue
            return _banner_state(banner) or "waiting"
    return "down"


_SUCCESS_RE = re.compile(br"set up successfully", re.I)
_HOST_KEY_RE = re.compile(
    br"host key verification failed"
    br"|remote host identification has changed"
    br"|host key has changed"
    br"|no [a-z0-9_-]+ host key is known", re.I)
# Deliberately not a bare "failed": SSH failures such as host-key
# verification or publickey signing also say "failed", and those are
# not the passphrase being rejected.
_REJECTED_RE = re.compile(
    br"no key available"
    br"|bad password"
    br"|incorrect (?:passphrase|password)"
    br"|passphrase rejected"
    br"|cryptsetup failed"
    br"|failed to unlock", re.I)
_PROMPT_RE = re.compile(br"passphrase|password", re.I)

HOST_KEY_MESSAGE = ("initramfs host key verification failed \u2014 "
                    "passphrase was neither accepted nor rejected; "
                    "check the pinned host key before retrying")
UNKNOWN_MESSAGE = ("unlock result unknown \u2014 core not verified up; "
                   "check status before retrying")


def _classify_unlock_output(out):
    """Classify scrubbed SSH output (bytearray) without decoding or
    copying it. Returns "unlocked", "host-key", "rejected", or None
    for inconclusive output."""
    if _SUCCESS_RE.search(out):
        return "unlocked"
    if _HOST_KEY_RE.search(out):
        return "host-key"
    if _REJECTED_RE.search(out):
        return "rejected"
    return None


def _write_all(fd, buf):
    """Write all of a bytes-like buffer without copying it."""
    view = memoryview(buf)
    try:
        offset = 0
        while offset < len(view):
            written = os.write(fd, view[offset:])
            if written <= 0:
                raise OSError("short write")
            offset += written
    finally:
        view.release()


def _read_into(fd, out, chunk):
    """Read once into a reusable chunk buffer and append to out.
    Returns bytes read (0 on EOF/error). The chunk is zeroed after
    appending so a second copy does not linger in it."""
    view = memoryview(chunk)
    try:
        count = os.readv(fd, [view])
    except OSError:
        return 0
    finally:
        view.release()
    if count <= 0:
        return 0
    view = memoryview(chunk)[:count]
    try:
        out.extend(view)
    finally:
        view.release()
    chunk[:count] = b"\x00" * count
    return count


def ssh_unlock(passphrase: bytearray):
    """Feed passphrase to cryptroot-unlock over a pty. Memory only.

    Returns (ok, message, outcome) with outcome one of "unlocked",
    "rejected", "host-key", "unknown", "unreachable".

    Success is claimed only on explicit success text or the core
    being verified "up" afterwards. An inconclusive session followed
    by "down" or "waiting" proves nothing -- the core may be booting,
    still locked, powered off, or unreachable -- so that is reported
    honestly as unknown, never as "unlock accepted".

    The passphrase bytearray is owned by the caller (it may be needed
    for the next target) and is zeroed there. Captured output is
    scrubbed of any passphrase echo and zeroed here; it is never
    decoded or copied for classification.
    """
    failures = []  # (outcome, message), in target order
    for target in INITRAMFS_TARGETS:
        if not tcp_open(target, 22, 3):
            failures.append(("unreachable", "initramfs unreachable"))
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
        except OSError:
            os.close(master)
            failures.append(("unreachable", "unlock attempt failed to start"))
            continue
        finally:
            os.close(slave)
        out = bytearray()
        chunk = bytearray(4096)
        sent = False
        started = time.monotonic()
        deadline = started + 90
        try:
            while time.monotonic() < deadline:
                if proc.poll() is not None:
                    # drain whatever is left
                    while True:
                        r, _, _ = select.select([master], [], [], 0.2)
                        if not r or not _read_into(master, out, chunk):
                            break
                    break
                r, _, _ = select.select([master], [], [], 0.5)
                if r:
                    _read_into(master, out, chunk)
                if not sent and (_PROMPT_RE.search(out)
                                 or time.monotonic() > started + 10):
                    try:
                        # Write the bytearray itself (no bytes copy),
                        # then the newline as a separate write.
                        _write_all(master, passphrase)
                        _write_all(master, b"\n")
                    except OSError:
                        break  # ssh died before the prompt; handled below
                    sent = True
            else:
                proc.kill()
            if proc.poll() is None:
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
        finally:
            try:
                os.close(master)
            except OSError:
                pass
            _zero(chunk)
        # Scrub any echo before classifying, so passphrase content
        # itself can never trigger a verdict, then zero the capture.
        _scrub(out, passphrase)
        outcome = _classify_unlock_output(out)
        _zero(out)
        if outcome == "unlocked":
            return True, "unlocked", "unlocked"
        if outcome == "rejected":
            return False, "passphrase rejected", "rejected"
        if outcome == "host-key":
            # Distinct from rejection: StrictHostKeyChecking stopped
            # SSH before the passphrase was offered to that target.
            # Another route may still work; its host key is checked
            # just as strictly before anything is sent there.
            failures.append(("host-key", HOST_KEY_MESSAGE))
            continue
        # Inconclusive. Only a verified "up" confirms success; a
        # session dropping and the core reading "down" does not.
        if sent:
            for _ in range(CONFIRM_POLLS):
                time.sleep(CONFIRM_INTERVAL)
                if status() == "up":
                    return True, "unlocked", "unlocked"
            failures.append(("unknown", UNKNOWN_MESSAGE))
        else:
            failures.append(("unknown",
                             "unlock attempt failed before the passphrase "
                             "was sent \u2014 result unknown"))
    # Most actionable failure wins, so a later unreachable route does
    # not mask a host-key or unknown result from an earlier one.
    for wanted in ("host-key", "unknown", "unreachable"):
        for outcome, message in failures:
            if outcome == wanted:
                return False, message, outcome
    return False, "initramfs unreachable", "unreachable"


class Handler(BaseHTTPRequestHandler):
    server_version = "Gatekeeper"
    sys_version = ""
    timeout = CONNECTION_TIMEOUT  # bounds slow/partial request reads and writes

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
        path = urlsplit(self.path).path
        if path in ("/", "/index.html"):
            self._send_file("index.html", "text/html; charset=utf-8")
        elif path == "/three.min.js":
            self._send_file("three.min.js", "text/javascript")
        elif path == "/api/status":
            self._send(200, json.dumps({"ok": True, "state": status()}))
        elif path in ("/favicon.svg", "/favicon.ico"):
            self._send(200, FAVICON_SVG, "image/svg+xml")
        else:
            self._send(404, json.dumps({"ok": False}))

    def _send_file(self, name, ctype):
        try:
            data = (HERE / name).read_bytes()
        except OSError:
            self._send(500, json.dumps({"ok": False, "error": "page unavailable"}))
            return
        self._send(200, data, ctype)

    def do_POST(self):
        ip = self._gate()
        if ip is None:
            return
        if urlsplit(self.path).path != "/api/unlock":
            self._send(404, json.dumps({"ok": False}))
            return
        # JSON only: a cross-site simple form post from an enrolled
        # device's browser cannot set this content type without a
        # preflight this server never approves.
        ctype = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        if ctype != "application/json":
            self._send(415, json.dumps({"ok": False, "error": "expected application/json"}))
            return
        # Advisory fast reject only; the authoritative atomic
        # check-and-record is try_record_attempt() below, at the
        # moment the attempt is actually made.
        if rate_limited(ip):
            self._send(429, json.dumps({"ok": False, "error": "too many attempts, wait 10 minutes"}))
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length <= 0 or length > 4096:
            self._send(400, json.dumps({"ok": False, "error": "bad request"}))
            return
        # Read straight into a bytearray we can zero (read() would
        # leave an immutable bytes copy), parse the bytearray itself
        # (no immutable copy of it), and encode into the passphrase
        # bytearray character by character (no full encoded copy).
        # The JSON parser necessarily creates a str for the value;
        # that reference is dropped as soon as it is encoded. The
        # raw body is zeroed before any status probe or SSH attempt.
        raw = bytearray(length)
        passphrase = bytearray()
        data = value = None
        try:
            view = memoryview(raw)
            try:
                offset = 0
                while offset < length:
                    count = self.rfile.readinto(view[offset:])
                    if not count:
                        raise ValueError("short request body")
                    offset += count
            finally:
                view.release()
            data = json.loads(raw)
            value = data.get("passphrase", "") if isinstance(data, dict) else ""
            if not isinstance(value, str):
                raise ValueError("passphrase must be a string")
            for char in value:
                passphrase.extend(char.encode())
            value = data = None
        except (ValueError, RecursionError):
            _zero(passphrase)
            self._send(400, json.dumps({"ok": False, "error": "bad request"}))
            return
        finally:
            value = data = None
            _zero(raw)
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
                # Atomic check-and-record, inside the unlock lock and
                # immediately before the attempt: staggered requests
                # that all passed the early advisory check cannot
                # collectively exceed the limit, because each one is
                # counted here or refused here.
                if not try_record_attempt(ip):
                    self._send(429, json.dumps(
                        {"ok": False,
                         "error": "too many attempts, wait 10 minutes"}))
                    return
                ok, message, outcome = ssh_unlock(passphrase)
                print(f"unlock attempt from {ip}: {outcome}", flush=True)
            finally:
                _unlock_lock.release()
            code = 200 if ok else 401 if outcome == "rejected" else 502
            self._send(code, json.dumps({"ok": ok, "state": status(),
                                         "message": message,
                                         "outcome": outcome}))
        finally:
            _zero(passphrase)


class UnlockHTTPSServer(ThreadingHTTPServer):
    """HTTPS server that handshakes in the per-connection thread.

    Wrapping the listening socket (the old code, same wedge as Bridge
    B-018) makes the single accept loop perform every handshake, so one
    silent or stalled client freezes the whole page indefinitely. Here
    the accept loop only accepts; each connection handshakes in its own
    thread under HANDSHAKE_TIMEOUT, then runs under CONNECTION_TIMEOUT.
    """

    daemon_threads = True
    request_queue_size = 64  # was the socketserver default of 5

    def __init__(self, address, handler, ctx):
        self._ctx = ctx
        self._slots = threading.BoundedSemaphore(MAX_CONNECTIONS)
        super().__init__(address, handler)

    def process_request(self, request, client_address):
        if not self._slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        thread = threading.Thread(
            target=self._serve_connection,
            args=(request, client_address),
            daemon=True,
        )
        thread.start()

    def _serve_connection(self, request, client_address):
        try:
            request.settimeout(HANDSHAKE_TIMEOUT)
            try:
                tls = self._ctx.wrap_socket(request, server_side=True)
            except (ssl.SSLError, OSError):
                # Silent, stalled, plain-HTTP, or reset client. IP only.
                print(f"tls handshake failed {client_address[0]}", flush=True)
                try:
                    request.close()
                except OSError:
                    pass
                return
            try:
                tls.settimeout(CONNECTION_TIMEOUT)
                self.finish_request(tls, client_address)
            except (ssl.SSLError, OSError):
                pass  # client went away or timed out mid-request
            finally:
                self.shutdown_request(tls)
        finally:
            self._slots.release()


def main():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(CERT, KEY)
    httpd = UnlockHTTPSServer(("0.0.0.0", PORT), Handler, ctx)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
