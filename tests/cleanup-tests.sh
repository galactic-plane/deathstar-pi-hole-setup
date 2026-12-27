#!/bin/bash
#===============================================================================
# File: cleanup-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of bridge/cleanup.py, the Bridge's Cleanup: a category that
#              is not on the allowlist is refused, a dry run deletes nothing, and
#              each category runs only its own commands and removes only its own
#              files. Suricata keeps recent archives, numbered or date-named, and
#              rotates without the netscan script (compressing only after a
#              proven reopen, keeping any log it cannot compress), /tmp keeps
#              an item with anything live, recent, unreadable or mounted inside
#              it, Pi-hole keeps its query history, the Bridge's
#              version and scan reports stay, and the sizes shown count only
#              what Clean removes.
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
import gzip
import io
import os
import pathlib
import re
import shutil
import socket
import subprocess
import sys
import time
import types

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
         here / "app.log", here / "versions_cache.json",
         here / "local_images_manifest.json", here / "image_scan_summary.json"]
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
    "bridge_cache": ("app.log",),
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
check("all removes what the categories do", left(),
      "app.py.bak-2|versions_cache.json|local_images_manifest.json|image_scan_summary.json")

seed()
cleanup._LOCK.acquire()
check("a second cleanup is refused", cleanup.clean("all").get("error"), "a cleanup is already running")
check("and runs nothing", len(calls), 0)
cleanup._LOCK.release()


# Stand-ins for the two categories that keep something: their files are in the scratch directory, and the
# shell scripts cleanup.py builds for the containers (or for sudo) run there
def sh(script, args, cwd):
    env = dict(os.environ, PATH=os.pathsep.join(extra_path + [os.environ["PATH"]]))
    r = real_run(["sh", "-c", script] + args, cwd=str(cwd), capture_output=True, text=True, env=env)
    return r.returncode == 0, r.stdout + r.stderr


def result(category, dry_run=False):
    return cleanup.clean(category, dry_run=dry_run)["results"][0]


logs = cleanup.SURICATA_DIR
SURICATA = "internet-monitoring-suricata-1"
reopened = []  # at each reopen: was the renamed eve.json still uncompressed?
extra_path = []  # directories of stand-in tools for the shell scripts, searched first
cleanup.time.sleep = lambda seconds: None


def fake_tool(name, body):
    d = here.parent / ("fake-" + name)
    d.mkdir(exist_ok=True)
    (d / name).write_text("#!/bin/sh\n%s\n" % body)
    (d / name).chmod(0o755)
    extra_path.append(str(d))


def rotated_eve():
    return [p for p in logs.glob("eve.json.*") if re.match(r"eve\.json\.\d{8}-\d{6}-\d+(\.gz)?$", p.name)]


def uncompressed():
    return sorted(p.read_text() for p in rotated_eve() if p.suffix != ".gz")


def archived():
    return sorted(gzip.decompress(p.read_bytes()).decode() for p in rotated_eve() if p.suffix == ".gz")


def rotated_names():
    return "|".join(sorted(re.sub(r"\d{8}-\d{6}", "STAMP", f.name) for f in logs.iterdir()))


def fresh_logs():
    for base in cleanup.SURICATA_BASES:
        if any(logs.glob(base + ".????????-??????-*")) and not (logs / base).exists():
            (logs / base).write_text("")


def suricata_pi(running=True, script=True, reopen="ok"):
    # reopen: "ok" makes fresh logs; "silent" answers without them, and the restart makes them;
    # "fails" refuses both; "nofresh" restarts but still makes none
    def run(cmd, timeout=180):
        calls.append(" ".join(cmd))
        if cmd[:2] == ["docker", "inspect"]:
            return True, "true" if running else "false"
        if cmd[:2] == ["docker", "restart"]:
            if reopen == "fails":
                return False, "cannot restart"
            if reopen != "nofresh":
                fresh_logs()
            return True, ""
        if cmd[:3] == ["docker", "exec", SURICATA]:
            if not running:
                return False, "container is not running"
            if cmd[3] == "suricatasc":
                reopened.append(bool(uncompressed()))
                if reopen == "fails":
                    return False, "no socket"
                if reopen == "ok":
                    fresh_logs()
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
    check("without the netscan script suricata succeeds %s" % where, out["ok"], True)
    check("the built-in rotation keeps the archives and adds a date-named one %s" % where, rotated_names(),
          ("eve.json|" if running else "") + "eve.json.1.gz|eve.json.2.gz|eve.json.STAMP-0.gz|fast.log.1.gz")
    check("the numbered archives are left as they were %s" % where,
          "|".join((logs / n).read_text() for n in ("eve.json.1.gz", "eve.json.2.gz")), "one|two")
    check("the new archive holds the rotated log %s" % where, archived(), ["current"])
    check("Suricata is told to reopen only when it runs (%s)" % where,
          any("reopen-log-files" in c for c in calls), running)

# Suricata keeps writing into the renamed file until its logs are reopened: compressing before that
# is proven would lose events, so it happens only once a fresh log exists again
suricata_pi(script=False, reopen="silent")
out = result("suricata")
check("a reopen that makes no fresh log falls back to a restart", out["ok"], True)
check("which restarts the container", any(c.startswith("docker restart") for c in calls), True)
check("and then compresses", archived(), ["current"])

for mode, what in (("fails", "a restart that fails"), ("nofresh", "a restart that makes no fresh log")):
    suricata_pi(script=False, reopen=mode)
    out = result("suricata")
    check("%s is a failure" % what, out["ok"], False)
    check("%s leaves the rotated log uncompressed and whole" % what, uncompressed(), ["current"])
    check("%s compresses nothing" % what, archived(), [])

# A compression that fails keeps the log it could not compress
suricata_pi(script=False)
fake_tool("gzip", "exit 1")
out = result("suricata")
extra_path.clear()
check("a failed compression is a failure", out["ok"], False)
check("the rotated log is left as it was", uncompressed(), ["current"])
check("with no partial archive behind it", [p.name for p in logs.iterdir() if ".tmp" in p.name], [])

# Two rotations in the same second: neither overwrites the other, nor a leftover uncompressed log
suricata_pi(running=False, script=False)
(logs / "eve.json.20261224-120000-0").write_text("left by a failed run")
fake_tool("date", "echo 20261224-120000")
first = result("suricata")
(logs / "eve.json").write_text("second")
second = result("suricata")
extra_path.clear()
check("both rotations succeed", [first["ok"], second["ok"]], [True, True])
check("the leftover log is kept as it was", (logs / "eve.json.20261224-120000-0").read_text(), "left by a failed run")
check("each rotation has its own archive", archived(), ["current", "second"])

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

# Cleanup removes with sudo, so a folder it cannot fully look into is never proven safe
for rel in ("deep/a/b", "private/locked", "plain/sub"):
    (tmp / rel).mkdir(parents=True)
(tmp / "plain/sub/file").write_text("x")
os.chdir(tmp / "deep/a/b")
nested = socket.socket(socket.AF_UNIX)
nested.bind("nested.sock")
os.chdir(here.parent)
for name in ("deep", "private", "plain"):
    for p in (tmp / name, *(tmp / name).rglob("*")):
        os.utime(p, (1, 1))
real_iterdir = real_path.iterdir


def iterdir(self):
    if self.name == "locked":
        raise PermissionError(13, "Permission denied")
    return real_iterdir(self)


real_path.iterdir = iterdir
check("a socket at any depth or an unreadable folder keeps the /tmp item; a plain nested one goes",
      "|".join(sorted(p.name for p in cleanup._tmp_items())), "plain|stale-dir|stale-file")
real_path.iterdir = real_iterdir
nested.close()

# A folder's own mtime does not move when a file already in it is written, so every entry below
# a /tmp item counts, when it is listed and again just before it is removed
tmp = here.parent / "scratch-tmp-below"
outside = here.parent / "scratch-outside"
cleanup.Path = lambda p: tmp if str(p) == "/tmp" else real_path(p)
for rel in ("rewritten/sub", "edge/sub", "older/sub", "mounted/a mount", "otherdev/sub",
            "linked", "later-recent/sub", "later-live"):
    (tmp / rel).mkdir(parents=True)
for rel in ("rewritten", "edge", "older", "later-recent"):
    (tmp / rel / "sub/file").write_text("x")
outside.mkdir()
(outside / "fresh").write_text("keep")
(tmp / "linked/to-recent").symlink_to(outside)
(tmp / "top-link").symlink_to(outside)
for p in tmp.rglob("*"):
    os.utime(p, (1, 1), follow_symlinks=False)
now = int(time.time())
os.utime(tmp / "edge/sub/file", (now - 6 * 3600,) * 2)
os.utime(tmp / "older/sub/file", (now - 6 * 3600 - 1,) * 2)
(tmp / "rewritten/sub/file").write_text("written moments ago")
(tmp / "recent-top").write_text("x")
real_time, real_lstat, real_items = time.time, real_path.lstat, cleanup._tmp_items
time.time = lambda: now


def mounts_open(path, *args, **kwargs):
    if path == "/proc/self/mounts":
        return io.StringIO("bind %s ext4 rw 0 0\n" % str(tmp / "mounted/a mount").replace(" ", "\\040"))
    return open(path, *args, **kwargs)


def lstat(self):
    st = real_lstat(self)
    if self != tmp / "otherdev/sub":
        return st
    return types.SimpleNamespace(st_mode=st.st_mode, st_dev=st.st_dev + 1, st_mtime=st.st_mtime)


cleanup.open = mounts_open
real_path.lstat = lstat
listed = {p.name for p in cleanup._tmp_items()}
for name, why, goes in (
        ("rewritten", "an old folder with a file written moments ago is kept", False),
        ("edge", "a file modified exactly at the 6 hour cutoff keeps its folder", False),
        ("older", "a tree that is all older than the cutoff goes", True),
        ("mounted", "a mount inside keeps the item", False),
        ("otherdev", "another device inside keeps the item", False),
        ("linked", "a symlink inside is not followed", True),
        ("top-link", "an old symlink to a recent folder goes", True),
        ("recent-top", "a recent top-level file is kept", False)):
    check(why, name in listed, goes)

live = socket.socket(socket.AF_UNIX)


def items_then_change():
    found = real_items()
    (tmp / "later-recent/sub/file").write_text("written after the list was made")
    os.chdir(tmp / "later-live")
    live.bind("late.sock")
    os.chdir(here.parent)
    os.utime(tmp / "later-live/late.sock", (1, 1))
    os.utime(tmp / "later-live", (1, 1))
    return found


def remove(cmd, timeout=180):
    target = real_path(cmd[-1])
    if cmd[:5] != ["sudo", "-n", "rm", "-rf", "--"] or target.parent != tmp:
        return False, "unexpected command"
    if target.is_symlink() or not target.is_dir():
        target.unlink()
    else:
        shutil.rmtree(target)
    return True, ""


cleanup._tmp_items = items_then_change
cleanup._run = remove
check("the temp clean succeeds", result("tmp")["ok"], True)
check("a folder that became recent after the list was made is kept", (tmp / "later-recent").exists(), True)
check("a folder that became live after the list was made is kept", (tmp / "later-live").exists(), True)
check("the temp clean removes only what is old all the way down",
      "|".join(sorted(p.name for p in tmp.iterdir())),
      "edge|later-live|later-recent|mounted|otherdev|recent-top|rewritten")
check("a symlink's target is untouched", (outside / "fresh").read_text(), "keep")
live.close()
time.time, real_path.lstat, cleanup._tmp_items = real_time, real_lstat, real_items
del cleanup.open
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
