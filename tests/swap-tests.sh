#!/bin/bash
#===============================================================================
# File: swap-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the checked Unbound swap and of the update around it
#              (lib/security_stack.sh): ds_unbound_migrate, ds_update_monitoring_stack
#              and ds_prune_unused_images, and of what the playbook path may do to
#              the compose files: ds_playbook_guard (the playbook is refused over
#              security services written into docker-compose.yml by hand, in
#              update.sh and in setup.sh) and the rules by which the override
#              renderer never declares a resolver the checked move did not verify.
#              A playbook run is simulated by replacing docker-compose.yml with
#              the file internet-pi renders from its own template.
#
#              The Pi is the house DNS server, so the order of events is what is
#              tested. A fake Docker records every call and answers as a
#              container would; the compose files, the migration rewriter and
#              the file handling are the real ones. For every outcome the tests
#              say what ran, in which order and what was left behind:
#
#                everything verifies     pull -> checkconf -> recreate Unbound ->
#                                        restart Pi-hole -> verify; one recreate
#                no DNSSEC / not healthy rolled back from the backup, byte for byte
#                config or pull rejected blocked: nothing is stopped
#                the live Pi             nothing is pulled, stopped or started
#                a second run            changes nothing
#
#              Nothing here talks to a daemon, pulls an image or touches a firewall.
#
# Usage: ./tests/swap-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# The fakes and the library are connected through globals and are called indirectly; the command
# substitutions in the assertions are compared, never checked.
# shellcheck disable=SC2034,SC2154,SC2312,SC2317

T_NAME="swap"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"
# shellcheck disable=SC1091
source "${T_PI}/lib/security_stack.sh"
# setup's ntopng step, faked below for every section but its own
REAL_ENSURE_IMAGE="$(declare -f ds_ntopng_ensure_image)"

FIX="${T_FIXTURES}/compose"
ASSET_CONF="${T_PI}/stack/internet-monitoring/unbound/custom.conf.d/deathstar.conf"
WORK="${T_TMP}/swap"
mkdir -p "${WORK}"
OLD_IMG="mvance/unbound-rpi:1.22.0"
NEW_IMG="$(ds_stack_image unbound)"

REAL_DOCKER="$(command -v docker || true)"
HAVE_COMPOSE=0
if [[ -n "${REAL_DOCKER}" ]] && "${REAL_DOCKER}" compose version >/dev/null 2>&1; then
    HAVE_COMPOSE=1
fi

#===============================================================================
# The fakes
#===============================================================================
sleep() { :; }
ds_wait_for_pihole_dns() { echo "wait-pihole-dns" >>"${LOG}"; return "${PIHOLE_DNS_RC:-0}"; }
ds_ntopng_fetch_debs() { return 0; }
ds_prometheus_wire_alerting() { return 0; }
ds_ntopng_ensure_image() { return 0; }
ds_suricata_ensure_rules() { return 0; }
# The library looks for dig before it asks Pi-hole; the asking is faked below, so the suite runs without it
dig() { :; }

# What Pi-hole itself answers when asked for a name
_dss_pihole_ask() {
    echo "pihole-ask $1" >>"${LOG}"
    if [[ "$1" == "dnssec-failed.org" && "${PIHOLE_MODE:-ok}" == "ok" ]]; then
        echo ";; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1"
    else
        printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n;; ANSWER SECTION:\n%s. 300 IN A 192.0.2.1\n' "$1"
    fi
}

# unbound-checkconf in the image: CHECKCONF_RC=1 makes it reject the settings. COMPOSE_CHECKCONF_RC=1 rejects them
# only in "compose run" (told apart by --no-deps), which is the one that sees the mounts of the service definition;
# 125 and above is Docker failing to run it at all
fake_checkconf() {
    local rc="${CHECKCONF_RC:-0}"
    echo "checkconf-called" >>"${LOG}"
    if [[ " $* " == *" -o port "* ]]; then
        echo 5335
        return 0
    fi
    [[ " $* " == *" --no-deps "* && -n "${COMPOSE_CHECKCONF_RC:-}" ]] && rc="${COMPOSE_CHECKCONF_RC}"
    if [[ "${rc}" -ge 125 ]]; then
        echo "docker: Error response from daemon: it could not be run" >&2
        return "${rc}"
    fi
    if [[ "${rc}" == 0 ]]; then
        echo "unbound-checkconf: no errors in /etc/unbound/unbound.conf"
        return 0
    fi
    echo "/etc/unbound/custom.conf.d/deathstar.conf:3: error: syntax error"
    echo "unbound-checkconf: 1 errors in configuration file"
    return 1
}

# The services the compose file says <service> depends on (the list form), one per line
fake_depends_on() {
    awk -v want="$1" '
        /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { svc = $1; sub(/:$/, "", svc); on = 0; next }
        svc == want && /^    depends_on:/ { on = 1; next }
        on && /^      - / { print $2; next }
        on { on = 0 }' docker-compose.yml
}

# What "up" does about an image that is not on this host (a file named after its service in ${ST}/absent): Compose
# pulls it, unless the call says "--pull never" - then the call fails. A call without --no-deps also starts what the
# services it names depend on, so it can pull their images too.
fake_up_images() {
    local pull=missing nodeps=false i svc dep
    local -a args=("$@") named=() started=()
    [[ -d "${ST}/absent" ]] || return 0
    for ((i = 1; i < ${#args[@]}; i++)); do
        case "${args[i]}" in
            --pull)
                pull="${args[i + 1]}"
                i=$((i + 1))
                ;;
            --no-deps) nodeps=true ;;
            -*) ;;
            *) named+=("${args[i]}") ;;
        esac
    done
    started=("${named[@]}")
    if [[ "${nodeps}" == false ]]; then
        for svc in "${named[@]}"; do
            while IFS= read -r dep; do started+=("${dep}"); done < <(fake_depends_on "${svc}")
        done
    fi
    for svc in "${started[@]}"; do
        [[ -f "${ST}/absent/${svc}" ]] || continue
        if [[ "${pull}" == never ]]; then
            echo "NO-IMAGE ${svc}" >>"${LOG}"
            return 1
        fi
        echo "IMPLICIT-PULL ${svc}" >>"${LOG}"
        rm -f "${ST}/absent/${svc}"
    done
}

# docker compose up: the Nth call fails when UP_FAIL_AT=N; recreating Unbound starts a new container
fake_up() {
    local n cur
    n="$(cat "${ST}/ups" 2>/dev/null || echo 0)"
    n=$((n + 1))
    echo "${n}" >"${ST}/ups"
    if [[ -n "${UP_FAIL_AT:-}" && "${n}" == "${UP_FAIL_AT}" ]]; then
        return 1
    fi
    fake_up_images "$@" || return 1
    if [[ " $* " == *" --force-recreate "* && ( " $* " == *" unbound "* || "$*" == *" unbound" ) ]]; then
        cur="$(cat "${ST}/cid" 2>/dev/null || echo cid-0)"
        echo "cid-$((${cur#cid-} + 1))" >"${ST}/cid"
        ds_monitoring_service_image unbound >"${ST}/image"
        # A container has the healthcheck of the definition it was recreated from: the distroless image has no
        # shell, so a CMD-SHELL one never passes there (the mvance image has a shell)
        if awk '/^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { on = ($1 == "unbound:") } on && !/^[[:space:]]*#/ && /CMD-SHELL/ { found = 1 } END { exit !found }' "${DIR}/docker-compose.yml"; then
            : >"${ST}/shell_healthcheck"
        else
            rm -f "${ST}/shell_healthcheck"
        fi
    fi
    return 0
}

# docker exec: Pi-hole's FTL answers its upstream list; Unbound answers drill, and only drill,
# with -p before @server (the other order silently asks port 53)
fake_exec() {
    local target i p=0 a=0 name mode img
    local -a args
    shift
    target="$1"
    shift
    if [[ "${target}" == "pihole" ]]; then
        [[ "$1" == "pihole-FTL" ]] && echo "${PIHOLE_UPSTREAMS:-[\"unbound#5335\"]}"
        return 0
    fi
    args=("$@")
    if [[ "${args[0]}" != "drill" ]]; then
        echo "NON-DRILL-EXEC ${args[*]}" >>"${LOG}"
        return 1
    fi
    for ((i = 0; i < ${#args[@]}; i++)); do
        [[ "${args[i]}" == "-p" ]] && p=${i}
        [[ "${args[i]}" == "@127.0.0.1" ]] && a=${i}
    done
    ((p > 0 && a > p)) || echo "BAD-DRILL-ORDER ${args[*]}" >>"${LOG}"
    name="${args[a + 1]}"
    echo "drill ${name}" >>"${LOG}"
    img="$(cat "${ST}/image" 2>/dev/null)"
    if [[ "${img}" == mvance* ]]; then
        mode="${ASK_OLD:-ok}"
    else
        mode="${ASK_NEW:-ok}"
    fi
    if [[ "${mode}" == "dead" ]]; then
        return 1
    fi
    if [[ "${name}" == "dnssec-failed.org" && "${mode}" == "ok" ]]; then
        echo ";; ->>HEADER<<- opcode: QUERY, rcode: SERVFAIL, id: 1"
    else
        printf ';; ->>HEADER<<- opcode: QUERY, rcode: NOERROR, id: 1\n;; ANSWER SECTION:\n%s. 300 IN A 192.0.2.1\n' "${name}"
    fi
}

fake_inspect() {
    local fmt target c
    fmt="$3"
    target="$4"
    case "${fmt}" in
        '{{.Id}}') [[ -f "${ST}/cid" ]] && cat "${ST}/cid" ;;
        '{{.Config.Image}}') cat "${ST}/image" 2>/dev/null ;;
        '{{.Image}}')
            shift 4
            for c in "${target}" "$@"; do grep "^${c} " "${ST}/cimg" 2>/dev/null | cut -d' ' -f2; done
            ;;
        *Health*)
            if [[ "$(cat "${ST}/image" 2>/dev/null)" == klutchell* && ( -n "${HEALTH_NEW_BAD:-}" || -f "${ST}/shell_healthcheck" ) ]]; then
                echo starting
            else
                echo healthy
            fi
            ;;
        '{{.State.StartedAt}}') echo "${STARTED_AT:-$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)}" ;;
        *) ;;
    esac
}

# Without Compose installed, "docker compose config" is answered from the base file alone:
# its services, their images and ntopng's build section (when the base file has one)
fake_compose_config() {
    local svc image
    case "$*" in
        *" -q"*) return 0 ;;
        *"--services"*) _dsm_list_images docker-compose.yml | cut -f1 ;;
        *)
            printf 'services:\n'
            _dsm_list_images docker-compose.yml | while IFS=$'\t' read -r svc image _; do
                printf '  %s:\n    image: %s\n' "${svc}" "${image}"
                [[ "${svc}" != "ntopng" ]] || awk '
                    /^  ntopng:/ { on = 1; next }
                    /^  [A-Za-z0-9_.-]+:/ { on = 0 }
                    on && /^    build:/ { build = 1; print; next }
                    build && /^      / { print; next }
                    { build = 0 }' docker-compose.yml
            done
            ;;
    esac
}

_dsh_docker() {
    local sub="$1" prefix
    # A compose project's config is read, not acted on, so it is not logged
    if [[ "${sub}" == "compose" ]]; then
        case "$2" in
            config | -f)
                if [[ "${HAVE_COMPOSE}" == "1" ]]; then
                    "${REAL_DOCKER}" "$@"
                else
                    shift
                    fake_compose_config "$@"
                fi
                return
                ;;
            ps) ;;
            *) echo "docker $*" >>"${LOG}" ;;
        esac
    else
        case "${sub}" in
            inspect | exec | container) ;;
            *) echo "docker $*" >>"${LOG}" ;;
        esac
    fi
    case "${sub}" in
        compose)
            shift
            case "$1" in
                ps) [[ -f "${ST}/cid" ]] && cat "${ST}/cid" ;;
                up) fake_up "$@" ;;
                run)
                    # STATIC_IP: the definition gives Unbound an address that the running one holds
                    if [[ -n "${STATIC_IP:-}" ]]; then
                        echo "Error response from daemon: failed to set up container networking: Address already in use" >&2
                        return 1
                    fi
                    fake_checkconf "$@"
                    ;;
                --project-directory)
                    # the retry: --project-directory <dir> -f <resolved> -f <no network> run ...
                    cat "$6" >>"${LOG}"
                    fake_checkconf "$@"
                    ;;
                build) [[ -z "${BUILD_FAIL:-}" ]] ;;
                *) return 0 ;;
            esac
            ;;
        pull) [[ -z "${PULL_FAIL:-}" ]] ;;
        run) fake_checkconf "$@" ;;
        inspect) fake_inspect "$@" ;;
        exec) fake_exec "$@" ;;
        container) return 0 ;;
        # "buildx imagetools inspect": the registry's digest of a base image, when the scenario gives one
        buildx) cat "${ST}/base_digest" 2>/dev/null ;;
        image)
            shift
            if [[ "$1" == "inspect" && "$*" == *"--format"* ]]; then
                shift 3
                for prefix in "$@"; do grep " ${prefix}$" "${ST}/images" | cut -d' ' -f1; done
            elif [[ "$1" == "inspect" && "$2" == "${DS_NTOPNG_IMAGE}" && -f "${ST}/no_ntopng_image" ]]; then
                return 1
            fi
            return 0
            ;;
        images)
            if [[ "$*" == *"--no-trunc"* ]]; then
                cat "${ST}/images" 2>/dev/null
            else
                cut -d' ' -f2 "${ST}/images" 2>/dev/null
            fi
            ;;
        ps) cut -d' ' -f1 "${ST}/cimg" 2>/dev/null ;;
        *) return 0 ;;
    esac
}

#===============================================================================
# Scenario helpers
#===============================================================================
# setup_home <fixture> <image running now | none> <name>: a home with that base file and a running resolver
setup_home() {
    local fixture="$1" running="$2" name="$3"
    HOME_DIR="${WORK}/${name}"
    rm -rf "${HOME_DIR:?}"
    export DS_CONFIG_DIR="${HOME_DIR}"
    DIR="${HOME_DIR}/internet-monitoring"
    mkdir -p "${DIR}/grafana" "${DIR}/ntopng" "${DIR}/unbound" "${HOME_DIR}/pi-hole"
    cp "${FIX}/${fixture}" "${DIR}/docker-compose.yml"
    : >"${DIR}/grafana/config.monitoring"
    printf 'FROM scratch\n' >"${DIR}/ntopng/Dockerfile"
    printf 'server:\n    port: 5335\n' >"${DIR}/unbound/unbound.conf"
    ST="${HOME_DIR}/.state"
    mkdir -p "${ST}"
    LOG="${HOME_DIR}/.log"
    : >"${LOG}"
    if [[ "${running}" != none ]]; then
        echo cid-1 >"${ST}/cid"
        echo "${running}" >"${ST}/image"
    fi
    unset ASK_NEW ASK_OLD PULL_FAIL CHECKCONF_RC UP_FAIL_AT HEALTH_NEW_BAD STARTED_AT PIHOLE_MODE PIHOLE_DNS_RC PIHOLE_UPSTREAMS
    unset COMPOSE_CHECKCONF_RC BUILD_FAIL STATIC_IP
    DS_UNBOUND_SWAP="none"
    DS_SECURITY_PROBLEMS=()
}

# install_current_config: the shipped settings, as setup leaves them
install_current_config() {
    mkdir -p "${DIR}/unbound/custom.conf.d"
    cp "${ASSET_CONF}" "${DIR}/unbound/custom.conf.d/"
}

# hold_prometheus: Prometheus on a floating tag with its console flags written as one scalar. The migration cannot take
# them out, so it holds the service: a newer image must not be pulled under it
hold_prometheus() {
    sed -i 's#image: prom/prometheus:v[0-9.]*#image: prom/prometheus:latest#' "${DIR}/docker-compose.yml"
    awk '
        /^    command:$/ && svc == "prometheus" { print "    command: --config.file=/etc/prometheus/prometheus.yml --web.console.libraries=/x"; skip = 1; next }
        skip && /^      - / { next }
        { skip = 0 }
        /^  [a-z-]+:$/ { svc = $1; sub(/:$/, "", svc) }
        { print }' "${DIR}/docker-compose.yml" >"${DIR}/x.yml" && mv "${DIR}/x.yml" "${DIR}/docker-compose.yml"
}

# ntopng_image_only: ntopng without its build: section, so only its name keeps it from being pulled
ntopng_image_only() {
    awk '
        /^    build:$/ && svc == "ntopng" { skip = 2; next }
        skip > 0 { skip--; next }
        /^  [a-z-]+:$/ { svc = $1; sub(/:$/, "", svc) }
        { print }' "${DIR}/docker-compose.yml" >"${DIR}/x.yml" && mv "${DIR}/x.yml" "${DIR}/docker-compose.yml"
}

# image_absent <service>...: the image of each service is not on this host
image_absent() {
    local svc
    mkdir -p "${ST}/absent"
    for svc in "$@"; do : >"${ST}/absent/${svc}"; done
}

# The "up" calls that name a service (the one that recreates Unbound is not one of them)
up_calls_naming() { grep -E '^docker compose up ' "${LOG}" | grep -v -- '--force-recreate' | grep -E " $1( |\$)" || true; }

# Every "up" that names the service says --pull never (and there is one): its image cannot be pulled by the stack's start
up_never_pulls() {
    local calls
    calls="$(up_calls_naming "$1")"
    [[ -n "${calls}" ]] && ! grep -qv -- '--pull never' <<<"${calls}"
}

# An "up" that names the service does not say --pull never: Compose may pull its image if it is missing
up_may_pull() { up_calls_naming "$1" | grep -qv -- '--pull never'; }

# run_swap <out file>: the swap, with its output kept
run_swap() {
    ds_unbound_migrate >"$1" 2>&1
    RC=$?
}

logged() { grep -qE -- "$1" "${LOG}"; }
count() { grep -cE -- "$1" "${LOG}" || true; }
line_of() { grep -nE -- "$1" "${LOG}" | head -n 1 | cut -d: -f1; }

# override_declaring <image> <name>: a home whose generated override declares <image> for Unbound, as an earlier
# setup left it, with that resolver running. The override is rendered before the resolver is started: rendered
# with it running and nothing declaring it, the template's Unbound is held back (that is tested below).
override_declaring() {
    setup_home internet-pi-fresh.yml none "$2"
    ds_security_ensure_override >/dev/null 2>&1
    sed -i "s#image: ${NEW_IMG}#image: $1#" "${DIR}/docker-compose.override.yml"
    echo cid-1 >"${ST}/cid"
    echo "$1" >"${ST}/image"
}

# before <a> <b>: the first call matching a was made before the first matching b
before() {
    local a b
    a="$(line_of "$1")"
    b="$(line_of "$2")"
    [[ -n "${a}" && -n "${b}" && "${a}" -lt "${b}" ]]
}

backup_count() { compgen -G "${DIR}/$1.bak.*" | wc -l | tr -d ' '; }
first_backup() { compgen -G "${DIR}/$1.bak.*" | head -n 1; }

# The plain "up" of the stack names every service but Unbound
up_without_unbound() {
    local ups
    ups="$(grep -E '^docker compose up -d --no-build ' "${LOG}" | grep -v -- '--force-recreate')"
    [[ -n "${ups}" ]] && ! grep -q ' unbound' <<<"${ups}"
}

# The project as Compose resolves it, project path removed
resolved_model() {
    (cd "$1" && "${REAL_DOCKER}" compose -p t config 2>&1) | sed "s#$1##g"
}

# What a playbook run does to the monitoring directory (update_via_playbook, setup.sh's run_ansible_playbook): the
# override is set aside, docker-compose.yml is replaced by the file internet-pi renders from its own template - none of
# the five services in it - and the override is put back and checked again, as restore_security_override does
simulate_playbook() {
    ds_security_override_pause >/dev/null 2>&1
    cp "${FIX}/internet-pi-fresh.yml" "${DIR}/docker-compose.yml"
    ds_security_override_resume >"${WORK}/playbook.out" 2>&1
    ds_security_ensure_override >>"${WORK}/playbook.out" 2>&1
}

# The volumes ntfy uses, as the override or the base declares them
ntfy_volumes() { grep -hE '(ntfy_[a-z]+)' "$@" 2>/dev/null | grep -oE 'ntfy_[a-z]+' | sort -u | tr '\n' ' '; }

#===============================================================================
t_section "an old hand-edited base, everything verifies"
#===============================================================================
setup_home monitoring-old.yml "${OLD_IMG}" s1
cp "${DIR}/docker-compose.yml" "${WORK}/s1.orig"
OUT="${WORK}/s1.out"
run_swap "${OUT}"
t_eq "returns 0" "${RC}" 0
t_eq "swap is done" "${DS_UNBOUND_SWAP}" "done"
t_eq "the base file was the one edited" "${DS_UNBOUND_WHERE}" base
t_ok "the new image is pulled before anything is checked" before '^docker pull --quiet klutchell' '^checkconf-called'
t_ok "its config is checked before anything stops" before '^checkconf-called' '^docker compose up -d --no-build --force-recreate --no-deps unbound'
t_ok "Unbound is recreated before Pi-hole restarts" before '^docker compose up -d --no-build --force-recreate --no-deps unbound' '^docker restart pihole'
t_ok "Pi-hole restarts before DNSSEC is verified" before '^docker restart pihole' '^drill dnssec-failed.org'
t_ok "dnssec-failed.org is asked of Unbound" logged '^drill dnssec-failed.org'
t_ok "and of Pi-hole" logged '^pihole-ask dnssec-failed.org'
t_eq "Unbound is recreated exactly once" "$(count '^docker compose up .*unbound')" 1
t_not "drill is always called by name with -p before @server" logged 'BAD-DRILL-ORDER|NON-DRILL-EXEC'
t_not "ntopng is never pulled" logged 'pull.*ntopng'
t_not "nothing is pruned or removed in the run that migrates" logged 'prune|rmi'
t_ok "the base now declares the pinned image" grep -q "image: ${NEW_IMG}" "${DIR}/docker-compose.yml"
t_not "and no mvance image" grep -q 'image: mvance' "${DIR}/docker-compose.yml"
t_eq "one backup of the base" "$(backup_count docker-compose.yml)" 1
t_ok "the backup is the base as it was" cmp -s "${WORK}/s1.orig" "$(first_backup docker-compose.yml)"
t_ok "the old unbound.conf stays where it was, for the rollback" test -f "${DIR}/unbound/unbound.conf"
t_ok "the shipped settings are installed" cmp -s "${ASSET_CONF}" "${DIR}/unbound/custom.conf.d/deathstar.conf"
t_ok "ROLLBACK.txt is installed" test -f "${DIR}/unbound/ROLLBACK.txt"
t_ok "the exact rollback command is printed" grep -q \
    'cp -p .*docker-compose.yml.bak.* .*docker-compose.yml && cd .* && docker compose up -d --force-recreate --no-deps unbound && docker restart pihole' "${OUT}"
if [[ "${HAVE_COMPOSE}" == "1" ]]; then
    mkdir -p "${WORK}/s1cur/grafana" "${WORK}/s1cur/ntopng"
    grep -v 'audit-shim.conf' "${FIX}/monitoring-current.yml" >"${WORK}/s1cur/docker-compose.yml"
    : >"${WORK}/s1cur/grafana/config.monitoring"
    cp "${DIR}/ntopng/Dockerfile" "${WORK}/s1cur/ntopng/Dockerfile"
    t_eq "Compose resolves it to what today's base resolves to" "$(resolved_model "${DIR}" | md5sum)" "$(resolved_model "${WORK}/s1cur" | md5sum)"
else
    t_skip "Compose resolves it to what today's base resolves to" "docker compose is not installed"
fi
: >"${LOG}"
run_swap "${WORK}/s1.out2"
t_eq "second run: nothing to swap" "${DS_UNBOUND_SWAP}" none
t_not "second run: nothing pulled, stopped or started" logged '^docker (pull|restart|compose up|compose pull|run )'
t_eq "second run: no second backup" "$(backup_count docker-compose.yml)" 1

#===============================================================================
t_section "the new resolver does not enforce DNSSEC: rolled back"
#===============================================================================
setup_home monitoring-old.yml "${OLD_IMG}" s2
cp "${DIR}/docker-compose.yml" "${WORK}/s2.orig"
export ASK_NEW=no-dnssec
run_swap "${WORK}/s2.out"
t_eq "returns 1" "${RC}" 1
t_eq "swap is rolled back" "${DS_UNBOUND_SWAP}" rolled-back
t_ok "the base is restored byte for byte" cmp -s "${WORK}/s2.orig" "${DIR}/docker-compose.yml"
t_eq "Unbound is recreated twice: the new one, then the old one again" "$(count '^docker compose up .*unbound')" 2
t_eq "the old image is the one running" "$(cat "${ST}/image")" "${OLD_IMG}"
t_eq "Pi-hole is restarted after each recreate" "$(count '^docker restart pihole')" 2
t_ok "the old unbound.conf is still there" test -f "${DIR}/unbound/unbound.conf"
t_has "the problem is recorded" "${DS_SECURITY_PROBLEMS[*]}" "rolled"
t_ok "the report says the old resolver runs again" grep -q 'runs again and DNS answers' "${WORK}/s2.out"
t_not "nothing is pruned or removed" logged 'prune|rmi'

t_section "Unbound never gets healthy: rolled back"
setup_home monitoring-old.yml "${OLD_IMG}" s2b
cp "${DIR}/docker-compose.yml" "${WORK}/s2b.orig"
export HEALTH_NEW_BAD=1
run_swap "${WORK}/s2b.out"
t_eq "swap is rolled back" "${DS_UNBOUND_SWAP}" rolled-back
t_ok "the base is restored" cmp -s "${WORK}/s2b.orig" "${DIR}/docker-compose.yml"
t_eq "Pi-hole is restarted once, after the old resolver is back" "$(count '^docker restart pihole')" 1

t_section "the rollback itself fails: loud, with a pointer"
setup_home monitoring-old.yml "${OLD_IMG}" s2c
export ASK_NEW=no-dnssec UP_FAIL_AT=2
run_swap "${WORK}/s2c.out"
t_eq "returns 1" "${RC}" 1
t_ok "it says the rollback did not complete" grep -q 'ROLLBACK DID NOT COMPLETE' "${WORK}/s2c.out"
t_eq "an unverified rollback is recorded as failed" "${DS_UNBOUND_SWAP}" "rollback-failed"
t_ok "and points at ROLLBACK.txt" grep -q 'ROLLBACK.txt' "${WORK}/s2c.out"
t_has "the problem is recorded" "${DS_SECURITY_PROBLEMS[*]}" "incomplete"

#===============================================================================
t_section "the new image's checkconf rejects the settings: blocked, nothing stops"
#===============================================================================
setup_home monitoring-old.yml "${OLD_IMG}" s3
cp "${DIR}/docker-compose.yml" "${WORK}/s3.orig"
export CHECKCONF_RC=1
run_swap "${WORK}/s3.out"
t_eq "returns 1" "${RC}" 1
t_eq "swap is blocked" "${DS_UNBOUND_SWAP}" blocked
t_not "nothing is recreated" logged '^docker compose up'
t_not "Pi-hole is not restarted" logged '^docker restart'
t_ok "the base is untouched" cmp -s "${WORK}/s3.orig" "${DIR}/docker-compose.yml"
t_eq "no backup is taken" "$(backup_count docker-compose.yml)" 0
t_eq "the old resolver is still the one running" "$(cat "${ST}/image")" "${OLD_IMG}"

# PR #5 review: the settings were checked with custom.conf.d alone, before the definition moved to the new image. A
# mount of the owner's can make the same settings fail once the service is recreated
t_section "the new definition's own mounts do not pass checkconf: put back, nothing stops"
setup_home monitoring-old.yml "${OLD_IMG}" s3b
cp "${DIR}/docker-compose.yml" "${WORK}/s3b.orig"
export COMPOSE_CHECKCONF_RC=1
run_swap "${WORK}/s3b.out"
t_eq "returns 1" "${RC}" 1
t_eq "swap is blocked" "${DS_UNBOUND_SWAP}" blocked
t_ok "the definition is put back byte for byte" cmp -s "${WORK}/s3b.orig" "${DIR}/docker-compose.yml"
t_not "nothing is recreated" logged '^docker compose up'
t_eq "the old resolver is still the one running" "$(cat "${ST}/image")" "${OLD_IMG}"
t_has "the problem is recorded" "${DS_SECURITY_PROBLEMS[*]}" "the service's own mounts"
unset COMPOSE_CHECKCONF_RC

# PR #6 review: when Compose could not run the check, a pass by the host's own unbound-checkconf let the swap go on
t_section "the new definition cannot be checked: put back, whatever this host says"
setup_home monitoring-old.yml "${OLD_IMG}" s3c
cp "${DIR}/docker-compose.yml" "${WORK}/s3c.orig"
export COMPOSE_CHECKCONF_RC=125
# this host's unbound-checkconf accepts the settings
unbound-checkconf() {
    if [[ "$1" == "-o" ]]; then echo 5335; else echo "unbound-checkconf: no errors in $1"; fi
}
run_swap "${WORK}/s3c.out"
t_eq "returns 1" "${RC}" 1
t_eq "swap is blocked" "${DS_UNBOUND_SWAP}" blocked
t_ok "the definition is put back byte for byte" cmp -s "${WORK}/s3c.orig" "${DIR}/docker-compose.yml"
t_not "nothing is recreated" logged '^docker compose up'
t_eq "the old resolver is still the one running" "$(cat "${ST}/image")" "${OLD_IMG}"
setup_home monitoring-current.yml "${NEW_IMG}" s3d
install_current_config
export STARTED_AT="2020-01-01T00:00:00Z" COMPOSE_CHECKCONF_RC=125
ds_update_monitoring_stack >"${WORK}/s3d.out" 2>&1
t_not "an update does not recreate Unbound over settings it could not check" logged 'force-recreate'
t_has "and says they were not checked, not that they are wrong" "${DS_SECURITY_PROBLEMS[*]}" "unbound config not checked"
unset -f unbound-checkconf
unset COMPOSE_CHECKCONF_RC STARTED_AT

t_section "a static address the running Unbound holds: the same definition is checked without a network"
setup_home monitoring-current.yml "${NEW_IMG}" s3e
install_current_config
export STARTED_AT="2020-01-01T00:00:00Z" STATIC_IP=1
ds_update_monitoring_stack >"${WORK}/s3e.out" 2>&1
t_ok "the retry runs the resolved definition without any network" logged '^    network_mode: none'
t_ok "it passes, so the edited settings are applied" logged '^docker compose up .*--force-recreate.*unbound'
t_lacks "and nothing is reported" "${DS_SECURITY_PROBLEMS[*]}" "unbound"
setup_home monitoring-current.yml "${NEW_IMG}" s3f
install_current_config
export STARTED_AT="2020-01-01T00:00:00Z" STATIC_IP=1 CHECKCONF_RC=1
ds_update_monitoring_stack >"${WORK}/s3f.out" 2>&1
t_has "bad settings are still found bad there" "${DS_SECURITY_PROBLEMS[*]}" "unbound config invalid"
unset CHECKCONF_RC STARTED_AT STATIC_IP

t_section "the pull fails: blocked before any check"
setup_home monitoring-old.yml "${OLD_IMG}" s4
cp "${DIR}/docker-compose.yml" "${WORK}/s4.orig"
export PULL_FAIL=1
run_swap "${WORK}/s4.out"
t_eq "swap is blocked" "${DS_UNBOUND_SWAP}" blocked
t_not "no checkconf" logged 'checkconf-called'
t_not "nothing is recreated" logged '^docker compose up'
t_ok "the base is untouched" cmp -s "${WORK}/s4.orig" "${DIR}/docker-compose.yml"

#===============================================================================
t_section "the live Pi (today's base, klutchell running): nothing happens"
#===============================================================================
setup_home monitoring-current.yml "${NEW_IMG}" s5
cp "${DIR}/docker-compose.yml" "${WORK}/s5.orig"
run_swap "${WORK}/s5.out"
t_eq "returns 0" "${RC}" 0
t_eq "nothing to swap" "${DS_UNBOUND_SWAP}" none
t_not "nothing is pulled, stopped, started or run" logged '^docker (pull|restart|compose up|compose pull|run )'
t_ok "the compose file is untouched" cmp -s "${WORK}/s5.orig" "${DIR}/docker-compose.yml"
t_eq "no backup" "$(backup_count docker-compose.yml)" 0
t_eq "and no output at all" "$(wc -c <"${WORK}/s5.out" | tr -d ' ')" 0

t_section "declared current, but the running container is still mvance: blocked, left running"
setup_home monitoring-current.yml "${OLD_IMG}" s6
run_swap "${WORK}/s6.out"
t_eq "returns 1" "${RC}" 1
t_eq "swap is blocked" "${DS_UNBOUND_SWAP}" blocked
t_not "nothing is recreated" logged '^docker compose up'
t_ok "the manual command is printed" grep -q 'docker compose up -d --force-recreate --no-deps unbound && docker restart pihole' "${WORK}/s6.out"

t_section "a tag of the new image that this repo does not pin: the owner's own, left alone"
setup_home monitoring-current.yml "klutchell/unbound:1.25.0" s7
sed -i 's#image: klutchell/unbound:[0-9.]*#image: klutchell/unbound:1.25.0#' "${DIR}/docker-compose.yml"
run_swap "${WORK}/s7.out"
t_eq "swap is custom" "${DS_UNBOUND_SWAP}" custom
t_not "nothing happened" logged '^docker (pull|restart|compose up|run )'

t_section "the mvance image with settings this repo does not know: blocked, nothing stops"
setup_home monitoring-old.yml "${OLD_IMG}" s8
awk '{ print } /^  unbound:/ { print "    cap_add: [NET_ADMIN]" }' "${DIR}/docker-compose.yml" >"${DIR}/x.yml" && mv "${DIR}/x.yml" "${DIR}/docker-compose.yml"
cp "${DIR}/docker-compose.yml" "${WORK}/s8.orig"
run_swap "${WORK}/s8.out"
t_eq "swap is blocked" "${DS_UNBOUND_SWAP}" blocked
t_eq "returns 1" "${RC}" 1
t_not "nothing is recreated" logged '^docker compose up'
t_ok "the owner's setting is still there" grep -qF 'cap_add: [NET_ADMIN]' "${DIR}/docker-compose.yml"
t_ok "and so is the old image" grep -qF "image: ${OLD_IMG}" "${DIR}/docker-compose.yml"
t_ok "the owner is told what to do, and that nothing was guessed" grep -q 'never guessed at' "${WORK}/s8.out"

t_section "a custom Unbound image of the owner's own: left alone"
setup_home monitoring-custom.yml "ghcr.io/example/unbound:custom" s8b
run_swap "${WORK}/s8b.out"
t_eq "swap is custom" "${DS_UNBOUND_SWAP}" custom
t_not "nothing happened" logged '^docker (pull|restart|compose up|run )'

#===============================================================================
t_section "a floating klutchell tag: the definition is judged too, before anything stops"
#===============================================================================
# The image is distroless: a shell healthcheck can never pass in it. Repinning the tag and leaving that healthcheck in
# place made the swap roll back, and the rollback - the same definition, the same image - waited on a health that
# never came: "the rollback did not complete" at every update, on a resolver that answered DNS the whole time.

# unbound_variant <image> <healthcheck test>: the base file's resolver on that image with that healthcheck. The
# container that is running was created from the definition, so it has the same healthcheck.
unbound_variant() {
    awk -v img="$1" -v hc="$2" '
        /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { in_unbound = ($1 == "unbound:") }
        in_unbound && /^    image:/ { print "    image: " img; next }
        in_unbound && /^      test:/ { print "      test: " hc; next }
        { print }' "${DIR}/docker-compose.yml" >"${DIR}/x.yml" && mv "${DIR}/x.yml" "${DIR}/docker-compose.yml"
    if [[ "$2" == *CMD-SHELL* ]]; then : >"${ST}/shell_healthcheck"; fi
}
SHELL_HC='["CMD-SHELL", "drill -p 5335 @127.0.0.1 cloudflare.com || exit 1"]'
GOOD_HC='["CMD", "drill", "-p", "5335", "@127.0.0.1", "cloudflare.com", "A"]'

setup_home monitoring-current.yml "klutchell/unbound:latest" k1
unbound_variant "klutchell/unbound:latest" "${SHELL_HC}"
cp "${DIR}/docker-compose.yml" "${WORK}/k1.orig"
run_swap "${WORK}/k1.out"
t_eq "latest + a shell healthcheck: returns 0" "${RC}" 0
t_eq "the swap is done" "${DS_UNBOUND_SWAP}" "done"
t_eq "Unbound is recreated exactly once" "$(count '^docker compose up .*--force-recreate.*unbound')" 1
t_not "and no rollback is needed" grep -q 'Rolling Unbound back' "${WORK}/k1.out"
t_eq "the resolver runs the pinned image" "$(cat "${ST}/image")" "${NEW_IMG}"
t_not "the shell healthcheck is gone from the file (its comment names it)" grep -qE '^[^#]*CMD-SHELL' "${DIR}/docker-compose.yml"
t_ok "the template's is there, drill's options before @server" grep -qF "test: ${GOOD_HC}" "${DIR}/docker-compose.yml"
t_ok "the backup is the base as it was" cmp -s "${WORK}/k1.orig" "$(first_backup docker-compose.yml)"
t_ok "Pi-hole restarts after the recreate" before '^docker compose up .*--force-recreate' '^docker restart pihole'
t_not "drill is always called by name with -p before @server" logged 'BAD-DRILL-ORDER|NON-DRILL-EXEC'

setup_home monitoring-current.yml "klutchell/unbound:latest" k2
unbound_variant "klutchell/unbound:latest" "${SHELL_HC}"
awk '{ print } /^  unbound:/ { print "    cap_add: [NET_ADMIN]" }' "${DIR}/docker-compose.yml" >"${DIR}/x.yml" && mv "${DIR}/x.yml" "${DIR}/docker-compose.yml"
cp "${DIR}/docker-compose.yml" "${WORK}/k2.orig"
run_swap "${WORK}/k2.out"
t_eq "latest + a shell healthcheck + a setting of the owner's: returns 1" "${RC}" 1
t_eq "the swap is blocked" "${DS_UNBOUND_SWAP}" blocked
t_not "nothing is recreated" logged '^docker compose up'
t_not "Pi-hole is not restarted" logged '^docker restart pihole'
t_ok "the file is untouched" cmp -s "${WORK}/k2.orig" "${DIR}/docker-compose.yml"
t_eq "and nothing is backed up" "$(backup_count docker-compose.yml)" 0
t_eq "the container is the one that was running" "$(cat "${ST}/cid")" "cid-1"
t_ok "the owner is told what to do, and that nothing was guessed" grep -q 'never guessed at' "${WORK}/k2.out"
t_not "no rollback is attempted: nothing was stopped" grep -q 'Rolling Unbound back' "${WORK}/k2.out"

setup_home monitoring-current.yml "klutchell/unbound:latest" k3
unbound_variant "klutchell/unbound:latest" "${GOOD_HC}"
cp "${DIR}/docker-compose.yml" "${WORK}/k3.orig"
run_swap "${WORK}/k3.out"
t_eq "latest with nothing wrong: the swap is done" "${DS_UNBOUND_SWAP}" "done"
t_eq "and only the image line differs from the base as it was" "$(diff "${WORK}/k3.orig" "${DIR}/docker-compose.yml" | grep -c '^[<>]')" 2
t_ok "that line is the image" grep -qF "image: ${NEW_IMG}" "${DIR}/docker-compose.yml"

# A pinned tag never enters the swap: its definition is reported (by the migration pass update.sh runs first, and
# printed from there) and left as it is, because fixing it recreates the resolver outside the checked sequence
setup_home monitoring-current.yml "${NEW_IMG}" k4
install_current_config
unbound_variant "${NEW_IMG}" "${SHELL_HC}"
cp "${DIR}/docker-compose.yml" "${WORK}/k4.orig"
ds_migrate_monitoring >"${WORK}/k4.mig" 2>&1
ds_update_monitoring_stack >"${WORK}/k4.out" 2>&1
t_eq "the pinned image with a shell healthcheck: no swap" "${DS_UNBOUND_SWAP}" none
t_not "the resolver is not recreated" logged 'force-recreate'
t_ok "and the file is as it was" cmp -s "${WORK}/k4.orig" "${DIR}/docker-compose.yml"
t_ok "the owner is told what is wrong" grep -q 'unbound: definition problem: its healthcheck is a shell command' "${WORK}/k4.mig"
t_eq "and the migration counts it as left alone" "${DSM_LEFT_ALONE}" "1"

#===============================================================================
t_section "Unbound defined by the generated override"
#===============================================================================
if [[ "${HAVE_COMPOSE}" != "1" ]]; then
    t_skip "the override scenarios" "docker compose is not installed (they need the merged project)"
else
    override_declaring "${OLD_IMG}" s9
    t_ok "the override is rendered" test -f "${DIR}/docker-compose.override.yml"
    cp "${DIR}/docker-compose.override.yml" "${WORK}/s9.orig"
    : >"${LOG}"
    run_swap "${WORK}/s9.out"
    t_eq "returns 0" "${RC}" 0
    t_eq "swap is done" "${DS_UNBOUND_SWAP}" "done"
    t_eq "the override was the file edited" "${DS_UNBOUND_WHERE}" override
    t_ok "the override declares the pinned image" grep -q "image: ${NEW_IMG}" "${DIR}/docker-compose.override.yml"
    t_ok "its backup is the old override" cmp -s "${WORK}/s9.orig" "$(first_backup docker-compose.override.yml)"
    t_eq "the base compose file is not touched (no backup)" "$(backup_count docker-compose.yml)" 0
    t_ok "a rollback command for the override is printed" grep -q \
        'cp -p .*docker-compose.override.yml.bak.* .*docker-compose.override.yml && cd' "${WORK}/s9.out"

    override_declaring "${OLD_IMG}" s9b
    cp "${DIR}/docker-compose.override.yml" "${WORK}/s9b.orig"
    : >"${LOG}"
    export ASK_NEW=no-dnssec
    run_swap "${WORK}/s9b.out"
    t_eq "a failed check rolls the override back" "${DS_UNBOUND_SWAP}" rolled-back
    t_ok "and restores it byte for byte" cmp -s "${WORK}/s9b.orig" "${DIR}/docker-compose.override.yml"

    # The rest of the run regenerates the override from the template, which names the new image. It must
    # not put back what was just rolled back: the container runs the old image, so the next run would
    # find a resolver that is declared current and running old, with no saved definition to go back to.
    ds_security_ensure_override >"${WORK}/s9b.again.out" 2>&1
    t_ok "regenerating the override afterwards leaves the rolled-back file alone" cmp -s "${WORK}/s9b.orig" "${DIR}/docker-compose.override.yml"
    t_has "and says why" "$(<"${WORK}/s9b.again.out")" "was rolled back"
    t_eq "it still declares the old image, so the next run tries again" "$(ds_unbound_declared_state)" old
    unset ASK_NEW
    run_swap "${WORK}/s9b.retry.out"
    t_eq "the next run moves it" "${DS_UNBOUND_SWAP}" "done"
    t_ok "and the override then declares the pinned image" grep -q "image: ${NEW_IMG}" "${DIR}/docker-compose.override.yml"

    # The same, through the whole update
    override_declaring "${OLD_IMG}" s9c
    cp "${DIR}/docker-compose.override.yml" "${WORK}/s9c.orig"
    : >"${LOG}"
    export ASK_NEW=no-dnssec
    ds_update_monitoring_stack >"${WORK}/s9c.out" 2>&1
    t_eq "the update rolls the move back" "${DS_UNBOUND_SWAP}" rolled-back
    t_ok "and leaves the override as it was before the move" cmp -s "${WORK}/s9c.orig" "${DIR}/docker-compose.override.yml"
    t_eq "the old image is the one running" "$(cat "${ST}/image")" "${OLD_IMG}"
    t_eq "so the next run still has an old resolver to move" "$(ds_unbound_declared_state)" old
    t_not "the next run is not told there is no saved definition" grep -q 'no saved definition' "${WORK}/s9c.out"
    unset ASK_NEW
    ds_update_monitoring_stack >"${WORK}/s9c.2.out" 2>&1
    t_eq "and the next update moves it" "${DS_UNBOUND_SWAP}" "done"
    t_not "without being blocked on the way" grep -q 'no saved definition' "${WORK}/s9c.2.out"
fi

#===============================================================================
t_section "the playbook is not run over security services written by hand"
#===============================================================================
guard() {
    ds_playbook_guard >"${WORK}/guard.out" 2>&1
    GUARD_RC=$?
    GUARD_OUT="$(<"${WORK}/guard.out")"
}

setup_home monitoring-current.yml none g1
guard
t_eq "the live Pi's base (all five written by hand): refused" "${GUARD_RC}" 1
t_has "the refusal lists the five" "${GUARD_OUT}" "defines unbound suricata ntopng alertmanager ntfy by hand"
t_has "it says the playbook is not run" "${GUARD_OUT}" "playbook is NOT run"
t_has "and why: ntfy would start on another volume" "${GUARD_OUT}" "ntfy_cache is not ntfy_data"
t_has "and what to use instead" "${GUARD_OUT}" "Docker Compose update method"
t_eq "asking changes nothing in the directory" "$(backup_count docker-compose.yml)" 0

setup_home monitoring-old.yml none g2
guard
t_eq "an old hand-defined base: refused" "${GUARD_RC}" 1

setup_home monitoring-custom.yml none g3
guard
t_eq "a base that defines two of the five: refused" "${GUARD_RC}" 1
t_has "and names those two only" "${GUARD_OUT}" "defines unbound alertmanager by hand"

setup_home internet-pi-fresh.yml none g4
guard
t_eq "internet-pi's own base: allowed" "${GUARD_RC}" 0
t_eq "without a word" "${GUARD_OUT}" ""
t_eq "none of the five is hand-defined" "$(ds_monitoring_hand_defined | wc -l | tr -d ' ')" 0

setup_home internet-pi-fresh.yml none g5
rm -f "${DIR}/docker-compose.yml"
guard
t_eq "no base file yet (a first install): allowed" "${GUARD_RC}" 0

setup_home internet-pi-fresh.yml none g6
printf '%s\n' 'services:' '  prometheus:' '    image: prom/prometheus:v3.17.0' '  # ntfy:' '  ntfy-extra:' \
    '    image: example/ntfy-extra:1' '  unbound-exporter:' '    image: example/unbound-exporter:1' >"${DIR}/docker-compose.yml"
guard
t_eq "a comment and look-alike names do not count: allowed" "${GUARD_RC}" 0

# When Compose cannot render the file (the daemon is down, an env_file is missing) the service names are read
# from the file itself. That reader assumed services indented by two spaces: an install written with four gave
# no services at all, the guard then saw nothing written by hand, and the playbook was allowed to run over it.
# These run with Compose made to fail, so it is the reader that answers.
names_without_compose() {
    (
        _dsh_docker() { return 1; }
        ds_monitoring_base_services
    ) | tr '\n' ' '
}
guard_without_compose() {
    (
        _dsh_docker() { return 1; }
        ds_playbook_guard
    ) >"${WORK}/guard.out" 2>&1
    GUARD_RC=$?
    GUARD_OUT="$(<"${WORK}/guard.out")"
}
setup_home monitoring-current.yml none f1
two_space="$(names_without_compose)"
for svc in unbound suricata ntopng alertmanager ntfy; do
    t_has "a two-space file, read without Compose: ${svc} is found" "${two_space}" "${svc} "
done
sed 's/^ */&&/' "${FIX}/monitoring-current.yml" >"${DIR}/docker-compose.yml"
t_eq "the same file indented by four spaces: the same names" "$(names_without_compose)" "${two_space}"
guard_without_compose
t_eq "and the guard still refuses the playbook over it" "${GUARD_RC}" 1
t_has "naming the five" "${GUARD_OUT}" "defines unbound suricata ntopng alertmanager ntfy by hand"
sed 's/$/\r/' "${FIX}/monitoring-current.yml" >"${DIR}/docker-compose.yml"
t_eq "the same file with Windows line endings: the same names, none with a carriage return" "$(names_without_compose)" "${two_space}"
printf '%s\n' 'services:' '    prometheus:' '      image: prom/prometheus:v3.17.0' '    ntfy:' '      image: example/ntfy:1' \
    '      ports:' '        - "8080:80"' '    # unbound:' '    unbound-exporter:' '      image: example/unbound-exporter:1' >"${DIR}/docker-compose.yml"
t_eq "services at four spaces with their keys at six: only the services" "$(names_without_compose)" "prometheus ntfy unbound-exporter "
printf '%s\n' 'services:' '  prometheus:' '    image: prom/prometheus:v3.17.0' '  # ntfy:' '  ntfy-extra:' '    image: example/ntfy-extra:1' \
    'volumes:' '  data:' >"${DIR}/docker-compose.yml"
t_eq "a two-space file with a comment, a look-alike name and a volumes block: unchanged" "$(names_without_compose)" "prometheus ntfy-extra "
printf '%s\n' 'services:' '    a:' '        image: x' '' '    b:' '        image: y' 'volumes:' '    v:' 'networks:' '    n:' >"${DIR}/docker-compose.yml"
t_eq "names under volumes and networks are not services, and a blank line does not end the block" "$(names_without_compose)" "a b "

# PR #5 review: when Compose could not render the file and the reader above could not see a service (a quoted name,
# services on one line, an included file), the guard saw nothing written by hand and let the playbook replace the file
t_section "a base the guard cannot read for certain is refused, not run over"
setup_home internet-pi-fresh.yml none f2
for body in $'services:\n  "unbound":\n    image: example/unbound:1\n' \
    $'services: {unbound: {image: "example/unbound:1"}}\n' \
    $'"services":\n  unbound:\n    image: example/unbound:1\n' \
    $'include:\n  - other.yml\nservices:\n  prometheus:\n    image: example/prometheus:1\n'; do
    printf '%s' "${body}" >"${DIR}/docker-compose.yml"
    guard_without_compose
    t_eq "refused: ${body//$'\n'/ }" "${GUARD_RC}" 1
    t_has "and it says why: ${body//$'\n'/ }" "${GUARD_OUT}" "cannot be read reliably"
done
cp "${FIX}/internet-pi-fresh.yml" "${DIR}/docker-compose.yml"
guard_without_compose
t_eq "internet-pi's own base is still readable without Compose: allowed" "${GUARD_RC}" 0

# PR #6 review: grep's "cannot read" (2) was answered like "only comments" (1), and the playbook ran over the file
t_section "a base that cannot be read is refused, not taken for an empty one"
setup_home internet-pi-fresh.yml none f3
(
    grep() {
        [[ "$1" != "-qvE" ]] || return 2
        command grep "$@"
    }
    guard
    echo "${GUARD_RC}" >"${WORK}/guard.rc"
)
t_eq "a read error: refused" "$(<"${WORK}/guard.rc")" 1
t_has "saying it cannot be read" "$(<"${WORK}/guard.out")" "cannot be read, so whether it defines security services by hand is unknown"
rm -f "${DIR}/docker-compose.yml"
mkdir "${DIR}/docker-compose.yml"
guard
t_eq "something other than a file at its path: refused" "${GUARD_RC}" 1
rm -rf "${DIR}/docker-compose.yml"
printf '# nothing yet\n\n' >"${DIR}/docker-compose.yml"
guard
t_eq "only comments and blank lines: allowed, as before" "${GUARD_RC}" 0

if [[ "${HAVE_COMPOSE}" != "1" ]]; then
    t_skip "a stock base with the generated override, and the playbook simulations" "docker compose is not installed (they need the merged project)"
else
    setup_home internet-pi-fresh.yml none g7
    ds_security_ensure_override >/dev/null 2>&1
    guard
    t_ok "the generated override is there, with all five in it" test "$(grep -cE '^  (unbound|suricata|ntopng|alertmanager|ntfy):' "${DIR}/docker-compose.override.yml")" -eq 5
    t_eq "a stock base with the generated override: allowed" "${GUARD_RC}" 0

    #===========================================================================
    t_section "what the playbook does to the compose files, and what the scripts then declare"
    #===========================================================================
    # Why the guard exists: replace a hand-written base the way the playbook does and the renderer writes ntfy
    # again from this repo's template - on a volume that is not the one holding its data
    setup_home monitoring-current.yml "${NEW_IMG}" pb1
    t_eq "the live Pi's ntfy uses ntfy_data" "$(ntfy_volumes "${DIR}/docker-compose.yml")" "ntfy_data "
    simulate_playbook
    t_eq "after a playbook run the renderer rebuilds it on ntfy_cache" "$(ntfy_volumes "${DIR}/docker-compose.override.yml")" "ntfy_cache "
    t_not "and ntfy_data is declared nowhere" grep -q 'ntfy_data' "${DIR}/docker-compose.yml" "${DIR}/docker-compose.override.yml"

    # A move that is blocked or rolled back on a hand-written base, then the playbook replaces the base: the
    # renderer must not declare the new resolver that nobody verified
    setup_home monitoring-old.yml "${OLD_IMG}" pb2
    export CHECKCONF_RC=1
    run_swap "${WORK}/pb2.out"
    t_eq "the move is blocked" "${DS_UNBOUND_SWAP}" blocked
    simulate_playbook
    t_ok "the other four are declared in the override" test "$(grep -cE '^  (suricata|ntopng|alertmanager|ntfy):' "${DIR}/docker-compose.override.yml")" -eq 4
    t_not "but Unbound is not" grep -qE '^  unbound:' "${DIR}/docker-compose.override.yml"
    t_not "and no image of the new resolver is named" grep -q 'klutchell' "${DIR}/docker-compose.override.yml"
    t_has "the owner is told why" "$(<"${WORK}/playbook.out")" "Unbound is not declared"
    : >"${LOG}"
    ds_update_monitoring_stack >"${WORK}/pb2.update.out" 2>&1
    t_not "the update that follows recreates nothing" logged 'force-recreate'
    t_not "and does not start Unbound" logged '^docker compose up .* unbound( |$)'
    t_eq "the old resolver is the one still running" "$(cat "${ST}/image")" "${OLD_IMG}"
    t_eq "the update reports the move as blocked" "${DS_UNBOUND_SWAP}" blocked
    t_has "with a way to declare it" "$(<"${WORK}/pb2.update.out")" "add the unbound: service"
    t_not "and the override still leaves it out" grep -qE '^  unbound:' "${DIR}/docker-compose.override.yml"

    setup_home monitoring-old.yml "${OLD_IMG}" pb3
    export ASK_NEW=no-dnssec
    run_swap "${WORK}/pb3.out"
    t_eq "a move that is rolled back" "${DS_UNBOUND_SWAP}" rolled-back
    simulate_playbook
    t_not "leaves Unbound undeclared after the playbook" grep -qE '^  unbound:' "${DIR}/docker-compose.override.yml"
    t_not "and names no image of the new resolver" grep -q 'klutchell' "${DIR}/docker-compose.override.yml"
    unset ASK_NEW CHECKCONF_RC

    # The same with the old image declared by the generated override: nothing to regenerate
    override_declaring "${OLD_IMG}" pb4
    cp "${DIR}/docker-compose.override.yml" "${WORK}/pb4.orig"
    export CHECKCONF_RC=1
    run_swap "${WORK}/pb4.out"
    t_eq "a blocked move" "${DS_UNBOUND_SWAP}" blocked
    simulate_playbook
    t_ok "leaves the override exactly as it was across the playbook" cmp -s "${WORK}/pb4.orig" "${DIR}/docker-compose.override.yml"
    unset CHECKCONF_RC

    # A move that works, then the playbook: the override declares the pinned image and keeps ntfy's volume
    override_declaring "${OLD_IMG}" pb5
    NTFY_BEFORE="$(ntfy_volumes "${DIR}/docker-compose.override.yml")"
    run_swap "${WORK}/pb5.out"
    t_eq "a move that is done" "${DS_UNBOUND_SWAP}" "done"
    simulate_playbook
    t_ok "is followed by an override that declares the pinned image" grep -q "image: ${NEW_IMG}" "${DIR}/docker-compose.override.yml"
    t_not "and no retired one" grep -q 'mvance' "${DIR}/docker-compose.override.yml"
    t_eq "ntfy keeps the volume it had" "$(ntfy_volumes "${DIR}/docker-compose.override.yml")" "${NTFY_BEFORE}"

    # An Unbound of the owner's own in the generated override is not put back to the template's
    override_declaring "ghcr.io/example/unbound:custom" pb6
    cp "${DIR}/docker-compose.override.yml" "${WORK}/pb6.orig"
    : >"${LOG}"
    ds_update_monitoring_stack >"${WORK}/pb6.out" 2>&1
    t_eq "the update finds a definition it does not know" "${DS_UNBOUND_SWAP}" custom
    t_ok "and leaves the override as it was" cmp -s "${WORK}/pb6.orig" "${DIR}/docker-compose.override.yml"
    t_not "Unbound is not recreated" logged 'force-recreate'
    DS_UNBOUND_SWAP=none
    simulate_playbook
    t_ok "the playbook path - no move having run, as in setup.sh - leaves it too" cmp -s "${WORK}/pb6.orig" "${DIR}/docker-compose.override.yml"

    # A retired image in the override and no move run yet in this process (setup.sh's playbook step): the checked
    # move comes first, so the override is not rewritten with the template's image behind its back
    override_declaring "${OLD_IMG}" pb7
    cp "${DIR}/docker-compose.override.yml" "${WORK}/pb7.orig"
    simulate_playbook
    t_ok "the override keeps the retired image" cmp -s "${WORK}/pb7.orig" "${DIR}/docker-compose.override.yml"
    t_has "and the output says the checked move comes first" "$(<"${WORK}/playbook.out")" "checked move"
    run_swap "${WORK}/pb7.out"
    t_eq "the checked move then finds it and moves it" "${DS_UNBOUND_SWAP}" "done"
    t_ok "to the pinned image" grep -q "image: ${NEW_IMG}" "${DIR}/docker-compose.override.yml"
fi

#===============================================================================
t_section "setup run again after a blocked move: nothing is declared over the resolver that is running"
#===============================================================================
# A blocked run leaves a four-service override: Unbound is not declared and the old resolver keeps answering.
# Setup run again after --reset is a new process. Nothing has run the checked move when its playbook step puts
# the override back (ds_security_override_resume), and DS_UNBOUND_SWAP says nothing, so what is running decides.
setup_home monitoring-old.yml "${OLD_IMG}" rs1
export CHECKCONF_RC=1
run_swap "${WORK}/rs1.out"
t_eq "a move that is blocked" "${DS_UNBOUND_SWAP}" blocked
simulate_playbook
t_eq "leaves four services in the override" "$(grep -cE '^  (suricata|ntopng|alertmanager|ntfy):' "${DIR}/docker-compose.override.yml")" 4
t_not "and not Unbound" grep -qE '^  unbound:' "${DIR}/docker-compose.override.yml"
cp "${DIR}/docker-compose.override.yml" "${WORK}/rs1.orig"
DS_UNBOUND_SWAP="none"
DS_SECURITY_PROBLEMS=()
simulate_playbook
t_not "setup's playbook step does not declare Unbound over it" grep -qE '^  unbound:' "${DIR}/docker-compose.override.yml"
t_not "and names no image of the new resolver" grep -q 'klutchell' "${DIR}/docker-compose.override.yml"
t_ok "the override is the one the blocked run left" cmp -s "${WORK}/rs1.orig" "${DIR}/docker-compose.override.yml"
t_has "the owner is told why" "$(<"${WORK}/playbook.out")" "Unbound is not declared"
t_eq "the old resolver is the one still running" "$(cat "${ST}/image")" "${OLD_IMG}"
: >"${LOG}"
run_swap "${WORK}/rs1.out2"
t_eq "the checked move, which comes next in setup, is blocked again" "${DS_UNBOUND_SWAP}" blocked
t_not "and recreates nothing" logged 'force-recreate'
unset CHECKCONF_RC

# What is running, with no file declaring Unbound and nothing having run the checked move: only a resolver that
# the template's definition would not replace gets declared
declares_over() {
    setup_home internet-pi-fresh.yml "$1" "$2"
    ds_security_ensure_override >"${WORK}/$2.out" 2>&1
    grep -qE '^  unbound:' "${DIR}/docker-compose.override.yml"
}
t_ok "no container yet (a first install): Unbound is declared, as before" declares_over none ov1
t_ok "the pinned image already running: declared, nothing is replaced" declares_over "${NEW_IMG}" ov2
t_not "a retired image: not declared" declares_over "${OLD_IMG}" ov3
t_not "a floating tag of the new one: not declared" declares_over "${NEW_IMG%%:*}:latest" ov4
t_not "an image of the owner's own: not declared" declares_over "ghcr.io/example/unbound:custom" ov5
t_not "and no image of the new resolver is in that override" grep -q 'klutchell' "${DIR}/docker-compose.override.yml"
t_has "the owner is told it is theirs" "$(<"${WORK}/ov5.out")" "ghcr.io/example/unbound:custom"
t_ok "the other four are declared all the same" test "$(grep -cE '^  (suricata|ntopng|alertmanager|ntfy):' "${DIR}/docker-compose.override.yml")" -eq 4

#===============================================================================
t_section "update.sh and setup.sh refuse the playbook over a hand-written base"
#===============================================================================
# Both scripts run main unconditionally, so the functions are cut out of them; the guard, the libraries and the
# compose files are the real ones, and the commands are mocks that only write to the log
run_menu() {
    (
        YELLOW="" NC=""
        print_status() { echo "STATUS: $*"; }
        print_error() { echo "ERROR: $*"; }
        # shellcheck disable=SC1090
        source <(sed -n '/^choose_update_method() {/,/^}/p' "${T_PI}/update.sh")
        choose_update_method <<<"$1"
        echo "METHOD=${UPDATE_METHOD}"
    ) 2>&1
}

run_via_playbook() {
    (
        print_status() { echo "STATUS: $*"; }
        print_success() { echo "OK: $*"; }
        print_warning() { echo "WARN: $*"; }
        print_error() { echo "ERROR: $*"; }
        git() { echo "git $*" >>"${LOG}"; }
        ansible-galaxy() { echo "ansible-galaxy $*" >>"${LOG}"; }
        ansible-playbook() { echo "ansible-playbook $*" >>"${LOG}"; }
        ds_apply_stack_hardening() { echo "hardening $*" >>"${LOG}"; }
        ds_lock_internet_pi_pihole() { :; }
        note_left_alone_definitions() { :; }
        note_unbound_swap_outcome() { :; }
        restore_security_override() { :; }
        INTERNET_PI_DIR="${HOME_DIR}/internet-pi"
        ANSIBLE_VENV="${HOME_DIR}/no-venv"
        PIHOLE_INSTALLED=false
        MONITORING_INSTALLED=true
        mkdir -p "${INTERNET_PI_DIR}"
        # shellcheck disable=SC1090
        source <(sed -n '/^update_via_playbook() {/,/^}/p' "${T_PI}/update.sh")
        update_via_playbook
        echo "RC=$?"
    ) 2>&1
}

run_setup_playbook() {
    (
        print_step() { echo "STEP: $*"; }
        print_status() { echo "STATUS: $*"; }
        print_success() { echo "OK: $*"; }
        print_warning() { echo "WARN: $*"; }
        is_state_complete() { return 1; }
        set_state() { echo "set_state $*" >>"${LOG}"; }
        show_prominent_reboot_message() { :; }
        sudo() { echo "sudo $*" >>"${LOG}"; }
        ansible-playbook() { echo "ansible-playbook $*" >>"${LOG}"; }
        DS_INTERNET_PI_DIR="${HOME_DIR}/internet-pi"
        HOME="${HOME_DIR}"
        mkdir -p "${DS_INTERNET_PI_DIR}"
        # shellcheck disable=SC1090
        source <(sed -n '/^resume_security_override() {/,/^}/p;/^run_ansible_playbook() {/,/^}/p' "${T_PI}/setup.sh")
        run_ansible_playbook
        echo "RC=$?"
    ) 2>&1
}

setup_home monitoring-current.yml none u1
OUT="$(run_menu $'2\n1')"
t_has "the menu refuses the playbook over the live Pi's base" "${OUT}" "playbook is NOT run"
t_has "and asks again" "${OUT}" "choose 1 or 3"
t_has "the Docker Compose method is accepted after it" "${OUT}" "METHOD=docker"
t_lacks "the playbook is not chosen" "${OUT}" "METHOD=playbook"
OUT="$(run_menu $'2\n3')"
t_has "Cancel still cancels after a refusal" "${OUT}" "Update cancelled by user"
t_lacks "and no method is chosen" "${OUT}" "METHOD="
OUT="$(run_menu $'x\n1')"
t_has "a wrong answer is still told so" "${OUT}" "Invalid choice"
t_has "and the Docker method still works" "${OUT}" "METHOD=docker"

: >"${LOG}"
OUT="$(run_via_playbook)"
t_has "update_via_playbook refuses too" "${OUT}" "playbook is NOT run"
t_has "and returns 1" "${OUT}" "RC=1"
t_not "no repository is pulled" logged '^git '
t_not "the playbook is never run" logged '^ansible-playbook'
t_eq "no backup of the base is taken" "$(backup_count docker-compose.yml)" 0

: >"${LOG}"
OUT="$(run_setup_playbook)"
t_has "setup.sh refuses it as well" "${OUT}" "playbook is NOT run"
t_has "and carries on: the step returns 0" "${OUT}" "RC=0"
t_lacks "it does not announce a run" "${OUT}" "Running Ansible playbook"
t_not "the playbook is never run" logged '^ansible-playbook'
t_not "and is not recorded as having run" logged '^set_state ANSIBLE_PLAYBOOK'

setup_home internet-pi-fresh.yml none u2
OUT="$(run_menu $'2')"
t_has "a stock base: the menu accepts the playbook" "${OUT}" "METHOD=playbook"
t_lacks "without a refusal" "${OUT}" "NOT run"
: >"${LOG}"
OUT="$(run_via_playbook)"
t_has "update_via_playbook returns 0" "${OUT}" "RC=0"
t_eq "and runs the playbook once" "$(count '^ansible-playbook ')" 1
t_ok "after the repository is pulled" before '^git pull' '^ansible-playbook'
t_ok "with the hardening applied after the playbook" before '^ansible-playbook' '^hardening --wait'
: >"${LOG}"
OUT="$(run_setup_playbook)"
t_eq "setup.sh runs the playbook once" "$(count '^ansible-playbook -i inventory main.yml')" 1
t_ok "and records it" logged '^set_state ANSIBLE_PLAYBOOK'

setup_home internet-pi-fresh.yml none u3
rm -f "${DIR}/docker-compose.yml"
: >"${LOG}"
OUT="$(run_setup_playbook)"
t_eq "a first install (no base file yet): setup.sh runs the playbook" "$(count '^ansible-playbook -i inventory main.yml')" 1

#===============================================================================
t_section "the update around the swap"
#===============================================================================
setup_home monitoring-old.yml "${OLD_IMG}" s10
ds_update_monitoring_stack >"${WORK}/s10.out" 2>&1
t_eq "returns 0" "$?" 0
t_eq "swap is done" "${DS_UNBOUND_SWAP}" "done"
t_not "the update does not pull Unbound itself" logged 'compose pull --quiet unbound'
t_not "ntopng is never pulled" logged 'compose pull.* ntopng'
t_ok "ntopng is built locally" logged 'compose build --pull ntopng'
t_not "Pi-hole is not pulled by this function" logged 'compose pull.* pihole( |$)'
t_ok "the stack's up leaves Unbound out" up_without_unbound
t_eq "Unbound is recreated once, by the swap only" "$(count '^docker compose up .*--force-recreate.*unbound')" 1
t_eq "no hint to restart Pi-hole is wanted: the swap did it" "${DS_UNBOUND_RECREATED}" false

t_section "the update on the live Pi, config unchanged: no recreate"
setup_home monitoring-current.yml "${NEW_IMG}" s11
install_current_config
ds_update_monitoring_stack >"${WORK}/s11.out" 2>&1
t_eq "returns 0" "$?" 0
t_eq "nothing to swap" "${DS_UNBOUND_SWAP}" none
t_not "no force-recreate" logged 'force-recreate'
t_not "Pi-hole is not restarted" logged '^docker restart pihole'
t_ok "the config is still checked, as before" logged 'checkconf-called'
t_eq "no recreate to hint at" "${DS_UNBOUND_RECREATED}" false

t_section "the config is edited after Unbound started: checked, then recreated once"
setup_home monitoring-current.yml "${NEW_IMG}" s12
install_current_config
export STARTED_AT="2020-01-01T00:00:00Z"
ds_update_monitoring_stack >"${WORK}/s12.out" 2>&1
t_eq "Unbound is recreated once" "$(count '^docker compose up .*--force-recreate.*unbound')" 1
t_eq "and the hint to restart Pi-hole is wanted here" "${DS_UNBOUND_RECREATED}" true

t_section "...and an edit that does not pass checkconf is not applied"
setup_home monitoring-current.yml "${NEW_IMG}" s12b
install_current_config
export STARTED_AT="2020-01-01T00:00:00Z" CHECKCONF_RC=1
ds_update_monitoring_stack >"${WORK}/s12b.out" 2>&1
t_not "Unbound is not recreated" logged 'force-recreate'
t_ok "it is left out of the up list" up_without_unbound
t_has "the problem is reported" "${DS_SECURITY_PROBLEMS[*]}" "unbound config invalid"

t_section "an old base whose swap is blocked: Unbound untouched in pull and up"
setup_home monitoring-old.yml "${OLD_IMG}" s13
export CHECKCONF_RC=1
ds_update_monitoring_stack >"${WORK}/s13.out" 2>&1
t_eq "swap is blocked" "${DS_UNBOUND_SWAP}" blocked
t_not "Unbound is not pulled" logged 'compose pull --quiet unbound'
t_ok "Unbound is not in the up list" up_without_unbound
t_eq "the old image is still the one running" "$(cat "${ST}/image")" "${OLD_IMG}"

t_section "a service the migration holds back is not pulled, and still started"
setup_home monitoring-current.yml "${NEW_IMG}" s13b
install_current_config
hold_prometheus
ds_update_monitoring_stack >"${WORK}/s13b.out" 2>&1
t_not "the held Prometheus is not pulled" logged 'compose pull --quiet prometheus'
t_ok "the others are" logged 'compose pull --quiet grafana'
t_ok "the held service is still started, as it was" logged '^docker compose up -d --no-build .*prometheus'
t_ok "the owner is told it was not pulled" grep -q 'Not pulling prometheus' "${WORK}/s13b.out"
t_ok "the file still says what the owner wrote" grep -q 'image: prom/prometheus:latest' "${DIR}/docker-compose.yml"

t_section "ntopng pins: what a fresh install asks ntop's repository for"
# Bumped together with the pins in lib/security_stack.sh: a nightly that rotated out of ntop's repository is a 404
urls=$(env -u DS_NTOP_APT_BASE -u DS_NTOPNG_DEB_VERSION -u DS_NDPI_DEB_VERSION -u DS_NTOPNG_DATA_DEB_VERSION \
    bash -c 'source "$1"; ds_ntopng_deb_list | while IFS="|" read -r _ file folder; do
        ds_ntopng_deb_urls "${file}" "${folder}" | sed -n 1p; done' _ "${T_PI}/lib/security_stack.sh")
t_eq "the three package URLs" "${urls}" "https://packages.ntop.org/apt/trixie_pi/arm64/ntopng_7.1.261223-30841_arm64.deb
https://packages.ntop.org/apt/trixie_pi/arm64/ndpi_6.1.0-6278_arm64.deb
https://packages.ntop.org/apt/trixie_pi/all/ntopng-data_7.1.261223_all.deb"

t_section "ntopng is excluded from pulls by name, not by having a build: section"
setup_home monitoring-current.yml "${NEW_IMG}" s13c
install_current_config
ntopng_image_only
t_not "the fixture's ntopng really has no build: section" grep -q 'context: ./ntopng' "${DIR}/docker-compose.yml"
ds_update_monitoring_stack >"${WORK}/s13c.out" 2>&1
t_not "ntopng is not pulled" logged 'compose pull.* ntopng'
t_not "and not built, there is nothing to build" logged 'compose build.* ntopng'
t_ok "the others are pulled" logged 'compose pull --quiet grafana'
t_ok "ntopng is still started" logged '^docker compose up -d --no-build .*ntopng'
t_ok "the owner is told why it is neither built nor pulled" grep -q 'neither built nor pulled' "${WORK}/s13c.out"

t_section "what the update leaves out of its pulls is not pulled by the up that starts it either"
# Both stay in the up list, so with the default pull policy a missing image would be fetched by the start itself
setup_home monitoring-current.yml "${NEW_IMG}" s13d
install_current_config
hold_prometheus
ntopng_image_only
image_absent prometheus ntopng grafana
ds_update_monitoring_stack >"${WORK}/s13d.out" 2>&1
t_ok "the held Prometheus is started under --pull never" up_never_pulls prometheus
t_ok "so is the ntopng that has an image: and no build:" up_never_pulls ntopng
t_ok "a service the update pulls may be pulled by the up that starts it" up_may_pull grafana
t_not "the held Prometheus was not downloaded by a start" logged '^IMPLICIT-PULL prometheus'
t_not "nor was ntopng" logged '^IMPLICIT-PULL ntopng'
t_ok "while the missing image of a service that may be pulled arrived" logged '^IMPLICIT-PULL grafana'
t_has "a missing image of a held service is a failed start" "${DS_SECURITY_START_FAILED[*]}" "prometheus"
t_has "and so is ntopng's" "${DS_SECURITY_START_FAILED[*]}" "ntopng"
t_lacks "but not Grafana's" "${DS_SECURITY_START_FAILED[*]}" "grafana"
t_has "which the update reports" "${DS_SECURITY_PROBLEMS[*]}" "could not start:"

# the same, with the images there: the start is unchanged but for the flag, and nothing is a problem
setup_home monitoring-current.yml "${NEW_IMG}" s13e
install_current_config
hold_prometheus
ds_update_monitoring_stack >"${WORK}/s13e.out" 2>&1
t_eq "nothing is a problem when the images are there" "$(ds_security_problems_text)" ""
t_ok "the held Prometheus is still started" up_never_pulls prometheus
t_ok "so is the built ntopng" up_never_pulls ntopng
t_ok "and Grafana's start is still free to pull" up_may_pull grafana
t_not "no start that may pull names the held Prometheus" up_may_pull prometheus
t_not "or ntopng" up_may_pull ntopng

# a fresh install: the images of the security services have to arrive with their start - except the one built here
setup_home internet-pi-fresh.yml none s13f
image_absent unbound suricata ntopng alertmanager ntfy
DS_SECURITY_PROBLEMS=()
_dss_up_services --no-recreate unbound suricata ntopng alertmanager ntfy >"${WORK}/s13f.out" 2>&1
t_eq "four images arrive with the start" "$(count '^IMPLICIT-PULL (unbound|suricata|alertmanager|ntfy)$')" 4
t_not "ntopng's is not downloaded" logged '^IMPLICIT-PULL ntopng'
t_ok "ntopng is started under --pull never" up_never_pulls ntopng
t_eq "ntopng, whose image is built here and is not, is the only failed start" "${DS_SECURITY_START_FAILED[*]}" "ntopng"
t_eq "--no-recreate is kept on every start" "$(grep -c -- '^docker compose up .*--no-recreate' "${LOG}")" "$(grep -c '^docker compose up ' "${LOG}")"

setup_home internet-pi-fresh.yml none s13g
image_absent unbound suricata alertmanager ntfy
DS_SECURITY_PROBLEMS=()
_dss_up_services --no-recreate unbound suricata alertmanager ntfy >"${WORK}/s13g.out" 2>&1
t_eq "with ntopng built (or left out), a fresh install has no problem" "${#DS_SECURITY_PROBLEMS[@]}" 0
t_eq "and the start is one plain call, as it was" "$(grep -c '^docker compose up ' "${LOG}")" 1
t_not "with no --pull and no --no-deps" logged '^docker compose up .*(--pull|--no-deps)'

#===============================================================================
t_section "restarting the stack after hardening: never Unbound, and no image arrives with it"
#===============================================================================
# PR #5 review: a plain "up -d" recreated Unbound outside its checked move and let Compose pull a held image
# restart_after_change [--no-library]: ds_apply_stack_hardening with the other steps replaced and a migration
# that changed something, which is what restarts the monitoring stack
restart_after_change() {
    (
        ds_harden_pihole() { :; }
        ds_harden_shelly() { :; }
        ds_harden_grafana() { :; }
        ds_harden_grafana_datasource() { :; }
        ds_lock_internet_pi_pihole() { :; }
        ds_migrate_monitoring() { DSH_CHANGED="true"; }
        [[ "${1:-}" != "--no-library" ]] || unset -f _dss_up_services
        ds_apply_stack_hardening --wait
    )
}
setup_home monitoring-current.yml "${NEW_IMG}" r1
install_current_config
hold_prometheus
image_absent prometheus
restart_after_change >"${WORK}/r1.out" 2>&1
t_not "no plain up" logged '^docker compose up -d$'
t_not "Unbound is not named by any up" logged '^docker compose up .* unbound( |$)'
t_ok "the held Prometheus is started under --pull never" up_never_pulls prometheus
t_not "and was not downloaded" logged '^IMPLICIT-PULL prometheus'
t_ok "Grafana is restarted" logged '^docker compose up .*grafana'
: >"${LOG}"
restart_after_change --no-library >"${WORK}/r1.2.out" 2>&1
t_ok "without the security library nothing is pulled at all" logged '^docker compose up -d --no-build --no-deps --pull never '
t_not "and Unbound is still left alone" logged '^docker compose up .* unbound( |$)'

#===============================================================================
t_section "ntopng is rebuilt only when what it is built from changed"
#===============================================================================
# PR #5 follow-up: every update built the image again and recreated the container, changed or not
ntopng_builds() { count '^docker compose build --pull ntopng$'; }
run_update() {
    : >"${LOG}"
    DS_SECURITY_PROBLEMS=()
    ds_update_monitoring_stack >"${WORK}/$1.out" 2>&1
}
setup_home monitoring-current.yml "${NEW_IMG}" nb
install_current_config
printf 'FROM debian:trixie-slim\n' >"${DIR}/ntopng/Dockerfile"
printf 'sha256:%064d\n' 1 >"${ST}/base_digest"
run_update nb.1
t_eq "no record of an earlier build: built" "$(ntopng_builds)" 1
run_update nb.2
t_eq "nothing changed: not built" "$(ntopng_builds)" 0
t_ok "and the run says why" grep -q 'build files and base image are unchanged' "${WORK}/nb.2.out"
echo "# edited" >>"${DIR}/ntopng/Dockerfile"
run_update nb.3
t_eq "an edited build file: built" "$(ntopng_builds)" 1
: >"${DIR}/ntopng/ntopng_1.deb"
run_update nb.4
t_eq "a new package in the build context: built" "$(ntopng_builds)" 1
printf 'sha256:%064d\n' 2 >"${ST}/base_digest"
run_update nb.5
t_eq "a new base image at the registry: built" "$(ntopng_builds)" 1
rm -f "${ST}/base_digest"
run_update nb.6
t_eq "the registry cannot be asked: not built" "$(ntopng_builds)" 0
t_ok "and the run says so" grep -q 'registry could not be asked' "${WORK}/nb.6.out"
: >"${ST}/no_ntopng_image"
run_update nb.7
t_eq "the image is gone: built" "$(ntopng_builds)" 1
rm -f "${ST}/no_ntopng_image"
echo "# again" >>"${DIR}/ntopng/Dockerfile"
export BUILD_FAIL=1
run_update nb.8
t_has "a failed build is reported" "${DS_SECURITY_PROBLEMS[*]}" "build ntopng"
unset BUILD_FAIL
run_update nb.9
t_eq "and tried again by the next update" "$(ntopng_builds)" 1
if [[ "${HAVE_COMPOSE}" == "1" ]]; then
    sed -i 's#^\( *\)context: ./ntopng$#&\n\1args:\n\1  EXTRA: "1"#' "${DIR}/docker-compose.yml"
    run_update nb.10
    t_eq "a changed build definition: built" "$(ntopng_builds)" 1
else
    t_skip "a changed build definition is noticed" "docker compose is not installed"
fi

# PR #6 review: only ./ntopng was read, so a definition built from elsewhere was never built again
t_section "ntopng built from another context or Dockerfile is built on every update"
n=0
for change in 's#context: ./ntopng$#context: ./ntopng-custom#' 's#dockerfile: Dockerfile$#dockerfile: Dockerfile.custom#'; do
    n=$((n + 1))
    setup_home monitoring-current.yml "${NEW_IMG}" "nc${n}"
    install_current_config
    mkdir -p "${DIR}/ntopng-custom"
    printf 'FROM debian:trixie-slim\n' >"${DIR}/ntopng-custom/Dockerfile"
    printf 'FROM debian:trixie-slim\n' >"${DIR}/ntopng/Dockerfile.custom"
    sed -i "/^  ntopng:/,/^    image:/${change}" "${DIR}/docker-compose.yml"
    run_update "nc${n}.1"
    run_update "nc${n}.2"
    t_eq "built again: ${change}" "$(ntopng_builds)" 1
    t_ok "and the run says why" grep -q 'not built from the shipped ./ntopng definition' "${WORK}/nc${n}.2.out"
done

# PR #6 review: "config ntopng" lists the services ntopng depends on too, and the section ran on into them
t_eq "only ntopng's build section is read, whatever services follow it" "$(
    _dss_compose() {
        printf '%s\n' 'services:' '  ntopng:' '    image: ntopng-arm64:7.1' '    build:' '      context: /srv/ntopng' \
            '      dockerfile: Dockerfile' '  redis:' '    image: redis:7' '    build:' '      context: /srv/redis'
    }
    _dss_ntopng_build_section
)" $'    build:\n      context: /srv/ntopng\n      dockerfile: Dockerfile'

# PR #6 review: setup builds without --pull, from a base image it may have had for months, and recorded the newest
t_section "a build that did not refresh the base image records nothing, so the next update builds again"
setup_home monitoring-current.yml "${NEW_IMG}" ne
install_current_config
printf 'FROM debian:trixie-slim\n' >"${DIR}/ntopng/Dockerfile"
printf 'sha256:%064d\n' 1 >"${ST}/base_digest"
run_update ne.1
t_ok "an update's build is recorded" test -s "${DIR}/ntopng.build-inputs"
printf 'sha256:%064d\n' 2 >"${ST}/base_digest"
: >"${ST}/no_ntopng_image"
: >"${LOG}"
(
    eval "${REAL_ENSURE_IMAGE}"
    ds_ntopng_ensure_image
) >"${WORK}/ne.2.out" 2>&1
t_ok "setup's build does not pull the base image" logged '^docker compose build ntopng$'
t_not "and keeps no record" test -e "${DIR}/ntopng.build-inputs"
rm -f "${ST}/no_ntopng_image"
run_update ne.3
t_eq "so the next update builds it again" "$(ntopng_builds)" 1

#===============================================================================
t_section "pruning keeps the image a rollback needs"
#===============================================================================
setup_home monitoring-current.yml "${NEW_IMG}" s14
printf '%s\n' "sha-a ${OLD_IMG}" "sha-b ${NEW_IMG}" "sha-c pihole/pihole:2024.01.0" "sha-d <none>:<none>" "sha-e prom/prometheus:v3.17.0" >"${ST}/images"
printf '%s\n' "c1 sha-b" "c2 sha-e" >"${ST}/cimg"
ds_prune_unused_images >"${WORK}/s14.out" 2>&1
t_ok "an unused old Pi-hole image is removed" logged '^docker rmi pihole/pihole:2024.01.0'
t_ok "an untagged one is removed by id" logged '^docker rmi sha-d'
t_not "the mvance image is kept" logged '^docker rmi (mvance|sha-a)'
t_not "images that containers use are kept" logged '^docker rmi (sha-b|sha-e|klutchell|prom)'
t_not "there is no blanket prune while a rollback image exists" logged 'image prune'

setup_home monitoring-current.yml "${NEW_IMG}" s14b
printf '%s\n' "sha-b ${NEW_IMG}" "sha-c pihole/pihole:2024.01.0" >"${ST}/images"
: >"${ST}/cimg"
ds_prune_unused_images >"${WORK}/s14b.out" 2>&1
t_ok "with no rollback image to protect, the plain prune runs" logged '^docker image prune --all -f'

# What the swap replaced is what a rollback needs, whichever image it was: a floating klutchell tag as much as mvance
setup_home monitoring-current.yml "klutchell/unbound:latest" s14c
unbound_variant "klutchell/unbound:latest" "${GOOD_HC}"
DS_UNBOUND_REPLACED_IMAGE=""
run_swap "${WORK}/s14c.out"
t_eq "(the swap of a floating klutchell tag is done)" "${DS_UNBOUND_SWAP}" "done"
t_eq "the image it replaced is remembered for this run" "${DS_UNBOUND_REPLACED_IMAGE}" "klutchell/unbound:latest"
t_eq "and in a file, for the runs after it" "$(cat "${DIR}/unbound/replaced-image" 2>/dev/null)" "klutchell/unbound:latest"
printf '%s\n' "sha-old klutchell/unbound:latest" "sha-new ${NEW_IMG}" "sha-c pihole/pihole:2024.01.0" >"${ST}/images"
printf '%s\n' "c1 sha-new" >"${ST}/cimg"
: >"${LOG}"
ds_prune_unused_images >"${WORK}/s14c.prune" 2>&1
t_not "the replaced image is not removed" logged '^docker rmi (klutchell/unbound:latest|sha-old)'
t_ok "an unused image that is nothing to do with Unbound is" logged '^docker rmi pihole/pihole:2024.01.0'
t_not "there is no blanket prune" logged 'image prune'
t_ok "and the owner is told which image is kept" grep -q 'Keeping the rollback and local-build image(s): klutchell/unbound:latest' "${WORK}/s14c.prune"
DS_UNBOUND_REPLACED_IMAGE=""
: >"${LOG}"
ds_prune_unused_images >"${WORK}/s14c.prune2" 2>&1
t_not "a later run - a new process, which has only the file - keeps it too" logged '^docker rmi (klutchell/unbound:latest|sha-old)'
t_not "and does not fall back to the blanket prune, which would remove it" logged 'image prune'
t_ok "the unused image that is nothing to do with Unbound is still removed by name" logged '^docker rmi pihole/pihole:2024.01.0'
rm -f "${DIR}/unbound/replaced-image"
: >"${LOG}"
ds_prune_unused_images >"${WORK}/s14c.prune3" 2>&1
t_ok "with neither, it is an unused image like any other" logged 'image prune --all -f'
t_ok "the swap's report says where its name is kept" grep -q 'unbound/replaced-image' "${WORK}/s14c.out"

# A move that did not happen replaced nothing
setup_home monitoring-current.yml "klutchell/unbound:latest" s14d
unbound_variant "klutchell/unbound:latest" "${SHELL_HC}"
awk '{ print } /^  unbound:/ { print "    cap_add: [NET_ADMIN]" }' "${DIR}/docker-compose.yml" >"${DIR}/x.yml" && mv "${DIR}/x.yml" "${DIR}/docker-compose.yml"
DS_UNBOUND_REPLACED_IMAGE=""
run_swap "${WORK}/s14d.out"
t_eq "(a blocked move)" "${DS_UNBOUND_SWAP}" blocked
t_eq "records nothing for this run" "${DS_UNBOUND_REPLACED_IMAGE}" ""
t_not "and writes no file" test -e "${DIR}/unbound/replaced-image"

# The old image of the mvance move is still kept, with or without the record
setup_home monitoring-old.yml "${OLD_IMG}" s14e
DS_UNBOUND_REPLACED_IMAGE=""
printf '%s\n' "sha-a ${OLD_IMG}" "sha-b ${NEW_IMG}" >"${ST}/images"
printf '%s\n' "c1 sha-b" >"${ST}/cimg"
t_eq "the retired mvance image is listed without any record" "$(ds_rollback_images)" "${OLD_IMG}"
printf '%s\n' "${OLD_IMG}" >"${DIR}/unbound/replaced-image"
t_eq "and listed once when the record names it too" "$(ds_rollback_images)" "${OLD_IMG}"
rm -f "${DIR}/unbound/replaced-image"

# A rollback tag of another service (the image monitor's "rollback" images: Suricata's before a repush, ntopng's
# before a rebuild) is what that service would roll back to: kept as well, and never pulled again
printf '%s\n' "sha-r jasonish/suricata:8.0.9-rollback" "sha-n ntopng-arm64:rollback-20261224" "sha-c pihole/pihole:2024.01.0" >"${ST}/images"
: >"${ST}/cimg"
: >"${LOG}"
ds_prune_unused_images >"${WORK}/s14f.prune" 2>&1
t_not "rollback tags are not removed" logged '^docker rmi (jasonish|ntopng-arm64|sha-r|sha-n)'
t_ok "an unused image without one still is" logged '^docker rmi pihole/pihole:2024.01.0'
t_not "and there is no blanket prune, which would remove them" logged 'image prune'

#===============================================================================
t_section "pruning keeps the known local builds, which no registry can give back"
#===============================================================================
NMAP_IMG="deathstar/nmap:7.993-alpine3.25.1-patched"
# Between the nightly scans no container uses the nmap image, and there may be no rollback image at all
setup_home monitoring-current.yml "${NEW_IMG}" lb0
printf '%s\n' "sha-b ${NEW_IMG}" "sha-m ${NMAP_IMG}" "sha-c pihole/pihole:2024.01.0" >"${ST}/images"
printf '%s\n' "c1 sha-b" >"${ST}/cimg"
ds_prune_unused_images >"${WORK}/lb0.out" 2>&1
t_not "the unused nmap image is kept" logged '^docker rmi (deathstar/nmap|sha-m)'
t_not "there is no blanket prune, which would remove it" logged 'image prune'
t_ok "an unrelated unused image is still removed" logged '^docker rmi pihole/pihole:2024.01.0'

setup_home monitoring-current.yml "${NEW_IMG}" lb1
printf '%s\n' "sha-s deathstar/speedtest-exporter:2.1.2-local3" "sha-k deathstar/speedtest-exporter-candidate:2.1.2-local4" \
    "sha-t ntopng-arm64:7.1" "sha-o deathstar/other:1" "sha-x example/deathstar/nmap:1" >"${ST}/images"
: >"${ST}/cimg"
t_eq "the local builds present are listed" "$(ds_local_build_images 2>/dev/null | tr '\n' ' ')" \
    "deathstar/speedtest-exporter:2.1.2-local3 deathstar/speedtest-exporter-candidate:2.1.2-local4 ntopng-arm64:7.1 "
ds_prune_unused_images >"${WORK}/lb1.out" 2>&1
t_not "speedtest, its candidate and ntopng are kept" logged '^docker rmi (deathstar/speedtest-exporter|ntopng-arm64|sha-s|sha-k|sha-t)'
t_ok "another deathstar image is removed" logged '^docker rmi deathstar/other:1'
t_ok "so is somebody else's nmap" logged '^docker rmi example/deathstar/nmap:1'

# The Fing derivative: a previous candidate looks unused once a newer one runs
setup_home monitoring-current.yml "${NEW_IMG}" lb5
printf '%s\n' "sha-b ${NEW_IMG}" "sha-s deathstar/speedtest-exporter:2.1.2-local3" \
    "sha-k deathstar/speedtest-exporter-candidate:2.1.2-local4" "sha-m ${NMAP_IMG}" "sha-t ntopng-arm64:7.1" \
    "sha-f1 fing-agent-patched:candidate-1" "sha-f2 fing-agent-patched:candidate-2" \
    "sha-r fing-agent-rollback:20261226" "sha-u example/in-use:1" "sha-c pihole/pihole:2024.01.0" \
    "sha-o deathstar/other:1" >"${ST}/images"
printf '%s\n' "c1 sha-b" "c2 sha-f2" "c3 sha-u" >"${ST}/cimg"
t_eq "both Fing candidates are listed with the other local builds" "$(ds_local_build_images 2>/dev/null | tr '\n' ' ')" \
    "deathstar/speedtest-exporter:2.1.2-local3 deathstar/speedtest-exporter-candidate:2.1.2-local4 ${NMAP_IMG} ntopng-arm64:7.1 fing-agent-patched:candidate-1 fing-agent-patched:candidate-2 "
ds_prune_unused_images >"${WORK}/lb5.out" 2>&1
t_not "the previous Fing candidate and the running one are kept" logged '^docker rmi (fing-agent-patched|sha-f)'
t_not "so are the other local builds and the rollback tag" \
    logged '^docker rmi (deathstar/speedtest-exporter|deathstar/nmap|ntopng-arm64|fing-agent-rollback|sha-[skmtr])'
t_not "and an image a container uses" logged '^docker rmi (example/in-use|sha-u)'
t_ok "an ordinary unused image is removed by name" logged '^docker rmi pihole/pihole:2024.01.0'
t_ok "so is an undeclared local one" logged '^docker rmi deathstar/other:1'
t_not "with no blanket prune" logged 'image prune'

#===============================================================================
t_section "a local speedtest build is kept by the update, never pulled; the pinned one still is"
#===============================================================================
LOCAL_ST="deathstar/speedtest-exporter:2.1.2-local3"
local_speedtest() { sed -i "s|image: $(ds_stack_image speedtest)|image: ${LOCAL_ST}|" "${DIR}/docker-compose.yml"; }
never_pulled() { _dss_never_pulled_services | sort -u | tr '\n' ' '; }

setup_home monitoring-current.yml "${NEW_IMG}" lb2
install_current_config
local_speedtest
t_eq "speedtest is sealed with ntopng" "$(never_pulled)" "ntopng speedtest "
run_update lb2
t_not "the local speedtest is not pulled" logged 'compose pull.* speedtest'
t_ok "the other services still are" logged 'compose pull --quiet grafana'
t_ok "it is started under --pull never" up_never_pulls speedtest
t_eq "and no problem is recorded" "$(ds_security_problems_text)" ""
t_ok "the owner is told it is kept" grep -qF "Not pulling speedtest: ${LOCAL_ST} is a local build, kept as it is" "${WORK}/lb2.out"

setup_home monitoring-current.yml "${NEW_IMG}" lb3
install_current_config
local_speedtest
image_absent speedtest
run_update lb3
t_not "a missing local build is not downloaded by the start" logged '^IMPLICIT-PULL speedtest'
t_has "it is a failed start instead" "${DS_SECURITY_START_FAILED[*]}" "speedtest"

setup_home monitoring-current.yml "${NEW_IMG}" lb4
install_current_config
image_absent speedtest
t_eq "on the pinned upstream image only ntopng is sealed" "$(never_pulled)" "ntopng "
run_update lb4
t_ok "the pinned upstream speedtest is pulled, as on a fresh install" logged 'compose pull --quiet speedtest'
t_ok "and may arrive with its start" up_may_pull speedtest
t_not "ntopng is still never pulled" logged 'compose pull.* ntopng'
t_ok "and started under --pull never" up_never_pulls ntopng

#===============================================================================
t_section "a rollback that failed leaves Unbound out of the rest of the run"
#===============================================================================
# The resolver is partly restored: nothing that runs afterwards may pull, start or recreate it. The swap itself
# recreates it twice (the new resolver, then the failed attempt to bring the old one back)
failed_rollback() {
    export ASK_NEW=no-dnssec UP_FAIL_AT=2
}
stack_ups_naming_unbound() { grep -E '^docker compose up ' "${LOG}" | grep -v -- '--force-recreate' | grep -cE ' unbound( |$)' || true; }

setup_home monitoring-old.yml "${OLD_IMG}" f1u
failed_rollback
ds_update_monitoring_stack >"${WORK}/f1u.out" 2>&1
t_eq "update: the move ends as rollback-failed" "${DS_UNBOUND_SWAP}" rollback-failed
t_not "update: Unbound is not pulled" logged 'compose pull --quiet unbound'
t_eq "update: the stack's start does not name Unbound" "$(stack_ups_naming_unbound)" 0
t_eq "update: no recreate beyond the move's own two" "$(count '^docker compose up .*unbound')" 2
t_ok "update: the other services are still updated and started" logged '^docker compose up -d --no-build .*grafana'
t_has "update: the problem is still reported" "${DS_SECURITY_PROBLEMS[*]}" "unbound rollback incomplete"

setup_home monitoring-old.yml "${OLD_IMG}" f1s
failed_rollback
ds_security_deploy >"${WORK}/f1s.out" 2>&1
t_eq "setup: returns 1" "$?" 1
t_eq "setup: the move ends as rollback-failed" "${DS_UNBOUND_SWAP}" rollback-failed
t_eq "setup: the services' start does not name Unbound" "$(stack_ups_naming_unbound)" 0
t_eq "setup: no recreate beyond the move's own two" "$(count '^docker compose up .*unbound')" 2
t_ok "setup: the other services are still started" logged '^docker compose up -d --no-build .*suricata'

# A service of the owner's that depends on Unbound must not start it either. Setup leaves ntopng out when its image
# cannot be built, and then nothing is kept apart: the start is one plain "up", which follows dependencies
setup_home monitoring-old.yml "${OLD_IMG}" f1d
awk '{ print } /^  suricata:/ { print "    depends_on:"; print "      - unbound" }' "${DIR}/docker-compose.yml" >"${DIR}/x.yml" && mv "${DIR}/x.yml" "${DIR}/docker-compose.yml"
failed_rollback
(
    ds_ntopng_ensure_image() { return 1; }
    ds_security_deploy
    echo "swap=${DS_UNBOUND_SWAP}"
) >"${WORK}/f1d.out" 2>&1
t_ok "a dependency on Unbound: the move ends as rollback-failed" grep -qx 'swap=rollback-failed' "${WORK}/f1d.out"
t_ok "(the service that depends on it is started)" logged '^docker compose up .*suricata'
t_ok "with --no-deps, so its dependency cannot start Unbound" logged '^docker compose up .*--no-deps .*suricata'

# The playbook method asks for the move before the playbook and again in the update that follows it, in one run.
# Without a record of the failure the second call would pull, rewrite and recreate the half-restored resolver
setup_home monitoring-old.yml "${OLD_IMG}" f1p
failed_rollback
run_swap "${WORK}/f1p.out"
t_eq "second move: the first one ends as rollback-failed" "${DS_UNBOUND_SWAP}" rollback-failed
cp "${DIR}/docker-compose.yml" "${WORK}/f1p.restored"
: >"${LOG}"
ds_update_monitoring_stack >"${WORK}/f1p.update.out" 2>&1
t_eq "second move: the outcome stays for the rest of the run" "${DS_UNBOUND_SWAP}" rollback-failed
t_not "second move: nothing is pulled for Unbound" logged '^docker pull .*unbound|compose pull --quiet unbound'
t_eq "second move: nothing recreates or starts Unbound" "$(count '^docker compose up .*unbound')" 0
t_not "second move: Pi-hole is not restarted" logged '^docker restart pihole'
t_ok "second move: the definition is left as the rollback restored it" cmp -s "${WORK}/f1p.restored" "${DIR}/docker-compose.yml"
t_has "second move: the problem is reported again" "${DS_SECURITY_PROBLEMS[*]}" "unbound rollback incomplete"
unset ASK_NEW UP_FAIL_AT

# update.sh must not claim the old image runs when the rollback did not complete.
UPDATE="${T_PI}/update.sh"
for fn in add_attention note_unbound_swap_outcome; do
    # shellcheck disable=SC1090
    source <(sed -n "/^${fn}() {/,/^}/p" "${UPDATE}")
done
UPDATE_ATTENTION=()
CONFIG_DIR="${HOME_DIR}"
DS_UNBOUND_SWAP="rollback-failed"
_dss_unbound_cid() { printf 'unbound-id'; }
_dss_unbound_running_image() { printf 'resolver-test-image'; }
_dsh_docker() { printf 'exited'; }
note_unbound_swap_outcome
t_has "rollback failure is explicit" "${UPDATE_ATTENTION[*]}" "rollback FAILED"
t_has "the actual container state is reported" "${UPDATE_ATTENTION[*]}" "exited with image resolver-test-image"
t_lacks "failed rollback is not reported as running the old image" "${UPDATE_ATTENTION[*]}" "still runs its old image"

t_finish
