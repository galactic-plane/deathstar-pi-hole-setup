"""Reactor Core terminal for the Death Star Bridge.

Free text chats with the Pi's local Ollama model (localhost only).
Input starting with /command runs a fixed, deterministic, read-only
Bridge-side action. No user text ever reaches a shell, the model
never generates commands, and consequential actions (restart,
toggle blocking, update, reboot) are deliberately not commands.
"""
import json
import os
import shutil
import sqlite3
import subprocess
import threading
import time
import urllib.request
from collections import deque
from pathlib import Path
import model_idle

HERE = Path(__file__).resolve().parent
OLLAMA_URL = "http://127.0.0.1:11434/api/chat"
OLLAMA_MODEL = "qwen3:4b-instruct-2507-q4_K_M"
MAX_MESSAGE = 1000
MAX_HISTORY = 8
CHAT_TIMEOUT = 180

COMMANDS = {
    "status": "Pi status: load, temperature, memory, disk, containers",
    "audit": "Run the full Pi audit and report pass / warn / fail",
    "security": "Security updates waiting, with model summaries",
    "versions": "Container versions and update state",
    "containers": "All containers and their state / health",
    "dns": "DNS resolution and DNSSEC fail-closed check",
    "devices": "Fing devices online / total",
    "tailnet": "Tailnet nodes online / offline",
    "gravity": "Gravity age, domain count, blocking state (read-only)",
    "help": "List commands",
    "clear": "Clear the terminal",
}

SYSTEM_PROMPT = """You are the Reactor Core terminal of the Death Star Bridge,
running locally on deathstar.core, Daniel's Raspberry Pi 5 home server
(Pi-hole DNS, monitoring stack, encrypted root). Speak like an Imperial
ship's computer: terse, dry, faintly ominous, but genuinely helpful.
Keep answers short unless asked for detail. You are a small local model;
say so plainly if asked what you are. You cannot run commands, restart
anything, toggle blocking, update, reboot, or access files. The terminal
has fixed read-only commands (/status /audit /security /versions
/containers /dns /devices /tailnet /gravity /help /clear); if Daniel
asks for an action, tell him which command shows the information, or
that consequential actions are not Reactor Core commands. Never claim
you performed an action you did not take. Never invent live readings:
if you don't have a number, direct him to the command that shows it."""

_CHAT_LOCK = threading.Lock()
_RATE_LOCK = threading.Lock()
_RATE = deque()          # timestamps of reactor requests
_AUDIT_CACHE = {"at": 0, "output": None}


def _rate_ok(limit=20, window=60):
    now = time.time()
    with _RATE_LOCK:
        while _RATE and _RATE[0] < now - window:
            _RATE.popleft()
        if len(_RATE) >= limit:
            return False
        _RATE.append(now)
        return True


def _run(cmd, timeout=15):
    try:
        out = subprocess.run(cmd, capture_output=True, text=True,
                             timeout=timeout)
        return out.returncode, (out.stdout + out.stderr).strip()
    except subprocess.TimeoutExpired:
        return 1, "timed out after %ds" % timeout
    except Exception as e:
        return 1, str(e)


def _versions_cache():
    """Versions payload data with a fresh monitoring overlay, or None.

    Reading versions_cache.json directly would serve the manifest/
    scan verdicts baked in when the cache was written: a manifest
    that has since gone stale or been stamped inventory_error
    would still read "current" here. versions_payload() re-overlays
    the live manifest/scan on a copy of the cached containers.
    None must never be read as "no updates": callers say the state
    is unknown instead of giving a false all-clear.
    """
    try:
        import versions_tab
        payload = versions_tab.versions_payload()
        cache = payload.get("data")
        # A failed refresh keeps serving the previous cache with
        # payload["error"] set; discarding it let /security read
        # that stale cache as an all-clear. Carry it through so
        # callers report unknown alongside any last-known items.
        payload_error = payload.get("error") or (
            "versions payload not ok" if payload.get("ok") is False
            else None)
    except Exception:
        return None
    if not isinstance(cache, dict) or not cache.get("checked_at") \
            or not isinstance(cache.get("containers"), list) \
            or not cache["containers"]:
        return None
    if payload_error:
        cache = dict(cache)
        cache["_payload_error"] = str(payload_error)
    return cache


def _fmt_bytes(n):
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return "%.1f %s" % (n, unit)
        n /= 1024.0


def _cmd_status(ctx):
    lines = []
    try:
        load = os.getloadavg()
        lines.append("load        %.2f %.2f %.2f" % load)
    except Exception:
        pass
    rc, out = _run(["vcgencmd", "measure_temp"], timeout=5)
    if rc == 0 and "=" in out:
        lines.append("cpu temp    %s" % out.split("=", 1)[1])
    else:
        try:
            milli = int(Path("/sys/class/thermal/thermal_zone0/temp")
                        .read_text())
            lines.append("cpu temp    %.1f'C" % (milli / 1000.0))
        except Exception:
            pass
    try:
        mem = {}
        for line in Path("/proc/meminfo").read_text().splitlines():
            k, _, v = line.partition(":")
            mem[k] = int(v.split()[0]) * 1024
        used = mem["MemTotal"] - mem["MemAvailable"]
        lines.append("memory      %s / %s (%.0f%%)"
                     % (_fmt_bytes(used), _fmt_bytes(mem["MemTotal"]),
                        used * 100.0 / mem["MemTotal"]))
    except Exception:
        pass
    try:
        du = shutil.disk_usage("/")
        lines.append("disk /      %s / %s (%.0f%%)"
                     % (_fmt_bytes(du.used), _fmt_bytes(du.total),
                        du.used * 100.0 / du.total))
    except Exception:
        pass
    rc, out = _run(["docker", "ps", "-q"], timeout=10)
    if rc == 0:
        lines.append("containers  %d running" % len(out.splitlines()))
    rc, out = _run(["uptime", "-p"], timeout=5)
    if rc == 0:
        lines.append("uptime      %s" % out.replace("up ", ""))
    return "\n".join(lines) or "status unavailable"


def _cmd_audit(ctx):
    now = time.time()
    if _AUDIT_CACHE["output"] and now - _AUDIT_CACHE["at"] < 60:
        return _AUDIT_CACHE["output"] + "\n(cached, <60s old)"
    rc, out = _run([str(Path.home() / "pi-audit.sh")], timeout=240)
    verdict = ""
    problems = []
    for line in out.splitlines():
        if line.startswith("Verdict:"):
            verdict = line
        elif "[FAIL]" in line or "[WARN]" in line:
            problems.append(line.strip())
    lines = [verdict or ("audit exit %d" % rc)]
    lines += problems[:20] or ["no failures or warnings"]
    text = "\n".join(lines)
    _AUDIT_CACHE.update(at=now, output=text)
    return text


def _cmd_security(ctx):
    cache = _versions_cache()
    if cache is None:
        return ("versions cache missing or unreadable; security update "
                "state unknown. Open the Versions tab to check.")
    # Only high priority is a security update. Older caches list every
    # update under security_updates, so filter here as well as in the
    # producer; normal/unknown belong in "Other updates" only, once.
    sec = [u for u in cache.get("security_updates") or []
           if isinstance(u, dict) and u.get("priority") == "high"]
    seen = {u.get("name") for u in sec}
    for c in cache.get("containers") or []:
        if not isinstance(c, dict):
            continue
        upd = c.get("update") or {}
        if upd.get("state") in ("update", "repushed") \
                and upd.get("priority") == "high" \
                and c.get("name") not in seen:
            # security_updates absent/stale vs containers: don't let a
            # high-priority container hide behind an empty list.
            sec.append({"name": c.get("name"), "current": upd.get("tag"),
                        "latest": upd.get("latest"),
                        "advisory_count": upd.get("advisory_count"),
                        "max_cvss": upd.get("max_cvss"),
                        "model_summary": upd.get("model_summary"),
                        "release_url": upd.get("release_url")})
            seen.add(c.get("name"))
    # Unknown is not an all-clear: a stale/error-marked manifest,
    # stale scan, or unproven upstream state must say unknown here,
    # never hide behind "no high-priority updates".
    unknowns = [u for u in cache.get("security_updates") or []
                if isinstance(u, dict) and u.get("priority") == "unknown"]
    unknown_names = {u.get("name") for u in unknowns}
    for c in cache.get("containers") or []:
        if not isinstance(c, dict):
            continue
        upd = c.get("update") or {}
        # Registry "error" rows (incl. old caches written without a
        # priority) are unknown here too: a failed check must never
        # read as an all-clear.
        if upd.get("state") in ("unknown", "error") \
                and upd.get("priority") in ("unknown", None) \
                and c.get("name") not in unknown_names \
                and c.get("name") not in seen:
            unknowns.append({"name": c.get("name"),
                             "detail": upd.get("priority_detail")
                             or upd.get("detail")})
            unknown_names.add(c.get("name"))
    if cache.get("_payload_error"):
        unknowns.append({
            "name": "Versions refresh",
            "detail": ("last Versions refresh failed (%s); the items "
                       "above are the previous results, so current "
                       "security state is unknown, not all-clear"
                       % cache["_payload_error"])})
    lines = []
    if not sec and not unknowns:
        lines.append("No high-priority security updates waiting.")
    elif unknowns and not sec:
        lines.append("Security update state unknown - not an all-clear:")
    for u in sec:
        lines.append("SECURITY  %s  %s -> %s" % (
            u.get("name", "?"), u.get("current") or "?",
            u.get("latest") or "newer"))
        bits = []
        if u.get("advisory_count"):
            bits.append("%d advisories" % u["advisory_count"])
        if u.get("max_cvss") is not None:
            bits.append("max CVSS %.1f" % u["max_cvss"])
        if bits:
            lines.append("          " + ", ".join(bits))
        # Producer now writes model_summary; older caches wrote summary.
        summary = u.get("model_summary") or u.get("summary")
        if summary:
            lines.append("          " + summary)
        if u.get("release_url"):
            lines.append("          " + u["release_url"])
    for u in unknowns:
        lines.append("UNKNOWN   %s" % (u.get("name") or "?"))
        if u.get("detail"):
            lines.append("          " + str(u["detail"]))
    others = [c for c in cache.get("containers") or []
              if isinstance(c, dict)
              and (c.get("update") or {}).get("state") in ("update", "repushed")
              and (c.get("update") or {}).get("priority") != "high"
              and c.get("name") not in seen]
    if others:
        lines.append("Other updates waiting: " + ", ".join(
            "%s (%s)" % (c.get("name"), (c.get("update") or {}).get("priority")
                         or "unknown") for c in others))
    if cache.get("checked_at"):
        age_h = (time.time() - cache["checked_at"]) / 3600.0
        lines.append("(release-notes check %.1fh old)" % age_h)
    return "\n".join(lines)


def _cmd_versions(ctx):
    cache = _versions_cache()
    rows = (cache or {}).get("containers") or []
    if not rows:
        return "versions cache empty; open the Versions tab to check"
    lines = []
    for c in rows:
        u = c.get("update") or {}
        state = u.get("state") or "?"
        if u.get("priority") == "high":
            state = "SECURITY UPDATE"
        elif state == "error":
            state = "unknown (registry error)"
        elif state == "update":
            state = "update (%s)" % (u.get("priority") or "unknown")
        lines.append("%-18s %-42s %s" % (c.get("name", "?"),
                                         c.get("image", "?"), state))
    if cache.get("_payload_error"):
        lines.append("(last Versions refresh failed: %s; rows above "
                     "are the previous results, current state unknown)"
                     % cache["_payload_error"])
    return "\n".join(lines)


def _cmd_containers(ctx):
    rc, out = _run(["docker", "ps", "-a", "--format",
                    "{{.Names}}|{{.Status}}"], timeout=10)
    if rc != 0:
        return "docker unavailable: " + out
    lines = []
    for line in out.splitlines():
        name, _, status = line.partition("|")
        lines.append("%-42s %s" % (name, status))
    return "\n".join(lines) or "no containers"


def _cmd_dns(ctx):
    lines = []
    rc, out = _run(["dig", "+short", "+time=3", "+tries=1",
                    "@127.0.0.1", "example.com"], timeout=8)
    lines.append("example.com        " + (out.splitlines()[0]
                                          if rc == 0 and out else "FAILED"))
    rc, out = _run(["dig", "+time=3", "+tries=1", "@127.0.0.1",
                    "dnssec-failed.org"], timeout=8)
    lines.append("dnssec-failed.org  " + (
        "SERVFAIL (DNSSEC fail-closed, correct)"
        if "status: SERVFAIL" in out else
        "unexpected: " + (out.splitlines()[5] if len(out.splitlines()) > 5
                          else out[:120])))
    rc, out = _run(["docker", "exec", "pihole", "pihole", "status"],
                   timeout=15)
    for line in out.splitlines():
        if "blocking is" in line:
            lines.append("blocking           " + line.strip()
                         .replace("[✓] ", "").replace("Pi-hole ", ""))
    return "\n".join(lines)


def _cmd_devices(ctx):
    fing = (ctx or {}).get("fing") or {}
    if not fing.get("ok"):
        return "Fing unavailable: " + str(fing.get("error") or "unknown")
    lines = ["%d online / %d total" % (fing.get("up", 0),
                                       fing.get("total", 0))]
    for d in (fing.get("devices") or [])[:30]:
        lines.append("%-4s %-28s %s" % (d.get("state", "?"),
                                        (d.get("name") or "?")[:28],
                                        d.get("ip", "")))
    return "\n".join(lines)


def _cmd_tailnet(ctx):
    peers = (ctx or {}).get("peers") or []
    if not peers:
        return "tailnet status unavailable"
    lines = ["%d online / %d nodes" % (
        sum(1 for p in peers if p.get("online")), len(peers))]
    for p in peers:
        lines.append("%-8s %-28s %s" % (
            "online" if p.get("online") else "offline",
            (p.get("name") or "?")[:28], p.get("status", "")))
    return "\n".join(lines)


def _cmd_gravity(ctx):
    lines = []
    db = Path.home() / "pi-hole" / "etc-pihole" / "gravity.db"
    try:
        age_d = (time.time() - db.stat().st_mtime) / 86400.0
        lines.append("gravity.db  %.1f days old, %s"
                     % (age_d, _fmt_bytes(db.stat().st_size)))
        con = sqlite3.connect("file:%s?mode=ro" % db, uri=True, timeout=5)
        try:
            n = con.execute("SELECT COUNT(*) FROM gravity").fetchone()[0]
            lines.append("domains     %s blocked" % format(n, ","))
        finally:
            con.close()
    except Exception as e:
        lines.append("gravity.db  unreadable (%s)" % e)
    rc, out = _run(["docker", "exec", "pihole", "pihole", "status"],
                   timeout=15)
    for line in out.splitlines():
        if "blocking is" in line:
            lines.append("blocking    " + line.strip()
                         .replace("[✓] ", "").replace("Pi-hole ", ""))
    lines.append("(read-only: Reactor Core does not toggle blocking)")
    return "\n".join(lines)


def _cmd_help(ctx):
    lines = ["Fixed read-only commands. Anything else is chat with the "
             "local model.", ""]
    for name, desc in COMMANDS.items():
        lines.append("/%-12s %s" % (name, desc))
    lines.append("")
    lines.append("Not commands, by design: restart, toggle blocking, "
                 "update, reboot, shell.")
    return "\n".join(lines)


_HANDLERS = {
    "status": _cmd_status, "audit": _cmd_audit,
    "security": _cmd_security, "versions": _cmd_versions,
    "containers": _cmd_containers, "dns": _cmd_dns,
    "devices": _cmd_devices, "tailnet": _cmd_tailnet,
    "gravity": _cmd_gravity, "help": _cmd_help,
}


def _chat(message, history):
    if not _CHAT_LOCK.acquire(blocking=False):
        return {"ok": True, "kind": "chat",
                "output": "Core is busy with another inference. "
                          "Stand by and retry."}
    busy = False
    try:
        try:
            model_idle.touch("reactor", busy_seconds=240)
            busy = True
        except Exception:
            pass    # activity tracking must never wedge the chat lock
        msgs = [{"role": "system", "content": SYSTEM_PROMPT}]
        for h in (history or [])[-MAX_HISTORY:]:
            if isinstance(h, dict) and h.get("role") in ("user", "assistant") \
                    and isinstance(h.get("content"), str):
                msgs.append({"role": h["role"],
                             "content": h["content"][:1000]})
        msgs.append({"role": "user", "content": message})
        payload = {"model": OLLAMA_MODEL, "stream": False,
                   "keep_alive": "5m",
                   "options": {"temperature": 0.7, "num_ctx": 4096, "num_thread": 2,
                               "num_predict": 350},
                   "messages": msgs}
        req = urllib.request.Request(
            OLLAMA_URL, data=json.dumps(payload).encode(),
            headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=CHAT_TIMEOUT) as r:
            resp = json.load(r)
        text = ((resp.get("message") or {}).get("content") or "").strip()
        if not text:
            return {"ok": False, "kind": "chat",
                    "output": "Core returned silence. Retry."}
        return {"ok": True, "kind": "chat", "output": text[:4000]}
    except Exception as e:
        return {"ok": False, "kind": "chat",
                "output": "Core unreachable (%s). The model service "
                          "may be restarting." % type(e).__name__}
    finally:
        try:
            if busy:
                model_idle.touch("reactor")
        except Exception:
            pass
        finally:
            _CHAT_LOCK.release()


def handle(message, history=None, ctx=None):
    """One terminal input -> {ok, kind, output[, command]}."""
    if not isinstance(message, str) or not message.strip():
        return {"ok": False, "kind": "error", "output": "empty input"}
    message = message.strip()[:MAX_MESSAGE]
    if not _rate_ok():
        return {"ok": False, "kind": "error",
                "output": "rate limit: 20 inputs/minute. Stand by."}
    if message.startswith("/"):
        parts = message[1:].split()
        name = parts[0].lower() if parts else ""
        if name == "clear":
            return {"ok": True, "kind": "clear", "command": "clear",
                    "output": ""}
        fn = _HANDLERS.get(name)
        if fn is None:
            return {"ok": False, "kind": "command", "command": name,
                    "output": "unknown command /%s. /help lists the "
                              "agreed commands." % name}
        try:
            return {"ok": True, "kind": "command", "command": name,
                    "output": fn(ctx)[:8000]}
        except Exception as e:
            return {"ok": False, "kind": "command", "command": name,
                    "output": "/%s failed: %s" % (name, e)}
    return _chat(message, history)
