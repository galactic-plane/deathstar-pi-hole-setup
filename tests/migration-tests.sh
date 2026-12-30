#!/bin/bash
#===============================================================================
# File: migration-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the migration of base compose files (lib/stack_migration.sh)
#              and of the fresh-install render (post-playbook hardening plus the
#              override renderer). The rewriter is fed representative files from
#              tests/fixtures/compose and small ones written here:
#
#                a stock internet-pi base          -> pinned, contained, limited
#                the Pi's base before 2026-12-19   -> exactly today's definitions
#                today's base (the live Pi)        -> recognised, nothing touched
#                a customised base                 -> reported, never guessed at
#                a layout it does not parse        -> reported, never touched
#
#              plus the port, flag and log edge cases (19115 is not 9115, a
#              comment is not a port, a combined list keeps its other entries).
#
#              When docker compose is installed the rewritten files are really
#              validated with it, and the fresh-install render is resolved by
#              Compose; without it those checks are skipped and said so.
#              Everything happens in a temporary directory.
#
# Usage: ./tests/migration-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# Library functions are used through the globals they set (DSM_CHANGES and friends); the command
# substitutions in the assertions are compared, never checked; the YAML in the heredocs holds literal
# $ and quotes.
# shellcheck disable=SC2016,SC2034,SC2153,SC2154,SC2312,SC2317

T_NAME="migration"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"
# shellcheck disable=SC1091
source "${T_PI}/lib/security_stack.sh"

FIX="${T_FIXTURES}/compose"
# Today's base as it is once the owner has deleted the audit shim line: what a migrated old file is compared with
CURRENT_NOSHIM="${T_TMP}/monitoring-current-noshim.yml"
grep -v 'audit-shim.conf' "${FIX}/monitoring-current.yml" >"${CURRENT_NOSHIM}"
REAL_DOCKER="$(command -v docker || true)"
HAVE_COMPOSE=0
if [[ -n "${REAL_DOCKER}" ]] && "${REAL_DOCKER}" compose version >/dev/null 2>&1; then
    HAVE_COMPOSE=1
fi
COMPOSE_REJECT=0

# Compose is the real one when this machine has it, so the rewritten files are really validated.
# Everything else docker does is answered with success: nothing here talks to a daemon.
_dsh_docker() {
    if [[ "$1" != "compose" ]]; then
        return 0
    fi
    if [[ "${COMPOSE_REJECT}" == "1" && "$*" == *"config -q"* ]]; then
        return 1
    fi
    if [[ "${HAVE_COMPOSE}" == "1" ]]; then
        "${REAL_DOCKER}" "$@"
        return
    fi
    [[ "$*" == *"config -q"* ]]
}

new_home() {
    rm -rf "${T_TMP:?}/home"
    export DS_CONFIG_DIR="${T_TMP}/home" HOME="${T_TMP}/home"
    MON="${DS_CONFIG_DIR}/internet-monitoring"
    PIH="${DS_CONFIG_DIR}/pi-hole"
    mkdir -p "${MON}/grafana" "${MON}/ntopng" "${PIH}"
    : >"${MON}/grafana/config.monitoring"
    : >"${MON}/ntopng/Dockerfile"
    OUT="${T_TMP}/out"
    : >"${OUT}"
    DSH_CHANGED="false"
    DSH_LAST_BACKUP=""
    COMPOSE_REJECT=0
}

# place <fixture>: the monitoring project's base file, and a pristine copy to compare with
place() {
    cp "${FIX}/$1" "${MON}/docker-compose.yml"
    cp "${FIX}/$1" "${T_TMP}/orig.yml"
}

# write_base: the monitoring base file from stdin
write_base() {
    cat >"${MON}/docker-compose.yml"
    cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
}

# run_mon [flags]: migrate the monitoring project; the report lands in OUTTEXT
run_mon() {
    DSH_CHANGED="false"
    DSH_LAST_BACKUP=""
    ds_migrate_monitoring "$@" >"${OUT}" 2>&1
    RC=$?
    OUTTEXT="$(<"${OUT}")"
}

run_pihole() {
    DSH_CHANGED="false"
    DSH_LAST_BACKUP=""
    ds_migrate_compose "${PIH}" "pi-hole" >"${OUT}" 2>&1
    RC=$?
    OUTTEXT="$(<"${OUT}")"
}

backups() {
    compgen -G "${MON}/docker-compose.yml.bak.*" | wc -l | tr -d ' '
}

# A compose file as a model, whatever its spelling: comments, blank lines and the document marker are
# dropped, "logging: *logging" is written out and the keys of each service are sorted. The anchor itself
# (block or flow style) is not compared here: anchor_ok says what it must be. Two files with the same
# canon define the same services; a file that differs by one line differs here too.
canon() {
    awk '
        function flush() { if (grp != "") print "S\t" svc "\t" grp; grp = "" }
        /^[[:space:]]*(#.*)?$/ || /^---$/ { next }
        { line = $0; sub(/[[:space:]]+$/, "", line) }
        /^[^ ]/ {
            flush(); in_services = (line == "services:"); svc = ""
            in_anchor = (line ~ /^x-logging:/)
            if (in_anchor) print "T\tx-logging"
            else if (!in_services) print "T\t" line
            next
        }
        in_anchor { next }
        !in_services { print "T\t" line; next }
        line ~ /^  [A-Za-z0-9_.-]+:$/ { flush(); svc = line; sub(/^  /, "", svc); sub(/:$/, "", svc); next }
        line ~ /^    [^ ]/ {
            flush()
            if (line == "    logging: *logging") {
                line = "    logging: ##       driver: json-file ##       options: ##         max-size: \"10m\" ##         max-file: \"3\""
            }
            grp = line
            next
        }
        { grp = grp " ## " line }
        END { flush() }
    ' "$1" | LC_ALL=C sort
}

# svc_block <file> <service>: the lines of one service, comments and blank lines left out
svc_block() {
    awk -v want="$2" '
        /^[^ #]/ { in_svc = ($0 ~ /^services:/); on = 0; next }
        !in_svc || /^[[:space:]]*(#.*)?$/ { next }
        /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { name = $1; sub(/:$/, "", name); on = (name == want) }
        on { print }
    ' "$1"
}

# The top-level volumes block and every named-volume mount: a renamed volume is an empty one
volume_facts() {
    awk '/^volumes:/ { on = 1; print; next } /^[^ #]/ { on = 0 } on' "$1"
    grep -E '^[[:space:]]+-[[:space:]]+[A-Za-z0-9_]+:/' "$1"
}

# Compose accepts the file in this project directory (or there is no Compose to ask)
compose_accepts() {
    [[ "${HAVE_COMPOSE}" == "1" ]] || return 0
    (cd "$1" && "${REAL_DOCKER}" compose config -q)
}

needs_compose() {
    t_skip "$1" "docker compose is not installed"
}

same_model() {
    t_eq "$1" "$(diff <(canon "$2") <(canon "$3"))" ""
}

# ref_project <fixture or path>: a project directory holding one of the fixtures, to compare resolved models with
ref_project() {
    local src="${FIX}/$1"
    [[ "$1" == /* ]] && src="$1"
    rm -rf "${T_TMP}/ref"
    mkdir -p "${T_TMP}/ref/internet-monitoring/grafana" "${T_TMP}/ref/internet-monitoring/ntopng"
    : >"${T_TMP}/ref/internet-monitoring/grafana/config.monitoring"
    : >"${T_TMP}/ref/internet-monitoring/ntopng/Dockerfile"
    cp "${src}" "${T_TMP}/ref/internet-monitoring/docker-compose.yml"
    REF="${T_TMP}/ref/internet-monitoring"
}

# model_json <project dir>: the project as Compose resolves it, with the project path made relative
model_json() {
    (cd "$1" && "${REAL_DOCKER}" compose config --format json 2>/dev/null) | sed "s|$1|@|g" \
        | python3 -c 'import json, sys; print(json.dumps(json.load(sys.stdin), sort_keys=True, indent=1))'
}

# same_resolved <name> <project dir> <project dir>
same_resolved() {
    if [[ "${HAVE_COMPOSE}" != "1" ]]; then
        needs_compose "$1"
        return 0
    fi
    t_eq "$1" "$(diff <(model_json "$2") <(model_json "$3"))" ""
}

#===============================================================================
t_section "today's base (the live Pi): recognised as current, only the shim is noted"
#===============================================================================
# The fixture is the live file's real structure: a flow-style logging anchor (options: {...}), the old
# audit shim mount on unbound, and none of the healthchecks, pull_policy or tmpfs the file never had.
# The parser used to read only block-style options, so every one of its services was "left alone".
t_has "(the fixture: the anchor is flow style)" "$(<"${FIX}/monitoring-current.yml")" 'options: {max-size: "10m", max-file: "3"}'
t_has "(the fixture: the shim is there)" "$(<"${FIX}/monitoring-current.yml")" "audit-shim.conf"
t_lacks "(the fixture: no pull_policy the live file does not have)" "$(grep -v '^#' "${FIX}/monitoring-current.yml")" "pull_policy"
t_lacks "(the fixture: no tmpfs the live file does not have)" "$(grep -v '^#' "${FIX}/monitoring-current.yml")" "tmpfs"
t_eq "(the fixture: two healthchecks only, speedtest's and unbound's)" "$(grep -c 'healthcheck:' "${FIX}/monitoring-current.yml")" 2
new_home
place monitoring-current.yml
run_mon --unbound
t_eq "no change is made" "${DSH_CHANGED}" "false"
t_eq "nothing to migrate" "${DSM_CHANGES}" 0
t_eq "nothing is left alone either: all ten services are current" "${DSM_LEFT_ALONE}" 0
t_has "the shim is the one thing named" "${OUTTEXT}" "old audit shim"
t_eq "and it is exactly one note" "$(grep -c '^\[' <<<"${OUTTEXT}")" 1
t_eq "that note is information, not a warning" "$(grep -c '^\[INFO\] ' <<<"${OUTTEXT}")" 1
t_lacks "no service is called a custom definition" "${OUTTEXT}" "left alone"
t_lacks "the anchor is not doubted" "${OUTTEXT}" "does not point at"
t_has "with the one-line removal" "${OUTTEXT}" "docker compose up -d --force-recreate --no-deps unbound"
t_ok "the file is byte for byte the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "no backup is taken" "$(backups)" 0
run_mon
t_eq "without --unbound: nothing changes either" "${DSH_CHANGED}${DSM_CHANGES}${DSM_LEFT_ALONE}" "false00"
run_mon --check
t_eq "with --check: nothing to do, the shim note only" "${DSM_CHANGES}${DSM_LEFT_ALONE}$(grep -c '^\[' <<<"${OUTTEXT}")" "001"
t_ok "and the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"

new_home
place monitoring-current.yml
DS_CONFIG_DIR="${T_TMP}/home" ds_apply_stack_hardening --no-restart >"${OUT}" 2>&1
OUTTEXT="$(<"${OUT}")"
t_ok "the whole post-playbook pass leaves it alone" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "and takes no backup" "$(backups)" 0
t_eq "and leaves nothing alone" "${DS_HARDEN_LEFT_ALONE}" 0
ds_security_ensure_override >>"${OUT}" 2>&1
t_not "the override renderer creates no override for a base that defines all five" test -e "${MON}/docker-compose.override.yml"

t_section "today's base without the shim line (after the owner's one-line fix): nothing to report"
new_home
place monitoring-current.yml
grep -v 'audit-shim.conf' "${MON}/docker-compose.yml" >"${T_TMP}/noshim.yml"
cp "${T_TMP}/noshim.yml" "${MON}/docker-compose.yml"
cp "${T_TMP}/noshim.yml" "${T_TMP}/orig.yml"
run_mon --unbound
t_eq "the report is empty" "${OUTTEXT}" ""
t_eq "no change and nothing left alone" "${DSH_CHANGED}${DSM_CHANGES}${DSM_LEFT_ALONE}" "false00"
t_ok "the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"

t_section "today's Pi-hole file (the live Pi): the same flow-style anchor, recognised"
new_home
cp "${FIX}/pihole-current.yml" "${PIH}/docker-compose.yml"
cp "${FIX}/pihole-current.yml" "${T_TMP}/orig.yml"
run_pihole
t_eq "the report is empty" "${OUTTEXT}" ""
t_eq "no change, nothing to migrate, nothing left alone" "${DSH_CHANGED}${DSM_CHANGES}${DSM_LEFT_ALONE}" "false00"
t_ok "the file is byte for byte the same" cmp "${PIH}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "no backup" "$(compgen -G "${PIH}/docker-compose.yml.bak.*" | wc -l | tr -d ' ')" 0

#===============================================================================
t_section "the Pi's base before 2026-12-19: brought to today's definitions"
#===============================================================================
new_home
place monitoring-old.yml
run_mon --unbound
t_eq "the rewrite is accepted" "${RC}" 0
t_eq "the file changed" "${DSH_CHANGED}" "true"
same_model "the result is today's base (same definitions, whatever the spelling)" "${MON}/docker-compose.yml" "${CURRENT_NOSHIM}"
ref_project "${CURRENT_NOSHIM}"
same_resolved "and Compose resolves it to the same project as today's base" "${MON}" "${REF}"
t_eq "one backup" "$(backups)" 1
t_ok "the backup is the file as it was" cmp "${DSH_LAST_BACKUP}" "${T_TMP}/orig.yml"
t_eq "nothing is left alone" "${DSM_LEFT_ALONE}" 0
t_has "images are reported" "${OUTTEXT}" "image prom/prometheus:latest -> $(ds_stack_image prometheus)"
t_has "the Unbound block is replaced" "${OUTTEXT}" "image mvance/unbound-rpi:1.22.0 -> $(ds_stack_image unbound)"
t_has "the privileged node-exporter is reported" "${OUTTEXT}" "no longer privileged"
t_has "ports are reported" "${OUTTEXT}" "port 9115 is no longer published on every interface"
t_has "log limits are reported" "${OUTTEXT}" "log limits added"
t_has "the deprecated flag is reported" "${OUTTEXT}" "ignored-mount-points flag -> mount-points-exclude"
t_has "the console flags are reported" "${OUTTEXT}" "removed the --web.console.* flags"
t_eq "the volumes are exactly as they were" "$(volume_facts "${MON}/docker-compose.yml")" "$(volume_facts "${T_TMP}/orig.yml")"
t_lacks "ntfy_data was not renamed to the template's ntfy_cache" "$(<"${MON}/docker-compose.yml")" "ntfy_cache"
t_has "the unused unbound_data is still declared" "$(<"${MON}/docker-compose.yml")" "unbound_data: {}"
t_eq "ntopng gains log limits and nothing else" "$(svc_block "${MON}/docker-compose.yml" ntopng | grep -v 'logging: \*logging')" "$(svc_block "${T_TMP}/orig.yml" ntopng)"
t_has "the limits are the one line" "$(svc_block "${MON}/docker-compose.yml" ntopng)" "    logging: *logging"
t_has "its image stays the one it was built as" "$(svc_block "${MON}/docker-compose.yml" ntopng)" "image: ntopng-arm64:7.1"
t_eq "Prometheus keeps its LAN port" "$(svc_block "${MON}/docker-compose.yml" prometheus | grep -c '^      - 9090:9090$')" 1
t_eq "Grafana keeps its LAN port" "$(svc_block "${MON}/docker-compose.yml" grafana | grep -c '^      - 3030:3000$')" 1
if [[ "${HAVE_COMPOSE}" == "1" ]]; then
    t_ok "Compose accepts the result" compose_accepts "${MON}"
else
    needs_compose "Compose accepts the result"
fi

t_section "the same base, second run: nothing changes"
cp "${MON}/docker-compose.yml" "${T_TMP}/after1.yml"
run_mon --unbound
t_eq "no change" "${DSH_CHANGED}" "false"
t_eq "nothing to migrate" "${DSM_CHANGES}" 0
t_eq "the report is empty" "${OUTTEXT}" ""
t_ok "the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/after1.yml"
t_eq "no second backup" "$(backups)" 1

t_section "the same base without --unbound: the resolver is left for the checked swap"
new_home
place monitoring-old.yml
run_mon
t_eq "everything else is migrated" "${DSH_CHANGED}" "true"
t_has "the mvance image is still named" "$(<"${MON}/docker-compose.yml")" "image: mvance/unbound-rpi:1.22.0"
t_eq "its block is not touched" "$(svc_block "${MON}/docker-compose.yml" unbound)" "$(svc_block "${T_TMP}/orig.yml" unbound)"
t_lacks "not even for log limits: any edit would recreate the resolver outside the swap" "$(svc_block "${MON}/docker-compose.yml" unbound)" "logging"
t_has "the swap is announced" "${OUTTEXT}" "checked Unbound swap"
t_eq "a pending move is not 'left alone'" "${DSM_LEFT_ALONE}" 0
t_has "Prometheus is migrated" "$(svc_block "${MON}/docker-compose.yml" prometheus)" "image: $(ds_stack_image prometheus)"
run_mon
t_eq "a second run changes nothing" "${DSH_CHANGED}" "false"

t_section "--check reports what would change and writes nothing"
new_home
place monitoring-old.yml
run_mon --unbound --check
t_has "the report says update.sh brings it forward" "${OUTTEXT}" "update.sh brings it forward"
t_ok "the file is untouched" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "no backup" "$(backups)" 0
t_eq "the changes are counted" "$((DSM_CHANGES > 10))" 1

#===============================================================================
t_section "a custom base: only what is recognised is rewritten, the rest is reported"
#===============================================================================
new_home
place monitoring-custom.yml
run_mon --unbound
t_eq "nothing here is a known pattern: no change" "${DSH_CHANGED}" "false"
t_ok "the file is byte for byte the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "no backup" "$(backups)" 0
t_eq "seven definitions are reported" "${DSM_LEFT_ALONE}" 7
t_has "a held-back Prometheus is named" "${OUTTEXT}" "prometheus: image prom/prometheus:v2.45.0 is not a tag this repo knows"
t_has "a mirror image is named" "${OUTTEXT}" "speedtest: image registry.example.net/mirror/speedtest-exporter:1.2.3"
t_has "a resolver of the owner's own is named" "${OUTTEXT}" "unbound: image ghcr.io/example/unbound:custom"
t_has "19115:9115 is not the exporter port" "${OUTTEXT}" "ping: published port 19115:9115 is not a known pattern"
t_has "a combined list is reported entry by entry" "${OUTTEXT}" "ping: published port 127.0.0.1:9116:9116 is not a known pattern"
t_has "the owner's node-exporter settings are named" "${OUTTEXT}" "nodeexp: privileged: true kept"
t_has "other log options are named" "${OUTTEXT}" "alertmanager: log options differ from json-file 10m x 3"
t_lacks "a comment that mentions 9115 is not a port" "${OUTTEXT}" "# ports"
t_lacks "nothing is migrated" "${OUTTEXT}" "[INFO]"

t_section "a mixed base: the known-old services move, the custom image stays"
new_home
place monitoring-old.yml
sed -i 's|image: grafana/grafana:latest|image: grafana/grafana:11.2.0|' "${MON}/docker-compose.yml"
cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
run_mon --unbound
t_has "the owner's Grafana tag stays" "$(svc_block "${MON}/docker-compose.yml" grafana)" "image: grafana/grafana:11.2.0"
t_has "and is reported" "${OUTTEXT}" "grafana: image grafana/grafana:11.2.0 is not a tag this repo knows"
t_has "the rest is migrated" "$(svc_block "${MON}/docker-compose.yml" ping)" "image: $(ds_stack_image ping)"
t_has "log limits do not depend on the image" "$(svc_block "${MON}/docker-compose.yml" grafana)" "logging: *logging"
t_has "the old resolver is replaced" "$(svc_block "${MON}/docker-compose.yml" unbound)" "image: $(ds_stack_image unbound)"
t_eq "exactly one definition is left alone" "${DSM_LEFT_ALONE}" 1
run_mon --unbound
t_eq "a second run changes nothing" "${DSH_CHANGED}" "false"

#===============================================================================
t_section "log limits on Unbound: added only inside the checked swap"
#===============================================================================
# Any edit to Unbound's block makes Compose recreate the resolver, and a recreate belongs to the
# checked sequence (health, Pi-hole restart, DNS verified). Everywhere else it is reported.

# strip_unbound_logging: the placed base without the "logging: *logging" line of its Unbound service
strip_unbound_logging() {
    awk '/^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { in_unbound = ($1 == "unbound:") } !(in_unbound && $0 == "    logging: *logging")' \
        "${MON}/docker-compose.yml" >"${T_TMP}/nolog.yml"
    cp "${T_TMP}/nolog.yml" "${MON}/docker-compose.yml"
    cp "${T_TMP}/nolog.yml" "${T_TMP}/orig.yml"
}

new_home
place monitoring-current.yml
strip_unbound_logging
t_lacks "(the fixture: today's resolver without its limits)" "$(svc_block "${MON}/docker-compose.yml" unbound)" "logging"
run_mon --unbound
t_eq "the current image without limits: no change is made" "${DSH_CHANGED}" "false"
t_ok "the file is byte for byte the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "no backup" "$(backups)" 0
t_eq "it is reported once" "${DSM_LEFT_ALONE}" 1
t_has "with what to do" "${OUTTEXT}" "unbound: no log limits - left alone"
run_mon
t_ok "the same without --unbound" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "and still reported once" "${DSM_LEFT_ALONE}" 1

new_home
place monitoring-current.yml
sed -i "s|image: $(ds_stack_image prometheus)|image: prom/prometheus:latest|" "${MON}/docker-compose.yml"
strip_unbound_logging
run_mon --unbound
t_has "the other services still move" "$(svc_block "${MON}/docker-compose.yml" prometheus)" "image: $(ds_stack_image prometheus)"
t_eq "Unbound's block is as it was" "$(svc_block "${MON}/docker-compose.yml" unbound)" "$(svc_block "${T_TMP}/orig.yml" unbound)"
t_eq "Unbound is the one definition left alone" "${DSM_LEFT_ALONE}" 1

new_home
place monitoring-current.yml
sed -i 's|image: klutchell/unbound:1.26.3|image: ghcr.io/example/unbound:custom|' "${MON}/docker-compose.yml"
strip_unbound_logging
run_mon --unbound
t_ok "a custom image without limits is not touched either" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "and reported once, for its image" "${DSM_LEFT_ALONE}" 1
t_has "naming the image" "${OUTTEXT}" "unbound: image ghcr.io/example/unbound:custom is not a tag this repo knows"
t_lacks "not for its limits as well" "${OUTTEXT}" "no log limits"

new_home
place monitoring-current.yml
sed -i 's|image: klutchell/unbound:1.26.3|image: klutchell/unbound:latest|' "${MON}/docker-compose.yml"
strip_unbound_logging
run_mon
t_ok "a floating klutchell tag is left for the swap: the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_has "the move is announced" "${OUTTEXT}" "checked Unbound swap"
t_eq "and is not 'left alone'" "${DSM_LEFT_ALONE}" 0
t_lacks "no limits are added behind the swap's back" "$(svc_block "${MON}/docker-compose.yml" unbound)" "logging"
run_mon --unbound
t_eq "the swap's own rewrite is accepted" "${RC}" 0
t_has "pins the tag" "$(svc_block "${MON}/docker-compose.yml" unbound)" "image: $(ds_stack_image unbound)"
t_has "and adds the limits" "$(svc_block "${MON}/docker-compose.yml" unbound)" "logging: *logging"
same_model "which makes it today's base (the shim line stays: it is the owner's to delete)" "${MON}/docker-compose.yml" "${FIX}/monitoring-current.yml"
run_mon --unbound
t_eq "a second run changes nothing" "${DSH_CHANGED}" "false"

new_home
cp "${CURRENT_NOSHIM}" "${MON}/docker-compose.yml"
cp "${CURRENT_NOSHIM}" "${T_TMP}/orig.yml"
run_mon --unbound
t_eq "the current image with its limits: nothing to report" "${OUTTEXT}" ""
t_ok "and nothing to write" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"

#===============================================================================
t_section "a klutchell Unbound with a fault in its definition"
#===============================================================================
# The image is distroless, so a shell healthcheck can never pass; this build's drill reads -p before @server; and
# 5335 belongs inside Docker. A floating tag on such a definition used to be repinned under the same healthcheck:
# the swap rolled it back, the rollback waited on the same healthcheck, and DNS blipped at every update.

KL_VOLS=("    volumes:" "      - /etc/localtime:/etc/localtime:ro" "      - ./unbound/custom.conf.d:/etc/unbound/custom.conf.d:ro")
KL_HC='      test: ["CMD", "drill", "-p", "5335", "@127.0.0.1", "cloudflare.com", "A"]'
KL_SHELL='      test: ["CMD-SHELL", "drill -p 5335 @127.0.0.1 cloudflare.com || exit 1"]'

# kl_case <image> <flag: --unbound or empty> <the Unbound block's lines after "restart: always", as they are>
kl_case() {
    local image="$1" flag="$2"
    shift 2
    new_home
    {
        printf 'services:\n  unbound:\n    image: %s\n    restart: always\n' "${image}"
        printf '%s\n' "$@"
        printf '    logging:\n      driver: json-file\n      options:\n        max-size: "10m"\n        max-file: "3"\n'
        printf '    networks:\n      - back-tier\n'
        printf 'networks:\n  back-tier:\n'
    } >"${MON}/docker-compose.yml"
    cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
    run_mon ${flag:+"${flag}"}
    UNB="$(svc_block "${MON}/docker-compose.yml" unbound)"
}

# A pinned image is not rewritten (recreating it belongs to the checked swap, which it never enters): it is reported
for flag in "" "--unbound"; do
    kl_case "$(ds_stack_image unbound)" "${flag}" "${KL_VOLS[@]}" "    healthcheck:" "${KL_SHELL}"
    t_ok "pinned, shell healthcheck ${flag}: the file is not rewritten" cmp -s "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
    t_eq "and it is reported once" "${DSM_LEFT_ALONE}" 1
    t_has "naming the shell healthcheck" "${OUTTEXT}" "unbound: definition problem: its healthcheck is a shell command (CMD-SHELL or a plain string)"
    t_has "and the way out" "${OUTTEXT}" "replace the block with the unbound: service of docker-compose.security.yml"
done

kl_case "$(ds_stack_image unbound)" "" "${KL_VOLS[@]}" "    healthcheck:" "      test: drill -p 5335 @127.0.0.1 cloudflare.com"
t_has "a plain string is a shell command too" "${OUTTEXT}" "its healthcheck is a shell command"
kl_case "$(ds_stack_image unbound)" "" "${KL_VOLS[@]}" "    healthcheck:" "      test:" "        - CMD-SHELL" "        - drill -p 5335 @127.0.0.1 cloudflare.com"
t_has "so is a block list that starts with CMD-SHELL" "${OUTTEXT}" "its healthcheck is a shell command"
kl_case "$(ds_stack_image unbound)" "" "${KL_VOLS[@]}" "    healthcheck:" '      test: ["CMD", "drill", "@127.0.0.1", "-p", "5335", "cloudflare.com", "A"]'
t_has "drill with @server before -p is named" "${OUTTEXT}" "its healthcheck does not put -p 5335 ahead of the server, so drill asks port 53"
t_lacks "it is not a shell healthcheck" "${OUTTEXT}" "shell command"
kl_case "$(ds_stack_image unbound)" "" "${KL_VOLS[@]}" "    healthcheck:" '      test: ["CMD", "drill", "@127.0.0.1", "cloudflare.com", "A"]'
t_has "drill without -p at all asks port 53 as well" "${OUTTEXT}" "does not put -p 5335 ahead of the server"

kl_case "$(ds_stack_image unbound)" "" "${KL_VOLS[@]}" "    healthcheck:" "${KL_HC}" "    ports:" '      - "5335:5335/udp"'
t_has "5335 published on every interface is named" "${OUTTEXT}" "unbound: definition problem: 5335 is published on every interface"
t_ok "and the file is not rewritten" cmp -s "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
for ports in '    ports:\n      - 5335:5335' '    ports:\n      - "0.0.0.0:5335:5335"' '    ports: ["5335:5335", "5335:5335/udp"]' '    ports:\n      - 5335'; do
    kl_case "$(ds_stack_image unbound)" "" "${KL_VOLS[@]}" "    healthcheck:" "${KL_HC}" "$(printf '%b' "${ports}")"
    t_has "published, written ${ports//\\n/ }" "${OUTTEXT}" "5335 is published on every interface"
done
kl_case "$(ds_stack_image unbound)" "" "${KL_VOLS[@]}" "    healthcheck:" "${KL_HC}" "    ports:" '      - "127.0.0.1:5335:5335"'
t_eq "published on loopback only is not a fault" "${DSM_LEFT_ALONE}" 0
kl_case "$(ds_stack_image unbound)" "" "    healthcheck:" "${KL_HC}"
t_has "no custom.conf.d mount: the settings update.sh checks are not the ones Unbound loads" "${OUTTEXT}" "./unbound/custom.conf.d is not mounted"

kl_case "$(ds_stack_image unbound)" "--unbound" "${KL_VOLS[@]}" "    healthcheck:" "${KL_HC}"
t_eq "the live definition: nothing to report" "${OUTTEXT}" ""
t_eq "and nothing left alone" "${DSM_LEFT_ALONE}" 0

# A floating tag with a fault: the template's block, inside the checked swap only
kl_case "klutchell/unbound:latest" "--unbound" "${KL_VOLS[@]}" "    healthcheck:" "${KL_SHELL}"
t_has "latest, shell healthcheck: the image is pinned" "${UNB}" "image: $(ds_stack_image unbound)"
t_lacks "the shell healthcheck is gone" "${UNB}" "CMD-SHELL"
t_has "the template's healthcheck is in" "${UNB}" '"CMD", "drill", "-p", "5335", "@127.0.0.1", "cloudflare.com", "A"'
t_has "and says why" "${OUTTEXT}" "(the template's definition replaces the block: its healthcheck is a shell command"
t_eq "migrated, not left alone" "${DSM_LEFT_ALONE}" 0
run_mon --unbound
t_eq "a second run changes nothing" "${DSH_CHANGED}${DSM_CHANGES}" "false0"

kl_case "klutchell/unbound:latest" "--unbound" "${KL_VOLS[@]}" "      - ./unbound/audit-shim.conf:/opt/unbound/etc/unbound/unbound.conf:ro" "    healthcheck:" "${KL_SHELL}"
t_lacks "the old audit shim goes with the block it was in" "${UNB}" "audit-shim"
kl_case "klutchell/unbound:latest" "--unbound" "${KL_VOLS[@]}" "    healthcheck:" "${KL_HC}" "    ports:" '      - "5335:5335"'
t_lacks "latest with 5335 published: the port is gone" "${UNB}" "ports:"
t_has "and the image is pinned" "${UNB}" "image: $(ds_stack_image unbound)"
t_has "and says why" "${OUTTEXT}" "the template's definition replaces the block: 5335 is published on every interface"

kl_case "klutchell/unbound:latest" "" "${KL_VOLS[@]}" "    healthcheck:" "${KL_SHELL}"
t_ok "without --unbound the file is not rewritten" cmp -s "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_has "the swap is announced, with what it also replaces" "${OUTTEXT}" "checked Unbound swap, which also replaces the definition: its healthcheck is a shell command"
t_eq "it is not 'left alone'" "${DSM_LEFT_ALONE}" 0

# Anything else in the definition is the owner's: the image stays, so the swap is blocked before anything stops
kl_case "klutchell/unbound:latest" "--unbound" "${KL_VOLS[@]}" "    cap_add: [NET_ADMIN]" "    healthcheck:" "${KL_SHELL}"
t_ok "latest, a shell healthcheck and a setting of the owner's: not rewritten" cmp -s "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_has "the image stays" "${UNB}" "image: klutchell/unbound:latest"
t_has "reported as not the template's" "${OUTTEXT}" "image klutchell/unbound:latest with a definition that is not the template's - left alone"
t_eq "left alone, once" "${DSM_LEFT_ALONE}" 1
kl_case "klutchell/unbound:latest" "--unbound" "${KL_VOLS[@]}" "    cap_add: [NET_ADMIN]" "    healthcheck:" "${KL_HC}"
t_ok "latest with nothing wrong but a setting of the owner's: not repinned either" cmp -s "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "reported" "${DSM_LEFT_ALONE}" 1
kl_case "klutchell/unbound:latest" "--unbound" "    volumes:" "      - /etc/localtime:/etc/localtime:ro" "      - ./unbound/unbound.conf:/etc/unbound/unbound.conf:ro" "    healthcheck:" "${KL_HC}"
t_ok "latest with its own config mounted instead of custom.conf.d: not repinned (the checks would run on other settings)" cmp -s "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_has "reported" "${OUTTEXT}" "with a definition that is not the template's - left alone"
kl_case "klutchell/unbound:latest" "--unbound" "${KL_VOLS[@]}" "    healthcheck:" "${KL_HC}" "    ports:" '      - "127.0.0.1:5335:5335"'
t_ok "latest with 5335 on loopback: a setting of the owner's, not rewritten" cmp -s "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
kl_case "klutchell/unbound:latest" "" "${KL_VOLS[@]}" "    cap_add: [NET_ADMIN]" "    healthcheck:" "${KL_HC}"
t_has "without --unbound an unknown shape is reported as such, not as a move update.sh will make" "${OUTTEXT}" "with a definition that is not the template's - left alone"
t_lacks "no promise of a swap" "${OUTTEXT}" "checked Unbound swap"
kl_case "mvance/unbound-rpi:1.22.0" "" "    cap_add: [NET_ADMIN]"
t_has "the same for the old image" "${OUTTEXT}" "with a definition that is not the old template's - left alone"

kl_case "klutchell/unbound:latest" "--unbound" "${KL_VOLS[@]}" "    healthcheck:" "${KL_HC}"
t_has "latest with nothing wrong: only the image moves" "${UNB}" "image: $(ds_stack_image unbound)"
t_lacks "and nothing is said about a definition" "${OUTTEXT}" "template's definition"

#===============================================================================
t_section "flow-style log options: in the anchor and in a service's own block"
#===============================================================================
# flow_case <top-level lines> <logging lines of the service>: a current ping service that publishes
# nothing, so that only the log limits are in play
flow_case() {
    new_home
    {
        printf '%b' "$1"
        printf 'services:\n  ping:\n    image: %s\n    restart: always\n    expose:\n      - 9115\n' "$(ds_stack_image ping)"
        printf '%b' "$2"
    } >"${MON}/docker-compose.yml"
    cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
    run_mon
}

for form in \
    'x-logging: &logging\n  driver: json-file\n  options: {max-size: "10m", max-file: "3"}\n\n' \
    'x-logging: &logging\n  driver: json-file\n  options: {max-size: "10m", max-file: "3"}  # as on the live Pi\n\n' \
    'x-logging: &logging\n  driver: json-file\n  options: { max-file: 3, max-size: 10m }\n\n' \
    "x-logging: &logging\n  driver: json-file\n  options: {max-size: '10m', max-file: '3'}\n\n" \
    'x-logging: &logging\n  options: {max-size: "10m", max-file: "3"}\n  driver: json-file\n\n' \
    'x-logging: &logging {driver: json-file, options: {max-size: "10m", max-file: "3"}}\n\n' \
    'x-logging: &logging { options: { max-file: "3", max-size: "10m" }, driver: json-file }  # one line\n\n'; do
    label="${form//\\n/ }"
    flow_case "${form}" '    logging: *logging\n'
    t_eq "anchor [${label}]: understood, nothing to do" "${DSH_CHANGED}${DSM_CHANGES}${DSM_LEFT_ALONE}" "false00"
    t_eq "anchor [${label}]: and nothing is said" "${OUTTEXT}" ""
    t_ok "anchor [${label}]: the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
done

for form in \
    '    logging: {driver: json-file, options: {max-size: "10m", max-file: "3"}}\n' \
    '    logging: {options: {max-file: "3", max-size: "10m"}, driver: json-file}  # inline\n' \
    '    logging:\n      driver: json-file\n      options: {max-size: "10m", max-file: "3"}\n'; do
    label="${form//\\n/ }"
    flow_case '' "${form}"
    t_eq "service [${label}]: a current definition, nothing to do" "${DSH_CHANGED}${DSM_CHANGES}${DSM_LEFT_ALONE}" "false00"
    t_eq "service [${label}]: and nothing is said" "${OUTTEXT}" ""
done

# Anything that is not exactly json-file, 3 files, 10m is somebody's own choice: reported, never rewritten
for form in \
    'options: {max-size: "50m", max-file: "3"}' \
    'options: {max-size: "10m", max-file: "5"}' \
    'options: {max-size: "10m"}' \
    'options: {max-size: "10m", max-file: "3", compress: "true"}' \
    'options: {max-size: "10m", max-file: "3"' \
    'options: {max-size: "10m", max-size: "10m", max-file: "3"}' \
    'options: [max-size, 10m]' \
    'options: {}'; do
    flow_case "x-logging: &logging\n  driver: json-file\n  ${form}\n\n" '    logging: *logging\n'
    t_eq "${form}: not our limits, so nothing is rewritten" "${DSH_CHANGED}${DSM_CHANGES}" "false0"
    t_ok "${form}: the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
    t_has "${form}: reported" "${OUTTEXT}" "ping: logging: *logging does not point at a json-file 10m x 3 anchor - left alone"
    t_eq "${form}: as one definition left alone" "${DSM_LEFT_ALONE}" 1
done
flow_case 'x-logging: &logging {driver: local, options: {max-size: "10m", max-file: "3"}}\n\n' '    logging: *logging\n'
t_has "a flow anchor with another driver is not ours" "${OUTTEXT}" "does not point at a json-file 10m x 3 anchor"
flow_case '' '    logging: {driver: json-file, options: {max-size: "20m", max-file: "3"}}\n'
t_has "a service's own flow block with other limits is reported" "${OUTTEXT}" "ping: log options differ from json-file 10m x 3 - left alone"
t_ok "and left as it is" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"

# A service without limits joins the anchor that is there; a wrong anchor is never pointed at
flow_case 'x-logging: &logging\n  driver: json-file\n  options: {max-size: "10m", max-file: "3"}\n\n' ''
t_eq "a service without limits is migrated" "${DSH_CHANGED}${DSM_CHANGES}" "true1"
t_has "it points at the flow-style anchor" "$(svc_block "${MON}/docker-compose.yml" ping)" "    logging: *logging"
t_eq "no second anchor is written" "$(grep -c '^x-logging:' "${MON}/docker-compose.yml")" 1
t_has "the anchor is as the owner wrote it" "$(<"${MON}/docker-compose.yml")" 'options: {max-size: "10m", max-file: "3"}'
flow_case 'x-logging: &logging\n  driver: json-file\n  options: {max-size: "50m", max-file: "3"}\n\n' ''
t_has "next to a wrong anchor the service gets its own block" "$(svc_block "${MON}/docker-compose.yml" ping)" '        max-size: "10m"'
t_lacks "and does not point at the wrong anchor" "$(svc_block "${MON}/docker-compose.yml" ping)" "*logging"
t_eq "the wrong anchor is not touched" "$(grep -c 'max-size: "50m"' "${MON}/docker-compose.yml")" 1

# The old Unbound block may carry flow-style limits too: it is still the old template's shape
new_home
place monitoring-old.yml
awk '/^  unbound:/ { u = 1 } u && /^    networks:/ { print "    logging: {driver: json-file, options: {max-size: \"10m\", max-file: \"3\"}}"; u = 0 } { print }' \
    "${FIX}/monitoring-old.yml" >"${MON}/docker-compose.yml"
cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
run_mon --unbound
t_has "an old resolver with flow-style limits is still the old template's shape" "${OUTTEXT}" "image mvance/unbound-rpi:1.22.0 -> $(ds_stack_image unbound)"
t_eq "and nothing in the file is left alone" "${DSM_LEFT_ALONE}" 0

t_section "a layout the parser does not understand: reported, never touched"
new_home
place monitoring-layout.yml
run_mon --unbound
t_eq "no change" "${DSH_CHANGED}" "false"
t_ok "the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_has "it says why" "${OUTTEXT}" "left alone"
t_eq "one layout report" "${DSM_LEFT_ALONE}" 1

new_home
printf 'services:\r\n  ping:\r\n    image: prom/blackbox-exporter:latest\r\n' >"${MON}/docker-compose.yml"
cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
run_mon --unbound
t_has "Windows line endings are named" "${OUTTEXT}" "Windows line endings"
t_ok "and the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"

new_home
write_base <<'YAML'
services:
  ping:
    image: prom/blackbox-exporter:latest
	ports:
      - 9115:9115
YAML
run_mon --unbound
t_has "a tab is named" "${OUTTEXT}" "tab characters"
t_ok "and the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"

new_home
write_base <<'YAML'
services: {}
YAML
run_mon --unbound
t_eq "a flow-style services section is refused, not guessed at" "${DSH_CHANGED}${DSM_LEFT_ALONE}" "false1"

new_home
write_base <<'YAML'
services:
  ping:
    <<: *defaults
    image: prom/blackbox-exporter:latest
YAML
run_mon --unbound
t_has "a merge key is named" "${OUTTEXT}" "merge keys"
t_ok "and the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"

#===============================================================================
t_section "Compose rejects a rewrite: the original comes back"
#===============================================================================
new_home
place monitoring-old.yml
COMPOSE_REJECT=1
run_mon --unbound
t_eq "the call fails" "${RC}" 1
t_eq "no change is reported" "${DSH_CHANGED}" "false"
t_ok "the file is back as it was" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "the backup was taken first" "$(backups)" 1
t_has "it says what happened" "${OUTTEXT}" "original restored"
COMPOSE_REJECT=0

#===============================================================================
t_section "a stock internet-pi base (fresh install)"
#===============================================================================
new_home
place internet-pi-fresh.yml
run_mon
fresh="$(<"${MON}/docker-compose.yml")"
t_eq "the rewrite is accepted" "${RC}${DSH_CHANGED}" "0true"
for svc in prometheus grafana ping nodeexp speedtest; do
    t_has "${svc} is pinned to the list" "$(svc_block "${MON}/docker-compose.yml" "${svc}")" "image: $(ds_stack_image "${svc}")"
    t_has "${svc} has log limits" "$(svc_block "${MON}/docker-compose.yml" "${svc}")" "logging: *logging"
done
t_eq "the anchor is written once" "$(grep -c '^x-logging: &logging$' "${MON}/docker-compose.yml")" 1
t_eq "ping publishes nothing" "$(svc_block "${MON}/docker-compose.yml" ping | grep -c 'ports:')" 0
t_has "ping keeps its expose" "$(svc_block "${MON}/docker-compose.yml" ping)" "      - 9115"
t_eq "speedtest publishes nothing" "$(svc_block "${MON}/docker-compose.yml" speedtest | grep -c 'ports:')" 0
t_has "speedtest keeps its expose" "$(svc_block "${MON}/docker-compose.yml" speedtest)" "      - 9798"
t_has "nodeexp is bound to loopback" "$(svc_block "${MON}/docker-compose.yml" nodeexp)" '      - "127.0.0.1:9100:9100"'
t_lacks "nodeexp is not privileged" "$(svc_block "${MON}/docker-compose.yml" nodeexp)" "privileged"
t_has "nodeexp mounts the root read-only, slave-propagated" "$(svc_block "${MON}/docker-compose.yml" nodeexp)" "- /:/rootfs:ro,rslave"
t_has "nodeexp uses the current flag, with Compose's \$\$ escaping" "$(svc_block "${MON}/docker-compose.yml" nodeexp)" \
    "'--collector.filesystem.mount-points-exclude=^/(sys|proc|dev|host|etc|rootfs/var/lib/docker/.+)(\$\$|/)'"
t_has "nodeexp gets --path.rootfs" "$(svc_block "${MON}/docker-compose.yml" nodeexp)" "'--path.rootfs=/rootfs'"
t_lacks "the deprecated flag is gone" "${fresh}" "ignored-mount-points"
t_lacks "Prometheus has no console flags" "$(svc_block "${MON}/docker-compose.yml" prometheus)" "web.console"
t_has "Prometheus stays reachable from the LAN and tailnet" "$(svc_block "${MON}/docker-compose.yml" prometheus)" "      - 9090:9090"
t_has "Grafana stays reachable from the LAN and tailnet" "$(svc_block "${MON}/docker-compose.yml" grafana)" "      - 3030:3000"
t_lacks "no service was added" "${fresh}" "unbound:"
t_eq "the volumes are as they were" "$(volume_facts "${MON}/docker-compose.yml")" "$(volume_facts "${T_TMP}/orig.yml")"
if [[ "${HAVE_COMPOSE}" == "1" ]]; then
    t_ok "Compose accepts the result" compose_accepts "${MON}"
else
    needs_compose "Compose accepts the result"
fi
cp "${MON}/docker-compose.yml" "${T_TMP}/after1.yml"
run_mon
t_eq "a second run changes nothing" "${DSH_CHANGED}${DSM_CHANGES}" "false0"
t_ok "the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/after1.yml"

t_section "a stock Pi-hole base"
new_home
cp "${FIX}/pihole-fresh.yml" "${PIH}/docker-compose.yml"
cp "${FIX}/pihole-fresh.yml" "${T_TMP}/orig.yml"
run_pihole
pihole="$(<"${PIH}/docker-compose.yml")"
t_eq "the rewrite is accepted" "${RC}${DSH_CHANGED}" "0true"
t_has "Pi-hole is pinned" "${pihole}" "image: $(ds_stack_image pihole)"
t_has "the exporter is pinned" "${pihole}" "image: $(ds_stack_image pihole-exporter)"
t_eq "both get log limits" "$(grep -c 'logging: \*logging' "${PIH}/docker-compose.yml")" 2
for port in '"53:53/tcp"' '"53:53/udp"' '"80:80/tcp"' '"443:443/tcp"'; do
    t_ok "Pi-hole keeps ${port}" grep -qF -- "- ${port}" "${PIH}/docker-compose.yml"
done
t_ok "the exporter is bound to loopback by the migration itself" grep -qF -- '- "127.0.0.1:9617:9617"' "${PIH}/docker-compose.yml"
t_lacks "and is no longer open on every interface" "${pihole}" '- "9617:9617"'
if [[ "${HAVE_COMPOSE}" == "1" ]]; then
    t_ok "Compose accepts the result" compose_accepts "${PIH}"
else
    needs_compose "Compose accepts the result"
fi
run_pihole
t_eq "a second run changes nothing" "${DSH_CHANGED}${DSM_CHANGES}" "false0"

#===============================================================================
t_section "pihole-exporter: the exact port matcher, in every spelling"
#===============================================================================
# exporter_case <ports: block>: the exporter with its image and log limits as they should be, so that only its
# port is in play. The old sed in ds_harden_pihole matched exactly '9617:9617', optionally quoted, and nothing else.
exporter_case() {
    new_home
    {
        printf 'services:\n  pihole-exporter:\n    image: %s\n    restart: unless-stopped\n' "$(ds_stack_image pihole-exporter)"
        printf '%b' "$1"
        printf '    logging:\n      driver: json-file\n      options:\n        max-size: "10m"\n        max-file: "3"\n'
    } >"${PIH}/docker-compose.yml"
    cp "${PIH}/docker-compose.yml" "${T_TMP}/orig.yml"
    run_pihole
    EXPORTER="$(svc_block "${PIH}/docker-compose.yml" pihole-exporter)"
}

for form in '9617:9617' '"9617:9617"' "'9617:9617'" '"0.0.0.0:9617:9617"' '9617:9617/tcp' '"9617:9617/tcp"' '"[::]:9617:9617"'; do
    exporter_case "    ports:\n      - ${form}\n"
    t_has "${form}: bound to loopback" "${EXPORTER}" '      - "127.0.0.1:9617:9617"'
    t_eq "${form}: changed, and Compose accepted it" "${RC}${DSH_CHANGED}" "0true"
done

exporter_case '    ports:\n      - "9617:9617" # Prometheus scrapes this\n'
t_has "a trailing comment is kept" "${EXPORTER}" '      - "127.0.0.1:9617:9617" # Prometheus scrapes this'
exporter_case '    ports:\n      - 9617:9617   # scraped over the network\n'
t_has "an unquoted entry keeps its comment too" "${EXPORTER}" '      - "127.0.0.1:9617:9617"   # scraped over the network'
exporter_case '    ports:\n      - "9617:9617" # keep "this" # and that\n'
t_has "a comment with quotes and a second # is kept whole" "${EXPORTER}" '      - "127.0.0.1:9617:9617" # keep "this" # and that'

for form in '127.0.0.1:9617:9617' '"127.0.0.1:9617:9617"' '"127.0.0.1:9617:9617/tcp"' '"[::1]:9617:9617"'; do
    exporter_case "    ports:\n      - ${form}\n"
    t_eq "${form}: already contained, nothing to do" "${DSH_CHANGED}${DSM_CHANGES}${DSM_LEFT_ALONE}" "false00"
    t_ok "${form}: the file is the same" cmp "${PIH}/docker-compose.yml" "${T_TMP}/orig.yml"
done

for form in '19617:9617' '9617:19617' '192.0.2.10:9617:9617' '9617:9617/udp' '9618:9618'; do
    exporter_case "    ports:\n      - ${form}\n"
    t_eq "${form}: not the all-interface 9617 mapping, so no change" "${DSH_CHANGED}" "false"
    t_has "${form}: reported" "${OUTTEXT}" "published port ${form} is not a known pattern"
done

exporter_case '    ports: ["9617:9617"]\n'
t_eq "a flow-style list is not guessed at" "${DSH_CHANGED}" "false"
t_has "and is reported" "${OUTTEXT}" "ports: not a plain list - left alone"

exporter_case '    ports:\n      - "9617:9617"\n      - "19617:9617"\n'
t_has "a combined list: 9617 goes to loopback" "${EXPORTER}" '      - "127.0.0.1:9617:9617"'
t_has "the other entry is kept" "${EXPORTER}" '      - "19617:9617"'
t_has "and reported" "${OUTTEXT}" "published port 19617:9617 is not a known pattern"

# The exporter's image state does not matter: a held-back version is still contained
new_home
cat >"${PIH}/docker-compose.yml" <<'YAML'
services:
  pihole-exporter:
    image: ekofr/pihole-exporter:v1.0.0
    ports:
      - "9617:9617"
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
YAML
run_pihole
t_has "an owner-pinned exporter version is still bound to loopback" "$(svc_block "${PIH}/docker-compose.yml" pihole-exporter)" '      - "127.0.0.1:9617:9617"'
t_has "and its image is untouched" "$(svc_block "${PIH}/docker-compose.yml" pihole-exporter)" "image: ekofr/pihole-exporter:v1.0.0"

# The hardening pass itself (password rewrite, then the migration) contains the exporter, in one backed-up commit
new_home
cp "${FIX}/pihole-fresh.yml" "${PIH}/docker-compose.yml"
sed -i 's|"9617:9617"|"0.0.0.0:9617:9617"  # metrics|' "${PIH}/docker-compose.yml"
ds_env_write "${PIH}" "PIHOLE_PASSWORD" "not-a-real-password" >/dev/null 2>&1
ds_harden_pihole --no-restart >"${OUT}" 2>&1
t_ok "ds_harden_pihole contains a 0.0.0.0 entry with a comment" grep -qF -- '- "127.0.0.1:9617:9617"  # metrics' "${PIH}/docker-compose.yml"
t_lacks "no all-interface entry is left" "$(<"${PIH}/docker-compose.yml")" '"0.0.0.0:9617:9617"'

# status.sh's read-only check reports the same forms (it used a grep that missed all but one spelling)
for form in '"0.0.0.0:9617:9617"' '9617:9617/tcp' '"9617:9617"  # metrics'; do
    new_home
    printf 'x-logging: &logging\n  driver: json-file\n  options:\n    max-size: "10m"\n    max-file: "3"\n\nservices:\n' >"${PIH}/docker-compose.yml"
    printf '  pihole-exporter:\n    image: %s\n    ports:\n      - %s\n    logging: *logging\n' "$(ds_stack_image pihole-exporter)" "${form}" >>"${PIH}/docker-compose.yml"
    ds_check_stack_hardening >"${OUT}" 2>&1
    t_has "the status check flags ${form}" "$(<"${OUT}")" "pihole-exporter: port 9617 is bound to 127.0.0.1"
done

#===============================================================================
t_section "ports: exact matches only"
#===============================================================================
# ping_case <ports: block>: a ping service with log limits of its own, so that only ports are in play
ping_case() {
    new_home
    {
        printf 'services:\n  ping:\n    image: prom/blackbox-exporter:v0.30.0\n    restart: always\n'
        printf '%b' "$1"
        printf '    logging:\n      driver: json-file\n      options:\n        max-size: "10m"\n        max-file: "3"\n'
    } >"${MON}/docker-compose.yml"
    cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
    run_mon
    PING="$(svc_block "${MON}/docker-compose.yml" ping)"
}

for form in '9115:9115' '"9115:9115"' "'9115:9115'" '9115:9115/tcp' '0.0.0.0:9115:9115' '"[::]:9115:9115"' '9115:9115 # metrics'; do
    ping_case "    ports:\n      - ${form}\n"
    t_lacks "${form}: no longer published" "${PING}" "ports:"
    t_has "${form}: expose only" "${PING}" "    expose:
      - 9115"
    t_eq "${form}: changed" "${DSH_CHANGED}" "true"
done

for form in '127.0.0.1:9115:9115' '"127.0.0.1:9115:9115"' '"[::1]:9115:9115"'; do
    ping_case "    ports:\n      - ${form}\n"
    t_eq "${form}: loopback is already contained, left as it is" "${DSH_CHANGED}${DSM_LEFT_ALONE}" "false0"
done

for form in '19115:9115' '9115:19115' '9115:9115:9115' '9116:9116' '9115-9116:9115-9116' '127.0.0.1:9116:9116'; do
    ping_case "    ports:\n      - ${form}\n"
    t_eq "${form}: not the all-interface 9115 mapping, so no change" "${DSH_CHANGED}" "false"
    t_ok "${form}: the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
    t_has "${form}: reported" "${OUTTEXT}" "published port ${form} is not a known pattern"
done

ping_case "    # ports:\n    #   - 9115:9115\n"
t_eq "a comment that mentions 9115 is not a port" "${DSH_CHANGED}${DSM_LEFT_ALONE}" "false0"

ping_case "    ports:\n      # - 9115:9115 (kept for a test)\n      - 9116:9116\n"
t_eq "a commented-out 9115 beside another port: no change" "${DSH_CHANGED}" "false"
t_has "and the other port is reported" "${OUTTEXT}" "published port 9116:9116"

ping_case "    ports:\n      - 9115:9115\n      - 9116:9116\n"
t_eq "a combined list: 9115 goes" "${DSH_CHANGED}" "true"
t_lacks "9115 is not published" "${PING}" "- 9115:9115"
t_has "the other entry is kept" "${PING}" "      - 9116:9116"
t_has "and still has its ports: line" "${PING}" "    ports:"
t_has "9115 is exposed to the network" "${PING}" "    expose:
      - 9115"
t_has "the other entry is reported" "${OUTTEXT}" "published port 9116:9116 is not a known pattern"

ping_case "    ports: [\"9115:9115\"]\n"
t_eq "a flow-style list is not guessed at" "${DSH_CHANGED}" "false"
t_has "and is reported" "${OUTTEXT}" "ports: not a plain list - left alone"

ping_case "    expose:\n      - 9115\n    ports:\n      - 9115:9115\n"
t_eq "an existing expose entry is not repeated" "$(grep -c -- '- 9115$' <<<"${PING}")" 1

ping_case "    expose:\n      - 9116\n    ports:\n      - 9115:9115\n"
t_has "an expose list gets 9115 added to it" "${PING}" "      - 9116
      - 9115"

# speedtest and nodeexp, the same way
new_home
write_base <<'YAML'
services:
  speedtest:
    image: miguelndecarvalho/speedtest-exporter:latest@sha256:f1064d49124c7fc45faabb87c6c876a2fd04e92b3dc14d4b871301217ba30fed
    ports:
      - 9798:9798
      - 19798:9798
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
  nodeexp:
    image: prom/node-exporter:v1.13.1
    ports:
      - 9100:9100
      - 19100:9100
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
YAML
run_mon
t_has "speedtest: 9798 is no longer published" "$(svc_block "${MON}/docker-compose.yml" speedtest)" "    expose:
      - 9798"
t_has "speedtest: 19798 is kept and reported" "${OUTTEXT}" "published port 19798:9798 is not a known pattern"
t_has "nodeexp: 9100 is bound to loopback" "$(svc_block "${MON}/docker-compose.yml" nodeexp)" '      - "127.0.0.1:9100:9100"'
t_has "nodeexp: 19100 is kept" "$(svc_block "${MON}/docker-compose.yml" nodeexp)" "      - 19100:9100"
t_has "nodeexp: 19100 is reported" "${OUTTEXT}" "published port 19100:9100 is not a known pattern"

new_home
write_base <<'YAML'
services:
  nodeexp:
    image: prom/node-exporter:v1.13.1
    ports:
      - 127.0.0.1:9100:9100
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
YAML
run_mon
t_eq "nodeexp already on loopback: no change" "${DSH_CHANGED}${DSM_LEFT_ALONE}" "false0"

#===============================================================================
t_section "node-exporter: privileged mode, mounts and flags"
#===============================================================================
# nodeexp_case <image> <extra command flag or ''> <extra volume or ''>
nodeexp_case() {
    new_home
    {
        printf 'services:\n  nodeexp:\n    image: %s\n    restart: always\n    privileged: true\n    volumes:\n' "$1"
        printf '      - /proc:/host/proc:ro\n      - /sys:/host/sys:ro\n      - /:/rootfs:ro\n'
        [[ -z "$3" ]] || printf '      - %s\n' "$3"
        printf '    command:\n      - %s\n      - %s\n' "'--path.procfs=/host/proc'" "'--path.sysfs=/host/sys'"
        printf '      - --collector.filesystem.ignored-mount-points\n'
        printf '      - "^/(sys|proc|dev|host|etc|rootfs/var/lib/docker/containers|rootfs/var/lib/docker/overlay2|rootfs/run/docker/netns|rootfs/var/lib/docker/aufs)($$|/)"\n'
        [[ -z "$2" ]] || printf '      - %s\n' "$2"
        printf '    logging:\n      driver: json-file\n      options:\n        max-size: "10m"\n        max-file: "3"\n'
    } >"${MON}/docker-compose.yml"
    cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
    run_mon
    NODE="$(svc_block "${MON}/docker-compose.yml" nodeexp)"
}

nodeexp_case "prom/node-exporter:v1.13.1" "" ""
t_eq "the known old shape is migrated" "${DSH_CHANGED}" "true"
t_lacks "privileged is dropped" "${NODE}" "privileged"
t_has "the root mount propagates" "${NODE}" "- /:/rootfs:ro,rslave"
t_has "the flag is renamed, with the current pattern" "${NODE}" "mount-points-exclude=^/(sys|proc|dev|host|etc|rootfs/var/lib/docker/.+)(\$\$|/)"
t_lacks "the long old pattern is gone" "${NODE}" "overlay2"
t_has "--path.rootfs is added" "${NODE}" "'--path.rootfs=/rootfs'"
t_lacks "no \$\$ is lost: a single \$ never appears" "$(grep -c '[^$]\$[^$]' <<<"${NODE}")" "1"
t_eq "the second run changes nothing" "$(run_mon; echo "${DSH_CHANGED}${DSM_CHANGES}")" "false0"

nodeexp_case "prom/node-exporter:latest" "" ""
t_has "a floating tag is pinned in the same run" "${NODE}" "image: $(ds_stack_image nodeexp)"
t_lacks "and privileged goes with it" "${NODE}" "privileged"

nodeexp_case "prom/node-exporter:v1.8.0" "" ""
t_eq "an owner's pinned version is not touched" "${DSH_CHANGED}" "false"
t_has "privileged stays" "${NODE}" "privileged: true"
t_has "and it is reported" "${OUTTEXT}" "image is not a pinned tag - its privileged mode, volumes and flags were left alone"

nodeexp_case "prom/node-exporter:v1.13.1" "'--collector.textfile.directory=/textfiles'" ""
t_has "an unknown flag keeps privileged" "${NODE}" "privileged: true"
t_has "and the old flag" "${NODE}" "ignored-mount-points"
t_has "and is reported" "${OUTTEXT}" "command has flags this repo does not know - left alone"

nodeexp_case "prom/node-exporter:v1.13.1" "" "/var/lib/node_exporter/textfile:/textfiles:ro"
t_has "an extra volume keeps privileged" "${NODE}" "privileged: true"
t_has "and is reported" "${OUTTEXT}" "privileged: true kept - the service has settings this repo does not know"

new_home
write_base <<'YAML'
services:
  nodeexp:
    image: prom/node-exporter:v1.13.1
    command:
      - '--path.rootfs=/rootfs'
      - '--collector.filesystem.ignored-mount-points=^/(sys|proc)($$|/)'
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
YAML
run_mon
NODE="$(svc_block "${MON}/docker-compose.yml" nodeexp)"
t_has "the single-item form is renamed" "${NODE}" "'--collector.filesystem.mount-points-exclude=^/(sys|proc)(\$\$|/)'"
t_has "the owner's own pattern is kept" "${OUTTEXT}" "your own pattern kept"
t_eq "--path.rootfs is not added twice" "$(grep -c -- '--path.rootfs' <<<"${NODE}")" 1

# The old flag as the last item has no pattern after it: there is nothing to rename it with, and it used to be skipped
# without a word
new_home
write_base <<'YAML'
services:
  nodeexp:
    image: prom/node-exporter:v1.13.1
    command:
      - '--path.rootfs=/rootfs'
      - --collector.filesystem.ignored-mount-points
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
YAML
cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
run_mon
t_has "an ignored-mount-points flag with no pattern after it is reported" "${OUTTEXT}" "nodeexp: the deprecated ignored-mount-points flag is the last item and has no pattern after it - left alone"
t_ok "and the file is as it was" cmp -s "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "it counts as left alone" "${DSM_LEFT_ALONE}" 1

# PR #5 review: the pattern was taken out before the quote in it was noticed, so the flag stayed on its own
new_home
write_base <<'YAML'
services:
  nodeexp:
    image: prom/node-exporter:v1.13.1
    command:
      - '--path.rootfs=/rootfs'
      - --collector.filesystem.ignored-mount-points
      - "^/mnt/owner's($$|/)"
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
YAML
cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
run_mon
t_has "a pattern with a quote in it is reported" "${OUTTEXT}" "nodeexp: exclude pattern has a quote in it - left alone"
t_ok "and the flag keeps its pattern: the file is as it was" cmp -s "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"

#===============================================================================
t_section "Prometheus console flags"
#===============================================================================
# prom_case <image>
prom_case() {
    new_home
    {
        printf 'services:\n  prometheus:\n    image: %s\n    command:\n' "$1"
        printf "      - '--config.file=/etc/prometheus/prometheus.yml'\n"
        printf "      - '--web.console.libraries=/usr/share/prometheus/console_libraries'\n"
        printf "      - '--web.console.templates=/usr/share/prometheus/consoles'\n"
        printf '    ports:\n      - 9090:9090\n'
        printf '    logging:\n      driver: json-file\n      options:\n        max-size: "10m"\n        max-file: "3"\n'
    } >"${MON}/docker-compose.yml"
    cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
    run_mon
    PROM="$(svc_block "${MON}/docker-compose.yml" prometheus)"
}

prom_case "prom/prometheus:v3.17.0"
t_lacks "the pinned version loses the console flags" "${PROM}" "web.console"
t_has "and keeps its config flag" "${PROM}" "--config.file=/etc/prometheus/prometheus.yml"
t_has "and its LAN port" "${PROM}" "      - 9090:9090"
prom_case "prom/prometheus:latest"
t_lacks "a floating tag is pinned and loses the flags" "${PROM}" "web.console"
t_has "pinned" "${PROM}" "image: $(ds_stack_image prometheus)"
prom_case "prom/prometheus:v2.45.0"
t_has "a held-back version keeps the flags it still needs" "${PROM}" "web.console.libraries"
t_eq "and nothing changes" "${DSH_CHANGED}" "false"

# prom_raw <image> <command lines, written as they are>: a Prometheus whose command is not the usual block list
prom_raw() {
    local image="$1"
    shift
    new_home
    {
        printf 'services:\n  prometheus:\n    image: %s\n' "${image}"
        printf '%s\n' "$@"
        printf '    ports:\n      - 9090:9090\n'
        printf '    logging:\n      driver: json-file\n      options:\n        max-size: "10m"\n        max-file: "3"\n'
    } >"${MON}/docker-compose.yml"
    cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
    run_mon
    PROM="$(svc_block "${MON}/docker-compose.yml" prometheus)"
    HELD="$(ds_migration_held_services "${MON}")"
}

# The console flags in a form the rewriter cannot edit, on a floating tag: the image is held, and not pulled,
# until the owner takes them out
prom_raw "prom/prometheus:latest" "    command: --config.file=/etc/prometheus/prometheus.yml --web.console.libraries=/x"
t_has "a scalar command with the flags: the floating tag is not pinned" "${PROM}" "image: prom/prometheus:latest"
t_ok "the file is not rewritten" cmp -s "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "nothing was changed" "${DSM_CHANGES}" 0
t_eq "and it is left alone, once" "${DSM_LEFT_ALONE}" 1
t_has "the owner is told the image stays, and why" "${OUTTEXT}" "image prom/prometheus:latest stays: its command has --web.console flags in a form this repo cannot edit"
t_has "and what to do" "${OUTTEXT}" "take them out by hand, then run update.sh again"
t_eq "the service is reported as held, so it is not pulled" "${HELD}" "prometheus"

prom_raw "prom/prometheus:latest" "    command: ['--config.file=/etc/prometheus/prometheus.yml', '--web.console.libraries=/x']"
t_has "a flow command with the flags: not pinned either" "${PROM}" "image: prom/prometheus:latest"
t_ok "the file is not rewritten" cmp -s "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_eq "held" "${HELD}" "prometheus"

prom_raw "prom/prometheus:latest" "    command:" "      - '--config.file=/etc/prometheus/prometheus.yml'" "      - '--web.console.libraries'" "      - '/x'"
t_has "a flag whose value is its own list item: not pinned" "${PROM}" "image: prom/prometheus:latest"
t_eq "held" "${HELD}" "prometheus"

prom_raw "prom/prometheus:latest" "    command: --config.file=/etc/prometheus/prometheus.yml"
t_has "a scalar command without the flags is no obstacle: pinned" "${PROM}" "image: $(ds_stack_image prometheus)"
t_eq "and not held" "${HELD}" ""

prom_raw "prom/prometheus:latest" "    command:" "      - '--config.file=/etc/prometheus/prometheus.yml'" "      # - '--web.console.libraries=/x'"
t_has "a commented-out flag is not a flag: pinned" "${PROM}" "image: $(ds_stack_image prometheus)"
t_eq "and not held" "${HELD}" ""

prom_raw "$(ds_stack_image prometheus)" "    command: --config.file=/etc/prometheus/prometheus.yml --web.console.libraries=/x"
t_ok "the pinned image with scalar flags is not rewritten" cmp -s "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_has "but reported: they should come out by hand" "${OUTTEXT}" "the command has --web.console flags in a form this repo cannot edit - take them out by hand"
t_eq "left alone, once" "${DSM_LEFT_ALONE}" 1
t_eq "nothing to hold back: the image is already the new one" "${HELD}" ""

prom_raw "prom/prometheus:latest" "    command:" "      - '--config.file=/etc/prometheus/prometheus.yml'" "      - '--web.console.libraries=/x'" "      - '--web.console.templates=/y'"
t_lacks "the usual list still loses the flags" "${PROM}" "web.console"
t_has "and the image is pinned" "${PROM}" "image: $(ds_stack_image prometheus)"
t_eq "so nothing is held" "${HELD}" ""

#===============================================================================
t_section "log limits"
#===============================================================================
new_home
write_base <<'YAML'
services:
  ping:
    image: prom/blackbox-exporter:v0.30.0
  alertmanager:
    image: prom/alertmanager:v0.35.1
YAML
run_mon
t_eq "both services get the limits" "$(grep -c 'logging: \*logging' "${MON}/docker-compose.yml")" 2
t_eq "the anchor is written once, before the services" "$(grep -n '^x-logging: &logging$' "${MON}/docker-compose.yml" | cut -d: -f1)" 1
t_ok "the anchor says json-file, 10m, 3 files" grep -q 'max-size: "10m"' "${MON}/docker-compose.yml"
if [[ "${HAVE_COMPOSE}" == "1" ]]; then
    t_ok "Compose accepts it" compose_accepts "${MON}"
else
    needs_compose "Compose accepts it"
fi

new_home
write_base <<'YAML'
x-logging: &logging
  driver: json-file
  options:
    max-size: "10m"
    max-file: "3"

services:
  ping:
    image: prom/blackbox-exporter:v0.30.0
    logging: *logging
  alertmanager:
    image: prom/alertmanager:v0.35.1
YAML
run_mon
t_eq "an existing anchor is reused, not repeated" "$(grep -c '^x-logging:' "${MON}/docker-compose.yml")" 1
t_eq "only the service without limits changes" "$(grep -c 'logging: \*logging' "${MON}/docker-compose.yml")" 2

new_home
write_base <<'YAML'
x-logging: &logging
  driver: json-file
  options:
    max-size: "50m"
    max-file: "5"

services:
  ping:
    image: prom/blackbox-exporter:v0.30.0
    logging: *logging
  alertmanager:
    image: prom/alertmanager:v0.35.1
YAML
run_mon
t_has "an anchor with other limits is the owner's: reported" "${OUTTEXT}" "ping: logging: *logging does not point at a json-file 10m x 3 anchor"
t_eq "the anchor is untouched" "$(grep -c 'max-size: "50m"' "${MON}/docker-compose.yml")" 1
t_has "a service without limits gets its own block, not the owner's anchor" "$(svc_block "${MON}/docker-compose.yml" alertmanager)" '        max-size: "10m"'

new_home
write_base <<'YAML'
services:
  ping:
    image: prom/blackbox-exporter:v0.30.0
    logging:
      driver: syslog
      options:
        tag: ping
YAML
run_mon
t_eq "another log driver is the owner's choice" "${DSH_CHANGED}" "false"
t_has "and is reported" "${OUTTEXT}" "log options differ from json-file 10m x 3 - left alone"

new_home
write_base <<'YAML'
services:
  ping:
    image: prom/blackbox-exporter:v0.30.0
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
YAML
run_mon
t_eq "an inline block with the right limits is current" "${DSH_CHANGED}${DSM_LEFT_ALONE}" "false0"

#===============================================================================
t_section "which images count as known-old"
#===============================================================================
# state <service> <image> <expected>
state() {
    t_eq "${1}: ${2} is ${3}" "$(ds_image_state "$1" "$2")" "$3"
}
state prometheus "$(ds_stack_image prometheus)" current
state prometheus "prom/prometheus:latest" old
state prometheus "prom/prometheus" old
state prometheus "prom/prometheus:v2.45.0" custom
state prometheus "quay.io/prometheus/prometheus:latest" custom
state prometheus "prom/prometheus:v3.17.0@sha256:0000" custom
state grafana "grafana/grafana:latest" old
state grafana "grafana/grafana-oss:latest" custom
state speedtest "miguelndecarvalho/speedtest-exporter:latest" old
state speedtest "$(ds_stack_image speedtest)" current
state speedtest "miguelndecarvalho/speedtest-exporter:latest@sha256:0000000000000000000000000000000000000000000000000000000000000000" custom
state speedtest "ghcr.io/example/speedtest:1" custom
state unbound "$(ds_stack_image unbound)" current
state unbound "mvance/unbound-rpi:1.22.0" old
state unbound "mvance/unbound-rpi:latest" old
state unbound "mvance/unbound:latest" custom
state unbound "klutchell/unbound:latest" old
state unbound "klutchell/unbound:1.25.0" custom
state suricata "jasonish/suricata:8.0" old
state suricata "jasonish/suricata:latest" old
state suricata "jasonish/suricata:7.0.8" custom
state pihole "pihole/pihole:latest" old
state pihole "pihole/pihole:2025.01.0" custom
state pihole-exporter "ekofr/pihole-exporter:latest" old
state ntfy "binwiederhier/ntfy:latest" old
state ntfy "binwiederhier/ntfy:v2.41.0" current
state ntfy "binwiederhier/ntfy:v2.39.0" old
state pihole "pihole/pihole:2026.11.0" old
state grafana "grafana/grafana:13.4.0" old
state ntfy "binwiederhier/ntfy:v2.38.4" old
state grafana "grafana/grafana:13.4.0-ubuntu" custom
state alertmanager "prom/alertmanager" old
state nodeexp "registry.example.net:5000/prom/node-exporter:latest" custom
state not-a-listed-service "anything/at-all:latest" custom

#===============================================================================
t_section "known local builds: current on their own service only, whatever the tag of the rebuild"
#===============================================================================
state speedtest "deathstar/speedtest-exporter:2.1.2-local3" current
state speedtest "deathstar/speedtest-exporter:2.1.2-local4" current
state speedtest "deathstar/speedtest-exporter-candidate:2.1.2-local3" custom
state speedtest "registry.example.net/deathstar/speedtest-exporter:2.1.2-local3" custom
state speedtest "registry.example.net/mirror/speedtest-exporter:1.2.3" custom
state nodeexp "deathstar/speedtest-exporter:2.1.2-local3" custom

# local_glob <image> <status>: 0 it is a known local build, 1 it is not (anything else: the check did not run)
local_glob() {
    t_eq "local-build check of ${1}" "$(ds_is_local_build_image "$1" >/dev/null 2>&1; echo $?)" "$2"
}
local_glob "deathstar/speedtest-exporter:2.1.2-local3" 0
local_glob "deathstar/speedtest-exporter-candidate:2.1.2-local4" 0
local_glob "deathstar/nmap:7.993-alpine3.25.1-patched" 0
local_glob "ntopng-arm64:7.1" 0
local_glob "fing-agent-patched:candidate-20261230-ndt7removed" 0
local_glob "fing/fing-agent:latest" 1
local_glob "example/fing-agent-patched:candidate" 1
local_glob "$(ds_stack_image grafana)" 1
local_glob "$(ds_stack_image speedtest)" 1
local_glob "deathstar/other:1" 1
local_glob "example/deathstar/nmap:1" 1

new_home
place monitoring-current.yml
sed -i "s|image: $(ds_stack_image speedtest)|image: deathstar/speedtest-exporter:2.1.2-local3|" "${MON}/docker-compose.yml"
cp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
t_has "(the fixture runs the local speedtest)" "$(svc_block "${MON}/docker-compose.yml" speedtest)" "image: deathstar/speedtest-exporter:2.1.2-local3"
run_mon --unbound --check
t_eq "the local speedtest is not left alone as unknown" "${DSM_LEFT_ALONE}" 0
t_lacks "and is not reported" "${OUTTEXT}" "is not a tag this repo knows"
run_mon --unbound
t_ok "it is never repinned: the file is byte for byte the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"
sed -i "s|image: deathstar/speedtest-exporter:2.1.2-local3|image: ghcr.io/example/speedtest:1|" "${MON}/docker-compose.yml"
run_mon --unbound --check
t_eq "another image of the owner's own is still left alone" "${DSM_LEFT_ALONE}" 1
t_has "and named" "${OUTTEXT}" "speedtest: image ghcr.io/example/speedtest:1 is not a tag this repo knows"

new_home
write_base <<'YAML'
services:
  ntopng:
    image: ntopng-arm64:latest
    build:
      context: ./ntopng
  other:
    image: someone/else:latest
YAML
run_mon --unbound
t_has "ntopng keeps the image it is built as: it is never pulled" "$(svc_block "${MON}/docker-compose.yml" ntopng)" "image: ntopng-arm64:latest"
t_has "but gets log limits like every container of ours" "$(svc_block "${MON}/docker-compose.yml" ntopng)" "    logging: *logging"
t_eq "a service this repo does not manage is not edited" "$(svc_block "${MON}/docker-compose.yml" other)" "$(svc_block "${T_TMP}/orig.yml" other)"
t_lacks "and is not reported" "${OUTTEXT}" " other: "

new_home
write_base <<'YAML'
services:
  unbound:
    image: mvance/unbound-rpi:1.22.0
    restart: always
    ports:
      - 5335:5335
    networks:
      - back-tier
YAML
run_mon --unbound
t_eq "a known-old resolver with extra settings is not replaced" "${DSH_CHANGED}" "false"
t_has "and is reported, with where to go next" "${OUTTEXT}" "definition that is not the old template's - left alone (replace it by hand: unbound/ROLLBACK.txt)"
t_ok "the file is the same: no log limits either" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"

t_section "an install an earlier update.sh pinned to the previous security releases is brought forward"
new_home
place monitoring-current.yml
sed -i -e "s|$(ds_stack_image grafana)|grafana/grafana:13.4.0|" -e "s|$(ds_stack_image ntfy)|binwiederhier/ntfy:v2.38.4|" "${MON}/docker-compose.yml"
run_mon
t_eq "Grafana and ntfy are moved, nothing is left alone" "${DSM_CHANGES} ${DSM_LEFT_ALONE}" "2 0"
t_ok "and the file is today's again, byte for byte" cmp "${MON}/docker-compose.yml" "${FIX}/monitoring-current.yml"
sed -i "s|$(ds_stack_image ntfy)|binwiederhier/ntfy:v2.39.0|" "${MON}/docker-compose.yml"
run_mon
t_eq "ntfy v2.39.0 is moved too" "${DSM_CHANGES} ${DSM_LEFT_ALONE}" "1 0"
t_ok "to today's file, byte for byte" cmp "${MON}/docker-compose.yml" "${FIX}/monitoring-current.yml"
sed "s|$(ds_stack_image pihole)|pihole/pihole:2026.11.0|" "${FIX}/pihole-current.yml" >"${PIH}/docker-compose.yml"
run_pihole
t_eq "Pi-hole is moved, nothing is left alone" "${DSM_CHANGES} ${DSM_LEFT_ALONE}" "1 0"
t_ok "and its file is today's again, byte for byte" cmp "${PIH}/docker-compose.yml" "${FIX}/pihole-current.yml"

t_section "the version list is the only source"
new_home
write_base <<'YAML'
services:
  prometheus:
    image: prom/prometheus:latest
YAML
saved=("${DS_STACK_IMAGES[@]}")
DS_STACK_IMAGES=("${DS_STACK_IMAGES[@]/prometheus=*/prometheus=prom/prometheus:v9.9.9}")
run_mon
t_has "a changed list entry is what the migration writes" "$(<"${MON}/docker-compose.yml")" "image: prom/prometheus:v9.9.9"
DS_STACK_IMAGES=("${saved[@]}")

#===============================================================================
t_section "volumes are never renamed, whatever the base"
#===============================================================================
for fixture in internet-pi-fresh.yml monitoring-old.yml monitoring-current.yml monitoring-custom.yml monitoring-layout.yml; do
    new_home
    place "${fixture}"
    run_mon --unbound
    t_eq "${fixture}: the volumes are as they were" "$(volume_facts "${MON}/docker-compose.yml")" "$(volume_facts "${T_TMP}/orig.yml")"
done

#===============================================================================
t_section "the post-playbook pass on a fresh install, then the override renderer"
#===============================================================================
# The playbook has just written a stock internet-pi base and Pi-hole's compose file
fresh_install() {
    new_home
    cp "${FIX}/internet-pi-fresh.yml" "${MON}/docker-compose.yml"
    cp "${FIX}/pihole-fresh.yml" "${PIH}/docker-compose.yml"
    mkdir -p "${MON}/grafana/provisioning/datasources"
    printf 'apiVersion: 1\ndatasources:\n  - name: prometheus\n    type: prometheus\n    url: http://prometheus:9090\n' \
        >"${MON}/grafana/provisioning/datasources/datasource.yml"
    printf '    basicAuth: true\n    basicAuthUser: admin\n    basicAuthPassword: foobar\n' \
        >>"${MON}/grafana/provisioning/datasources/datasource.yml"
    {
        ds_security_install_assets
        ds_apply_stack_hardening --no-restart
        ds_security_ensure_override
    } >"${OUT}" 2>&1
    OUTTEXT="$(<"${OUT}")"
}

# tree_sum: every file the run owns, without the backups (those record a change)
tree_sum() {
    find "${DS_CONFIG_DIR}" -type f ! -name '*.bak.*' -print0 | sort -z | xargs -0 sha256sum
}

# model <project dir>: one tab-separated line per service as Compose resolves it:
# service, image, published ports, log driver/size/files, privileged, networks
model() {
    (cd "$1" && "${REAL_DOCKER}" compose config --format json 2>/dev/null) | python3 -c '
import json, sys
cfg = json.load(sys.stdin)
for name, svc in sorted(cfg["services"].items()):
    ports = ",".join("%s:%s" % (p.get("host_ip", "*"), p.get("published", "")) for p in svc.get("ports", []))
    log = svc.get("logging", {})
    opts = log.get("options", {})
    nets = svc.get("networks")
    nets = ",".join(sorted(nets)) if isinstance(nets, dict) else "-"
    print("\t".join([name, svc.get("image", ""), ports or "-", "%s/%s/%s" % (log.get("driver", ""), opts.get("max-size", ""), opts.get("max-file", "")),
                     "privileged" if svc.get("privileged") else "-", nets or "-"]))
'
}

# field <model> <service> <column>
field() {
    awk -F'\t' -v svc="$2" -v col="$3" '$1 == svc { print $col }' <<<"$1"
}

fresh_install
t_has "the Unbound config is installed" "${OUTTEXT}" "custom.conf.d/deathstar.conf"
t_ok "the override file exists" test -f "${MON}/docker-compose.override.yml"
t_eq "the override defines exactly the five missing services" \
    "$(awk '/^services:/ { on = 1; next } /^[^ #]/ { on = 0 } on && /^  [A-Za-z0-9_.-]+:/ { sub(/:.*/, "", $1); print $1 }' "${MON}/docker-compose.override.yml" | sort | tr '\n' ' ')" \
    "alertmanager ntfy ntopng suricata unbound "
t_eq "with the volumes they own" \
    "$(awk '/^volumes:/ { on = 1; next } /^[^ #]/ { on = 0 } on && /^  [A-Za-z0-9_.-]+:/ { sub(/:.*/, "", $1); print $1 }' "${MON}/docker-compose.override.yml" | sort | tr '\n' ' ')" \
    "alertmanager_data ntfy_cache ntopng_data "
t_eq "the base file defines none of the security services" "$(grep -cE '^  (unbound|suricata|ntopng|alertmanager|ntfy):' "${MON}/docker-compose.yml")" 0
t_not "the template's stale line for the datasource password is gone" grep -q 'basicAuthPassword' "${MON}/grafana/provisioning/datasources/datasource.yml"
t_ok "the rest of the datasource is kept" grep -q 'url: http://prometheus:9090' "${MON}/grafana/provisioning/datasources/datasource.yml"
t_not "no secret is written into the Pi-hole compose file" grep -qE "(FTLCONF_webserver_api_password|PIHOLE_PASSWORD): '?PLACEHOLDER" "${PIH}/docker-compose.yml"
t_ok "Pi-hole's password lives in .env" grep -q '^PIHOLE_PASSWORD=' "${PIH}/.env"
t_eq ".env is private" "$(stat -c '%a' "${PIH}/.env")" 600

if [[ "${HAVE_COMPOSE}" != "1" ]]; then
    needs_compose "the resolved model of a fresh install"
else
    MONMODEL="$(model "${MON}")"
    PIHMODEL="$(model "${PIH}")"
    t_eq "ten monitoring services" "$(wc -l <<<"${MONMODEL}" | tr -d ' ')" 10
    t_eq "two Pi-hole services" "$(wc -l <<<"${PIHMODEL}" | tr -d ' ')" 2
    for svc in prometheus grafana ping nodeexp speedtest unbound suricata ntopng alertmanager ntfy; do
        t_eq "${svc}: the pinned image" "$(field "${MONMODEL}" "${svc}" 2)" "$(ds_stack_image "${svc}")"
        t_eq "${svc}: json-file, 10m, 3 files" "$(field "${MONMODEL}" "${svc}" 4)" "json-file/10m/3"
    done
    t_eq "pihole: the pinned image" "$(field "${PIHMODEL}" pihole 2)" "$(ds_stack_image pihole)"
    t_eq "pihole-exporter: the pinned image" "$(field "${PIHMODEL}" pihole-exporter 2)" "$(ds_stack_image pihole-exporter)"
    t_eq "pihole: json-file, 10m, 3 files" "$(field "${PIHMODEL}" pihole 4)" "json-file/10m/3"
    t_eq "pihole-exporter: json-file, 10m, 3 files" "$(field "${PIHMODEL}" pihole-exporter 4)" "json-file/10m/3"

    t_eq "Prometheus is reachable from the LAN and tailnet" "$(field "${MONMODEL}" prometheus 3)" "*:9090"
    t_eq "Grafana is reachable from the LAN and tailnet" "$(field "${MONMODEL}" grafana 3)" "*:3030"
    t_eq "the blackbox exporter publishes nothing" "$(field "${MONMODEL}" ping 3)" "-"
    t_eq "the speedtest exporter publishes nothing" "$(field "${MONMODEL}" speedtest 3)" "-"
    t_eq "node-exporter is on loopback" "$(field "${MONMODEL}" nodeexp 3)" "127.0.0.1:9100"
    t_eq "node-exporter is not privileged" "$(field "${MONMODEL}" nodeexp 5)" "-"
    t_eq "Unbound publishes nothing" "$(field "${MONMODEL}" unbound 3)" "-"
    t_eq "Alertmanager is on loopback" "$(field "${MONMODEL}" alertmanager 3)" "127.0.0.1:9093"
    t_eq "ntfy is on one address, never every interface" "$(field "${MONMODEL}" ntfy 3)" "127.0.0.1:8085"
    t_eq "ntopng publishes nothing in Compose (it binds loopback itself)" "$(field "${MONMODEL}" ntopng 3)" "-"
    t_eq "the exporter port of pihole-exporter is on loopback" "$(field "${PIHMODEL}" pihole-exporter 3)" "127.0.0.1:9617"
    t_has "Pi-hole answers DNS on every interface" "$(field "${PIHMODEL}" pihole 3)" "*:53"
    t_has "and serves its web UI" "$(field "${PIHMODEL}" pihole 3)" "*:80"
    t_has "and HTTPS" "$(field "${PIHMODEL}" pihole 3)" "*:443"
    t_lacks "but no DHCP" "$(field "${PIHMODEL}" pihole 3)" ":67"

    for svc in prometheus ping speedtest nodeexp; do
        t_has "${svc} is on the network Prometheus scrapes over" "$(field "${MONMODEL}" "${svc}" 6)" "back-tier"
    done
    t_has "Pi-hole's exporter is on it too" "$(field "${PIHMODEL}" pihole-exporter 6)" "back-tier"
    t_has "Unbound is on it, where Pi-hole reaches it" "$(field "${MONMODEL}" unbound 6)" "back-tier"
fi

t_section "the same pass, second time: nothing changes"
before="$(tree_sum)"
nbak="$(find "${DS_CONFIG_DIR}" -name '*.bak.*' | wc -l | tr -d ' ')"
ds_apply_stack_hardening --no-restart >"${OUT}" 2>&1
ds_security_ensure_override >>"${OUT}" 2>&1
t_eq "every file is the same" "$(tree_sum)" "${before}"
t_eq "no new backup" "$(find "${DS_CONFIG_DIR}" -name '*.bak.*' | wc -l | tr -d ' ')" "${nbak}"
t_eq "nothing is left alone" "${DS_HARDEN_LEFT_ALONE}" 0

t_section "the override renderer on a base that defines two of the five"
# yaml_keys <file> <section> prints the two-space keys of a top-level section, sorted, on one line
yaml_keys() {
    awk -v want="$2:" '/^[^ #]/ { on = ($1 == want); next } on && /^  [A-Za-z0-9_.-]+:/ { sub(/:.*/, "", $1); print $1 }' "$1" | sort | tr '\n' ' '
}
new_home
cp "${FIX}/internet-pi-fresh.yml" "${MON}/docker-compose.yml"
{
    printf '\n  alertmanager:\n    image: %s\n    restart: always\n' "$(ds_stack_image alertmanager)"
    printf '\n  ntfy:\n    image: %s\n    restart: always\n' "$(ds_stack_image ntfy)"
} >>"${MON}/docker-compose.yml"
ds_security_ensure_override >"${OUT}" 2>&1
t_eq "the override defines exactly the three missing services" "$(yaml_keys "${MON}/docker-compose.override.yml" services)" "ntopng suricata unbound "
t_eq "with the one volume they own" "$(yaml_keys "${MON}/docker-compose.override.yml" volumes)" "ntopng_data "
t_eq "and the network the base file does not declare" "$(yaml_keys "${MON}/docker-compose.override.yml" networks)" "back-tier "
t_eq "the two the base defines are not copied" "$(grep -cE 'alertmanager|ntfy' "${MON}/docker-compose.override.yml" | tr -d ' ')" 0
if [[ "${HAVE_COMPOSE}" == "1" ]]; then
    t_ok "Compose accepts the pair" compose_accepts "${MON}"
    t_eq "and resolves ten services" "$(model "${MON}" | wc -l | tr -d ' ')" 10
    t_eq "the base's own definition of ntfy wins" "$(field "$(model "${MON}")" ntfy 2)" "$(ds_stack_image ntfy)"
else
    needs_compose "Compose accepts the pair"
fi
before="$(tree_sum)"
ds_security_ensure_override >"${OUT}" 2>&1
t_eq "a second run changes nothing" "$(tree_sum)" "${before}"
t_eq "and writes no backup" "$(compgen -G "${MON}/docker-compose.override.yml.bak.*" | wc -l | tr -d ' ')" 0
{
    printf '\n  unbound:\n    image: %s\n' "$(ds_stack_image unbound)"
    printf '\n  suricata:\n    image: %s\n' "$(ds_stack_image suricata)"
    printf '\n  ntopng:\n    image: %s\n' "$(ds_stack_image ntopng)"
} >>"${MON}/docker-compose.yml"
ds_security_ensure_override >"${OUT}" 2>&1
t_not "once the base defines all five the generated override is removed" test -e "${MON}/docker-compose.override.yml"

t_section "the post-playbook pass on the pre-upgrade base (an old install)"
new_home
place monitoring-old.yml
: >"${OUT}"
ds_apply_stack_hardening --no-restart >>"${OUT}" 2>&1
ds_security_ensure_override >>"${OUT}" 2>&1
OUTTEXT="$(<"${OUT}")"
t_has "the Unbound swap is left to its own checked sequence" "${OUTTEXT}" "checked Unbound swap"
t_has "the resolver is still the old one here" "$(svc_block "${MON}/docker-compose.yml" unbound)" "mvance/unbound-rpi:1.22.0"
t_not "a base that defines all five gets no override" test -e "${MON}/docker-compose.override.yml"
t_has "everything else is migrated" "$(svc_block "${MON}/docker-compose.yml" nodeexp)" '"127.0.0.1:9100:9100"'

t_section "the playbook replacing the pre-upgrade base: what update.sh's refusal keeps from happening"
# The tests above run the hardening pass over the old file in place. The playbook does not do that: it writes
# internet-pi's stock base over the hand-written one and the services in it are gone from the file
new_home
place monitoring-old.yml
t_not "the guard refuses the playbook over this base" ds_playbook_guard >/dev/null 2>&1
ds_backup_monitoring_base >"${OUT}" 2>&1
BACKUP="${DSH_LAST_BACKUP}"
cp "${FIX}/internet-pi-fresh.yml" "${MON}/docker-compose.yml"
t_ok "and allows it over the file the playbook writes" ds_playbook_guard
{
    ds_apply_stack_hardening --no-restart
    ds_security_ensure_override
} >>"${OUT}" 2>&1
t_ok "the copy taken before the playbook is the old file, byte for byte" cmp "${BACKUP}" "${T_TMP}/orig.yml"
t_eq "the base the playbook wrote defines none of the five" "$(grep -cE '^  (unbound|suricata|ntopng|alertmanager|ntfy):' "${MON}/docker-compose.yml")" 0
t_ok "so the renderer writes them into an override" test -f "${MON}/docker-compose.override.yml"
t_has "with ntfy on the template's volume" "$(<"${MON}/docker-compose.override.yml")" "ntfy_cache"
t_lacks "which is not the one the old file used" "$(<"${MON}/docker-compose.override.yml")" "ntfy_data"
t_has "the old volume name survives only in the copy" "$(volume_facts "${BACKUP}")" "ntfy_data"

t_section "the post-playbook pass on a custom base"
new_home
place monitoring-custom.yml
ds_apply_stack_hardening --no-restart >"${OUT}" 2>&1
t_eq "the owner's definitions are counted for update.sh to report" "${DS_HARDEN_LEFT_ALONE}" 7
t_ok "and the file is the same" cmp "${MON}/docker-compose.yml" "${T_TMP}/orig.yml"

t_finish
