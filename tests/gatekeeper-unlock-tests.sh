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
    # The Python part prints "name<TAB>got<TAB>want" lines, checked below
    HOME="${T_TMP}/home" TMPDIR="${T_TMP}/unlock/tmp" PYTHONDONTWRITEBYTECODE=1 \
        timeout 180 python3 - "${T_TMP}/unlock" >"${T_TMP}/results" <<'PY'
import contextlib
import hashlib
import http.client
import io
import json
import os
import pathlib
import re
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
    print(name, got, want, sep="\t", file=out)


import unlock_server as u

CANARY = "canary-" + uuid.uuid4().hex
log = io.StringIO()

# The stand-in for ssh: records its arguments, environment and a hash of what is typed into it, asks for
# the passphrase as cryptroot-unlock does (on a terminal that echoes) and answers what $FAKE_ANSWER says
calls = here / "ssh-calls.jsonl"
fake = here / "bin" / "ssh"
fake.write_text("""#!%s
import hashlib, json, os, sys
print("Please unlock disk cryptroot - enter passphrase:", flush=True)
typed = sys.stdin.readline().rstrip("\\n")
with open(%r, "a") as fh:
    fh.write(json.dumps({"argv": sys.argv[1:], "env": dict(os.environ),
                         "typed": hashlib.sha256(typed.encode()).hexdigest()}) + "\\n")
print(os.environ.get("FAKE_ANSWER") or "cryptsetup: cryptroot set up successfully", flush=True)
""" % (sys.executable, str(calls)))
fake.chmod(0o755)
os.environ["PATH"] = "%s%s%s" % (here / "bin", os.pathsep, os.environ["PATH"])


def ssh_calls():
    return [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []


def loaded(config):
    path = here / "local_config.json"
    if config is None:
        path.unlink(missing_ok=True)
    else:
        path.write_text(config)
    initramfs, core, allowed = u._load_local_config()
    return initramfs, core, sorted(allowed)


closed = ([], [], ["127.0.0.1", "::1"])
for label, config in (("missing", None), ("not JSON", "{"), ("a list", "[1]"),
                      ("with a core target that is not a pair",
                       '{"core_targets": ["x"], "allowed_ips": ["192.0.2.1"]}')):
    attempt("a local config %s fails closed: loopback only, no targets" % label, lambda: loaded(config), closed)


def no_targets():
    u.INITRAMFS_TARGETS = []
    return u.ssh_unlock(bytearray(b"x")), ssh_calls()


attempt("without targets nothing is run", no_targets, ((False, "initramfs unreachable"), []))

example = json.loads((here / "local_config.example.json").read_text())


def placeholders_only():
    values = example["initramfs_targets"] + [h for h, _ in example["core_targets"]] + example["allowed_ips"]
    return sorted(example), [v for v in values
                             if v not in ("127.0.0.1", "::1") and not re.fullmatch(r"<[a-z-]+>", v)]


attempt("the example config holds placeholders only", placeholders_only,
        (["allowed_ips", "core_targets", "initramfs_targets"], []))


def example_copied():
    (here / "local_config.json").write_text(json.dumps(example))
    u.INITRAMFS_TARGETS, u.CORE_TARGETS, u.ALLOWED_IPS = u._load_local_config()
    return u.status(), u.allowed("192.0.2.9")


attempt("the example copied as it is reaches nothing and enrolls no address", example_copied, ("down", False))

# Made-up devices and a made-up core; NET holds what answers on the network
(here / "local_config.json").write_text(json.dumps({
    "initramfs_targets": ["initramfs-node", "core-lan"],
    "core_targets": [["core-node", 22], ["core-lan", 22]], "allowed_ips": ["192.0.2.50"]}))
u.INITRAMFS_TARGETS, u.CORE_TARGETS, u.ALLOWED_IPS = u._load_local_config()
NET = set()
u.tcp_open = lambda host, port, timeout=2.0: (host, port) in NET
WAITING = ("core-lan", "initramfs-node")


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
contextlib.redirect_stdout(log).__enter__()
contextlib.redirect_stderr(log).__enter__()
threading.Thread(target=server.serve_forever, daemon=True).start()
bodies = []


def request(path, body=None, method="GET"):
    conn = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=60)
    conn.request(method, path, body=body)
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
            self.headers = {"Content-Length": "20"}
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


def rate_limit():
    os.environ["FAKE_ANSWER"] = "No key available with this passphrase."
    try:
        answers = [unlock()[1]["message"] for _ in range(4)]
        sixth = unlock()[0]
        ran = len(ssh_calls())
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
        (["passphrase rejected"] * 4, 429, 5, True, 401))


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
    return sorted({re.sub(r"\d+\.\d+\.\d+\.\d+", "IP", line) for line in log.getvalue().splitlines() if line})


attempt("requests are not logged: only refused devices and attempts, by address", logged,
        ["denied device IP", "unlock attempt from IP: ok", "unlock attempt from IP: rejected"])
print("done", "yes", "yes", sep="\t", file=out)
PY
    t_eq "the Python checks ran to the end" "$?" 0
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/results"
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

async function open() {
    const w = {clock: 1000, core: "down", reply: null, sent: [], redirects: [], timers: [], listeners: {}};
    const classes = new Set();
    const on = target => (type, fn) => { w.listeners[target + " " + type] = fn; };
    const els = {pass: {value: "left over"}, btn: {disabled: false}, msg: {textContent: ""}, dot: {},
                 stateText: {textContent: ""}, form: {addEventListener: on("form")}};
    const document = {getElementById: id => els[id], addEventListener: on("document"), hidden: false,
                      body: {classList: {add: c => classes.add(c), remove: c => classes.delete(c)}}};
    const fetch = async (url, options) => {
        if (url === "/api/status") return {json: async () => ({ok: true, state: w.core})};
        w.sent.push({url, body: options.body, field: els.pass.value, warping: classes.has("warping")});
        if (!w.reply) throw new Error("offline");
        return {json: async () => w.reply};
    };
    let interval;
    new Function("window", "document", "location", "performance", "setTimeout", "setInterval", "fetch", script)(
        {addEventListener: on("window")}, document, {replace: url => w.redirects.push(url)},
        {now: () => w.clock}, (fn, ms) => w.timers.push({at: w.clock + (ms || 0), fn}),
        fn => { interval = fn; }, fetch);
    Object.assign(w, {els, document, warping: () => classes.has("warping")});
    w.poll = async core => { if (core) w.core = core; await interval(); };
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
    }, [false, "Transmission failed", []]);
    await check("an empty passkey sends nothing", async () => {
        const w = await open();
        await w.poll("waiting");
        await w.submit("");
        return [w.sent.length, w.warping()];
    }, [0, false]);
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
    for file in unlock_server.py index.html three.min.js local_config.example.json gatekeeper-unlock.service; do
        t_not "gatekeeper/unlock/${file} is not ignored" \
            git -C "${T_ROOT}" check-ignore -q --no-index "gatekeeper/unlock/${file}"
    done
fi

t_finish
