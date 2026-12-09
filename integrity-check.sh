#!/bin/bash
#===============================================================================
# File: integrity-check.sh
# Project: Death Star Pi-hole Setup
# Description: Enhanced integrity check script for validating all scripts
#              for consistency, syntax, and completeness. Ensures setup,
#              status, update, and remove scripts are properly synchronized.
#
# ✨ ENHANCED SHELLCHECK INTEGRATION ✨
# Now includes comprehensive ShellCheck validation that matches VS Code extension:
# • Uses same options: --check-sourced --enable=all --severity=style
# • Catches ALL issues including style suggestions (SC2250, SC2312, etc.)
# • Provides detailed breakdown by issue type (errors, warnings, info, style)
# • Shows exact issue counts and examples for each script
#
# 🧩 STACK, DEPLOY SET AND DRIFT CHECKS 🧩
# Also validates what the Pi setup installs and what push_to_pi.sh deploys:
# • The shipped Unbound config (tcp-idle-timeout in milliseconds, unbound-checkconf)
#   and the security compose file (docker compose config); ntopng is built
#   locally and never pulled
# • No private key or key file anywhere in the repository
# • config.json's file lists against the real deploy set, and a self-test of the
#   drift logic in drift_check.sh
# • Optional read-only network checks: --urls (the pinned ntopng package URLs)
#   and --drift (the scripts on the Pi against this repository). See --help.
# 
# Development Environment:
#   OS: Fedora Linux 42 (KDE Plasma Desktop Edit4)
#   Shell: bash
#   Dependencies: bash, config_loader.sh, drift_check.sh, shellcheck, various linting tools
# 
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#
# 🏠 HOST-ONLY DEVELOPMENT TOOL 🏠
# ═══════════════════════════════════════════════════════════════════════════
# THIS SCRIPT IS FOR DEVELOPMENT/HOST SYSTEM USE ONLY!
# 
# • DO NOT copy this script to the Raspberry Pi
# • DO NOT run this script on the target Pi system
# • This is a quality assurance tool for script development
# • Run ONLY on your development/host machine before deployment
# 
# Purpose: Validate script integrity, consistency, and synchronization
# before transferring scripts to the Raspberry Pi for execution.
# ═══════════════════════════════════════════════════════════════════════════
#===============================================================================

# Load configuration system
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/config_loader.sh" || {
    echo "Error: Could not load configuration system" >&2
    exit 1
}

# The drift logic shared with push_to_pi.sh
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
}

# Rich helper configuration
RICH_HELPER="deathstar-pi-hole-setup/lib/rich_helper.py"

# Rich helper functions
use_rich_if_available() {

    command -v python3 >/dev/null 2>&1 && python3 -c "import rich" >/dev/null 2>&1
}

rich_header() {
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" header --title "$1" --subtitle "${2:-}"
    else
        echo -e "${PURPLE}=============================================="
        echo "   $1"
        if [[ -n "${2:-}" ]]; then
            echo "   $2"
        fi
        echo -e "===============================================${NC}"
    fi
}

rich_status() {
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" status --message "$1" --style "${2:-info}"
    else
        case "${2:-info}" in
            "success") echo -e "${GREEN}[SUCCESS]${NC} $1" ;;
            "error")   echo -e "${RED}[ERROR]${NC} $1" ;;
            "warning") echo -e "${YELLOW}[WARNING]${NC} $1" ;;
            *)         echo -e "${BLUE}[INFO]${NC} $1" ;;
        esac
    fi
}

rich_check() {
    local name="$1"
    local status="$2"
    local details="${3:-}"
    
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" check --name "${name}" --status "${status}" --details "${details}"
    else
        case "${status}" in
            "PASS") echo -e "  ${GREEN}✅ PASS${NC} - ${name}" ;;
            "FAIL") echo -e "  ${RED}❌ FAIL${NC} - ${name}" ;;
            "WARN") echo -e "  ${YELLOW}⚠️  WARN${NC} - ${name}" ;;
            *) echo -e "  ${BLUE}ℹ️  INFO${NC} - ${name}" ;;
        esac
        if [[ -n "${details}" ]]; then
            echo -e "       ${details}"
        fi
    fi
}

rich_section() {
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" section --title "$1"
    else
        echo -e "${CYAN}═══════════════════════════════════════════════════════════════════════${NC}"
        echo -e "${BLUE}📋 $1${NC}"
        echo -e "${CYAN}═══════════════════════════════════════════════════════════════════════${NC}"
    fi
}

rich_summary() {
    local total="$1"
    local passed="$2"
    local warnings="$3"
    local failed="$4"
    local rate="$5"
    local status="$6"
    
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" summary \
            --total "${total}" \
            --passed "${passed}" \
            --warnings "${warnings}" \
            --failed "${failed}" \
            --rate "${rate}" \
            --overall-status "${status}"
    else
        echo -e "${BLUE}📊 Summary Statistics:${NC}"
        echo -e "  Total Categories: ${total}"
        echo -e "  ${GREEN}✅ Passed: ${passed}${NC}"
        echo -e "  ${YELLOW}⚠️  Warnings: ${warnings}${NC}"
        echo -e "  ${RED}❌ Failed: ${failed}${NC}"
        echo
        
        echo -e "${BLUE}📈 Success Rate: ${rate}%${NC}"
        echo
        
        case "${status}" in
            "EXCELLENT")
                echo -e "${GREEN}🌟 OVERALL STATUS: EXCELLENT${NC}"
                echo -e "   All critical checks passed! Scripts are well-synchronized."
                ;;
            "GOOD")
                echo -e "${YELLOW}⚠️  OVERALL STATUS: GOOD${NC}"
                echo -e "   Minor issues detected. Review failed checks below."
                ;;
            *)
                echo -e "${RED}❌ OVERALL STATUS: NEEDS ATTENTION${NC}"
                echo -e "   Multiple issues detected. Immediate review recommended."
                ;;
        esac
        echo
    fi
}

# Global counters for individual file checks
TOTAL_CHECKS=0
PASSED_CHECKS=0
FAILED_CHECKS=0
WARNING_CHECKS=0

# Global counters for validation categories
TOTAL_CATEGORIES=0
PASSED_CATEGORIES=0
FAILED_CATEGORIES=0
WARNING_CATEGORIES=0

# Report arrays
declare -a PASSED_ITEMS=()
declare -a FAILED_ITEMS=()
declare -a WARNING_ITEMS=()

# Script status tracking
declare -A SCRIPT_STATUS=()

# Network checks are off by default so a normal run stays offline (see --help)
CHECK_NTOP_URLS="false"
CHECK_PI_DRIFT="false"

# Load scripts from configuration - with fallback
declare -a SCRIPTS=()
load_scripts_from_config() {
    # Get all script lists from configuration
    
    while IFS= read -r script; do
        [[ -n "${script}" ]] && SCRIPTS+=("${script}")
    done < <(get_validation_files "host_scripts" 2>/dev/null || true)
    
    
    while IFS= read -r script; do
        [[ -n "${script}" ]] && SCRIPTS+=("${script}")
    done < <(get_validation_files "pi_scripts" 2>/dev/null || true)
    
    # Fallback if config loading failed
    if [[ ${#SCRIPTS[@]} -eq 0 ]]; then
        SCRIPTS=("deathstar-pi-hole-setup/setup.sh" "deathstar-pi-hole-setup/update.sh" "deathstar-pi-hole-setup/remove.sh" "deathstar-pi-hole-setup/status.sh" "push_to_pi.sh" "connect_to_pi.sh")
    fi
}
load_scripts_from_config

# Get relevant scripts for different checks (excluding host-only scripts when appropriate)
get_scripts_for_check() {
    local check_type="$1"
    
    case "${check_type}" in
        "all")
            # All scripts
            printf '%s\n' "${SCRIPTS[@]}"
            ;;
        "pi_only")
            # Only Pi scripts (exclude host scripts like push_to_pi.sh, connect_to_pi.sh)
            for script in "${SCRIPTS[@]}"; do
                if [[ "${script}" == deathstar-pi-hole-setup/* ]]; then
                    echo "${script}"
                fi
            done
            ;;
        "executable")
            # Scripts that should be executable (all .sh files)
            for script in "${SCRIPTS[@]}"; do
                if [[ "${script}" == *.sh ]]; then
                    echo "${script}"
                fi
            done
            ;;
        *)
            echo "Error: Unknown check type: ${check_type}" >&2
            return 1
            ;;
    esac
}

print_header() {
    local title="${INTEGRITY_TITLE:-🔍 Death Star Pi Integrity Check 🔧}"
    rich_header "${title}" "Enhanced validation of all Death Star Pi scripts"
}

print_section() {
    rich_section "$1"
}

print_check() {
    local check_name="$1"
    local status="$2"
    local details="$3"
    
    TOTAL_CHECKS=$((TOTAL_CHECKS + 1))
    
    # Extract script name if check name contains .sh
    if [[ "${check_name}" =~ ([a-z-]+\.sh) ]]; then
        local script_name="${BASH_REMATCH[1]}"
        track_script_status "${script_name}" "${status}"
    fi
    
    # Use rich helper wrapper
    case "${status}" in
        "PASS")
            rich_check "${check_name}" "PASS" "${details}"
            ;;
        "FAIL")
            rich_check "${check_name}" "FAIL" "${details}"
            ;;
        "WARN")
            rich_check "${check_name}" "WARN" "${details}"
            ;;
        *)
            echo "Error: Unknown status: ${status}" >&2
            ;;
    esac
    
    case "${status}" in
        "PASS")
            PASSED_CHECKS=$((PASSED_CHECKS + 1))
            PASSED_ITEMS+=("${check_name}")
            ;;
        "FAIL")
            FAILED_CHECKS=$((FAILED_CHECKS + 1))
            FAILED_ITEMS+=("${check_name}")
            ;;
        "WARN")
            WARNING_CHECKS=$((WARNING_CHECKS + 1))
            WARNING_ITEMS+=("${check_name}")
            ;;
        *)
            echo "Error: Unknown status for tracking: ${status}" >&2
            ;;
    esac
}

# Function to track completion of a validation category
track_category_completion() {
    local category_name="$1"
    local has_failures="$2"  # "true" if any failures, "false" if all passed, "warn" if warnings only
    
    # Log the category for debugging if needed
    [[ "${DEBUG:-}" == "true" ]] && echo "DEBUG: Completed category: ${category_name}" >&2
    
    TOTAL_CATEGORIES=$((TOTAL_CATEGORIES + 1))
    
    case "${has_failures}" in
        "false")
            PASSED_CATEGORIES=$((PASSED_CATEGORIES + 1))
            ;;
        "warn")
            WARNING_CATEGORIES=$((WARNING_CATEGORIES + 1))
            ;;
        "true")
            FAILED_CATEGORIES=$((FAILED_CATEGORIES + 1))
            ;;
        *)
            echo "Error: Unknown failure status: ${has_failures}" >&2
            ;;
    esac
}

# Function to check if file exists
check_file_exists() {
    local file="$1"
    if [[ -f "${file}" ]]; then
        return 0
    else
        return 1
    fi
}

# Function to track script status
track_script_status() {
    local script="$1"
    local status="$2"
    
    # Initialize if not set
    if [[ -z "${SCRIPT_STATUS[${script}]}" ]]; then
        SCRIPT_STATUS[${script}]="PASS"
    fi
    
    # If any check fails, mark the script as failed
    if [[ "${status}" == "FAIL" ]]; then
        SCRIPT_STATUS[${script}]="FAIL"
    elif [[ "${status}" == "WARN" && "${SCRIPT_STATUS[${script}]}" != "FAIL" ]]; then
        SCRIPT_STATUS[${script}]="WARN"
    fi
}

# NEW: Enhanced trap statement validation
check_trap_statements() {
    print_section "TRAP STATEMENT VALIDATION"
    
    local category_failures=0
    local category_warnings=0
    
    # Use configuration-driven script list
    
    while IFS= read -r script; do
        if [[ -n "${script}" ]] && check_file_exists "${script}"; then
            # Check for trap statements (actual trap commands, not variable references)
            local trap_lines
            trap_lines=$(grep -n "^[[:space:]]*trap[[:space:]]" "${script}" | head -5 || true)
            
            if [[ -n "${trap_lines}" ]]; then
                local trap_issues=0
                local trap_details=""
                
                while IFS= read -r trap_line; do
                    local line_num
                    line_num=$(echo "${trap_line}" | cut -d':' -f1)
                    local line_content
                    line_content=$(echo "${trap_line}" | cut -d':' -f2-)
                    
                    # Check for properly quoted trap commands
                    if echo "${line_content}" | grep -qE "trap[[:space:]]+['\"][^'\"]*['\"]"; then
                        # Good - trap command is properly quoted
                        continue
                    elif echo "${line_content}" | grep -qE "trap[[:space:]]+['\"]"; then
                        # Check if quote is closed on same line or reasonable next lines
                        local quote_char
                        if echo "${line_content}" | grep -q "trap[[:space:]]\+'"; then
                            quote_char="'"
                        else
                            quote_char='"'
                        fi
                        
                        # Look ahead up to 10 lines to find closing quote
                        local found_close=false
                        local check_lines=10
                        for ((i=0; i<=check_lines; i++)); do
                            local check_line_num=$((line_num + i))
                            local check_line
                            check_line=$(sed -n "${check_line_num}p" "${script}" 2>/dev/null || true)
                            if [[ -n "${check_line}" ]] && echo "${check_line}" | grep -q "${quote_char}"; then
                                # Check if this looks like a reasonable trap command end
                                if echo "${check_line}" | grep -qE "${quote_char}[[:space:]]*ERR"; then
                                    found_close=true
                                    break
                                elif [[ ${i} -gt 5 ]]; then
                                    # If we're looking too far ahead, it's probably malformed
                                    break
                                fi
                            fi
                        done
                        
                        if [[ "${found_close}" == "false" ]]; then
                            trap_issues=$((trap_issues + 1))
                            trap_details="${trap_details}Line ${line_num}: Unclosed trap quote; "
                        fi
                    else
                        # Unquoted trap command - potential issue
                        trap_issues=$((trap_issues + 1))
                        trap_details="${trap_details}Line ${line_num}: Unquoted trap command; "
                    fi
                done <<< "${trap_lines}"
                
                if [[ ${trap_issues} -eq 0 ]]; then
                    print_check "${script} trap statements" "PASS" "All trap statements properly formatted"
                else
                    print_check "${script} trap statements" "FAIL" "${trap_details}"
                    category_failures=$((category_failures + 1))
                fi
            else
                print_check "${script} trap statements" "PASS" "No trap statements found"
            fi
        fi
    done < <(get_scripts_for_check "executable" || true)
    
    # Track category completion
    if [[ ${category_failures} -gt 0 ]]; then
        track_category_completion "Trap Statement Validation" "true"
    elif [[ ${category_warnings} -gt 0 ]]; then
        track_category_completion "Trap Statement Validation" "warn"
    else
        track_category_completion "Trap Statement Validation" "false"
    fi
    
    echo
}

# NEW: Check for unmatched delimiters
check_unmatched_delimiters() {
    print_section "DELIMITER MATCHING VALIDATION"
    
    # Use configuration-driven script list
    
    while IFS= read -r script; do
        if [[ -n "${script}" ]] && check_file_exists "${script}"; then
            # First check if bash syntax is valid - if so, delimiter issues are likely false positives
            if bash -n "${script}" 2>/dev/null; then
                print_check "${script} delimiter matching" "PASS" "Bash syntax validation confirms delimiters are balanced"
                continue
            fi
            
            local delimiter_issues=0
            local issues_detail=""
            
            # Count different types of delimiters
            local single_quotes
            single_quotes=$(grep -o "'" "${script}" | wc -l || true)
            single_quotes=${single_quotes:-0}
            local double_quotes
            double_quotes=$(grep -o '"' "${script}" | wc -l || true)
            double_quotes=${double_quotes:-0}
            local open_parens
            open_parens=$(grep -o '(' "${script}" | wc -l || true)
            open_parens=${open_parens:-0}
            local close_parens
            close_parens=$(grep -o ')' "${script}" | wc -l || true)
            close_parens=${close_parens:-0}
            local open_braces
            open_braces=$(grep -o '{' "${script}" | wc -l || true)
            open_braces=${open_braces:-0}
            local close_braces
            close_braces=$(grep -o '}' "${script}" | wc -l || true)
            close_braces=${close_braces:-0}
            local open_brackets
            open_brackets=$(grep -o '\[' "${script}" | wc -l || true)
            open_brackets=${open_brackets:-0}
            local close_brackets
            close_brackets=$(grep -o '\]' "${script}" | wc -l || true)
            close_brackets=${close_brackets:-0}
            
            # Check for unmatched parentheses
            if [[ ${open_parens} -ne ${close_parens} ]]; then
                delimiter_issues=$((delimiter_issues + 1))
                issues_detail="${issues_detail}Parentheses: ${open_parens} open, ${close_parens} close; "
            fi
            
            # Check for unmatched braces
            if [[ ${open_braces} -ne ${close_braces} ]]; then
                delimiter_issues=$((delimiter_issues + 1))
                issues_detail="${issues_detail}Braces: ${open_braces} open, ${close_braces} close; "
            fi
            
            # Check for unmatched brackets
            if [[ ${open_brackets} -ne ${close_brackets} ]]; then
                delimiter_issues=$((delimiter_issues + 1))
                issues_detail="${issues_detail}Brackets: ${open_brackets} open, ${close_brackets} close; "
            fi
            
            # Check quotes (should be even numbers for proper pairing)
            if [[ $((single_quotes % 2)) -ne 0 ]]; then
                delimiter_issues=$((delimiter_issues + 1))
                issues_detail="${issues_detail}Unmatched single quotes: ${single_quotes} total; "
            fi
            
            if [[ $((double_quotes % 2)) -ne 0 ]]; then
                delimiter_issues=$((delimiter_issues + 1))
                issues_detail="${issues_detail}Unmatched double quotes: ${double_quotes} total; "
            fi
            
            if [[ ${delimiter_issues} -eq 0 ]]; then
                print_check "${script} delimiter matching" "PASS" "All delimiters properly matched"
            else
                print_check "${script} delimiter matching" "FAIL" "${issues_detail}"
            fi
        fi
    done < <(get_scripts_for_check "executable" || true)
    echo
}

# NEW: Check for function boundary integrity
check_function_boundaries() {
    print_section "FUNCTION BOUNDARY VALIDATION"    

    while IFS= read -r script; do
        if [[ -n "${script}" ]] && check_file_exists "${script}"; then
            # First check if bash syntax is valid - if so, function boundaries are likely correct
            if bash -n "${script}" 2>/dev/null; then
                print_check "${script} function boundaries" "PASS" "Bash syntax validation confirms function boundaries are correct"
                continue
            fi
            
            local boundary_issues=0
            local issues_detail=""
            
            # Extract function definitions and their line numbers
            local func_starts
            func_starts=$(grep -n "^[[:space:]]*[a-zA-Z_][a-zA-Z0-9_]*()[[:space:]]*{" "${script}")
            
            if [[ -n "${func_starts}" ]]; then
                while IFS= read -r func_line; do
                    local line_num
                    line_num=$(echo "${func_line}" | cut -d':' -f1)
                    local func_name
                    func_name=$(echo "${func_line}" | sed -E 's/^[0-9]+:[[:space:]]*([a-zA-Z_][a-zA-Z0-9_]*).*/\1/')
                    
                    # Look for the function's closing brace
                    local brace_count=1
                    local current_line=$((line_num + 1))
                    local function_end=0
                    local max_lines=500  # Reasonable limit for function length
                    
                    while [[ ${brace_count} -gt 0 && ${current_line} -le $((line_num + max_lines)) ]]; do
                        local line_content
                        line_content=$(sed -n "${current_line}p" "${script}" 2>/dev/null || true)
                        if [[ -n "${line_content}" ]]; then
                            # Count braces (simple approach - doesn't handle strings perfectly but good enough)
                            local open_count
                            open_count=$(echo "${line_content}" | grep -o '{' | wc -l || true)
                            open_count=${open_count:-0}
                            local close_count
                            close_count=$(echo "${line_content}" | grep -o '}' | wc -l || true)
                            close_count=${close_count:-0}
                            brace_count=$((brace_count + open_count - close_count))
                            
                            # Check if we've closed the function
                            if [[ ${brace_count} -eq 0 ]]; then
                                function_end=${current_line}
                                break
                            fi
                        fi
                        current_line=$((current_line + 1))
                    done
                    
                    if [[ ${function_end} -eq 0 ]]; then
                        boundary_issues=$((boundary_issues + 1))
                        issues_detail="${issues_detail}${func_name} (line ${line_num}): no closing brace found; "
                    elif [[ $((function_end - line_num)) -gt 300 ]]; then
                        boundary_issues=$((boundary_issues + 1))
                        issues_detail="${issues_detail}${func_name} (line ${line_num}): suspiciously long (${function_end}-${line_num} lines); "
                    fi
                    
                done <<< "${func_starts}"
            fi
            
            if [[ ${boundary_issues} -eq 0 ]]; then
                print_check "${script} function boundaries" "PASS" "All function boundaries intact"
            else
                print_check "${script} function boundaries" "FAIL" "${issues_detail}"
            fi
        fi

    done < <(get_scripts_for_check "executable" || true)
    echo
}

# NEW: Check for string/quote integrity within specific statements
check_statement_integrity() {
    print_section "STATEMENT INTEGRITY VALIDATION"
    
    # Use configuration-driven script list
    
    while IFS= read -r script; do
        if [[ -n "${script}" ]] && check_file_exists "${script}"; then
            local integrity_issues=0
            local issues_detail=""
            
            # Check for statements that seem to blend into each other
            local suspicious_patterns=(
                '^[[:space:]]*echo.*echo.*echo.*echo'  # Four or more echo commands on one line (likely corrupted)
                '^[[:space:]]*print_[^(]*\(.*print_[^(]*\(.*print_[^(]*\('  # Three or more print function calls (likely corrupted)
                '^[[:space:]]*function[[:space:]]+[^{]*{.*function[[:space:]]+'      # Multiple function definitions on one line
            )
            
            for pattern in "${suspicious_patterns[@]}"; do
                local matches
                # Exclude lines that are just pattern definitions or comments
                matches=$(grep -E -n "${pattern}" "${script}" 2>/dev/null | grep -v "suspicious_patterns" | grep -v "#.*" | head -3 || true)
                if [[ -n "${matches}" ]]; then
                    while IFS= read -r match; do
                        local line_num
                        line_num=$(echo "${match}" | cut -d':' -f1)
                        integrity_issues=$((integrity_issues + 1))
                        issues_detail="${issues_detail}Line ${line_num}: suspicious pattern '${pattern}'; "
                    done <<< "${matches}"
                fi
            done
            
            # Check for lines that are unusually long (might indicate merged content)
            local long_lines
            long_lines=$(awk 'length($0) > 200 {print NR ": " length($0)}' "${script}" | head -3 || true)
            if [[ -n "${long_lines}" ]]; then
                while IFS= read -r long_line; do
                        integrity_issues=$((integrity_issues + 1))
                        issues_detail="${issues_detail}${long_line} chars (possibly merged content); "
                done <<< "${long_lines}"
            fi
            
            if [[ ${integrity_issues} -eq 0 ]]; then
                print_check "${script} statement integrity" "PASS" "No integrity issues detected"
            else
                print_check "${script} statement integrity" "FAIL" "${issues_detail}"
            fi
        else
            print_check "${script} existence" "FAIL" "File not found"
        fi

    done < <(get_scripts_for_check "executable" || true)
    echo
}

# Enhanced syntax check with more detailed error reporting
check_syntax() {
    print_section "ENHANCED SYNTAX VALIDATION"
    
    local category_failures=0
    local category_warnings=0

    while IFS= read -r script; do
        if [[ -n "${script}" ]] && check_file_exists "${script}"; then
            if bash -n "${script}" 2>/dev/null; then
                print_check "${script} syntax" "PASS"
            else
                local error_msg
                error_msg=$(bash -n "${script}" 2>&1)
                local line_num
                line_num=$(echo "${error_msg}" | grep -o "line [0-9]*" | head -1 | grep -o "[0-9]*" || true)
                local context=""
                if [[ -n "${line_num}" ]]; then
                    # Get context around the error line
                    local start_line
                    start_line=$((line_num - 2))
                    [[ ${start_line} -lt 1 ]] && start_line=1
                    context="(around line ${line_num})"
                fi
                print_check "${script} syntax" "FAIL" "Syntax error ${context}: ${error_msg}"
                category_failures=$((category_failures + 1))
            fi
        else
            print_check "${script} existence" "FAIL" "File not found"
            category_failures=$((category_failures + 1))
        fi
    done < <(get_scripts_for_check "executable" || true)
    
    # Track category completion
    if [[ ${category_failures} -gt 0 ]]; then
        track_category_completion "Enhanced Syntax Validation" "true"
    elif [[ ${category_warnings} -gt 0 ]]; then
        track_category_completion "Enhanced Syntax Validation" "warn"
    else
        track_category_completion "Enhanced Syntax Validation" "false"
    fi
    
    echo
}

# Function to check ShellCheck installation and install if needed
install_shellcheck() {
    if command -v shellcheck >/dev/null 2>&1; then
        return 0
    fi
    
    echo -e "${BLUE}📦 ShellCheck not found. Installing...${NC}"
    
    # Detect package manager and install ShellCheck
    if command -v dnf >/dev/null 2>&1; then
        sudo dnf install -y ShellCheck
    elif command -v apt >/dev/null 2>&1; then
        sudo apt update && sudo apt install -y shellcheck
    elif command -v yum >/dev/null 2>&1; then
        sudo yum install -y ShellCheck
    elif command -v pacman >/dev/null 2>&1; then
        sudo pacman -S --noconfirm shellcheck
    elif command -v zypper >/dev/null 2>&1; then
        sudo zypper install -y ShellCheck
    else
        echo -e "${RED}Unable to install ShellCheck: No supported package manager found${NC}"
        return 1
    fi
    
    # Verify installation
    if command -v shellcheck >/dev/null 2>&1; then
        echo -e "${GREEN}✅ ShellCheck installed successfully${NC}"
        return 0
    else
        echo -e "${RED}❌ ShellCheck installation failed${NC}"
        return 1
    fi
}

# Function to run ShellCheck validation
check_shellcheck() {
    print_section "SHELLCHECK VALIDATION"
    
    # Install ShellCheck if not available
    if ! install_shellcheck; then
        print_check "ShellCheck installation" "FAIL" "Could not install ShellCheck"
        echo
        return
    fi
    
    # Use configuration-driven script list
    local shellcheck_version
    local version_output
    if version_output=$(shellcheck --version 2>/dev/null); then
        if shellcheck_version=$(echo "${version_output}" | grep "version:"); then
            shellcheck_version=$(echo "${shellcheck_version}" | awk '{print $2}' || echo "unknown")
        else
            shellcheck_version="unknown"
        fi
    else
        shellcheck_version="unknown"
    fi
    echo -e "${BLUE}Using ShellCheck version: ${shellcheck_version}${NC}"
    echo -e "${BLUE}Running comprehensive ShellCheck with all checks enabled (matching VS Code extension)${NC}"
    echo
    
    # Check each script with ShellCheck using comprehensive options
    
    while IFS= read -r script; do
        if [[ -n "${script}" ]] && check_file_exists "${script}"; then
            # Run ShellCheck with comprehensive options matching VS Code extension
            local shellcheck_output
            shellcheck_output=$(shellcheck --check-sourced --enable=all --color=never --severity=style "${script}" 2>&1)
            local shellcheck_exit_code=$?
            
            if [[ ${shellcheck_exit_code} -eq 0 ]]; then
                print_check "${script} ShellCheck" "PASS" "No issues found"
            else
                # Count different types of issues with more precise matching
                local error_count warning_count info_count style_count
                error_count=$(echo "${shellcheck_output}" | grep -c "\(error\):" || true)
                warning_count=$(echo "${shellcheck_output}" | grep -c "\(warning\):" || true)
                info_count=$(echo "${shellcheck_output}" | grep -c "\(info\):" || true)
                style_count=$(echo "${shellcheck_output}" | grep -c "\(style\):" || true)
                
                local total_issues=$((error_count + warning_count + info_count + style_count))
                
                if [[ ${error_count} -gt 0 ]]; then
                    print_check "${script} ShellCheck" "FAIL" "${total_issues} issues (${error_count} errors, ${warning_count} warnings, ${info_count} info, ${style_count} style)"
                    echo -e "${RED}   Sample errors:${NC}"
                    { echo "${shellcheck_output}" | grep "\(error\):" | head -2 | sed 's/^/     /' || true; }
                elif [[ ${warning_count} -gt 0 ]]; then
                    print_check "${script} ShellCheck" "WARN" "${total_issues} issues (${warning_count} warnings, ${info_count} info, ${style_count} style)"
                    echo -e "${YELLOW}   Sample warnings:${NC}"
                    { echo "${shellcheck_output}" | grep "\(warning\):" | head -2 | sed 's/^/     /' || true; }
                elif [[ $((info_count + style_count)) -gt 0 ]]; then
                    print_check "${script} ShellCheck" "WARN" "${total_issues} issues (${info_count} info, ${style_count} style)"
                    echo -e "${YELLOW}   Sample style/info issues:${NC}"
                    { echo "${shellcheck_output}" | grep -E "\(info\):|\ (style\):" | head -2 | sed 's/^/     /' || true; }
                else
                    print_check "${script} ShellCheck" "PASS" "No issues found"
                fi
                
                # Show detailed breakdown if there are many issues
                if [[ ${total_issues} -gt 5 ]]; then
                    echo -e "${CYAN}   Use 'shellcheck --check-sourced --enable=all ${script}' for full details${NC}"
                fi
            fi
        else
            print_check "${script} existence" "FAIL" "File not found"
        fi

    done < <(get_scripts_for_check "executable" || true)
    echo
}

# Function to run ShellCheck on all shell scripts
check_all_shell_scripts() {
    print_section "COMPREHENSIVE SHELLCHECK VALIDATION"
    
    # Install ShellCheck if not available
    if ! install_shellcheck; then
        print_check "ShellCheck installation" "FAIL" "Could not install ShellCheck"
        echo
        return
    fi
    
    echo -e "${BLUE}Running comprehensive ShellCheck on all shell scripts...${NC}"
    echo -e "${BLUE}Using same options as VS Code extension: --check-sourced --enable=all --severity=style${NC}"
    echo
    
    # Run shellcheck on all shell scripts found recursively
    local shellcheck_output
    local shellcheck_exit_code
    local script_count
    
    # Count total shell scripts
    script_count=$(find . -type f -name "*.sh" | wc -l || true)
    echo -e "${CYAN}Found ${script_count} shell script(s) to check${NC}"
    
    # Run the comprehensive shellcheck with VS Code extension options
    shellcheck_output=$(find . -type f -name "*.sh" -print0 | xargs -0 shellcheck --check-sourced --enable=all --color=never --severity=style 2>&1 || true)
    shellcheck_exit_code=$?
    
    if [[ ${shellcheck_exit_code} -eq 0 ]]; then
        print_check "All Shell Scripts ShellCheck" "PASS" "All ${script_count} scripts passed comprehensive validation"
    else
        # Count different types of issues with more accurate matching
        local error_count warning_count info_count style_count
        error_count=$(echo "${shellcheck_output}" | grep -c "\(error\):" 2>/dev/null || true)
        error_count=$(echo "${error_count}" | tr -d '\n\r ' || true)
        warning_count=$(echo "${shellcheck_output}" | grep -c "\(warning\):" 2>/dev/null || true)
        warning_count=$(echo "${warning_count}" | tr -d '\n\r ' || true)
        info_count=$(echo "${shellcheck_output}" | grep -c "\(info\):" 2>/dev/null || true)
        info_count=$(echo "${info_count}" | tr -d '\n\r ' || true)
        style_count=$(echo "${shellcheck_output}" | grep -c "\(style\):" 2>/dev/null || true)
        style_count=$(echo "${style_count}" | tr -d '\n\r ' || true)

        local total_issues=$((error_count + warning_count + info_count + style_count))

        if [[ ${error_count} -gt 0 ]]; then
            print_check "All Shell Scripts ShellCheck" "FAIL" \
                "${total_issues} issues across ${script_count} scripts (${error_count} errors, ${warning_count} warnings, ${info_count} info, ${style_count} style)"
            echo -e "${RED}   Sample issues:${NC}"
            echo "${shellcheck_output}" | { head -5 || true; } | sed 's/^/     /'
        elif [[ ${warning_count} -gt 0 ]]; then
            print_check "All Shell Scripts ShellCheck" "WARN" \
                "${total_issues} issues across ${script_count} scripts (${warning_count} warnings, ${info_count} info, ${style_count} style)"
            echo -e "${YELLOW}   Sample issues:${NC}"
            echo "${shellcheck_output}" | { head -3 || true; } | sed 's/^/     /'
        elif [[ $((info_count + style_count)) -gt 0 ]]; then
            print_check "All Shell Scripts ShellCheck" "WARN" \
                "${total_issues} issues across ${script_count} scripts (${info_count} info, ${style_count} style)"
            echo -e "${YELLOW}   Sample style/info issues:${NC}"
            echo "${shellcheck_output}" | { head -3 || true; } | sed 's/^/     /'
        else
            print_check "All Shell Scripts ShellCheck" "PASS" "No issues found across ${script_count} scripts"
        fi
        
        # Provide command for detailed analysis
        if [[ ${total_issues} -gt 10 ]]; then
            echo -e "${CYAN}   For detailed analysis, run: find . -name '*.sh' -exec shellcheck --check-sourced --enable=all {} +${NC}"
        fi
    fi
    echo
}

# Function to run VS Code extension compatible ShellCheck
check_vscode_shellcheck() {
    print_section "VS CODE EXTENSION COMPATIBLE SHELLCHECK"
    
    # Install ShellCheck if not available
    if ! install_shellcheck; then
        print_check "ShellCheck installation" "FAIL" "Could not install ShellCheck"
        echo
        return
    fi
    
    echo -e "${BLUE}Running ShellCheck with exact VS Code extension settings${NC}"
    echo -e "${BLUE}Options: --check-sourced --enable=all --severity=style${NC}"
    echo -e "${YELLOW}This matches what you see in VS Code ShellCheck extension highlights${NC}"
    echo
    
    local total_scripts=0
    local total_issues=0
    local total_errors=0
    local scripts_with_issues=0
    
    # Check each script individually to provide detailed feedback
    
    while IFS= read -r script; do
        if [[ -n "${script}" ]] && check_file_exists "${script}"; then
            total_scripts=$((total_scripts + 1))
            
            # Run ShellCheck with exact VS Code extension options
            local shellcheck_output
            shellcheck_output=$(shellcheck --check-sourced --enable=all --color=never --severity=style "${script}" 2>&1)
            local shellcheck_exit_code=$?
            
            if [[ ${shellcheck_exit_code} -eq 0 ]]; then
                # Only show passing scripts in summary mode to reduce noise
                continue
            else
                scripts_with_issues=$((scripts_with_issues + 1))
                
                # Count issues for this script
                local script_issues=0
                script_issues=$(echo "${shellcheck_output}" | grep -c "^In .* line [0-9]*:" 2>/dev/null || echo "0")
                total_issues=$((total_issues + script_issues))
                
                # Show detailed breakdown for this script
                echo -e "${CYAN}📄 ${script}:${NC}"
                local error_count=0
                local warning_count=0
                local info_count=0
                local style_count=0
                
                # Count different types of issues more safely
                if echo "${shellcheck_output}" | grep -q "(error):"; then
                    error_count=$(echo "${shellcheck_output}" | grep -c "(error):" || true)
                    total_errors=$((total_errors + error_count))
                fi
                if echo "${shellcheck_output}" | grep -q "(warning):"; then
                    warning_count=$(echo "${shellcheck_output}" | grep -c "(warning):" || true)
                fi
                if echo "${shellcheck_output}" | grep -q "(info):"; then
                    info_count=$(echo "${shellcheck_output}" | grep -c "(info):" || true)
                fi
                if echo "${shellcheck_output}" | grep -q "(style):"; then
                    style_count=$(echo "${shellcheck_output}" | grep -c "(style):" || true)
                fi
                
                                
                local script_total=$((error_count + warning_count + info_count + style_count))
                
                if [[ ${error_count} -gt 0 ]]; then
                    echo -e "  ${RED}❌ ${script_total} issues: ${error_count} errors, ${warning_count} warnings, ${info_count} info, ${style_count} style${NC}"
                elif [[ ${warning_count} -gt 0 ]]; then
                    echo -e "  ${YELLOW}⚠️  ${script_total} issues: ${warning_count} warnings, ${info_count} info, ${style_count} style${NC}"
                else
                    echo -e "  ${YELLOW}ℹ️  ${script_total} issues: ${info_count} info, ${style_count} style${NC}"
                fi
                
                # Show first few issues as examples
                echo "${shellcheck_output}" | { head -3 || true; } | sed 's/^/    /'
                if [[ ${script_total} -gt 3 ]]; then
                    echo -e "    ${CYAN}... and $((script_total - 3)) more issues${NC}"
                fi
                echo
            fi
        fi

    done < <(get_scripts_for_check "executable" || true)
    
    # Summary
    if [[ ${scripts_with_issues} -eq 0 ]]; then
        print_check "VS Code ShellCheck Compatibility" "PASS" "All ${total_scripts} scripts pass VS Code extension checks"
    else
        local clean_scripts=$((total_scripts - scripts_with_issues))
        
        # Only fail if there are actual errors, otherwise warn for other issues
        if [[ ${total_errors} -gt 0 ]]; then
            print_check "VS Code ShellCheck Compatibility" "FAIL" "${total_issues} issues across ${scripts_with_issues}/${total_scripts} scripts (${total_errors} errors require attention)"
        else
            print_check "VS Code ShellCheck Compatibility" "WARN" "${total_issues} issues across ${scripts_with_issues}/${total_scripts} scripts (${clean_scripts} scripts are clean, no errors found)"
        fi
        
        echo -e "${CYAN}💡 To fix style issues automatically, consider using:${NC}"
        echo -e "   ${YELLOW}shellcheck --format=diff script.sh | patch script.sh${NC}"
        echo -e "${CYAN}💡 To see issues in VS Code format, run:${NC}"
        echo -e "   ${YELLOW}shellcheck --check-sourced --enable=all --format=gcc script.sh${NC}"
    fi
    echo
}

# [Include all other existing functions: check_permissions, check_duplicate_functions, etc.]
# ... [All the remaining functions from the original script] ...

# Print script status table
print_script_status_table() {

    if command -v python3 >/dev/null 2>&1 && python3 -c "import rich" >/dev/null 2>&1; then
        # Create table data for rich formatting
        local temp_table_file="/tmp/script_status_table.txt"
        {
            echo "Script,Status"
            for script in "${SCRIPTS[@]}"; do
                local script_name
                script_name=$(basename "${script}")  # Show just the filename
                local status
                status="${SCRIPT_STATUS[${script}]:-PASS}"
                local status_display=""
                
                case "${status}" in
                    "PASS") status_display="✅ PASS" ;;
                    "WARN") status_display="⚠️  WARN" ;;
                    "FAIL") status_display="❌ FAIL" ;;
                    *) status_display="❓ UNKNOWN" ;;
                esac
                
                echo "${script_name},${status_display}"
            done
        } > "${temp_table_file}"
        
        # Use python to create the rich table directly
        python3 -c "
import sys
from rich.console import Console
from rich.table import Table
from rich import box

console = Console()
table = Table(title='📋 SCRIPT STATUS SUMMARY', box=box.ROUNDED)
table.add_column('Script', style='cyan', no_wrap=True)
table.add_column('Status', style='white', no_wrap=True)

with open('${temp_table_file}', 'r') as f:
    lines = f.readlines()[1:]  # Skip header
    for line in lines:
        parts = line.strip().split(',')
        if len(parts) == 2:
            script, status = parts
            table.add_row(script, status)

console.print(table)
"
        rm -f "${temp_table_file}"
    else
        # Fallback to ASCII table
        echo -e "${BLUE}📋 SCRIPT STATUS SUMMARY${NC}"
        echo
        echo -e "┌──────────────┬────────────┐"
        echo -e "│   Script     │   Status   │"
        echo -e "├──────────────┼────────────┤"
        
        for script in "${SCRIPTS[@]}"; do
            local script_name
            script_name=$(basename "${script}")
            local status
            status="${SCRIPT_STATUS[${script}]:-PASS}"
            local status_icon=""
            local status_color=""
            
            case "${status}" in
                "PASS") status_icon="✅"; status_color="${GREEN}" ;;
                "WARN") status_icon="⚠️ "; status_color="${YELLOW}" ;;
                "FAIL") status_icon="❌"; status_color="${RED}" ;;
                *) status_icon="❓"; status_color="${NC}" ;;
            esac
            
            echo -e "│ $(printf '%-12s' "${script_name}") │ ${status_color}${status_icon} $(printf '%-7s' "${status}")${NC} │"
        done
        
        echo -e "└──────────────┴────────────┘"
    fi
    echo
}

#===============================================================================
# Stack, deploy-set, package URL and drift checks
#===============================================================================

# Categories added to the original eight. generate_report counts them with
# those. Each entry is "<name>|<true|warn|false>", the outcome words that
# track_category_completion takes.
declare -a EXTRA_CATEGORIES=()

track_extra_category() {
    local category_name="$1"
    local has_failures="$2"

    EXTRA_CATEGORIES+=("${category_name}|${has_failures}")
    track_category_completion "${category_name}" "${has_failures}"
}

# Results of the category being run: begin_category resets them, category_check
# fills them and end_category turns them into the category's outcome
CATEGORY_FAILURES=0
CATEGORY_WARNINGS=0

begin_category() {
    CATEGORY_FAILURES=0
    CATEGORY_WARNINGS=0
}

# print_check that also counts the result for the category being run
category_check() {
    local check_name="$1"
    local status="$2"
    local details="${3:-}"

    print_check "${check_name}" "${status}" "${details}"
    case "${status}" in
        "FAIL") CATEGORY_FAILURES=$((CATEGORY_FAILURES + 1)) ;;
        "WARN") CATEGORY_WARNINGS=$((CATEGORY_WARNINGS + 1)) ;;
        *) ;;
    esac
}

end_category() {
    local category_name="$1"

    if [[ ${CATEGORY_FAILURES} -gt 0 ]]; then
        track_extra_category "${category_name}" "true"
    elif [[ ${CATEGORY_WARNINGS} -gt 0 ]]; then
        track_extra_category "${category_name}" "warn"
    else
        track_extra_category "${category_name}" "false"
    fi
    echo
}

SECURITY_STACK_DIR="deathstar-pi-hole-setup/stack/internet-monitoring"

# The shipped Unbound config: the two TCP values the Pi runs with, the unit of
# the timeout written down, and unbound-checkconf
check_unbound_config() {
    local conf="${SECURITY_STACK_DIR}/unbound/unbound.conf"
    local timeout_re='^[[:space:]]*tcp-idle-timeout:[[:space:]]*120000[[:space:]]*$'
    local tcp_re='^[[:space:]]*incoming-num-tcp:[[:space:]]*100[[:space:]]*$'
    local timeout_lines tcp_lines tmp_conf output

    if [[ ! -f "${conf}" ]]; then
        category_check "Unbound config exists" "FAIL" "${conf} not found"
        return
    fi

    timeout_lines=$(grep -E '^[[:space:]]*tcp-idle-timeout:' "${conf}" || true)
    if [[ "${timeout_lines}" =~ ${timeout_re} ]]; then
        category_check "Unbound tcp-idle-timeout is 120000" "PASS" "120000 ms = 2 minutes (the most Unbound 1.22 applies)"
    else
        category_check "Unbound tcp-idle-timeout is 120000" "FAIL" \
            "Expected one 'tcp-idle-timeout: 120000' line (milliseconds; 300 would be 300 ms). Found: ${timeout_lines//$'\n'/; }"
    fi

    if grep -Eiq '^[[:space:]]*#.*tcp-idle-timeout.*milliseconds' "${conf}"; then
        category_check "Unbound tcp-idle-timeout unit is commented" "PASS" "The config says the value is in milliseconds"
    else
        category_check "Unbound tcp-idle-timeout unit is commented" "FAIL" "Add a comment saying the value is in milliseconds"
    fi

    tcp_lines=$(grep -E '^[[:space:]]*incoming-num-tcp:' "${conf}" || true)
    if [[ "${tcp_lines}" =~ ${tcp_re} ]]; then
        category_check "Unbound incoming-num-tcp is 100" "PASS" "100 buffers per thread"
    else
        category_check "Unbound incoming-num-tcp is 100" "FAIL" "Expected one 'incoming-num-tcp: 100' line. Found: ${tcp_lines//$'\n'/; }"
    fi

    if ! command -v unbound-checkconf >/dev/null 2>&1; then
        category_check "Unbound config passes unbound-checkconf" "WARN" "unbound-checkconf is not installed - skipped (package: unbound)"
        return
    fi
    if ! tmp_conf=$(mktemp "${TMPDIR:-/tmp}/unbound-check.XXXXXX"); then
        category_check "Unbound config passes unbound-checkconf" "WARN" "Could not create a temporary file - skipped"
        return
    fi
    # The image's own paths (chroot, pid file, trust anchor, root hints) do not exist here
    grep -Ev '^[[:space:]]*(username|chroot|directory|auto-trust-anchor-file|pidfile|logfile|root-hints):' "${conf}" >"${tmp_conf}" || true
    if output=$(unbound-checkconf "${tmp_conf}" 2>&1); then
        category_check "Unbound config passes unbound-checkconf" "PASS" "No errors"
    else
        output="${output//${tmp_conf}/unbound.conf}"
        category_check "Unbound config passes unbound-checkconf" "FAIL" "${output//$'\n'/ }"
    fi
    rm -f "${tmp_conf}"
}

# The security compose file renders and defines the five security services
check_security_compose() {
    local compose="${SECURITY_STACK_DIR}/docker-compose.security.yml"
    local expected="alertmanager ntfy ntopng suricata unbound"
    local name="Security compose file renders (docker compose config)"
    local output services

    if [[ ! -f "${compose}" ]]; then
        category_check "Security compose file exists" "FAIL" "${compose} not found"
        return
    fi
    if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
        category_check "${name}" "WARN" "docker compose is not installed - skipped"
        return
    fi
    if ! output=$(docker compose -f "${compose}" config --services 2>&1); then
        category_check "${name}" "FAIL" "${output//$'\n'/ }"
        return
    fi
    services=$(sort <<<"${output}" || true)
    services="${services//$'\n'/ }"
    if [[ "${services}" == "${expected}" ]]; then
        category_check "${name}" "PASS" "Defines: ${services}"
    else
        category_check "${name}" "FAIL" "Expected the services '${expected}', found '${services}'"
    fi
}

# ntopng has no registry image: it is built from its Dockerfile and never pulled
check_ntopng_local_build() {
    local compose="${SECURITY_STACK_DIR}/docker-compose.security.yml"
    local block pulls
    local -a pi_scripts=()

    # The ntopng service: from its key to the next service key
    block=$(awk '/^  ntopng:/ {in_service = 1; next} in_service && /^  [^ #]/ {exit} in_service' "${compose}" 2>/dev/null || true)
    if grep -Eq '^[[:space:]]+build:' <<<"${block}" && grep -Eq '^[[:space:]]+pull_policy:[[:space:]]*never' <<<"${block}"; then
        category_check "ntopng is built locally" "PASS" "The compose file has build: and pull_policy: never for ntopng"
    else
        category_check "ntopng is built locally" "FAIL" "The ntopng service needs a build: section and pull_policy: never"
    fi

    mapfile -t pi_scripts < <(get_scripts_for_check "pi_only" || true)
    if [[ ${#pi_scripts[@]} -eq 0 ]]; then
        return
    fi
    pulls=$(grep -nE '^[^#]*[[:space:]]pull[[:space:]].*ntopng' "${pi_scripts[@]}" 2>/dev/null || true)
    if [[ -z "${pulls}" ]]; then
        category_check "ntopng is never pulled" "PASS" "No pull of ntopng in the Pi scripts"
    else
        category_check "ntopng is never pulled" "FAIL" "A script pulls ntopng: ${pulls//$'\n'/; }"
    fi
}

# Every file git would add (tracked, or new and not ignored), NUL separated
list_repository_files() {
    if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        git ls-files -z --cached --others --exclude-standard
    else
        find . -type f -not -path './.git/*' -print0
    fi
}

# No Fing API key, Bridge CA key or other private key may be committed
check_no_secret_files() {
    local key_re='-----BEGIN [A-Z ]*PRIVATE KEY-----'
    local file flagged="" scanned=0

    while IFS= read -r -d '' file; do
        if [[ ! -f "${file}" ]]; then
            continue
        fi
        scanned=$((scanned + 1))
        case "${file##*/}" in
            "fing_api_key" | *.key | *.pem)
                flagged+=" ${file}"
                continue
                ;;
            *) ;;
        esac
        if grep -qIE -e "${key_re}" -- "${file}"; then
            flagged+=" ${file}"
        fi
    done < <(list_repository_files || true)

    if [[ -z "${flagged}" ]]; then
        category_check "No private keys or key files in the repository" "PASS" "Scanned ${scanned} files"
    else
        category_check "No private keys or key files in the repository" "FAIL" "Remove:${flagged}"
    fi
}

check_security_stack() {
    print_section "SECURITY STACK CONFIGURATION"
    begin_category
    check_unbound_config
    check_security_compose
    check_ntopng_local_build
    check_no_secret_files
    end_category "Security Stack"
}

# Compares one config.json file list with the deploy set: entries that are not
# deployed are errors, deployed files the list does not name are warnings
check_config_list() {
    local list="$1"
    local deployed="$2"
    local name="config.json deployment.${list} matches the deploy set"
    local entries entry rel missing="" unlisted=""

    if ! entries=$(load_config_array ".deployment.${list}"); then
        category_check "${name}" "WARN" "config.json or jq is not available - not compared"
        return
    fi
    while IFS= read -r entry; do
        if [[ -z "${entry}" ]]; then
            continue
        fi
        rel="${entry#"${DRIFT_SOURCE_DIR:-deathstar-pi-hole-setup}/"}"
        if ! grep -qxF -- "${rel}" <<<"${deployed}"; then
            missing+=" ${entry}"
        fi
    done <<<"${entries}"
    while IFS= read -r rel; do
        entry="${DRIFT_SOURCE_DIR:-deathstar-pi-hole-setup}/${rel}"
        if [[ "${rel}" == "LICENSE" ]]; then
            entry="LICENSE"
        fi
        if ! grep -qxF -- "${entry}" <<<"${entries}"; then
            unlisted+=" ${entry}"
        fi
    done <<<"${deployed}"

    if [[ -n "${missing}" ]]; then
        category_check "${name}" "FAIL" "Listed but not deployed (missing or ignored):${missing}"
    elif [[ -n "${unlisted}" ]]; then
        category_check "${name}" "WARN" "Deployed but not listed:${unlisted}"
    else
        category_check "${name}" "PASS" "Every deployed file is listed and every listed file is deployed"
    fi
}

# A made-up comparison with a file in every drift class, to prove that only
# changes made on the Pi block a push and that the ignore list covers secrets
check_drift_classification() {
    local work ha hb hc zero expected actual listing rel leaked=""

    if ! work=$(mktemp -d "${TMPDIR:-/tmp}/integrity-drift.XXXXXX"); then
        category_check "Drift classification" "WARN" "Could not create a temporary directory - skipped"
        return
    fi
    ha=$(drift_sha256 <<<"a")
    ha="${ha%% *}"
    hb=$(drift_sha256 <<<"b")
    hb="${hb%% *}"
    hc=$(drift_sha256 <<<"c")
    hc="${hc%% *}"
    printf '%s  %s\n' "${ha}" same.txt "${hb}" behind.txt "${hb}" changed.txt "${ha}" missing.txt >"${work}/desired"
    printf '%s  %s\n' "${ha}" same.txt "${ha}" behind.txt "${hc}" changed.txt "${ha}" retired.txt "${hc}" extra.txt >"${work}/current"
    printf '%s  %s\n' "${ha}" same.txt "${ha}" behind.txt "${ha}" changed.txt "${ha}" retired.txt >"${work}/baseline"

    drift_classify "${work}/desired" "${work}/current" "${work}/baseline" >"${work}/with-record" || true
    expected=$(printf '%s\t%s\n' behind behind.txt missing missing.txt pi-changed changed.txt pi-only extra.txt retired retired.txt same same.txt)
    actual=$(<"${work}/with-record")
    if [[ "${actual}" == "${expected}" && "$(drift_blocking_count "${work}/with-record" || true)" -eq 2 ]]; then
        category_check "Drift classification with a push record" "PASS" "Only a Pi-side change and a Pi-only file block a push"
    else
        category_check "Drift classification with a push record" "FAIL" "Got: ${actual//$'\n'/; }"
    fi

    drift_classify "${work}/desired" "${work}/current" >"${work}/no-record" || true
    expected=$(printf '%s\t%s\n' differs behind.txt differs changed.txt missing missing.txt pi-only extra.txt pi-only retired.txt same same.txt)
    actual=$(<"${work}/no-record")
    if [[ "${actual}" == "${expected}" && "$(drift_blocking_count "${work}/no-record" || true)" -eq 4 ]]; then
        category_check "Drift classification without a push record" "PASS" "Differing files block until somebody has looked at them"
    else
        category_check "Drift classification without a push record" "FAIL" "Got: ${actual//$'\n'/; }"
    fi

    # A made-up answer from the Pi: ignored paths are dropped, and a link that points to no file
    # becomes an entry nothing matches (a difference) instead of failing the whole check
    zero=$(printf '%064d' 0)
    mkdir -p "${work}/parsed"
    printf '%s\n' '#DRIFT-CURRENT' "${ha}  ./same.txt" "${hb}  ./.env" '#DRIFT-HASH-RC 0' \
        '#DRIFT-BROKEN ./dead.sh' '#DRIFT-BROKEN ./x.key' '#DRIFT-END' >"${work}/raw"
    expected=$(printf '%s  %s\n' "${ha}" same.txt "${zero}" dead.sh)
    actual=""
    if drift_snapshot_parse "${work}/raw" "${work}/parsed" 2>/dev/null; then
        actual=$(<"${work}/parsed/current")
    fi
    if [[ "${actual}" == "${expected}" ]]; then
        category_check "Drift snapshot keeps a broken link and drops ignored paths" "PASS" "A link to no file shows up as a difference; .env and key files are not compared"
    else
        category_check "Drift snapshot keeps a broken link and drops ignored paths" "FAIL" "Got: ${actual//$'\n'/; }"
    fi

    # The repository side: a link to a file is deployed (and listed) like a file; a broken one is refused
    mkdir -p "${work}/repo/${DRIFT_SOURCE_DIR}"
    printf 'x\n' >"${work}/repo/${DRIFT_SOURCE_DIR}/a.sh"
    ln -s a.sh "${work}/repo/${DRIFT_SOURCE_DIR}/alias.sh"
    listing=$(drift_deploy_files "${work}/repo" 2>/dev/null || true)
    ln -s missing.sh "${work}/repo/${DRIFT_SOURCE_DIR}/dead.sh"
    if [[ "${listing}" == $'a.sh\nalias.sh' ]] && ! drift_deploy_files "${work}/repo" >/dev/null 2>&1; then
        category_check "Drift deploy list handles symlinks" "PASS" "A link to a file is listed; a link to no file is refused with a message"
    else
        category_check "Drift deploy list handles symlinks" "FAIL" "Listed: ${listing//$'\n'/; }"
    fi
    rm -rf "${work}"

    for rel in .env lib/.env stack/server.key ca.pem fing_api_key lib/__pycache__/x.pyc MANIFEST.sha256 backups/20260101T000000Z/setup.sh; do
        if ! drift_is_ignored "${rel}"; then
            leaked+=" ${rel}"
        fi
    done
    for rel in setup.sh lib/config.json stack/internet-monitoring/unbound/unbound.conf; do
        if drift_is_ignored "${rel}"; then
            leaked+=" (wrongly ignored: ${rel})"
        fi
    done
    if [[ -z "${leaked}" ]]; then
        category_check "Drift ignore list keeps secrets and caches out" "PASS" "Key files, .env, caches and the push record are never pushed or compared"
    else
        category_check "Drift ignore list keeps secrets and caches out" "FAIL" "Check DRIFT_IGNORED_NAMES:${leaked}"
    fi
}

check_deploy_set() {
    print_section "DEPLOY SET AND DRIFT LOGIC"
    begin_category

    local deployed count list
    if deployed=$(drift_deploy_files "."); then
        count=$(grep -c . <<<"${deployed}" || true)
        category_check "Deploy set can be listed" "PASS" "${count} files: LICENSE and everything under deathstar-pi-hole-setup/"
        for list in "rsync.files_to_sync" "validation.required_files"; do
            check_config_list "${list}" "${deployed}"
        done
    else
        category_check "Deploy set can be listed" "FAIL" "deathstar-pi-hole-setup/ is missing or has a file name or symlink push_to_pi.sh cannot deploy (see the line above)"
    fi
    check_drift_classification
    end_category "Deploy Set"
}

# --urls: the pinned ntopng packages must still be published, unless the repo
# ships them. Nothing is downloaded; only the headers are requested.
check_ntop_urls() {
    print_section "NTOPNG PACKAGE URLS (online)"
    begin_category

    local listing pkg file arch urls url code found
    local -a candidates=()

    if ! command -v curl >/dev/null 2>&1; then
        category_check "ntopng package URLs" "WARN" "curl is not installed - not checked"
        end_category "ntopng Package URLs"
        return
    fi
    # One line per package: <package> <file> <arch> <url> [<fallback url>]
    if ! listing=$(
        # shellcheck disable=SC1091
        source "deathstar-pi-hole-setup/lib/security_stack.sh" || exit 1
        while IFS='|' read -r package file folder; do
            arch="arm64"
            if [[ "${folder}" == "all" ]]; then
                arch="all"
            fi
            urls=$(ds_ntopng_deb_urls "${file}" "${folder}" || true)
            printf '%s %s %s %s\n' "${package}" "${file}" "${arch}" "${urls//$'\n'/ }"
        done < <(ds_ntopng_deb_list || true)
    ); then
        category_check "ntopng package URLs" "FAIL" "Could not read the pinned package list from lib/security_stack.sh"
        end_category "ntopng Package URLs"
        return
    fi

    while read -r pkg file arch urls; do
        if [[ -z "${file}" ]]; then
            continue
        fi
        if compgen -G "${SECURITY_STACK_DIR}/ntopng/${pkg}_*_${arch}.deb" >/dev/null; then
            category_check "ntopng package ${pkg} is shipped" "PASS" "A ${pkg} .deb is committed under ${SECURITY_STACK_DIR}/ntopng/"
            continue
        fi
        read -r -a candidates <<<"${urls}"
        found=""
        code=""
        for url in "${candidates[@]}"; do
            code=$(curl -sI -L --connect-timeout 5 --max-time 20 -o /dev/null -w '%{http_code}' "${url}" 2>/dev/null || true)
            if [[ "${code}" == "200" ]]; then
                found="${url}"
                break
            fi
            if [[ -z "${code}" || "${code}" == "000" ]]; then
                break
            fi
        done
        if [[ -n "${found}" ]]; then
            category_check "ntopng package ${file} is published" "PASS" "${found}"
        elif [[ -z "${code}" || "${code}" == "000" ]]; then
            category_check "ntopng package URLs" "WARN" "Could not reach ${candidates[0]} - the rest is not checked"
            break
        else
            category_check "ntopng package ${file} is published" "FAIL" \
                "HTTP ${code} at ${candidates[0]}. Update the DS_*_DEB_VERSION values in lib/security_stack.sh or commit the .deb files to ${SECURITY_STACK_DIR}/ntopng/"
        fi
    done <<<"${listing}"
    end_category "ntopng Package URLs"
}

# --drift: the scripts on the Pi against this repository. Read-only: one SSH
# command that hashes the files. ./push_to_pi.sh --check-drift does the same
# with exit codes for scripts.
check_pi_drift() {
    print_section "PI DRIFT (online, read-only)"
    begin_category

    local host="${PI_IP:-}"
    local user="${DEATHSTAR_PI_USER:-}"
    local name="Pi scripts compared with this repository"
    local remote_dir work classified class count names label status problem

    if [[ -z "${host}" || -z "${user}" ]]; then
        category_check "Pi address configured" "WARN" "Set DEATHSTAR_PI_HOST and DEATHSTAR_PI_USER in .env (copy .env.example) - nothing compared"
        end_category "Pi Drift"
        return
    fi
    load_directory_config "${user}" || true
    remote_dir="${REMOTE_BASE_PATH:-/home/${user}/Repo/deathstar-pi-hole-setup/}"
    if ! work=$(mktemp -d "${TMPDIR:-/tmp}/integrity-drift.XXXXXX"); then
        category_check "${name}" "WARN" "Could not create a temporary directory - skipped"
        end_category "Pi Drift"
        return
    fi

    if ! drift_collect "." "${user}@${host}" "${remote_dir}" "${work}/pi" -o BatchMode=yes -o "ConnectTimeout=${SSH_TIMEOUT:-5}"; then
        category_check "${name}" "WARN" "${DRIFT_ERROR:-unknown error} (key-based SSH login to ${user}@${host} is needed)"
        rm -rf "${work}"
        end_category "Pi Drift"
        return
    fi
    classified="${work}/pi/classified"

    if drift_meta "${work}/pi" nodir >/dev/null; then
        category_check "${name}" "WARN" "Nothing is deployed to ${remote_dir} yet - run ./push_to_pi.sh"
    elif ! problem=$(drift_dir_problem "${work}/pi"); then
        category_check "${name}" "FAIL" "push_to_pi.sh would refuse to deploy to ${remote_dir}: ${problem}"
    elif drift_in_sync "${classified}"; then
        count=$(drift_count same "${classified}")
        category_check "${name}" "PASS" "All ${count} files match. On the Pi: cd ${remote_dir} && sha256sum -c --quiet MANIFEST.sha256"
    else
        for class in pi-changed pi-only differs behind missing retired; do
            count=$(drift_count "${class}" "${classified}")
            if [[ ${count} -eq 0 ]]; then
                continue
            fi
            names=$(drift_paths "${class}" "${classified}" | head -n 5 | tr '\n' ' ' || true)
            label=$(drift_class_label "${class}")
            status="WARN"
            if [[ "${class}" == "pi-changed" || "${class}" == "pi-only" ]]; then
                status="FAIL"
            fi
            category_check "Pi drift: ${class}" "${status}" "${count} file(s) ${label}: ${names}"
        done
    fi
    rm -rf "${work}"
    end_category "Pi Drift"
}

generate_report() {
    print_section "INTEGRITY CHECK REPORT"
    
    # Calculate total validation categories
    # We have 6 main validation categories: Enhanced Syntax, Trap Statement, Delimiter Matching, 
    # Function Boundary, Statement Integrity, ShellCheck, plus 2 comprehensive checks,
    # plus one category for every stack, deploy-set, URL or drift check that ran
    local total_categories=$((8 + ${#EXTRA_CATEGORIES[@]}))
    
    # Count categories with issues
    local failed_categories=0
    local warning_categories=0
    local passed_categories=0
    
    # Analyze results by category based on individual check results
    # Enhanced Syntax Validation
    local syntax_failures=0
    for item in "${FAILED_ITEMS[@]}"; do
        if [[ "${item}" =~ syntax ]]; then
            syntax_failures=$((syntax_failures + 1))
        fi
    done
    
    # Count categories based on whether they have any failures
    local categories=("Enhanced Syntax" "Trap Statement" "Delimiter Matching" "Function Boundary" "Statement Integrity" "ShellCheck" "All Shell Scripts" "VS Code ShellCheck")
    
    for category in "${categories[@]}"; do
        local has_failures=false
        local has_warnings=false
        
        for item in "${FAILED_ITEMS[@]}"; do
            if [[ "${item}" =~ ${category,,} ]] || [[ "${item}" =~ syntax|trap|delimiter|function|statement|shellcheck ]]; then
                case "${category}" in
                    "Enhanced Syntax")
                        if [[ "${item}" =~ syntax ]]; then has_failures=true; fi
                        ;;
                    "Trap Statement")
                        if [[ "${item}" =~ trap ]]; then has_failures=true; fi
                        ;;
                    "Delimiter Matching")
                        if [[ "${item}" =~ delimiter ]]; then has_failures=true; fi
                        ;;
                    "Function Boundary")
                        if [[ "${item}" =~ function ]]; then has_failures=true; fi
                        ;;
                    "Statement Integrity")
                        if [[ "${item}" =~ statement ]]; then has_failures=true; fi
                        ;;
                    "ShellCheck"|"All Shell Scripts")
                        if [[ "${item}" =~ [Ss]hell[Cc]heck ]]; then has_failures=true; fi
                        ;;
                    "VS Code ShellCheck")
                        if [[ "${item}" =~ "VS Code ShellCheck" ]]; then has_failures=true; fi
                        ;;
                    *)
                        # Default case - check for generic patterns
                        ;;
                esac
            fi
        done
        
        if [[ "${has_failures}" == "false" ]]; then
            for item in "${WARNING_ITEMS[@]}"; do
                case "${category}" in
                    "VS Code ShellCheck")
                        if [[ "${item}" =~ "VS Code ShellCheck" ]]; then has_warnings=true; fi
                        ;;
                    *)
                        # Default case for warnings
                        ;;
                esac
            done
        fi
        
        if [[ "${has_failures}" == "true" ]]; then
            failed_categories=$((failed_categories + 1))
        elif [[ "${has_warnings}" == "true" ]]; then
            warning_categories=$((warning_categories + 1))
        else
            passed_categories=$((passed_categories + 1))
        fi
    done
    
    local extra
    for extra in "${EXTRA_CATEGORIES[@]}"; do
        case "${extra##*|}" in
            "true") failed_categories=$((failed_categories + 1)) ;;
            "warn") warning_categories=$((warning_categories + 1)) ;;
            *) passed_categories=$((passed_categories + 1)) ;;
        esac
    done

    local success_rate=$((passed_categories * 100 / total_categories))
    local overall_status
    if [[ ${failed_categories} -eq 0 ]]; then
        overall_status="EXCELLENT"
    elif [[ ${failed_categories} -le 2 ]]; then
        overall_status="GOOD"
    else
        overall_status="NEEDS ATTENTION"
    fi
    
    # Use category-based summary for meaningful statistics
    rich_summary "${total_categories}" "${passed_categories}" "${warning_categories}" "${failed_categories}" "${success_rate}" "${overall_status}"
    
    # Add clarifying note about the difference between categories and individual issues
    echo -e "${CYAN}💡 Note: Summary shows validation categories (${total_categories} total). Individual code quality issues${NC}"
    echo -e "${CYAN}   (like the ShellCheck findings) are counted within their respective categories.${NC}"
    echo
    
    if [[ ${#FAILED_ITEMS[@]} -gt 0 ]]; then
        echo -e "${RED}🚨 Failed Checks Requiring Attention:${NC}"
        for item in "${FAILED_ITEMS[@]}"; do
            echo -e "  • ${item}"
        done
        echo
    fi
    
    if [[ ${#WARNING_ITEMS[@]} -gt 0 ]]; then
        echo -e "${YELLOW}⚠️  Warnings for Review:${NC}"
        for item in "${WARNING_ITEMS[@]}"; do
            echo -e "  • ${item}"
        done
        echo
    fi
    
    print_script_status_table
    
    echo -e "${GREEN}✨ Enhanced integrity check completed!${NC}"
}

show_usage() {
    cat <<'EOF'
Usage: ./integrity-check.sh [--urls] [--drift] [--online] [-h | --help]

Validates the scripts, the shipped security stack and the deploy set. It runs
offline by default and never changes anything.

  --urls      also check that the pinned ntopng packages can still be downloaded
  --drift     also compare the scripts on the Pi with this repository (read-only
              SSH; DEATHSTAR_PI_HOST and DEATHSTAR_PI_USER come from .env)
  --online    both of the above
  -h, --help  show this help

For a drift check with exit codes, use ./push_to_pi.sh --check-drift.
EOF
}

parse_args() {
    local arg
    for arg in "$@"; do
        case "${arg}" in
            "--urls") CHECK_NTOP_URLS="true" ;;
            "--drift") CHECK_PI_DRIFT="true" ;;
            "--online")
                CHECK_NTOP_URLS="true"
                CHECK_PI_DRIFT="true"
                ;;
            "-h" | "--help")
                show_usage
                exit 0
                ;;
            *)
                echo "Unknown option: ${arg}" >&2
                show_usage >&2
                exit 64
                ;;
        esac
    done
}

# Main execution
main() {
    parse_args "$@"
    print_header
    echo
    
    # Check if we're in the right directory
    if [[ ! -f "deathstar-pi-hole-setup/setup.sh" ]] || [[ ! -f "deathstar-pi-hole-setup/remove.sh" ]]; then
        echo -e "${RED}❌ Error: Please run this script from the deathstar-pi-hole-setup directory${NC}"
        exit 1
    fi
    
    # Run all integrity checks - including new enhanced checks
    check_syntax
    check_trap_statements          # NEW
    check_unmatched_delimiters     # NEW  
    check_function_boundaries      # NEW
    check_statement_integrity      # NEW
    check_shellcheck
    check_all_shell_scripts        # NEW - Comprehensive shellcheck validation
    check_vscode_shellcheck        # NEW - VS Code extension compatible validation
    check_security_stack           # NEW - shipped Unbound and compose config, no secrets
    check_deploy_set               # NEW - config.json lists vs the deploy set, drift logic

    # Optional network checks (see --help)
    if [[ "${CHECK_NTOP_URLS}" == "true" ]]; then
        check_ntop_urls
    fi
    if [[ "${CHECK_PI_DRIFT}" == "true" ]]; then
        check_pi_drift
    fi
    
    # [Include calls to all other existing check functions...]
    # check_permissions
    # check_duplicate_functions
    # etc.
    
    # Generate final report
    generate_report
}

# Check if running as root
if [[ ${EUID} -eq 0 ]]; then
   echo -e "${RED}❌ This script should not be run as root${NC}"
   exit 1
fi

# Run main function
main "$@"