#!/usr/bin/env python3
"""Bridge Gatekeeper tab: status, cleanup and allowlisted actions
via gatekeeper's API. URL + token live in local_config.json (0600),
never in source or browser; the browser only talks to the Bridge
(passkey session), the Bridge holds the gatekeeper token."""
import json, re, socket, threading, time, urllib.error, urllib.request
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

# B-033 token transport: the gatekeeper API is http-only on the
# LAN/tailnet (private address, port 8787; no TLS listener), so the
# bearer token crosses only that trusted private network in
# cleartext -- documented, not hidden. If gatekeeper ever serves
# https, put the https URL in local_config.json and it is used
# as-is. What must never happen is a redirect carrying the token
# elsewhere: urllib's default opener forwards Authorization on
# redirects, so this opener refuses redirects outright (a 3xx
# surfaces as an HTTPError, token never re-sent).
class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None

_OPENER = urllib.request.build_opener(_NoRedirect)

# Client-side failure throttling for the polling GETs (status /
# enrolled): after a failure, suppress repeat fetches with capped
# exponential backoff so a down gatekeeper is not hammered every
# poll; stale/error data is returned meanwhile. User-initiated
# POST actions are never throttled.
_fail = {"count": 0, "next_at": 0.0, "error": None}

def _backoff_remaining():
    with _lock:
        return max(0.0, _fail["next_at"] - time.monotonic())

def _note_success():
    with _lock:
        _fail.update(count=0, next_at=0.0, error=None)

def _note_failure(error):
    with _lock:
        _fail["count"] += 1
        delay = min(60.0, 5.0 * (2 ** min(_fail["count"] - 1, 4)))
        _fail["next_at"] = time.monotonic() + delay
        _fail["error"] = str(error)
        return delay

def _is_timeout(exc):
    if isinstance(exc, (TimeoutError, socket.timeout)):
        return True
    reason = getattr(exc, "reason", None)
    return isinstance(reason, (TimeoutError, socket.timeout)) or \
        "timed out" in str(exc).lower()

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
    remaining = _backoff_remaining()
    if remaining > 0:
        with _lock:
            stale = _cache["data"]
            last_error = _fail["error"]
        if stale:
            out = dict(stale); out["stale"] = True
            out["configured"] = True
            out["error"] = ("Gatekeeper unreachable (%s); showing "
                            "last good data; retry throttled %.0fs"
                            % (last_error, remaining))
            return out
        return {"ok": False, "configured": True,
                "error": "Gatekeeper unreachable: %s; retry "
                         "throttled %.0fs" % (last_error, remaining),
                "retry_after_seconds": round(remaining, 1)}
    try:
        req = urllib.request.Request(url + "/api/v1/status",
                                     headers={"Authorization": "Bearer " + token})
        with _OPENER.open(req, timeout=4) as r:
            data = json.loads(r.read().decode())
        _note_success()
        data["fetched_at"] = now
        data["configured"] = True
        with _lock:
            _cache["at"], _cache["data"] = now, data
        return data
    except Exception as e:
        _note_failure(e)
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
    is_post = body is not None
    if not is_post:
        remaining = _backoff_remaining()
        if remaining > 0:
            with _lock:
                last_error = _fail["error"]
            return {"ok": False, "configured": True,
                    "error": "Gatekeeper unreachable: %s; retry "
                             "throttled %.0fs" % (last_error, remaining),
                    "retry_after_seconds": round(remaining, 1)}
    req = urllib.request.Request(
        url + path,
        data=json.dumps(body).encode() if is_post else None,
        headers={"Authorization": "Bearer " + token,
                 "Content-Type": "application/json"},
        method="POST" if is_post else "GET")
    try:
        with _OPENER.open(req, timeout=timeout) as r:
            out = json.loads(r.read().decode())
        if not is_post:
            _note_success()
        return out
    except urllib.error.HTTPError as e:
        # Includes refused redirects (3xx): Authorization was not
        # forwarded anywhere.
        if not is_post:
            _note_failure("HTTP %d" % e.code)
        try:
            return json.loads(e.read().decode())
        except Exception:
            return {"ok": False, "error": "gatekeeper HTTP %d" % e.code}
    except Exception as e:
        if not is_post:
            _note_failure(e)
        if is_post and _is_timeout(e):
            # B-033 timeout honesty: the request may have reached
            # gatekeeper and the job may still be running. Never
            # report a plain failure the user might retry into a
            # double-run; report unknown/possibly-running.
            return {"ok": False, "configured": True, "unknown": True,
                    "state": "unknown", "running": None,
                    "may_have_applied": True,
                    "error": "Timed out waiting for gatekeeper; the "
                             "action may still be running -- check "
                             "the Gatekeeper tab / job state before "
                             "retrying, do not assume it failed"}
        if is_post:
            return {"ok": False, "configured": True, "unknown": True,
                    "state": "unknown", "running": None,
                    "may_have_applied": True,
                    "error": "Gatekeeper request outcome unknown "
                             "(%s); check the Gatekeeper tab / job "
                             "state before retrying" % e}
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

# ---------------- enrolled unlock devices ----------------
# Proxy for gatekeeper's enrolled-device allowlist. The token stays
# server-side (local_config.json, re-read per call via _endpoint, so a
# placeholder config reports "not configured" instead of fetching a
# placeholder URL). Enrolled IPs are returned to the passkey-admin
# Bridge UI only; they are needed to manage the allowlist.
import ipaddress as _ipaddress

_enrolled_cache = {"at": 0, "data": None}

def _normalize_enrolled(data):
    """Gatekeeper enrolled response -> {ok, count, devices} or None."""
    if isinstance(data, list):
        raw = data
    elif isinstance(data, dict) and data.get("ok") is True:
        raw = data.get("devices")
        if raw is None:
            raw = data.get("enrolled")
        if not isinstance(raw, list):
            return None
    else:
        return None
    devices = []
    for dev in raw:
        if not isinstance(dev, dict):
            continue
        devices.append({
            "label": str(dev.get("label") or dev.get("name") or "")[:64],
            "ip": str(dev.get("ip") or ""),
            "enabled": dev.get("enabled") is not False,
        })
    return {"ok": True, "count": len(devices), "devices": devices}

def enrolled():
    """Enrolled unlock devices, cached ~5s, stale-on-error.

    A 404 (endpoint not deployed on gatekeeper yet) or any other
    failure returns ok=False with count=None -- unknown, never an
    empty allowlist claimed as fact."""
    now = time.time()
    with _lock:
        if _enrolled_cache["data"] and now - _enrolled_cache["at"] < 5:
            return _enrolled_cache["data"]
    out = _call("/api/v1/enrolled", timeout=4)
    data = _normalize_enrolled(out)
    if data is not None:
        with _lock:
            _enrolled_cache["at"], _enrolled_cache["data"] = now, data
        return data
    with _lock:
        stale = _enrolled_cache["data"]
    if stale:
        out_stale = dict(stale); out_stale["stale"] = True
        return out_stale
    err = out.get("error") if isinstance(out, dict) else None
    return {"ok": False, "count": None, "devices": [],
            "error": err or "enrolled list unavailable"}

# Allowlist checked here so a bad request never leaves the Bridge;
# gatekeeper enforces its own copy too. Synonyms canonicalize to the
# four verbs sent upstream.
ENROLL_ACTIONS = {
    "enroll": "enroll", "add": "enroll", "create": "enroll",
    "revoke": "revoke", "remove": "revoke", "delete": "revoke",
    "enable": "enable", "disable": "disable",
}

def enroll_action(action, ip, label=None):
    verb = ENROLL_ACTIONS.get(action) if isinstance(action, str) else None
    if verb is None:
        return {"ok": False, "error": "unknown action"}
    if not isinstance(ip, str) or not ip.strip():
        return {"ok": False, "error": "invalid ip"}
    try:
        addr = _ipaddress.ip_address(ip.strip())
    except ValueError:
        return {"ok": False, "error": "invalid ip"}
    # Unlock allowlist entries are LAN / tailnet devices only; never
    # unspecified, multicast, loopback or public addresses.
    cgnat = addr in _ipaddress.ip_network("100.64.0.0/10")
    if addr.is_unspecified or addr.is_multicast or addr.is_loopback \
            or not (addr.is_private or cgnat):
        return {"ok": False, "error": "ip not allowed"}
    if label is None:
        label = ""
    if not isinstance(label, str):
        return {"ok": False, "error": "invalid label"}
    label = label.strip()
    if len(label) > 64 or (label and not label.isprintable()):
        return {"ok": False, "error": "invalid label"}
    if verb == "enroll" and not label:
        return {"ok": False, "error": "label required"}
    body = {"action": verb, "ip": str(addr), "label": label}
    out = _call("/api/v1/enrolled", body, timeout=15)
    if isinstance(out, dict) and out.get("ok") is not True \
            and str(out.get("error") or "").lower() in (
                "not found", "gatekeeper http 404"):
        # Older/alternate gatekeeper builds may mount the write verb
        # on /api/v1/enroll; a 404 means nothing was applied upstream,
        # so one fallback attempt cannot double-apply.
        out = _call("/api/v1/enroll", body, timeout=15)
    if isinstance(out, dict) and out.get("ok") is True:
        with _lock:
            _enrolled_cache["data"] = None
            _cache["data"] = None
    return out if isinstance(out, dict) else \
        {"ok": False, "error": "gatekeeper returned invalid response"}
