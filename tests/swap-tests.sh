#!/bin/bash
#===============================================================================
# File: swap-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the checked Unbound swap and of the update around it
#              (lib/security_stack.sh): ds_unbound_migrate, ds_update_monitoring_stack
#              and ds_prune_unused_images.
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

# What Pi-hole itself answers when asked for a name
_dss_pihole_ask() {
    echo "pihole-ask $1" >>"${LOG}"
    if [[ "$1" == "dnssec-failed.org" && "${PIHOLE_MODE:-ok}" == "ok" ]]; then
        echo ";; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1"
    else
        printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n;; ANSWER SECTION:\n%s. 300 IN A 192.0.2.1\n' "$1"
    fi
}

# unbound-checkconf in the image: CHECKCONF_RC=1 makes it reject the settings
fake_checkconf() {
    echo "checkconf-called" >>"${LOG}"
    if [[ " $* " == *" -o port "* ]]; then
        echo 5335
        return 0
    fi
    if [[ "${CHECKCONF_RC:-0}" == 0 ]]; then
        echo "unbound-checkconf: no errors in /etc/unbound/unbound.conf"
        return 0
    fi
    echo "/etc/unbound/custom.conf.d/deathstar.conf:3: error: syntax error"
    echo "unbound-checkconf: 1 errors in configuration file"
    return 1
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
    if [[ " $* " == *" --force-recreate "* && ( " $* " == *" unbound "* || "$*" == *" unbound" ) ]]; then
        cur="$(cat "${ST}/cid" 2>/dev/null || echo cid-0)"
        echo "cid-$((${cur#cid-} + 1))" >"${ST}/cid"
        ds_monitoring_service_image unbound >"${ST}/image"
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
            if [[ "$(cat "${ST}/image" 2>/dev/null)" == klutchell* && -n "${HEALTH_NEW_BAD:-}" ]]; then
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
# its services, their images and ntopng's build section (the one service built on the Pi)
fake_compose_config() {
    case "$*" in
        *" -q"*) return 0 ;;
        *"--services"*) _dsm_list_images docker-compose.yml | cut -f1 ;;
        *)
            printf 'services:\n'
            _dsm_list_images docker-compose.yml | awk -F'\t' '
                { printf "  %s:\n    image: %s\n", $1, $2 }
                $1 == "ntopng" { printf "    build:\n      context: ./ntopng\n" }'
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
                run) fake_checkconf "$@" ;;
                *) return 0 ;;
            esac
            ;;
        pull) [[ -z "${PULL_FAIL:-}" ]] ;;
        run) fake_checkconf "$@" ;;
        inspect) fake_inspect "$@" ;;
        exec) fake_exec "$@" ;;
        container) return 0 ;;
        image)
            shift
            if [[ "$1" == "inspect" && "$*" == *"--format"* ]]; then
                shift 3
                for prefix in "$@"; do grep " ${prefix}$" "${ST}/images" | cut -d' ' -f1; done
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
    DS_UNBOUND_SWAP="none"
    DS_SECURITY_PROBLEMS=()
}

# install_current_config: the shipped settings, as setup leaves them
install_current_config() {
    mkdir -p "${DIR}/unbound/custom.conf.d"
    cp "${ASSET_CONF}" "${DIR}/unbound/custom.conf.d/"
}

# run_swap <out file>: the swap, with its output kept
run_swap() {
    ds_unbound_migrate >"$1" 2>&1
    RC=$?
}

logged() { grep -qE -- "$1" "${LOG}"; }
count() { grep -cE -- "$1" "${LOG}" || true; }
line_of() { grep -nE -- "$1" "${LOG}" | head -n 1 | cut -d: -f1; }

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
    grep -E '^docker compose up -d --no-build ' "${LOG}" | grep -v -- '--force-recreate' | grep -vq ' unbound'
}

# The project as Compose resolves it, project path removed
resolved_model() {
    (cd "$1" && "${REAL_DOCKER}" compose -p t config 2>&1) | sed "s#$1##g"
}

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
    cp "${FIX}/monitoring-current.yml" "${WORK}/s1cur/docker-compose.yml"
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
t_section "Unbound defined by the generated override"
#===============================================================================
if [[ "${HAVE_COMPOSE}" != "1" ]]; then
    t_skip "the override scenarios" "docker compose is not installed (they need the merged project)"
else
    setup_home internet-pi-fresh.yml "${OLD_IMG}" s9
    ds_security_ensure_override >/dev/null 2>&1
    t_ok "the override is rendered" test -f "${DIR}/docker-compose.override.yml"
    sed -i "s#image: ${NEW_IMG}#image: ${OLD_IMG}#" "${DIR}/docker-compose.override.yml"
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

    setup_home internet-pi-fresh.yml "${OLD_IMG}" s9b
    ds_security_ensure_override >/dev/null 2>&1
    sed -i "s#image: ${NEW_IMG}#image: ${OLD_IMG}#" "${DIR}/docker-compose.override.yml"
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
    setup_home internet-pi-fresh.yml "${OLD_IMG}" s9c
    ds_security_ensure_override >/dev/null 2>&1
    sed -i "s#image: ${NEW_IMG}#image: ${OLD_IMG}#" "${DIR}/docker-compose.override.yml"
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

t_finish
