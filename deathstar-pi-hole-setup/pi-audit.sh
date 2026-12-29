#!/bin/bash
#===============================================================================
# File: pi-audit.sh
# Project: Death Star Pi-hole Setup
# Description: Read-only audit of the Death Star Pi. Checks the Pi's vitals
#              (temperature, throttling, NVMe SMART, the EEPROM version, disk,
#              memory, load), all containers (and how often Docker restarted
#              them), Pi-hole (DNS, gravity age, FTL errors; blocking is shown
#              but never judged: it is the owner's own switch) and Unbound,
#              Prometheus, Grafana and the node exporter, the security
#              services (Suricata, ntopng, Alertmanager, ntfy), the Fing
#              agent, the Death Star Bridge, the optional local-AI layer
#              (Ollama bound to localhost and its model, the Bridge's Reactor
#              Core and Eye tabs, The Eye's model files, the idle watchdog),
#              the optional Tor SOCKS proxy (bound to localhost and the
#              tailnet, client-only) and nightly network scan (scheduled and
#              recent), the image CVE scan the Bridge shows (scheduled, recent,
#              fixable critical/high and known-exploited CVEs, upstream drift;
#              a missing or old scan is unknown), the system hardening (persistent
#              journal, console autologin and NOPASSWD sudo, Raspberry Pi
#              Connect, a stale firewall rule for port 3000, SSH X11
#              forwarding, ModemManager), the disk encryption (on an
#              encrypted root: the LUKS container and crypttab, the initramfs
#              hooks and what the boot image holds, the EEPROM boot order and
#              the pi-backup account), Tailscale (exit node, devices offline)
#              and OS updates. An optional part that is not there is noted,
#              not judged.
#
#              It changes nothing: no restarts, no configuration, firewall or
#              file changes, and it writes no files (to count the authorized
#              keys it unpacks the boot image into a private temporary
#              directory that is removed at once). status.sh runs it with
#              --security for the security-stack checks. It also works from a
#              daily cron job; the encryption checks need lib/boot_unlock.sh
#              next to it.
#
# Two copies:  This script is not the pi-audit.sh that cron runs on the Pi
#              (~/pi-audit.sh). They are separate files with separate output
#              formats and nothing keeps them in step. push_to_pi.sh deploys
#              this one and never touches the cron copy; pointing the cron job
#              here would change the format of its report.
#
# Usage:       ./pi-audit.sh [--security] [--no-color] [-h|--help]
# Exit status: 0 all checks passed, 1 warnings, 2 failures, 64 bad usage
#
# Output:      One line per check: [PASS] [WARN] [FAIL] or [INFO]. A [FIX] line
#              gives the command that resolves the line above it. Sections
#              start with "== Name ==". status.sh reads this format - keep it.
#
# Secrets:     The Fing API key is read from its key file, handed to curl on
#              stdin (never on a command line) and never printed. The Bridge's
#              CA key is never read; only its file mode is looked at. Nothing of
#              the Bridge's login is read either (its backdoor token, credential
#              and session files): the only auth endpoint called is /auth/status.
#
# Target Environment:
#   OS: Raspberry Pi OS / Debian 13 (trixie) aarch64
#   Dependencies: bash, curl, docker
#   Optional: dig, ss, ip, ps, openssl, python3, tailscale, vcgencmd (raspi-utils),
#             smartctl (smartmontools) or nvme (nvme-cli), rpi-eeprom-update and
#             rpi-eeprom-config (rpi-eeprom), sshd, ufw, findmnt, lsblk,
#             cryptsetup, lsinitramfs and unmkinitramfs (initramfs-tools-core),
#             and sudo for what only root can read (the firewall rules, sudoers,
#             NVMe SMART, the throttling flags, the EEPROM, the LUKS header,
#             pi-backup's keys). It is only ever called as "sudo -n", so it never
#             waits for a password; what it cannot read is reported as a note.
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# Plain, predictable output from the tools parsed below
export LC_ALL=C
# A failing first command of a pipeline must not be hidden by the last one
set -o pipefail
# The Fing API key is handled in this script: never let a trace print it
set +x
# smartctl, sshd, ufw and friends live in the sbin directories, which a user's
# (and cron's) PATH may lack. Appended, so nothing is ever shadowed.
export PATH="${PATH}:/usr/local/sbin:/usr/sbin:/sbin"

#===============================================================================
# Settings. The DS_AUDIT_* variables override the defaults (used by the tests).
#===============================================================================
MONITORING_PROJECT="internet-monitoring"
# The klutchell/unbound image's own config. It includes /etc/unbound/custom.conf.d/*.conf,
# which is ~/internet-monitoring/unbound/custom.conf.d/deathstar.conf on the Pi.
UNBOUND_CONF="/etc/unbound/unbound.conf"
# shellcheck disable=SC2088  # shown to the user in fix hints, never expanded
UNBOUND_CONF_FILE="~/internet-monitoring/unbound/custom.conf.d/deathstar.conf"
# Where the retired mvance/unbound-rpi image kept its config (and where an old
# audit shim was mounted). Read only while that image still runs, or to notice the shim.
UNBOUND_MVANCE_CONF="/opt/unbound/etc/unbound/unbound.conf"
# shellcheck disable=SC2088  # shown to the user in fix hints, never expanded
UNBOUND_MVANCE_CONF_FILE="~/internet-monitoring/unbound/unbound.conf"
SURICATA_EVE="/var/log/suricata/eve.json"
SURICATA_RULES="/var/lib/suricata/rules/suricata.rules"
# The logs the rotation script handles. A log that grows past SURICATA_LOG_WARN_MB
# (MiB) is not being rotated: stats.log reached 1.7 GB on the live Pi that way. With
# rotation every 6 hours eve.json peaks near 400 MiB, so 1024 means rotations were missed.
SURICATA_LOG_DIR="/var/log/suricata"
SURICATA_LOGS="eve.json fast.log suricata.log stats.log"
SURICATA_LOG_WARN_MB=1024
PROMETHEUS_PORT="${DS_AUDIT_PROMETHEUS_PORT:-9090}"
GRAFANA_PORT="${DS_AUDIT_GRAFANA_PORT:-3030}"
NODE_EXPORTER_PORT="${DS_AUDIT_NODE_EXPORTER_PORT:-9100}"
# Pi-hole (inside its container)
PIHOLE_FTL_LOG="/var/log/pihole/FTL.log"
PIHOLE_GRAVITY_DB="/etc/pihole/gravity.db"
# FTL lines "Connection prematurely closed" logged today. A few dozen a day are
# background noise (a client that opens a DNS connection over TCP and closes it
# without asking), so a warning starts well above that trickle, and a failure at
# the thousands that a resolver closing its connections too early produces.
FTL_CLOSED_WARN=100
FTL_CLOSED_FAIL=3000
# Docker restarts of one container (its RestartCount): a warning above this number
RESTART_WARN=5
# Seconds a Prometheus that has scraped none of its targets is given before that is a warning. Each target is
# first scraped within one scrape interval of the start, and internet-pi renders 15 s for the global interval
# (5 s for Prometheus itself), so only the speedtest, scraped hourly, can still be unknown after a few minutes
PROM_FIRST_SCRAPE_GRACE=600
# Pi-hole rebuilds gravity weekly: warn when the database is more than this many
# days old, so a rebuild that is a day or two late does not warn
GRAVITY_MAX_DAYS=10
# suricata-update should run daily from cron: warn when the rules are older
SURICATA_RULES_MAX_DAYS=7
# What setup.sh writes to /etc/systemd/journald.conf.d/99-persistent.conf (SystemMaxUse and
# MaxRetentionSec, lib/system_hardening.sh): an effective journal limit below it is reported,
# one above it is the owner's choice
JOURNAL_MIN_USE="500M"
JOURNAL_MIN_KEEP="30day"
NTOPNG_URL="http://127.0.0.1:3000"
ALERTMANAGER_URL="http://127.0.0.1:9093"
# Unbound publishes no host port and ntfy is published on the Pi's tailnet
# address, so neither has a fixed URL here: see check_unbound and check_ntfy.
UNBOUND_PORT=5335
NTFY_CONTAINER_PORT=80
FING_CONTAINER="FingAgent"
FING_URL="${DS_AUDIT_FING_URL:-http://127.0.0.1:49090}"
BRIDGE_DIR="${DS_AUDIT_BRIDGE_DIR:-${HOME}/network-dashboard}"
FING_KEY_FILE="${DS_AUDIT_FING_KEY_FILE:-${BRIDGE_DIR}/fing_api_key}"
# The gatekeeper appliance's unlock page folder: its enrolled-devices database is checked when it is here
UNLOCK_DIR="${DS_AUDIT_UNLOCK_DIR:-${HOME}/unlock}"
# The orphan watchdog runs every 5 minutes: state older than this is not proof it runs (the Bridge's limit)
WATCHDOG_MAX_AGE_SECONDS=900
BRIDGE_HTTPS_PORT=8443
BRIDGE_HTTP_PORT=8080
# The Bridge's host name: the login checks send it as the Host header
BRIDGE_HOST="bridge.empire"
# The one thing plain HTTP serves to the LAN (the Cast announcement the speakers fetch) and the
# one auth endpoint the audit calls
BRIDGE_ANNOUNCE_PATH="/cast-announce.mp3"
BRIDGE_AUTH_STATUS_PATH="/auth/status"
CERT_WARN_DAYS=30
# The local-AI layer the Bridge uses (optional, never installed by this repository): Ollama with
# the one model Reactor Core and the release-notes classifier ask, the model files of The Eye
# under the Bridge's directory, and the idle watchdog's cron job
OLLAMA_PORT=11434
OLLAMA_MODEL="qwen3:4b-instruct-2507-q4_K_M"
EYE_ASSETS="eye-assets/yolo11n.onnx
eye-assets/florence2-base/onnx/vision_encoder_quantized.onnx
eye-assets/florence2-base/onnx/encoder_model_quantized.onnx
eye-assets/florence2-base/onnx/embed_tokens_quantized.onnx
eye-assets/florence2-base/onnx/decoder_model_merged_quantized.onnx
eye-assets/florence2-base/tokenizer.json
eye-assets/florence2-base/config.json
eye-assets/florence2-base/added_tokens.json"
# Optional too: a client-only Tor SOCKS proxy and the nightly network scan
TOR_SOCKS_PORT=9050
NETSCAN_DIR="${DS_AUDIT_NETSCAN_DIR:-${HOME}/netscan}"
NETSCAN_MAX_AGE_DAYS=2
# The image CVE monitor (bridge/image_monitor.py, deployed by hand to ~/image-scan). Its daily scan
# writes its two reports into the Bridge's folder; older than the limit, or missing, means unknown.
# The limit is the monitor's own (STALE_SECONDS)
IMAGE_SCAN_DIR="${DS_AUDIT_IMAGE_SCAN_DIR:-${HOME}/image-scan}"
IMAGE_SCAN_MAX_AGE_HOURS=48
# A tailnet address: Tailscale's IPv4 range (CGNAT) or its IPv6 prefix
TAILNET_ADDR_RE='^(100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|\[?fd7a:115c:a1e[0]:)'
# Tailnet devices that are switched off on purpose, comma separated, named as in the
# offline warning (the live Pi's: stormtrooper). One that is offline is reported as
# expected, not as a warning.
TAILNET_EXPECTED_OFFLINE="stormtrooper"
# DS_AUDIT_TAILNET_IGNORE replaces that list for one run; set to nothing, every
# offline device warns (but for the unlock node below)
TAILNET_IGNORE="${DS_AUDIT_TAILNET_IGNORE-${TAILNET_EXPECTED_OFFLINE}}"
# On an encrypted root the initramfs joins the tailnet as a node of its own, so that
# the Pi can be unlocked; while the Pi runs that node is offline. Offline devices
# with this tag are expected then
TAILNET_UNLOCK_TAG="tag:initramfs"
# Newest part of eve.json that is scanned for alerts (bytes)
EVE_TAIL_BYTES=16777216

# The files the system-hardening checks read. DS_AUDIT_ROOT puts them under a
# scratch directory (the tests); on a Pi it is empty.
AUDIT_ROOT="${DS_AUDIT_ROOT:-}"
AUTOLOGIN_DIR="${AUDIT_ROOT}/etc/systemd/system/getty@tty1.service.d"
SUDOERS_FILE="${AUDIT_ROOT}/etc/sudoers"
SUDOERS_DIR="${AUDIT_ROOT}/etc/sudoers.d"
SSHD_CONFIG="${AUDIT_ROOT}/etc/ssh/sshd_config"
JOURNAL_DIR="${AUDIT_ROOT}/var/log/journal"
MACHINE_ID_FILE="${AUDIT_ROOT}/etc/machine-id"
NVME_DEVICE_GLOB="${AUDIT_ROOT}/dev/nvme[0-9]"
PROC_DIR="${AUDIT_ROOT}/proc"
# ntopng listens on 127.0.0.1 only, so an allow rule for its port is stale
UFW_STALE_PORT=3000
# The pull-backup account another machine logs in to (its key must stay restricted), and the
# EEPROM boot order of a Pi 5 that boots from NVMe first (then USB, then SD)
BACKUP_USER="pi-backup"
NVME_BOOT_ORDER="0xf146"

# The disk-encryption checks share lib/boot_unlock.sh with update.sh. When this script is piped into a
# shell, or copied somewhere on its own, the library is not there and that section says so.
AUDIT_LIB=""
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    AUDIT_LIB="$(dirname "${BASH_SOURCE[0]}")/lib/boot_unlock.sh"
fi
if [[ -f "${AUDIT_LIB}" ]]; then
    # shellcheck disable=SC1090,SC1091
    source "${AUDIT_LIB}"
    # shellcheck disable=SC2034  # read by the library
    DS_UNLOCK_ROOT="${AUDIT_ROOT}"
    # shellcheck disable=SC2034
    DS_UNLOCK_AS_ROOT=(run_root)
fi

SECURITY_ONLY=false
COLOR_MODE="auto"
USE_COLOR=false

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

# One line per container: name|compose project|compose service|state|status
CONTAINER_TABLE=""
DOCKER_OK=false
# Set by find_container / find_container_by_name
C_NAME=""
C_STATE=""
C_STATUS=""
# Set by find_bridge_pids
BRIDGE_PIDS=()
BRIDGE_RELATIVE_PIDS=()
# Set by connect_find_links
CONNECT_LINKS=()
CONNECT_OTHERS_UNREAD=false

# Counts the alerts of the last 24 hours in eve.json lines read from stdin.
# Prints: total high medium low (Suricata severity 1, 2, 3)
SURICATA_ALERTS_PY='
import datetime
import json
import sys

cutoff = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=24)
counts = {1: 0, 2: 0, 3: 0}
total = 0
for line in sys.stdin:
    if "\"alert\"" not in line:
        continue
    try:
        event = json.loads(line)
    except ValueError:
        continue
    if not isinstance(event, dict) or event.get("event_type") != "alert":
        continue
    try:
        when = datetime.datetime.strptime(event["timestamp"], "%Y-%m-%dT%H:%M:%S.%f%z")
    except (KeyError, ValueError):
        when = None
    if when is not None and when < cutoff:
        continue
    total += 1
    severity = event.get("alert", {}).get("severity")
    if severity in counts:
        counts[severity] += 1
print(total, counts[1], counts[2], counts[3])
'

# Counts the devices Fing reports (stdin: the /1/devices answer).
# Prints: devices online
FING_DEVICES_PY='
import json
import sys

try:
    devices = json.load(sys.stdin)["devices"]
except (KeyError, TypeError, ValueError):
    sys.exit(1)
online = sum(1 for d in devices if str(d.get("state", "")).upper() == "UP")
print(len(devices), online)
'

# Prometheus targets (stdin: the /api/v1/targets answer).
# Prints: targets down job,job,...  (down counts targets, not jobs: three
# failed ping targets of one job are three, and the job is named once)
PROM_TARGETS_PY='
import json
import sys

try:
    targets = json.load(sys.stdin)["data"]["activeTargets"]
except (KeyError, TypeError, ValueError):
    sys.exit(1)
# A target is up, down or unknown. Unknown is a target that has not been scraped yet: one scraped
# hourly (the speedtest) stays unknown from a Prometheus start until its first scrape.
down = [t for t in targets if t.get("health") not in ("up", "unknown")]
waiting = [t for t in targets if t.get("health") == "unknown"]


def jobs(items):
    return ",".join(sorted({t.get("labels", {}).get("job", "?") for t in items})) or "-"


print(len(targets), len(down), len(waiting), jobs(down), jobs(waiting))
'

# How long Prometheus has been up (stdin: the /api/v1/status/runtimeinfo answer). Prints whole seconds, 0 for
# a start time in the future (a clock that moved), and exits 1 when there is no readable start time. Go writes
# it as RFC 3339: optional fractional seconds, then "Z" or an offset. It is parsed by hand: before Python 3.11
# fromisoformat takes only three or six fractional digits and no "Z".
PROM_UPTIME_PY='
import calendar
import json
import re
import sys
import time

try:
    started = json.load(sys.stdin)["data"]["startTime"]
    m = re.fullmatch(r"(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.\d+)?(?:Z|([+-])(\d\d):(\d\d))", started)
    if m is None:
        sys.exit(1)
    epoch = calendar.timegm(tuple(int(m.group(i)) for i in range(1, 7)))
except (KeyError, TypeError, ValueError):
    sys.exit(1)
if m.group(7):
    offset = int(m.group(8)) * 3600 + int(m.group(9)) * 60
    epoch += offset if m.group(7) == "-" else -offset
print(max(0, int(time.time() - epoch)))
'

# Tailnet state (stdin: tailscale status --json; argument 1: the device names
# that are expected to be offline, comma separated; argument 2: a tag whose
# devices are expected to be offline, or empty). Prints three lines: whether
# this node is offered as an exit node (yes/no), the other devices that are
# offline as "name (OS), name (OS)", and the offline ones that were expected to
# be (names only; they are left out of the second line).
TAILNET_PY='
import json
import sys

try:
    status = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
expected_names = {n.strip().lower() for n in sys.argv[1].split(",") if n.strip()}
expected_tag = sys.argv[2] if len(sys.argv) > 2 else ""
offline = []
expected = []
for peer in (status.get("Peer") or {}).values():
    name = peer.get("HostName") or peer.get("DNSName") or "?"
    if peer.get("Online") is not False:
        continue
    if name.lower() in expected_names or (expected_tag and expected_tag in (peer.get("Tags") or [])):
        expected.append(name)
    else:
        offline.append("%s (%s)" % (name, peer.get("OS") or "?"))
print("yes" if (status.get("Self") or {}).get("ExitNodeOption") else "no")
print(", ".join(sorted(offline)))
print(", ".join(sorted(expected)))
'

# The last value of the journald setting named by the awk variable "key" in
# journald configuration text (stdin). Comment lines do not count.
# shellcheck disable=SC2016  # an awk program: its $ fields are not shell variables
JOURNAL_AWK='
/^[[:space:]]*[#;]/ { next }
index($0, "=") == 0 { next }
{
    k = substr($0, 1, index($0, "=") - 1)
    v = substr($0, index($0, "=") + 1)
    gsub(/^[[:space:]]+/, "", k); gsub(/[[:space:]]+$/, "", k)
    gsub(/^[[:space:]]+/, "", v); gsub(/[[:space:]]+$/, "", v)
    if (k == key) val = v
}
END { print val }
'

# Whether one journald limit is below a minimum. The awk variables: kind (size or
# time), v (the effective value) and min (the minimum), both written the way
# journald.conf writes them. Prints low or ok, and nothing when either is not a
# size or a time span. A size takes K, M, G, T, P and E (powers of 1024) and no
# suffix is bytes; a time span takes a number and a unit (30day, 1month, 2w 3d,
# 3600) and a bare number is seconds. A retention of 0 turns time-based cleanup
# off, so it is never low. Done in awk, so that a huge value cannot overflow.
# shellcheck disable=SC2016  # an awk program: its $ fields are not shell variables
JOURNAL_LIMIT_AWK='
function bytes(s,    n, u, p, i) {
    if (match(s, /^[0-9]+(\.[0-9]+)?[BKMGTPE]?$/) == 0) return -1
    n = s + 0
    u = substr(s, length(s))
    p = index("KMGTPE", u)
    if (u ~ /[KMGTPE]/) { for (i = 0; i < p; i++) n *= 1024 }
    return n
}
function seconds(s,    total, seen, tok, num, name, mult) {
    total = 0; seen = 0
    while (s ~ /[^ \t]/) {
        if (match(s, /^[ \t]*[0-9]+(\.[0-9]+)?[ \t]*[A-Za-z]*/) == 0) return -1
        tok = substr(s, 1, RLENGTH); s = substr(s, RLENGTH + 1)
        sub(/^[ \t]+/, "", tok)
        match(tok, /^[0-9]+(\.[0-9]+)?/)
        num = substr(tok, 1, RLENGTH) + 0
        name = substr(tok, RLENGTH + 1); sub(/^[ \t]+/, "", name)
        if (name == "") { mult = 1 } else if (name in unit) { mult = unit[name] } else { return -1 }
        total += num * mult; seen = 1
    }
    return seen ? total : -1
}
BEGIN {
    unit["s"] = 1; unit["sec"] = 1; unit["second"] = 1; unit["seconds"] = 1
    unit["m"] = 60; unit["min"] = 60; unit["minute"] = 60; unit["minutes"] = 60
    unit["h"] = 3600; unit["hr"] = 3600; unit["hour"] = 3600; unit["hours"] = 3600
    unit["d"] = 86400; unit["day"] = 86400; unit["days"] = 86400
    unit["w"] = 604800; unit["week"] = 604800; unit["weeks"] = 604800
    unit["M"] = 2629800; unit["month"] = 2629800; unit["months"] = 2629800
    unit["y"] = 31557600; unit["year"] = 31557600; unit["years"] = 31557600
    if (kind == "size") { have = bytes(v); want = bytes(min) } else { have = seconds(v); want = seconds(min) }
    if (have < 0 || want < 0) exit
    if (kind != "size" && have == 0) { print "ok"; exit }
    print (have < want) ? "low" : "ok"
}
'

# The user agetty logs in without a password in a getty drop-in (stdin):
# --autologin <user>, --autologin=<user> or -a <user>. Comment lines do not count.
# shellcheck disable=SC2016  # an awk program: its $ fields are not shell variables
AUTOLOGIN_AWK='
/^[[:space:]]*[#;]/ { next }
{
    n = split($0, w, /[[:space:]=]+/)
    for (i = 1; i < n; i++) {
        if (w[i] == "--autologin" || w[i] == "-a") {
            print w[i + 1]
            exit
        }
    }
}
'

# The sudoers rules (files given as arguments) that skip the password. Prints
# "<file>: <who>" once per file and who, who being the first word of the rule (a user,
# %group or alias) or "Defaults !authenticate". "#" starts a comment, except "#<digits>",
# which is a user ID; a trailing backslash continues the rule on the next line.
# shellcheck disable=SC2016  # an awk program: its $ fields are not shell variables
NOPASSWD_AWK='
function rule(text,   n, w, i, who, key) {
    if (text ~ /^[[:space:]]*#([^0-9]|$)/) return
    sub(/[[:space:]]+#[^0-9].*$/, "", text)
    n = split(text, w, /[[:space:]]+/)
    i = (w[1] == "") ? 2 : 1
    who = w[i]
    if (who ~ /^Defaults/) {
        if (text !~ /![[:space:]]*authenticate/) return
        who = who " !authenticate"
    } else if (text !~ /NOPASSWD[[:space:]]*:/) {
        return
    }
    key = FILENAME ": " who
    if (!(key in seen)) {
        seen[key] = 1
        print key
    }
}
{
    line = $0
    if (pending != "") { line = pending " " line; pending = "" }
    if (line ~ /\\[[:space:]]*$/) {
        sub(/\\[[:space:]]*$/, "", line)
        pending = line
        next
    }
    rule(line)
}
END { if (pending != "") rule(pending) }
'

# LUKS2 metadata (stdin: cryptsetup luksDump --dump-json-metadata). Prints the data segments'
# cipher(s), the number of LUKS2 keyslots that open them and those keyslots' KDF(s). Nothing
# else of the header is printed.
LUKS_PY='
import json
import sys

try:
    meta = json.load(sys.stdin)
    data = {k for k, s in meta["segments"].items() if s.get("type") == "crypt"}
    slots = set()
    for digest in meta["digests"].values():
        if data & set(digest.get("segments", [])):
            slots.update(digest.get("keyslots", []))
    keys = [meta["keyslots"][k] for k in slots if meta["keyslots"].get(k, {}).get("type") == "luks2"]
except (KeyError, TypeError, ValueError, AttributeError):
    sys.exit(1)
print(",".join(sorted({meta["segments"][k].get("encryption", "?") for k in data})) or "?")
print(len(keys))
print(",".join(sorted({k.get("kdf", {}).get("type", "?") for k in keys})) or "?")
'

# The keys of an authorized_keys file (stdin). Prints "<keys> <unrestricted>": a key is restricted
# when its options hold command= and a from= that restricts the source. from= is a list of patterns:
# a source matches when one that is not negated matches it and no negated one does. It restricts
# nothing when a pattern admits (nearly) every address: only wildcards, or a network wider than /8
# (IPv4) or /7 (IPv6). The options end at the first blank outside quotes, and are split at commas
# outside quotes.
# shellcheck disable=SC2016  # an awk program: its $ fields are not shell variables
AUTHORIZED_KEYS_AWK='
function restricts(list,   n, i, p, bits, parts, positive) {
    n = split(list, parts, ",")
    for (i = 1; i <= n; i++) {
        p = parts[i]
        gsub(/[ \t]/, "", p)
        if (p == "" || p ~ /^!/) continue
        if (p ~ /^[*?.:]*\*[*?.:]*$/) return 0
        if (p ~ /\/[0-9]+$/) {
            bits = p
            sub(/^.*\//, "", bits)
            if (bits + 0 < (index(p, ":") ? 7 : 8)) return 0
        }
        positive = 1
    }
    return positive
}
function option(o,   name, value) {
    name = tolower(o)
    sub(/=.*/, "", name)
    if (name == "command") forced = 1
    if (name == "from") {
        value = o
        sub(/^[^=]*=/, "", value)
        gsub(/^"|"$/, "", value)
        if (restricts(value)) source = 1
        else anywhere = 1
    }
}
/^[[:space:]]*(#|$)/ { next }
{
    line = $0
    sub(/^[[:space:]]+/, "", line)
    total++
    if (line ~ /^(ssh-|ecdsa-sha2-|sk-)/) { bad++; next }
    quoted = 0; forced = 0; source = 0; anywhere = 0; word = ""
    for (i = 1; i <= length(line); i++) {
        c = substr(line, i, 1)
        if (quoted && c == "\\") { word = word c substr(line, ++i, 1); continue }
        if (c == "\"") quoted = !quoted
        if (!quoted && (c == "," || c == " " || c == "\t")) {
            option(word)
            word = ""
            if (c != ",") break
            continue
        }
        word = word c
    }
    if (word != "") option(word)
    if (!(forced && source) || anywhere) bad++
}
END { print total + 0, bad + 0 }
'

# The last BOOT_ORDER an EEPROM configuration (stdin) sets for a Pi 5: outside a section, in [all]
# or in [pi5]
# shellcheck disable=SC2016  # an awk program: its $ fields are not shell variables
BOOT_ORDER_AWK='
{ gsub(/\r/, ""); sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
/^\[.*\]$/ { section = substr($0, 2, length($0) - 2); next }
section != "" && section != "all" && section != "pi5" { next }
/^BOOT_ORDER=/ { value = substr($0, 12) }
END { print value }
'

# The inbound ALLOW and LIMIT rules of "ufw status" (stdin) that open the port named by the
# awk variable "port": it counts as a whole word in the To column, alone or in a list
# (3000,9050/tcp), not as part of 13000. With kind=range it is the rules that open it through
# a range (3000:3010/tcp, 2000:3000/tcp) instead. With proto set, a rule for another protocol
# (proto=tcp skips 8443/udp) does not count. Forwarded and outbound rules (ALLOW FWD, ALLOW
# OUT) are about other traffic. Prints each rule on one line.
# shellcheck disable=SC2016  # an awk program: its $ fields are not shell variables
UFW_PORT_AWK='
{
    for (a = 1; a <= NF; a++) if ($a == "ALLOW" || $a == "LIMIT") break
    if (a > NF || a == 1) next
    if ($(a + 1) == "OUT" || $(a + 1) == "FWD") next
    n = 0
    for (i = 1; i < a; i++) {
        if ($i == "(v6)") continue
        if ($i == "on") { i++; continue }
        t[++n] = $i
    }
    if (n == 0) next
    spec = t[n]
    if (proto != "" && spec ~ /\// && spec !~ ("/" proto "$")) next
    sub(/\/.*$/, "", spec)
    m = split(spec, p, ",")
    for (j = 1; j <= m; j++) {
        hit = 0
        if (kind == "range") {
            if (p[j] ~ /^[0-9]+:[0-9]+$/) {
                split(p[j], r, ":")
                if (r[1] + 0 <= port + 0 && port + 0 <= r[2] + 0) hit = 1
            }
        } else if (p[j] == port) {
            hit = 1
        }
        if (hit) { $1 = $1; print; next }
    }
}
'

#===============================================================================
# Output
#===============================================================================
usage() {
    cat <<'EOF'
Death Star Pi audit - a read-only health and security check

Usage: pi-audit.sh [OPTIONS]

Options:
  --security   Only the security services (Unbound, Suricata, ntopng,
               Alertmanager, ntfy), the Fing agent, the Bridge, the optional
               local AI, Tor and network scan, the image CVE scan, the system
               hardening checks (journal, autologin, Raspberry Pi Connect,
               firewall, SSH, ModemManager) and the disk encryption
  --no-color   Plain output (always plain when not run in a terminal)
  -h, --help   Show this help

It changes nothing on the Pi. What only root can read (firewall rules,
sudoers, NVMe SMART, the LUKS header) is read with "sudo -n", which never
asks for a password: without it those checks print a note instead.
Exit status: 0 all checks passed, 1 warnings, 2 failures, 64 unknown option.

Environment:
  DS_AUDIT_TAILNET_IGNORE  Comma-separated tailnet device names that are expected
                           to be offline. Replaces the list at the top of the
                           script; set empty, every offline device warns
EOF
}

emit() {
    local level="$1" message="$2" color=""
    if [[ "${USE_COLOR}" == "true" ]]; then
        case "${level}" in
            PASS) color='\033[0;32m' ;;
            WARN) color='\033[1;33m' ;;
            FAIL) color='\033[0;31m' ;;
            *) color='\033[0;34m' ;;
        esac
        printf '%b[%s]%b %s\n' "${color}" "${level}" '\033[0m' "${message}"
    else
        printf '[%s] %s\n' "${level}" "${message}"
    fi
}

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    emit PASS "$1"
}

warn() {
    WARN_COUNT=$((WARN_COUNT + 1))
    emit WARN "$1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    emit FAIL "$1"
}

note() {
    emit INFO "$1"
}

fix() {
    emit FIX "$1"
}

section() {
    printf '\n== %s ==\n' "$1"
}

have() {
    command -v "$1" >/dev/null 2>&1
}

# A number of seconds as the audit says it: "less than a minute", "5 minutes", "1 hour", "3 days"
duration_text() {
    local seconds="$1" count unit
    if ((seconds < 60)); then
        printf 'less than a minute'
        return 0
    elif ((seconds < 3600)); then
        count=$((seconds / 60))
        unit="minute"
    elif ((seconds < 86400)); then
        count=$((seconds / 3600))
        unit="hour"
    else
        count=$((seconds / 86400))
        unit="day"
    fi
    if ((count == 1)); then
        printf '1 %s' "${unit}"
    else
        printf '%d %ss' "${count}" "${unit}"
    fi
}

# Runs a read-only command as root: directly when this is root, else through
# "sudo -n", which never asks for a password. Fails when neither works.
run_root() {
    if [[ "${EUID}" -eq 0 ]]; then
        "$@"
    elif have sudo; then
        timeout 20 sudo -n "$@"
    else
        return 1
    fi
}

#===============================================================================
# Probes
#===============================================================================

# HTTP status of a GET, 000 when nothing answers. Extra arguments go to curl.
http_code() {
    local url="$1" code
    shift
    code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 8 "$@" "${url}" 2>/dev/null) || true
    printf '%s' "${code:-000}"
}

# Body of a GET, empty when nothing answers
http_body() {
    local url="$1"
    shift
    curl -s --connect-timeout 3 --max-time 8 "$@" "${url}" 2>/dev/null || true
}

# "<status> <location>" of a GET, without following a redirect: 000 when nothing
# answers, an empty location when the response has none. The Location comes from
# the response headers as the server sent it, so a relative one stays relative:
# curl's %{redirect_url} is empty for the Bridge's "Location: /login". Nothing
# else of the headers is kept. Extra arguments go to curl.
http_redirect() {
    local url="$1" line status="" location=""
    shift
    while IFS= read -r line; do
        line="${line%$'\r'}"
        if [[ "${line}" =~ ^HTTP/[0-9.]+[[:space:]]+([0-9]{3}) ]]; then
            # Only the last response counts (a 100 Continue comes before it)
            status="${BASH_REMATCH[1]}"
            location=""
        elif [[ "${line,,}" == location:* ]]; then
            read -r location <<<"${line#*:}"
        fi
    done < <(curl -s -D - -o /dev/null --connect-timeout 3 --max-time 8 "$@" "${url}" 2>/dev/null || true)
    printf '%s %s' "${status:-000}" "${location}"
}

# Local addresses listening on a TCP port, one per line (nothing when ss is
# missing or the port is closed)
listen_addrs() {
    local port="$1" local_addr ss_out
    have ss || return 0
    ss_out=$(ss -H -ltn "sport = :${port}" 2>/dev/null) || ss_out=""
    while read -r _ _ _ local_addr _; do
        if [[ -n "${local_addr}" ]]; then
            printf '%s\n' "${local_addr}"
        fi
    done <<<"${ss_out}"
}

# 0 when every listener on the port is on loopback, 1 when one is not,
# 2 when nothing listens (or it cannot be told)
loopback_only() {
    local addrs addr
    addrs=$(listen_addrs "$1")
    [[ -n "${addrs}" ]] || return 2
    while IFS= read -r addr; do
        case "${addr}" in
            127.* | "[::1]:"*) ;;
            *) return 1 ;;
        esac
    done <<<"${addrs}"
    return 0
}

# The host bindings a container publishes for TCP, one "address:port" per line
# (nothing when it publishes no port). Asks Docker, so it holds for any address
# the port was published on: loopback, one interface, or all of them.
published_bindings() {
    local out line
    have docker || return 0
    out=$(timeout 10 docker port "$1" 2>/dev/null) || out=""
    while IFS= read -r line; do
        if [[ "${line}" == *"/tcp -> "* ]]; then
            printf '%s\n' "${line#*"/tcp -> "}"
        fi
    done <<<"${out}"
}

# The host bindings a container publishes for UDP, one "address:port" per line.
published_udp_bindings() {
    local out line
    have docker || return 0
    out=$(timeout 10 docker port "$1" 2>/dev/null) || out=""
    while IFS= read -r line; do
        if [[ "${line}" == *"/udp -> "* ]]; then
            printf '%s\n' "${line#*"/udp -> "}"
        fi
    done <<<"${out}"
}

# How far the "address:port" lines in $1 reach: all (every interface), address
# (one address other than loopback), loopback, or none
bindings_scope() {
    local binding host scope="none"
    while IFS= read -r binding; do
        [[ -n "${binding}" ]] || continue
        host="${binding%:*}"
        case "${host}" in
            0.0.0.0 | "[::]") scope="all" ;;
            127.* | "[::1]") [[ "${scope}" == "none" ]] && scope="loopback" ;;
            *) [[ "${scope}" == "all" ]] || scope="address" ;;
        esac
    done <<<"$1"
    printf '%s' "${scope}"
}

# A URL that reaches the first "address:port" line in $1 from the Pi itself
# (a port bound to every interface also answers on loopback)
binding_url() {
    local binding="${1%%$'\n'*}" host port
    [[ -n "${binding}" ]] || return 1
    host="${binding%:*}"
    port="${binding##*:}"
    case "${host}" in
        0.0.0.0) host="127.0.0.1" ;;
        "[::]") host="[::1]" ;;
        *) ;;
    esac
    printf 'http://%s:%s' "${host}" "${port}"
}

# The Pi's LAN address: the source address of its route to the internet (nothing
# when ip is missing or there is no default route). A request the Pi sends to it
# reaches a service from that address, not from localhost, as a LAN client would.
lan_address() {
    local route word prev=""
    local -a words
    have ip || return 0
    route=$(ip -4 route get 1.1.1.1 2>/dev/null) || return 0
    read -ra words <<<"${route}"
    for word in "${words[@]}"; do
        if [[ "${prev}" == "src" && "${word}" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
            printf '%s' "${word}"
            return 0
        fi
        prev="${word}"
    done
}

# The Pi's Tailscale IPv4 address (nothing when Tailscale is missing, down or has none)
tailnet_address() {
    local addr
    have tailscale || return 0
    addr=$(timeout 10 tailscale ip -4 2>/dev/null | head -n 1) || addr=""
    if [[ "${addr}" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
        printf '%s' "${addr}"
    fi
}

load_containers() {
    have docker || return 1
    CONTAINER_TABLE=$(timeout 20 docker ps -a --format '{{.Names}}|{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.service"}}|{{.State}}|{{.Status}}' 2>/dev/null) || return 1
    DOCKER_OK=true
}

# The monitoring project's container for a compose service. Sets C_NAME,
# C_STATE and C_STATUS; returns 1 when there is none.
find_container() {
    local svc="$1" name project service state status
    C_NAME="" C_STATE="" C_STATUS=""
    while IFS='|' read -r name project service state status; do
        if [[ "${project}" == "${MONITORING_PROJECT}" && "${service}" == "${svc}" ]] || [[ "${name}" == "${MONITORING_PROJECT}-${svc}-1" ]]; then
            C_NAME="${name}" C_STATE="${state}" C_STATUS="${status}"
            return 0
        fi
    done <<<"${CONTAINER_TABLE}"
    return 1
}

# A container by its exact name (Pi-hole, the Fing agent)
find_container_by_name() {
    local wanted="$1" name state status
    C_NAME="" C_STATE="" C_STATUS=""
    while IFS='|' read -r name _ _ state status; do
        if [[ "${name}" == "${wanted}" ]]; then
            C_NAME="${name}" C_STATE="${state}" C_STATUS="${status}"
            return 0
        fi
    done <<<"${CONTAINER_TABLE}"
    return 1
}

# True when any container belongs to the monitoring project
project_present() {
    local name project
    while IFS='|' read -r name project _; do
        if [[ "${project}" == "${MONITORING_PROJECT}" || "${name}" == "${MONITORING_PROJECT}-"* ]]; then
            return 0
        fi
    done <<<"${CONTAINER_TABLE}"
    return 1
}

# The processes that run the Bridge: a Python interpreter on ${BRIDGE_DIR}/app.py.
# BRIDGE_PIDS gets the ones started by the full path. That is the only form the
# crontab watchdog can see: it looks for the path in the process list and starts
# another copy when it finds none. BRIDGE_RELATIVE_PIDS gets the ones started by a
# relative path (python3 app.py from the Bridge's own directory): they do run the
# Bridge, but the watchdog is blind to them. Working out where such a process was
# started from its directory is only how it is recognised as the Bridge; it never
# makes it count as started by the full path. A shell wrapper around the Bridge
# does not count. Returns 1 when ps is missing.
find_bridge_pids() {
    local ps_out pid comm args word script dir bridge_app
    local -a words
    BRIDGE_PIDS=()
    BRIDGE_RELATIVE_PIDS=()
    have ps || return 1
    ps_out=$(ps -ww -eo pid=,comm=,args= 2>/dev/null) || return 1
    bridge_app=$(readlink -m "${BRIDGE_DIR}/app.py" 2>/dev/null) || bridge_app="${BRIDGE_DIR}/app.py"
    while read -r pid comm args; do
        [[ "${comm}" == python* ]] || continue
        read -ra words <<<"${args}"
        script=""
        for word in "${words[@]}"; do
            if [[ "${word}" == *app.py ]]; then
                script="${word}"
                break
            fi
        done
        [[ -n "${script}" ]] || continue
        if [[ "${script}" == /* ]]; then
            script=$(readlink -m "${script}" 2>/dev/null) || continue
            if [[ "${script}" == "${bridge_app}" ]]; then
                BRIDGE_PIDS+=("${pid}")
            fi
        else
            dir=$(readlink "${PROC_DIR}/${pid}/cwd" 2>/dev/null) || continue
            script=$(readlink -m "${dir}/${script}" 2>/dev/null) || continue
            if [[ "${script}" == "${bridge_app}" ]]; then
                BRIDGE_RELATIVE_PIDS+=("${pid}")
            fi
        fi
    done <<<"${ps_out}"
}

# Reports whether a monitoring service's container is running. Returns 0 when
# it is (C_NAME is set), so that the detailed checks can go on.
check_container() {
    local svc="$1" label="$2"
    if ! find_container "${svc}"; then
        fail "${label}: container not found"
        fix "cd ~/internet-monitoring && docker compose ps (install the missing service with ./update.sh or ./setup.sh)"
        return 1
    fi
    if [[ "${C_STATE}" != "running" ]]; then
        fail "${label}: container ${C_NAME} is ${C_STATE} (${C_STATUS})"
        fix "cd ~/internet-monitoring && docker compose logs --tail 50 ${svc}"
        return 1
    fi
    if [[ "${C_STATUS}" == *"(unhealthy)"* ]]; then
        warn "${label}: container ${C_NAME} is running but unhealthy (${C_STATUS})"
        fix "cd ~/internet-monitoring && docker compose logs --tail 50 ${svc}"
        return 0
    fi
    pass "${label}: container ${C_NAME} - ${C_STATUS}"
    return 0
}

#===============================================================================
# Pi vitals, containers, Pi-hole, Prometheus and Grafana
#===============================================================================

# The names of the vcgencmd get_throttled flags that are set in the four bits
# from bit $2 up: 0 for what is happening now, 16 for what has happened since
# boot. $1 is the 0x value.
throttle_flags() {
    local value="$1" first="$2" i names=""
    local -a labels=("under-voltage" "Arm frequency capped" "throttled" "soft temperature limit")
    for i in 0 1 2 3; do
        if (((value >> (first + i)) & 1)); then
            names+="${names:+, }${labels[i]}"
        fi
    done
    printf '%s' "${names}"
}

check_throttling() {
    local out value now_flags since_flags
    if ! have vcgencmd; then
        note "Throttling and under-voltage were not checked: vcgencmd is not installed (sudo apt install raspi-utils)"
        return 0
    fi
    # vcgencmd reads /dev/vcio, which is root-only on the live Pi (a user in the video group can read it). Like
    # the EEPROM check, it is asked bare first and, when that gives nothing, again through run_root.
    out=$(timeout 10 vcgencmd get_throttled 2>/dev/null) || out=""
    value="${out#throttled=}"
    if [[ ! "${value}" =~ ^0x[0-9a-fA-F]+$ ]]; then
        out=$(run_root vcgencmd get_throttled 2>/dev/null) || out=""
        value="${out#throttled=}"
    fi
    if [[ ! "${value}" =~ ^0x[0-9a-fA-F]+$ ]]; then
        note "Could not read the throttling flags (vcgencmd get_throttled needs root here: run the audit with sudo, or allow vcgencmd through sudo -n)"
        return 0
    fi
    now_flags=$(throttle_flags "${value}" 0)
    since_flags=$(throttle_flags "${value}" 16)
    if [[ -n "${now_flags}" ]]; then
        warn "The Pi is throttled right now: ${now_flags} (${value})"
        fix "Check the power supply and the cooling (vcgencmd get_throttled)"
    elif [[ -n "${since_flags}" ]]; then
        warn "Since boot the Pi has had: ${since_flags} (${value}); it is not happening now"
        fix "Check the power supply and the cooling (vcgencmd get_throttled); the flags clear at the next reboot"
    else
        pass "No under-voltage or throttling since boot"
    fi
}

# Reads the "name : value" lines of smartctl or "nvme smart-log" (stdin) and
# prints health=, critical=, used=, media=, spare=, sparemin= and temp= for the
# values found. Only numbers and verdicts are kept: no model or serial number.
# smartctl groups the digits of its counters ("1,234"), so the commas go: a
# count of a thousand or more must still be a number.
# shellcheck disable=SC2016  # an awk program: its $ fields are not shell variables
NVME_SMART_AWK='
index($0, ":") == 0 { next }
{
    key = tolower(substr($0, 1, index($0, ":") - 1))
    gsub(/[^a-z0-9]/, "", key)
    val = substr($0, index($0, ":") + 1)
    sub(/^[[:space:]]+/, "", val)
    split(val, part, /[[:space:]]+/)
    first = part[1]
    gsub(/,/, "", first)
}
key == "smartoverallhealthselfassessmenttestresult" { print "health=" first }
key == "criticalwarning" { print "critical=" first }
key == "percentageused" { print "used=" first }
key == "mediaanddataintegrityerrors" || key == "mediaerrors" { print "media=" first }
key == "availablespare" { print "spare=" first }
key == "availablesparethreshold" { print "sparemin=" first }
key == "temperature" { print "temp=" first }
'

# SMART health of one NVMe device. Reading it needs root, so smartctl (or
# nvme-cli) runs through run_root; without either, or without root, the check
# degrades to a note. A reading that lacks a value the verdict rests on (cut
# short, or a counter that is not a number) is a warning, never a pass: a
# healthy drive is only reported when every value was seen.
check_nvme_device() {
    local dev="$1" name out="" parsed="" via="" key val missing=""
    local health="" critical="" used="" media="" spare="" sparemin="" crit_n=0
    name="${dev##*/}"
    if have smartctl; then
        # smartctl's exit status is a bitmask that is not zero for many harmless reasons: its text counts
        out=$(run_root smartctl -H -A "${dev}" 2>/dev/null) || true
        parsed=$(awk "${NVME_SMART_AWK}" <<<"${out}")
        via="smartctl"
    fi
    if [[ -z "${parsed}" ]] && have nvme; then
        out=$(run_root nvme smart-log "${dev}" 2>/dev/null) || true
        parsed=$(awk "${NVME_SMART_AWK}" <<<"${out}")
        via="nvme-cli"
    fi
    if [[ -z "${parsed}" ]]; then
        if have smartctl || have nvme; then
            note "Could not read ${name}'s SMART data - it needs root (run the audit with sudo, or allow smartctl through sudo -n)"
        else
            note "NVMe SMART was not checked: neither smartctl nor nvme is installed (sudo apt install smartmontools nvme-cli)"
        fi
        return 0
    fi
    while IFS='=' read -r key val; do
        case "${key}" in
            health) health="${val}" ;;
            critical) critical="${val}" ;;
            used) used="${val%\%}" ;;
            media) media="${val}" ;;
            spare) spare="${val%\%}" ;;
            sparemin) sparemin="${val%\%}" ;;
            *) ;;
        esac
    done <<<"${parsed}"

    # smartctl prints the critical warning in hex (0x00), nvme-cli in decimal
    if [[ "${critical}" =~ ^0x[0-9a-fA-F]+$ ]]; then
        crit_n=$((critical))
    elif [[ "${critical}" =~ ^[0-9]+$ ]]; then
        crit_n=$((10#${critical}))
    else
        missing+="${missing:+, }critical warning"
    fi
    # Only smartctl prints an overall health verdict; nvme-cli's log has none
    if [[ "${via}" == "smartctl" && -z "${health}" ]]; then
        missing+="${missing:+, }health assessment"
    fi
    [[ "${used}" =~ ^[0-9]+$ ]] || missing+="${missing:+, }percentage used"
    [[ "${spare}" =~ ^[0-9]+$ ]] || missing+="${missing:+, }available spare"
    [[ "${sparemin}" =~ ^[0-9]+$ ]] || missing+="${missing:+, }spare threshold"
    [[ "${media}" =~ ^[0-9]+$ ]] || missing+="${missing:+, }media errors"
    if ((crit_n != 0)); then
        fail "NVMe ${name} reports a critical warning (${critical}): spare capacity, temperature, reliability or a read-only drive"
        fix "sudo smartctl -a ${dev} (and back up what matters)"
    elif [[ -n "${health}" && "${health^^}" != "PASSED" ]]; then
        fail "NVMe ${name} SMART health assessment: ${health}"
        fix "sudo smartctl -a ${dev} (and back up what matters)"
    elif [[ "${spare}" =~ ^[0-9]+$ && "${sparemin}" =~ ^[0-9]+$ && "${spare}" -lt "${sparemin}" ]]; then
        fail "NVMe ${name}'s available spare (${spare}%) is below its threshold (${sparemin}%)"
        fix "sudo smartctl -a ${dev} (and back up what matters)"
    elif [[ "${media}" =~ ^[0-9]+$ && "${media}" -gt 0 ]]; then
        warn "NVMe ${name} has logged ${media} media and data integrity errors"
        fix "sudo smartctl -a ${dev}"
    elif [[ "${used}" =~ ^[0-9]+$ && "${used}" -ge 90 ]]; then
        warn "NVMe ${name} has used ${used}% of its rated endurance"
        fix "Plan a replacement: sudo smartctl -a ${dev}"
    elif [[ -n "${missing}" ]]; then
        warn "NVMe ${name}'s SMART reading (via ${via}) is incomplete - missing: ${missing} - so its health is not judged"
        fix "sudo smartctl -a ${dev}"
    else
        pass "NVMe ${name} SMART is healthy (via ${via}): ${used}% of its endurance used, ${media} media errors, available spare ${spare}%"
    fi
}

check_nvme() {
    local dev found=false
    while IFS= read -r dev; do
        found=true
        check_nvme_device "${dev}"
    done < <(compgen -G "${NVME_DEVICE_GLOB}" || true)
    if [[ "${found}" != "true" ]]; then
        note "No NVMe drive found - NVMe SMART was not checked"
    fi
}

# The EEPROM bootloader version. Check-only: it runs the bare rpi-eeprom-update,
# which reports and changes nothing. Applying an update (-a) stages it for the
# next reboot and changes boot behaviour, so no script of this repo ever does.
check_eeprom() {
    local out="" line current latest
    if ! have rpi-eeprom-update; then
        note "The EEPROM version was not checked: rpi-eeprom-update is not installed (sudo apt install rpi-eeprom)"
        return 0
    fi
    out=$(timeout 30 rpi-eeprom-update 2>&1) || true
    if [[ "${out}" != *"BOOTLOADER:"* ]]; then
        out=$(run_root rpi-eeprom-update 2>&1) || true
    fi
    line=$(awk '/^[[:space:]]*BOOTLOADER:/ { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }' <<<"${out}")
    current=$(awk '/^[[:space:]]*CURRENT:/ { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }' <<<"${out}")
    latest=$(awk '/^[[:space:]]*LATEST:/ { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }' <<<"${out}")
    case "${line,,}" in
        *"up to date"*) pass "The EEPROM bootloader is up to date${current:+ (${current})}" ;;
        *update*)
            note "An EEPROM bootloader update is available${current:+ (installed: ${current}${latest:+, latest: ${latest}})}"
            fix "Read the release notes, then apply it by hand: sudo rpi-eeprom-update -a (it stages for the next reboot and changes boot behaviour; no script here applies it)"
            ;;
        "") note "Could not read the EEPROM state from rpi-eeprom-update (some releases need root: run the audit with sudo)" ;;
        *) note "The EEPROM bootloader state is: ${line}" ;;
    esac
}

check_vitals() {
    local temp_raw temp_c pct total avail load cores df_out
    section "Pi vitals"

    if [[ -r /sys/class/thermal/thermal_zone0/temp ]]; then
        read -r temp_raw </sys/class/thermal/thermal_zone0/temp
        if [[ "${temp_raw}" =~ ^[0-9]+$ ]]; then
            temp_c=$((temp_raw / 1000))
            if ((temp_c >= 80)); then
                fail "CPU temperature is ${temp_c} C"
                fix "Check the case, the fan and the airflow"
            elif ((temp_c >= 70)); then
                warn "CPU temperature is ${temp_c} C"
                fix "Check the case, the fan and the airflow"
            else
                pass "CPU temperature is ${temp_c} C"
            fi
        fi
    fi

    check_throttling

    df_out=$(df -P / 2>/dev/null) || df_out=""
    pct=$(awk 'NR==2 {gsub("%", "", $5); print $5}' <<<"${df_out}")
    if [[ "${pct}" =~ ^[0-9]+$ ]]; then
        if ((pct >= 95)); then
            fail "Root filesystem is ${pct}% full"
            fix "docker system df (see what uses the space) and sudo apt clean"
        elif ((pct >= 85)); then
            warn "Root filesystem is ${pct}% full"
            fix "docker system df (see what uses the space) and sudo apt clean"
        else
            pass "Root filesystem is ${pct}% full"
        fi
    fi

    total=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
    avail=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null)
    if [[ "${total}" =~ ^[0-9]+$ && "${avail}" =~ ^[0-9]+$ && "${total}" -gt 0 ]]; then
        pct=$((avail * 100 / total))
        if ((pct < 10)); then
            warn "Only ${pct}% of the memory is available"
            fix "docker stats --no-stream (find the container that uses it)"
        else
            pass "${pct}% of the memory is available"
        fi
    fi

    if [[ -r /proc/loadavg ]]; then
        read -r _ load _ </proc/loadavg
        cores=$(nproc 2>/dev/null) || cores=1
        if awk -v l="${load}" -v c="${cores}" 'BEGIN {exit !(l > c * 2)}'; then
            warn "The 5-minute load average is ${load} on ${cores} cores"
            fix "top, or docker stats --no-stream (find what uses the CPU)"
        else
            pass "The 5-minute load average is ${load} on ${cores} cores"
        fi
    fi

    check_nvme
    check_eeprom
}

check_containers() {
    local name state status running=0 problems=0
    section "Containers"
    if [[ "${DOCKER_OK}" != "true" ]]; then
        fail "Docker is not accessible - containers were not checked"
        fix "Is Docker running, and is your user in the docker group? Try: docker ps"
        return 0
    fi
    while IFS='|' read -r name _ _ state status; do
        [[ -n "${name}" ]] || continue
        if [[ "${state}" != "running" ]]; then
            warn "${name} is ${state} (${status})"
            fix "docker logs --tail 50 ${name}"
            problems=$((problems + 1))
        elif [[ "${status}" == *"(unhealthy)"* ]]; then
            warn "${name} is running but unhealthy (${status})"
            fix "docker logs --tail 50 ${name}"
            problems=$((problems + 1))
        else
            running=$((running + 1))
        fi
    done <<<"${CONTAINER_TABLE}"
    if ((problems == 0)); then
        pass "${running} containers running, none stopped, restarting or unhealthy"
    fi
    check_restart_counts
}

# Docker's own restarts of a container (its restart policy at work) show up in
# RestartCount; a container recreated or restarted by hand starts again at 0.
# A few restarts are normal over a Pi's uptime: only more than RESTART_WARN warn.
check_restart_counts() {
    local name count out restarted=0
    local -a names=()
    while IFS='|' read -r name _; do
        if [[ -n "${name}" ]]; then
            names+=("${name}")
        fi
    done <<<"${CONTAINER_TABLE}"
    ((${#names[@]} > 0)) || return 0
    out=$(timeout 20 docker inspect --format '{{.Name}}|{{.RestartCount}}' "${names[@]}" 2>/dev/null) || true
    while IFS='|' read -r name count; do
        if [[ "${count}" =~ ^[0-9]+$ && "${count}" -gt "${RESTART_WARN}" ]]; then
            warn "${name#/} has been restarted ${count} times by Docker since it was last started"
            fix "docker logs --tail 50 ${name#/}"
            restarted=$((restarted + 1))
        fi
    done <<<"${out}"
    if ((restarted == 0)); then
        if [[ -n "${out}" ]]; then
            pass "No container has been restarted by Docker more than ${RESTART_WARN} times"
        else
            note "Could not read the container restart counts"
        fi
    fi
}

check_pihole() {
    local answer pihole_name=""
    section "Pi-hole"
    if [[ "${DOCKER_OK}" == "true" ]]; then
        if ! find_container_by_name pihole; then
            note "No pihole container - Pi-hole is not installed here"
            return 0
        fi
        if [[ "${C_STATE}" != "running" ]]; then
            fail "Pi-hole container is ${C_STATE} (${C_STATUS})"
            fix "cd ~/pi-hole && docker compose logs --tail 50"
            return 0
        fi
        pass "Pi-hole container: ${C_STATUS}"
        pihole_name="${C_NAME}"
    fi
    if have dig; then
        answer=$(timeout 10 dig @127.0.0.1 +time=3 +tries=1 +short cloudflare.com A 2>/dev/null) || answer=""
        if [[ -n "${answer}" ]]; then
            pass "Pi-hole answers DNS queries"
        else
            fail "Pi-hole does not answer DNS queries on 127.0.0.1:53"
            fix "cd ~/pi-hole && docker compose logs --tail 50"
        fi
    fi
    if [[ -n "${pihole_name}" ]]; then
        check_pihole_details "${pihole_name}"
    fi
}

# Blocking, the gravity database and today's FTL errors of the running Pi-hole
# container $1 (Pi-hole v6: pihole-FTL --config, /var/log/pihole/FTL.log).
# Blocking is the owner's own switch: they turn it on and off themselves and do
# not want it tracked. It is shown for information, on or off, and is never a
# warning, a failure or a fix: nothing here re-enables it.
check_pihole_details() {
    local name="$1" state rc mtime now age today closed
    state=$(timeout 20 docker exec "${name}" pihole-FTL --config dns.blocking.active 2>/dev/null) || state=""
    state="${state//[[:space:]]/}"
    case "${state}" in
        true) note "Pi-hole blocking is on (your own switch: shown, never judged or changed)" ;;
        false) note "Pi-hole blocking is off (your own switch: shown, never judged or changed)" ;;
        *) note "Could not read whether Pi-hole blocking is on or off" ;;
    esac

    rc=0
    timeout 20 docker exec "${name}" test -s "${PIHOLE_GRAVITY_DB}" >/dev/null 2>&1 || rc=$?
    case "${rc}" in
        0)
            mtime=$(timeout 20 docker exec "${name}" stat -c %Y "${PIHOLE_GRAVITY_DB}" 2>/dev/null) || mtime=""
            if [[ "${mtime}" =~ ^[0-9]+$ ]]; then
                now=$(date +%s)
                age=$((now - mtime))
                # Compared in seconds, so 10 days 23 hours is over a 10-day limit; exactly the limit passes
                if ((age <= GRAVITY_MAX_DAYS * 86400)); then
                    pass "Pi-hole's gravity database is $((age / 86400)) days old"
                else
                    warn "Pi-hole's gravity database is over the ${GRAVITY_MAX_DAYS}-day limit: $((age / 86400)) days and $((age % 86400 / 3600)) hours old - Pi-hole rebuilds it weekly"
                    fix "docker exec ${name} pihole -g"
                fi
            else
                note "Could not read the age of Pi-hole's gravity database"
            fi
            ;;
        1)
            fail "Pi-hole has no gravity database (${PIHOLE_GRAVITY_DB}) - no blocklist is loaded"
            fix "docker exec ${name} pihole -g"
            ;;
        *) note "Could not look for Pi-hole's gravity database" ;;
    esac

    # The container's own date, so that it matches the timestamps in its log
    today=$(timeout 10 docker exec "${name}" date +%F 2>/dev/null) || today=""
    closed=""
    if [[ "${today}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        closed=$(timeout 30 docker exec "${name}" grep -c "${today}.*Connection prematurely closed" "${PIHOLE_FTL_LOG}" 2>/dev/null) || true
    fi
    if [[ ! "${closed}" =~ ^[0-9]+$ ]]; then
        note "Could not read today's lines of ${PIHOLE_FTL_LOG}"
    elif ((closed > FTL_CLOSED_FAIL)); then
        fail "Pi-hole FTL logged ${closed} \"Connection prematurely closed\" lines today (more than ${FTL_CLOSED_FAIL})"
        fix "Look at Unbound's TCP settings (tcp-idle-timeout is in milliseconds) - see unbound/ROLLBACK.txt"
    elif ((closed > FTL_CLOSED_WARN)); then
        warn "Pi-hole FTL logged ${closed} \"Connection prematurely closed\" lines today (a warning above ${FTL_CLOSED_WARN})"
        fix "docker exec ${name} grep 'Connection prematurely closed' ${PIHOLE_FTL_LOG}"
    elif ((closed > 0)); then
        pass "Pi-hole FTL logged ${closed} \"Connection prematurely closed\" lines today (the usual trickle: a warning above ${FTL_CLOSED_WARN})"
    else
        pass "Pi-hole FTL logged no \"Connection prematurely closed\" lines today"
    fi
}

# Every Prometheus target is "unknown", so nothing has been scraped (argument 1: how many targets, 2: their
# jobs, comma separated). Just after a start that is a note, because a target is first scraped within one
# scrape interval of the start. Past PROM_FIRST_SCRAPE_GRACE, or when the start time cannot be read, it is a
# warning: a Prometheus that never scrapes would otherwise stay quiet in every audit.
check_prometheus_unscraped() {
    local total="$1" job_list="${2//,/, }" body up_seconds age grace
    body=$(http_body "http://127.0.0.1:${PROMETHEUS_PORT}/api/v1/status/runtimeinfo")
    up_seconds=$(python3 -c "${PROM_UPTIME_PY}" <<<"${body}" 2>/dev/null) || up_seconds=""
    if [[ "${up_seconds}" =~ ^[0-9]+$ ]]; then
        age=$(duration_text "${up_seconds}")
        if ((up_seconds < PROM_FIRST_SCRAPE_GRACE)); then
            grace=$(duration_text "${PROM_FIRST_SCRAPE_GRACE}")
            note "${total} of ${total} Prometheus targets have not been scraped yet (jobs: ${job_list}): Prometheus started ${age} ago, which is normal; this becomes a warning after ${grace}"
            return 0
        fi
        warn "None of the ${total} Prometheus targets has been scraped (jobs: ${job_list}) although Prometheus has been up for ${age}: scraping has not started"
    else
        warn "None of the ${total} Prometheus targets has been scraped (jobs: ${job_list}) and Prometheus's start time could not be read, so a start a moment ago cannot be ruled out"
    fi
    fix "Open http://<pi>:${PROMETHEUS_PORT}/targets to see why, or: cd ~/internet-monitoring && docker compose logs --tail 50 prometheus"
}

check_monitoring() {
    local code body summary targets down waiting down_names waiting_names
    section "Prometheus, Grafana and the node exporter"
    code=$(http_code "http://127.0.0.1:${PROMETHEUS_PORT}/-/ready")
    if [[ "${code}" == "200" ]]; then
        pass "Prometheus is ready (port ${PROMETHEUS_PORT})"
        if have python3; then
            body=$(http_body "http://127.0.0.1:${PROMETHEUS_PORT}/api/v1/targets?state=active")
            summary=$(python3 -c "${PROM_TARGETS_PY}" <<<"${body}" 2>/dev/null) || summary=""
            if [[ -n "${summary}" ]]; then
                read -r targets down waiting down_names waiting_names <<<"${summary}"
                if [[ "${down}" != "0" ]]; then
                    fail "${down} of ${targets} Prometheus targets are down (jobs: ${down_names//,/, })"
                    fix "Open http://<pi>:${PROMETHEUS_PORT}/targets to see which and why"
                elif [[ "${waiting}" == "0" ]]; then
                    pass "All ${targets} Prometheus targets are up"
                elif ((waiting < targets)); then
                    pass "All $((targets - waiting)) Prometheus targets that have been scraped are up"
                fi
                if ((waiting > 0 && waiting == targets)); then
                    check_prometheus_unscraped "${targets}" "${waiting_names}"
                elif [[ "${waiting}" != "0" ]]; then
                    # Known noise, not a fault: a target scraped hourly has no health until its first scrape
                    note "${waiting} of ${targets} Prometheus targets have not been scraped yet (jobs: ${waiting_names//,/, }): normal for a target scraped hourly, like the speedtest"
                fi
            fi
        fi
    else
        fail "Prometheus is not ready on port ${PROMETHEUS_PORT} (HTTP ${code})"
        fix "cd ~/internet-monitoring && docker compose logs --tail 50 prometheus"
    fi

    code=$(http_code "http://127.0.0.1:${GRAFANA_PORT}/api/health")
    if [[ "${code}" == "200" ]]; then
        pass "Grafana is healthy (port ${GRAFANA_PORT})"
    else
        fail "Grafana is not healthy on port ${GRAFANA_PORT} (HTTP ${code})"
        fix "cd ~/internet-monitoring && docker compose logs --tail 50 grafana"
    fi

    code=$(http_code "http://127.0.0.1:${NODE_EXPORTER_PORT}/metrics")
    if [[ "${code}" == "200" ]]; then
        pass "The node exporter answers (port ${NODE_EXPORTER_PORT})"
    else
        fail "The node exporter does not answer on port ${NODE_EXPORTER_PORT} (HTTP ${code})"
        fix "cd ~/internet-monitoring && docker compose logs --tail 50 nodeexp"
    fi
}

#===============================================================================
# Security services
#===============================================================================
check_unbound() {
    local out rc last value tcp_conns answer ad_re logs log_lines bindings udp_bindings published scope image mounts conf conf_file
    section "Unbound"
    check_container unbound "Unbound" || return 0

    # Every docker exec below runs a binary directly (unbound-checkconf, drill):
    # the klutchell/unbound image is distroless and has no shell
    conf="${UNBOUND_CONF}"
    conf_file="${UNBOUND_CONF_FILE}"
    image=$(timeout 10 docker inspect --format '{{.Config.Image}}' "${C_NAME}" 2>/dev/null) || image=""
    if [[ "${image}" == *mvance/unbound* ]]; then
        warn "Unbound still runs ${image}, an image that is no longer maintained (klutchell/unbound replaces it)"
        fix "./update.sh moves it over: the new image and config are checked before anything stops, and the old config stays for a rollback (docs/pi/README.md, Unbound)"
        conf="${UNBOUND_MVANCE_CONF}"
        conf_file="${UNBOUND_MVANCE_CONF_FILE}"
    fi

    out=$(timeout 20 docker exec "${C_NAME}" unbound-checkconf "${conf}" 2>&1)
    rc=$?
    if [[ "${rc}" -eq 0 ]]; then
        pass "Unbound configuration is valid (unbound-checkconf)"
    else
        last="${out##*$'\n'}"
        fail "Unbound configuration is not valid: ${last}"
        fix "Edit ${conf_file} (see unbound/ROLLBACK.txt), then run: docker exec ${C_NAME} unbound-checkconf ${conf}"
    fi

    # Unbound caps tcp-idle-timeout at 120000 ms (2 minutes), so deathstar.conf's 300000 is
    # applied as 120000. That is the value wanted: the effective one is read here, and anything
    # from one second up is accepted.
    value=$(timeout 20 docker exec "${C_NAME}" unbound-checkconf -o tcp-idle-timeout "${conf}" 2>/dev/null) || value=""
    value="${value//[[:space:]]/}"
    if [[ "${value}" =~ ^[0-9]+$ ]]; then
        if ((value < 1000)); then
            warn "Unbound tcp-idle-timeout is ${value} - the unit is milliseconds, so this is under one second (the applied value is normally 120000, 2 minutes)"
            fix "Remove or fix tcp-idle-timeout in ${conf_file} (see unbound/ROLLBACK.txt)"
        else
            pass "Unbound tcp-idle-timeout is ${value} ms ($((value / 1000)) s)"
        fi
    else
        note "Could not read Unbound's tcp-idle-timeout"
    fi

    tcp_conns=$(timeout 20 docker exec "${C_NAME}" unbound-checkconf -o incoming-num-tcp "${conf}" 2>/dev/null) || tcp_conns=""
    tcp_conns="${tcp_conns//[[:space:]]/}"
    if [[ "${tcp_conns}" =~ ^[0-9]+$ ]]; then
        if ((tcp_conns < 100)); then
            warn "Unbound incoming-num-tcp is ${tcp_conns} (the tuned value is 100)"
            fix "Set incoming-num-tcp: 100 in ${conf_file} (see unbound/ROLLBACK.txt)"
        else
            pass "Unbound incoming-num-tcp is ${tcp_conns}"
        fi
    fi

    # Unbound publishes no host port: only containers on its Docker network (Pi-hole) can reach
    # it, so it is asked from inside its own container, as its healthcheck does. The order matters
    # to this drill build: the options (-p, -D) come before @server. With the server first,
    # the port is silently ignored and port 53 is asked instead.
    answer=$(timeout 15 docker exec "${C_NAME}" drill -p "${UNBOUND_PORT}" -D @127.0.0.1 cloudflare.com A 2>&1)
    # drill prints "flags: qr rd ra ad ;" when the answer was DNSSEC-validated
    ad_re='flags:[^;]*[[:space:]]ad([[:space:];]|$)'
    if [[ "${answer}" == *"executable file not found"* ]]; then
        note "Could not ask Unbound: its container has no drill command"
    elif [[ "${answer}" == *NOERROR* && "${answer}" =~ [[:space:]]IN[[:space:]]+A[[:space:]] ]]; then
        pass "Unbound resolves names (asked inside its container, port ${UNBOUND_PORT})"
        if [[ "${answer}" =~ ${ad_re} ]]; then
            pass "Unbound validates DNSSEC (answer carries the ad flag)"
        else
            warn "Unbound's answer was not DNSSEC-validated (no ad flag)"
            fix "cd ~/internet-monitoring && docker compose logs --tail 50 unbound"
        fi
    else
        fail "Unbound does not resolve names (asked inside its container on port ${UNBOUND_PORT})"
        fix "docker exec ${C_NAME} drill -p ${UNBOUND_PORT} @127.0.0.1 cloudflare.com (the container's own healthcheck), then docker logs --tail 50 ${C_NAME}"
    fi

    # TCP and UDP decide together how far Unbound is published: DNS answers on UDP, so a loopback TCP
    # binding says nothing about a UDP one on every interface
    bindings=$(published_bindings "${C_NAME}")
    udp_bindings=$(published_udp_bindings "${C_NAME}")
    published="${bindings//$'\n'/, }"
    if [[ -n "${udp_bindings}" ]]; then
        published="${published:+TCP ${published}; }UDP ${udp_bindings//$'\n'/, }"
    fi
    scope=$(bindings_scope "${bindings}"$'\n'"${udp_bindings}")
    if [[ "${scope}" == "none" ]]; then
        pass "Unbound publishes no port - only Pi-hole, on the same Docker network, can reach it"
    elif [[ -z "${bindings}" && "${scope}" == "loopback" ]]; then
        note "Unbound is published only on UDP (${udp_bindings//$'\n'/, }) and has no TCP publication; the live Pi publishes nothing"
    elif [[ "${scope}" == "loopback" ]]; then
        note "Unbound is published on ${published} - harmless, but the live Pi publishes nothing"
    else
        if [[ -z "${bindings}" ]]; then
            warn "Unbound is published on UDP (${udp_bindings//$'\n'/, }) but has no TCP publication; the live Pi publishes nothing"
        else
            warn "Unbound is published on ${published} - other hosts can query it; the live Pi publishes nothing"
        fi
        fix "Remove the ports: lines of the unbound service in ~/internet-monitoring/docker-compose.yml, then docker compose up -d unbound"
    fi

    # An older Pi carries a one-line file mounted at the mvance config path so that this
    # audit kept passing. It no longer needs it; removing the mount is left to the owner.
    mounts=$(timeout 10 docker inspect --format '{{range .Mounts}}{{.Destination}}{{"\n"}}{{end}}' "${C_NAME}" 2>/dev/null) || mounts=""
    if [[ "${image}" != *mvance/unbound* && "${mounts}" == *"${UNBOUND_MVANCE_CONF}"* ]]; then
        note "Unbound's container still mounts the old audit shim at ${UNBOUND_MVANCE_CONF} - this audit no longer needs it (docs/pi/README.md, Unbound)"
    fi

    logs=$(timeout 20 docker logs --since 1h "${C_NAME}" 2>&1) || logs=""
    log_lines=$(grep -ciE 'warn|error|fail' <<<"${logs}") || log_lines=0
    if [[ "${log_lines}" =~ ^[0-9]+$ && "${log_lines}" -gt 0 ]]; then
        warn "Unbound logged ${log_lines} warning or error lines in the last hour"
        fix "docker logs --since 1h ${C_NAME}"
    else
        pass "No Unbound warnings or errors in the last hour"
    fi

    check_pihole_upstream
}

# Pi-hole's DNS upstreams must include Unbound (port 5335)
check_pihole_upstream() {
    local upstreams
    find_container_by_name pihole || return 0
    [[ "${C_STATE}" == "running" ]] || return 0
    upstreams=$(timeout 15 docker exec pihole pihole-FTL --config dns.upstreams 2>/dev/null) || upstreams=""
    upstreams="${upstreams//$'\n'/ }"
    if [[ -z "${upstreams}" ]]; then
        note "Could not read Pi-hole's DNS upstreams"
    elif [[ "${upstreams}" == *5335* ]]; then
        pass "Pi-hole uses Unbound as its upstream (${upstreams})"
    else
        warn "Pi-hole does not use Unbound yet (its upstreams: ${upstreams})"
        fix "Switch over: docker exec pihole pihole-FTL --config dns.upstreams '[\"unbound#5335\"]' (restart Pi-hole after Unbound is recreated)"
    fi
}

# Whether Suricata's logs are being rotated, told by their sizes (stat, run
# inside the container): a log beyond SURICATA_LOG_WARN_MB means nothing rotates it.
# stats.log is the one that reached 1.7 GB on the live Pi when a rotation script did
# not list it.
check_suricata_log_sizes() {
    local name="$1" out size file mib biggest=0 biggest_name="" big=false log
    local -a logs paths=()
    read -ra logs <<<"${SURICATA_LOGS}"
    for log in "${logs[@]}"; do
        paths+=("${SURICATA_LOG_DIR}/${log}")
    done
    # stat prints the logs that exist and fails for the ones that do not
    out=$(timeout 20 docker exec "${name}" stat -c '%s %n' "${paths[@]}" 2>/dev/null) || true
    if [[ -z "${out}" ]]; then
        note "Could not read the sizes of Suricata's logs"
        return 0
    fi
    while read -r size file; do
        [[ "${size}" =~ ^[0-9]+$ ]] || continue
        mib=$((size / 1048576))
        if ((mib > SURICATA_LOG_WARN_MB)); then
            warn "Suricata's ${file##*/} is ${mib} MiB - nothing is rotating it"
            fix "Rotate now with ~/internet-monitoring/suricata/rotate-suricata-logs.sh and schedule it every 6 hours (docs/pi/README.md, Suricata upkeep); a script of your own must list ${file##*/}"
            big=true
        fi
        if ((size > biggest)); then
            biggest="${size}"
            biggest_name="${file##*/}"
        fi
    done <<<"${out}"
    if [[ "${big}" != "true" ]]; then
        pass "Suricata's logs are all under ${SURICATA_LOG_WARN_MB} MiB (the largest is ${biggest_name}, $((biggest / 1048576)) MiB)"
    fi
}

check_suricata() {
    local rules summary total high medium low mtime now age
    section "Suricata"
    check_container suricata "Suricata" || return 0

    rules=$(timeout 20 docker exec "${C_NAME}" sh -c "test -s ${SURICATA_RULES} && grep -c '^alert ' ${SURICATA_RULES}" 2>/dev/null) || true
    if [[ "${rules}" =~ ^[0-9]+$ && "${rules}" -gt 0 ]]; then
        pass "Suricata has ${rules} rules loaded"
        # The rules only change when suricata-update runs (a daily cron job on the live Pi)
        mtime=$(timeout 20 docker exec "${C_NAME}" stat -c %Y "${SURICATA_RULES}" 2>/dev/null) || mtime=""
        if [[ "${mtime}" =~ ^[0-9]+$ ]]; then
            now=$(date +%s)
            age=$((now - mtime))
            if ((age <= SURICATA_RULES_MAX_DAYS * 86400)); then
                pass "Suricata's rules were updated $((age / 86400)) days ago"
            else
                warn "Suricata's rules are over the ${SURICATA_RULES_MAX_DAYS}-day limit: $((age / 86400)) days and $((age % 86400 / 3600)) hours old"
                note "Nothing updates them unless suricata-update runs from cron"
                fix "cd ~/internet-monitoring && docker compose exec -T suricata suricata-update --fail (reloads them too); schedule it daily: docs/pi/README.md, Suricata upkeep"
            fi
        fi
    else
        warn "Suricata has no rules loaded - it runs without detections"
        fix "cd ~/internet-monitoring && docker compose run --rm --no-deps suricata suricata-update --fail, then docker compose restart suricata"
    fi

    check_suricata_log_sizes "${C_NAME}"

    if ! timeout 20 docker exec "${C_NAME}" test -r "${SURICATA_EVE}" >/dev/null 2>&1; then
        warn "Suricata has not written ${SURICATA_EVE} yet"
        fix "cd ~/internet-monitoring && docker compose logs --tail 50 suricata"
        return 0
    fi
    if ! have python3; then
        note "python3 is not installed - Suricata alerts were not counted"
        return 0
    fi
    summary=$(timeout 60 docker exec "${C_NAME}" tail -c "${EVE_TAIL_BYTES}" "${SURICATA_EVE}" 2>/dev/null | python3 -c "${SURICATA_ALERTS_PY}" 2>/dev/null) || summary=""
    if [[ -z "${summary}" ]]; then
        note "Could not count the Suricata alerts"
        return 0
    fi
    read -r total high medium low <<<"${summary}"
    if [[ "${high}" =~ ^[0-9]+$ && "${high}" -gt 0 ]]; then
        warn "Suricata's current log holds ${total} alerts from the last 24 hours: ${high} high, ${medium} medium, ${low} low"
        fix "docker exec ${C_NAME} tail -n 200 ${SURICATA_EVE} (look for \"severity\":1)"
    else
        pass "Suricata's current log holds ${total} alerts from the last 24 hours: ${high} high, ${medium} medium, ${low} low"
    fi
}

check_ntopng() {
    local code rc
    section "ntopng"
    check_container ntopng "ntopng" || return 0

    code=$(http_code "${NTOPNG_URL}/")
    if [[ "${code}" =~ ^[0-9]+$ && "${code}" != "000" && "${code}" -lt 500 ]]; then
        pass "ntopng UI answers on 127.0.0.1:3000 (HTTP ${code})"
    else
        fail "ntopng UI does not answer on 127.0.0.1:3000 (HTTP ${code})"
        fix "cd ~/internet-monitoring && docker compose logs --tail 50 ntopng"
    fi

    rc=0
    loopback_only 3000 || rc=$?
    if [[ "${rc}" -eq 1 ]]; then
        warn "The ntopng UI listens on more than localhost - it is meant to be reachable from the Pi only"
        fix "Keep -w 127.0.0.1:3000 in the ntopng command of ~/internet-monitoring/docker-compose.yml"
    fi
}

check_alertmanager() {
    local code body names rest name name_re
    section "Alertmanager"
    check_container alertmanager "Alertmanager" || return 0

    code=$(http_code "${ALERTMANAGER_URL}/-/healthy")
    if [[ "${code}" != "200" ]]; then
        fail "Alertmanager does not answer on 127.0.0.1:9093 (HTTP ${code})"
        fix "cd ~/internet-monitoring && docker compose logs --tail 50 alertmanager"
        return 0
    fi
    pass "Alertmanager is healthy (127.0.0.1:9093)"

    body=$(http_body "${ALERTMANAGER_URL}/api/v2/alerts?active=true&silenced=false&inhibited=false")
    if [[ "${body}" == "[]" ]]; then
        pass "Alertmanager has no active alerts"
    elif [[ "${body}" == "["* ]]; then
        names="" rest="${body}"
        name_re='"alertname"[[:space:]]*:[[:space:]]*"([^"]*)"'
        while [[ "${rest}" =~ ${name_re} ]]; do
            name="${BASH_REMATCH[1]//[^[:print:]]/?}"
            rest="${rest#*"${BASH_REMATCH[0]}"}"
            [[ ", ${names}, " == *", ${name}, "* ]] || names+="${names:+, }${name}"
        done
        warn "Alertmanager has active alerts: ${names:-unnamed}"
        fix "curl -s '${ALERTMANAGER_URL}/api/v2/alerts?active=true' (alerts are also sent to the ntfy topic deathstar-alerts)"
    else
        warn "Could not read the active alerts from Alertmanager"
    fi

    body=$(http_body "http://127.0.0.1:${PROMETHEUS_PORT}/api/v1/alertmanagers")
    if [[ "${body}" == *'"activeAlertmanagers":[{'* ]]; then
        pass "Prometheus sends its alerts to Alertmanager"
    elif [[ -n "${body}" ]]; then
        warn "Prometheus has no Alertmanager configured - alerts are not routed to ntfy"
        fix "Run ./update.sh (it wires Prometheus to Alertmanager)"
    else
        note "Prometheus did not answer - alert routing was not checked"
    fi
}

check_ntfy() {
    local bindings scope where url body
    section "ntfy"
    check_container ntfy "ntfy" || return 0

    # ntfy is published on one address (the Pi's tailnet address on the live Pi), not on
    # loopback: ask Docker where, and fall back to its own container when it publishes nothing
    bindings=$(published_bindings "${C_NAME}")
    scope=$(bindings_scope "${bindings}")
    if [[ -n "${bindings}" ]]; then
        where="${bindings//$'\n'/, }"
        url=$(binding_url "${bindings}")
        body=$(http_body "${url}/v1/health")
    else
        where="inside its container, no published port"
        body=$(timeout 15 docker exec "${C_NAME}" wget -q -O - "http://127.0.0.1:${NTFY_CONTAINER_PORT}/v1/health" 2>/dev/null) || body=""
    fi
    if [[ "${body}" =~ \"healthy\"[[:space:]]*:[[:space:]]*true ]]; then
        pass "ntfy answers and is healthy (${where})"
    else
        fail "ntfy does not answer (${where})"
        fix "cd ~/internet-monitoring && docker compose logs --tail 50 ntfy"
    fi

    # ntfy has no login: the address it is published on is the only access control
    case "${scope}" in
        none)
            warn "ntfy publishes no port - phones and other devices cannot subscribe to it"
            fix "Publish it on the Pi's tailnet address (NTFY_BIND_ADDRESS in ~/internet-monitoring/.env), then docker compose up -d ntfy"
            ;;
        all)
            warn "ntfy is published on all interfaces (${where}) and has no login - the live Pi binds its tailnet address only"
            fix "Bind the tailnet address in ntfy's ports: line (NTFY_BIND_ADDRESS in ~/internet-monitoring/.env), then docker compose up -d ntfy"
            ;;
        loopback) note "ntfy is published on ${where} only - other devices cannot subscribe to it" ;;
        *) pass "ntfy is published on ${where} only, not on all interfaces" ;;
    esac
}

check_security_services() {
    if [[ "${DOCKER_OK}" != "true" ]]; then
        section "Security services"
        fail "Docker is not accessible - Unbound, Suricata, ntopng, Alertmanager and ntfy were not checked"
        fix "Is Docker running, and is your user in the docker group? Try: docker ps"
        return 0
    fi
    if ! project_present; then
        section "Security services"
        note "The internet-monitoring stack is not installed - Unbound, Suricata, ntopng, Alertmanager and ntfy skipped"
        return 0
    fi
    check_unbound
    check_suricata
    check_ntopng
    check_alertmanager
    check_ntfy
}

#===============================================================================
# Fing agent and Death Star Bridge
#===============================================================================
check_fing() {
    local perms key response code body summary devices online
    section "Fing agent"
    if [[ "${DOCKER_OK}" == "true" ]]; then
        if ! find_container_by_name "${FING_CONTAINER}"; then
            # The key file is what is left of an agent that was set up here: without
            # its container that is a loss. With neither, this Pi never had Fing
            if [[ -e "${FING_KEY_FILE}" ]]; then
                fail "No ${FING_CONTAINER} container, but the Fing API key file exists (${FING_KEY_FILE}) - the agent was set up here and is gone"
                fix "Start the agent again with its original options (this repo does not hold them); if it was removed on purpose, remove ${FING_KEY_FILE} too"
            else
                note "No ${FING_CONTAINER} container and no Fing API key file - the Fing agent is not installed (optional)"
            fi
            return 0
        fi
        if [[ "${C_STATE}" != "running" ]]; then
            fail "Fing agent container is ${C_STATE} (${C_STATUS})"
            fix "docker logs --tail 50 ${FING_CONTAINER}"
            return 0
        fi
        pass "Fing agent container: ${C_STATUS}"
    fi

    code=$(http_code "${FING_URL}/1/devices")
    if [[ "${code}" == "000" ]]; then
        fail "The Fing local API does not answer at ${FING_URL}"
        fix "docker logs --tail 50 ${FING_CONTAINER}"
        return 0
    fi
    if [[ ! -r "${FING_KEY_FILE}" ]]; then
        pass "The Fing local API answers (HTTP ${code}); there is no readable API key file, so devices are not counted"
        return 0
    fi

    perms=$(stat -c '%a' "${FING_KEY_FILE}" 2>/dev/null) || perms=""
    if [[ -n "${perms}" && "${perms}" != "600" && "${perms}" != "400" ]]; then
        warn "The Fing API key file can be read by other users (mode ${perms})"
        fix "chmod 600 ${FING_KEY_FILE}"
    fi

    key=$(head -c 256 "${FING_KEY_FILE}" 2>/dev/null) || key=""
    key="${key//[[:space:]]/}"
    if [[ ! "${key}" =~ ^[A-Za-z0-9._~-]+$ ]]; then
        note "The Fing API key file has an unexpected format - devices were not counted"
        return 0
    fi
    # The key travels on stdin: it is in no command line and no process list
    response=$(curl -s --connect-timeout 3 --max-time 10 -w '\n%{http_code}' --config - 2>/dev/null < <(printf 'url = "%s/1/devices?auth=%s"\n' "${FING_URL}" "${key}")) || response=""
    key=""
    code="${response##*$'\n'}"
    body="${response%$'\n'*}"

    case "${code}" in
        200)
            if have python3; then
                summary=$(python3 -c "${FING_DEVICES_PY}" <<<"${body}" 2>/dev/null) || summary=""
                if [[ -n "${summary}" ]]; then
                    read -r devices online <<<"${summary}"
                    if [[ "${devices}" == "0" ]]; then
                        warn "The Fing local API answers but reports no devices"
                    else
                        pass "The Fing local API answers: ${devices} devices, ${online} online"
                    fi
                else
                    warn "The Fing local API answered in an unexpected format"
                fi
            else
                pass "The Fing local API answers (device count needs python3)"
            fi
            ;;
        401 | 403)
            warn "The Fing local API rejected the API key (HTTP ${code})"
            fix "The key in ${FING_KEY_FILE} must match the one in the Fing app (Agent settings, Local API)"
            ;;
        *)
            warn "The Fing local API answered with HTTP ${code}"
            ;;
    esac
}

# Plain HTTP as a speaker on the LAN meets it: the UI blocked with 403, the Cast announcement
# reachable. The requests go to the Pi's own LAN address, so the Bridge sees that address, not
# localhost. They arrive over the loopback interface, which a firewall does not block, so this
# does not test the UFW rule for the port.
check_bridge_lan_http() {
    local lan_addr="$1" base code
    base="http://${lan_addr}:${BRIDGE_HTTP_PORT}"

    code=$(http_code "${base}/")
    if [[ "${code}" == "403" ]]; then
        pass "The Bridge's plain HTTP port ${BRIDGE_HTTP_PORT} blocks the UI from the LAN (HTTP 403 for / on ${lan_addr})"
    else
        fail "The Bridge's plain HTTP port ${BRIDGE_HTTP_PORT} does not return 403 for the UI on the LAN (HTTP ${code} for / on ${lan_addr})"
        fix "curl -s -D - -o /dev/null ${base}/ (must say 403: the UI is HTTPS only, on port ${BRIDGE_HTTPS_PORT})"
    fi

    # 404 only means that no announcement is staged: the route itself is reachable
    code=$(http_code "${base}${BRIDGE_ANNOUNCE_PATH}")
    case "${code}" in
        200) pass "The Bridge serves the Cast announcement to the LAN (HTTP 200 for ${BRIDGE_ANNOUNCE_PATH} on ${lan_addr})" ;;
        404) pass "The Bridge's Cast announcement route is reachable from the LAN (HTTP 404 for ${BRIDGE_ANNOUNCE_PATH} on ${lan_addr}: none is staged)" ;;
        *)
            fail "The Bridge does not serve ${BRIDGE_ANNOUNCE_PATH} to the LAN (HTTP ${code} on ${lan_addr}, expected 200 or 404) - speaker announcements would not play"
            fix "curl -s -D - -o /dev/null ${base}${BRIDGE_ANNOUNCE_PATH} (must say 200, or 404 when no announcement is staged)"
            ;;
    esac
}

# The passkey login as a client on the tailnet (or the LAN) meets it: unauthenticated, and from an
# address that is not localhost, which is exempt. Only / and /auth/status are requested; the Bridge's
# backdoor token and its credential and session files are never read, and no body is printed. The
# redirect's Location may be relative (as the Bridge sends it) or an absolute https URL, with or
# without a query: only its path is compared with /login, and the Location is never printed.
check_bridge_login() {
    local addr="$1" base result code location redirect_path got body enrolled can_enroll
    local location_re='^(https://[^/?#]*)?(/[^?#]*)'
    local enrolled_re='"enrolled"[[:space:]]*:[[:space:]]*(true|false)'
    local can_enroll_re='"can_enroll"[[:space:]]*:[[:space:]]*(true|false)'
    # The Bridge says enrolled and closed when it cannot read its passkey store, too
    local store_bad_re='"credential_store_ok"[[:space:]]*:[[:space:]]*false'
    local -a probe=(-k -H "Host: ${BRIDGE_HOST}")
    base="https://${addr}:${BRIDGE_HTTPS_PORT}"

    result=$(http_redirect "${base}/" "${probe[@]}")
    code="${result%% *}"
    location="${result#* }"
    redirect_path=""
    if [[ "${location}" =~ ${location_re} ]]; then
        redirect_path="${BASH_REMATCH[2]}"
    fi
    if [[ "${code}" == "302" && "${redirect_path%/}" == "/login" ]]; then
        pass "The Bridge redirects unauthenticated HTTPS to its passkey login (HTTP 302 to /login for / via ${addr})"
    else
        got="HTTP ${code}"
        if [[ "${code}" == "302" ]]; then
            got="HTTP 302 to somewhere other than /login"
        fi
        fail "The Bridge does not redirect unauthenticated HTTPS to its passkey login (${got} for / via ${addr}, expected 302 to /login)"
        fix "curl -sk -D - -o /dev/null -H 'Host: ${BRIDGE_HOST}' ${base}/ (must say 302 with a Location of /login)"
    fi

    body=$(http_body "${base}${BRIDGE_AUTH_STATUS_PATH}" "${probe[@]}")
    enrolled="" can_enroll=""
    if [[ "${body}" =~ ${enrolled_re} ]]; then
        enrolled="${BASH_REMATCH[1]}"
    fi
    if [[ "${body}" =~ ${can_enroll_re} ]]; then
        can_enroll="${BASH_REMATCH[1]}"
    fi
    if [[ "${body}" =~ ${store_bad_re} ]]; then
        fail "The Bridge cannot read its passkey store, so nobody can sign in or enroll (enrollment stays closed)"
        fix "On the Pi, restore ${BRIDGE_DIR}/auth_credentials.json from your backup (the Bridge never overwrites a store it cannot read)"
    elif [[ "${enrolled}" == "true" && "${can_enroll}" == "false" ]]; then
        pass "The Bridge has a passkey enrolled and enrollment is closed (${BRIDGE_AUTH_STATUS_PATH} via ${addr})"
    elif [[ -z "${enrolled}" || -z "${can_enroll}" ]]; then
        warn "Could not read the Bridge's login state from ${BRIDGE_AUTH_STATUS_PATH} via ${addr} - a closed enrollment was not confirmed"
        fix "curl -sk -H 'Host: ${BRIDGE_HOST}' ${base}${BRIDGE_AUTH_STATUS_PATH} (expect enrolled true, can_enroll false)"
    else
        warn "The Bridge's login is not in its expected state (${BRIDGE_AUTH_STATUS_PATH} via ${addr}: enrolled ${enrolled}, can_enroll ${can_enroll}, expected true and false)"
        fix "curl -sk -H 'Host: ${BRIDGE_HOST}' ${base}${BRIDGE_AUTH_STATUS_PATH} (enrollment should be closed once a passkey is enrolled)"
    fi
}

#===============================================================================
# Gatekeeper tab
#===============================================================================
# The tab shows a second Pi (the unlock appliance, gatekeeper/ in the repository) through that Pi's
# token API (status and allowlisted maintenance actions). Only the tab and its module are checked, on
# disk: no /api/gatekeeper route is requested, so no action is ever sent, and local_config.json (which
# holds the API token) is never read
check_bridge_gatekeeper() {
    check_bridge_tab "Gatekeeper" gatekeeper gatekeeper_tab.py
    if [[ -f "${BRIDGE_DIR}/gatekeeper_tab.py" ]]; then
        note "The gatekeeper appliance is a separate machine: this audit does not check it"
    fi
}

#===============================================================================
# Command tab
#===============================================================================
# Read from disk only, like the other tabs: /api/command is never requested, since building it
# polls the gatekeeper and refreshes the image-version cache
check_bridge_command() {
    check_bridge_tab "Command" command command_tab.py
    if [[ -f "${BRIDGE_DIR}/command_tab.py" ]] && ! grep -q '"/api/command"' "${BRIDGE_DIR}/app.py" 2>/dev/null; then
        warn "command_tab.py is present, but app.py does not serve /api/command: the Command tab stays empty"
        fix "Restore app.py, index.html and command_tab.py together from the repository's bridge/ folder or your backup"
    fi
}

#===============================================================================
# Orphan busy-loop watchdog
#===============================================================================
# Prints "<age in seconds> <candidates>"; nothing when the state cannot be trusted
WATCHDOG_STATE_PY='
import json, math, sys, time
data = json.load(open(sys.argv[1]))
last = float(data["last_run"])
now = time.time()
if not math.isfinite(last) or last > now + 300:
    sys.exit(1)
print(max(0, int(now - last)), len(data["candidates"]))
'

# The watchdog's program, its crontab line and how fresh its state is. A missing or stale state is
# never an all-clear. Only the candidate count is read out, never a command line
check_orphan_watchdog() {
    local state="${BRIDGE_DIR}/orphan_watchdog_state.json" summary="" age="" count="" ran=""
    if [[ ! -f "${BRIDGE_DIR}/orphan_watchdog.py" ]]; then
        if [[ -f "${BRIDGE_DIR}/command_tab.py" ]]; then
            warn "The Bridge has the Command tab, but orphan_watchdog.py is missing: its Power card cannot report busy loops"
            fix "Copy orphan_watchdog.py from the repository's bridge/ folder and add its crontab line (bridge/README.md)"
        else
            absent "The orphan busy-loop watchdog"
        fi
        return 0
    fi
    load_crontab
    if [[ "${CRONTAB_READ}" != "true" ]]; then
        note "Could not read the crontab, so the orphan watchdog's cron job was not checked"
    elif grep -q 'orphan_watchdog\.py' <<<"${CRONTAB_TEXT}"; then
        pass "The orphan watchdog cron job is present (orphan_watchdog.py)"
    else
        warn "No orphan watchdog cron job (orphan_watchdog.py) in this user's crontab: runaway processes go unnoticed"
        fix "Add it with crontab -e: */5 * * * * /usr/bin/python3 ${BRIDGE_DIR}/orphan_watchdog.py >>${BRIDGE_DIR}/orphan-watchdog.log 2>&1"
    fi
    if have python3; then
        summary=$(python3 -c "${WATCHDOG_STATE_PY}" "${state}" 2>/dev/null) || summary=""
    fi
    read -r age count <<<"${summary}" || true
    if [[ ! "${age}" =~ ^[0-9]+$ || ! "${count}" =~ ^[0-9]+$ ]]; then
        warn "The orphan watchdog's state is unknown: ${state} is missing or unreadable, so it is not proven to run"
        fix "python3 ${BRIDGE_DIR}/orphan_watchdog.py --no-cleanup writes it; then check the crontab line"
        return 0
    fi
    ran=$(duration_text "${age}")
    if ((age > WATCHDOG_MAX_AGE_SECONDS)); then
        warn "The orphan watchdog last ran ${ran} ago: it is not proven to run now"
        fix "Check the crontab line and ${BRIDGE_DIR}/orphan-watchdog.log"
    elif ((count > 0)); then
        warn "The orphan watchdog tracks ${count} busy-loop candidate(s)"
        fix "Open the Command tab's Power card, and look in ${BRIDGE_DIR}/orphan-captures before rebooting"
    else
        pass "The orphan watchdog ran ${ran} ago and tracks no busy loops"
    fi
}

#===============================================================================
# Unlock allowlist (on the gatekeeper appliance only)
#===============================================================================
# Prints "ok <rows> <enabled>", "version", "schema" or "unreadable"; never an address or a label
ENROLLED_DB_PY='
import sqlite3, sys, urllib.request
columns = ["id", "ip", "label", "enabled", "source", "created_at", "updated_at"]
try:
    db = sqlite3.connect("file:" + urllib.request.pathname2url(sys.argv[1]) + "?mode=ro", uri=True, timeout=5)
    if db.execute("PRAGMA user_version").fetchone()[0] != 1:
        print("version")
    elif [row[1] for row in db.execute("PRAGMA table_info(enrolled_devices)")] != columns:
        print("schema")
    else:
        rows = db.execute("SELECT COUNT(*), COALESCE(SUM(enabled = 1), 0) FROM enrolled_devices").fetchone()
        print("ok", rows[0], rows[1])
except Exception:
    print("unreadable")
'

# The enrolled-devices database sits beside unlock_server.py, so it is checked only when this
# audit runs on the appliance. The unlock page refuses every device when it cannot use it
check_unlock_allowlist() {
    local db="${UNLOCK_DIR}/enrolled.db" result="unreadable" rows="" enabled="" mode
    if [[ ! -f "${UNLOCK_DIR}/unlock_server.py" && ! -e "${db}" ]]; then
        return 0
    fi
    section "Unlock allowlist (gatekeeper appliance)"
    if [[ ! -e "${db}" ]]; then
        warn "No enrolled-devices database at ${db}: the unlock page refuses every device"
        fix "Create and seed it as in docs/pi/README.md (Gatekeeper), then: python3 ${UNLOCK_DIR}/enroll.py list"
        return 0
    fi
    mode=$(stat -c '%a' "${db}" 2>/dev/null) || mode=""
    if [[ "${mode}" != "600" ]]; then
        warn "The enrolled-devices database has mode ${mode:-unknown} - it should be 600"
        fix "chmod 600 ${db}"
    fi
    if have python3; then
        result=$(python3 -c "${ENROLLED_DB_PY}" "${db}" 2>/dev/null) || result="unreadable"
    fi
    case "${result}" in
        "ok "*)
            read -r _ rows enabled <<<"${result}"
            if ((enabled > 0)); then
                pass "The enrolled-devices table is readable: ${rows} device(s), ${enabled} enabled"
            else
                warn "The enrolled-devices table has no enabled device (${rows} device(s)): only localhost reaches the unlock page"
            fi
            ;;
        version | schema)
            warn "The enrolled-devices database has the wrong ${result}: the unlock page refuses every device"
            fix "Restore an enrolled.db.bak-* copy beside it, or recreate it as in docs/pi/README.md (Gatekeeper)"
            ;;
        *)
            warn "The enrolled-devices database could not be read, so its state is unknown"
            fix "Run this audit as the user that owns ${db}, and check: python3 ${UNLOCK_DIR}/enroll.py list"
            ;;
    esac
}

#===============================================================================
# Cleanup (the Overview tab)
#===============================================================================
# Read from disk only. /api/cleanup is never requested: localhost is trusted by the Bridge,
# and this audit changes nothing.
check_bridge_cleanup() {
    local module=false route=false card=false
    [[ -f "${BRIDGE_DIR}/cleanup.py" ]] && module=true
    grep -q '"/api/cleanup"' "${BRIDGE_DIR}/app.py" 2>/dev/null && route=true
    grep -q 'id="cleanup"' "${BRIDGE_DIR}/index.html" 2>/dev/null && card=true
    case "${module} ${route} ${card}" in
        "true true true") pass "The Bridge has Cleanup (cleanup.py, /api/cleanup and its card)" ;;
        "false false false")
            absent "The Bridge's Cleanup"
            return 0
            ;;
        *)
            warn "The Bridge's Cleanup is incomplete (cleanup.py: ${module}, /api/cleanup in app.py: ${route}, card in index.html: ${card})"
            fix "Restore app.py, index.html and cleanup.py together from the repository's bridge/ folder or your backup"
            ;;
    esac
}

check_bridge() {
    local code http_status cert_pem enddate end_epoch end_date now days mode ufw_out bridge_rules pid_list lan_addr login_addr
    local -a all_pids=()
    section "Death Star Bridge"
    if [[ ! -f "${BRIDGE_DIR}/app.py" ]]; then
        note "No Bridge found at ${BRIDGE_DIR} - skipped"
        return 0
    fi

    code=$(http_code "https://127.0.0.1:${BRIDGE_HTTPS_PORT}/" -k)
    if [[ "${code}" == "000" ]]; then
        fail "The Bridge does not answer on HTTPS port ${BRIDGE_HTTPS_PORT}"
        fix "The crontab starts it at boot and every 5 minutes - check: crontab -l, and ${BRIDGE_DIR}/restart.sh"
    else
        pass "The Bridge answers on HTTPS port ${BRIDGE_HTTPS_PORT} (HTTP ${code})"
    fi

    # Exactly one copy, started by its full path. The crontab watchdog looks for ${BRIDGE_DIR}/app.py in
    # the process list and starts a new copy when it finds none, and a second copy cannot bind the port
    if find_bridge_pids; then
        all_pids=("${BRIDGE_PIDS[@]}" "${BRIDGE_RELATIVE_PIDS[@]}")
        if ((${#BRIDGE_RELATIVE_PIDS[@]} > 0)); then
            warn "The Bridge (PID ${BRIDGE_RELATIVE_PIDS[*]}) was started by a relative path (app.py), not ${BRIDGE_DIR}/app.py: the crontab watchdog cannot see it and starts another copy"
            fix "Stop it and start it again by its full path (the crontab line, or ${BRIDGE_DIR}/restart.sh); check: ps -fp ${BRIDGE_RELATIVE_PIDS[*]}"
        fi
        case "${#all_pids[@]}" in
            0)
                if [[ "${code}" == "000" ]]; then
                    note "No Bridge process is running (looked for python on ${BRIDGE_DIR}/app.py)"
                else
                    warn "The Bridge answers, but no Python process running ${BRIDGE_DIR}/app.py was found - it may be started another way"
                fi
                ;;
            1)
                if ((${#BRIDGE_PIDS[@]} == 1)); then
                    pass "Exactly one Bridge process is running, started by its full path (PID ${BRIDGE_PIDS[0]})"
                fi
                ;;
            *)
                pid_list=$(
                    IFS=,
                    printf '%s' "${all_pids[*]}"
                )
                warn "${#all_pids[@]} copies of the Bridge are running (PIDs ${all_pids[*]}) - there must be exactly 1"
                fix "ps -fp ${pid_list} and stop the extra copies (the crontab watchdog starts one if none is left)"
                ;;
        esac
    fi

    if have openssl && [[ "${code}" != "000" ]]; then
        cert_pem=$(timeout 10 openssl s_client -connect "127.0.0.1:${BRIDGE_HTTPS_PORT}" -servername localhost </dev/null 2>/dev/null) || cert_pem=""
        enddate=$(openssl x509 -noout -enddate 2>/dev/null <<<"${cert_pem}") || enddate=""
        enddate="${enddate#notAfter=}"
        if [[ -n "${enddate}" ]] && end_epoch=$(date -d "${enddate}" +%s 2>/dev/null); then
            now=$(date +%s)
            end_date=$(date -d "@${end_epoch}" +%F)
            days=$(((end_epoch - now) / 86400))
            if ((end_epoch <= now)); then
                fail "The Bridge certificate expired on ${end_date}"
                fix "Issue a new server certificate from the Bridge's CA (on the Pi; the CA key never leaves it)"
            elif ((days <= CERT_WARN_DAYS)); then
                warn "The Bridge certificate expires in ${days} days (${end_date})"
                fix "Issue a new server certificate from the Bridge's CA (on the Pi; the CA key never leaves it)"
            else
                pass "The Bridge certificate is valid until ${end_date} (${days} days)"
            fi
        else
            note "Could not read the Bridge certificate's expiry date"
        fi
    fi

    # The UI is HTTPS only, behind a passkey login that exempts localhost (the Pi's own scripts and the
    # speaker routines use the Bridge there). Plain HTTP is open to the LAN but serves it only the Cast
    # announcement MP3 the speakers fetch, and returns 403 for the UI and the APIs. It answers locally
    # first; then it is tried from the Pi's own LAN address, which the Bridge sees as a LAN client. A
    # LAN-scoped UFW allow for the plain HTTP port is intended: it is not flagged.
    http_status=$(http_code "http://127.0.0.1:${BRIDGE_HTTP_PORT}/")
    if [[ "${http_status}" == "000" ]]; then
        fail "The Bridge does not answer on local HTTP port ${BRIDGE_HTTP_PORT} - the speaker routines use it"
        fix "The crontab restarts the Bridge within 5 minutes - check: crontab -l, and ${BRIDGE_DIR}/restart.sh"
    else
        pass "The Bridge answers on local HTTP port ${BRIDGE_HTTP_PORT} (HTTP ${http_status})"
    fi

    lan_addr=$(lan_address)
    if [[ -n "${lan_addr}" ]]; then
        check_bridge_lan_http "${lan_addr}"
    else
        note "Could not find the Pi's LAN address (ip is missing or there is no default route) - plain HTTP port ${BRIDGE_HTTP_PORT} was not tried from the LAN"
    fi
    login_addr=$(tailnet_address)
    if [[ -z "${login_addr}" ]]; then
        login_addr="${lan_addr}"
    fi
    if [[ -n "${login_addr}" ]]; then
        check_bridge_login "${login_addr}"
    else
        note "Could not find the Pi's tailnet or LAN address - the Bridge's passkey login was not checked"
    fi

    if [[ -e "${BRIDGE_DIR}/ca/ca.key" ]]; then
        mode=$(stat -c '%a' "${BRIDGE_DIR}/ca/ca.key" 2>/dev/null) || mode=""
        if [[ "${mode}" == "600" || "${mode}" == "400" ]]; then
            pass "The Bridge CA key is private (mode ${mode})"
        else
            warn "The Bridge CA key has mode ${mode:-unknown} - it should be 600"
            fix "chmod 600 ${BRIDGE_DIR}/ca/ca.key"
        fi
    fi

    check_bridge_cleanup

    check_bridge_gatekeeper
    check_bridge_command
    check_orphan_watchdog
    if have ufw && have sudo; then
        ufw_out=$(sudo -n ufw status 2>/dev/null) || ufw_out=""
        if [[ "${ufw_out}" == *"Status: active"* ]]; then
            # Alone, in a list (8443,8080/tcp) or in a range (8000:9000/tcp)
            bridge_rules=$(awk -v port="${BRIDGE_HTTPS_PORT}" -v proto=tcp "${UFW_PORT_AWK}" <<<"${ufw_out}")
            bridge_rules+=$(awk -v port="${BRIDGE_HTTPS_PORT}" -v proto=tcp -v kind=range "${UFW_PORT_AWK}" <<<"${ufw_out}")
            if [[ -n "${bridge_rules}" ]]; then
                pass "UFW allows the Bridge port ${BRIDGE_HTTPS_PORT}"
            else
                warn "UFW is active but has no allow rule for the Bridge port ${BRIDGE_HTTPS_PORT}"
                fix "Re-add the rule you use, for example: sudo ufw allow from <your LAN> to any port ${BRIDGE_HTTPS_PORT} proto tcp"
            fi
        fi
    fi
}

#===============================================================================
# Local AI, Tor and the network scan
#===============================================================================
# None of these is installed by this repository. What is not there was left out by choice and is
# only noted; what is there is checked read-only.

absent() {
    note "$1 not found - optional, so its absence is not a problem"
}

# The user's crontab without comment lines; CRONTAB_READ is false when it cannot be read
CRONTAB_TEXT=""
CRONTAB_READ=false
load_crontab() {
    local out rc=0
    CRONTAB_TEXT="" CRONTAB_READ=false
    have crontab || return 0
    out=$(crontab -l 2>&1) || rc=$?
    if ((rc != 0)); then
        # Only "no crontab for <user>" means an empty one
        if [[ "${out,,}" == *"no crontab for"* ]]; then
            CRONTAB_READ=true
        fi
        return 0
    fi
    CRONTAB_READ=true
    CRONTAB_TEXT=$(grep -vE '^[[:space:]]*#' <<<"${out}" || true)
}

# A unit's enablement as systemctl says it, empty when there is no such unit
unit_enablement() {
    local state
    have systemctl || return 0
    state=$(systemctl is-enabled "$1" 2>/dev/null) || true
    if [[ "${state}" != "not-found" ]]; then
        printf '%s' "${state}"
    fi
}

check_ollama() {
    local enabled active addrs body
    enabled=$(unit_enablement ollama.service)
    addrs=$(listen_addrs "${OLLAMA_PORT}")
    if [[ -z "${enabled}" && -z "${addrs}" ]]; then
        if [[ -f "${BRIDGE_DIR}/reactor.py" ]]; then
            warn "The Bridge has Reactor Core, but Ollama is not installed: its chat and the release-notes classifier cannot run"
            fix "Rebuild Ollama as the repository's docs/pi/README.md describes (Local AI)"
        else
            absent "Ollama"
        fi
        return 0
    fi
    if [[ -n "${enabled}" ]]; then
        active=$(systemctl is-active ollama.service 2>/dev/null) || true
        if [[ "${active}" == "active" && "${enabled}" == "enabled" ]]; then
            pass "ollama.service is active and enabled at boot"
        else
            warn "ollama.service is ${active:-unknown} and ${enabled}: expected active and enabled"
            fix "sudo systemctl enable --now ollama.service"
        fi
    fi
    if [[ -z "${addrs}" ]]; then
        warn "Nothing listens on port ${OLLAMA_PORT} (or ss is missing), so Ollama's bind address was not confirmed"
        fix "sudo systemctl status ollama; ss -ltn 'sport = :${OLLAMA_PORT}'"
        return 0
    fi
    if loopback_only "${OLLAMA_PORT}"; then
        pass "Ollama listens on localhost only (port ${OLLAMA_PORT})"
    else
        fail "Ollama is reachable beyond localhost (${addrs//$'\n'/ }): it has no login"
        fix "Set OLLAMA_HOST=127.0.0.1:${OLLAMA_PORT} in the unit, then: sudo systemctl daemon-reload && sudo systemctl restart ollama"
    fi
    body=$(http_body "http://127.0.0.1:${OLLAMA_PORT}/api/tags")
    if [[ "${body}" == *"\"${OLLAMA_MODEL}\""* ]]; then
        pass "Ollama has the model ${OLLAMA_MODEL}"
    elif [[ "${body}" == *'"models"'* ]]; then
        warn "Ollama does not have the model ${OLLAMA_MODEL} that Reactor Core and the classifier use"
        fix "ollama pull ${OLLAMA_MODEL}"
    else
        warn "Could not list Ollama's models (http://127.0.0.1:${OLLAMA_PORT}/api/tags)"
        fix "curl -s http://127.0.0.1:${OLLAMA_PORT}/api/tags"
    fi
}

# A Bridge tab and its module: the page is read from disk, nothing is requested
check_bridge_tab() {
    local title="$1" tab="$2" module="$3" page=false code=false
    if grep -q "data-tab=\"${tab}\"" "${BRIDGE_DIR}/index.html" 2>/dev/null; then
        page=true
    fi
    if [[ -f "${BRIDGE_DIR}/${module}" ]]; then
        code=true
    fi
    case "${page} ${code}" in
        "true true") pass "The Bridge has the ${title} tab (${module})" ;;
        "false false") absent "The Bridge's ${title} tab" ;;
        *)
            if [[ "${page}" == "true" ]]; then
                warn "The Bridge's page has the ${title} tab, but ${module} is missing"
            else
                warn "The Bridge has ${module}, but its page has no ${title} tab"
            fi
            fix "Restore ${BRIDGE_DIR}/index.html and ${module} from the repository's bridge/ folder or your backup"
            ;;
    esac
}

check_eye_assets() {
    local file missing=""
    if [[ ! -f "${BRIDGE_DIR}/eye.py" && ! -d "${BRIDGE_DIR}/eye-assets" ]]; then
        absent "The Eye's model files"
        return 0
    fi
    while IFS= read -r file; do
        if [[ ! -s "${BRIDGE_DIR}/${file}" ]]; then
            missing+=" ${file}"
        fi
    done <<<"${EYE_ASSETS}"
    if [[ -z "${missing}" ]]; then
        pass "The Eye's model files are present (YOLO11n and Florence-2)"
    else
        warn "The Eye's model files are incomplete, missing:${missing}"
        fix "Fetch them again into ${BRIDGE_DIR}/eye-assets (docs/pi/README.md, Local AI)"
    fi
}

check_idle_watchdog() {
    if [[ ! -f "${BRIDGE_DIR}/reactor.py" && ! -f "${BRIDGE_DIR}/eye.py" ]]; then
        absent "A local-AI Bridge tab to watch, or its idle watchdog,"
        return 0
    fi
    load_crontab
    if [[ "${CRONTAB_READ}" != "true" ]]; then
        note "Could not read the crontab, so the idle watchdog was not checked"
    elif grep -q 'eye_cleanup\.py' <<<"${CRONTAB_TEXT}"; then
        pass "The idle watchdog cron job is present (eye_cleanup.py)"
    else
        warn "No idle watchdog cron job (eye_cleanup.py) in this user's crontab: idle models stay loaded"
        fix "Add it back with crontab -e: * * * * * /usr/bin/python3 ${BRIDGE_DIR}/eye_cleanup.py >>${BRIDGE_DIR}/eye-cleanup.log 2>&1"
    fi
}

check_local_ai() {
    section "Local AI (optional)"
    check_ollama
    check_bridge_tab "Reactor Core" reactor reactor.py
    check_bridge_tab "Eye" eye eye.py
    check_eye_assets
    check_idle_watchdog
}

# A torrc line that makes Tor a relay ("ORPort 0" switches it off)
TOR_RELAY_RE='^[[:space:]]*\+?((ORPort|DirPort)[[:space:]]+([^0[:space:]#]|0[^[:space:]#])|ExitRelay[[:space:]]+1)'
# Tor's own limit on nested %include
TOR_INCLUDE_MAX_DEPTH=31
# Filled by tor_scan_file: the relay lines found, what could not be read, the files already read
TOR_RELAY=""
TOR_UNREAD=()
declare -gA TOR_SEEN=()

# Reads a torrc and everything it %includes: a file, the non-hidden files of a directory (not its
# subdirectories) or the matches of a * / ? pattern, as Tor does. $3 lists the files that led here
tor_scan_file() {
    local file="$1" depth="$2" chain="$3" shown="${1#"${AUDIT_ROOT}"}" target lines
    if [[ "${chain}" == *"|${file}|"* ]]; then
        TOR_UNREAD+=("${shown} includes itself")
        return 0
    fi
    [[ -z "${TOR_SEEN[${file}]:-}" ]] || return 0
    TOR_SEEN[${file}]=1
    if [[ ! -f "${file}" || ! -r "${file}" ]]; then
        TOR_UNREAD+=("${shown} cannot be read")
        return 0
    fi
    lines=$(grep -iE "${TOR_RELAY_RE}" "${file}") || true
    TOR_RELAY+="${lines}"
    while IFS= read -r target; do
        target="${target%$'\r'}"
        if [[ "${target}" == \"* ]]; then
            target="${target#\"}"
            target="${target%%\"*}"
        else
            target="${target%%#*}"
            target="${target%"${target##*[![:space:]]}"}"
        fi
        if [[ "${target}" != /* ]]; then
            TOR_UNREAD+=("${shown} has a relative %include (${target})")
        elif ((depth >= TOR_INCLUDE_MAX_DEPTH)); then
            TOR_UNREAD+=("${shown} has %include nested deeper than Tor allows")
        else
            tor_scan_include "${target}" "$((depth + 1))" "${chain}|${file}|"
        fi
    done < <(sed -nE 's/^[[:space:]]*%include[[:space:]]+//Ip' "${file}" || true)
}

# Whether each directory the pattern passes through can be searched, and listed where the
# next part holds a * or ? (an unreadable one would otherwise look like "no match")
tor_dirs_readable() {
    local parent="${1%/*}" name="${1##*/}" dir
    [[ -n "${parent}" && "${parent}" != "$1" ]] || return 0
    tor_dirs_readable "${parent}" || return 1
    while IFS= read -r dir; do
        [[ -d "${dir}" ]] || continue
        [[ -x "${dir}" ]] || return 1
        [[ "${name}" != *[*?]* || -r "${dir}" ]] || return 1
    done < <(compgen -G "${parent}" || true)
    return 0
}

tor_scan_include() {
    local target="$1" depth="$2" chain="$3" pattern="${AUDIT_ROOT}$1" match entry
    local -a matches=()
    if ! tor_dirs_readable "${pattern}"; then
        TOR_UNREAD+=("${target} is in a directory that cannot be read")
        return 0
    fi
    mapfile -t matches < <(compgen -G "${pattern}" | LC_ALL=C sort || true)
    if ((${#matches[@]} == 0)); then
        # A pattern may match nothing; a plain path that is missing stops Tor from starting
        [[ "${target}" == *[*?]* ]] || TOR_UNREAD+=("${target} is missing")
        return 0
    fi
    for match in "${matches[@]}"; do
        if [[ ! -d "${match}" ]]; then
            tor_scan_file "${match}" "${depth}" "${chain}"
        elif [[ ! -r "${match}" || ! -x "${match}" ]]; then
            TOR_UNREAD+=("${match#"${AUDIT_ROOT}"} cannot be read")
        else
            while IFS= read -r -d '' entry; do
                tor_scan_file "${entry}" "${depth}" "${chain}"
            done < <(find "${match%/}" -mindepth 1 -maxdepth 1 ! -name '.*' -xtype f -print0 | LC_ALL=C sort -z || true)
        fi
    done
}

check_tor() {
    local enabled addrs addr scope="" active unread
    section "Tor proxy (optional)"
    enabled=$(unit_enablement tor.service)
    addrs=$(listen_addrs "${TOR_SOCKS_PORT}")
    if [[ -z "${enabled}" && -z "${addrs}" ]]; then
        absent "Tor"
        return 0
    fi
    # On Debian tor.service is only a wrapper that stays active; the daemon is tor@default
    if systemctl cat tor@default.service >/dev/null 2>&1; then
        active=$(systemctl is-active tor@default.service 2>/dev/null) || true
    else
        active=$(systemctl is-active tor.service 2>/dev/null) || true
    fi
    if [[ "${active}" == "active" ]]; then
        pass "Tor is active"
    else
        warn "Tor is installed but not running (${active:-unknown})"
        fix "sudo systemctl restart tor; systemctl status tor@default"
    fi

    if [[ -z "${addrs}" ]]; then
        warn "Nothing listens on Tor's SOCKS port ${TOR_SOCKS_PORT} (or ss is missing)"
        fix "ss -ltn 'sport = :${TOR_SOCKS_PORT}'; grep -i socksport /etc/tor/torrc"
    else
        while IFS= read -r addr; do
            case "${addr}" in
                127.* | "[::1]:"*) ;;
                *)
                    if [[ ! "${addr}" =~ ${TAILNET_ADDR_RE} ]]; then
                        scope+=" ${addr}"
                    fi
                    ;;
            esac
        done <<<"${addrs}"
        if [[ -z "${scope}" ]]; then
            pass "Tor's SOCKS port ${TOR_SOCKS_PORT} listens on localhost and the tailnet only"
        else
            fail "Tor's SOCKS port ${TOR_SOCKS_PORT} is reachable beyond localhost and the tailnet:${scope}"
            fix "Bind SocksPort to 127.0.0.1 and the tailnet address only in /etc/tor/torrc, then: sudo systemctl restart tor"
        fi
    fi

    if [[ ! -r "${AUDIT_ROOT}/etc/tor/torrc" ]]; then
        note "Could not read /etc/tor/torrc, so the client-only setup was not checked"
        return 0
    fi
    TOR_RELAY="" TOR_UNREAD=() TOR_SEEN=()
    tor_scan_file "${AUDIT_ROOT}/etc/tor/torrc" 0 ""
    if [[ -n "${TOR_RELAY}" ]]; then
        fail "Tor is configured as a relay (ORPort, DirPort or ExitRelay in torrc or a file it includes); it should be client-only"
        fix "Remove those lines (sudo grep -rniE 'ORPort|DirPort|ExitRelay' /etc/tor), then: sudo systemctl restart tor"
    elif ((${#TOR_UNREAD[@]} > 0)); then
        unread=$(printf '%s; ' "${TOR_UNREAD[@]}")
        warn "Tor's client-only setup is not verified: ${unread%; }"
        fix "Look at what torrc includes: sudo grep -rniE '%include|ORPort|DirPort|ExitRelay' /etc/tor"
    else
        pass "Tor is client-only: torrc and what it includes configure no relay (no ORPort, DirPort or ExitRelay)"
    fi
}

check_netscan() {
    local scan newest=0 mtime
    section "Network scan (optional)"
    load_crontab
    if [[ ! -d "${NETSCAN_DIR}" ]] && ! grep -q 'netscan/' <<<"${CRONTAB_TEXT}"; then
        absent "The nightly network scan"
        return 0
    fi
    if [[ "${CRONTAB_READ}" != "true" ]]; then
        note "Could not read the crontab, so the scan's schedule was not checked"
    elif grep -q 'netscan/nightly-scan\.sh' <<<"${CRONTAB_TEXT}"; then
        pass "The nightly network scan is scheduled (netscan/nightly-scan.sh)"
    else
        warn "No cron job runs netscan/nightly-scan.sh in this user's crontab"
        fix "Add it back with crontab -e, for example: 0 3 * * * ${NETSCAN_DIR}/nightly-scan.sh"
    fi
    for scan in "${NETSCAN_DIR}"/scans/scan-*.xml; do
        if [[ -f "${scan}" ]] && mtime=$(stat -c %Y "${scan}" 2>/dev/null) && ((mtime > newest)); then
            newest=${mtime}
        fi
    done
    if ((newest == 0)); then
        warn "No scan results in ${NETSCAN_DIR}/scans"
        fix "Run it by hand to see why: ${NETSCAN_DIR}/nightly-scan.sh"
    else
        local age
        age=$(($(date +%s || true) - newest))
        # Compared in seconds, so 2 days 23 hours is over a 2-day limit; exactly the limit passes
        if ((age <= NETSCAN_MAX_AGE_DAYS * 86400)); then
            pass "The last network scan is recent ($(duration_text "${age}" || true) old)"
        else
            warn "The last network scan is over the ${NETSCAN_MAX_AGE_DAYS}-day limit: $((age / 86400)) days and $((age % 86400 / 3600)) hours old"
            fix "Run it by hand to see why: ${NETSCAN_DIR}/nightly-scan.sh"
        fi
    fi
}

#===============================================================================
# Image CVE scan
#===============================================================================
# Reads the summary ($1) and the manifest ($2) the image monitor writes, judged at time $3 with a
# manifest age limit of $4 seconds, and prints one record per line, fields separated by the unit
# separator. Read-only: nothing is run.
image_scan_facts() {
    python3 - "$1" "$2" "$3" "$4" <<'PY'
import json
import sys

SEP = "\x1f"


def clean(value):
    return " ".join(str(value).replace(SEP, " ").split())[:200]


def out(*fields):
    print(SEP.join(clean(f) for f in fields))


def load(path):
    try:
        with open(path) as fh:
            data = json.load(fh)
    except FileNotFoundError:
        return "missing", None
    except Exception:
        return "unreadable", None
    return ("ok", data) if isinstance(data, dict) else ("unreadable", None)


def age_of(data):
    generated = data.get("generated_at")
    return int(now - generated) if isinstance(generated, (int, float)) else ""


def live(items):
    return [i for i in items or [] if isinstance(i, dict) and i.get("role") in ("running", "cron")]


# A run that failed keeps the previous report (or writes an empty one) and marks it
def failed_run(report, data):
    mark = data.get("inventory_error")
    if mark is None:
        return []
    detail = mark.get("detail") if isinstance(mark, dict) else mark
    return [("inventory_error", report, detail or "no detail")]


now = float(sys.argv[3])

state, scan = load(sys.argv[1])
manifest_state, manifest = load(sys.argv[2])


# A scan is only about the exact image it scanned: once the manifest names another image for the same
# key (rebuilt or recreated, or an image_id is missing), its counts and its clean result say nothing
def scan_is_current(image):
    entry = next((e for e in live((manifest or {}).get("entries"))
                  if image.get("key") and e.get("key") == image["key"]), None)
    return entry is None or bool(image.get("image_id")) and entry.get("image_id") == image["image_id"]


try:
    records = []
    if scan is not None:
        records.append(("scan_age", age_of(scan)))
        records += failed_run("summary", scan)
        # the empty report of a failed first run never got as far as the database
        never_ran = "inventory_error" in scan and "grype_db_updated" not in scan
        if scan.get("grype_db_updated") is not True and not never_ran:
            records.append(("db_failed",))
        images = live(scan.get("images"))
        records.append(("scanned", len(images)))
        entries = (manifest or {}).get("entries") or []
        listed = {e.get("key") for e in entries if isinstance(e, dict)}
        man_at, scan_at = (manifest or {}).get("generated_at"), scan.get("generated_at")
        timed = isinstance(man_at, (int, float)) and isinstance(scan_at, (int, float))
        # Only a fresh, unmarked manifest at least as new as the scan proves an image is gone
        gone_proven = (timed and man_at >= scan_at and -300 <= now - man_at <= float(sys.argv[4])
                       and not manifest.get("inventory_error"))
        for im in images:
            name = im.get("name") or im.get("ref") or "?"
            if gone_proven and im.get("key") and im["key"] not in listed:
                records.append(("scan_orphan", name))
                continue
            if not scan_is_current(im):
                records.append(("scan_mismatch", name))
                continue
            if im.get("error"):
                records.append(("scan_error", name, im["error"]))
            crit, high, kev = (int(im.get(k) or 0) for k in ("fixable_critical", "fixable_high", "kev"))
            if crit or high or kev:
                records.append(("cve", name, crit, high, kev))
        # A running or cron image with no scan row was added since the last scan (a renamed container of
        # the identical image stays covered). A manifest older than the scan may still list removed ones
        if images and not (timed and man_at < scan_at):
            keys = {im.get("key") for im in images}
            names = {e.get("name") for e in live(entries)}
            for entry in live(entries):
                if not entry.get("key") or entry["key"] in keys:
                    continue
                if not any(im.get("ref") == entry.get("ref") and im.get("name") not in names
                           and entry.get("image_id") and im.get("image_id") == entry["image_id"]
                           for im in images):
                    records.append(("scan_unscanned", entry.get("name") or entry.get("ref") or "?"))
except Exception:
    state, records = "unreadable", []
out("summary", state)
for record in records:
    out(*record)

state = manifest_state
try:
    records = []
    if manifest is not None:
        records.append(("manifest_age", age_of(manifest)))
        records += failed_run("manifest", manifest)
        records.append(("listed", len(live(manifest.get("entries")))))
        for entry in live(manifest.get("entries")):
            name = entry.get("name") or entry.get("ref") or "?"
            upstream = entry.get("upstream") or {}
            # "local" or "local-rollback" on a running or cron image: it was never compared with
            # upstream, so it is unknown, as the Bridge's Security tab says of both
            if upstream.get("state") in ("drift", "repushed-unknown", "unknown", "local", "local-rollback"):
                records.append(("upstream", name, upstream["state"], upstream.get("detail") or ""))
            for warning in entry.get("warnings") or []:
                if "days old" in str(warning):
                    records.append(("old_image", name, warning))
        for browser in manifest.get("host_browsers") or []:
            if browser.get("state") != "current":
                records.append(("browser", browser.get("package"), browser.get("state"),
                                browser.get("installed"), browser.get("upstream_latest") or "unknown"))
except Exception:
    state, records = "unreadable", []
out("manifest", state)
for record in records:
    out(*record)
PY
}

# The daily and weekly scans are the two cron jobs of the image monitor
check_image_scan_schedule() {
    local jobs daily weekly
    load_crontab
    if [[ "${CRONTAB_READ}" != "true" ]]; then
        note "Could not read the crontab, so the image scan's schedule was not checked"
        return 0
    fi
    jobs=$(grep 'image_monitor\.py' <<<"${CRONTAB_TEXT}" || true)
    daily=$(grep -vE "image_monitor\.py['\"]?[[:space:]]+(weekly|manifest)" <<<"${jobs}" || true)
    weekly=$(grep -E "image_monitor\.py['\"]?[[:space:]]+weekly" <<<"${jobs}" || true)
    if [[ -n "${daily}" && -n "${weekly}" ]]; then
        pass "The image scan runs daily and weekly from cron"
        return 0
    fi
    if [[ -z "${daily}" ]]; then
        warn "No daily image scan cron job (image_monitor.py daily)"
        fix "Add it with crontab -e: 23 5 * * 1-6 /usr/bin/python3 ${IMAGE_SCAN_DIR}/image_monitor.py daily (or run ./update.sh)"
    fi
    if [[ -z "${weekly}" ]]; then
        warn "No weekly image scan cron job (image_monitor.py weekly, fresh SBOMs)"
        fix "Add it with crontab -e: 43 5 * * 0 /usr/bin/python3 ${IMAGE_SCAN_DIR}/image_monitor.py weekly (or run ./update.sh)"
    fi
}

# The Bridge's image scan and local-images manifest, as its Security tab reads them: fixable
# critical and high CVEs and known-exploited ones warn, and whatever could not be proven either way
# (no scan, an old one, a failed one or a failed run, upstream drift) warns as unknown, never as an
# all-clear
check_image_scan() {
    local summary="${BRIDGE_DIR}/image_scan_summary.json" manifest="${BRIDGE_DIR}/local_images_manifest.json"
    local facts kind a b c d now limit age=""
    local summary_state="" manifest_state="" scanned=0 findings=0 problems=0 drift=0 unproven=""
    section "Image CVE scan (optional)"
    load_crontab
    if [[ ! -f "${IMAGE_SCAN_DIR}/image_monitor.py" && ! -e "${summary}" && ! -e "${manifest}" ]] &&
        ! grep -q 'image_monitor\.py' <<<"${CRONTAB_TEXT}"; then
        absent "Image CVE monitoring"
        return 0
    fi
    check_image_scan_schedule
    now=$(date +%s)
    limit=$((IMAGE_SCAN_MAX_AGE_HOURS * 3600))
    if ! have python3 || ! facts=$(image_scan_facts "${summary}" "${manifest}" "${now}" "${limit}" 2>/dev/null); then
        warn "The image scan's reports could not be read (python3 is needed) - CVE state is unknown"
        fix "sudo apt install python3"
        return 0
    fi

    local rerun="/usr/bin/python3 ${IMAGE_SCAN_DIR}/image_monitor.py daily"
    while IFS=$'\x1f' read -r kind a b c d; do
        case "${kind}" in
            summary)
                summary_state="${a}"
                if [[ "${a}" == "missing" ]]; then
                    warn "No image CVE scan on record (${summary}) - CVE state is unknown, not all-clear"
                    fix "Run it now: ${rerun}"
                elif [[ "${a}" != "ok" ]]; then
                    warn "The image CVE scan summary cannot be read - CVE state is unknown"
                    fix "Run it again: ${rerun}"
                fi
                ;;
            scan_age) age="${a}" ;;
            inventory_error)
                # a Docker failure marks both reports with the same error: say it once
                if [[ -z "${unproven}" ]]; then
                    warn "The image monitor's last run failed (${b}) - any earlier results are kept, but the current state is unknown, not all-clear"
                    fix "Check docker ps, then run it again: ${rerun} (and look at ${IMAGE_SCAN_DIR}/logs/monitor.log)"
                fi
                unproven+=" ${a}"
                ;;
            db_failed)
                problems=$((problems + 1))
                warn "Grype's vulnerability database was not updated by the last scan - newer CVEs are unknown"
                fix "Check that the Pi reaches the internet, then: ${rerun}"
                ;;
            scanned) scanned="${a}" ;;
            scan_mismatch)
                problems=$((problems + 1))
                warn "${a}: the image changed since the last scan - its CVE state is unknown until a rescan, not all-clear"
                fix "Run it now: ${rerun}"
                ;;
            scan_unscanned)
                problems=$((problems + 1))
                warn "${a}: no CVE scan on record (added since the last scan) - its CVE state is unknown until a rescan, not all-clear"
                fix "Run it now: ${rerun}"
                ;;
            scan_orphan)
                problems=$((problems + 1))
                warn "${a}: the newer local-images manifest no longer lists it - its last scan result is not counted, not all-clear"
                fix "Run it now: ${rerun}"
                ;;
            scan_error)
                problems=$((problems + 1))
                warn "${a}: the CVE scan failed - its state is unknown (${b})"
                fix "See ${IMAGE_SCAN_DIR}/logs/monitor.log, then run it again: ${rerun}"
                ;;
            cve)
                findings=$((findings + 1))
                warn "${a}: ${b} fixable critical, ${c} fixable high CVEs, ${d} known-exploited (KEV)"
                fix "See the Bridge's Security tab; pull or rebuild ${a} once upstream has a fixed image"
                ;;
            manifest)
                manifest_state="${a}"
                if [[ "${a}" == "missing" ]]; then
                    warn "The local-images manifest is missing - upstream state is unknown"
                    fix "Run it now: ${rerun}"
                elif [[ "${a}" != "ok" ]]; then
                    warn "The local-images manifest cannot be read - upstream state is unknown"
                    fix "Run it again: ${rerun}"
                fi
                ;;
            manifest_age)
                # More than five minutes ahead of the clock proves no freshness, as in the Bridge
                if [[ ! "${a}" =~ ^-?[0-9]+$ ]] || ((a > limit || a < -300)); then
                    drift=$((drift + 1))
                    warn "The local-images manifest is over the ${IMAGE_SCAN_MAX_AGE_HOURS}-hour limit or dated in the future - upstream state is unknown"
                    fix "Run it now: ${rerun}"
                fi
                ;;
            listed)
                if [[ "${a}" -eq 0 && "${unproven}" != *manifest* ]]; then
                    drift=$((drift + 1))
                    warn "The local-images manifest lists no running or cron image - upstream state is unknown"
                    fix "Check docker ps, then run it again: ${rerun}"
                fi
                ;;
            upstream)
                drift=$((drift + 1))
                case "${b}" in
                    repushed-unknown) warn "${a}: the same tag was re-pushed upstream - inspect before pulling (${c})" ;;
                    drift) warn "${a}: a newer or re-pushed build is available upstream (${c})" ;;
                    *) warn "${a}: upstream could not be checked - unknown (${c})" ;;
                esac
                fix "See the Bridge's Versions tab; update ${a} deliberately, not by pulling blind"
                ;;
            old_image)
                drift=$((drift + 1))
                warn "${a}: ${b}"
                fix "Check whether upstream of ${a} has a newer image or is abandoned (Bridge Versions tab)"
                ;;
            browser)
                drift=$((drift + 1))
                if [[ "${b}" == "security-check-required" ]]; then
                    warn "${a} ${c} (Mozilla latest ${d}): security check required"
                else
                    warn "${a} ${c}: whether it needs a security update is unknown"
                fi
                fix "sudo apt update && sudo apt upgrade, and check the browser's security advisories"
                ;;
            *) ;;
        esac
    done <<<"${facts}"

    if [[ "${summary_state}" == "ok" ]]; then
        if [[ ! "${age}" =~ ^-?[0-9]+$ ]]; then
            warn "The image CVE scan does not say when it ran - CVE state is unknown"
            fix "Run it again: ${rerun}"
        elif ((age < -300)); then
            warn "The last image CVE scan is dated in the future - CVE state is unknown, not all-clear"
            fix "Check the Pi's clock (timedatectl), then: ${rerun}"
        elif ((age > limit)); then
            warn "The last image CVE scan is over the ${IMAGE_SCAN_MAX_AGE_HOURS}-hour limit: $((age / 86400)) days and $((age % 86400 / 3600)) hours old - CVE state is unknown, not all-clear"
            fix "Run it now: ${rerun} (and look at ${IMAGE_SCAN_DIR}/logs/monitor.log)"
        elif [[ "${unproven}" == *summary* ]]; then
            :
        elif [[ "${scanned}" -eq 0 ]]; then
            warn "The last image CVE scan covered no running or cron image (was Docker down?) - CVE state is unknown"
            fix "Check docker ps, then run it again: ${rerun}"
        elif ((findings == 0 && problems == 0)); then
            pass "No fixable critical or high CVE and no known-exploited one in the ${scanned} running and cron images (scanned $(duration_text "$((age < 0 ? 0 : age))" || true) ago)"
        fi
    fi
    if [[ "${manifest_state}" == "ok" && "${drift}" -eq 0 && "${unproven}" != *manifest* ]]; then
        pass "The local-images manifest reports no upstream drift, repush, old image or browser to check"
    fi
}

#===============================================================================
# System hardening
#===============================================================================
# What setup.sh and update.sh set on the system itself, and the one thing they only
# leave to the owner (the console autologin). The checks that need root run through
# run_root ("sudo -n") and say so when they could not.

# The effective value of a journald setting, empty when nothing sets it. journald
# reads journald.conf and then its drop-ins in name order, the later value winning;
# systemd-analyze reads them the same way, the files are the fallback.
journal_setting() {
    local key="$1" text="" f
    if [[ -z "${AUDIT_ROOT}" ]] && have systemd-analyze; then
        text=$(systemd-analyze cat-config systemd/journald.conf 2>/dev/null) || text=""
    fi
    if [[ -z "${text}" ]]; then
        for f in "${AUDIT_ROOT}/etc/systemd/journald.conf" "${AUDIT_ROOT}"/etc/systemd/journald.conf.d/*.conf; do
            if [[ -f "${f}" ]]; then
                text+="$(<"${f}")"$'\n'
            fi
        done
    fi
    awk -v key="${key}" "${JOURNAL_AWK}" <<<"${text}"
}

# One effective journald limit against the minimum setup.sh writes: low, ok, or odd when the
# value is not a size or time span this audit can read. Nothing for a limit that is not set:
# journald's own defaults are generous (10% of the file system up to 4G, no time limit).
journal_limit_verdict() {
    local kind="$1" value="$2" min="$3" verdict
    [[ -n "${value}" ]] || return 0
    verdict=$(awk -v kind="${kind}" -v v="${value}" -v min="${min}" "${JOURNAL_LIMIT_AWK}") || verdict=""
    printf '%s\n' "${verdict:-odd}"
}

# Whether the journal survives a reboot, and for how long. Persistence is judged from Storage and
# from the directory, the limits from what journald applies after every file is read: a drop-in
# that sorts later (the old clean.conf: 100M, 7day) can cut them below what setup.sh wrote.
check_journal() {
    local storage id="" persisted=false size keep fix_text limits_fix verdict low="" odd=""
    storage=$(journal_setting Storage)
    storage="${storage,,}"
    if [[ -r "${MACHINE_ID_FILE}" ]]; then
        read -r id <"${MACHINE_ID_FILE}" || id=""
    fi
    if [[ -n "${id}" && -d "${JOURNAL_DIR}/${id}" ]]; then
        persisted=true
    elif [[ -z "${id}" && -d "${JOURNAL_DIR}" ]]; then
        persisted=true
    fi
    size=$(journal_setting SystemMaxUse)
    keep=$(journal_setting MaxRetentionSec)
    fix_text="./update.sh writes /etc/systemd/journald.conf.d/99-persistent.conf (Storage=persistent); by hand: write it, sudo systemctl restart systemd-journald, then sudo journalctl --flush"
    limits_fix="Find what sets them: grep -rn -e '^SystemMaxUse=' -e '^MaxRetentionSec=' /etc/systemd/journald.conf /etc/systemd/journald.conf.d/"
    limits_fix+=" (the old clean.conf, 100M and 7day, wins over 99-persistent.conf; ./update.sh retires it while it is unedited)"

    case "${storage}" in
        volatile | none)
            warn "The journal is not persistent (Storage=${storage}): there is no log history from before the current boot"
            fix "${fix_text}"
            ;;
        persistent | auto | "")
            if [[ "${persisted}" == "true" ]]; then
                verdict=$(journal_limit_verdict size "${size}" "${JOURNAL_MIN_USE}")
                case "${verdict}" in
                    low) low="SystemMaxUse=${size} (setup.sh writes ${JOURNAL_MIN_USE})" ;;
                    odd) odd="SystemMaxUse=${size}" ;;
                    *) ;;
                esac
                verdict=$(journal_limit_verdict time "${keep}" "${JOURNAL_MIN_KEEP}")
                case "${verdict}" in
                    low) low+="${low:+, }MaxRetentionSec=${keep} (setup.sh writes ${JOURNAL_MIN_KEEP})" ;;
                    odd) odd+="${odd:+, }MaxRetentionSec=${keep}" ;;
                    *) ;;
                esac
                if [[ -n "${low}" ]]; then
                    warn "The journal is persistent, but its effective limits are below what setup.sh sets: ${low}"
                    fix "${limits_fix}"
                else
                    pass "The journal is persistent (/var/log/journal; limit ${size:-default}, kept ${keep:-default})"
                fi
                if [[ -n "${odd}" ]]; then
                    note "The journal's ${odd} is not a size or time span this audit can compare with setup.sh's"
                fi
            elif [[ "${storage}" == "persistent" ]]; then
                warn "The journal is set to persistent, but journald has no /var/log/journal directory for this machine yet"
                fix "sudo systemctl restart systemd-journald, then sudo journalctl --flush (it moves the logs from memory to disk)"
            else
                warn "The journal is in memory only (Storage=auto and no /var/log/journal): there is no log history from before the current boot"
                fix "${fix_text}"
            fi
            ;;
        *) note "The journal's Storage setting is ${storage}: not one this audit knows" ;;
    esac
}

# The user a getty drop-in logs in on tty1 without a password, if any
autologin_users() {
    local f
    for f in "${AUTOLOGIN_DIR}"/*.conf; do
        if [[ -f "${f}" ]]; then
            awk "${AUTOLOGIN_AWK}" "${f}"
        fi
    done
}

# The sudo rules that skip the password, as "<file>: <who>" lines. Returns 1 when
# the files could not be read (they need root). A sudoers file or directory that does not
# exist has no rules, which is not the same as one that cannot be read.
nopasswd_rules() {
    local -a paths=()
    if [[ -f "${SUDOERS_FILE}" ]]; then
        paths+=("${SUDOERS_FILE}")
    fi
    if [[ -d "${SUDOERS_DIR}" ]]; then
        paths+=("${SUDOERS_DIR}")
    fi
    [[ "${#paths[@]}" -gt 0 ]] || return 0
    run_root find "${paths[@]}" -maxdepth 1 -type f ! -name '*~' ! -name '*.*' \
        -exec awk "${NOPASSWD_AWK}" {} + 2>/dev/null
}

# Console autologin is what makes passwordless sudo dangerous: anyone with a keyboard and
# monitor would be root. The audit only reports. Passwordless sudo is the owner's own
# rule, made by hand, so it is shown and never judged; the autologin is what fails.
check_login_posture() {
    local user rules="" list rules_known=true
    user=$(autologin_users)
    user="${user%%$'\n'*}"
    if ! rules=$(nopasswd_rules); then
        rules_known=false
    fi
    list="${rules//$'\n'/; }"

    if [[ -n "${user}" ]]; then
        if [[ -n "${rules}" ]]; then
            fail "Console autologin is on for ${user} on tty1 and sudo needs no password (${list}): anyone with a keyboard and monitor is root"
        elif [[ "${rules_known}" == "true" ]]; then
            fail "Console autologin is on for ${user} on tty1: anyone with a keyboard and monitor is logged in with no password"
        else
            fail "Console autologin is on for ${user} on tty1: anyone with a keyboard and monitor is logged in (sudoers could not be read, so passwordless sudo is unknown)"
        fi
        fix "sudo passwd ${user}, check your SSH key login, then sudo rm /etc/systemd/system/getty@tty1.service.d/autologin.conf (setup.sh offers it); lands at the next boot"
    else
        pass "No console autologin: tty1 asks for a login"
    fi

    if [[ -n "${rules}" ]]; then
        note "Passwordless sudo is set up by hand (${list}): fine as it is, but it is why the console autologin must stay off (docs/pi/README.md, Passwordless sudo)"
    elif [[ "${rules_known}" != "true" ]]; then
        note "Could not read the sudoers files, so passwordless sudo was not checked (needs sudo without a password)"
    else
        pass "No sudo rule skips the password"
    fi
}

# The links that switch Connect on: rpi-connect*.service, and the .path unit that watches for a
# screen-sharing session, linked under a user's ~/.config/systemd/user (the units are per user)
# or under /etc/systemd/user (every user). They go into CONNECT_LINKS. Other users' home
# directories are private (mode 0700), so they are read as root; without root only the readable
# ones are seen, and CONNECT_OTHERS_UNREAD says so.
connect_find_links() {
    local f dir out=""
    local -a dirs=()
    CONNECT_LINKS=()
    CONNECT_OTHERS_UNREAD=false
    for f in "${HOME}"/.config/systemd/user/*.wants/rpi-connect*; do
        if [[ -e "${f}" || -L "${f}" ]]; then
            CONNECT_LINKS+=("${f}")
        fi
    done
    for dir in "${AUDIT_ROOT}/home" "${AUDIT_ROOT}/root" "${AUDIT_ROOT}/etc/systemd/user"; do
        if [[ -d "${dir}" ]]; then
            dirs+=("${dir}")
        fi
    done
    if ((${#dirs[@]} == 0)); then
        return 0
    fi
    if ! out=$(run_root find "${dirs[@]}" -maxdepth 6 \( -type l -o -type f \) -path '*/systemd/user/*.wants/rpi-connect*' 2>/dev/null); then
        CONNECT_OTHERS_UNREAD=true
        out=$(find "${dirs[@]}" -maxdepth 6 \( -type l -o -type f \) -path '*/systemd/user/*.wants/rpi-connect*' 2>/dev/null || true)
    fi
    while IFS= read -r f; do
        case "${f}" in
            *.service | *.path) CONNECT_LINKS+=("${f}") ;;
            *) ;;
        esac
    done <<<"${out}"
}

# Whose link it is, as the text that follows the unit's name: nothing for this user's own
connect_link_owner() {
    local rest
    case "$1" in
        "${HOME}"/*) ;;
        "${AUDIT_ROOT}"/etc/systemd/user/*) printf ' for all users' ;;
        "${AUDIT_ROOT}"/root/*) printf ' for root' ;;
        "${AUDIT_ROOT}"/home/*)
            rest="${1#"${AUDIT_ROOT}"/home/}"
            printf ' for %s' "${rest%%/*}"
            ;;
        *) ;;
    esac
}

# Raspberry Pi Connect is opt-in: setup.sh neither installs nor enables it. One that is
# running or enabled, for any user, is shown, so a forgotten daemon (an outbound connection to the
# cloud) cannot hide. Its own "rpi-connect status" is not trusted: on the live Pi it
# said "not running" while the daemon held a connection, so the process is looked at.
check_rpi_connect() {
    local pkg state installed="" running=false enabled="" what unit
    for pkg in rpi-connect rpi-connect-lite; do
        # shellcheck disable=SC2016  # dpkg-query's own ${db:...} syntax, not a shell variable
        state=$(dpkg-query -W -f='${db:Status-Status}' "${pkg}" 2>/dev/null) || state=""
        if [[ "${state}" == "installed" ]]; then
            installed+="${installed:+ }${pkg}"
        fi
    done
    if have pgrep && pgrep -x rpi-connectd >/dev/null 2>&1; then
        running=true
    fi
    connect_find_links
    if ((${#CONNECT_LINKS[@]} > 0)); then
        enabled="${CONNECT_LINKS[0]##*/}$(connect_link_owner "${CONNECT_LINKS[0]}")"
    fi
    if [[ -z "${enabled}" ]] && have systemctl; then
        for unit in rpi-connect.service rpi-connect-lite.service rpi-connect-wayvnc-watcher.path; do
            state=$(systemctl is-enabled "${unit}" 2>/dev/null || true)
            if [[ "${state}" == enabled* ]]; then
                enabled="${unit}"
                break
            fi
        done
    fi

    if [[ "${running}" == "true" || -n "${enabled}" ]]; then
        what=""
        if [[ -n "${enabled}" ]]; then
            what="enabled (${enabled})"
        fi
        if [[ "${running}" == "true" ]]; then
            what+="${what:+ and }running (rpi-connectd)"
        fi
        warn "Raspberry Pi Connect is ${what}: a remote-access path with an outbound cloud connection"
        fix "If you did not turn it on: rpi-connect off (as the user it is on for), or sudo apt remove rpi-connect rpi-connect-lite. If you did, this is only a reminder."
    elif [[ -n "${installed}" ]]; then
        if [[ "${CONNECT_OTHERS_UNREAD}" == "true" ]]; then
            pass "Raspberry Pi Connect is installed (${installed}) but off for this user and system-wide (other users' homes need root: run the audit with sudo)"
        else
            pass "Raspberry Pi Connect is installed (${installed}) but off"
        fi
    else
        pass "Raspberry Pi Connect is not installed"
    fi
}

# ntopng listens on 127.0.0.1 only, so an allow rule for its port opens nothing today and
# would open whatever claims the port tomorrow. A range that includes the port is the same rule
# in a wider coat (3000:3010/tcp), so it is flagged too; update.sh only deletes a rule for the
# port alone, because deleting a range would close the other ports in it.
check_ufw_stale_port() {
    local out rules ranges
    if ! have ufw; then
        note "ufw is not installed - no firewall rule was checked for port ${UFW_STALE_PORT}"
        return 0
    fi
    if ! out=$(run_root ufw status 2>/dev/null); then
        note "Could not read the firewall rules, so port ${UFW_STALE_PORT} was not checked (needs sudo without a password)"
        return 0
    fi
    if [[ "${out}" != *"Status: active"* ]]; then
        note "UFW is not active, so no firewall rule was checked for port ${UFW_STALE_PORT}"
        return 0
    fi
    rules=$(awk -v port="${UFW_STALE_PORT}" "${UFW_PORT_AWK}" <<<"${out}")
    ranges=$(awk -v port="${UFW_STALE_PORT}" -v kind=range "${UFW_PORT_AWK}" <<<"${out}")
    if [[ -n "${rules}" ]]; then
        warn "UFW has an allow rule for port ${UFW_STALE_PORT}, which ntopng does not need (it listens on 127.0.0.1 only): ${rules//$'\n'/; }"
        fix "./update.sh removes a rule for port ${UFW_STALE_PORT} alone, backing the rules up first; by hand: sudo ufw status numbered, then sudo ufw delete <number>"
    fi
    if [[ -n "${ranges}" ]]; then
        warn "UFW has an allow rule for a port range that includes ${UFW_STALE_PORT}, which ntopng does not need (it listens on 127.0.0.1 only): ${ranges//$'\n'/; }"
        fix "./update.sh leaves a range alone (deleting it would close the other ports in it); by hand: sudo ufw status numbered, sudo ufw delete <number>, then allow back the ports you need"
    fi
    if [[ -z "${rules}" && -z "${ranges}" ]]; then
        pass "No UFW rule opens port ${UFW_STALE_PORT} (ntopng listens on 127.0.0.1 only)"
    fi
}

# Set by sshd_scan: the X11Forwarding value found, and whether the search is over
SSHD_VALUE=""
SSHD_DONE=false

# Reads one sshd configuration file the way sshd does: the first value of a keyword wins,
# an Include is read where it stands, and a Match block ends the global part.
sshd_scan() {
    local file="$1" line key value pattern inc
    local -a patterns
    [[ "${SSHD_DONE}" == "true" || ! -r "${file}" ]] && return 0
    while IFS= read -r line || [[ -n "${line}" ]]; do
        if [[ "${SSHD_DONE}" == "true" ]]; then
            return 0
        fi
        line="${line%%#*}"
        # "keyword value" and "keyword=value" are both valid
        read -r key value <<<"${line//=/ }"
        case "${key,,}" in
            x11forwarding)
                SSHD_VALUE="${value%% *}"
                SSHD_VALUE="${SSHD_VALUE,,}"
                SSHD_DONE=true
                ;;
            match) SSHD_DONE=true ;;
            include)
                read -ra patterns <<<"${value}"
                for pattern in "${patterns[@]}"; do
                    # a relative path is relative to /etc/ssh
                    if [[ "${pattern}" != /* ]]; then
                        pattern="/etc/ssh/${pattern}"
                    fi
                    # sshd reads an Include's matches in lexical order; compgen lists them as the
                    # directory does, and the first value of a keyword wins
                    while IFS= read -r inc; do
                        sshd_scan "${inc}"
                    done < <(compgen -G "${AUDIT_ROOT}${pattern}" | sort || true)
                done
                ;;
            *) ;;
        esac
    done <"${file}"
}

# X11 forwarding is a way for a program on the Pi to reach the display of whoever
# connects, and nothing here needs it
check_ssh_x11() {
    local value="" out
    if ! have sshd && [[ ! -r "${SSHD_CONFIG}" ]]; then
        note "sshd is not installed - SSH X11 forwarding was not checked"
        return 0
    fi
    # sshd -T prints the settings it would use, but only for root; the files are the fallback
    if have sshd && out=$(run_root sshd -T 2>/dev/null); then
        value=$(awk '$1 == "x11forwarding" { print $2; exit }' <<<"${out}")
    fi
    if [[ -z "${value}" ]]; then
        if [[ ! -r "${SSHD_CONFIG}" ]]; then
            note "Could not read ${SSHD_CONFIG}, so SSH X11 forwarding was not checked"
            return 0
        fi
        SSHD_VALUE=""
        SSHD_DONE=false
        sshd_scan "${SSHD_CONFIG}"
        # sshd's own default is no, when no file sets it
        value="${SSHD_VALUE:-no}"
    fi
    case "${value}" in
        no) pass "SSH X11 forwarding is off" ;;
        yes)
            warn "SSH X11 forwarding is on (X11Forwarding yes)"
            fix "./update.sh writes /etc/ssh/sshd_config.d/99-hardening.conf (X11Forwarding no); by hand: write that file, check it with sudo sshd -t, then sudo systemctl reload ssh"
            ;;
        *) note "SSH X11Forwarding is ${value}: not one this audit knows" ;;
    esac
}

# There is no modem, so ModemManager has nothing to manage
check_modemmanager() {
    local enabled active
    have systemctl || return 0
    # is-enabled and is-active print their answer and still exit non-zero
    enabled=$(systemctl is-enabled ModemManager.service 2>/dev/null || true)
    active=$(systemctl is-active ModemManager.service 2>/dev/null || true)
    if [[ -z "${enabled}" ]]; then
        pass "ModemManager is not installed"
    elif [[ "${enabled}" == enabled* || "${active}" == "active" ]]; then
        warn "ModemManager is ${active:-enabled} (${enabled}), and this Pi has no modem"
        fix "sudo systemctl disable --now ModemManager (./update.sh does this)"
    else
        pass "ModemManager is off (${enabled})"
    fi
}

check_system_hardening() {
    section "System hardening"
    check_journal
    check_login_posture
    check_rpi_connect
    check_ufw_stale_port
    check_ssh_x11
    check_modemmanager
}

#===============================================================================
# Disk encryption
#===============================================================================
# An encrypted root and its remote unlock (lib/boot_unlock.sh, shared with update.sh). Read only,
# like every check here; on a machine without an encrypted root it is one note.

# The library is missing: warn only if this machine has a crypttab entry that goes unchecked
check_encryption_unavailable() {
    local file="${AUDIT_ROOT}/etc/crypttab"
    if [[ -r "${file}" ]] && grep -qE '^[[:space:]]*[^#[:space:]]' "${file}"; then
        warn "Disk encryption was not checked: lib/boot_unlock.sh is not next to this script, and /etc/crypttab has entries"
        fix "Run the deployed copy: cd ~/Repo/deathstar-pi-hole-setup && ./pi-audit.sh (push_to_pi.sh deploys lib/ with it)"
    else
        note "Disk encryption was not checked: lib/boot_unlock.sh is not next to this script"
    fi
}

# The crypttab entry must name the container / is on, and unlock it in the initramfs
check_unlock_mapping() {
    local mapping="$1" device="$2" entry source options uuid rebuild rc=0
    entry=$(ds_unlock_crypttab_entry "${mapping}")
    rebuild=$(ds_unlock_rebuild_command)
    if [[ -z "${entry}" ]]; then
        fail "/ is on the dm-crypt mapping ${mapping} (on ${device}), but /etc/crypttab has no entry for it"
        fix "Add ${mapping} to /etc/crypttab with the initramfs option, then: ${rebuild}"
        return 0
    fi
    read -r _ source _ options <<<"${entry}"
    uuid=$(ds_unlock_luks_uuid "${device}")
    ds_unlock_source_matches "${source}" "${device}" "${uuid}" || rc=$?
    case "${rc}" in
        0) pass "/ is on the dm-crypt mapping ${mapping}, and its crypttab entry names the LUKS container it is opened from (${device})" ;;
        1)
            fail "The crypttab entry of ${mapping} does not name the LUKS container / is opened from (${device})"
            fix "Compare /etc/crypttab with: sudo cryptsetup luksUUID ${device}"
            ;;
        *) note "Could not compare the crypttab entry of ${mapping} with ${device}" ;;
    esac
    if [[ ",${options}," == *",initramfs,"* ]]; then
        pass "crypttab unlocks ${mapping} in the initramfs (the initramfs option)"
    else
        fail "The crypttab entry of ${mapping} lacks the initramfs option, which this unlock setup needs for early boot"
        fix "Add initramfs to its options in /etc/crypttab, then: ${rebuild}"
    fi
}

# LUKS2, aes-xts-plain64, Argon2id and a second keyslot for recovery
check_luks_header() {
    local device="$1" json facts cipher slots kdfs
    if ! run_root true >/dev/null 2>&1; then
        note "The LUKS header was not checked: reading it needs root (run the audit with sudo, or allow cryptsetup through sudo -n)"
        return 0
    fi
    if ! have cryptsetup; then
        note "The LUKS header was not checked: cryptsetup is not installed"
        return 0
    fi
    if ! run_root cryptsetup isLuks --type luks2 "${device}" >/dev/null 2>&1; then
        if run_root cryptsetup isLuks "${device}" >/dev/null 2>&1; then
            fail "${device} holds a LUKS1 container, not LUKS2"
            fix "Converting is a planned job with a backup first, not an update: see man cryptsetup-convert"
        else
            fail "${device} holds no LUKS header, so the root below it is not the container it should be"
            fix "sudo cryptsetup luksDump ${device} (and check what / is really on: lsblk)"
        fi
        return 0
    fi
    if ! have python3; then
        note "The LUKS2 metadata was not checked: python3 is not installed"
        return 0
    fi
    json=$(run_root cryptsetup luksDump --dump-json-metadata "${device}" 2>/dev/null) || json=""
    facts=$(python3 -c "${LUKS_PY}" <<<"${json}" 2>/dev/null) || facts=""
    if [[ -z "${facts}" ]]; then
        note "Could not read the LUKS2 metadata of ${device} (cryptsetup luksDump --dump-json-metadata)"
        return 0
    fi
    cipher="" slots=0 kdfs=""
    {
        read -r cipher
        read -r slots
        read -r kdfs
    } <<<"${facts}"
    if [[ "${cipher}" == "aes-xts-plain64" ]]; then
        pass "The root is a LUKS2 container encrypted with aes-xts-plain64"
    else
        fail "The LUKS2 container is encrypted with ${cipher}, not aes-xts-plain64"
        fix "Changing the cipher means re-encrypting: a planned job with a backup first (man cryptsetup-reencrypt)"
    fi
    if [[ "${kdfs}" == "argon2id" ]]; then
        pass "The keyslots derive their keys with Argon2id"
    else
        fail "A keyslot derives its key with ${kdfs}, not Argon2id"
        fix "sudo cryptsetup luksConvertKey --pbkdf argon2id --key-slot <n> ${device} (keep the other slot working)"
    fi
    if ((slots >= 2)); then
        pass "${slots} LUKS keyslots are in use (unlock and recovery)"
    else
        fail "Only ${slots} LUKS keyslot is in use: with no recovery slot, a forgotten or damaged passphrase loses the data"
        fix "Add a recovery passphrase: sudo cryptsetup luksAddKey ${device}"
    fi
}

check_unlock_hooks() {
    local problems line
    if problems=$(ds_unlock_hook_problems); then
        pass "The initramfs hooks of the remote unlock are in place and executable (tailscale, pi-encryption-modules)"
        return 0
    fi
    while IFS= read -r line; do
        fail "${line}: the next initramfs rebuild would silently drop part of the remote unlock"
        fix "Restore it (or sudo chmod +x ${line%% *}) before the next update, then run this audit again"
    done <<<"${problems}"
}

# What the firmware actually boots: the hooks being there does not prove the image holds anything
check_unlock_image() {
    local mapping="$1" device="$2" image name missing rebuild kernel rc=0
    if ! image=$(ds_unlock_boot_image); then
        fail "The firmware loads no initramfs, or which one cannot be told: an encrypted root cannot be unlocked without it"
        fix "Check config.txt on the boot partition (auto_initramfs=1, or an initramfs line)"
        return 0
    fi
    name="${image##*/}"
    ds_unlock_inspect "${image}" "${mapping}" "${device}" || rc=$?
    rebuild=$(ds_unlock_rebuild_command)
    # shellcheck disable=SC2154  # DS_UNLOCK_KEYS and DS_UNLOCK_UNVERIFIED are set by ds_unlock_inspect (lib/boot_unlock.sh)
    case "${rc}" in
        0) pass "The boot image ${name} holds Dropbear, Tailscale, cryptsetup, the ${mapping} entry and authorized_keys (${DS_UNLOCK_KEYS} key(s) authorized)" ;;
        1)
            missing=$(ds_unlock_missing_text)
            fail "The boot image ${name} lacks ${missing}"
            fix "Do not reboot yet. Fix the hooks or Dropbear's initramfs config, then: ${rebuild}"
            ;;
        2) note "The boot image ${name} was not inspected: lsinitramfs or unmkinitramfs (initramfs-tools-core) is missing, or it needs root" ;;
        4)
            warn "The boot image ${name} holds the unlock pieces (${DS_UNLOCK_KEYS} key(s) authorized), but whether its ${mapping} entry opens ${device} was not checked (${DS_UNLOCK_UNVERIFIED})"
            fix "Use UUID= for ${mapping} in /etc/crypttab, then: ${rebuild} (update.sh and setup.sh stop until it can be checked)"
            ;;
        *)
            fail "The boot image ${name} is missing or is not a readable initramfs"
            fix "Do not reboot yet. Rebuild it: ${rebuild}"
            ;;
    esac
    # unattended-upgrades and manual package work run outside update.sh's guard
    if kernel=$(ds_unlock_stray_kernel); then
        warn "${kernel} on the boot partition is not a copy of any installed kernel (/boot/vmlinuz-*): a copy cut short would leave the Pi unbootable"
        fix "Before any reboot, copy the newest installed kernel and its initramfs again: ${rebuild}"
    fi
}

# Settings this cannot follow would have the checks below look at files the firmware does not load
check_boot_settings() {
    local problems line
    problems=$(ds_unlock_boot_config_problems) && return 0
    while IFS= read -r line; do
        fail "${line}: which files the firmware boots cannot be told, so the boot image and command line were not checked"
    done <<<"${problems}"
    fix "Use plain boot settings on the boot partition (auto_initramfs=1 or one initramfs line; no include, os_prefix or filtered boot settings)"
    return 1
}

# The next boot must reach the encrypted root through the kernel command line
check_unlock_cmdline() {
    local rc=0
    ds_unlock_firmware_dir >/dev/null || return 0
    ds_unlock_cmdline_selects_root || rc=$?
    case "${rc}" in
        0) pass "The kernel command line's root= selects the encrypted root" ;;
        1)
            fail "The kernel command line's root= does not select the encrypted root: the next boot would not find it"
            fix "Do not reboot yet. Set root= in cmdline.txt on the boot partition to the file system of the encrypted root (findmnt -no SOURCE /)"
            ;;
        *) note "Could not tell whether the kernel command line's root= selects the encrypted root" ;;
    esac
}

# A network-first order left from a maintenance window boots whatever a server on the LAN offers
check_boot_order() {
    local out value model
    if ! have rpi-eeprom-config; then
        note "The EEPROM boot order was not checked: rpi-eeprom-config is not installed (sudo apt install rpi-eeprom)"
        return 0
    fi
    out=$(timeout 30 rpi-eeprom-config 2>/dev/null) || out=""
    if [[ -z "${out}" ]]; then
        out=$(run_root rpi-eeprom-config 2>/dev/null) || out=""
    fi
    if [[ -z "${out}" ]]; then
        note "Could not read the EEPROM configuration (rpi-eeprom-config may need root: run the audit with sudo)"
        return 0
    fi
    value=$(awk "${BOOT_ORDER_AWK}" <<<"${out}")
    model=$(tr -d '\0' <"${PROC_DIR}/device-tree/model" 2>/dev/null) || model=""
    if [[ -n "${model}" && "${model}" != *"Raspberry Pi 5"* && "${model}" != *"Compute Module 5"* ]]; then
        note "EEPROM BOOT_ORDER is ${value:-not set} (${model}: the NVMe-first order this check knows is the Pi 5's)"
    elif [[ -z "${value}" ]]; then
        warn "The EEPROM sets no BOOT_ORDER, so the bootloader tries the SD card and then USB, not NVMe first"
        fix "sudo rpi-eeprom-config --edit, set BOOT_ORDER=${NVME_BOOT_ORDER} (applies at the next reboot, which needs the remote unlock)"
    elif [[ ! "${value}" =~ ^0x[0-9a-fA-F]+$ ]]; then
        note "EEPROM BOOT_ORDER is ${value}: not a value this audit can read"
    elif ((value == NVME_BOOT_ORDER)); then
        pass "EEPROM BOOT_ORDER is ${value}: NVMe first, the normal order"
    elif (((value & 0xf) == 2)); then
        warn "EEPROM BOOT_ORDER is ${value}: network boot is tried first, left over from a maintenance window? A boot server on the LAN would start before the encrypted system"
        fix "sudo rpi-eeprom-config --edit, set BOOT_ORDER=${NVME_BOOT_ORDER} (applies at the next reboot, which needs the remote unlock)"
    else
        warn "EEPROM BOOT_ORDER is ${value}, not the normal NVMe-first ${NVME_BOOT_ORDER}"
        fix "sudo rpi-eeprom-config --edit, set BOOT_ORDER=${NVME_BOOT_ORDER} (applies at the next reboot, which needs the remote unlock)"
    fi
}

# Another machine pulls a weekly backup with this account: it must stay locked and its key restricted
check_backup_user() {
    local entry home status file keys="" counts total bad
    entry=$(getent passwd "${BACKUP_USER}" 2>/dev/null) || entry=""
    if [[ -z "${entry}" ]]; then
        note "There is no ${BACKUP_USER} user (no pull-backup account on this machine)"
        return 0
    fi
    IFS=: read -r _ _ _ _ _ home _ <<<"${entry}"
    status=$(run_root passwd -S "${BACKUP_USER}" 2>/dev/null) || status=""
    read -r _ status _ <<<"${status}"
    case "${status}" in
        L) pass "${BACKUP_USER} is locked (no usable password)" ;;
        "") note "Could not read ${BACKUP_USER}'s password state (passwd -S needs root)" ;;
        *)
            fail "${BACKUP_USER} is not locked: passwd -S shows ${status} (L is locked; P a usable password, NP none needed)"
            fix "sudo passwd -l ${BACKUP_USER}"
            ;;
    esac
    if ! run_root true >/dev/null 2>&1; then
        note "${BACKUP_USER}'s authorized keys were not read (needs root)"
        return 0
    fi
    # sshd also reads authorized_keys2 unless AuthorizedKeysFile says otherwise
    for file in "${AUDIT_ROOT}${home}/.ssh/authorized_keys" "${AUDIT_ROOT}${home}/.ssh/authorized_keys2"; do
        if run_root test -f "${file}"; then
            keys+="$(run_root cat "${file}" 2>/dev/null)"$'\n'
        fi
    done
    total=0 bad=0
    counts=$(awk "${AUTHORIZED_KEYS_AWK}" <<<"${keys}") || counts=""
    read -r total bad <<<"${counts}"
    if ((total == 0)); then
        warn "${BACKUP_USER} has no authorized key, so the weekly backup cannot log in"
        fix "Put its key back in ${home}/.ssh/authorized_keys with command= and from= restrictions"
    elif ((bad > 0)); then
        fail "${bad} of ${BACKUP_USER}'s ${total} authorized key(s) lack the forced command (command=) or the source restriction (from=)"
        fix "Restore command=\"...\",from=\"...\" on those lines of ${home}/.ssh/authorized_keys"
    else
        pass "${BACKUP_USER}'s ${total} authorized key(s) carry a forced command and a source restriction"
    fi
}

check_encryption() {
    local mapping="" device="" source
    section "Disk encryption"
    if ! declare -F ds_unlock_is_encrypted >/dev/null; then
        check_encryption_unavailable
        return 0
    fi
    if ! ds_unlock_is_encrypted; then
        source=$(ds_unlock_root_source) || source="an unknown device"
        note "The root file system is not encrypted (/ is on ${source}, and crypttab sets up no encrypted root): there is no unlock to check"
        return 0
    fi
    read -r mapping device < <(ds_unlock_root_mapping) || true
    if [[ -n "${mapping}" ]]; then
        check_unlock_mapping "${mapping}" "${device}"
        check_luks_header "${device}"
    else
        mapping=$(ds_unlock_expected_mapping) || mapping=""
        source=$(ds_unlock_root_source) || source="an unknown device"
        fail "crypttab sets up ${mapping} as an encrypted root, but / is mounted from ${source}"
        fix "Check how the Pi booted: findmnt /, /etc/crypttab and cmdline.txt on the boot partition"
    fi
    check_unlock_hooks
    if check_boot_settings; then
        check_unlock_image "${mapping}" "${device}"
        check_unlock_cmdline
    fi
    check_boot_order
    check_backup_user
}

#===============================================================================
# Tailscale and OS updates
#===============================================================================
check_tailscale() {
    local status_json summary exit_node offline expected unlock_tag
    section "Tailscale"
    if ! have tailscale; then
        note "Tailscale is not installed (optional)"
        return 0
    fi
    if tailscale status >/dev/null 2>&1; then
        pass "Tailscale is connected"
    else
        warn "Tailscale is installed but not connected"
        fix "tailscale status (log in again with: sudo tailscale up --accept-dns=false)"
        return 0
    fi

    if ! have python3; then
        note "python3 is not installed - the exit node and the other tailnet devices were not checked"
        return 0
    fi
    status_json=$(timeout 20 tailscale status --json 2>/dev/null) || status_json=""
    unlock_tag=""
    # shellcheck disable=SC2310  # the answer decides the value
    if declare -F ds_unlock_is_encrypted >/dev/null && ds_unlock_is_encrypted; then
        unlock_tag="${TAILNET_UNLOCK_TAG}"
    fi
    summary=$(python3 -c "${TAILNET_PY}" "${TAILNET_IGNORE}" "${unlock_tag}" <<<"${status_json}" 2>/dev/null) || summary=""
    if [[ -z "${summary}" ]]; then
        note "Could not read the tailnet details (tailscale status --json)"
        return 0
    fi
    # Line 1: exit node offered (yes/no); line 2: the devices that are offline
    # unexpectedly; line 3: the ones that are offline as expected
    exit_node="" offline="" expected=""
    {
        read -r exit_node
        IFS= read -r offline
        IFS= read -r expected
    } <<<"${summary}"

    if [[ "${exit_node}" == "yes" ]]; then
        pass "Tailscale is offering this Pi as an exit node"
    else
        fail "Tailscale is not offering this Pi as an exit node (this Pi normally does, next to its subnet route)"
        fix "sudo tailscale set --advertise-exit-node, then approve it in the Tailscale admin console (Machines, Edit route settings)"
    fi
    if [[ -n "${offline}" ]]; then
        warn "Tailnet devices that are offline: ${offline}"
        fix "tailscale status (a device that is off on purpose: add its name to TAILNET_EXPECTED_OFFLINE at the top of pi-audit.sh)"
    elif [[ -n "${expected}" ]]; then
        pass "No tailnet device is offline unexpectedly (off as expected: ${expected})"
    else
        pass "No other tailnet device is reported offline"
    fi
}

check_os_updates() {
    local pending apt_out
    section "OS updates"
    if [[ -e /var/run/reboot-required ]]; then
        warn "A reboot is required to finish an update"
        fix "sudo reboot (when it suits you)"
    else
        pass "No reboot is pending"
    fi
    if have apt; then
        if ! apt_out=$(apt list --upgradable 2>/dev/null); then
            warn "apt list --upgradable failed - whether updates are waiting is unknown, not all-clear"
            fix "sudo apt update, and read its errors"
            return 0
        fi
        pending=$(grep -c '/' <<<"${apt_out}") || pending=0
        if [[ "${pending}" =~ ^[0-9]+$ && "${pending}" -gt 0 ]]; then
            note "${pending} package updates are available (as of the last apt update)"
        else
            pass "No package updates are waiting (as of the last apt update)"
        fi
    fi
}

#===============================================================================
# Main
#===============================================================================
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --security) SECURITY_ONLY=true ;;
            --no-color) COLOR_MODE="off" ;;
            -h | --help)
                usage
                exit 0
                ;;
            *)
                echo "Unknown option: $1" >&2
                usage >&2
                exit 64
                ;;
        esac
        shift
    done
}

print_verdict() {
    local verdict="OK" status=0
    if ((FAIL_COUNT > 0)); then
        verdict="PROBLEMS"
        status=2
    elif ((WARN_COUNT > 0)); then
        verdict="WARNINGS"
        status=1
    fi
    printf '\nVerdict: %s - passed: %d, warnings: %d, failed: %d\n' "${verdict}" "${PASS_COUNT}" "${WARN_COUNT}" "${FAIL_COUNT}"
    return "${status}"
}

main() {
    local scope="all checks" now
    parse_args "$@"
    if [[ "${COLOR_MODE}" == "auto" && -t 1 && -z "${NO_COLOR:-}" ]]; then
        USE_COLOR=true
    fi
    if [[ "${SECURITY_ONLY}" == "true" ]]; then
        scope="security services, Fing agent, Bridge, local AI, Tor, network scan, image CVE scan, system hardening and disk encryption"
    fi
    now=$(date '+%Y-%m-%d %H:%M:%S')
    printf 'Death Star Pi audit (%s) - %s\n' "${scope}" "${now}"

    load_containers || true

    if [[ "${SECURITY_ONLY}" != "true" ]]; then
        check_vitals
        check_containers
        check_pihole
        check_monitoring
    fi
    check_security_services
    check_fing
    check_bridge
    check_unlock_allowlist
    check_local_ai
    check_tor
    check_netscan
    check_image_scan
    check_system_hardening
    check_encryption
    if [[ "${SECURITY_ONLY}" != "true" ]]; then
        check_tailscale
        check_os_updates
    fi

    print_verdict
}

# Run when executed, also when piped into "bash -s" (which leaves BASH_SOURCE empty), but not when
# sourced by the tests
if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
    exit $?
fi
