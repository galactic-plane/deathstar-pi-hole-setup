#!/usr/bin/env python3
"""Bridge Gatekeeper tab: pull read-only status from gatekeeper's API.
URL + token live in local_config.json (0600), never in source or browser."""
import json, re, threading, time, urllib.request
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
