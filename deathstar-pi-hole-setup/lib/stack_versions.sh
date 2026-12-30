#!/bin/bash
#===============================================================================
# File: stack_versions.sh
# Project: Death Star Pi-hole Setup
# Description: The one list of container images the Pi runs. Every tag below was
#              checked on the live Pi on 2026-12-19 (pihole and grafana:
#              2026-12-23; ntfy v2.41.0: 2026-12-30): it resolves to the image that was already running
#              and it exists for arm64.
#
#              Who reads it:
#                lib/stack_hardening.sh   migrates base compose files that still
#                                         carry an old or a floating tag
#                lib/security_stack.sh    the ntopng and Unbound image names
#                integrity-check.sh       fails when the compose template (static
#                                         YAML, it cannot source this file)
#                                         disagrees with the list, or when the
#                                         pinned-image table in README.md does
#
#              Changing a version:
#                1. edit its line in DS_STACK_IMAGES
#                2. for the five security services, edit the same tag in
#                   stack/internet-monitoring/docker-compose.security.yml
#                   (integrity-check.sh names the line it finds out of step)
#                3. paste the output of ds_stack_markdown_table between the
#                   stack-versions markers of README.md:
#                     source deathstar-pi-hole-setup/lib/stack_versions.sh && ds_stack_markdown_table
#                4. optional: add the tag being replaced to DS_RETIRED_IMAGES if
#                   update.sh should also move base compose files off it
#
#              Should be sourced by other scripts. Prints nothing by itself.
#
# Target Environment:
#   OS: Raspberry Pi OS aarch64 (Debian 13 "trixie")
#   Host: Raspberry Pi 5 Model B Rev 1.1
#   Shell: bash
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# Pipelines in command substitutions are intentional and guarded
# shellcheck disable=SC2312

#-------------------------------------------------------------------------------
# The list: <compose service>=<image>
#-------------------------------------------------------------------------------
# pihole and pihole-exporter live in ~/pi-hole/docker-compose.yml; the rest in
# ~/internet-monitoring/. ntopng has no registry image: it is built on the Pi
# from ./ntopng and must never be pulled. The speedtest exporter is abandoned
# upstream and stays for now, pinned by digest so that it cannot change under
# us: its maintained replacement renames the metrics, which would break the
# Grafana panels, and swapping it is a separate decision. The live Pi instead
# runs its own local rebuild of that exporter (deathstar/speedtest-exporter,
# built from ~/internet-monitoring/speedtest-exporter/): that image is a
# known local build (DS_LOCAL_SERVICE_IMAGES below), recognised as current
# and never pulled, while a fresh install still gets the pinned upstream
# image above until somebody replaces it the same way.
DS_STACK_IMAGES=(
    "pihole=pihole/pihole:2026.12.0"
    "pihole-exporter=ekofr/pihole-exporter:v1.4.0"
    "prometheus=prom/prometheus:v3.17.0"
    "grafana=grafana/grafana:13.4.1"
    "ping=prom/blackbox-exporter:v0.30.0"
    "nodeexp=prom/node-exporter:v1.13.1"
    "alertmanager=prom/alertmanager:v0.35.1"
    "ntfy=binwiederhier/ntfy:v2.41.0"
    "unbound=klutchell/unbound:1.26.3"
    "suricata=jasonish/suricata:8.0.9"
    "speedtest=miguelndecarvalho/speedtest-exporter:latest@sha256:f1064d49124c7fc45faabb87c6c876a2fd04e92b3dc14d4b871301217ba30fed"
    "ntopng=ntopng-arm64:7.1"
)

# Images that earlier versions of this repo, or the hand-edited base files that
# came before it, ran, which update.sh may replace with the pinned image of the
# same service: <compose service>=<shell glob matched against the whole image>.
# A floating tag (":latest", or no tag) of a listed service's own image is
# always treated as old and is not repeated here. Any other tag is somebody's
# own choice and is left alone.
DS_RETIRED_IMAGES=(
    "unbound=mvance/unbound-rpi:*"
    "suricata=jasonish/suricata:8.0"
    # This list's own pins until 2026-12-23, each replaced by a security release
    "pihole=pihole/pihole:2026.11.0"
    "grafana=grafana/grafana:13.4.0"
    "ntfy=binwiederhier/ntfy:v2.38.4"
    # Replaced 2026-12-30 by the v2.41.0 security release (via v2.40.0)
    "ntfy=binwiederhier/ntfy:v2.39.0"
)

# The Fing agent is started by hand, outside Compose, and update.sh pulls its
# newest image. It is one of the two named exceptions to "no :latest" (the other
# is the digest-pinned speedtest exporter above).
DS_FING_IMAGE="${DS_FING_IMAGE:-fing/fing-agent:latest}"

# Services that are built on the Pi from a local Dockerfile and have no registry
# image: they are never pulled, whatever the compose file says about them (a
# pull of ntopng-arm64 fails, and a "build:" section is not the only way a file
# can describe it).
DS_LOCAL_BUILD_SERVICES=(ntopng)

# A service whose pinned image above is a registry image, but which may instead
# run a known local build of it: <compose service>=<shell glob matched against
# the whole image>. Such an image is current (ds_image_state), is never pulled
# and is kept by the Docker cleanup, exactly like ntopng's; the pinned registry
# image stays current too, so a fresh install is still pulled and pinned as
# before. Any other image of the service is still somebody's own choice and is
# reported and left alone. The tag is the local build's own version, so it is
# matched by glob: rebuilding it (2.1.2-local3 -> -local4) needs no edit here.
DS_LOCAL_SERVICE_IMAGES=(
    "speedtest=deathstar/speedtest-exporter:*"
)

# Images built on the Pi that exist in no registry, as shell globs matched
# against the whole image reference: they are never pulled, and the Docker
# cleanup keeps them even when no container uses them at the time (the nmap
# image is only used by the nightly scan's "docker run --rm", so between scans
# it looks unused - and a pull of deathstar/nmap cannot bring it back). The
# speedtest candidate tag is the same build before it is promoted, kept for
# the same reason. ntopng is named here as well as by service above, so its
# image survives a cleanup while its container is gone. The Fing agent's
# patched derivative (stack/internet-monitoring/fing/) is a local build the
# same way: the running container protects its own tag, but a previous
# candidate tag looks unused and no registry can give it back.
DS_LOCAL_BUILD_IMAGE_GLOBS=(
    "deathstar/speedtest-exporter:*"
    "deathstar/speedtest-exporter-candidate:*"
    "deathstar/nmap:*"
    "ntopng-arm64:*"
    "fing-agent-patched:*"
)

#-------------------------------------------------------------------------------
# Tools installed outside the compose stacks, pinned here the same way
#-------------------------------------------------------------------------------
# Ansible: the "ansible" package from PyPI, which brings the collections
# internet-pi's requirements.yml lists, so nothing upgrades them separately.
# DS_ANSIBLE_VERSION is a FLOOR, not an exact pin: setup.sh and update.sh
# install it when the venv is missing or older, keep an equal version, and
# keep (with a warning) a newer version. They must never downgrade Ansible
# just because this floor has not been bumped yet (B-050: 15.1.0 -> 14.7.0).
# shellcheck disable=SC2034  # read by setup.sh and update.sh
DS_ANSIBLE_VERSION="15.1.0"
# PADD (Pi-hole's text dashboard): a release tag of pi-hole/PADD and the
# SHA-256 of its padd.sh, checked before the script replaces the installed one.
# Change both together: curl -fsSL <url> | sha256sum (the url is in
# ds_install_padd, lib/stack_hardening.sh)
# shellcheck disable=SC2034  # read by lib/stack_hardening.sh
DS_PADD_VERSION="v4.2.0"
# shellcheck disable=SC2034
DS_PADD_SHA256="5f62569868b9e081eba539c79c06e504cbb43a59cd0af052783e87b901ec2a24"

#-------------------------------------------------------------------------------
# Ansible floor helpers (B-050)
#-------------------------------------------------------------------------------
# Compare dotted numeric versions. Prints -1, 0 or 1; returns 2 for a version
# that is not dotted numeric (callers treat that as unknown and do not install
# over it, because an unparseable version could be newer than the floor).
ds_version_compare() {
    local left="${1#v}" right="${2#v}" i l r
    local -a left_parts right_parts
    [[ "${left}" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 2
    [[ "${right}" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 2
    IFS='.' read -r -a left_parts <<<"${left}"
    IFS='.' read -r -a right_parts <<<"${right}"
    local count=${#left_parts[@]}
    (( ${#right_parts[@]} > count )) && count=${#right_parts[@]}
    for ((i=0; i<count; i++)); do
        l=$((10#${left_parts[i]:-0}))
        r=$((10#${right_parts[i]:-0}))
        if (( l < r )); then printf '%s\n' "-1"; return 0; fi
        if (( l > r )); then printf '%s\n' "1"; return 0; fi
    done
    printf '%s\n' "0"
}

# Print older, equal, newer or unknown for an installed Ansible version
# against the floor (second argument defaults to DS_ANSIBLE_VERSION).
ds_ansible_floor_decision() {
    local installed="${1:-}" floor="${2:-${DS_ANSIBLE_VERSION}}" comparison
    [[ -n "${installed}" ]] || { printf '%s\n' "unknown"; return 0; }
    comparison=$(ds_version_compare "${installed}" "${floor}") || {
        printf '%s\n' "unknown"
        return 0
    }
    case "${comparison}" in
        -1) printf '%s\n' "older" ;;
        0) printf '%s\n' "equal" ;;
        1) printf '%s\n' "newer" ;;
        *) printf '%s\n' "unknown" ;;
    esac
}

# Print the ansible package version in a venv. Falls back to dist-info
# METADATA so a venv broken by a Python upgrade still reports its version
# before anything rebuilds (and potentially downgrades) it.
ds_ansible_installed_version() {
    local venv_dir="$1" version="" metadata
    if [[ -x "${venv_dir}/bin/python" ]]; then
        version=$("${venv_dir}/bin/python" -c \
            'import importlib.metadata as m; print(m.version("ansible"))' \
            2>/dev/null || true)
        if [[ -n "${version}" ]]; then
            printf '%s\n' "${version}"
            return 0
        fi
    fi
    for metadata in "${venv_dir}"/lib/python*/site-packages/ansible-*.dist-info/METADATA; do
        [[ -f "${metadata}" ]] || continue
        version=$(awk -F': ' '$1 == "Version" {print $2; exit}' "${metadata}" 2>/dev/null || true)
        if [[ -n "${version}" ]]; then
            printf '%s\n' "${version}"
            return 0
        fi
    done
    return 1
}

#-------------------------------------------------------------------------------
# Lookups
#-------------------------------------------------------------------------------

# Compose service names in the list, one per line
ds_stack_services() {
    local entry
    for entry in "${DS_STACK_IMAGES[@]}"; do
        printf '%s\n' "${entry%%=*}"
    done
}

# The pinned image of a compose service; fails when the service is not listed
ds_stack_image() {
    local entry
    for entry in "${DS_STACK_IMAGES[@]}"; do
        if [[ "${entry%%=*}" == "$1" ]]; then
            printf '%s\n' "${entry#*=}"
            return 0
        fi
    done
    return 1
}

# The image name without its tag and digest: "grafana/grafana:13.4.0" -> "grafana/grafana"
ds_image_repo() {
    local image="${1%%@*}"
    # A colon before the last slash belongs to a registry port, not to a tag
    if [[ "${image##*/}" == *:* ]]; then
        image="${image%:*}"
    fi
    printf '%s\n' "${image}"
}

# True when a compose service is built on the Pi and must never be pulled
ds_is_local_build() {
    local svc
    for svc in "${DS_LOCAL_BUILD_SERVICES[@]}"; do
        [[ "${svc}" == "$1" ]] && return 0
    done
    return 1
}

# True when an image reference is a known local build (DS_LOCAL_BUILD_IMAGE_GLOBS):
# it exists in no registry, so it must never be pulled and never be pruned away
ds_is_local_build_image() {
    local glob
    for glob in "${DS_LOCAL_BUILD_IMAGE_GLOBS[@]}"; do
        # Unquoted on purpose: the right-hand side is a glob
        # shellcheck disable=SC2053
        [[ "$1" == ${glob} ]] && return 0
    done
    return 1
}

# True when <service> running <image> is that service's known local build
# (DS_LOCAL_SERVICE_IMAGES), as opposed to its pinned registry image
ds_is_local_service_image() {
    local entry
    for entry in "${DS_LOCAL_SERVICE_IMAGES[@]}"; do
        # Unquoted on purpose: the right-hand side is a glob
        # shellcheck disable=SC2053
        if [[ "${entry%%=*}" == "$1" && "$2" == ${entry#*=} ]]; then
            return 0
        fi
    done
    return 1
}

# The tag of an image, empty when it has none: "grafana/grafana:13.4.0" -> "13.4.0"
ds_image_tag() {
    local image="${1%%@*}"
    if [[ "${image##*/}" == *:* ]]; then
        printf '%s\n' "${image##*:}"
    fi
}

#-------------------------------------------------------------------------------
# Function: ds_stack_markdown_table
# Prints the list as the Markdown table of README.md ("Pinned images"), in the
# order of DS_STACK_IMAGES. integrity-check.sh compares the table between the
# stack-versions markers of README.md with this output, line by line.
#-------------------------------------------------------------------------------
ds_stack_markdown_table() {
    local entry
    printf '| Compose service | Pinned image |\n'
    printf '|---|---|\n'
    for entry in "${DS_STACK_IMAGES[@]}"; do
        # The backticks are Markdown code spans, not command substitution
        # shellcheck disable=SC2016
        printf '| `%s` | `%s` |\n' "${entry%%=*}" "${entry#*=}"
    done
}

#-------------------------------------------------------------------------------
# Function: ds_image_state <service> <image>
# Says what an image: string found in a compose file means for a service:
#   current  exactly the pinned image, or that service's known local build
#            (DS_LOCAL_SERVICE_IMAGES - the live Pi's speedtest exporter)
#   old      a floating tag of that same image (":latest", or no tag and no
#            digest), or an image in DS_RETIRED_IMAGES: safe to replace
#   custom   anything else: somebody's own choice, never rewritten
#-------------------------------------------------------------------------------
ds_image_state() {
    local service="$1" image="$2" pinned entry tag
    if ! pinned="$(ds_stack_image "${service}")"; then
        echo "custom"
        return 0
    fi
    if [[ "${image}" == "${pinned}" ]]; then
        echo "current"
        return 0
    fi
    if ds_is_local_service_image "${service}" "${image}"; then
        echo "current"
        return 0
    fi
    tag="$(ds_image_tag "${image}")"
    if [[ "${image}" != *@* && ( -z "${tag}" || "${tag}" == "latest" ) \
        && "$(ds_image_repo "${image}")" == "$(ds_image_repo "${pinned}")" ]]; then
        echo "old"
        return 0
    fi
    for entry in "${DS_RETIRED_IMAGES[@]}"; do
        # Unquoted on purpose: the right-hand side is a glob
        # shellcheck disable=SC2053
        if [[ "${entry%%=*}" == "${service}" && "${image}" == ${entry#*=} ]]; then
            echo "old"
            return 0
        fi
    done
    echo "custom"
}

# Read by the scripts that source this file
# shellcheck disable=SC2034
DS_UNBOUND_IMAGE="$(ds_stack_image unbound)"
# shellcheck disable=SC2034
DS_NTOPNG_IMAGE="$(ds_stack_image ntopng)"
