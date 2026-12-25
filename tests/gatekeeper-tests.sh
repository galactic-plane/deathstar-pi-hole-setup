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
import sys
import threading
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
attempt("there is nothing to post to: the API never acts",
        lambda: request("/api/v1/status", "Bearer " + key, "POST")[0], 501)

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


attempt("the status has vitals, Tailscale and software as the commands answered", shape,
        (["ok", "software", "tailscale", "vitals"], False, ("Running", 1, 2),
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


def never_reached():
    server.shutdown()
    server.server_close()
    tab._cache.update(at=0, data=None)
    out = tab.payload()
    return out["ok"], "unreachable" in out["error"], "stale" in out


attempt("with nothing to show yet an unreachable appliance is an error", never_reached, (False, True, False))


def example():
    values = json.loads((root / "bridge" / "local_config.example.json").read_text())
    return (sorted(k for k in values if k.startswith("gatekeeper_")),
            sorted(k for k, v in values.items() if v != [] and not re.fullmatch(r"<[a-z-]+>", str(v))))


attempt("the example config holds placeholders only, the gatekeeper's included", example,
        (["gatekeeper_token", "gatekeeper_url"], []))
print("done", "yes", "yes", sep="\t")
PY
    t_eq "the Python checks ran to the end" "$?" 0
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/results"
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
const ui = load(root + "/bridge/index.html", ["esc", "uptimeStr", "gkKv", "gkBytes", "fetchGatekeeper"],
    `const els = {}, $ = id => els[id] || (els[id] = {textContent: "", innerHTML: ""});
     let reply; const fetch = async () => ({json: async () => reply});
     els.answer = value => { reply = value; };
     const pct = () => null, fmt = String, fmt1 = String, dateStr = String;`);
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
t_section "setup.sh, update.sh and remove.sh refuse to run on the appliance"
#===============================================================================
if ! command -v jq >/dev/null 2>&1; then
    t_skip "the appliance check" "jq is missing, and the scripts need it to load their configuration"
else
    FAKE_STATE="${T_TMP}/state"
    export FAKE_STATE
    t_fake_commands sudo apt apt-get docker ufw systemctl crontab
    mkdir -p "${T_TMP}/pi" "${T_TMP}/appliance/etc/systemd/system" "${T_TMP}/unlock-only/etc/systemd/system" \
        "${T_TMP}/plain" "${T_TMP}/home"
    cp -r "${T_PI}/lib" "${T_TMP}/pi/"
    : >"${T_TMP}/appliance/etc/systemd/system/gatekeeper-api.service"
    : >"${T_TMP}/unlock-only/etc/systemd/system/gatekeeper-unlock.service"
    for script in setup update remove; do
        if ! grep -qxF 'ds_refuse_on_gatekeeper' "${T_PI}/${script}.sh"; then
            t_fail "${script}.sh does not refuse to run on the appliance"
            continue
        fi
        # Only the lines up to the check run: nothing after it can touch this machine
        sed '/^ds_refuse_on_gatekeeper$/q' "${T_PI}/${script}.sh" >"${T_TMP}/pi/${script}.sh"
        echo 'echo went-on' >>"${T_TMP}/pi/${script}.sh"
        for appliance in appliance unlock-only; do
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
