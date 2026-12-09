#!/bin/bash
# ntopng container entrypoint.
#
# ntopng keeps its settings and users - including the admin password - in
# Redis, so the container runs a private Redis next to it, the way the live Pi
# does: on Redis' default port 6379 (which is why the compose command has no -r
# flag), with its snapshot in /var/lib/ntopng/dump.rdb on the ntopng_data
# volume. Keep both. A Redis on another port or in another directory starts
# empty and resets the admin password and every setting.
#
# On top of "start Redis, start ntopng" this script
#   * waits until Redis answers before ntopng starts,
#   * hands the container's stop signal to ntopng and stops Redis after it, so
#     Redis saves its data on a normal stop,
#   * runs Redis as the unprivileged redis user. Redis binds to 127.0.0.1 only;
#     the container shares the Pi's network, and nothing else needs it.
# It does not turn on append-only mode: with an existing dump.rdb but no append
# file, Redis would start empty. All arguments go to ntopng unchanged (see the
# compose command, which keeps --dont-change-user as on the live Pi).
#
# How a Pi gets this file. lib/security_stack.sh copies it to
# ~/internet-monitoring/ntopng/ only when it is missing and never overwrites
# one that is there, and the image has the file baked in at build time. So a Pi
# that already runs ntopng (the live Pi) keeps its own entrypoint, and this one
# cannot reach it by itself. To adopt it on purpose - the data stays compatible,
# same port and same dump.rdb:
#   cd ~/internet-monitoring
#   cp ntopng/entrypoint.sh ntopng/entrypoint.sh.bak
#   cp <this repo>/stack/internet-monitoring/ntopng/entrypoint.sh ntopng/entrypoint.sh
#   docker compose build ntopng && docker compose up -d ntopng
# To go back, restore the .bak file and run the same two commands. Otherwise
# leave the live arrangement alone: it works.

set -euo pipefail

readonly NTOPNG_DIR="/var/lib/ntopng"
# ntopng finds Redis on 6379 by itself; another port also needs a matching
# "-r 127.0.0.1:<port>" in the compose command
readonly REDIS_PORT="${NTOPNG_REDIS_PORT:-6379}"

# The ntopng package normally creates this user; ntopng drops privileges to it
# unless it is started with --dont-change-user
if ! id ntopng >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin ntopng
fi

mkdir -p "${NTOPNG_DIR}" /var/log/ntopng
ntopng_uid="$(id -u ntopng)"
ntopng_gid="$(id -g ntopng)"
chown "${ntopng_uid}:${ntopng_gid}" /var/log/ntopng

# Redis writes its snapshot next to the data ntopng keeps in this folder. Only
# the folder itself and an existing dump.rdb change owner: no recursive chown,
# so data a root-run ntopng wrote earlier (the live volume) is left as it is.
# The folder stays writable for ntopng's own user and for root.
chown "${ntopng_uid}:redis" "${NTOPNG_DIR}"
chmod 0775 "${NTOPNG_DIR}"
if [[ -f "${NTOPNG_DIR}/dump.rdb" ]]; then
    chown redis:redis "${NTOPNG_DIR}/dump.rdb"
fi

setpriv --reuid=redis --regid=redis --init-groups \
    redis-server --bind 127.0.0.1 --port "${REDIS_PORT}" --dir "${NTOPNG_DIR}" \
    --daemonize no &
redis_pid=$!

redis_ready=0
for ((attempt = 0; attempt < 30; attempt++)); do
    if redis-cli -h 127.0.0.1 -p "${REDIS_PORT}" ping >/dev/null 2>&1; then
        redis_ready=1
        break
    fi
    sleep 1
done
if [[ "${redis_ready}" -ne 1 ]]; then
    echo "entrypoint: Redis did not answer on 127.0.0.1:${REDIS_PORT}" >&2
    kill -TERM "${redis_pid}" 2>/dev/null || true
    exit 1
fi

ntopng "$@" &
ntopng_pid=$!

# As PID 1 this shell gets the container's stop signal; hand it to ntopng
trap 'kill -TERM "${ntopng_pid}" 2>/dev/null || true' TERM INT

# wait returns early when a trapped signal arrives, so loop until ntopng is gone
status=0
while kill -0 "${ntopng_pid}" 2>/dev/null; do
    if wait "${ntopng_pid}"; then
        status=0
    else
        status=$?
    fi
done

kill -TERM "${redis_pid}" 2>/dev/null || true
wait "${redis_pid}" 2>/dev/null || true
exit "${status}"
