"""Shared qwen3 activity tracking + idle unload (Reactor Core + classifier).

Watchdog (cron, eye_cleanup.py) unloads qwen3 after ~2 min idle unless a
classification or Reactor chat is in flight (busy-until stamps). Reload is
on demand by Ollama on next use.
"""
import json, os, threading, time, urllib.request
from pathlib import Path
HERE = Path(__file__).resolve().parent
STATE = HERE / "model_activity.json"
LOG = HERE / "eye-cleanup.log"
OLLAMA = "http://127.0.0.1:11434"
QWEN = "qwen3:4b-instruct-2507-q4_K_M"
_lock = threading.Lock()

def _read():
    try: return json.loads(STATE.read_text())
    except Exception: return {}
def _write(st):
    tmp = STATE.with_suffix(".tmp"); tmp.write_text(json.dumps(st)); tmp.replace(STATE)
def _log(msg):
    try:
        with open(LOG, "a") as f: f.write("%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%S%z"), msg))
    except Exception: pass

def touch(source, busy_seconds=0):
    now = time.time()
    with _lock:
        st = _read(); st["last_qwen_activity"] = now; st["last_source"] = source
        if busy_seconds:
            st[source + "_until"] = now + busy_seconds
        else:
            st[source + "_until"] = 0  # finished: no longer in flight
        _write(st)

def _loaded():
    try:
        with urllib.request.urlopen(OLLAMA + "/api/ps", timeout=3) as r:
            return [m.get("name") for m in json.loads(r.read()).get("models", [])]
    except Exception:
        return []

def unload_qwen(reason="idle"):
    try:
        payload = json.dumps({"model": QWEN, "keep_alive": 0}).encode()
        req = urllib.request.Request(OLLAMA + "/api/generate", data=payload,
                                     headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=30) as r: r.read()
        _log("unloaded %s (%s)" % (QWEN, reason)); return True
    except Exception as e:
        _log("unload %s failed (%s): %s" % (QWEN, reason, e)); return False

def cleanup_qwen(idle_seconds=120):
    now = time.time(); st = _read()
    for key in ("classifier_until", "reactor_until"):
        if now < (st.get(key) or 0):
            return {"ok": True, "action": "deferred", "reason": key + " in flight"}
    loaded = [m for m in _loaded() if (m or "").startswith("qwen3")]
    if not loaded:
        return {"ok": True, "action": "none", "reason": "qwen3 not loaded"}
    last = st.get("last_qwen_activity")
    if not last:
        # Loaded before tracking existed: start idle clock now.
        touch("watchdog-first-seen")
        return {"ok": True, "action": "none", "reason": "first seen loaded, clock started"}
    idle = now - last
    if idle < idle_seconds:
        return {"ok": True, "action": "none", "idle_s": round(idle)}
    _log("qwen idle cleanup: %.0fs idle (limit %ss)" % (idle, idle_seconds))
    ok = unload_qwen("idle-timeout")
    return {"ok": ok, "action": "cleaned", "idle_s": round(idle)}
