#!/usr/bin/env python3
"""Admin CLI for the unlock page enrolled-devices database.

Usage:
  enroll.py list
  enroll.py enroll <ip> <label>
  enroll.py revoke <ip>
  enroll.py disable <ip>
  enroll.py enable <ip>

The database (enrolled.db beside this script, mode 600) is the sole
source of truth for unlock-page device enrollment. This tool never
creates it: a missing/corrupt/wrong-schema database is an error.
Every mutation first takes a SQLite backup-API copy beside the
database (mode 600). All queries are parameterized.
"""
import ipaddress
import os
import sqlite3
import sys
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
DB = HERE / "enrolled.db"
COLUMNS = ["id", "ip", "label", "enabled", "source",
           "created_at", "updated_at"]


def canonical_ip(value):
    """Canonical IP string (IPv4-mapped IPv6 unwrapped) or raise."""
    addr = ipaddress.ip_address(str(value).strip())
    mapped = getattr(addr, "ipv4_mapped", None)
    if mapped is not None:
        addr = mapped
    if addr.is_loopback or addr.is_unspecified or addr.is_multicast:
        raise ValueError("loopback/unspecified/multicast cannot enroll")
    return str(addr)


def valid_label(value):
    label = str(value).strip()
    if not 1 <= len(label) <= 64:
        raise ValueError("label must be 1-64 characters")
    if any(ord(c) < 32 or ord(c) == 127 for c in label):
        raise ValueError("label contains control characters")
    return label


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def connect(readonly=False):
    if readonly:
        conn = sqlite3.connect("file:%s?mode=ro" % DB, uri=True, timeout=5)
    else:
        if not DB.exists():
            raise FileNotFoundError("enrolled database missing")
        conn = sqlite3.connect(str(DB), timeout=5)
    conn.row_factory = sqlite3.Row
    try:
        if conn.execute("PRAGMA user_version").fetchone()[0] != 1:
            raise ValueError("enrolled schema version mismatch")
        columns = [row[1] for row in
                   conn.execute("PRAGMA table_info(enrolled_devices)")]
        if columns != COLUMNS:
            raise ValueError("enrolled schema columns mismatch")
        if conn.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
            raise ValueError("enrolled database integrity check failed")
    except Exception:
        conn.close()
        raise
    return conn


def backup(action):
    """SQLite backup-API copy beside the DB, mode 600. Returns path."""
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    dest = DB.with_name("%s.bak-%s-%s" % (DB.name, stamp, action))
    counter = 1
    while dest.exists():
        dest = DB.with_name("%s.bak-%s-%s-%d" % (DB.name, stamp, action, counter))
        counter += 1
    fd = os.open(str(dest), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    os.close(fd)
    try:
        with connect(readonly=True) as src, sqlite3.connect(str(dest)) as dst:
            src.backup(dst)
        os.chmod(str(dest), 0o600)
    except Exception:
        dest.unlink(missing_ok=True)
        raise
    return dest


def mutate(action, ip, label=None, source="cli"):
    """enroll/revoke/disable/enable. Returns the resulting row dict
    (for revoke, the row as it was). Raises LookupError if absent."""
    canonical = canonical_ip(ip)
    if action == "enroll":
        label = valid_label(label)
    # Existence check first so a no-op error takes no backup.
    with connect(readonly=True) as conn:
        existing = conn.execute(
            "SELECT * FROM enrolled_devices WHERE ip = ?",
            (canonical,)).fetchone()
    if action != "enroll" and existing is None:
        raise LookupError("device not enrolled")
    backup(action)
    stamp = now_iso()
    with connect() as conn:
        conn.execute("BEGIN IMMEDIATE")
        if action == "enroll":
            conn.execute(
                "INSERT INTO enrolled_devices"
                " (ip, label, enabled, source, created_at, updated_at)"
                " VALUES (?, ?, 1, ?, ?, ?)"
                " ON CONFLICT(ip) DO UPDATE SET label = excluded.label,"
                " enabled = 1, source = excluded.source,"
                " updated_at = excluded.updated_at",
                (canonical, label, source, stamp, stamp))
        elif action == "revoke":
            cur = conn.execute(
                "DELETE FROM enrolled_devices WHERE ip = ?", (canonical,))
            if cur.rowcount != 1:
                conn.rollback()
                raise LookupError("device not enrolled")
        elif action in ("disable", "enable"):
            cur = conn.execute(
                "UPDATE enrolled_devices SET enabled = ?, updated_at = ?"
                " WHERE ip = ?",
                (1 if action == "enable" else 0, stamp, canonical))
            if cur.rowcount != 1:
                conn.rollback()
                raise LookupError("device not enrolled")
        else:
            conn.rollback()
            raise ValueError("unknown action")
        row = conn.execute(
            "SELECT * FROM enrolled_devices WHERE ip = ?",
            (canonical,)).fetchone()
        conn.commit()
    os.chmod(str(DB), 0o600)
    return dict(row) if row is not None else dict(existing)


def list_devices():
    with connect(readonly=True) as conn:
        rows = conn.execute(
            "SELECT label, ip, enabled, source, created_at"
            " FROM enrolled_devices ORDER BY label, ip").fetchall()
    return [dict(row) for row in rows]


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    action = argv[1]
    try:
        if action == "list" and len(argv) == 2:
            devices = list_devices()
            for d in devices:
                print("%s\t%s\t%s\t%s\t%s" % (
                    d["label"], d["ip"],
                    "enabled" if d["enabled"] else "disabled",
                    d["source"], d["created_at"]))
            print("%d enrolled device(s)" % len(devices))
        elif action == "enroll" and len(argv) == 4:
            row = mutate("enroll", argv[2], argv[3])
            print("enrolled %s (%s)" % (row["label"], row["ip"]))
        elif action in ("revoke", "disable", "enable") and len(argv) == 3:
            row = mutate(action, argv[2])
            print("%sd %s (%s)" % (action, row["label"], row["ip"]))
        else:
            print(__doc__.strip(), file=sys.stderr)
            return 2
    except LookupError as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1
    except Exception as exc:
        print("error: %s: %s" % (type(exc).__name__, exc), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
