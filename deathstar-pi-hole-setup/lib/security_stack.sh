#!/bin/bash
#===============================================================================
# File: security_stack.sh
# Project: Death Star Pi-hole Setup
# Description: Installs, updates and validates the five security services that
#              run next to the internet-pi monitoring stack. Every function is
#              safe to run any number of times.
#
#              Unbound       Recursive DNS resolver (DNSSEC), port 5335, the
#                            upstream for Pi-hole
#              Suricata      Network IDS (detection only), host network
#              ntopng        Traffic analysis, built locally (never pulled)
#              Alertmanager  Alert routing, Prometheus -> ntfy
#              ntfy          Push notifications, topic deathstar-alerts
#
#              How it fits in:
#                - The internet-pi playbook owns ~/internet-monitoring/
#                  docker-compose.yml and rewrites it on every run, so these
#                  services are never added to that file. The ones the base
#                  file lacks are rendered into docker-compose.override.yml,
#                  which Compose merges automatically. A service the base file
#                  already defines (the existing Pi) is never touched.
#                - Config files (unbound.conf, alertmanager.yml, ...) are only
#                  created when missing; an existing file is never overwritten.
#                - ntopng has no registry image. Its Dockerfile and the three
#                  ntop .deb packages live in ~/internet-monitoring/ntopng and
#                  the image is built on the Pi: ntopng-arm64:7.1.
#
#              Should be sourced by other scripts (setup.sh, update.sh).
#              Uses print_* helpers when the caller has them.
#
# Target Environment:
#   OS: Raspberry Pi OS aarch64 (Debian 13 "trixie")
#   Host: Raspberry Pi 5 Model B Rev 1.1
#   Shell: bash
#   Dependencies: docker compose, curl, awk, sed, grep
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# Pipelines in command substitutions are intentional and guarded
# shellcheck disable=SC2312
# Literal ${VAR} placeholders in single quotes are intentional throughout
# shellcheck disable=SC2016

if ! declare -F ds_monitoring_dir >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    source "$(dirname "${BASH_SOURCE[0]}")/stack_hardening.sh"
fi

#-------------------------------------------------------------------------------
# Constants
#-------------------------------------------------------------------------------
DS_SECURITY_SERVICES=(unbound suricata ntopng alertmanager ntfy)

# Files shipped in stack/internet-monitoring/ and copied to ~/internet-monitoring/
# when missing (path:mode:service). A file is installed only when the compose
# override defines its service, because only then does this repo's template
# mount it. Where the Pi's own docker-compose.yml already defines the service
# (the live Pi) the file would sit there unused - or, in a directory the service
# mounts whole, change what the service reads at its next restart.
#
# Existing files are never overwritten. That includes ntopng/entrypoint.sh: it
# is baked into the image at build time, so a Pi that already has its own
# (the live Pi) keeps it, and the shipped one reaches such a Pi only if you copy
# it over yourself and rebuild (see the header of ntopng/entrypoint.sh).
DS_SECURITY_ASSETS=(
    "unbound/unbound.conf:644:unbound"
    "unbound/ROLLBACK.txt:644:unbound"
    "alertmanager/alertmanager.yml:644:alertmanager"
    "ntfy/server.yml:644:ntfy"
    "ntopng/Dockerfile:644:ntopng"
    "ntopng/entrypoint.sh:755:ntopng"
)

# ntopng is built locally from these three ntop packages (Debian 13 / arm64
# builds from ntop's trixie_pi repository). Nightly builds rotate out of that
# repository, so a pinned version can disappear: see ds_ntopng_fetch_debs.
DS_NTOP_APT_BASE="${DS_NTOP_APT_BASE:-https://packages.ntop.org/apt/trixie_pi}"
DS_NTOPNG_DEB_VERSION="${DS_NTOPNG_DEB_VERSION:-7.1.261204-30306}"
DS_NDPI_DEB_VERSION="${DS_NDPI_DEB_VERSION:-6.1.0-6222}"
DS_NTOPNG_DATA_DEB_VERSION="${DS_NTOPNG_DATA_DEB_VERSION:-7.1.261204}"
DS_NTOPNG_IMAGE="ntopng-arm64:7.1"

DS_FING_CONTAINER="${DS_FING_CONTAINER:-FingAgent}"
DS_FING_IMAGE="${DS_FING_IMAGE:-fing/fing-agent:latest}"

# Container name of the Unbound service (Compose project "internet-monitoring")
DS_UNBOUND_CONTAINER="${DS_UNBOUND_CONTAINER:-internet-monitoring-unbound-1}"

# Host port ntfy is published on. ntfy has no login, so the compose template
# binds it to the Pi's tailnet address, never to all interfaces: the address is
# NTFY_BIND_ADDRESS in ~/internet-monitoring/.env (see ds_security_ensure_ntfy_env;
# the template's own default is the live Pi's tailnet address, 100.115.237.31).
DS_NTFY_PORT=8085

# The Bridge is a separate app this repo does not manage. Its UI is HTTPS only,
# on DS_BRIDGE_PORT. Its plain HTTP port, DS_BRIDGE_HTTP_PORT, serves the LAN
# only the Cast announcement MP3 (/cast-announce.mp3) that the speakers fetch;
# the UI and the APIs answer 403 there to anything but localhost. The UFW rules
# for both ports must survive the UFW reset in setup.sh, which keeps the ones
# that exist and never creates one.
DS_BRIDGE_PORT="${DS_BRIDGE_PORT:-8443}"
DS_BRIDGE_HTTP_PORT="${DS_BRIDGE_HTTP_PORT:-8080}"

# First line of the override file this library writes. A file without it was
# written by someone else and is never modified or removed.
DS_OVERRIDE_MARKER="# Generated by deathstar-pi-hole-setup (lib/security_stack.sh) - do not edit"

# Problems collected by ds_security_deploy / ds_update_monitoring_stack
DS_SECURITY_PROBLEMS=()

# Services _dss_up_services could not start, even one at a time
DS_SECURITY_START_FAILED=()

# Set by ds_update_monitoring_stack: true when the Unbound container was replaced
DS_UNBOUND_RECREATED=false

# Set by ds_update_fing_agent: true when a newer image was pulled than the
# one the (manually started) Fing container runs. Read by update.sh.
DS_FING_STALE=false

#-------------------------------------------------------------------------------
# Paths
#-------------------------------------------------------------------------------
# The default asset directory is worked out here, when the library is sourced.
# update.sh sources it through a relative path (./update.sh gives "./lib/...")
# and then changes directory, so resolving BASH_SOURCE inside a function later
# would look in the wrong place and find no assets and no template.
DS_SECURITY_DEFAULT_ASSETS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/stack/internet-monitoring"

ds_security_assets_dir() {
    echo "${DS_STACK_ASSETS_DIR:-${DS_SECURITY_DEFAULT_ASSETS_DIR}}"
}
ds_security_override_file() { echo "$(ds_monitoring_dir)/docker-compose.override.yml"; }

# Run docker compose inside the monitoring project directory
_dss_compose() {
    (cd "$(ds_monitoring_dir)" && _dsh_docker compose "$@")
}

# The problems collected in DS_SECURITY_PROBLEMS as one readable line
ds_security_problems_text() {
    local out="" item
    for item in "${DS_SECURITY_PROBLEMS[@]+"${DS_SECURITY_PROBLEMS[@]}"}"; do
        out+="${out:+; }${item}"
    done
    printf '%s' "${out}"
}

#-------------------------------------------------------------------------------
# Compose project introspection
#-------------------------------------------------------------------------------

# Services defined by the base docker-compose.yml alone (override ignored)
ds_monitoring_base_services() {
    local dir base
    dir="$(ds_monitoring_dir)"
    base="${dir}/docker-compose.yml"
    [[ -f "${base}" ]] || return 1
    if (cd "${dir}" && _dsh_docker compose -f docker-compose.yml config --services 2>/dev/null); then
        return 0
    fi
    # Compose could not render the file (daemon down, missing env_file, ...):
    # read the service names straight from it
    awk '
        /^services:/ { in_services = 1; next }
        /^[^ #]/     { in_services = 0 }
        in_services && /^  [A-Za-z0-9_.-]+:/ { name = $1; sub(/:.*/, "", name); print name }
    ' "${base}"
}

# Services of the whole project (base file plus override)
ds_monitoring_services() {
    local dir
    dir="$(ds_monitoring_dir)"
    [[ -f "${dir}/docker-compose.yml" ]] || return 1
    (cd "${dir}" && _dsh_docker compose config --services 2>/dev/null)
}

ds_monitoring_has_service() {
    ds_monitoring_services | grep -qx "$1"
}

# Services that have a build: section. These are built on the Pi and must
# never be pulled. Reads the normalised output of "docker compose config".
ds_monitoring_buildable_services() {
    local dir
    dir="$(ds_monitoring_dir)"
    (cd "${dir}" && _dsh_docker compose config 2>/dev/null) | awk '
        /^services:/ { in_services = 1; next }
        /^[^ ]/      { in_services = 0 }
        in_services && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { svc = $1; sub(/:$/, "", svc); next }
        in_services && /^    build:/ && svc != ""        { print svc }
    '
}

#===============================================================================
# Config files
#===============================================================================

#-------------------------------------------------------------------------------
# Function: ds_security_install_assets
# Copies the shipped config files to ~/internet-monitoring/ when they are
# missing, for the services this repo's template defines (see
# DS_SECURITY_ASSETS). Existing files are never overwritten (the live Pi's own
# copies win); files that differ from the shipped version are listed once.
#-------------------------------------------------------------------------------
ds_security_install_assets() {
    local src_dir dst_dir entry rel mode svc
    local -a differing=() base_services=()
    src_dir="$(ds_security_assets_dir)"
    dst_dir="$(ds_monitoring_dir)"

    if [[ ! -d "${src_dir}" ]]; then
        _dsh_err "Security stack files not found: ${src_dir}"
        return 1
    fi
    mapfile -t base_services < <(ds_monitoring_base_services)

    for entry in "${DS_SECURITY_ASSETS[@]}"; do
        IFS=: read -r rel mode svc <<<"${entry}"
        if [[ ! -f "${src_dir}/${rel}" ]]; then
            _dsh_err "Missing ${src_dir}/${rel}"
            return 1
        fi
        # The Pi's own docker-compose.yml defines this service, so the file
        # would not be used by it
        if printf '%s\n' "${base_services[@]+"${base_services[@]}"}" | grep -qx "${svc}"; then
            continue
        fi
        if [[ ! -e "${dst_dir}/${rel}" ]]; then
            mkdir -p "${dst_dir}/$(dirname "${rel}")" || return 1
            install -m "${mode}" "${src_dir}/${rel}" "${dst_dir}/${rel}" || return 1
            _dsh_ok "Installed ${dst_dir}/${rel}"
        elif ! cmp -s "${src_dir}/${rel}" "${dst_dir}/${rel}"; then
            differing+=("${rel}")
        fi
    done

    if [[ ${#differing[@]} -gt 0 ]]; then
        _dsh_info "Kept your existing ${differing[*]} (they differ from the copies in ${src_dir}; compare with: diff ${dst_dir}/<file> ${src_dir}/<file>)"
    fi
    return 0
}

#===============================================================================
# docker-compose.override.yml
#===============================================================================

#-------------------------------------------------------------------------------
# Function: ds_security_render_override <out-file> <service>...
# Writes the template's definitions of the given services, plus the volumes
# they own (named <service>_*) and the networks block.
#-------------------------------------------------------------------------------
ds_security_render_override() {
    local out="$1"
    shift
    local template
    template="$(ds_security_assets_dir)/docker-compose.security.yml"
    if [[ ! -f "${template}" ]]; then
        _dsh_err "Compose template not found: ${template}"
        return 1
    fi

    {
        echo "${DS_OVERRIDE_MARKER}"
        echo "# Security services that the base docker-compose.yml does not define: $*"
        echo "# Compose merges this file automatically. setup.sh and update.sh re-create it;"
        echo "# edit ~/Repo/deathstar-pi-hole-setup/stack/internet-monitoring/docker-compose.security.yml instead."
        echo
        awk -v wanted="$*" '
            BEGIN {
                n = split(wanted, names, " ")
                for (i = 1; i <= n; i++) want[names[i]] = 1
                section = ""; keep = 0; pending = ""; volumes_header = 0
            }
            /^[A-Za-z_][A-Za-z0-9_-]*:/ {
                section = $1; sub(/:.*/, "", section)
                keep = 0; pending = ""
                if (section == "networks" || section == "services") print
                next
            }
            section == "services" {
                if ($0 ~ /^  #/) { pending = pending $0 "\n"; next }
                if ($0 ~ /^  [A-Za-z0-9_.-]+:/) {
                    name = $1; sub(/:.*/, "", name)
                    keep = (name in want)
                    if (keep) { printf "%s", pending; print }
                    pending = ""
                    next
                }
                pending = ""
                if (keep) print
                next
            }
            section == "volumes" {
                if ($0 ~ /^  [A-Za-z0-9_.-]+:/) {
                    name = $1; sub(/:.*/, "", name)
                    for (s in want) {
                        if (index(name, s "_") == 1) {
                            if (!volumes_header) { print "volumes:"; volumes_header = 1 }
                            print
                            break
                        }
                    }
                }
                next
            }
            section == "networks" { print }
        ' "${template}"
    } > "${out}"
}

# Interface Suricata and ntopng listen on: the one holding the default route
ds_security_capture_iface() {
    local iface
    iface=$(ip -o -4 route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
    echo "${iface:-eth0}"
}

# True when <dir>/.env gives VAR a value. The exit status of ds_env_read cannot
# tell: it also succeeds, printing nothing, for a variable that is missing from
# an .env that exists - and on a fresh install .env already exists by the time
# the second of these settings is written.
_dss_env_is_set() {
    local value
    value="$(ds_env_read "$1" "$2" || true)"
    [[ -n "${value}" ]]
}

# Store DS_CAPTURE_IFACE in ~/internet-monitoring/.env unless it is already set
ds_security_ensure_capture_env() {
    local dir iface
    dir="$(ds_monitoring_dir)"
    _dss_env_is_set "${dir}" "DS_CAPTURE_IFACE" && return 0
    iface="$(ds_security_capture_iface)"
    ds_env_write "${dir}" "DS_CAPTURE_IFACE" "${iface}" || return 1
    _dsh_ok "Suricata and ntopng will watch ${iface} (change DS_CAPTURE_IFACE in ${dir}/.env to use another interface)"
}

# The Pi's tailnet IPv4 address; nothing when Tailscale is missing or not connected
ds_security_tailnet_ip() {
    local addr=""
    command -v tailscale >/dev/null 2>&1 || return 0
    addr=$(tailscale ip -4 2>/dev/null | head -n 1) || addr=""
    if [[ -z "${addr}" ]] && command -v sudo >/dev/null 2>&1; then
        addr=$(sudo -n tailscale ip -4 2>/dev/null | head -n 1) || addr=""
    fi
    if [[ "${addr}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf '%s' "${addr}"
    fi
    return 0
}

# Store NTFY_BIND_ADDRESS in ~/internet-monitoring/.env unless it is already
# set: the Pi's tailnet address, or loopback when there is none. ntfy has no
# login, so it is never published on all interfaces unless you choose that.
ds_security_ensure_ntfy_env() {
    local dir addr
    dir="$(ds_monitoring_dir)"
    _dss_env_is_set "${dir}" "NTFY_BIND_ADDRESS" && return 0
    addr="$(ds_security_tailnet_ip)"
    if [[ -z "${addr}" ]]; then
        addr="127.0.0.1"
        _dsh_warn "No Tailscale address found - ntfy is published on 127.0.0.1 only, so phones cannot subscribe yet"
        _dsh_fix "When Tailscale is up, set NTFY_BIND_ADDRESS to the Pi's tailnet address (tailscale ip -4) in ${dir}/.env, then: cd ${dir} && docker compose up -d ntfy"
    fi
    ds_env_write "${dir}" "NTFY_BIND_ADDRESS" "${addr}" || return 1
    _dsh_ok "ntfy will be published on ${addr}:${DS_NTFY_PORT} only (change NTFY_BIND_ADDRESS in ${dir}/.env to use another address)"
}

# Create the folders Suricata's bind mounts (./suricata/etc, lib, log) use, so
# they belong to the user instead of being created by the Docker daemon as
# root. Suricata's image fills an empty ./suricata/etc with its default
# configuration on its first start.
ds_security_ensure_suricata_dirs() {
    local dir
    dir="$(ds_monitoring_dir)"
    mkdir -p "${dir}/suricata/etc" "${dir}/suricata/lib" "${dir}/suricata/log"
}

#-------------------------------------------------------------------------------
# Function: ds_security_ensure_override
# Makes docker-compose.override.yml define exactly the security services the
# base file lacks. Does nothing on a Pi whose base file already has all five.
#-------------------------------------------------------------------------------
ds_security_ensure_override() {
    local dir base override tmp svc
    local -a base_services=() missing=()
    dir="$(ds_monitoring_dir)"
    base="${dir}/docker-compose.yml"
    override="$(ds_security_override_file)"

    [[ -f "${base}" ]] || return 0

    if [[ -f "${override}" ]] && ! grep -qF "${DS_OVERRIDE_MARKER}" "${override}"; then
        _dsh_warn "${override} was not created by this setup - leaving it alone (the security services must be defined there or in docker-compose.yml)"
        return 0
    fi

    mapfile -t base_services < <(ds_monitoring_base_services)
    if [[ ${#base_services[@]} -eq 0 ]]; then
        _dsh_err "Could not read the services in ${base} - not changing the security services"
        return 1
    fi

    for svc in "${DS_SECURITY_SERVICES[@]}"; do
        if ! printf '%s\n' "${base_services[@]}" | grep -qx "${svc}"; then
            missing+=("${svc}")
        fi
    done

    if [[ ${#missing[@]} -eq 0 ]]; then
        if [[ -f "${override}" ]]; then
            rm -f "${override}"
            _dsh_info "Removed the generated ${override}: docker-compose.yml now defines all five security services"
        fi
        return 0
    fi

    printf '%s\n' "${missing[@]}" | grep -qxE 'suricata|ntopng' && { ds_security_ensure_capture_env || return 1; }
    printf '%s\n' "${missing[@]}" | grep -qx ntfy && { ds_security_ensure_ntfy_env || return 1; }
    printf '%s\n' "${missing[@]}" | grep -qx suricata && { ds_security_ensure_suricata_dirs || return 1; }

    tmp=$(mktemp) || return 1
    if ! ds_security_render_override "${tmp}" "${missing[@]}"; then
        rm -f "${tmp}"
        return 1
    fi
    if ! (cd "${dir}" && _dsh_docker compose -f docker-compose.yml -f "${tmp}" config -q) >/dev/null 2>&1; then
        rm -f "${tmp}"
        _dsh_err "Docker Compose rejected the security services override - ${override} not changed"
        _dsh_fix "Check: cd ${dir} && docker compose config"
        return 1
    fi

    if [[ -f "${override}" ]] && cmp -s "${tmp}" "${override}"; then
        rm -f "${tmp}"
        return 0
    fi
    install -m 644 "${tmp}" "${override}" || { rm -f "${tmp}"; return 1; }
    rm -f "${tmp}"
    _dsh_ok "Security services defined in ${override}: ${missing[*]}"
    return 0
}

# The playbook runs docker compose with "build: never", which cannot start a
# service whose image has not been built yet, so it runs without the override.
ds_security_override_pause() {
    local override
    override="$(ds_security_override_file)"
    [[ -f "${override}" ]] || return 0
    grep -qF "${DS_OVERRIDE_MARKER}" "${override}" || return 0
    mv -f "${override}" "${override}.paused"
}

# Undo ds_security_override_pause, then re-check the override in case the
# playbook changed what the base file defines. Does nothing when nothing was
# paused: on a first install the override is created by ds_security_deploy,
# after the ntopng image exists.
ds_security_override_resume() {
    local override
    override="$(ds_security_override_file)"
    [[ -f "${override}.paused" ]] || return 0
    if [[ -f "${override}" ]]; then
        rm -f "${override}.paused"
    else
        mv -f "${override}.paused" "${override}"
    fi
    ds_security_ensure_override
}

#===============================================================================
# ntopng (built locally)
#===============================================================================

# One line per package: <package>|<file name>|<repository folder>
ds_ntopng_deb_list() {
    printf '%s\n' \
        "ntopng|ntopng_${DS_NTOPNG_DEB_VERSION}_arm64.deb|arm64" \
        "ndpi|ndpi_${DS_NDPI_DEB_VERSION}_arm64.deb|arm64" \
        "ntopng-data|ntopng-data_${DS_NTOPNG_DATA_DEB_VERSION}_all.deb|all"
}

# URLs to try for one file, best first. Architecture-independent packages are
# published in all/; the arm64 folder is the fallback.
ds_ntopng_deb_urls() {
    local file="$1"
    local folder="$2"
    echo "${DS_NTOP_APT_BASE}/${folder}/${file}"
    if [[ "${folder}" == "all" ]]; then
        echo "${DS_NTOP_APT_BASE}/arm64/${file}"
    fi
    return 0
}

# Returns 0 when <file> is a Debian package with the expected name and
# architecture (always 0 where dpkg-deb is not installed)
_dss_deb_matches() {
    command -v dpkg-deb >/dev/null 2>&1 || return 0
    [[ "$(dpkg-deb --field "$1" Package 2>/dev/null)" == "$2" ]] &&
        [[ "$(dpkg-deb --field "$1" Architecture 2>/dev/null)" == "$3" ]]
}

_dss_download_deb() {
    local file="$1"
    local folder="$2"
    local dest="$3"
    local url part="${3}.part"
    while IFS= read -r url; do
        if curl -fsSL --retry 2 --connect-timeout 15 --max-time 900 -o "${part}" "${url}" 2>/dev/null; then
            mv -f "${part}" "${dest}"
            return 0
        fi
        rm -f "${part}"
    done < <(ds_ntopng_deb_urls "${file}" "${folder}")
    return 1
}

#-------------------------------------------------------------------------------
# Function: ds_ntopng_fetch_debs
# Makes sure ~/internet-monitoring/ntopng holds exactly one ntopng, ndpi and
# ntopng-data package for the image build. An existing file is kept. A missing
# one comes from the repo's stack folder if it ships the .deb, otherwise it is
# downloaded from ntop's trixie_pi repository at the pinned version.
#-------------------------------------------------------------------------------
ds_ntopng_fetch_debs() {
    local src_dir dst_dir pkg file folder arch
    local -a existing=() shipped=()
    src_dir="$(ds_security_assets_dir)/ntopng"
    dst_dir="$(ds_monitoring_dir)/ntopng"
    mkdir -p "${dst_dir}" || return 1

    while IFS='|' read -r pkg file folder; do
        arch="arm64"
        [[ "${folder}" == "all" ]] && arch="all"

        mapfile -t existing < <(compgen -G "${dst_dir}/${pkg}_*_${arch}.deb")
        if [[ ${#existing[@]} -gt 1 ]]; then
            _dsh_err "Found ${#existing[@]} versions of ${pkg} in ${dst_dir} - the ntopng build needs exactly one"
            _dsh_fix "Keep the version you want and delete the others: ls ${dst_dir}/${pkg}_*"
            return 1
        fi
        if [[ ${#existing[@]} -eq 1 ]]; then
            if ! _dss_deb_matches "${existing[0]}" "${pkg}" "${arch}"; then
                _dsh_err "${existing[0]} is not a ${pkg} (${arch}) package"
                return 1
            fi
            continue
        fi

        mapfile -t shipped < <(compgen -G "${src_dir}/${pkg}_*_${arch}.deb")
        if [[ ${#shipped[@]} -gt 1 ]]; then
            _dsh_err "Found ${#shipped[@]} versions of ${pkg} in ${src_dir} - keep exactly one"
            return 1
        fi
        if [[ ${#shipped[@]} -eq 1 ]]; then
            cp -p "${shipped[0]}" "${dst_dir}/" || return 1
            _dsh_ok "Copied ${shipped[0]##*/} from the repo"
            continue
        fi

        _dsh_info "Downloading ${file} from ${DS_NTOP_APT_BASE}..."
        if ! _dss_download_deb "${file}" "${folder}" "${dst_dir}/${file}"; then
            _dsh_err "Could not download ${file} from ${DS_NTOP_APT_BASE}/${folder}/"
            _dsh_fix "ntop's nightly builds rotate out of its repository. Put the three .deb files"
            _dsh_fix "(ntopng, ndpi, ntopng-data) in ${dst_dir}/ - for example copied from a working Pi - and run this again"
            _dsh_fix "Or set DS_NTOPNG_DEB_VERSION and DS_NDPI_DEB_VERSION to versions listed in ${DS_NTOP_APT_BASE}/arm64/Packages,"
            _dsh_fix "and DS_NTOPNG_DATA_DEB_VERSION to one listed in ${DS_NTOP_APT_BASE}/all/Packages (ntopng-data is architecture independent)"
            return 1
        fi
        if ! _dss_deb_matches "${dst_dir}/${file}" "${pkg}" "${arch}"; then
            rm -f "${dst_dir}/${file}"
            _dsh_err "${file} downloaded from ${DS_NTOP_APT_BASE} is not a ${pkg} (${arch}) package"
            return 1
        fi
        _dsh_ok "Downloaded ${file}"
    done < <(ds_ntopng_deb_list)
    return 0
}

ds_ntopng_image_exists() {
    _dsh_docker image inspect "${DS_NTOPNG_IMAGE}" >/dev/null 2>&1
}

# Function: ds_ntopng_build
# Builds ntopng from ~/internet-monitoring/ntopng. The ntopng image is never
# pulled: it exists only on this Pi.
ds_ntopng_build() {
    _dsh_info "Building ${DS_NTOPNG_IMAGE} locally (there is no registry image to pull)..."
    if _dss_compose build ntopng; then
        _dsh_ok "Built ${DS_NTOPNG_IMAGE}"
        return 0
    fi
    _dsh_err "Building ntopng failed - check the output above"
    return 1
}

# Fetch the packages and build the image when it does not exist yet
ds_ntopng_ensure_image() {
    if ds_ntopng_image_exists; then
        _dsh_ok "ntopng image ${DS_NTOPNG_IMAGE} is already built"
        return 0
    fi
    ds_ntopng_fetch_debs || return 1
    ds_ntopng_build
}

#===============================================================================
# Suricata rules
#===============================================================================

#-------------------------------------------------------------------------------
# Function: ds_suricata_ensure_rules
# Loads the Emerging Threats Open rule set when Suricata has none. Does nothing
# when the rules exist, so it is safe on a Pi that already runs Suricata.
#-------------------------------------------------------------------------------
ds_suricata_ensure_rules() {
    local cid out
    ds_monitoring_has_service suricata || return 0

    cid=$(_dss_compose ps -q suricata 2>/dev/null | head -n 1)
    if [[ -n "${cid}" ]] && _dsh_docker exec "${cid}" test -s /var/lib/suricata/rules/suricata.rules >/dev/null 2>&1; then
        return 0
    fi

    _dsh_info "Loading the Suricata rule set (Emerging Threats Open) - needs internet access..."
    if out=$(_dss_compose run --rm --no-deps -T suricata sh -c 'test -s /var/lib/suricata/rules/suricata.rules || suricata-update' 2>&1); then
        _dsh_ok "Suricata rules are loaded"
        # A container that was already running only reads rules at start
        if [[ -n "${cid}" ]]; then
            _dsh_docker restart "${cid}" >/dev/null 2>&1 || true
        fi
        return 0
    fi
    printf '%s\n' "${out}" | tail -n 3 | while IFS= read -r line; do _dsh_warn "   ${line}"; done
    _dsh_warn "Could not load the Suricata rules - Suricata runs without detections until they are loaded"
    _dsh_fix "cd $(ds_monitoring_dir) && docker compose run --rm --no-deps suricata suricata-update"
    return 1
}

#===============================================================================
# Prometheus -> Alertmanager
#===============================================================================

# Validate the config Prometheus would load, using the Prometheus image
_dss_prometheus_check() {
    _dss_compose run --rm --no-deps -T --entrypoint promtool prometheus check config /etc/prometheus/prometheus.yml >/dev/null 2>&1
}

#-------------------------------------------------------------------------------
# Function: ds_prometheus_wire_alerting
# Points Prometheus at Alertmanager (alerting: block) and scrapes Alertmanager.
# internet-pi renders prometheus.yml without either, and rewrites the file on
# every playbook run, so this runs after each one. Adds only what is missing,
# validates with promtool and restores a backup if the result is rejected.
#-------------------------------------------------------------------------------
ds_prometheus_wire_alerting() {
    local dir cfg tmp backup need_alerting=1 need_job=1
    dir="$(ds_monitoring_dir)"
    cfg="${dir}/prometheus/prometheus.yml"
    [[ -f "${cfg}" ]] || return 0
    ds_monitoring_has_service alertmanager || return 0

    grep -qE '^alerting:' "${cfg}" && need_alerting=0
    grep -qE "job_name:[[:space:]]*['\"]?alertmanager['\"]?[[:space:]]*\$" "${cfg}" && need_job=0
    if [[ "${need_alerting}" -eq 0 && "${need_job}" -eq 0 ]]; then
        return 0
    fi

    tmp=$(mktemp) || return 1
    awk -v need_alerting="${need_alerting}" -v need_job="${need_job}" '
        function emit_job() {
            print "  - job_name: \047alertmanager\047"
            print "    static_configs:"
            print "      - targets: [\047alertmanager:9093\047]"
        }
        /^scrape_configs:/ {
            if (need_alerting == 1) {
                print "alerting:"
                print "  alertmanagers:"
                print "    - static_configs:"
                print "        - targets: [\047alertmanager:9093\047]"
                print ""
            }
            in_scrape = 1
            print
            next
        }
        in_scrape && /^[A-Za-z_]/ {
            if (need_job == 1 && !job_done) { emit_job(); job_done = 1 }
            in_scrape = 0
        }
        { print }
        END { if (in_scrape && need_job == 1 && !job_done) emit_job() }
    ' "${cfg}" > "${tmp}"

    if cmp -s "${tmp}" "${cfg}"; then
        rm -f "${tmp}"
        _dsh_warn "${cfg} has no scrape_configs: section - could not connect Prometheus to Alertmanager"
        return 1
    fi

    backup="${cfg}.bak.$(date +%Y%m%d-%H%M%S)"
    cp -p "${cfg}" "${backup}" || { rm -f "${tmp}"; return 1; }
    cat "${tmp}" > "${cfg}"     # keep the original owner and mode
    rm -f "${tmp}"

    if ! _dss_prometheus_check; then
        cp -p "${backup}" "${cfg}"
        _dsh_err "promtool rejected the Alertmanager settings - original ${cfg} restored"
        return 1
    fi

    # The whole prometheus/ folder is mounted, so a reload is enough
    if [[ -n "$(_dss_compose ps -q prometheus 2>/dev/null | head -n 1)" ]]; then
        _dss_compose kill -s HUP prometheus >/dev/null 2>&1 || true
    fi
    _dsh_ok "Prometheus now sends alerts to Alertmanager (backup: ${backup})"
    return 0
}

#===============================================================================
# Unbound
#===============================================================================

# Runs inside the Unbound image. The trust-anchor file the config names does
# not exist in a throw-away container, and unbound-anchor exits 1 when it
# creates it, hence the semicolons. The last line reports unbound-checkconf's
# exit status, so a container that could not start is told apart from a config
# that failed the check.
DS_UNBOUND_CHECK_SCRIPT='mkdir -p /opt/unbound/etc/unbound/var;'
DS_UNBOUND_CHECK_SCRIPT+=' unbound-anchor -a /opt/unbound/etc/unbound/var/root.key;'
DS_UNBOUND_CHECK_SCRIPT+=' unbound-checkconf /opt/unbound/etc/unbound/unbound.conf; echo "checkconf-exit=$?"'

# Best effort on a machine without the container: everything the container
# supplies (user, chroot, paths) is removed, the rest of the file is checked.
_dss_unbound_checkconf_host() {
    local conf="$1"
    local tmp out rc
    if ! command -v unbound-checkconf >/dev/null 2>&1; then
        _dsh_warn "Cannot validate ${conf}: no Unbound container available and unbound-checkconf is not installed"
        return 2
    fi
    tmp=$(mktemp -d) || return 2
    grep -v -E '^[[:space:]]*(username|chroot|directory|auto-trust-anchor-file|root-hints|pidfile|logfile)[[:space:]]*:' "${conf}" > "${tmp}/unbound.conf"
    out=$(unbound-checkconf "${tmp}/unbound.conf" 2>&1)
    rc=$?
    rm -rf "${tmp}"
    if [[ "${rc}" -eq 0 ]]; then
        _dsh_ok "unbound-checkconf: ${conf} is valid"
        return 0
    fi
    printf '%s\n' "${out}" | tail -n 3 | while IFS= read -r line; do _dsh_err "   ${line}"; done
    _dsh_err "${conf} is not valid"
    return 1
}

#-------------------------------------------------------------------------------
# Function: ds_unbound_checkconf
# Validates ~/internet-monitoring/unbound/unbound.conf before Unbound is
# (re)started. The check runs in a throw-away container of the service's own
# image with the same mounts, so it tests exactly what a recreate would load.
# The running container cannot be used for it: where the config is a single-file
# mount (a Pi set up from this repo) it keeps pointing at the old file after an
# editor replaces it; the live Pi mounts the whole unbound/ folder instead.
# Returns 0 valid, 1 invalid, 2 not checked.
#-------------------------------------------------------------------------------
ds_unbound_checkconf() {
    local dir conf out status
    dir="$(ds_monitoring_dir)"
    conf="${dir}/unbound/unbound.conf"
    if [[ ! -f "${conf}" ]]; then
        _dsh_err "Unbound config not found: ${conf}"
        return 1
    fi

    if ds_monitoring_has_service unbound; then
        out=$(_dss_compose run --rm --no-deps -T --entrypoint sh unbound -c "${DS_UNBOUND_CHECK_SCRIPT}" 2>&1 || true)
        status=$(sed -n 's/^checkconf-exit=\([0-9][0-9]*\)$/\1/p' <<<"${out}" | tail -n 1)
        # unbound-checkconf exits 0 (valid) or 1 (errors). Anything else, such
        # as 126/127, means the tool could not run in the container.
        if [[ "${status}" == "0" ]]; then
            _dsh_ok "unbound-checkconf: ${conf} is valid"
            return 0
        elif [[ "${status}" == "1" ]]; then
            grep -v '^checkconf-exit=' <<<"${out}" | tail -n 3 | while IFS= read -r line; do _dsh_err "   ${line}"; done
            _dsh_err "${conf} is not valid - Unbound will not be restarted with it"
            return 1
        fi
        _dsh_warn "Could not run unbound-checkconf in the Unbound image; trying this host"
    fi
    _dss_unbound_checkconf_host "${conf}"
}

# Returns 0 when unbound.conf was modified after the running Unbound container
# started, i.e. when the container may still run an older config. Compose
# cannot see that: it compares images and definitions, not the contents of a
# mounted file. Returns 1 when Unbound is not running or the file is not newer,
# so an update that changed nothing never recreates Unbound (and so never leaves
# Pi-hole with a stale address for it). A config put back with an old
# modification time (cp -p, rsync -t) is not noticed: recreate Unbound by hand.
_dss_unbound_config_is_newer() {
    local cid conf started started_epoch conf_epoch
    conf="$(ds_monitoring_dir)/unbound/unbound.conf"
    cid=$(_dss_compose ps -q unbound 2>/dev/null | head -n 1)
    [[ -n "${cid}" && -f "${conf}" ]] || return 1
    started=$(_dsh_docker inspect --format '{{.State.StartedAt}}' "${cid}" 2>/dev/null) || return 1
    started_epoch=$(date -d "${started}" +%s 2>/dev/null) || return 1
    conf_epoch=$(stat -c %Y "${conf}" 2>/dev/null) || return 1
    [[ "${conf_epoch}" -gt "${started_epoch}" ]]
}

#===============================================================================
# Starting and waiting
#===============================================================================

# Wait until a service's container is healthy (or running, when it has no
# healthcheck). Optional $2: seconds to wait (default 90).
ds_security_wait_healthy() {
    local svc="$1"
    local wait_seconds="${2:-90}"
    local waited=0 cid state
    while true; do
        cid=$(_dss_compose ps -q "${svc}" 2>/dev/null | head -n 1)
        if [[ -n "${cid}" ]]; then
            state=$(_dsh_docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${cid}" 2>/dev/null || true)
            if [[ "${state}" == "healthy" || "${state}" == "running" ]]; then
                return 0
            fi
        fi
        [[ "${waited}" -ge "${wait_seconds}" ]] && return 1
        sleep 5
        waited=$((waited + 5))
    done
}

# Pi-hole's DNS upstreams. Returns 0 if one uses port 5335 (Unbound), 1 if not,
# 2 if Pi-hole's setting cannot be read.
ds_pihole_upstream_uses_unbound() {
    local upstreams
    upstreams=$(_dsh_docker exec pihole pihole-FTL --config dns.upstreams 2>/dev/null) || return 2
    [[ -n "${upstreams}" ]] || return 2
    [[ "${upstreams}" == *"5335"* ]]
}

# The "address:port" ntfy is published on, read from its container (empty when
# it is not running or publishes nothing)
ds_security_ntfy_binding() {
    local cid
    cid=$(_dss_compose ps -q ntfy 2>/dev/null | head -n 1)
    [[ -n "${cid}" ]] || return 0
    _dsh_docker port "${cid}" 80/tcp 2>/dev/null | head -n 1
}

# http://address:port that ntfy answers on, for the access URLs the scripts
# print. $1 is the host name to show when ntfy is published on every interface.
# Nothing when it is not running or publishes no port.
ds_security_ntfy_url() {
    local binding host
    binding="$(ds_security_ntfy_binding)"
    [[ -n "${binding}" ]] || return 0
    host="${binding%:*}"
    case "${host}" in
        0.0.0.0 | "[::]" | "::") host="${1:-localhost}" ;;
        *) ;;
    esac
    printf 'http://%s:%s' "${host}" "${binding##*:}"
}

# Who can reach ntfy, for the lines that print its URL. It has no login, so a
# port published on every interface is called out instead of being described as
# bound to one address (an empty binding means ntfy is not published yet).
ds_security_ntfy_exposure() {
    local binding
    binding="$(ds_security_ntfy_binding)"
    case "${binding%:*}" in
        "") printf 'no login' ;;
        0.0.0.0 | "[::]" | "::") printf 'no login - published on EVERY interface, bind it to the tailnet address' ;;
        *) printf 'no login - published on this address only' ;;
    esac
}

# True when a cron job (the user's crontab, /etc/cron.d, /etc/cron.daily) or a
# logrotate rule matches the extended regular expression $1. The live Pi keeps
# Suricata current this way (suricata-update at 04:00, eve.json rotation at
# 04:30); a fresh install has neither, so ds_security_next_steps says so.
_dss_scheduled() {
    local pattern="$1" crontab_text
    crontab_text="$(crontab -l 2>/dev/null || true)"
    if grep -Eq "^[^#]*(${pattern})" <<<"${crontab_text}"; then
        return 0
    fi
    grep -Erqs "^[^#]*(${pattern})" /etc/cron.d /etc/cron.daily /etc/logrotate.d 2>/dev/null
}

# What to do by hand after the install (Pi-hole's DNS is never changed for you)
ds_security_next_steps() {
    local rc=0 ntfy_url dir
    dir="$(ds_monitoring_dir)"
    ds_pihole_upstream_uses_unbound || rc=$?
    if [[ "${rc}" -eq 1 ]]; then
        _dsh_warn "Pi-hole is not using Unbound yet (its upstreams: $(_dsh_docker exec pihole pihole-FTL --config dns.upstreams 2>/dev/null))"
        _dsh_fix "Check that Unbound answers (it publishes no port, so ask it inside its container): docker exec ${DS_UNBOUND_CONTAINER} drill -p 5335 @127.0.0.1 cloudflare.com"
        _dsh_fix "Then switch Pi-hole over: docker exec pihole pihole-FTL --config dns.upstreams '[\"unbound#5335\"]'"
        _dsh_fix "Pi-hole looks up the name 'unbound' when it starts - run 'docker restart pihole' after Unbound is recreated"
    fi
    _dsh_info "ntopng listens on 127.0.0.1:3000 only - from your computer run 'ssh -L 3000:127.0.0.1:3000 <user>@<pi>', open http://127.0.0.1:3000 and set the admin password at first login"
    ntfy_url="$(ds_security_ntfy_url "<pi>")"
    if [[ -n "${ntfy_url}" ]]; then
        _dsh_info "ntfy: subscribe to topic deathstar-alerts at ${ntfy_url}/deathstar-alerts ($(ds_security_ntfy_exposure))"
    else
        _dsh_info "ntfy is not published yet - once it runs, subscribe to topic deathstar-alerts on the Pi's tailnet address, port ${DS_NTFY_PORT}"
    fi
    if ! _dss_scheduled 'suricata-update'; then
        _dsh_warn "Suricata loads its rules once - no cron job runs suricata-update, so they go stale (the live Pi updates them daily at 04:00)"
        _dsh_fix "Add it with 'crontab -e' (suricata-update reloads the rules itself): 0 4 * * * cd ${dir} && docker compose exec -T suricata suricata-update"
    fi
    if ! _dss_scheduled 'suricata-log-rotate|eve\.json'; then
        _dsh_warn "Nothing rotates ${dir}/suricata/log/eve.json, so it grows without limit (the live Pi rotates it daily at 04:30)"
        _dsh_fix "Add a logrotate rule - the steps are in docs/pi/README.md, section 'Suricata upkeep'"
    fi
    if ! command -v crontab >/dev/null 2>&1; then
        _dsh_fix "The 'crontab' command is missing - install cron first: sudo apt install cron"
    fi
}

# After an update that replaced the Unbound container. Pi-hole looks up the
# address of its upstream only when it starts, so one that points at Unbound
# by name can be left with a stale address. Returns 0 when it printed advice,
# 1 when there is nothing to do.
ds_unbound_recreated_hint() {
    local rc=0
    [[ "${DS_UNBOUND_RECREATED}" == "true" ]] || return 1
    ds_pihole_upstream_uses_unbound || rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    _dsh_warn "Unbound was recreated and Pi-hole uses it as its upstream - Pi-hole only looks up Unbound's address when it starts"
    _dsh_fix "If DNS stops answering run 'docker restart pihole' (a name such as unbound#5335 is looked up again at start); an upstream set by IP address has to be changed to Unbound's new address"
    return 0
}

#===============================================================================
# Install (setup.sh)
#===============================================================================

#-------------------------------------------------------------------------------
# Function: ds_security_deploy
# Brings the five security services up. Idempotent: existing config files,
# images and containers are left as they are. One failing service does not stop
# the others. Fills DS_SECURITY_PROBLEMS; returns 1 if there were any.
#-------------------------------------------------------------------------------
ds_security_deploy() {
    local dir svc skip_unbound=false skip_ntopng=false
    local -a up_services=()
    dir="$(ds_monitoring_dir)"
    DS_SECURITY_PROBLEMS=()

    if [[ ! -f "${dir}/docker-compose.yml" ]]; then
        _dsh_warn "No ${dir}/docker-compose.yml - the monitoring stack must be installed first"
        DS_SECURITY_PROBLEMS+=("monitoring stack not installed")
        return 1
    fi

    _dsh_info "🛡️  Setting up the security services: Unbound, Suricata, ntopng, Alertmanager, ntfy..."
    if ! ds_security_install_assets; then
        DS_SECURITY_PROBLEMS+=("config files")
        return 1
    fi
    if ! ds_security_ensure_override; then
        DS_SECURITY_PROBLEMS+=("compose override")
        return 1
    fi

    if ds_monitoring_has_service unbound && ! ds_unbound_checkconf; then
        skip_unbound=true
        DS_SECURITY_PROBLEMS+=("unbound config")
    fi
    if ds_monitoring_has_service ntopng && ! ds_ntopng_ensure_image; then
        skip_ntopng=true
        DS_SECURITY_PROBLEMS+=("ntopng image")
    fi
    ds_suricata_ensure_rules || DS_SECURITY_PROBLEMS+=("suricata rules")

    for svc in "${DS_SECURITY_SERVICES[@]}"; do
        [[ "${svc}" == "unbound" && "${skip_unbound}" == "true" ]] && continue
        [[ "${svc}" == "ntopng" && "${skip_ntopng}" == "true" ]] && continue
        if ds_monitoring_has_service "${svc}"; then
            up_services+=("${svc}")
        fi
    done

    if [[ ${#up_services[@]} -gt 0 ]]; then
        _dsh_info "Starting: ${up_services[*]}"
        _dss_up_services --no-recreate "${up_services[@]}" || true
        for svc in unbound ntopng alertmanager ntfy; do
            [[ " ${up_services[*]} " == *" ${svc} "* ]] || continue
            # A service that could not be started has nothing to wait for
            [[ " ${DS_SECURITY_START_FAILED[*]-} " == *" ${svc} "* ]] && continue
            if ! ds_security_wait_healthy "${svc}" 90; then
                DS_SECURITY_PROBLEMS+=("${svc} not healthy")
                _dsh_warn "${svc} is not healthy yet - check: cd ${dir} && docker compose logs ${svc}"
            fi
        done
    fi

    ds_prometheus_wire_alerting || DS_SECURITY_PROBLEMS+=("prometheus alerting")

    if [[ ${#DS_SECURITY_PROBLEMS[@]} -eq 0 ]]; then
        _dsh_ok "Security services are installed"
        return 0
    fi
    return 1
}

#===============================================================================
# Update (update.sh)
#===============================================================================

# Start the given services; if the whole start fails, retry one by one so a
# single broken service (an image that cannot be pulled, an address that cannot
# be bound) cannot stop the others. A first argument of --no-recreate leaves
# containers that already exist alone (the install uses it; the update does not).
# The services that still would not start are left in DS_SECURITY_START_FAILED
# and in DS_SECURITY_PROBLEMS.
_dss_up_services() {
    local svc
    local -a flags=(-d --no-build)
    DS_SECURITY_START_FAILED=()
    if [[ "${1-}" == "--no-recreate" ]]; then
        flags+=(--no-recreate)
        shift
    fi
    # "up" without a service name would start every service, including one the
    # caller left out on purpose
    [[ $# -gt 0 ]] || return 0
    if _dss_compose up "${flags[@]}" "$@"; then
        return 0
    fi
    _dsh_warn "Starting the stack failed - retrying one service at a time"
    for svc in "$@"; do
        if ! _dss_compose up "${flags[@]}" --no-deps "${svc}"; then
            DS_SECURITY_START_FAILED+=("${svc}")
        fi
    done
    if [[ ${#DS_SECURITY_START_FAILED[@]} -gt 0 ]]; then
        DS_SECURITY_PROBLEMS+=("could not start: ${DS_SECURITY_START_FAILED[*]}")
        _dsh_err "Could not start: ${DS_SECURITY_START_FAILED[*]}"
        _dsh_fix "See why: cd $(ds_monitoring_dir) && docker compose up -d ${DS_SECURITY_START_FAILED[*]}"
        return 1
    fi
    return 0
}

#-------------------------------------------------------------------------------
# Function: ds_update_monitoring_stack
# Updates every service of ~/internet-monitoring. Services with a build:
# section (ntopng) are built locally and never pulled; the others are pulled
# one at a time. A failed build or pull never stops the rest, the stack is
# always started, and Unbound is only restarted with a config that passes
# unbound-checkconf - and is recreated when that config changed, so an edit is
# applied rather than only checked. Fills DS_SECURITY_PROBLEMS; returns 1 if
# there were any.
#-------------------------------------------------------------------------------
ds_update_monitoring_stack() {
    local dir svc out skip_unbound=false unbound_before unbound_after
    local -a services=() buildable=() to_pull=() to_start=()
    dir="$(ds_monitoring_dir)"
    DS_SECURITY_PROBLEMS=()
    DS_UNBOUND_RECREATED=false

    if [[ ! -f "${dir}/docker-compose.yml" ]]; then
        _dsh_warn "No ${dir}/docker-compose.yml - nothing to update"
        return 1
    fi

    unbound_before=$(_dss_compose ps -q unbound 2>/dev/null | head -n 1)
    ds_security_install_assets || DS_SECURITY_PROBLEMS+=("config files")
    ds_security_ensure_override || DS_SECURITY_PROBLEMS+=("compose override")

    mapfile -t services < <(ds_monitoring_services)
    mapfile -t buildable < <(ds_monitoring_buildable_services)
    if [[ ${#services[@]} -eq 0 ]]; then
        _dsh_err "Docker Compose could not read ${dir}/docker-compose.yml"
        DS_SECURITY_PROBLEMS+=("compose file")
        return 1
    fi

    for svc in "${buildable[@]}"; do
        if [[ "${svc}" == "ntopng" ]] && ! ds_ntopng_fetch_debs; then
            DS_SECURITY_PROBLEMS+=("ntopng packages")
            continue
        fi
        _dsh_info "Building ${svc} locally (it is never pulled)..."
        if ! _dss_compose build --pull "${svc}"; then
            DS_SECURITY_PROBLEMS+=("build ${svc}")
            _dsh_err "Building ${svc} failed - the running ${svc} container is left as it is"
        fi
    done

    for svc in "${services[@]}"; do
        printf '%s\n' "${buildable[@]}" | grep -qx "${svc}" || to_pull+=("${svc}")
    done
    _dsh_info "Pulling images: ${to_pull[*]}"
    for svc in "${to_pull[@]}"; do
        if ! out=$(_dss_compose pull --quiet "${svc}" 2>&1); then
            printf '%s\n' "${out}" | tail -n 2 | while IFS= read -r line; do _dsh_warn "   ${line}"; done
            DS_SECURITY_PROBLEMS+=("pull ${svc}")
            _dsh_warn "Could not pull ${svc} - keeping the image it has"
        fi
    done

    if printf '%s\n' "${services[@]}" | grep -qx unbound && ! ds_unbound_checkconf; then
        skip_unbound=true
        DS_SECURITY_PROBLEMS+=("unbound config invalid")
        _dsh_warn "Unbound was NOT restarted; fix ${dir}/unbound/unbound.conf (see unbound/ROLLBACK.txt)"
    fi

    for svc in "${services[@]}"; do
        [[ "${svc}" == "unbound" && "${skip_unbound}" == "true" ]] && continue
        to_start+=("${svc}")
    done
    _dsh_info "Starting the stack with the updated images..."
    _dss_up_services "${to_start[@]}" || true
    # A plain "up" leaves a running Unbound alone while its image and Compose
    # definition are unchanged, so an edit to unbound.conf that passed the check
    # above would never be applied. Recreate Unbound on its own in that case
    # (recreate, not restart: unbound/ROLLBACK.txt explains why).
    if [[ "${skip_unbound}" != "true" ]] && printf '%s\n' "${services[@]}" | grep -qx unbound && _dss_unbound_config_is_newer; then
        _dsh_info "unbound.conf changed since Unbound started - recreating Unbound to apply it"
        if ! _dss_compose up -d --no-build --force-recreate --no-deps unbound; then
            DS_SECURITY_PROBLEMS+=("could not recreate unbound")
            _dsh_err "Could not recreate Unbound - check: cd ${dir} && docker compose logs unbound"
        elif ! ds_security_wait_healthy unbound 90; then
            DS_SECURITY_PROBLEMS+=("unbound not healthy with the new config")
            _dsh_err "Unbound is not healthy with the edited ${dir}/unbound/unbound.conf"
            _dsh_fix "Put the previous config back, then: cd ${dir} && docker compose up -d --force-recreate unbound (see ${dir}/unbound/ROLLBACK.txt)"
        fi
    fi
    unbound_after=$(_dss_compose ps -q unbound 2>/dev/null | head -n 1)
    if [[ -n "${unbound_before}" && "${unbound_before}" != "${unbound_after}" ]]; then
        DS_UNBOUND_RECREATED=true
    fi

    ds_prometheus_wire_alerting || DS_SECURITY_PROBLEMS+=("prometheus alerting")

    if [[ ${#DS_SECURITY_PROBLEMS[@]} -eq 0 ]]; then
        _dsh_ok "Monitoring stack updated"
        return 0
    fi
    _dsh_warn "Monitoring stack updated with problems: $(ds_security_problems_text)"
    return 1
}

#-------------------------------------------------------------------------------
# Function: ds_update_pihole_gravity
# Refreshes Pi-hole's blocklists (pihole -g) in the running container.
#-------------------------------------------------------------------------------
ds_update_pihole_gravity() {
    local out
    if ! _dsh_docker ps --format '{{.Names}}' 2>/dev/null | grep -qx pihole; then
        _dsh_info "Pi-hole container is not running - skipping gravity"
        return 0
    fi
    _dsh_info "Updating Pi-hole's blocklists (gravity)..."
    if out=$(_dsh_docker exec pihole pihole -g 2>&1); then
        _dsh_ok "Pi-hole gravity updated"
        return 0
    fi
    printf '%s\n' "${out}" | tail -n 3 | while IFS= read -r line; do _dsh_warn "   ${line}"; done
    _dsh_warn "Pi-hole gravity update failed"
    return 1
}

#-------------------------------------------------------------------------------
# Function: ds_update_fing_agent
# Pulls the Fing agent image. The agent was started with docker run, outside
# any compose project, so it is not recreated for you: this reports when the
# container runs an older image than the one just pulled. Never prints the
# container's settings (they include the API key).
#-------------------------------------------------------------------------------
ds_update_fing_agent() {
    local running latest
    DS_FING_STALE=false
    if ! _dsh_docker inspect --format '{{.Name}}' "${DS_FING_CONTAINER}" >/dev/null 2>&1; then
        _dsh_info "No ${DS_FING_CONTAINER} container found - skipping the Fing agent"
        return 0
    fi
    _dsh_info "Pulling the Fing agent image (${DS_FING_IMAGE})..."
    if ! _dsh_docker pull --quiet "${DS_FING_IMAGE}" >/dev/null 2>&1; then
        _dsh_warn "Could not pull ${DS_FING_IMAGE} - keeping the image it has"
        return 1
    fi
    running=$(_dsh_docker inspect --format '{{.Image}}' "${DS_FING_CONTAINER}" 2>/dev/null)
    latest=$(_dsh_docker image inspect --format '{{.Id}}' "${DS_FING_IMAGE}" 2>/dev/null)
    if [[ -n "${running}" && "${running}" == "${latest}" ]]; then
        _dsh_ok "Fing agent is running the latest image"
        return 0
    fi
    # shellcheck disable=SC2034  # read by update.sh
    DS_FING_STALE=true
    _dsh_warn "A newer Fing agent image was pulled, but ${DS_FING_CONTAINER} still runs the old one"
    _dsh_fix "It was not started with Docker Compose, so recreate it yourself with the same options."
    _dsh_fix "Its settings may include secrets such as the API key - do not paste or share 'docker inspect ${DS_FING_CONTAINER}' output"
    return 0
}
