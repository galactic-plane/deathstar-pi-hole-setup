#!/bin/bash
# shellcheck disable=SC2310
#===============================================================================
# File: setup.sh
# Project: Death Star Pi-hole Setup
# Description: Single resumable installation script for Death Star Pi-hole setup
#              Installs all dependencies first, then configures services.
#              Tracks progress and can resume from where it left off after reboots.
# 
# Target Environment:
#   OS: Raspberry Pi OS aarch64
#   Host: Raspberry Pi 5 Model B Rev 1.1
#   Shell: bash
#   Dependencies: Multiple (see individual installation functions)
# 
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

set -e  # Exit on error
set -o pipefail  # Pipe failures cause script to exit

# Get script directory reliably
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The Rich installer utility. It installs packages, so main calls it only once the unlock guard watches
if [[ -f "${SCRIPT_DIR}/lib/rich_installer.sh" ]]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/lib/rich_installer.sh"
fi

# Source the advanced logging library
if [[ -f "${SCRIPT_DIR}/lib/log_handler.sh" ]]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/lib/log_handler.sh"
else
    # Fallback logging functions if log_handler.sh is missing
    log_init() { echo "[INIT] $*"; }
    log_info() { echo "[INFO] $*"; }
    log_warning() { echo "[WARN] $*"; }
    log_error() { echo "[ERROR] $*"; }
    log_critical() { echo "[CRITICAL] $*"; }
    log_debug() { [[ "${DEBUG:-}" == "true" ]] && echo "[DEBUG] $*"; }
    log_success() { echo "[SUCCESS] $*"; }
fi

#===============================================================================
# Function: init_logging
# Description: Initialize logging and session details
# Parameters: None
# Returns: None
#===============================================================================
init_logging() {
    # Initialize the advanced logging system
    log_init "deathstar-pi-setup"
    
    # Log session details
    log_info "Death Star Pi Setup Session Started"
    log_info "User: ${USER}"
    local _hostname
    _hostname=$(hostname)
    log_info "Hostname: ${_hostname}"
    local _pwd
    _pwd=$(pwd)
    log_info "Working Directory: ${_pwd}"
    log_info "Script Version: Death Star Pi-hole Setup v2.0.0"
    
    # Enable debug logging if environment variable is set
    if [[ "${DEBUG:-}" == "true" ]] || [[ "${VERBOSE:-}" == "true" ]]; then
        log_debug "Debug logging enabled"
    fi
}

# Error trap function
#===============================================================================
# Function: error_trap
# Description: Error trap function to handle script failures
# Parameters:
#   $1 - Line number where error occurred
# Returns: Exits with error code
#===============================================================================
error_trap() {
    local exit_code=$?
    local line_number=$1
    log_critical "Script failed at line ${line_number} with exit code ${exit_code}" "Last command: ${BASH_COMMAND}"
    echo -e "${RED}[CRITICAL]${NC} Setup failed! Check logs for details."
    exit "${exit_code}"
}

# Set up error trapping
trap 'error_trap ${LINENO}' ERR

# Load shared configuration if it exists
if [[ -f "${SCRIPT_DIR}/lib/config_loader.sh" ]]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/lib/config_loader.sh"
fi
# Before anything is changed (--reset included); without config_loader.sh this fails and setup stops
ds_refuse_on_gatekeeper

# Load stack hardening helpers (passwords in .env files, Pi-hole settings,
# playbook lock). Required: setup cannot store passwords safely without it.
if [[ -f "${SCRIPT_DIR}/lib/stack_hardening.sh" ]]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/lib/stack_hardening.sh"
else
    echo "Error: ${SCRIPT_DIR}/lib/stack_hardening.sh is missing - re-run push_to_pi.sh" >&2
    exit 1
fi

# Load the security services (Unbound, Suricata, ntopng, Alertmanager, ntfy).
# Required: without it a fresh install would leave them out.
if [[ -f "${SCRIPT_DIR}/lib/security_stack.sh" ]]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/lib/security_stack.sh"
else
    echo "Error: ${SCRIPT_DIR}/lib/security_stack.sh is missing - re-run push_to_pi.sh" >&2
    exit 1
fi

# Load the operating-system hardening (persistent journal, SSH drop-in, UFW rule
# preservation, Suricata upkeep, Docker log defaults, the guarded autologin
# offer). Required: harden_pi_security is built on it.
if [[ -f "${SCRIPT_DIR}/lib/system_hardening.sh" ]]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/lib/system_hardening.sh"
else
    echo "Error: ${SCRIPT_DIR}/lib/system_hardening.sh is missing - re-run push_to_pi.sh" >&2
    exit 1
fi

# Load the remote-unlock guard of an encrypted root. Required: an upgrade without it could leave an encrypted Pi
# with a boot image that cannot unlock it
if [[ -f "${SCRIPT_DIR}/lib/boot_unlock.sh" ]]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/lib/boot_unlock.sh"
else
    echo "Error: ${SCRIPT_DIR}/lib/boot_unlock.sh is missing - re-run push_to_pi.sh" >&2
    exit 1
fi
# shellcheck disable=SC2034  # read by lib/boot_unlock.sh
DS_UNLOCK_AS_ROOT=(sudo)

# On an encrypted root any package step of this run can rebuild the initramfs: the remote unlock is checked and the
# boot files saved before the first one, and what was rebuilt is checked before any reboot and whenever setup ends
start_unlock_guard() {
    # shellcheck disable=SC2310  # it says why it refuses
    ds_unlock_update_begin || exit 1
    # shellcheck disable=SC2154  # DS_UNLOCK_GUARDED is set by lib/boot_unlock.sh
    if [[ "${DS_UNLOCK_GUARDED}" == "true" ]]; then
        trap 'finish_unlock_guard' EXIT
    fi
}

# The EXIT trap of a guarded run, a failed step included: check the boot files, then close the log as log_init meant to
finish_unlock_guard() {
    local status=$?
    # shellcheck disable=SC2310  # it says why
    ds_unlock_update_verify || status=1
    log_cleanup
    exit "${status}"
}

# Every reboot of setup goes through here: not before the boot files can unlock the Pi
safe_reboot() {
    # shellcheck disable=SC2310  # it says why
    ds_unlock_update_verify || exit 1
    sudo reboot || return $?
    exit 0
}

# Set default values if config_loader.sh didn't set them
: "${DS_STATE_FILE:=${HOME}/.deathstar_setup_state}"
: "${DS_CONFIG_FILE:=${HOME}/.deathstar_config}"
: "${DS_NEW_HOSTNAME:=deathstar}"
: "${DS_DOMAIN_NAME:=local}"
: "${DS_INTERNET_PI_DIR:=${HOME}/Repo/internet-pi}"
: "${DS_REPO_BASE:=${HOME}/Repo}"
: "${DS_INTERNET_PI_URL:=https://github.com/geerlingguy/internet-pi.git}"
: "${DS_GRAFANA_PORT:=3030}"
: "${DS_PROMETHEUS_PORT:=9090}"
: "${LOG_FILE:=${HOME}/.deathstar_setup.log}"
: "${LOG_ERROR_FILE:=${HOME}/.deathstar_setup_error.log}"
: "${LOG_DEBUG_FILE:=${HOME}/.deathstar_setup_debug.log}"
: "${DRY_RUN:=0}"

normalize_prompt_answer() {
    local answer="${1,,}"
    answer="${answer#"${answer%%[![:space:]]*}"}"
    answer="${answer%"${answer##*[![:space:]]}"}"
    printf '%s' "${answer}"
}

answer_is_yes() {
    case "$(normalize_prompt_answer "$1")" in
        y|yes|1|true) return 0 ;;
        *) return 1 ;;
    esac
}

answer_is_no() {
    case "$(normalize_prompt_answer "$1")" in
        n|no|0|false) return 0 ;;
        *) return 1 ;;
    esac
}

normalize_yes_no_choice() {
    if answer_is_yes "$1"; then
        printf 'Y'
    else
        printf 'N'
    fi
}

# Where the Pi-hole admin password is kept (see lib/stack_hardening.sh)
PIHOLE_ENV_FILE="${DS_CONFIG_DIR:-${HOME}}/pi-hole/.env"
# Grafana's container name (Compose project "internet-monitoring")
GRAFANA_CONTAINER="internet-monitoring-grafana-1"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Rich helper functions
RICH_HELPER="${SCRIPT_DIR}/lib/rich_helper.py"

# Check if Rich is available and use it, otherwise fallback to basic colors
use_rich_if_available() {
    if [[ -f "${RICH_HELPER}" ]] && command -v python3 >/dev/null 2>&1; then
        if python3 -c "import rich" >/dev/null 2>&1; then
            return 0  # Rich is available
        fi
    fi
    return 1  # Rich not available, use fallback
}

rich_header() {
    # shellcheck disable=SC2310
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
    # shellcheck disable=SC2310
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" section --title "$1"
    else
        echo -e "\n${CYAN}▶ $1${NC}"
    fi
}

rich_status() {
    local message="$1"
    local style="${2:-info}"
    
    # shellcheck disable=SC2310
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

rich_check() {
    local name="$1"
    local status="$2"
    local details="${3:-}"
    
    # shellcheck disable=SC2310
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" check --name "${name}" --status "${status}" --details "${details}"
    else
        case "${status}" in
            "PASS") echo -e "  ${GREEN}✅ PASS${NC} - ${name}" ;;
            "FAIL") echo -e "  ${RED}❌ FAIL${NC} - ${name}" ;;
            "WARN") echo -e "  ${YELLOW}⚠️  WARN${NC} - ${name}" ;;
            *) echo -e "  ${BLUE}ℹ️  INFO${NC} - ${name}" ;;
        esac
        [[ -n "${details}" ]] && echo -e "       ${details}"
    fi
}

# Configuration
STATE_FILE="${DS_STATE_FILE}"
CONFIG_FILE="${DS_CONFIG_FILE}"

# State tracking. A state file means what this order says it means (is_state_complete compares positions), so a
# step keeps its place here even when main runs it somewhere else. SECURITY_STACK is no longer recorded, but a run
# that an older setup interrupted at it had not reached PADD, and must still run PADD and every step after it
STATES=(
    "SYSTEM_UPDATE"
    "CORE_PACKAGES"
    "FASTFETCH_INSTALL"
    "DOCKER_INSTALL"
    "DOCKER_VERIFY"
    "ANSIBLE_INSTALL"
    "ANSIBLE_VERIFY"
    "PI5_OPTIMIZATIONS"
    "RPI_CONNECT_CONSOLE"
    "HOSTNAME_CHANGE"
    "REBOOT_REQUIRED"
    "INTERNET_PI_CLONE"
    "ANSIBLE_COLLECTIONS"
    "CONFIG_GENERATION"
    "ANSIBLE_PLAYBOOK"
    "CONTAINER_DEPLOYMENT"
    "STACK_HARDENING"
    "SECURITY_STACK"
    "PADD_INSTALL"
    "VERIFICATION"
    "HARDENING"
    "TAILSCALE_SETUP"
    "CLEANUP"
    "COMPLETE"
)

# Print functions (using log_handler.sh for actual logging)
print_header() {
    rich_header "Death Star Pi-hole Setup" "Single Resumable Installation Script"
}

print_status() {
    rich_status "$1" "info"
    log_info "$1"
}

print_success() {
    rich_status "$1" "success"
    log_success "$1"
}

print_warning() {
    rich_status "$1" "warning"
    log_warning "$1"
}

print_error() {
    rich_status "$1" "error"
    log_error "$1"
}

print_critical() {
    rich_status "$1" "error"
    log_critical "$1"
}

print_debug() {
    if [[ "${DEBUG:-}" == "true" ]] || [[ "${VERBOSE:-}" == "true" ]]; then
        rich_status "$1" "info"
    fi
    log_debug "$1"
}

print_step() {
    rich_section "$1"
    log_info "Step: $1"
}

# State management functions
get_current_state() {
    if [[ -f "${STATE_FILE}" ]]; then
        head -n1 "${STATE_FILE}"
    else
        echo "START"
    fi
}

set_state() {
    # A preview (DRY_RUN=1) records nothing. The state is one linear high-water mark, so a step that was
    # only printed and then recorded made the next real run skip it, and every step before it that the
    # preview had not reached. Without a write here the next run starts exactly where this one did.
    if [[ "${DRY_RUN}" == "1" ]]; then
        log_info "DRY-RUN: the state would be $1 - not recorded"
        return 0
    fi
    # Line 1 is the state. The KEY=value lines further down are facts that
    # steps recorded for remove.sh (the boot target, Raspberry Pi Connect);
    # they are carried over, because rewriting the whole file used to throw
    # them away before remove.sh could read them.
    local facts=""
    if [[ -f "${STATE_FILE}" ]]; then
        facts="$(grep -E '^[A-Z][A-Z0-9_]*=' "${STATE_FILE}" || true)"
    fi
    if [[ -n "${facts}" ]]; then
        printf '%s\n%s\n' "$1" "${facts}" > "${STATE_FILE}"
    else
        echo "$1" > "${STATE_FILE}"
    fi
    log_info "State changed to: $1"
}

# Record a "KEY=value" fact for remove.sh below the state line; a key that was
# recorded before is replaced, so a repeated step leaves one line per key.
# A preview records no fact either: it did not change what the fact describes
record_state_fact() {
    local key="$1" value="$2" rest="START"
    if [[ "${DRY_RUN}" == "1" ]]; then
        log_info "DRY-RUN: ${key} would be recorded as ${value} - not recorded"
        return 0
    fi
    if [[ -f "${STATE_FILE}" ]]; then
        rest="$(grep -v "^${key}=" "${STATE_FILE}" || true)"
        [[ -n "${rest}" ]] || rest="START"
    fi
    printf '%s\n%s=%s\n' "${rest}" "${key}" "${value}" > "${STATE_FILE}"
}

# The value recorded for a key, or nothing when it was never recorded
state_fact() {
    local line=""
    if [[ -f "${STATE_FILE}" ]]; then
        line="$(grep -m1 "^$1=" "${STATE_FILE}" || true)"
    fi
    printf '%s' "${line#"$1="}"
}

# Record a fact only when there is none yet. For what the system looked like before setup
# touched it: a run that resumes after an interruption sees what the first run changed, and
# recording that would have remove.sh put back something that was never there
record_state_fact_once() {
    local existing
    existing="$(state_fact "$1")"
    if [[ -n "${existing}" ]]; then
        return 0
    fi
    record_state_fact "$1" "$2"
}

is_state_complete() {
    local target_state="$1"
    local current_state
    current_state=$(get_current_state)
    
    # Find position of current state and target state
    local current_pos=-1
    local target_pos=-1
    
    for i in "${!STATES[@]}"; do
        if [[ "${STATES[${i}]}" == "${current_state}" ]]; then
            current_pos=${i}
        fi
        if [[ "${STATES[${i}]}" == "${target_state}" ]]; then
            target_pos=${i}
        fi
    done
    
    # If current state is at or past target state, it's complete
    [[ ${current_pos} -ge ${target_pos} ]]
}

# Utility functions
command_exists() {
    command -v "$1" >/dev/null 2>&1
}

package_installed() {
    dpkg -l 2>/dev/null | grep -q "^ii  $1 "
}

wait_for_internet() {
    print_status "Checking internet connectivity..."
    local max_attempts=30
    local attempt=1
    
    while ! ping -c 1 -W 2 google.com >/dev/null 2>&1; do
        if [[ ${attempt} -ge ${max_attempts} ]]; then
            print_error "No internet connection after ${max_attempts} attempts"
            exit 1
        fi
        print_status "Waiting for internet... (attempt ${attempt}/${max_attempts})"
        sleep 2
        ((attempt++))
    done
    print_success "Internet connectivity confirmed"
}

#===============================================================================
# Function: detect_pi_model
# Description: Detect Raspberry Pi model by examining /proc/cpuinfo
# Parameters: None
# Returns: "pi5", "pi4", or "unknown"
#===============================================================================
detect_pi_model() {
    if grep -q "Raspberry Pi 5" /proc/cpuinfo 2>/dev/null; then
        echo "pi5"
    elif grep -q "Raspberry Pi 4" /proc/cpuinfo 2>/dev/null; then
        echo "pi4"
    else
        echo "unknown"
    fi
}

#===============================================================================
# Function: get_timezone
# Description: Detect system timezone
# Parameters: None
# Returns: Timezone string
#===============================================================================
get_timezone() {
    if [[ -L /etc/localtime ]]; then
        readlink /etc/localtime | sed 's|/usr/share/zoneinfo/||'
    elif command -v timedatectl >/dev/null 2>&1; then
        timedatectl show --property=Timezone --value
    else
        echo "UTC"
    fi
}

#===============================================================================
# Function: confirm_user_choices
# Description: Display user's configuration choices with visual indicators
#              and confirm before proceeding with setup
# Parameters: None
# Returns: None (exits if user doesn't confirm)
#===============================================================================
confirm_user_choices() {
    echo
    echo -e "${CYAN}=======================================${NC}"
    echo -e "${CYAN}     Configuration Summary${NC}"
    echo -e "${CYAN}=======================================${NC}"
    echo
    
    # Pi-hole configuration
    if answer_is_yes "${ENABLE_PIHOLE}"; then
        echo -e "${GREEN}✓${NC} Pi-hole ad blocking: ${GREEN}ENABLED${NC}"
        if [[ -n "${PIHOLE_PASSWORD}" ]]; then
            echo -e "  └─ Admin password: ${GREEN}SET${NC}"
        fi
    else
        echo -e "${RED}✗${NC} Pi-hole ad blocking: ${RED}DISABLED${NC}"
    fi
    
    # Internet speed monitoring
    if answer_is_yes "${ENABLE_MONITORING}"; then
        echo -e "${GREEN}✓${NC} Internet speed monitoring: ${GREEN}ENABLED${NC}"
        echo -e "  └─ Security services: Unbound, Suricata, ntopng, Alertmanager, ntfy"
    else
        echo -e "${RED}✗${NC} Internet speed monitoring: ${RED}DISABLED${NC}"
    fi
    
    # Shelly plug monitoring
    if answer_is_yes "${ENABLE_SHELLY}"; then
        echo -e "${GREEN}✓${NC} Shelly plug monitoring: ${GREEN}ENABLED${NC}"
    else
        echo -e "${RED}✗${NC} Shelly plug monitoring: ${RED}DISABLED${NC}"
    fi
    
    # AirGradient monitoring
    if answer_is_yes "${ENABLE_AIRGRADIENT}"; then
        echo -e "${GREEN}✓${NC} AirGradient monitoring: ${GREEN}ENABLED${NC}"
    else
        echo -e "${RED}✗${NC} AirGradient monitoring: ${RED}DISABLED${NC}"
    fi
    
    # Starlink monitoring
    if answer_is_yes "${ENABLE_STARLINK}"; then
        echo -e "${GREEN}✓${NC} Starlink monitoring: ${GREEN}ENABLED${NC}"
    else
        echo -e "${RED}✗${NC} Starlink monitoring: ${RED}DISABLED${NC}"
    fi
    
    echo
    echo -e "${CYAN}=======================================${NC}"
    echo
    
    # Confirmation prompt
    echo -e "${YELLOW}Please review your configuration above.${NC}"
    read -r -p "Is this configuration correct? (Y/n): " CONFIRM_CONFIG
    CONFIRM_CONFIG=${CONFIRM_CONFIG:-Y}
    
    if ! answer_is_yes "${CONFIRM_CONFIG}"; then
        echo -e "${RED}Configuration not confirmed.${NC}"
        echo -e "${YELLOW}Please run the setup script again to reconfigure.${NC}"
        echo
        log_info "User did not confirm configuration, exiting setup"
        exit 0
    fi
    
    echo -e "${GREEN}Configuration confirmed! Proceeding with setup...${NC}"
    echo
    log_info "User confirmed configuration, proceeding with setup"
}

# Installation functions
#===============================================================================
# Function: install_system_updates
# Description: Install system updates and prepare the system
# Parameters: None
# Returns: 0 on success, exits on failure
#===============================================================================
install_system_updates() {
    # shellcheck disable=SC2310
    if is_state_complete "SYSTEM_UPDATE"; then
        print_status "System updates already completed, skipping..."
        return 0
    fi
    
    print_step "Updating system packages"
    wait_for_internet
    
    sudo apt update
    sudo apt upgrade -y
    # Fail here, not at the end, if the upgrade left a boot image that cannot unlock the Pi
    # shellcheck disable=SC2310  # it says why
    ds_unlock_update_verify || exit 1
    
    set_state "SYSTEM_UPDATE"
    print_success "System updates completed"
}

#===============================================================================
# Function: install_core_packages
# Description: Install essential packages needed for the setup
# Parameters: None
# Returns: 0 on success, exits on failure
#===============================================================================
install_core_packages() {
    if is_state_complete "CORE_PACKAGES"; then
        print_status "Core packages already installed, skipping..."
        return 0
    fi
    
    print_step "Installing core packages"
    
    local packages=(
        "git"
        "curl"
        "wget"
        "dnsutils"
        "python3-pip"
        "net-tools"
        "vim"
        "unzip"
    )
    
    # Detect Pi model for specific tools
    local pi_model
    pi_model=$(detect_pi_model)
    
    # Add monitoring tools - more explicit for Pi5
    if [[ "${pi_model}" == "pi5" ]]; then
        print_status "Detected Raspberry Pi 5 - adding enhanced monitoring tools"
        packages+=("htop" "iotop")
    elif [[ "${pi_model}" == "pi4" ]]; then
        print_status "Detected Raspberry Pi 4 - adding standard monitoring tools"
        packages+=("htop")
    else
        print_status "Detected unknown Pi model - adding basic monitoring tools"
        packages+=("htop")
    fi
    
    for package in "${packages[@]}"; do
        # shellcheck disable=SC2310
        if package_installed "${package}"; then
            print_status "${package} already installed"
        else
            print_status "Installing ${package}..."
            sudo apt install -y "${package}"
        fi
    done
    
    # Install Rich for enhanced terminal output
    print_status "Installing Rich library for enhanced output..."
    if ! python3 -c "import rich" >/dev/null 2>&1; then
        if pip3 install rich >/dev/null 2>&1; then
            print_success "Rich library installed successfully"
        elif pip3 install --break-system-packages rich >/dev/null 2>&1; then
            print_success "Rich library installed successfully (--break-system-packages)"
        else
            print_warning "Rich library installation failed - using fallback formatting"
        fi
    else
        print_status "Rich library already installed"
    fi
    
    set_state "CORE_PACKAGES"
    print_success "Core packages installation completed"
}

#===============================================================================
# Function: install_fastfetch
# Description: Install or update Fastfetch system information tool
# Parameters: None
# Returns: 0 on success, continues on failure
#===============================================================================
install_fastfetch() {
    if is_state_complete "FASTFETCH_INSTALL"; then
        print_status "Fastfetch already installed, skipping..."
        return 0
    fi
    
    print_step "Installing/Updating Fastfetch"
    
    # Detect architecture (e.g., arm64, armhf, amd64)
    ARCH=$(dpkg --print-architecture)
    
    # Handle architecture mapping for GitHub releases
    case "${ARCH}" in
        "arm64") GITHUB_ARCH="aarch64" ;;
        "armhf") GITHUB_ARCH="armv7l" ;;
        *) GITHUB_ARCH="${ARCH}" ;;
    esac
    
    # Get latest version tag from GitHub API with timeout and error handling
    print_debug "Fetching latest Fastfetch version from GitHub..."
    if ! LATEST_VER=$(timeout 30 curl -s --fail --connect-timeout 10 \
        https://api.github.com/repos/fastfetch-cli/fastfetch/releases/latest \
        | grep -m1 '"tag_name":' | cut -d '"' -f4 | sed 's/^v//'); then
        print_warning "Failed to get latest Fastfetch version from GitHub API, skipping installation"
        log_warning "Fastfetch installation skipped due to API timeout or failure"
        set_state "FASTFETCH_INSTALL"
        return 0
    fi
    
    if [[ -z "${LATEST_VER}" ]]; then
        print_warning "Could not determine Fastfetch version, skipping installation"
        log_warning "Fastfetch installation skipped - empty version string"
        set_state "FASTFETCH_INSTALL"
        return 0
    fi
    
    # Get currently installed version (if any)
    if command -v fastfetch >/dev/null 2>&1; then
        CURRENT_VER=$(fastfetch --version 2>/dev/null | awk '{print $2}')
    else
        CURRENT_VER=""
    fi
    
    # Compare versions
    if [[ "${LATEST_VER}" == "${CURRENT_VER}" ]]; then
        print_success "✅ Fastfetch is already up to date (version ${CURRENT_VER})"
        set_state "FASTFETCH_INSTALL"
        return 0
    fi
    
    print_status "⬇️ Installing Fastfetch ${LATEST_VER} (current: ${CURRENT_VER:-none})..."
    
    # Get download URL for correct architecture with timeout and error handling
    print_debug "Fetching download URL for architecture: ${ARCH} (GitHub: ${GITHUB_ARCH})"
    if ! URL=$(timeout 30 curl -s --fail --connect-timeout 10 \
        https://api.github.com/repos/fastfetch-cli/fastfetch/releases/latest \
        | grep "browser_download_url.*linux-${GITHUB_ARCH}.deb" \
        | cut -d '"' -f 4); then
        print_warning "Failed to get Fastfetch download URL, trying fallback with original arch..."
        if ! URL=$(timeout 30 curl -s --fail --connect-timeout 10 \
            https://api.github.com/repos/fastfetch-cli/fastfetch/releases/latest \
            | grep "browser_download_url.*linux-${ARCH}.deb" \
            | cut -d '"' -f 4); then
            print_warning "Failed to get Fastfetch download URL, skipping installation"
            log_warning "Fastfetch installation skipped - could not find download URL"
            set_state "FASTFETCH_INSTALL"
            return 0
        fi
    fi
    
    if [[ -z "${URL}" ]]; then
        print_warning "No suitable Fastfetch package found for architecture ${ARCH}, skipping installation"
        log_warning "Fastfetch installation skipped - no package for architecture ${ARCH}"
        set_state "FASTFETCH_INSTALL"
        return 0
    fi
    
    print_debug "Download URL: ${URL}"
    
    # Download to a temp file with timeout and error handling
    # apt only accepts local packages whose name ends in .deb
    TMP_DEB=$(mktemp --suffix=.deb)
    chmod 644 "${TMP_DEB}"
    if ! timeout 300 wget --connect-timeout=10 --read-timeout=30 -qO "${TMP_DEB}" "${URL}"; then
        print_warning "Failed to download Fastfetch package, skipping installation"
        log_warning "Fastfetch installation skipped - download failed"
        rm -f "${TMP_DEB}"
        set_state "FASTFETCH_INSTALL"
        return 0
    fi
    
    # Verify the downloaded file is not empty
    if [[ ! -s "${TMP_DEB}" ]]; then
        print_warning "Downloaded Fastfetch package is empty, skipping installation"
        log_warning "Fastfetch installation skipped - empty download file"
        rm -f "${TMP_DEB}"
        set_state "FASTFETCH_INSTALL"
        return 0
    fi
    
    # Install and clean up
    if sudo apt install -y "${TMP_DEB}"; then
        print_success "✅ Fastfetch ${LATEST_VER} installed successfully"
        log_info "Fastfetch ${LATEST_VER} installed successfully"
    else
        print_warning "Failed to install Fastfetch package, continuing anyway"
        log_warning "Fastfetch installation failed during apt install"
    fi
    
    rm -f "${TMP_DEB}"
    set_state "FASTFETCH_INSTALL"
    return 0
}

install_docker() {
    if is_state_complete "DOCKER_INSTALL"; then
        print_status "Docker already installed, skipping..."
        return 0
    fi
    
    print_step "Installing Docker"
    print_debug "Checking if Docker is already installed..."
    
    if ! command_exists docker; then
        print_status "Downloading and installing Docker..."
        print_debug "Downloading Docker installation script from get.docker.com"
        curl -fsSL https://get.docker.com -o get-docker.sh
        print_debug "Running Docker installation script"
        sudo sh get-docker.sh
        rm get-docker.sh
        
        print_status "Adding user to docker group..."
        print_debug "Adding user ${USER} to docker group"
        sudo usermod -aG docker "${USER}"
        
        print_status "Starting Docker service..."
        print_debug "Enabling and starting Docker systemd service"
        sudo systemctl enable docker
        sudo systemctl start docker
    else
        print_status "Docker already installed"
        local docker_path
        docker_path=$(command -v docker || true)
        print_debug "Docker command found at: ${docker_path}"
        
        # Ensure user is in docker group even if Docker was already installed
        local user_in_docker_group=false
        if groups "${USER}" | grep -q docker; then
            user_in_docker_group=true
        fi
        
        if [[ "${user_in_docker_group}" == false ]]; then
            print_status "Adding user to docker group..."
            sudo usermod -aG docker "${USER}"
        fi
    fi
    
    # Install Docker Compose plugin
    if ! docker compose version >/dev/null 2>&1; then
        print_status "Installing Docker Compose plugin..."
        print_debug "Installing docker-compose-plugin via apt"
        sudo apt install -y docker-compose-plugin
    else
        print_debug "Docker Compose already available"
    fi
    
    set_state "DOCKER_INSTALL"
    print_success "Docker installation completed"
}

verify_docker() {
    if is_state_complete "DOCKER_VERIFY"; then
        print_status "Docker verification already completed, skipping..."
        return 0
    fi
    
    print_step "Verifying Docker installation"
    print_debug "Checking Docker daemon status..."
    
    # Check if Docker daemon is running
    if ! sudo systemctl is-active --quiet docker; then
        print_error "Docker daemon is not running"
        print_debug "Attempting to start Docker service..."
        sudo systemctl start docker
        sleep 2
        if ! sudo systemctl is-active --quiet docker; then
            return 1
        fi
    fi
    
    print_debug "Docker daemon is running"
    
    # Test Docker access - use sudo for verification as group may not be active yet
    print_debug "Testing Docker access..."
    if ! sudo docker ps >/dev/null 2>&1; then
        print_error "Cannot access Docker even with sudo"
        return 1
    fi
    
    # Check if user needs to re-login for group membership
    if ! docker ps >/dev/null 2>&1; then
        print_warning "Docker group membership not active - will be available after reboot"
        print_debug "User will need to logout/login or reboot for docker group to take effect"
    else
        print_debug "Docker access working without sudo"
    fi

    # Test Docker Compose
    print_debug "Testing Docker Compose functionality..."
    if ! docker compose version >/dev/null 2>&1 && ! sudo docker compose version >/dev/null 2>&1; then
        print_error "Docker Compose not working"
        print_debug "Docker Compose version check failed"
        return 1
    fi
    
    print_debug "Docker Compose is working"
    set_state "DOCKER_VERIFY"
    print_success "Docker verification completed"
    return 0
}

#===============================================================================
# Function: configure_docker_log_defaults
# Description: The daemon-wide default log limits (json-file, 10m x 3) go into
#              /etc/docker/daemon.json, so containers that are not part of a
#              compose file (the Fing agent) get capped logs whenever they are
#              recreated. The keys are merged into the file, never overwritten,
#              and Docker is not restarted: the default applies at the next
#              daemon start, and running containers keep their configuration
#              until they are recreated. Not guarded by the state: it only adds
#              what is missing (see lib/system_hardening.sh).
# Parameters: None
# Returns: 0 (a problem is a warning; setup carries on)
#===============================================================================
configure_docker_log_defaults() {
    if [[ "${DRY_RUN}" == "1" ]]; then
        echo "[DRY-RUN] Would merge the default log limits into /etc/docker/daemon.json (no Docker restart)"
        return 0
    fi
    # shellcheck disable=SC2310  # a failure is reported, not fatal
    ds_sys_docker_defaults_merge || print_warning "Could not merge the Docker log defaults into /etc/docker/daemon.json - see above"
    return 0
}

install_ansible() {
    if is_state_complete "ANSIBLE_INSTALL"; then
        print_status "Ansible already installed, skipping..."
        return 0
    fi
    
    print_step "Installing Ansible"
    
    # Always use virtual environment to avoid dependency conflicts
    print_status "Installing Ansible via virtual environment to avoid dependency conflicts..."
    
    # Remove any existing system Ansible packages that might conflict
    if dpkg -l | grep -q "^ii.*ansible"; then
        print_status "Removing conflicting system Ansible packages..."
        sudo apt remove -y ansible ansible-core 2>/dev/null || true
    fi
    
    # Remove any existing symlinks that might point to non-existent paths
    print_status "Cleaning up any existing Ansible symlinks..."
    sudo rm -f /usr/local/bin/ansible /usr/local/bin/ansible-playbook /usr/local/bin/ansible-galaxy
    
    # Install python3-venv if not present
    local python3_venv_installed=false
    if package_installed python3-venv; then
        python3_venv_installed=true
    fi
    
    if [[ "${python3_venv_installed}" == false ]]; then
        sudo apt-get update
        sudo apt-get install -y python3-venv python3-full python3-pip
    fi
    
    # Create a virtual environment for Ansible
    local venv_dir="${HOME}/.local/venv-ansible"
    # shellcheck disable=SC2154  # DS_ANSIBLE_VERSION is defined in lib/stack_versions.sh
    local installed_ansible="" ansible_decision="" target_ansible_version="${DS_ANSIBLE_VERSION}"
    installed_ansible=$(ds_ansible_installed_version "${venv_dir}" || true)
    ansible_decision=$(ds_ansible_floor_decision "${installed_ansible}")
    # B-050: DS_ANSIBLE_VERSION is a floor, not an exact pin. A healthy venv
    # at or above it is kept; setup must not delete and downgrade a newer
    # Ansible just because the floor has not been bumped yet.
    if [[ "${ansible_decision}" == "equal" || "${ansible_decision}" == "newer" ]] && \
       [[ -x "${venv_dir}/bin/ansible" && -x "${venv_dir}/bin/ansible-playbook" && -x "${venv_dir}/bin/ansible-galaxy" ]] && \
       "${venv_dir}/bin/ansible" --version >/dev/null 2>&1; then
        if [[ "${ansible_decision}" == "newer" ]]; then
            print_warning "Ansible ${installed_ansible} is newer than the floor ${DS_ANSIBLE_VERSION} - keeping it, not downgrading"
        else
            print_status "Ansible ${installed_ansible} already meets the floor ${DS_ANSIBLE_VERSION} - keeping the existing virtual environment"
        fi
        sudo ln -sf "${venv_dir}/bin/ansible" /usr/local/bin/ansible
        sudo ln -sf "${venv_dir}/bin/ansible-playbook" /usr/local/bin/ansible-playbook
        sudo ln -sf "${venv_dir}/bin/ansible-galaxy" /usr/local/bin/ansible-galaxy
        local kept_resolvelib_version
        kept_resolvelib_version=$("${venv_dir}/bin/python" -c "import resolvelib; print(resolvelib.__version__)" 2>/dev/null || echo "unknown")
        print_status "Virtual environment resolvelib version: ${kept_resolvelib_version}"
        set_state "ANSIBLE_INSTALL"
        print_success "Ansible installation completed (kept ${installed_ansible})"
        return 0
    fi
    if [[ "${ansible_decision}" == "newer" ]]; then
        # Newer but broken: rebuild at the installed version, not the floor.
        target_ansible_version="${installed_ansible}"
        print_warning "Ansible ${installed_ansible} is newer than the floor ${DS_ANSIBLE_VERSION} but its venv is not healthy - rebuilding at ${installed_ansible}, not downgrading"
    elif [[ "${ansible_decision}" == "unknown" && -n "${installed_ansible}" ]]; then
        print_error "Ansible version '${installed_ansible}' cannot be compared with the floor ${DS_ANSIBLE_VERSION} - refusing to replace it and risk a downgrade"
        return 1
    fi
    if [[ -d "${venv_dir}" ]]; then
        print_status "Removing existing virtual environment..."
        rm -rf "${venv_dir}"
    fi
    
    print_status "Creating virtual environment for Ansible..."
    python3 -m venv "${venv_dir}"
    
    # Upgrade pip and install Ansible with specific resolvelib version
    print_status "Installing Ansible with compatible dependencies..."
    "${venv_dir}/bin/pip" install --upgrade pip
    "${venv_dir}/bin/pip" install "resolvelib>=0.5.3,<1.1.0"
    "${venv_dir}/bin/pip" install "ansible==${target_ansible_version}"
    
    # Create symlinks to make ansible commands available
    print_status "Creating symlinks for Ansible commands..."
    sudo ln -sf "${venv_dir}/bin/ansible" /usr/local/bin/ansible
    sudo ln -sf "${venv_dir}/bin/ansible-playbook" /usr/local/bin/ansible-playbook
    sudo ln -sf "${venv_dir}/bin/ansible-galaxy" /usr/local/bin/ansible-galaxy
    
    print_status "Ansible installed in virtual environment with compatible dependencies"
    
    # Verify the installation works
    if ! "${venv_dir}/bin/ansible" --version >/dev/null 2>&1; then
        print_error "Ansible installation verification failed"
        return 1
    fi
    
    if ! "${venv_dir}/bin/ansible-galaxy" --version >/dev/null 2>&1; then
        print_error "Ansible Galaxy installation verification failed"
        return 1
    fi
    
    # Test resolvelib version is correct
    local resolvelib_version
    resolvelib_version=$("${venv_dir}/bin/python" -c "import resolvelib; print(resolvelib.__version__)" 2>/dev/null || echo "unknown")
    print_status "Virtual environment resolvelib version: ${resolvelib_version}"
    
    print_status "Ansible installation verified successfully"
    
    set_state "ANSIBLE_INSTALL"
    print_success "Ansible installation completed"
}

verify_ansible() {
    if is_state_complete "ANSIBLE_VERIFY"; then
        print_status "Ansible verification already completed, skipping..."
        return 0
    fi
    
    print_step "Verifying Ansible installation"
    
    # Check virtual environment installation
    local venv_dir="${HOME}/.local/venv-ansible"
    if [[ ! -d "${venv_dir}" ]]; then
        print_error "Ansible virtual environment not found"
        return 1
    fi
    
    # Test virtual environment Ansible commands directly
    if ! "${venv_dir}/bin/ansible" --version >/dev/null 2>&1; then
        print_error "Virtual environment Ansible not working"
        return 1
    fi
    
    if ! "${venv_dir}/bin/ansible-playbook" --version >/dev/null 2>&1; then
        print_error "Virtual environment ansible-playbook not working"
        return 1
    fi
    
    if ! "${venv_dir}/bin/ansible-galaxy" --version >/dev/null 2>&1; then
        print_error "Virtual environment ansible-galaxy not working"
        return 1
    fi
    
    # Verify resolvelib version in virtual environment
    local resolvelib_version
    resolvelib_version=$("${venv_dir}/bin/python" -c "import resolvelib; print(resolvelib.__version__)" 2>/dev/null || echo "unknown")
    print_status "Virtual environment resolvelib version: ${resolvelib_version}"
    
    # Check that resolvelib version is compatible
    if [[ "${resolvelib_version}" == "unknown" ]]; then
        print_error "Could not determine resolvelib version in virtual environment"
        return 1
    fi
    
    # Test symlinks work
    if ! /usr/local/bin/ansible --version >/dev/null 2>&1; then
        print_error "Ansible symlink not working"
        return 1
    fi
    
    if ! /usr/local/bin/ansible-galaxy --version >/dev/null 2>&1; then
        print_error "Ansible Galaxy symlink not working"
        return 1
    fi
    
    print_success "Virtual environment Ansible installation verified"
    
    set_state "ANSIBLE_VERIFY"
    print_success "Ansible verification completed"
    return 0
}

apply_pi5_optimizations() {
    if is_state_complete "PI5_OPTIMIZATIONS"; then
        print_status "Pi 5 optimizations already applied, skipping..."
        return 0
    fi

    local pi_model
    pi_model=$(detect_pi_model)

    # Allow dry-run mode
    local SUDO="sudo"
    if [[ "${DRY_RUN}" == "1" ]]; then
        SUDO="echo [DRY-RUN] sudo"
        print_status "Running in DRY-RUN mode — no changes will be made"
    fi

    if [[ "${pi_model}" == "pi5" ]]; then
        print_step "Applying Raspberry Pi 5 optimizations"

        # Create timestamped backups
        local backup_timestamp
        backup_timestamp=$(date +%Y%m%d_%H%M%S)

        print_status "Creating backup of boot configuration files..."
        if [[ -f /boot/firmware/cmdline.txt ]]; then
            ${SUDO} cp /boot/firmware/cmdline.txt "/boot/firmware/cmdline.txt.backup.${backup_timestamp}"
            print_status "Backed up cmdline.txt to cmdline.txt.backup.${backup_timestamp}"
        elif [[ -f /boot/cmdline.txt ]]; then
            # Fallback for older Raspberry Pi OS versions
            ${SUDO} cp /boot/cmdline.txt "/boot/cmdline.txt.backup.${backup_timestamp}"
            print_status "Backed up cmdline.txt to cmdline.txt.backup.${backup_timestamp}"
        fi
        
        if [[ -f /boot/firmware/config.txt ]]; then
            ${SUDO} cp /boot/firmware/config.txt "/boot/firmware/config.txt.backup.${backup_timestamp}"
            print_status "Backed up config.txt to config.txt.backup.${backup_timestamp}"
        elif [[ -f /boot/config.txt ]]; then
            # Fallback for older Raspberry Pi OS versions
            ${SUDO} cp /boot/config.txt "/boot/config.txt.backup.${backup_timestamp}"
            print_status "Backed up config.txt to config.txt.backup.${backup_timestamp}"
        fi

        # Determine boot config location
        local BOOT_DIR="/boot/firmware"
        [[ ! -d "${BOOT_DIR}" ]] && BOOT_DIR="/boot"

        # Enable memory cgroups
        print_status "Configuring memory cgroups..."
        if [[ -f "${BOOT_DIR}/cmdline.txt" ]]; then
            if ! grep -q "cgroup_memory=1 cgroup_enable=memory" "${BOOT_DIR}/cmdline.txt"; then
                ${SUDO} sed -i 's/[[:space:]]*$//; s/$/ cgroup_memory=1 cgroup_enable=memory/' "${BOOT_DIR}/cmdline.txt"
                print_status "Memory cgroups enabled in cmdline.txt"
            else
                print_status "Memory cgroups already enabled in cmdline.txt"
            fi
        fi

        # Set GPU memory split with enhanced logic
        print_status "Setting GPU memory split for headless operation..."
        if [[ -f "${BOOT_DIR}/config.txt" ]]; then
            if ! grep -q "^gpu_mem=" "${BOOT_DIR}/config.txt"; then
                echo "gpu_mem=16" | ${SUDO} tee -a "${BOOT_DIR}/config.txt" >/dev/null
                print_status "GPU memory optimized for headless operation"
            elif ! grep -q "^gpu_mem=16$" "${BOOT_DIR}/config.txt"; then
                ${SUDO} sed -i 's/^gpu_mem=.*/gpu_mem=16/' "${BOOT_DIR}/config.txt"
                print_status "GPU memory setting updated to 16MB"
            else
                print_status "GPU memory already optimized in config.txt"
            fi
        fi

        # Set boot target to CLI mode if systemctl is available
        if command -v systemctl >/dev/null 2>&1; then
            print_status "Setting boot target to CLI (headless mode)..."
            local current_target
            current_target=$(systemctl get-default)
            
            # Store previous target for removal script (a preview records nothing, see set_state)
            if [[ "${current_target}" != "multi-user.target" ]]; then
                record_state_fact "PI5_PREV_TARGET" "${current_target}"
                ${SUDO} systemctl set-default multi-user.target
                print_status "Boot target set to CLI mode (multi-user.target)"
                print_status "Previous target (${current_target}) stored for restoration"
            else
                print_status "Boot target already set to CLI mode"
            fi
        fi

        set_state "PI5_OPTIMIZATIONS"
        print_success "Pi 5 optimizations applied (backups created with timestamp: ${backup_timestamp})"
        print_status "Reboot required for changes to take effect"
        return 0
    else
        print_status "Not a Pi 5, skipping optimizations"
        set_state "PI5_OPTIMIZATIONS"
        return 0
    fi
}

#===============================================================================
# Function: rpi_connect_pkg_installed
# Description: True when dpkg lists the package as installed ("rpi-connect"
#              does not match "rpi-connect-lite")
# Parameters: $1 - package name
#===============================================================================
rpi_connect_pkg_installed() {
    local status
    # shellcheck disable=SC2016  # ${Status} is dpkg-query's own placeholder
    status="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" || return 1
    [[ "${status}" == "install ok installed" ]]
}

#===============================================================================
# Function: rpi_connect_opted_in
# Description: True only when the user explicitly asked for Raspberry Pi
#              Connect: DS_ENABLE_RPI_CONNECT=yes (y, 1, true), or a "y" at the
#              prompt. DS_ENABLE_RPI_CONNECT=no skips the prompt. The prompt
#              defaults to no and only appears on a terminal, so an unattended
#              run can never opt in by accident.
# Parameters: None
#===============================================================================
rpi_connect_opted_in() {
    local choice="${DS_ENABLE_RPI_CONNECT:-}" answer=""
    case "${choice,,}" in
        yes|y|1|true) return 0 ;;
        no|n|0|false) return 1 ;;
        *) ;;
    esac
    if [[ -t 0 && "${DRY_RUN}" != "1" ]]; then
        echo -e "${CYAN}Raspberry Pi Connect gives you remote access to this Pi through Raspberry Pi's cloud.${NC}"
        echo -e "${CYAN}It is off unless you say yes; nothing here needs it.${NC}"
        read -r -p "Install and enable Raspberry Pi Connect? (y/N): " answer || answer=""
        answer_is_yes "${answer}"
        return
    fi
    return 1
}

#===============================================================================
# Function: configure_rpi_connect_for_console
# Description: Raspberry Pi Connect is opt-in and off by default. It is a remote
#              access path into the Pi through a cloud service, and a fresh
#              install should not grow one that nobody watches. Without an
#              explicit yes nothing is installed or enabled, and whatever is
#              there is left as it is (the audit reports its state).
#              With a yes (see rpi_connect_opted_in) it swaps rpi-connect for
#              rpi-connect-lite, as this step always did.
#              What was installed before is recorded in the state file, so that
#              remove.sh can restore it.
# Parameters: None
# Returns: 0 on success, exits on failure
#===============================================================================
configure_rpi_connect_for_console() {
    if is_state_complete "RPI_CONNECT_CONSOLE"; then
        print_status "Raspberry Pi Connect step already completed, skipping..."
        return 0
    fi

    print_step "Raspberry Pi Connect (optional, off unless you ask for it)"

    # Allow dry-run mode
    local SUDO="sudo"
    if [[ "${DRY_RUN}" == "1" ]]; then
        SUDO="echo [DRY-RUN] sudo"
        print_status "Running in DRY-RUN mode — no changes will be made"
    fi

    # Store the original rpi-connect status for restoration
    local full_before="false" lite_before="false" opt_in_before
    # shellcheck disable=SC2310  # a failed check means "not installed"
    if rpi_connect_pkg_installed rpi-connect; then
        full_before="true"
        print_status "Detected original rpi-connect installation - status stored for restoration"
    fi
    # shellcheck disable=SC2310  # a failed check means "not installed"
    if rpi_connect_pkg_installed rpi-connect-lite; then
        lite_before="true"
    fi
    # What was installed before is recorded once, by the first run: a run that resumes after an
    # interruption sees what the first one changed (rpi-connect swapped for rpi-connect-lite)
    record_state_fact_once "RPI_CONNECT_ORIGINALLY_INSTALLED" "${full_before}"
    record_state_fact_once "RPI_CONNECT_LITE_ORIGINALLY_INSTALLED" "${lite_before}"

    # shellcheck disable=SC2310  # the answer decides the branch
    if ! rpi_connect_opted_in; then
        # A yes that an interrupted run already acted on stays recorded: the packages were swapped,
        # and remove.sh must still put them back
        opt_in_before="$(state_fact RPI_CONNECT_OPT_IN)"
        if [[ "${opt_in_before}" == "true" ]]; then
            print_status "An earlier run of this step set Connect up as you asked; that stays recorded for remove.sh"
        else
            record_state_fact "RPI_CONNECT_OPT_IN" "false"
        fi
        print_status "Raspberry Pi Connect is off: this setup does not install or enable it"
        print_status "To opt in, set DS_ENABLE_RPI_CONNECT=yes before this step runs (a Pi that has finished setup: sudo apt install rpi-connect-lite)"
        if [[ "${full_before}" == "true" || "${lite_before}" == "true" ]]; then
            if pgrep -x rpi-connectd >/dev/null 2>&1; then
                print_warning "Raspberry Pi Connect is installed and its daemon is running - a way in from outside your network. Setup leaves it as it is."
                print_status "Turn it off with: rpi-connect off   (pi-audit.sh reports its state)"
            else
                print_status "Raspberry Pi Connect is installed but not running; setup leaves it as it is"
            fi
        fi
        set_state "RPI_CONNECT_CONSOLE"
        return 0
    fi
    record_state_fact "RPI_CONNECT_OPT_IN" "true"
    print_status "Raspberry Pi Connect was requested - setting it up for console-only operation"

    # Check if rpi-connect is installed
    if [[ "${full_before}" == "true" ]]; then
        print_status "Found rpi-connect package installed, removing..."
        if ${SUDO} apt remove -y rpi-connect; then
            print_success "Successfully removed rpi-connect package"
        else
            print_warning "Failed to remove rpi-connect package, continuing..."
        fi
    else
        print_status "rpi-connect package not found, no removal needed"
    fi

    # Check if rpi-connect-lite is available and install it
    if [[ "${lite_before}" == "true" ]]; then
        print_status "rpi-connect-lite already installed"
    else
        print_status "Installing rpi-connect-lite for console-only remote access..."
        if ${SUDO} apt update >/dev/null 2>&1; then
            if ${SUDO} apt install -y rpi-connect-lite; then
                print_success "Successfully installed rpi-connect-lite"
                print_status "rpi-connect-lite provides remote access optimized for console environments"
            else
                # Check if package exists in repositories
                if apt search rpi-connect-lite 2>/dev/null | grep -q "rpi-connect-lite"; then
                    print_warning "rpi-connect-lite package found but installation failed"
                else
                    print_warning "rpi-connect-lite package not available in current repositories"
                    print_status "This may be normal if using an older Raspberry Pi OS version"
                fi
            fi
        else
            print_warning "Failed to update package lists"
        fi
    fi

    # Ensure rpi-connect service is stopped and disabled if it still exists
    if systemctl list-unit-files | grep -q "rpi-connect\.service"; then
        print_status "Ensuring rpi-connect service is disabled..."
        ${SUDO} systemctl stop rpi-connect.service 2>/dev/null || true
        ${SUDO} systemctl disable rpi-connect.service 2>/dev/null || true
        print_status "rpi-connect service stopped and disabled"
    fi

    # Enable rpi-connect-lite service if it exists
    if systemctl list-unit-files | grep -q "rpi-connect-lite\.service"; then
        print_status "Enabling rpi-connect-lite service..."
        if ${SUDO} systemctl enable rpi-connect-lite.service; then
            print_success "rpi-connect-lite service enabled"
            # Don't start it immediately as it may require reboot or specific configuration
            print_status "Service will start automatically on next boot"
        else
            print_warning "Failed to enable rpi-connect-lite service"
        fi
    elif command -v rpi-connect >/dev/null 2>&1; then
        # If rpi-connect-lite binary exists but no systemd service, provide guidance
        print_status "rpi-connect-lite binary found but no systemd service detected"
        print_status "You may need to configure it manually or it may start automatically"
    fi

    print_status "To link this Pi to your Raspberry Pi account, log in as ${USER} and run: rpi-connect on, then rpi-connect signin"
    print_status "Turn it off again with: rpi-connect off (pi-audit.sh reports whether it is running)"
    set_state "RPI_CONNECT_CONSOLE"
    print_success "Raspberry Pi Connect set up, as you asked"
    
    return 0
}

change_hostname() {
    if is_state_complete "HOSTNAME_CHANGE"; then
        print_status "Hostname already changed, skipping..."
        return 0
    fi
    
    print_step "Changing hostname to ${DS_NEW_HOSTNAME}"
    
    local current_hostname
    current_hostname=$(hostname)
    if [[ "${current_hostname}" != "${DS_NEW_HOSTNAME}" ]]; then
        print_status "Changing hostname from ${current_hostname} to ${DS_NEW_HOSTNAME}..."
        
        if command -v hostnamectl >/dev/null 2>&1; then
            sudo hostnamectl set-hostname "${DS_NEW_HOSTNAME}"
        else
            # Fallback for systems without hostnamectl
            echo "${DS_NEW_HOSTNAME}" | sudo tee /etc/hostname >/dev/null
            sudo hostname "${DS_NEW_HOSTNAME}"
        fi
        
        print_status "Updating /etc/hosts file..."
        sudo sed -i "s/${current_hostname}/${DS_NEW_HOSTNAME}/g" /etc/hosts
        
        # Ensure localhost entries exist
        if ! grep -q "127.0.1.1.*${DS_NEW_HOSTNAME}" /etc/hosts; then
            echo "127.0.1.1    ${DS_NEW_HOSTNAME}" | sudo tee -a /etc/hosts >/dev/null
        fi
        
        set_state "HOSTNAME_CHANGE"
        print_success "Hostname changed to ${DS_NEW_HOSTNAME}"
        return 0
    else
        print_status "Hostname already set to ${DS_NEW_HOSTNAME}"
        set_state "HOSTNAME_CHANGE"
        return 0
    fi
}

check_reboot_required() {
    local current_state
    current_state=$(get_current_state)
    
    # Check if we need to reboot for various reasons
    local reboot_needed=false
    local reboot_reasons=()
    
    # Check if Docker group membership requires reboot
    if [[ "${current_state}" == "DOCKER_VERIFY" ]] && ! timeout 5 docker ps >/dev/null 2>&1; then
        reboot_needed=true
        reboot_reasons+=("Docker group membership activation")
    fi
    
    # Check Pi 5 boot settings against the command line of the running kernel,
    # regardless of which later setup step last updated the state.
    local pi_model boot_dir proc_cmdline
    pi_model=$(detect_pi_model)
    boot_dir="${DS_BOOT_DIR:-/boot/firmware}"
    [[ -f "${boot_dir}/cmdline.txt" ]] || boot_dir="/boot"
    proc_cmdline="${DS_PROC_CMDLINE_FILE:-/proc/cmdline}"
    if [[ "${pi_model}" == "pi5" ]] &&
        grep -q "cgroup_memory=1" "${boot_dir}/cmdline.txt" 2>/dev/null &&
        ! grep -q "cgroup" "${proc_cmdline}" 2>/dev/null; then
        reboot_needed=true
        reboot_reasons+=("Pi 5 memory cgroups activation")
    fi
    
    # Check if hostname change requires reboot
    if command -v hostnamectl >/dev/null 2>&1; then
        local current_hostname
        local static_hostname
        current_hostname=$(hostname)
        static_hostname=$(hostnamectl --static 2>/dev/null || echo "")
        if [[ -n "${static_hostname}" && "${current_hostname}" != "${static_hostname}" ]]; then
            reboot_needed=true
            reboot_reasons+=("Hostname change activation")
        fi
    fi
    
    if [[ "${reboot_needed}" == true ]]; then
        print_warning "Reboot required for: ${reboot_reasons[*]}"
        return 0
    else
        return 1
    fi
}

perform_reboot() {
    if [[ "${DRY_RUN}" == "1" ]]; then
        echo "[DRY-RUN] Would reboot now; setup resumes where it stopped (a preview never reboots)"
        return 0
    fi
    print_step "Performing mandatory reboot"
    show_prominent_reboot_message
    
    sleep 10
    safe_reboot
}

# Function to display a prominent reboot instruction message
show_prominent_reboot_message() {
    # shellcheck disable=SC2310
    if use_rich_if_available; then
        # Create a custom reboot panel with Rich
        python3 -c "
from rich.console import Console
from rich.panel import Panel
from rich.text import Text
from rich.align import Align
from rich import box

console = Console()

reboot_text = Text()
reboot_text.append('🚨  REBOOT REQUIRED  🚨\n\n', style='bold red')
reboot_text.append('The system needs to reboot to activate changes. This is NORMAL behavior.\n\n', style='white')
reboot_text.append('📋 WHAT TO DO AFTER REBOOT:\n\n', style='bold cyan')
reboot_text.append('Option 1 - If running from HOST machine:\n', style='bold yellow')
reboot_text.append('  1. Wait for Pi to reboot completely (~30-60 seconds)\n', style='white')
reboot_text.append('  2. Run: ./connect_to_pi.sh\n', style='green')
reboot_text.append('  3. Run: ./setup.sh\n\n', style='green')
reboot_text.append('Option 2 - If already on the Pi:\n', style='bold yellow')
reboot_text.append('  1. After reboot, simply run: ./setup.sh\n\n', style='green')
reboot_text.append('✅ Setup will automatically resume where it left off!', style='bold green')

panel = Panel(
    Align.center(reboot_text),
    box=box.DOUBLE,
    border_style='red',
    padding=(1, 2),
    width=82
)
console.print(panel)
"
    else
        # Fallback to basic colored output
        echo
        echo -e "${RED}══════════════════════════════════════════════════════════════════════════════"
        echo -e "                            🚨  REBOOT REQUIRED  🚨                           "
        echo -e ""
        echo -e "  The system needs to reboot to activate changes. This is NORMAL behavior.   "
        echo -e ""
        echo -e "  📋 WHAT TO DO AFTER REBOOT:                                                "
        echo -e ""
        echo -e "  Option 1 - If running from HOST machine:                                   "
        echo -e "    1. Wait for Pi to reboot completely (~30-60 seconds)                     "
        echo -e "    2. Run: ./connect_to_pi.sh                                               "
        echo -e "    3. Run: ./setup.sh                                                       "
        echo -e ""
        echo -e "  Option 2 - If already on the Pi:                                           "
        echo -e "    1. After reboot, simply run: ./setup.sh                                  "
        echo -e ""
        echo -e "  ✅ Setup will automatically resume where it left off!                      "
        echo -e ""
        echo -e "══════════════════════════════════════════════════════════════════════════════${NC}"
    fi
    echo
    print_warning "System will reboot in 10 seconds..."
}

clone_internet_pi() {
    if is_state_complete "INTERNET_PI_CLONE"; then
        print_status "Internet-pi repository already cloned, skipping..."
        return 0
    fi
    
    print_step "Cloning internet-pi repository"
    
    local repo_dir="${DS_INTERNET_PI_DIR}"
    
    if [[ ! -d "${repo_dir}" ]]; then
        print_status "Creating Repo directory..."
        mkdir -p "${DS_REPO_BASE}"
        
        print_status "Cloning geerlingguy/internet-pi..."
        git clone "${DS_INTERNET_PI_URL}" "${repo_dir}"
    else
        print_status "Repository already exists, updating..."
        cd "${repo_dir}" || exit 1
        git pull
    fi
    
    set_state "INTERNET_PI_CLONE"
    print_success "Internet-pi repository ready"
}

install_ansible_collections() {
    if is_state_complete "ANSIBLE_COLLECTIONS"; then
        print_status "Ansible collections already installed, skipping..."
        return 0
    fi
    
    print_step "Installing Ansible collections"
    
    local repo_dir="${DS_INTERNET_PI_DIR}"
    
    if [[ -f "${repo_dir}/requirements.yml" ]]; then
        print_status "Installing Ansible collections from requirements.yml..."
        cd "${repo_dir}" || exit 1
        
        # Use virtual environment ansible-galaxy if it exists
        local venv_dir="${HOME}/.local/venv-ansible"
        if [[ -f "${venv_dir}/bin/ansible-galaxy" ]]; then
            print_status "Using virtual environment ansible-galaxy..."
            "${venv_dir}/bin/ansible-galaxy" install -r requirements.yml
        else
            # Fallback to system ansible-galaxy
            export PATH="${HOME}/.local/bin:${PATH}"
            ansible-galaxy install -r requirements.yml
        fi
    else
        print_warning "requirements.yml not found, skipping collection installation"
    fi
    
    set_state "ANSIBLE_COLLECTIONS"
    print_success "Ansible collections installation completed"
}

# Function to securely handle passwords
#===============================================================================
# Function: secure_password_input
# Description: Securely read password with confirmation
# Parameters:
#   $1 - Prompt message
# Returns: Sets SECURE_PASSWORD variable
#===============================================================================
secure_password_input() {
    local prompt="${1}"
    local password=""
    local password_confirm=""
    
    while true; do
        read -r -s -p "${prompt}: " password
        echo
        
        if [[ -z "${password}" ]]; then
            SECURE_PASSWORD=""
            return 0
        fi
        
        read -r -s -p "Confirm password: " password_confirm
        echo
        
        if [[ "${password}" != "${password_confirm}" ]]; then
            echo -e "${RED}Passwords do not match. Please try again.${NC}"
        elif ! ds_password_is_valid "${password}"; then
            echo -e "${RED}Passwords cannot contain a single quote ('). Please try again.${NC}"
        else
            SECURE_PASSWORD="${password}"
            return 0
        fi
    done
}

#===============================================================================
# Function: collect_grafana_password
# Description: Ask for Grafana's admin password (blank = random). It is only
#              needed for Grafana's first start; afterwards Grafana keeps a
#              hashed copy and the plain-text copies are deleted.
# Sets: GRAFANA_ADMIN_PASSWORD
#===============================================================================
collect_grafana_password() {
    echo "Enter a Grafana admin password (leave blank for random)."
    echo "Use a different password from Pi-hole. It is only kept on disk until Grafana's first start."
    while true; do
        secure_password_input "Grafana password"
        # internet-pi writes it into a Docker env file, where Compose would
        # treat a "$" as the start of a variable and mangle the password
        if [[ "${SECURE_PASSWORD}" == *'$'* ]]; then
            echo -e "${RED}The Grafana password cannot contain a dollar sign (\$). Please try again.${NC}"
            continue
        fi
        break
    done
    if [[ -z "${SECURE_PASSWORD}" ]]; then
        GRAFANA_ADMIN_PASSWORD=$(openssl rand -base64 12)
        echo "Generated random Grafana password: ${GRAFANA_ADMIN_PASSWORD}"
        echo "(Write it down now - it will not be stored once Grafana has started)"
    else
        GRAFANA_ADMIN_PASSWORD="${SECURE_PASSWORD}"
        echo "Grafana password confirmed"
    fi
}

# User interaction functions
collect_user_preferences() {
    if [[ -f "${CONFIG_FILE}" ]]; then
        print_status "Loading existing configuration..."
        # shellcheck disable=SC1090
        source "${CONFIG_FILE}"
        return 0
    fi
    
    print_step "Collecting user preferences"
    
    echo -e "${CYAN}Please configure your Death Star Pi-hole setup:${NC}\n"
    
    # Pi-hole configuration
    read -r -p "Enable Pi-hole ad blocking? (Y/n): " ENABLE_PIHOLE
    ENABLE_PIHOLE=${ENABLE_PIHOLE:-Y}
    
    ENABLE_PIHOLE="$(normalize_yes_no_choice "${ENABLE_PIHOLE}")"
    if answer_is_yes "${ENABLE_PIHOLE}"; then
        echo "Enter Pi-hole admin password (leave blank for random)"
        secure_password_input "Password"
        
        if [[ -z "${SECURE_PASSWORD}" ]]; then
            PIHOLE_PASSWORD=$(openssl rand -base64 12)
            echo "Generated random password: ${PIHOLE_PASSWORD}"
            echo "(Write it down - it is also saved in ${PIHOLE_ENV_FILE})"
        else
            PIHOLE_PASSWORD="${SECURE_PASSWORD}"
            echo "Password confirmed successfully"
        fi
        
        # Store the password in ~/pi-hole/.env (mode 600). It is never written
        # to docker-compose.yml, config.yml, or ~/.deathstar_config.
        if ! ds_write_env_password "${PIHOLE_PASSWORD}"; then
            print_error "Could not save the password to ${PIHOLE_ENV_FILE}"
            exit 1
        fi
        print_success "Password saved to ${PIHOLE_ENV_FILE} (mode 600)"
    fi
    
    # Monitoring services
    echo "Monitoring also installs the security services: Unbound, Suricata, ntopng, Alertmanager and ntfy"
    read -r -p "Enable internet speed monitoring? (Y/n): " ENABLE_MONITORING
    ENABLE_MONITORING=${ENABLE_MONITORING:-Y}
    
    ENABLE_MONITORING="$(normalize_yes_no_choice "${ENABLE_MONITORING}")"
    if answer_is_yes "${ENABLE_MONITORING}"; then
        collect_grafana_password
    fi
    
    read -r -p "Enable Shelly plug monitoring? (y/N): " ENABLE_SHELLY
    ENABLE_SHELLY=${ENABLE_SHELLY:-N}
    ENABLE_SHELLY="$(normalize_yes_no_choice "${ENABLE_SHELLY}")"
    
    SHELLY_HOSTNAME=""
    SHELLY_USERNAME=""
    if answer_is_yes "${ENABLE_SHELLY}"; then
        read -r -p "Shelly plug hostname or IP address: " SHELLY_HOSTNAME
        read -r -p "Shelly plug HTTP username (blank if login is off): " SHELLY_USERNAME
        echo "Shelly plug HTTP password (blank if login is off)"
        secure_password_input "Shelly password"
        SHELLY_HTTP_PASSWORD="${SECURE_PASSWORD}"
    fi
    
    read -r -p "Enable AirGradient monitoring? (y/N): " ENABLE_AIRGRADIENT
    ENABLE_AIRGRADIENT=${ENABLE_AIRGRADIENT:-N}
    ENABLE_AIRGRADIENT="$(normalize_yes_no_choice "${ENABLE_AIRGRADIENT}")"
    
    read -r -p "Enable Starlink monitoring? (y/N): " ENABLE_STARLINK
    ENABLE_STARLINK=${ENABLE_STARLINK:-N}
    ENABLE_STARLINK="$(normalize_yes_no_choice "${ENABLE_STARLINK}")"
    
    # Confirm user choices
    confirm_user_choices
    
    # Save configuration (no password: that lives only in ~/pi-hole/.env)
    cat > "${CONFIG_FILE}" << EOF
# Death Star Pi-hole Configuration
ENABLE_PIHOLE="${ENABLE_PIHOLE^^}"
ENABLE_MONITORING="${ENABLE_MONITORING^^}"
ENABLE_SHELLY="${ENABLE_SHELLY^^}"
SHELLY_HOSTNAME="${SHELLY_HOSTNAME}"
SHELLY_USERNAME="${SHELLY_USERNAME}"
ENABLE_AIRGRADIENT="${ENABLE_AIRGRADIENT^^}"
ENABLE_STARLINK="${ENABLE_STARLINK^^}"
GENERATED_DATE="$(date || true)"
GENERATED_DATE="${GENERATED_DATE:-Unknown}"
# Note: no passwords are stored here. Pi-hole's lives in ~/pi-hole/.env,
# Shelly's in ~/shelly-plug-prometheus/.env, and Grafana keeps its own
# hashed copy after its first start.
EOF
    
    # Set restrictive permissions on config file
    chmod 600 "${CONFIG_FILE}"
    
    print_success "Configuration saved to ${CONFIG_FILE}"
}

generate_ansible_config() {
    if is_state_complete "CONFIG_GENERATION"; then
        print_status "Ansible configuration already generated, skipping..."
        return 0
    fi
    
    print_step "Generating Ansible configuration"
    
    # Load user preferences
    # shellcheck disable=SC1090
    source "${CONFIG_FILE}"
    
    local repo_dir="${DS_INTERNET_PI_DIR}"
    local config_file="${repo_dir}/config.yml"
    
    # Get system timezone
    local system_timezone
    system_timezone=$(get_timezone)
    print_status "Detected system timezone: ${system_timezone}"
    
    # Pi-hole's password lives only in ~/pi-hole/.env. config.yml passes the
    # literal text ${PIHOLE_PASSWORD} to the Pi-hole template, and Docker
    # Compose fills in the real value from .env when it starts the stack.
    local pihole_dir
    pihole_dir=$(ds_pihole_dir)
    if [[ "${ENABLE_PIHOLE}" == "Y" ]]; then
        if ! ds_env_ensure "${pihole_dir}" "PIHOLE_PASSWORD" "Pi-hole admin password" "FTLCONF_webserver_api_password"; then
            print_error "A Pi-hole admin password is required in ${PIHOLE_ENV_FILE}"
            exit 1
        fi
    fi
    
    # Grafana only reads its admin password on first start. It is written
    # here for that first start and removed again by secure_service_stacks.
    if [[ "${ENABLE_MONITORING}" == "Y" && -z "${GRAFANA_ADMIN_PASSWORD:-}" ]]; then
        collect_grafana_password
    fi
    
    local _pihole_enable="false"
    if [[ "${ENABLE_PIHOLE}" == "Y" && ! -f "${pihole_dir}/docker-compose.yml" ]]; then
        _pihole_enable="true"
    elif [[ -f "${pihole_dir}/docker-compose.yml" ]]; then
        print_status "Keeping the existing Pi-hole compose file; the playbook will not rewrite it"
    fi
    local _monitoring_enable="false"
    [[ "${ENABLE_MONITORING}" == "Y" ]] && _monitoring_enable="true"
    local _shelly_enable="false"
    [[ "${ENABLE_SHELLY}" == "Y" ]] && _shelly_enable="true"
    local _airgradient_enable="false"
    [[ "${ENABLE_AIRGRADIENT}" == "Y" ]] && _airgradient_enable="true"
    local _starlink_enable="false"
    [[ "${ENABLE_STARLINK}" == "Y" ]] && _starlink_enable="true"
    
    # Generate config.yml using internet-pi's own variable names
    # (see example.config.yml in the internet-pi repository). Values not set
    # here fall back to internet-pi's defaults.
    (umask 077 && cat > "${config_file}" << EOF
---
# Death Star Pi configuration for geerlingguy/internet-pi.
# Generated by deathstar-pi-hole-setup. This file stays on the Pi - keep it
# private (mode 600). It holds Grafana's first-start password only until
# Grafana has started; setup.sh/update.sh then remove it.

# Pi-hole
pihole_enable: ${_pihole_enable}
pihole_timezone: '${system_timezone}'
# Not a secret: Docker Compose reads the real value from ~/pi-hole/.env
pihole_password: '\${PIHOLE_PASSWORD}'

# Internet monitoring (Grafana + Prometheus)
monitoring_enable: ${_monitoring_enable}
# First-start only - removed automatically once Grafana has created its database
monitoring_grafana_admin_password: '${GRAFANA_ADMIN_PASSWORD:-}'
monitoring_speedtest_interval: 60m
monitoring_ping_interval: 30s

# Shelly plug exporter
shelly_plug_enable: ${_shelly_enable}
shelly_plug_hostname: '${SHELLY_HOSTNAME:-}'
shelly_plug_http_username: '${SHELLY_USERNAME:-}'
# Not a secret: Docker Compose reads the real value from ~/shelly-plug-prometheus/.env
shelly_plug_http_password: '\${SHELLY_HTTP_PASSWORD}'

# Other optional exporters (AirGradient needs an airgradient_sensors list -
# see internet-pi's example.config.yml)
airgradient_enable: ${_airgradient_enable}
starlink_enable: ${_starlink_enable}
EOF
    )
    chmod 600 "${config_file}"
    
    if [[ "${ENABLE_AIRGRADIENT}" == "Y" ]]; then
        print_warning "AirGradient needs its sensor list - add airgradient_sensors to ${config_file} before the playbook runs"
    fi
    
    print_status "Generated Ansible config with proper variable expansion"
    print_debug "Config file location: ${config_file}"
    
    # Create inventory file
    cat > "${repo_dir}/inventory" << EOF
[internet_pi]
localhost ansible_connection=local ansible_user=${USER}
EOF
    
    set_state "CONFIG_GENERATION"
    print_success "Ansible configuration generated"
}

# Put the security services' compose override back after the playbook. Never
# fatal: install_security_stack checks the override again.
resume_security_override() {
    ds_security_override_resume || print_warning "Could not restore the security services' compose override - it is checked again when the security services are installed"
}

run_ansible_playbook() {
    if is_state_complete "ANSIBLE_PLAYBOOK"; then
        print_status "Ansible playbook already executed, skipping..."
        return 0
    fi

    # The playbook would replace a docker-compose.yml that defines the security services by hand (the live Pi's
    # does, and runs setup again after a --reset). Setup carries on without it: every step after this one only
    # converges a stack that is already there. The state is not set, so the playbook is not recorded as run.
    # shellcheck disable=SC2310  # the guard says why it refuses
    if ! ds_playbook_guard; then
        print_status "Skipping the Ansible playbook - the rest of setup continues"
        return 0
    fi
    
    print_step "Running Ansible playbook"
    
    local repo_dir="${DS_INTERNET_PI_DIR}"
    
    cd "${repo_dir}" || exit 1
    
    print_status "Executing main.yml playbook..."
    
    # The playbook starts the stack with "build: never" and rewrites
    # docker-compose.yml. Keep the security services' override out of its way
    # and put it back afterwards, whether the playbook worked or not.
    ds_security_override_pause || print_warning "Could not set the security services' compose override aside"

    # Use virtual environment ansible-playbook if it exists
    local venv_dir="${HOME}/.local/venv-ansible"
    if [[ -f "${venv_dir}/bin/ansible-playbook" ]]; then
        print_status "Using virtual environment ansible-playbook..."
        if "${venv_dir}/bin/ansible-playbook" -i inventory main.yml; then
            resume_security_override
            set_state "ANSIBLE_PLAYBOOK"
            print_success "Ansible playbook execution completed"
        else
            resume_security_override
            print_warning "Ansible playbook execution encountered errors"
            print_status "This is normal during initial setup - some services may need a reboot to initialize properly"
            show_prominent_reboot_message
            sleep 5
            safe_reboot
        fi
    else
        # Fallback to system ansible-playbook
        export PATH="${HOME}/.local/bin:${PATH}"
        if ansible-playbook -i inventory main.yml; then
            resume_security_override
            set_state "ANSIBLE_PLAYBOOK"
            print_success "Ansible playbook execution completed"
        else
            resume_security_override
            print_warning "Ansible playbook execution encountered errors"
            print_status "This is normal during initial setup - some services may need a reboot to initialize properly"
            show_prominent_reboot_message
            sleep 5
            safe_reboot
        fi
    fi
}

deploy_containers() {
    if is_state_complete "CONTAINER_DEPLOYMENT"; then
        print_status "Containers already deployed, skipping..."
        return 0
    fi
    
    print_step "Deploying Docker containers"
    
    local repo_dir="${DS_INTERNET_PI_DIR}"
    cd "${repo_dir}" || exit 1
    
    if [[ -f "docker-compose.yml" ]]; then
        print_status "Starting containers with docker-compose..."
        
        # Use sudo if docker group is not active yet
        local DOCKER_CMD="docker"
        if ! docker ps >/dev/null 2>&1; then
            DOCKER_CMD="sudo docker"
            print_status "Using sudo for docker commands (group not active yet)..."
        fi
        
        # Stop any existing containers first (clean start)
        print_status "Stopping any existing containers..."
        ${DOCKER_CMD} compose down 2>/dev/null || true
        
        # Pull latest images
        print_status "Pulling latest Docker images..."
        if ! ${DOCKER_CMD} compose pull; then
            print_warning "Some images may not have been updated, continuing..."
        fi
        
        # Start containers in detached mode
        print_status "Starting containers..."
        if ${DOCKER_CMD} compose up -d; then
            print_success "Containers started successfully"
            
            # Wait for containers to initialize
            print_status "Waiting for containers to initialize (30 seconds)..."
            sleep 30
            
            # Check container status
            print_status "Container status:"
            ${DOCKER_CMD} compose ps
        else
            print_error "Failed to start containers"
            print_status "Docker compose logs:"
            ${DOCKER_CMD} compose logs --tail=20
            return 1
        fi
    else
        print_warning "docker-compose.yml not found, containers may have been started by Ansible"
    fi
    
    cd - >/dev/null
    set_state "CONTAINER_DEPLOYMENT"
    print_success "Container deployment completed"
}

install_padd() {
    if is_state_complete "PADD_INSTALL"; then
        print_status "PADD already installed, skipping..."
        return 0
    fi
    
    print_step "Installing PADD (Pi-hole Admin Dashboard Display)"
    
    # Load configuration to check if Pi-hole is enabled
    if [[ -f "${CONFIG_FILE}" ]]; then
        # shellcheck disable=SC1090
        source "${CONFIG_FILE}"
    fi
    
    if [[ "${ENABLE_PIHOLE^^}" != "Y" ]]; then
        print_status "Pi-hole not enabled, skipping PADD installation"
        set_state "PADD_INSTALL"
        return 0
    fi
    
    # Use sudo if docker group is not active yet
    local DOCKER_CMD="docker"
    if ! docker ps >/dev/null 2>&1; then
        DOCKER_CMD="sudo docker"
    fi
    
    # Check if Pi-hole container is running
    if ! ${DOCKER_CMD} ps | grep -q pihole; then
        print_warning "Pi-hole container not running, skipping PADD installation"
        print_status "You can install PADD later when Pi-hole is running"
        set_state "PADD_INSTALL"
        return 0
    fi
    
    print_status "Installing PADD in Pi-hole container..."
    
    # Download the pinned PADD release into the container, checked before it is used (lib/stack_hardening.sh)
    # shellcheck disable=SC2310  # the answer decides the branch
    if ds_install_padd >/dev/null 2>&1; then
        print_success "PADD installed successfully in Pi-hole container"
        
        # Create improved PADD aliases
        local padd_alias="alias padd=\"${DOCKER_CMD} exec -it pihole /usr/local/bin/padd.sh\""
        local padd_alias_fallback="alias padd-simple=\"${DOCKER_CMD} exec pihole pihole -c -e\""
        
        if ! grep -q "alias padd=" "${HOME}/.bashrc" 2>/dev/null; then
            {
                echo ""
                echo "# Pi-hole PADD aliases"
                echo "${padd_alias}"
                echo "${padd_alias_fallback}"
                echo "# Use 'padd' for full dashboard or 'padd-simple' for basic stats"
            } >> "${HOME}/.bashrc"
            print_success "PADD aliases added to ~/.bashrc"
            print_status "You can now run 'padd' command to view Pi-hole dashboard"
            print_status "Note: You may need to restart your terminal or run 'source ~/.bashrc'"
        else
            print_status "PADD aliases already exist in ~/.bashrc"
        fi
        
    else
        print_warning "PADD installation failed - Pi-hole container may not be ready yet"
        print_status "You can install PADD later with the update script: ./update.sh"
    fi
    
    set_state "PADD_INSTALL"
    print_success "PADD installation completed"
}

#===============================================================================
# Function: harden_pi_security
# Description: Apply comprehensive security hardening to the Raspberry Pi
# Parameters: None
# Returns: 0 on success, exits on failure
#===============================================================================
#===============================================================================
# Function: secure_service_stacks
# Description: After the playbook deploys the stacks, apply
#              lib/stack_hardening.sh: Pi-hole and Shelly passwords only in
#              their .env files, Grafana's first-start password removed once
#              Grafana has started, Pi-hole listening mode "all" (needed for
#              Tailscale/VPN clients), pihole-exporter bound to localhost, and
#              pihole_enable: false so later playbook runs leave Pi-hole alone.
#===============================================================================
secure_service_stacks() {
    if is_state_complete "STACK_HARDENING"; then
        print_status "Service hardening already applied, skipping..."
        return 0
    fi
    
    print_step "Securing service passwords and settings"
    
    if [[ "${DRY_RUN}" == "1" ]]; then
        echo "[DRY-RUN] Would move passwords into .env files, remove Grafana's first-start password and lock the playbook"
        return 0
    fi
    
    # Shelly's password was collected before the playbook cloned its folder
    # (the folder must not exist before then), so store it now and restart
    # the exporter so it picks the password up.
    local shelly_dir
    shelly_dir="$(ds_shelly_dir)"
    if [[ -f "${shelly_dir}/docker-compose.yml" ]] && [[ -n "${SHELLY_HTTP_PASSWORD+set}" ]]; then
        if ds_env_write "${shelly_dir}" "SHELLY_HTTP_PASSWORD" "${SHELLY_HTTP_PASSWORD}" allow-empty; then
            (cd "${shelly_dir}" && _dsh_docker compose up -d) || print_warning "Could not restart the Shelly plug exporter"
        fi
    fi
    
    # Hardening restarts stacks with a plain "docker compose up -d". Keep the
    # security services' override out of that, so a missing ntopng image
    # cannot make the restart fail.
    ds_security_override_pause || print_warning "Could not set the security services' compose override aside"
    if ! ds_apply_stack_hardening --wait; then
        resume_security_override
        print_error "Service hardening failed - fix the error above and re-run ./setup.sh"
        exit 1
    fi
    resume_security_override
    
    set_state "STACK_HARDENING"
    print_success "Service passwords and settings secured"
}

#===============================================================================
# Function: install_security_stack
# Description: Install the security services that run next to Prometheus and
#              Grafana in the internet-monitoring stack: Unbound, Suricata,
#              ntopng, Alertmanager and ntfy (see lib/security_stack.sh).
#              They are added next to the playbook's compose file, never
#              inside it, so a re-run of the playbook or a reset state file
#              does not remove them.
#
#              Safe to repeat, and run on every ./setup.sh, not only the first
#              time: it only adds what is missing, so a Pi installed before
#              these services existed gets them on its next run, and a
#              service that could not start is retried. It records no state:
#              main runs it after the Tailscale step, so that ntfy gets the
#              tailnet address, and its place in STATES is before PADD.
# Parameters: None
# Returns: 0 (problems are reported as warnings; setup carries on)
#===============================================================================
install_security_stack() {
    local first_run=true
    if is_state_complete "CLEANUP"; then
        first_run=false
    fi

    if [[ -f "${CONFIG_FILE}" ]]; then
        # shellcheck disable=SC1090
        source "${CONFIG_FILE}"
    fi

    if [[ "${first_run}" == "true" ]]; then
        print_step "Installing the security services (Unbound, Suricata, ntopng, Alertmanager, ntfy)"
    else
        print_status "Checking the security services..."
    fi

    if [[ "${ENABLE_MONITORING^^}" != "Y" ]]; then
        print_status "Internet monitoring is disabled, skipping the security services (they run in that stack)"
        return 0
    fi

    if [[ "${DRY_RUN}" == "1" ]]; then
        echo "[DRY-RUN] Would add Unbound, Suricata, ntopng, Alertmanager and ntfy to the monitoring stack, build ntopng locally and start them"
        return 0
    fi

    local monitoring_dir problems
    monitoring_dir="$(ds_monitoring_dir)"
    if [[ ! -f "${monitoring_dir}/docker-compose.yml" ]]; then
        print_warning "${monitoring_dir}/docker-compose.yml not found - the security services need the monitoring stack"
        print_status "Re-run ./setup.sh once the monitoring stack is installed"
        return 0
    fi

    if ds_security_deploy; then
        print_success "Security services are installed"
    else
        problems="$(ds_security_problems_text)"
        print_warning "Some security services need attention: ${problems}"
        print_status "Setup carries on. Fix the cause shown above, then re-run ./setup.sh (or ./update.sh) to finish them"
    fi

    # Suricata's upkeep: rule updates (04:00) and log rotation (every 6 hours) as cron
    # jobs, only when missing. A job the user already has wins and nothing is
    # duplicated (lib/system_hardening.sh).
    # shellcheck disable=SC2310  # a failure is reported, not fatal
    ds_sys_suricata_upkeep || print_warning "Suricata's rule updates or log rotation need attention - see above"
    # The image CVE scan's jobs, only where it was deployed by hand
    # shellcheck disable=SC2310  # a failure is reported, not fatal
    ds_sys_image_monitor_upkeep || print_warning "The image CVE scan could not be scheduled - see above"
}

#===============================================================================
# Function: setup_tailscale
# Description: Optional. Install Tailscale and join this Pi to a tailnet so
#              it can serve DNS (Pi-hole) and route to the home network for
#              remote devices. It writes nothing about the tailnet into this
#              repository - the subnet is detected from the Pi's own routes.
#===============================================================================
setup_tailscale() {
    if is_state_complete "TAILSCALE_SETUP"; then
        print_status "Tailscale step already completed, skipping..."
        return 0
    fi
    
    print_step "Optional: Tailscale (remote access and tailnet DNS)"
    echo -e "${CYAN}Tailscale lets your devices use this Pi-hole and reach your home network from anywhere.${NC}"
    echo -e "${CYAN}You need a Tailscale account; you will be shown a login link.${NC}"
    echo
    local enable_ts
    read -r -p "Set up Tailscale on this Pi? (y/N): " enable_ts
    if ! answer_is_yes "${enable_ts}"; then
        print_status "Skipping Tailscale"
        set_state "TAILSCALE_SETUP"
        return 0
    fi
    
    if [[ "${DRY_RUN}" == "1" ]]; then
        echo "[DRY-RUN] Would install Tailscale and run tailscale up"
        return 0
    fi
    
    if ! command_exists tailscale; then
        print_status "Installing Tailscale from tailscale.com..."
        curl -fsSL https://tailscale.com/install.sh | sh
    fi
    
    # Detect the LAN interface and subnet from the default route
    local lan_iface lan_subnet
    lan_iface=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
    lan_subnet=""
    if [[ -n "${lan_iface}" ]]; then
        lan_subnet=$(ip -4 route show dev "${lan_iface}" proto kernel scope link 2>/dev/null | awk '{print $1; exit}')
    fi
    
    # --accept-dns=false: this Pi IS the DNS server, so it must not point at itself
    local -a ts_args=("--accept-dns=false" "--hostname=${DS_NEW_HOSTNAME}")
    local answer
    
    read -r -p "Enable Tailscale SSH (SSH to this Pi using tailnet identity)? (Y/n): " answer
    ! answer_is_no "${answer}" && ts_args+=("--ssh")
    
    local advertise_routes=""
    if [[ -n "${lan_subnet}" ]]; then
        read -r -p "Let tailnet devices reach your home network (${lan_subnet}) through this Pi? (Y/n): " answer
        ! answer_is_no "${answer}" && advertise_routes="${lan_subnet}"
    fi
    [[ -n "${advertise_routes}" ]] && ts_args+=("--advertise-routes=${advertise_routes}")
    
    local exit_node="false"
    read -r -p "Offer this Pi as an exit node (route all internet traffic through home on request)? (y/N): " answer
    if answer_is_yes "${answer}"; then
        exit_node="true"
        ts_args+=("--advertise-exit-node")
    fi
    
    if [[ -n "${advertise_routes}" || "${exit_node}" == "true" ]]; then
        print_status "Enabling IP forwarding for subnet routing / exit node..."
        printf 'net.ipv4.ip_forward = 1\nnet.ipv6.conf.all.forwarding = 1\n' | sudo tee /etc/sysctl.d/99-tailscale.conf >/dev/null
        sudo sysctl -p /etc/sysctl.d/99-tailscale.conf >/dev/null
    fi
    
    # tailscale up for a new node; tailscale set when already logged in
    if sudo tailscale status >/dev/null 2>&1; then
        print_status "Tailscale already connected - updating its settings..."
        sudo tailscale set "${ts_args[@]}"
    else
        print_status "Starting Tailscale - open the login link it prints to add this Pi to your tailnet"
        sudo tailscale up "${ts_args[@]}"
    fi
    sudo tailscale set --auto-update >/dev/null 2>&1 || true
    
    # Allow tailnet traffic through UFW if the firewall is active
    if command_exists ufw && sudo ufw status 2>/dev/null | grep -q "Status: active"; then
        sudo ufw allow in on tailscale0 >/dev/null
        sudo ufw allow 41641/udp >/dev/null
        print_status "Added UFW rules for Tailscale"
    fi
    
    local ts_ip
    ts_ip=$(tailscale ip -4 2>/dev/null | head -n 1 || true)
    print_success "Tailscale is up${ts_ip:+ (tailnet address ${ts_ip})}"
    echo
    echo -e "${CYAN}Finish in the Tailscale admin console (https://login.tailscale.com/admin):${NC}"
    echo -e "  1. Machines -> ${DS_NEW_HOSTNAME} -> Disable key expiry (or tag it, e.g. tag:server)"
    if [[ -n "${advertise_routes}" || "${exit_node}" == "true" ]]; then
        echo -e "  2. Machines -> ${DS_NEW_HOSTNAME} -> Edit route settings -> approve the subnet / exit node"
    fi
    echo -e "  3. DNS -> Nameservers -> Add nameserver -> Custom: ${ts_ip:-<the Pi 100.x address>}, then turn on Override DNS servers"
    echo -e "  4. DNS -> Search domains -> add ${DS_DOMAIN_NAME} so short names resolve on every device"
    if [[ "${exit_node}" == "true" ]]; then
        echo -e "  5. Access controls -> allow autogroup:internet so devices may use the exit node"
    fi
    echo
    
    set_state "TAILSCALE_SETUP"
}

harden_pi_security() {
    if is_state_complete "HARDENING"; then
        print_status "Pi security hardening already applied, skipping..."
        return 0
    fi
    
    print_step "Applying comprehensive security hardening"
    print_warning "This will configure firewall, SSH, and system security settings"
    
    # Allow dry-run mode
    local SUDO="sudo"
    if [[ "${DRY_RUN}" == "1" ]]; then
        SUDO="echo [DRY-RUN] sudo"
        print_status "Running in DRY-RUN mode — no changes will be made"
    fi
    
    print_status "[*] Updating package lists..."
    ${SUDO} apt-get update -y && ${SUDO} apt-get upgrade -y
    # shellcheck disable=SC2310  # it says why
    ds_unlock_update_verify || exit 1
    
    print_status "[*] Installing security essentials..."
    ${SUDO} apt-get install -y unattended-upgrades apt-listchanges fail2ban ufw curl wget vim
    
    print_status "[*] Enabling automatic security updates..."
    if [[ "${DRY_RUN}" != "1" ]]; then
        # Use non-interactive mode for unattended-upgrades
        echo 'unattended-upgrades unattended-upgrades/enable_auto_updates boolean true' | ${SUDO} debconf-set-selections
        ${SUDO} dpkg-reconfigure -f noninteractive unattended-upgrades
    else
        echo "[DRY-RUN] Would configure unattended-upgrades"
    fi
    
    print_status "[*] Initializing UFW firewall..."
    # "ufw --force reset" deletes every rule, including the ones that software
    # this script does not manage relies on:
    #   the Bridge        its HTTPS UI (DS_BRIDGE_PORT) and its plain HTTP port
    #                     (DS_BRIDGE_HTTP_PORT), which serves the speakers on the
    #                     LAN the Cast announcement MP3 and nothing else
    #   Tor's SOCKS proxy 9050, scoped to the tailnet
    #   the Fing agent    44444 (tcp and udp)
    # ds_ufw_reconfigure saves the rules first (~/.deathstar-backups), resets,
    # adds the managed rules (SSH, the Pi-hole web interface, DNS, Grafana when
    # monitoring is on, Tailscale when installed), puts those kept rules back
    # exactly as they were written and enables ufw. Rules are only kept, never
    # created: a Pi without one of them gets none, so a fresh install opens none
    # of these ports (and plain HTTP is not opened for an app this script does
    # not install). A rule for port 3000 is not carried over (ntopng listens on
    # 127.0.0.1 only), and whatever else the reset drops is reported at the end
    # with the command that adds it back.
    #
    # This script runs under "set -e" and "ufw reset" switches the firewall off,
    # so the step is written to never abort: a rule ufw refuses is reported and
    # the others are still tried, ufw is enabled last, and the rules are read
    # before anything is reset (unreadable rules mean no reset). If the firewall
    # is not active at the end, or a kept rule could not be put back, the state is
    # not advanced, so a second run tries again (a refused rule is saved in
    # ~/.deathstar-backups/ufw-pending.txt, because the reset has already removed
    # it from ufw). All of it is in lib/system_hardening.sh.
    local firewall_ok=1 failed_rule pending_file
    local -a ufw_args=()
    if [[ -f "${CONFIG_FILE}" ]]; then
        # shellcheck disable=SC1090
        source "${CONFIG_FILE}"
        if [[ "${ENABLE_MONITORING^^}" == "Y" ]]; then
            ufw_args+=(--grafana-port "${DS_GRAFANA_PORT}")
        fi
    fi
    # The reset removes the Tailscale rules, so they are added again when it is installed
    if command_exists tailscale; then
        ufw_args+=(--tailscale)
    fi
    if [[ "${DRY_RUN}" == "1" ]]; then
        echo "[DRY-RUN] Would save the firewall rules, reset ufw, allow SSH, the Pi-hole web interface and DNS"
        echo "[DRY-RUN] (and Grafana and Tailscale as configured), put back the Bridge, Tor and Fing rules and enable ufw"
    else
        print_status "[*] Configuring UFW firewall..."
        ds_ufw_reconfigure "${ufw_args[@]+"${ufw_args[@]}"}"
        # shellcheck disable=SC2154  # DS_UFW_RESULT is set in lib/system_hardening.sh
        case "${DS_UFW_RESULT}" in
            active) ;;
            untouched)
                firewall_ok=0
                print_error "The firewall was not changed: its rules could not be read or reset (see above)"
                ;;
            *)
                firewall_ok=0
                print_error "The firewall is OFF (see above for why, and for the commands that finish it)"
                ;;
        esac
        # A kept rule that ufw refused is gone from ufw (the reset removed it), so only the pending file
        # remembers it: the step is not done until the rule is back or given up
        # shellcheck disable=SC2154  # DS_UFW_REPLAY_FAILED_RULES is set in lib/system_hardening.sh
        if [[ "${#DS_UFW_REPLAY_FAILED_RULES[@]}" -gt 0 ]]; then
            firewall_ok=0
            print_error "The reset removed these firewall rules and ufw would not take them back:"
            for failed_rule in "${DS_UFW_REPLAY_FAILED_RULES[@]}"; do
                print_status "    sudo ${failed_rule}"
            done
        fi
    fi
    
    print_status "[*] Hardening SSH configuration..."
    # Backup SSH config before modification
    if [[ "${DRY_RUN}" != "1" ]]; then
        local backup_timestamp
        backup_timestamp=$(date +%Y%m%d_%H%M%S)
        ${SUDO} cp /etc/ssh/sshd_config "/etc/ssh/sshd_config.backup.${backup_timestamp}"
    fi
    
    # Note: Not disabling password authentication by default as it may lock users out
    ${SUDO} sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config
    ${SUDO} sed -i 's/^#\?PubkeyAuthentication.*/PubkeyAuthentication yes/' /etc/ssh/sshd_config
    ${SUDO} sed -i 's/^#\?AuthorizedKeysFile.*/AuthorizedKeysFile .ssh\/authorized_keys/' /etc/ssh/sshd_config
    ${SUDO} systemctl restart ssh
    # X11 forwarding off, as a drop-in: sshd_config includes
    # /etc/ssh/sshd_config.d at its top and sshd keeps the first value it reads,
    # so the drop-in wins and undo is one file. "sshd -t" checks it before ssh
    # is reloaded. Password authentication is left exactly as the user set it.
    if [[ "${DRY_RUN}" != "1" ]]; then
        # shellcheck disable=SC2310  # a failure is reported, not fatal
        ds_sys_ssh_hardening_apply || print_warning "SSH X11 forwarding was not switched off - see above"
    else
        echo "[DRY-RUN] Would write /etc/ssh/sshd_config.d/99-hardening.conf (X11Forwarding no), check it with sshd -t and reload ssh"
    fi
    
    print_status "[*] Applying sysctl hardening..."
    if [[ "${DRY_RUN}" != "1" ]]; then
        ${SUDO} tee /etc/sysctl.d/99-custom-hardening.conf >/dev/null <<'EOF'
# IP spoofing protection
net.ipv4.conf.all.rp_filter=1
net.ipv4.conf.default.rp_filter=1
# Ignore ICMP broadcast requests
net.ipv4.icmp_echo_ignore_broadcasts=1
# Ignore bogus ICMP errors
net.ipv4.icmp_ignore_bogus_error_responses=1
# Disable source routing
net.ipv4.conf.all.accept_source_route=0
net.ipv4.conf.default.accept_source_route=0
# Enable SYN cookies
net.ipv4.tcp_syncookies=1
# Disable IPv6 if not needed (uncomment if desired)
# net.ipv6.conf.all.disable_ipv6=1
# net.ipv6.conf.default.disable_ipv6=1
EOF
        ${SUDO} sysctl --system
    else
        echo "[DRY-RUN] Would create /etc/sysctl.d/99-custom-hardening.conf"
    fi
    
    print_status "[*] Disabling unused services..."
    # avahi-daemon is not on this list on purpose: it does the mDNS discovery
    # for the printer and for the Cast devices the Bridge announces to, so
    # turning it off breaks both. CUPS, wpa_supplicant and exim4 stay as well
    # (the configured printer, the Wi-Fi fallback, localhost cron mail), so
    # they are not listed either.
    for svc in triggerhappy bluetooth; do
        if systemctl list-unit-files | grep -q "^${svc}"; then
            ${SUDO} systemctl disable --now "${svc}" 2>/dev/null || true
            print_status "Disabled service: ${svc}"
        fi
    done

    # There is no modem on this Pi, so ModemManager has nothing to manage. The
    # diagnostic tools are what lets the audit read NVMe SMART data, the
    # throttling flags and the EEPROM version (the EEPROM is only ever
    # reported, never updated from a script: an update changes boot behaviour).
    print_status "[*] Disabling ModemManager and installing the diagnostic tools..."
    if [[ "${DRY_RUN}" != "1" ]]; then
        # shellcheck disable=SC2310  # a failure is reported, not fatal
        ds_sys_modemmanager_disable || print_warning "ModemManager was not disabled - see above"
        # shellcheck disable=SC2310  # a failure is reported, not fatal
        ds_sys_diag_tools_install || print_warning "Some diagnostic tools were not installed - see above"
    else
        echo "[DRY-RUN] Would disable ModemManager and install nvme-cli smartmontools raspi-utils rpi-eeprom"
    fi

    # A persistent journal (a drop-in, so undo is one file, plus moving the
    # retired clean.conf back if it had to be retired: the message says how).
    # The old clean.conf limits could not keep anything across a reboot while
    # journald.conf said Storage=volatile.
    print_status "[*] Making the journal persistent..."
    if [[ "${DRY_RUN}" != "1" ]]; then
        # shellcheck disable=SC2310  # a failure is reported, not fatal
        ds_sys_journal_apply || print_warning "The journal was not made persistent - see above"
    else
        echo "[DRY-RUN] Would write /etc/systemd/journald.conf.d/99-persistent.conf, create /var/log/journal, restart journald and run journalctl --flush"
    fi
    
    print_status "[*] Configuring fail2ban for SSH protection..."
    if [[ "${DRY_RUN}" != "1" ]]; then
        ${SUDO} tee /etc/fail2ban/jail.local >/dev/null <<'EOF'
[DEFAULT]
bantime = 3600
findtime = 600
maxretry = 3

[sshd]
enabled = true
port = ssh
filter = sshd
logpath = /var/log/auth.log
maxretry = 3
bantime = 3600
EOF
        ${SUDO} systemctl enable fail2ban
        ${SUDO} systemctl restart fail2ban
    else
        echo "[DRY-RUN] Would configure fail2ban"
    fi

    # The console autologin is offered by offer_autologin_removal, which main runs
    # on every setup run: it is not part of this state, because a decline (or a
    # blocker whose message says to run setup again) must not use the offer up.

    # The firewall is the one step here that must not be marked done when it did
    # not happen: the state is linear, so setting it (or a later one) would stop
    # a second run from trying again. Everything above is safe to repeat. This
    # returns 0 either way: main runs it as a plain statement (a function run from
    # an "if" or an "||" list runs without set -e, which would quietly relax every
    # step above) and looks at the state afterwards.
    if [[ "${firewall_ok}" -ne 1 ]]; then
        print_warning "Security hardening is not complete: the firewall step needs attention (see above)"
        pending_file="$(ds_ufw_pending_file)"
        # shellcheck disable=SC2154  # DS_UFW_REPLAY_FAILED_RULES is set in lib/system_hardening.sh
        if [[ "${#DS_UFW_REPLAY_FAILED_RULES[@]}" -eq 0 ]]; then
            print_status "The rest of the hardening was applied. Run ./setup.sh again once the firewall is sorted out: it picks up here"
        elif [[ -s "${pending_file}" ]]; then
            print_status "The rest of the hardening was applied. Run ./setup.sh again: it tries the rules above again and picks up here"
            print_status "To give a rule up instead, delete its line from ${pending_file}"
        else
            print_status "The rest of the hardening was applied. setup.sh could not save the rules above for another try,"
            print_status "so put them back with the commands above, then run ./setup.sh again: it picks up here"
        fi
        return 0
    fi

    if [[ "${DRY_RUN}" == "1" ]]; then
        print_status "Security hardening previewed: nothing above was changed or recorded, so a real run does all of it"
        return 0
    fi

    set_state "HARDENING"
    print_success "🔒 Security hardening completed successfully!"
    print_status "🔥 Firewall (UFW) is now active and protecting your Pi"
    print_status "🛡️  fail2ban is monitoring SSH for brute force attempts"
    print_status "📦 Automatic security updates are enabled"
    print_status "📜 The journal is kept across reboots (up to 500M, 30 days)"
    
    return 0
}

#===============================================================================
# Function: offer_autologin_removal
# Description: Offers to remove the tty1 console autologin, the one change in
#              the hardening that can lock someone out, so it is guarded: it is
#              offered only after the user has a usable password and SSH key
#              login works, and it lands at the next boot (see
#              ds_sys_autologin_offer in lib/system_hardening.sh;
#              DS_REMOVE_AUTOLOGIN=yes|no answers it ahead of time).
#              Not guarded by the state: harden_pi_security runs once, and a
#              decline, or a blocker whose message says to run setup again,
#              must not use the offer up. update.sh never changes login
#              behaviour; pi-audit.sh flags an autologin.
# Parameters: None
# Returns: 0 (a problem is a warning; setup carries on)
#===============================================================================
offer_autologin_removal() {
    print_status "[*] Checking the console autologin..."
    if [[ "${DRY_RUN}" == "1" ]]; then
        echo "[DRY-RUN] Would offer to remove the tty1 autologin after checking a password and SSH key login"
        return 0
    fi
    # shellcheck disable=SC2310  # a failure is reported, not fatal
    ds_sys_autologin_offer || print_warning "The console autologin was not changed - see above"
    return 0
}

verify_installation() {
    if is_state_complete "VERIFICATION"; then
        print_status "Installation already verified, skipping..."
        return 0
    fi
    
    print_step "Verifying installation"
    
    # Load configuration
    # shellcheck disable=SC1090
    source "${CONFIG_FILE}"
    
    local all_good=true
    local container_issues=false
    
    # Use sudo if docker group is not active yet
    local DOCKER_CMD="docker"
    if ! docker ps >/dev/null 2>&1; then
        if sudo docker ps >/dev/null 2>&1; then
            DOCKER_CMD="sudo docker"
            rich_check "Docker Access" "WARN" "Docker requires sudo (group not active yet)"
        else
            rich_check "Docker Access" "FAIL" "Docker is not accessible"
            all_good=false
        fi
    else
        rich_check "Docker Access" "PASS" "Docker is working properly"
    fi
    
    # Wait for containers to start (they may take a moment)
    print_status "Waiting for containers to fully initialize..."
    sleep 10
    
    # Verify containers based on configuration
    if [[ "${ENABLE_PIHOLE}" == "Y" ]]; then
        if ${DOCKER_CMD} ps --format "{{.Names}}" | grep -q "pihole"; then
            rich_check "Pi-hole Container" "PASS" "Container is running"
            
            # Check if Pi-hole web interface is accessible
            if timeout 10 curl -s --connect-timeout 5 http://localhost/admin >/dev/null; then
                rich_check "Pi-hole Web Interface" "PASS" "Accessible at http://localhost/admin"
            else
                rich_check "Pi-hole Web Interface" "WARN" "Not yet accessible (may still be starting)"
            fi
        else
            rich_check "Pi-hole Container" "FAIL" "Container is not running"
            container_issues=true
            all_good=false
        fi
    fi
    
    if [[ "${ENABLE_MONITORING}" == "Y" ]]; then
        if ${DOCKER_CMD} ps --format "{{.Names}}" | grep -q "grafana"; then
            rich_check "Grafana Container" "PASS" "Container is running"
        else
            rich_check "Grafana Container" "WARN" "Container not found"
            container_issues=true
        fi
        
        if ${DOCKER_CMD} ps --format "{{.Names}}" | grep -q "prometheus"; then
            rich_check "Prometheus Container" "PASS" "Container is running"
        else
            rich_check "Prometheus Container" "WARN" "Container not found"
            container_issues=true
        fi

        # Security services. Setup adds them after the Tailscale step, so on a first install there is none yet; one
        # that exists and does not run is a warning, not a failed install
        local running_names present_names security_svc security_ctr
        running_names=$(${DOCKER_CMD} ps --format "{{.Names}}" 2>/dev/null || true)
        present_names=$(${DOCKER_CMD} ps -a --format "{{.Names}}" 2>/dev/null || true)
        # shellcheck disable=SC2154  # DS_SECURITY_SERVICES is defined in lib/security_stack.sh
        for security_svc in "${DS_SECURITY_SERVICES[@]}"; do
            security_ctr="internet-monitoring-${security_svc}-1"
            if grep -qx "${security_ctr}" <<< "${running_names}"; then
                rich_check "${security_svc} Container" "PASS" "Container is running"
            elif grep -qx "${security_ctr}" <<< "${present_names}"; then
                rich_check "${security_svc} Container" "WARN" "Container not running - see ./status.sh"
                container_issues=true
            else
                rich_check "${security_svc} Container" "INFO" "Not installed yet: added after the Tailscale step"
            fi
        done
    fi
    
    # Check system resources
    local free_space
    free_space=$(df / | awk 'NR==2 {print $4}')
    if [[ ${free_space} -lt 1000000 ]]; then  # Less than 1GB
        local free_space_human
        free_space_human=$(df -h / | awk 'NR==2 {print $4}')
        rich_check "Disk Space" "WARN" "Low disk space: ${free_space_human} free"
    else
        rich_check "Disk Space" "PASS" "Sufficient disk space available"
    fi
    
    # Check Rich library installation
    if python3 -c "import rich" >/dev/null 2>&1; then
        rich_check "Rich Library" "PASS" "Enhanced formatting available"
    else
        rich_check "Rich Library" "INFO" "Using fallback formatting"
    fi
    
    if [[ "${container_issues}" == "true" ]]; then
        print_warning "Some containers are not running as expected"
        print_status "This is normal during initial startup - containers may still be starting"
        print_status "Run ./status.sh later to verify all services are operational"
    else
        print_success "All expected containers are running"
    fi
    
    if [[ "${all_good}" == true ]]; then
        set_state "VERIFICATION"
        print_success "Installation verification completed successfully"
    else
        print_error "Some verification checks failed"
        return 1
    fi
}

cleanup_installation() {
    if is_state_complete "CLEANUP"; then
        print_status "Cleanup already completed, skipping..."
        return 0
    fi
    
    print_step "Performing cleanup"
    
    # Remove temporary files
    rm -f get-docker.sh
    
    # Clean up apt cache
    # shellcheck disable=SC2310  # the answer decides the branch
    if ds_unlock_is_encrypted; then
        print_status "Encrypted root: apt autoremove is left to you (it could remove a package the remote unlock needs)"
    else
        sudo apt autoremove -y
    fi
    sudo apt autoclean
    
    # Rotate logs if they get too large (>10MB)
    if [[ -f "${LOG_FILE}" ]]; then
        local log_size
        log_size=$(stat -c%s "${LOG_FILE}" 2>/dev/null || echo 0)
        if [[ ${log_size} -gt 10485760 ]]; then
            log_info "Rotating large log file"
            local timestamp
            timestamp=$(date +%Y%m%d_%H%M%S)
            mv "${LOG_FILE}" "${LOG_FILE}.${timestamp}"
            touch "${LOG_FILE}"
            
            # Keep only last 3 rotated logs
            find "$(dirname "${LOG_FILE}")" -name "$(basename "${LOG_FILE}").*" -type f | sort | head -n -3 | xargs -r rm
        fi
    fi
    
    set_state "CLEANUP"
    print_success "Cleanup completed"
}

show_completion_summary() {
    print_step "Installation Complete!"
    
    # shellcheck disable=SC1090
    source "${CONFIG_FILE}"
    
    # Show completion header with Rich if available
    # shellcheck disable=SC2310
    if use_rich_if_available; then
        python3 -c "
from rich.console import Console
from rich.panel import Panel
from rich.text import Text
from rich.align import Align
from rich import box

console = Console()

header_text = Text()
header_text.append('🌟 DEATH STAR OPERATIONAL 🌟', style='bold green')

panel = Panel(
    Align.center(header_text),
    box=box.DOUBLE,
    border_style='green',
    padding=(1, 2)
)
console.print(panel)
"
    else
        echo -e "\n${GREEN}═══════════════════════════════════════════════════════════════${NC}"
        echo -e "                 ${CYAN}🌟 DEATH STAR OPERATIONAL 🌟${NC}                   "
        echo -e "${GREEN}═══════════════════════════════════════════════════════════════${NC}\n"
    fi
    
    # Get Pi's IP address for service URLs
    local pi_ip ntfy_url="" ntfy_note="no login"
    pi_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    if [[ -z "${pi_ip}" ]]; then
        pi_ip="<YOUR_PI_IP>"
    fi
    if [[ "${ENABLE_MONITORING}" == "Y" ]]; then
        ntfy_url="$(ds_security_ntfy_url "${pi_ip}")"
        ntfy_note="$(ds_security_ntfy_exposure)"
    fi
    
    echo -e "${CYAN}Services Installed:${NC}"
    
    if [[ "${ENABLE_PIHOLE}" == "Y" ]]; then
        echo -e "  ${GREEN}✓${NC} Pi-hole ad blocking"
        echo -e "    └ Web interface: ${BLUE}http://${DS_NEW_HOSTNAME}/admin${NC}"
        echo -e "    └ Alternative: ${BLUE}http://${pi_ip}/admin${NC}"
        echo -e "    └ Password: stored in ${YELLOW}${PIHOLE_ENV_FILE}${NC} (show it with: grep PIHOLE_PASSWORD ${PIHOLE_ENV_FILE})"
    fi
    
    if [[ "${ENABLE_MONITORING}" == "Y" ]]; then
        echo -e "  ${GREEN}✓${NC} Internet monitoring"
        echo -e "    └ Grafana: ${BLUE}http://${DS_NEW_HOSTNAME}:${DS_GRAFANA_PORT}${NC}"
        echo -e "    └ Alternative: ${BLUE}http://${pi_ip}:${DS_GRAFANA_PORT}${NC}"
        echo -e "    └ Grafana login: admin / the password you chose (not stored on disk)"
        echo -e "    └ Forgot it? ${YELLOW}docker exec -it ${GRAFANA_CONTAINER} grafana cli admin reset-admin-password 'NewPassword'${NC}"
        echo -e "    └ Prometheus: ${BLUE}http://${DS_NEW_HOSTNAME}:${DS_PROMETHEUS_PORT}${NC}"
        echo -e "    └ Alternative: ${BLUE}http://${pi_ip}:${DS_PROMETHEUS_PORT}${NC}"
        echo -e "  ${GREEN}✓${NC} Security services (in the monitoring stack)"
        echo -e "    └ Unbound: recursive DNS resolver on port 5335, inside Docker only (Pi-hole can reach it, nothing else)"
        echo -e "    └ Suricata: network intrusion detection (alerts only, nothing is blocked)"
        echo -e "    └ ntopng: traffic analysis, ${BLUE}http://127.0.0.1:3000${NC} on the Pi itself"
        echo -e "    └ Alertmanager: ${BLUE}http://127.0.0.1:9093${NC} on the Pi itself, sends alerts to ntfy"
        echo -e "    └ ntfy: push notifications, topic deathstar-alerts, ${BLUE}${ntfy_url:-<not published yet>}${NC} (${ntfy_note})"
    fi
    
    [[ "${ENABLE_SHELLY}" == "Y" ]] && echo -e "  ${GREEN}✓${NC} Shelly plug monitoring"
    [[ "${ENABLE_AIRGRADIENT}" == "Y" ]] && echo -e "  ${GREEN}✓${NC} AirGradient air quality monitoring"
    [[ "${ENABLE_STARLINK}" == "Y" ]] && echo -e "  ${GREEN}✓${NC} Starlink satellite monitoring"
    
    if [[ "${ENABLE_MONITORING}" == "Y" ]]; then
        echo -e "\n${CYAN}Security services - what is left for you to do:${NC}"
        ds_security_next_steps || true
    fi

    echo -e "\n${CYAN}Useful Commands:${NC}"
    echo -e "  ${YELLOW}docker ps${NC}                    - View running containers"
    echo -e "  ${YELLOW}docker compose logs${NC}          - View container logs"
    echo -e "  ${YELLOW}sudo systemctl status docker${NC} - Check Docker service status"
    if [[ "${ENABLE_PIHOLE}" == "Y" ]] && grep -q "alias padd=" "${HOME}/.bashrc" 2>/dev/null; then
        echo -e "  ${YELLOW}padd${NC}                         - View Pi-hole dashboard"
    fi
    echo -e "  ${YELLOW}./status.sh${NC}                  - Check system status anytime"
    
    echo -e "\n${GREEN}Your Death Star Pi is now operational!${NC}"
    
    # Log session completion
    log_success "Death Star Pi Setup Session Completed Successfully"
    
    set_state "COMPLETE"
    
    # Final reboot recommendation. A preview offers none, and it recorded nothing: the state can be anywhere before
    # the hardening, an answer and not a failure, so it is asked in the condition (a plain statement ended a preview here under set -e)
    if [[ "${DRY_RUN}" != "1" ]] && is_state_complete "HARDENING"; then
        echo -e "\n${YELLOW}🔄 Final reboot recommended to activate all security hardening...${NC}"
        read -r -p "Reboot now to complete setup? (Y/n): " FINAL_REBOOT
        FINAL_REBOOT=${FINAL_REBOOT:-Y}
        
        if answer_is_yes "${FINAL_REBOOT}"; then
            print_success "🚀 Rebooting system to activate all security settings..."
            sleep 5
            safe_reboot
        else
            print_warning "⚠️  Manual reboot recommended to ensure all security settings are active"
            echo -e "${YELLOW}Run 'sudo reboot' when ready${NC}"
        fi
    fi
}

# Main execution flow
main() {
    # Initialize logging system
    init_logging
    
    print_header
    
    local current_state
    current_state=$(get_current_state)
    print_status "Current state: ${current_state}"

    if [[ "${DRY_RUN}" == "1" ]]; then
        print_warning "DRY_RUN=1: the steps that support it are only previewed (Docker log defaults, Pi 5 optimizations, Raspberry Pi Connect,"
        print_warning "service hardening, the security services, the hardening, the autologin offer, Tailscale)"
        print_status "Everything else still really runs: packages, Docker, the hostname, the playbook, the containers, PADD and the cleanup"
        print_status "In a preview nothing is recorded in ${STATE_FILE}, so a real run afterwards starts from the same place as this one"
    fi
    start_unlock_guard
    # Installs python3 or pip when they are missing, which can rebuild the initramfs: never before the guard
    if declare -F ensure_rich_available >/dev/null; then
        ensure_rich_available
    fi

    # Phase 1: System preparation and dependency installation
    if ! is_state_complete "SYSTEM_UPDATE"; then
        install_system_updates
    fi
    
    if ! is_state_complete "CORE_PACKAGES"; then
        install_core_packages
    fi
    
    # Install Fastfetch system information tool with state management
    if ! is_state_complete "FASTFETCH_INSTALL"; then
        install_fastfetch
    fi
    
    if ! is_state_complete "DOCKER_INSTALL"; then
        install_docker
    fi
    
    if ! is_state_complete "DOCKER_VERIFY"; then
        if ! verify_docker; then
            print_warning "Docker verification failed - continuing to see if reboot resolves it"
        fi
    fi
    if check_reboot_required; then
        perform_reboot
    fi

    # Not guarded by the state: it only adds what is missing
    configure_docker_log_defaults
    
    if ! is_state_complete "ANSIBLE_INSTALL"; then
        install_ansible
    fi
    
    if ! is_state_complete "ANSIBLE_VERIFY"; then
        if ! verify_ansible; then
            print_error "Ansible verification failed"
            exit 1
        fi
    fi
    
    if ! is_state_complete "PI5_OPTIMIZATIONS"; then
        apply_pi5_optimizations
    fi
    if check_reboot_required; then
        perform_reboot
    fi
    
    if ! is_state_complete "RPI_CONNECT_CONSOLE"; then
        configure_rpi_connect_for_console
    fi
    
    if ! is_state_complete "HOSTNAME_CHANGE"; then
        change_hostname
    fi
    
    if check_reboot_required; then
        perform_reboot
    fi
    
    # Phase 2: Repository and configuration
    if ! is_state_complete "INTERNET_PI_CLONE"; then
        clone_internet_pi
    fi
    
    if ! is_state_complete "ANSIBLE_COLLECTIONS"; then
        install_ansible_collections
    fi
    
    if ! is_state_complete "CONFIG_GENERATION"; then
        collect_user_preferences
        generate_ansible_config
    fi
    
    # Phase 3: Service deployment
    if ! is_state_complete "ANSIBLE_PLAYBOOK"; then
        run_ansible_playbook
    fi
    
    if ! is_state_complete "CONTAINER_DEPLOYMENT"; then
        deploy_containers
    fi
    
    if ! is_state_complete "STACK_HARDENING"; then
        secure_service_stacks
    fi

    if ! is_state_complete "PADD_INSTALL"; then
        install_padd
    fi
    
    # Phase 4: Verification and cleanup
    if ! is_state_complete "VERIFICATION"; then
        verify_installation
    fi
    
    if ! is_state_complete "HARDENING"; then
        # A firewall that is not active stops setup here, with the state not
        # advanced: Tailscale and the steps after it would move it past this one.
        # The function is run as a plain statement, so set -e still applies inside it.
        harden_pi_security
        # A preview records nothing, so the state is not advanced after it either: that is not a firewall that failed
        if [[ "${DRY_RUN}" != "1" ]] && ! is_state_complete "HARDENING"; then
            print_error "Setup stopped at the firewall step. Finish it (see above), then run ./setup.sh again: it resumes here."
            exit 1
        fi
    fi

    # Not guarded by the state, so it is offered again on every run until the
    # autologin is gone (see offer_autologin_removal)
    offer_autologin_removal

    if ! is_state_complete "TAILSCALE_SETUP"; then
        setup_tailscale
    fi

    # Tailscale is offered first so ntfy is written with the final address.
    # This unguarded step only adds what is missing on every run, and records no state (see STATES).
    install_security_stack
    
    if ! is_state_complete "CLEANUP"; then
        cleanup_installation
    fi
    
    # Every package step is done: nothing is recorded or reported as complete over a boot image that cannot unlock
    # shellcheck disable=SC2310  # it says why
    ds_unlock_update_verify || exit 1

    if ! is_state_complete "COMPLETE"; then
        show_completion_summary
    fi
    
    if [[ "${DRY_RUN}" == "1" ]]; then
        print_success "Dry run finished. Nothing was recorded: run ./setup.sh without DRY_RUN=1 to do what was only previewed"
    else
        print_success "Death Star Pi setup completed successfully!"
    fi
}

# --reset throws away the state and the saved answers, so a preview does not do it: the next real run has to
# find everything as it was
reset_setup_state() {
    if [[ "${DRY_RUN}" == "1" ]]; then
        echo "[DRY-RUN] Would delete ${STATE_FILE} and ${CONFIG_FILE}, so that setup starts over"
        return 0
    fi
    print_warning "Resetting setup state..."
    rm -f "${STATE_FILE}" "${CONFIG_FILE}"
    print_status "State reset. Run script again to start fresh."
}

# Handle script arguments
case "${1:-}" in
    --reset)
        reset_setup_state
        exit 0
    ;;
    --status)
        current_state=$(get_current_state)
        echo "Current state: ${current_state}"
        if [[ -f "${CONFIG_FILE}" ]]; then
            echo "Configuration file exists: ${CONFIG_FILE}"
        else
            echo "No configuration file found"
        fi
        echo "Log files:"
        echo "  Main log: ${LOG_FILE}"
        echo "  Error log: ${LOG_ERROR_FILE}"
        echo "  Debug log: ${LOG_DEBUG_FILE}"
        exit 0
    ;;
    --debug)
        export DEBUG=true
        echo "Debug mode enabled"
        shift
        # Continue execution with debug enabled
    ;;
    --help)
        echo "Death Star Pi-hole Setup Script"
        echo ""
        echo "Usage: $0 [option]"
        echo ""
        echo "Options:"
        echo "  (no args)  - Run setup (resumes from last state)"
        echo "  --reset    - Reset setup state and start over (with DRY_RUN=1 it only says what it would delete)"
        echo "  --status   - Show current setup state and log files"
        echo "  --debug    - Show the debug messages on screen (same as DEBUG=true)"
        echo "  --help     - Show this help message"
        echo ""
        echo "Environment Variables:"
        echo "  DEBUG=true     - Show the debug messages on screen (the debug log file needs enable_debug in lib/config.json)"
        echo "  VERBOSE=true   - Same as DEBUG=true"
        echo "  DRY_RUN=1      - Preview the steps that support it (service hardening, security services, hardening, Tailscale, ...)"
        echo "                   Packages, Docker, the playbook and the containers still really run"
        echo "                   A preview records nothing in the state file, so a real run afterwards starts from the same place"
        echo "  DS_ENABLE_RPI_CONNECT=yes|no  - Raspberry Pi Connect is off unless you say yes; no skips the question"
        echo "  DS_REMOVE_AUTOLOGIN=yes|no    - Answer the console-autologin offer ahead of time (it is offered on every run)"
        exit 0
    ;;
    *)
        # Default case - no arguments or unknown argument, continue with normal execution
        if [[ -n "${1:-}" ]]; then
            print_warning "Unknown argument: $1"
            print_status "Use --help for usage information"
        fi
    ;;
esac

# Check if running as root
if [[ ${EUID} -eq 0 ]]; then
    print_error "This script should not be run as root"
    print_status "Run as a regular user - it will prompt for sudo when needed"
    exit 1
fi

# Start main execution
main "$@"