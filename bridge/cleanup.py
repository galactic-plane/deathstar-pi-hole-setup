"""Deterministic cleanup categories for the Bridge Overview tab.

Allowlist only: category ids map to fixed functions here; no request
text ever reaches a shell. Preserved by design: tagged Docker images
(rollback pins), volumes, Pi-hole gravity/FTL databases (including
the last 24 hours of query history) and config, recent Suricata
archives (28 rotations / 7 days),
Bridge auth/CA/local config, model assets, current announce.mp3,
newest Bridge backup per file, repo/manual backups.
"""
import datetime
import json
import os
import re
import shutil
import subprocess
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
HOME = Path.home()
_LOCK = threading.Lock()


def _run(cmd, timeout=180):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode == 0, (r.stdout + r.stderr).strip()
    except Exception as e:
        return False, str(e)


def _size(path):
    try:
        if path.is_symlink() or path.is_file():
            return path.lstat().st_size
        total = 0
        for root, dirs, files in os.walk(path):
            for f in files:
                try:
                    total += (Path(root) / f).lstat().st_size
                except OSError:
                    pass
        return total
    except OSError:
        return 0


def _count_files(path):
    if path.is_file():
        return 1
    n = 0
    for _r, _d, files in os.walk(path):
        n += len(files)
    return n


def _parse_bytes(s):
    m = re.match(r"([\d.]+)\s*([KMGT]?B)", s or "")
    if not m:
        return 0
    mult = {"B": 1, "KB": 1000, "MB": 1000**2, "GB": 1000**3, "TB": 1000**4}
    return int(float(m.group(1)) * mult[m.group(2)])


# --- Suricata -------------------------------------------------------------
SURICATA_DIR = HOME / "internet-monitoring" / "suricata" / "log"
SURICATA_ROTATE = HOME / "netscan" / "suricata-log-rotate.sh"
SURICATA_CONTAINER = "internet-monitoring-suricata-1"
SURICATA_BASES = ("eve.json", "fast.log", "suricata.log", "stats.log")
SURICATA_KEEP_ROTATIONS = 28  # 4 rotations/day = 7 days, as the rotate script
SURICATA_KEEP_DAYS = 7
_SURICATA_ARCHIVE_RE = re.compile(
    r"^(eve\.json|fast\.log|suricata\.log|stats\.log)\."
    r"(?:(\d{1,2})|(\d{8})(?:-(\d{6})(?:-(\d+))?)?)\.gz$")
_SURICATA_ROTATED_RE = re.compile(
    r"^(eve\.json|fast\.log|suricata\.log|stats\.log)\."
    r"\d{8}-\d{6}-\d+$")
# Rename first, reopen, gzip last: gzipping (which removes the renamed
# file) before Suricata reopens loses events written in between.
# Fallback archives get unique date-time-counter names, never the
# numbered "$f.1" slot: a leftover uncompressed "$f.1" from a failed
# compression must not be overwritten by the next rotation, and no
# existing archive is ever clobbered (retention prunes date-stamped
# archives to the newest 28 / 7 days, same as numbered ones).
_SURICATA_RENAME_SH = (
    'stamp=$(date +%Y%m%d-%H%M%S) || exit 1; '
    'for f in eve.json fast.log suricata.log stats.log; do '
    '[ -f "$f" ] || continue; '
    'n=0; while :; do dest="$f.$stamp-$n"; '
    '[ ! -e "$dest" ] && [ ! -e "$dest.gz" ] && break; '
    'n=$((n+1)); [ $n -lt 1000 ] || exit 1; done; '
    'mv "$f" "$dest" || exit 1; '
    '[ -f "$dest" ] && [ ! -e "$f" ] || exit 1; '
    'echo "ROTATED $f $dest"; done')
# Compress exactly the rotated files named in "$@", each to a temp
# file first: any gzip failure removes only the partial temp, leaves
# the rotated original intact, and exits nonzero (fail loudly).
_SURICATA_GZIP_SH = (
    'for src in "$@"; do '
    '[ -f "$src" ] || { echo "missing rotated log $src" >&2; exit 1; }; '
    'dest="$src.gz"; '
    '[ ! -e "$dest" ] || { echo "archive already exists $dest" >&2; '
    'exit 1; }; '
    'tmp="$dest.tmp-$$"; [ ! -e "$tmp" ] || exit 1; '
    'gzip -c "$src" > "$tmp" || { rm -f "$tmp"; '
    'echo "gzip failed for $src; original left intact" >&2; exit 1; }; '
    'gzip -t "$tmp" || { rm -f "$tmp"; '
    'echo "gzip verify failed for $src; original left intact" >&2; '
    'exit 1; }; '
    '[ ! -e "$dest" ] || { rm -f "$tmp"; '
    'echo "archive already exists $dest" >&2; exit 1; }; '
    'mv "$tmp" "$dest" || { rm -f "$tmp"; exit 1; }; '
    '[ -f "$dest" ] || exit 1; '
    'rm "$src" || { echo "compressed $dest but could not remove '
    '$src" >&2; exit 1; }; '
    'echo "COMPRESSED $dest"; done')
# Fresh current logs exist again (reopen/restart actually worked).
_SURICATA_FRESH_SH = (
    'for f in "$@"; do [ -f "$f" ] || '
    '{ echo "fresh log $f not recreated" >&2; exit 1; }; done')


def _container_running(name):
    ok, out = _run(["docker", "inspect", "-f", "{{.State.Running}}", name],
                   timeout=30)
    return ok and out.strip() == "true"


def _suricata_files():
    if not SURICATA_DIR.exists():
        return []
    return [p for p in SURICATA_DIR.glob("*") if p.is_file()]


def _suricata_archives():
    return [p for p in _suricata_files() if _SURICATA_ARCHIVE_RE.match(p.name)]


def _suricata_archive_info(p):
    """(base, rotation-or-None, archive timestamp) for an archive.

    Two naming schemes exist: numbered rotations (eve.json.3.gz, the
    live Pi) and date-stamped (eve.json.20261224.gz or
    eve.json.20261224-063000.gz, this repo's rotate script). The date
    is a date, never a rotation number.
    """
    m = _SURICATA_ARCHIVE_RE.match(p.name)
    if not m:
        return None
    base, rotation, date, tod, suffix = m.groups()
    if rotation is not None:
        try:
            ts = p.stat().st_mtime
        except OSError:
            ts = 0
        return base, int(rotation), ts
    try:
        dt = datetime.datetime.strptime(date + (tod or "000000"),
                                        "%Y%m%d%H%M%S")
        ts = dt.replace(tzinfo=datetime.timezone.utc).timestamp()
        # Same-second fallback archives order by their counter.
        ts += int(suffix or 0) / 1000.0
    except ValueError:
        return None
    return base, None, ts


def _suricata_expired():
    """Archives beyond retention, either naming scheme: numbered
    rotation >28, date archives beyond the newest 28 per log, or
    anything older than 7 days. Recent archives are never deleted."""
    now = time.time()
    infos = []
    for p in _suricata_archives():
        info = _suricata_archive_info(p)
        if info:
            infos.append((p,) + info)
    expired = []
    # Date-stamped: rank newest-first per base log.
    by_base = {}
    for p, base, rotation, ts in infos:
        if rotation is None:
            by_base.setdefault(base, []).append((p, ts))
    date_expired = set()
    for items in by_base.values():
        items.sort(key=lambda x: x[1], reverse=True)
        for p, _ts in items[SURICATA_KEEP_ROTATIONS:]:
            date_expired.add(p)
    for p, base, rotation, ts in infos:
        age_days = (now - ts) / 86400
        if age_days > SURICATA_KEEP_DAYS or p in date_expired or \
                (rotation is not None
                 and rotation > SURICATA_KEEP_ROTATIONS):
            expired.append(p)
    return expired


def _suricata_inv():
    # Only the expired archives Clean will actually delete. Rotating the
    # current logs also frees space, but the compressed copy stays, so
    # counting the full current size would promise bytes Clean cannot
    # free; that extra is reported as freed after the run, not promised.
    expired = _suricata_expired()
    return sum(_size(p) for p in expired), len(expired)


def _suricata_total():
    return sum(_size(p) for p in _suricata_files())


def _suricata_parse_rotated(out):
    """[(base, archive-name)] from rename output, strictly validated;
    None if any ROTATED line is malformed (never gzip a name we did
    not expect)."""
    rotated = []
    for line in (out or "").splitlines():
        if not line.startswith("ROTATED "):
            continue
        parts = line.split()
        if len(parts) != 3 or parts[1] not in SURICATA_BASES \
                or not _SURICATA_ROTATED_RE.match(parts[2]) \
                or not parts[2].startswith(parts[1] + "."):
            return None
        rotated.append((parts[1], parts[2]))
    return rotated


def _suricata_fresh_logs(bases, tries=5, delay=2.0):
    """True once fresh current logs exist in the container again --
    the proof reopen/restart worked. Until then Suricata may still
    be writing to the renamed inodes, so gzip must not run."""
    for i in range(tries):
        if i:
            time.sleep(delay)
        if not _container_running(SURICATA_CONTAINER):
            continue
        ok, _out = _run(["docker", "exec", SURICATA_CONTAINER, "sh", "-c",
                         "cd /var/log/suricata || exit 1; "
                         + _SURICATA_FRESH_SH, "sh"] + list(bases),
                        timeout=30)
        if ok:
            return True
    return False


def _suricata_reopen_verified(bases):
    """Reopen log files, restart only if that does not verifiably
    recreate fresh logs. Returns (ok, detail); ok is never assumed
    from a command merely exiting zero."""
    ok, _out = _run(["docker", "exec", SURICATA_CONTAINER,
                     "suricatasc", "-c", "reopen-log-files"], timeout=60)
    if ok and _suricata_fresh_logs(bases):
        return True, "reopen verified"
    ok, out = _run(["docker", "restart", SURICATA_CONTAINER], timeout=120)
    if not ok:
        return False, ("Suricata reopen failed and container restart "
                       "failed: " + (out or "docker restart error"))
    if _suricata_fresh_logs(bases, tries=15, delay=2.0):
        return True, "restart verified"
    return False, ("Suricata container restarted but fresh log files "
                   "were not recreated; refusing to compress rotated "
                   "logs the writer may still hold")


def _suricata_rotate_fallback():
    """Rotate current logs when the rotate script is absent (fresh
    install / replica). Returns (ok, how-or-error). Never fails merely
    because the script is missing, and never overwrites an existing
    archive or compresses a log the writer may still hold."""
    if _container_running(SURICATA_CONTAINER):
        # Writer is live: rename inside the container to unique
        # archive names, prove reopen/restart recreated fresh logs,
        # only then compress (gzip removes the renamed file, and
        # Suricata writes to that inode until reopened).
        ok, out = _run(["docker", "exec", SURICATA_CONTAINER, "sh", "-c",
                        "cd /var/log/suricata || exit 1; "
                        + _SURICATA_RENAME_SH], timeout=180)
        rotated = _suricata_parse_rotated(out)
        if rotated is None:
            return False, ("container log rotation returned unexpected "
                           "output; nothing compressed: " + out)
        if not rotated:
            if ok:
                return True, "no current Suricata logs to rotate"
            return False, out or "container log rotation failed"
        reopened, detail = _suricata_reopen_verified(
            [base for base, _name in rotated])
        if not reopened:
            return False, (detail + "; rotated logs left uncompressed: "
                           + ", ".join(n for _b, n in rotated))
        gz_ok, gz_out = _run(
            ["docker", "exec", SURICATA_CONTAINER, "sh", "-c",
             "cd /var/log/suricata || exit 1; " + _SURICATA_GZIP_SH,
             "sh"] + [name for _base, name in rotated], timeout=180)
        if not ok:
            return False, ("container log rotation failed partway "
                           "(rotated logs %s): %s"
                           % ("compressed" if gz_ok else
                              "left intact: " + gz_out, out))
        if not gz_ok:
            return False, gz_out or "compressing rotated Suricata logs failed"
        return True, "built-in fallback rotation (%s)" % detail
    # Container stopped/absent: nothing is writing, so rotating on the
    # host is safe. Archives end up root-owned; the container runs its
    # rotation as root, so later shifts/deletes still work.
    if not any((SURICATA_DIR / b).is_file() for b in SURICATA_BASES):
        return True, "no current Suricata logs to rotate"
    ok, out = _run(["sudo", "-n", "sh", "-c",
                    'cd "$1" || exit 1; ' + _SURICATA_RENAME_SH,
                    "sh", str(SURICATA_DIR)], timeout=180)
    rotated = _suricata_parse_rotated(out)
    if rotated is None:
        return False, ("host log rotation returned unexpected output; "
                       "nothing compressed: " + out)
    if not rotated:
        return False, out or "host log rotation failed"
    gz_ok, gz_out = _run(["sudo", "-n", "sh", "-c",
                          'cd "$1" || exit 1; shift; '
                          + _SURICATA_GZIP_SH,
                          "sh", str(SURICATA_DIR)]
                         + [name for _base, name in rotated], timeout=180)
    if not ok:
        return False, ("host log rotation failed partway (rotated logs "
                       "%s): %s"
                       % ("compressed" if gz_ok else
                          "left intact: " + gz_out, out))
    if not gz_ok:
        return False, gz_out or "compressing rotated Suricata logs failed"
    return True, "built-in fallback rotation on host (container absent/stopped)"


def _suricata_clean():
    if not SURICATA_DIR.exists():
        return True, "Suricata log directory not present; nothing to clean", 0
    before = _suricata_total()
    expired = _suricata_expired()
    if expired:
        # Host dir is owned by the container user; delete inside the
        # container, falling back to sudo on the host (exact allowlisted
        # archive paths only) when the container is not there.
        ok, out = _run(["docker", "exec", SURICATA_CONTAINER, "sh", "-c",
                        'cd /var/log/suricata && rm -f -- "$@"', "sh"]
                       + [p.name for p in expired], timeout=60)
        if not ok:
            ok, out = _run(["sudo", "-n", "rm", "-f", "--"]
                           + [str(p) for p in expired], timeout=60)
        if not ok:
            return (False,
                    "could not delete expired Suricata archives: " + out,
                    max(0, before - _suricata_total()))
    if SURICATA_ROTATE.is_file() and _container_running(SURICATA_CONTAINER):
        ok, out = _run(["bash", str(SURICATA_ROTATE)], timeout=180)
        if not ok:
            return (False, "Suricata rotate script failed: " + out,
                    max(0, before - _suricata_total()))
        how = "rotate script"
    else:
        # Script absent (or container down, when the script would only
        # mask the failure): use the fallback instead of failing.
        ok, how = _suricata_rotate_fallback()
        if not ok:
            return False, how, max(0, before - _suricata_total())
    kept = len(_suricata_archives())
    return (True,
            "%d expired archive(s) deleted; %d recent archive(s) kept "
            "(%d rotations / %d days); current logs rotated and "
            "compressed via %s"
            % (len(expired), kept, SURICATA_KEEP_ROTATIONS,
               SURICATA_KEEP_DAYS, how),
            max(0, before - _suricata_total()))


# --- Pi-hole logs ---------------------------------------------------------
# NEVER `pihole -f` here: upstream piholeLogFlush.sh truncates the log
# files AND posts action/flush/logs, which drops the last 24 hours of
# queries from FTL memory and from pihole-FTL.db. Cleanup must preserve
# query history, so it truncates only the log files (the same files and
# in-place method flush_log uses, as the pihole user) and never calls
# the flush API. The separate Imperial Command "Flush Pi-hole logs"
# admin action still runs pihole -f, with a confirm that says so.
PIHOLE_LOG_FILES = tuple(
    "/var/log/pihole/" + name + suffix
    for name in ("pihole.log", "FTL.log", "webserver.log")
    for suffix in ("", ".1"))


def _pihole_inv():
    # Every log file Clean truncates (incl. .1 rotations), nothing else:
    # not the FTL/gravity databases, whose history is preserved.
    ok, out = _run(["docker", "exec", "pihole", "sh", "-c",
                    'for f in "$@"; do if [ -f "$f" ]; then stat -c %s "$f"; fi; done',
                    "sh"] + list(PIHOLE_LOG_FILES), timeout=30)
    if not ok:
        return 0, 0
    sizes = [int(x) for x in out.split() if x.isdigit()]
    return sum(sizes), len(sizes)


def _pihole_clean():
    before, _ = _pihole_inv()
    ok, out = _run(["docker", "exec", "--user", "pihole", "pihole",
                    "sh", "-c",
                    'for f in "$@"; do [ -f "$f" ] || continue; '
                    'echo " " > "$f" && chmod 640 "$f" || exit 1; done',
                    "sh"] + list(PIHOLE_LOG_FILES), timeout=60)
    if not ok:
        _exists, inspect_out = _run(["docker", "inspect", "pihole"],
                                    timeout=30)
        if "no such" in inspect_out.lower():
            return True, "Pi-hole container not present; nothing to clean", 0
        return False, out or "Pi-hole log truncation failed", 0
    after, _ = _pihole_inv()
    return (True,
            "Pi-hole log files truncated; query history preserved "
            "(FTL database incl. last 24 hours and gravity untouched; "
            "no pihole -f flush run)",
            max(0, before - after))


# --- Journal + rotated system logs ---------------------------------------
def _journal_inv():
    ok, out = _run(["journalctl", "--disk-usage"], timeout=30)
    m = re.search(r"take up ([\d.]+)\s*([KMGT])?B?", out)
    size = int(float(m.group(1)) * {"K": 1000, "M": 1000**2, "G": 1000**3, "T": 1000**4}.get(m.group(2), 1)) if m else _size(Path("/var/log/journal"))
    rotated = [p for p in Path("/var/log").rglob("*")
               if p.is_file() and (p.name.endswith(".gz") or p.name.endswith(".1") or p.name.endswith(".old"))
               and "journal" not in p.parts]
    # Clean vacuums to 50 MB, so only the excess is reclaimable;
    # counting the whole journal promised bytes Clean would never free.
    return max(0, size - 50_000_000) + sum(_size(p) for p in rotated), len(rotated)


def _journal_clean():
    before, _ = _journal_inv()
    ok, out = _run(["sudo", "-n", "journalctl", "--vacuum-size=50M"], timeout=120)
    _run(["sudo", "-n", "find", "/var/log", "-type", "f", "(", "-name", "*.gz",
          "-o", "-name", "*.1", "-o", "-name", "*.old", ")", "-not", "-path",
          "/var/log/journal/*", "-delete"], timeout=60)
    after, _ = _journal_inv()
    return ok, (out.splitlines()[-1] if out else "journal vacuumed to 50 MB"), max(0, before - after)


# --- APT cache ------------------------------------------------------------
APT_DIR = Path("/var/cache/apt")


def _apt_inv():
    return _size(APT_DIR), _count_files(APT_DIR)


def _apt_clean():
    before, _ = _apt_inv()
    ok, out = _run(["sudo", "-n", "apt-get", "clean"], timeout=120)
    _run(["sudo", "-n", "rm", "-f", "/var/cache/apt/pkgcache.bin",
          "/var/cache/apt/srcpkgcache.bin"], timeout=30)
    after, _ = _apt_inv()
    return ok, out or "package cache cleared (lists kept; apt update regenerates)", max(0, before - after)


# --- Docker ---------------------------------------------------------------
def _docker_inv():
    # Only what _docker_clean will actually remove: unused dangling images
    # (NOT tagged rollback pins, NOT in-use untagged Fing) + all build cache.
    # docker system df "Reclaimable" counts tagged unused images we preserve,
    # which made Clean appear broken (promised GB, freed 0).
    _ok, used = _run(["docker", "ps", "-aq"], timeout=30)
    used_ids = set()
    for cid in [x.strip() for x in used.splitlines() if x.strip()]:
        _o, img = _run(["docker", "inspect", "-f", "{{.Image}}", cid], timeout=30)
        if img.strip():
            used_ids.add(img.strip())
            used_ids.add(img.strip().replace("sha256:", "")[:12])
    _ok, dangling = _run(["docker", "images", "-f", "dangling=true", "-q"], timeout=30)
    reclaim = 0
    count = 0
    for iid in [x.strip() for x in dangling.splitlines() if x.strip()]:
        if iid in used_ids or any(u.startswith(iid) for u in used_ids):
            continue
        _o, sz = _run(["docker", "image", "inspect", "-f", "{{.Size}}", iid], timeout=30)
        try:
            reclaim += int(sz.strip())
        except Exception:
            pass
        count += 1
    _ok, stopped = _run(["docker", "ps", "-aq", "-f", "status=exited",
                         "-f", "status=created", "-f", "status=dead"], timeout=30)
    count += len([x for x in stopped.splitlines() if x.strip()])
    _ok, bdu = _run(["docker", "builder", "du"], timeout=60)
    m = re.search(r"Reclaimable:\s*([\d.]+\s*[KMGT]?B)", bdu)
    if m:
        reclaim += _parse_bytes(m.group(1).replace(" ", ""))
        cache_items = len([l for l in bdu.splitlines() if "\ttrue\t" in l or " true " in l])
        count += cache_items
    return reclaim, count


def _docker_clean():
    before, _ = _docker_inv()
    msgs = []
    ok_all = True
    # Dangling (untagged, unused) images only: `docker image prune`
    # without -a never touches tagged rollback pins or in-use images.
    # Builder needs --all: plain prune only removes dangling cache and
    # reclaimed 0B here while 714MB of cache sat reclaimable.
    for cmd in (["docker", "container", "prune", "-f"],
                ["docker", "image", "prune", "-f"],
                ["docker", "builder", "prune", "--all", "-f"]):
        ok, out = _run(cmd, timeout=300)
        ok_all = ok_all and ok
        tail = [l for l in out.splitlines() if "reclaimed" in l.lower() or "deleted" in l.lower() or l.startswith("Total:")]
        msgs.append(tail[-1] if tail else (out.splitlines()[-1] if out else cmd[1] + " prune done"))
    after, _ = _docker_inv()
    return ok_all, "; ".join(msgs) + " — tagged rollback images and volumes untouched", max(0, before - after)


# --- Container JSON logs --------------------------------------------------
def _container_logs_inv():
    ok, out = _run(["sudo", "-n", "sh", "-c",
                    "find /var/lib/docker/containers -name '*-json.log' -printf '%s\\n' 2>/dev/null"],
                   timeout=30)
    sizes = [int(x) for x in out.split() if x.isdigit()]
    return sum(sizes), len(sizes)


def _container_logs_clean():
    before, _ = _container_logs_inv()
    ok, out = _run(["sudo", "-n", "sh", "-c",
                    "find /var/lib/docker/containers -name '*-json.log' -exec truncate -s 0 {} +"],
                   timeout=60)
    after, _ = _container_logs_inv()
    return ok, out or "container JSON logs truncated", max(0, before - after)


# --- Bridge backups -------------------------------------------------------
def _bridge_bak_files():
    groups = {}
    for p in HERE.glob("*.bak-*"):
        if p.is_file():
            groups.setdefault(p.name.split(".bak-")[0], []).append(p)
    deletable = []
    for files in groups.values():
        files.sort(key=lambda p: p.stat().st_mtime, reverse=True)
        deletable.extend(files[1:])  # newest backup per file is preserved
    return deletable


def _bridge_bak_inv():
    files = _bridge_bak_files()
    return sum(_size(p) for p in files), len(files)


def _bridge_bak_clean():
    files = _bridge_bak_files()
    freed = sum(_size(p) for p in files)
    for p in files:
        p.unlink(missing_ok=True)
    return True, "%d old Bridge backups deleted; newest per file kept" % len(files), freed


# --- Bridge logs & caches -------------------------------------------------
BRIDGE_LOGS = ["app.log", "cast-volume.log", "eye-cleanup.log"]
# versions_cache.json, local_images_manifest.json and
# image_scan_summary.json are deliberately NOT deletable here: they
# carry the security-update / CVE-scan state the daily audit reads,
# and deleting them would turn a known state into an unknown one.
BRIDGE_CACHE_FILES = ["announce-upload.webm", "announce.webm"]


def _bridge_cache_inv():
    items = [HERE / n for n in BRIDGE_LOGS + BRIDGE_CACHE_FILES] + [HERE / "__pycache__"]
    items = [p for p in items if p.exists()]
    return sum(_size(p) for p in items), len(items)


def _bridge_cache_clean():
    before, _ = _bridge_cache_inv()
    for n in BRIDGE_LOGS:
        p = HERE / n
        if p.exists():
            p.open("w").close()
    for n in BRIDGE_CACHE_FILES:
        (HERE / n).unlink(missing_ok=True)
    shutil.rmtree(HERE / "__pycache__", ignore_errors=True)
    after, _ = _bridge_cache_inv()
    return True, "Bridge logs emptied; announce temp and __pycache__ removed (versions/monitoring state preserved)", max(0, before - after)


# --- Netscan logs ---------------------------------------------------------
NETSCAN = HOME / "netscan"


def _netscan_inv():
    logs = [p for p in NETSCAN.glob("*.log") if p.is_file()] if NETSCAN.exists() else []
    old = [p for d in ("scans", "diffs") for p in (NETSCAN / d).glob("*")
           if p.is_file() and time.time() - p.stat().st_mtime > 30 * 86400]
    items = logs + old
    return sum(_size(p) for p in items), len(items)


def _netscan_clean():
    before, _ = _netscan_inv()
    for p in NETSCAN.glob("*.log"):
        if p.is_file():
            p.open("w").close()
    for d in ("scans", "diffs"):
        for p in (NETSCAN / d).glob("*"):
            if p.is_file() and time.time() - p.stat().st_mtime > 30 * 86400:
                p.unlink(missing_ok=True)
    after, _ = _netscan_inv()
    return True, "netscan logs emptied; scan history older than 30 days removed", max(0, before - after)


# --- /tmp -----------------------------------------------------------------
TMP_KEEP_PREFIXES = ("systemd-private-", ".X11-unix", ".ICE-unix", ".XIM-unix",
                     ".font-unix", "snap-private", "ssh-", "tmux-", ".ssh")


def _mountpoints():
    mounts = set()
    try:
        with open("/proc/self/mounts") as fh:
            for line in fh:
                parts = line.split()
                if len(parts) >= 2:
                    mounts.add(re.sub(r"\\([0-7]{3})",
                                      lambda m: chr(int(m.group(1), 8)),
                                      parts[1]))
    except OSError:
        pass
    return mounts


def _tmp_keep_reason(p, cutoff, base_dev, mounts=None):
    """Why a /tmp entry must be kept, or None if it may be removed.

    Walks the whole tree (never following symlinks): a live socket at
    ANY depth, any entry modified at/after the cutoff (a directory's
    own mtime does not move when a file inside it is written), a
    nested mount/st_dev crossing, or an unreadable entry all keep the
    whole top-level item. Cleanup runs sudo rm -rf, so unknown or
    recently used contents are never proof an item is stale.
    """
    import stat as _stat
    if mounts is None:
        mounts = _mountpoints()
    try:
        st = p.lstat()
    except OSError:
        return "unreadable"
    if _stat.S_ISSOCK(st.st_mode):
        return "live socket"
    if cutoff is not None and st.st_mtime >= cutoff:
        return "recently modified"
    if not _stat.S_ISDIR(st.st_mode):
        return None  # old file/symlink/fifo: unlink itself only
    if st.st_dev != base_dev or str(p) in mounts:
        return "mountpoint"
    stack = [p]
    while stack:
        cur = stack.pop()
        try:
            children = list(cur.iterdir())
        except OSError:
            return "unreadable"
        for child in children:
            try:
                cst = child.lstat()
            except OSError:
                return "unreadable"
            if _stat.S_ISSOCK(cst.st_mode):
                return "live socket"
            if cutoff is not None and cst.st_mtime >= cutoff:
                return "recently modified"
            if _stat.S_ISDIR(cst.st_mode):
                if cst.st_dev != base_dev or str(child) in mounts:
                    return "mountpoint"
                stack.append(child)
    return None


def _tmp_is_live_socket_dir(p):
    try:
        return _tmp_keep_reason(p, None, p.lstat().st_dev) == "live socket"
    except OSError:
        return True


def _tmp_items():
    items = []
    cutoff = time.time() - 6 * 3600
    base = Path("/tmp")
    mounts = _mountpoints()
    try:
        base_dev = base.lstat().st_dev
        entries = list(base.iterdir())
    except OSError:
        return items
    for p in entries:
        if p.name.startswith(TMP_KEEP_PREFIXES):
            continue
        if _tmp_keep_reason(p, cutoff, base_dev, mounts) is None:
            items.append(p)
    return items


def _tmp_inv():
    items = _tmp_items()
    return sum(_size(p) for p in items), len(items)


def _tmp_clean():
    items = _tmp_items()
    removed = 0
    freed = 0
    failed = 0
    cutoff = time.time() - 6 * 3600
    mounts = _mountpoints()
    try:
        base_dev = Path("/tmp").lstat().st_dev
    except OSError:
        return False, "temp cleanup could not inspect /tmp", 0
    for p in items:
        # Re-check at delete time: it may have become live/recent.
        if p.parent != Path("/tmp") or p.name.startswith(TMP_KEEP_PREFIXES) \
                or _tmp_keep_reason(p, cutoff, base_dev, mounts) is not None:
            continue
        size = _size(p)
        ok, _out = _run(["sudo", "-n", "rm", "-rf", "--", str(p)], timeout=120)
        if ok and not p.exists():
            removed += 1
            freed += size
        else:
            failed += 1
    msg = ("%d temp items older than 6 hours removed "
           "(system sockets/private dirs kept)" % removed)
    if failed:
        msg += "; %d could not be removed" % failed
    return failed == 0, msg, freed


# --- User cache -----------------------------------------------------------
USER_CACHE = HOME / ".cache"


def _user_cache_inv():
    return _size(USER_CACHE), _count_files(USER_CACHE)


def _user_cache_clean():
    before, _ = _user_cache_inv()
    for p in list(USER_CACHE.iterdir()) if USER_CACHE.exists() else []:
        if p.is_dir() and not p.is_symlink():
            shutil.rmtree(p, ignore_errors=True)
        else:
            p.unlink(missing_ok=True)
    after, _ = _user_cache_inv()
    return True, "user cache cleared (browser/pip caches regenerate)", max(0, before - after)


CATEGORIES = [
    ("suricata", "Suricata logs", "Deletes only archives beyond 28 rotations / 7 days (size shown); recent archives kept. Current logs also rotated + compressed, freeing extra space not counted in the size shown", _suricata_inv, _suricata_clean),
    ("docker", "Docker dangling images & build cache", "Untagged unused images, stopped containers, build cache. Tagged rollback pins and volumes kept", _docker_inv, _docker_clean),
    ("journal", "System journal & rotated logs", "Journal vacuumed to 50 MB; rotated /var/log archives deleted", _journal_inv, _journal_clean),
    ("pihole_logs", "Pi-hole log files", "Truncates pihole.log, FTL.log and webserver.log (+ .1 rotations) only; query history in the FTL database, including the last 24 hours, and gravity are untouched", _pihole_inv, _pihole_clean),
    ("apt_cache", "APT package cache", "Downloaded package cache cleared; package lists kept", _apt_inv, _apt_clean),
    ("tmp", "Temp files", "Items in /tmp older than 6 hours; system sockets/private dirs kept", _tmp_inv, _tmp_clean),
    ("user_cache", "User cache", "~/.cache contents (browser, pip); regenerates", _user_cache_inv, _user_cache_clean),
    ("bridge_backups", "Old Bridge backups", ".bak files except the newest backup of each file", _bridge_bak_inv, _bridge_bak_clean),
    ("bridge_cache", "Bridge logs & caches", "app/cast/eye logs, versions cache, announce temp, __pycache__", _bridge_cache_inv, _bridge_cache_clean),
    ("container_logs", "Container JSON logs", "Docker container log files truncated", _container_logs_inv, _container_logs_clean),
    ("netscan", "Netscan logs", "Log files emptied; scan history older than 30 days removed", _netscan_inv, _netscan_clean),
]
_BY_ID = {c[0]: c for c in CATEGORIES}

EXCLUDED = [
    "Tagged Docker images (rollback pins) and all Docker volumes",
    "Pi-hole gravity.db / gravity_old.db, pihole-FTL.db (incl. last-24h query history) and config",
    "Recent Suricata archives (newest 28 rotations / 7 days)",
    "Bridge auth, CA/certs, local_config.json, model assets (Eye/Ollama), announce.mp3",
    "Newest Bridge backup per file; repo and manual backups",
    "Prometheus/Grafana/ntopng data, Fing data",
]


def inventory():
    cats = []
    total = 0
    for cid, label, desc, inv, _clean in CATEGORIES:
        try:
            size, count = inv()
        except Exception:
            size, count = 0, 0
        total += size
        cats.append({"id": cid, "label": label, "desc": desc,
                     "bytes": size, "count": count})
    return {"ok": True, "categories": cats, "total_bytes": total,
            "excluded": EXCLUDED}


def clean(category, dry_run=False):
    """category: an id from CATEGORIES, or 'all'. Returns result dict."""
    if category != "all" and category not in _BY_ID:
        return {"ok": False, "error": "unknown category"}
    if dry_run:
        inv = inventory()
        if category == "all":
            return {"ok": True, "dry_run": True, "would_free_bytes": inv["total_bytes"],
                    "categories": inv["categories"]}
        c = next(x for x in inv["categories"] if x["id"] == category)
        return {"ok": True, "dry_run": True, "would_free_bytes": c["bytes"],
                "categories": [c]}
    if not _LOCK.acquire(blocking=False):
        return {"ok": False, "error": "a cleanup is already running"}
    try:
        ids = [c[0] for c in CATEGORIES] if category == "all" else [category]
        results = []
        freed_total = 0
        for cid in ids:
            _id, label, _desc, _inv, fn = _BY_ID[cid]
            try:
                ok, msg, freed = fn()
            except Exception as e:
                ok, msg, freed = False, str(e), 0
            freed_total += freed
            results.append({"id": cid, "label": label, "ok": ok,
                            "message": str(msg)[-500:], "freed_bytes": freed})
        return {"ok": all(r["ok"] for r in results), "results": results,
                "freed_bytes": freed_total, "inventory": inventory()}
    finally:
        _LOCK.release()
