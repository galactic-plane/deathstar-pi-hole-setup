"""Deterministic cleanup categories for the Bridge Overview tab.

Allowlist only: category ids map to fixed functions here; no request
text ever reaches a shell. Preserved by design: tagged Docker images
(rollback pins), volumes, Pi-hole gravity/FTL databases and config,
Bridge auth/CA/local config, model assets, current announce.mp3,
newest Bridge backup per file, repo/manual backups.
"""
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


def _suricata_inv():
    files = [p for p in SURICATA_DIR.glob("*") if p.is_file()] if SURICATA_DIR.exists() else []
    return sum(_size(p) for p in files), len(files)


def _suricata_clean():
    before, _ = _suricata_inv()
    # Delete rotated archives inside the container (host dir is owned by
    # the container user), then rotate+compress the current logs with the
    # existing tested script so recent events survive compressed.
    ok, out = _run(["docker", "exec", "internet-monitoring-suricata-1", "sh", "-c",
                    "cd /var/log/suricata && rm -f ./*.gz"], timeout=60)
    if not ok:
        return False, out
    ok, out = _run(["bash", str(SURICATA_ROTATE)], timeout=180)
    after, _ = _suricata_inv()
    return ok, "archives deleted; current logs rotated and compressed (%s)" % (out or "ok"), max(0, before - after)


# --- Pi-hole logs ---------------------------------------------------------
def _pihole_inv():
    ok, out = _run(["docker", "exec", "pihole", "sh", "-c",
                    "stat -c %s /var/log/pihole/pihole.log 2>/dev/null || echo 0"], timeout=30)
    try:
        return int(out.strip().splitlines()[-1]), 1
    except Exception:
        return 0, 0


def _pihole_clean():
    before, _ = _pihole_inv()
    ok, out = _run(["docker", "exec", "pihole", "pihole", "-f"], timeout=60)
    after, _ = _pihole_inv()
    return ok, out or "recent query log flushed; long-term FTL database untouched", max(0, before - after)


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
BRIDGE_CACHE_FILES = ["versions_cache.json", "announce-upload.webm", "announce.webm"]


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
    return True, "Bridge logs emptied; versions cache, announce temp and __pycache__ removed", max(0, before - after)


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
                     ".font-unix", "snap-private")


def _tmp_items():
    items = []
    cutoff = time.time() - 6 * 3600
    for p in Path("/tmp").iterdir():
        if p.name.startswith(TMP_KEEP_PREFIXES):
            continue
        try:
            if p.lstat().st_mtime < cutoff:
                items.append(p)
        except OSError:
            pass
    return items


def _tmp_inv():
    items = _tmp_items()
    return sum(_size(p) for p in items), len(items)


def _tmp_clean():
    items = _tmp_items()
    freed = sum(_size(p) for p in items)
    removed = 0
    for p in items:
        # Re-validate: direct child of /tmp, not a kept prefix, still old.
        if p.parent != Path("/tmp") or p.name.startswith(TMP_KEEP_PREFIXES):
            continue
        ok, _out = _run(["sudo", "-n", "rm", "-rf", "--", str(p)], timeout=120)
        removed += 1 if ok else 0
    return True, "%d temp items older than 6 hours removed (system sockets/private dirs kept)" % removed, freed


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
    ("suricata", "Suricata logs", "Rotated archives deleted; current logs rotated + compressed", _suricata_inv, _suricata_clean),
    ("docker", "Docker dangling images & build cache", "Untagged unused images, stopped containers, build cache. Tagged rollback pins and volumes kept", _docker_inv, _docker_clean),
    ("journal", "System journal & rotated logs", "Journal vacuumed to 50 MB; rotated /var/log archives deleted", _journal_inv, _journal_clean),
    ("pihole_logs", "Pi-hole recent query log", "Flushes pihole.log only; gravity and long-term FTL database untouched", _pihole_inv, _pihole_clean),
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
    "Pi-hole gravity.db / gravity_old.db, pihole-FTL.db and config",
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
