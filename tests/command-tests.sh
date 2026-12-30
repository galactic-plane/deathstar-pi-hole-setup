#!/bin/bash
#===============================================================================
# File: command-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the Bridge's Command tab (bridge/command_tab.py and its
#              part of index.html), the SQLite enrollment proxy, the known local
#              image builds and the Fing derivative in the image monitoring, the
#              orphan busy-loop watchdog (bridge/orphan_watchdog.py), update.sh
#              and the derivative, and the Prometheus rules.
#
#              Every data source is a stand-in: gatekeeper, the Versions payload,
#              Docker, Tailscale, Prometheus, Alertmanager and Fing. The watchdog
#              checks start their own throwaway processes and signal only those.
#
# Usage: ./tests/command-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# T_NAME, T_TMP, T_ROOT and T_PI belong to lib/harness.sh
# shellcheck disable=SC2034,SC2154

T_NAME="command"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

#===============================================================================
t_section "the Command payload, built from stand-ins"
#===============================================================================
if ! command -v python3 >/dev/null 2>&1; then
    t_skip "the Command payload, monitoring and watchdog" "python3 is missing"
else
    mkdir -p "${T_TMP}/bridge" "${T_TMP}/data" "${T_TMP}/sys"
    cp "${T_ROOT}"/bridge/*.py "${T_TMP}/bridge/"
    HOME="${T_TMP}" PYTHONDONTWRITEBYTECODE=1 timeout 120 python3 - "${T_TMP}" >"${T_TMP}/results" 2>"${T_TMP}/errors" <<'PY'
import json
import pathlib
import re
import subprocess
import sys
import time
import types
import urllib.error

tmp = pathlib.Path(sys.argv[1])
data, fake_sys = tmp / "data", tmp / "sys"
sys.path.insert(0, str(tmp / "bridge"))
out = sys.stdout
sys.stdout = sys.stderr


def attempt(name, fn, want):
    try:
        got = fn()
    except Exception as e:
        got = "raised %s: %s" % (type(e).__name__, str(e)[:80].replace("\n", " "))
    print(name, got, want, sep="\t", file=out, flush=True)


try:
    import command_tab as ct
except ImportError:
    ct = None


def refuse(*args, **kwargs):
    raise AssertionError("a real command was about to run: %r" % (args,))


real_path = pathlib.Path


def mapped(*parts):
    path = real_path(*parts)
    text = str(path)
    if text.startswith(("/sys/", "/proc/sys/")):
        return real_path(str(fake_sys) + text)
    return path


def put(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


now = time.time()
W = {}


def healthy():
    """A world where everything that can be proven is fine"""
    for f in data.iterdir():
        f.unlink()
    put(fake_sys / "proc/sys/net/ipv4/ip_forward", "1\n")
    put(fake_sys / "sys/class/thermal/thermal_zone0/temp", "50000\n")
    put(data / "orphan_watchdog_state.json", json.dumps({"last_run": time.time(), "candidates": {}}))
    W.clear()
    W.update(
        gatekeeper={"ok": True, "configured": True,
                    "software": {"upgradable_count": 0, "reboot_required": False,
                                 "services": {"gatekeeper-unlock": "active", "gatekeeper-api": "active"}},
                    "tailscale": {"state": "Running"}},
        enrolled={"ok": True, "count": 1, "devices": [{"label": "made-up", "ip": "192.0.2.50", "enabled": True}]},
        versions={"checked_at": time.time(),
                  "apt": {"count": 0, "security_count": 0, "reboot_required": False},
                  "containers": [{"name": "Pi-hole", "update": {"state": "current"}}],
                  "security_updates": [], "system": {"eeprom": {"status": "up to date"}},
                  "image_scan": {"totals_running_cron": {"fixable_critical": 0, "fixable_high": 0, "kev": 0},
                                 "totals_unknown": False, "generated_at": time.time()}},
        containers=["pihole", "unbound", "prometheus", "alertmanager", "FingAgent"],
        exit={"BackendState": "Running", "Self": {"AllowedIPs": ["0.0.0.0/0"]}, "Peer": {}},
        throttled="throttled=0x0", alerts=[], targets=[{"health": "up"}], failed="", fing=None, docker=True)


def run_stub(cmd, timeout=5):
    if cmd[0] == "ip":
        return True, "3: %s: <UP> mtu 1280 state" % cmd[-1]
    if cmd[0] == "tailscale":
        return True, json.dumps(W["exit"])
    if cmd[0] == "docker":
        rows = [c if isinstance(c, dict) else {"Names": c, "State": "running", "Status": "Up 1 hour"}
                for c in W["containers"]]
        return (True, "\n".join(json.dumps(r) for r in rows)) if W["docker"] else (False, "")
    if cmd[0] == "systemctl":
        return True, W["failed"]
    if "vcgencmd" in cmd:
        return (True, W["throttled"]) if W["throttled"] else (False, "")
    return refuse(cmd)


def json_stub(url, timeout=4, headers=None):
    if ":9093/" in url and W["alerts"] is not None:
        return W["alerts"]
    if "api/v1/targets" in url and W["targets"] is not None:
        return {"data": {"activeTargets": W["targets"]}}
    if ":49090/" in url and W["fing"] is not None:
        return W["fing"]
    raise OSError("unreachable")


def fake_module(name, **functions):
    module = types.ModuleType(name)
    module.__dict__.update(functions)
    sys.modules[name] = module


def gatekeeper_stub():
    if isinstance(W["gatekeeper"], Exception):
        raise W["gatekeeper"]
    return W["gatekeeper"]


REFRESHES = []


def versions_stub():
    REFRESHES.append(1)
    if isinstance(W["versions"], Exception):
        raise W["versions"]
    return {"ok": True, "data": W["versions"]}


if ct:
    ct.HERE, ct.Path, ct._run, ct._get_json = data, mapped, run_stub, json_stub
    ct.subprocess.run = refuse
fake_module("gatekeeper_tab", payload=gatekeeper_stub, enrolled=lambda: W["enrolled"])
fake_module("versions_tab", versions_payload=versions_stub)


def build(**changes):
    healthy()
    for key, value in changes.items():
        W[key] = value
    return ct._build()


def states(payload, *sections):
    return [payload[s]["state"] for s in sections]


SECTIONS = ("exit_node", "unlock", "backup", "updates", "clients", "security", "dependencies", "power")


def healthy_world():
    p = build()
    return states(p, *SECTIONS), p["family"]["state"], p["family"]["label"]


# Backup is unknown (no record), power yellow (no UPS)
attempt("healthy sources: proven sections are green, the unproven ones never are", healthy_world,
        (["green", "green", "unknown", "green", "unknown", "green", "green", "yellow"], "yellow", "Needs attention"))

# pending_test_reboot, unlock_proven, unlock_proven_date
PROOF = (False, True, "2026-12-29")


def proof(unlock):
    return unlock["pending_test_reboot"], unlock.get("unlock_proven"), unlock.get("unlock_proven_date")


def unlock_line(payload):
    return [line for line in payload["diagnostics"]["text"].splitlines() if line.startswith("Unlock: ")][0]


def device(enabled=True):
    return {"label": "made-up", "ip": "192.0.2.50", "enabled": enabled}


def enrolled_with(*devices):
    return {"ok": True, "count": len(devices), "devices": list(devices)}


def proven_unlock():
    p = build()
    mixed = build(enrolled=enrolled_with(device(False), device()))
    return (p["unlock"]["state"], mixed["unlock"]["state"], proof(p["unlock"]),
            unlock_line(p).endswith("; enrolled=1; pending test reboot=False; unlock proven=2026-12-29"))


attempt("a healthy gatekeeper with an enabled enrolled device is green, unlock proven 2026-12-29", proven_unlock,
        ("green", "green", PROOF, True))


def unreadable_enrolled():
    answers = [build(enrolled={"ok": False, "count": None, "devices": []}),
               build(enrolled=dict(enrolled_with(device()), stale=True))]
    return [(p["unlock"]["state"], p["unlock"]["enrolled"]["ok"], proof(p["unlock"])) for p in answers]


attempt("an unavailable or stale enrolled list is unknown, never green on the past proof", unreadable_enrolled,
        [("unknown", False, PROOF)] * 2)


def nobody_enabled():
    answers = [build(enrolled=enrolled_with()), build(enrolled=enrolled_with(device(False), device(False)))]
    return [(p["unlock"]["state"], p["family"]["state"]) for p in answers]


attempt("an empty or all-disabled enrolled list is red, and so is the family", nobody_enabled, [("red", "red")] * 2)


def health_still_decides():
    def gatekeeper(unlock="active", api="active", ts="Running"):
        return {"ok": True, "configured": True, "tailscale": {"state": ts} if ts else {},
                "software": {"services": {"gatekeeper-unlock": unlock, "gatekeeper-api": api} if unlock else {}}}
    cases = [{"ok": False, "configured": True, "error": "unreachable"}, {"ok": False, "configured": False},
             gatekeeper(unlock="inactive"), gatekeeper(api="failed"), gatekeeper(ts="Stopped"),
             gatekeeper(unlock=None), gatekeeper(ts=None), OSError("down")]
    answers = [build(gatekeeper=g)["unlock"] for g in cases]
    return [u["state"] for u in answers], [proof(u) for u in answers] == [PROOF] * len(cases)


attempt("the past proof never overrides a down, unreachable, stopped or unreported gatekeeper", health_still_decides,
        (["red", "unknown", "red", "red", "yellow", "unknown", "unknown", "unknown"], True))


def failed_unlock_check():
    def boom(*args):
        raise RuntimeError("made up")
    real, ct._unlock = ct._unlock, boom
    try:
        p = build()
    finally:
        ct._unlock = real
    return (p["unlock"]["state"], p["unlock"]["detail"], proof(p["unlock"]),
            unlock_line(p).endswith("; pending test reboot=False; unlock proven=2026-12-29"))


attempt("a failed unlock check is unknown and still records the proof", failed_unlock_check,
        ("unknown", "Unlock check failed", PROOF, True))


def everything_dead():
    p = build(gatekeeper=OSError("down"), versions=OSError("down"), exit=None, docker=False, throttled=None,
              alerts=None, targets=None, failed="")
    (fake_sys / "sys/class/thermal/thermal_zone0/temp").unlink()
    p = ct._build()
    return "green" in states(p, *SECTIONS), p["family"]["state"] in ("yellow", "unknown", "red")


attempt("with every source unreadable nothing reads green", everything_dead, (False, True))


def diagnostics_mirror():
    worst = build(exit={"BackendState": "Stopped", "Self": {}, "Peer": {}})
    calm = build()
    return [(p["family"]["state"], p["diagnostics"]["state"], p["diagnostics"]["label"]) for p in (worst, calm)]


attempt("the family takes the worst section, and diagnostics mirrors it (no permanent UNKNOWN badge)",
        diagnostics_mirror, [("red", "red", "Action needed"), ("yellow", "yellow", "Needs attention")])


def redaction():
    p = build(gatekeeper={"ok": False, "configured": True,
                          "error": "192.0.2.77 aa:bb:cc:dd:ee:ff Bearer abcdefgh123456 sha256:" + "a" * 64})
    text = p["diagnostics"]["text"] + json.dumps(p["family"])
    return [bool(re.search(pattern, text)) for pattern in
            (r"192\.0\.2\.77", r"aa:bb:cc", r"abcdefgh123456", r"a{64}")]


attempt("diagnostics and family text carry no address, MAC, token or digest", redaction, [False] * 4)


def stale_gatekeeper():
    healthy()
    W["gatekeeper"] = dict(W["gatekeeper"], stale=True, error="unreachable")
    W["enrolled"] = dict(W["enrolled"], stale=True)
    p = ct._build()
    edges = [e["state"] for e in p["dependencies"]["map"] if "gatekeeper" in (e["from"], e["to"])]
    return (states(p, "unlock", "dependencies"), p["updates"]["state"] != "green", edges,
            p["unlock"]["enrolled"]["ok"], p["unlock"]["enrolled"]["count"])


attempt("a stale gatekeeper answer is never green, and its enrolled list is unknown", stale_gatekeeper,
        (["red", "red"], True, ["red", "red"], False, None))


def overlay_wins():
    # The Versions overlay sees a newer scan than the raw cache file; a failed overlay is unknown
    healthy()
    put(data / "versions_cache.json", json.dumps(W["versions"]))
    newer = dict(W["versions"], image_scan={"totals_running_cron":
                 {"fixable_critical": 3, "fixable_high": 0, "kev": 1}, "generated_at": time.time()})
    REFRESHES.clear()
    W["versions"] = newer
    seen = ct._build()["security"]
    W["versions"] = OSError("boom")
    broken = ct._build()
    return seen["state"], seen["totals"]["critical"], states(broken, "security", "updates"), len(REFRESHES)


attempt("Command reads the Versions overlay (which also refreshes a stale cache), never the raw cache",
        overlay_wins, ("red", 3, ["unknown", "yellow"], 2))


def security_with(scan_changes=None, checked_age=0, items=(), alerts=()):
    healthy()
    W["versions"]["image_scan"].update(scan_changes or {})
    W["versions"]["checked_at"] = time.time() - checked_age
    W["versions"]["security_updates"] = list(items)
    W["alerts"] = None if alerts is None else list(alerts)
    return ct._build()["security"]


UNKNOWN_ITEM = {"name": "x", "kind": "scan-unscanned", "priority": "unknown"}
attempt("security totals are unknown for unscanned or rebuilt images, a 3-day scan or a 3-day cache",
        lambda: [security_with(c, a)["state"] for c, a in
                 (({"totals_running_cron": None, "totals_unknown": True}, 0), ({"totals_unknown": True}, 0),
                  ({"generated_at": now - 3 * 86400}, 0), (None, 3 * 86400))],
        ["unknown"] * 4)
attempt("zero totals beside an unknown item, or without Alertmanager, are unknown, never green",
        lambda: [security_with(items=[UNKNOWN_ITEM])["state"], security_with(alerts=None)["state"],
                 security_with()["state"]],
        ["unknown", "unknown", "green"])
HIGH = {"totals_running_cron": {"fixable_critical": 0, "fixable_high": 2, "kev": 0}}
KEV = {"totals_running_cron": {"fixable_critical": 0, "fixable_high": 0, "kev": 1}}
attempt("proven KEV is red and proven high is yellow even beside an unknown item",
        lambda: [security_with(KEV, items=[UNKNOWN_ITEM])["state"],
                 security_with(HIGH, items=[UNKNOWN_ITEM])["state"]], ["red", "yellow"])


def queue_order():
    alert = {"status": {"state": "active"}, "labels": {"alertname": "DiskFull", "severity": "warning"},
             "annotations": {"summary": "disk"}}
    items = [{"name": "plain", "priority": "high", "kind": "cve", "fixable_critical": 9},
             {"name": "exploited", "priority": "high", "kind": "cve", "kev": 1}]
    queue = security_with(KEV, items=items, alerts=[alert])["queue"]
    return ([q["title"].split(" ")[0] for q in queue], all(q.get("action") and q.get("action_detail")
                                                         for q in queue),
            bool(security_with()["fixable_meaning"]))


attempt("the queue is KEV first, then firing alerts, then the rest, each with a How to fix action", queue_order,
        (["exploited", "DiskFull", "plain"], True, True))


def fing_actions():
    out = []
    for image in ("fing-agent-patched:candidate-1", "fing/fing-agent:latest"):
        q = security_with(HIGH, items=[{"name": "Fing", "image": image, "kind": "cve", "priority": "high",
                                        "fixable_high": 2}])["queue"][0]
        text = q["action"] + " " + q["action_detail"]
        out.append(("derivative" in q["action"], "speed test" in text, "1.0.2l" in text))
    return out


attempt("the Fing action names the derivative only for the derivative, and the OpenSSL residual for both",
        fing_actions, [(True, True, True), (False, False, True)])


def item(kind, priority="high"):
    return [{"name": "x", "kind": kind, "priority": priority}]


attempt("a proven release, repush or drift item is never green, even beside zero CVE totals",
        lambda: [security_with(items=item(k, p))["state"] for k, p in
                 (("release", "high"), ("repushed", "high"), ("upstream-drift", "high"), ("upstream-drift", "medium"))],
        ["yellow"] * 4)
attempt("How to fix fits the kind: update a release or repush, check drift and the rest, wait only for a CVE",
        lambda: [security_with(items=item(k))["queue"][0]["action"].split(":")[0]
                 for k in ("release", "repushed", "upstream-drift", "grype-db", "cve")],
        ["UPDATE", "UPDATE", "CHECK", "CHECK", "WAIT"])


def updates_with(**changes):
    healthy()
    W["versions"].update(changes)
    return ct._build()["updates"]


attempt("all proven current reads green; a known local build is counted apart, not behind",
        lambda: [updates_with()["state"],
                 (lambda u: (u["state"], "known local build" in " ".join(i["detail"] for i in u["items"])))(
                     updates_with(containers=[{"name": "nmap", "update": {"state": "local"}}]))],
        ["green", ("green", True)])
attempt("an apt count that could not be read is unknown",
        lambda: updates_with(apt={"count": None, "unknown": True})["state"], "yellow")


def backup_with(record=None, marker=None):
    healthy()
    if record is not None:
        put(data / "backup_record.json", record)
    if marker is not None:
        put(data / "backup_proof.json", marker)
    b = ct._build()["backup"]
    return b["state"], b.get("proof_state"), b.get("age_days")


def day(delta):
    return time.strftime("%Y-%m-%d", time.localtime(time.time() + delta * 86400))


attempt("no marker and no record is unknown: a fresh install claims no backup", backup_with,
        ("unknown", "no-proof-or-record", None))
attempt("a recorded date is yellow recorded-not-live; a future or unreadable one is unknown",
        lambda: [backup_with(json.dumps({"last_known": day(-5)})), backup_with(json.dumps({"last_known": day(30)})),
                 backup_with("{nonsense")],
        [("yellow", "recorded-not-live", 5), ("unknown", "no-proof-or-record", None),
         ("unknown", "no-proof-or-record", None)])
attempt("a fresh marker is green, a stale one yellow, a future or unreadable one unknown",
        lambda: [backup_with(marker=json.dumps({"ok": True, "last_success": day(d)}))[0] for d in (-1, -20, 3)]
        + [backup_with(marker="{")[0]], ["green", "yellow", "unknown", "unknown"])


def power_with(temp="50000", throttled="throttled=0x0"):
    healthy()
    W["throttled"] = throttled
    temp_file = fake_sys / "sys/class/thermal/thermal_zone0/temp"
    if temp is None:
        temp_file.unlink()
    else:
        put(temp_file, temp)
    return ct._build()["power"]


attempt("power: UPS unknown keeps it yellow; throttling now or 85 C is red; nothing readable is unknown",
        lambda: [power_with()["state"], power_with(throttled="throttled=0x4")["state"],
                 power_with(temp="86000")["state"], power_with(temp=None, throttled=None)["state"],
                 power_with()["ups"]["state"]],
        ["yellow", "red", "red", "unknown", "unknown"])
attempt("an unreadable throttle state is never reported as not throttling",
        lambda: "not active" in power_with(throttled=None)["detail"], False)


def watchdog_card(state):
    healthy()
    path = data / "orphan_watchdog_state.json"
    if state is None:
        path.unlink()
    else:
        put(path, json.dumps(state))
    card = ct._build()["power"]["orphan_watchdog"]
    return card["state"], "secret-arg" in json.dumps(card)


CANDIDATE = {"1:2": {"comm": "python3", "cpu": 99, "age_s": 3600, "strikes": 3, "cmdline": "secret-arg"}}
attempt("the watchdog card: missing or stale is unknown, candidates yellow, fresh green, no command line",
        lambda: [watchdog_card(None), watchdog_card({"last_run": time.time() - 1200, "candidates": {}}),
                 watchdog_card({"last_run": time.time(), "candidates": CANDIDATE}),
                 watchdog_card({"last_run": time.time(), "candidates": {}})],
        [("unknown", False), ("unknown", False), ("yellow", False), ("green", False)])


def pihole_state(*containers):
    d = build(containers=list(containers) + ["unbound", "prometheus", "alertmanager", "FingAgent"])["dependencies"]
    edges = {e["to"]: e["state"] for e in d["map"]}
    return edges["Pi-hole DNS"], edges["Fing"], d["state"]


attempt("pihole-exporter alone is not Pi-hole: unknown, never green", lambda: pihole_state("pihole-exporter"),
        ("unknown", "green", "yellow"))
attempt("pihole, or its compose replica, is Pi-hole; a stopped one is red",
        lambda: [pihole_state("pihole")[0], pihole_state("monitoring-pihole-1")[0],
                 pihole_state({"Names": "pihole", "State": "exited", "Status": "Exited (1)"})[0]],
        ["green", "green", "red"])
attempt("a red exit-node edge or an empty docker list is never under a green Dependencies header",
        lambda: [build(exit={"BackendState": "Stopped", "Self": {}, "Peer": {}})["dependencies"]["state"],
                 build(containers=[])["dependencies"]["state"] != "green"], ["red", True])


def clients():
    healthy()
    put(data / "fing_api_key", "made-up\n")
    put(data / "local_config.json", json.dumps({
        "ignored_device_ips": ["192.0.2.9"],
        "known_devices": [{"mac": "02:00:00:00:00:01", "name": "Kitchen speaker", "type": "speaker"}]}))
    W["fing"] = {"devices": [
        {"mac": "02:00:00:00:00:01", "ip": "192.0.2.1", "state": "UP", "name": ""},
        {"mac": "02:00:00:00:00:02", "ip": "192.0.2.2", "state": "UP", "make": "Acme", "model": "TV", "type": "TV"},
        {"mac": "02:00:00:00:00:03", "ip": "192.0.2.3", "state": "DOWN", "name": "192.0.2.3"},
        {"mac": "02:00:00:00:00:09", "ip": "192.0.2.9", "state": "UP"}]}
    c = ct._build()["clients"]
    return (sorted(d["name"] for d in c["devices"]), c["unknown_count"],
            bool(re.search(r"192\.0\.2\.|02:00:00", json.dumps(c))),
            [d["ignored"] for d in c["devices"] if d["name"] == "Ignored virtual device"])


attempt("clients are named from known devices or make/model, the virtual one ignored, no address sent", clients,
        (["Acme tv", "Ignored virtual device", "Kitchen speaker", "Unnamed device"], 1, False, [True]))

#===============================================================================
# The Bridge's enrollment proxy (real gatekeeper_tab, its HTTP call stubbed)
#===============================================================================
del sys.modules["gatekeeper_tab"]
try:
    import gatekeeper_tab as tab
except ImportError:
    tab = None
sent = []


def call_stub(path, body=None, timeout=60):
    sent.append((path, body))
    return {"ok": True} if body else {"ok": False, "error": "gatekeeper HTTP 404"}


def proxy():
    tab._call = call_stub
    sent.clear()
    verbs = [tab.enroll_action(a, "192.0.2.50", "x") for a in ("revoke", "remove", "delete")]
    return [b["action"] for _, b in sent], [v["ok"] for v in verbs]


attempt("revoke, remove and delete all go upstream as revoke", proxy, (["revoke"] * 3, [True] * 3))


def refused_addresses():
    tab._call = call_stub
    sent.clear()
    answers = [tab.enroll_action("enroll", a, "x")["ok"] for a in
               ("8.8.8.8", "127.0.0.1", "224.%d.0.1" % 0, "0.0.0.0", "not-an-ip")]
    return answers, len(sent)


attempt("the Bridge refuses public, loopback, multicast and unspecified addresses before sending", refused_addresses,
        ([False] * 5, 0))


def unavailable_list():
    tab._call = call_stub
    tab._enrolled_cache.update(at=0, data=None)
    e = tab.enrolled()
    return e["ok"], e["count"]


attempt("an unavailable enrolled list has count null, never an empty allowlist", unavailable_list, (False, None))

#===============================================================================
# Known local builds and the Fing derivative
#===============================================================================
del sys.modules["versions_tab"]
real_run, subprocess.run = subprocess.run, lambda cmd, **k: subprocess.CompletedProcess(cmd, 1, "", "")
import image_monitor as monitor
import versions_tab as v

subprocess.run = refuse
IID = "sha256:" + "1" * 64
OTHER = "sha256:" + "2" * 64
asked = []
monitor.hub_digest = lambda repo, tag: asked.append(repo) or (OTHER, None)
monitor.ntop_upstream = lambda e, old: {"state": "current"}
LABELS = {"local.base": "fing/fing-agent:v1.2.0", "local.candidate": "fing-apt-patched-ndt7removed-1"}


def monitor_state(repo, digest=IID, kind="local-build", labels=None, tag="1"):
    e = {"key": repo, "repo": repo, "tag": tag, "kind": kind, "image_id": IID, "pinned_digest": None,
         "repo_digests": ["%s@%s" % (repo, digest)], "labels": labels or {}, "age_days": 1, "warnings": []}
    asked.clear()
    monitor.check_upstream([e], {})
    return e["upstream"]["state"], bool(asked)


attempt("speedtest and nmap builds are local although containerd gives them their image ID as RepoDigest",
        lambda: [monitor_state(r) for r in ("deathstar/speedtest-exporter", "deathstar/nmap")],
        [("local", False)] * 2)
attempt("a pulled image whose digest equals its ID is still checked against the registry",
        lambda: monitor_state("nginx", kind="upstream"), ("drift", True))
attempt("the Fing derivative is local only with its local.* labels, else unknown",
        lambda: [monitor_state("fing-agent-patched", labels=l)[0] for l in (LABELS, {}, {"local.base": "x"})],
        ["local", "unknown", "unknown"])
attempt("the Fing rollback image is a local rollback, never compared with a registry",
        lambda: monitor_state("fing-agent-rollback", tag="20261226-prepatch"), ("local-rollback", False))


def versions_verdicts():
    calls = []
    v._hub_tags = lambda repo: calls.append(repo) or []

    def missing(repo, tag):
        raise urllib.error.HTTPError("u", 404, "no", None, None)
    v._hub_digest = missing
    local = [v._check_image("%s:1" % r, IID, True, image_id=IID)["state"]
             for r in ("deathstar/speedtest-exporter", "deathstar/nmap")]
    deleted = v._check_image("someone/gone:1", IID, True, image_id=IID)["state"]
    return local, deleted, calls == ["someone/gone"]


attempt("the Versions tab: known local builds are local; a deleted or private repository is unknown",
        versions_verdicts, (["local", "local"], "unknown", True))
attempt("every RepoDigest is considered, the one for the ref's repository winning",
        lambda: v._select_repo_digest(["mirror/x@sha256:aa", "nginx@sha256:bb"], "nginx:latest")[:2],
        ("sha256:bb", "nginx"))


def derivative_row(labels):
    ref = "fing-agent-patched:candidate-20261230-ndt7removed"
    image = {"Id": IID, "RepoDigests": ["fing-agent-patched@" + IID], "Config": {"Labels": labels},
             "RootFS": {"Layers": ["l"]}}
    container = {"Name": "/FingAgent", "Image": IID, "State": {"Status": "running"}, "Config": {"Image": ref}}

    def run(cmd, timeout=20):
        return "f" if cmd[1] == "ps" else json.dumps([container]) if cmd[1] == "inspect" else ""

    def run_rc(cmd, timeout=20):
        return (0, json.dumps([image]), "") if cmd[-1] == IID else (1, "", "")
    v._run, v._run_rc, v._app_versions = run, run_rc, lambda: {}
    row = v._containers()[0][0]
    text = row.get("identity") or ""
    return (row["update"]["state"], "1.0.2l" in text, "speed test" in text,
            "rollback fing-agent-patched:candidate-20261226-ndt7removed" in text)


attempt("the Versions row reads the labelled derivative local, stating OpenSSL 1.0.2l, the lost speed test "
        "and the previous build as rollback",
        lambda: [derivative_row(LABELS), derivative_row({})],
        [("local", True, True, True), ("unknown", False, False, False)])


def manifest_files(entries):
    v.MANIFEST_FILE, v.SCAN_FILE = data / "m.json", data / "s.json"
    put(v.MANIFEST_FILE, json.dumps({"generated_at": time.time(), "entries": entries}))
    put(v.SCAN_FILE, json.dumps({"generated_at": time.time(), "grype_db_updated": True, "images": []}))


def overlay_keeps_derivative():
    manifest_files([{"container": "FingAgent", "name": "FingAgent", "role": "running",
                     "repo": "fing-agent-patched", "ref": "fing-agent-patched:x",
                     "upstream": {"state": "local", "checked_at": time.time()}}])
    row = {"name": "Fing", "container": "FingAgent", "image": "fing-agent-patched:x",
           "update": {"state": "local", "repo": "fing-agent-patched"}}
    out = v._overlay_monitoring({"checked_at": time.time(), "containers": [row], "apt": {}})
    return out["containers"][0]["update"]["state"]


attempt("the manifest overlay never turns the derivative's local verdict into unknown", overlay_keeps_derivative,
        "local")


def no_drift_for_local():
    manifest_files([{"container": n, "name": n, "role": "running", "ref": n,
                     "upstream": {"state": s, "checked_at": time.time()}}
                    for n, s in (("speedtest", "local"), ("rollback", "local-rollback"))])
    items = v._security_items([], {}, v._monitoring(), time.time())
    return [i["kind"] for i in items if i.get("name") in ("speedtest", "rollback")]


attempt("local and local-rollback manifest states raise no upstream-drift item", no_drift_for_local, [])


def inventory_pairs():
    images = [{"Id": IID, "RepoTags": ["fing-agent-patched:candidate"], "Config": {"Labels": LABELS}},
              {"Id": OTHER, "RepoTags": ["fing-agent-rollback:20261226-prepatch"], "Config": {}}]
    container = {"Name": "/FingAgent", "Image": IID, "State": {"Status": "running"},
                 "Config": {"Image": "fing-agent-patched:candidate"}}

    def run(cmd, timeout=600):
        ids = {"ps": "c1", "images": IID + "\n" + OTHER}[cmd[1]]
        return subprocess.CompletedProcess(cmd, 0, ids, "")

    def docker_json(args, required=False):
        return [container] if args[0] == "inspect" else images
    monitor.run, monitor.docker_json, monitor.HOME = run, docker_json, data
    entry = [e for e in monitor.inventory() if e["role"] == "running"][0]
    return entry["rollback"], entry["labels"].get("local.candidate", "")[:16]


attempt("the manifest pairs the derivative with fing-agent-rollback and records its local.* labels",
        inventory_pairs, ("fing-agent-rollback:20261226-prepatch", "fing-apt-patched"))
print("done", "yes", "yes", sep="\t", file=out, flush=True)
PY
    t_eq "the Python checks ran to the end" "$?" 0
    t_has "every Python check reported" "$(<"${T_TMP}/results")" $'done\tyes\tyes'
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/results"
fi

#===============================================================================
t_section "the orphan busy-loop watchdog, on throwaway processes"
#===============================================================================
if ! command -v python3 >/dev/null 2>&1 || [[ ! -r /proc/self/stat ]]; then
    t_skip "the orphan watchdog" "python3 or /proc is missing"
else
    mkdir -p "${T_TMP}/watch"
    PYTHONDONTWRITEBYTECODE=1 timeout 150 python3 - "${T_ROOT}/bridge" "${T_TMP}/watch" \
        >"${T_TMP}/watchdog" 2>"${T_TMP}/errors" <<'PY'
import http.server
import json
import os
import pathlib
import signal
import subprocess
import sys
import textwrap
import threading
import time

sys.path.insert(0, sys.argv[1])
tmp = pathlib.Path(sys.argv[2])
out = sys.stdout
sys.stdout = sys.stderr


def attempt(name, fn, want):
    try:
        got = fn()
    except Exception as e:
        got = "raised %s: %s" % (type(e).__name__, str(e)[:80].replace("\n", " "))
    finally:
        reap()
    print(name, got, want, sep="\t", file=out, flush=True)


try:
    import orphan_watchdog as ow
except ImportError:
    ow = None

STARTED = []


def reap():
    for pid in STARTED:
        try:
            os.killpg(pid, signal.SIGKILL)
        except OSError:
            pass
    STARTED.clear()


def alive(pid):
    try:
        return pathlib.Path("/proc/%d/stat" % pid).read_text().rsplit(")", 1)[1].split()[0] != "Z"
    except OSError:
        return False


def fake(body, name="firefox", args=("-headless",)):
    """A throwaway process named like a browser, leading its own session"""
    d = tmp / ("p%d" % time.time_ns())
    d.mkdir()
    script = d / name
    script.write_text("import os, signal, sys, time\n" + textwrap.dedent(body))
    proc = subprocess.Popen([sys.executable, str(script), *args], start_new_session=True)
    STARTED.append(proc.pid)
    time.sleep(0.4)
    return proc


def child_pid(proc):
    path = pathlib.Path(proc.args[1] + ".child")
    deadline = time.time() + 20
    while time.time() < deadline:
        if path.exists() and path.read_text():
            return int(path.read_text())
        time.sleep(0.05)
    raise RuntimeError("the child never started")


BUSY = "while True:\n    pass\n"
CHILD = """
def child():
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    open(sys.argv[0] + ".child", "w").write(str(os.getpid()))
    while True:
        time.sleep(0.05)
"""


def terminate(proc, procs=None):
    procs = procs or ow.snapshot()
    result = ow.terminate_tree(procs[proc.pid], procs, term_timeout=2, kill_timeout=3)
    time.sleep(0.3)
    return result[0]


def in_snapshot():
    p = fake(CHILD + "if os.fork() == 0:\n    child()\n" + BUSY)
    kid = child_pid(p)
    return terminate(p), alive(kid)


attempt("a child that ignores SIGTERM is killed with the tree", in_snapshot, (True, False))


def forked_after_snapshot():
    p = fake(CHILD + "time.sleep(2)\nif os.fork() == 0:\n    child()\n" + BUSY)
    procs = ow.snapshot()
    kid = child_pid(p)
    return terminate(p, procs), alive(kid)


attempt("a child forked after the snapshot, during evidence capture, is found and killed",
        forked_after_snapshot, (True, False))


def fork_on_term():
    p = fake(CHILD + "def on_term(*_):\n    if os.fork() == 0:\n        child()\n    os._exit(0)\n"
             "signal.signal(signal.SIGTERM, on_term)\n" + BUSY)
    result = terminate(p)
    kid = child_pid(p)
    time.sleep(0.3)
    return result, alive(kid)


attempt("a child forked on SIGTERM, then reparented, is still found through the root's process group",
        fork_on_term, (True, False))


def unreadable():
    p = fake(CHILD + "if os.fork() == 0:\n    child()\n" + BUSY)
    kid = child_pid(p)
    procs = ow.snapshot()
    real = pathlib.Path.read_text

    def failing(self, *a, **k):
        if str(self) == "/proc/%d/stat" % kid:
            raise PermissionError(13, "unreadable")
        return real(self, *a, **k)
    pathlib.Path.read_text = failing
    try:
        result = terminate(p, procs)
    finally:
        pathlib.Path.read_text = real
    return result, alive(kid)


attempt("a member whose /proc stat cannot be read is not proven dead: failure, not Cleaned", unreadable,
        (False, True))


def scripted(root_now, child_now):
    """terminate_tree against a scripted /proc; returns (success, pids signalled with TERM or KILL)"""
    root = {"pid": 100, "ppid": 1, "starttime": 5, "state": "R", "pgrp": 1, "session": 1}
    kid = {"pid": 101, "ppid": 100, "starttime": 6, "state": "R", "pgrp": 1, "session": 1}
    live = {100: dict(root, starttime=root_now), 101: dict(kid, starttime=child_now)}
    sent = []

    def kill(pid, sig):
        if sig in (signal.SIGTERM, signal.SIGKILL):
            sent.append(pid)
            live.pop(pid, None)
        elif pid in live:
            live[pid]["state"] = "T" if sig == signal.SIGSTOP else "R"
    saved = ow.read_identity, ow.scan_identities, ow.os.kill
    ow.read_identity = lambda pid: (dict(live[pid]), "ok") if pid in live else (None, "missing")
    ow.scan_identities = lambda: ({p: dict(i) for p, i in live.items()}, [])
    ow.os.kill = kill
    try:
        ok = ow.terminate_tree(root, {100: root, 101: kid}, term_timeout=1, kill_timeout=1)[0]
    finally:
        ow.read_identity, ow.scan_identities, ow.os.kill = saved
    return ok, sorted(set(sent))


attempt("a child whose PID was reused is never signalled, and the result is an honest failure",
        lambda: scripted(5, 999), (False, []))
attempt("a root whose PID was reused gets no signal at all", lambda: scripted(999, 6), (False, []))

CFG = {"strikes": 3, "orphan_min_age": 1800, "ancient_min_age": 7200}


def eligible(cmdline=("firefox", "-headless"), ppid=1, age=1800, strikes=3, uid=None):
    proc = {"uid": os.getuid() if uid is None else uid, "ppid": ppid, "age": age, "cmdline": list(cmdline)}
    return ow.cleanup_eligible(proc, strikes, CFG)[0]


attempt("auto-cleanup only for an own, sustained, orphaned or ancient headless browser",
        lambda: [eligible(), eligible(ppid=500, age=7200), eligible(("chromium", "--headless=new")),
                 eligible(age=1700), eligible(ppid=500, age=7100), eligible(strikes=2),
                 eligible(("python3", "x.py", "--headless")), eligible(("firefox",)), eligible(uid=os.getuid() + 1)],
        [True] * 3 + [False] * 6)
attempt("always-on services are never candidates",
        lambda: [ow.allowlisted({"comm": "ntopng", "cmdline": ["ntopng"]}),
                 ow.allowlisted({"comm": "python3", "cmdline": ["python3", "/x/network-dashboard/app.py"]})],
        [True, True])


def whole_run(*procs):
    """main() seeing only the given processes, its alerts recorded"""
    alerts, order = [], []
    saved = ow.snapshot, ow.post_alert, ow.os.kill
    pids = {p.pid for p in procs}
    ow.snapshot = lambda: {k: x for k, x in saved[0]().items() if k in pids}
    ow.post_alert = lambda url, name, *a, **k: alerts.append(name) or True

    def kill(pid, sig):
        order.append(("signal", len(list((tmp / "cap").glob("*.txt")))))
        saved[2](pid, sig)
    ow.os.kill = kill
    for old in tmp.glob("cap/*.txt"):
        old.unlink()
    (tmp / "state.json").unlink(missing_ok=True)
    try:
        ow.main(["--state", str(tmp / "state.json"), "--capture-dir", str(tmp / "cap"), "--sample-seconds", "1",
                 "--cpu-threshold", "20", "--min-age", "0", "--strikes", "1", "--orphan-min-age", "0",
                 "--ancient-min-age", "0"])
    finally:
        ow.snapshot, ow.post_alert, ow.os.kill = saved
    state = json.loads((tmp / "state.json").read_text())
    captures = list((tmp / "cap").glob("*.txt"))
    return state, alerts, captures, order


def busy_browser():
    p = fake(BUSY)
    state, alerts, captures, order = whole_run(p)
    time.sleep(0.3)
    return (alerts, len(state["candidates"]), alive(p.pid), oct(captures[0].stat().st_mode & 0o777),
            order[0] if order else None)


attempt("a busy orphaned headless browser is captured (0600) before any signal, then cleaned", busy_browser,
        (["OrphanBusyLoopCleaned"], 0, False, "0o600", ("signal", 1)))


def busy_other():
    p = fake(BUSY, name="worker", args=())
    state, alerts, captures, order = whole_run(p)
    return alerts, len(captures), alive(p.pid), order


attempt("a busy process that is no browser is captured and alerted, never signalled", busy_other,
        (["OrphanBusyLoop"], 1, True, []))


def idle_browser():
    p = fake("time.sleep(60)\n")
    state, alerts, captures, order = whole_run(p)
    return state["candidates"], alerts, alive(p.pid)


attempt("an idle headless browser is never a candidate", idle_browser, ({}, [], True))


def alert_shape():
    got = []

    class Stub(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            got.append((self.path, json.loads(self.rfile.read(int(self.headers["Content-Length"])))))
            self.send_response(200)
            self.end_headers()

        def log_message(self, *a):
            pass
    server = http.server.HTTPServer(("127.0.0.1", 0), Stub)
    threading.Thread(target=server.handle_request, daemon=True).start()
    ok = ow.post_alert("http://127.0.0.1:%d/api/v2/alerts" % server.server_address[1], "OrphanBusyLoop",
                       "warning", "s", "d")
    server.server_close()
    path, body = got[0]
    return ok, path, sorted(body[0]), sorted(body[0]["labels"]), sorted(body[0]["annotations"])


attempt("the Alertmanager post has the v2 alert shape", alert_shape,
        (True, "/api/v2/alerts", ["annotations", "endsAt", "labels", "startsAt"],
         ["alertname", "instance", "severity"], ["description", "summary"]))
print("done", "yes", "yes", sep="\t", file=out, flush=True)
PY
    t_eq "the watchdog checks ran to the end" "$?" 0
    t_has "every watchdog check reported" "$(<"${T_TMP}/watchdog")" $'done\tyes\tyes'
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/watchdog"
fi

#===============================================================================
t_section "the page: action logs, update job and Command layout, run from index.html"
#===============================================================================
if ! command -v node >/dev/null 2>&1; then
    t_skip "the page's scripts and layout" "node is missing"
else
    timeout 60 node - "${T_ROOT}" >"${T_TMP}/page" <<'JS'
const fs = require("fs");
const [root] = process.argv.slice(-1);
const { load, check } = require(root + "/tests/lib/page.js");
const file = root + "/bridge/index.html";
const page = fs.readFileSync(file, "utf8");
// The update buttons' shared view logic, which gkAction and renderGkJob call
const UPDATE = ["gkElapsedStr", "gkJobRunning", "gkLastResultText", "gkUpdateView", "syncGkUpdateUI"];
const updateState = (page.match(/^let gkUpdateState = [\s\S]*?\};$/m) || [""])[0];

const stubs = `
const logs = [], els = new Proxy({logs}, {get: (t, k) => t[k] || (t[k] = {value: "", textContent: "",
    disabled: false, addEventListener() {}, innerHTML: ""})});
const $ = id => els[id];
const label = (ok, s) => s || (ok ? "OK" : "FAILED");
function gkLog(id, ok, out, s) { logs.push(label(ok, s)); }
function cmdEnrollLog(ok, out, s) { logs.push(label(ok, s)); }
let reply, gkBusy = false, cmdEnrollBusy = false, gkCleanupBusy = false, gkCleanupData = {categories: [
    {id: "tmp", label: "t", bytes: 1, count: 1, desc: "d"}]}, gkJobLoggedFor = null;
${updateState}
els.setReply = r => { reply = r; };
const fetch = async () => {
    if (reply === "throw") throw new Error("offline");
    return {ok: reply.status === 200, status: reply.status,
            json: async () => { if (reply.body === null) throw new Error("not JSON"); return reply.body; }};
};
const confirm = () => true, setTimeout = () => 0, fetchGatekeeper = () => {}, fetchCommand = () => {},
      renderGkCleanup = () => {}, loadGkCleanup = () => {}, fmtBytes = String, esc = String, dateStr = String,
      gkKv = rows => rows.map(r => r.join(": ")).join(" | "), GK_REBOOT_CONFIRM = "";
`;
const lastLog = async (w, fn, reply) => {
    w.els.setReply(reply);
    await fn();
    return w.els.logs[w.els.logs.length - 1];
};
const REPLIES = [
    {status: 200, body: {ok: true}},
    {status: 502, body: {ok: false, unknown: true, may_have_applied: true}},
    {status: 202, body: {ok: false, timed_out: true, still_running: true, state: "running"}},
    {status: 502, body: {ok: false, state: "unknown"}},
    {status: 200, body: null},
    "throw",
    {status: 400, body: {ok: false, error: "no"}},
];

(async () => {
    await check("enrollment actions log OK only on proof, UNKNOWN when unproven, FAILED only when proven", async () => {
        const w = load(file, ["cmdEnrollAction"], stubs);
        const got = [];
        for (const r of REPLIES) got.push(await lastLog(w, () => w.cmdEnrollAction("revoke", "192.0.2.1", "x"), r));
        return got;
    }, ["OK", "UNKNOWN", "UNKNOWN", "UNKNOWN", "UNKNOWN", "UNKNOWN", "FAILED"]);
    await check("a gatekeeper timeout or unknown outcome logs UNKNOWN for actions, never FAILED", async () => {
        const w = load(file, ["gkAction", ...UPDATE], stubs);
        const got = [];
        for (const r of [REPLIES[2], REPLIES[3], REPLIES[1], "throw", REPLIES[6]]) {
            got.push(await lastLog(w, () => w.gkAction("update-everything", "Update", "?"), r));
        }
        return got;
    }, ["UNKNOWN", "UNKNOWN", "UNKNOWN", "UNKNOWN", "FAILED"]);
    await check("and for cleanups too", async () => {
        const w = load(file, ["runGkCleanup"], stubs);
        const got = [];
        for (const r of [REPLIES[2], REPLIES[3], "throw", REPLIES[6]]) {
            got.push(await lastLog(w, () => w.runGkCleanup("tmp"), r));
        }
        return got;
    }, ["UNKNOWN", "UNKNOWN", "UNKNOWN", "FAILED"]);
    const job = (state, eeprom) => ({state, finished_at: state === "done" ? 5 : null, eeprom, steps: [],
                                     current_step: "x", upgradable_after: null});
    await check("the EEPROM row says up to date only when the check said so", () => {
        const w = load(file, ["renderGkJob", ...UPDATE], stubs);
        return [{update_available: true}, {update_available: false}, {update_available: null}, {}].map(e => {
            w.renderGkJob(job("done", e), {});
            return /Bootloader EEPROM: ([a-z]+( [a-z]+)*)/.exec(w.els["gk-update-job"].innerHTML)[1];
        });
    }, ["update available", "up to date", "unknown", "unknown"]);
    await check("a starting job disables Update and a stale one shows as unknown", () => {
        const w = load(file, ["renderGkJob", ...UPDATE], stubs);
        w.renderGkJob(job("starting"), {});
        const starting = [w.els["gk-update-all"].disabled, w.els["gk-update-job"].innerHTML.includes("starting")];
        w.renderGkJob({state: "unknown", stale: true, previous_state: "running"}, {});
        return [starting, w.els["gk-update-job"].innerHTML.includes("outcome not proven")];
    }, [[true, true], true]);

    await check("the Unlock card shows the proof and its date, and never guesses one", () => {
        const w = load(file, ["renderCommand", "cmdObj", "cmdArr", "cmdVal", "cmdNum", "cmdBool", "cmdWhen",
            "cmdStateKind", "cmdBadge", "cmdDot", "cmdItemParts", "cmdListHtml", "cmdScalarRows", "cmdDetailRow",
            "cmdFamilyLabel", "kvRow", "esc"], `
const els = new Proxy({}, {get: (t, k) => t[k] || (t[k] = {textContent: "", innerHTML: ""})});
const $ = id => els[id], fmt = String, dateStr = String;
let commandRenderSig = "";`);
        return [{unlock_proven: true, unlock_proven_date: "2026-12-29", pending_test_reboot: false},
                {pending_test_reboot: true}, {}].map(unlock => {
            w.renderCommand({unlock});
            return /<span>Unlock proven<\/span><b>([^<]*)<\/b>/.exec(w.els["cmd-unlock"].innerHTML)[1];
        });
    }, ["yes — end to end 2026-12-29", "no — test reboot still pending", "UNKNOWN"]);

    const tab = page.slice(page.indexOf('<div id="tab-command"'));
    const css = page.slice(page.indexOf("#tab-command{color-scheme"), page.indexOf("</style>"));
    await check("Command cards are a top-aligned grid, never CSS columns or masonry", () => {
        const rules = [...css.replace(/\/\*[\s\S]*?\*\//g, "").matchAll(/([^{}]+)\{([^{}]*)\}/g)];
        const onCards = rules.filter(([, selector]) => /\.(cmd-grid|card|cmd-stack|s\d+)\s*(,|$)/.test(selector));
        return [/#tab-command \.cmd-grid\{display:grid[^}]*align-items:start/.test(css), onCards.length > 0,
                onCards.filter(([, , body]) => /(^|;)\s*(columns|column-count)\s*:|masonry/.test(body)).length];
    }, [true, true, 0]);
    await check("the two card stacks are Exit+Backup and Update+Power", () =>
        tab.split(/class="cmd-stack[ "]/).slice(1, 3).map(s =>
            [...s.split(/\n      <\/div>/)[0].matchAll(/id="cmd-([a-z]+)-state"/g)].map(m => m[1])),
    [["exit", "backup"], ["updates", "power"]]);
    await check("Family, Unlock, Clients, Security, Dependencies and Diagnostics span the full width", () => {
        const wide = [...tab.split('id="tab-gatekeeper"')[0].matchAll(/<section class="card (s\d+)"[^>]*>\s*<h2>.*?id="cmd-([a-z]+)-state"/g)]
            .filter(m => m[1] === "s12").map(m => m[2]);
        return wide;
    }, ["family", "unlock", "clients", "security", "deps", "diag"]);
    await check("Security, Dependency and Diagnostics flow in columns from 1100 px, one column on a phone", () => {
        const at = (query, rule) => {
            const block = css.split("@media(" + query + ")").slice(1).map(s => s.split("\n  }")[0]).join();
            return block.includes(rule);
        };
        return [at("min-width:1100px", "#cmd-security .cmd-list{columns:2}"),
                at("min-width:1900px", "#cmd-security .cmd-list{columns:3}"),
                at("min-width:1100px", "#cmd-deps .cmd-list{columns:3}"),
                at("min-width:1100px", "#tab-command .cmd-diag{column-count:2"),
                at("max-width:640px", "#cmd-deps .cmd-list{columns:1}"),
                at("max-width:640px", "#tab-command .cmd-diag{column-count:1}")];
    }, [true, true, true, true, true, true]);
    console.log("done\tyes\tyes");
})();
JS
    t_eq "the page checks ran to the end" "$?" 0
    t_has "every page check reported" "$(<"${T_TMP}/page")" $'done\tyes\tyes'
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/page"
fi

#===============================================================================
t_section "update.sh never asks to recreate the Fing derivative from latest"
#===============================================================================
BASE="sha256:5b9844651285ab58e5d2885a2ba87f2183b0abb95e2c5cdd7f30a60743d8eef3"

# fing_update <labels> <latest image's layers> - ds_update_fing_agent with a stand-in docker. The
# running image is two layers on top of "base", and latest's digest is always the Dockerfile's
fing_update() {
    FING_LABELS="$1" FING_LAYERS="$2" FING_DIGEST="fing/fing-agent@${BASE}" \
        LIB="${T_PI}/lib/security_stack.sh" bash -c '
        source "${LIB}" >/dev/null 2>&1
        _dsh_docker() {
            case "$*" in
                *".Config.Labels"*) echo "${FING_LABELS}" ;;
                *RootFS*sha256:running) echo "base upgrade removal" ;;
                *RootFS*) echo "${FING_LAYERS}" ;;
                *RepoDigests*) echo "${FING_DIGEST}" ;;
                *"{{.Image}}"*) echo sha256:running ;;
                *"{{.Id}}"*) echo sha256:latest ;;
            esac
        }
        ds_update_fing_agent
        echo "stale=${DS_FING_STALE} rebuild=${DS_FING_REBUILD:-}"
    ' 2>&1
}

if ! command -v sed >/dev/null 2>&1; then
    t_skip "the Fing update checks" "sed is missing"
else
    DERIVED="fing-apt-patched-ndt7removed-20261226|fing/fing-agent:v1.2.0"
    result="$(fing_update "${DERIVED}" "base")"
    t_has "the derivative of the current base needs nothing" "${result}" "stale=false rebuild=false"
    result="$(fing_update "${DERIVED}" "newbase")"
    t_has "an old container asks for a rebuild, whatever the Dockerfile now says" "${result}" "stale=false rebuild=true"
    t_has "and warns against recreating from latest" "${result}" "Do not recreate it from"
    result="$(fing_update "${DERIVED}" "")"
    t_has "a base that cannot be read is not called current" "${result}" "stale=false rebuild=true"
    result="$(fing_update "|" "base")"
    t_has "a stock Fing with a newer image still asks to recreate it" "${result}" "stale=true rebuild=false"
fi

#===============================================================================
t_section "the Prometheus rules for sustained load"
#===============================================================================
RULES="${T_PI}/stack/internet-monitoring/prometheus/alert.rules"
rules="$(cat "${RULES}" 2>/dev/null || true)"
t_has "PiCpuSustainedHigh is defined" "${rules}" "alert: PiCpuSustainedHigh"
t_has "PiTempWarmSustained is defined" "${rules}" "alert: PiTempWarmSustained"
PROM="$(sed -n 's/^ *"prometheus=\([^"]*\)"$/\1/p' "${T_PI}/lib/stack_versions.sh")"
if command -v promtool >/dev/null 2>&1; then
    t_ok "promtool accepts the rules" promtool check rules "${RULES}"
elif command -v docker >/dev/null 2>&1 && docker image inspect "${PROM}" >/dev/null 2>&1; then
    t_ok "promtool (in ${PROM}) accepts the rules" docker run --rm --pull=never --network none \
        --entrypoint promtool -v "${RULES%/*}:/r:ro" "${PROM}" check rules /r/alert.rules
else
    t_skip "promtool check rules" "neither promtool nor ${PROM} is here"
fi

t_finish
