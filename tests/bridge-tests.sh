#!/bin/bash
#===============================================================================
# File: bridge-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the Bridge behaviour the 2026-12-24 review threads were
#              about: the Versions tab keeps its cache when Docker's inventory
#              fails, marks the model busy only under its lock, pages release
#              notes past a backport and needs the target release, caches a
#              model verdict per release notes, and the server plays one
#              announcement at a time (Cleanup has its own suite,
#              cleanup-tests.sh).
#
#              The Bridge's Python files are copied to a scratch directory, with
#              HOME there too. GitHub, Ollama, Docker and the Cast device are
#              stand-ins; the announcement test serves on a free localhost port.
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
HOME="${T_TMP}/home" PYTHONDONTWRITEBYTECODE=1 timeout 120 python3 - "${T_TMP}/bridge" >"${T_TMP}/results" <<'PY'
import http.client
import io
import json
import pathlib
import subprocess
import sys
import threading
import time

here = pathlib.Path(sys.argv[1]).resolve()
sys.path.insert(0, str(here))


def refuse(*args, **kwargs):
    raise AssertionError("a real command was about to run: %r" % (args,))


subprocess.run = refuse
import app
import versions_tab as v

assert v.HERE == here and app.HERE == here


def check(name, got, want):
    print(name, got, want, sep="\t")


# A Docker inventory that fails must not replace the cached versions with an empty list
OLD = json.dumps({"containers": ["cached"]})
v.CACHE_FILE.write_text(OLD)
v._dpkg_packages = lambda: {}
v._apt_pending = lambda: {"pending": []}
v._os_release = lambda: {}
v._host_rows = lambda *a: []
v._eeprom = lambda: None
real_run = v._run
v._run = lambda cmd, timeout=20: ""
v._refresh_worker()
v._run = real_run
check("a failed Docker inventory keeps the old cache", v.CACHE_FILE.read_text(), OLD)
check("and says why", "docker" in (v._STATE["error"] or ""), True)


def model_says(severe, quote=""):
    verdict = {"severe_security_issue": severe, "summary": "a summary", "evidence_quote": quote}
    body = json.dumps({"message": {"content": json.dumps(verdict)}}).encode()
    return lambda req, timeout=None: io.BytesIO(body)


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
check("new notes under the same tag are classified again",
      "%s %s" % (first["priority"], second["priority"]), "normal high")

v._model_classify = lambda text, cache_key: None
# A backport can put an older version ahead of releases not seen yet (GitHub lists by creation date)
serve([release("v2.9.1")] + [release("v3.1.0", prerelease=True)] * 99,
      [release("v3.2.0"), release("v3.1.0", "This is a security release."), release("v3.0.0")])
out = v._release_priority("pihole/pihole", "v3.0.0", "v3.2.0")
check("a backport does not end the paging before the target is read", out["priority"], "high")
serve([release("v3.1.0"), release("v3.0.0")])
out = v._release_priority("pihole/pihole", "v3.0.0", "v3.2.0")
check("notes that never reach the target are unknown, not normal", out["priority"], "unknown")
v.model_idle.touch = real_touch

# Two announcements at once share one upload and one MP3 file: the second waits for the first
app.ANNOUNCE_FILE = here / "announce.mp3"
app.ANNOUNCE_UPLOAD = here / "announce-upload.webm"
playing = []
overlap = []
files = []
entered = threading.Event()


def play():
    playing.append(1)
    overlap.append(len(playing))
    before = app.ANNOUNCE_FILE.read_bytes()
    entered.set()
    time.sleep(0.6)
    files.append(before == app.ANNOUNCE_FILE.read_bytes())
    playing.pop()
    return True, "", None


app._cast_play_announce = play
app.Handler.log_message = lambda *a: None
server = app.ThreadingHTTPServer(("127.0.0.1", 0), app.Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
answers = []


def announce(data):
    conn = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=30)
    conn.request("POST", "/api/cast/announce", body=data, headers={"Content-Type": "audio/mpeg"})
    answers.append(json.loads(conn.getresponse().read()).get("ok"))


one = threading.Thread(target=announce, args=(b"first",))
one.start()
entered.wait(10)
two = threading.Thread(target=announce, args=(b"second",))
two.start()
one.join(30)
two.join(30)
server.shutdown()
check("both announcements are answered", sorted(answers, key=str), [True, True])
check("one announcement plays at a time", max(overlap), 1)
check("and its file is not replaced while it plays", files, [True, True])
print("done", "yes", "yes", sep="\t")
PY
t_eq "the Python checks ran to the end" "$?" 0

while IFS=$'\t' read -r name got want; do
    t_eq "${name}" "${got}" "${want}"
done <"${T_TMP}/results"

t_finish
