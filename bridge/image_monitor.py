#!/usr/bin/env python3
"""Local-image security monitoring for deathstar.core.

Modes:
  manifest  refresh local_images_manifest.json (docker inspect + upstream)
  daily     manifest + Grype DB update + rescan existing SBOMs
            (generates an SBOM only when the image ID is new/missing)
  weekly    manifest + fresh Syft SBOM for every image + Grype rescan

Read-only toward Docker: never pulls, builds, restarts or removes
anything of Daniel's. Sole exception: for a label-less ntopng image
it creates a never-started temp container, copies the dpkg status
file out of it, and removes that temp container (nothing in the
image is ever executed).
Runs sequential, nice/ionice/taskset-capped by the cron line and by
GOMAXPROCS=2 here, so Pi-hole/Unbound DNS keeps the CPU it needs.
Outputs (atomic):
  ~/network-dashboard/local_images_manifest.json
  ~/network-dashboard/image_scan_summary.json
  ~/image-scan/sbom/<slug>-<shortid>.json   (Syft JSON)
  ~/image-scan/db, ~/image-scan/cache       (Grype DB / caches)
"""
import fcntl
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import time
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

HOME = Path.home()
DASH = HOME / "network-dashboard"
SCAN = HOME / "image-scan"
BIN = SCAN / "bin"
MANIFEST = DASH / "local_images_manifest.json"
SUMMARY = DASH / "image_scan_summary.json"
STALE_SECONDS = 48 * 3600          # daily scan; >48h old = unknown, not OK
PINNED_AGE_WARN_DAYS = 90
ENV = {**os.environ,
       "GRYPE_DB_CACHE_DIR": str(SCAN / "db"),
       "GRYPE_CHECK_FOR_APP_UPDATE": "false",
       "SYFT_CHECK_FOR_APP_UPDATE": "false",
       "XDG_CACHE_HOME": str(SCAN / "cache"),
       "GOMAXPROCS": "2", "HOME": str(HOME)}
LOW = []
for _c in (["nice", "-n", "19"], ["ionice", "-c", "3"],
           ["taskset", "-c", "0-1"]):
    if subprocess.run(["which", _c[0]], capture_output=True).returncode == 0:
        LOW += _c


def log(msg):
    print("[%s] %s" % (datetime.now().strftime("%F %T"), msg), flush=True)


def run(cmd, timeout=600):
    return subprocess.run(cmd, capture_output=True, text=True,
                          timeout=timeout, env=ENV)


class InventoryError(RuntimeError):
    """Docker inventory could not be proven; never write an all-clear."""


def docker_json(args, required=False):
    r = run(["docker"] + args, timeout=60)
    if r.returncode != 0 or not r.stdout.strip():
        if required:
            raise InventoryError(
                "docker %s failed (rc=%s): %s" % (
                    " ".join(args[:2]), r.returncode,
                    (r.stderr or r.stdout or "").strip()[-300:]))
        return []
    try:
        return json.loads(r.stdout)
    except ValueError:
        if required:
            raise InventoryError("docker %s returned invalid JSON"
                                 % " ".join(args[:2]))
        return []


def http_text(url, timeout=15):
    req = urllib.request.Request(url, headers={"User-Agent": "deathstar-image-monitor/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read().decode("utf-8", "replace")


def http_json(url, timeout=15):
    return json.loads(http_text(url, timeout))


def parse_ts(s):
    if not s:
        return None
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def slug(s):
    return re.sub(r"[^A-Za-z0-9_.-]+", "-", s).strip("-")[:80] or "image"


def split_ref(ref):
    """(repo, tag, pinned_digest) for an image reference."""
    pinned = None
    if "@" in ref:
        ref, pinned = ref.split("@", 1)
    last = ref.rsplit("/", 1)[-1]
    if ":" in last:
        repo, tag = ref.rsplit(":", 1)
    else:
        repo, tag = ref, "latest"
    return repo, tag, pinned


# ---------------------------------------------------------------- inventory
KNOWN = {
    "ntopng-arm64": dict(
        kind="local-build",
        source="local build: ~/internet-monitoring/ntopng/Dockerfile from "
               "packages.ntop.org trixie_pi .debs on debian:trixie-slim",
        exposure="host network, web UI 127.0.0.1:3000, NET_ADMIN+NET_RAW"),
    "fing/fing-agent": dict(
        kind="upstream-latest",
        source="Docker Hub fing/fing-agent:latest (proprietary; OCI version "
               "label 22.04 is the Ubuntu base, not the Fing version)",
        exposure="host network (LAN device discovery)"),
    "fing-agent-patched": dict(
        kind="local-build",
        source="local derivative (rebuilt 2026-12-30): FROM fing/fing-agent "
               "v1.2.0 pinned sha256:5b9844651285ab58e5d2885a2ba87f2183"
               "b0abb95e2c5cdd7f30a60743d8eef3 + apt-get update/upgrade "
               "(Ubuntu 22.04 packages) + rm "
               "/usr/local/FingAgent/bin/ndt7-client (M-Lab speed test "
               "only; discovery unaffected). Rebuild when the "
               "fing/fing-agent:latest reference drifts or apt fixes "
               "land; apt upgrade is date-dependent, tag carries the "
               "build date. Rollback: "
               "fing-agent-patched:candidate-20261226-ndt7removed (previous build) "
               "and fing-agent-rollback:20261226-prepatch. Residual risk "
               "outside the SBOM: bundled OpenSSL 1.0.2l "
               "(libssl/libcrypto.so.1.0.0 in FingAgent/lib, loaded "
               "via LD_LIBRARY_PATH) is EOL and unscanned -- 0 "
               "fixable does not mean clean",
        exposure="host network (LAN device discovery), NET_ADMIN, "
                 "local API 49090, UPnP 44444, SSDP/mDNS"),
    "fing-agent-rollback": dict(
        kind="local-rollback",
        source="rollback copy of the pre-derivative Fing image "
               "(layers identical to fing/fing-agent:latest on disk), "
               "kept on the Pi only; not a registry repository",
        exposure="not run; rollback only"),
    "deathstar/speedtest-exporter": dict(
        kind="local-build",
        source="local build: ~/internet-monitoring/speedtest-exporter/Dockerfile "
               "(tzockt v2.1.2 code on python:3.15.3-alpine, Alpine 3.25.1)",
        exposure="back-tier only, expose 9798, no published port"),
    "deathstar/nmap": dict(
        kind="local-build",
        source="local build: ~/netscan/nmap/Dockerfile (nmap 7.993 source, "
               "errno patch, Alpine 3.25.1), run by ~/netscan/nightly-scan.sh "
               "(cron 03:00, --rm, host network)",
        exposure="ephemeral nightly, host network, SYN scan of LAN"),
    "debian": dict(
        kind="base-image",
        source="Docker Hub library/debian:trixie-slim (ntopng base, digest-pinned in Dockerfile)",
        exposure="not run directly; base layer of ntopng-arm64"),
}


def inventory():
    """Entries for running containers, cron images, and every image on disk."""
    # Fail loud: Docker down/empty must not become a fresh empty
    # manifest+summary that reads as "no findings" (same rule as
    # versions_tab._containers). main() preserves the previous
    # reports and marks them with inventory_error instead.
    ps = run(["docker", "ps", "-aq"], 30)
    if ps.returncode != 0:
        raise InventoryError("docker ps failed (rc=%s): %s" % (
            ps.returncode, (ps.stderr or ps.stdout or "").strip()[-300:]))
    container_ids = ps.stdout.split()
    if not container_ids:
        raise InventoryError("docker ps returned no containers; "
                             "inventory is unknown, not empty-and-clear")
    containers = docker_json(["inspect"] + container_ids, required=True)
    if len(containers) != len(container_ids):
        raise InventoryError("docker inspect returned %d of %d containers"
                             % (len(containers), len(container_ids)))
    img_ls = run(["docker", "images", "-q", "--no-trunc"], 30)
    if img_ls.returncode != 0:
        raise InventoryError("docker images failed (rc=%s): %s" % (
            img_ls.returncode,
            (img_ls.stderr or img_ls.stdout or "").strip()[-300:]))
    all_ids = img_ls.stdout.split()
    if not all_ids:
        raise InventoryError("docker images returned no images; "
                             "inventory is unknown, not empty-and-clear")
    images = {im["Id"]: im for im in
              docker_json(["image", "inspect"] + all_ids, required=True)}
    if not set(all_ids) <= set(images):
        raise InventoryError("docker image inspect missed %d image(s)"
                             % len(set(all_ids) - set(images)))
    # Cron/ephemeral images referenced from netscan scripts.
    cron_refs = set()
    for p in list((HOME / "netscan").glob("*.sh")):
        text = p.read_text(errors="replace")
        for m in re.finditer(r"docker\s+run\b.*?\s([a-z0-9][\w./-]*:[\w.-]+)\s*(?:\\|\n)",
                             text, re.S):
            cron_refs.add(m.group(1))
    entries, seen = [], set()

    def add(image_id, ref, role, container=None, extra=None):
        im = images.get(image_id)
        if im is None:
            got = docker_json(["image", "inspect", image_id])
            if not got:
                return None
            im = got[0]
            images[image_id] = im
        repo, tag, pinned = split_ref(ref)
        labels = (im.get("Config") or {}).get("Labels") or {}
        created = parse_ts(im.get("Created"))
        age_days = int((time.time() - created) / 86400) if created else None
        known = KNOWN.get(repo, {})
        key = "%s|%s" % (role, container or ref)
        if key in seen:
            return None
        seen.add(key)
        tags = im.get("RepoTags") or []
        digests = im.get("RepoDigests") or []
        # Rollback: another on-disk image of the same repo, preferring
        # an explicit *-rollback* tag. The Fing derivative's rollback
        # lives under its own repo (fing-agent-rollback), so that
        # pairing is named explicitly.
        rollback_repos = {repo}
        if repo == "fing-agent-patched":
            rollback_repos.add("fing-agent-rollback")
        rollbacks = [t for other in images.values() if other["Id"] != image_id
                     for t in (other.get("RepoTags") or [])
                     if split_ref(t)[0] in rollback_repos
                     and "rollback" in t]
        e = {
            "key": key, "name": container or ref, "container": container,
            "ref": ref, "repo": repo, "tag": tag, "pinned_digest": pinned,
            "image_id": image_id, "repo_tags": tags, "repo_digests": digests,
            "role": role,
            "kind": known.get("kind") or ("digest-pinned" if pinned else
                    "local-build" if not digests else "upstream"),
            "source": known.get("source") or labels.get(
                "org.opencontainers.image.source") or ("Docker Hub " + repo),
            "version_label": labels.get("org.opencontainers.image.version"),
            "labels": {k: v for k, v in labels.items()
                       if k.startswith(("com.deathstar.", "local.",
                                        "org.opencontainers.image."))},
            "base": labels.get("org.opencontainers.image.base.name"),
            "base_digest": labels.get("org.opencontainers.image.base.digest"),
            "created": im.get("Created"), "age_days": age_days,
            "size_bytes": im.get("Size"),
            "layers": (im.get("RootFS") or {}).get("Layers") or [],
            "exposure": known.get("exposure") or "",
            "rollback": rollbacks[0] if rollbacks else None,
            "upstream": {"state": "unknown", "detail": "not checked yet"},
            "warnings": [],
        }
        if extra:
            e.update(extra)
        if pinned and age_days is not None and age_days > PINNED_AGE_WARN_DAYS:
            e["warnings"].append(
                "digest-pinned image is %d days old (>%d): pinned does not "
                "mean current; check upstream/EOL" % (age_days, PINNED_AGE_WARN_DAYS))
        elif age_days is not None and age_days > PINNED_AGE_WARN_DAYS and role in ("running", "cron"):
            e["warnings"].append("running/cron image is %d days old (>%d)"
                                 % (age_days, PINNED_AGE_WARN_DAYS))
        entries.append(e)
        return e

    for c in containers:
        name = c["Name"].lstrip("/")
        host = c.get("HostConfig") or {}
        ports = sorted((c.get("NetworkSettings") or {}).get("Ports") or {})
        extra = {"status": (c.get("State") or {}).get("Status"),
                 "network_mode": host.get("NetworkMode"),
                 "ports": ports, "cap_add": host.get("CapAdd") or []}
        e = add(c["Image"], c["Config"]["Image"], "running", name, extra)
        if e and not e["exposure"]:
            e["exposure"] = "network=%s ports=%s" % (
                extra["network_mode"], ",".join(ports) or "none published")
    # Cron images (nmap): resolve ref -> image on disk.
    for ref in sorted(cron_refs):
        got = docker_json(["image", "inspect", ref])
        if got:
            images[got[0]["Id"]] = got[0]
            add(got[0]["Id"], ref, "cron")
        else:
            entries.append({"key": "cron|" + ref, "name": ref, "container": None,
                            "ref": ref, "repo": split_ref(ref)[0],
                            "tag": split_ref(ref)[1], "role": "cron",
                            "kind": "cron-ephemeral", "image_id": None,
                            "source": KNOWN.get(split_ref(ref)[0], {}).get("source", ""),
                            "exposure": KNOWN.get(split_ref(ref)[0], {}).get("exposure", ""),
                            "created": None, "age_days": None, "rollback": None,
                            "upstream": {"state": "unknown",
                                         "detail": "cron image not present on disk"},
                            "warnings": ["cron image missing from disk"]})
    # Everything else on disk: local builds, bases, rollbacks, unused.
    running_ids = {c["Image"] for c in containers}
    for im in images.values():
        if im["Id"] in running_ids:
            continue
        for t in (im.get("RepoTags") or ["<untagged>"]):
            if "@sha256:" in t:
                continue
            repo = split_ref(t)[0]
            if any(e["image_id"] == im["Id"] and e["role"] == "cron" for e in entries):
                continue
            role = ("rollback" if "rollback" in t else
                    "base" if repo == "debian" else
                    "reference" if t == "fing/fing-agent:latest" else
                    "local" if repo == "ntopng-arm64" else "unused")
            add(im["Id"], t, role)
    running = [e for e in entries if e["role"] == "running"]
    if len(running) != len(containers):
        raise InventoryError(
            "inventory built %d running entries for %d containers; "
            "refusing to publish a partial inventory"
            % (len(running), len(containers)))
    return entries


# ---------------------------------------------------------------- upstream
def hub_digest(repo, tag):
    hub_repo = repo if "/" in repo else "library/" + repo
    d = http_json("https://hub.docker.com/v2/repositories/%s/tags/%s"
                  % (hub_repo, urllib.parse.quote(tag, safe="")))
    return d.get("digest"), d.get("last_updated")


def check_upstream(entries, prev):
    prev_by_key = {e.get("key"): e for e in (prev or {}).get("entries", [])}
    for e in entries:
        repo, tag = e["repo"], e["tag"]
        old = prev_by_key.get(e["key"]) or {}
        old_up = old.get("upstream") or {}
        try:
            if "rollback" in tag or "rollback" in repo:
                # Fing's rollback lives under its own repo
                # (fing-agent-rollback:20261226-prepatch), so the
                # tag alone does not carry the word.
                e["upstream"] = {"state": "local-rollback",
                                 "detail": "rollback image kept on the Pi; not a registry tag",
                                 "checked_at": time.time()}
            elif repo == "ntopng-arm64":
                e["upstream"] = ntop_upstream(e, old_up)
            elif repo == "fing/fing-agent":
                e["upstream"] = fing_upstream(e, entries)
            elif repo == "fing-agent-patched" and not (
                    str((e.get("labels") or {}).get(
                        "local.candidate") or "").startswith(
                            "fing-apt-patched")
                    and (e.get("labels") or {}).get("local.base")):
                # Derivative identity is the repo name PLUS its
                # local.* build labels (B-037, same check as
                # versions_tab's FingAgent row). Without them an
                # unlabelled image is unknown, never assumed local
                # just because the repo name is in KNOWN (B-039).
                e["upstream"] = {
                    "state": "unknown",
                    "detail": "fing-agent-patched image without the "
                              "local.candidate/local.base build labels; "
                              "derivative identity unknown, not assumed "
                              "a known local build",
                    "checked_at": time.time()}
            elif e["kind"] == "local-build" and (
                    not e["repo_digests"] or all(
                        "@" in d and d.split("@", 1)[1] == e.get("image_id")
                        for d in e["repo_digests"])):
                # Containerd image store synthesizes RepoDigests for a
                # local build with the image ID itself as the digest;
                # that is not a registry manifest digest. A pulled
                # image carries a distinct manifest digest and still
                # goes through the registry check below.
                e["upstream"] = {
                    "state": "local",
                    "detail": "known local build; no registry upstream "
                              "to pull -- rebuild from its pinned source "
                              "when its inputs change",
                    "checked_at": time.time()}
            else:
                digest, pushed = hub_digest(repo, tag)
                local = None
                for d in e["repo_digests"]:
                    if "@" in d:
                        local = d.split("@", 1)[1]
                local = e["pinned_digest"] or local
                if not local:
                    # Classic image store: image_id is the config digest,
                    # the registry digest is the manifest/index digest.
                    # Comparing them reads as perpetual drift (Fing's
                    # running image is the live example); without a
                    # RepoDigest identity is unknown, not drifted.
                    e["upstream"] = {
                        "state": "unknown",
                        "detail": "no RepoDigest on disk, so the local "
                                  "image cannot be compared with the "
                                  "registry manifest digest",
                        "remote_digest": digest, "remote_pushed": pushed,
                        "checked_at": time.time()}
                    continue
                up = {"remote_digest": digest, "remote_pushed": pushed,
                      "local_digest": local, "checked_at": time.time()}
                # Same tag, remote digest changed since last manifest and
                # we have not pulled it: a repush. Priority is unknown
                # until a human reads what changed -- never "normal".
                if (old_up.get("remote_digest") and digest
                        and old_up["remote_digest"] != digest
                        and digest != local):
                    up.update(state="repushed-unknown",
                              detail="same tag %s re-pushed upstream (digest "
                                     "changed since last check); inspect "
                                     "before pulling" % tag)
                elif digest and local and digest != local:
                    up.update(state="drift",
                              detail="upstream %s:%s digest differs from local "
                                     "(newer/re-pushed build available)" % (repo, tag))
                elif digest:
                    detail = "upstream digest matches local"
                    if e["pinned_digest"] and (e["age_days"] or 0) > PINNED_AGE_WARN_DAYS:
                        detail = ("upstream %s still points at this %d-day-old "
                                  "digest; upstream itself is stale/EOL"
                                  % (tag, e["age_days"]))
                    up.update(state="current", detail=detail)
                else:
                    up.update(state="unknown", detail="registry gave no digest")
                e["upstream"] = up
        except Exception as ex:  # failure is unknown, never current
            e["upstream"] = {"state": "unknown",
                             "detail": "upstream check failed (%s)" % type(ex).__name__,
                             "checked_at": time.time()}
        if e["upstream"].get("state") in ("drift", "repushed-unknown"):
            e["warnings"].append(e["upstream"]["detail"])
    return entries


def _ntop_version_date(version):
    """ntopng 7.1.261223-30841 is built 2026-12-23 (YYMMDD stamp)."""
    m = re.search(r"\.(\d{2})(\d{2})(\d{2})(?:-|$)", version or "")
    if not m:
        return None
    try:
        return datetime(2000 + int(m.group(1)), int(m.group(2)),
                        int(m.group(3)), tzinfo=timezone.utc).timestamp()
    except ValueError:
        return None


_NTOP_DPKG_CACHE = {}


def _ntop_dpkg_versions(e):
    """{package: version} for ntopng/ntopng-data/ndpi from the image's
    own dpkg status, or {} if it cannot be read.

    The repo Dockerfile stamps no version labels, so a repo-built
    ntopng used to skip the index comparison forever and read
    unknown. The versions are still in the image: read them without
    executing anything in it -- create a never-started temp
    container, `docker cp` /var/lib/dpkg/status out, remove the temp
    container. Cached per image ID (the same image can appear as
    running + reference entries in one run)."""
    image_id = e.get("image_id")
    if not image_id:
        return {}
    if image_id in _NTOP_DPKG_CACHE:
        return _NTOP_DPKG_CACHE[image_id]
    versions = {}
    cid = None
    try:
        r = run(["docker", "create", image_id], timeout=60)
        cid = r.stdout.strip() if r.returncode == 0 else None
        if cid:
            r = subprocess.run(
                ["docker", "cp", cid + ":/var/lib/dpkg/status", "-"],
                capture_output=True, timeout=60, env=ENV)
            if r.returncode == 0 and r.stdout:
                with tarfile.open(fileobj=io.BytesIO(r.stdout)) as tf:
                    member = next((m for m in tf.getmembers()
                                   if m.isfile()), None)
                    text = (tf.extractfile(member).read()
                            .decode("utf-8", "replace") if member else "")
                pkg = None
                for line in text.splitlines():
                    if line.startswith("Package: "):
                        pkg = line[9:].strip()
                    elif line.startswith("Version: ") and pkg in (
                            "ntopng", "ntopng-data", "ndpi"):
                        versions[pkg] = line[9:].strip()
    except Exception:
        versions = {}
    finally:
        if cid:
            try:
                run(["docker", "rm", "-f", cid], timeout=60)
            except Exception:
                pass
    _NTOP_DPKG_CACHE[image_id] = versions
    return versions


def ntop_upstream(e, old_up=None):
    """Compare baked-in .deb versions with the ntop packages index.

    The running image is a local build with no registry upstream, so
    this index comparison is the only upstream check it gets: drift
    here must warn, and a build more than 7 days behind the index is
    escalated by the Security tab (behind_days / drift_since)."""
    labels = e.get("labels") or {}
    want = {"ntopng": labels.get("com.deathstar.ntopng.version")
            or e.get("version_label"),
            "ntopng-data": labels.get("com.deathstar.ntopng-data.version"),
            "ndpi": labels.get("com.deathstar.ndpi.version")}
    # Repo-built images carry no version labels; read the baked-in
    # .deb versions from the image's dpkg status instead of exempting
    # a running image from comparison forever.
    version_source = ""
    if not all(want.values()):
        dpkg = _ntop_dpkg_versions(e)
        filled = False
        for k in want:
            if not want[k] and dpkg.get(k):
                want[k] = dpkg[k]
                filled = True
        if filled:
            version_source = (" (versions read from the image's dpkg "
                              "status; no version labels)")
    latest = {}
    for arch in ("arm64", "all"):
        text = http_text("https://packages.ntop.org/apt/trixie_pi/%s/Packages" % arch)
        pkg = None
        for line in text.splitlines():
            if line.startswith("Package: "):
                pkg = line[9:].strip()
            elif line.startswith("Version: ") and pkg:
                latest[pkg] = line[9:].strip()
    if not want.get("ntopng"):
        if e.get("role") in ("running", "cron"):
            # A running image is never a "rollback": with no labels
            # and no readable dpkg versions it was never compared
            # with upstream, and that is unknown, not exempt.
            return {"state": "unknown",
                    "detail": "running ntopng image has no version labels "
                              "and its dpkg versions could not be read; "
                              "never compared with the ntop index, "
                              "upstream state unknown",
                    "installed": want, "checked_at": time.time()}
        return {"state": "local-rollback",
                "detail": "non-running local ntopng build without "
                          "readable versions; kept on disk, not compared "
                          "to the index",
                "checked_at": time.time()}
    drift = {k: (want[k], latest.get(k)) for k in want
             if want[k] and latest.get(k) and want[k] != latest[k]}
    base_note = ""
    try:
        digest, pushed = hub_digest("debian", "trixie-slim")
        base_digest = (e.get("base_digest")
                       or labels.get("com.deathstar.base.digest"))
        if base_digest and digest and digest != base_digest:
            base_note = "; debian:trixie-slim base has moved (%s)" % (pushed or digest[:19])
    except Exception:
        base_note = "; base digest check failed"
    if drift:
        detail = "ntop packages index is newer: " + ", ".join(
            "%s %s -> %s" % (k, v[0], v[1]) for k, v in drift.items())
        inst_date = _ntop_version_date(want.get("ntopng"))
        latest_date = _ntop_version_date(latest.get("ntopng"))
        behind_days = (int((latest_date - inst_date) / 86400)
                       if inst_date and latest_date
                       and latest_date > inst_date else None)
        # First time this exact drift was seen, carried across runs so
        # a drift that sits unfixed ages visibly even when the version
        # stamps cannot be parsed.
        old_up = old_up or {}
        drift_since = (old_up.get("drift_since")
                       if old_up.get("state") == "drift"
                       and old_up.get("latest") == {k: latest.get(k) for k in want}
                       and old_up.get("drift_since") else time.time())
        seen_days = int((time.time() - drift_since) / 86400)
        if behind_days is not None:
            detail += "; upstream build is %d day(s) newer" % behind_days
        if seen_days > 0:
            detail += "; drift first seen %d day(s) ago" % seen_days
        return {"state": "drift",
                "detail": detail + version_source + base_note,
                "installed": want, "latest": {k: latest.get(k) for k in want},
                "behind_days": behind_days, "drift_since": drift_since,
                "checked_at": time.time()}
    if not all(want.get(k) and latest.get(k) for k in want):
        return {"state": "unknown",
                "detail": "ntop versions or packages index incomplete; "
                          "upstream state unknown" + version_source
                          + base_note,
                "installed": want, "checked_at": time.time()}
    state = "drift" if base_note.startswith("; debian") else "current"
    return {"state": state,
            "detail": ("ntop .debs match packages.ntop.org index "
                       "(ntopng %s)" % want["ntopng"]) + version_source
            + base_note,
            "installed": want, "latest": {k: latest.get(k) for k in want},
            "behind_days": 0, "checked_at": time.time()}

def _entry_digests(e):
    return {d.split("@", 1)[1] for d in (e.get("repo_digests") or [])
            if "@" in d}


def fing_upstream(e, entries):
    """Fing identity by layers + RepoDigest, never by image ID.

    On the classic image store the running Fing image may have no
    RepoTags/RepoDigests and its Id is the config digest, while
    fing/fing-agent:latest on disk carries the registry manifest
    digest in RepoDigests (its Id may or may not equal that digest).
    Comparing Ids therefore reads as perpetual drift. Identity is:
    running layers == tagged layers, and the Docker Hub digest ==
    a tagged RepoDigest (or the tagged Id, when that is the manifest
    digest). Identical layers + matching RepoDigest = current.

    A container created from the current latest is the tagged image
    itself: inventory then has no separate "reference" entry (the
    image is running), but the running entry carries the RepoDigest,
    and that alone proves identity against Docker Hub. Requiring a
    reference entry there read unknown forever."""
    digest, pushed = hub_digest("fing/fing-agent", "latest")
    tagged = next((x for x in entries
                   if x["ref"] == "fing/fing-agent:latest"
                   and x["role"] == "reference"), None)
    running = next((x for x in entries
                    if x["ref"] == "fing/fing-agent:latest"
                    and x["role"] == "running"), None)
    running_digests = _entry_digests(running) if running else set()
    if tagged is None:
        if running_digests:
            # Running image is (or was pulled as) a registry image:
            # its RepoDigest is directly comparable with Hub latest.
            if not digest:
                state, detail = ("unknown",
                                 "running image carries a RepoDigest but "
                                 "the registry gave no digest to compare")
            elif digest in running_digests:
                state, detail = ("current",
                                 "running image carries the RepoDigest "
                                 "Docker Hub latest points at (container "
                                 "created from current latest; no separate "
                                 "reference image needed)")
            else:
                state, detail = ("drift",
                                 "Docker Hub latest has moved since the "
                                 "running image was pulled (RepoDigest "
                                 "differs)")
            return {"state": state, "detail": detail,
                    "remote_digest": digest, "remote_pushed": pushed,
                    "layer_match": state == "current",
                    "checked_at": time.time()}
        return {"state": "unknown",
                "detail": "no fing/fing-agent:latest reference image on "
                          "disk and the running image carries no "
                          "RepoDigest, so its identity cannot be proven",
                "remote_digest": digest, "remote_pushed": pushed,
                "layer_match": False, "checked_at": time.time()}
    if running is None:
        # Only the tagged reference is on disk; judge it alone rather
        # than calling it drift for not matching a running image
        # that does not exist.
        tagged_digests = _entry_digests(tagged)
        if tagged.get("image_id"):
            tagged_digests.add(tagged["image_id"])
        if not digest:
            state, detail = ("unknown", "fing/fing-agent:latest on disk; "
                             "registry gave no digest")
        elif digest in tagged_digests:
            state, detail = ("current", "fing/fing-agent:latest on disk "
                             "matches Docker Hub latest (not running)")
        else:
            state, detail = ("drift", "Docker Hub latest has moved since "
                             "the fing/fing-agent:latest pull on disk "
                             "(not running)")
        return {"state": state, "detail": detail,
                "remote_digest": digest, "remote_pushed": pushed,
                "layer_match": False, "checked_at": time.time()}
    layer_match = bool(running.get("layers")
                       and running["layers"] == tagged.get("layers"))
    identity = ("running image layers exactly match fing/fing-agent:latest "
                "on disk" if layer_match else
                "running image layers do NOT match the tagged fing image")
    tagged_digests = _entry_digests(tagged)
    if tagged.get("image_id"):
        tagged_digests.add(tagged["image_id"])
    if not digest:
        state, detail = "unknown", identity + "; registry gave no digest"
    elif digest in running_digests:
        # Proven latest by its own RepoDigest, whatever the tagged
        # image on disk is.
        state = "current"
        detail = (identity + "; running image RepoDigest matches "
                  "Docker Hub latest")
    elif digest in tagged_digests:
        state = "current" if layer_match else "drift"
        detail = (identity + "; Docker Hub latest digest matches the "
                  "tagged image's RepoDigest")
    else:
        state = "drift"
        detail = identity + "; Docker Hub latest has moved since the local pull"
    return {"state": state, "detail": detail, "remote_digest": digest,
            "remote_pushed": pushed, "layer_match": layer_match,
            "checked_at": time.time()}

def host_browsers():
    """Firefox/Chromium: apt suite is not named *-security, so check Mozilla."""
    out = []
    for pkg in ("firefox", "chromium"):
        r = run(["dpkg-query", "-W", "-f=${Status}\t${Version}", pkg], 15)
        parts = r.stdout.strip().split("\t")
        installed = parts[1] if (r.returncode == 0 and len(parts) == 2
                                 and parts[0].startswith("install ok installed")) else None
        if installed:
            out.append({"package": pkg, "installed": installed})
    try:
        moz = http_json("https://product-details.mozilla.org/1.0/firefox_versions.json")
        latest = moz.get("LATEST_FIREFOX_VERSION")
    except Exception:
        latest = None
    for b in out:
        if b["package"] == "firefox":
            inst = b["installed"].split("-")[0].split("+")[0]
            b["upstream_latest"] = latest
            if latest and inst != latest:
                b.update(state="security-check-required",
                         detail="Mozilla latest stable is %s, installed %s; "
                                "point releases are usually security fixes and "
                                "the Raspberry Pi apt suite is not named "
                                "*-security, so treat as security until checked"
                                % (latest, inst))
            elif latest:
                b.update(state="current", detail="matches Mozilla latest stable")
            else:
                b.update(state="unknown", detail="Mozilla version feed unreachable")
        else:
            b.update(state="security-check-required",
                     detail="Chromium updates from the Raspberry Pi suite are "
                            "not labelled security; check upstream advisories")
    return out


# ---------------------------------------------------------------- scan
def tool_version(name):
    r = run([str(BIN / name), "version"], 30)
    m = re.search(r"Version:\s+(\S+)", r.stdout)
    return m.group(1) if m else None


def scan(entries, fresh_sbom):
    if not any(e.get("role") in ("running", "cron") for e in entries):
        raise InventoryError("scan would cover no running/cron image; "
                             "refusing to write an empty all-clear summary")
    (SCAN / "sbom").mkdir(parents=True, exist_ok=True)
    log("grype db update")
    r = run(LOW + [str(BIN / "grype"), "db", "update"], timeout=900)
    db_ok = r.returncode == 0
    db_error = None
    if not db_ok:
        db_error = (r.stderr or r.stdout or "grype db update failed").strip()[-300:]
        log("grype db update failed: " + db_error)
    results = []
    for e in entries:
        if not e.get("image_id"):
            results.append({**scan_stub(e), "error": "image not on disk"})
            continue
        short = e["image_id"].replace("sha256:", "")[:12]
        sbom = SCAN / "sbom" / ("%s-%s.json" % (slug(e["ref"]), short))
        if fresh_sbom or not sbom.exists():
            log("syft %s (%s)" % (e["ref"], e["role"]))
            tmp = sbom.with_suffix(".tmp")
            r = run(LOW + [str(BIN / "syft"), "docker:" + e["image_id"],
                           "-o", "syft-json=" + str(tmp), "-q"], timeout=900)
            if r.returncode != 0 or not tmp.exists():
                results.append({**scan_stub(e),
                                "error": "syft failed: " + (r.stderr or "")[-200:]})
                continue
            tmp.replace(sbom)
        log("grype %s (%s)" % (e["ref"], e["role"]))
        r = run(LOW + [str(BIN / "grype"), "sbom:" + str(sbom),
                       "-o", "json", "-q"], timeout=900)
        if r.returncode != 0:
            results.append({**scan_stub(e), "sbom": str(sbom),
                            "error": "grype failed: " + (r.stderr or "")[-200:]})
            continue
        try:
            data = json.loads(r.stdout)
        except ValueError:
            results.append({**scan_stub(e), "sbom": str(sbom),
                            "error": "grype output not JSON"})
            continue
        results.append(summarize(e, sbom, data))
    now = time.time()
    live = [x for x in results if x["role"] in ("running", "cron")]
    summary = {
        "generated_at": now,
        "generated_iso": datetime.fromtimestamp(now, timezone.utc).isoformat(),
        "stale_after_seconds": STALE_SECONDS,
        "tools": {"syft": tool_version("syft"), "grype": tool_version("grype"),
                  "trivy": "not installed (second vuln DB; Syft+Grype cover this)"},
        "grype_db_updated": db_ok,
        "grype_db_error": db_error,
        "images": results,
        "totals_running_cron": {
            "fixable_critical": sum(x["fixable_critical"] for x in live),
            "fixable_high": sum(x["fixable_high"] for x in live),
            "kev": sum(x["kev"] for x in live),
            "kev_unfixable": sum(len(x.get("kev_unfixable_ids") or [])
                                 for x in live),
            "images_with_fixable_high_or_critical":
                sum(1 for x in live if x["fixable_critical"] or x["fixable_high"]),
            "scan_errors": sum(1 for x in live if x.get("error")),
        },
    }
    return summary


def scan_stub(e):
    return {"key": e["key"], "name": e["name"], "ref": e["ref"],
            "role": e["role"], "image_id": e.get("image_id"),
            "scanned_at": time.time(), "fixable_critical": 0, "fixable_high": 0,
            "fixable_medium": 0, "total_matches": 0, "kev": 0, "top": []}


def summarize(e, sbom, data):
    out = scan_stub(e)
    out["sbom"] = str(sbom)
    counts = {"Critical": 0, "High": 0, "Medium": 0, "Low": 0}
    fixable = {"Critical": 0, "High": 0, "Medium": 0, "Low": 0}
    top, kev_ids, kev_unfixable_ids = [], set(), set()
    for m in data.get("matches") or []:
        v = m.get("vulnerability") or {}
        sev = (v.get("severity") or "").capitalize()
        if sev in counts:
            counts[sev] += 1
        fix = v.get("fix") or {}
        is_fixable = bool(fix.get("versions")) or fix.get("state") == "fixed"
        if is_fixable and sev in fixable:
            fixable[sev] += 1
        kev = v.get("knownExploited") or []
        if kev:
            kev_ids.add(v.get("id"))
            if not is_fixable:
                kev_unfixable_ids.add(v.get("id"))
        # A known-exploited CVE is listed even with no fix available
        # and whatever its severity: "no fix yet" is exactly when it
        # must not disappear from the Security tab.
        if kev or (is_fixable and sev in ("Critical", "High")):
            art = m.get("artifact") or {}
            top.append({"id": v.get("id"), "severity": sev,
                        "package": art.get("name"),
                        "installed": art.get("version"),
                        "fixed_in": (fix.get("versions") or [None])[0],
                        "fixable": is_fixable,
                        "kev": bool(kev)})
    # De-dupe identical id+package rows, critical first.
    seen, dedup = set(), []
    for t in sorted(top, key=lambda x: (not x["kev"],
                                        x["severity"] != "Critical",
                                        x["id"] or "")):
        k = (t["id"], t["package"], t["installed"])
        if k not in seen:
            seen.add(k)
            dedup.append(t)
    out.update(total_matches=sum(counts.values()), counts=counts,
               fixable_critical=fixable["Critical"],
               fixable_high=fixable["High"],
               fixable_medium=fixable["Medium"],
               kev=len(kev_ids), kev_ids=sorted(x for x in kev_ids if x),
               kev_unfixable_ids=sorted(x for x in kev_unfixable_ids if x),
               top=dedup[:12], top_total=len(dedup))
    distro = ((data.get("source") or {}).get("target") or {})
    out["distro"] = distro.get("distro") if isinstance(distro, dict) else None
    return out


def atomic_json(path, data):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, indent=1))
    tmp.replace(path)


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "daily"
    if mode not in ("manifest", "daily", "weekly"):
        print(__doc__)
        return 64
    for d in (SCAN / "sbom", SCAN / "db", SCAN / "cache", SCAN / "logs"):
        d.mkdir(parents=True, exist_ok=True)
    lock = open(SCAN / "monitor.lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        log("another image-monitor run holds the lock; exiting")
        return 0
    prev = None
    try:
        prev = json.loads(MANIFEST.read_text())
    except Exception:
        pass
    try:
        entries = check_upstream(inventory(), prev)
    except Exception as ex:
        # Docker down / partial inventory: keep the previous reports
        # (their findings and original timestamps stand) and stamp
        # them inventory_error so the Security tab and audit warn
        # unknown immediately. Never overwrite with a fresh empty
        # report. With no previous report, write an explicitly
        # error-marked empty stub, which readers treat as unknown.
        detail = "%s: %s" % (type(ex).__name__, ex)
        log("inventory failed, preserving previous reports: " + detail)
        mark = {"at": time.time(), "detail": detail}
        for path, stub in ((MANIFEST, {"entries": [], "host_browsers": []}),
                           # totals None, never {}: an empty dict
                           # rendered as zero CVEs in the header.
                           (SUMMARY, {"images": [],
                                      "totals_running_cron": None})):
            try:
                data = json.loads(path.read_text())
                if not isinstance(data, dict):
                    raise ValueError("not an object")
            except Exception:
                data = dict(stub, generated_at=time.time())
            data["inventory_error"] = mark
            atomic_json(path, data)
        return 2
    manifest = {"generated_at": time.time(),
                "generated_iso": datetime.now(timezone.utc).isoformat(),
                "entries": entries, "host_browsers": host_browsers(),
                "notes": "running + cron + local/base/rollback/unused images; "
                         "upstream drift/repush/age warnings per entry"}
    atomic_json(MANIFEST, manifest)
    log("manifest: %d entries -> %s" % (len(entries), MANIFEST))
    if mode != "manifest":
        try:
            summary = scan(entries, fresh_sbom=(mode == "weekly"))
        except Exception as ex:
            detail = "%s: %s" % (type(ex).__name__, ex)
            log("scan failed, preserving previous summary: " + detail)
            try:
                data = json.loads(SUMMARY.read_text())
                if not isinstance(data, dict):
                    raise ValueError("not an object")
            except Exception:
                data = {"generated_at": time.time(), "images": [],
                        "totals_running_cron": None}
            data["inventory_error"] = {"at": time.time(), "detail": detail}
            atomic_json(SUMMARY, data)
            return 2
        atomic_json(SUMMARY, summary)
        t = summary["totals_running_cron"]
        log("scan done: running+cron fixable critical=%d high=%d kev=%d "
            "errors=%d" % (t["fixable_critical"], t["fixable_high"],
                           t["kev"], t["scan_errors"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
