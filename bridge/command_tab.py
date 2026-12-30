#!/usr/bin/env python3
"""Bridge Command Center tab: one honest roll-up of exit node, unlock,
backup, updates, clients, security, dependencies and power/thermal.

Import-safe and lazy by contract: importing this module reads no files,
runs no commands and cannot raise, because app.py imports it at startup
and an import failure would kill the whole Bridge. Every data source is
fetched inside payload(), each in its own try/except; a source that
cannot be read reports "unknown" -- never a false all-clear. Results are
cached ~30s and served stale-on-error.

Secrets and identifiers: the Fing key and the gatekeeper token are read
server-side only and never appear in the payload. Client devices carry
no MAC/IP. Enrolled unlock devices DO carry IPs (passkey-admin surface,
needed to manage the allowlist). diagnostics.text is stricter still:
no IPs, MACs, tokens or hostnames beyond deathstar.core / gatekeeper /
stormtrooper.
"""
import json
import math
import re
import subprocess
import threading
import time
import urllib.error
import urllib.request
from datetime import date, datetime, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parent
_CACHE_SECONDS = 30
# Daniel restarted deathstar.core 2026-12-29 and the gatekeeper
# unlock page unlocked the encrypted root end to end (B-041 fix
# proven). Historical fact; current health still decides state.
_UNLOCK_PROVEN_DATE = "2026-12-29"
_cache = {"at": 0, "data": None}
_lock = threading.Lock()

_IPV4 = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}(?:/\d{1,2})?\b")
_IPV6 = re.compile(r"\b(?:[0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}\b")
_MAC = re.compile(r"\b(?:[0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}\b")
_SHA = re.compile(r"\bsha256:[0-9a-fA-F]{16,}\b|\b[0-9a-fA-F]{40,}\b")
_BEARER = re.compile(r"(?i)\b(?:bearer|token|api[-_ ]?key|auth)\b\s*[:=]?\s*\S+")


def _redact(text):
    """Strip IPs/MACs/digests/token-ish strings from free text."""
    s = str(text or "")
    s = _SHA.sub("[digest]", s)
    s = _MAC.sub("[mac]", s)
    s = _IPV4.sub("[ip]", s)
    s = _IPV6.sub("[ip]", s)
    s = _BEARER.sub("[redacted]", s)
    return s.strip()


def _run(cmd, timeout=5):
    """(ok, stdout) -- never raises."""
    try:
        r = subprocess.run(cmd, capture_output=True, text=True,
                           timeout=timeout)
        return r.returncode == 0, (r.stdout or "").strip()
    except Exception:
        return False, ""


def _get_json(url, timeout=4, headers=None):
    req = urllib.request.Request(url, headers=headers or {})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def _read_json(name):
    try:
        d = json.loads((HERE / name).read_text())
        return d if isinstance(d, dict) else None
    except Exception:
        return None


def _num(v):
    return v if isinstance(v, (int, float)) and not isinstance(v, bool) else None


def _trusted_ts(v):
    """Epoch if a plausible past timestamp, else None (B-033:
    future/corrupt manifest/scan/cache timestamps are untrusted,
    never "fresher")."""
    n = _num(v)
    if n is None or not math.isfinite(n) or n <= 0 or n > time.time() + 300:
        return None
    return n


def _int(v):
    n = _num(v)
    return int(n) if n is not None else None


def _worst(states):
    """Worst-of for family roll-up: red > yellow/unknown > green."""
    if "red" in states:
        return "red"
    if any(s in ("yellow", "unknown") for s in states):
        return "yellow"
    if states and all(s == "green" for s in states):
        return "green"
    return "unknown"


# ---------------- exit node (Tailscale) ----------------

def _mtu(iface):
    ok, out = _run(["ip", "-o", "link", "show", iface], timeout=3)
    m = re.search(r"\bmtu (\d+)\b", out) if ok else None
    return int(m.group(1)) if m else None


def _exit_node():
    out = {"state": "unknown", "advertised": None, "mtu": _mtu("tailscale0"),
           "eth_mtu": _mtu("eth0"), "forwarding": None, "health": [],
           "peers": [], "derp_nearest": None,
           "detail": "Tailscale status unavailable"}
    try:
        out["forwarding"] = Path(
            "/proc/sys/net/ipv4/ip_forward").read_text().strip() == "1"
    except Exception:
        pass
    ok, raw = _run(["tailscale", "status", "--json"], timeout=6)
    if not ok or not raw:
        return out
    try:
        d = json.loads(raw)
    except Exception:
        return out
    if not isinstance(d, dict):
        return out
    backend = str(d.get("BackendState") or "")
    health = [_redact(h) for h in (d.get("Health") or [])
              if isinstance(h, str) and h.strip()]
    self_node = d.get("Self") if isinstance(d.get("Self"), dict) else {}
    routes = list(self_node.get("AllowedIPs") or []) + \
        list(self_node.get("PrimaryRoutes") or [])
    advertised = any(r in ("0.0.0.0/0", "::/0") for r in routes)
    peers, relays = [], []
    for node in (d.get("Peer") or {}).values():
        if not isinstance(node, dict):
            continue
        relay = str(node.get("Relay") or "").strip()
        if relay:
            relays.append(relay)
        peers.append({
            "name": str(node.get("HostName") or "peer")[:64],
            "online": bool(node.get("Online")),
            "direct_or_relay": ("direct" if node.get("CurAddr")
                                else "relay" if relay else "unknown"),
        })
    peers.sort(key=lambda p: (not p["online"], p["name"].lower()))
    derp = str(self_node.get("Relay") or "").strip() or None
    if not derp and relays:
        derp = max(set(relays), key=relays.count)
    online = sum(1 for p in peers if p["online"])
    out.update({"advertised": advertised, "health": health,
                "peers": peers, "derp_nearest": derp})
    if backend != "Running":
        out["state"] = "red"
        out["detail"] = "Tailscale backend state: %s" % (backend or "unknown")
    elif not advertised:
        out["state"] = "red"
        out["detail"] = "Exit node route not advertised"
    elif out["forwarding"] is False:
        out["state"] = "red"
        out["detail"] = "IP forwarding is off; exit node cannot route"
    elif health:
        out["state"] = "yellow"
        out["detail"] = "Exit node advertised; Tailscale reports health warnings"
    elif out["forwarding"] is None or out["mtu"] is None:
        out["state"] = "unknown"
        out["detail"] = ("Exit node advertised, but forwarding/MTU could "
                         "not be verified")
    else:
        out["state"] = "green"
        out["detail"] = ("Exit node advertised and forwarding; "
                         "%d/%d peers online" % (online, len(peers)))
    return out


# ---------------- unlock (gatekeeper) ----------------

def _gatekeeper():
    try:
        import gatekeeper_tab
        g = gatekeeper_tab.payload()
        if not isinstance(g, dict):
            return gatekeeper_tab, {}
        if g.get("stale"):
            # gatekeeper_tab serves last-good data (ok:true,
            # stale:true) indefinitely while gatekeeper is
            # unreachable (B-040). Command must match cold-Bridge
            # behavior: not-ok, configured, error preserved -- so
            # Updates/Dependencies/Unlock go red/unknown, never
            # GREEN over a dead gatekeeper.
            return gatekeeper_tab, {
                "ok": False, "configured": True,
                "error": g.get("error") or
                "Gatekeeper status stale (unreachable)"}
        return gatekeeper_tab, g
    except Exception:
        return None, {}


def _unlock(gk_mod, gk):
    out = {"state": "unknown", "gatekeeper_api_ok": False,
           "unlock_service": "unknown", "api_service": "unknown",
           "tailscale_state": "unknown",
           "enrolled": {"ok": False, "count": None, "devices": []},
           "pending_test_reboot": False,
           "unlock_proven": True,
           "unlock_proven_date": _UNLOCK_PROVEN_DATE,
           "detail": "Gatekeeper status unavailable"}
    # Enrolled allowlist is independent of status: try it even if the
    # status payload failed, and treat 404/errors as unknown.
    if gk_mod is not None:
        try:
            enr = gk_mod.enrolled()
            if isinstance(enr, dict) and enr.get("ok") and not enr.get("stale"):
                devices = []
                for dev in enr.get("devices") or []:
                    if not isinstance(dev, dict):
                        continue
                    devices.append({
                        "label": str(dev.get("label") or "")[:64],
                        "ip": str(dev.get("ip") or ""),
                        "enabled": dev.get("enabled") is not False,
                    })
                out["enrolled"] = {"ok": True, "count": len(devices),
                                   "devices": devices}
        except Exception:
            pass
    if not gk:
        return out
    api_ok = gk.get("ok") is True
    out["gatekeeper_api_ok"] = api_ok
    software = gk.get("software") if isinstance(gk.get("software"), dict) else {}
    services = software.get("services") \
        if isinstance(software.get("services"), dict) else {}
    out["unlock_service"] = str(services.get("gatekeeper-unlock") or "unknown")
    out["api_service"] = str(services.get("gatekeeper-api") or "unknown")
    ts = gk.get("tailscale") if isinstance(gk.get("tailscale"), dict) else {}
    out["tailscale_state"] = str(ts.get("state") or "unknown")
    if not api_ok:
        out["state"] = "red" if gk.get("configured") else "unknown"
        out["detail"] = _redact(gk.get("error") or
                                "Gatekeeper API not reachable")
        return out
    down = [name for name, svc in
            (("unlock", out["unlock_service"]), ("api", out["api_service"]))
            if svc not in ("active", "unknown")]
    if down:
        out["state"] = "red"
        out["detail"] = "Gatekeeper %s service not active" % "/".join(down)
    elif "unknown" in (out["unlock_service"], out["api_service"],
                       out["tailscale_state"]):
        out["state"] = "unknown"
        out["detail"] = "Gatekeeper reachable but service state incomplete"
    elif out["tailscale_state"] != "Running":
        out["state"] = "yellow"
        out["detail"] = ("Unlock services active; gatekeeper Tailscale "
                         "state: %s" % out["tailscale_state"])
    else:
        # Proven end to end 2026-12-29 (Daniel restarted the core
        # and the unlock page unlocked it), so healthy gatekeeper
        # reads green -- but only with a readable enrolled list
        # holding at least one enabled device. Unknown/empty
        # enrollment is never an all-clear.
        if not out["enrolled"]["ok"]:
            out["state"] = "unknown"
            out["detail"] = ("Unlock and API services active and "
                             "unlock proven end to end %s, but the "
                             "enrolled list is unavailable"
                             % _UNLOCK_PROVEN_DATE)
        elif not any(dev.get("enabled")
                     for dev in out["enrolled"]["devices"]):
            out["state"] = "red"
            out["detail"] = ("Unlock and API services active and "
                             "unlock proven end to end %s, but no "
                             "enrolled device is enabled"
                             % _UNLOCK_PROVEN_DATE)
        else:
            out["state"] = "green"
            out["detail"] = ("Unlock and API services active, "
                             "%d enrolled device(s); unlock proven "
                             "end to end %s"
                             % (out["enrolled"]["count"],
                                _UNLOCK_PROVEN_DATE))
    return out


# ---------------- backup ----------------

def _backup_date(value):
    """Best-effort date from an ISO date/datetime/epoch marker value."""
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        try:
            return datetime.fromtimestamp(value).date()
        except Exception:
            return None
    if not isinstance(value, str):
        return None
    text = value.strip()
    for fmt in ("%Y-%m-%d", "%Y-%m-%dT%H:%M:%S%z",
                "%Y-%m-%dT%H:%M:%S", "%Y-%m-%d %H:%M:%S"):
        try:
            return datetime.strptime(text.replace("Z", "+0000"), fmt).date()
        except Exception:
            pass
    try:
        return date.fromisoformat(text[:10])
    except Exception:
        return None


def _backup():
    marker = HERE / "backup_proof.json"
    if not marker.exists():
        # Recorded-not-live date comes from a machine-local record
        # file (backup_record.json, never staged/committed), not a
        # hardcoded date: a fresh install/replica with neither
        # marker nor record must read unknown, not claim another
        # machine's backup (B-040).
        record = _read_json("backup_record.json")
        recorded = _backup_date(
            record.get("last_known") if isinstance(record, dict)
            else None)
        if recorded is None or recorded > date.today():
            # Future-dated record is bad data, not a backup (B-043).
            return {"state": "unknown", "marker_present": False,
                    "proof_state": "no-proof-or-record",
                    "last_known": None, "age_days": None,
                    "next_due": None,
                    "detail": ("No backup proof marker or recorded "
                               "backup date on this machine; backup "
                               "state unknown")}
        age = (date.today() - recorded).days
        due = recorded + timedelta(days=7)
        return {"state": "yellow", "marker_present": False,
                "proof_state": "recorded-not-live",
                "last_known": recorded.isoformat(),
                "age_days": age, "next_due": due.isoformat(),
                "detail": ("Last verified backup was recorded %s "
                           "(%d days ago); next weekly backup is due %s. "
                           "No live proof marker is present yet, and "
                           "stormtrooper is offline by choice, so current "
                           "backup contents are not live-verified."
                           % (recorded.isoformat(), age,
                              due.isoformat()))}
    data = _read_json("backup_proof.json")
    if data is None:
        return {"state": "unknown", "marker_present": True,
                "proof_state": "marker-unreadable", "last_known": None,
                "age_days": None, "next_due": None,
                "detail": "Backup proof marker exists but is unreadable"}
    last = None
    for key in ("last_success", "verified_at", "completed_at",
                "generated_at", "checked_at", "last_known"):
        if data.get(key) is not None:
            last = data[key]
            break
    ok = data.get("ok") is True or data.get("success") is True or \
        str(data.get("state") or "").lower() in ("ok", "success", "green")
    last_date = _backup_date(last)
    age = (date.today() - last_date).days if last_date else None
    due = last_date + timedelta(days=7) if last_date else None
    if not ok or last_date is None or age is None or age < 0:
        state = "unknown"
        proof = "marker-does-not-confirm-success"
        detail = ("Backup proof marker present but does not confirm a "
                  "valid successful backup date")
    elif age <= 8:
        state = "green"
        proof = "live-marker"
        detail = "Backup proof marker confirms success %d days ago" % age
    else:
        state = "yellow"
        proof = "live-marker-stale"
        detail = ("Backup proof is stale: last success %d days ago; "
                  "weekly backup was due %s" % (age, due.isoformat()))
    return {"state": state, "marker_present": True,
            "proof_state": proof,
            "last_known": last_date.isoformat() if last_date else last,
            "age_days": age,
            "next_due": due.isoformat() if due else None,
            "detail": _redact(data.get("detail") or detail)}

# ---------------- updates + security (versions/scan caches) ----------------

def _updates(versions, gk):
    out = {"state": "unknown",
           "core": {"upgradable": None, "security": None,
                    "reboot_required": None, "checked_at": None},
           "gatekeeper": {"upgradable": None, "reboot_required": None,
                          "eeprom_update": None},
           "docker": {"containers_current": None, "containers_total": None,
                      "security_items": None},
           "items": []}
    # Seed green: every failure below appends yellow/unknown and
    # downgrades via _worst. An empty list read unknown even when
    # core, gatekeeper and containers were all proven current.
    states = ["green"]
    if versions:
        apt = versions.get("apt") if isinstance(versions.get("apt"), dict) else {}
        checked = _trusted_ts(versions.get("checked_at"))
        core = {"upgradable": _int(apt.get("count")),
                "security": _int(apt.get("security_count")),
                "reboot_required": apt.get("reboot_required")
                if isinstance(apt.get("reboot_required"), bool) else None,
                "checked_at": checked}
        out["core"] = core
        containers = [c for c in versions.get("containers") or []
                      if isinstance(c, dict)]
        current = sum(1 for c in containers
                      if (c.get("update") or {}).get("state") == "current")
        sec_items = [s for s in versions.get("security_updates") or []
                     if isinstance(s, dict)]
        out["docker"] = {"containers_current": current,
                         "containers_total": len(containers),
                         "security_items": len(sec_items)}
        stale = checked is None or (time.time() - checked) > 2 * 86400
        if apt.get("unknown") or core["upgradable"] is None or stale:
            states.append("unknown")
            out["items"].append({
                "label": "Core package check", "state": "unknown",
                "detail": "Versions cache missing, stale or inconclusive"})
        elif core["security"]:
            states.append("yellow")
            out["items"].append({
                "label": "Core security updates", "state": "yellow",
                "detail": "%d security update(s) pending" % core["security"]})
        elif core["upgradable"]:
            states.append("yellow")
            out["items"].append({
                "label": "Core updates", "state": "yellow",
                "detail": "%d package update(s) pending"
                          % core["upgradable"]})
        if core["reboot_required"]:
            states.append("yellow")
            out["items"].append({
                "label": "Core reboot", "state": "yellow",
                "detail": "Reboot required on deathstar.core"})
        eeprom = (versions.get("system") or {}).get("eeprom") \
            if isinstance(versions.get("system"), dict) else {}
        if isinstance(eeprom, dict) and eeprom.get("status") and \
                str(eeprom["status"]).lower() not in ("up to date", "current"):
            states.append("yellow")
            out["items"].append({
                "label": "Core EEPROM", "state": "yellow",
                "detail": _redact("EEPROM status: %s" % eeprom["status"])})
        local = [str(c.get("name") or "container") for c in containers
                 if (c.get("update") or {}).get("state") == "local"]
        behind = [str(c.get("name") or "container") for c in containers
                  if (c.get("update") or {}).get("state")
                  not in ("current", "local")]
        if local and not behind:
            out["items"].append({
                "label": "Container images", "state": "green",
                "detail": _redact(
                    "%d/%d current; %d known local build(s): %s"
                    % (current, len(containers), len(local),
                       ", ".join(local[:6])))})
        if behind:
            states.append("yellow")
            out["items"].append({
                "label": "Container images", "state": "yellow",
                "detail": _redact("%d/%d current; not current: %s"
                                  % (current, len(containers),
                                     ", ".join(behind[:6])))})
    else:
        states.append("unknown")
        out["items"].append({"label": "Versions cache", "state": "unknown",
                             "detail": "versions_cache.json unavailable"})
    software = gk.get("software") if isinstance(gk.get("software"), dict) else {}
    if gk.get("ok") is True and software:
        out["gatekeeper"] = {
            "upgradable": _int(software.get("upgradable_count")),
            "reboot_required": software.get("reboot_required")
            if isinstance(software.get("reboot_required"), bool) else None,
            # Gatekeeper status does not report EEPROM; stay unknown.
            "eeprom_update": software.get("eeprom_update")
            if isinstance(software.get("eeprom_update"), bool) else None,
        }
        if out["gatekeeper"]["upgradable"]:
            states.append("yellow")
            out["items"].append({
                "label": "Gatekeeper updates", "state": "yellow",
                "detail": "%d package update(s) pending on gatekeeper"
                          % out["gatekeeper"]["upgradable"]})
        if out["gatekeeper"]["reboot_required"]:
            states.append("yellow")
            out["items"].append({
                "label": "Gatekeeper reboot", "state": "yellow",
                "detail": "Reboot required on gatekeeper"})
        if out["gatekeeper"]["upgradable"] is None:
            states.append("unknown")
    else:
        states.append("unknown")
        out["items"].append({"label": "Gatekeeper updates",
                             "state": "unknown",
                             "detail": "Gatekeeper status unavailable"})
    out["state"] = _worst(states) if states else "unknown"
    if out["state"] == "green":
        out["items"].append({"label": "Updates", "state": "green",
                             "detail": "Core, gatekeeper and containers current"})
    return out


def _prom_scalar(expr):
    try:
        d = _get_json("http://127.0.0.1:9090/api/v1/query?query=" + expr,
                      timeout=3)
        result = (d.get("data") or {}).get("result") or []
        return float(result[0]["value"][1]) if result else None
    except Exception:
        return None


def _security(versions, scan):
    # Totals come only from the Versions payload: versions_tab has
    # already nulled them when coverage is incomplete (unscanned,
    # rebuilt/mismatched, orphan, scan error, inventory failure).
    # Reading the raw scan file here bypassed those guards and could
    # render GREEN over an unscanned or rebuilt image.
    image_scan = (versions or {}).get("image_scan")
    image_scan = image_scan if isinstance(image_scan, dict) else {}
    totals_src = image_scan.get("totals_running_cron")
    totals = {"critical": None, "high": None, "kev": None}
    if isinstance(totals_src, dict) and not image_scan.get("totals_unknown"):
        totals = {"critical": _int(totals_src.get("fixable_critical")),
                  "high": _int(totals_src.get("fixable_high")),
                  "kev": _int(totals_src.get("kev"))}
    # Same 48-hour freshness rule as the Versions/Security tabs,
    # computed from timestamps now (the cached stale flag and
    # age_seconds were true when the cache was written, not now).
    generated = _trusted_ts(image_scan.get("generated_at")
                            or (scan or {}).get("generated_at"))
    checked = _trusted_ts((versions or {}).get("checked_at"))
    stale = (generated is None or checked is None
             or (time.time() - generated) > 48 * 3600
             or (time.time() - checked) > 48 * 3600
             or image_scan.get("scan_timestamp_untrusted") is True)
    queue = []
    rank = {"critical": 0, "high": 1, "medium": 2, "low": 3, "unknown": 4}
    items = [s for s in (versions or {}).get("security_updates") or []
             if isinstance(s, dict)]
    def action_for(s):
        name = str(s.get("name") or "").lower()
        image = str(s.get("image") or "").lower()
        kind = str(s.get("kind") or "").lower()
        if "fing" in name or "fing" in image:
            if "fing-agent-patched" in image:
                return ("DECISION: rebuild the Fing derivative or replace",
                        "Production runs the local fing-agent-patched derivative (fing/fing-agent v1.2.0 + apt upgrade, ndt7-client removed, so the built-in M-Lab speed test is lost; rollback fing-agent-rollback:20261226-prepatch). Pulling latest does not fix it -- rebuild the derivative from the new base, or replace Fing discovery. Bundled OpenSSL 1.0.2l in FingAgent/lib is EOL and outside the SBOM scan.")
            return ("DECISION: replace or rebuild Fing",
                    "This Fing item is not the local fing-agent-patched derivative. Pulling latest may not fix it -- rebuild as a local derivative from a current base, or replace Fing discovery. Bundled OpenSSL 1.0.2l in FingAgent/lib is EOL and outside the SBOM scan.")
        if "nmap" in name or "nmap" in image:
            return ("DECISION: rebuild or replace",
                    "Upstream image is stale. Build a small current Alpine nmap image or use host nmap, test the nightly scan, then retire this image.")
        if "speedtest" in name or "speedtest" in image:
            return ("DECISION: replace or remove",
                    "Upstream is end-of-life and pulling does not fix it. Replace with a maintained exporter, rebuild from source on current Python, or remove it.")
        if kind == "host-browser":
            return ("WAIT: Raspberry Pi apt package",
                    "No installable apt candidate yet; install the point release when the Pi suite publishes it.")
        if kind.startswith("stale"):
            return ("DECISION: replace or remove stale image",
                    "The pinned/stale image is not made current by pulling the same digest; replace, rebuild, or remove it.")
        if kind in ("release", "repushed"):
            return ("UPDATE: pull and deploy the fixed release",
                    "A newer upstream release/repush is already published and flagged as a security item. Update the pin/digest through the normal tested deploy path, restart the service, and rescan; do not wait for another rebuild.")
        if kind == "upstream-drift":
            return ("CHECK: review upstream drift and update",
                    "The local image is behind upstream. Review what changed, update/rebuild through the normal tested deploy path if appropriate, and rescan.")
        if kind not in ("cve", ""):
            return ("CHECK: review this security item",
                    "This is not a CVE-total item with a proven upstream-wait state. Open Versions/Security, review the evidence, and update, rebuild, replace, or document the decision.")
        return ("WAIT: upstream rebuild",
                "Already on the newest upstream image. Fixable means Grype knows a patched package version, not that upstream has published a patched image; pull the next upstream rebuild and rescan.")
    items.sort(key=lambda s: (-(_int(s.get("kev")) or 0),
                              -(_int(s.get("fixable_critical")) or 0),
                              -(_int(s.get("fixable_high")) or 0),
                              rank.get(str(s.get("priority") or "unknown").lower(), 4)))
    for s in items[:15]:
        action, action_detail = action_for(s)
        queue.append({
            "severity": str(s.get("priority") or "unknown").lower(),
            "title": _redact("%s (%s)" % (s.get("name") or "item",
                                          s.get("kind") or "security")),
            "detail": _redact(s.get("detail") or "")[:300],
            "source": str(s.get("kind") or "versions"),
            "image": _redact(s.get("image") or "")[:160],
            "fixable_critical": _int(s.get("fixable_critical")),
            "fixable_high": _int(s.get("fixable_high")),
            "kev": _int(s.get("kev")),
            "kev_ids": [_redact(x) for x in (s.get("kev_ids") or [])[:5]],
            "action": action,
            "action_detail": action_detail,
        })
    alerts = None
    try:
        data = _get_json("http://127.0.0.1:9093/api/v2/alerts", timeout=3)
        if isinstance(data, list):
            active = [a for a in data if isinstance(a, dict) and
                      (a.get("status") or {}).get("state") == "active"]
            alerts = len(active)
            alert_items = []
            for a in active[:5]:
                labels = a.get("labels") or {}
                alert_items.append({
                    "severity": str(labels.get("severity") or "high").lower(),
                    "title": _redact(labels.get("alertname") or "Alert"),
                    "detail": _redact((a.get("annotations") or {})
                                      .get("summary") or "Firing alert")[:300],
                    "source": "alertmanager",
                    "action": "CHECK: open Alertmanager",
                    "action_detail": ("Firing alert from Alertmanager. "
                                      "Open Alertmanager/Prometheus, "
                                      "confirm what is firing and why, "
                                      "fix the cause; do not silence "
                                      "without checking."),
                })
            # KEV items always first (B-034/B-043); firing alerts
            # follow them, ahead of the rest of the queue.
            kev_count = sum(1 for q in queue if q.get("kev"))
            queue = (queue[:kev_count] + alert_items
                     + queue[kev_count:])[:15]
    except Exception:
        alerts = None
    blocked = _prom_scalar("pihole_ads_percentage_today")
    out = {"state": "unknown", "totals": totals, "queue": queue,
           "fixable_meaning": ("Fixable means Grype knows a patched package "
                               "version exists. It does not mean upstream has "
                               "published a patched image to pull."),
           "alertmanager_alerts": alerts,
           "pihole_blocked_today_pct": round(blocked, 2)
           if blocked is not None else None}
    unknown_items = [s for s in items
                     if str(s.get("priority") or "").lower() == "unknown"]
    proven_items = [s for s in items
                    if str(s.get("priority") or "").lower()
                    in ("critical", "high", "medium", "low")]
    if totals["kev"]:
        out["state"] = "red"
    elif totals["critical"] is None or stale:
        out["state"] = "unknown"
    elif totals["critical"] or totals["high"] or alerts or proven_items:
        out["state"] = "yellow"
    elif alerts is None or unknown_items:
        # A zero total beside an unknown security item (unscanned,
        # drift, stale manifest, host browser, ...) is unknown,
        # never a green all-clear.
        out["state"] = "unknown"
    else:
        out["state"] = "green"
    return out


# ---------------- clients (Fing + Pi-hole) ----------------

def _clients():
    out = {"state": "unknown", "total": None, "up": None, "down": None,
           "devices": [], "pihole_clients_24h": None}
    clients = _prom_scalar("pihole_unique_clients")
    if clients is not None:
        out["pihole_clients_24h"] = int(clients)
    try:
        key = (HERE / "fing_api_key").read_text().strip()
    except Exception:
        key = ""
    if not key:
        return out
    try:
        data = _get_json("http://127.0.0.1:49090/1/devices?auth=" +
                         urllib.request.quote(key), timeout=5)
    except Exception:
        return out
    cfg = _read_json("local_config.json") or {}
    known_by_mac = {}
    for entry in cfg.get("known_devices") or []:
        if isinstance(entry, dict) and entry.get("mac") and entry.get("name"):
            known_by_mac[str(entry["mac"]).strip().lower()] = entry
    ignored_ips = {str(x) for x in cfg.get("ignored_device_ips") or []}
    devices = []
    for d in data.get("devices") or []:
        if not isinstance(d, dict):
            continue
        raw_name = str(d.get("name") or "").strip()
        make = str(d.get("make") or "").strip()
        model = str(d.get("model") or "").strip()
        dtype = str(d.get("type") or "unknown").strip() or "unknown"
        known = known_by_mac.get(str(d.get("mac") or "").strip().lower(), {})
        ignored = str(d.get("ip") or "") in ignored_ips or known.get("ignored") is True
        if known.get("name"):
            name, identity, is_known = str(known["name"]), "known-device table", True
        elif raw_name and not _IPV4.fullmatch(raw_name) and not _MAC.fullmatch(raw_name):
            # Friendly aliases for opaque but safely identified names.
            if raw_name.lower() == "raspberrypi":
                name = "gatekeeper"
            elif make and model and len(raw_name) >= 24 and raw_name.isalnum():
                name = "%s %s" % (make, model)
            else:
                name = raw_name
            identity, is_known = "Fing name/make/model", True
        elif make:
            label_type = dtype.lower().replace("_", " ")
            name = "%s %s" % (make, label_type if label_type != "unknown" else "device")
            identity, is_known = "Fing make/type", True
        elif ignored:
            name, identity, is_known = "Ignored virtual device", "ignore list", True
        else:
            name, identity, is_known = "Unnamed device", "unidentified", False
        devices.append({
            "name": _redact(name)[:64],
            "state": str(d.get("state") or "unknown").upper(),
            "type": _redact(str(known.get("type") or dtype))[:48],
            "make_model": _redact(" ".join(x for x in (make, model) if x))[:80],
            "identity": identity,
            "known": is_known,
            "ignored": ignored,
            "last_changed": str(d.get("last_changed") or ""),
        })
    devices.sort(key=lambda x: (x["state"] != "UP", x["name"].lower()))
    up = sum(1 for d in devices if d["state"] == "UP")
    out.update({"total": len(devices), "up": up,
                "down": len(devices) - up, "devices": devices,
                "unknown_count": sum(1 for d in devices if not d["known"]),
                "state": "green" if devices else "unknown"})
    return out


# ---------------- dependencies ----------------

def _container_state(containers, *needles):
    """State of a container matched by whole name segment (B-045 D).

    Substring matching read Pi-hole green from pihole-exporter
    alone with the pihole container absent. A needle matches only
    as a whole segment: exact name, a [-_]-delimited segment, or
    that segment plus a compose replica suffix (-1, _2). So
    "pihole" matches pihole / x-pihole-1, never pihole-exporter;
    Fing is matched as "fingagent" (live name FingAgent).
    Absent = unknown, never green.
    """
    for c in containers:
        name = c["name"].lower()
        if any(re.search(r"(^|[-_])" + re.escape(n) +
                         r"([-_]\d+)?$", name) for n in needles):
            if c["state"] != "running" or c["health"] == "unhealthy":
                return "red"
            return "green"
    return "unknown"



def _dependencies(gk, exit_node):
    containers, docker_ok = [], False
    ok, raw = _run(["docker", "ps", "-a", "--format", "{{json .}}"],
                   timeout=6)
    if ok:
        docker_ok = True
        for line in raw.splitlines():
            try:
                row = json.loads(line)
            except Exception:
                continue
            health = str(row.get("HealthStatus") or "").strip()
            if not health:
                m = re.search(r"\((healthy|unhealthy|health: starting)\)",
                              str(row.get("Status") or ""))
                health = m.group(1).replace("health: ", "") if m else "none"
            containers.append({"name": str(row.get("Names") or ""),
                               "state": str(row.get("State") or "unknown"),
                               "health": health})
    containers.sort(key=lambda c: c["name"].lower())
    failed = None
    ok, raw = _run(["systemctl", "--failed", "--no-legend", "--plain"],
                   timeout=5)
    if ok:
        failed = [ln.split()[0] for ln in raw.splitlines() if ln.split()]
    targets_up = targets_total = None
    try:
        d = _get_json("http://127.0.0.1:9090/api/v1/targets", timeout=3)
        active = (d.get("data") or {}).get("activeTargets") or []
        targets_total = len(active)
        targets_up = sum(1 for t in active if t.get("health") == "up")
    except Exception:
        pass

    def container_state(*needles):
        return _container_state(containers, *needles)

    gk_state = "green" if gk.get("ok") is True else \
        "red" if gk.get("configured") else "unknown"
    prom_state = "unknown" if targets_total is None else \
        "green" if targets_up == targets_total else "yellow"
    dep_map = [
        {"from": "deathstar.core", "to": "Pi-hole DNS",
         "label": "LAN DNS", "state": container_state("pihole")},
        {"from": "Pi-hole DNS", "to": "Unbound",
         "label": "upstream resolver", "state": container_state("unbound")},
        {"from": "deathstar.core", "to": "gatekeeper",
         "label": "unlock appliance", "state": gk_state},
        {"from": "gatekeeper", "to": "deathstar.core",
         "label": "disk unlock", "state": gk_state},
        {"from": "deathstar.core", "to": "Tailscale exit node",
         "label": "remote access",
         "state": exit_node.get("state") or "unknown"},
        {"from": "deathstar.core", "to": "Prometheus",
         "label": "metrics", "state": container_state("prometheus")},
        {"from": "Prometheus", "to": "Alertmanager",
         "label": "alerts", "state": container_state("alertmanager")},
        {"from": "Prometheus", "to": "scrape targets",
         "label": "monitoring", "state": prom_state},
        {"from": "deathstar.core", "to": "Fing",
         "label": "device discovery", "state": container_state("fingagent", "fing-agent")},
    ]
    # Edge states count too (B-039): a red/unknown map edge --
    # gatekeeper unreachable, exit node down, a missing container --
    # must never sit under a GREEN section header.
    states = [m["state"] for m in dep_map]
    if failed is None or not docker_ok or targets_total is None:
        states.append("unknown")
    if failed:
        states.append("red")
    if any(c["state"] != "running" or c["health"] == "unhealthy"
           for c in containers):
        states.append("red")
    if targets_total is not None and targets_up != targets_total:
        states.append("yellow")
    if not states:
        states.append("green")
    return {"state": _worst(states),
            "systemd_failed": len(failed) if failed is not None else None,
            "systemd_failed_units": failed or [],
            "containers": containers,
            "prometheus_targets_up": targets_up,
            "total": targets_total,
            "map": dep_map}


# ---------------- power / thermal ----------------

def _orphan_watchdog():
    """B-042 busy-loop watchdog state; comm/cpu/age only, no cmdlines.

    Missing/stale state is unknown, never an all-clear: a watchdog
    that stopped running is exactly how Dec 25-26 stayed silent.
    """
    try:
        data = json.loads(
            (HERE / "orphan_watchdog_state.json").read_text())
        last_run = float(data["last_run"])
    except Exception:
        return {"state": "unknown",
                "detail": "watchdog state unreadable; not proven running",
                "last_run_age_s": None, "candidates": [],
                "last_cleanup": None}
    age = max(0, int(time.time() - last_run))
    candidates = []
    raw = data.get("candidates")
    if isinstance(raw, dict):
        for entry in raw.values():
            if isinstance(entry, dict):
                candidates.append({
                    "comm": str(entry.get("comm", "unknown"))[:40],
                    "cpu_pct_one_core": entry.get("cpu"),
                    "age_s": entry.get("age_s"),
                    "strikes": entry.get("strikes"),
                    "headless_browser":
                        bool(entry.get("headless_browser"))})
    cleanup = data.get("last_cleanup")
    if isinstance(cleanup, dict):
        cleanup = {"at_age_s": max(0, int(time.time()
                                           - float(cleanup.get("at", 0)))),
                   "comm": str(cleanup.get("comm", "unknown"))[:40],
                   "reason": str(cleanup.get("reason", ""))[:120],
                   "result": str(cleanup.get("result", ""))[:80]}
    else:
        cleanup = None
    if age > 15 * 60:
        state = "unknown"
        detail = ("watchdog last ran %ds ago (>15m); not proven "
                  "running" % age)
    elif candidates:
        state = "yellow"
        detail = ("%d sustained busy-loop candidate(s) tracked; "
                  "capture/alert/cleanup per B-042 rules"
                  % len(candidates))
    else:
        state = "green"
        detail = "watchdog running; no sustained busy-loop candidates"
    return {"state": state, "detail": detail, "last_run_age_s": age,
            "candidates": candidates, "last_cleanup": cleanup}


def _power():
    cpu = nvme = fan = None
    try:
        cpu = round(int(Path("/sys/class/thermal/thermal_zone0/temp")
                        .read_text().strip()) / 1000, 1)
    except Exception:
        pass
    try:
        for hwmon in sorted(Path("/sys/class/hwmon").glob("hwmon*")):
            try:
                name = (hwmon / "name").read_text().strip()
            except Exception:
                continue
            if name == "nvme":
                nvme = round(int((hwmon / "temp1_input")
                                 .read_text().strip()) / 1000, 1)
            elif name == "pwmfan":
                fan = int((hwmon / "fan1_input").read_text().strip())
            if cpu is None and name == "cpu_thermal":
                cpu = round(int((hwmon / "temp1_input")
                                .read_text().strip()) / 1000, 1)
    except Exception:
        pass
    throttled_now, history = None, []
    ok, raw = _run(["sudo", "-n", "vcgencmd", "get_throttled"], timeout=3)
    if ok:
        try:
            bits = int(raw.split("=")[1], 16)
            throttled_now = bool(bits & 0xF)
            names = ["under-voltage occurred",
                     "arm frequency capping occurred",
                     "throttling occurred",
                     "soft temperature limit occurred"]
            history = [names[i] for i in range(4) if bits & (1 << (16 + i))]
        except Exception:
            pass
    if throttled_now or (cpu is not None and cpu >= 85):
        thermal_state = "red"
    elif cpu is not None and cpu >= 80:
        thermal_state = "yellow"
    elif cpu is None and throttled_now is None:
        thermal_state = "unknown"
    else:
        thermal_state = "green"
    # Since-boot throttling history alone is reported, not alarmed:
    # those bits persist until reboot long after the event ends.
    # UPS remains genuinely unknown, so the combined card is yellow
    # when thermals are known-good -- not unknown, and not all-clear.
    if thermal_state == "red":
        state = "red"
    elif thermal_state == "unknown":
        state = "unknown"
    else:
        state = "yellow"
    if thermal_state == "green" and throttled_now is None:
        detail = ("Thermal state is green; throttling state is "
                  "unreadable (vcgencmd failed), so throttling is "
                  "unknown, not proven inactive; UPS state is "
                  "unknown because no UPS monitoring is configured")
    elif thermal_state == "green":
        detail = ("Thermal state is green and throttling is not active; "
                  "UPS state is unknown because no UPS monitoring is "
                  "configured")
    elif thermal_state == "yellow":
        detail = ("Thermal state needs attention; UPS state is unknown "
                  "because no UPS monitoring is configured")
    elif thermal_state == "red":
        detail = ("Thermal state is red; UPS state is unknown because "
                  "no UPS monitoring is configured")
    else:
        detail = "Thermal and UPS state are unknown"
    return {"state": state, "thermal_state": thermal_state,
            "detail": detail,
            "ups": {"state": "unknown",
                    "detail": "no UPS monitoring configured"},
            "cpu_temp_c": cpu, "nvme_temp_c": nvme, "fan_rpm": fan,
            "throttled_now": throttled_now,
            "throttled_history": history,
            "orphan_watchdog": _orphan_watchdog()}


# ---------------- assembly ----------------

def _diagnostics(p):
    """Redacted plain text: counts/states only, no peer/client names."""
    fam, ex, un = p["family"], p["exit_node"], p["unlock"]
    bk, up, cl = p["backup"], p["updates"], p["clients"]
    sec, dep, pw = p["security"], p["dependencies"], p["power"]
    totals = sec["totals"]
    lines = [
        "Death Star Command Center diagnostics",
        "Overall: %s (%s)" % (fam["state"], fam["label"]),
        "Exit node: %s; advertised=%s; forwarding=%s; mtu=%s; "
        "eth_mtu=%s; peers online %d/%d; health warnings %d" % (
            ex["state"], ex["advertised"], ex["forwarding"], ex["mtu"],
            ex["eth_mtu"],
            sum(1 for x in ex["peers"] if x["online"]), len(ex["peers"]),
            len(ex["health"])),
        "Unlock: %s; gatekeeper api ok=%s; unlock service=%s; "
        "api service=%s; tailscale=%s; enrolled=%s; "
        "pending test reboot=%s; unlock proven=%s" % (
            un["state"], un["gatekeeper_api_ok"], un["unlock_service"],
            un["api_service"], un["tailscale_state"],
            un["enrolled"]["count"] if un["enrolled"]["ok"] else "unknown",
            un["pending_test_reboot"],
            un.get("unlock_proven_date") or un.get("unlock_proven")),
        "Backup: %s; proof=%s; marker present=%s; last known=%s; "
        "age_days=%s; next_due=%s" % (
            bk["state"], bk.get("proof_state"), bk["marker_present"],
            bk["last_known"], bk.get("age_days"), bk.get("next_due")),
        "Updates: %s; core upgradable=%s security=%s reboot=%s; "
        "gatekeeper upgradable=%s reboot=%s; containers current %s/%s" % (
            up["state"], up["core"]["upgradable"], up["core"]["security"],
            up["core"]["reboot_required"], up["gatekeeper"]["upgradable"],
            up["gatekeeper"]["reboot_required"],
            up["docker"]["containers_current"],
            up["docker"]["containers_total"]),
        "Clients: %s; total=%s up=%s down=%s; pihole clients 24h=%s" % (
            cl["state"], cl["total"], cl["up"], cl["down"],
            cl["pihole_clients_24h"]),
        "Security: %s; fixable critical=%s high=%s kev=%s; "
        "alertmanager alerts=%s; pihole blocked today pct=%s" % (
            sec["state"], totals["critical"], totals["high"],
            totals["kev"], sec["alertmanager_alerts"],
            sec["pihole_blocked_today_pct"]),
        "Dependencies: %s; systemd failed=%s; containers %d (%d running); "
        "prometheus targets %s/%s" % (
            dep["state"], dep["systemd_failed"], len(dep["containers"]),
            sum(1 for c in dep["containers"] if c["state"] == "running"),
            dep["prometheus_targets_up"], dep["total"]),
        "Power: %s; thermal=%s; ups unknown (no UPS monitoring "
        "configured); cpu_temp_c=%s; nvme_temp_c=%s; fan_rpm=%s; "
        "throttled now=%s; history=%s" % (
            pw["state"], pw.get("thermal_state"), pw["cpu_temp_c"],
            pw["nvme_temp_c"],
            pw["fan_rpm"], pw["throttled_now"],
            ", ".join(pw["throttled_history"]) or "none"),
    ]
    for item in fam["items"]:
        lines.append("- %s: %s -- %s" % (item["label"], item["state"],
                                         item["detail"]))
    return _redact("\n".join(lines))


def _section(fn, fallback_state="unknown"):
    try:
        return fn()
    except Exception:
        return None


def _build():
    # Versions data comes through versions_tab.versions_payload(),
    # which re-applies the live manifest/scan overlay on the cache
    # (B-020 P2 rule; app.security_summary does the same) and starts
    # a refresh when the cache is stale. Reading raw
    # versions_cache.json here let Command Security/Updates read
    # GREEN over a newer scan, an unscanned rebuild, or a monitor
    # inventory_error that the Versions tab already showed (B-039).
    # If the overlay cannot be read, versions stays None and the
    # sections report unknown -- never a raw-cache all-clear.
    versions = None
    try:
        import versions_tab
        versions = versions_tab.versions_payload().get("data")
        if not isinstance(versions, dict):
            versions = None
    except Exception:
        versions = None
    scan = _read_json("image_scan_summary.json")
    # Manifest is read for presence/freshness parity with the versions
    # tab; container currency itself comes from the overlay above.
    _read_json("local_images_manifest.json")
    gk_mod, gk = _gatekeeper()
    exit_node = _section(_exit_node) or {
        "state": "unknown", "advertised": None, "mtu": None,
        "eth_mtu": None, "forwarding": None, "health": [], "peers": [],
        "derp_nearest": None, "detail": "Exit node check failed"}
    unlock = _section(lambda: _unlock(gk_mod, gk)) or {
        "state": "unknown", "gatekeeper_api_ok": False,
        "unlock_service": "unknown", "api_service": "unknown",
        "tailscale_state": "unknown",
        "enrolled": {"ok": False, "count": None, "devices": []},
        "pending_test_reboot": False, "unlock_proven": True,
        "unlock_proven_date": _UNLOCK_PROVEN_DATE,
        "detail": "Unlock check failed"}
    backup = _section(_backup) or {
        "state": "unknown", "marker_present": False,
        "proof_state": "check-failed", "last_known": None,
        "age_days": None, "next_due": None,
        "detail": "Backup check failed"}
    updates = _section(lambda: _updates(versions, gk)) or {
        "state": "unknown",
        "core": {"upgradable": None, "security": None,
                 "reboot_required": None, "checked_at": None},
        "gatekeeper": {"upgradable": None, "reboot_required": None,
                       "eeprom_update": None},
        "docker": {"containers_current": None, "containers_total": None,
                   "security_items": None}, "items": []}
    clients = _section(_clients) or {
        "state": "unknown", "total": None, "up": None, "down": None,
        "devices": [], "pihole_clients_24h": None}
    security = _section(lambda: _security(versions, scan)) or {
        "state": "unknown",
        "totals": {"critical": None, "high": None, "kev": None},
        "queue": [], "alertmanager_alerts": None,
        "pihole_blocked_today_pct": None}
    dependencies = _section(lambda: _dependencies(gk, exit_node)) or {
        "state": "unknown", "systemd_failed": None,
        "systemd_failed_units": [], "containers": [],
        "prometheus_targets_up": None, "total": None, "map": []}
    power = _section(_power) or {
        "state": "unknown", "thermal_state": "unknown",
        "detail": "Power check failed",
        "ups": {"state": "unknown",
                "detail": "no UPS monitoring configured"},
        "cpu_temp_c": None, "nvme_temp_c": None, "fan_rpm": None,
        "throttled_now": None, "throttled_history": []}

    totals = security["totals"]
    items = [
        {"label": "Exit node", "state": exit_node["state"],
         "detail": _redact(exit_node["detail"])},
        {"label": "Unlock", "state": unlock["state"],
         "detail": _redact(unlock["detail"])},
        {"label": "Backup", "state": backup["state"],
         "detail": _redact(backup["detail"])},
        {"label": "Updates", "state": updates["state"],
         "detail": _redact("; ".join(i["detail"]
                                     for i in updates["items"][:3])
                           or "Update state unknown")},
        {"label": "Clients", "state": clients["state"],
         "detail": ("%s devices seen, %s up" % (clients["total"],
                                                clients["up"])
                    if clients["total"] is not None
                    else "Client discovery unavailable")},
        {"label": "Security", "state": security["state"],
         "detail": ("Fixable critical %s, high %s, KEV %s; "
                    "alerts %s" % (totals["critical"], totals["high"],
                                   totals["kev"],
                                   security["alertmanager_alerts"])
                    if totals["critical"] is not None
                    else "Security scan unavailable or stale")},
        {"label": "Dependencies", "state": dependencies["state"],
         "detail": ("Systemd failed %s; containers %d; "
                    "Prometheus targets %s/%s"
                    % (dependencies["systemd_failed"],
                       len(dependencies["containers"]),
                       dependencies["prometheus_targets_up"],
                       dependencies["total"]))},
        {"label": "Power", "state": power["state"],
         "detail": ("Thermal %s: CPU %s C, fan %s rpm, throttled "
                    "now %s; UPS unknown (no monitoring configured)"
                    % (power.get("thermal_state"), power["cpu_temp_c"],
                       power["fan_rpm"], power["throttled_now"]))},
    ]
    state = _worst([i["state"] for i in items])
    labels = {"green": "All clear", "yellow": "Needs attention",
              "red": "Action needed", "unknown": "Status unknown"}
    attention = [i["label"] for i in items if i["state"] != "green"]
    summary = ("Everything checked is green." if state == "green" else
               "Attention: " + ", ".join(attention) + ".")
    payload = {
        "ok": True, "generated_at": time.time(),
        "family": {"state": state, "label": labels[state],
                   "summary": summary, "items": items},
        "exit_node": exit_node, "unlock": unlock, "backup": backup,
        "updates": updates, "clients": clients, "security": security,
        "dependencies": dependencies, "power": power,
    }
    payload["diagnostics"] = {
        "state": state, "label": labels[state],
        "text": _diagnostics(payload)}
    return payload


def invalidate():
    with _lock:
        _cache["data"] = None
        _cache["at"] = 0


def payload():
    """Cached ~30s, stale-on-error, never raises."""
    now = time.time()
    with _lock:
        if _cache["data"] and now - _cache["at"] < _CACHE_SECONDS:
            return _cache["data"]
    try:
        data = _build()
    except Exception as e:  # _build is section-guarded; last resort
        with _lock:
            stale = _cache["data"]
        if stale:
            out = dict(stale)
            out["stale"] = True
            out["error"] = "Command Center refresh failed (%s); " \
                           "showing last good data" % type(e).__name__
            return out
        data = {"ok": False, "generated_at": now,
                "error": "Command Center unavailable",
                "family": {"state": "unknown", "label": "Status unknown",
                           "summary": "Command Center check failed.",
                           "items": []}}
        return data
    with _lock:
        _cache["at"], _cache["data"] = now, data
    return data
