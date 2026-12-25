#!/usr/bin/env python3
"""Bridge Gatekeeper tab: pull read-only status from gatekeeper's API.
URL + token live in local_config.json (0600), never in source or browser."""
import json, threading, time, urllib.request
from pathlib import Path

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
    url = str(cfg.get("gatekeeper_url") or "").rstrip("/")
    token = str(cfg.get("gatekeeper_token") or "")
    if not url or not token:
        return {"ok": False, "error": "Gatekeeper API not configured in local_config.json"}
    try:
        req = urllib.request.Request(url + "/api/v1/status",
                                     headers={"Authorization": "Bearer " + token})
        with urllib.request.urlopen(req, timeout=4) as r:
            data = json.loads(r.read().decode())
        data["fetched_at"] = now
        with _lock:
            _cache["at"], _cache["data"] = now, data
        return data
    except Exception as e:
        with _lock:
            stale = _cache["data"]
        if stale:
            out = dict(stale); out["stale"] = True
            out["error"] = "Gatekeeper unreachable (%s); showing last good data" % e
            return out
        return {"ok": False, "error": "Gatekeeper unreachable: %s" % e}
