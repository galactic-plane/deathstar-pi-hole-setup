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
#                  already defines (the existing Pi) is never rendered there;
#                  only lib/stack_hardening.sh moves such a definition forward,
#                  and only when it matches a known-old shape.
#                - Config files (unbound/custom.conf.d/deathstar.conf,
#                  alertmanager.yml, ...) are only
#                  created when missing; an existing file is never overwritten.
#                - ntopng has no registry image. Its Dockerfile and the three
#                  ntop .deb packages live in ~/internet-monitoring/ntopng and
#                  the image is built on the Pi: ntopng-arm64:7.1. An update
#                  rebuilds it only when those files, its build definition or
#                  the base image changed since the last build that refreshed
#                  the base image (~/internet-monitoring/ntopng.build-inputs).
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
# The image names (DS_*_IMAGE) come from stack_versions.sh, sourced below
# shellcheck disable=SC2154

if ! declare -F ds_stack_image >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    source "$(dirname "${BASH_SOURCE[0]}")/stack_versions.sh"
fi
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
# mounts whole, change what the service reads at its next restart. The one
# exception is Unbound's custom.conf.d/deathstar.conf: a base-defined Unbound
# that update.sh migrates to the new image mounts it, so
# ds_unbound_ensure_custom_config puts it in place first (still never over an
# existing file).
#
# Existing files are never overwritten. That includes ntopng/entrypoint.sh: it
# is baked into the image at build time, so a Pi that already has its own
# (the live Pi) keeps it, and the shipped one reaches such a Pi only if you copy
# it over yourself and rebuild (see the header of ntopng/entrypoint.sh).
DS_SECURITY_ASSETS=(
    "unbound/custom.conf.d/deathstar.conf:644:unbound"
    "unbound/ROLLBACK.txt:644:unbound"
    "alertmanager/alertmanager.yml:644:alertmanager"
    "ntfy/server.yml:644:ntfy"
    "ntopng/Dockerfile:644:ntopng"
    "ntopng/entrypoint.sh:755:ntopng"
)

# ntopng is built locally from these three ntop packages (Debian 13 / arm64
# builds from ntop's trixie_pi repository). Nightly builds rotate out of that
# repository, so a pinned version can disappear: see ds_ntopng_fetch_debs.
# The image name (DS_NTOPNG_IMAGE) and the other pinned images: stack_versions.sh
DS_NTOP_APT_BASE="${DS_NTOP_APT_BASE:-https://packages.ntop.org/apt/trixie_pi}"
DS_NTOPNG_DEB_VERSION="${DS_NTOPNG_DEB_VERSION:-7.1.261223-30841}"
DS_NDPI_DEB_VERSION="${DS_NDPI_DEB_VERSION:-6.1.0-6278}"
DS_NTOPNG_DATA_DEB_VERSION="${DS_NTOPNG_DATA_DEB_VERSION:-7.1.261223}"

DS_FING_CONTAINER="${DS_FING_CONTAINER:-FingAgent}"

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
# by something other than the verified swap (which restarts Pi-hole itself)
DS_UNBOUND_RECREATED=false

# Set by ds_unbound_migrate: what it did.
#   none             nothing to do: Unbound already runs what is declared, or is not defined
#   done             the new resolver runs, Pi-hole was restarted, DNS and DNSSEC verified
#   blocked          the swap could not go ahead (pull, config check or definition); nothing changed
#   rolled-back      the new resolver failed verification; the old one runs again
#   rollback-failed  the old one could not be brought back: Unbound is partly restored, and nothing
#                    pulls, starts or recreates it again in this run
#   custom           a definition this repo does not recognise; left alone
DS_UNBOUND_SWAP="none"

# Where the Unbound definition lives (base | override), set by ds_unbound_migrate
DS_UNBOUND_WHERE=""

# "<backup>|<file>" pairs ds_unbound_migrate restores when the new resolver
# fails verification: the files it rewrote, with the copy it took first
DS_UNBOUND_UNDO=()

# The image reference the last checked move replaced (mvance, or a floating tag of the new image), set by
# ds_unbound_migrate once its definition is rewritten and recorded in <monitoring dir>/unbound/replaced-image.
# After the move no container uses it and no file declares it, yet it is what a rollback needs with DNS down:
# ds_rollback_images keeps it.
DS_UNBOUND_REPLACED_IMAGE=""

# The copy of docker-compose.override.yml that ds_security_ensure_override
# replaced last (empty when it replaced nothing)
DS_OVERRIDE_LAST_BACKUP=""

# Set by ds_update_fing_agent: true when a newer image was pulled than the
# one the (manually started) Fing container runs. Read by update.sh.
DS_FING_STALE=false

# Set by ds_update_fing_agent: true when the container runs the local patched
# derivative and fing/fing-agent has moved past the derivative's pinned base
DS_FING_REBUILD=false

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
    # read the service names straight from it. A service is a key at the
    # indentation of the first key under "services:", whatever that is (two or
    # four spaces are both common), and a line ending in a carriage return is
    # read like any other. It reads block style with unquoted names only: a
    # "services: {...}" on one line or a quoted name is not seen. The guard
    # (ds_playbook_guard) does not rely on it for such a file: it refuses one
    # _dss_base_inspectable cannot vouch for.
    awk '
        { sub(/\r$/, "") }
        /^services:/ { in_services = 1; width = 0; next }
        /^[^ #]/     { in_services = 0 }
        in_services && /^ +[A-Za-z0-9_.-]+:/ {
            match($0, /^ +/)
            if (!width) width = RLENGTH
            if (RLENGTH == width) { name = $1; sub(/:.*/, "", name); print name }
        }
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

# Every service and the image Compose resolves for it, one "<service><TAB><image>"
# line each, from a single "docker compose config" (the per-service form below
# would run Compose once per service)
ds_monitoring_service_images() {
    local dir
    dir="$(ds_monitoring_dir)"
    (cd "${dir}" && _dsh_docker compose config 2>/dev/null) | awk '
        /^services:/ { in_services = 1; next }
        /^[^ ]/      { in_services = 0 }
        in_services && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { svc = $1; sub(/:$/, "", svc); next }
        in_services && svc != "" && /^    image:/ { img = $0; sub(/^    image:[[:space:]]*/, "", img); printf "%s\t%s\n", svc, img }
    '
}

# The image: of a service as Compose resolves it (base file plus override);
# nothing when the service is not defined
ds_monitoring_service_image() {
    local dir
    dir="$(ds_monitoring_dir)"
    (cd "${dir}" && _dsh_docker compose config 2>/dev/null) | awk -v wanted="$1" '
        /^services:/ { in_services = 1; next }
        /^[^ ]/      { in_services = 0 }
        in_services && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { svc = $1; sub(/:$/, "", svc); next }
        in_services && svc == wanted && /^    image:/ { sub(/^    image:[[:space:]]*/, ""); print; exit }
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
# Function: _dss_unbound_hold_undeclared <override file>
# Returns 0, after saying why, when the template's Unbound must not be written
# because a resolver that no compose file declares is running and the next
# "docker compose up" would replace it with the pinned image, unchecked: a
# retired image, or one of the owner's own. The pinned image already running
# - or no container at all (a first install, a daemon that cannot be asked) -
# is declared as ever: nothing is replaced.
#-------------------------------------------------------------------------------
_dss_unbound_hold_undeclared() {
    local override="$1" running
    running="$(_dss_unbound_running_image)"
    [[ -n "${running}" ]] || return 1
    case "$(ds_image_state unbound "${running}")" in
        old)
            _dsh_warn "Unbound is not declared in ${override}: it still runs ${running} and no compose file declares it"
            _dsh_info "Declaring ${DS_UNBOUND_IMAGE} would replace it on the next 'docker compose up', unchecked - the checked move says how to move it"
            ;;
        custom)
            _dsh_warn "Unbound is not declared in ${override}: it runs ${running}, which no compose file declares and this repo does not know"
            _dsh_info "It is yours: declaring ${DS_UNBOUND_IMAGE} would replace it on the next 'docker compose up'"
            _dsh_fix "To have it managed here, add the unbound: service of $(ds_security_assets_dir)/docker-compose.security.yml to ${override}"
            ;;
        *) return 1 ;;
    esac
    return 0
}

#-------------------------------------------------------------------------------
# Function: ds_security_ensure_override [--move-unbound]
# Makes docker-compose.override.yml define exactly the security services the
# base file lacks. Does nothing on a Pi whose base file already has all five.
#
# The template names the pinned Unbound image, and the next "docker compose up"
# - anybody's, any time - would replace the running resolver with whatever this
# file declares. So the template's Unbound is only ever written where nothing is
# standing in the way of the checked move (ds_unbound_migrate):
#   - an override that already declares Unbound is left exactly as it is while
#     that Unbound is blocked, rolled back, the owner's own, or still a retired
#     image that has not been moved yet;
#   - an override that does not declare Unbound, while the move is blocked,
#     rolled back or the owner's own, is rendered without it (the other four are
#     still written);
#   - the same when no compose file declares Unbound at all and the container
#     that runs is a retired image or an image of the owner's own: the checked
#     move may not have run in this process (setup.sh's playbook step comes
#     before it, and a blocked run leaves exactly this behind), so what runs is
#     looked at as well (_dss_unbound_hold_undeclared).
# --move-unbound is the checked move itself rewriting the override (the step
# after its pull and its config check): it writes the template's Unbound.
#-------------------------------------------------------------------------------
ds_security_ensure_override() {
    local dir base override tmp svc backup="" held="" declares=false moving=false
    local -a base_services=() missing=()
    [[ "${1:-}" == "--move-unbound" ]] && moving=true
    dir="$(ds_monitoring_dir)"
    base="${dir}/docker-compose.yml"
    override="$(ds_security_override_file)"
    DS_OVERRIDE_LAST_BACKUP=""

    [[ -f "${base}" ]] || return 0

    if [[ "${moving}" == false ]]; then
        case "${DS_UNBOUND_SWAP}" in
            blocked | rolled-back | rollback-failed | custom) held="${DS_UNBOUND_SWAP}" ;;
            *) ;;
        esac
        if [[ -f "${override}" ]] && grep -qE '^  unbound:' "${override}"; then
            declares=true
            # The checked move has not run in this process (setup.sh's playbook step, for one): what is declared decides
            if [[ -z "${held}" ]]; then
                case "$(ds_unbound_declared_state)" in
                    old) held="waiting" ;;
                    custom) held="custom" ;;
                    *) ;;
                esac
            fi
        fi
    fi

    # Regenerating the file would put the template's image back behind the back of the checked move that was
    # just blocked or rolled back, or has yet to happen, or over an image that is the owner's own
    if [[ -n "${held}" && "${declares}" == true ]]; then
        case "${held}" in
            blocked) _dsh_warn "Leaving ${override} as it is: the move of Unbound to ${DS_UNBOUND_IMAGE} is blocked (see above)" ;;
            rolled-back) _dsh_warn "Leaving ${override} as it is: the move of Unbound to ${DS_UNBOUND_IMAGE} was rolled back (the next update.sh tries it again)" ;;
            rollback-failed) _dsh_err "Leaving ${override} as it is: Unbound's rollback failed; inspect its actual state before changing its definition" ;;
            waiting) _dsh_info "Leaving ${override} as it is: its Unbound is a retired image that the checked move to ${DS_UNBOUND_IMAGE} replaces first" ;;
            *) _dsh_info "Leaving ${override} as it is: its definition of Unbound is not one this repo knows, so it is yours" ;;
        esac
        return 0
    fi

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
        if printf '%s\n' "${base_services[@]}" | grep -qx "${svc}"; then
            continue
        fi
        if [[ "${svc}" == "unbound" && -n "${held}" ]]; then
            _dsh_warn "Unbound is not declared in ${override}: the move to ${DS_UNBOUND_IMAGE} is ${held}, and the declaration would replace the running resolver on the next 'docker compose up'"
            continue
        fi
        if [[ "${svc}" == "unbound" && "${moving}" == false && "${declares}" == false ]] && _dss_unbound_hold_undeclared "${override}"; then
            continue
        fi
        missing+=("${svc}")
    done

    if [[ ${#missing[@]} -eq 0 ]]; then
        if [[ -f "${override}" ]]; then
            rm -f "${override}"
            _dsh_info "Removed the generated ${override}: docker-compose.yml defines every security service that belongs in it"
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
    # An override this library wrote earlier is replaced: keep the old one, the
    # Unbound swap rolls back from it
    if [[ -f "${override}" ]]; then
        backup="${override}.bak.$(date +%Y%m%d-%H%M%S)"
        cp -p "${override}" "${backup}" || { rm -f "${tmp}"; return 1; }
        DS_OVERRIDE_LAST_BACKUP="${backup}"
    fi
    install -m 644 "${tmp}" "${override}" || { rm -f "${tmp}"; return 1; }
    rm -f "${tmp}"
    _dsh_ok "Security services defined in ${override}: ${missing[*]}${backup:+ (previous file: ${backup})}"
    return 0
}

#-------------------------------------------------------------------------------
# Function: _dss_base_inspectable
# Whether every service of the BASE docker-compose.yml can be told for certain:
# Compose renders it, or its layout is one in which the line reader of
# ds_monitoring_base_services cannot miss a name (one block-style "services:",
# unquoted names at one indentation, nothing included from another file). The
# playbook guard refuses a file that is neither: a quoted or flow-style service
# it did not see would be overwritten.
#-------------------------------------------------------------------------------
_dss_base_inspectable() {
    local dir
    dir="$(ds_monitoring_dir)"
    if (cd "${dir}" && _dsh_docker compose -f docker-compose.yml config --services >/dev/null 2>&1); then
        return 0
    fi
    awk '
        { sub(/\r$/, "") }
        /^[ \t]*(#.*)?$/ || /^---[ \t]*$/ { next }
        /^services:[ \t]*(#.*)?$/ { seen++; in_services = 1; width = 0; next }
        /^[^ #]/ {
            if ($0 !~ /^[A-Za-z0-9_.-]+:([ \t].*)?$/ || $1 == "include:") bad = 1
            in_services = 0
            next
        }
        in_services {
            match($0, /^ */)
            if (!width) width = RLENGTH
            if (RLENGTH < width || (RLENGTH == width && $0 !~ /^ +[A-Za-z0-9_.-]+:([ \t].*)?$/)) bad = 1
        }
        END { exit (bad || seen != 1) }
    ' "${dir}/docker-compose.yml"
}

#-------------------------------------------------------------------------------
# Function: ds_monitoring_hand_defined
# Prints, one per line, the security services the BASE docker-compose.yml
# defines itself. internet-pi's template has none of the five and the override
# renderer never writes to the base file, so a base that has one was written by
# hand (the live Pi's has all five).
#-------------------------------------------------------------------------------
ds_monitoring_hand_defined() {
    local svc
    local -a base_services=()
    mapfile -t base_services < <(ds_monitoring_base_services)
    for svc in "${DS_SECURITY_SERVICES[@]}"; do
        if printf '%s\n' "${base_services[@]+"${base_services[@]}"}" | grep -qx "${svc}"; then
            printf '%s\n' "${svc}"
        fi
    done
    return 0
}

#-------------------------------------------------------------------------------
# Function: ds_playbook_guard
# Says whether the internet-pi playbook may run over the monitoring stack. It may
# not when the base docker-compose.yml defines security services by hand, cannot
# be read at all, or cannot be read reliably enough to tell
# (_dss_base_inspectable): returns 0 to go ahead, and 1 - after saying why - to
# refuse. update.sh (menu and update_via_playbook) and setup.sh
# (run_ansible_playbook) both ask.
#
# The playbook replaces docker-compose.yml with the file it renders from its own
# template, which has none of the five services. Every definition written by
# hand goes with the old file, and the override renderer then writes the
# services again from THIS repo's template - with its volume names and ports,
# not the ones the Pi's data and clients use. On the live Pi that is ntfy_cache
# for ntfy_data: ntfy comes back on an empty volume. Carrying the hand-written
# blocks across into the override was considered and rejected: they use a YAML
# anchor (logging: *logging) that cannot cross into another file, they would
# have to be cut out of the old file by a line parser, and a mistake would put
# a service nobody verified next to the house DNS. The Docker Compose method of
# update.sh updates the same stacks in place, so nothing is lost by refusing.
#-------------------------------------------------------------------------------
ds_playbook_guard() {
    local dir file rc=0
    local -a hand=()
    dir="$(ds_monitoring_dir)"
    file="${dir}/docker-compose.yml"
    # A base file that cannot be read cannot be judged. grep answers 0 when it has settings, 1 when it holds only
    # blank lines and comments, and more when it cannot read it
    if [[ -d "${dir}" && ! ( -r "${dir}" && -x "${dir}" ) ]]; then
        rc=2
    elif [[ -e "${file}" || -L "${file}" ]]; then
        if [[ -f "${file}" ]]; then
            grep -qvE '^[[:space:]]*(#|$)' "${file}" 2>/dev/null || rc=$?
        else
            rc=2
        fi
    else
        rc=1
    fi
    if [[ "${rc}" -gt 1 ]]; then
        _dsh_warn "The Ansible playbook is NOT run: ${file} cannot be read, so whether it defines security services by hand is unknown"
        _dsh_fix "Make it readable for your user (ls -ld ${dir} ${file}), or use the Docker Compose method, ./update.sh option 1"
        return 1
    fi
    if [[ "${rc}" -eq 0 ]] && ! _dss_base_inspectable; then
        _dsh_warn "The Ansible playbook is NOT run: ${file} cannot be read reliably (Docker Compose cannot render it, and its layout is not one this script reads)"
        _dsh_info "It may define security services by hand, and the playbook would replace the whole file with its own template"
        _dsh_fix "See what Compose says: cd $(ds_monitoring_dir) && docker compose config   (the Docker Compose method, ./update.sh option 1, keeps your file)"
        return 1
    fi
    mapfile -t hand < <(ds_monitoring_hand_defined)
    [[ ${#hand[@]} -gt 0 ]] || return 0
    _dsh_warn "The Ansible playbook is NOT run: ${file} defines ${hand[*]} by hand"
    _dsh_info "The playbook replaces that file with its own template, which has none of these services. Your definitions would be gone"
    _dsh_info "and written again from this repo's template, with its volume names (ntfy_cache is not ntfy_data): ntfy would start on an empty volume"
    _dsh_fix "Use the Docker Compose update method (./update.sh, option 1): it updates the same stack in place and keeps your definitions"
    _dsh_fix "To run the playbook anyway, copy ${file} and the volumes first, by hand, and expect to put the definitions back yourself"
    return 1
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

# The build: section Compose resolves for ntopng (with an absolute context and the Dockerfile's name): its build:
# line and the more deeply indented lines after it. "config ntopng" also prints the services ntopng depends on
_dss_ntopng_build_section() {
    _dss_compose config ntopng 2>/dev/null | awk '
        /^[^ ]/ || /^  [^ ]/ { ntopng = ($0 == "  ntopng:") }
        ntopng && /^    build:/ { build = 1; print; next }
        build && !/^      / { build = 0 }
        build'
}

# True when ntopng is built the shipped way, from ./ntopng and its Dockerfile and nothing else: that is all
# ds_ntopng_build_inputs reads, so another context, Dockerfile or build option could change unnoticed
_dss_ntopng_build_is_shipped() {
    local dir line context="" dockerfile="Dockerfile"
    while IFS= read -r line; do
        case "${line}" in
            "    build:") ;;
            "      context: "*) context="${line#      context: }" ;;
            "      dockerfile: "*) dockerfile="${line#      dockerfile: }" ;;
            *) return 1 ;;
        esac
    done < <(_dss_ntopng_build_section || true)
    dir="$(ds_monitoring_dir)"
    context="${context#\"}"
    context="${context%\"}"
    [[ -n "${context}" && "${dockerfile}" == "Dockerfile" ]] || return 1
    [[ "$(cd "${dir}" 2>/dev/null && readlink -m "${context}")" == "$(readlink -m "${dir}/ntopng")" ]]
}

# What ntopng's image is built from: a checksum of the files in its build context and of the compose build
# definition, then one line per base image of the Dockerfile with the registry's digest of it now (asked without
# pulling it; "unknown" when the registry cannot be asked)
ds_ntopng_build_inputs() {
    local dir files build base digest
    dir="$(ds_monitoring_dir)/ntopng"
    files="$(cd "${dir}" 2>/dev/null && find . -type f ! -name '*.part' -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum)" || files=""
    build="$(_dss_ntopng_build_section)" || build=""
    printf 'files %s\n' "$(printf '%s\n%s\n' "${files}" "${build}" | sha256sum | cut -d' ' -f1)"
    while read -r base; do
        digest="$(_dsh_docker buildx imagetools inspect "${base}" --format '{{println .Manifest.Digest}}' 2>/dev/null)" || digest=""
        [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || digest="unknown"
        printf 'base %s %s\n' "${base}" "${digest}"
    done < <(awk 'toupper($1) == "FROM" { for (i = 2; i <= NF; i++) if ($i !~ /^--/) { print $i; break } }' "${dir}/Dockerfile" 2>/dev/null)
}

# True when the inputs recorded at the last build ($1) match the current ones ($2). A digest the registry did not
# give now is not a change
_dss_ntopng_inputs_unchanged() {
    local recorded=$'\n'"$1"$'\n' line
    [[ -n "$1" ]] || return 1
    while IFS= read -r line; do
        if [[ "${line}" == *" unknown" ]]; then
            [[ "${recorded}" == *$'\n'"${line% unknown} "* ]] || return 1
        else
            [[ "${recorded}" == *$'\n'"${line}"$'\n'* ]] || return 1
        fi
    done <<<"$2"
}

_dss_ntopng_record_file() { echo "$(ds_monitoring_dir)/ntopng.build-inputs"; }

# Function: ds_ntopng_build [build options]
# Builds ntopng from ~/internet-monitoring/ntopng and, for a --pull build, records
# what it was built from. The ntopng image is never pulled: it exists only on
# this Pi.
ds_ntopng_build() {
    local inputs record
    record="$(_dss_ntopng_record_file)"
    inputs="$(ds_ntopng_build_inputs)"
    _dsh_info "Building ${DS_NTOPNG_IMAGE} locally (there is no registry image to pull)..."
    if _dss_compose build "$@" ntopng; then
        # Only a --pull build used the registry's current base image; after another one no record is kept, so
        # that the next update builds it again
        if [[ " $* " == *" --pull "* ]]; then
            printf '%s\n' "${inputs}" >"${record}" ||
                _dsh_warn "Could not record what ${DS_NTOPNG_IMAGE} was built from, so the next update builds it again"
        elif ! rm -f "${record}"; then
            _dsh_warn "Could not remove ${record}: delete it, or an update may not rebuild ntopng from the current base image"
        fi
        _dsh_ok "Built ${DS_NTOPNG_IMAGE}"
        return 0
    fi
    _dsh_err "Building ntopng failed - check the output above"
    return 1
}

# Builds ntopng only when something it is built from changed, or its image is gone, so that an update that
# changes nothing does not recreate it. A definition other than the shipped one is built every time
ds_ntopng_build_if_changed() {
    local recorded="" file inputs
    # shellcheck disable=SC2310  # the answer decides
    if ! _dss_ntopng_build_is_shipped; then
        _dsh_info "ntopng is not built from the shipped ./ntopng definition, so what changed cannot be told - building it"
        ds_ntopng_build --pull
        return
    fi
    file="$(_dss_ntopng_record_file)"
    [[ -f "${file}" ]] && recorded="$(<"${file}")"
    inputs="$(ds_ntopng_build_inputs)"
    if ds_ntopng_image_exists && _dss_ntopng_inputs_unchanged "${recorded}" "${inputs}"; then
        if [[ "${inputs}" == *" unknown"* ]]; then
            _dsh_ok "ntopng's build files are unchanged - not rebuilt (the registry could not be asked about its base image)"
        else
            _dsh_ok "ntopng's build files and base image are unchanged - not rebuilt"
        fi
        return 0
    fi
    ds_ntopng_build --pull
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
    # Run suricata-update directly, never via sh -c: the image entrypoint
    # ends in unquoted exec $@, which word-splits a sh -c script so only its
    # first word runs (bare test, exit 1, no rules, no error). The direct
    # form also lets the entrypoint create a fresh /etc/suricata first.
    # --fail is load-bearing too: without it an unreachable ET Open
    # download still exits 0 with only the bundled rules, and setup
    # would report the real rule set as loaded (B-049).
    if out=$(_dss_compose run --rm --no-deps -T suricata suricata-update --fail 2>&1); then
        _dsh_ok "Suricata rules are loaded"
        # A container that was already running only reads rules at start
        if [[ -n "${cid}" ]]; then
            _dsh_docker restart "${cid}" >/dev/null 2>&1 || true
        fi
        return 0
    fi
    printf '%s\n' "${out}" | tail -n 3 | while IFS= read -r line; do _dsh_warn "   ${line}"; done
    _dsh_warn "Could not load the Suricata rules - Suricata runs without detections until they are loaded"
    _dsh_fix "cd $(ds_monitoring_dir) && docker compose run --rm --no-deps suricata suricata-update --fail"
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

# The image's own config. It ends by including /etc/unbound/custom.conf.d/*.conf
# (our settings, so a setting there wins), and it is the file Unbound reads at
# start-up, so it is the file that gets checked.
DS_UNBOUND_IMAGE_CONF="/etc/unbound/unbound.conf"

# The port Pi-hole's upstream ("unbound#5335") expects Unbound to listen on. The
# image's own default is 53, so a settings folder that is empty, or does not set
# the port, would still pass unbound-checkconf and leave Pi-hole with no resolver.
DS_UNBOUND_PORT=5335

ds_unbound_config_dir() { echo "$(ds_monitoring_dir)/unbound/custom.conf.d"; }

#-------------------------------------------------------------------------------
# Function: ds_unbound_ensure_custom_config
# Puts the shipped Unbound settings in place when the settings folder has no
# *.conf file, whichever file defines the Unbound service. The migration of an
# old Unbound definition calls this first, because the new definition mounts
# the folder. An existing file is never touched.
#-------------------------------------------------------------------------------
ds_unbound_ensure_custom_config() {
    local src dst_dir
    src="$(ds_security_assets_dir)/unbound/custom.conf.d/deathstar.conf"
    dst_dir="$(ds_unbound_config_dir)"
    if compgen -G "${dst_dir}/*.conf" >/dev/null; then
        return 0
    fi
    if [[ ! -f "${src}" ]]; then
        _dsh_err "Missing ${src}"
        return 1
    fi
    # The folder must stay readable for the user Unbound drops to
    install -d -m 755 "${dst_dir}" || return 1
    install -m 644 "${src}" "${dst_dir}/deathstar.conf" || return 1
    _dsh_ok "Installed ${dst_dir}/deathstar.conf"
}

#-------------------------------------------------------------------------------
# Function: _dss_unbound_checkconf_run [--service] [unbound-checkconf options]
# Runs unbound-checkconf on the image's own config in a throw-away container.
# The image is distroless: there is no shell, so the binary itself is the
# entrypoint and nothing goes through "sh -c".
#   Service already on the pinned image,  through Compose, so the mounts are
#   or --service                          exactly the ones a recreate loads
#   anything else (the old image, which   the pinned image run directly, with
#   is not migrated yet)                  the settings folder mounted where the
#                                         new definition mounts it
#-------------------------------------------------------------------------------
_dss_unbound_checkconf_run() {
    local service=false
    if [[ "${1:-}" == "--service" ]]; then
        service=true
        shift
    fi
    if [[ "${service}" == "true" || "$(ds_monitoring_service_image unbound)" == "${DS_UNBOUND_IMAGE}" ]]; then
        _dss_unbound_checkconf_in_service "$@"
    else
        _dsh_docker run --rm --pull=never --entrypoint unbound-checkconf \
            -v "$(ds_unbound_config_dir):/etc/unbound/custom.conf.d:ro" "${DS_UNBOUND_IMAGE}" "$@" "${DS_UNBOUND_IMAGE_CONF}"
    fi
}

# Compose runs the check with the service's own image and mounts. A second container cannot take a static address the
# definition gives Unbound while the running one holds it: then the resolved definition is run without any network
_dss_unbound_checkconf_in_service() {
    local tmp rc=0
    tmp="$(mktemp -d)" || return 125
    _dss_compose run --rm --no-deps -T --entrypoint unbound-checkconf unbound "$@" "${DS_UNBOUND_IMAGE_CONF}" 2>"${tmp}/err" || rc=$?
    if [[ "${rc}" -ne 0 ]] && grep -qi 'address already in use' "${tmp}/err" && _dss_compose config >"${tmp}/resolved.yml" 2>/dev/null; then
        printf 'services:\n  unbound:\n    network_mode: none\n    networks: !reset []\n    ports: !reset []\n' >"${tmp}/offline.yml"
        rc=0
        _dss_compose --project-directory "$(ds_monitoring_dir)" -f "${tmp}/resolved.yml" -f "${tmp}/offline.yml" \
            run --rm --no-deps -T --entrypoint unbound-checkconf unbound "$@" "${DS_UNBOUND_IMAGE_CONF}" || rc=$?
    else
        cat "${tmp}/err" >&2
    fi
    rm -rf "${tmp}"
    return "${rc}"
}

# Best effort on a machine without the container: the settings are checked
# inside a minimal config of their own, and everything the container supplies
# (user, chroot, paths) is left out of them. It can find fault, never pass:
# returns 1 invalid, else 2 (the container's mounts were not checked)
_dss_unbound_checkconf_host() {
    local conf_dir="$1"
    local tmp out rc port file
    if ! command -v unbound-checkconf >/dev/null 2>&1; then
        _dsh_warn "Cannot validate ${conf_dir}: no Unbound container available and unbound-checkconf is not installed"
        return 2
    fi
    tmp=$(mktemp -d) || return 2
    {
        printf 'server:\n    username: ""\n    chroot: ""\n    directory: ""\n'
        for file in "${conf_dir}"/*.conf; do
            grep -v -E '^[[:space:]]*(username|chroot|directory|auto-trust-anchor-file|root-hints|pidfile|logfile)[[:space:]]*:' "${file}" || true
            echo
        done
    } > "${tmp}/unbound.conf"
    rc=0
    out=$(unbound-checkconf "${tmp}/unbound.conf" 2>&1) || rc=$?
    port=$(unbound-checkconf -o port "${tmp}/unbound.conf" 2>/dev/null | tail -n 1 || true)
    rm -rf "${tmp}"
    if [[ "${rc}" -ne 0 ]]; then
        printf '%s\n' "${out}" | tail -n 3 | while IFS= read -r line; do _dsh_err "   ${line}"; done
        _dsh_err "${conf_dir} is not valid"
        return 1
    fi
    if [[ "${port}" != "${DS_UNBOUND_PORT}" ]]; then
        _dsh_err "${conf_dir} does not make Unbound listen on ${DS_UNBOUND_PORT} (found: ${port:-nothing}), where Pi-hole looks for it"
        return 1
    fi
    _dsh_warn "${conf_dir} looks valid on this host, but was not checked in the Unbound container, so it does not count as checked"
    return 2
}

#-------------------------------------------------------------------------------
# Function: ds_unbound_checkconf [--service]
# Validates ~/internet-monitoring/unbound/custom.conf.d/ (as part of the image's
# own config) before Unbound is (re)started. The check runs in a throw-away
# container with the same mounts a recreate would load, so it tests exactly what
# Unbound will read. The running container cannot be used for it: a changed file
# may not be what it sees, and it would validate yesterday's config.
# It also requires the config to put Unbound on port 5335: the image defaults to
# 53, which would pass the syntax check and still leave Pi-hole without upstream.
# --service: only the check inside the service Compose defines counts.
# Returns 0 valid, 1 invalid, 2 not checked.
#-------------------------------------------------------------------------------
ds_unbound_checkconf() {
    local conf_dir out rc port where="${1:-}"
    local -a service=()
    [[ "${where}" == "--service" ]] && service=(--service)
    conf_dir="$(ds_unbound_config_dir)"
    if ! compgen -G "${conf_dir}/*.conf" >/dev/null; then
        _dsh_err "Unbound config not found: ${conf_dir}/*.conf"
        return 1
    fi

    if [[ "${where}" == "--service" ]] || ds_monitoring_has_service unbound || _dsh_docker image inspect "${DS_UNBOUND_IMAGE}" >/dev/null 2>&1; then
        rc=0
        out=$(_dss_unbound_checkconf_run "${service[@]}" 2>&1) || rc=$?
        # unbound-checkconf exits 0 (valid) or 1 (errors) and says so. Anything
        # else, such as Docker's 125 to 127, means the tool could not run.
        if [[ "${rc}" -eq 0 && "${out}" == *"no errors in"* ]]; then
            port=$(_dss_unbound_checkconf_run "${service[@]}" -o port 2>/dev/null | tail -n 1 || true)
            if [[ "${port}" != "${DS_UNBOUND_PORT}" ]]; then
                _dsh_err "${conf_dir} is valid, but Unbound would listen on port ${port:-?} instead of ${DS_UNBOUND_PORT}, where Pi-hole looks for it"
                return 1
            fi
            _dsh_ok "unbound-checkconf: ${conf_dir} is valid (port ${port})"
            return 0
        elif [[ "${rc}" -eq 1 && "${out}" =~ (errors?\ in\ configuration\ file|:[0-9]+:\ error:) ]]; then
            printf '%s\n' "${out}" | tail -n 4 | while IFS= read -r line; do _dsh_err "   ${line}"; done
            _dsh_err "${conf_dir} is not valid - Unbound will not be restarted with it"
            return 1
        fi
        if [[ "${where}" == "--service" ]]; then
            printf '%s\n' "${out}" | tail -n 4 | while IFS= read -r line; do _dsh_err "   ${line}"; done
            _dsh_err "Could not run unbound-checkconf inside the Unbound service Compose defines"
            return 2
        fi
        _dsh_warn "Could not run unbound-checkconf in the Unbound image; trying this host"
    fi
    _dss_unbound_checkconf_host "${conf_dir}"
}

# Returns 0 when a file in custom.conf.d/ was modified after the running Unbound
# container started, i.e. when the container may still run an older config.
# Compose cannot see that: it compares images and definitions, not the contents
# of a mounted file. Returns 1 when Unbound is not running or no file is newer,
# so an update that changed nothing never recreates Unbound (and so never leaves
# Pi-hole with a stale address for it). A config put back with an old
# modification time (cp -p, rsync -t), and a file that was removed, are not
# noticed: recreate Unbound by hand.
_dss_unbound_config_is_newer() {
    local cid conf_dir file started started_epoch conf_epoch
    conf_dir="$(ds_unbound_config_dir)"
    cid=$(_dss_compose ps -q unbound 2>/dev/null | head -n 1)
    [[ -n "${cid}" ]] || return 1
    started=$(_dsh_docker inspect --format '{{.State.StartedAt}}' "${cid}" 2>/dev/null) || return 1
    started_epoch=$(date -d "${started}" +%s 2>/dev/null) || return 1
    for file in "${conf_dir}"/*.conf; do
        [[ -f "${file}" ]] || continue
        conf_epoch=$(stat -c %Y "${file}" 2>/dev/null) || continue
        if [[ "${conf_epoch}" -gt "${started_epoch}" ]]; then
            return 0
        fi
    done
    return 1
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

# What to do by hand after the install (Pi-hole's DNS is never changed for you).
# Suricata's rule updates and log rotation are not on this list: setup.sh
# schedules them (ds_sys_suricata_upkeep in lib/system_hardening.sh).
ds_security_next_steps() {
    local rc=0 ntfy_url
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
# Unbound: the checked move to the pinned image (update.sh, setup.sh)
#===============================================================================
# Unbound is Pi-hole's upstream, so the house DNS depends on it. Replacing an
# old image therefore follows a fixed order, and everything up to step 2 can
# still back out without touching DNS:
#
#   1  put the settings in place, pull the new image and check the settings with
#      it. Nothing has stopped. A failure here ends the move.
#   2  rewrite the definition that declares the old image (docker-compose.yml,
#      or the generated override), after a timestamped copy of it, and check the
#      settings again with the mounts the new definition has (base file and
#      override merged). A failure here puts the copies back; nothing stopped.
#   3  recreate Unbound only and wait for its healthcheck
#   4  restart Pi-hole, which looks up the address of "unbound" only at start
#   5  verify: Unbound answers, dnssec-failed.org is SERVFAIL (DNSSEC fails
#      closed) and Pi-hole answers
#   6  a failure in 3-5 puts the copies back and recreates the old resolver.
#      The image it replaced is kept for that (update.sh's cleanup does not
#      prune it, whichever image it is, and the file unbound/replaced-image
#      remembers its name for the runs after this one): with DNS down the Pi
#      could not pull it again. unbound/unbound.conf is never deleted either.
#
# Pi-hole's blocking is the owner's own switch: it is neither tested nor changed.

# The id of Unbound's container: through Compose, else by its name (which also
# finds one whose service no compose file declares any more)
_dss_unbound_cid() {
    local cid
    cid=$(_dss_compose ps -q unbound 2>/dev/null | head -n 1)
    if [[ -z "${cid}" ]]; then
        cid=$(_dsh_docker inspect --format '{{.Id}}' "${DS_UNBOUND_CONTAINER}" 2>/dev/null || true)
    fi
    printf '%s' "${cid}"
}

# The image: string Unbound's container was created from (nothing without one)
_dss_unbound_running_image() {
    local cid
    cid="$(_dss_unbound_cid)"
    [[ -n "${cid}" ]] || return 0
    _dsh_docker inspect --format '{{.Config.Image}}' "${cid}" 2>/dev/null || true
}

# What the compose files declare for Unbound: current | old | custom | absent
ds_unbound_declared_state() {
    local image
    image="$(ds_monitoring_service_image unbound)"
    if [[ -z "${image}" ]]; then
        echo "absent"
    else
        ds_image_state unbound "${image}"
    fi
}

# Unbound's reply (drill's text) to a question put inside its container. The
# resolver publishes no port and the image has no shell: drill is run directly,
# with -p before the @server (the reverse order silently asks port 53).
_dss_unbound_ask() {
    local cid
    cid="$(_dss_unbound_cid)"
    [[ -n "${cid}" ]] || return 1
    _dsh_docker exec "${cid}" drill -p "${DS_UNBOUND_PORT}" @127.0.0.1 "$1" A 2>&1
}

# The reply (dig's text) of the Pi-hole on this host to a question
_dss_pihole_ask() {
    dig @127.0.0.1 +time=5 +tries=1 "$1" A 2>&1
}

# True when a drill/dig reply ($1) carries the response code $2: NOERROR with
# an answer section, or SERVFAIL
_dss_reply_is() {
    case "$2" in
        NOERROR) [[ "$1" =~ (rcode|status):\ NOERROR && "$1" == *"ANSWER SECTION"* ]] ;;
        SERVFAIL) [[ "$1" =~ (rcode|status):\ SERVFAIL ]] ;;
        *) return 1 ;;
    esac
}

# Pi-hole's DNS upstreams as it prints them, e.g. ["unbound#5335"]
_dss_pihole_upstreams() {
    _dsh_docker exec pihole pihole-FTL --config dns.upstreams 2>/dev/null || true
}

# Whether there is a Pi-hole container (running or not)
_dss_pihole_exists() {
    _dsh_docker container inspect pihole >/dev/null 2>&1
}

#-------------------------------------------------------------------------------
# Function: ds_unbound_verify [full|answers]
# Unbound answers a query; dnssec-failed.org comes back SERVFAIL (DNSSEC fails
# closed); Pi-hole answers, and, when Unbound is its only upstream, fails that
# name closed as well. "answers" (used after a rollback) only requires answers:
# the previous resolver is the one the Pi trusted yesterday.
# Returns 0 when everything required holds.
#-------------------------------------------------------------------------------
ds_unbound_verify() {
    local mode="${1:-full}" attempt reply answered=false closed=false upstreams

    # A resolver that has just started needs a moment for its first lookups
    for attempt in 1 2 3 4 5 6; do
        reply="$(_dss_unbound_ask cloudflare.com || true)"
        if _dss_reply_is "${reply}" NOERROR; then
            answered=true
            break
        fi
        [[ "${attempt}" -lt 6 ]] && sleep 5
    done
    if [[ "${answered}" != "true" ]]; then
        _dsh_err "Unbound does not answer on port ${DS_UNBOUND_PORT}"
        return 1
    fi
    _dsh_ok "Unbound answers (cloudflare.com)"

    for attempt in 1 2 3; do
        reply="$(_dss_unbound_ask dnssec-failed.org || true)"
        if _dss_reply_is "${reply}" SERVFAIL; then
            closed=true
            break
        fi
        # An answer means it does not validate: asking again changes nothing
        _dss_reply_is "${reply}" NOERROR && break
        [[ "${attempt}" -lt 3 ]] && sleep 3
    done
    if [[ "${closed}" == "true" ]]; then
        _dsh_ok "DNSSEC fails closed (dnssec-failed.org is SERVFAIL)"
    elif [[ "${mode}" == "full" ]]; then
        _dsh_err "dnssec-failed.org was not refused with SERVFAIL - Unbound is not enforcing DNSSEC"
        return 1
    else
        _dsh_warn "dnssec-failed.org was not refused with SERVFAIL by this Unbound"
    fi

    if ! _dss_pihole_exists; then
        _dsh_info "No Pi-hole container here - only Unbound itself was checked"
        return 0
    fi
    if ! ds_wait_for_pihole_dns; then
        _dsh_err "Pi-hole does not answer DNS"
        return 1
    fi
    _dsh_ok "Pi-hole answers DNS"
    if [[ "${mode}" != "full" ]]; then
        return 0
    fi
    if ! command -v dig >/dev/null 2>&1; then
        _dsh_info "dig is not installed - DNSSEC was checked in Unbound only"
        return 0
    fi
    upstreams="$(_dss_pihole_upstreams)"
    if [[ "${upstreams}" != *"${DS_UNBOUND_PORT}"* ]]; then
        return 0
    fi
    reply="$(_dss_pihole_ask dnssec-failed.org || true)"
    if _dss_reply_is "${reply}" SERVFAIL; then
        _dsh_ok "Pi-hole passes the refusal on (dnssec-failed.org is SERVFAIL)"
    elif [[ "${upstreams}" == *","* ]]; then
        # Another upstream may be answering for Unbound
        _dsh_warn "Pi-hole answered dnssec-failed.org: it has more upstreams than Unbound (${upstreams})"
    else
        _dsh_err "Pi-hole answered dnssec-failed.org although Unbound is its only upstream"
        return 1
    fi
    return 0
}

# The shipped ROLLBACK.txt describes the new image. The mvance-era one is kept
# as ROLLBACK.txt.pre-klutchell and replaced; one that names the new image
# already, or that is not ours, stays. It is not an asset of a base-defined
# Unbound (ds_security_install_assets skips those), so it is put in place here.
ds_unbound_refresh_rollback_notes() {
    local src dst
    src="$(ds_security_assets_dir)/unbound/ROLLBACK.txt"
    dst="$(ds_monitoring_dir)/unbound/ROLLBACK.txt"
    [[ -f "${src}" ]] || return 0
    if [[ ! -f "${dst}" ]]; then
        install -D -m 644 "${src}" "${dst}" && _dsh_ok "Installed ${dst}"
    elif grep -q 'mvance/unbound-rpi' "${dst}" && ! grep -q 'klutchell/unbound' "${dst}"; then
        mv -f "${dst}" "${dst}.pre-klutchell" && install -m 644 "${src}" "${dst}" \
            && _dsh_ok "Replaced ${dst} with the notes for ${DS_UNBOUND_IMAGE} (the old text: ${dst}.pre-klutchell)"
    fi
    return 0
}

# Step 1: everything the new resolver needs, before anything stops
_dss_unbound_swap_prepare() {
    local rc=0
    ds_unbound_ensure_custom_config || return 1
    _dsh_info "Pulling ${DS_UNBOUND_IMAGE} (the running Unbound keeps answering meanwhile)..."
    if ! _dsh_docker pull --quiet "${DS_UNBOUND_IMAGE}" >/dev/null; then
        _dsh_err "Could not pull ${DS_UNBOUND_IMAGE}"
        return 1
    fi
    ds_unbound_checkconf || rc=$?
    case "${rc}" in
        0) return 0 ;;
        1) _dsh_err "The Unbound settings in $(ds_unbound_config_dir) do not pass the new image's unbound-checkconf" ;;
        *) _dsh_err "The Unbound settings could not be checked with the new image" ;;
    esac
    return 1
}

# Step 2: rewrite the definition that declares the old image. Fills
# DS_UNBOUND_UNDO with the copy taken first. Returns 1 when it could not.
_dss_unbound_swap_rewrite() {
    local dir
    dir="$(ds_monitoring_dir)"
    if [[ "${DS_UNBOUND_WHERE}" == "base" ]]; then
        DSH_LAST_BACKUP=""
        ds_migrate_monitoring --unbound || return 1
        if [[ -n "${DSH_LAST_BACKUP}" ]]; then
            DS_UNBOUND_UNDO+=("${DSH_LAST_BACKUP}|${dir}/docker-compose.yml")
        fi
    else
        ds_security_ensure_override --move-unbound || return 1
        if [[ -n "${DS_OVERRIDE_LAST_BACKUP}" ]]; then
            DS_UNBOUND_UNDO+=("${DS_OVERRIDE_LAST_BACKUP}|$(ds_security_override_file)")
        fi
    fi
    [[ ${#DS_UNBOUND_UNDO[@]} -gt 0 ]]
}

# Steps 3-5: recreate Unbound, restart Pi-hole, verify. $1 names what is being
# started; $2 is the mode for ds_unbound_verify.
_dss_unbound_swap_start() {
    local label="$1" mode="${2:-full}" rc=0
    _dsh_info "Recreating Unbound (${label})..."
    if ! _dss_compose up -d --no-build --force-recreate --no-deps unbound; then
        _dsh_err "Could not recreate Unbound - check: cd $(ds_monitoring_dir) && docker compose logs unbound"
        return 1
    fi
    if ! ds_security_wait_healthy unbound 90; then
        _dsh_err "Unbound did not become healthy within 90 seconds"
        return 1
    fi
    ds_pihole_upstream_uses_unbound || rc=$?
    if [[ "${rc}" -ne 1 ]] && _dss_pihole_exists; then
        _dsh_info "Restarting Pi-hole: it looks up Unbound's address only when it starts..."
        if ! _dsh_docker restart pihole >/dev/null; then
            _dsh_err "Could not restart Pi-hole"
            return 1
        fi
    fi
    ds_unbound_verify "${mode}"
}

# Puts the copies taken before the move back over the definitions; fails when one could not be restored
_dss_unbound_restore_copies() {
    local pair backup target rc=0
    for pair in "${DS_UNBOUND_UNDO[@]}"; do
        backup="${pair%%|*}"
        target="${pair#*|}"
        if cp -p "${backup}" "${target}"; then
            _dsh_info "Restored ${target} from ${backup}"
        else
            _dsh_err "Could not restore ${target} from ${backup}"
            rc=1
        fi
    done
    return "${rc}"
}

# Step 6: put the copies back and bring the old resolver back
_dss_unbound_swap_rollback() {
    local old_image="$1" restored=true
    _dsh_err "Rolling Unbound back to ${old_image} from the copies taken before the move..."
    _dss_unbound_restore_copies || restored=false
    if [[ "${restored}" == "true" ]] && _dss_unbound_swap_start "${old_image}" answers; then
        DS_UNBOUND_SWAP="rolled-back"
        _dsh_ok "The previous Unbound (${old_image}) runs again and DNS answers - the update did not change the resolver"
        return 0
    fi
    DS_UNBOUND_SWAP="rollback-failed"
    _dsh_err "THE ROLLBACK DID NOT COMPLETE - DNS may not be answering"
    _dsh_fix "Follow $(ds_monitoring_dir)/unbound/ROLLBACK.txt (it also has a way to answer DNS from a public resolver meanwhile)"
    return 1
}

# After a verified move: what was kept and the exact way back
_dss_unbound_swap_report() {
    local old_image="$1" dir pair backup target kept
    dir="$(ds_monitoring_dir)"
    _dsh_ok "Unbound runs ${DS_UNBOUND_IMAGE}: it answers, DNSSEC fails closed and Pi-hole answers"
    ds_unbound_refresh_rollback_notes
    kept="the old image (${old_image}; update.sh's cleanup keeps it, its name is in ${dir}/unbound/replaced-image)"
    if [[ -f "${dir}/unbound/unbound.conf" ]]; then
        kept+=", ${dir}/unbound/unbound.conf"
    fi
    _dsh_info "Kept for a rollback: ${kept} and the previous definition"
    for pair in "${DS_UNBOUND_UNDO[@]}"; do
        backup="${pair%%|*}"
        target="${pair#*|}"
        _dsh_fix "To go back: cp -p ${backup} ${target} && cd ${dir} && docker compose up -d --force-recreate --no-deps unbound && docker restart pihole"
    done
}

# Records the image the move replaced, for this run (DS_UNBOUND_REPLACED_IMAGE) and for the runs after it (a file next
# to the settings): the cleanup update.sh does at the end of every run keeps it, whichever image it is
_dss_unbound_record_replaced() {
    local file
    DS_UNBOUND_REPLACED_IMAGE="$1"
    file="$(ds_monitoring_dir)/unbound/replaced-image"
    if ! printf '%s\n' "$1" >"${file}" 2>/dev/null; then
        _dsh_warn "Could not write ${file}: ${1} is kept during this run only, and a later cleanup may remove it"
        _dsh_fix "Keep it for a rollback: echo '${1}' > ${file}"
    fi
}

#-------------------------------------------------------------------------------
# Function: ds_unbound_migrate
# Moves a declared old Unbound (the mvance image, or a floating tag of the new
# one) to the pinned image in the order described above. Idempotent: an Unbound
# that already runs what is declared is not touched. Sets DS_UNBOUND_SWAP and,
# for a move that cannot go ahead, adds to DS_SECURITY_PROBLEMS. Returns 1 when
# the move was blocked or rolled back, or its rollback failed. A failed rollback
# stays recorded: a later call in the same run (the playbook method asks twice)
# leaves Unbound exactly as it is.
#
# It does nothing - and says so - when there is no saved definition to roll back
# to: Unbound still runs an old image although no compose file declares it any
# more (the playbook replaced the file, or it was edited by hand). The override
# renderer then leaves Unbound out too, so that nothing recreates it unchecked.
#-------------------------------------------------------------------------------
ds_unbound_migrate() {
    local declared old_image dir
    dir="$(ds_monitoring_dir)"
    if [[ "${DS_UNBOUND_SWAP}" == "rollback-failed" ]]; then
        DS_SECURITY_PROBLEMS+=("unbound rollback incomplete")
        _dsh_warn "Unbound is left as it is: its rollback failed earlier in this run (recovery steps: ${dir}/unbound/ROLLBACK.txt)"
        return 1
    fi
    DS_UNBOUND_SWAP="none"
    DS_UNBOUND_WHERE=""
    DS_UNBOUND_UNDO=()
    [[ -f "${dir}/docker-compose.yml" ]] || return 0

    declared="$(ds_unbound_declared_state)"
    case "${declared}" in
        old) ;;
        custom)
            DS_UNBOUND_SWAP="custom"
            _dsh_warn "Unbound's definition ($(ds_monitoring_service_image unbound)) is not a known pattern - left as it is; its image and settings are yours to manage"
            return 0
            ;;
        *)
            old_image="$(_dss_unbound_running_image)"
            if [[ -n "${old_image}" && "$(ds_image_state unbound "${old_image}")" == "old" ]]; then
                DS_UNBOUND_SWAP="blocked"
                DS_SECURITY_PROBLEMS+=("unbound runs ${old_image}")
                if [[ "${declared}" == "absent" ]]; then
                    # ds_security_ensure_override does not write the template's definition while the move is blocked,
                    # so there is nothing for a recreate to use until the owner declares Unbound
                    _dsh_warn "Unbound still runs ${old_image}, but no compose file declares Unbound, so there is no saved definition to roll back to - it was left running"
                    _dsh_warn "The new definition was not written either: on the next 'docker compose up' it would replace the running resolver, unchecked"
                    _dsh_fix "To move it: add the unbound: service of $(ds_security_assets_dir)/docker-compose.security.yml to ${dir}/docker-compose.override.yml, then"
                    _dsh_fix "when DNS can spare a few seconds: cd ${dir} && docker compose up -d --force-recreate --no-deps unbound && docker restart pihole (undo: ${dir}/unbound/ROLLBACK.txt)"
                else
                    _dsh_warn "Unbound still runs ${old_image}, but no compose file declares that image, so there is no saved definition to roll back to - it was left running"
                    _dsh_fix "When DNS can spare a few seconds: cd ${dir} && docker compose up -d --force-recreate --no-deps unbound && docker restart pihole (undo: ${dir}/unbound/ROLLBACK.txt)"
                fi
                return 1
            fi
            return 0
            ;;
    esac

    old_image="$(ds_monitoring_service_image unbound)"
    if ds_monitoring_base_services | grep -qx unbound; then
        DS_UNBOUND_WHERE="base"
    else
        DS_UNBOUND_WHERE="override"
    fi
    _dsh_info "Unbound: ${old_image} is retired - moving it to ${DS_UNBOUND_IMAGE} (checked first, DNS verified after)"

    if ! _dss_unbound_swap_prepare; then
        DS_UNBOUND_SWAP="blocked"
        DS_SECURITY_PROBLEMS+=("unbound move blocked")
        _dsh_warn "Unbound was NOT changed: ${old_image} keeps answering and nothing was rewritten"
        return 1
    fi
    if ! _dss_unbound_swap_rewrite || [[ "$(ds_unbound_declared_state)" != "current" ]]; then
        DS_UNBOUND_SWAP="blocked"
        DS_SECURITY_PROBLEMS+=("unbound definition not rewritten")
        _dsh_warn "Unbound's definition could not be moved to ${DS_UNBOUND_IMAGE} (see above) - ${old_image} keeps running"
        _dsh_fix "Settings of your own in that definition are never guessed at: change its image to ${DS_UNBOUND_IMAGE} and mount ./unbound/custom.conf.d as docker-compose.security.yml shows"
        return 1
    fi

    # The check before the rewrite mounted only custom.conf.d. Now that the definition names the new image, it is
    # checked again inside the service Compose defines (base file and override merged), which is what a recreate
    # loads: a mount of the owner's could put another unbound.conf in front of it. Only that check counts
    if ! ds_unbound_checkconf --service; then
        _dss_unbound_restore_copies || _dsh_fix "Restore the definition by hand from the copy named above before the next 'docker compose up'"
        DS_UNBOUND_SWAP="blocked"
        DS_SECURITY_PROBLEMS+=("unbound config with the service's own mounts")
        _dsh_warn "Unbound was NOT changed: inside its new definition, ${DS_UNBOUND_IMAGE} did not pass unbound-checkconf - ${old_image} keeps running"
        return 1
    fi

    _dss_unbound_record_replaced "${old_image}"
    if _dss_unbound_swap_start "${DS_UNBOUND_IMAGE}" full; then
        DS_UNBOUND_SWAP="done"
        _dss_unbound_swap_report "${old_image}"
        return 0
    fi
    DS_SECURITY_PROBLEMS+=("unbound move rolled back")
    _dss_unbound_swap_rollback "${old_image}" || DS_SECURITY_PROBLEMS+=("unbound rollback incomplete")
    return 1
}

# True when the move left Unbound out of this run's pull and start: it was
# blocked, already handled (moved or rolled back) by ds_unbound_migrate, or its
# rollback failed and only the owner may touch the resolver now
_dss_unbound_swap_handled() {
    case "${DS_UNBOUND_SWAP}" in
        blocked | done | rolled-back | rollback-failed) return 0 ;;
        *) return 1 ;;
    esac
}

#-------------------------------------------------------------------------------
# Function: ds_rollback_images
# Prints the local images a rollback needs, each once: the image the last
# checked Unbound move replaced (this run's, or the one an earlier run recorded
# in unbound/replaced-image - the mvance image, or a floating tag of the new
# one), any image in DS_RETIRED_IMAGES for Unbound, and any image whose tag
# says rollback (Suricata's or ntopng's copy from before an update). Some of
# them cannot be pulled again.
#-------------------------------------------------------------------------------
ds_rollback_images() {
    local entry glob ref want recorded file
    local -a wanted=() globs=()
    if [[ -n "${DS_UNBOUND_REPLACED_IMAGE}" ]]; then
        wanted+=("${DS_UNBOUND_REPLACED_IMAGE}")
    fi
    file="$(ds_monitoring_dir)/unbound/replaced-image"
    if [[ -r "${file}" ]]; then
        # Only images Docker lists are printed: what the file says is compared with them, never passed on
        IFS= read -r recorded <"${file}" || true
        if [[ -n "${recorded}" ]]; then
            wanted+=("${recorded}")
        fi
    fi
    for entry in "${DS_RETIRED_IMAGES[@]}"; do
        [[ "${entry%%=*}" == "unbound" ]] && globs+=("${entry#*=}")
    done
    while IFS= read -r ref; do
        # Any image tagged as a rollback copy (the image monitor's "rollback" images) is kept too
        if [[ "${ref}" == *rollback* ]]; then
            printf '%s\n' "${ref}"
            continue
        fi
        for want in "${wanted[@]}"; do
            if [[ "${ref}" == "${want}" ]]; then
                printf '%s\n' "${ref}"
                continue 2
            fi
        done
        for glob in "${globs[@]}"; do
            # The right-hand side is a glob
            # shellcheck disable=SC2053
            if [[ "${ref}" == ${glob} ]]; then
                printf '%s\n' "${ref}"
                continue 2
            fi
        done
    done < <(_dsh_docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null)
    return 0
}

#-------------------------------------------------------------------------------
# Function: ds_local_build_images
# Prints the known local-build images (DS_LOCAL_BUILD_IMAGE_GLOBS in
# stack_versions.sh) that are present, each once: the speedtest exporter and
# its candidate, the nightly scan's nmap, ntopng and the Fing agent's patched
# derivative. None of them exists in a registry, so a cleanup that removed
# one could not pull it back - and nmap, used only by a "docker run --rm"
# once a night, looks unused the rest of the time.
#-------------------------------------------------------------------------------
ds_local_build_images() {
    local ref
    while IFS= read -r ref; do
        if ds_is_local_build_image "${ref}"; then
            printf '%s\n' "${ref}"
        fi
    done < <(_dsh_docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null)
    return 0
}

#-------------------------------------------------------------------------------
# Function: ds_prune_unused_images
# Removes unused Docker images like "docker image prune --all -f" does - those no
# container, running or not, uses - except the images ds_rollback_images and
# ds_local_build_images list. Without such an image it is that command.
#-------------------------------------------------------------------------------
ds_prune_unused_images() {
    local id ref status=0
    local -a keep=() containers=() protected=() failed=()
    mapfile -t keep < <(ds_rollback_images; ds_local_build_images)
    if [[ ${#keep[@]} -eq 0 ]]; then
        _dsh_docker image prune --all -f
        return
    fi
    _dsh_info "Keeping the rollback and local-build image(s): ${keep[*]}"
    # Image ids a container uses, and the ids of the rollback images
    mapfile -t containers < <(_dsh_docker ps -aq 2>/dev/null)
    if [[ ${#containers[@]} -gt 0 ]]; then
        mapfile -t protected < <(_dsh_docker inspect --format '{{.Image}}' "${containers[@]}" 2>/dev/null)
    fi
    mapfile -t -O "${#protected[@]}" protected < <(_dsh_docker image inspect --format '{{.Id}}' "${keep[@]}" 2>/dev/null)
    while read -r id ref; do
        [[ -n "${id}" ]] || continue
        if printf '%s\n' "${protected[@]}" | grep -qxF "${id}"; then
            continue
        fi
        # An untagged image can only be named by its id
        [[ "${ref}" == *"<none>"* ]] && ref="${id}"
        _dsh_docker rmi "${ref}" >/dev/null 2>&1 || failed+=("${ref}")
    done < <(_dsh_docker images --no-trunc --format '{{.ID}} {{.Repository}}:{{.Tag}}' 2>/dev/null)
    # Once more: an image others are built on goes only after them. One still there is a failure
    for ref in "${failed[@]}"; do
        _dsh_docker image inspect "${ref}" >/dev/null 2>&1 || continue
        _dsh_docker rmi "${ref}" >/dev/null 2>&1 || status=1
    done
    return "${status}"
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
    # A re-run over an install that still has the old Unbound image moves it the
    # checked way (pulled and checked first, DNS verified after, rolled back on
    # a failure) - "up --no-recreate" below would otherwise leave an old
    # container running behind a definition that declares the new image
    ds_unbound_migrate || true
    if ! ds_security_ensure_override; then
        DS_SECURITY_PROBLEMS+=("compose override")
        return 1
    fi

    if _dss_unbound_swap_handled; then
        skip_unbound=true
    elif [[ "${DS_UNBOUND_SWAP}" != "custom" ]] && ds_monitoring_has_service unbound && ! ds_unbound_checkconf; then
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

# The services whose image is never pulled, one per line: ntopng by name
# (DS_LOCAL_BUILD_SERVICES), any service running a known local-build image
# (DS_LOCAL_BUILD_IMAGE_GLOBS - the live Pi's deathstar/speedtest-exporter;
# judged by the image the compose files declare, so the same service on its
# pinned registry image is still pulled) and any service with a build:
# section - they are built on the Pi - and a service the migration holds back,
# whose definition cannot take a newer image yet. ds_update_monitoring_stack
# leaves exactly these out of its pulls; _dss_up_services starts them under
# --pull never, so a start cannot try to download an image that is in no
# registry either.
_dss_never_pulled_services() {
    local svc image
    for svc in "${DS_LOCAL_BUILD_SERVICES[@]}"; do
        printf '%s\n' "${svc}"
    done
    while IFS=$'\t' read -r svc image; do
        if ds_is_local_build_image "${image}"; then
            printf '%s\n' "${svc}"
        fi
    done < <(ds_monitoring_service_images)
    ds_monitoring_buildable_services
    ds_migration_held_services "$(ds_monitoring_dir)"
}

# _dss_up_group <flag>... -- <service>...: one "up" of those services. If it fails
# they are retried one at a time, with the same flags and --no-deps, so a retry
# starts nothing else. The ones that still do not start go to DS_SECURITY_START_FAILED.
_dss_up_group() {
    local svc
    local -a flags=() retry_flags=()
    while [[ $# -gt 0 && "$1" != "--" ]]; do
        flags+=("$1")
        shift
    done
    shift
    [[ $# -gt 0 ]] || return 0
    if _dss_compose up "${flags[@]}" "$@"; then
        return 0
    fi
    _dsh_warn "Starting the stack failed - retrying one service at a time"
    retry_flags=("${flags[@]}")
    [[ " ${flags[*]} " == *" --no-deps "* ]] || retry_flags+=(--no-deps)
    for svc in "$@"; do
        _dss_compose up "${retry_flags[@]}" "${svc}" || DS_SECURITY_START_FAILED+=("${svc}")
    done
}

# Start the given services; if the whole start fails, retry one by one so a
# single broken service (an image that cannot be pulled, an address that cannot
# be bound) cannot stop the others. Leading flags: --no-recreate leaves
# containers that already exist alone (the install uses it; the update does
# not); --no-deps starts nothing the named services depend on (the restart after
# a migration uses it, so that Unbound is never started behind its checked move).
# The services that still would not start are left in DS_SECURITY_START_FAILED
# and in DS_SECURITY_PROBLEMS.
#
# "up" pulls an image that is missing, so the services whose image is never
# pulled (_dss_never_pulled_services) are started on their own, under --pull
# never: a missing image of theirs is a failed start, not a download. The others
# keep the default, so a fresh install still gets its images with the start.
# With nothing to keep apart it is one plain call. Split in two, both calls take
# --no-deps: a service that depends on a held one would otherwise start it again
# in a call that may pull. After a failed Unbound rollback every call takes it,
# so no dependency starts the resolver.
_dss_up_services() {
    local svc
    local -a flags=(-d --no-build) never_pulled=() sealed=() free=() unpullable=() pullable=() apart=(--no-deps)
    DS_SECURITY_START_FAILED=()
    while [[ "${1-}" == "--no-recreate" || "${1-}" == "--no-deps" ]]; do
        flags+=("$1")
        [[ "$1" != "--no-deps" ]] || apart=()
        shift
    done
    if [[ "${DS_UNBOUND_SWAP}" == "rollback-failed" && " ${flags[*]} " != *" --no-deps "* ]]; then
        flags+=(--no-deps)
        apart=()
    fi
    # "up" without a service name would start every service, including one the
    # caller left out on purpose
    [[ $# -gt 0 ]] || return 0
    mapfile -t never_pulled < <(_dss_never_pulled_services)
    for svc in "$@"; do
        if printf '%s\n' "${never_pulled[@]}" | grep -qx "${svc}"; then
            sealed+=("${svc}")
        else
            free+=("${svc}")
        fi
    done
    if [[ ${#sealed[@]} -eq 0 ]]; then
        _dss_up_group "${flags[@]}" -- "${free[@]}"
    else
        _dss_up_group "${flags[@]}" --pull never "${apart[@]}" -- "${sealed[@]}"
        [[ ${#free[@]} -eq 0 ]] || _dss_up_group "${flags[@]}" "${apart[@]}" -- "${free[@]}"
    fi
    if [[ ${#DS_SECURITY_START_FAILED[@]} -gt 0 ]]; then
        DS_SECURITY_PROBLEMS+=("could not start: ${DS_SECURITY_START_FAILED[*]}")
        _dsh_err "Could not start: ${DS_SECURITY_START_FAILED[*]}"
        for svc in "${DS_SECURITY_START_FAILED[@]}"; do
            if [[ " ${sealed[*]-} " == *" ${svc} "* ]]; then
                unpullable+=("${svc}")
            else
                pullable+=("${svc}")
            fi
        done
        [[ ${#pullable[@]} -eq 0 ]] || _dsh_fix "See why: cd $(ds_monitoring_dir) && docker compose up -d ${pullable[*]}"
        [[ ${#unpullable[@]} -eq 0 ]] || _dsh_fix "See why (this does not pull): cd $(ds_monitoring_dir) && docker compose up -d --no-build --pull never ${unpullable[*]}"
        return 1
    fi
    return 0
}

#-------------------------------------------------------------------------------
# Function: ds_update_monitoring_stack
# Updates every service of ~/internet-monitoring. An old Unbound goes first, by
# the checked move in ds_unbound_migrate (pulled and checked before anything
# stops, verified after, rolled back on a failure). ntopng is built locally (only
# when its inputs changed: ds_ntopng_build_if_changed) and never pulled - by name
# (DS_LOCAL_BUILD_SERVICES); a service running a known local-build image (the
# live Pi's deathstar/speedtest-exporter) is never pulled either - it is rebuilt
# from its local Dockerfile when its inputs change, and otherwise kept as it is,
# unless its definition carries a build: section, in which case the build below
# rebuilds it like any other buildable service; and so is any other service with
# a build: section;
# a service the migration holds back (its definition cannot take the newer image
# yet) is not pulled either, and is started under --pull never so the start
# cannot fetch it (_dss_up_services). The others are pulled one at a time. A
# failed build or pull never stops the rest, the stack is always started, and
# Unbound is only restarted with a config that passes unbound-checkconf - and is
# recreated when that config changed, so an edit is applied rather than only
# checked. Fills DS_SECURITY_PROBLEMS; returns 1 if there were any.
#-------------------------------------------------------------------------------
ds_update_monitoring_stack() {
    local dir svc image out rc skip_unbound=false check_unbound=true unbound_before unbound_after
    local -a services=() buildable=() held=() to_pull=() to_start=()
    local -A declared_image=()
    dir="$(ds_monitoring_dir)"
    DS_SECURITY_PROBLEMS=()
    DS_UNBOUND_RECREATED=false

    if [[ ! -f "${dir}/docker-compose.yml" ]]; then
        _dsh_warn "No ${dir}/docker-compose.yml - nothing to update"
        return 1
    fi

    unbound_before="$(_dss_unbound_cid)"
    ds_security_install_assets || DS_SECURITY_PROBLEMS+=("config files")
    ds_unbound_migrate || true
    if [[ "${DS_UNBOUND_SWAP}" == "none" && "$(ds_unbound_declared_state)" == "current" ]]; then
        # an install that was moved by hand keeps notes that name the old paths
        ds_unbound_refresh_rollback_notes
    fi
    if _dss_unbound_swap_handled; then
        skip_unbound=true
        check_unbound=false
    elif [[ "${DS_UNBOUND_SWAP}" == "custom" ]]; then
        # A definition this repo does not know: its settings may not live in
        # custom.conf.d, so they are not checked or applied here
        check_unbound=false
    fi
    ds_security_ensure_override || DS_SECURITY_PROBLEMS+=("compose override")

    mapfile -t services < <(ds_monitoring_services)
    while IFS=$'\t' read -r svc image; do
        [[ -n "${svc}" ]] && declared_image["${svc}"]="${image}"
    done < <(ds_monitoring_service_images)
    mapfile -t buildable < <(ds_monitoring_buildable_services)
    mapfile -t held < <(ds_migration_held_services "${dir}")
    if [[ ${#services[@]} -eq 0 ]]; then
        _dsh_err "Docker Compose could not read ${dir}/docker-compose.yml"
        DS_SECURITY_PROBLEMS+=("compose file")
        return 1
    fi

    for svc in "${buildable[@]}"; do
        if [[ "${svc}" == "ntopng" ]]; then
            if ! ds_ntopng_fetch_debs; then
                DS_SECURITY_PROBLEMS+=("ntopng packages")
            elif ! ds_ntopng_build_if_changed; then
                DS_SECURITY_PROBLEMS+=("build ntopng")
                _dsh_warn "The running ntopng container is left as it is"
            fi
            continue
        fi
        _dsh_info "Building ${svc} locally (it is never pulled)..."
        if ! _dss_compose build --pull "${svc}"; then
            DS_SECURITY_PROBLEMS+=("build ${svc}")
            _dsh_err "Building ${svc} failed - the running ${svc} container is left as it is"
        fi
    done

    for svc in "${services[@]}"; do
        [[ "${svc}" == "unbound" && "${skip_unbound}" == "true" ]] && continue
        if printf '%s\n' "${held[@]}" | grep -qx "${svc}"; then
            _dsh_warn "Not pulling ${svc}: its definition cannot take a newer image yet (see the compose check above) - it keeps the image it has"
            continue
        fi
        if ds_is_local_build "${svc}"; then
            # Named, not guessed from a build: section: a definition without one is neither built nor pulled
            printf '%s\n' "${buildable[@]}" | grep -qx "${svc}" \
                || _dsh_warn "${svc} has no build: section in the compose files, so it is neither built nor pulled - its image is left as it is"
            continue
        fi
        if ds_is_local_build_image "${declared_image[${svc}]:-}"; then
            # A known local build (deathstar/speedtest-exporter on the live Pi): it is in no
            # registry, so pulling it can only fail. With a build: section it was rebuilt
            # above; without one the image it has is kept, to be rebuilt by hand from its
            # local Dockerfile when its inputs change.
            if printf '%s\n' "${buildable[@]}" | grep -qx "${svc}"; then
                _dsh_info "Not pulling ${svc}: ${declared_image[${svc}]} is built locally (rebuilt above, never pulled)"
            else
                _dsh_info "Not pulling ${svc}: ${declared_image[${svc}]} is a local build, kept as it is (rebuild it from its local Dockerfile when its inputs change)"
            fi
            continue
        fi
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

    if [[ "${check_unbound}" == "true" ]] && printf '%s\n' "${services[@]}" | grep -qx unbound; then
        rc=0
        ds_unbound_checkconf || rc=$?
        if [[ "${rc}" -eq 1 ]]; then
            skip_unbound=true
            DS_SECURITY_PROBLEMS+=("unbound config invalid")
            _dsh_warn "Unbound was NOT restarted; fix the files in ${dir}/unbound/custom.conf.d/ (see unbound/ROLLBACK.txt)"
        elif [[ "${rc}" -ne 0 ]]; then
            skip_unbound=true
            DS_SECURITY_PROBLEMS+=("unbound config not checked")
            _dsh_warn "Unbound was NOT restarted: its settings could not be checked in its container, so it keeps running as it is"
        fi
    fi

    for svc in "${services[@]}"; do
        [[ "${svc}" == "unbound" && "${skip_unbound}" == "true" ]] && continue
        to_start+=("${svc}")
    done
    _dsh_info "Starting the stack with the updated images..."
    _dss_up_services "${to_start[@]}" || true
    # A plain "up" leaves a running Unbound alone while its image and Compose
    # definition are unchanged, so an edit to a file in custom.conf.d/ that
    # passed the check above would never be applied. Recreate Unbound on its own
    # in that case (recreate, not restart: unbound/ROLLBACK.txt explains why).
    if [[ "${check_unbound}" == "true" && "${skip_unbound}" != "true" ]] && printf '%s\n' "${services[@]}" | grep -qx unbound && _dss_unbound_config_is_newer; then
        _dsh_info "The Unbound settings in custom.conf.d/ changed since Unbound started - recreating Unbound to apply them"
        if ! _dss_compose up -d --no-build --force-recreate --no-deps unbound; then
            DS_SECURITY_PROBLEMS+=("could not recreate unbound")
            _dsh_err "Could not recreate Unbound - check: cd ${dir} && docker compose logs unbound"
        elif ! ds_security_wait_healthy unbound 90; then
            DS_SECURITY_PROBLEMS+=("unbound not healthy with the new config")
            _dsh_err "Unbound is not healthy with the edited files in ${dir}/unbound/custom.conf.d/"
            _dsh_fix "Put the previous settings back, then: cd ${dir} && docker compose up -d --force-recreate unbound (see ${dir}/unbound/ROLLBACK.txt)"
        fi
    fi
    unbound_after="$(_dss_unbound_cid)"
    # The checked move restarts Pi-hole itself, so it needs no advice afterwards
    if [[ -n "${unbound_before}" && "${unbound_before}" != "${unbound_after}" && "${DS_UNBOUND_SWAP}" != "done" && "${DS_UNBOUND_SWAP}" != "rolled-back" ]]; then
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
# container's settings (they include the API key). The local patched derivative
# (stack/internet-monitoring/fing/, told apart by its local.* labels) is never
# to be recreated from latest: only a moved base asks for a rebuild.
#-------------------------------------------------------------------------------
ds_update_fing_agent() {
    local running latest labels dockerfile
    DS_FING_STALE=false
    DS_FING_REBUILD=false
    if ! _dsh_docker inspect --format '{{.Name}}' "${DS_FING_CONTAINER}" >/dev/null 2>&1; then
        _dsh_info "No ${DS_FING_CONTAINER} container found - skipping the Fing agent"
        return 0
    fi
    _dsh_info "Pulling the Fing agent image (${DS_FING_IMAGE})..."
    if ! _dsh_docker pull --quiet "${DS_FING_IMAGE}" >/dev/null 2>&1; then
        _dsh_warn "Could not pull ${DS_FING_IMAGE} - keeping the image it has"
        return 1
    fi
    labels=$(_dsh_docker inspect --format '{{index .Config.Labels "local.candidate"}}|{{index .Config.Labels "local.base"}}' "${DS_FING_CONTAINER}" 2>/dev/null)
    if [[ "${labels}" == fing-apt-patched*'|'?* ]]; then
        dockerfile="$(ds_security_assets_dir)/fing/Dockerfile.fing-agent-patched"
        # Judged by the running image's own layers: the Dockerfile says what a next build would use
        running=$(_dsh_docker inspect --format '{{.Image}}' "${DS_FING_CONTAINER}" 2>/dev/null)
        running=$(_dsh_docker image inspect --format '{{join .RootFS.Layers " "}}' "${running}" 2>/dev/null)
        latest=$(_dsh_docker image inspect --format '{{join .RootFS.Layers " "}}' "${DS_FING_IMAGE}" 2>/dev/null)
        if [[ -n "${latest}" && "${running}" == "${latest} "* ]]; then
            _dsh_ok "Fing agent runs the local patched derivative of the current ${DS_FING_IMAGE} (bundled OpenSSL 1.0.2l stays unpatched)"
            return 0
        fi
        # shellcheck disable=SC2034  # read by update.sh
        DS_FING_REBUILD=true
        _dsh_warn "${DS_FING_IMAGE} is not the base of the local patched derivative ${DS_FING_CONTAINER} runs"
        _dsh_fix "Do not recreate it from ${DS_FING_IMAGE}: that drops the patches. Update the FROM digest in ${dockerfile}, rebuild the derivative and recreate from that"
        return 0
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
