#!/bin/bash
#===============================================================================
# File: bridge-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the Bridge behaviour the 2026-12-24 review threads and the
#              gaps after them were about: the Versions tab keeps its cache when
#              Docker's inventory fails, marks the model busy only under its
#              lock, reads release notes to the end of the list (else unknown),
#              caches a model verdict per release notes; the image monitoring
#              never reads a failed run, a failed database update, a repush, a
#              missing or old report or a lagging browser as fine, and tells
#              Fing and ntopng drift apart from unknown; an older manifest never
#              replaces a fresher proven verdict, a stale or error-marked one
#              never reads current, not from a cached payload and not in
#              Reactor, and a label-less ntopng is read without being started; both
#              model calls ask for two threads; the server gives each announcement
#              its own file and a client stalled in the TLS handshake blocks no
#              other (Cleanup has its own suite, cleanup-tests.sh). Since
#              2026-12-25: Fing's "current" filled in from the manifest goes
#              unknown with it, Reactor says unknown instead of all-clear,
#              throttled means now, the Cast tab connects to nothing until a
#              control, speedtest values outlast their hourly scrape and the tab
#              bar keeps its icons; a failed registry check is unknown on every
#              surface, a manifest without the running container keeps no
#              "current", and a CVE scan counts only for the image_id it scanned,
#              so rows, Security and the Versions header go unknown together
#              (the page is run with node; Gatekeeper has its own suite,
#              gatekeeper-tests.sh).
#
#              The Bridge's Python files are copied to a scratch directory, with
#              HOME there too. GitHub, Ollama, Docker and the Cast device are
#              stand-ins; the announcement and HTTPS tests serve on free
#              localhost ports, the HTTPS one with a throwaway openssl certificate.
#
# Usage: ./tests/bridge-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# T_NAME, T_TMP and T_ROOT belong to lib/harness.sh
# shellcheck disable=SC2034,SC2154

T_NAME="bridge"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

if ! command -v python3 >/dev/null 2>&1; then
    t_skip "every check" "python3 is missing"
    t_finish
    exit $?
fi

mkdir -p "${T_TMP}/bridge" "${T_TMP}/home"
cp "${T_ROOT}"/bridge/*.py "${T_TMP}/bridge/"

# The Python part prints "name<TAB>got<TAB>want" lines, checked below
HOME="${T_TMP}/home" PYTHONDONTWRITEBYTECODE=1 timeout 120 python3 - "${T_TMP}/bridge" "${T_ROOT}" >"${T_TMP}/results" <<'PY'
import html
import http.client
import inspect
import io
import json
import pathlib
import re
import subprocess
import sys
import tarfile
import threading
import time
import types
import urllib.error
import uuid as uuidlib

here = pathlib.Path(sys.argv[1]).resolve()
root = pathlib.Path(sys.argv[2])
sys.path.insert(0, str(here))


def refuse(*args, **kwargs):
    raise AssertionError("a real command was about to run: %r" % (args,))


# image_monitor.py looks for nice, ionice and taskset when it is imported
subprocess.run = lambda cmd, **kwargs: subprocess.CompletedProcess(cmd, 1, "", "")
import image_monitor as monitor

subprocess.run = refuse
import app
import reactor
import versions_tab as v

real_apt_pending = v._apt_pending
real_check_image = v._check_image

assert v.HERE == here and app.HERE == here


def check(name, got, want):
    print(name, got, want, sep="\t")


# A Docker inventory that fails must not replace the cached versions with an empty list
OLD = json.dumps({"containers": ["cached"]})
v.CACHE_FILE.write_text(OLD)
v._dpkg_packages = lambda: {}
v._apt_pending = lambda: {"pending": []}
v._os_release = lambda: {}
real_host_rows = v._host_rows
v._host_rows = lambda *a: []
v._eeprom = lambda: None
real_run = v._run
v._run = lambda cmd, timeout=20: ""
v._refresh_worker()
v._run = real_run
check("a failed Docker inventory keeps the old cache", v.CACHE_FILE.read_text(), OLD)
check("and says why", "docker" in (v._STATE["error"] or ""), True)
# the failed refresh above must not stay on the payloads the checks below read
v._STATE["error"] = None


sent = []


def model_says(severe, quote=""):
    verdict = {"severe_security_issue": severe, "summary": "a summary", "evidence_quote": quote}
    body = json.dumps({"message": {"content": json.dumps(verdict)}}).encode()
    return lambda req, timeout=None: sent.append(json.loads(req.data)) or io.BytesIO(body)


# The classifier's busy marker is set and cleared while the model lock is held
stamps = []
real_touch = v.model_idle.touch
v.model_idle.touch = lambda source, busy_seconds=0: stamps.append(
    ("set" if busy_seconds else "clear", v._MODEL_LOCK.locked())) or True
v.urllib.request.urlopen = model_says(False)
v._model_classify("routine fixes", "busy-marker")
check("the busy marker is set and cleared under the model lock", stamps,
      [("set", True), ("clear", True)])
v.model_idle.touch = lambda source, busy_seconds=0: True

# Under the unit's CPU quota Ollama's default thread count crawls: both callers ask for two
check("the classifier runs the model on two threads", sent[-1]["options"].get("num_thread"), 2)
answer = reactor._chat("how is the reactor?", [])
check("and so does Reactor chat", (answer["ok"], sent[-1]["options"].get("num_thread")), (True, 2))


def release(tag, body="routine fixes", prerelease=False):
    return {"tag_name": tag, "name": tag, "body": body, "prerelease": prerelease}


def serve(*pages):
    def fake(url, timeout=10, headers=None):
        n = int(url.rsplit("page=", 1)[1])
        return (list(pages[n - 1]) if n <= len(pages) else []), {}
    v._http_json = fake


# A floating tag keeps its name when its notes change: the verdict for the old notes must not answer
serve([release("v1.0.0")])
v.urllib.request.urlopen = model_says(False)
first = v._release_priority("pihole/pihole", "latest", None)
hole = "This closes a remote code execution hole in the web interface."
serve([release("v1.1.0", hole)])
v.urllib.request.urlopen = model_says(True, hole)
second = v._release_priority("pihole/pihole", "latest", None)
check("new notes under the same tag are classified again, and a floating tag is never normal",
      "%s %s" % (first["priority"], second["priority"]), "unknown high")

v._model_classify = lambda text, cache_key: None
# A backport can put an older version ahead of releases not seen yet (GitHub lists by creation date)
serve([release("v2.9.1")] + [release("v3.1.0", prerelease=True)] * 99,
      [release("v3.2.0"), release("v3.1.0", "This is a security release."), release("v3.0.0")])
out = v._release_priority("pihole/pihole", "v3.0.0", "v3.2.0")
check("a backport does not end the paging before the target is read", out["priority"], "high")
serve([release("v3.1.0"), release("v3.0.0")])
out = v._release_priority("pihole/pihole", "v3.0.0", "v3.2.0")
check("notes that never reach the target are unknown, not normal", out["priority"], "unknown")
# The target and the current release on page 1 prove nothing: the list is in creation order
serve([release("v3.2.0"), release("v3.0.0")] + [release("v2.9.0")] * 98,
      [release("v3.1.0", "This is a security release.")])
out = v._release_priority("pihole/pihole", "v3.0.0", "v3.2.0")
check("a security release past the target and current on page 1 is still read", out["priority"], "high")
serve([release("v3.2.0")] + [release("v2.9.0")] * 99, *[[release("v2.9.0")] * 100] * 9)
out = v._release_priority("pihole/pihole", "v3.0.0", "v3.2.0")
check("the page cap leaves the history unproven: unknown, never normal", out["priority"], "unknown")
v.model_idle.touch = real_touch

# Each announcement gets its own file and URL: a later one can never replace the audio a speaker
# has not fetched yet, and the lock still serializes transcode and play
app.ANNOUNCE_FILE = here / "announce.mp3"
app.ANNOUNCE_FILE.write_bytes(b"legacy")
tokens = []
playing = []
overlap = []
entered = threading.Event()


def play(token):
    tokens.append(token)
    playing.append(1)
    overlap.append(len(playing))
    entered.set()
    time.sleep(0.6)
    playing.pop()
    return True, "", None  # playback has started, but the speaker may not have fetched yet


app._cast_play_announce = play
app.Handler.log_message = lambda *a: None
server = app.ThreadingHTTPServer(("127.0.0.1", 0), app.Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
answers = []


def announce(data):
    conn = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=30)
    conn.request("POST", "/api/cast/announce", body=data, headers={"Content-Type": "audio/mpeg"})
    answers.append(json.loads(conn.getresponse().read()).get("ok"))


def fetch(query):
    conn = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=30)
    conn.request("GET", "/cast-announce.mp3" + query)
    response = conn.getresponse()
    return response.status, response.read()


one = threading.Thread(target=announce, args=(b"first",))
one.start()
entered.wait(10)
two = threading.Thread(target=announce, args=(b"second",))
two.start()
one.join(30)
two.join(30)
check("both announcements are answered", sorted(answers, key=str), [True, True])
check("one announcement is prepared at a time", max(overlap, default=0), 1)
check("each has its own token", len(set(tokens)), 2)
check("after the second, the first URL still serves the first audio",
      [fetch("?t=" + t) for t in tokens], [(200, b"first"), (200, b"second")])
check("the bare URL still serves the shared file", fetch(""), (200, b"legacy"))
check("a malformed token is refused", [fetch(q)[0] for q in ("?t=../app.py", "?t=" + "g" * 32)], [404, 404])
server.shutdown()

# The monitoring the Security tab and the audit read: what cannot be proven is unknown
kinds = lambda items: sorted("%s:%s" % (i["kind"], i["priority"]) for i in items)
check("no scan on record is unknown, not all-clear",
      kinds(v._security_items([], {}, {"manifest": None, "scan": None, "scan_stale": True,
                                        "scan_age_seconds": None})), ["scan-stale:unknown"])
repushed = [{"name": "suricata", "container": "suricata", "image": "jasonish/suricata:8.0.9",
             "image_id": "sha256:s", "update": {"state": "repushed", "priority": "unknown"}}]
check("a same-tag repush is unknown, to be inspected",
      kinds(v._security_items(repushed, {}, {"manifest": None, "scan_stale": False, "scan_age_seconds": 1,
                                             "scan": {"grype_db_updated": True,
                                                      "images": [{"name": "suricata", "role": "running",
                                                                  "image_id": "sha256:s"}]}})),
      ["repushed:unknown"])
# apt answers through either reader; the exit status is what tells a failed check from an empty one
def with_apt(rc, out, err, fn):
    saved = v._run, getattr(v, "_run_rc", None)
    v._run = lambda cmd, timeout=20: out if rc == 0 else ""
    v._run_rc = lambda cmd, timeout=20: (rc, out, err)
    try:
        return fn()
    finally:
        v._run = saved[0]
        if saved[1] is None:
            del v._run_rc
        else:
            v._run_rc = saved[1]


real_apt = with_apt(0, "firefox/stable 162.0-1 arm64 [upgradable from: 161.0-1]", "",
                    lambda: real_apt_pending()["pending"])
check("a browser update from a suite not named -security is a security check",
      [(p["name"], p["security"], p["security_check_required"]) for p in real_apt], [("firefox", True, True)])

# image_monitor.py: same-tag repush and browser verdicts
monitor.hub_digest = lambda repo, tag: ("sha256:" + "b" * 64, None)
entry = {"key": "running|x", "repo": "jasonish/suricata", "tag": "8.0.9", "kind": "upstream",
         "repo_digests": ["jasonish/suricata@sha256:" + "a" * 64], "pinned_digest": None,
         "image_id": "sha256:" + "c" * 64, "age_days": 1, "warnings": []}
prev = {"entries": [{"key": "running|x", "upstream": {"remote_digest": "sha256:" + "a" * 64}}]}
monitor.check_upstream([entry], prev)
check("the monitor marks a repush as such", entry["upstream"]["state"], "repushed-unknown")
dpkg = subprocess.CompletedProcess([], 0, "install ok installed\t162.0-1", "")
monitor.run = lambda cmd, timeout=600: dpkg if cmd[-1] == "firefox" else subprocess.CompletedProcess([], 1, "", "")
monitor.http_json = lambda url, timeout=15: {"LATEST_FIREFOX_VERSION": "162.0.2"}
check("Firefox behind Mozilla needs a security check",
      [b["state"] for b in monitor.host_browsers()], ["security-check-required"])

# A run that cannot list Docker keeps the earlier reports and marks them; it never writes an all-clear
dash = pathlib.Path.home() / "network-dashboard"
dash.mkdir()
monitor.SCAN = pathlib.Path.home() / "image-scan"
monitor.MANIFEST = dash / "local_images_manifest.json"
monitor.SUMMARY = dash / "image_scan_summary.json"
monitor.log = lambda msg: None
sys.argv = ["image_monitor.py", "daily"]
docker = {}
monitor.run = lambda cmd, timeout=600: docker.get(
    " ".join(cmd[:3]), subprocess.CompletedProcess(cmd, 1, "", "Cannot connect to the Docker daemon"))
monitor.MANIFEST.write_text(json.dumps({"generated_at": 111, "entries": [{"key": "kept"}], "host_browsers": []}))
monitor.SUMMARY.write_text(json.dumps({"generated_at": 111, "grype_db_updated": True, "images": [{"name": "kept"}]}))
rc = monitor.main()
m, s = (json.loads(p.read_text()) for p in (monitor.MANIFEST, monitor.SUMMARY))
check("Docker down: the run fails", rc, 2)
check("the earlier findings and their dates stand",
      (m["generated_at"], m["entries"], s["generated_at"], s["images"]),
      (111, [{"key": "kept"}], 111, [{"name": "kept"}]))
check("and both reports say the inventory failed",
      ["docker ps failed" in r.get("inventory_error", {}).get("detail", "") for r in (m, s)], [True, True])
monitor.MANIFEST.unlink()
monitor.SUMMARY.unlink()
rc = monitor.main()
s = json.loads(monitor.SUMMARY.read_text())
check("with no earlier report the empty one is marked too",
      (rc, s["images"], "inventory_error" in s), (2, [], True))
check("B-028: and its totals are null, never an empty object", s.get("totals_running_cron", "absent"), None)

# B-028: a scan that fails after the manifest, with no earlier summary, writes null totals too
saved = monitor.check_upstream, monitor.inventory, monitor.scan, monitor.host_browsers
monitor.check_upstream = lambda entries, prev: []
monitor.inventory = monitor.host_browsers = lambda: []
monitor.scan = refuse
monitor.SUMMARY.unlink()
rc = monitor.main()
s = json.loads(monitor.SUMMARY.read_text())
check("B-028: a failed scan with no earlier summary has null totals",
      (rc, s.get("totals_running_cron", "absent"), "inventory_error" in s), (2, None, True))
monitor.check_upstream, monitor.inventory, monitor.scan, monitor.host_browsers = saved
docker["docker ps -aq"] = subprocess.CompletedProcess([], 0, "a\nb\n", "")
docker["docker inspect a"] = subprocess.CompletedProcess(
    [], 0, json.dumps([{"Name": "/a", "Image": "sha256:a", "Config": {"Image": "a:1"}}]), "")
monitor.MANIFEST.unlink()
rc = monitor.main()
check("a partial inventory is refused",
      (rc, "1 of 2" in json.loads(monitor.MANIFEST.read_text()).get("inventory_error", {}).get("detail", "")),
      (2, True))

# A known-exploited CVE with no fix stays listed, whatever its severity
found = monitor.summarize(
    {"key": "k", "name": "n", "ref": "r", "role": "running", "image_id": "sha256:1"}, "sbom.json",
    {"matches": [{"vulnerability": {"id": "CVE-1", "severity": "Low", "fix": {"state": "not-fixed"},
                                    "knownExploited": [{}]}, "artifact": {"name": "p", "version": "1"}}]})
check("an unfixable known-exploited CVE is listed",
      ([t["id"] for t in found["top"]], found.get("kev_unfixable_ids")), (["CVE-1"], ["CVE-1"]))


SCANNED = {"key": "running|x", "name": "x", "role": "running", "image_id": "sha256:x"}


def monitoring(scan=None, manifest=None, **kw):
    clean = dict(SCANNED, fixable_critical=0, fixable_high=0, kev=0)
    return dict({"manifest": manifest or {"entries": []},
                 "scan": dict({"grype_db_updated": True, "images": [clean]}, **(scan or {})),
                 "scan_stale": False, "scan_age_seconds": 1, "manifest_stale": False}, **kw)


def security(**kw):
    return kinds(v._security_items([], {}, monitoring(**kw)))


exploited = dict(SCANNED, fixable_critical=0, fixable_high=0, kev=1, kev_ids=["CVE-1"],
                 kev_unfixable_ids=["CVE-1"])
check("an unfixable KEV reaches the Security tab", security(scan={"images": [exploited]}), ["cve:high"])
check("so does a failed Grype database update",
      security(scan={"grype_db_updated": False}), ["grype-db:unknown"])
check("and a failed run, however fresh the kept findings",
      security(scan={"inventory_error": {"detail": "docker down"}}), ["inventory-error:unknown"])
v.MANIFEST_FILE.write_text(json.dumps({"generated_at": time.time() - 49 * 3600, "entries": []}))
v.SCAN_FILE.write_text(json.dumps({"generated_at": time.time(), "grype_db_updated": True,
                                   "images": [SCANNED]}))
check("an old manifest is unknown", kinds(v._security_items([], {}, v._monitoring())), ["manifest-stale:unknown"])
drifted = lambda days: {"entries": [{"key": "running|ntopng", "name": "ntopng", "container": "ntopng",
                                     "ref": "ntopng-arm64:latest", "role": "running", "image_id": "sha256:n",
                                     "upstream": {"state": "drift", "behind_days": days}}]}
ntopng_scanned = {"images": [dict(SCANNED, fixable_critical=0, fixable_high=0, kev=0),
                             {"key": "running|ntopng", "name": "ntopng", "role": "running",
                              "image_id": "sha256:n"}]}
check("an ntopng more than 7 days behind ntop is high",
      (security(manifest=drifted(7), scan=ntopng_scanned), security(manifest=drifted(8), scan=ntopng_scanned)),
      (["upstream-drift:unknown"], ["upstream-drift:high"]))
v.MANIFEST_FILE.write_text(json.dumps({"generated_at": time.time(), "entries": [{
    "name": "ntopng", "container": "ntopng", "repo": "ntopng-arm64", "ref": "ntopng-arm64:latest",
    "role": "running", "upstream": {"state": "drift", "behind_days": 8}}]}))
row = v._overlay_monitoring({"containers": [{"name": "ntopng", "container": "ntopng",
                                             "image": "ntopng-arm64:latest", "update": {"state": "local"}}],
                             "apt": {}})["containers"][0]["update"]
check("and its Versions row says so", (row["state"], row.get("priority")), ("update", "high"))

# ntop_upstream: how far behind, and since when the same drift has been seen
monitor.http_text = lambda url, timeout=15: (
    "Package: ntopng\nVersion: 7.1.261223-1\nPackage: ntopng-data\nVersion: 7.1.261223\n"
    "Package: ndpi\nVersion: 6.1\n")
built = {"base_digest": None, "labels": {"com.deathstar.ntopng.version": "7.1.261213-1",
                                         "com.deathstar.ntopng-data.version": "7.1.261213",
                                         "com.deathstar.ndpi.version": "6.1"}}
seen = monitor.ntop_upstream(built)
check("the build's age behind the index is counted", (seen["state"], seen.get("behind_days")), ("drift", 10))
again = monitor.ntop_upstream(built, dict(seen, drift_since=time.time() - 3 * 86400 - 60))
check("an unfixed drift keeps its first-seen date", "first seen 3 day(s) ago" in again["detail"], True)

# Fing: the running image's ID is not the registry digest, so identity is layers plus RepoDigest
registry = "sha256:" + "d" * 64
monitor.hub_digest = lambda repo, tag: (registry, None)
fing = {"ref": "fing/fing-agent:latest", "layers": ["l1", "l2"]}
pair = [dict(fing, role="running", image_id="sha256:" + "e" * 64, repo_digests=[]),
        dict(fing, role="reference", image_id="sha256:" + "f" * 64,
             repo_digests=["fing/fing-agent@" + registry])]
check("matching layers and RepoDigest are current, not drift for ever",
      monitor.fing_upstream(pair[0], pair)["state"], "current")
bare = dict(entry, key="running|y", repo_digests=[], warnings=[])
monitor.check_upstream([bare], {})
check("an image with no RepoDigest is unknown, not drifted", bare["upstream"]["state"], "unknown")

# The Versions tab proves Fing by its layers too, and never calls a different image local
asked = []
v._app_versions = lambda: {}
v._check_image = lambda ref, digest, has, created=None, **kw: asked.append(digest) or {"state": "current"}
running_fing = json.dumps([{"Name": "/FingAgent", "Image": "sha256:run", "State": {"Status": "running"},
                            "Config": {"Image": "fing/fing-agent:latest"}}])


def fing_row(tagged_layers):
    images = {"sha256:run": [{"Id": "sha256:run", "RootFS": {"Layers": ["l1"]}}],
              "fing/fing-agent:latest": [{"Id": "sha256:tag", "RootFS": {"Layers": tagged_layers},
                                          "RepoDigests": ["fing/fing-agent@" + registry]}]}

    def run(cmd, timeout=20):
        if cmd[1] == "ps":
            return "f"
        if cmd[1] == "inspect":
            return running_fing
        if cmd[1:3] == ["image", "inspect"]:
            return json.dumps(images.get(cmd[3], []))
        return ""
    v._run = run
    v._run_rc = lambda cmd, timeout=20: (0, run(cmd, timeout), "")
    return v._containers()[0][0]["update"]["state"]


real_run, real_run_rc = v._run, v._run_rc
check("the Versions tab compares the tagged image's digest", (fing_row(["l1"]), asked[-1:]),
      ("current", [registry]))
check("different layers are unknown", fing_row(["l2"]), "unknown")
v._run, v._run_rc = real_run, real_run_rc

# A: a Fing container created from the current latest is the tagged image itself, so there is no second
# "reference" image; its own RepoDigest is what Docker Hub is compared with
one = {"Id": "sha256:one", "RepoTags": ["fing/fing-agent:latest"], "RepoDigests": ["fing/fing-agent@" + registry],
       "RootFS": {"Layers": ["l1"]}, "Config": {}, "Created": "2026-12-01T00:00:00Z"}


def one_image(cmd, timeout=600):
    out = {"ps": "c1\n", "images": "sha256:one\n", "image": json.dumps([one]),
           "inspect": json.dumps([{"Name": "/FingAgent", "Image": "sha256:one",
                                   "Config": {"Image": "fing/fing-agent:latest"}}])}.get(cmd[1], "")
    return subprocess.CompletedProcess(cmd, 0, out, "")


monitor.run = one_image
recreated = []
for latest in (registry, "sha256:" + "9" * 64):
    monitor.hub_digest = lambda repo, tag: (latest, None)
    recreated += [e["upstream"]["state"] for e in monitor.check_upstream(monitor.inventory(), {})]
check("a recreated Fing is current, and drift once Docker Hub moves", recreated, ["current", "drift"])
monitor.hub_digest = lambda repo, tag: (registry, None)
check("a tagged Fing image that is not running is judged alone",
      monitor.fing_upstream(pair[1], [pair[1]])["state"], "current")

HOUR = 3600


def overlaid(manifest_age, upstream, row, versions_age=HOUR, failed_ago=None, entry=None, extra=None):
    now = time.time()
    e = dict({"name": "ntopng", "container": "ntopng", "repo": "ntopng-arm64", "ref": "ntopng-arm64:latest",
              "role": "running", "upstream": dict(upstream, checked_at=now - manifest_age)}, **(entry or {}))
    report = {"generated_at": now - manifest_age, "entries": [e]}
    if failed_ago is not None:
        report["inventory_error"] = {"at": now - failed_ago, "detail": "docker down"}
    v.MANIFEST_FILE.write_text(json.dumps(report))
    c = dict({"name": "ntopng", "container": "ntopng", "image": "ntopng-arm64:latest", "update": row},
             **(extra or {}))
    return v._overlay_monitoring({"checked_at": now - versions_age, "apt": {}, "containers": [c]})


def row_state(data):
    return data["containers"][0]["update"]["state"]


# A: an older manifest never replaces what a fresher Versions check proved
fing_entry = {"repo": "fing/fing-agent", "ref": "fing/fing-agent:latest"}
proven = overlaid(7 * 24 * HOUR, {"state": "unknown"}, {"state": "current"},
                  entry=fing_entry, extra={"identity": "layers match"})
check("a stale manifest's unknown does not replace a proven current",
      (row_state(proven), "upstream-drift" in [i["kind"] for i in proven["security_updates"]]), ("current", False))
check("an older current does not soften a fresher update",
      row_state(overlaid(3 * HOUR, {"state": "current"}, {"state": "update", "priority": "normal"})), "update")
check("a manifest newer than the Versions check still applies",
      row_state(overlaid(HOUR, {"state": "drift"}, {"state": "current"}, versions_age=3 * HOUR)), "update")

# B: "current" from old data is unknown, with the manifest's age
old = overlaid(7 * 24 * HOUR, {"state": "current"}, {"state": "local"})
update = old["containers"][0]["update"]
check("a 7-day-old current is unknown and says how old",
      (update["state"], "7.0 days old" in (update.get("detail") or ""), old["local_images"][0]["upstream"]["state"]),
      ("unknown", True, "unknown"))
check("the limit is 48 hours",
      [row_state(overlaid(h * HOUR, {"state": "current"}, {"state": "local"})) for h in (47, 49)],
      ["current", "unknown"])
check("so is a stale manifest marked by a failed run",
      row_state(overlaid(49 * HOUR, {"state": "current"}, {"state": "local"}, failed_ago=0)), "unknown")
check("a manifest of the image before a rebuild is unknown",
      [row_state(overlaid(HOUR, {"state": "current"}, {"state": "local"}, entry={"created": "A"},
                          extra={"created": now_running})) for now_running in ("A", "B")], ["current", "unknown"])
cached = overlaid(HOUR, {"state": "current"}, {"state": "local"})
report = json.loads(v.MANIFEST_FILE.read_text())
report["generated_at"] = report["entries"][0]["upstream"]["checked_at"] = time.time() - 49 * HOUR
v.MANIFEST_FILE.write_text(json.dumps(report))
check("a cached ntopng row turns unknown when its manifest goes stale",
      row_state(v._overlay_monitoring(cached)), "unknown")

# P1: a manifest a failed run marked holds the previous run's entries, however young its timestamp
fing_manifest = dict(fing_entry, name="FingAgent", container="FingAgent")
fing_container = {"name": "Fing", "container": "FingAgent", "image": "fing/fing-agent:latest"}
identified = dict(fing_container, identity="layers match")


def verdicts(data):
    why = "could not prove the Docker inventory (docker down)"
    row, image = data["containers"][0]["update"], data["local_images"][0]["upstream"]
    return (row["state"], image["state"], why in (row.get("detail") or ""), why in (image.get("detail") or ""),
            kinds(data["security_updates"]))


unproven = ("unknown", "unknown", True, True, ["inventory-error:unknown", "upstream-unknown:unknown"])
check("a marked manifest under 48 h old: ntopng is unknown, with the failure",
      verdicts(overlaid(2 * HOUR, {"state": "current"}, {"state": "local"}, failed_ago=HOUR)), unproven)
check("and so is Fing when Docker Hub gave no answer",
      verdicts(overlaid(2 * HOUR, {"state": "current"}, {"state": "error"}, failed_ago=HOUR, entry=fing_manifest,
                        extra=identified)), unproven)
check("Fing's identity proof stands only from a check made after the failed run",
      [row_state(overlaid(4 * HOUR, {"state": "current"}, {"state": "current"}, versions_age=age,
                          failed_ago=2 * HOUR, entry=fing_manifest, extra=identified))
       for age in (HOUR, 3 * HOUR)], ["current", "unknown"])
clean_scan = v.SCAN_FILE.read_text()
v.SCAN_FILE.write_text(json.dumps(dict(json.loads(clean_scan), inventory_error={"detail": "scan failed"})))
check("a failed scan alone leaves a fresh manifest's verdicts",
      verdicts(overlaid(HOUR, {"state": "current"}, {"state": "local"})),
      ("current", "current", False, False, ["inventory-error:unknown"]))
v.SCAN_FILE.write_text(clean_scan)


# P2: a payload cached while the manifest was fresh, read again after the manifest changed
def aged(report):
    report["generated_at"] = time.time() - 49 * HOUR
    for e in report["entries"]:
        e["upstream"]["checked_at"] = report["generated_at"]
    return report


def failed(report):
    return dict(report, inventory_error={"at": time.time(), "detail": "docker down"})


changes = [("49 h old", aged), ("marked", failed), ("old and empty", lambda r: aged(dict(r, entries=[]))),
           ("emptied by a failed run", lambda r: failed(dict(r, entries=[]))), ("gone", lambda r: None)]


def reread(change, row, **kw):
    cached = json.loads(json.dumps(overlaid(HOUR, {"state": "current"}, row, **kw)))
    report = change(json.loads(v.MANIFEST_FILE.read_text()))
    if report is None:
        v.MANIFEST_FILE.unlink()
    else:
        v.MANIFEST_FILE.write_text(json.dumps(report))
    data = v._overlay_monitoring(cached)
    return row_state(data), any(i["kind"] == "upstream-unknown" for i in data["security_updates"])


for label, change in changes:
    check("cached manifest current, manifest %s: ntopng and Fing are unknown" % label,
          [reread(change, {"state": "local"}),
           reread(change, {"state": "unknown"}, entry=fing_manifest, extra=fing_container)],
          [("unknown", True), ("unknown", True)])
check("a fresh manifest still reads current from the cache",
      reread(lambda r: r, {"state": "local"}), ("current", False))
check("Fing proven by the Versions check itself stays current when the manifest ages or goes",
      [reread(change, {"state": "current"}, entry=fing_manifest, extra=identified)[0]
       for change in (aged, lambda r: None)], ["current", "current"])

# Reactor reads through the same overlay, not the verdicts baked into versions_cache.json
v.start_refresh = lambda: False


def reactor_reads(change):
    v.CACHE_FILE.write_text(json.dumps(overlaid(HOUR, {"state": "current"}, {"state": "local"})))
    v.MANIFEST_FILE.write_text(json.dumps(change(json.loads(v.MANIFEST_FILE.read_text()))))
    v._STATE["data"] = None
    return reactor._cmd_versions({}).split()[-1], reactor._cmd_security({})


check("Reactor /versions: current only while the manifest is fresh and unmarked",
      [reactor_reads(change)[0] for change in (lambda r: r, aged, failed)], ["current", "unknown", "unknown"])


def drifted_since(report):
    report["entries"][0]["upstream"].update(state="drift", behind_days=8)
    return report


check("Reactor /security lists a drift the cache never saw",
      "SECURITY  ntopng" in reactor_reads(drifted_since)[1], True)

# C: an ntopng with no version labels has them read from its dpkg status, in a container never started
status = "".join("Package: %s\nStatus: install ok installed\nVersion: %s\n\n" % p for p in (
    ("libc6", "2.41-1"), ("ntopng", "7.1.261213-1"), ("ntopng-data", "7.1.261213"), ("ndpi", "6.1")))
asked_of_docker = []


def temporary_container(copy_status):
    packed = io.BytesIO()
    with tarfile.open(fileobj=packed, mode="w") as tar:
        info = tarfile.TarInfo("status")
        info.size = len(status)
        tar.addfile(info, io.BytesIO(status.encode()))

    def run(cmd, timeout=600):
        asked_of_docker.append(cmd[1])
        return subprocess.CompletedProcess(cmd, 0, "temp123\n" if cmd[1] == "create" else "", "")

    def copy(cmd, **kwargs):
        asked_of_docker.append(cmd[1])
        return subprocess.CompletedProcess(cmd, copy_status, packed.getvalue() if copy_status == 0 else b"", b"")

    monitor.run, subprocess.run = run, copy


for image_id, copy_status, want in (("sha256:n", 0, ("drift", 10)), ("sha256:m", 1, ("unknown", None))):
    asked_of_docker.clear()
    temporary_container(copy_status)
    got = monitor.ntop_upstream({"labels": {}, "image_id": image_id, "role": "running", "base_digest": None})
    check("a label-less ntopng, dpkg status %s" % ("unreadable" if copy_status else "read"),
          (got["state"], got.get("behind_days")), want)
    check("nothing is started and the temporary container goes (copy %d)" % copy_status,
          asked_of_docker, ["create", "cp", "rm"])
subprocess.run = refuse


# What a missing feature raises is a result too, so one gap does not hide the checks after it
def attempt(name, fn, want):
    try:
        got = fn()
    except Exception as e:
        got = "raised %s" % type(e).__name__
    check(name, got, want)


# B-021: Fing's identity proof covers a "current" the Versions check proved itself, not one filled in from
# the manifest because Docker Hub gave no answer
def from_manifest(change, row_at_check={"state": "error"}):
    cached = json.loads(json.dumps(overlaid(HOUR, {"state": "current"}, row_at_check, entry=fing_manifest,
                                            extra=identified)))
    report = change(json.loads(v.MANIFEST_FILE.read_text()))
    if report is None:
        v.MANIFEST_FILE.unlink()
    else:
        v.MANIFEST_FILE.write_text(report if isinstance(report, str) else json.dumps(report))
    data = v._overlay_monitoring(cached)
    return row_state(data), any(i["kind"] == "upstream-unknown" for i in data["security_updates"])


for label, change in (("49 h old", aged), ("marked", failed), ("gone", lambda r: None),
                      ("an empty file", lambda r: ""), ("an empty object", lambda r: "{}"),
                      ("old with no entries", lambda r: aged(dict(r, entries=[])))):
    attempt("Fing current from the manifest, manifest %s: unknown" % label,
            lambda: from_manifest(change), ("unknown", True))
attempt("Fing current from a fresh manifest still reads current",
        lambda: from_manifest(lambda r: r), ("current", False))
attempt("Fing current proven by the Versions check stands through an empty manifest",
        lambda: from_manifest(lambda r: "{}", {"state": "current"}), ("current", False))


def reactor_fing_versions():
    v.CACHE_FILE.write_text(json.dumps(overlaid(HOUR, {"state": "current"}, {"state": "error"},
                                                entry=fing_manifest, extra=identified)))
    v.MANIFEST_FILE.write_text(json.dumps(aged(json.loads(v.MANIFEST_FILE.read_text()))))
    v._STATE["data"] = None
    return reactor._cmd_versions({}).split()[-1]


attempt("Reactor /versions says unknown for Fing once that manifest is stale", reactor_fing_versions, "unknown")


# Reactor /security: an unknown is said as unknown, next to any high item, and only neither is all-clear
def security_answer(manifest_age, update):
    row = {"name": "Pi-hole", "container": "pihole", "image": "pihole/pihole:latest", "image_id": "sha256:p",
           "update": update}
    v.CACHE_FILE.write_text(json.dumps({"checked_at": time.time(), "apt": {}, "containers": [row]}))
    v.MANIFEST_FILE.write_text(json.dumps({"generated_at": time.time() - manifest_age, "entries": []}))
    v.SCAN_FILE.write_text(json.dumps({"generated_at": time.time(), "grype_db_updated": True, "images": [{
        "key": "running|pihole", "name": "pihole", "ref": "pihole/pihole:latest", "role": "running",
        "image_id": "sha256:p", "fixable_critical": 0, "fixable_high": 0, "kev": 0}]}))
    v._STATE["data"] = None
    lines = reactor._cmd_security({}).splitlines()
    return ("No high-priority security updates waiting." in lines, "not an all-clear" in lines[0],
            any(line.startswith("SECURITY ") for line in lines), any(line.startswith("UNKNOWN ") for line in lines))


high_item = {"state": "update", "priority": "high", "tag": "1", "latest": "2"}
# (all-clear, says not an all-clear, lists SECURITY, lists UNKNOWN)
for label, age, update, want in (
        ("a stale manifest and nothing high", 49 * HOUR, {"state": "current"}, (False, True, False, True)),
        ("a stale manifest and a high item", 49 * HOUR, high_item, (False, False, True, True)),
        ("a fresh manifest and nothing high", HOUR, {"state": "current"}, (True, False, False, False)),
        ("a fresh manifest and a high item", HOUR, high_item, (False, False, True, False))):
    attempt("Reactor /security with %s" % label, lambda: security_answer(age, update), want)


# B-023: "Throttled now" is the live bits (0-3) only; the since-boot history bits (16-19) do not count
def core_throttled(raw):
    real = app.run
    app.run = lambda cmd, timeout=8: "throttled=%s" % raw if raw else ""
    try:
        app._VITALS_CACHE.update(at=0, data=None)
        return app.core_vitals()["throttled"]
    finally:
        app.run = real


for raw, want in (("0x0", False), ("0xe0000", False), ("0xf0000", False), ("0x1", True), ("0x2", True),
                  ("0x4", True), ("0x8", True), ("0xe0004", True), ("", None), ("zz", None)):
    attempt("core throttled for get_throttled %r" % raw, lambda: core_throttled(raw), want)

server = app.ThreadingHTTPServer(("127.0.0.1", 0), app.Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()


def call(path, body=None):
    conn = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=30)
    conn.request("POST" if body else "GET", path, body=json.dumps(body) if body else None,
                 headers={"Content-Type": "application/json"} if body else {})
    return json.loads(conn.getresponse().read())


attempt("/api/stats carries the core vitals", lambda: sorted(call("/api/stats")["vitals"]),
        ["cpu_mhz", "cpus", "throttled"])
page = (root / "bridge" / "index.html").read_text()
vital_ids = ["vit-mem", "vit-diskfree", "vit-cpu", "vit-throttled", "uptime"]
attempt("the Overview has the Gatekeeper tab's vitals rows and fills each",
        lambda: ([i for i in vital_ids if 'id="%s"' % i in page and '$("%s").textContent' % i in page],
                 "<span>Throttled now</span>" in page),
        (vital_ids, True))

# B-024: opening the Cast tab, polling it and selecting a device never open a Cast connection (which makes a
# speaker chime); the first control does
cast_connections = []
speaker = types.SimpleNamespace(uuid=uuidlib.UUID(int=1), friendly_name="Office speaker", model_name="speaker",
                                host="127.0.0.2", manufacturer="maker")


class FakeCast:
    cast_info = speaker
    status = None
    socket_client = types.SimpleNamespace(is_connected=True)
    media_controller = types.SimpleNamespace(status=None, update_status=lambda: None)

    def wait(self, timeout=None):
        pass

    def disconnect(self):
        pass

    def set_volume(self, level):
        pass


def connect(*args, **kwargs):
    cast_connections.append("connect")
    return FakeCast()


app.pychromecast = types.SimpleNamespace(
    get_chromecast_from_host=connect, get_chromecasts=lambda: ([connect()], object()),
    discovery=types.SimpleNamespace(discover_chromecasts=lambda: ([speaker], object()),
                                    stop_discovery=lambda browser: None))
app.CAST_AVAILABLE = True
app.CAST_STATE.update(devices=[], devices_updated=0, selected=None, status=None)
app._CAST_CONN.update(cc=None, uuid=None, last_used=0)


def open_cast_tab():
    devices = call("/api/cast/devices")["devices"]
    call("/api/cast/status")
    call("/api/cast", {"action": "select", "uuid": str(speaker.uuid)})
    status = call("/api/cast/status")
    return ([d["name"] for d in devices], cast_connections, status.get("connected"), status.get("status"))


attempt("opening the Cast tab and selecting a device connect to nothing", open_cast_tab,
        (["Office speaker"], [], False, None))


def first_control():
    cast_connections.clear()
    ok = call("/api/cast", {"action": "volume", "level": 30})["ok"]
    return ok, call("/api/cast/status").get("connected"), cast_connections


attempt("the first control connects once and the status then reads it", first_control,
        (True, True, ["connect"]))
server.shutdown()


# Speedtest runs hourly and Prometheus drops an instant series 5 minutes after its last sample, so the
# Overview reads the last value in a window
def speedtest_after(age):
    scraped = round(time.time() - age)

    def prometheus(expr):
        if "speedtest_" not in expr:
            return []
        window = re.match(r"last_over_time\(.*\[(\d+)h", expr)
        if age > (int(window.group(1)) * HOUR if window else 300):
            return []
        value = scraped if "timestamp(" in expr else 936.5
        return [{"metric": {}, "value": [time.time(), str(value)]}]

    app.prom_query = prometheus
    app.firing_alerts = app.docker_status = app.tailnet = app.fing_agent_status = lambda: []
    app.fing_devices = lambda: {}
    app.refresh()
    data = app.CACHE["data"]
    return (data.get("dl_bps"), data.get("ul_bps"), data.get("ping_ms"),
            data.get("speedtest_at") == scraped)


attempt("speedtest values and their run time stay between the hourly runs",
        lambda: speedtest_after(50 * 60), (936.5, 936.5, 936.5, True))
attempt("a speedtest value older than the window is not shown", lambda: speedtest_after(3 * HOUR),
        (None, None, None, False))

# The page: ten tabs that fit their counts, the footer's HTTPS address and the Cast placeholder
TABS = ["overview", "command", "fing", "cast", "traffic", "security", "versions", "gatekeeper", "reactor", "eye"]
attempt("ten tabs, Command second, each with its panel, an icon and a label of its own",
        lambda: [tab for tab, inner in re.findall(r'<button class="tab-btn[^>]*data-tab="(\w+)".*?>(.*?)</button>', page)
                 if 'id="tab-%s"' % tab in page and inner.startswith("<svg") and '<span class="tab-label">' in inner],
        TABS)
attempt("no tab count replaces the button's text, which would erase its icon",
        lambda: [name for name in re.findall(r"\n(?:async )?function (\w+)", page)
                 for body in [page.split("function %s" % name, 1)[1].split("\n}", 1)[0]]
                 if re.search(r'\$\("[\w-]+-tab-btn"\)\.textContent\s*=', body)
                 or ('-tab-btn")' in body and re.search(r"\bbtn\.textContent\s*=", body))], [])
attempt("the footer names the HTTPS address",
        lambda: [port in re.search(r'<span class="note">.*?</span>', page).group() for port in (":8443", ":8080")],
        [True, False])
attempt("the empty Cast artwork is a music note screen readers skip",
        lambda: [(("aria-hidden=\"true\"" in a), html.unescape(t))
                 for a, t in re.findall(r'<div class="np-art-missing"([^>]*)>([^<]*)</div>', page)],
        [(True, "\u266a")])

# B-026: a registry check that fails or cannot be made is unknown priority, on every surface


def registry_fails(error):
    def fail(*args, **kwargs):
        raise error
    v._hub_tags = fail
    return real_check_image("pihole/pihole:latest", "sha256:1", True)


def unknown_priority(verdict):
    return verdict["state"], verdict.get("priority"), "not all-clear" in (verdict.get("priority_detail") or "")


attempt("a registry the checker cannot ask, and a failed check, are unknown priority",
        lambda: [unknown_priority(x) for x in (
            real_check_image("registry.example.net/x:1", "sha256:1", True),
            registry_fails(urllib.error.HTTPError("u", 500, "failed", {}, None)),
            registry_fails(urllib.error.URLError("unreachable")))],
        [("unknown", "unknown", True), ("error", "unknown", True), ("error", "unknown", True)])


def backfilled():
    def run(cmd, timeout=20):
        if cmd[1] == "ps":
            return "p"
        if cmd[1] == "inspect":
            return json.dumps([{"Name": "/pihole", "Image": "sha256:p", "State": {"Status": "running"},
                                "Config": {"Image": "pihole/pihole:latest"}}])
        return "[]" if cmd[1:3] == ["image", "inspect"] else ""
    real = v._run, v._check_image
    v._run = run
    v._check_image = lambda ref, digest, has, created=None, **kw: {"state": "error", "detail": "check failed"}
    try:
        row = v._containers()[0][0]
    finally:
        v._run, v._check_image = real
    return row["update"].get("priority"), row.get("image_id")


attempt("a container verdict without a priority is made unknown, and the row carries its image_id",
        backfilled, ("unknown", "sha256:p"))


def error_rows():
    rows = [{"name": n, "image": n + ":1", "update": u} for n, u in
            (("new", {"state": "error", "priority": "unknown"}), ("old-cache", {"state": "error"}))]
    return [i["name"] for i in v._security_items(rows, {}, monitoring()) if i["kind"] == "upstream-unknown"]


attempt("an error row reaches the Security tab, from a cache without a priority too", error_rows,
        ["new", "old-cache"])
v.SCAN_FILE.write_text(json.dumps({"generated_at": time.time(), "grype_db_updated": True, "images": [SCANNED]}))
attempt("Reactor /security names an old cache's error row, never all-clear",
        lambda: security_answer(HOUR, {"state": "error"}), (False, True, False, True))


def reactor_error_versions():
    v.CACHE_FILE.write_text(json.dumps({"checked_at": time.time(), "apt": {}, "containers": [
        {"name": "Pi-hole", "container": "pihole", "image": "pihole/pihole:latest", "update": {"state": "error"}}]}))
    v._STATE["data"] = None
    return "unknown (registry error)" in reactor._cmd_versions({})


attempt("Reactor /versions says an error row is unknown", reactor_error_versions, True)


# B-026: a fresh manifest with no running entry cannot keep the "current" it supposedly proved
def without_entry(name, container, image, update, extra=None):
    v.MANIFEST_FILE.write_text(json.dumps({"generated_at": time.time() - HOUR, "entries": []}))
    row = dict({"name": name, "container": container, "image": image, "update": update}, **(extra or {}))
    data = v._overlay_monitoring({"checked_at": time.time() - HOUR, "apt": {}, "containers": [row]})
    got = data["containers"][0]["update"]
    return (got["state"], "no running entry" in (got.get("detail") or ""),
            any(i["kind"] == "upstream-unknown" and i["name"] == name for i in data["security_updates"]))


attempt("a fresh manifest with no running entry leaves a manifest-derived current of ntopng and Fing unknown",
        lambda: [without_entry("ntopng", "ntopng", "ntopng-arm64:latest",
                               {"state": "current", "source": "manifest", "repo": "ntopng-arm64"}),
                 without_entry("Fing", "FingAgent", "fing/fing-agent:latest",
                               {"state": "current", "source": "manifest", "repo": "fing/fing-agent"},
                               {"identity": "layers match"})],
        [("unknown", True, True)] * 2)
attempt("Fing's identity proof from a fresh Versions check still stands without an entry",
        lambda: without_entry("Fing", "FingAgent", "fing/fing-agent:latest",
                              {"state": "current", "repo": "fing/fing-agent"}, {"identity": "layers match"}),
        ("current", False, False))

# B-026: a CVE scan is only about the image_id it scanned
TOTALS = {"fixable_critical": 19, "fixable_high": 348, "kev": 1}


def scan_image(name, image_id, critical=19, role="running"):
    return {"key": "%s|%s" % (role, name), "name": name, "ref": name + ":1", "role": role, "image_id": image_id,
            "fixable_critical": critical, "fixable_high": 0, "kev": 0}


def entry_of(name, image_id, role="running"):
    return {"key": "%s|%s" % (role, name), "name": name, "container": name if role == "running" else None,
            "ref": name + ":1", "role": role, "image_id": image_id, "upstream": {"state": "current"}}


def container_of(name, image_id):
    return {"name": name, "container": name, "image": name + ":1", "image_id": image_id, "status": "running",
            "update": {"state": "current"}}


def versions_page(rows, entries, images, totals=TOTALS):
    now = time.time()
    v.MANIFEST_FILE.write_text(json.dumps({"generated_at": now, "entries": entries}))
    report = {"generated_at": now, "grype_db_updated": True, "images": images}
    if totals is not None:
        report["totals_running_cron"] = totals
    v.SCAN_FILE.write_text(json.dumps(report))
    return v._overlay_monitoring({"checked_at": now, "apt": {}, "containers": rows, "host": [], "packages": []})


def guarded(data):
    def counts(item):
        scan = item.get("scan") or {}
        return "unknown" if scan.get("unknown") else scan.get("fixable_critical")
    items = data["security_updates"]
    header = data["image_scan"]
    return ([counts(c) for c in data["containers"]], [counts(e) for e in data["local_images"]],
            sorted("%s:%s" % (i["kind"], i["priority"]) for i in items if i["kind"] in ("cve", "scan-mismatch")),
            header["totals_running_cron"], header.get("totals_unknown"), header.get("totals_mismatch"),
            [i["name"] for i in items if i["kind"] == "scan-mismatch"] == header.get("totals_mismatch"))


def scanned_case(row_id, entry_id, scan_id, critical=19):
    return versions_page([container_of("pihole", row_id)], [entry_of("pihole", entry_id)],
                         [scan_image("pihole", scan_id, critical)])


unscanned = (["unknown"], ["unknown"], ["scan-mismatch:unknown"], None, True, ["pihole"], True)
attempt("the scanned image keeps its counts and the totals",
        lambda: guarded(scanned_case("sha256:a", "sha256:a", "sha256:a")),
        ([19], [19], ["cve:high"], TOTALS, False, [], True))
attempt("a rebuilt image is not scanned: no old CVE high, unknown in rows, table, Security and header",
        lambda: guarded(scanned_case("sha256:b", "sha256:b", "sha256:a")), unscanned)
attempt("a clean scan of the image before is no all-clear",
        lambda: guarded(scanned_case("sha256:b", "sha256:b", "sha256:a", critical=0)), unscanned)
attempt("a scan without an image_id proves nothing",
        lambda: guarded(scanned_case("sha256:a", "sha256:a", None)), unscanned)
attempt("a row without an image_id is unknown, and so are the totals",
        lambda: guarded(scanned_case(None, "sha256:a", "sha256:a")),
        (["unknown"], [19], ["scan-mismatch:unknown"], None, True, ["pihole"], True))
attempt("a manifest entry without an image_id is unknown, and so are the totals",
        lambda: guarded(scanned_case("sha256:a", None, "sha256:a")),
        ([19], ["unknown"], ["scan-mismatch:unknown"], None, True, ["pihole"], True))
attempt("a cron image is judged by the manifest",
        lambda: guarded(versions_page([], [entry_of("nmap", "sha256:b", "cron")],
                                      [scan_image("nmap", "sha256:a", 3, "cron")])),
        ([], ["unknown"], ["scan-mismatch:unknown"], None, True, ["nmap"], True))
attempt("a rebuilt rollback image does not touch the totals",
        lambda: guarded(versions_page(
            [container_of("pihole", "sha256:a")],
            [entry_of("pihole", "sha256:a"), entry_of("old", "sha256:b", "rollback")],
            [scan_image("pihole", "sha256:a"), scan_image("old", "sha256:c", 5, "rollback")])),
        ([19], [19, "unknown"], ["cve:high"], TOTALS, False, [], True))
for label, totals in (("empty", {}), ("missing", None)):
    attempt("totals %s over scanned images are unknown, not zero" % label,
            lambda: guarded(versions_page([container_of("pihole", "sha256:a")], [entry_of("pihole", "sha256:a")],
                                          [scan_image("pihole", "sha256:a")], totals)),
            ([19], [19], ["cve:high"], None, True, [], True))


# B-028: the totals and Security cover exactly the running and cron images of the last scan
def page_at(rows, entries, images, checked_ago=0, manifest_ago=60, scan_ago=60, totals=TOTALS, failed=None):
    now = time.time()
    manifest = {"generated_at": now - manifest_ago, "entries": entries}
    if failed:
        manifest["inventory_error"] = {"at": now, "detail": failed}
    v.MANIFEST_FILE.write_text(json.dumps(manifest))
    v.SCAN_FILE.write_text(json.dumps({"generated_at": now - scan_ago, "grype_db_updated": True,
                                       "images": images, "totals_running_cron": totals}))
    return v._overlay_monitoring({"checked_at": now - checked_ago, "apt": {},
                                  "containers": json.loads(json.dumps(rows)), "host": [], "packages": []})


def coverage(data):
    def counts(row):
        scan = row.get("scan") or {}
        return "unknown" if scan.get("unknown") else scan.get("fixable_critical")
    header = data["image_scan"]
    return ({c["container"]: counts(c) for c in data["containers"]},
            sorted("%s:%s:%s" % (i["kind"], i["priority"], i["name"]) for i in data["security_updates"]
                   if i["kind"] in ("cve", "scan-unscanned", "scan-orphan", "scan-mismatch")),
            header["totals_running_cron"] is None, header.get("totals_unknown"))


def case(rows, entries, images, **kw):
    return coverage(page_at(rows, entries, images, **kw))


pihole = ([container_of("pihole", "sha256:a")], [entry_of("pihole", "sha256:a")], [scan_image("pihole", "sha256:a")])


def plus(rows=(), entries=(), images=()):
    return (pihole[0] + list(rows), pihole[1] + list(entries), pihole[2] + list(images))


kept = ({"pihole": 19}, ["cve:high:pihole"], False, False)
attempt("B-028: a container added since the scan is unknown in Security, its row and the totals",
        lambda: case(*plus(rows=[container_of("grafana", "sha256:g")])),
        ({"pihole": 19, "grafana": "unknown"}, ["cve:high:pihole", "scan-unscanned:unknown:grafana"], True, True))
attempt("B-028: the header names what was not scanned",
        lambda: "not scanned yet (grafana)" in (page_at(*plus(rows=[container_of("grafana", "sha256:g")]))
                                                ["image_scan"].get("totals_unknown_reason") or ""), True)


def shared_image():
    second = dict(container_of("pihole", "sha256:a"), name="pihole-2", container="pihole-2")
    return case(*plus(rows=[second]))


attempt("B-028: a second container of a scanned image is not covered by the first one's row", shared_image,
        ({"pihole": 19, "pihole-2": "unknown"}, ["cve:high:pihole", "scan-unscanned:unknown:pihole-2"],
         True, True))
renamed = dict(container_of("pihole", "sha256:a"), name="pihole-new", container="pihole-new")
attempt("B-028: a renamed container of the identical scanned image stays covered",
        lambda: case([renamed], pihole[1], pihole[2], manifest_ago=120),
        ({"pihole-new": 19}, ["cve:high:pihole"], False, False))
attempt("B-028: a cron image with no scan row is unknown",
        lambda: case(*plus(entries=[entry_of("nmap", "sha256:n", "cron")]), manifest_ago=0),
        ({"pihole": 19}, ["cve:high:pihole", "scan-unscanned:unknown:nmap"], True, True))
attempt("B-028: a container list and manifest older than the scan do not flag a removed ghost",
        lambda: case(*plus(rows=[container_of("ghost", "sha256:0")], entries=[entry_of("ghost", "sha256:0")]),
                     checked_ago=3600, manifest_ago=3600),
        ({"pihole": 19, "ghost": None}, ["cve:high:pihole"], False, False))

with_old = plus(images=[scan_image("old", "sha256:o", 5)])
attempt("B-028: a scan row the fresher manifest no longer lists is unknown, not a current high",
        lambda: case(*with_old, manifest_ago=0),
        ({"pihole": 19}, ["cve:high:pihole", "scan-orphan:unknown:old"], True, True))
attempt("B-028: a fresher Versions list still showing that container overrides the manifest",
        lambda: case(pihole[0] + [container_of("old", "sha256:o")], pihole[1], with_old[2], manifest_ago=30),
        ({"pihole": 19, "old": 5}, ["cve:high:old", "cve:high:pihole"], False, False))


def not_orphaned(**kw):
    items = case(*with_old, **kw)[1]
    return [i for i in items if i.startswith(("scan-orphan", "cve:high:old"))]


attempt("B-028: a stale, error-marked or older manifest proves no orphan",
        lambda: [not_orphaned(manifest_ago=49 * HOUR, scan_ago=50 * HOUR),
                 not_orphaned(manifest_ago=0, failed="docker down"), not_orphaned(manifest_ago=120)],
        [["cve:high:old"]] * 3)


def partial_totals(totals):
    header = page_at(*pihole, totals=totals)["image_scan"]
    return header["totals_running_cron"], header.get("totals_unknown")


attempt("B-028: partial or non-numeric totals are unknown, never read as zero",
        lambda: [partial_totals(t) for t in ({"fixable_critical": 1}, dict(TOTALS, kev="0"),
                                             dict(TOTALS, fixable_high=None))],
        [(None, True)] * 3)


def never_scanned():
    v.SCAN_FILE.unlink()
    v.MANIFEST_FILE.write_text(json.dumps({"generated_at": time.time(), "entries": pihole[1]}))
    header = v._overlay_monitoring({"checked_at": time.time(), "apt": {}, "containers": pihole[0],
                                    "host": [], "packages": []})["image_scan"]
    return header.get("totals_unknown"), header.get("totals_unknown_reason")


attempt("B-028: with no scan on record the reason says so, and nothing about lost totals", never_scanned,
        (True, "no image scan on record"))
attempt("B-028: matching, fully scanned images keep their totals",
        lambda: case(*pihole), kept)

# B-029: a cached Versions row against a fresher trusted manifest
def cached_row(manifest_ago=0, checked_ago=HOUR, entries=None, failed=None):
    entries = [entry_of("pihole", "sha256:a")] if entries is None else entries
    data = page_at(pihole[0], entries, pihole[2], checked_ago=checked_ago, manifest_ago=manifest_ago,
                   scan_ago=checked_ago + 60, failed=failed)
    scan = data["containers"][0].get("scan") or {}
    return ("unknown" if scan.get("unknown") else scan.get("fixable_critical"),
            "fresher local-image manifest" in (scan.get("error") or ""))


attempt("B-029: a fresher manifest with another image for the row hides the old counts",
        lambda: cached_row(entries=[entry_of("pihole", "sha256:b")]), ("unknown", True))
attempt("B-029: so does one that no longer lists the container",
        lambda: cached_row(entries=[entry_of("grafana", "sha256:g")]), ("unknown", True))
attempt("B-029: an older, stale, error-marked or empty manifest leaves the row alone",
        lambda: [cached_row(manifest_ago=2 * HOUR, entries=[entry_of("grafana", "sha256:g")]),
                 cached_row(manifest_ago=49 * HOUR, checked_ago=50 * HOUR,
                            entries=[entry_of("grafana", "sha256:g")]),
                 cached_row(entries=[entry_of("grafana", "sha256:g")], failed="docker down"),
                 cached_row(entries=[])],
        [(19, False)] * 4)

# B-029: a failed apt check is unknown everywhere, never "0 waiting"
apt_answers = [(100, "", "E: Could not get lock"), (None, "", "FileNotFoundError: apt"), (0, "Listing...", "")]
apt_broken = {"pending": [], "count": None, "security_count": None, "unknown": True,
              "error": "apt list --upgradable failed (exit 100)"}


def apt_check(answer):
    a = with_apt(*answer, fn=real_apt_pending)
    return a["count"], a["security_count"], a.get("unknown"), bool(a.get("error"))


attempt("B-029: a failed or unrunnable apt check is unknown, a listed nothing is 0",
        lambda: [apt_check(a) for a in apt_answers],
        [(None, None, True, True), (None, None, True, True), (0, 0, False, False)])
attempt("B-029: Security names a failed apt check",
        lambda: kinds(v._security_items([], apt_broken, monitoring())), ["apt-unknown:unknown"])
attempt("B-029: Security reads an old cache with no apt count as unknown",
        lambda: kinds(v._security_items([], {"pending": [], "count": None}, monitoring())),
        ["apt-unknown:unknown"])


def collected(apt):
    saved = v._apt_pending, v._host_rows, v._containers, v._run
    v._apt_pending = lambda: apt
    v._host_rows = real_host_rows
    v._containers = lambda: ([], [])
    v._dpkg_packages = lambda: {}
    v._run = lambda cmd, timeout=20: ""
    pkgs = [{"name": "tailscale", "version": "1.90.1"}]
    try:
        data = v._collect()
        rows = real_host_rows(pkgs, apt["pending"], apt.get("error"))
    finally:
        v._apt_pending, v._host_rows, v._containers, v._run = saved
    return (data["docker"]["pending"], data["docker"].get("pending_unknown"),
            [(r["update"]["state"], r["update"].get("priority")) for r in rows])


attempt("B-029: Docker pending and host rows are unknown when apt failed, current when it listed nothing",
        lambda: [collected(apt_broken), collected({"pending": [], "count": 0, "security_count": 0})],
        [(None, True, [("unknown", "unknown")]), ([], False, [("current", None)])])

# B-029: Reactor cannot all-clear on the cache a failed refresh keeps serving
def reactor_after_failed_refresh():
    v.CACHE_FILE.write_text(json.dumps({"checked_at": time.time(), "apt": {}, "containers": [
        {"name": "Pi-hole", "container": "pihole", "image": "pihole:1", "image_id": "sha256:a",
         "update": {"state": "current"}}]}))
    v.MANIFEST_FILE.write_text(json.dumps({"generated_at": time.time(), "entries": [entry_of("pihole",
                                                                                           "sha256:a")]}))
    v.SCAN_FILE.write_text(json.dumps({"generated_at": time.time(), "grype_db_updated": True,
                                       "images": [scan_image("pihole", "sha256:a", 0)],
                                       "totals_running_cron": TOTALS}))
    v._STATE.update(data=None, error=None)
    clean = reactor._cmd_security({}).splitlines()[0]
    v._STATE.update(data=None, error="OSError: docker is gone")
    try:
        security, versions = reactor._cmd_security({}), reactor._cmd_versions({})
    finally:
        v._STATE["error"] = None
    return (clean.startswith("No high-priority"), "No high-priority" in security,
            "UNKNOWN   Versions refresh" in security, "Pi-hole" in versions, "previous results" in versions)


attempt("B-029: a failed Versions refresh is unknown in Reactor, next to the last rows",
        reactor_after_failed_refresh, (True, False, True, True, True))

# B-029: a 404 for an image that was pulled is unknown; only a missing or foreign RepoDigest is local
takes_repo = "digest_repo" in inspect.signature(real_check_image).parameters


def not_found(stage):
    def fail(*args, **kwargs):
        raise urllib.error.HTTPError("u", 404, "Not Found", {}, None)
    if stage == "tag":
        v._hub_tags = lambda repo: []
        v._hub_digest = fail
    else:
        v._hub_tags = v._hub_digest = fail


def verdict_404(ref, digest_repo, stage="repository", has=True):
    saved = v._hub_tags, v._hub_digest
    not_found(stage)
    try:
        out = real_check_image(ref, "sha256:1", has, **({"digest_repo": digest_repo} if takes_repo else {}))
    finally:
        v._hub_tags, v._hub_digest = saved
    detail = out.get("detail") or ""
    said = "repository" if "no repository" in detail else "tag" if "is gone" in detail else None
    return out["state"], out.get("priority"), said


attempt("B-029: no RepoDigest, or one of another repository, is a local build",
        lambda: [verdict_404("mine:1", None, has=False)[0], verdict_404("mine:1", "nginx")[0]],
        ["local", "local"])
attempt("B-029: a pulled image whose repository or tag now 404s is unknown, never local",
        lambda: [verdict_404("pihole/pihole:latest", "pihole/pihole"),
                 verdict_404("pihole/pihole:latest", "pihole/pihole", "tag")],
        [("unknown", "unknown", "repository"), ("unknown", "unknown", "tag")])
attempt("B-029: docker.io and library spellings name the same repository",
        lambda: [verdict_404(ref, digest)[0] for ref, digest in (
            ("nginx:1", "docker.io/library/nginx"), ("docker.io/library/nginx:1", "nginx"),
            ("library/nginx:1", "index.docker.io/library/nginx"))],
        ["unknown"] * 3)


def ghcr_404(stage):
    def http_json(url, timeout=10, headers=None):
        if "/token" in url:
            return {"token": "t"}, {}
        if stage == "repository":
            raise urllib.error.HTTPError(url, 404, "Not Found", {}, None)
        return {"tags": ["1"]}, {}

    def head(req, timeout=None):
        raise urllib.error.HTTPError(req.full_url, 404, "Not Found", {}, None)
    saved = v._http_json, v.urllib.request.urlopen
    v._http_json, v.urllib.request.urlopen = http_json, head
    try:
        out = real_check_image("ghcr.io/owner/app:1", "sha256:1", True,
                               **({"digest_repo": "ghcr.io/owner/app"} if takes_repo else {}))
    finally:
        v._http_json, v.urllib.request.urlopen = saved
    return out["state"], "no repository" in out["detail"], "is gone" in out["detail"]


attempt("B-029: ghcr.io tells a gone repository from a gone tag",
        lambda: [ghcr_404("repository"), ghcr_404("tag")], [("unknown", True, False), ("unknown", False, True)])


def pulled_row():
    def run(cmd, timeout=20):
        if cmd[1] == "ps":
            return "p"
        if cmd[1] == "inspect":
            return json.dumps([{"Name": "/pihole", "Image": "sha256:p", "State": {"Status": "running"},
                                "Config": {"Image": "pihole/pihole:latest"}}])
        if cmd[1:3] == ["image", "inspect"]:
            return json.dumps([{"Id": "sha256:p", "RepoDigests": ["pihole/pihole@sha256:" + "a" * 64]}])
        return ""
    saved = v._run, v._check_image, v._hub_tags, v._hub_digest
    v._run, v._check_image = run, real_check_image
    not_found("repository")
    try:
        return v._containers()[0][0]["update"]["state"]
    finally:
        v._run, v._check_image, v._hub_tags, v._hub_digest = saved


attempt("B-029: the Versions row of a pulled image whose repository is gone is unknown", pulled_row, "unknown")


# B-029: the throttle bits include the soft temperature limit (3 now, 19 since boot)
def eye_throttle(raw):
    import eye
    saved = eye.subprocess.run, eye.urllib.request.urlopen
    eye.subprocess.run = lambda cmd, **kw: subprocess.CompletedProcess(cmd, 0, "throttled=%s\n" % raw, "")

    def no_ollama(*args, **kwargs):
        raise OSError("no ollama")
    eye.urllib.request.urlopen = no_ollama
    try:
        out = eye.vitals()
    finally:
        eye.subprocess.run, eye.urllib.request.urlopen = saved
    return out["throttling_now"], out["throttled_since_boot"]


attempt("B-029: the Eye counts soft-temperature bits 3 and 19, and no other bit",
        lambda: [eye_throttle(r) for r in ("0x0", "0x8", "0x80000", "0x1", "0x40000", "0xf0", "0xf00")],
        [(False, False), (True, False), (False, True), (True, False), (False, True), (False, False),
         (False, False)])


# B-030: the Bridge's Gatekeeper routes are behind the same passkey gate as every other one
def gatekeeper_routes():
    calls = []
    saved = getattr(app.gatekeeper_tab, "action", None), getattr(app.gatekeeper_tab, "cleanup_inventory", None)
    app.gatekeeper_tab.action = lambda name, category=None, dry_run=False: (
        calls.append((name, category, dry_run)) or {"ok": True})
    app.gatekeeper_tab.cleanup_inventory = lambda: calls.append("inventory") or {"ok": True}
    session = app._auth_session
    app._auth_session = lambda cookie: {"user": "u"} if cookie == "bridge_session=good" else None

    class Lan(app.Handler):
        def _is_localhost(self):
            return False

        def _lan_http_blocked(self):
            return False

    lan = app.ThreadingHTTPServer(("127.0.0.1", 0), Lan)
    threading.Thread(target=lan.serve_forever, daemon=True).start()

    def send(method, path, cookie=None, body=None):
        conn = http.client.HTTPConnection("127.0.0.1", lan.server_address[1], timeout=30)
        headers = {"Cookie": cookie} if cookie else {}
        conn.request(method, path, body=body, headers=headers)
        response = conn.getresponse()
        return response.status, json.loads(response.read() or b"null")

    action = json.dumps({"action": "clean", "category": "tmp", "dry_run": True})
    try:
        refused = [send("POST", "/api/gatekeeper/action", body=action)[0],
                   send("GET", "/api/gatekeeper/cleanup")[0],
                   send("POST", "/api/gatekeeper/action", "bridge_session=bad", action)[0], list(calls)]
        good = [send("POST", "/api/gatekeeper/action", "bridge_session=good", action),
                send("GET", "/api/gatekeeper/cleanup", "bridge_session=good"),
                (send("POST", "/api/gatekeeper/action", "bridge_session=good", "[1]")[1] or {}).get("error")]
    finally:
        lan.shutdown()
        lan.server_close()
        app._auth_session = session
        app.gatekeeper_tab.action, app.gatekeeper_tab.cleanup_inventory = saved
    return refused, good, calls


attempt("B-030: the Gatekeeper routes need a passkey session, and only a well-formed action is passed on",
        gatekeeper_routes,
        ([401, 401, 401, []], [(200, {"ok": True}), (200, {"ok": True}), "bad request"],
         [("clean", "tmp", True), "inventory"]))

# The same payloads for the page itself, rendered below
def stub_page(totals):
    v.MANIFEST_FILE.write_text(json.dumps({"generated_at": time.time(), "entries": [],
                                           "inventory_error": {"at": time.time(), "detail": "docker down"}}))
    v.SCAN_FILE.write_text(json.dumps({"generated_at": time.time(), "images": [], "totals_running_cron": totals,
                                       "inventory_error": {"at": time.time(), "detail": "docker down"}}))
    return v._overlay_monitoring({"checked_at": time.time(), "apt": {}, "containers": [], "host": [],
                                  "packages": []})


failed_apt = page_at(pihole[0], pihole[1], [scan_image("pihole", "sha256:a", 0)])
failed_apt.update(security_updates=v._security_items([], apt_broken, monitoring()), apt=dict(apt_broken),
                  docker={"pending": None, "pending_unknown": True})
(here.parent / "page.json").write_text(json.dumps({
    "match": scanned_case("sha256:a", "sha256:a", "sha256:a"),
    "rebuilt": scanned_case("sha256:b", "sha256:b", "sha256:a"),
    "no_totals": versions_page([container_of("pihole", "sha256:a")], [entry_of("pihole", "sha256:a")],
                               [scan_image("pihole", "sha256:a")], None),
    "stub": stub_page({}), "partial": page_at(*pihole, totals={"fixable_critical": 1}),
    "unscanned": page_at(*plus(rows=[container_of("grafana", "sha256:g")])), "apt_failed": failed_apt}))
print("done", "yes", "yes", sep="\t")
PY
t_eq "the Python checks ran to the end" "$?" 0

while IFS=$'\t' read -r name got want; do
    t_eq "${name}" "${got}" "${want}"
done <"${T_TMP}/results"

#===============================================================================
t_section "the Versions page, run from bridge/index.html"
#===============================================================================
if ! command -v node >/dev/null 2>&1; then
    t_skip "the Versions header, the rows' CVE scan and the update badge" "node is missing"
else
    timeout 60 node - "${T_ROOT}" "${T_TMP}/page.json" >"${T_TMP}/page" <<'JS'
const fs = require("fs");
const [root, file] = process.argv.slice(-2);
const { load, check } = require(root + "/tests/lib/page.js");
const data = JSON.parse(fs.readFileSync(file, "utf8"));
const ui = load(root + "/bridge/index.html",
    ["esc", "escAttr", "kvRow", "agoStr", "dayStr", "verBadge", "scanCell", "renderVersions"],
    `const els = {}, $ = id => els[id] || (els[id] = {textContent: "", innerHTML: ""}), fmt = String;
     const setTabLabel = () => {}, renderSecurityUpdates = () => {}, renderLocalImages = () => {},
           renderVersionPackages = () => {};`);
const header = name => {
    ui.renderVersions({data: data[name]});
    return ui.els["versions-head"].innerHTML.match(/<span>Image CVE scan<\/span><b>(.*?)<\/b>/)[1];
};
(async () => {
    await check("the header shows the totals of the scanned images",
        () => [header("match").includes("fixable critical 19, high 348, KEV 1"), /UNKNOWN/.test(header("match"))],
        [true, false]);
    await check("a rebuilt image: totals UNKNOWN with its name, the old counts gone from the header",
        () => {
            const text = header("rebuilt");
            return [text.includes("totals UNKNOWN"), text.includes("(pihole)"), /fixable critical|348/.test(text)];
        }, [true, true, false]);
    await check("missing totals: UNKNOWN, never zeroes",
        () => [header("no_totals").includes("totals UNKNOWN"), /fixable critical/.test(header("no_totals"))],
        [true, false]);
    await check("the rebuilt image's row reads UNKNOWN - NOT SCANNED, not the old counts",
        () => {
            header("rebuilt");
            const rows = ui.els["versions-containers"].innerHTML;
            return [rows.includes("UNKNOWN \u2014 NOT SCANNED"), rows.includes("critical 19")];
        }, [true, false]);
    for (const state of ["repushed", "update"])
        await check("a " + state + " of unknown priority renders, without a ReferenceError",
            () => {
                const badge = ui.verBadge({state, priority: "unknown", priority_detail: "inspect it"});
                return [badge.includes("ver-detail"), badge.includes("priority unknown (inspect it)")];
            }, [true, true]);
    await check("B-028: a failed first run's empty totals read UNKNOWN, never zero CVEs",
        () => [header("stub").includes("totals UNKNOWN"), /critical 0|KEV 0/.test(header("stub"))], [true, false]);
    await check("B-028: partial totals read UNKNOWN with no counts to show",
        () => {
            const text = header("partial");
            return [text.includes("totals UNKNOWN"), text.includes("no counts to show"), /high 0/.test(text)];
        }, [true, true, false]);
    await check("B-028: changed or unscanned images say the old counts are not shown, and name them",
        () => ["rebuilt", "unscanned"].map(name => header(name).includes("old counts not shown")),
        [true, true]);
    await check("B-028: the unscanned container is named in the header",
        () => header("unscanned").includes("not scanned yet (grafana)"), true);
    await check("B-029: a failed apt check reads UNKNOWN in the summary, header, apt card and Docker",
        () => {
            header("apt_failed");
            const text = id => (ui.els[id] || {}).innerHTML || (ui.els[id] || {}).textContent || "";
            return [ui.els["versions-summary"].textContent.includes("UNKNOWN"),
                    /OS packages waiting<\/span><b>unknown/.test(text("versions-head")),
                    ui.els["versions-apt-count"].textContent,
                    /Apt updates waiting<\/span><b>unknown/.test(text("versions-docker")),
                    Object.keys(ui.els).some(id => text(id).includes("nothing waiting in the current apt lists"))];
        }, [true, true, "UNKNOWN", true, false]);

    // B-029: the Overview's alerts box, driven through tick()
    const page = fs.readFileSync(root + "/bridge/index.html", "utf8");
    const overview = load(root + "/bridge/index.html", ["esc", "tick"],
        `const make = () => ({textContent: "", innerHTML: "", hidden: true, style: {},
                              classList: {add: () => {}, remove: () => {}}, insertAdjacentHTML: () => {}});
         const els = {}, $ = id => els[id] || (els[id] = make());
         let reply, lastUpdated = null, fails = 0, lastData = null;
         const fetch = async () => { if (reply instanceof Error) throw reply;
                                     return {ok: true, json: async () => reply}; };
         els.answer = value => { reply = value; };
         const fmt = String, fmt1 = String, pct = () => null, uptimeStr = String, gkBytes = String,
               dateStr = String, bars = () => {}, barFoot = () => {}, renderDnsHealth = () => {},
               renderQtypes = () => {}, renderFing = () => {}, refreshDetailRows = () => {},
               applyDetailView = () => {}, detail = {}, SERVICE_NAMES = {};`);
    const alerts = async replies => {
        for (const value of replies) {
            overview.els.answer(value);
            await overview.tick();
        }
        const text = overview.els.alerts.innerHTML;
        return [text.includes("UNKNOWN"), text.includes("ALL CLEAR")];
    };
    const quiet = {data: {ok: true, alerts: [], services: [], probes: []}};
    await check("B-029: the alerts box starts UNKNOWN, not ALL CLEAR",
        () => {
            const box = page.match(/<div id="alerts">(.*)<\/div>/)[1];
            return [box.includes("UNKNOWN"), box.includes("ALL CLEAR")];
        }, [true, false]);
    await check("B-029: before the first refresh and on a Prometheus error the alerts are UNKNOWN",
        async () => [await alerts([{data: null}]),
                     await alerts([{error: "URLError", data: {ok: false}}]),
                     await alerts([{data: {ok: false}}])],
        [[true, false], [true, false], [true, false]]);
    await check("B-029: a proven empty refresh is ALL CLEAR", () => alerts([quiet]), [false, true]);
    await check("B-029: repeated failed stats requests replace the last alerts with UNKNOWN",
        () => alerts([quiet, new Error("down"), new Error("down")]), [true, false]);
    console.log("done\tyes\tyes");
})();
JS
    t_eq "the page checks ran to the end" "$?" 0
    while IFS=$'\t' read -r name got want; do
        t_eq "${name}" "${got}" "${want}"
    done <"${T_TMP}/page"
fi

# The Bridge started as it starts on the Pi (own ports on localhost, a throwaway certificate, no
# refresh): one client that stalls in the TLS handshake must not stop HTTPS for everyone else
if command -v openssl >/dev/null 2>&1; then
    HOME="${T_TMP}/home" PYTHONDONTWRITEBYTECODE=1 timeout 120 python3 - "${T_TMP}/bridge" >"${T_TMP}/tls" <<'PY'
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


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


http_port, https_port = free_port(), free_port()
source = (here / "app.py").read_text()
main = '\nif __name__ == "__main__":\n'
for old, new in (("\nPORT = 8080\n", "\nPORT = %d\n" % http_port),
                 ("\nHTTPS_PORT = 8443\n", "\nHTTPS_PORT = %d\n" % https_port),
                 ('"0.0.0.0"', '"127.0.0.1"'),
                 (main, "\nrefresh = refresher = lambda: None\nCAST_AVAILABLE = False" + main)):
    assert old in source, old
    source = source.replace(old, new)
(here / "app_tls_test.py").write_text(source)
log = here / "app_tls_test.log"
server = subprocess.Popen([sys.executable, str(here / "app_tls_test.py")],
                          stdout=log.open("w"), stderr=subprocess.STDOUT)
try:
    deadline = time.time() + 30
    while "(https)" not in log.read_text() and time.time() < deadline:
        time.sleep(0.1)
    stalled = []
    opened = time.time()
    for _ in range(20):
        try:
            stalled.append(socket.create_connection(("127.0.0.1", https_port), timeout=1))
        except OSError:
            pass  # refused or dropped because the accept queue is full
    context = ssl.create_default_context()
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    try:
        conn = http.client.HTTPSConnection("127.0.0.1", https_port, context=context, timeout=5)
        conn.request("GET", "/auth/status")
        status = conn.getresponse().status
    except OSError as e:
        status = type(e).__name__
    print("HTTPS answers while 20 clients stall in the handshake", (len(stalled), status), (20, 200), sep="\t")
    stalled[0].settimeout(25)
    try:
        data = stalled[0].recv(1)
    except ConnectionResetError:
        data = b""
    except socket.timeout:
        data = "still open"
    print("and a stalled one is dropped after the handshake timeout",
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
else
    t_skip "HTTPS with stalled clients" "openssl is missing"
fi

#===============================================================================
t_section "B-056: the Versions cache refreshes without a page view"
#===============================================================================
mkdir -p "${T_TMP}/versions"
cp "${T_ROOT}/bridge/versions_tab.py" "${T_ROOT}/bridge/model_idle.py" "${T_ROOT}/bridge/image_monitor.py" \
    "${T_TMP}/versions/"
HOME="${T_TMP}/home" PYTHONDONTWRITEBYTECODE=1 timeout 60 python3 - "${T_TMP}/versions" "${T_ROOT}" \
    >"${T_TMP}/versions.results" <<'PY'
import json
import os
import pathlib
import subprocess
import sys
import threading
import time

here = pathlib.Path(sys.argv[1]).resolve()
root = pathlib.Path(sys.argv[2])
sys.path.insert(0, str(here))
real_run = subprocess.run
subprocess.run = lambda cmd, **kwargs: subprocess.CompletedProcess(cmd, 1, "", "")
import image_monitor as monitor
import versions_tab as v

HOUR = 3600


def attempt(name, fn, want):
    try:
        got = fn()
    except Exception as e:
        got = "raised %s" % type(e).__name__
    print(name, got, want, sep="\t", flush=True)


def put_cache(age, marker="file"):
    v.CACHE_FILE.write_text(json.dumps({"checked_at": time.time() - age, "marker": marker}))


def monitor_files(**ages):
    for path, key in ((v.MANIFEST_FILE, "manifest"), (v.SCAN_FILE, "scan")):
        if key not in ages:
            path.unlink(missing_ok=True)
            continue
        path.write_text("{}")
        os.utime(path, (time.time() - ages[key],) * 2)


def stale(age, **ages):
    monitor_files(**ages)
    return v._cache_stale({"checked_at": time.time() - age})


attempt("no cache, or one with no trustworthy checked_at, is stale",
        lambda: [v._cache_stale(None), v._cache_stale({}), v._cache_stale({"checked_at": "now"})],
        [True, True, True])
attempt("fresh inside 6 h, stale beyond it", lambda: [stale(5 * HOUR), stale(7 * HOUR)], [False, True])
attempt("a manifest or a scan written after the check makes it stale",
        lambda: [stale(2 * HOUR, manifest=HOUR), stale(2 * HOUR, scan=HOUR)], [True, True])
attempt("one written before the check does not", lambda: stale(HOUR, manifest=2 * HOUR, scan=2 * HOUR), False)
attempt("a monitor file dated in the future does not invalidate",
        lambda: stale(HOUR, manifest=-24 * HOUR, scan=-24 * HOUR), False)


def corrupt_mtime():
    real = v._mtime
    try:
        out = []
        for bad in (float("inf"), float("nan"), "later", None):
            v._mtime = lambda path, bad=bad: bad
            out.append(v._cache_stale({"checked_at": time.time() - HOUR}))
        return out
    finally:
        v._mtime = real


attempt("nor does a corrupt one", corrupt_mtime, [False] * 4)


def collector():
    collected = []
    v._collect = lambda: collected.append(1) or {"checked_at": time.time(), "marker": "new"}
    v._overlay_monitoring = lambda data: data
    return collected


real_collect, real_overlay = v._collect, v._overlay_monitoring
real_start = v.start_refresh


def cron_refresh(age):
    monitor_files()
    collected = collector()
    put_cache(age)
    # what this process holds is old either way: the cron path reads the file
    v._STATE["data"] = {"checked_at": 1}
    ran = v.refresh_if_stale()
    return ran, len(collected), json.loads(v.CACHE_FILE.read_text())["marker"]


attempt("--refresh-if-stale skips a fresh cache file", lambda: cron_refresh(HOUR), (False, 0, "file"))
attempt("and recollects a stale one", lambda: cron_refresh(7 * HOUR), (True, 1, "new"))


def cli(age):
    # docker and the registries are stand-ins that answer nothing
    monitor_files()
    put_cache(age)
    stand_in = ("import runpy, subprocess, sys, urllib.request\n"
                "subprocess.run = lambda cmd, **kw: subprocess.CompletedProcess(cmd, 1, '', '')\n"
                "def no_network(*a, **kw): raise OSError('offline test')\n"
                "urllib.request.urlopen = no_network\n"
                "sys.argv = sys.argv[1:]\n"
                "sys.path.insert(0, %r)\n"
                "runpy.run_path(sys.argv[0], run_name='__main__')\n" % str(here))
    out = real_run([sys.executable, "-c", stand_in, str(here / "versions_tab.py"), "--refresh-if-stale"],
                   capture_output=True, text=True, timeout=30)
    return out.returncode, out.stdout.strip()


attempt("the CLI says a fresh cache was skipped", lambda: cli(HOUR), (0, "versions refresh: fresh, skipped"))
attempt("and that a stale one was run", lambda: cli(7 * HOUR), (0, "versions refresh: ran"))


def tmp_name():
    seen = []
    real = pathlib.Path.replace

    def spy(self, target):
        seen.append((self.name, self.parent == here, pathlib.Path(target) == v.CACHE_FILE))
        return real(self, target)
    collector()
    pathlib.Path.replace = spy
    try:
        v._refresh_worker()
    finally:
        pathlib.Path.replace = real
    return seen == [("versions_cache.tmp.%d" % os.getpid(), True, True)]


attempt("each process writes through its own tmp file", tmp_name, True)


def payload(mem_age, file_age):
    monitor_files()
    collector()
    started = []
    v.start_refresh = lambda: started.append(1) or True
    put_cache(file_age)
    v._STATE.update(data={"checked_at": time.time() - mem_age, "marker": "memory"}, checking=False, error=None)
    try:
        return v.versions_payload()["data"]["marker"], len(started)
    finally:
        v.start_refresh = real_start


attempt("a fresher cache file from another process replaces the one in memory", lambda: payload(7 * HOUR, HOUR),
        ("file", 0))
attempt("an older file never replaces a fresher memory", lambda: payload(HOUR, 7 * HOUR), ("memory", 0))


class Stop(BaseException):
    pass


def periodic(ages):
    monitor_files()
    slept, started = [], []
    real_sleep = time.sleep

    def sleep(seconds):
        slept.append(seconds)
        if len(slept) > len(ages):
            raise Stop
        put_cache(ages[len(slept) - 1])
        v._STATE["data"] = None

    def start():
        started.append(len(slept))
        if len(started) == 1:
            raise RuntimeError("a failed start must not end the loop")

    time.sleep, v.start_refresh = sleep, start
    try:
        v._periodic_refresher()
    except Stop:
        pass
    finally:
        time.sleep, v.start_refresh = real_sleep, real_start
    return slept, started


attempt("the periodic check runs 60 s after start, then every 15 min, refreshes only a stale cache and survives a failure",
        lambda: periodic([7 * HOUR, HOUR, 7 * HOUR]), ([60, 900, 900, 900], [1, 3]))


def starts_once():
    runs, release = [], threading.Event()
    real = v._periodic_refresher
    v._periodic_refresher = lambda: runs.append(1) or release.wait(5)
    try:
        answers = [v.ensure_periodic_refresher(), v.ensure_periodic_refresher()]
        release.set()
        for t in threading.enumerate():
            if t.name == "versions-refresher":
                t.join(5)
    finally:
        v._periodic_refresher = real
    return answers, len(runs)


attempt("the periodic refresher starts once", starts_once, ([True, False], 1))
attempt("app.py starts it when the Bridge runs",
        lambda: "versions_tab.ensure_periodic_refresher()" in
        (root / "bridge" / "app.py").read_text().split('\nif __name__ == "__main__":\n')[1], True)
attempt("the Fing and speedtest source strings name the 2026-12-30 builds",
        lambda: ["2026-12-30" in monitor.KNOWN["fing-agent-patched"]["source"],
                 "candidate-20261226-ndt7removed (previous build)" in monitor.KNOWN["fing-agent-patched"]["source"],
                 "python:3.15.3-alpine" in monitor.KNOWN["deathstar/speedtest-exporter"]["source"]],
        [True, True, True])
print("done", "yes", "yes", sep="\t")
PY
t_eq "the Versions cache checks ran to the end" "$?" 0
t_has "every Versions cache check reported" "$(<"${T_TMP}/versions.results")" $'done\tyes\tyes'
while IFS=$'\t' read -r name got want; do
    t_eq "${name}" "${got}" "${want}"
done <"${T_TMP}/versions.results"

t_finish
