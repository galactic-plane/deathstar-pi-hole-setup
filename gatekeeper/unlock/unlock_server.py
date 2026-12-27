#!/usr/bin/env python3
"""Gatekeeper unlock page: HTTPS, device-allowlisted, rate-limited.

The LUKS passphrase exists only in request memory and the SSH pty feed.
It is never written to disk, logs, argv, environment, or temp files.
Copies are kept to the minimum Python allows: the request body, the
passphrase, and captured SSH output live in bytearrays that are zeroed
after use, and no bytes/str copy of them is made for parsing, feeding
SSH, scrubbing echo, or classifying the result. The request body is
parsed at the byte level (see extract_passphrase): json.loads is never
used on it, so the passphrase is never materialized as a str.
Request logging is disabled entirely.
"""
import ipaddress, json, os, pty, re, select, socket, sqlite3, ssl, subprocess, threading, time
from http.client import HTTPException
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
ENROLLED_DB = HERE / "enrolled.db"
_ENROLLED_COLUMNS = ["id", "ip", "label", "enabled", "source",
                     "created_at", "updated_at"]


def _load_local_config():
    """Machine values live only in local_config.json (600, never in repo).

    Targets parse independently: a malformed core list must not wipe
    the initramfs list (or vice versa). Enrolled devices no longer
    come from this file at all -- see allowed()/enrolled.db. There is
    deliberately no fallback to any allowed_ips key still present.
    """
    try:
        data = json.loads((HERE / "local_config.json").read_text())
        if not isinstance(data, dict):
            data = {}
    except Exception:
        data = {}
    try:
        initramfs = [str(x) for x in data.get("initramfs_targets", [])]
    except Exception:
        initramfs = []
    try:
        core = [(str(h), int(port)) for h, port in data.get("core_targets", [])]
    except Exception:
        core = []
    return initramfs, core


INITRAMFS_TARGETS, CORE_TARGETS = _load_local_config()


def _canonical_ip(ip):
    """Canonical string form, unwrapping IPv4-mapped IPv6, or None."""
    try:
        addr = ipaddress.ip_address(str(ip).strip())
    except Exception:
        return None
    mapped = getattr(addr, "ipv4_mapped", None)
    if mapped is not None:
        addr = mapped
    return str(addr)

_attempts = {}          # ip -> [timestamps]
_attempts_lock = threading.Lock()
_unlock_lock = threading.Lock()
RATE_MAX = 5
RATE_WINDOW = 600       # 5 attempts / 10 min / device
CONFIRM_POLLS = 6       # after an inconclusive SSH session, poll for "up";
# worst case per target is deadline+confirm, and two targets must
# stay under the page's 180s warp timeout
CONFIRM_INTERVAL = 3    # seconds between confirmation polls
HANDSHAKE_TIMEOUT = 10  # a silent/stalled TLS client must not wedge the page
CONNECTION_TIMEOUT = 30  # per socket read/write once handshaken (slowloris bound)
MAX_CONNECTIONS = 32    # concurrent handshake+handler threads; excess closed
# Per-source cap in addition to the global cap: without it one source
# opening MAX_CONNECTIONS silent sockets starves every enrolled device
# until the handshake timeout frees slots, and it can simply re-flood.
# 6 is a full browser's per-host connection budget, so an enrolled
# device loading the page + polling is never squeezed. Loopback (the
# recovery/health-check path, reachable only from gatekeeper itself)
# gets a higher but still bounded cap so local checks keep working
# even alongside a local flood, without letting loopback take all 32.
MAX_CONNECTIONS_PER_IP = 6
MAX_CONNECTIONS_LOOPBACK = 12


def allowed(ip):
    """Loopback always; otherwise per-request enrolled.db lookup.

    Fail closed: a missing, corrupt, or wrong-schema database denies
    every non-loopback device. The database is opened read-only
    (mode=ro), so this path can never create or reseed it, and there
    is no fallback to local_config.json. Only the error class is
    logged -- never the address book contents or credentials.
    """
    canonical = _canonical_ip(ip)
    if canonical is None:
        return False
    if ipaddress.ip_address(canonical).is_loopback:
        return True
    try:
        uri = "file:%s?mode=ro" % ENROLLED_DB
        with sqlite3.connect(uri, uri=True, timeout=2) as conn:
            if conn.execute("PRAGMA user_version").fetchone()[0] != 1:
                raise ValueError("enrolled schema version")
            columns = [row[1] for row in
                       conn.execute("PRAGMA table_info(enrolled_devices)")]
            if columns != _ENROLLED_COLUMNS:
                raise ValueError("enrolled schema columns")
            row = conn.execute(
                "SELECT enabled FROM enrolled_devices WHERE ip = ?",
                (canonical,)).fetchone()
        return row is not None and row[0] == 1
    except Exception as exc:
        print("enrolled db lookup failed: %s" % type(exc).__name__,
              flush=True)
        return False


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


# --- Byte-level request-body parsing (G10) -------------------------------
# json.loads(raw) would materialize the passphrase as an immutable str
# that cannot be zeroed and lingers until GC. Instead the body (a
# bytearray the caller zeroes) is scanned by index: no slice of it is
# ever taken, other values are skipped without copying them, and the
# passphrase string is decoded escape-by-escape / UTF-8-sequence-by-
# sequence directly into the caller's bytearray. Grammar is strict
# JSON for the shapes accepted: a top-level object; "passphrase" must
# be a string (duplicate keys: last wins, as json.loads); any other
# key's value is skipped with full syntax validation. Malformed input
# raises ValueError and the partially filled bytearray is zeroed by
# the caller. Lone \u surrogates are rejected (they cannot be encoded
# to UTF-8, so the old json.loads path rejected them too).

_JSON_WS = b" \t\r\n"
_HEX = b"0123456789abcdefABCDEF"


def _append_utf8(out, codepoint):
    """Encode one codepoint as UTF-8 into out, byte by byte."""
    if codepoint < 0x80:
        out.append(codepoint)
    elif codepoint < 0x800:
        out.append(0xC0 | (codepoint >> 6))
        out.append(0x80 | (codepoint & 0x3F))
    elif codepoint < 0x10000:
        out.append(0xE0 | (codepoint >> 12))
        out.append(0x80 | ((codepoint >> 6) & 0x3F))
        out.append(0x80 | (codepoint & 0x3F))
    else:
        out.append(0xF0 | (codepoint >> 18))
        out.append(0x80 | ((codepoint >> 12) & 0x3F))
        out.append(0x80 | ((codepoint >> 6) & 0x3F))
        out.append(0x80 | (codepoint & 0x3F))


class _BodyParser:
    """Index scanner over the raw body bytearray; never slices it."""

    def __init__(self, raw):
        self.raw = raw
        self.pos = 0
        self.end = len(raw)

    def _peek(self):
        return self.raw[self.pos] if self.pos < self.end else -1

    def _ws(self):
        while self.pos < self.end and self.raw[self.pos] in _JSON_WS:
            self.pos += 1

    def _expect(self, byte):
        if self._peek() != byte:
            raise ValueError("malformed body")
        self.pos += 1

    def _hex4(self):
        value = 0
        for _ in range(4):
            if self.pos >= self.end or self.raw[self.pos] not in _HEX:
                raise ValueError("malformed unicode escape")
            digit = self.raw[self.pos]
            self.pos += 1
            value = value * 16 + (digit - 48 if digit <= 57
                                  else (digit | 32) - 87)
        return value

    def _utf8_sequence(self, out):
        """Validate one raw UTF-8 sequence at pos; copy it to out if
        out is not None. Rejects overlong forms, surrogates, and
        codepoints above U+10FFFF, matching strict UTF-8 decoding."""
        lead = self.raw[self.pos]
        if 0xC2 <= lead <= 0xDF:
            extra, codepoint, floor = 1, lead & 0x1F, 0x80
        elif 0xE0 <= lead <= 0xEF:
            extra, codepoint, floor = 2, lead & 0x0F, 0x800
        elif 0xF0 <= lead <= 0xF4:
            extra, codepoint, floor = 3, lead & 0x07, 0x10000
        else:
            raise ValueError("malformed utf-8")
        if self.pos + extra >= self.end:
            raise ValueError("malformed utf-8")
        for i in range(1, extra + 1):
            cont = self.raw[self.pos + i]
            if not 0x80 <= cont <= 0xBF:
                raise ValueError("malformed utf-8")
            codepoint = (codepoint << 6) | (cont & 0x3F)
        if (codepoint < floor or codepoint > 0x10FFFF
                or 0xD800 <= codepoint <= 0xDFFF):
            raise ValueError("malformed utf-8")
        if out is not None:
            for i in range(extra + 1):
                out.append(self.raw[self.pos + i])
        self.pos += extra + 1

    def _string(self, out):
        """Parse a JSON string at pos. If out is a bytearray the
        decoded UTF-8 is appended to it; if out is None the string is
        only validated and skipped, copying nothing."""
        self._expect(0x22)  # opening quote
        while True:
            if self.pos >= self.end:
                raise ValueError("unterminated string")
            byte = self.raw[self.pos]
            if byte == 0x22:
                self.pos += 1
                return
            if byte == 0x5C:  # backslash escape
                self.pos += 1
                if self.pos >= self.end:
                    raise ValueError("unterminated escape")
                esc = self.raw[self.pos]
                self.pos += 1
                simple = {0x22: 0x22, 0x5C: 0x5C, 0x2F: 0x2F, 0x62: 0x08,
                          0x66: 0x0C, 0x6E: 0x0A, 0x72: 0x0D, 0x74: 0x09}
                if esc in simple:
                    if out is not None:
                        out.append(simple[esc])
                elif esc == 0x75:  # \uXXXX
                    codepoint = self._hex4()
                    if 0xD800 <= codepoint <= 0xDBFF:
                        # High surrogate: only valid paired with \uDC00-DFFF.
                        if (self.pos + 1 < self.end
                                and self.raw[self.pos] == 0x5C
                                and self.raw[self.pos + 1] == 0x75):
                            self.pos += 2
                            low = self._hex4()
                            if not 0xDC00 <= low <= 0xDFFF:
                                raise ValueError("lone surrogate")
                            codepoint = (0x10000
                                         + ((codepoint - 0xD800) << 10)
                                         + (low - 0xDC00))
                        else:
                            raise ValueError("lone surrogate")
                    elif 0xDC00 <= codepoint <= 0xDFFF:
                        raise ValueError("lone surrogate")
                    if out is not None:
                        _append_utf8(out, codepoint)
                else:
                    raise ValueError("malformed escape")
            elif byte < 0x20:
                raise ValueError("control character in string")
            elif byte < 0x80:
                if out is not None:
                    out.append(byte)
                self.pos += 1
            else:
                self._utf8_sequence(out)

    def _literal(self, word):
        for expected in word:
            if self._peek() != expected:
                raise ValueError("malformed literal")
            self.pos += 1

    def _number(self):
        if self._peek() == 0x2D:  # -
            self.pos += 1
        if self._peek() == 0x30:  # 0
            self.pos += 1
        elif 0x31 <= self._peek() <= 0x39:
            while 0x30 <= self._peek() <= 0x39:
                self.pos += 1
        else:
            raise ValueError("malformed number")
        if self._peek() == 0x2E:  # fraction
            self.pos += 1
            if not 0x30 <= self._peek() <= 0x39:
                raise ValueError("malformed number")
            while 0x30 <= self._peek() <= 0x39:
                self.pos += 1
        if self._peek() in (0x65, 0x45):  # exponent
            self.pos += 1
            if self._peek() in (0x2B, 0x2D):
                self.pos += 1
            if not 0x30 <= self._peek() <= 0x39:
                raise ValueError("malformed number")
            while 0x30 <= self._peek() <= 0x39:
                self.pos += 1

    def skip_value(self, depth=0):
        """Validate and skip any JSON value, copying nothing."""
        if depth > 32:
            raise ValueError("body nested too deeply")
        self._ws()
        byte = self._peek()
        if byte == 0x22:
            self._string(None)
        elif byte == 0x7B:  # object
            self.pos += 1
            self._ws()
            if self._peek() == 0x7D:
                self.pos += 1
                return
            while True:
                self._ws()
                self._string(None)
                self._ws()
                self._expect(0x3A)
                self.skip_value(depth + 1)
                self._ws()
                if self._peek() == 0x2C:
                    self.pos += 1
                    continue
                self._expect(0x7D)
                return
        elif byte == 0x5B:  # array
            self.pos += 1
            self._ws()
            if self._peek() == 0x5D:
                self.pos += 1
                return
            while True:
                self.skip_value(depth + 1)
                self._ws()
                if self._peek() == 0x2C:
                    self.pos += 1
                    continue
                self._expect(0x5D)
                return
        elif byte == 0x74:
            self._literal(b"true")
        elif byte == 0x66:
            self._literal(b"false")
        elif byte == 0x6E:
            self._literal(b"null")
        elif byte == 0x2D or 0x30 <= byte <= 0x39:
            self._number()
        else:
            raise ValueError("malformed body")


def extract_passphrase(raw, passphrase):
    """Extract {"passphrase": "..."} from raw into passphrase.

    raw is the request-body bytearray (zeroed by the caller);
    passphrase is a bytearray filled in place and zeroed by the
    caller after use. No str/bytes copy of the passphrase is created.
    A missing key leaves passphrase empty; a non-string value, a
    non-object body, or any malformed JSON raises ValueError.
    """
    parser = _BodyParser(raw)
    parser._ws()
    parser._expect(0x7B)  # top-level object only
    parser._ws()
    if parser._peek() == 0x7D:
        parser.pos += 1
    else:
        while True:
            parser._ws()
            key = bytearray()
            try:
                parser._string(key)
                is_passphrase = key == bytearray(b"passphrase")
            finally:
                _zero(key)
            parser._ws()
            parser._expect(0x3A)  # :
            parser._ws()
            if is_passphrase:
                if parser._peek() != 0x22:
                    raise ValueError("passphrase must be a string")
                _zero(passphrase)  # duplicate key: last wins
                del passphrase[:]
                parser._string(passphrase)
            else:
                parser.skip_value()
            parser._ws()
            if parser._peek() == 0x2C:
                parser.pos += 1
                continue
            parser._expect(0x7D)
            break
    parser._ws()
    if parser.pos != parser.end:
        raise ValueError("trailing data after body")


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
    br"|maximum number of tries exceeded"
    br"|failed to unlock", re.I)
# cryptroot-unlock's interactive prompt is "Please unlock disk
# <name>: " -- it contains neither "passphrase" nor "password", so
# matching only those words never fired and the passphrase went out
# on the 10s fallback instead of at the prompt (2026-12-26).
_PROMPT_RE = re.compile(br"please unlock disk|passphrase|password", re.I)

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
    for index, target in enumerate(INITRAMFS_TARGETS, 1):
        if index > 1 and status() == "up":
            # The first route may have unlocked without confirming;
            # never offer the passphrase again once the core is up.
            return True, "unlocked", "unlocked"
        if not tcp_open(target, 22, 3):
            print(f"unlock target {index}: outcome=unreachable sent=False",
                  flush=True)
            failures.append(("unreachable", "initramfs unreachable"))
            continue
        # -tt is load-bearing: with a remote command ssh allocates no
        # remote tty by default, even when its own stdin is a pty, and
        # cryptroot-unlock then takes its non-interactive path
        # (cat > passfifo), which waits for stdin EOF. This code never
        # sends EOF, so askpass never received a complete passphrase,
        # every attempt burned the full deadline on both targets, and
        # the result read "unknown" (proven live 2026-12-26; manual
        # interactive SSH worked). -tt forces the remote tty, so
        # cryptroot-unlock prompts and reads one line, as manual use.
        cmd = ["ssh", "-tt", "-i", str(SSH_KEY),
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
        deadline = started + 60
        classified = None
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
                # Classify as soon as a verdict is in the output:
                # interactive cryptroot-unlock re-prompts after a
                # rejection instead of exiting, so waiting for exit
                # would burn the whole deadline on a known answer.
                _scrub(out, passphrase)
                classified = _classify_unlock_output(out)
                if classified:
                    break
            else:
                proc.kill()
            if proc.poll() is None:
                if classified:
                    proc.kill()
                    proc.wait()
                else:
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
        outcome = classified or _classify_unlock_output(out)
        _zero(out)
        # Per-target verdict for the journal: outcome/sent/duration
        # only, never output text or anything passphrase-derived.
        print(f"unlock target {index}: outcome={outcome or 'unknown'} "
              f"sent={sent} secs={time.monotonic() - started:.1f}",
              flush=True)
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
        ip = _canonical_ip(self.client_address[0])
        if ip is None or not allowed(ip):
            print(f"denied device {ip or self.client_address[0]}",
                  flush=True)  # IP only, never credentials
            self._send(403, json.dumps({"ok": False, "error": "device not enrolled"}))
            return None
        return ip

    def _path(self):
        """Request path, or None if unparseable. urlsplit raises
        ValueError on some malformed targets (e.g. a bad bracketed
        host in a //netloc path) and non-ASCII targets arrive
        latin-1-decoded; neither may crash the handler."""
        try:
            return urlsplit(self.path).path
        except (ValueError, UnicodeError):
            return None

    def do_GET(self):
        try:
            self._do_GET()
        except (ValueError, UnicodeError):
            self._send(400, json.dumps({"ok": False, "error": "bad request"}))

    def _do_GET(self):
        if self._gate() is None:
            return
        path = self._path()
        if path is None:
            self._send(400, json.dumps({"ok": False, "error": "bad request"}))
        elif path in ("/", "/index.html"):
            self._send_file("index.html", "text/html; charset=utf-8")
        elif path == "/three.min.js":
            self._send_file("three.min.js", "text/javascript")
        elif path == "/api/status":
            self._send(200, json.dumps({"ok": True, "state": status(),
                                        "ts": time.time()}))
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
        try:
            self._do_POST()
        except (ValueError, UnicodeError):
            self._send(400, json.dumps({"ok": False, "error": "bad request"}))

    def _do_POST(self):
        ip = self._gate()
        if ip is None:
            return
        path = self._path()
        if path is None:
            self._send(400, json.dumps({"ok": False, "error": "bad request"}))
            return
        if path != "/api/unlock":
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
        # leave an immutable bytes copy) and extract the passphrase
        # at the byte level into its own bytearray: json.loads is
        # never used on the body, so the passphrase is never
        # materialized as a str (G10). The raw body is zeroed before
        # any status probe or SSH attempt.
        raw = bytearray(length)
        passphrase = bytearray()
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
            extract_passphrase(raw, passphrase)
        except (ValueError, RecursionError, UnicodeError):
            _zero(passphrase)
            self._send(400, json.dumps({"ok": False, "error": "bad request"}))
            return
        finally:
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
        self._ip_counts = {}  # canonical ip -> live connections
        self._ip_lock = threading.Lock()
        super().__init__(address, handler)

    def _acquire_ip_slot(self, client_address):
        """Per-source cap (G9), checked before the global cap so one
        flooding source cannot consume slots other devices need.
        Returns the canonical IP key to release, or None if this
        source is already at its cap. Loopback gets the higher
        bounded cap (see MAX_CONNECTIONS_LOOPBACK)."""
        ip = _canonical_ip(client_address[0]) or str(client_address[0])
        try:
            cap = (MAX_CONNECTIONS_LOOPBACK
                   if ipaddress.ip_address(ip).is_loopback
                   else MAX_CONNECTIONS_PER_IP)
        except ValueError:
            cap = MAX_CONNECTIONS_PER_IP
        with self._ip_lock:
            if self._ip_counts.get(ip, 0) >= cap:
                return None
            self._ip_counts[ip] = self._ip_counts.get(ip, 0) + 1
            return ip

    def _release_ip_slot(self, ip):
        with self._ip_lock:
            remaining = self._ip_counts.get(ip, 0) - 1
            if remaining > 0:
                self._ip_counts[ip] = remaining
            else:
                self._ip_counts.pop(ip, None)

    def process_request(self, request, client_address):
        ip = self._acquire_ip_slot(client_address)
        if ip is None:
            # This source is at its cap: close promptly, leaving the
            # global slots for other enrolled devices.
            self.shutdown_request(request)
            return
        if not self._slots.acquire(blocking=False):
            self._release_ip_slot(ip)
            self.shutdown_request(request)
            return
        thread = threading.Thread(
            target=self._serve_connection,
            args=(request, client_address, ip),
            daemon=True,
        )
        try:
            thread.start()
        except RuntimeError:
            self._slots.release()
            self._release_ip_slot(ip)
            self.shutdown_request(request)

    def _serve_connection(self, request, client_address, ip):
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
            except (ssl.SSLError, OSError, HTTPException,
                    ValueError, UnicodeError):
                # Client went away, timed out, or sent malformed /
                # non-ASCII request bytes header parsing rejects.
                # The connection dies; the server and slots do not.
                pass
            finally:
                self.shutdown_request(tls)
        finally:
            self._slots.release()
            self._release_ip_slot(ip)


def main():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(CERT, KEY)
    httpd = UnlockHTTPSServer(("0.0.0.0", PORT), Handler, ctx)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
