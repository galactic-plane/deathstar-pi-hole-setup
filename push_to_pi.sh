#!/bin/bash
#===============================================================================
# File: push_to_pi.sh
# Project: Death Star Pi-hole Setup
# Description: Development deployment script for syncing local development
#              files to Raspberry Pi using rsync over SSH. Before it replaces
#              anything it compares the Pi with this repository, and it
#              verifies the Pi's copy by SHA-256 checksum afterwards (see
#              drift_check.sh).
#
# Development Environment:
#   Host: runs from your own computer, not the Pi (the owner's are Windows 11 and Omarchy/Arch)
#   Shell: bash
#   Dependencies: rsync, ssh, config_loader.sh, drift_check.sh
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# Load configuration system
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/config_loader.sh" || {
    echo "Error: Could not load configuration system" >&2
    exit 1
}
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/drift_check.sh" || {
    echo "Error: Could not load drift_check.sh" >&2
    exit 1
}

# Initialize with fallback values if config system fails
init_config "" "" "" || {
    echo "Warning: Using fallback configuration values" >&2
    # Fallback color codes
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    BLUE='\033[0;34m'
    PURPLE='\033[0;35m'
    CYAN='\033[0;36m'
    NC='\033[0m'
    PI_IP=""
    SSH_TIMEOUT="5"
}

# Rich helper functions
RICH_HELPER="deathstar-pi-hole-setup/lib/rich_helper.py"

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
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" header --title "$1" --subtitle "${2:-}"
    else
        echo -e "\n${PURPLE}══════════════════════════════════════════════════════════════${NC}"
        echo -e "                    ${CYAN}$1${NC}                    "
        [[ -n "${2:-}" ]] && echo -e "                    ${2}                    "
        echo -e "${PURPLE}══════════════════════════════════════════════════════════════${NC}\n"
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

# Auto-detect local directory
LOCAL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/"

# Configuration - will be set dynamically
REMOTE_BASE_PATH=""
PI_USER=""
PI_TARGET=""
REMOTE_DIR=""
SSH_AUTH_METHOD=""

# Set from the command line
RUN_MODE=""
FORCE_PUSH="false"

# Drift check: its work directory, the SSH options it uses, and the rsync
# options that save the Pi files a push replaces over changes made on the Pi
DRIFT_DIR=""
DRIFT_SSH_OPTS=("-o" "ConnectTimeout=${SSH_TIMEOUT:-5}")
RSYNC_BACKUP_OPTS=()

# Function to print colored output
print_status() {
    rich_status "$1" "info"
}

print_success() {
    rich_status "$1" "success"
}

print_error() {
    rich_status "$1" "error"
}

print_warning() {
    rich_status "$1" "warning"
}

# Function to get Pi configuration
get_pi_config() {
    if [[ -z "${PI_USER}" ]]; then
        echo
        print_status "🤖 Death Star Pi Configuration Setup"
        echo
        
        # Get Pi IP address (require configuration)
        if [[ -z "${PI_IP}" ]]; then
            print_error "❌ Pi IP address not configured!"
            print_error "Set DEATHSTAR_PI_HOST in .env (copy .env.example), or update config.json:"
            print_error "  \"network\" -> \"pi\" -> \"default_ip\""
            exit 1
        fi
        
        print_status "What is your Pi's IP address? (current: ${PI_IP})"
        echo -e "${CYAN}Press Enter to use current, or type new IP:${NC}"
        read -r user_ip
        
        if [[ -n "${user_ip}" ]]; then
            PI_IP="${user_ip}"
        fi
        
        PI_TARGET="${PI_IP}"
        print_success "✅ Pi IP set to: ${PI_IP}"
        
        # Get Pi username
        echo
        if [[ -n "${DEATHSTAR_PI_USER:-}" ]]; then
            print_status "🤖 What is your Pi username? (current: ${DEATHSTAR_PI_USER} - press Enter to use it)"
        else
            print_status "🤖 What is your Pi username? (e.g., pi, r2-d2, etc.)"
        fi
        read -r PI_USER
        PI_USER="${PI_USER:-${DEATHSTAR_PI_USER:-}}"
        
        # Catch an IP/hostname typed at the username prompt
        while [[ -n "${PI_USER}" && ! "${PI_USER}" =~ ^[a-z_][a-z0-9_-]*$ ]]; do
            print_error "❌ '${PI_USER}' doesn't look like a Linux username (e.g. pi, r2-d2)"
            print_status "🤖 What is your Pi username?${DEATHSTAR_PI_USER:+ (press Enter for ${DEATHSTAR_PI_USER})}"
            read -r PI_USER
            PI_USER="${PI_USER:-${DEATHSTAR_PI_USER:-}}"
        done
        
        if [[ -z "${PI_USER}" ]]; then
            print_error "❌ Pi username is required!"
            exit 1
        fi
        
        # Load directory configuration with the username
        load_directory_config "${PI_USER}"
        REMOTE_DIR="${REMOTE_BASE_PATH}"
        print_success "✅ Pi configuration set for user: ${PI_USER}"
        print_status "📁 Remote directory: ${REMOTE_DIR}"
    fi
}

# Function to show banner
show_banner() {
    # Load banner configuration with current values
    load_banner_config "$(basename "${LOCAL_DIR}")" "${PI_USER}" "${PI_TARGET}"
    
    rich_header "${PUSH_TITLE:-🚀 Death Star Pi Development Push 🤖}" "${PUSH_SUBTITLE:-Deploying to Death Star Pi}"
    echo -e "${CYAN}📁 Local Directory: ${NC}${LOCAL_DIR}"
    echo -e "${CYAN}🎯 Remote Directory: ${NC}${REMOTE_DIR}"
    echo
}

# Function to check connectivity
check_connectivity() {
    print_status "🔍 Checking connectivity to Death Star Pi at ${PI_IP}..."
    
    if ping -c 1 -W "${SSH_TIMEOUT:-5}" "${PI_IP}" >/dev/null 2>&1; then
        PI_TARGET="${PI_IP}"
        print_success "✅ Connected to ${PI_IP}"
    else
        print_error "❌ Cannot reach Death Star Pi at ${PI_IP}!"
        print_error "   Please check the IP address and Pi connectivity"
        exit 1
    fi
}

# Function to check SSH access and ensure key authentication
check_ssh_access() {
    print_status "🔐 Testing SSH access to ${PI_TARGET}..."
    
    local ssh_test_result
    test_ssh_connectivity "${PI_USER}" "${PI_TARGET}" "yes"
    ssh_test_result=$?
    
    if [[ ${ssh_test_result} -eq 0 ]]; then
        print_success "✅ SSH key authentication working - passwordless access confirmed!"
        SSH_AUTH_METHOD="key"
        return 0
    else
        print_error "❌ SSH key authentication failed!"
        echo
        
        # Try to detect and resolve host key issues
        print_status "🔍 Checking for SSH host key issues..."
        test_ssh_connectivity "${PI_USER}" "${PI_TARGET}" "no" "yes"
        ssh_test_result=$?
        
        if [[ ${ssh_test_result} -eq 0 ]]; then
            print_success "✅ SSH key authentication working after host key resolution!"
            SSH_AUTH_METHOD="key"
            return 0
        elif [[ ${ssh_test_result} -eq 2 ]]; then
            print_status "🔍 Host key issue resolved, but SSH key authentication still needed."
        fi
        
        echo
        print_warning "🔒 REQUIRED: SSH key authentication is mandatory for Death Star deployment"
        echo -e "${YELLOW}These tools log in with an SSH key only (no password prompts), so a key has to be set up first.${NC}"
        echo -e "${YELLOW}The Pi's hardening turns key login on; it leaves password login as you set it.${NC}"
        echo
        
        # Check if SSH keys exist
        if [[ ! -f ~/.ssh/id_rsa.pub ]] && [[ ! -f ~/.ssh/id_ed25519.pub ]] && [[ ! -f ~/.ssh/id_ecdsa.pub ]]; then
            print_status "🔑 No SSH key found on this system."
            echo -e "${CYAN}We'll create a new SSH key and configure it for Pi access.${NC}"
        else
            print_status "🔑 SSH key found but not configured for Pi access."
            echo -e "${CYAN}We'll configure your existing SSH key for Pi access.${NC}"
        fi
        
        echo
        print_status "🚀 Setting up SSH key authentication (REQUIRED for Death Star deployment)..."
        read -p "Continue with SSH key setup? (Y/n): " -r setup_keys
        setup_keys=${setup_keys:-Y}
        
        if [[ "${setup_keys^^}" == "Y" ]]; then
            if setup_ssh_keys_mandatory; then
                # SSH key setup succeeded, test the connection
                if test_ssh_connectivity "${PI_USER}" "${PI_TARGET}" "yes"; then
                    SSH_AUTH_METHOD="key"
                    print_success "✅ SSH key setup successful - ready for Death Star deployment!"
                    echo
                    echo -e "${CYAN}🔄 SSH key setup complete! Please run the script again to proceed with deployment:${NC}"
                    echo -e "${YELLOW}    ./push_to_pi.sh${NC}"
                    echo
                    echo -e "${GREEN}Next run will use passwordless SSH and sync your files to the Pi.${NC}"
                    exit 0
                else
                    print_error "❌ SSH key setup verification failed"
                    print_error "Cannot proceed with deployment without SSH key authentication"
                    echo
                    print_status "💡 Troubleshooting steps:"
                    echo -e "  1. Ensure Pi is accessible: ping ${PI_TARGET}"
                    echo -e "  2. Verify Pi allows SSH: ssh ${PI_USER}@${PI_TARGET} (manually)"
                    echo -e "  3. Check SSH service on Pi: sudo systemctl status ssh"
                    echo -e "  4. Ensure ~/.ssh/authorized_keys exists on Pi"
                    exit 1
                fi
            else
                # SSH key setup failed
                print_error "❌ SSH key setup failed"
                print_error "Cannot proceed with deployment without SSH key authentication"
                exit 1
            fi
        else
            print_error "❌ Cannot proceed without SSH key authentication"
            echo -e "${RED}SSH keys are mandatory for Death Star Pi deployment!${NC}"
            echo -e "${YELLOW}The deployment process requires secure file transfer capabilities.${NC}"
            exit 1
        fi
    fi
}

# Function to warn about multiple login prompts and offer SSH key setup
warn_about_login_prompts() {
    # Check if SSH keys are already working
    if [[ "${SSH_AUTH_METHOD}" == "key" ]]; then
        echo
        print_success "🎉 SSH keys already configured - no password prompts needed!"
        echo -e "${GREEN}✅ Passwordless authentication active${NC}"
        echo -e "${GREEN}✅ Deployment will proceed smoothly without interruptions${NC}"
        echo
        print_status "Press Enter to continue with passwordless deployment..."
        read -r
        return 0
    fi
    
    # If we get here, SSH keys are not working
    echo
    print_warning "⚠️  IMPORTANT LOGIN NOTICE ⚠️"
    echo -e "${YELLOW}"
    echo "══════════════════════════════════════════════════════════════════"
    echo "  You will be prompted for your Pi password MULTIPLE TIMES       "
    echo "  during this deployment process (typically 5+ times).           "
    echo ""
    echo "  This is NORMAL behavior for:                                    "
    echo "  • Creating directories                                          "
    echo "  • Syncing files                                                 "
    echo "  • Setting permissions                                           "
    echo "  • Checking remote status                                        "
    echo "══════════════════════════════════════════════════════════════════"
    echo -e "${NC}"
    echo
    
    # Offer to set up SSH keys
    print_status "💡 Would you like to set up SSH keys to avoid repeated password prompts? (Y/n)"
    echo -e "${CYAN}This will copy your SSH public key to the Pi for passwordless authentication.${NC}"
    read -r setup_keys
    
    if [[ ! "${setup_keys}" =~ ^[Nn]$ ]]; then
        setup_ssh_keys
        # Update SSH_AUTH_METHOD if successful
        if test_ssh_connectivity "${PI_USER}" "${PI_TARGET}" "yes"; then
            SSH_AUTH_METHOD="key"
        fi
    else
        echo
        print_status "Press Enter to continue with password-based authentication..."
        read -r
    fi
}

# Function to handle SSH host key verification issues
handle_ssh_host_key_issue() {
    local pi_target="$1"
    local error_output="$2"
    
    # Check if this is a host key verification error
    if echo "${error_output}" | grep -q "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED"; then
        print_warning "⚠️ SSH Host Key Verification Issue Detected"
        echo
        echo -e "${YELLOW}🔍 The Pi's SSH host key has changed. This commonly happens when:${NC}"
        echo -e "  • Pi OS was reinstalled or updated"
        echo -e "  • Pi hardware was replaced"
        echo -e "  • Different device is now using this IP address"
        echo
        echo -e "${CYAN}💡 This can be safely resolved by updating the stored host key.${NC}"
        echo
        
        # Ask user if they want to automatically fix this
        local response
        echo -e "${YELLOW}🔧 Do you want to automatically update the stored host key? (Y/n):${NC}"
        read -r response
        response=${response:-y}
        
        if [[ ${response,,} =~ ^(y|yes)$ ]]; then
            print_status "🔧 Removing old host key for ${pi_target}..."
            
            if ssh-keygen -R "${pi_target}" >/dev/null 2>&1; then
                print_success "✅ Old host key removed successfully"
                echo -e "${GREEN}🔄 You can now retry the SSH key setup.${NC}"
                echo
                return 0
            else
                print_error "❌ Failed to remove old host key"
                return 1
            fi
        else
            print_status "📋 Manual fix instructions:"
            echo -e "${CYAN}Run this command to remove the old host key:${NC}"
            echo -e "${YELLOW}  ssh-keygen -R ${pi_target}${NC}"
            echo
            return 1
        fi
    fi
    
    return 1
}

# Function to test SSH connectivity with host key issue handling
test_ssh_connectivity() {
    local pi_user="$1"
    local pi_target="$2"
    local batch_mode="${3:-yes}"
    local check_host_key_only="${4:-no}"
    
    # First try with BatchMode for silent test (this only works with key auth)
    if ssh -o ConnectTimeout="${SSH_TIMEOUT:-5}" -o BatchMode=yes "${pi_user}@${pi_target}" exit 2>/dev/null; then
        return 0
    fi
    
    # If batch mode failed and we're checking for host key issues
    if [[ "${batch_mode}" != "yes" ]] || [[ "${check_host_key_only}" == "yes" ]]; then
        local ssh_output
        ssh_output=$(ssh -o ConnectTimeout="${SSH_TIMEOUT:-5}" -o StrictHostKeyChecking=ask "${pi_user}@${pi_target}" exit 2>&1)
        local ssh_exit_code=$?
        
        # Check if this is a host key verification issue
        if handle_ssh_host_key_issue "${pi_target}" "${ssh_output}"; then
            echo -e "${CYAN}🔄 Host key issue resolved. Testing key authentication again...${NC}"
            # Retry the connection after host key fix with BatchMode (key auth only)
            if ssh -o ConnectTimeout="${SSH_TIMEOUT:-5}" -o BatchMode=yes "${pi_user}@${pi_target}" exit 2>/dev/null; then
                return 0
            else
                echo -e "${YELLOW}Host key resolved, but SSH key authentication still not working.${NC}"
                return 2  # Special return code: host key fixed but key auth still needed
            fi
        fi
        
        # If interactive connection succeeded but we need to verify it was key-based
        if [[ ${ssh_exit_code} -eq 0 ]] && [[ "${check_host_key_only}" == "yes" ]]; then
            # This was just a host key check, now test if key auth actually works
            if ssh -o ConnectTimeout="${SSH_TIMEOUT:-5}" -o BatchMode=yes "${pi_user}@${pi_target}" exit 2>/dev/null; then
                return 0
            else
                return 2  # Host accessible but key auth not set up
            fi
        fi
    fi
    
    return 1
}

# Function to set up SSH keys (mandatory version)
setup_ssh_keys_mandatory() {
    print_status "🔑 Setting up SSH keys for secure Death Star deployment..."
    echo
    
    # Check if SSH key exists, create if needed
    local key_file=""
    if [[ -f ~/.ssh/id_ed25519.pub ]]; then
        key_file="${HOME}/.ssh/id_ed25519.pub"
        print_status "📋 Using existing Ed25519 key: ${key_file}"
        elif [[ -f ~/.ssh/id_rsa.pub ]]; then
        key_file="${HOME}/.ssh/id_rsa.pub"
        print_status "📋 Using existing RSA key: ${key_file}"
        elif [[ -f ~/.ssh/id_ecdsa.pub ]]; then
        key_file="${HOME}/.ssh/id_ecdsa.pub"
        print_status "� Using existing ECDSA key: ${key_file}"
    else
        print_status "�🔧 No SSH key found, generating a new Ed25519 key..."
        echo -e "${CYAN}Creating secure SSH key for Death Star deployment...${NC}"
        
        # Create .ssh directory if it doesn't exist
        mkdir -p ~/.ssh
        chmod 700 ~/.ssh
        
        # Generate new Ed25519 key (more secure and faster than RSA)
        if ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 -N "" -C "deathstar-pi-$(whoami || true)@${HOSTNAME:-$(uname -n || true)}-$(date +%Y%m%d || true)"; then
            key_file="${HOME}/.ssh/id_ed25519.pub"
            print_success "✅ SSH key generated successfully"
            echo -e "${GREEN}New Ed25519 key created: ~/.ssh/id_ed25519${NC}"
        else
            print_error "❌ Failed to generate SSH key"
            exit 1
        fi
    fi
    
    echo
    print_status "� Copying SSH key to Death Star Pi..."
    echo -e "${CYAN}You will need to enter the Pi password ONE FINAL TIME.${NC}"
    echo -e "${CYAN}After this, all deployments will use secure key authentication.${NC}"
    echo
    
    # Attempt to copy SSH key to Pi
    local max_attempts=3
    local attempt=1
    
    while [[ ${attempt} -le ${max_attempts} ]]; do
        print_status "🔐 Attempt ${attempt}/${max_attempts}: Copying SSH key to Pi..."
        
        # Capture both success and error output
        local ssh_output
        ssh_output=$(ssh-copy-id -o ConnectTimeout="${SSH_TIMEOUT:-10}" "${PI_USER}@${PI_TARGET}" 2>&1)
        local ssh_exit_code=$?
        
        if [[ ${ssh_exit_code} -eq 0 ]]; then
            print_success "✅ SSH key copied successfully to Death Star Pi!"
            echo -e "${GREEN}🚀 Secure key-based deployment is now active!${NC}"
            echo -e "${GREEN}🔒 Future deployments will be passwordless and secure.${NC}"
            return 0
        else
            print_warning "⚠️ Attempt ${attempt} failed"
            
            # Check if this is a host key verification issue
            if handle_ssh_host_key_issue "${PI_TARGET}" "${ssh_output}"; then
                echo -e "${CYAN}🔄 Host key issue resolved. Retrying ssh-copy-id...${NC}"
                continue
            fi
            
            if [[ ${attempt} -lt ${max_attempts} ]]; then
                echo -e "${YELLOW}💡 Common issues:${NC}"
                echo -e "  • Check Pi password is correct"
                echo -e "  • Ensure Pi SSH service is running"
                echo -e "  • Verify network connectivity"
                echo -e "  • SSH host key mismatch (script will auto-fix)"
                echo
                echo -e "${YELLOW}Error details:${NC}"
                echo "${ssh_output}" | head -5
                echo
                read -r -p "Press Enter to try again, or Ctrl+C to abort..."
            fi
        fi
        
        ((attempt++))
    done
    
    print_error "❌ Failed to copy SSH key after ${max_attempts} attempts"
    echo
    print_status "�️ Manual SSH key setup instructions:"
    echo -e "${CYAN}1. Connect to Pi manually:${NC} ssh ${PI_USER}@${PI_TARGET}"
    echo -e "${CYAN}2. Create .ssh directory:${NC} mkdir -p ~/.ssh && chmod 700 ~/.ssh"
    echo -e "${CYAN}3. Copy this key content to Pi ~/.ssh/authorized_keys:${NC}"
    echo
    echo -e "${YELLOW}$(cat ~/.ssh/id_ed25519.pub 2>/dev/null || cat ~/.ssh/id_rsa.pub 2>/dev/null || echo "No public key found" || true)${NC}"
    echo
    echo -e "${CYAN}4. Set permissions:${NC} chmod 600 ~/.ssh/authorized_keys"
    echo -e "${CYAN}5. Test deployment:${NC} ./push_to_pi.sh"
    echo
    return 1
}

# Function to show what will be synced
show_sync_preview() {
    print_status "📋 Files to be synchronized:"
    echo
    # The files rsync deploys, as paths inside the Pi's script directory
    local listing file
    listing=$(drift_deploy_files "${LOCAL_DIR}" || true)
    while IFS= read -r file; do
        if [[ -n "${file}" ]]; then
            echo -e "  ${CYAN}📄${NC} ${file}"
        fi
    done <<<"${listing}"
    echo
}

# Function to create remote directories
create_remote_directories() {
    print_status "📁 Creating Repo directory structure on Pi..."
    
    # Create Repo directory if it doesn't exist, then create project directory and lib subdirectory
    # shellcheck disable=SC2029
    if ssh "${PI_USER}@${PI_TARGET}" "mkdir -p /home/${PI_USER}/Repo && mkdir -p ${REMOTE_DIR} && mkdir -p ${REMOTE_DIR}lib" 2>/dev/null; then
        print_success "✅ Remote directories created/verified"
    else
        print_error "❌ Failed to create remote directories"
        exit 1
    fi
}

# Function to make the work directory of the drift check. It is removed when
# the script ends.
make_drift_dir() {
    if [[ -n "${DRIFT_DIR}" ]]; then
        return 0
    fi
    DRIFT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/deathstar-drift.XXXXXX") || return 1
    trap 'if [[ -n "${DRIFT_DIR}" ]]; then rm -rf "${DRIFT_DIR}"; fi' EXIT
}

# Function to compare the Pi with this repository. The result goes to <name>
# under the work directory (see drift_collect). Prints why and fails when the
# Pi cannot be read.
compare_with_pi() {
    local name="$1" outdir
    if ! make_drift_dir; then
        print_error "❌ Could not create a temporary directory"
        return 2
    fi
    outdir="${DRIFT_DIR}/${name}"
    rm -rf "${outdir}"
    if ! drift_collect "${LOCAL_DIR}" "${PI_USER}@${PI_TARGET}" "${REMOTE_DIR}" "${outdir}" "${DRIFT_SSH_OPTS[@]}"; then
        print_error "❌ Could not compare the Pi with this repository: ${DRIFT_ERROR:-unknown error}"
        return 2
    fi
}

# Function to print what compare_with_pi found, one line per kind of difference
show_drift_report() {
    local classified="$1" kind text
    while IFS='|' read -r kind text; do
        case "${kind}" in
            block) print_warning "⚠️ ${text}" ;;
            same) print_success "✅ ${text}" ;;
            *) print_status "ℹ️ ${text}" ;;
        esac
    done < <(drift_report_lines "${classified}" || true)
}

# Function to stop a push that would overwrite changes made on the Pi: files
# that differ from the repository and from the last verified push, or that
# exist only on the Pi. --force or a yes from the user lets the push go on; then
# rsync keeps the Pi's copies under backups/ on the Pi.
guard_against_overwrite() {
    local dir blocking problem stamp backup_dir answer=""
    print_status "🔎 Comparing the Pi's scripts with this repository..."
    compare_with_pi before || exit 1
    dir="${DRIFT_DIR}/before"

    # The push mirrors the repository into the Pi directory and deletes what the
    # repository does not have, so the directory must be the Death Star scripts
    if ! problem=$(drift_dir_problem "${dir}"); then
        print_error "❌ Refusing to deploy to ${REMOTE_DIR}: ${problem}"
        print_error "   A push replaces everything in that directory. Check the remote directory setting."
        exit 1
    fi

    show_drift_report "${dir}/classified"
    blocking=$(drift_blocking_count "${dir}/classified")
    if ((blocking == 0)); then
        return 0
    fi

    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    backup_dir="${REMOTE_DIR}backups/${stamp}"
    print_status "   To look at a Pi-side file: ssh ${PI_USER}@${PI_TARGET} cat ${REMOTE_DIR}<file>"
    if [[ "${FORCE_PUSH}" == "true" ]]; then
        print_warning "⚠️ --force: replacing those files. The Pi's copies are saved in ${backup_dir}/"
    elif [[ "${RUN_MODE}" == "quick" ]]; then
        print_error "❌ Stopped: this push would overwrite changes made on the Pi"
        print_error "   Review them with ./push_to_pi.sh --check-drift, or push anyway with --force"
        exit 1
    else
        print_status "⚠️ Deploying replaces them. The Pi's copies are saved in ${backup_dir}/ first. Continue? (y/N)"
        read -r answer || answer=""
        if [[ ! "${answer}" =~ ^[Yy]$ ]]; then
            print_warning "⚠️ Deployment cancelled - nothing was changed on the Pi"
            exit 0
        fi
    fi
    RSYNC_BACKUP_OPTS=("--backup" "--backup-dir=${backup_dir}")
}

# Function to perform the sync
sync_files() {
    print_status "🚀 Deploying Death Star Pi scripts to ${PI_USER}'s system..."
    
    # Create remote directories first
    create_remote_directories

    # Stop here when the Pi has changes this push would overwrite
    guard_against_overwrite

    print_status "📦 Syncing files by checksum (files dropped from the repository are removed on the Pi)..."

    # The Pi directory mirrors the repository. --delete removes what the
    # repository no longer has, but never the names drift_check.sh ignores,
    # backups/, MANIFEST.sha256 or LICENSE (which comes from the repository root).
    local -a base_opts=() excludes=()
    read -r -a base_opts <<<"${RSYNC_OPTIONS:--avz --progress}"
    mapfile -t excludes < <(drift_rsync_excludes || true)
    if rsync "${base_opts[@]}" --checksum --delete "${excludes[@]}" --exclude=/LICENSE "${RSYNC_BACKUP_OPTS[@]}" \
        "${LOCAL_DIR}/deathstar-pi-hole-setup/" "${PI_USER}@${PI_TARGET}:${REMOTE_DIR}" && \
        rsync "${base_opts[@]}" --checksum "${RSYNC_BACKUP_OPTS[@]}" \
        "${LOCAL_DIR}/LICENSE" "${PI_USER}@${PI_TARGET}:${REMOTE_DIR}"; then
        print_success "✅ Files synchronized successfully!"
    else
        print_error "❌ Sync failed!"
        exit 1
    fi
}

# Function to set permissions
set_permissions() {
    print_status "🔧 Setting executable permissions on scripts..."
    
    local perms="${SCRIPT_PERMISSIONS:-755}"
    # shellcheck disable=SC2029
    if ssh "${PI_USER}@${PI_TARGET}" "chmod ${perms} ${REMOTE_DIR}*.sh" 2>/dev/null; then
        print_success "✅ Script permissions set to ${perms}"
    else
        print_warning "⚠️ Could not set permissions (scripts may not be executable)"
    fi
}

# Function to verify the push by SHA-256, then record it on the Pi. Every file
# must match the repository, or no record is written.
verify_deployment() {
    local dir classified synced manifest="${DRIFT_MANIFEST_NAME:-MANIFEST.sha256}"
    print_status "🔎 Verifying the Pi's files against this repository (SHA-256)..."
    compare_with_pi after || exit 1
    dir="${DRIFT_DIR}/after"
    classified="${dir}/classified"
    if ! drift_in_sync "${classified}"; then
        print_error "❌ The Pi's files do not match this repository after the push:"
        show_drift_report "${classified}"
        print_error "   No push record was written. Run ./push_to_pi.sh again."
        exit 1
    fi
    synced=$(drift_count same "${classified}")
    print_success "✅ Verified: all ${synced} files on the Pi match this repository"
    if drift_write_manifest "${LOCAL_DIR}" "${dir}" "${PI_USER}@${PI_TARGET}" "${REMOTE_DIR}" "${DRIFT_SSH_OPTS[@]}"; then
        print_success "✅ Push recorded in ${REMOTE_DIR}${manifest}"
    else
        print_warning "⚠️ Could not write ${manifest}. The next push will ask before replacing files that differ."
    fi
}

# Function for --check-drift: tells whether the Pi's scripts match this
# repository. Exit status: 0 they match, 1 they differ or nothing is deployed,
# 2 the Pi could not be checked.
check_drift_only() {
    local dir classified blocking
    get_pi_config
    print_status "🔎 Comparing the Pi's scripts with this repository (SHA-256)..."
    compare_with_pi check || exit 2
    dir="${DRIFT_DIR}/check"
    classified="${dir}/classified"
    if drift_meta "${dir}" nodir >/dev/null; then
        print_warning "⚠️ Nothing is deployed to ${REMOTE_DIR} yet"
        print_status "   Run ./push_to_pi.sh to deploy"
        exit 1
    fi
    show_drift_report "${classified}"
    if drift_in_sync "${classified}"; then
        print_success "✅ The Pi's scripts match this repository"
        exit 0
    fi
    blocking=$(drift_blocking_count "${classified}")
    if ((blocking > 0)); then
        print_warning "⚠️ The Pi has changes that a push would overwrite"
        print_status "   To look at a Pi-side file: ssh ${PI_USER}@${PI_TARGET} cat ${REMOTE_DIR}<file>"
        print_status "   ./push_to_pi.sh asks first; --force replaces them and keeps the Pi's copies in backups/"
    else
        print_status "   ./push_to_pi.sh brings the Pi up to date"
    fi
    exit 1
}

# Function to add the drift result to --status. It never stops the script.
show_drift_summary() {
    local dir classified
    echo
    print_status "🔎 Pi scripts compared with this repository:"
    if ! compare_with_pi status; then
        return 0
    fi
    dir="${DRIFT_DIR}/status"
    classified="${dir}/classified"
    if drift_meta "${dir}" nodir >/dev/null; then
        print_warning "⚠️ Nothing is deployed to ${REMOTE_DIR} yet"
        return 0
    fi
    show_drift_report "${classified}"
    if drift_in_sync "${classified}"; then
        print_success "✅ The Pi's scripts match this repository"
    else
        print_status "   Next steps: ./push_to_pi.sh --check-drift"
    fi
}

# Function to show remote status
show_remote_status() {
    print_status "📊 Remote Death Star Pi status:"
    echo
    
    # Show files on remote
    print_status "📁 Files on Death Star Core:"
    local ssh_output
    # shellcheck disable=SC2029
    ssh_output=$(ssh "${PI_USER}@${PI_TARGET}" "ls -la ${REMOTE_DIR}*.sh 2>/dev/null || true" || true) || true
    echo "${ssh_output}" | while read -r line; do
        [[ -n "${line}" ]] && echo "  ${line}"
    done
    
    echo
    print_status "🎯 Ready to execute on Death Star Pi:"
    echo -e "  🎯 Ready to execute on Death Star Pi:"
    echo -e "  ssh ${PI_USER}@${PI_TARGET}"
    echo -e "  cd ${REMOTE_DIR}"
    echo -e "  ${GREEN}./setup.sh${NC}"
}

# Function to validate local directory
validate_local_directory() {
    print_status "🔍 Validating local directory..."
    print_status "📁 Current directory: ${LOCAL_DIR}"
    
    if [[ ! -f "${LOCAL_DIR}/deathstar-pi-hole-setup/setup.sh" ]] || [[ ! -f "${LOCAL_DIR}/deathstar-pi-hole-setup/remove.sh" ]]; then
        print_error "❌ Not in Death Star Pi setup directory!"
        print_error "   Required files not found in: ${LOCAL_DIR}/deathstar-pi-hole-setup/"
        print_error "   Please run this script from the deathstar-pi-hole-setup directory"
        exit 1
    fi
    
    print_success "✅ Local directory validated"
}

# Function to offer quick SSH
offer_ssh() {
    echo
    print_status "💫 Would you like to SSH to the Death Star Pi now? (y/N)"
    read -r response
    if [[ "${response}" =~ ^[Yy]$ ]]; then
        print_status "🚀 Connecting to Death Star Pi..."
        ssh "${PI_USER}@${PI_TARGET}" -t "cd ${REMOTE_DIR} && bash"
    fi
}

# Main execution
main() {
    validate_local_directory
    get_pi_config
    show_banner
    
    check_connectivity
    check_ssh_access
    show_sync_preview
    
    # Confirm deployment
    print_status "🤖 Deploy to Death Star Pi system? (Y/n)"
    read -r confirm
    if [[ "${confirm}" =~ ^[Nn]$ ]]; then
        print_warning "⚠️ Deployment cancelled"
        exit 0
    fi
    
    sync_files
    set_permissions
    verify_deployment
    show_remote_status
    offer_ssh
    
    echo
    print_success "🌟 Death Star Pi deployment complete!"
    print_success "   The rebellion's plans have been delivered to ${PI_USER}! 🤖⭐"
}

# Function to show the help text
show_help() {
    echo "Death Star Pi Deployment Script"
    echo
    echo "Usage: $0 [option]"
    echo
    echo "Features:"
    echo "  • Auto-detects local directory"
    echo "  • Prompts for Pi IP address (with default)"
    echo "  • Creates Repo directory structure automatically"
    echo "  • Auto-detects existing SSH keys (no prompts if working)"
    echo "  • Offers to set up SSH keys automatically"
    echo "  • Syncs files and sets permissions"
    echo "  • Compares the Pi with this repository before and after a push (drift check)"
    echo "  • Warns about multiple SSH login prompts"
    echo
    echo "Options:"
    echo "  (none)          Interactive deployment with preview"
    echo "  --quick         Quick deployment: no preview or confirmation (still asks the Pi's address and user; stops if the Pi has changes)"
    echo "  --force         Replace files changed on the Pi without asking (copies kept in backups/)"
    echo "  --check-drift   Compare the Pi's scripts with this repository, change nothing"
    echo "                  (exit 0 they match, 1 they differ, 2 the Pi could not be checked)"
    echo "  --ssh           SSH directly to Death Star Pi"
    echo "  --status        Show remote file status and the drift result"
    echo "  --help          Show this help"
    echo
    echo "Drift check:"
    echo "  • Before replacing anything the Pi's files are compared with this repository by SHA-256"
    echo "  • A file changed on the Pi since the last push is never replaced silently:"
    echo "    you are asked, --quick stops, and --force keeps the Pi's copy in backups/ on the Pi"
    echo "  • Files dropped from the repository are removed from the Pi; backups/ and MANIFEST.sha256 are kept"
    echo "  • After the push the Pi's files are verified and recorded in MANIFEST.sha256"
    echo "  • The first push to a Pi without MANIFEST.sha256 asks about every file that differs"
    echo "  • On the Pi: cd <remote dir> && sha256sum -c --quiet MANIFEST.sha256"
    echo
    echo "Setup:"
    echo "  1. Run script from deathstar-pi-hole-setup directory"
    echo "  2. Enter Pi IP address (or press Enter for default)"
    echo "  3. Enter your Pi username when prompted"
    echo "  4. Choose to set up SSH keys (recommended for easier access)"
    echo "  5. Script will create /home/[user]/Repo/deathstar-pi-hole-setup/"
    echo "  6. Files are synced and ready for ./setup.sh"
    echo
    echo "SSH Key Setup:"
    echo "  • Automatically detects if SSH keys are already working"
    echo "  • Skips prompts if passwordless authentication is active"
    echo "  • Automatically generates SSH key if none exists"
    echo "  • Copies key to Pi for passwordless authentication"
    echo "  • Eliminates multiple password prompts during deployment"
}

# Function to read the command line. The first mode option wins; --force can
# be added to any of them. An unknown option stops the script (exit 64) before
# it touches the Pi.
parse_args() {
    local arg
    for arg in "$@"; do
        case "${arg}" in
            --quick | -q) RUN_MODE="${RUN_MODE:-quick}" ;;
            --ssh | -s) RUN_MODE="${RUN_MODE:-ssh}" ;;
            --status) RUN_MODE="${RUN_MODE:-status}" ;;
            --check-drift) RUN_MODE="${RUN_MODE:-check-drift}" ;;
            --force) FORCE_PUSH="true" ;;
            --help | -h)
                show_help
                exit 0
                ;;
            -*)
                print_error "❌ Unknown option: ${arg} (see $0 --help)"
                exit 64
                ;;
            *) ;;
        esac
    done
}

# Handle command line arguments
parse_args "$@"
case "${RUN_MODE}" in
    quick)
        validate_local_directory
        get_pi_config
        show_banner
        check_connectivity
        sync_files
        set_permissions
        verify_deployment
        print_success "🚀 Quick deployment complete!"
    ;;
    ssh)
        get_pi_config
        check_connectivity
        ssh "${PI_USER}@${PI_TARGET}" -t "cd ${REMOTE_DIR} && bash"
    ;;
    status)
        get_pi_config
        check_connectivity
        show_drift_summary
        show_remote_status
    ;;
    check-drift)
        check_drift_only
    ;;
    *)
        main
    ;;
esac
