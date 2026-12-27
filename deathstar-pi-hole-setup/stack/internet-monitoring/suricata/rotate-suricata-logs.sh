#!/bin/bash
#===============================================================================
# File: rotate-suricata-logs.sh
# Project: Death Star Pi-hole Setup
# Description: Rotates Suricata's logs inside its container and keeps 28 gzipped
#              archives of each (a week at four rotations a day): eve.json,
#              fast.log, suricata.log and stats.log. (stats.log is the one that
#              reached 1.7 GB on the live Pi when nothing rotated it.) Run every
#              6 hours from cron: setup.sh and update.sh install a "30 */6 * * *"
#              job for it when you have none. eve.json grows by about 1.6 GB a
#              day on the live Pi, so it peaks near 400 MB between runs.
#
#              Per log: the file is renamed to <log>.<YYYYMMDD> (later runs the
#              same day: <log>.<YYYYMMDD-HHMMSS>); then Suricata is told to open
#              fresh files ("suricatasc -c reopen-log-files"); only then are the
#              renamed files compressed, because Suricata keeps writing to the
#              old file until it reopens. If Suricata does not confirm the
#              reopen, the names are put back and nothing is compressed or
#              deleted. A log that cannot be renamed is reported and the run
#              exits non-zero; the others are rotated. Archives beyond the newest
#              28 of each log are removed; only archives named
#              <log>.<YYYYMMDD>*.gz are ever touched.
#
#              Lives in <monitoring dir>/suricata/ (default
#              ~/internet-monitoring/suricata/) and finds the Compose project in
#              the directory above itself. Settings (environment):
#                DS_MONITORING_DIR     Compose project directory
#                DS_SURICATA_SERVICE   service name            (suricata)
#                DS_SURICATA_LOGS      logs to rotate, by name (the four above)
#                DS_SURICATA_KEEP      archives to keep per log (28)
#
# Target Environment:
#   OS: Raspberry Pi OS aarch64 (Debian 13 "trixie")
#   Dependencies: docker compose, the jasonish/suricata image (sh, gzip, suricatasc)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

set -u
# cron starts with a minimal PATH
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="${DS_MONITORING_DIR:-$(dirname "${SCRIPT_DIR}")}"
SERVICE="${DS_SURICATA_SERVICE:-suricata}"
LOGS="${DS_SURICATA_LOGS:-eve.json fast.log suricata.log stats.log}"
KEEP="${DS_SURICATA_KEEP:-28}"

if [[ ! -f "${PROJECT_DIR}/docker-compose.yml" ]]; then
    echo "rotate-suricata-logs: no docker-compose.yml in ${PROJECT_DIR} (set DS_MONITORING_DIR)" >&2
    exit 1
fi
if [[ ! "${KEEP}" =~ ^[0-9]+$ ]] || [[ "${KEEP}" -lt 1 ]]; then
    echo "rotate-suricata-logs: DS_SURICATA_KEEP must be a whole number of at least 1" >&2
    exit 1
fi
if [[ ! "${LOGS}" =~ ^[A-Za-z0-9._\ -]+$ ]]; then
    echo "rotate-suricata-logs: DS_SURICATA_LOGS may only hold plain file names" >&2
    exit 1
fi
cd "${PROJECT_DIR}" || exit 1

running="$(docker compose ps --status running --services 2>/dev/null || true)"
if ! grep -qx "${SERVICE}" <<<"${running}"; then
    echo "rotate-suricata-logs: ${SERVICE} is not running - nothing to rotate"
    exit 0
fi

# The steps run in one shell inside the container (the image has sh, gzip and
# suricatasc), so nothing needs root on the host. LOGS is a word list on purpose.
# shellcheck disable=SC2086
docker compose exec -T "${SERVICE}" sh -s -- "${KEEP}" ${LOGS} <<'IN_CONTAINER'
keep="$1"
shift
cd /var/log/suricata || exit 1
stamp=$(date +%Y%m%d)
moved=""
status=0
for log in "$@"; do
    [ -s "$log" ] || continue
    suffix="$stamp"
    # The date-only name is the day's first, so it sorts as the oldest of that day: once any archive of
    # today exists (the date-only one may already be pruned), the time goes into the name
    for old in "$log.$stamp" "$log.$stamp.gz" "$log.$stamp"-*; do
        if [ -e "$old" ]; then
            suffix=$(date +%Y%m%d-%H%M%S)
            break
        fi
    done
    # Two rotations in one second would pick the same name, and gzip -f would replace the first archive
    base="$suffix"
    n=1
    while [ -e "$log.$suffix" ] || [ -e "$log.$suffix.gz" ]; do
        suffix="$base-$n"
        n=$((n + 1))
    done
    if mv "$log" "$log.$suffix"; then
        moved="$moved $log.$suffix"
    else
        echo "rotate-suricata-logs: could not rename $log - it was not rotated and keeps growing" >&2
        status=1
    fi
done
if [ -z "$moved" ]; then
    [ "$status" -eq 0 ] && echo "rotate-suricata-logs: nothing to rotate"
    exit "$status"
fi

reply=$(suricatasc -c reopen-log-files 2>&1)
case "$reply" in
    *'"return"'*'"OK"'*) ;;
    *)
        for f in $moved; do
            mv "$f" "${f%.*}"
        done
        echo "rotate-suricata-logs: Suricata did not reopen its logs ($reply); the files were put back" >&2
        exit 1
        ;;
esac

for f in $moved; do
    if gzip -f "$f"; then
        echo "rotate-suricata-logs: rotated $f.gz"
    else
        echo "rotate-suricata-logs: could not compress $f" >&2
        status=1
    fi
done

for log in "$@"; do
    # A name with only a date is the first rotation of its day, so it sorts before that day's timed ones
    for f in "$log".[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]*.gz; do
        [ -e "$f" ] || continue
        key=${f#"$log".}
        key=${key%.gz}
        case $key in
            *-*) ;;
            *) key=$key-000000 ;;
        esac
        printf '%s %s\n' "$key" "$f"
    done | LC_ALL=C sort -r | tail -n +$((keep + 1)) |
        while read -r _ old; do
            rm -f -- "$old"
        done
done
exit $status
IN_CONTAINER
