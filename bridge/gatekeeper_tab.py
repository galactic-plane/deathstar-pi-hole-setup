#!/usr/bin/env python3
"""Bridge Gatekeeper tab: status, cleanup and allowlisted actions
via gatekeeper's API. URL + token live in local_config.json (0600),
never in source or browser; the browser only talks to the Bridge
(passkey session), the Bridge holds the gatekeeper token."""
import json, re, threading, time, urllib.error, urllib.request
from pathlib import Path

# local_config.example.json ships angle-bracket placeholders. Copied
# verbatim they are truthy strings, so the tab tried to fetch
# "<gatekeeper-api-url>/api/v1/status" and read "unreachable"
# instead of the truth: not configured yet.
_PLACEHOLDER = re.compile(
    r"<[^>]*>|placeholder|change[-_ ]?me|replace[-_ ]?me|your[-_]"
    r"|example\.(?:com|org|net)\b|\btodo\b", re.I)

def _is_placeholder(value):
    v = str(value or "").strip()
    return not v or bool(_PLACEHOLDER.search(v))

HERE = Path(__file__).resolve().parent
_cache = {"at": 0, "data": None}
_lock = threading.Lock()

def _config():
    try:
        d = json.loads((HERE / "local_config.json").read_text())
        return d if isinstance(d, dict) else {}
    except Exception:
        return {}

def payload():
    now = time.time()
    with _lock:
        if _cache["data"] and now - _cache["at"] < 4:
            return _cache["data"]
    cfg = _config()
    url = str(cfg.get("gatekeeper_url") or "").strip().rstrip("/")
    token = str(cfg.get("gatekeeper_token") or "").strip()
    if _is_placeholder(url) or _is_placeholder(token) \
            or not url.startswith(("http://", "https://")):
        return {"ok": False, "configured": False,
                "error": "Gatekeeper API not configured in "
                         "local_config.json (gatekeeper_url / "
                         "gatekeeper_token missing or still "
                         "placeholder values)"}
    try:
        req = urllib.request.Request(url + "/api/v1/status",
                                     headers={"Authorization": "Bearer " + token})
        with urllib.request.urlopen(req, timeout=4) as r:
            data = json.loads(r.read().decode())
        data["fetched_at"] = now
        data["configured"] = True
        with _lock:
            _cache["at"], _cache["data"] = now, data
        return data
    except Exception as e:
        with _lock:
            stale = _cache["data"]
        if stale:
            out = dict(stale); out["stale"] = True
            out["configured"] = True
            out["error"] = "Gatekeeper unreachable (%s); showing last good data" % e
            return out
        return {"ok": False, "configured": True,
                "error": "Gatekeeper unreachable: %s" % e}

def _endpoint():
    """(url, token, error-dict-or-None) from local_config.json."""
    cfg = _config()
    url = str(cfg.get("gatekeeper_url") or "").strip().rstrip("/")
    token = str(cfg.get("gatekeeper_token") or "").strip()
    if _is_placeholder(url) or _is_placeholder(token) \
            or not url.startswith(("http://", "https://")):
        return None, None, {"ok": False, "configured": False,
                            "error": "Gatekeeper API not configured in "
                                     "local_config.json"}
    return url, token, None

def _call(path, body=None, timeout=60):
    url, token, err = _endpoint()
    if err:
        return err
    req = urllib.request.Request(
        url + path,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": "Bearer " + token,
                 "Content-Type": "application/json"},
        method="POST" if body is not None else "GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read().decode())
    except urllib.error.HTTPError as e:
        try:
            return json.loads(e.read().decode())
        except Exception:
            return {"ok": False, "error": "gatekeeper HTTP %d" % e.code}
    except Exception as e:
        return {"ok": False, "configured": True,
                "error": "Gatekeeper unreachable: %s" % e}

def cleanup_inventory():
    return _call("/api/v1/cleanup", timeout=120)

# Same allowlist the gatekeeper API enforces; checked here too so a
# bad request never leaves the Bridge.
ACTIONS = ("restart-unlock", "restart-api", "reboot", "update-everything")
CATEGORIES = ("all", "apt_cache", "journal", "tmp", "user_cache",
              "autoremove")

def action(name, category=None, dry_run=False):
    if name == "clean":
        if category not in CATEGORIES:
            return {"ok": False, "error": "unknown category"}
    elif name not in ACTIONS:
        return {"ok": False, "error": "unknown action"}
    timeout = 660 if name == "clean" else 360
    out = _call("/api/v1/actions",
                {"action": name, "category": category,
                 "dry_run": dry_run is True}, timeout=timeout)
    with _lock:
        _cache["data"] = None
    return out
