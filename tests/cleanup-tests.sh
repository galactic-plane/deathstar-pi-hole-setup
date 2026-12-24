#!/bin/bash
#===============================================================================
# File: cleanup-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of bridge/cleanup.py, the Bridge's Cleanup: a category that
#              is not on the allowlist is refused, a dry run deletes nothing, and
#              each category runs only its own commands and removes only its own
#              files. Suricata keeps recent archives, numbered or date-named, and
#              rotates without the netscan script, /tmp keeps live socket
#              folders, Pi-hole keeps its query history, and the sizes shown count
#              only what Clean removes.
#
#              A copy of cleanup.py runs with HOME in a scratch directory and its
#              command runner replaced by stand-ins, so no system command is run
#              and no file outside that directory is touched (the shell scripts
#              cleanup.py hands to Pi-hole and Suricata run on scratch copies).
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
import datetime
import os
import pathlib
import socket
import subprocess
import sys

here = pathlib.Path(sys.argv[1]).resolve()
sys.path.insert(0, str(here))


def refuse(*args, **kwargs):
    raise AssertionError("a real command was about to run: %r" % (args,))


real_run = subprocess.run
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
           "pihole -f", "suricata-log-rotate", 'echo " " >', 'mv "$f"', "reopen-log-files")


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

commands = {
    "docker": ["docker container prune -f", "docker image prune -f", "docker builder prune --all -f"],
    "journal": ["sudo -n journalctl --vacuum-size=50M",
                "sudo -n find /var/log -type f ( -name *.gz -o -name *.1 -o -name *.old ) -not -path /var/log/journal/* -delete"],
    "pihole_logs": ["docker exec --user pihole pihole"],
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
        ran = [c.split(" sh -c for ")[0] for c in changing()]
        check("%s runs only its own commands" % category, "|".join(ran), "|".join(commands.get(category, [])))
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


# Stand-ins for the two categories that keep something: their files are in the scratch directory, and the
# shell scripts cleanup.py builds for the containers (or for sudo) run there
def sh(script, args, cwd):
    r = real_run(["sh", "-c", script] + args, cwd=str(cwd), capture_output=True, text=True)
    return r.returncode == 0, r.stdout + r.stderr


def result(category, dry_run=False):
    return cleanup.clean(category, dry_run=dry_run)["results"][0]


logs = cleanup.SURICATA_DIR
SURICATA = "internet-monitoring-suricata-1"
reopened = []  # at each reopen: was the renamed eve.json still uncompressed?


def suricata_pi(running=True, script=True):
    def run(cmd, timeout=180):
        calls.append(" ".join(cmd))
        if cmd[:2] == ["docker", "inspect"]:
            return True, "true" if running else "false"
        if cmd[:3] == ["docker", "exec", SURICATA]:
            if not running:
                return False, "container is not running"
            if cmd[3] == "suricatasc":
                reopened.append((logs / "eve.json.1").is_file())
                return True, ""
            return sh(cmd[5].replace("/var/log/suricata", str(logs)), cmd[6:], logs)
        if cmd[0] == "bash":
            return script, "" if script else "No such file or directory"
        if cmd[:4] == ["sudo", "-n", "sh", "-c"]:
            return sh(cmd[4], cmd[5:], logs)
        if cmd[:3] == ["sudo", "-n", "rm"]:
            for name in cmd[cmd.index("--") + 1:]:
                pathlib.Path(name).unlink()
            return True, ""
        return False, "unexpected command"

    cleanup._run = run
    cleanup.SURICATA_ROTATE.parent.mkdir(parents=True, exist_ok=True)
    if script:
        cleanup.SURICATA_ROTATE.write_text("#!/bin/sh\n")
    elif cleanup.SURICATA_ROTATE.exists():
        cleanup.SURICATA_ROTATE.unlink()
    logs.mkdir(parents=True, exist_ok=True)
    for f in logs.iterdir():
        f.unlink()
    for name, text in (("eve.json", "current"), ("eve.json.1.gz", "one"), ("eve.json.2.gz", "two"),
                       ("eve.json.29.gz", "beyond 28"), ("fast.log.1.gz", "fast"),
                       ("fast.log.5.gz", "eight days old")):
        (logs / name).write_text(text)
    old = (logs / "fast.log.5.gz").stat().st_mtime - 8 * 86400
    os.utime(logs / "fast.log.5.gz", (old, old))
    calls.clear()


def names():
    return "|".join(sorted(f.name for f in logs.iterdir()))


suricata_pi()
size, items = cleanup._suricata_inv()
check("suricata counts only the expired archives", "%d %d" % (size, items),
      "%d 2" % len("beyond 28" + "eight days old"))
out = result("suricata")
check("suricata clean succeeds", out["ok"], True)
check("recent archives are kept, expired ones deleted", names(),
      "eve.json|eve.json.1.gz|eve.json.2.gz|fast.log.1.gz")
check("the netscan script rotates when it is there",
      any(c.startswith("bash ") and c.endswith("suricata-log-rotate.sh") for c in calls), True)

for running, where in ((True, "in the container"), (False, "on the host, container stopped")):
    suricata_pi(running=running, script=False)
    reopened.clear()
    out = result("suricata")
    if running:
        check("Suricata reopens its logs before the renamed one is compressed", reopened, [True])
        check("which is compressed afterwards",
              "%s %s" % ((logs / "eve.json.1").exists(), (logs / "eve.json.1.gz").exists()), "False True")
    check("without the netscan script suricata succeeds %s" % where, out["ok"], True)
    check("the built-in rotation shifts and keeps the archives %s" % where, names(),
          "eve.json.1.gz|eve.json.2.gz|eve.json.3.gz|fast.log.1.gz")
    check("the archives moved up one %s" % where,
          "|".join((logs / n).read_text() for n in ("eve.json.2.gz", "eve.json.3.gz")
                   if (logs / n).exists()), "one|two")
    check("Suricata is told to reopen only when it runs (%s)" % where,
          any("reopen-log-files" in c for c in calls), running)

suricata_pi(script=False)
for f in logs.iterdir():
    f.unlink()
logs.rmdir()
check("no Suricata log directory is not a failure", result("suricata")["ok"], True)

# Date-named archives, as this repository's rotate-suricata-logs.sh writes them
NOW = datetime.datetime.now(datetime.timezone.utc)


def stamp(hours_ago, fmt="%Y%m%d-%H%M%S"):
    return (NOW - datetime.timedelta(hours=hours_ago)).strftime(fmt)


suricata_pi()
for f in logs.iterdir():
    f.unlink()
timed = ["eve.json.%s.gz" % stamp(5 * i) for i in range(1, 31)]  # 30 in a little over six days
today = "fast.log.%s.gz" % stamp(0, "%Y%m%d")
for name in timed + [today, "fast.log.%s.gz" % stamp(8 * 24, "%Y%m%d"), "fast.log.%s.gz" % stamp(30 * 24)]:
    (logs / name).write_text("x")
check("suricata counts the date-named archives past retention", cleanup._suricata_inv()[1], 4)
result("suricata")
check("the newest 28 of a log under 7 days old stay, today's date-named one too", names(),
      "|".join(sorted(timed[:28] + [today])))

# /tmp stands in as a scratch directory: ssh, tmux and socket folders older than the 6 hours stay
real_path = cleanup.Path
tmp = here.parent / "scratch-tmp"
tmp.mkdir()
cleanup.Path = lambda p: tmp if str(p) == "/tmp" else real_path(p)
for name in ("ssh-Abc", "tmux-1000", "agent-dir", "stale-dir"):
    (tmp / name).mkdir()
(tmp / "stale-file").write_text("x")
os.chdir(tmp / "agent-dir")  # a socket path may only be about 100 bytes long
agent = socket.socket(socket.AF_UNIX)
agent.bind("agent.sock")
os.chdir(here.parent)
for p in tmp.iterdir():
    os.utime(p, (1, 1))
check("ssh, tmux and socket folders in /tmp are kept",
      "|".join(sorted(p.name for p in cleanup._tmp_items())), "stale-dir|stale-file")
cleanup._run = lambda cmd, timeout=180: (False, "a password is required")
out = result("tmp")
check("temp items that cannot be removed are a failure and free nothing",
      "%s %s" % (out["ok"], out["freed_bytes"]), "False 0")
agent.close()
cleanup.Path = real_path

phlog = pathlib.Path(sys.argv[1]).parent / "pihole"
PIHOLE_LOGS = [n + s for n in ("pihole.log", "FTL.log", "webserver.log") for s in ("", ".1")]
HISTORY = "older queries|last 24 hours"


def pihole_pi(cmd, timeout=180):
    calls.append(" ".join(cmd))
    if cmd[:2] != ["docker", "exec"] or "pihole" not in cmd:
        return False, "unexpected command"
    if cmd[-2:] == ["pihole", "-f"]:
        # What the flush does: empties the logs and drops the last 24 hours from the database
        for n in ("pihole.log", "FTL.log", "webserver.log"):
            (phlog / n).write_text("")
        (phlog / "pihole-FTL.db").write_text("older queries")
        return True, ""
    at = cmd.index("sh")
    args = [a.replace("/var/log/pihole", str(phlog)) for a in cmd[at + 3:]]
    return sh(cmd[at + 2].replace("/var/log/pihole", str(phlog)), args, phlog)


cleanup._run = pihole_pi
phlog.mkdir(exist_ok=True)
for n in PIHOLE_LOGS:
    (phlog / n).write_text("log line " * 10)
(phlog / "pihole-FTL.db").write_text(HISTORY)
(phlog / "gravity.db").write_text("blocklists")
calls.clear()
size, items = cleanup._pihole_inv()
check("pihole counts its six log files and no database", "%d %d" % (size, items), "540 6")
out = result("pihole_logs")
check("pihole clean succeeds", out["ok"], True)
check("every Pi-hole log file is truncated",
      all((phlog / n).stat().st_size <= 2 for n in PIHOLE_LOGS), True)
check("the query history, the last 24 hours included, is kept", (phlog / "pihole-FTL.db").read_text(), HISTORY)
check("gravity is kept", (phlog / "gravity.db").read_text(), "blocklists")
check("no flush runs", any("pihole -f" in c or "flush" in c for c in calls), False)


def docker_pi(cmd, timeout=180):
    line = " ".join(cmd)
    if line == "docker ps -aq":
        return True, "c1"
    if line == "docker inspect -f {{.Image}} c1":
        return True, "sha256:aaaaaaaaaaaa1111"
    if line == "docker images -f dangling=true -q":
        return True, "aaaaaaaaaaaa\nbbbbbbbbbbbb"
    if cmd[:3] == ["docker", "image", "inspect"]:
        return True, {"aaaaaaaaaaaa": "500", "bbbbbbbbbbbb": "1000"}[cmd[-1]]
    if line == "docker builder du":
        return True, "Reclaimable:\t2MB"
    return True, ""


cleanup._run = docker_pi
check("docker counts unused untagged images and build cache, not an image in use",
      cleanup._docker_inv()[0], 2001000)
cleanup._size = lambda path: 0
for used, want in (("40.0M", 0), ("80.0M", 30000000)):
    cleanup._run = lambda cmd, timeout=180: (True, "Archived and active journals take up %s in the file system." % used)
    check("journal of %s counts only what is over the 50 MB it keeps" % used, cleanup._journal_inv()[0], want)
print("done", "yes", "yes", sep="\t")
PY
t_eq "the Python checks ran to the end" "$?" 0

while IFS=$'\t' read -r name got want; do
    t_eq "${name}" "${got}" "${want}"
done <"${T_TMP}/results"

t_finish
