#!/bin/bash
#===============================================================================
# File: cleanup-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of bridge/cleanup.py, the Bridge's Cleanup: a category that
#              is not on the allowlist is refused, a dry run deletes nothing, and
#              each category runs only its own commands and removes only its own
#              files.
#
#              A copy of cleanup.py runs with HOME in a scratch directory and its
#              command runner replaced, so no command is run and no file outside
#              that directory is touched.
#
# Usage: ./tests/cleanup-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# T_NAME, T_TMP and T_ROOT belong to lib/harness.sh
# shellcheck disable=SC2034,SC2154

T_NAME="cleanup"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

if ! command -v python3 >/dev/null 2>&1; then
    t_skip "every check" "python3 is missing"
    t_finish
    exit $?
fi

mkdir -p "${T_TMP}/bridge" "${T_TMP}/home"
cp "${T_ROOT}/bridge/cleanup.py" "${T_TMP}/bridge/cleanup.py"

# The Python part prints "name<TAB>got<TAB>want" lines, checked below
HOME="${T_TMP}/home" PYTHONDONTWRITEBYTECODE=1 python3 - "${T_TMP}/bridge" >"${T_TMP}/results" <<'PY'
import os
import pathlib
import subprocess
import sys

here = pathlib.Path(sys.argv[1]).resolve()
sys.path.insert(0, str(here))


def refuse(*args, **kwargs):
    raise AssertionError("a real command was about to run: %r" % (args,))


subprocess.run = refuse
import cleanup

calls = []
cleanup._run = lambda cmd, timeout=180: (calls.append(" ".join(cmd)) or (True, ""))
home = pathlib.Path(os.environ["HOME"]).resolve()
assert cleanup.HOME.resolve() == home and cleanup.HERE == here

FILES = [home / ".cache/pip/wheel", home / "netscan/nightly.log",
         here / "app.py.bak-1", here / "app.py.bak-2",
         here / "app.log", here / "versions_cache.json"]
ALL_NAMES = [f.name for f in FILES]
CHANGES = ("prune", " rm ", "apt-get clean", "truncate", "--vacuum", "-delete",
           "pihole -f", "suricata-log-rotate")


def seed():
    for f in FILES:
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text("data")
    os.utime(here / "app.py.bak-1", (1, 1))
    calls.clear()


def left(without=()):
    return "|".join(f.name for f in FILES if f.exists() and f.stat().st_size
                    and f.name not in without)


def kept(without=()):
    return "|".join(n for n in ALL_NAMES if n not in without)


def changing():
    return [c for c in calls if any(m in c for m in CHANGES)]


def check(name, got, want):
    print(name, got, want, sep="\t")


for bad in ("nope", "", None, "ALL", "tmp; rm -rf /", "../docker"):
    seed()
    out = cleanup.clean(bad)
    check("%r is refused" % bad, out.get("error"), "unknown category")
    check("%r runs nothing" % bad, len(calls), 0)
    check("%r removes nothing" % bad, left(), kept())
    check("%r is refused in a dry run too" % bad, cleanup.clean(bad, dry_run=True).get("error"), "unknown category")

ids = [c[0] for c in cleanup.CATEGORIES]
check("the categories", "|".join(ids),
      "suricata|docker|journal|pihole_logs|apt_cache|tmp|user_cache|bridge_backups|bridge_cache|container_logs|netscan")

for category in ["all"] + ids:
    seed()
    out = cleanup.clean(category, dry_run=True)
    check("dry run of %s answers" % category, "%s %s" % (out.get("ok"), out.get("dry_run")), "True True")
    check("dry run of %s deletes no file" % category, left(), kept())
    check("dry run of %s runs no changing command" % category, "|".join(changing()), "")

rm_logs = "docker exec internet-monitoring-suricata-1 sh -c cd /var/log/suricata && rm -f ./*.gz"
commands = {
    "suricata": [rm_logs, "bash %s/netscan/suricata-log-rotate.sh" % cleanup.HOME],
    "docker": ["docker container prune -f", "docker image prune -f", "docker builder prune --all -f"],
    "journal": ["sudo -n journalctl --vacuum-size=50M",
                "sudo -n find /var/log -type f ( -name *.gz -o -name *.1 -o -name *.old ) -not -path /var/log/journal/* -delete"],
    "pihole_logs": ["docker exec pihole pihole -f"],
    "apt_cache": ["sudo -n apt-get clean",
                  "sudo -n rm -f /var/cache/apt/pkgcache.bin /var/cache/apt/srcpkgcache.bin"],
    "container_logs": ["sudo -n sh -c find /var/lib/docker/containers -name '*-json.log' -exec truncate -s 0 {} +"],
}
removed = {
    "user_cache": ("wheel",),
    "netscan": ("nightly.log",),
    "bridge_backups": ("app.py.bak-1",),
    "bridge_cache": ("app.log", "versions_cache.json"),
}
for category in ids:
    seed()
    out = cleanup.clean(category)
    check("%s reports only itself" % category, "|".join(r["id"] for r in out["results"]), category)
    if category == "tmp":
        check("tmp only removes direct children of /tmp",
              all(c.startswith("sudo -n rm -rf -- /tmp/") for c in changing()), True)
    else:
        check("%s runs only its own commands" % category, "|".join(changing()), "|".join(commands.get(category, [])))
    check("%s removes only its own files" % category, left(), kept(removed.get(category, ())))

seed()
out = cleanup.clean("all")
check("all runs every category in order", "|".join(r["id"] for r in out["results"]), "|".join(ids))
check("all removes what the categories do", left(), "app.py.bak-2")

seed()
cleanup._LOCK.acquire()
check("a second cleanup is refused", cleanup.clean("all").get("error"), "a cleanup is already running")
check("and runs nothing", len(calls), 0)
cleanup._LOCK.release()
print("done", "yes", "yes", sep="\t")
PY
t_eq "the Python checks ran to the end" "$?" 0

while IFS=$'\t' read -r name got want; do
    t_eq "${name}" "${got}" "${want}"
done <"${T_TMP}/results"

t_finish
