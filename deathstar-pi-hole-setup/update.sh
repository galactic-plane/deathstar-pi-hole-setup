#!/bin/bash
#===============================================================================
# File: update.sh
# Project: Death Star Pi-hole Setup
# Description: Update script for Pi-hole, Grafana, Prometheus and all
#              internet-monitoring components, including the security
#              services (Unbound, Suricata, ntopng, Alertmanager, ntfy) and
#              the Fing agent. Works even if setup was never run - will only
#              update what's currently installed.
#
# Target Environment:
#   OS: Raspberry Pi OS aarch64
#   Host: Raspberry Pi 5 Model B Rev 1.1
#   Shell: bash
#   Dependencies: Multiple (see individual update functions)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# Remove the exit on error for more resilient operation
# set -e  # Exit on any error

# The shared configuration comes first: without it every DS_* path and port is empty, so nothing may run
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/config_loader.sh" || exit 1
ds_refuse_on_gatekeeper
load_deathstar_config || exit 1

# The Rich installer utility. It installs packages, so main calls it only once the unlock guard watches
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/rich_installer.sh"

# Load advanced logging system
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/log_handler.sh"

# Load stack hardening helpers (passwords in .env files, Pi-hole settings,
# Grafana first-start password cleanup, playbook lock)
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/stack_hardening.sh"

# Load the security services (Unbound, Suricata, ntopng, Alertmanager, ntfy).
# Required: the monitoring stack is updated through it.
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/lib/security_stack.sh" ]]; then
    # shellcheck disable=SC1091
    source "$(dirname "${BASH_SOURCE[0]}")/lib/security_stack.sh"
else
    echo "Error: lib/security_stack.sh is missing - re-run push_to_pi.sh" >&2
    exit 1
fi

# Load the operating-system hardening (persistent journal, SSH, UFW upkeep,
# Suricata cron jobs, Docker log defaults). Required: update.sh brings an
# older install forward to the state setup.sh produces. It never changes
# login behaviour and never touches Raspberry Pi Connect.
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/lib/system_hardening.sh" ]]; then
    # shellcheck disable=SC1091
    source "$(dirname "${BASH_SOURCE[0]}")/lib/system_hardening.sh"
else
    echo "Error: lib/system_hardening.sh is missing - re-run push_to_pi.sh" >&2
    exit 1
fi

# Load the remote-unlock guard of an encrypted root. Required: without it an update could leave an encrypted Pi
# with a boot image that cannot unlock it
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/lib/boot_unlock.sh" ]]; then
    # shellcheck disable=SC1091
    source "$(dirname "${BASH_SOURCE[0]}")/lib/boot_unlock.sh"
else
    echo "Error: lib/boot_unlock.sh is missing - re-run push_to_pi.sh" >&2
    exit 1
fi

# Initialize logging for this script
log_init "update"

# Colors for output (for backward compatibility)
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Rich helper functions
RICH_HELPER="$(dirname "${BASH_SOURCE[0]}")/lib/rich_helper.py"

# Check if Rich is available and use it, otherwise fallback to basic colors
use_rich_if_available() {
# shellcheck disable=SC2312
    if [[ -f "${RICH_HELPER}" ]] && command -v python3 >/dev/null 2>&1; then
        if python3 -c "import rich" >/dev/null 2>&1; then
            return 0  # Rich is available
        fi
    fi
    return 1  # Rich not available, use fallback
}

rich_header() {
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" header --title "$1" --subtitle "${2:-}"
    else
        echo -e "\n${PURPLE}══════════════════════════════════════════════════════════════${NC}"
        echo -e "                    ${CYAN}$1${NC}                    "
        [[ -n "${2:-}" ]] && echo -e "                    ${2}                    "
        echo -e "${PURPLE}══════════════════════════════════════════════════════════════${NC}\n"
    fi
}

rich_section() {
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" section --title "$1"
    else
        echo -e "\n${CYAN}▶ $1${NC}"
    fi
}

rich_status() {
    local message="$1"
    local style="${2:-info}"
    
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" status --message "${message}" --style "${style}"
    else
        case "${style}" in
            "success") echo -e "${GREEN}[SUCCESS]${NC} ${message}" ;;
            "warning") echo -e "${YELLOW}[WARNING]${NC} ${message}" ;;
            "error") echo -e "${RED}[ERROR]${NC} ${message}" ;;
            *) echo -e "${BLUE}[INFO]${NC} ${message}" ;;
        esac
    fi
}

rich_disclaimer() {
    local disclaimer_type="${1:-legal}"
    
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" disclaimer --type "${disclaimer_type}"
    else
        # Fallback to manual box drawing
        if [[ "${disclaimer_type}" == "legal" ]]; then
            echo -e "${RED}"
            echo "══════════════════════════════════════════════════════════════════"
            echo "                        ⚠️  LEGAL DISCLAIMER ⚠️                   "
            echo ""
            echo "  This script is provided 'AS IS' without warranty of any kind.  "
            echo "  The author(s) cannot be held responsible for any damage,        "
            echo "  data loss, system instability, or other issues that may         "
            echo "  result from running this script.                                "
            echo ""
            echo "  YOU RUN THIS SCRIPT ENTIRELY AT YOUR OWN RISK.                 "
            echo ""
            echo "  By proceeding, you acknowledge that you:                        "
            echo "  • Understand the risks involved                                 "
            echo "  • Have backups of important data                                "
            echo "  • Accept full responsibility for any consequences               "
            echo "  • Release the author(s) from any liability                      "
            echo ""
            echo "══════════════════════════════════════════════════════════════════"
            echo -e "${NC}"
        fi
    fi
}

# Function to show disclaimer and get user acceptance
show_disclaimer() {
    # Show legal disclaimer
    rich_disclaimer "legal"
    echo
    read -p "Do you accept these terms and wish to proceed? (yes/no): " -r
    echo
    if [[ ! ${REPLY} =~ ^[Yy][Ee][Ss]$ ]]; then
        echo -e "${YELLOW}Operation cancelled by user. Exiting safely.${NC}"
        exit 0
    fi
    echo -e "${GREEN}Terms accepted. Proceeding with script execution...${NC}"
    echo
}

# Configuration variables (from config)
# These variables are loaded from config.json via the config_loader.sh script sourced above
# DS_CONFIG_DIR: Base directory where Docker Compose configurations are stored (from config.json: system.paths.config_dir)
# DS_INTERNET_PI_DIR: Directory containing the internet-pi Ansible repository (from config.json: system.paths.internet_pi_dir)  
# DS_NEW_HOSTNAME: The configured hostname for the Pi (from config.json: system.hostnames.new_hostname)
# shellcheck disable=SC2154  # DS_CONFIG_DIR is defined in sourced config_loader.sh
CONFIG_DIR="${DS_CONFIG_DIR}"
# shellcheck disable=SC2154  # DS_INTERNET_PI_DIR is defined in sourced config_loader.sh
INTERNET_PI_DIR="${DS_INTERNET_PI_DIR}"
# shellcheck disable=SC2154  # DS_NEW_HOSTNAME is defined in sourced config_loader.sh
NEW_HOSTNAME="${DS_NEW_HOSTNAME}"
# shellcheck disable=SC2154  # DS_GRAFANA_PORT/DS_PROMETHEUS_PORT come from config_loader.sh
GRAFANA_PORT="${DS_GRAFANA_PORT:-3030}"
# shellcheck disable=SC2154
PROMETHEUS_PORT="${DS_PROMETHEUS_PORT:-9090}"
# Ansible is installed by setup.sh into this virtual environment
ANSIBLE_VENV="${HOME}/.local/venv-ansible"
REBOOT_REQUIRED=false
# Things that need a manual follow-up; listed at the end of the update
UPDATE_ATTENTION=()

# Hardware detection (with better error handling)
if [[ -f /proc/device-tree/model ]]; then
    PI_MODEL=$(tr -d '\0' </proc/device-tree/model 2>/dev/null || echo "Unknown Hardware")
else
    PI_MODEL="Unknown Hardware"
fi
if PI_MEMORY_OUTPUT=$(free -m 2>/dev/null | awk 'NR==2{printf "%.0f", $2/1024}' || true); then
    PI_MEMORY="${PI_MEMORY_OUTPUT:-Unknown}"
else
    PI_MEMORY="Unknown"
fi

# Detect if running on Raspberry Pi 5
if [[ "${PI_MODEL}" =~ "Raspberry Pi 5" ]]; then
    PI5_DETECTED=true
else
    PI5_DETECTED=false
fi

# Print functions for output formatting (using new logging system)
# Print functions for output formatting (using rich helpers only)
print_status() {
    rich_status "$1" "info"
}

print_success() {
    rich_status "$1" "success"
}

print_warning() {
    rich_status "$1" "warning"
}

print_error() {
    rich_status "$1" "error"
}

# Function to check if directory exists
check_directory() {
    local dir="$1"
    local service="$2"
    
    if [[ -d "${dir}" ]]; then
        return 0
    else
        print_warning "⚠️ ${service} directory not found at ${dir}"
        return 1
    fi
}

# Function to detect installed services
update_fastfetch() {
    print_status "🔧 Checking/Installing Fastfetch..."
    
    # Fastfetch release assets are named by CPU, e.g. fastfetch-linux-aarch64.deb
    local arch github_arch release_json latest_ver current_ver url tmp_deb
    arch=$(dpkg --print-architecture)
    case "${arch}" in
        "arm64") github_arch="aarch64" ;;
        "armhf") github_arch="armv7l" ;;
        *) github_arch="${arch}" ;;
    esac
    
    if ! release_json=$(curl -s --fail --connect-timeout 10 --max-time 30 \
        https://api.github.com/repos/fastfetch-cli/fastfetch/releases/latest); then
        print_warning "⚠️ Could not reach GitHub to check Fastfetch - skipping"
        return 0
    fi
    latest_ver=$(echo "${release_json}" | grep -m1 '"tag_name":' | cut -d '"' -f4 || true)
    latest_ver="${latest_ver#v}"
    
    # Compare against the apt-installed package (/usr/bin/fastfetch). A copy
    # installed by hand elsewhere (e.g. /usr/local/bin) would shadow it.
    local path_bin
    current_ver=$(dpkg-query -W -f='${Version}' fastfetch 2>/dev/null || true)
    path_bin=$(command -v fastfetch 2>/dev/null || true)
    if [[ -n "${path_bin}" && "${path_bin}" != "/usr/bin/fastfetch" ]]; then
        print_warning "⚠️ An older Fastfetch at ${path_bin} is used instead of the packaged /usr/bin/fastfetch"
        print_status "💡 Remove it so the updated version is used: sudo rm ${path_bin} && hash -r"
    fi
    
    if [[ -n "${latest_ver}" && "${latest_ver}" == "${current_ver}" ]]; then
        print_success "✅ Fastfetch is already up to date (version ${current_ver})"
        return 0
    fi
    
    url=$(echo "${release_json}" | grep -o "https://[^\"]*linux-${github_arch}\.deb" | head -n 1 || true)
    if [[ -z "${url}" ]]; then
        url=$(echo "${release_json}" | grep -o "https://[^\"]*linux-${arch}\.deb" | head -n 1 || true)
    fi
    if [[ -z "${url}" ]]; then
        print_warning "⚠️ No Fastfetch package found for ${arch} - skipping"
        return 0
    fi
    
    print_status "⬇️ Installing Fastfetch ${latest_ver} (current: ${current_ver:-none})..."
    # apt only accepts local packages whose name ends in .deb
    tmp_deb=$(mktemp --suffix=.deb)
    chmod 644 "${tmp_deb}"
    if wget -qO "${tmp_deb}" "${url}" && sudo apt install -y "${tmp_deb}"; then
        print_success "✅ Fastfetch ${latest_ver} installed successfully"
    else
        print_warning "⚠️ Fastfetch update failed - keeping version ${current_ver:-none}"
    fi
    rm -f "${tmp_deb}"
    return 0
}

# Function to update (and if needed rebuild) the Ansible virtual environment.
# An OS upgrade (e.g. Debian bookworm -> trixie) changes the Python version
# the venv was built with, which leaves it broken until it is recreated.
update_ansible_venv() {
    local log_file installed decision target_version
    if [[ ! -d "${ANSIBLE_VENV}" ]]; then
        if command -v ansible >/dev/null 2>&1; then
            print_warning "⚠️ Ansible found outside ${ANSIBLE_VENV} - leaving it to apt/pip"
        else
            print_warning "⚠️ Ansible not found - will skip Ansible-related updates"
        fi
        return 0
    fi
    
    log_file=$(mktemp)
    # Healthy only if its Python can actually load pip and Ansible. After an OS
    # upgrade the venv's python may still start but point at a newer Python
    # whose site-packages folder is empty.
    if ! "${ANSIBLE_VENV}/bin/python" -c "import pip, ansible" >/dev/null 2>&1; then
        # B-050: DS_ANSIBLE_VERSION is a floor. Preserve a newer installed
        # version across a rebuild; never let a stale floor downgrade it.
        installed=$(ds_ansible_installed_version "${ANSIBLE_VENV}" || true)
        decision=$(ds_ansible_floor_decision "${installed}")
        # shellcheck disable=SC2154  # DS_ANSIBLE_VERSION is defined in lib/stack_versions.sh
        target_version="${DS_ANSIBLE_VERSION}"
        if [[ "${decision}" == "newer" ]]; then
            target_version="${installed}"
            print_warning "⚠️ Ansible ${installed} is newer than the floor ${DS_ANSIBLE_VERSION} - rebuilding at ${installed}, not downgrading"
            UPDATE_ATTENTION+=("Ansible ${installed} is newer than the floor ${DS_ANSIBLE_VERSION} in lib/stack_versions.sh - kept; bump the floor when ready")
        elif [[ "${decision}" == "unknown" && -n "${installed}" ]]; then
            print_warning "⚠️ Ansible version '${installed}' cannot be compared with the floor ${DS_ANSIBLE_VERSION} - leaving the broken venv untouched rather than risk a downgrade"
            UPDATE_ATTENTION+=("Ansible venv is broken and its version '${installed}' cannot be compared with the floor ${DS_ANSIBLE_VERSION} - not rebuilt")
            rm -f "${log_file}"
            return 0
        fi
        print_warning "⚠️ Ansible's virtual environment is broken (usually after an OS upgrade changed the Python version) - rebuilding it..."
        if ! command -v python3 >/dev/null 2>&1 || ! python3 -c "import venv" >/dev/null 2>&1; then
            sudo apt install -y python3-venv python3-full >/dev/null 2>&1 || true
        fi
        rm -rf "${ANSIBLE_VENV}"
        if python3 -m venv "${ANSIBLE_VENV}" >>"${log_file}" 2>&1 && \
           "${ANSIBLE_VENV}/bin/pip" install --upgrade pip >>"${log_file}" 2>&1 && \
           "${ANSIBLE_VENV}/bin/pip" install "resolvelib>=0.5.3,<1.1.0" "ansible==${target_version}" >>"${log_file}" 2>&1; then
            sudo ln -sf "${ANSIBLE_VENV}/bin/ansible" /usr/local/bin/ansible
            sudo ln -sf "${ANSIBLE_VENV}/bin/ansible-playbook" /usr/local/bin/ansible-playbook
            sudo ln -sf "${ANSIBLE_VENV}/bin/ansible-galaxy" /usr/local/bin/ansible-galaxy
            print_success "✅ Ansible virtual environment rebuilt (Ansible ${target_version})"
        else
            print_warning "⚠️ Could not rebuild Ansible's virtual environment. Last output:"
            tail -n 15 "${log_file}"
        fi
        rm -f "${log_file}"
        return 0
    fi

    installed=$(ds_ansible_installed_version "${ANSIBLE_VENV}" || true)
    decision=$(ds_ansible_floor_decision "${installed}")
    if [[ "${decision}" == "equal" ]]; then
        print_success "✅ Ansible is at the floor version (${DS_ANSIBLE_VERSION})"
        rm -f "${log_file}"
        return 0
    fi
    if [[ "${decision}" == "newer" ]]; then
        print_warning "⚠️ Ansible ${installed} is newer than the floor ${DS_ANSIBLE_VERSION} - keeping it, not downgrading"
        UPDATE_ATTENTION+=("Ansible ${installed} is newer than the floor ${DS_ANSIBLE_VERSION} in lib/stack_versions.sh - kept; bump the floor when ready")
        rm -f "${log_file}"
        return 0
    fi
    if [[ "${decision}" == "unknown" ]]; then
        print_warning "⚠️ Ansible version '${installed:-unknown}' cannot be compared with the floor ${DS_ANSIBLE_VERSION} - leaving it untouched rather than risk a downgrade"
        UPDATE_ATTENTION+=("Ansible version '${installed:-unknown}' cannot be compared with the floor ${DS_ANSIBLE_VERSION} - not changed")
        rm -f "${log_file}"
        return 0
    fi

    print_status "📦 Installing Ansible ${DS_ANSIBLE_VERSION} in ${ANSIBLE_VENV} (installed: ${installed:-unknown})..."
    if "${ANSIBLE_VENV}/bin/pip" install "ansible==${DS_ANSIBLE_VERSION}" "resolvelib>=0.5.3,<1.1.0" >"${log_file}" 2>&1; then
        print_success "✅ Ansible ${DS_ANSIBLE_VERSION} installed (virtual environment)"
    else
        print_warning "⚠️ Ansible update failed, continuing. Last output:"
        tail -n 15 "${log_file}"
    fi
    rm -f "${log_file}"
    return 0
}

detect_installed_services() {
    print_status "🔍 Detecting installed services..."
    
    # Check Pi-hole
    if check_directory "${CONFIG_DIR}/pi-hole" "Pi-hole" >/dev/null 2>&1; then
        PIHOLE_INSTALLED=true
        print_success "✅ Pi-hole detected"
    else
        PIHOLE_INSTALLED=false
        print_status "ℹ️  Pi-hole not installed"
    fi
    
    # Check Internet Monitoring
    if check_directory "${CONFIG_DIR}/internet-monitoring" "Internet Monitoring" >/dev/null 2>&1; then
        MONITORING_INSTALLED=true
        print_success "✅ Internet Monitoring detected"
    else
        MONITORING_INSTALLED=false
        print_status "ℹ️  Internet Monitoring not installed"
    fi
    
    # Check Shelly Plug
    if check_directory "${CONFIG_DIR}/shelly-plug-prometheus" "Shelly Plug" >/dev/null 2>&1; then
        SHELLY_INSTALLED=true
        print_success "✅ Shelly Plug Monitoring detected"
    else
        SHELLY_INSTALLED=false
        print_status "ℹ️  Shelly Plug Monitoring not installed"
    fi
    
    # Check Starlink
    if check_directory "${CONFIG_DIR}/starlink-exporter" "Starlink" >/dev/null 2>&1; then
        STARLINK_INSTALLED=true
        print_success "✅ Starlink Monitoring detected"
    else
        STARLINK_INSTALLED=false
        print_status "ℹ️  Starlink Monitoring not installed"
    fi
    
    # Check AirGradient
    if check_directory "${CONFIG_DIR}/airgradient-prometheus" "AirGradient" >/dev/null 2>&1; then
        AIRGRADIENT_INSTALLED=true
        print_success "✅ AirGradient Monitoring detected"
    else
        AIRGRADIENT_INSTALLED=false
        print_status "ℹ️  AirGradient Monitoring not installed"
    fi
    
    echo
    print_status "📋 Installed Services Summary:"
    [[ "${PIHOLE_INSTALLED}" = true ]] && PIHOLE_STATUS="✅ Installed" || PIHOLE_STATUS="❌ Not installed"
    echo -e "  �️  Pi-hole: ${PIHOLE_STATUS}"
    [[ "${MONITORING_INSTALLED}" = true ]] && MONITORING_STATUS="✅ Installed" || MONITORING_STATUS="❌ Not installed"
    echo -e "  � Internet Monitoring: ${MONITORING_STATUS}"
    [[ "${SHELLY_INSTALLED}" = true ]] && SHELLY_STATUS="✅ Installed" || SHELLY_STATUS="❌ Not installed"
    echo -e "  � Shelly Plug: ${SHELLY_STATUS}"
    [[ "${STARLINK_INSTALLED}" = true ]] && STARLINK_STATUS="✅ Installed" || STARLINK_STATUS="❌ Not installed"
    echo -e "  🛰️  Starlink: ${STARLINK_STATUS}"
    [[ "${AIRGRADIENT_INSTALLED}" = true ]] && AIRGRADIENT_STATUS="✅ Installed" || AIRGRADIENT_STATUS="❌ Not installed"
    echo -e "  🌡️  AirGradient: ${AIRGRADIENT_STATUS}"
    echo
}

# Function to update a Docker Compose service
update_service() {
    local service_dir="$1"
    local service_name="$2"
    
    if check_directory "${service_dir}" "${service_name}"; then
        print_status "🔄 Updating ${service_name}..."
        cd "${service_dir}" || {
            print_error "❌ Cannot access ${service_dir}"
            return 1
        }
        
        # Pull latest images
        print_status "📥 Pulling latest ${service_name} images..."
        if docker compose pull 2>/dev/null; then
            print_success "✅ Successfully pulled latest ${service_name} images"
        else
            print_warning "⚠️ Failed to pull ${service_name} images, continuing..."
            return 1
        fi
        
        # Restart containers with new images
        print_status "🚀 Restarting ${service_name} containers..."
        if docker compose up -d --no-deps 2>/dev/null; then
            print_success "✅ Successfully restarted ${service_name}"
        else
            print_warning "⚠️ Failed to restart ${service_name}, continuing..."
            return 1
        fi
        
        # Give containers time to start
        sleep 5
        
        # Verify containers are running
        COMPOSE_STATUS=$(docker compose ps)
        if echo "${COMPOSE_STATUS}" | grep -q "Up"; then
            print_success "✅ ${service_name} containers are running"
        else
            print_warning "⚠️ Some ${service_name} containers may not be running properly"
        fi
    else
        print_warning "⚠️ Skipping ${service_name} (not installed or directory not found)"
        return 1
    fi
}

# Function to add Suricata's cron jobs when the monitoring update has just brought Suricata in.
# The hardening pass runs before the update; on an install from before Suricata was part of the
# stack it had nothing to schedule, and without this the jobs would wait for the next update.sh.
schedule_suricata_upkeep() {
    local problem
    print_status "🛡️  Suricata is new on this install - scheduling its rule updates and log rotation..."
    DS_SYS_PROBLEMS=()
    # shellcheck disable=SC2310  # a failure is reported below, not fatal
    if ds_sys_suricata_upkeep; then
        return 0
    fi
    # shellcheck disable=SC2154  # DS_SYS_PROBLEMS is defined in lib/system_hardening.sh
    for problem in "${DS_SYS_PROBLEMS[@]}"; do
        add_attention "System hardening: ${problem}"
    done
    if [[ ${#DS_SYS_PROBLEMS[@]} -eq 0 ]]; then
        add_attention "System hardening: Suricata's cron jobs could not be added (see above)"
    fi
    print_warning "⚠️ Suricata's cron jobs need attention (see above)"
}

# Function to update the internet-monitoring stack: Grafana, Prometheus, the
# exporters and the security services. update_service cannot do this: it pulls
# every image (ntopng is built locally and has no registry image) and skips
# the restart as soon as one pull fails.
update_monitoring_stack() {
    local dir="${CONFIG_DIR}/internet-monitoring"
    local problems status=0 had_suricata="false"

    if ! check_directory "${dir}" "Internet Monitoring"; then
        print_warning "⚠️ Skipping Internet Monitoring (not installed or directory not found)"
        return 1
    fi

    # shellcheck disable=SC2310  # the answer is only recorded
    if ds_sys_suricata_present; then
        had_suricata="true"
    fi

    print_status "🔄 Updating Internet Monitoring (including Unbound, Suricata, ntopng, Alertmanager and ntfy)..."
    if ds_update_monitoring_stack; then
        print_success "✅ Internet Monitoring is up to date"
    else
        status=1
        problems=$(ds_security_problems_text)
        UPDATE_ATTENTION+=("Internet Monitoring: ${problems:-could not be updated} (check: cd ${dir} && docker compose ps)")
    fi

    # shellcheck disable=SC2310  # the answer decides the branch
    if [[ "${had_suricata}" != "true" ]] && ds_sys_suricata_present; then
        schedule_suricata_upkeep
    fi

    # The old resolver is never stopped before the new one is checked; when the
    # move did not happen, the old one still answers and this says what to do
    note_unbound_swap_outcome

    if ds_unbound_recreated_hint; then
        UPDATE_ATTENTION+=("Unbound was recreated - if DNS stops answering, run: docker restart pihole")
    fi
    return "${status}"
}

# Function to add an item to the closing list unless it is there already
add_attention() {
    local item
    for item in "${UPDATE_ATTENTION[@]}"; do
        [[ "${item}" == "$1" ]] && return 0
    done
    UPDATE_ATTENTION+=("$1")
}

# Function to turn the outcome of the checked Unbound move (ds_unbound_migrate)
# into a follow-up item when the move did not happen
note_unbound_swap_outcome() {
    local dir="${CONFIG_DIR}/internet-monitoring" image state cid
    # shellcheck disable=SC2154  # DS_UNBOUND_SWAP and DS_UNBOUND_IMAGE are defined in lib/security_stack.sh
    case "${DS_UNBOUND_SWAP}" in
        blocked)
            add_attention "Unbound was NOT moved to ${DS_UNBOUND_IMAGE} and still runs its old image (details above; steps and rollback: ${dir}/unbound/ROLLBACK.txt)"
            ;;
        rolled-back)
            add_attention "Unbound's checked move failed, but rollback succeeded; it is running its previous image (details above; steps and rollback: ${dir}/unbound/ROLLBACK.txt)"
            ;;
        rollback-failed)
            cid="$(_dss_unbound_cid)"
            if [[ -n "${cid}" ]]; then
                image="$(_dss_unbound_running_image)"
                state="$(_dsh_docker inspect --format '{{.State.Status}}' "${cid}" 2>/dev/null || true)"
                add_attention "Unbound rollback FAILED; its container is ${state:-in an unknown state} with image ${image:-unknown} (verify immediately; recovery steps: ${dir}/unbound/ROLLBACK.txt)"
            else
                add_attention "Unbound rollback FAILED; no Unbound container is present (verify DNS immediately; recovery steps: ${dir}/unbound/ROLLBACK.txt)"
            fi
            ;;
        custom)
            add_attention "Unbound's definition is not a known pattern, so it was left as it is (to use ${DS_UNBOUND_IMAGE}, see ${dir}/unbound/ROLLBACK.txt)"
            ;;
        *) ;;
    esac
}

# Function to say, once, how many service definitions the hardening pass left
# alone because they are not a known pattern (each one was reported as it was
# met). Volumes and settings of your own are never guessed at.
note_left_alone_definitions() {
    # shellcheck disable=SC2154  # DS_HARDEN_LEFT_ALONE is defined in lib/stack_hardening.sh
    if [[ "${DS_HARDEN_LEFT_ALONE:-0}" -gt 0 ]]; then
        add_attention "${DS_HARDEN_LEFT_ALONE} compose service definition(s) match no known pattern and were left as they are (see the warnings above)"
    fi
}

# Function to bring the system hardening forward: persistent journal, SSH X11
# forwarding off, stale UFW rule for port 3000, ModemManager, diagnostic tools,
# Docker's log defaults and the Suricata cron jobs. Never asks anything, never
# changes login behaviour (console autologin) and never enables or disables
# Raspberry Pi Connect - ./pi-audit.sh reports both.
apply_system_hardening() {
    local problem
    print_status "🛡️  Bringing the system hardening up to date..."
    if ds_sys_apply_update; then
        print_success "✅ System hardening is up to date"
    else
        # shellcheck disable=SC2154  # DS_SYS_PROBLEMS is defined in lib/system_hardening.sh
        for problem in "${DS_SYS_PROBLEMS[@]}"; do
            UPDATE_ATTENTION+=("System hardening: ${problem}")
        done
        if [[ ${#DS_SYS_PROBLEMS[@]} -eq 0 ]]; then
            UPDATE_ATTENTION+=("System hardening: a step failed (see above)")
        fi
        print_warning "⚠️ Some system hardening steps need attention (see above)"
    fi
}

# Function to refresh Pi-hole's blocklists (gravity)
update_pihole_gravity() {
    if ! ds_update_pihole_gravity; then
        UPDATE_ATTENTION+=("Pi-hole gravity update failed - retry with: docker exec pihole pihole -g")
    fi
}

# Function to pull the Fing agent image. The agent runs outside the compose
# projects, so a new image only takes effect once its container is recreated.
update_fing_agent() {
    if ds_update_fing_agent; then
        # shellcheck disable=SC2154  # DS_FING_STALE is defined in lib/security_stack.sh
        if [[ "${DS_FING_STALE}" == "true" ]]; then
            UPDATE_ATTENTION+=("A newer Fing agent image was pulled - recreate the ${DS_FING_CONTAINER} container to use it")
        fi
        # shellcheck disable=SC2154  # DS_FING_REBUILD is defined in lib/security_stack.sh
        if [[ "${DS_FING_REBUILD}" == "true" ]]; then
            UPDATE_ATTENTION+=("The Fing base image moved - rebuild the local patched derivative (do not recreate ${DS_FING_CONTAINER} from latest)")
        fi
    else
        UPDATE_ATTENTION+=("Could not pull the Fing agent image (${DS_FING_IMAGE})")
    fi
}

# Function to wait for Pi-hole to answer DNS, then refresh its blocklists
check_pihole_dns_and_update_gravity() {
    print_status "🔎 Waiting for Pi-hole DNS to answer..."
    if ds_wait_for_pihole_dns; then
        print_success "✅ Pi-hole is answering DNS queries"
        update_pihole_gravity
    else
        print_error "❌ Pi-hole is not answering DNS - devices using it (including your tailnet) cannot resolve names"
        print_status "💡 Check: cd ${CONFIG_DIR}/pi-hole && docker compose logs --tail 50"
    fi
}

# Function to check that the security services are running after an update
check_security_containers() {
    local svc running
    running=$(docker ps --format '{{.Names}}')
    # shellcheck disable=SC2154  # DS_SECURITY_SERVICES is defined in lib/security_stack.sh
    for svc in "${DS_SECURITY_SERVICES[@]}"; do
        if grep -qx "internet-monitoring-${svc}-1" <<< "${running}"; then
            print_success "✅ ${svc} is running"
        else
            print_warning "⚠️ ${svc} container not found"
            UPDATE_ATTENTION+=("${svc} is not running (check: cd ${CONFIG_DIR}/internet-monitoring && docker compose ps)")
        fi
    done
}

# Function to clean up unused Docker resources
cleanup_docker() {
    print_status "🧹 Cleaning up unused Docker resources..."
    
    # Remove unused images only. Images used by any container, running or not,
    # are kept - including the locally built ntopng image. That image is in no
    # registry, so it cannot be pulled back, but it can be rebuilt from its
    # Dockerfile (docker compose build ntopng in ~/internet-monitoring, which
    # the monitoring update above does on every run). The other known local
    # builds are kept even when no container uses them at the time
    # (ds_local_build_images): deathstar/speedtest-exporter and its candidate,
    # deathstar/nmap, which only the nightly scan's "docker run --rm"
    # uses, so it looks unused all day and cannot be pulled back either, and
    # the Fing agent's patched derivative (fing-agent-patched). The
    # rollback images are kept as well (ds_prune_unused_images): the one the
    # last checked Unbound move replaced, any other retired Unbound image (with DNS down the Pi could
    # not pull it again) and any image tagged rollback. (docker system prune
    # would also delete any stopped containers and unused networks, including
    # ones you stopped on purpose.)
    if ds_prune_unused_images; then
        print_success "✅ Cleaned up unused Docker images"
    else
        print_warning "⚠️ Some Docker cleanup operations may have failed"
    fi
    
    # Show disk space saved
    print_status "💾 Current Docker disk usage:"
    docker system df
}

# Function to refresh PADD installation
refresh_padd() {
    print_status "📊 Refreshing PADD installation..."
    
    # Check if Pi-hole container is running
    DOCKER_PS_OUTPUT=$(docker ps)
    if echo "${DOCKER_PS_OUTPUT}" | grep -q pihole; then
        # The pinned release, checked before it replaces the installed copy (lib/stack_hardening.sh)
        # shellcheck disable=SC2310  # the answer decides the branch
        if ds_install_padd >/dev/null 2>&1; then
            # shellcheck disable=SC2154  # DS_PADD_VERSION is defined in lib/stack_versions.sh
            print_success "✅ PADD refreshed successfully (${DS_PADD_VERSION})"
            
            # Create improved PADD alias that works properly in TTY
            PADD_ALIAS='alias padd="docker exec -it pihole /usr/local/bin/padd.sh"'
            PADD_ALIAS_FALLBACK='alias padd-simple="docker exec pihole pihole -c -e"'
            
            if ! grep -q "alias padd=" "${HOME}/.bashrc" 2>/dev/null; then
                {
                    echo ""
                    echo "# Pi-hole PADD aliases"
                    echo "${PADD_ALIAS}"
                    echo "${PADD_ALIAS_FALLBACK}"
                    echo "# Use 'padd' for full dashboard or 'padd-simple' for basic stats"
                } >> "${HOME}/.bashrc"
                print_success "✅ PADD aliases added to ~/.bashrc"
            fi
            
        else
            print_warning "⚠️ PADD refresh failed - container may not be ready"
        fi
    else
        print_warning "⚠️ Pi-hole container not running - skipping PADD refresh"
    fi
}

# Function to verify and update Pi 5 optimizations
verify_pi5_optimizations() {
    if [[ "${PI5_DETECTED}" == "true" ]]; then
        print_status "🎯 Verifying Raspberry Pi 5 optimizations..."
        
        # Each file is copied before it is changed, as setup.sh does: remove.sh restores from those copies
        local backup_timestamp
        backup_timestamp=$(date +%Y%m%d_%H%M%S)
        
        # Check memory cgroups
        CMDLINE_PATH="/boot/firmware/cmdline.txt"
        if [[ ! -f "${CMDLINE_PATH}" ]]; then
            CMDLINE_PATH="/boot/cmdline.txt"  # Fallback for older Pi OS versions
        fi
        
        if [[ -f "${CMDLINE_PATH}" ]]; then
            if ! grep -q "cgroup_memory=1 cgroup_enable=memory" "${CMDLINE_PATH}"; then
                print_warning "⚠️ Memory cgroups not enabled - performance may be suboptimal"
                echo
                while true; do
                    read -p "Would you like to enable memory cgroups for better Docker performance? (Y/n): " -n 1 -r
                    echo
                    if [[ ${REPLY} =~ ^[Yy]$ ]] || [[ -z ${REPLY} ]]; then
                        print_status "🔧 Enabling memory cgroups..."
                        if sudo cp "${CMDLINE_PATH}" "${CMDLINE_PATH}.backup.${backup_timestamp}"; then
                            sudo sed -i 's/$/ cgroup_memory=1 cgroup_enable=memory/' "${CMDLINE_PATH}"
                            print_success "✅ Memory cgroups enabled (reboot required)"
                            REBOOT_REQUIRED=true
                        else
                            print_error "Could not copy ${CMDLINE_PATH}; it is unchanged"
                        fi
                        break
                        elif [[ ${REPLY} =~ ^[Nn]$ ]]; then
                        print_status "Skipping memory cgroups configuration"
                        break
                    else
                        echo "Please answer y or n."
                    fi
                done
            else
                print_success "✅ Memory cgroups already enabled"
            fi
        fi
        
        # Check GPU memory split
        if [[ -f "/boot/firmware/config.txt" ]]; then
            if ! grep -q "gpu_mem=16" /boot/firmware/config.txt; then
                print_status "🎮 Optimizing GPU memory split for headless operation..."
                if sudo cp /boot/firmware/config.txt "/boot/firmware/config.txt.backup.${backup_timestamp}"; then
                    echo "gpu_mem=16" | sudo tee -a /boot/firmware/config.txt >/dev/null
                    print_success "✅ GPU memory optimized (reboot required)"
                    REBOOT_REQUIRED=true
                else
                    print_error "Could not copy /boot/firmware/config.txt; it is unchanged"
                fi
            else
                print_success "✅ GPU memory already optimized"
            fi
        fi
        
        print_success "✅ Pi 5 optimization check complete"
        echo
    fi
}

# Function to put the security services' compose override back after the
# playbook, or write it again if the playbook replaced docker-compose.yml with
# a version that lacks the five services
restore_security_override() {
    ds_security_override_resume || print_warning "⚠️ Could not restore the security services' compose override"
    ds_security_ensure_override || print_warning "⚠️ Could not check the security services' compose definition (see: cd ${CONFIG_DIR}/internet-monitoring && docker compose config)"
}

# Function to update internet-pi repository and re-run playbook
update_via_playbook() {
    print_status "🔄 Updating via Ansible playbook method..."

    # The menu refuses this already; asking again keeps a hand-written base file safe from any other caller
    ds_playbook_guard || return 1
    
    if [[ -d "${INTERNET_PI_DIR}" ]]; then
        cd "${INTERNET_PI_DIR}" || return 1
        
        # Update the repository
        print_status "📥 Updating internet-pi repository..."
        if git pull; then
            print_success "✅ Repository updated"
        else
            print_warning "⚠️ Repository update failed, continuing with existing version"
        fi
        
        # Prefer the Ansible virtual environment created by setup.sh
        local galaxy_cmd="ansible-galaxy"
        local playbook_cmd="ansible-playbook"
        if [[ -x "${ANSIBLE_VENV}/bin/ansible-playbook" ]]; then
            galaxy_cmd="${ANSIBLE_VENV}/bin/ansible-galaxy"
            playbook_cmd="${ANSIBLE_VENV}/bin/ansible-playbook"
        fi
        
        # Install the collections internet-pi needs. No --upgrade: the pinned Ansible package brings them
        print_status "📚 Checking Ansible collections..."
        if [[ -f "requirements.yml" ]]; then
            "${galaxy_cmd}" collection install -r requirements.yml
        fi
        
        # Never let the playbook overwrite the hardened Pi-hole compose file
        if [[ "${PIHOLE_INSTALLED}" == "true" ]]; then
            ds_lock_internet_pi_pihole
        fi

        # The playbook replaces docker-compose.yml with the file it renders from
        # its own template. An Unbound that the current file declares by hand is
        # moved to the pinned image FIRST - the checked way, while a definition
        # to roll back to still exists - and a copy of the file is kept.
        if [[ "${MONITORING_INSTALLED}" == "true" ]]; then
            ds_backup_monitoring_base || print_warning "⚠️ Could not copy ${CONFIG_DIR}/internet-monitoring/docker-compose.yml before the playbook"
            # shellcheck disable=SC2034  # filled and read inside lib/security_stack.sh
            DS_SECURITY_PROBLEMS=()
            ds_unbound_migrate || print_warning "⚠️ Unbound was not moved to ${DS_UNBOUND_IMAGE} (see above); the playbook does not change Unbound"
            note_unbound_swap_outcome
        fi
        
        # The playbook rewrites the monitoring docker-compose.yml and starts
        # it with "build: never". Set the security services' override aside
        # so it cannot fail on an image that has not been built.
        ds_security_override_pause || print_warning "⚠️ Could not set the security services' compose override aside"

        # Re-run the playbook (setup.sh writes the inventory file)
        local -a inventory_args=()
        [[ -f "inventory" ]] && inventory_args=(-i inventory)
        print_status "🚀 Re-running Ansible playbook..."
        if "${playbook_cmd}" "${inventory_args[@]}" main.yml; then
            print_success "✅ Playbook completed successfully"
            # The playbook re-renders Grafana and Shelly files (with default
            # passwords and 0644 permissions) - clean them up again
            ds_apply_stack_hardening --wait || print_warning "⚠️ Some hardening steps need attention (see above)"
            note_left_alone_definitions
            restore_security_override
            return 0
        else
            print_error "❌ Playbook failed"
            restore_security_override
            return 1
        fi
    else
        print_error "❌ Internet-pi directory not found at ${INTERNET_PI_DIR}"
        return 1
    fi
}

# Function to handle non-Docker updates when Docker is not available
check_non_docker_updates() {
    local exit_code=0
    
    print_status "🔍 Checking for non-Docker updates..."
    
    # --- Update Git repositories if they exist ---
    if [[ -d "${INTERNET_PI_DIR}" ]]; then
        print_status "📦 Updating internet-pi repository..."
        if cd "${INTERNET_PI_DIR}" && git pull --ff-only >/dev/null 2>&1; then
            print_success "✅ Internet-pi repository updated"
        else
            print_warning "⚠️ Failed to update internet-pi repository"
            exit_code=1
        fi
    fi
    
    # --- Install missing Ansible collections if available (never upgraded: see lib/stack_versions.sh) ---
    if command -v ansible-galaxy >/dev/null 2>&1; then
        print_status "📦 Checking Ansible collections..."
        if ansible-galaxy collection install community.general community.docker; then
            print_success "✅ Ansible collections are present"
        else
            print_warning "⚠️ Failed to install Ansible collections"
            exit_code=1
        fi
    fi
    
    # --- Display current firmware and kernel info ---
    print_status "🔧 Checking Raspberry Pi firmware and kernel..."
    local current_firmware current_kernel
    if current_firmware_temp=$(vcgencmd version 2>/dev/null | head -1 || true); then
        current_firmware="${current_firmware_temp:-unknown}"
    else
        current_firmware="unknown"
    fi
    current_kernel=$(uname -r)
    
    print_status "📋 Current firmware: ${current_firmware}"
    print_status "📋 Current kernel: ${current_kernel}"
    
    # Show installed firmware revision if available
    local firmware_rev_file="/boot/firmware/.firmware_revision"
    if [[ -f "${firmware_rev_file}" ]]; then
        local installed_fw_rev
        installed_fw_rev=$(<"${firmware_rev_file}")
        print_status "📋 Firmware revision: ${installed_fw_rev:0:7}"
    fi
    
    # --- Safe EEPROM firmware check ---
    print_status "🔍 Checking EEPROM firmware updates..."
    if command -v rpi-eeprom-update >/dev/null 2>&1; then
        local eeprom_output
        if eeprom_output=$(sudo rpi-eeprom-update 2>&1); then
            if echo "${eeprom_output}" | grep -qi "update"; then
                print_warning "⚠️ EEPROM firmware update available!"
                echo -e "${BLUE}💡 To apply the EEPROM firmware update:${NC}"
                echo -e "   ${BLUE}sudo rpi-eeprom-update -a${NC}"
                echo -e "   ${YELLOW}• This will safely update the bootloader firmware${NC}"
                echo -e "   ${YELLOW}• Reboot will be required after the update${NC}"
                echo -e "   ${YELLOW}• Much safer than rpi-update${NC}"
                exit_code=2
            else
                print_success "✅ EEPROM firmware is up to date"
            fi
        else
            print_warning "⚠️ Unable to check EEPROM firmware status"
            exit_code=1
        fi
    else
        print_warning "⚠️ rpi-eeprom-update not available - cannot check firmware updates"
        print_status "💡 This tool is available on newer Raspberry Pi OS versions"
        exit_code=1
    fi
    
    print_status "💡 To enable full Death Star Pi functionality, please run the setup script."
    echo
    return "${exit_code}"
}

# Asks which update method to use and sets UPDATE_METHOD (Cancel exits). The playbook is not accepted over
# security services that were written into docker-compose.yml by hand: ds_playbook_guard says why, and the
# question is asked again.
choose_update_method() {
    local choice
    echo -e "${YELLOW}Choose update method:${NC}"
    echo "1. 🐳 Docker Compose method (faster, component-by-component)"
    echo "2. 📦 Ansible Playbook method (complete refresh)"
    echo "3. ❌ Cancel"
    echo

    while true; do
        read -r -p "Enter your choice (1-3): " choice
        case ${choice} in
            1)
                UPDATE_METHOD="docker"
                break
            ;;
            2)
                # shellcheck disable=SC2310  # the guard says why it refuses
                if ! ds_playbook_guard; then
                    print_status "The playbook was refused - choose 1 or 3"
                    continue
                fi
                UPDATE_METHOD="playbook"
                break
            ;;
            3)
                print_status "Update cancelled by user"
                exit 0
            ;;
            *)
                print_error "Invalid choice. Please enter 1, 2, or 3."
            ;;
        esac
    done
}

# The EXIT trap of a run on an encrypted root: whatever ended it, a rebuilt boot image is checked (and the saved
# one put back if it could not unlock the Pi), then the log is closed as log_init meant it to be
finish_update() {
    local status=$?
    ds_unlock_update_verify || status=1
    log_cleanup
    exit "${status}"
}

# Main update function
main() {
    local attention_item ntfy_url ntfy_note

    # Start performance monitoring for entire script
    log_performance_start "update_total"
    
    # Show disclaimer and get user acceptance first
    show_disclaimer
    
    # Show main header
    rich_header "🚀 Death Star Pi Update" "Updating installed Death Star Pi components"
    
    print_status "This script will update any installed Death Star Pi components"
    if [[ "${PI5_DETECTED}" == "true" ]]; then
        print_status "🎯 Raspberry Pi 5 detected (${PI_MEMORY} GB RAM)"
    fi
    echo
    
    # Check if running as root
    if [[ ${EUID} -eq 0 ]]; then
        print_error "This script should not be run as root"
        exit 1
    fi
    
    # On an encrypted root (lib/boot_unlock.sh): before anything can rebuild the initramfs, the remote unlock is
    # checked and the boot files saved; a rebuilt image is checked after the packages and again before reporting
    # shellcheck disable=SC2034  # read by lib/boot_unlock.sh
    DS_UNLOCK_AS_ROOT=(sudo)
    # shellcheck disable=SC2310  # it says why it refuses
    if ! ds_unlock_update_begin; then
        exit 1
    fi
    # shellcheck disable=SC2154  # DS_UNLOCK_GUARDED is set by lib/boot_unlock.sh
    if [[ "${DS_UNLOCK_GUARDED}" == "true" ]]; then
        trap 'finish_update' EXIT
    fi
    # Installs python3 or pip when they are missing, which can rebuild the initramfs: never before the guard
    ensure_rich_available

    # Update system packages first (continue even if this fails)
    print_status "📦 Updating system packages..."
    if sudo apt update && sudo apt full-upgrade -y; then
        print_success "✅ System packages updated"
    else
        print_warning "⚠️ System package update failed, continuing..."
    fi
    # shellcheck disable=SC2310  # it says why, and nothing else may run over a boot image that was put back
    if ! ds_unlock_update_verify; then
        exit 1
    fi
    
    # Update Fastfetch if installed or install if not present
    update_fastfetch
    
    # Update Ansible (setup.sh installs it in a virtual environment)
    print_status "🔧 Checking Ansible installation..."
    update_ansible_venv
    
    # Tailscale is updated by apt (above) or by its own auto-update
    if command -v tailscale >/dev/null 2>&1; then
        local ts_version
        ts_version=$(tailscale version 2>/dev/null | head -n 1 || true)
        if tailscale status >/dev/null 2>&1; then
            print_success "✅ Tailscale ${ts_version} is connected"
            # Tailscale's recommended UFW rules (UFW denies incoming by default)
            local ufw_status=""
            if command -v ufw >/dev/null 2>&1; then
                ufw_status=$(sudo ufw status 2>/dev/null || true)
            fi
            if [[ "${ufw_status}" == *"Status: active"* && "${ufw_status}" != *"tailscale0"* ]]; then
                if sudo ufw allow in on tailscale0 >/dev/null && sudo ufw allow 41641/udp >/dev/null; then
                    print_success "✅ Added UFW rules for Tailscale (tailscale0, 41641/udp)"
                fi
            fi
        else
            print_warning "⚠️ Tailscale ${ts_version} is installed but not connected (check: tailscale status)"
        fi
    fi
    echo
    
    # Check if Docker is available (continue without Docker if not found)
    if ! command -v docker >/dev/null 2>&1; then
        print_warning "⚠️ Docker not found. Skipping Docker-related updates."
        print_status "💡 If you need Docker services, please run the setup script first."
        # Skip to non-Docker updates
        check_non_docker_updates
        return
    fi
    
    # Check Docker permissions
    if ! docker ps >/dev/null 2>&1; then
        print_error "❌ Cannot access Docker. You may need to add your user to the docker group:"
        print_error "    sudo usermod -aG docker \${USER}"
        print_error "    Then log out and log back in, or reboot."
        exit 1
    fi
    
    # Show current running containers
    print_status "📋 Current running containers:"
    docker ps --format "table {{.Names}}\t{{.Image}}\t{{.Status}}"
    echo
    
    # Detect installed services
    detect_installed_services
    
    # Check if any services are installed
    if [[ "${PIHOLE_INSTALLED}" != "true" && "${MONITORING_INSTALLED}" != "true" && \
          "${SHELLY_INSTALLED}" != "true" && "${STARLINK_INSTALLED}" != "true" && \
          "${AIRGRADIENT_INSTALLED}" != "true" ]]; then
        print_error "❌ No Death Star Pi services detected!"
        print_status "💡 Make sure you've run the setup script first: ./setup.sh"
        exit 1
    fi
    
    # Ask user for update method
    choose_update_method
    
    echo
    
    # The operating-system side of the hardening (see apply_system_hardening).
    # Independent of the update method, and quick when everything is in place.
    apply_system_hardening
    echo
    
    if [[ "${UPDATE_METHOD}" == "docker" ]]; then
        # Docker Compose update method
        print_status "🐳 Using Docker Compose update method"
        echo
        
        # Verify Pi 5 optimizations
        verify_pi5_optimizations
        
        # Keep passwords out of config files and Pi-hole hardened before the
        # containers are recreated (safe to run every time; --no-restart
        # because update_service recreates the containers anyway). The same
        # pass brings the compose files' known-old definitions forward (pinned
        # images, log limits, contained exporter ports); a definition it does
        # not recognise is reported and left alone.
        if ! ds_apply_stack_hardening --no-restart; then
            print_warning "⚠️ Some hardening steps need attention (see above) - continuing with the update"
        fi
        note_left_alone_definitions
        echo
        
        # Update Pi-hole
        if [[ "${PIHOLE_INSTALLED}" == "true" ]]; then
            update_service "${CONFIG_DIR}/pi-hole" "Pi-hole"
            check_pihole_dns_and_update_gravity
            echo
        fi
        
        # Update Internet Monitoring (Grafana, Prometheus, the exporters and
        # the security services)
        if [[ "${MONITORING_INSTALLED}" == "true" ]]; then
            update_monitoring_stack
            echo
        fi
        
        # Update optional services only if they're installed
        if [[ "${SHELLY_INSTALLED}" == "true" ]]; then
            update_service "${CONFIG_DIR}/shelly-plug-prometheus" "Shelly Plug Monitoring"
            echo
        fi
        
        if [[ "${STARLINK_INSTALLED}" == "true" ]]; then
            update_service "${CONFIG_DIR}/starlink-exporter" "Starlink Monitoring"
            echo
        fi
        
        if [[ "${AIRGRADIENT_INSTALLED}" == "true" ]]; then
            update_service "${CONFIG_DIR}/airgradient-prometheus" "AirGradient Monitoring"
            echo
        fi
        
        # Clean up unused Docker resources. This runs BEFORE the Fing pull: a
        # Fing image that was just pulled is not used by any container yet (the
        # agent is recreated by hand), so a cleanup after the pull would delete
        # the update again.
        cleanup_docker

        # Fing agent (started with docker run, outside the compose projects)
        update_fing_agent
        echo
        
        # Refresh PADD installation
        refresh_padd
        
        elif [[ "${UPDATE_METHOD}" == "playbook" ]]; then
        # Ansible playbook method
        print_status "📦 Using Ansible Playbook update method"
        echo
        
        # Verify Pi 5 optimizations before playbook
        verify_pi5_optimizations
        
        if update_via_playbook; then
            print_success "✅ Playbook update completed"

            # The playbook recreates the base stacks and knows nothing about
            # the security services: bring them (and the rest) up to date
            if [[ "${PIHOLE_INSTALLED}" == "true" ]]; then
                check_pihole_dns_and_update_gravity
            fi
            if [[ "${MONITORING_INSTALLED}" == "true" ]]; then
                update_monitoring_stack
            fi
            update_fing_agent
        else
            print_error "❌ Playbook update failed"
            exit 1
        fi
    fi
    
    echo
    print_status "🔍 Checking updated services..."
    # Later steps install packages too (Fastfetch, the diagnostic tools, the playbook)
    # shellcheck disable=SC2310  # it says why
    if ! ds_unlock_update_verify; then
        exit 1
    fi
    
    # Check service status
    sleep 10  # Give services time to fully start
    
    # Get Pi's IP address
    if PI_IP_TEMP=$(hostname -I | awk '{print $1}' || true); then
        if [[ -z "${PI_IP_TEMP}" ]]; then
            PI_IP="<YOUR_PI_IP>"
        else
            PI_IP="${PI_IP_TEMP}"
        fi
    else
        PI_IP="<YOUR_PI_IP>"
    fi
    
    # Check Pi-hole
    if [[ "${PIHOLE_INSTALLED}" == "true" ]]; then
        DOCKER_PS_PIHOLE=$(docker ps)
        if echo "${DOCKER_PS_PIHOLE}" | grep -q pihole; then
            print_success "✅ Pi-hole is running"
        else
            print_warning "⚠️ Pi-hole container not found"
        fi
    fi
    
    # Check Grafana
    if [[ "${MONITORING_INSTALLED}" == "true" ]]; then
        DOCKER_PS_MONITORING=$(docker ps)
        if echo "${DOCKER_PS_MONITORING}" | grep -q grafana; then
            print_success "✅ Grafana is running"
        else
            print_warning "⚠️ Grafana container not found"
        fi
        
        # Check Prometheus
        if echo "${DOCKER_PS_MONITORING}" | grep -q prometheus; then
            print_success "✅ Prometheus is running"
        else
            print_warning "⚠️ Prometheus container not found"
        fi

        # Check the security services
        check_security_containers
    fi
    
    # Final status
    echo
    if [[ ${#UPDATE_ATTENTION[@]} -eq 0 ]]; then
        print_success "🎉 Death Star Pi Update Complete!"
    else
        print_warning "⚠️ Death Star Pi update finished, but ${#UPDATE_ATTENTION[@]} item(s) need your attention:"
        for attention_item in "${UPDATE_ATTENTION[@]}"; do
            print_warning "   • ${attention_item}"
        done
    fi
    
    # Check if reboot is required
    if [[ "${REBOOT_REQUIRED}" == "true" ]]; then
        echo
        echo -e "${YELLOW}⚠️  System optimizations were applied that require a reboot.${NC}"
        if [[ "${DS_UNLOCK_GUARDED}" == "true" ]]; then
            print_warning "🔐 This Pi's root is encrypted: after the reboot it waits for you to unlock it (cryptroot-unlock); DNS is down until then"
        fi
        echo
        while true; do
            read -p "Would you like to reboot now? (Y/n): " -n 1 -r
            echo
            if [[ ${REPLY} =~ ^[Yy]$ ]] || [[ -z ${REPLY} ]]; then
                echo -e "${BLUE}🔄 Rebooting in 5 seconds... (Ctrl+C to cancel)${NC}"
                sleep 5
                # The prompt may have waited for hours: whatever rebuilt the boot files meanwhile is checked first
                # shellcheck disable=SC2310  # it says why
                ds_unlock_update_verify || exit 1
                sudo reboot
                exit 0
                elif [[ ${REPLY} =~ ^[Nn]$ ]]; then
                echo -e "${YELLOW}⏭️  Skipping reboot. Please reboot later for optimizations to take effect.${NC}"
                break
            else
                echo "Please enter Y or N"
            fi
        done
    fi
    
    echo
    echo -e "${BLUE}════════════════════════════════════════════════════════════════${NC}"
    echo -e "${BLUE}                 🌟 DEATH STAR UPDATED & OPERATIONAL 🌟         ${NC}"
    echo -e "${BLUE}════════════════════════════════════════════════════════════════${NC}"
    echo
    echo -e "${GREEN}Your updated services are accessible at:${NC}"
    if [[ "${PIHOLE_INSTALLED}" == "true" ]]; then
        echo -e "  🕳️  Pi-hole Admin:  http://${NEW_HOSTNAME}/admin"
    fi
    if [[ "${MONITORING_INSTALLED}" == "true" ]]; then
        echo -e "  📊 Grafana:        http://${NEW_HOSTNAME}:${GRAFANA_PORT}"
        echo -e "  📈 Prometheus:     http://${NEW_HOSTNAME}:${PROMETHEUS_PORT}"
        ntfy_url="$(ds_security_ntfy_url "${NEW_HOSTNAME}")"
        if [[ -n "${ntfy_url}" ]]; then
            ntfy_note="$(ds_security_ntfy_exposure)"
            echo -e "  🔔 ntfy:           ${ntfy_url}  (${ntfy_note})"
        fi
        echo -e "  🌐 ntopng:         http://127.0.0.1:3000 (only on the Pi - use ssh -L 3000:127.0.0.1:3000)"
    fi
    echo
    echo -e "${GREEN}Alternative access via IP:${NC}"
    if [[ "${PIHOLE_INSTALLED}" == "true" ]]; then
        echo -e "  🕳️  Pi-hole Admin:  http://${PI_IP}/admin"
    fi
    if [[ "${MONITORING_INSTALLED}" == "true" ]]; then
        echo -e "  📊 Grafana:        http://${PI_IP}:${GRAFANA_PORT}"
        echo -e "  📈 Prometheus:     http://${PI_IP}:${PROMETHEUS_PORT}"
    fi
    echo
    echo -e "${BLUE}📊 Updated Components:${NC}"
    echo -e "  • System packages (apt update/upgrade)"
    echo -e "  • Ansible (floor ${DS_ANSIBLE_VERSION} in lib/stack_versions.sh; newer is kept, never downgraded)"
    echo -e "  • System hardening (persistent journal, SSH, UFW upkeep, Suricata cron jobs, Docker log defaults)"
    if [[ "${PI5_DETECTED}" == "true" ]]; then
        echo -e "  • Raspberry Pi 5 optimizations verified"
    fi
    if [[ "${UPDATE_METHOD}" == "docker" ]]; then
        if [[ "${PIHOLE_INSTALLED}" == "true" ]]; then
            echo -e "  • Pi-hole (pinned Docker image from lib/stack_versions.sh)"
            echo -e "  • Pi-hole blocklists (gravity)"
        fi
        if [[ "${MONITORING_INSTALLED}" == "true" ]]; then
            echo -e "  • Grafana and Prometheus (pinned Docker images)"
            echo -e "  • Internet monitoring exporters (pinned, ports contained, log limits)"
            echo -e "  • Unbound, Suricata, Alertmanager and ntfy (pinned Docker images)"
            echo -e "  • ntopng (built locally, rebuilt only when its inputs changed - never pulled)"
            echo -e "  • speedtest (pinned upstream image, or the local deathstar/speedtest-exporter build when present - that one is kept, never pulled)"
        fi
        if [[ "${SHELLY_INSTALLED}" == "true" ]]; then
            echo -e "  • Shelly Plug monitoring"
        fi
        if [[ "${STARLINK_INSTALLED}" == "true" ]]; then
            echo -e "  • Starlink monitoring"
        fi
        if [[ "${AIRGRADIENT_INSTALLED}" == "true" ]]; then
            echo -e "  • AirGradient monitoring"
        fi
        echo -e "  • Fing agent image (if the agent is installed)"
        echo -e "  • PADD (Pi-hole Admin Dashboard Display)"
    else
        echo -e "  • Complete system refresh via Ansible"
        echo -e "  • Components refreshed (the security services and exporters stay on their pinned images)"
        echo -e "  • Configuration files refreshed"
        echo -e "  • internet-pi repository updated"
        if [[ "${MONITORING_INSTALLED}" == "true" ]]; then
            echo -e "  • Security services brought up to date (Unbound, Suricata, ntopng, Alertmanager, ntfy)"
        fi
        echo -e "  • Fing agent image (if the agent is installed)"
    fi
    echo
    echo -e "${YELLOW}💡 Post-Update Tips:${NC}"
    echo -e "  • Check Grafana dashboards for any layout changes"
    echo -e "  • Verify Pi-hole blocklists are still active"
    echo -e "  • Check the security services any time with ${BLUE}./status.sh${NC}"
    echo -e "  • Monitor logs for any issues: ${BLUE}docker logs <container_name>${NC}"
    echo -e "  • System packages have been updated to latest versions"
    echo -e "  • Ansible is at or above its floor version (newer is kept)"
    if [[ "${PI5_DETECTED}" == "true" ]]; then
        echo -e "  • Use ${BLUE}padd${NC} command to view updated Pi-hole dashboard"
        echo -e "  • Monitor Pi 5 performance: ${BLUE}htop${NC} or ${BLUE}iotop${NC}"
        echo -e "  • Pi 5 optimizations verified and current"
    fi
    if [[ "${REBOOT_REQUIRED}" == "true" ]]; then
        echo -e "  • ${YELLOW}Reboot when convenient to apply system optimizations${NC}"
    fi
    echo -e "  • Consider running this update script monthly for best security"
    echo
    
    # End performance monitoring
    log_performance_end "update_total"
    
    echo -e "${GREEN}May the Force continue to be with you! 🌟${NC}"
}

# Run main function
main "$@"
