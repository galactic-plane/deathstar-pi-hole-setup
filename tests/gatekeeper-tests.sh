#!/bin/bash
#===============================================================================
# File: gatekeeper-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the gatekeeper appliance's status API (gatekeeper/), of
#              the Bridge's Gatekeeper tab that reads it (bridge/gatekeeper_tab.py
#              and index.html), and of the check that keeps setup.sh, update.sh
#              and remove.sh off the appliance.
#
#              The API runs on a free localhost port with a made-up token and
#              stand-ins for every command it runs; client addresses for its
#              source check are made up too. Of setup.sh, update.sh and remove.sh
#              only the lines up to the appliance check run, with fake system
#              commands.
#
# Usage: ./tests/gatekeeper-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# T_NAME, T_TMP, T_ROOT and T_PI belong to lib/harness.sh
# shellcheck disable=SC2034,SC2154

T_NAME="gatekeeper"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

t_section "the status API and the Bridge's Gatekeeper tab"
if ! command -v python3 >/dev/null 2>&1; then
    t_skip "the status API and the tab" "python3 is missing"
else
    mkdir -p "${T_TMP}/api" "${T_TMP}/bridge"
    cp "${T_ROOT}/gatekeeper/gatekeeper_api.py" "${T_TMP}/api/" 2>/dev/null || true
    cp "${T_ROOT}/bridge/gatekeeper_tab.py" "${T_TMP}/bridge/" 2>/dev/null || true
    # The Python part prints "name<TAB>got<TAB>want" lines, checked below
    PYTHONDONTWRITEBYTECODE=1 timeout 120 python3 - "${T_TMP}/api" "${T_TMP}/bridge" "${T_ROOT}" >"${T_TMP}/results" <<'PY'
import http.client
import json
import pathlib
import re
import socket
import sqlite3
import sys
import threading
import time
import uuid

api_dir, tab_dir, root = (pathlib.Path(p) for p in sys.argv[1:4])
sys.path[:0] = [str(api_dir), str(tab_dir)]


def attempt(name, fn, want):
    try:
        got = fn()
    except Exception as e:
        got = "raised %s" % type(e).__name__
    print(name, got, want, sep="\t")


gk = tab = None
try:
    import gatekeeper_api as gk
    import gatekeeper_tab as tab
except ImportError:
    pass

asked = []
ANSWERS = {
    ("ip", "-j", "addr"): json.dumps([{"ifname": "eth0", "addr_info": [{"family": "inet", "local": "192.0.2.5"}]}]),
    ("tailscale", "status", "--json"): json.dumps({
        "BackendState": "Running", "Self": {"HostName": "appliance", "TailscaleIPs": ["192.0.2.6"]},
        "Peer": {"a": {"Online": True}, "b": {"Online": False}}}),
    ("tailscale", "version"): "1.90.1\n  go version",
    ("apt", "list", "--upgradable"): "Listing...\nopenssl/stable 3.5.1 arm64 [upgradable from: 3.5.0]",
    ("sudo", "-n", "ufw", "status"): "Status: active",
    ("ss", "-tlnH"): "LISTEN 0 128 0.0.0.0:22 0.0.0.0:*",
    ("vcgencmd", "get_throttled"): "throttled=0xe0000",
}


def stand_in(cmd, timeout=8):
    asked.append(tuple(cmd))
    if cmd[:2] == ["systemctl", "is-active"]:
        return UNITS.get(cmd[2], "active")
    return ANSWERS.get(tuple(cmd), "")


# apt's answer with its exit status, and /etc/ufw/ufw.conf: what this machine has is never read
UNITS = {}
APT = [0, "Listing...\nopenssl/stable 3.5.1 arm64 [upgradable from: 3.5.0]", ""]
UFW_CONF = ["# comment\nENABLED=yes\nLOGLEVEL=low"]


def stand_in_rc(cmd, timeout=8):
    asked.append(tuple(cmd))
    return tuple(APT)


def stand_in_read(real):
    return lambda path, default="": UFW_CONF[0] if str(path) == "/etc/ufw/ufw.conf" else real(path, default)


key = uuid.uuid4().hex
hits = []
server = None
real_run_rc = getattr(gk, "run_rc", None)
try:
    gk.run = stand_in
    gk.run_rc = stand_in_rc
    gk.read = stand_in_read(gk.read)
    gk.TOKEN_FILE = api_dir / "token"
    gk.TOKEN_FILE.write_text(key + "\n")
    gk.JOB_FILE = api_dir / "job.json"

    class Counting(gk.Handler):
        def do_GET(self):
            hits.append((self.path, self.headers.get("Authorization")))
            super().do_GET()

    server = gk.ThreadingHTTPServer(("127.0.0.1", 0), Counting)
    threading.Thread(target=server.serve_forever, daemon=True).start()
except AttributeError:
    pass


def request(path, auth=None, method="GET"):
    conn = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=30)
    conn.request(method, path, headers={"Authorization": auth} if auth else {})
    response = conn.getresponse()
    body = response.read()
    return response.status, (json.loads(body) if body[:1] == b"{" else None)


def refused_without_token():
    codes = [request("/api/v1/status", auth)[0] for auth in (None, "Bearer " + key[::-1], key, "Bearer " + key)]
    gk.TOKEN_FILE.write_text("")
    codes.append(request("/api/v1/status", "Bearer ")[0])
    gk.TOKEN_FILE.unlink()
    codes.append(request("/health", "Bearer " + key)[0])
    gk.TOKEN_FILE.write_text(key + "\n")
    return codes


attempt("only the right bearer token is answered, and none when the token file is empty or gone",
        refused_without_token, [401, 401, 401, 200, 401, 401])
attempt("only /api/v1/actions takes a POST",
        lambda: request("/api/v1/status", "Bearer " + key, "POST")[0], 404)

# Addresses are assembled here so that no real-looking one is written into the repository
ALLOWED = ["127.0.0.1", "::1", "192.168.%d.%d" % (0, 20), "100.%d.0.9" % 64, "100.%d.255.254" % 127,
           "fd7a:115c:" + "a1e0::5"]
REFUSED = ["192.168.%d.20" % 1, "10.%d.0.7" % 1, "172.%d.0.7" % 16, "100.%d.0.9" % 128, "100.%d.0.9" % 63,
           "8.8.8.8", "192.0.2.1", "fe80::1", "2001:db8::1"]


def answered_from(address, auth):
    class Probe(gk.Handler):
        def __init__(self):
            self.client_address, self.path, self.headers = (address, 0), "/health", {"Authorization": auth}
            self.code = None

        def _send(self, code, obj):
            self.code = code

    probe = Probe()
    probe.do_GET()
    return probe.code


attempt("LAN, tailnet and loopback sources are answered",
        lambda: [answered_from(a, "Bearer " + key) for a in ALLOWED], [200] * len(ALLOWED))
attempt("any other source is refused, even with the token",
        lambda: [answered_from(a, "Bearer " + key) for a in REFUSED], [403] * len(REFUSED))


def status():
    return request("/api/v1/status", "Bearer " + key)[1]


def shape():
    s = status()
    vitals, ts, sw = s["vitals"], s["tailscale"], s["software"]
    return (sorted(s), vitals["throttled"], (ts["state"], ts["peers_online"], ts["peers_total"]),
            sw["upgradable"], sw["ufw_active"], sorted(set(sw["services"].values())))


attempt("the status has vitals, Tailscale, software and the maintenance job as the commands answered", shape,
        (["maintenance", "ok", "software", "tailscale", "vitals"], False, ("Running", 1, 2),
         [{"name": "openssl", "candidate": "3.5.1"}], True, ["active"]))


def fields_the_tab_reads():
    page = (root / "bridge" / "index.html").read_text()
    block = page.split("/* ---- Gatekeeper tab ---- */", 1)[1].split('if(location.hash==="#gatekeeper")', 1)[0]
    s = status()
    missing = []
    for prefix, part in (("v", "vitals"), ("sw", "software"), ("ts", "tailscale")):
        missing += sorted("%s.%s" % (prefix, f) for f in set(re.findall(r"\b%s\.(\w+)" % prefix, block))
                          if f not in s[part])
    for dotted, quoted in re.findall(r'\bsvc(?:\.(\w+)|\["([\w.-]+)"\])', block):
        if (dotted or quoted) not in s["software"]["services"]:
            missing.append("svc." + (dotted or quoted))
    return missing


attempt("every field the Gatekeeper tab reads is in the status", fields_the_tab_reads, [])

READ_ONLY = [("ip", "-j", "addr"), ("tailscale", "status", "--json"), ("tailscale", "version"),
             ("apt", "list", "--upgradable"), ("systemctl", "is-active"), ("systemctl", "--failed"),
             ("systemctl", "--version"), ("ss", "-tlnH"), ("sudo", "-n", "ufw", "status"),
             ("vcgencmd", "get_throttled"), ("python3", "--version"), ("openssl", "version"),
             ("bash", "-c", "dpkg -l | grep -c '^ii'")]
attempt("the API runs only commands that read",
        lambda: (bool(asked), sorted({" ".join(c) for c in asked if not any(c[:len(r)] == r for r in READ_ONLY)})),
        (True, []))

# B-030: the action routes. run_helper is a stand-in here; its command line is checked on its own
real_run_helper = getattr(gk, "run_helper", None)
helped = []


def helper_stand_in(arg, timeout=300):
    helped.append(arg)
    return {"ok": True, "action": arg}


gk.run_helper = helper_stand_in


def post(body, auth="Bearer " + key, path="/api/v1/actions"):
    conn = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=30)
    data = body if isinstance(body, str) else json.dumps(body)
    conn.request("POST", path, body=data, headers={"Authorization": auth} if auth else {})
    response = conn.getresponse()
    response.read()
    return response.status


def action_auth():
    helped.clear()
    codes = [post({"action": "reboot"}, None), post({"action": "reboot"}, "Bearer " + key[::-1]),
             request("/api/v1/cleanup")[0]]
    for address in ("198.51.100.7", "10.%d.0.7" % 1):
        class Probe(gk.Handler):
            def __init__(self):
                self.client_address, self.path, self.code = (address, 0), "/api/v1/actions", None
                self.headers = {"Authorization": "Bearer " + key, "Content-Length": "20"}

            def _send(self, code, obj):
                self.code = code
        probe = Probe()
        probe.do_POST()
        codes.append(probe.code)
    return codes, helped


attempt("actions and the cleanup inventory need the token and an allowed source, and run nothing without",
        action_auth, ([401, 401, 401, 403, 403], []))


def refused_actions():
    helped.clear()
    bodies = ["", "not json", "[]", '"reboot"', "x" * 5000, {"action": "shell"}, {"action": "clean"},
              {"action": "clean", "category": "all; reboot"}, {"action": "clean", "category": "../tmp"},
              {"action": "clean-tmp"}, {"action": ["reboot"]}, {"action": "update-run"},
              {"action": "inventory"}]
    return sorted(set(post(b) for b in bodies)), helped


attempt("only the allowlisted actions and categories are taken", refused_actions, ([400], []))


def allowed_actions():
    helped.clear()
    codes = [post({"action": "clean", "category": c}) for c in
             ("all", "apt_cache", "journal", "tmp", "user_cache", "autoremove")]
    codes += [post({"action": a}) for a in ("restart-unlock", "restart-api", "reboot", "update-everything")]
    codes += [post({"action": "reboot", "dry_run": True}),
              post({"action": "clean", "category": "tmp", "dry_run": True}),
              post({"action": "reboot", "category": "tmp; rm -rf /"})]
    cleanup = request("/api/v1/cleanup", "Bearer " + key)[1]
    return sorted(set(codes)), helped, cleanup["action"]


attempt("each allowed action reaches the helper as its one fixed name", allowed_actions,
        ([200], ["clean-all", "clean-apt_cache", "clean-journal", "clean-tmp", "clean-user_cache",
                 "clean-autoremove", "restart-unlock", "restart-api", "reboot", "update-everything", "reboot-dry",
                 "clean-tmp-dry", "reboot", "inventory"], "inventory"))


def helper_command():
    ran = []
    real = gk.subprocess.run
    gk.subprocess.run = lambda cmd, **kw: ran.append(cmd) or gk.subprocess.CompletedProcess(
        cmd, 0, 'noise\n{"ok": true}\n', "")
    try:
        answers = [real_run_helper("clean-tmp"), real_run_helper("reboot-dry")]
        gk.subprocess.run = lambda cmd, **kw: gk.subprocess.CompletedProcess(cmd, 1, "", "sudo: a password")
        answers.append(real_run_helper("reboot")["ok"])
    finally:
        gk.subprocess.run = real
    return answers, ran[0]


attempt("the helper runs only through sudo and systemd-run with a fixed command line, and no result is a failure",
        helper_command,
        ([{"ok": True}, {"ok": True}, False],
         ["sudo", "-n", "/usr/bin/systemd-run", "--wait", "--collect", "--pipe", "--quiet",
          "--unit=gatekeeper-maint-clean-tmp", "/usr/local/sbin/gatekeeper-maintenance", "clean-tmp"]))


def job_in_status():
    gk.JOB_FILE.write_text(json.dumps({"state": "done", "finished_at": 1}))
    try:
        return status()["maintenance"]["job"]
    finally:
        gk.JOB_FILE.unlink()


attempt("the status carries the update job", job_in_status, {"state": "done", "finished_at": 1})


def throttled(raw):
    gk.run = lambda cmd, timeout=8: "throttled=%s" % raw if raw else ""
    try:
        return gk.throttled_now()
    finally:
        gk.run = stand_in


for raw, want in (("0x0", False), ("0xe0000", False), ("0xf0000", False), ("0x1", True), ("0x2", True),
                  ("0x4", True), ("0x8", True), ("0xe0004", True), ("", None), ("zz", None)):
    attempt("appliance throttled for get_throttled %r" % raw, lambda: throttled(raw), want)


# B-026: what the appliance cannot prove reads unknown
def software_with(conf=None, unit="active", apt=None):
    UFW_CONF[0] = "ENABLED=yes" if conf is None else conf
    UNITS["ufw"] = unit
    APT[:] = apt or [0, "Listing...", ""]
    gk._cache["software"] = None
    return status()["software"]


def firewall(conf, unit="active"):
    sw = software_with(conf, unit)
    return sw["ufw_active"], bool(sw.get("ufw_detail"))


for label, conf, unit, want in (
        ("ENABLED=no is off, even with the unit still active", "ENABLED=no", "active", False),
        ("ENABLED=yes with the unit active is on", "ENABLED=yes", "active", True),
        ("ENABLED=yes with the unit inactive is unproven", "ENABLED=yes", "inactive", None),
        ("an unreadable ufw.conf is unknown", "", "active", None),
        ("an ENABLED= that is neither is unknown", "ENABLED=maybe", "active", None)):
    attempt("appliance firewall: %s" % label, lambda: firewall(conf, unit), (want, True))


def updates(*apt):
    sw = software_with(apt=list(apt))
    error = sw.get("apt_error") or ""
    return sw["upgradable"], sw["upgradable_count"], "exit %d" % apt[0] in error, "Could not get lock" in error


attempt("a failed apt check is unknown with its error, never an empty list",
        lambda: updates(100, "", "E: Could not get lock /var/lib/apt/lists/lock"), (None, None, True, True))
attempt("apt answering nothing at all is unknown too", lambda: updates(0, "", ""), (None, None, True, False))
attempt("apt listing nothing to upgrade is up to date", lambda: updates(0, "Listing...", ""),
        ([], 0, False, False))
attempt("a command that cannot run is a failure with its reason, not empty output",
        lambda: (lambda r: (r[0] != 0, "FileNotFoundError" in r[2]))(real_run_rc(["no-such-command-here"])),
        (True, True))

# The page renders these three states; the Bridge's tab payload is written for it below
page_replies = {}
for name, kwargs in (("off", {"conf": "ENABLED=no"}), ("unproven", {"unit": "inactive"}),
                     ("apt_failed", {"apt": [100, "", "E: Could not get lock"]}), ("good", {})):
    try:
        page_replies[name] = dict(ok=True, configured=True, fetched_at=1, vitals={}, tailscale={},
                                  software=software_with(**kwargs))
    except Exception:
        page_replies[name] = {"ok": False, "error": "no status"}
software_with()


# The Bridge's side of the tab, against the API above
def url():
    return "http://127.0.0.1:%d/" % server.server_address[1]


def configure(**values):
    (tab_dir / "local_config.json").write_text(json.dumps(values))


def pull():
    tab._cache["at"] = 0
    # A failed GET backs off the next ones (B-033); these checks start from no backoff
    getattr(tab, "_note_success", lambda: None)()
    return tab.payload()


def not_configured():
    answers = [tab.payload()]
    configure(gatekeeper_url=url())
    answers.append(tab.payload())
    return [(a["ok"], "not configured" in a["error"]) for a in answers]


attempt("without URL and token the tab says it is not configured", not_configured, [(False, True)] * 2)


def unconfigured(values):
    configure(**values)
    hits.clear()
    tab._cache.update(at=0, data=None)
    out = tab.payload()
    return out["ok"], out.get("configured"), "not configured" in out["error"], hits


example_config = json.loads((root / "bridge" / "local_config.example.json").read_text())
for label, values in (("the example config copied as it is", example_config),
                      ("no URL", {"gatekeeper_token": key}), ("a placeholder token", {
                          "gatekeeper_url": url(), "gatekeeper_token": "<gatekeeper-api-token>"}),
                      ("a URL that is not HTTP", {"gatekeeper_url": "gatekeeper.invalid:8787",
                                                  "gatekeeper_token": key})):
    attempt("%s: not configured, and nothing is asked" % label, lambda: unconfigured(values),
            (False, False, True, []))
page_replies["placeholder"] = tab.payload()


def configured_flags():
    configure(gatekeeper_url=url(), gatekeeper_token=key)
    reached = pull()
    configure(gatekeeper_url=url(), gatekeeper_token=key[::-1])
    stale = pull()
    tab._cache.update(at=0, data=None)
    unreachable = tab.payload()
    page_replies["offline"] = unreachable
    return reached.get("configured"), stale.get("configured"), stale["stale"], unreachable.get("configured")


attempt("a configured tab says so, whether the appliance answers or not", configured_flags,
        (True, True, True, True))
(tab_dir.parent / "gk-page.json").write_text(json.dumps(page_replies))


def configured():
    configure(gatekeeper_url=url(), gatekeeper_token=key)
    hits.clear()
    first = pull()
    again = tab.payload()
    return (first["ok"], "stale" in first, "fetched_at" in first, first["vitals"]["throttled"], again == first,
            hits == [("/api/v1/status", "Bearer " + key)], key in json.dumps(first))


attempt("the tab pulls with the token server-side, caches for a few seconds and never passes the token on",
        configured, (True, False, True, False, True, True, False))


def refused_later():
    good = tab._cache["data"]
    configure(gatekeeper_url=url(), gatekeeper_token=key[::-1])
    out = pull()
    return (out["ok"], out["stale"], "unreachable" in out["error"], out["vitals"] == good["vitals"],
            out["fetched_at"] == good["fetched_at"], key[::-1] in json.dumps(out))


attempt("a failed pull shows the last good data, marked stale with the error", refused_later,
        (True, True, True, True, True, False))


def tab_actions():
    configure(gatekeeper_url=url(), gatekeeper_token=key)
    pull()
    helped.clear()
    hits.clear()
    refused = [tab.action("shell"), tab.action("clean", "all; reboot"), tab.action("clean"),
               tab.action("update-run"), tab.action("inventory")]
    sent = (list(helped), [r["ok"] for r in refused])
    out = [tab.action("clean", "tmp")["ok"], tab.action("reboot", dry_run=True)["ok"],
           tab.cleanup_inventory()["ok"]]
    return sent, out, helped, tab._cache["data"] is None, key in json.dumps(refused)


attempt("the tab refuses anything off the allowlist before it leaves the Bridge, and passes the rest on",
        tab_actions,
        (([], [False] * 5), [True, True, True], ["clean-tmp", "reboot-dry", "inventory"], True, False))


def not_configured_actions():
    configure(gatekeeper_url="<gatekeeper-api-url>", gatekeeper_token="<gatekeeper-api-token>")
    helped.clear()
    try:
        out = [tab.action("reboot"), tab.cleanup_inventory()]
    finally:
        configure(gatekeeper_url=url(), gatekeeper_token=key)
    return [(a["ok"], a.get("configured")) for a in out], helped


attempt("an unconfigured tab sends no action", not_configured_actions, ([(False, False)] * 2, []))


def never_reached():
    server.shutdown()
    server.server_close()
    tab._cache.update(at=0, data=None)
    out = tab.payload()
    return out["ok"], "unreachable" in out["error"], "stale" in out


attempt("with nothing to show yet an unreachable appliance is an error", never_reached, (False, True, False))


# B-033: a redirect never carries the token on; bad tokens are throttled; enrollment is the SQLite table
def redirect():
    import http.server as hs
    second = []

    class Target(hs.BaseHTTPRequestHandler):
        def do_GET(self):
            second.append(self.headers.get("Authorization"))
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b'{"ok": true}')

        def log_message(self, *a):
            pass
    target = hs.HTTPServer(("127.0.0.1", 0), Target)

    class Redirect(Target):
        def do_GET(self):
            self.send_response(302)
            self.send_header("Location", "http://127.0.0.1:%d/" % target.server_address[1])
            self.end_headers()
    first = hs.HTTPServer(("127.0.0.1", 0), Redirect)
    for s in (target, first):
        threading.Thread(target=s.serve_forever, daemon=True).start()
    try:
        configure(gatekeeper_url="http://127.0.0.1:%d" % first.server_address[1], gatekeeper_token=key)
        tab._cache.update(at=0, data=None)
        ok = pull()["ok"]
    finally:
        for s in (target, first):
            s.shutdown()
            s.server_close()
    return ok, second


attempt("the Bridge refuses a redirect, so the token is never sent on", redirect, (False, []))

enrolled_server = gk.ThreadingHTTPServer(("127.0.0.1", 0), gk.Handler)
threading.Thread(target=enrolled_server.serve_forever, daemon=True).start()
gk.ENROLLED_DB = api_dir / "enrolled.db"


def api_call(method, path, body=None, auth="Bearer " + key):
    conn = http.client.HTTPConnection("127.0.0.1", enrolled_server.server_address[1], timeout=30)
    conn.request(method, path, body=json.dumps(body) if body else None, headers={"Authorization": auth})
    response = conn.getresponse()
    return response.status, json.loads(response.read())


def missing_db():
    statuses = [api_call("GET", "/api/v1/enrolled")[0],
                api_call("POST", "/api/v1/enrolled", {"action": "enroll", "ip": "192.0.2.7", "label": "x"})[0]]
    created = gk.ENROLLED_DB.exists()
    gk.ENROLLED_DB.write_bytes(b"junk")
    statuses.append(api_call("GET", "/api/v1/enrolled")[0])
    gk.ENROLLED_DB.unlink()
    return statuses, created


attempt("the API fails closed on a missing or corrupt enrolled database and never creates one", missing_db,
        ([500, 500, 500], False))


def round_trip():
    db = sqlite3.connect(str(gk.ENROLLED_DB))
    db.execute("CREATE TABLE enrolled_devices (id INTEGER PRIMARY KEY, ip TEXT NOT NULL UNIQUE, label TEXT NOT NULL,"
               " enabled INTEGER NOT NULL, source TEXT, created_at TEXT, updated_at TEXT)")
    db.execute("PRAGMA user_version = 1")
    db.commit()
    db.close()
    codes = [api_call("POST", "/api/v1/enrolled", {"action": a, "ip": "192.0.2.7", "label": "made-up"})[0]
             for a in ("enroll", "disable", "enable", "revoke", "revoke")]
    listing = api_call("GET", "/api/v1/enrolled")[1]
    backups = list(api_dir.glob("enrolled.db.bak-*"))
    return codes, listing.get("devices", listing.get("enrolled")), len(backups)


attempt("enroll, disable, enable and revoke round-trip through the API, each change backed up", round_trip,
        ([200, 200, 200, 200, 404], [], 4))


def throttled():
    codes = [api_call("GET", "/api/v1/enrolled", auth="Bearer wrong")[0] for _ in range(11)]
    then = api_call("GET", "/api/v1/enrolled")[0]
    gk._clear_auth_failures("127.0.0.1")
    conn = http.client.HTTPConnection("127.0.0.1", enrolled_server.server_address[1], timeout=30)
    conn.putrequest("GET", "/api/v1/enrolled")
    conn.putheader("Authorization", "Bearer \xff\xfe".encode("latin-1"))
    conn.endheaders()
    non_ascii = conn.getresponse().status
    gk._clear_auth_failures("127.0.0.1")
    return codes[:10] == [401] * 10, codes[10], then, non_ascii


attempt("ten bad tokens throttle the source, even for the right one; a non-ASCII token is just 401", throttled,
        (True, 429, 429, 401))
attempt("a still-running helper result is 202, a lock refusal 409, a failure 502",
        lambda: [gk.result_status(r) for r in ({"ok": False, "timed_out": True}, {"ok": False, "still_running": True},
                                               {"ok": False, "already_running": True}, {"ok": False})],
        [202, 202, 409, 502])
enrolled_server.shutdown()


# B-046: partial requests cannot pile up threads or hold one for ever
def started(cls, handler):
    s = cls(("127.0.0.1", 0), handler)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return s


def capped():
    s = started(gk.BoundedThreadingHTTPServer, gk.Handler)
    held = [socket.create_connection(s.server_address, timeout=5) for _ in range(16)]
    try:
        with socket.create_connection(s.server_address, timeout=5) as extra:
            refused = extra.recv(64).split(b"\r\n")[0]
    finally:
        for c in held:
            c.close()
    for _ in range(50):
        conn = http.client.HTTPConnection("127.0.0.1", s.server_address[1], timeout=5)
        try:
            conn.request("GET", "/health")
            status = conn.getresponse().status
        except OSError:
            status = 503
        if status != 503:
            break
        time.sleep(0.1)
    s.shutdown()
    s.server_close()
    return refused, status != 503


attempt("a seventeenth open connection gets 503 at once, and the slots free up again", capped,
        (b"HTTP/1.1 503 Service Unavailable", True))


def read_deadline():
    # One second in place of the shipped value; with no deadline at all there is nothing to shorten
    class Quick(gk.Handler):
        timeout = 1 if gk.Handler.timeout else None

    s = started(gk.ThreadingHTTPServer, Quick)
    with socket.create_connection(s.server_address, timeout=5) as conn:
        conn.sendall(b"GET /health HTTP/1.1\r\n")
        try:
            return conn.recv(64)
        except socket.timeout:
            return "still open"
        finally:
            s.shutdown()
            s.server_close()


attempt("a request that never finishes is dropped", read_deadline, b"")


def served_by():
    import runpy
    import socketserver
    seen = []
    serve, bind = socketserver.BaseServer.serve_forever, socketserver.TCPServer.server_bind

    def loopback(self):
        self.server_address = ("127.0.0.1", 0)
        bind(self)

    socketserver.BaseServer.serve_forever = lambda self, poll_interval=0.5: seen.append(type(self).__name__)
    socketserver.TCPServer.server_bind = loopback
    try:
        runpy.run_path(str(api_dir / "gatekeeper_api.py"), run_name="__main__")
    finally:
        socketserver.BaseServer.serve_forever, socketserver.TCPServer.server_bind = serve, bind
    return seen


attempt("the service itself runs the bounded server", served_by, ["BoundedThreadingHTTPServer"])


def example():
    values = json.loads((root / "bridge" / "local_config.example.json").read_text())
    # known_devices is a list of device objects: each of its strings is a placeholder too
    plain = {k: v for k, v in values.items() if k != "known_devices"}
    plain.update(("known_devices.%s" % k, v) for d in values.get("known_devices", [])
                 for k, v in d.items() if not isinstance(v, bool))
    return (sorted(k for k in values if k.startswith("gatekeeper_")),
            sorted(k for k, v in plain.items() if v != [] and not re.fullmatch(r"<[a-z-]+>", str(v))))


attempt("the example config holds placeholders only, the gatekeeper's included", example,
        (["gatekeeper_token", "gatekeeper_url"], []))
print("done", "yes", "yes", sep="\t", flush=True)
PY
    t_eq "the Python checks ran to the end" "$?" 0
    t_has "every Python check reported" "$(<"${T_TMP}/results")" $'done\tyes\tyes'
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/results"
fi

#===============================================================================
t_section "the root helper, with stand-ins for every command it runs"
#===============================================================================
# The helper's files are redirected into the scratch directory and every command it would run is recorded
# instead of run: nothing here touches apt, systemd, the journal, /tmp of this machine or a reboot
if ! command -v python3 >/dev/null 2>&1; then
    t_skip "the maintenance helper" "python3 is missing"
elif [[ ! -f "${T_ROOT}/gatekeeper/gatekeeper-maintenance" ]]; then
    t_fail "gatekeeper/gatekeeper-maintenance is missing"
else
    mkdir -p "${T_TMP}/appliance-root"
    PYTHONDONTWRITEBYTECODE=1 timeout 120 python3 - "${T_ROOT}" "${T_TMP}/appliance-root" >"${T_TMP}/helper" <<'PY'
import contextlib
import fcntl
import importlib.machinery
import importlib.util
import io
import json
import os
import pathlib
import re
import socket
import sys
import time
import types

root, box = (pathlib.Path(p) for p in sys.argv[1:3])
loader = importlib.machinery.SourceFileLoader("maint", str(root / "gatekeeper" / "gatekeeper-maintenance"))
maint = importlib.util.module_from_spec(importlib.util.spec_from_loader("maint", loader))
loader.exec_module(maint)
sys.path.insert(0, str(root / "gatekeeper"))
sys.path.insert(0, str(root / "bridge"))
import gatekeeper_api as api
import gatekeeper_tab as tab


def attempt(name, fn, want):
    try:
        got = fn()
    except Exception as e:
        got = "raised %s" % type(e).__name__
    print(name, got, want, sep="\t", flush=True)


real_path = pathlib.Path


def mapped(*parts):
    path = real_path(*parts)
    for prefix in ("/var/log", "/var/run"):
        if str(path) == prefix or str(path).startswith(prefix + "/"):
            return real_path(str(box) + str(path))
    return path


calls, answers, seen = [], {}, []


def run(cmd, timeout=180, env=None):
    calls.append(list(cmd))
    line = " ".join(cmd)
    if line == "apt-get -y full-upgrade -o Dpkg::Options::=--force-confold" and maint.JOB_FILE.exists():
        job = json.loads(maint.JOB_FILE.read_text())
        seen.append((job["state"], job["current_step"]))
    for prefix, value in answers.items():
        if line.startswith(prefix):
            return value
    return 0, ""


def refuse(*args, **kwargs):
    raise AssertionError("a real command was about to run: %r" % (args,))


maint.run, maint.Path, maint.subprocess.run = run, mapped, refuse
maint.time = types.SimpleNamespace(time=time.time, sleep=lambda s: None, strftime=time.strftime)
maint.socket = types.SimpleNamespace(create_connection=lambda *a, **k: contextlib.nullcontext())
maint.HOME = home = box / "home" / "gate-keeper"
maint.USER_CACHE = home / ".cache"
maint.JOB_DIR = box / "var" / "lib" / "gatekeeper-maintenance"
maint.JOB_FILE = maint.JOB_DIR / "job.json"
maint.LOG_DIR = box / "var" / "log" / "gatekeeper-maintenance"
maint.LOCK_FILE = box / "lock"
maint.APT_DIR = box / "var" / "cache" / "apt"
maint.TMP_DIRS = (box / "tmp", box / "var" / "tmp")


def main(*argv):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        rc = maint.main(["gatekeeper-maintenance", *argv])
    return rc, json.loads(out.getvalue())


def unknown():
    calls.clear()
    tries = [(), ("purge",), ("clean-tmp", "clean-all"), ("clean-../tmp",), ("clean-tmp; reboot",),
             ("reboot --force",), ("clean",)]
    return sorted({(main(*a)[0], main(*a)[1].get("error")) for a in tries}), calls


attempt("anything but one known action name is refused and runs nothing", unknown,
        ([(2, "unknown action")], []))


def allowlists():
    helper = sorted(c[0] for c in maint.CATEGORIES) + ["all"]
    args = [api.helper_arg("clean", c, d) for c in api.CLEAN_CATEGORIES for d in (False, True)]
    args += [api.helper_arg(a, None, d) for a in api.SIMPLE_ACTIONS for d in (False, True)]
    return (sorted(helper) == sorted(api.CLEAN_CATEGORIES) == sorted(tab.CATEGORIES),
            tuple(api.SIMPLE_ACTIONS) == tuple(tab.ACTIONS),
            [a for a in args + ["inventory"] if a not in maint.ACTIONS])


attempt("the tab, the API and the helper allow the same things", allowlists, (True, True, []))


def sudoers():
    lines = [l for l in (root / "gatekeeper" / "gatekeeper-maintenance.sudoers").read_text().splitlines()
             if l.strip() and not l.startswith("#")]
    exact = re.compile(r"gate-keeper ALL=\(root\) NOPASSWD: /usr/bin/systemd-run --wait --collect --pipe --quiet "
                       r"--unit=gatekeeper-maint-(\S+) %s (\S+)" % re.escape(api.HELPER))
    found = [exact.fullmatch(l) for l in lines]
    allowed = sorted(m.group(2) for m in found if m and m.group(1) == m.group(2))
    args = [api.helper_arg("clean", c, d) for c in api.CLEAN_CATEGORIES for d in (False, True)]
    args += [api.helper_arg(a, None, d) for a in api.SIMPLE_ACTIONS for d in (False, True)]
    return (len(lines), sum(1 for m in found if m), [l for l in lines if re.search(r"[*?\[\]]", l)],
            allowed == sorted(args + ["inventory"]))


attempt("the sudoers template allows exactly the API's command lines, one each, with no wildcard", sudoers,
        (21, 21, [], True))


def unit():
    text = (root / "gatekeeper" / "gatekeeper-api.service").read_text()
    before = text.split("NoNewPrivileges=false")[0]
    return (all(line in text.splitlines() for line in ("NoNewPrivileges=false", "ProtectSystem=strict",
                                                       "ProtectHome=read-only", "PrivateTmp=true")),
            "sudo" in before and "/etc/sudoers.d/gatekeeper-maintenance" in before)


attempt("the API unit keeps its sandbox and says why NoNewPrivileges is off", unit, (True, True))


# A made-up appliance: what every cleanup must keep, and what it may remove
def put(path, text="x", age=0):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    stamp = time.time() - age
    os.utime(path, (stamp, stamp))
    return path


KEPT = [home / "unlock" / n for n in ("local_config.json", "cert.pem", "key.pem", "initramfs_known_hosts",
                                      "unlock_server.py", "backups/local_config.json.bak")]
KEPT += [home / "gatekeeper-api" / n for n in ("token", "gatekeeper_api.py", "gatekeeper_api.py.bak")]
KEPT += [home / ".ssh" / n for n in ("id_ed25519_unlock", "authorized_keys")]
KEPT += [box / "var" / "lib" / "tailscale" / "tailscaled.state", box / "var" / "lib" / "apt" / "lists" /
         "deb_Packages", box / "var" / "log" / "daemon.log", box / "var" / "log" / "journal" / "x" /
         "system-1.journal.gz"]
OLD = 7 * 3600


def build():
    for path in KEPT:
        put(path, str(path.name), OLD)
    cache = maint.USER_CACHE
    put(cache / "shaders" / "a.bin")
    if not (cache / "link-to-unlock").is_symlink():
        os.symlink(home / "unlock", cache / "link-to-unlock")
    tmp = box / "tmp"
    put(tmp / "old.txt", age=OLD)
    put(tmp / "olddir" / "f", age=OLD)
    os.utime(tmp / "olddir", (time.time() - OLD,) * 2)
    put(tmp / "fresh.txt")
    for kept in ("ssh-abc/agent", "systemd-private-x/f"):
        put(tmp / kept, age=OLD)
        os.utime((tmp / kept).parent, (time.time() - OLD,) * 2)
    live = tmp / "app-sockets"
    live.mkdir(parents=True, exist_ok=True)
    if not (live / "s").exists():
        sock = socket.socket(socket.AF_UNIX)
        sock.bind(str(live / "s"))
        sock.close()
    os.utime(live, (time.time() - OLD,) * 2)
    if not (tmp / "link").is_symlink():
        os.symlink(home / "unlock", tmp / "link")
    os.utime(tmp / "link", (time.time() - OLD,) * 2, follow_symlinks=False)
    put(box / "var" / "tmp" / "old.log", age=OLD)
    for name in ("syslog.1", "daemon.log.2.gz", "app.old"):
        put(box / "var" / "log" / name)
    put(maint.APT_DIR / "pkgcache.bin")


def present(*paths):
    return [p.name for p in paths if os.path.lexists(p)]


def lost():
    return [str(p.relative_to(box)) for p in KEPT if not p.is_file() or p.read_text() != p.name]


TMP_REMOVABLE = (box / "tmp" / "old.txt", box / "tmp" / "olddir", box / "tmp" / "link", box / "var" / "tmp" /
                 "old.log")
TMP_KEPT = (box / "tmp" / "fresh.txt", box / "tmp" / "ssh-abc", box / "tmp" / "systemd-private-x",
            box / "tmp" / "app-sockets")
LOGS = tuple(box / "var" / "log" / n for n in ("syslog.1", "daemon.log.2.gz", "app.old"))
AUTOREMOVE = {"apt-get -s autoremove": (0, "Remv libfoo [1.0]\nRemv libbar [2.0]"),
              "dpkg-query": (0, "100\n200"), "apt-get -y autoremove": (0, "Removing libfoo (1.0) ...")}


def listing():
    return sorted(str(p) for p in box.rglob("*"))


def dry_runs():
    build()
    answers.clear()
    answers.update(AUTOREMOVE)
    calls.clear()
    before = listing()
    out = [main("clean-%s-dry" % c)[1] for c in ("all", "apt_cache", "journal", "tmp", "user_cache",
                                                 "autoremove")]
    changing = [c for c in calls if c[:2] in (["apt-get", "clean"], ["apt-get", "-y"])
                or any(a.startswith("--vacuum") for a in c)]
    return ([o["ok"] for o in out], out[0]["would_free_bytes"] > 0, listing() == before, changing)


attempt("dry runs report and change nothing", dry_runs, ([True] * 6, True, True, []))


def clean_all():
    build()
    answers.clear()
    answers.update(AUTOREMOVE)
    calls.clear()
    rc, out = main("clean-all")
    ran = [" ".join(c) for c in calls if c[:2] != ["systemctl", "is-active"]]
    return (rc, out["ok"], lost(), present(*TMP_REMOVABLE), len(present(*TMP_KEPT)), present(*LOGS),
            list(maint.USER_CACHE.iterdir()), present(maint.APT_DIR / "pkgcache.bin"),
            "apt-get clean" in ran, "journalctl --vacuum-size=50M" in ran, "apt-get -y autoremove" in ran,
            [l for l in ran if "purge" in l or "update" in l or "reboot" in l])


attempt("cleaning everything removes only the cleanable and keeps every protected file", clean_all,
        (0, True, [], [], 4, [], [], [], True, True, True, []))


def one_category():
    build()
    calls.clear()
    main("clean-tmp")
    return lost(), present(*TMP_REMOVABLE), present(maint.USER_CACHE / "shaders" / "a.bin", *LOGS)


attempt("one category cleans only itself", one_category,
        ([], [], ["a.bin", "syslog.1", "daemon.log.2.gz", "app.old"]))


def journal_floor():
    answers.clear()
    for path in LOGS:
        path.unlink(missing_ok=True)
    sizes = []
    for reported in ("40.0M", "80.0M"):
        answers["journalctl --disk-usage"] = (0, "Archived and active journals take up %s in the file system."
                                              % reported)
        sizes.append(maint.journal_inv()[0])
    return sizes


attempt("the journal keeps 50 MB: only the excess counts as reclaimable", journal_floor, [0, 30_000_000])


def acted():
    # The helper also asks whether an update unit is active (B-033 G1); not an action
    return [c for c in calls if c[:2] != ["systemctl", "is-active"]]


def scheduled(action):
    calls.clear()
    out = main(action)[1]
    return out["ok"], [re.sub(r"--unit=(\S+)-\d+ ", r"--unit=\1-N ", " ".join(c)) for c in acted()]


attempt("restarts and reboot are scheduled as transient units, and their dry runs run nothing",
        lambda: [scheduled(a) for a in ("reboot-dry", "reboot", "restart-api-dry", "restart-api",
                                        "restart-unlock-dry")],
        [(True, []),
         (True, ["systemd-run --collect --on-active=3s --unit=gatekeeper-reboot-N /usr/bin/systemctl reboot"]),
         (True, []),
         (True, ["systemd-run --collect --on-active=2s --unit=gatekeeper-api-restart-N "
                 "/usr/bin/systemctl restart gatekeeper-api.service"]),
         (True, [])])


def restarted_unlock():
    answers.clear()
    answers["systemctl is-active gatekeeper-unlock"] = (0, "active")
    calls.clear()
    out = main("restart-unlock")[1]
    return out["ok"], out["listening_8443"], acted()[0]


attempt("restarting the unlock site checks it is active and listening", restarted_unlock,
        (True, True, ["systemctl", "restart", "gatekeeper-unlock.service"]))


def update_start():
    answers.clear()
    answers["systemctl is-active gatekeeper-update"] = (0, "active")
    calls.clear()
    busy = main("update-everything")[1]
    started_busy = [c for c in calls if c[0] == "systemd-run"]
    answers.clear()
    calls.clear()
    out = main("update-everything")[1]
    started = acted()
    calls.clear()
    dry = main("update-everything-dry")[1]
    return (busy.get("already_running"), started_busy, out["ok"], started[0], dry["ok"],
            [c for c in acted() if c[:2] != ["apt-get", "-s"]])


attempt("update-everything starts one run, refuses a second, and its dry run only simulates", update_start,
        (True, [], True, ["systemd-run", "--collect", "--unit=gatekeeper-update", api.HELPER, "update-run"],
         True, []))


def update_run(upgrade_rc=0):
    answers.clear()
    answers.update({"apt-get -y full-upgrade": (upgrade_rc, "full-upgrade output"),
                    "rpi-eeprom-update": (1, "BOOTLOADER: update available"),
                    "apt list --upgradable": (0, "Listing..."),
                    "systemctl is-active": (0, "active")})
    put(box / "var" / "run" / "reboot-required")
    put(box / "var" / "run" / "reboot-required.pkgs", "linux-image\n")
    calls.clear()
    seen.clear()
    rc, out = main("update-run")
    job = json.loads(maint.JOB_FILE.read_text())
    ran = [" ".join(c) for c in calls]
    return (job == out["job"], job["state"], [(s["name"], s["ok"]) for s in job["steps"]], seen,
            [c for c in calls if c[0] == "rpi-eeprom-update"],
            (job["eeprom"] or {}).get("update_available"), job["reboot_required"], job["reboot_pkgs"],
            job["upgradable_after"], [l for l in ran if "reboot" in l or "shutdown" in l or "poweroff" in l],
            job["finished_at"] is not None)


attempt("an update run records its steps, checks the EEPROM without applying it, and never reboots",
        update_run,
        (True, "done", [("apt-get update", True), ("apt-get full-upgrade", True), ("apt-get autoremove", True)],
         [("running", "apt-get full-upgrade")], [["rpi-eeprom-update"]], True, True, ["linux-image"], 0, [], True))
attempt("a failed step ends the upgrade, is reported failed, counts nothing from old lists and reboots nothing",
        lambda: update_run(100),
        (True, "failed", [("apt-get update", True), ("apt-get full-upgrade", False)],
         [("running", "apt-get full-upgrade")], [["rpi-eeprom-update"]], True, True, ["linux-image"], None, [],
         True))


def locked():
    calls.clear()
    with open(maint.LOCK_FILE, "w") as held:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
        refused = [(main(a)[0], "already running" in main(a)[1].get("error", ""))
                   for a in ("clean-tmp", "reboot", "restart-api")]
        busy = list(calls)
        allowed = [main("clean-tmp-dry")[0], main("inventory")[0]]
    return refused, busy, allowed


attempt("while one action holds the lock, others that change the box are refused", locked,
        ([(1, True)] * 3, [], [0, 0]))


# B-033: cleanup follows no symlink and crosses no mount; an update job is never reported better than it is
def cache_symlink():
    build()
    maint.USER_CACHE = home / "cache-link"
    try:
        if not maint.USER_CACHE.is_symlink():
            os.symlink(home / "unlock", maint.USER_CACHE)
        answers.clear()
        out = main("clean-user_cache")[1]
    finally:
        maint.USER_CACHE = home / ".cache"
    return out["ok"], lost()


attempt("a symlinked ~/.cache is refused, and its target (~/unlock) keeps every file", cache_symlink, (False, []))


def cache_mount():
    build()
    inside = put(maint.USER_CACHE / "mounted" / "keep.bin")
    real, maint._mountpoints = maint._mountpoints, lambda: {str(maint.USER_CACHE / "mounted")}
    try:
        answers.clear()
        out = main("clean-user_cache")[1]
    finally:
        maint._mountpoints = real
    return out["ok"], inside.exists()


attempt("a mount inside ~/.cache is kept and reported", cache_mount, (False, True))


def update_while_locked():
    calls.clear()
    with open(maint.LOCK_FILE, "w") as held:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
        out = main("update-everything")[1]
    return out["ok"], out.get("already_running"), [c for c in calls if c[0] == "systemd-run"]


attempt("G1: an update is not started while another action holds the lock", update_while_locked, (False, True, []))


def stale_job():
    answers.clear()
    answers["systemctl is-active gatekeeper-update"] = (3, "inactive")
    maint.write_job({"state": "running", "started_at": time.time() - 600})
    job = maint.read_job()
    mode = oct(maint.JOB_FILE.stat().st_mode & 0o777)
    maint.JOB_FILE.write_text("{")
    return job["state"], mode, maint.read_job()["state"]


attempt("G2: a job whose unit died, or a corrupt job file, is unknown; the job file is 0600", stale_job,
        ("unknown", "0o600", "unknown"))
attempt("G3: a failed EEPROM check is neither an update nor up to date",
        lambda: [maint.parse_eeprom(*r)["update_available"] for r in
                 ((1, "rpi-eeprom-update: not found"), (0, "BOOTLOADER: up to date"),
                  (1, "BOOTLOADER: update available"))], [None, False, True])


def failed_fetch():
    answers.clear()
    answers.update({"apt-get update": (0, "W: Failed to fetch http://deb.invalid/x  Could not resolve"),
                    "rpi-eeprom-update": (0, "up to date"), "apt list --upgradable": (0, "Listing..."),
                    "systemctl is-active": (0, "active")})
    calls.clear()
    job = main("update-run")[1]["job"]
    return (job["state"], job["upgradable_after"],
            [c for c in calls if c[:3] == ["apt-get", "-y", "full-upgrade"]])


attempt("G4: an apt-get update that failed to fetch stops the run, with no count from old lists", failed_fetch,
        ("failed", None, []))


def failed_simulation():
    answers.clear()
    answers["apt-get -s autoremove"] = (100, "E: broken")
    out = main("clean-autoremove-dry")[1]
    return out["ok"], "unknown" in json.dumps(out)


attempt("G5: a failed autoremove simulation is unknown, never no orphans", failed_simulation, (False, True))


def nested_recent():
    build()
    put(box / "tmp" / "deep" / "a" / "b" / "new.txt")
    for d in (box / "tmp" / "deep" / "a" / "b", box / "tmp" / "deep" / "a", box / "tmp" / "deep"):
        os.utime(d, (time.time() - OLD,) * 2)
    main("clean-tmp")
    return (box / "tmp" / "deep" / "a" / "b" / "new.txt").exists()


attempt("G6: a recent file at any depth keeps its whole temp item", nested_recent, True)
print("done", "yes", "yes", sep="\t", flush=True)
PY
    t_eq "the helper checks ran to the end" "$?" 0
    t_has "every helper check reported" "$(<"${T_TMP}/helper")" $'done\tyes\tyes'
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/helper"
    if command -v visudo >/dev/null 2>&1; then
        t_ok "visudo accepts the sudoers template" \
            visudo -cf "${T_ROOT}/gatekeeper/gatekeeper-maintenance.sudoers"
    else
        t_skip "visudo on the sudoers template" "visudo is missing"
    fi
fi

#===============================================================================
t_section "the Gatekeeper tab, run from bridge/index.html"
#===============================================================================
if ! command -v node >/dev/null 2>&1; then
    t_skip "the Gatekeeper tab's page" "node is missing"
elif [[ -f "${T_TMP}/gk-page.json" ]]; then
    timeout 60 node - "${T_ROOT}" "${T_TMP}/gk-page.json" >"${T_TMP}/gk-page" <<'JS'
const fs = require("fs");
const [root, file] = process.argv.slice(-2);
const { load, check } = require(root + "/tests/lib/page.js");
const replies = JSON.parse(fs.readFileSync(file, "utf8"));
const page = fs.readFileSync(root + "/bridge/index.html", "utf8");
const line = start => page.split("\n").find(l => l.startsWith(start)) || "";
// The update buttons' shared view logic, and the state it reads
const UPDATE = ["gkElapsedStr", "gkJobRunning", "gkLastResultText", "gkUpdateView", "syncGkUpdateUI"];
const state = (page.match(/^let gkUpdateState = [\s\S]*?\};$/m) || [""])[0] + "\n" + line("let gkBusy");
const ui = load(root + "/bridge/index.html", ["esc", "uptimeStr", "gkKv", "gkBytes", "fetchGatekeeper",
    "renderGkJob", ...UPDATE],
    `const els = {}, $ = id => els[id] || (els[id] = {textContent: "", innerHTML: "", addEventListener() {}});
     let reply; const fetch = async () => ({json: async () => reply});
     els.answer = value => { reply = value; };
     const pct = () => null, fmt = String, fmt1 = String, dateStr = String;
     ${state}`);
const tab = async name => {
    for (const el of Object.values(ui.els)) if (typeof el === "object") el.textContent = el.innerHTML = "";
    ui.els.answer(replies[name]);
    await ui.fetchGatekeeper();
    const text = id => (ui.els[id] || {}).innerHTML || "";
    return {status: ui.els["gk-status"].textContent, network: text("gk-network"), updates: text("gk-updates"),
            count: (ui.els["gk-updates-count"] || {}).textContent || ""};
};
(async () => {
    await check("placeholders read NOT CONFIGURED", async () => (await tab("placeholder")).status,
        "NOT CONFIGURED");
    await check("an appliance that does not answer reads OFFLINE", async () => (await tab("offline")).status,
        "OFFLINE");
    await check("a firewall proven off reads INACTIVE",
        async () => (await tab("off")).network.includes("INACTIVE \u2014 ufw.conf ENABLED=no"), true);
    await check("an unproven firewall reads unknown with why, never INACTIVE",
        async () => {
            const text = (await tab("unproven")).network;
            return [/<span>Firewall \(UFW\)<\/span><b>unknown \u2014 /.test(text), text.includes("INACTIVE")];
        }, [true, false]);
    await check("a failed apt check reads UNKNOWN with the error, never UP TO DATE",
        async () => {
            const page = await tab("apt_failed");
            return [page.count, page.updates.includes("Could not get lock"),
                    page.updates.includes("No package updates waiting")];
        }, ["UNKNOWN", true, false]);
    await check("nothing waiting reads UP TO DATE", async () => (await tab("good")).count, "UP TO DATE");
    await check("only a live pull turns the update buttons on; stale, offline and not configured keep them off",
        async () => {
            replies.stale = Object.assign({}, replies.good, {stale: true, error: "gatekeeper timed out"});
            const got = [];
            for (const name of ["good", "stale", "offline", "placeholder", "apt_failed"]) {
                await tab(name);
                got.push(ui.els["gk-update-top"].disabled);
            }
            return got;
        }, [false, true, true, true, false]);

    // B-030: the cleanup and command buttons. confirm() and the Bridge are stand-ins
    const act = () => load(root + "/bridge/index.html",
        ["esc", "uptimeStr", "dateStr", "gkKv", "gkBytes", "fmtBytes", "gkLog", "renderGkCleanup",
         "loadGkCleanup", "runGkCleanup", "gkAction", "renderGkJob", "fetchGatekeeper", ...UPDATE],
        `const make = () => ({textContent: "", innerHTML: "", disabled: false, children: [], lastChild: null,
                              prepend(n) { this.children.unshift(n); this.lastChild = n;
                                           this.innerHTML = this.children.map(c => c.innerHTML).join(""); },
                              removeChild() {}, addEventListener() {}});
         const els = {}, $ = id => els[id] || (els[id] = make());
         const document = {querySelectorAll: () => [], createElement: () => ({innerHTML: ""})};
         const fmt = String, fmt1 = String, pct = () => null, setTimeout = () => 0;
         let asked = [], answer = true, posts = [], reply = {ok: true}, held = null;
         const confirm = text => { asked.push(text); return answer; };
         const fetch = async (url, options) => {
             if (!options || !options.method) return {json: async () => url.includes("cleanup")
                 ? {ok: false, error: "no inventory"} : reply};
             posts.push(JSON.parse(options.body));
             if (held) await held;
             return {json: async () => reply};
         };
         els.control = {set answer(v) { answer = v; }, set reply(v) { reply = v; }, set held(v) { held = v; },
                        asked, posts};
         ${line("let gkCleanupData")}
         ${state}
         ${line("const GK_REBOOT_CONFIRM")}`);
    await check("Vitals show the appliance's uptime", async () => {
        const ui = act();
        ui.els.control.reply = {ok: true, vitals: {uptime_s: 90000}, software: {}};
        await ui.fetchGatekeeper();
        return /<span>Uptime<\/span><b>1d/.test(ui.els["gk-vitals"].innerHTML);
    }, true);
    await check("a cancelled confirm sends nothing", async () => {
        const ui = act();
        ui.els.control.answer = false;
        await ui.gkAction("reboot", "Reboot gatekeeper", "Reboot gatekeeper?");
        return [ui.els.control.asked.length, ui.els.control.posts];
    }, [1, []]);
    await check("while an action runs the buttons are off and another click sends nothing", async () => {
        const ui = act();
        let release;
        ui.els.control.held = new Promise(resolve => { release = resolve; });
        const first = ui.gkAction("restart-api", "Restart gatekeeper API", "?");
        await ui.gkAction("reboot", "Reboot gatekeeper", "?");
        const during = ["gk-update-all", "gk-restart-unlock", "gk-restart-api", "gk-reboot"]
            .map(id => ui.els[id].disabled);
        release();
        await first;
        return [during, ui.els.control.posts, ui.els["gk-reboot"].disabled];
    }, [[true, true, true, true], [{action: "restart-api"}], false]);
    await check("clean everything confirms what goes and what stays, then asks for exactly that", async () => {
        const ui = act();
        ui.renderGkCleanup({total_bytes: 2048, categories: [{id: "tmp", label: "Temp files", desc: "", bytes: 2048,
                                                             count: 2}]});
        await ui.runGkCleanup("all");
        const prompt = ui.els.control.asked[0];
        return [prompt.includes("Temp files"), prompt.includes("unlock directory"), ui.els.control.posts];
    }, [true, true, [{action: "clean", category: "all"}]]);
    await check("the reboot confirm warns that the unlock page goes down", async () => {
        const text = line("const GK_REBOOT_CONFIRM");
        return [text.includes("unlock page"), text.includes("waiting to be unlocked")];
    }, [true, true]);
    await check("a running update shows its step and disables UPDATE GATEKEEPER", async () => {
        const ui = act();
        ui.renderGkJob({state: "running", current_step: "apt-get update"}, {});
        return [ui.els["gk-update-all"].disabled, ui.els["gk-update-all"].textContent,
                ui.els["gk-update-job"].innerHTML.includes("apt-get update"), ui.els.control.posts];
    }, [true, "UPDATE GATEKEEPER \u2014 RUNNING\u2026", true, []]);
    await check("a finished update offers a reboot only when required, and never sends one itself", async () => {
        const done = reboot => ({state: "done", finished_at: 1, steps: [], reboot_required: reboot,
                                 eeprom: {update_available: true}, upgradable_after: null});
        const ui = act(), results = [];
        for (const reboot of [true, false]) {
            ui.renderGkJob(done(reboot), {});
            const box = ui.els["gk-update-job"].innerHTML;
            results.push([box.includes("gk-job-reboot"), box.includes("checked only, not staged"),
                          /Updates still waiting<\/span><b>unknown/.test(box)]);
        }
        return [results, ui.els.control.posts];
    }, [[[true, true, true], [false, true, true]], []]);
    console.log("done\tyes\tyes");
})();
JS
    t_eq "the page checks ran to the end" "$?" 0
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/gk-page"
else
    t_fail "no payloads for the Gatekeeper tab's page were written"
fi

#===============================================================================
t_section "B-055: the two UPDATE GATEKEEPER buttons, run from bridge/index.html"
#===============================================================================
if ! command -v node >/dev/null 2>&1; then
    t_skip "the UPDATE GATEKEEPER buttons" "node is missing"
else
    timeout 60 node - "${T_ROOT}" >"${T_TMP}/gk-update" <<'JS'
const fs = require("fs");
const [root] = process.argv.slice(-1);
const { load, check } = require(root + "/tests/lib/page.js");
const file = root + "/bridge/index.html";
const page = fs.readFileSync(file, "utf8");
const line = start => page.split("\n").find(l => l.startsWith(start)) || "";
const block = (page.match(/GK-UPDATE-STATE-BEGIN[\s\S]*?\*\/([\s\S]*?)\/\* GK-UPDATE-STATE-END/) || [])[1] || "";
const view = () => new Function(block + "\nreturn gkUpdateView;")();

const NOW = 1000000000 * 1000;
const base = extra => Object.assign({online: true, configured: true, stale: false, offlineReason: "", waiting: 0,
    aptAgeS: 3600, aptError: null, rebootRequired: false, job: null, busy: false, startingAt: null}, extra);
const see = extra => view()(base(extra), NOW);
const running = state => see({job: {state, current_step: "apt-get -y full-upgrade", started_at: NOW / 1000 - 75,
                                    steps: [{name: "apt-get update", ok: true}]}});

const page_ui = () => {
    const ui = load(file, ["gkElapsedStr", "gkJobRunning", "gkLastResultText", "gkUpdateView", "syncGkUpdateUI",
        "gkLog", "renderGkJob", "runGkUpdate"],
        `const make = () => ({textContent: "", innerHTML: "", disabled: false, title: "", children: [], handlers: [],
                              lastChild: null, prepend(n) { this.children.unshift(n); this.lastChild = n; },
                              removeChild() {}, addEventListener(kind, fn) { this.handlers.push(fn); }});
         const els = {}, $ = id => els[id] || (els[id] = make());
         const document = {createElement: () => ({innerHTML: ""})};
         const esc = String, dateStr = String, gkKv = rows => rows.map(r => r.join(": ")).join(" | "),
               loadGkCleanup = () => {}, fetchGatekeeper = () => {}, GK_REBOOT_CONFIRM = "";
         let asked = [], answer = true, posts = [], reply = {ok: true}, held = null, gkJobLoggedFor = null;
         const confirm = text => { asked.push(text); return answer; };
         const fetch = async (url, options) => {
             posts.push([url, JSON.parse(options.body)]);
             if (held) await held;
             return {json: async () => reply};
         };
         els.control = {set answer(v) { answer = v; }, set held(v) { held = v; }, asked, posts,
                        set(extra) { Object.assign(gkUpdateState, extra); }};
         ${(page.match(/^let gkUpdateState = [\s\S]*?\};$/m) || [""])[0]}
         ${line("let gkBusy")}
         ${line('$("gk-update-top").addEventListener')}
         ${line('$("gk-update-all").addEventListener')}`);
    ui.ready = extra => { ui.els.control.set(base(extra)); ui.syncGkUpdateUI(); };
    ui.click = id => ui.els[id].handlers[0]();
    ui.both = () => ["gk-update-top", "gk-update-all"].map(id =>
        [ui.els[id].disabled, ui.els[id].textContent, ui.els[id].title]);
    return ui;
};

(async () => {
    await check("both buttons are in the page, named UPDATE GATEKEEPER and disabled until a live pull", () =>
        ["gk-update-top", "gk-update-all"].map(id =>
            new RegExp('<button[^>]*id="' + id + '"[^>]*disabled>UPDATE GATEKEEPER</button>').test(page)),
        [true, true]);
    await check("the hero button sits above the OS updates card", () =>
        page.indexOf('id="gk-update-top"') > 0 && page.indexOf('id="gk-update-top"') < page.indexOf('id="gk-vitals"'),
        true);
    await check("the old name is gone", () => /UPDATE EVERYTHING|Update Everything/.test(page), false);

    await check("loading keeps the button off", () => {
        const got = view()(base({online: null}), NOW);
        return [got.disabled, got.status];
    }, [true, "Checking gatekeeper\u2026"]);
    await check("offline, not configured and stale keep it off and say which", () =>
        [{online: false}, {online: false, configured: false}, {online: false, stale: true}].map(extra => {
            const got = see(extra);
            return [got.disabled, got.status];
        }), [[true, "Gatekeeper offline \u2014 update unavailable"],
             [true, "Gatekeeper update unavailable \u2014 not configured"],
             [true, "Gatekeeper unreachable \u2014 showing last good data"]]);
    await check("0, 1, N and unknown waiting are told apart, each with the button on", () =>
        [0, 1, 4, null].map(waiting => {
            const got = see({waiting});
            return [got.disabled, got.status];
        }), [[false, "No updates waiting in current apt lists"], [false, "1 update waiting"],
             [false, "4 updates waiting"], [false, "Waiting count unknown"]]);
    await check("the age of the apt lists is shown with the count, and zero is called possibly stale", () => {
        const got = see({waiting: 0}).detail;
        return [got.includes("Apt lists are 1h 00m 00s old."), got.includes("can be stale")];
    }, [true, true]);
    await check("starting and running show elapsed time and the step, never a percentage", () =>
        ["starting", "running"].map(state => {
            const got = running(state);
            return [got.disabled, got.label.endsWith(state.toUpperCase() + "\u2026"),
                    got.progress.includes("Elapsed 1m 15s"),
                    got.progress.includes("current step: apt-get -y full-upgrade"),
                    got.progress.includes("\u2713 apt-get update"),
                    /[0-9]\s*%|percent complete/.test(got.status + got.detail + got.progress)];
        }), [[true, true, true, true, true, false], [true, true, true, true, true, false]]);
    await check("before gatekeeper reports the job, the elapsed time runs from the press", () => {
        const got = see({startingAt: NOW - 9000});
        return [got.disabled, got.progress];
    }, [true, "Elapsed 0m 09s \u00b7 starting"]);
    await check("another gatekeeper action keeps it off", () => see({busy: true, waiting: 2}).disabled, true);
    await check("done, failed and unknown outcomes are each shown as what they are", () => {
        const job = state => ({state, started_at: 100, finished_at: 107, upgradable_after: state === "done" ? 0 : null,
                               reboot_required: false});
        return [see({job: job("done")}).progress, see({job: job("failed")}).progress,
                see({job: {state: "unknown", stale: true}}).progress.startsWith("Last update outcome UNKNOWN")];
    }, ["Last update done \u00b7 took 0m 07s \u00b7 updates still waiting: 0 \u00b7 reboot required: no.",
        "Last update failed \u00b7 took 0m 07s \u00b7 updates still waiting: unknown \u00b7 reboot required: no.",
        true]);
    await check("a required reboot is surfaced on its own, never done by the update", () => {
        const got = see({rebootRequired: true,
                         job: {state: "done", started_at: 1, finished_at: 2, reboot_required: true}});
        return [got.detail.includes("offered separately below, never done by the update"),
                got.progress.includes("reboot required: YES (offered separately, not done)")];
    }, [true, true]);

    await check("both buttons always carry the same state, label and title", () => {
        const ui = page_ui();
        return [{waiting: 2}, {online: false}, {job: {state: "running"}}, {busy: false, job: null}].map(extra => {
            ui.ready(extra);
            const [top, card] = ui.both();
            return JSON.stringify(top) === JSON.stringify(card);
        });
    }, [true, true, true, true]);
    await check("either button asks once, then sends exactly the one allowlisted action", async () => {
        const got = [];
        for (const id of ["gk-update-top", "gk-update-all"]) {
            const ui = page_ui();
            ui.ready({waiting: 2});
            await ui.click(id);
            got.push([ui.els.control.asked.length, ui.els.control.posts]);
        }
        return got;
    }, [1, 2].map(() => [1, [["/api/gatekeeper/action", {action: "update-everything"}]]]));
    await check("the confirm names the count and list age, and asks for no passkey per press", async () => {
        const ui = page_ui();
        ui.els.control.answer = false;
        ui.ready({waiting: 3});
        await ui.click("gk-update-top");
        const text = ui.els.control.asked[0];
        return [text.includes("3 updates are waiting"), text.includes("(lists 1h 00m 00s old)"),
                text.includes("does NOT reboot"), text.includes("no extra passkey prompt"),
                text.includes("WARNING"), ui.els.control.posts.length];
    }, [true, true, true, true, false, 0]);
    await check("an unknown previous outcome is repeated in the confirm", async () => {
        const ui = page_ui();
        ui.els.control.answer = false;
        ui.ready({job: {state: "unknown", stale: true}});
        await ui.click("gk-update-all");
        return ui.els.control.asked[0].includes("WARNING: the previous update outcome is UNKNOWN");
    }, true);
    await check("a disabled button sends nothing, and neither does a second press while one starts", async () => {
        const off = page_ui();
        off.ready({online: false});
        await off.click("gk-update-top");
        const ui = page_ui();
        let release;
        ui.els.control.held = new Promise(resolve => { release = resolve; });
        ui.ready({waiting: 1});
        const first = ui.click("gk-update-top");
        const during = ui.both().map(b => [b[0], b[1]]);
        await ui.click("gk-update-all");
        release();
        await first;
        return [off.els.control.asked.length + off.els.control.posts.length, during,
                ui.els.control.posts.length];
    }, [0, [[true, "UPDATE GATEKEEPER \u2014 STARTING\u2026"], [true, "UPDATE GATEKEEPER \u2014 STARTING\u2026"]], 1]);
    console.log("done\tyes\tyes");
})();
JS
    t_eq "the UPDATE GATEKEEPER checks ran to the end" "$?" 0
    t_has "every UPDATE GATEKEEPER check reported" "$(<"${T_TMP}/gk-update")" $'done\tyes\tyes'
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/gk-update"
fi

#===============================================================================
t_section "setup.sh, update.sh and remove.sh refuse to run on the appliance"
#===============================================================================
if ! command -v jq >/dev/null 2>&1; then
    t_skip "the appliance check" "jq is missing, and the scripts need it to load their configuration"
else
    FAKE_STATE="${T_TMP}/state"
    export FAKE_STATE
    t_fake_commands sudo apt apt-get docker ufw systemctl crontab
    mkdir -p "${T_TMP}/pi" "${T_TMP}/appliance/etc/systemd/system" "${T_TMP}/unlock-only/etc/systemd/system" \
        "${T_TMP}/helper-only/usr/local/sbin" "${T_TMP}/plain" "${T_TMP}/home"
    cp -r "${T_PI}/lib" "${T_TMP}/pi/"
    : >"${T_TMP}/appliance/etc/systemd/system/gatekeeper-api.service"
    : >"${T_TMP}/unlock-only/etc/systemd/system/gatekeeper-unlock.service"
    : >"${T_TMP}/helper-only/usr/local/sbin/gatekeeper-maintenance"
    for script in setup update remove; do
        if ! grep -qxF 'ds_refuse_on_gatekeeper' "${T_PI}/${script}.sh"; then
            t_fail "${script}.sh does not refuse to run on the appliance"
            continue
        fi
        # Only the lines up to the check run: nothing after it can touch this machine
        sed '/^ds_refuse_on_gatekeeper$/q' "${T_PI}/${script}.sh" >"${T_TMP}/pi/${script}.sh"
        echo 'echo went-on' >>"${T_TMP}/pi/${script}.sh"
        for appliance in appliance unlock-only helper-only; do
            rc=0
            out=$(HOME="${T_TMP}/home" DS_SYS_ROOT="${T_TMP}/${appliance}" bash "${T_TMP}/pi/${script}.sh" 2>&1) || rc=$?
            t_eq "${script}.sh stops with an error on the ${appliance}" "${rc}" 1
            t_has "${script}.sh says why on the ${appliance}" "${out}" "this is the gatekeeper appliance"
            t_lacks "${script}.sh goes no further on the ${appliance}" "${out}" "went-on"
        done
        out=$(HOME="${T_TMP}/home" DS_SYS_ROOT="${T_TMP}/plain" bash "${T_TMP}/pi/${script}.sh" 2>&1) || true
        t_has "${script}.sh goes on elsewhere" "${out}" "went-on"
    done
    calls=""
    if [[ -f "${FAKE_STATE}/calls.log" ]]; then
        calls=$(<"${FAKE_STATE}/calls.log")
    fi
    t_eq "nothing was run before the check" "${calls}" ""
fi

t_finish
