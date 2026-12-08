# ntopng (Community Edition) for the Death Star Pi - built locally, never pulled.
#
# The image is built from three ntop .debs that must sit next to this file:
#   ntopng_<version>_arm64.deb  ndpi_<version>_arm64.deb  ntopng-data_<version>_all.deb
# setup.sh and update.sh fetch the pinned versions from ntop's trixie_pi
# repository (lib/security_stack.sh, ds_ntopng_fetch_debs). Keep exactly one
# version of each file in this folder.
#
# ntop builds its packages per Debian release. The Pi runs Debian 13 (trixie),
# so the base image is trixie and the packages are the trixie_pi arm64 builds.
FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive

COPY ntopng_*_arm64.deb ndpi_*_arm64.deb ntopng-data_*_all.deb /tmp/debs/

# ntop's install notes for Debian 13 ask for the "contrib" component
RUN set -eux; \
    for pkg in ntopng ndpi ntopng-data; do \
        count="$(find /tmp/debs -name "${pkg}_*.deb" | wc -l)"; \
        if [ "${count}" -ne 1 ]; then \
            echo "expected exactly one ${pkg}_*.deb in the build context, found ${count}" >&2; \
            exit 1; \
        fi; \
    done; \
    if [ -f /etc/apt/sources.list.d/debian.sources ]; then \
        sed -i 's/^Components: main$/Components: main contrib/' /etc/apt/sources.list.d/debian.sources; \
    fi; \
    apt-get update; \
    apt-get install -y --no-install-recommends /tmp/debs/*.deb redis-server ca-certificates; \
    rm -rf /var/lib/apt/lists/* /tmp/debs

COPY entrypoint.sh /entrypoint.sh
RUN chmod 0755 /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
# docker-compose.yml overrides this; it matches the compose command (Redis
# runs inside the container on 6379, so there is no -r flag)
CMD ["-i", "eth0", "-w", "127.0.0.1:3000", "-d", "/var/lib/ntopng", "--dont-change-user"]
