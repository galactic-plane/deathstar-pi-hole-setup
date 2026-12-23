#!/bin/bash
#===============================================================================
# File: status-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Regression checks for status diagnostics: Ansible inventory
#              naming, real Compose container names in log advice, and the
#              operational summary when components are missing.
#
# Usage: ./tests/status-tests.sh
#===============================================================================

# shellcheck disable=SC2034,SC2154,SC2312,SC2317
T_NAME="status"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

STATUS="${T_PI}/status.sh"
cut_fn() {
    sed -n "/^$1() {/,/^}/p" "${STATUS}"
}

#===============================================================================
t_section "Ansible configuration uses the inventory path setup writes"
#===============================================================================
# shellcheck disable=SC1090
source <(cut_fn check_system_configuration)
NEW_HOSTNAME="test"
INTERNET_PI_DIR="${T_TMP}/internet-pi"
HOME="${T_TMP}/home"
mkdir -p "${INTERNET_PI_DIR}" "${HOME}"
: >"${INTERNET_PI_DIR}/config.yml"
: >"${INTERNET_PI_DIR}/inventory"
PI5_DETECTED=false
USER="tester"
groups() { echo "tester docker"; }
docker() { return 0; }
hostname() { echo "test"; }
print_table_header() { :; }
print_table_row() { printf '%s|%s|%s|%s\n' "$@" >>"${T_TMP}/rows"; }
: >"${T_TMP}/rows"
check_system_configuration
t_has "the inventory file produced by setup is recognized" "$(<"${T_TMP}/rows")" "Ansible Configs|✅ INSTALLED|🟢 HEALTHY|Both files present"

#===============================================================================
t_section "Grafana and Prometheus logs use their Compose container names"
#===============================================================================
# shellcheck disable=SC1090
source <(cut_fn check_logs)
GRAFANA_CONTAINER="internet-monitoring-grafana-1"
PROMETHEUS_CONTAINER="internet-monitoring-prometheus-1"
command_exists() { [[ "$1" == docker ]]; }
docker() {
    case "$1" in
        ps)
            printf '%s\n' "pihole" "${GRAFANA_CONTAINER}" "${PROMETHEUS_CONTAINER}"
            ;;
        logs)
            printf 'docker logs %s\n' "$2" >>"${T_TMP}/docker-calls"
            ;;
        *) ;;
    esac
}
print_separator() { :; }
print_success() { :; }
print_warning() { :; }
print_fix() { :; }
: >"${T_TMP}/docker-calls"
check_logs >/dev/null 2>&1
t_has "Grafana log lookup targets its actual container" "$(<"${T_TMP}/docker-calls")" "docker logs internet-monitoring-grafana-1"
t_has "Prometheus log lookup targets its actual container" "$(<"${T_TMP}/docker-calls")" "docker logs internet-monitoring-prometheus-1"

#===============================================================================
t_section "missing components prevent a fully operational summary"
#===============================================================================
# shellcheck disable=SC1090
source <(cut_fn main)
ISSUES_FOUND=0
CRITICAL_ISSUES=1
FIXES_APPLIED=0
for fn in log_performance_start show_banner check_installation_status check_system_configuration check_docker_services \
    check_system_health check_network_services check_security_and_tailscale check_security_services check_logs \
    show_access_info show_recommendations print_separator log_performance_end; do
    eval "${fn}() { :; }"
done
STATUS_OUT="$(main 2>&1)"
t_lacks "missing components are not declared fully operational" "${STATUS_OUT}" "FULLY OPERATIONAL"
t_has "the critical issue is reported" "${STATUS_OUT}" "CRITICAL ISSUES DETECTED"

t_finish
