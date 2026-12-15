#!/bin/bash
#===============================================================================
# File: pi-audit.sh
# Project: Death Star Pi-hole Setup
# Description: Read-only audit of the Death Star Pi. Checks the Pi's vitals,
#              all containers (and how often Docker restarted them), Pi-hole
#              (DNS, blocking, gravity age, FTL errors) and Unbound,
#              Prometheus, Grafana and the node exporter, the security
#              services (Suricata, ntopng, Alertmanager, ntfy), the Fing
#              agent, the Death Star Bridge, Tailscale (exit node, devices
#              offline) and OS updates.
#
#              It changes nothing: no restarts, no configuration, firewall or
#              file changes, and it writes no files. status.sh runs it with
#              --security for the security-stack checks. It also works on its
#              own, for example from a daily cron job.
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
#   Optional: dig, ss, ip, ps, openssl, python3, tailscale, sudo (UFW rule check)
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

#===============================================================================
# Settings. The DS_AUDIT_* variables override the defaults (used by the tests).
#===============================================================================
MONITORING_PROJECT="internet-monitoring"
UNBOUND_CONF="/opt/unbound/etc/unbound/unbound.conf"
SURICATA_EVE="/var/log/suricata/eve.json"
SURICATA_RULES="/var/lib/suricata/rules/suricata.rules"
PROMETHEUS_PORT="${DS_AUDIT_PROMETHEUS_PORT:-9090}"
GRAFANA_PORT="${DS_AUDIT_GRAFANA_PORT:-3030}"
NODE_EXPORTER_PORT="${DS_AUDIT_NODE_EXPORTER_PORT:-9100}"
# Pi-hole (inside its container)
PIHOLE_FTL_LOG="/var/log/pihole/FTL.log"
PIHOLE_GRAVITY_DB="/etc/pihole/gravity.db"
# FTL lines "Connection prematurely closed" logged today: a warning above the
# first number, a failure above the second
FTL_CLOSED_WARN=0
FTL_CLOSED_FAIL=3000
# Docker restarts of one container (its RestartCount): a warning above this number
RESTART_WARN=5
# Pi-hole rebuilds gravity weekly: warn when the database is more than this many
# days old, so a rebuild that is a day or two late does not warn
GRAVITY_MAX_DAYS=10
# suricata-update should run daily from cron: warn when the rules are older
SURICATA_RULES_MAX_DAYS=7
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
BRIDGE_HTTPS_PORT=8443
BRIDGE_HTTP_PORT=8080
# The Bridge's host name: the login checks send it as the Host header
BRIDGE_HOST="bridge.empire"
# The one thing plain HTTP serves to the LAN (the Cast announcement the speakers fetch) and the
# one auth endpoint the audit calls
BRIDGE_ANNOUNCE_PATH="/cast-announce.mp3"
BRIDGE_AUTH_STATUS_PATH="/auth/status"
CERT_WARN_DAYS=30
# Tailnet devices that are switched off on purpose, comma separated, named as in the
# offline warning (the live Pi's: stormtrooper). One that is offline is reported as
# expected, not as a warning.
TAILNET_EXPECTED_OFFLINE="stormtrooper"
# DS_AUDIT_TAILNET_IGNORE replaces that list for one run; set to nothing, every
# offline device warns
TAILNET_IGNORE="${DS_AUDIT_TAILNET_IGNORE-${TAILNET_EXPECTED_OFFLINE}}"
# Newest part of eve.json that is scanned for alerts (bytes)
EVE_TAIL_BYTES=16777216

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
down = [t for t in targets if t.get("health") != "up"]
jobs = sorted({t.get("labels", {}).get("job", "?") for t in down})
print(len(targets), len(down), ",".join(jobs))
'

# Tailnet state (stdin: tailscale status --json; argument 1: the device names
# that are expected to be offline, comma separated). Prints three lines: whether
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
offline = []
expected = []
for peer in (status.get("Peer") or {}).values():
    name = peer.get("HostName") or peer.get("DNSName") or "?"
    if peer.get("Online") is not False:
        continue
    if name.lower() in expected_names:
        expected.append(name)
    else:
        offline.append("%s (%s)" % (name, peer.get("OS") or "?"))
print("yes" if (status.get("Self") or {}).get("ExitNodeOption") else "no")
print(", ".join(sorted(offline)))
print(", ".join(sorted(expected)))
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
               Alertmanager, ntfy), the Fing agent and the Bridge
  --no-color   Plain output (always plain when not run in a terminal)
  -h, --help   Show this help

It changes nothing on the Pi.
Exit status: 0 all checks passed, 1 warnings, 2 failures.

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

# The PIDs of the processes that run the Bridge, into BRIDGE_PIDS: a Python
# interpreter started on ${BRIDGE_DIR}/app.py, by absolute path or from the
# Bridge's own directory (how its crontab entry starts it). A shell wrapper
# around it does not count. Returns 1 when ps is missing.
find_bridge_pids() {
    local ps_out pid comm args word script dir bridge_app
    local -a words
    BRIDGE_PIDS=()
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
        if [[ "${script}" != /* ]]; then
            # A relative script path is relative to the process's directory
            dir=$(readlink "/proc/${pid}/cwd" 2>/dev/null) || continue
            script="${dir}/${script}"
        fi
        script=$(readlink -m "${script}" 2>/dev/null) || continue
        if [[ "${script}" == "${bridge_app}" ]]; then
            BRIDGE_PIDS+=("${pid}")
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
check_vitals() {
    local temp_raw temp_c throttled value pct total avail load cores df_out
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

    if have vcgencmd; then
        throttled=$(vcgencmd get_throttled 2>/dev/null) || throttled=""
        value="${throttled#throttled=}"
        if [[ "${value}" == "0x0" ]]; then
            pass "No under-voltage or throttling since boot"
        elif [[ "${value}" =~ ^0x[0-9a-fA-F]+$ ]]; then
            warn "Throttling or under-voltage flags are set (${value})"
            fix "Check the power supply and the cooling (vcgencmd get_throttled)"
        fi
    fi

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
# container $1 (Pi-hole v6: pihole-FTL --config, /var/log/pihole/FTL.log)
check_pihole_details() {
    local name="$1" state rc mtime now days today closed
    state=$(timeout 20 docker exec "${name}" pihole-FTL --config dns.blocking.active 2>/dev/null) || state=""
    state="${state//[[:space:]]/}"
    case "${state}" in
        true) pass "Pi-hole blocking is enabled" ;;
        false)
            warn "Pi-hole blocking is switched off - nothing is being blocked"
            fix "docker exec ${name} pihole enable"
            ;;
        *) note "Could not read whether Pi-hole blocking is enabled" ;;
    esac

    rc=0
    timeout 20 docker exec "${name}" test -s "${PIHOLE_GRAVITY_DB}" >/dev/null 2>&1 || rc=$?
    case "${rc}" in
        0)
            mtime=$(timeout 20 docker exec "${name}" stat -c %Y "${PIHOLE_GRAVITY_DB}" 2>/dev/null) || mtime=""
            if [[ "${mtime}" =~ ^[0-9]+$ ]]; then
                now=$(date +%s)
                days=$(((now - mtime) / 86400))
                if ((days > GRAVITY_MAX_DAYS)); then
                    warn "Pi-hole's gravity database is ${days} days old - Pi-hole rebuilds it weekly"
                    fix "docker exec ${name} pihole -g"
                else
                    pass "Pi-hole's gravity database is ${days} days old"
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
        warn "Pi-hole FTL logged ${closed} \"Connection prematurely closed\" lines today (the target is ${FTL_CLOSED_WARN})"
        fix "docker exec ${name} grep 'Connection prematurely closed' ${PIHOLE_FTL_LOG}"
    else
        pass "Pi-hole FTL logged no \"Connection prematurely closed\" lines today"
    fi
}

check_monitoring() {
    local code body summary targets down names
    section "Prometheus, Grafana and the node exporter"
    code=$(http_code "http://127.0.0.1:${PROMETHEUS_PORT}/-/ready")
    if [[ "${code}" == "200" ]]; then
        pass "Prometheus is ready (port ${PROMETHEUS_PORT})"
        if have python3; then
            body=$(http_body "http://127.0.0.1:${PROMETHEUS_PORT}/api/v1/targets?state=active")
            summary=$(python3 -c "${PROM_TARGETS_PY}" <<<"${body}" 2>/dev/null) || summary=""
            if [[ -n "${summary}" ]]; then
                read -r targets down names <<<"${summary}"
                if [[ "${down}" == "0" ]]; then
                    pass "All ${targets} Prometheus targets are up"
                else
                    fail "${down} of ${targets} Prometheus targets are down (jobs: ${names//,/, })"
                    fix "Open http://<pi>:${PROMETHEUS_PORT}/targets to see which and why"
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
    local out rc last value tcp_conns answer ad_re logs log_lines bindings
    section "Unbound"
    check_container unbound "Unbound" || return 0

    out=$(timeout 20 docker exec "${C_NAME}" unbound-checkconf "${UNBOUND_CONF}" 2>&1)
    rc=$?
    if [[ "${rc}" -eq 0 ]]; then
        pass "Unbound configuration is valid (unbound-checkconf)"
    else
        last="${out##*$'\n'}"
        fail "Unbound configuration is not valid: ${last}"
        fix "Edit ~/internet-monitoring/unbound/unbound.conf (see unbound/ROLLBACK.txt), then run unbound-checkconf again"
    fi

    value=$(timeout 20 docker exec "${C_NAME}" unbound-checkconf -o tcp-idle-timeout "${UNBOUND_CONF}" 2>/dev/null) || value=""
    value="${value//[[:space:]]/}"
    if [[ "${value}" =~ ^[0-9]+$ ]]; then
        if ((value < 1000)); then
            warn "Unbound tcp-idle-timeout is ${value} - the unit is milliseconds, so this is under one second (the tuned value is 120000, 2 minutes)"
            fix "Set tcp-idle-timeout: 120000 in ~/internet-monitoring/unbound/unbound.conf (see unbound/ROLLBACK.txt)"
        else
            pass "Unbound tcp-idle-timeout is ${value} ms ($((value / 1000)) s)"
        fi
    else
        note "Could not read Unbound's tcp-idle-timeout"
    fi

    tcp_conns=$(timeout 20 docker exec "${C_NAME}" unbound-checkconf -o incoming-num-tcp "${UNBOUND_CONF}" 2>/dev/null) || tcp_conns=""
    tcp_conns="${tcp_conns//[[:space:]]/}"
    if [[ "${tcp_conns}" =~ ^[0-9]+$ ]]; then
        if ((tcp_conns < 100)); then
            warn "Unbound incoming-num-tcp is ${tcp_conns} (the tuned value is 100)"
            fix "Set incoming-num-tcp: 100 in ~/internet-monitoring/unbound/unbound.conf (see unbound/ROLLBACK.txt)"
        else
            pass "Unbound incoming-num-tcp is ${tcp_conns}"
        fi
    fi

    # Unbound publishes no host port: only containers on its Docker network (Pi-hole) can reach
    # it, so it is asked from inside its own container, as its healthcheck does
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

    bindings=$(published_bindings "${C_NAME}")
    case "$(bindings_scope "${bindings}")" in
        none) pass "Unbound publishes no port - only Pi-hole, on the same Docker network, can reach it" ;;
        loopback) note "Unbound is published on ${bindings//$'\n'/, } - harmless, but the live Pi publishes nothing" ;;
        *)
            warn "Unbound is published on ${bindings//$'\n'/, } - other hosts can query it; the live Pi publishes nothing"
            fix "Remove the ports: lines of the unbound service in ~/internet-monitoring/docker-compose.yml, then docker compose up -d unbound"
            ;;
    esac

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

check_suricata() {
    local rules summary total high medium low mtime now days
    section "Suricata"
    check_container suricata "Suricata" || return 0

    rules=$(timeout 20 docker exec "${C_NAME}" sh -c "test -s ${SURICATA_RULES} && grep -c '^alert ' ${SURICATA_RULES}" 2>/dev/null) || true
    if [[ "${rules}" =~ ^[0-9]+$ && "${rules}" -gt 0 ]]; then
        pass "Suricata has ${rules} rules loaded"
        # The rules only change when suricata-update runs (a daily cron job on the live Pi)
        mtime=$(timeout 20 docker exec "${C_NAME}" stat -c %Y "${SURICATA_RULES}" 2>/dev/null) || mtime=""
        if [[ "${mtime}" =~ ^[0-9]+$ ]]; then
            now=$(date +%s)
            days=$(((now - mtime) / 86400))
            if ((days > SURICATA_RULES_MAX_DAYS)); then
                warn "Suricata's rules are ${days} days old - nothing updates them unless suricata-update runs from cron"
                fix "cd ~/internet-monitoring && docker compose exec -T suricata suricata-update (reloads them too); schedule it daily: docs/pi/README.md, Suricata upkeep"
            else
                pass "Suricata's rules were updated ${days} days ago"
            fi
        fi
    else
        warn "Suricata has no rules loaded - it runs without detections"
        fix "cd ~/internet-monitoring && docker compose run --rm --no-deps suricata suricata-update, then docker compose restart suricata"
    fi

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
        warn "Suricata raised ${total} alerts in the last 24 hours: ${high} high, ${medium} medium, ${low} low"
        fix "docker exec ${C_NAME} tail -n 200 ${SURICATA_EVE} (look for \"severity\":1)"
    else
        pass "Suricata raised ${total} alerts in the last 24 hours: ${high} high, ${medium} medium, ${low} low"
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
    if [[ "${enrolled}" == "true" && "${can_enroll}" == "false" ]]; then
        pass "The Bridge has a passkey enrolled and enrollment is closed (${BRIDGE_AUTH_STATUS_PATH} via ${addr})"
    elif [[ -z "${enrolled}" || -z "${can_enroll}" ]]; then
        warn "Could not read the Bridge's login state from ${BRIDGE_AUTH_STATUS_PATH} via ${addr} - a closed enrollment was not confirmed"
        fix "curl -sk -H 'Host: ${BRIDGE_HOST}' ${base}${BRIDGE_AUTH_STATUS_PATH} (expect enrolled true, can_enroll false)"
    else
        warn "The Bridge's login is not in its expected state (${BRIDGE_AUTH_STATUS_PATH} via ${addr}: enrolled ${enrolled}, can_enroll ${can_enroll}, expected true and false)"
        fix "curl -sk -H 'Host: ${BRIDGE_HOST}' ${base}${BRIDGE_AUTH_STATUS_PATH} (enrollment should be closed once a passkey is enrolled)"
    fi
}

check_bridge() {
    local code http_status cert_pem enddate end_epoch end_date now days mode ufw_out pid_list lan_addr login_addr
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

    # Exactly one copy: the watchdog starts a new one when none runs, and a second one cannot bind the port
    if find_bridge_pids; then
        case "${#BRIDGE_PIDS[@]}" in
            0)
                if [[ "${code}" == "000" ]]; then
                    note "No Bridge process is running (looked for python on ${BRIDGE_DIR}/app.py)"
                else
                    warn "The Bridge answers, but no Python process running ${BRIDGE_DIR}/app.py was found - it may be started another way"
                fi
                ;;
            1) pass "Exactly one Bridge process is running (PID ${BRIDGE_PIDS[0]})" ;;
            *)
                pid_list=$(
                    IFS=,
                    printf '%s' "${BRIDGE_PIDS[*]}"
                )
                warn "${#BRIDGE_PIDS[@]} copies of the Bridge are running (PIDs ${BRIDGE_PIDS[*]}) - there must be exactly 1"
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

    if have ufw && have sudo; then
        ufw_out=$(sudo -n ufw status 2>/dev/null) || ufw_out=""
        if [[ "${ufw_out}" == *"Status: active"* ]]; then
            if grep -qE "(^|[[:space:]])${BRIDGE_HTTPS_PORT}(/tcp)?[[:space:]].*ALLOW" <<<"${ufw_out}"; then
                pass "UFW allows the Bridge port ${BRIDGE_HTTPS_PORT}"
            else
                warn "UFW is active but has no allow rule for the Bridge port ${BRIDGE_HTTPS_PORT}"
                fix "Re-add the rule you use, for example: sudo ufw allow from <your LAN> to any port ${BRIDGE_HTTPS_PORT} proto tcp"
            fi
        fi
    fi
}

#===============================================================================
# Tailscale and OS updates
#===============================================================================
check_tailscale() {
    local status_json summary exit_node offline expected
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
    summary=$(python3 -c "${TAILNET_PY}" "${TAILNET_IGNORE}" <<<"${status_json}" 2>/dev/null) || summary=""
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
        apt_out=$(apt list --upgradable 2>/dev/null) || apt_out=""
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
        scope="security services, Fing agent and Bridge"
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
    if [[ "${SECURITY_ONLY}" != "true" ]]; then
        check_tailscale
        check_os_updates
    fi

    print_verdict
}

# Run only when executed, so the functions can be sourced by tests
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
    exit $?
fi
