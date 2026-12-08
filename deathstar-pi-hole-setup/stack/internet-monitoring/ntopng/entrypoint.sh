#!/bin/bash
# ntopng container entrypoint.
#
# ntopng keeps its settings and users in Redis, so the container runs a private
# Redis next to it: 127.0.0.1:6380 on the host network (a port that cannot
# clash with a Redis on the Pi). Redis is started before ntopng and stopped
# after it, so its data is saved on a normal container stop.
#
# All arguments are passed to ntopng unchanged (see the compose command).

set -euo pipefail

readonly REDIS_PORT="${NTOPNG_REDIS_PORT:-6380}"
readonly REDIS_DIR="/var/lib/redis"
readonly NTOPNG_DIR="/var/lib/ntopng"

# The ntopng package normally creates this user; ntopng drops privileges to it
if ! id ntopng >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin ntopng
fi

mkdir -p "${REDIS_DIR}" "${NTOPNG_DIR}" /var/log/ntopng
ntopng_uid="$(id -u ntopng)"
ntopng_gid="$(id -g ntopng)"
chown redis:redis "${REDIS_DIR}"
chown "${ntopng_uid}:${ntopng_gid}" "${NTOPNG_DIR}" /var/log/ntopng

setpriv --reuid=redis --regid=redis --init-groups \
    redis-server --bind 127.0.0.1 --port "${REDIS_PORT}" --dir "${REDIS_DIR}" \
    --daemonize no --appendonly yes &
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
