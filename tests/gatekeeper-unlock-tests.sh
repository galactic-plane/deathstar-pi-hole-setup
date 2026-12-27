#!/bin/bash
#===============================================================================
# File: gatekeeper-unlock-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the gatekeeper appliance's unlock page (gatekeeper/unlock/):
#              only enrolled devices are answered, a missing or invalid local
#              config fails closed, unlock is refused unless the core waits for
#              it, one at a time and at most 5 times in 10 minutes per device,
#              and the passphrase reaches only the SSH session's input (never
#              its arguments, its environment, a file or a log). The page keeps
#              nothing, loads its own copy of Three.js, and runs its hyperspace
#              warp to the Bridge (with node, without a browser). Also that the
#              secret files stay ignored. unlock-tests.sh is the Death Star
#              Pi's own boot unlock.
#
#              The server runs on a free localhost port; the core, its initramfs
#              and ssh are stand-ins, and the devices' addresses are made up.
#
# Usage: ./tests/gatekeeper-unlock-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# T_NAME, T_TMP and T_ROOT belong to lib/harness.sh
# shellcheck disable=SC2034,SC2154

T_NAME="gatekeeper-unlock"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

UNLOCK="${T_ROOT}/gatekeeper/unlock"

t_section "the unlock server"
if ! command -v python3 >/dev/null 2>&1; then
    t_skip "the unlock server" "python3 is missing"
elif ! python3 -c 'import pty, fcntl' >/dev/null 2>&1; then
    t_skip "the unlock server" "this system has no pseudo-terminals"
elif [[ ! -f "${UNLOCK}/unlock_server.py" ]]; then
    t_fail "gatekeeper/unlock/unlock_server.py is missing"
else
    mkdir -p "${T_TMP}/unlock/bin" "${T_TMP}/unlock/tmp" "${T_TMP}/home"
    cp "${UNLOCK}/unlock_server.py" "${UNLOCK}/index.html" "${UNLOCK}/three.min.js" \
        "${UNLOCK}/local_config.example.json" "${T_TMP}/unlock/"
    cp "${UNLOCK}/enroll.py" "${T_TMP}/unlock/" 2>/dev/null || true
    # The Python part prints "name<TAB>got<TAB>want" lines, checked below
    HOME="${T_TMP}/home" TMPDIR="${T_TMP}/unlock/tmp" PYTHONDONTWRITEBYTECODE=1 \
        timeout 400 python3 - "${T_TMP}/unlock" >"${T_TMP}/results" <<'PY'
import contextlib
import hashlib
import http.client
import io
import json
import os
import pathlib
import re
import socket
import sqlite3
import subprocess
import sys
import threading
import time
import uuid
import xml.dom.minidom

here = pathlib.Path(sys.argv[1]).resolve()
sys.path.insert(0, str(here))
out = sys.stdout


def attempt(name, fn, want):
    try:
        got = fn()
    except Exception as e:
        got = "raised %s" % type(e).__name__
    print(name, got, want, sep="\t", file=out, flush=True)


# Hermetic: every name other than loopback that reaches the resolver is recorded and refused
looked_up = []
real_getaddrinfo = socket.getaddrinfo


def guarded_getaddrinfo(host, *args, **kwargs):
    if host not in ("127.0.0.1", "::1", "localhost", "", None):
        looked_up.append(host)
        raise OSError("no network in tests")
    return real_getaddrinfo(host, *args, **kwargs)


socket.getaddrinfo = guarded_getaddrinfo

import unlock_server as u

CANARY = "canary-" + uuid.uuid4().hex
log = io.StringIO()
# The server's own messages go to the log, never into the results
contextlib.redirect_stdout(log).__enter__()
contextlib.redirect_stderr(log).__enter__()
REAL_TCP = u.tcp_open
REAL_BANNER = getattr(u, "ssh_banner", None)
PROMPT = "Please unlock disk cryptroot: "
CONFIRM_DEFAULTS = (u.CONFIRM_POLLS, u.CONFIRM_INTERVAL)
u.CONFIRM_POLLS, u.CONFIRM_INTERVAL = 1, 0  # one quick poll after an inconclusive session

# The stand-in for ssh: records its arguments, environment and a hash of what is typed into it, asks for
# the passphrase as cryptroot-unlock does and answers what $FAKE_ANSWER says; $FAKE_NOPROMPT is printed
# and ssh exits before asking for anything. $FAKE_REPROMPT asks again after the answer and waits, as an
# interactive cryptroot-unlock does after a rejection. $FAKE_ECHO writes the typed line back in one piece:
# left to the terminal it can arrive split, and only a whole echo is scrubbed
calls = here / "ssh-calls.jsonl"
fake = here / "bin" / "ssh"
fake.write_text("""#!%s
import hashlib, json, os, sys, termios, time
early = os.environ.get("FAKE_NOPROMPT")
if not early or os.environ.get("FAKE_EARLY_ONCE") and "initramfs-node" not in " ".join(sys.argv):
    early = None
    if os.environ.get("FAKE_ECHO"):
        mode = termios.tcgetattr(0)
        mode[3] &= ~termios.ECHO
        termios.tcsetattr(0, termios.TCSANOW, mode)
    print(%r, end="", flush=True)
typed = "" if early else sys.stdin.readline().rstrip("\\n")
if os.environ.get("FAKE_ECHO"):
    print(typed, flush=True)
with open(%r, "a") as fh:
    fh.write(json.dumps({"argv": sys.argv[1:], "env": dict(os.environ),
                         "typed": hashlib.sha256(typed.encode()).hexdigest()}) + "\\n")
if early:
    print(early, flush=True)
    sys.exit(255)
print(os.environ.get("FAKE_ANSWER") or "cryptsetup: cryptroot set up successfully", flush=True)
if os.environ.get("FAKE_REPROMPT"):
    print(%r, end="", flush=True)
    time.sleep(40)
""" % (sys.executable, PROMPT, str(calls), PROMPT))
fake.chmod(0o755)
os.environ["PATH"] = "%s%s%s" % (here / "bin", os.pathsep, os.environ["PATH"])


def ssh_calls():
    return [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []


SCHEMA = """CREATE TABLE enrolled_devices (id INTEGER PRIMARY KEY, ip TEXT NOT NULL UNIQUE, label TEXT NOT NULL,
            enabled INTEGER NOT NULL, source TEXT, created_at TEXT, updated_at TEXT)"""


def make_db(path, rows=(("192.0.2.50", 1), ("192.0.2.51", 0)), version=1, schema=SCHEMA):
    path.unlink(missing_ok=True)
    db = sqlite3.connect(str(path))
    db.execute(schema)
    if "ip" in schema.split("(")[1]:
        db.executemany("INSERT INTO enrolled_devices (ip, label, enabled) VALUES (?, 'made-up', ?)", rows)
    db.execute("PRAGMA user_version = %d" % version)
    db.commit()
    db.close()


def loaded(config):
    path = here / "local_config.json"
    if config is None:
        path.unlink(missing_ok=True)
    else:
        path.write_text(config)
    got = u._load_local_config()
    return got[0], got[1], u.allowed("192.0.2.9")


closed = ([], [], False)
for label, config in (("missing", None), ("not JSON", "{"), ("a list", "[1]"),
                      ("with a core target that is not a pair",
                       '{"core_targets": ["x"], "allowed_ips": ["192.0.2.1"]}')):
    attempt("a local config %s fails closed: loopback only, no targets" % label, lambda: loaded(config), closed)


def no_targets():
    u.INITRAMFS_TARGETS = []
    return u.ssh_unlock(bytearray(b"x")), ssh_calls()


attempt("without targets nothing is run", no_targets, ((False, "initramfs unreachable", "unreachable"), []))

example = json.loads((here / "local_config.example.json").read_text())


def placeholders_only():
    values = example["initramfs_targets"] + [h for h, _ in example["core_targets"]] + example["allowed_ips"]
    return sorted(example), [v for v in values
                             if v not in ("127.0.0.1", "::1") and not re.fullmatch(r"<[a-z-]+>", v)]


attempt("the example config holds placeholders only", placeholders_only,
        (["allowed_ips", "core_targets", "initramfs_targets"], []))


def example_copied():
    (here / "local_config.json").write_text(json.dumps(example))
    u.INITRAMFS_TARGETS, u.CORE_TARGETS = u._load_local_config()[:2]
    return u.status(), u.allowed("192.0.2.9")


# Made-up devices and a made-up core; NET holds what answers on the network, dropbear on every SSH port
NET = set()
u.tcp_open = lambda host, port, timeout=2.0: (host, port) in NET
u.ssh_banner = lambda host, port, timeout=1.5: b"SSH-2.0-dropbear_2025.88\r\n" if (host, port) in NET else None
attempt("the example copied as it is reaches nothing and enrolls no address", example_copied, ("down", False))

(here / "local_config.json").write_text(json.dumps({
    "initramfs_targets": ["initramfs-node", "core-lan"],
    "core_targets": [["core-node", 22], ["core-lan", 22]], "allowed_ips": ["192.0.2.60"]}))
u.INITRAMFS_TARGETS, u.CORE_TARGETS = u._load_local_config()[:2]
WAITING = ("core-lan", "initramfs-node")

DB = here / "enrolled.db"
make_db(DB)


def enrolled(*addresses):
    return [u.allowed(a) for a in addresses]


attempt("only an enabled device in enrolled.db is allowed: not a disabled one, an absent one or a config entry",
        lambda: enrolled("192.0.2.50", "192.0.2.51", "192.0.2.52", "192.0.2.60", "127.0.0.1"),
        [True, False, False, False, True])


def broken_databases():
    results = []
    DB.unlink()
    results.append(enrolled("192.0.2.50", "127.0.0.1") + [DB.exists()])
    DB.write_bytes(b"not a database")
    results.append(enrolled("192.0.2.50"))
    make_db(DB, version=2)
    results.append(enrolled("192.0.2.50"))
    make_db(DB, schema="CREATE TABLE enrolled_devices (name TEXT)")
    results.append(enrolled("192.0.2.50"))
    make_db(DB)
    return results


attempt("a missing, corrupt or wrong-schema database denies every device but loopback, and creates nothing",
        broken_databases, [[False, True, False], [False], [False], [False]])


def cli(*args):
    return subprocess.run([sys.executable, str(here / "enroll.py"), *args], capture_output=True, text=True,
                          timeout=60)


def cli_never_creates():
    DB.unlink()
    codes = [cli(*a).returncode for a in (("list",), ("enroll", "192.0.2.70", "new"), ("revoke", "192.0.2.50"))]
    created = DB.exists()
    DB.write_bytes(b"junk")
    codes.append(cli("enroll", "192.0.2.70", "new").returncode)
    make_db(DB, version=3)
    codes.append(cli("list").returncode)
    make_db(DB)
    return codes, created


attempt("enroll.py fails on a missing, corrupt or wrong-version database and never creates one",
        cli_never_creates, ([1] * 5, False))


def round_trip():
    make_db(DB, rows=())
    for old in here.glob("enrolled.db.bak-*"):
        old.unlink()
    steps = []
    for action in (("enroll", "192.0.2.70", "made-up phone"), ("disable", "192.0.2.70"),
                   ("enable", "192.0.2.70"), ("revoke", "192.0.2.70")):
        steps.append((cli(*action).returncode, u.allowed("192.0.2.70")))
    backups = sorted(here.glob("enrolled.db.bak-*"))
    return (steps, len(backups), sorted({oct(b.stat().st_mode & 0o777) for b in backups}),
            oct(DB.stat().st_mode & 0o777), cli("revoke", "192.0.2.70").returncode)


attempt("enroll, disable, enable and revoke round-trip, each after a 0600 backup", round_trip,
        ([(0, True), (0, False), (0, True), (0, False)], 4, ["0o600"], "0o600", 1))
attempt("enroll.py refuses loopback, unspecified and multicast addresses",
        lambda: [cli("enroll", a, "x").returncode for a in ("127.0.0.1", "0.0.0.0", "224.%d.0.1" % 0, "::1")],
        [1] * 4)
make_db(DB)


def net(*hosts):
    NET.clear()
    NET.update((h, 22) for h in hosts)


def status_for(*hosts):
    net(*hosts)
    return u.status()


attempt("status: up, waiting or down",
        lambda: [status_for("core-node"), status_for(*WAITING), status_for()], ["up", "waiting", "down"])

server = u.ThreadingHTTPServer(("127.0.0.1", 0), u.Handler)
server.daemon_threads = True
threading.Thread(target=server.serve_forever, daemon=True).start()
bodies = []


def request(path, body=None, method="GET", ctype="application/json"):
    conn = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=60)
    conn.request(method, path, body=body, headers={"Content-Type": ctype} if body is not None else {})
    response = conn.getresponse()
    data = response.read()
    bodies.append(data)
    return response.status, dict(response.getheaders()), data


def unlock(passphrase=CANARY):
    code, _, data = request("/api/unlock", json.dumps({"passphrase": passphrase}), "POST")
    return code, json.loads(data)


def from_device(address, path, method):
    class Probe(u.Handler):
        def __init__(self):
            self.client_address, self.path, self.code = (address, 0), path, None
            self.headers = {"Content-Length": "19", "Content-Type": "application/json"}
            self.rfile = io.BytesIO(b'{"passphrase": "p"}')

        def _send(self, code, body, ctype="application/json"):
            self.code = code

    probe = Probe()
    (probe.do_GET if method == "GET" else probe.do_POST)()
    return probe.code


net(*WAITING)
attempt("a device that is not enrolled gets nothing, and nothing is run for it",
        lambda: ([from_device("192.0.2.9", p, m) for p, m in (("/", "GET"), ("/api/status", "GET"),
                                                              ("/three.min.js", "GET"), ("/api/unlock", "POST"))],
                 ssh_calls()), ([403] * 4, []))
attempt("an enrolled one is answered", lambda: from_device("192.0.2.50", "/api/status", "GET"), 200)


def refusals():
    answers = []
    net("core-node")
    code, body = unlock()
    answers.append((code, body.get("state"), "already up" in body.get("message", "")))
    net()
    code, body = unlock()
    answers.append((code, body.get("state"), "not waiting" in body.get("error", "")))
    net(*WAITING)
    answers.append(unlock("")[0])
    with u._unlock_lock:
        answers.append(unlock()[0])
    return answers, ssh_calls()


attempt("already up, not waiting, empty, or an unlock already running: refused, ssh never run", refusals,
        ([(200, "up", True), (503, "down", True), 400, 409], []))


def unlocked():
    net(*WAITING)
    code, body = unlock()
    call = ssh_calls()[-1]
    return (code, body["ok"], body["message"], len(ssh_calls()),
            call["typed"] == hashlib.sha256(CANARY.encode()).hexdigest(),
            "StrictHostKeyChecking=yes" in call["argv"], call["argv"][-2:])


attempt("a waiting core gets the passphrase on the SSH terminal, with the host key pinned", unlocked,
        (200, True, "unlocked", 1, True, True, ["root@initramfs-node", "cryptroot-unlock"]))


# B-041: without -tt a remote command gets no tty, and cryptroot-unlock waits on stdin for ever
attempt("ssh forces a remote tty, and the passphrase goes out at cryptroot-unlock's own prompt",
        lambda: ("-tt" in ssh_calls()[-1]["argv"], bool(u._PROMPT_RE.search(PROMPT.encode()))), (True, True))


def rejected_fast():
    u._attempts.clear()
    net(*WAITING)
    os.environ["FAKE_ANSWER"] = "No key available with this passphrase."
    os.environ["FAKE_REPROMPT"] = "1"
    started = time.monotonic()
    try:
        answer = unlock()[1]["message"]
    finally:
        del os.environ["FAKE_ANSWER"], os.environ["FAKE_REPROMPT"]
    return answer, time.monotonic() - started < 20


attempt("a rejection is reported at once although cryptroot-unlock asks again", rejected_fast,
        ("passphrase rejected", True))


def host_key_then_success():
    u._attempts.clear()
    net(*WAITING)
    os.environ["FAKE_NOPROMPT"] = "Host key verification failed."
    os.environ["FAKE_EARLY_ONCE"] = "1"
    before = len(ssh_calls())
    try:
        body = unlock()[1]
    finally:
        del os.environ["FAKE_NOPROMPT"], os.environ["FAKE_EARLY_ONCE"]
    return body["message"], [c["argv"][-2] for c in ssh_calls()[before:]]


attempt("a host-key failure on one route still unlocks on the next", host_key_then_success,
        ("unlocked", ["root@initramfs-node", "root@core-lan"]))


def no_second_offer():
    u._attempts.clear()
    states = iter(["waiting"])
    saved, u.status = u.status, lambda: next(states, "up")
    os.environ["FAKE_ANSWER"] = "Connection to host closed."
    saved_polls, u.CONFIRM_POLLS = u.CONFIRM_POLLS, 0
    before = len(ssh_calls())
    try:
        net(*WAITING)
        body = unlock()[1]
    finally:
        u.status, u.CONFIRM_POLLS = saved, saved_polls
        del os.environ["FAKE_ANSWER"]
    return body["message"], len(ssh_calls()) - before


attempt("once the core is up the passphrase is not offered to a second route", no_second_offer, ("unlocked", 1))


def worst_case():
    source = (here / "unlock_server.py").read_text()
    deadline = int(re.search(r"deadline = started \+ (\d+)", source).group(1))
    warp = int(re.search(r"WARP_TIMEOUT_MS=(\d+)", (here / "index.html").read_text()).group(1)) / 1000
    return 2 * (deadline + CONFIRM_DEFAULTS[0] * CONFIRM_DEFAULTS[1]) < warp


attempt("two routes' deadlines and confirmation polls end before the page's warp timeout", worst_case, True)


def rate_limit():
    before = len(ssh_calls())
    os.environ["FAKE_ANSWER"] = "No key available with this passphrase."
    try:
        answers = [unlock()[1]["message"] for _ in range(4)]
        sixth = unlock()[0]
        ran = len(ssh_calls()) - before
        other = from_device("192.0.2.50", "/api/unlock", "POST")
        real = time.time
        time.time = lambda: real() + u.RATE_WINDOW + 1
        try:
            later = unlock()[0]
        finally:
            time.time = real
    finally:
        del os.environ["FAKE_ANSWER"]
    return answers, sixth, ran, other != 429, later


attempt("five attempts in ten minutes per device, then refused without running ssh", rate_limit,
        (["passphrase rejected"] * 4, 429, 4, True, 401))


# B-027: requests that all pass the early check while waiting on the status probe are still counted one
# by one, so they cannot collectively pass the limit
def parallel_attempts():
    u._attempts.clear()
    waiting, gate, local, codes = [], threading.Condition(), threading.local(), {}

    def slow_status():
        if not getattr(local, "passed", False):
            local.passed = True
            event = threading.Event()
            with gate:
                waiting.append(event)
                gate.notify_all()
            event.wait(30)
        return "waiting"
    saved, u.status = u.status, slow_status
    os.environ["FAKE_ANSWER"] = "No key available with this passphrase."
    before = len(ssh_calls())
    try:
        threads = [threading.Thread(target=lambda n=n: codes.update({n: unlock()[0]})) for n in range(8)]
        for thread in threads:
            thread.start()
        with gate:
            gate.wait_for(lambda: len(waiting) == len(threads), 30)
        for event in list(waiting):
            done = len(codes)
            event.set()
            deadline = time.time() + 30
            while len(codes) == done and time.time() < deadline:
                time.sleep(0.02)
        for thread in threads:
            thread.join(30)
    finally:
        u.status = saved
        del os.environ["FAKE_ANSWER"]
    return len(ssh_calls()) - before, sorted(codes.values())


attempt("parallel attempts cannot beat the five-in-ten-minutes limit", parallel_attempts,
        (5, [401] * 5 + [429] * 3))


# B-027: what SSH said is reported as it is; only a passphrase rejection says rejected, and nothing
# unproven says accepted
def verdict(answer=None, early=None, hosts=WAITING, initramfs=None, then=None):
    u._attempts.clear()
    saved = u.INITRAMFS_TARGETS, u.status
    if initramfs:
        u.INITRAMFS_TARGETS = initramfs
    if then:
        states = iter(["waiting"])
        u.status = lambda: next(states, then)
    for name, value in (("FAKE_ANSWER", answer), ("FAKE_NOPROMPT", early)):
        if value:
            os.environ[name] = value
    try:
        net(*hosts)
        code, body = unlock()
    finally:
        os.environ.pop("FAKE_ANSWER", None)
        os.environ.pop("FAKE_NOPROMPT", None)
        u.INITRAMFS_TARGETS, u.status = saved
    message = body.get("message", "")
    said = [word for word, found in (
        ("rejected", message == "passphrase rejected"),
        ("accepted", "accepted" in message and "neither accepted" not in message),
        ("host-key", "host key verification failed" in message),
        ("unknown", "unknown" in message),
        ("unreachable", "unreachable" in message)) if found]
    return code, body["ok"], said


HOST_KEY = "Host key verification failed."
attempt("a failed host key check is neither accepted nor rejected", lambda: verdict(early=HOST_KEY),
        (502, False, ["host-key"]))
attempt("a bare SSH failure is not a rejected passphrase",
        lambda: verdict("sign_and_send_pubkey: signing failed"), (502, False, ["unknown"]))
attempt("a session that drops and leaves the core down is unknown, never accepted",
        lambda: verdict("Connection to host closed.", then="down"), (502, False, ["unknown"]))
attempt("ssh ending before the passphrase was sent is unknown",
        lambda: verdict(early="ssh: connect to host: Connection reset by peer"), (502, False, ["unknown"]))
two = ["initramfs-node", "core-lan"]
attempt("a later unreachable route does not hide a host-key or unknown result",
        lambda: [verdict(early=HOST_KEY, hosts=("initramfs-node",), initramfs=two)[2],
                 verdict("something odd", hosts=("initramfs-node",), initramfs=two)[2]],
        [["host-key"], ["unknown"]])
def echoed():
    u._attempts.clear()
    net(*WAITING)
    os.environ["FAKE_ECHO"] = "1"
    try:
        return unlock("bad password " + CANARY)[0]
    finally:
        del os.environ["FAKE_ECHO"]


attempt("a passphrase echoed by the terminal cannot decide the verdict", echoed, 200)


def text_plain():
    u._attempts.clear()
    net(*WAITING)
    before = len(ssh_calls())
    code = request("/api/unlock", json.dumps({"passphrase": CANARY}), "POST", "text/plain")[0]
    return code, len(ssh_calls()) - before


attempt("only a JSON post is taken, so another site's form post runs nothing", text_plain, (415, 0))


def buffers_zeroed():
    u._attempts.clear()
    net(*WAITING)
    made = []

    class Tracked(bytearray):
        def __init__(self, *args):
            super().__init__(*args)
            made.append(self)
    seen, real_status = [], u.status

    def status():
        seen.append(any(b'"passphrase"' in bytes(buf) for buf in made))
        return real_status()
    u.bytearray, u.status = Tracked, status
    try:
        unlock()
    finally:
        del u.bytearray
        u.status = real_status
    return (bool(made), seen[:1], any(CANARY.encode() in bytes(buf) for buf in made))


attempt("the request body is zeroed before any probe, and no buffer keeps the passphrase", buffers_zeroed,
        (True, [False], False))


def headers_sent():
    _, headers, _ = request("/")
    return (headers.get("Cache-Control", "").startswith("no-store"), headers.get("X-Frame-Options"),
            headers.get("Referrer-Policy"), "default-src 'self'" in headers.get("Content-Security-Policy", ""),
            "Set-Cookie" in headers)


attempt("nothing is cached, framed or remembered", headers_sent, (True, "DENY", "no-referrer", True, False))


def three():
    code, headers, data = request("/three.min.js")
    head = data[:600].decode()
    return (code, headers.get("Content-Type"), data == (here / "three.min.js").read_bytes(),
            "@license" in head, "SPDX-License-Identifier: MIT" in head, "Three.js Authors" in head)


attempt("Three.js is served from the appliance, its MIT header intact", three,
        (200, "text/javascript", True, True, True, True))
page = (here / "index.html").read_text()
attempt("the page loads its script and icons from the appliance or inline",
        lambda: [url[:5] for url in re.findall(r'<(?:script|link|img)\b[^>]*?\b(?:src|href)="([^"]*)"', page)],
        ["data:", "/favi", "/thre"])
attempt("the passkey field is never autofilled, and the page stores nothing and leaves paste alone",
        lambda: (re.findall(r'<(?:form|input)\b[^>]*\bautocomplete="(\w+)"', page),
                 [w for w in ("localStorage", "sessionStorage", "indexedDB", "document.cookie", "onpaste",
                              "'paste'") if w in page]),
        (["off", "off"], []))


def favicon():
    got = []
    for path in ("/favicon.svg", "/favicon.ico"):
        code, headers, data = request(path)
        got.append((code, headers.get("Content-Type"), xml.dom.minidom.parseString(data).documentElement.tagName))
    linked = re.search(r'<link rel="icon" type="image/svg\+xml" href="data:image/svg\+xml,', page) is not None
    return got, linked


attempt("the Death Star favicon is served and linked", favicon,
        ([(200, "image/svg+xml", "svg")] * 2, True))
server.shutdown()


def leaks():
    secret = CANARY.encode()
    found = [p.name for p in here.rglob("*") if p.is_file() and secret in p.read_bytes()]
    runs = ssh_calls()
    found += ["argv" for c in runs if CANARY in " ".join(c["argv"])]
    found += ["env" for c in runs if any(CANARY in value for value in c["env"].values())]
    found += ["log"] if CANARY in log.getvalue() else []
    found += ["answer" for b in bodies if secret in b]
    return found, len(runs) > 0


attempt("the passphrase is in no argument, environment, file, log or answer", leaks, ([], True))


def logged():
    lines = (re.sub(r"\d+\.\d+\.\d+\.\d+", "IP", line) for line in log.getvalue().splitlines() if line)
    return sorted({re.sub(r"^unlock target \d: outcome=[\w-]+ sent=(True|False)( secs=\d+\.\d)?$",
                          "target verdict", line) for line in lines})


attempt("requests are not logged: only refused devices, attempts, each route's outcome, sent and seconds, and a "
        "database error's class", logged,
        ["denied device IP", "enrolled db lookup failed: DatabaseError",
         "enrolled db lookup failed: OperationalError", "enrolled db lookup failed: ValueError", "target verdict",
         "unlock attempt from IP: host-key", "unlock attempt from IP: rejected",
         "unlock attempt from IP: unknown", "unlock attempt from IP: unlocked"])
attempt("no invented host name was looked up", lambda: looked_up, [])


# B-027: the shared LAN address answers both in the initramfs (dropbear) and on the booted core, so its
# SSH banner says which; the tailnet nodes are authoritative. The LAN side is a real localhost socket
def banner_server(banner):
    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    if banner is None:  # a port nothing listens on
        return listener
    listener.listen(16)
    held = []

    def serve():
        while True:
            try:
                conn, _ = listener.accept()
            except OSError:
                return
            held.append(conn)
            if banner:
                conn.sendall(banner)
    threading.Thread(target=serve, daemon=True).start()
    return listener


u.tcp_open = lambda host, port, timeout=2.0: (REAL_TCP(host, port, timeout) if host == "127.0.0.1"
                                              else (host, port) in NET)
u.ssh_banner = lambda host, port, timeout=1.5: (
    REAL_BANNER(host, port, timeout) if host == "127.0.0.1"
    else b"SSH-2.0-dropbear_2025.88\r\n" if (host, port) in NET else None)


def lan_status(banner, *tailnet):
    listener = banner_server(banner)
    saved = u.INITRAMFS_TARGETS, u.CORE_TARGETS
    u.INITRAMFS_TARGETS = ["tail-init", "127.0.0.1"]
    u.CORE_TARGETS = [("tail-core", 22), ("127.0.0.1", listener.getsockname()[1])]
    if banner is None:
        listener.close()
    net(*tailnet)
    try:
        return u.status()
    finally:
        u.INITRAMFS_TARGETS, u.CORE_TARGETS = saved
        listener.close()


DROPBEAR, OPENSSH = b"SSH-2.0-dropbear_2025.88\r\n", b"SSH-2.0-OpenSSH_10.0p2 Debian-7\r\n"
attempt("on the LAN alone, dropbear is waiting, OpenSSH is up and anything else is waiting",
        lambda: [lan_status(b) for b in (DROPBEAR, OPENSSH, b"SSH-2.0-mystery\r\n", b"", None)],
        ["waiting", "up", "waiting", "waiting", "down"])
attempt("a tailnet node that answers decides, whatever the LAN says",
        lambda: [lan_status(DROPBEAR, "tail-core"), lan_status(OPENSSH, "tail-init")], ["up", "waiting"])
print("done", "yes", "yes", sep="\t", file=out, flush=True)
PY
    t_eq "the Python checks ran to the end" "$?" 0
    t_has "every Python check reported" "$(<"${T_TMP}/results")" $'done\tyes\tyes'
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/results"
fi

#===============================================================================
t_section "the unlock page's HTTPS server, started as main() starts it"
#===============================================================================
if ! command -v python3 >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
    t_skip "stalled TLS clients and the connection cap" "python3 or openssl is missing"
elif [[ -f "${UNLOCK}/unlock_server.py" ]]; then
    mkdir -p "${T_TMP}/tls-unlock"
    cp "${UNLOCK}/unlock_server.py" "${UNLOCK}/index.html" "${T_TMP}/tls-unlock/"
    HOME="${T_TMP}/home" PYTHONDONTWRITEBYTECODE=1 timeout 120 python3 - "${T_TMP}/tls-unlock" >"${T_TMP}/tls" <<'PY'
import http.client
import pathlib
import socket
import ssl
import subprocess
import sys
import time

here = pathlib.Path(sys.argv[1]).resolve()
subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=localhost",
                "-keyout", str(here / "key.pem"), "-out", str(here / "cert.pem")], check=True, capture_output=True)
with socket.socket() as s:
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
source = (here / "unlock_server.py").read_text()
for old, new in (("\nPORT = 8443\n", "\nPORT = %d\n" % port), ('("0.0.0.0", PORT)', '("127.0.0.1", PORT)')):
    assert old in source, old
    source = source.replace(old, new)
(here / "unlock_tls_test.py").write_text(source)
server = subprocess.Popen([sys.executable, str(here / "unlock_tls_test.py")],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def connect():
    return socket.create_connection(("127.0.0.1", port), timeout=2)


def page():
    context = ssl.create_default_context()
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    try:
        conn = http.client.HTTPSConnection("127.0.0.1", port, context=context, timeout=5)
        conn.request("GET", "/favicon.svg")
        return conn.getresponse().status
    except OSError as e:
        return type(e).__name__


def closed(sock):
    sock.settimeout(0.2)
    try:
        return sock.recv(1) == b""
    except ConnectionResetError:
        return True
    except OSError:
        return False


try:
    deadline = time.time() + 30
    while time.time() < deadline:
        try:
            connect().close()
            break
        except OSError:
            time.sleep(0.1)
    time.sleep(0.5)
    silent = []
    for _ in range(40):
        try:
            silent.append(connect())
        except OSError:
            break
    time.sleep(2)
    print("connections over the source's cap are closed at once, the others wait for their handshake",
          (len(silent), sum(closed(s) for s in silent)), (40, 28), sep="\t")
    for sock in silent:
        sock.close()
    time.sleep(1)
    opened = time.time()
    stalled = connect()
    time.sleep(0.5)
    print("the page answers while a client stalls in the TLS handshake", page(), 200, sep="\t")
    stalled.settimeout(25)
    try:
        data = stalled.recv(1)
    except ConnectionResetError:
        data = b""
    except socket.timeout:
        data = "still open"
    print("and the stalled client is dropped after the handshake timeout",
          (data, 5 <= time.time() - opened <= 20), (b"", True), sep="\t")
finally:
    server.kill()
    server.wait()
print("done", "yes", "yes", sep="\t")
PY
    t_eq "the HTTPS checks ran to the end" "$?" 0
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/tls"
fi

#===============================================================================
t_section "the unlock page's warp to the Bridge, run from index.html"
#===============================================================================
if ! command -v node >/dev/null 2>&1; then
    t_skip "the unlock page's script" "node is missing"
elif [[ ! -f "${UNLOCK}/index.html" ]]; then
    t_fail "gatekeeper/unlock/index.html is missing"
else
    timeout 60 node - "${T_ROOT}" >"${T_TMP}/warp" <<'JS'
const fs = require("fs");
const [root] = process.argv.slice(-1);
const { check } = require(root + "/tests/lib/page.js");
const page = fs.readFileSync(root + "/gatekeeper/unlock/index.html", "utf8");
// The script up to the 3D scene: the passkey, status and warp logic
const script = page.split("<script>\n")[1].split("/* ---- Three.js blue hologram Death Star ---- */")[0] + "})();";
const BRIDGE = "https://bridge.empire:8443/";
const settle = () => new Promise(resolve => setImmediate(resolve));

async function open(options = {}) {
    const w = {clock: 1000, core: "down", reply: null, sent: [], redirects: [], timers: [], listeners: {}};
    const classes = new Set();
    const on = target => (type, fn) => { w.listeners[target + " " + type] = fn; };
    const els = {pass: {value: "left over"}, btn: {disabled: false}, msg: {textContent: ""}, dot: {},
                 stateText: {textContent: ""}, form: {addEventListener: on("form")}};
    const document = {getElementById: id => els[id], addEventListener: on("document"), hidden: false,
                      body: {classList: {add: (...c) => c.forEach(x => classes.add(x)),
                                         remove: (...c) => c.forEach(x => classes.delete(x))}}};
    const json = value => ({ok: true, json: async () => value});
    const fetch = async (url, request) => {
        if (url === "/api/status") {
            if (w.core === "offline") throw new Error("offline");
            return json({ok: true, state: w.core});
        }
        w.sent.push({url, body: request.body, field: els.pass.value, warping: classes.has("warping")});
        const reply = await w.reply;
        if (!reply) throw new Error("offline");
        return json(reply);
    };
    let timerId = 0;
    const intervals = [];
    const setTimer = (fn, ms) => {
        w.timers.push({id: ++timerId, at: w.clock + (ms || 0), fn});
        return timerId;
    };
    // options.queued: a callback already queued when it is cancelled still runs
    const clearTimer = id => { if (!options.queued) w.timers = w.timers.filter(t => t.id !== id); };
    new Function("window", "document", "location", "performance", "setTimeout", "clearTimeout", "setInterval",
                 "fetch", script)(
        {addEventListener: on("window")}, document, {replace: url => w.redirects.push(url)},
        {now: () => w.clock}, setTimer, clearTimer, (fn, ms) => intervals.push({fn, ms}), fetch);
    Object.assign(w, {els, document, warping: () => classes.has("warping")});
    // The page polls every 2 s and checks separately whether the last answer went stale
    w.poll = async core => { if (core) w.core = core; await intervals.find(i => i.ms === 2000).fn(); };
    w.stale = () => intervals.filter(i => i.ms !== 2000).forEach(i => i.fn());
    // Time passes: the timers due by then run in order
    w.pass = async ms => {
        const end = w.clock + ms;
        for (;;) {
            w.timers.sort((a, b) => a.at - b.at);
            if (!w.timers.length || w.timers[0].at > end) break;
            const timer = w.timers.shift();
            w.clock = timer.at;
            timer.fn();
        }
        w.clock = end;
        await settle();
    };
    w.submit = async value => {
        els.pass.value = value;
        await w.listeners["form submit"]({preventDefault: () => {}});
        await settle();
    };
    await settle();
    return w;
}

(async () => {
    await check("the passkey field is emptied on load, page show, page hide and tab hide", async () => {
        const w = await open();
        const values = [w.els.pass.value];
        w.document.hidden = true;
        for (const event of ["window pageshow", "window pagehide", "document visibilitychange"]) {
            w.els.pass.value = "typed";
            w.listeners[event]();
            values.push(w.els.pass.value);
        }
        return values;
    }, ["", "", "", ""]);
    await check("core already up: warp after about 2.5 s up, then on to the Bridge", async () => {
        const w = await open();
        await w.poll("up");
        const atOnce = w.warping();
        w.clock += 2500;
        await w.poll();
        const warping = w.warping(), early = w.redirects.length;
        await w.pass(5000);
        return [atOnce, warping, early, w.redirects];
    }, [false, true, 0, [BRIDGE]]);
    await check("submit: the field is emptied first, warp starts, the Bridge only once the core is up", async () => {
        const w = await open();
        await w.poll("waiting");
        w.reply = {ok: true, state: "waiting", message: "unlocked"};
        await w.submit("secret");
        const sent = w.sent[0];
        await w.pass(60000);
        await w.poll("down");
        const before = [w.redirects.length, w.warping(), w.els.btn.disabled];
        await w.poll("up");
        await w.pass(5000);
        return [sent.url, JSON.parse(sent.body).passphrase, sent.field, sent.warping, before, w.redirects];
    }, ["/api/unlock", "secret", "", true, [0, true, true], [BRIDGE]]);
    await check("a refused passkey stops the warp with the error, and nothing redirects", async () => {
        const w = await open();
        await w.poll("waiting");
        w.reply = {ok: false, message: "passphrase rejected"};
        await w.submit("secret");
        await w.pass(60000);
        await w.poll("waiting");
        return [w.warping(), w.els.msg.textContent, w.redirects, w.els.btn.disabled];
    }, [false, "passphrase rejected", [], false]);
    await check("a failed transmission stops the warp", async () => {
        const w = await open();
        await w.poll("waiting");
        await w.submit("secret");
        await w.pass(60000);
        return [w.warping(), w.els.msg.textContent, w.redirects];
    }, [false, "Transmission failed or timed out — result unknown, check status before retrying", []]);
    await check("a status gone stale is unknown and cancels the Bridge exit", async () => {
        const w = await open();
        await w.poll("up");
        w.clock += 2500;
        await w.poll();
        w.clock += 8000;
        w.stale();
        await w.pass(10000);
        return [w.redirects.length, w.warping(), w.els.stateText.textContent];
    }, [0, false, "Gatekeeper status stale — core state unknown"]);
    await check("a warp that never verifies the core ends after 180 s, honestly", async () => {
        const w = await open();
        await w.poll("waiting");
        w.reply = {ok: true, state: "waiting", message: "unlocked"};
        await w.submit("secret");
        await w.pass(179000);
        const still = w.warping();
        await w.pass(2000);
        return [still, w.warping(), w.els.msg.textContent.startsWith("Warp timed out"), w.redirects];
    }, [true, false, true, []]);
    await check("an empty passkey sends nothing", async () => {
        const w = await open();
        await w.poll("waiting");
        await w.submit("");
        return [w.sent.length, w.warping()];
    }, [0, false]);

    // B-027: the Bridge only on a core that is still verified up when the redirect fires
    const exiting = async options => {
        const w = await open(options);
        await w.poll("up");
        w.clock += 2500;
        await w.poll();
        return w;
    };
    await check("auto-warp: losing the core before the redirect cancels it, even once queued", async () => {
        const results = [];
        for (const options of [{}, {queued: true}]) {
            for (const lost of ["down", "offline"]) {
                const w = await exiting(options);
                await w.poll(lost);
                await w.pass(10000);
                results.push([w.redirects.length, w.warping()]);
            }
        }
        return results;
    }, [[0, false], [0, false], [0, false], [0, false]]);
    await check("auto-warp: losing the core during the exit fade cancels the redirect", async () => {
        const w = await exiting();
        await w.pass(3300);
        await w.poll("down");
        await w.pass(10000);
        return [w.redirects.length, w.warping()];
    }, [0, false]);
    await check("an accepted unlock keeps warping when up is lost, and goes on once up again", async () => {
        const w = await open();
        await w.poll("waiting");
        w.reply = {ok: true, state: "waiting", message: "unlocked"};
        await w.submit("secret");
        await w.poll("up");
        await w.poll("down");
        await w.pass(10000);
        const held = [w.redirects.length, w.warping()];
        await w.poll("up");
        await w.pass(10000);
        return [held, w.redirects];
    }, [[0, true], [BRIDGE]]);
    await check("a passkey refused after a poll saw up stops the warp, and nothing redirects", async () => {
        const w = await open();
        await w.poll("waiting");
        let answer;
        w.reply = new Promise(resolve => { answer = resolve; });
        const submitted = w.submit("secret");
        await settle();
        await w.poll("up");
        w.core = "waiting";
        answer({ok: false, message: "passphrase rejected"});
        await submitted;
        await w.pass(10000);
        return [w.redirects.length, w.warping(), w.els.msg.textContent];
    }, [0, false, "passphrase rejected"]);
    console.log("done\tyes\tyes");
})();
JS
    t_eq "the page checks ran to the end" "$?" 0
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/warp"
fi

#===============================================================================
t_section "the appliance's secrets stay out"
#===============================================================================
if ! command -v git >/dev/null 2>&1 || ! git -C "${T_ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    t_skip "the ignore rules" "this is not a git checkout"
else
    for file in cert.pem key.pem id_ed25519_unlock id_ed25519_unlock.pub initramfs_known_hosts local_config.json; do
        t_ok "gatekeeper/unlock/${file} is ignored" \
            git -C "${T_ROOT}" check-ignore -q --no-index "gatekeeper/unlock/${file}"
    done
    for file in unlock_server.py enroll.py index.html three.min.js local_config.example.json \
        gatekeeper-unlock.service; do
        t_not "gatekeeper/unlock/${file} is not ignored" \
            git -C "${T_ROOT}" check-ignore -q --no-index "gatekeeper/unlock/${file}"
    done
    for file in enrolled.db enrolled.db.bak-20260101-000000-enroll; do
        t_ok "gatekeeper/unlock/${file} is ignored" \
            git -C "${T_ROOT}" check-ignore -q --no-index "gatekeeper/unlock/${file}"
    done
fi

t_finish
