#!/usr/bin/env python3
"""Orphan busy-loop watchdog for deathstar.core (B-042).

Dec 25-26 2026: orphaned busy-loop process(es), most likely hung
headless Firefox from agent screenshot checks, pinned one full core
each for ~28 hours (CPU 28% -> 54% -> 77%, temp 70-76.5C) until a
reboot cleared them. Nothing alerted and the evidence was lost.

This watchdog runs from cron every 5 minutes and:
  * samples /proc twice to get real per-process CPU (% of one core),
  * tracks sustained offenders across runs (strikes in a state file),
  * on sustained offence: captures evidence first (ps top, docker
    stats, temperature, process/parent detail) to a local 0600 file,
    then alerts through the local Alertmanager (routes to ntfy),
  * auto-cleans ONLY the proven-safe class: a headless browser owned
    by this user that is orphaned (ppid 1, age >= 30 min) or ancient
    (age >= 2 h -- no legitimate screenshot job runs that long),
    busy-looping across 3 consecutive checks. Capture happens before
    any signal; pid+starttime is re-verified before signalling so a
    reused pid is never killed. Everything else is alert-only.

State/captures are machine-local (0600/0700), never staged or
committed. The Bridge Command tab reads the state file and exposes
only comm/cpu/age/strikes -- never cmdlines.
"""
import argparse
import fcntl
import json
import os
import signal
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

BASE = Path(__file__).resolve().parent
DEFAULT_STATE = BASE / "orphan_watchdog_state.json"
DEFAULT_CAPTURE_DIR = BASE / "orphan-captures"
ALERTMANAGER = "http://127.0.0.1:9093/api/v2/alerts"
CLK_TCK = os.sysconf("SC_CLK_TCK")

# Known always-on services: Prometheus total-CPU/temp rules cover
# these; the watchdog exists for orphans, not for paging on ntopng.
ALLOW_COMM = {
    "systemd", "dockerd", "containerd", "tailscaled", "Suricata-Main",
    "suricata", "ntopng", "pihole-FTL", "unbound", "grafana",
    "prometheus", "alertmanager", "node_exporter", "fingagent.bin",
    "ollama", "redis-server", "NetworkManager", "sshd", "cron",
    "blackbox_exporter", "pihole-exporter", "speedtest-exporter",
}
ALLOW_CMDLINE = (
    "network-dashboard/app.py", "eye_cleanup.py", "image_monitor.py",
    "orphan_watchdog.py", "containerd-shim",
)
BROWSER_NAMES = {"firefox", "firefox-esr", "chromium", "chromium-browser",
                 "chrome", "google-chrome", "headless_shell"}


def read_identity(pid):
    """(identity dict | None, "ok"|"missing"|"unreadable") for one pid.

    Stat-only, so identity checks never depend on cmdline/status
    readability. "missing" (gone) is proof of death; "unreadable"
    is NOT -- B-045 B: counting unreadable as dead reported a
    still-running child as cleaned.
    """
    try:
        stat = Path(f"/proc/{pid}/stat").read_text()
    except (FileNotFoundError, ProcessLookupError):
        return None, "missing"
    except (OSError, UnicodeDecodeError):
        return None, "unreadable"
    lpar, rpar = stat.find("("), stat.rfind(")")
    if lpar < 0 or rpar < 0:
        return None, "unreadable"
    rest = stat[rpar + 2:].split()
    try:
        return {"pid": pid, "comm": stat[lpar + 1:rpar],
                "state": rest[0], "ppid": int(rest[1]),
                "pgrp": int(rest[2]), "session": int(rest[3]),
                "tty_nr": int(rest[4]),
                "ticks": int(rest[11]) + int(rest[12]),
                "starttime": int(rest[19])}, "ok"
    except (IndexError, ValueError):
        return None, "unreadable"


def read_proc(pid):
    """Return dict for one pid, or None if it vanished/unreadable."""
    ident, status = read_identity(pid)
    if status != "ok":
        return None
    try:
        cmdline_raw = Path(f"/proc/{pid}/cmdline").read_bytes()
        status_text = Path(f"/proc/{pid}/status").read_text()
    except (OSError, UnicodeDecodeError):
        return None
    uid = None
    for line in status_text.splitlines():
        if line.startswith("Uid:"):
            uid = int(line.split()[1])
            break
    cmdline = [part.decode(errors="replace")
               for part in cmdline_raw.split(b"\0") if part]
    return {"pid": pid, "ppid": ident["ppid"], "comm": ident["comm"],
            "uid": uid, "tty_nr": ident["tty_nr"],
            "ticks": ident["ticks"], "starttime": ident["starttime"],
            "state": ident["state"], "cmdline": cmdline}


def scan_identities():
    """({pid: identity}, [unreadable pids]) for all of /proc.

    A pid vanishing mid-scan is "missing" and ignored; an
    unreadable stat could hide a tree member, so callers that
    need whole-tree proof must treat it as unknown, not absent.
    """
    scanned, unreadable = {}, []
    try:
        entries = os.listdir("/proc")
    except OSError:
        return {}, [-1]
    for entry in entries:
        if not entry.isdigit():
            continue
        ident, status = read_identity(int(entry))
        if status == "ok":
            scanned[ident["pid"]] = ident
        elif status == "unreadable":
            unreadable.append(int(entry))
    return scanned, unreadable


def snapshot():
    procs = {}
    for entry in os.listdir("/proc"):
        if entry.isdigit():
            proc = read_proc(int(entry))
            if proc and proc["cmdline"]:  # skip kernel threads
                procs[proc["pid"]] = proc
    return procs


def age_seconds(proc, uptime=None):
    if uptime is None:
        uptime = float(Path("/proc/uptime").read_text().split()[0])
    return max(0.0, uptime - proc["starttime"] / CLK_TCK)


def is_headless_browser(cmdline):
    if not cmdline:
        return False
    exe = os.path.basename(cmdline[0]).lower()
    if exe not in BROWSER_NAMES and not any(
            os.path.basename(a).lower() in BROWSER_NAMES
            for a in cmdline[:2]):
        return False
    return any(a in ("-headless", "--headless") or
               a.startswith("--headless=") for a in cmdline[1:])


def allowlisted(proc):
    if proc["comm"] in ALLOW_COMM:
        return True
    joined = " ".join(proc["cmdline"])
    return any(s in joined for s in ALLOW_CMDLINE)


def cleanup_eligible(proc, strikes, cfg):
    """The only class ever auto-killed. All conditions required."""
    if proc["uid"] != os.getuid():
        return False, "not owned by watchdog user"
    if not is_headless_browser(proc["cmdline"]):
        return False, "not a headless browser"
    if strikes < cfg["strikes"]:
        return False, "not sustained yet"
    age = proc["age"]
    if proc["ppid"] == 1 and age >= cfg["orphan_min_age"]:
        return True, "orphaned headless browser (ppid 1)"
    if age >= cfg["ancient_min_age"]:
        return True, "ancient headless browser (>=2h)"
    return False, "headless browser but young/parented; alert only"


def descendants(pid, procs):
    kids = {}
    for p in procs.values():
        kids.setdefault(p["ppid"], []).append(p["pid"])
    out, stack = [], list(kids.get(pid, []))
    while stack:
        cur = stack.pop()
        out.append(cur)
        stack.extend(kids.get(cur, []))
    return out


def capture(proc, capture_dir, reason):
    capture_dir.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(capture_dir, 0o700)
    except OSError:
        pass
    stamp = time.strftime("%Y%m%d-%H%M%S")
    path = capture_dir / f"{stamp}-pid{proc['pid']}.txt"
    lines = [f"orphan watchdog capture {stamp} reason={reason}",
             f"pid={proc['pid']} ppid={proc['ppid']} uid={proc['uid']} "
             f"comm={proc['comm']} cpu_pct_one_core={proc.get('cpu'):.1f} "
             f"age_s={proc['age']:.0f}",
             "cmdline: " + " ".join(proc["cmdline"])]
    try:
        temp = int(Path("/sys/class/thermal/thermal_zone0/temp")
                   .read_text()) / 1000
        lines.append(f"cpu_temp_c={temp:.1f}")
    except Exception:
        pass
    for label, cmd in (
            ("ps top", ["ps", "-eo", "pid,ppid,%cpu,etime,comm,args",
                        "--sort=-%cpu"]),
            ("docker stats", ["docker", "stats", "--no-stream",
                              "--format",
                              "{{.Name}} {{.CPUPerc}} {{.MemUsage}}"])):
        try:
            out = subprocess.run(cmd, capture_output=True, text=True,
                                 timeout=20).stdout
            lines.append(f"--- {label} ---\n" +
                         "\n".join(out.splitlines()[:20]))
        except Exception as exc:  # capture must never crash watchdog
            lines.append(f"--- {label} failed: {exc} ---")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as fh:
        fh.write("\n".join(lines) + "\n")
    return str(path)


def post_alert(url, name, severity, summary, description, minutes=15):
    if not url:
        return False
    now = time.time()
    fmt = "%Y-%m-%dT%H:%M:%SZ"
    payload = [{
        "labels": {"alertname": name, "severity": severity,
                   "instance": "deathstar.core"},
        "annotations": {"summary": summary, "description": description},
        "startsAt": time.strftime(fmt, time.gmtime(now)),
        "endsAt": time.strftime(fmt, time.gmtime(now + minutes * 60)),
    }]
    try:
        req = urllib.request.Request(
            url, data=json.dumps(payload).encode(),
            headers={"Content-Type": "application/json"}, method="POST")
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status in (200, 202)
    except Exception as exc:
        print(f"alertmanager post failed: {exc}", file=sys.stderr)
        return False


def terminate_tree(proc, procs, term_timeout=10, kill_timeout=5):
    """SIGTERM then SIGKILL the whole tree; pid-reuse guarded.

    B-044: identity is (pid, starttime) for root AND every
    descendant, re-verified immediately before every signal; a
    reused pid is never signalled; "cleaned" only on proven
    whole-tree death.

    B-045: the passed snapshot is only a hint -- capture() can
    take ~40 s, and a child forked after the snapshot used to
    escape entirely while success was reported (A). The tree is
    therefore re-discovered from a fresh /proc scan, frozen with
    SIGSTOP, and rescanned until no new member appears, before
    SIGTERM/SIGCONT; discovery continues through the TERM/KILL
    waits (a fork-on-TERM child of a process-group-leader root
    is found by pgid even after reparenting). A member whose
    stat is unreadable is unknown, never dead (B), and a member
    whose starttime changed (pid reused) is an honest failure,
    never a clean (C) -- in both cases the pid is not signalled.
    """
    identities = {proc["pid"]: proc["starttime"]}
    for pid in descendants(proc["pid"], procs):
        if pid in procs:
            identities[pid] = procs[pid]["starttime"]
    problems = []

    def note(problem):
        if problem not in problems:
            problems.append(problem)

    # Root identity must still match before any signal at all.
    root_now, root_status = read_identity(proc["pid"])
    if root_status == "unreadable":
        return False, "root stat unreadable; not signalling"
    if root_status != "ok" or root_now["starttime"] != proc["starttime"]:
        return False, "pid identity changed; not signalling"
    # Only a group-leader root's pgid identifies its job tree;
    # a shared pgid (shell job) would implicate unrelated pids.
    root_pgid = root_now.get("pgrp") \
        if root_now.get("pgrp") == proc["pid"] else None
    root_session = root_now.get("session") \
        if root_now.get("session") == proc["pid"] else None

    def status():
        alive, unreadable, reused = {}, [], []
        for pid, starttime in identities.items():
            now, how = read_identity(pid)
            if how == "unreadable":
                unreadable.append(pid)
            elif how == "ok" and now["starttime"] != starttime:
                reused.append(pid)
            elif how == "ok" and now.get("state") != "Z":
                alive[pid] = now
        return alive, unreadable, reused

    def signal_verified(sig, only=None):
        errors = []
        order = [proc["pid"]] + sorted(
            pid for pid in identities if pid != proc["pid"])
        for pid in order:
            if only is not None and pid not in only:
                continue
            now, how = read_identity(pid)
            if how == "unreadable":
                note(f"pid {pid} stat unreadable; not signalled")
                continue
            if how != "ok" or now.get("state") == "Z":
                continue  # gone: nothing to signal
            if now["starttime"] != identities[pid]:
                note(f"pid {pid} reused; not signalled")
                continue
            try:
                os.kill(pid, sig)
            except ProcessLookupError:
                pass
            except OSError as exc:
                errors.append(f"pid {pid}: {exc}")
        return errors

    def discover():
        """Add fresh-scan tree members to identities; return new pids."""
        scanned, unreadable = scan_identities()
        if unreadable:
            note(f"/proc scan unreadable for pids {sorted(unreadable)}; "
                 f"whole-tree proof incomplete")
        new = []
        changed = True
        while changed:
            changed = False
            for pid, ident in scanned.items():
                if pid in identities:
                    continue
                parent = ident["ppid"]
                # Expand only from a verified member: children of a
                # reused pid belong to someone else's tree.
                if parent in identities and parent in scanned \
                        and scanned[parent]["starttime"] == \
                        identities[parent]:
                    identities[pid] = ident["starttime"]
                    new.append(pid)
                    changed = True
                elif ((root_pgid is not None
                       and ident.get("pgrp") == root_pgid)
                      or (root_session is not None
                          and ident.get("session") == root_session)) \
                        and ident["starttime"] >= proc["starttime"]:
                    identities[pid] = ident["starttime"]
                    new.append(pid)
                    changed = True
        return new

    def freeze():
        """SIGSTOP the tree and rescan until membership is stable.

        Stopped members cannot fork, so once a full scan after
        stopping finds no new member, the tree is closed.
        """
        stable = 0
        deadline = time.time() + 5
        while time.time() < deadline:
            new = discover()
            alive, unreadable, reused = status()
            for pid in unreadable:
                note(f"pid {pid} stat unreadable; death not proven")
            for pid in reused:
                note(f"pid {pid} reused; death not proven")
            if unreadable or reused:
                return False
            if not alive:
                return True
            to_stop = [pid for pid, now in alive.items()
                       if now.get("state") not in ("T", "t")]
            if to_stop:
                signal_verified(signal.SIGSTOP, only=set(to_stop))
                stable = 0
            elif new:
                stable = 0
            else:
                stable += 1
                if stable >= 2:
                    return True
            time.sleep(0.05)
        note("tree did not freeze/stable within 5s")
        return False

    def wait_dead(timeout, sig_for_new):
        """Poll to deadline; signal newly discovered members too."""
        deadline = time.time() + timeout
        while True:
            new = discover()
            if new and sig_for_new is not None:
                signal_verified(sig_for_new, only=set(new))
                if sig_for_new == signal.SIGTERM:
                    signal_verified(signal.SIGCONT, only=set(new))
            alive, unreadable, reused = status()
            for pid in unreadable:
                note(f"pid {pid} stat unreadable; death not proven")
            for pid in reused:
                note(f"pid {pid} reused; death not proven")
            if not alive:
                # One last discovery: a member forked just before
                # its parent died must not slip the proof.
                if not discover():
                    return True
                continue
            if time.time() >= deadline:
                return False
            time.sleep(0.1)

    if not freeze():
        # Never leave a tree we froze stopped behind us.
        alive, _, _ = status()
        if alive:
            signal_verified(signal.SIGCONT, only=set(alive))
        return False, "; ".join(problems) or "could not freeze tree"
    alive, _, _ = status()
    if not alive:
        if problems:
            return False, "; ".join(problems)
        return True, "terminated (already dead)"

    errors = signal_verified(signal.SIGTERM)
    signal_verified(signal.SIGCONT)
    if wait_dead(term_timeout, signal.SIGTERM):
        if problems:
            return False, "; ".join(problems)
        return True, "terminated (SIGTERM)"

    # Survivors (or a forked latecomer): freeze again so nothing
    # new can appear between the last scan and SIGKILL.
    freeze()
    errors += signal_verified(signal.SIGKILL)
    signal_verified(signal.SIGCONT)
    if wait_dead(kill_timeout, signal.SIGKILL):
        if problems:
            return False, "; ".join(problems)
        return True, "terminated (SIGKILL)"
    survivors = sorted(status()[0])
    detail = f"still alive after SIGKILL: pids {survivors}"
    if problems:
        detail += "; " + "; ".join(problems)
    if errors:
        detail += "; signal errors: " + "; ".join(errors)
    return False, detail


def load_state(path):
    try:
        return json.loads(Path(path).read_text())
    except Exception:
        return {}


def save_state(path, state):
    tmp = Path(str(path) + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as fh:
        json.dump(state, fh, indent=1, sort_keys=True)
    os.replace(tmp, path)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--state", default=str(DEFAULT_STATE))
    ap.add_argument("--capture-dir", default=str(DEFAULT_CAPTURE_DIR))
    ap.add_argument("--alert-url", default=ALERTMANAGER,
                    help="empty string disables Alertmanager posts")
    ap.add_argument("--sample-seconds", type=float, default=5.0)
    ap.add_argument("--cpu-threshold", type=float, default=70.0,
                    help="%% of one core")
    ap.add_argument("--min-age", type=float, default=20 * 60,
                    help="candidate minimum age, seconds")
    ap.add_argument("--strikes", type=int, default=3,
                    help="consecutive checks before alert/cleanup")
    ap.add_argument("--orphan-min-age", type=float, default=30 * 60)
    ap.add_argument("--ancient-min-age", type=float, default=2 * 3600)
    ap.add_argument("--no-cleanup", action="store_true")
    args = ap.parse_args(argv)
    cfg = {"strikes": args.strikes,
           "orphan_min_age": args.orphan_min_age,
           "ancient_min_age": args.ancient_min_age}

    lock_path = Path(str(args.state) + ".lock")
    lock_fh = open(lock_path, "w")
    try:
        fcntl.flock(lock_fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print("another watchdog run in progress; exiting")
        return 0

    first = snapshot()
    t0 = time.time()
    time.sleep(args.sample_seconds)
    second = snapshot()
    elapsed = max(time.time() - t0, 0.001)
    uptime = float(Path("/proc/uptime").read_text().split()[0])

    state = load_state(args.state)
    tracked = state.get("candidates", {})
    seen = {}
    actions = []

    for pid, proc in second.items():
        prev = first.get(pid)
        if not prev or prev["starttime"] != proc["starttime"]:
            continue
        proc["cpu"] = (proc["ticks"] - prev["ticks"]) / CLK_TCK \
            / elapsed * 100.0
        proc["age"] = age_seconds(proc, uptime)
        if pid in (os.getpid(), os.getppid()) or allowlisted(proc):
            continue
        if proc["cpu"] < args.cpu_threshold or proc["age"] < args.min_age:
            continue
        key = f"{pid}:{proc['starttime']}"
        entry = tracked.get(key, {"first_seen": time.time(), "strikes": 0})
        entry.update({"pid": pid, "comm": proc["comm"],
                      "cpu": round(proc["cpu"], 1),
                      "age_s": int(proc["age"]),
                      "headless_browser":
                          is_headless_browser(proc["cmdline"]),
                      "ppid": proc["ppid"], "last_seen": time.time()})
        entry["strikes"] = entry.get("strikes", 0) + 1
        seen[key] = entry

        if entry["strikes"] >= args.strikes:
            if not entry.get("capture"):
                entry["capture"] = capture(
                    proc, Path(args.capture_dir),
                    "sustained busy loop")
                actions.append(f"captured pid {pid} ({proc['comm']}) "
                               f"cpu={proc['cpu']:.0f}% "
                               f"age={proc['age'] / 60:.0f}m -> "
                               f"{entry['capture']}")
            eligible, why = cleanup_eligible(proc, entry["strikes"], cfg)
            if eligible and not args.no_cleanup:
                ok, how = terminate_tree(proc, second)
                actions.append(f"cleanup pid {pid} ({proc['comm']}): "
                               f"{why}; {how}")
                state["last_cleanup"] = {
                    "at": time.time(), "pid": pid, "comm": proc["comm"],
                    "reason": why, "result": how,
                    "capture": entry.get("capture")}
                if ok:
                    post_alert(
                        args.alert_url, "OrphanBusyLoopCleaned", "warning",
                        f"Orphan busy loop cleaned: {proc['comm']} pid {pid}",
                        f"{why}; {how}. Evidence captured before "
                        f"signalling in {entry.get('capture')} on "
                        f"deathstar.core.")
                else:
                    post_alert(
                        args.alert_url, "OrphanBusyLoop", "warning",
                        f"Orphan busy loop cleanup FAILED: "
                        f"{proc['comm']} pid {pid}",
                        f"{why}; {how}. Candidate retained for the "
                        f"next check. Evidence captured before "
                        f"signalling in {entry.get('capture')} on "
                        f"deathstar.core.")
                if ok:
                    seen.pop(key, None)
                    continue
            else:
                post_alert(
                    args.alert_url, "OrphanBusyLoop", "warning",
                    f"Sustained busy loop: {proc['comm']} pid {pid} "
                    f"at {proc['cpu']:.0f}% of one core",
                    f"Age {proc['age'] / 60:.0f} min, ppid {proc['ppid']}, "
                    f"{entry['strikes']} consecutive checks. Not "
                    f"auto-cleaned ({why}). Evidence: "
                    f"{entry.get('capture')} on deathstar.core. "
                    f"Capture before rebooting/killing.")
                actions.append(f"alerted pid {pid} ({proc['comm']}) "
                               f"cpu={proc['cpu']:.0f}%: {why}")

    state = {"last_run": time.time(), "candidates": seen,
             "last_cleanup": state.get("last_cleanup"),
             "thresholds": {"cpu_pct_one_core": args.cpu_threshold,
                            "min_age_s": args.min_age,
                            "strikes": args.strikes}}
    save_state(args.state, state)
    for line in actions:
        print(time.strftime("%Y-%m-%d %H:%M:%S"), line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
