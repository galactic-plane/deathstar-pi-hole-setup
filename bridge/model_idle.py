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
    try:
        st = json.loads(STATE.read_text())
    except Exception:
        return {}
    return st if isinstance(st, dict) else {}
def _write(st):
    # Unique tmp per process/thread: Bridge (reactor/classifier) and
    # watchdog cron share this file, and a shared tmp name lets
    # concurrent writers clobber each other's replace.
    tmp = STATE.with_name("%s.%d.%d.tmp" % (
        STATE.name, os.getpid(), threading.get_ident()))
    try:
        tmp.write_text(json.dumps(st)); tmp.replace(STATE)
    except Exception:
        try: tmp.unlink()
        except Exception: pass
        raise
def _as_float(value):
    try: return float(value or 0)
    except (TypeError, ValueError): return 0.0
def _log(msg):
    try:
        with open(LOG, "a") as f: f.write("%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%S%z"), msg))
    except Exception: pass

def touch(source, busy_seconds=0):
    """Stamp qwen activity. Never raises; returns True if written.

    Callers hold their own locks across this (reactor _CHAT_LOCK is
    acquired before touch(busy) and released after touch() in its
    finally), so a state-write failure here would leak the caller's
    lock and wedge chat/classifier until restart. Best effort only:
    a lost stamp at worst lets the watchdog unload qwen early, and
    Ollama reloads it on next use.
    """
    now = time.time()
    try:
        with _lock:
            # flock serializes the read-modify-write across processes
            # (Bridge vs watchdog cron) so a busy stamp is not lost
            # to a concurrent writer; held only for the file update.
            lock_f = None
            try:
                try:
                    import fcntl
                    lock_f = open(STATE.with_suffix(".lock"), "a+")
                    fcntl.flock(lock_f, fcntl.LOCK_EX)
                except Exception:
                    if lock_f is not None:
                        lock_f.close(); lock_f = None
                st = _read()
                st["last_qwen_activity"] = now; st["last_source"] = source
                if busy_seconds:
                    st[source + "_until"] = now + busy_seconds
                else:
                    st[source + "_until"] = 0  # finished: not in flight
                _write(st)
            finally:
                if lock_f is not None:
                    try:
                        import fcntl
                        fcntl.flock(lock_f, fcntl.LOCK_UN)
                    except Exception:
                        pass
                    lock_f.close()
        return True
    except Exception as e:
        _log("touch %s failed: %s" % (source, e))
        return False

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
        if now < _as_float(st.get(key)):
            return {"ok": True, "action": "deferred", "reason": key + " in flight"}
    loaded = [m for m in _loaded() if (m or "").startswith("qwen3")]
    if not loaded:
        return {"ok": True, "action": "none", "reason": "qwen3 not loaded"}
    last = _as_float(st.get("last_qwen_activity"))
    if not last:
        # Loaded before tracking existed: start idle clock now.
        touch("watchdog-first-seen")
        return {"ok": True, "action": "none", "reason": "first seen loaded, clock started"}
    idle = now - last
    if idle < idle_seconds:
        return {"ok": True, "action": "none", "idle_s": round(idle)}
    # Re-check right before unloading: a chat/classification may
    # have started (busy stamp / newer activity) since the read.
    now = time.time(); st = _read()
    for key in ("classifier_until", "reactor_until"):
        if now < _as_float(st.get(key)):
            return {"ok": True, "action": "deferred", "reason": key + " in flight"}
    if _as_float(st.get("last_qwen_activity")) > last:
        return {"ok": True, "action": "deferred", "reason": "activity resumed"}
    _log("qwen idle cleanup: %.0fs idle (limit %ss)" % (idle, idle_seconds))
    ok = unload_qwen("idle-timeout")
    return {"ok": ok, "action": "cleaned", "idle_s": round(idle)}
