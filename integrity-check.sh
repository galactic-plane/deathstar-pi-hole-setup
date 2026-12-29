#!/bin/bash
#===============================================================================
# File: integrity-check.sh
# Project: Death Star Pi-hole Setup
# Description: Enhanced integrity check script for validating all scripts
#              for consistency, syntax, and completeness. Ensures setup,
#              status, update, and remove scripts are properly synchronized.
#
# ✨ SHELLCHECK INTEGRATION ✨
# Runs ShellCheck with the options the VS Code extension uses:
# • --check-sourced --enable=all --severity=style
# • Catches ALL issues including style suggestions (SC2250, SC2312, etc.)
# • Provides detailed breakdown by issue type (errors, warnings, info, style)
# • Shows exact issue counts and examples for each script
# • ShellCheck is only looked for, never installed (that would need sudo): when it is
#   missing, the three ShellCheck categories say so, are skipped and end as a warning
# • The Python files in the script lists (lib/rich_helper.py, bridge/ and gatekeeper/, including
#   files with a python3 shebang) are compiled by
#   python3, as "bash -n" is run on the shell scripts (a warning when python3 does not run)
#
# 🚦 EXIT STATUS 🚦
# 0   no check failed (warnings are listed in the report and do not fail the run)
# 1   at least one check failed, or the script was run as root or from the wrong directory
# 64  unknown option
# Every category reports its own result as it ends, and the summary is built from those
# results, so a failure cannot be missed because its name did not match a pattern.
# The OVERALL STATUS line follows the exit status and what the run left out, so it is never
# surer than the run: NEEDS ATTENTION when a check failed (exit status 1); GOOD when none failed
# but there are warnings (a check that could not run here, such as ShellCheck missing, is a
# warning and not a pass) or --skip-tests left the unit tests out; EXCELLENT only when nothing
# failed and nothing was left out.
#
# 🧩 STACK, DEPLOY SET AND DRIFT CHECKS 🧩
# Also validates what the Pi setup installs and what push_to_pi.sh deploys:
# • The shipped Unbound settings (custom.conf.d/deathstar.conf: tcp-idle-timeout in
#   milliseconds, unbound-checkconf) and the security compose file (docker compose
#   config); ntopng is built locally and never pulled
# • The container versions: the compose template's tags against the one list in
#   lib/stack_versions.sh, the pinned-image table of README.md against the same list,
#   no floating :latest tag for a pinned image, the
#   abandoned Unbound image only in the rollback and migration code, a CMD (never
#   CMD-SHELL) Unbound healthcheck, log limits on every template service
# • No private key, key file, token, Bridge local_config.json, personal email or real network
#   address anywhere in the repository, and no script that writes a sudoers rule
# • The unit tests in tests/ (every tests/*-tests.sh; --skip-tests leaves them out)
# • config.json's file lists against the real deploy set, and a self-test of the
#   drift logic in drift_check.sh
# • Optional read-only network checks: --urls (the pinned ntopng package URLs)
#   and --drift (the scripts on the Pi against this repository). See --help.
# 
# Development Environment:
#   Shell: bash
#   Dependencies: bash, config_loader.sh, drift_check.sh, shellcheck (optional, see above),
#   docker compose (optional: the compose checks are skipped without it)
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
    local message="${7:-}"
    
    if use_rich_if_available; then
        python3 "${RICH_HELPER}" summary \
            --total "${total}" \
            --passed "${passed}" \
            --warnings "${warnings}" \
            --failed "${failed}" \
            --rate "${rate}" \
            --overall-status "${status}" \
            --message "${message}"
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
                ;;
            "GOOD")
                echo -e "${YELLOW}⚠️  OVERALL STATUS: GOOD${NC}"
                ;;
            *)
                echo -e "${RED}❌ OVERALL STATUS: NEEDS ATTENTION${NC}"
                ;;
        esac
        # The sentence that goes with the status, worded by generate_report; each line indented
        if [[ -n "${message}" ]]; then
            echo -e "   ${message//$'\n'/$'\n'   }"
        fi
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
# The unit tests in tests/ run by default; --skip-tests leaves them out
RUN_UNIT_TESTS="true"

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

# Results of the category being run: begin_category resets them, print_check
# counts every result into them (whoever printed it) and end_category turns them
# into the category's outcome. A category's outcome is therefore what its own
# checks said, never a guess from the names of the checks.
CATEGORY_FAILURES=0
CATEGORY_WARNINGS=0

begin_category() {
    CATEGORY_FAILURES=0
    CATEGORY_WARNINGS=0
}

end_category() {
    local category_name="$1"

    if [[ ${CATEGORY_FAILURES} -gt 0 ]]; then
        track_category_completion "${category_name}" "true"
    elif [[ ${CATEGORY_WARNINGS} -gt 0 ]]; then
        track_category_completion "${category_name}" "warn"
    else
        track_category_completion "${category_name}" "false"
    fi
    echo
}

print_check() {
    local check_name="$1"
    local status="$2"
    local details="$3"
    
    TOTAL_CHECKS=$((TOTAL_CHECKS + 1))
    
    # A check that names a file with a row in the status table marks that row, whatever its extension
    local script_name
    for script_name in "${SCRIPTS[@]##*/}"; do
        if [[ "${check_name}" =~ (^|[/[:space:]])"${script_name}"($|[:[:space:]]) ]]; then
            track_script_status "${script_name}" "${status}"
        fi
    done
    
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
            CATEGORY_FAILURES=$((CATEGORY_FAILURES + 1))
            ;;
        "WARN")
            WARNING_CHECKS=$((WARNING_CHECKS + 1))
            WARNING_ITEMS+=("${check_name}")
            CATEGORY_WARNINGS=$((CATEGORY_WARNINGS + 1))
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
    begin_category
    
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
                fi
            else
                print_check "${script} trap statements" "PASS" "No trap statements found"
            fi
        fi
    done < <(get_scripts_for_check "executable" || true)
    
    end_category "Trap Statement Validation"
}

# NEW: Check for unmatched delimiters
check_unmatched_delimiters() {
    print_section "DELIMITER MATCHING VALIDATION"
    begin_category
    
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
    end_category "Delimiter Matching"
}

# NEW: Check for function boundary integrity
check_function_boundaries() {
    print_section "FUNCTION BOUNDARY VALIDATION"
    begin_category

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
    end_category "Function Boundary"
}

# The lines of a script that are over 200 characters, as "line: characters". The length is in
# characters, whatever the awk and the locale: awk counts bytes in the C locale (and mawk
# always does), the box-drawing banners are three bytes a character, and a byte that
# continues a UTF-8 character (0x80 to 0xBF) is not one more character.
long_lines_in() {
    LC_ALL=C awk '{ extra = gsub(/[\200-\277]/, "&"); chars = length($0) - extra; if (chars > 200) print NR ": " chars }' "$1"
}

# NEW: Check for string/quote integrity within specific statements
check_statement_integrity() {
    print_section "STATEMENT INTEGRITY VALIDATION"
    begin_category
    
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
            long_lines=$({ long_lines_in "${script}" | head -3; } || true)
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
    end_category "Statement Integrity"
}

# Enhanced syntax check with more detailed error reporting
check_syntax() {
    print_section "ENHANCED SYNTAX VALIDATION"
    begin_category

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
            fi
        else
            print_check "${script} existence" "FAIL" "File not found"
        fi
    done < <(get_scripts_for_check "executable" || true)

    # The Python files in the list: *.py, or a python3 shebang (gatekeeper/gatekeeper-maintenance).
    # compile() writes no __pycache__ next to them
    local python_error
    for script in "${SCRIPTS[@]}"; do
        if [[ "${script}" != *.py ]] && ! grep -qs '^#!.*python3' < <(head -n 1 -- "${script}" || true); then
            continue
        fi
        if ! check_file_exists "${script}"; then
            print_check "${script} existence" "FAIL" "File not found"
        elif ! python3 -c '' >/dev/null 2>&1; then
            print_check "${script} syntax" "WARN" "python3 does not run here, so it was not checked"
        elif python_error=$(python3 -c 'import sys; compile(open(sys.argv[1], "rb").read(), sys.argv[1], "exec")' "${script}" 2>&1); then
            print_check "${script} syntax" "PASS"
        else
            print_check "${script} syntax" "FAIL" "${python_error##*$'\n'}"
        fi
    done

    end_category "Enhanced Syntax Validation"
}

# ShellCheck is looked for and never installed: an install needs sudo, and this
# script changes nothing outside its own temporary directories (see --help).
# Without it the ShellCheck categories say so and are skipped. Returns 0 when
# ShellCheck is missing (the category has been reported and should end).
shellcheck_missing() {
    local category_label="$1"
    local hint="Install it yourself (sudo apt install shellcheck, sudo dnf install ShellCheck or sudo pacman -S shellcheck) and run this again"

    if command -v shellcheck >/dev/null 2>&1; then
        return 1
    fi
    print_check "${category_label}: skipped" "WARN" "ShellCheck is not installed here, so nothing was checked. ${hint}"
    return 0
}

# Counts the findings of one level ("SC2086 (info): ...") in ShellCheck's output. The pattern
# is a fixed string: the old ones, "\(error\):", were regex groups, so they never matched the
# parenthesised level, every count was zero and a script with findings was reported as clean.
shellcheck_level_count() {
    local output="$1"
    local level="$2"
    local count

    count=$(printf '%s\n' "${output}" | grep -cF "(${level}):" || true)
    echo "${count}"
}

# The first lines of one level in ShellCheck's output, indented, for a sample under a result
shellcheck_level_sample() {
    local output="$1"
    local lines="$2"
    shift 2
    local level

    for level in "$@"; do
        printf '%s\n' "${output}" | grep -F "(${level}):" || true
    done | { head -n "${lines}" || true; } | sed 's/^/     /'
}

# Function to run ShellCheck validation
check_shellcheck() {
    print_section "SHELLCHECK VALIDATION"
    begin_category
    
    if shellcheck_missing "ShellCheck"; then
        end_category "ShellCheck"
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
                # Count different types of issues
                local error_count warning_count info_count style_count
                error_count=$(shellcheck_level_count "${shellcheck_output}" "error")
                warning_count=$(shellcheck_level_count "${shellcheck_output}" "warning")
                info_count=$(shellcheck_level_count "${shellcheck_output}" "info")
                style_count=$(shellcheck_level_count "${shellcheck_output}" "style")
                
                local total_issues=$((error_count + warning_count + info_count + style_count))
                
                if [[ ${error_count} -gt 0 ]]; then
                    print_check "${script} ShellCheck" "FAIL" "${total_issues} issues (${error_count} errors, ${warning_count} warnings, ${info_count} info, ${style_count} style)"
                    echo -e "${RED}   Sample errors:${NC}"
                    shellcheck_level_sample "${shellcheck_output}" 2 "error"
                elif [[ ${warning_count} -gt 0 ]]; then
                    print_check "${script} ShellCheck" "WARN" "${total_issues} issues (${warning_count} warnings, ${info_count} info, ${style_count} style)"
                    echo -e "${YELLOW}   Sample warnings:${NC}"
                    shellcheck_level_sample "${shellcheck_output}" 2 "warning"
                elif [[ $((info_count + style_count)) -gt 0 ]]; then
                    print_check "${script} ShellCheck" "WARN" "${total_issues} issues (${info_count} info, ${style_count} style)"
                    echo -e "${YELLOW}   Sample style/info issues:${NC}"
                    shellcheck_level_sample "${shellcheck_output}" 2 "info" "style"
                else
                    # A nonzero status with nothing to count: ShellCheck could not read or parse the script
                    print_check "${script} ShellCheck" "FAIL" "ShellCheck exited with status ${shellcheck_exit_code} and reported nothing it could count: ${shellcheck_output//$'\n'/ }"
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
    end_category "ShellCheck"
}

# Function to run ShellCheck on all shell scripts
check_all_shell_scripts() {
    print_section "COMPREHENSIVE SHELLCHECK VALIDATION"
    begin_category
    
    if shellcheck_missing "All Shell Scripts ShellCheck"; then
        end_category "All Shell Scripts"
        return
    fi
    
    echo -e "${BLUE}Running comprehensive ShellCheck on all shell scripts...${NC}"
    echo -e "${BLUE}Using same options as VS Code extension: --check-sourced --enable=all --severity=style${NC}"
    echo
    
    # Run shellcheck on all shell scripts found recursively
    local shellcheck_output
    local shellcheck_exit_code=0
    local script_count
    local -a script_files=()
    
    # Count total shell scripts
    mapfile -d '' -t script_files < <(find . -type f -name "*.sh" -print0 || true)
    script_count=${#script_files[@]}
    echo -e "${CYAN}Found ${script_count} shell script(s) to check${NC}"
    
    # Run the comprehensive shellcheck with VS Code extension options. The exit status is kept: it
    # is 1 when ShellCheck reported anything, and this check used to throw it away (a trailing
    # "|| true" inside the command substitution), so it could only ever pass.
    shellcheck_output=$(shellcheck --check-sourced --enable=all --color=never --severity=style "${script_files[@]}" 2>&1) || shellcheck_exit_code=$?
    
    if [[ ${shellcheck_exit_code} -eq 0 ]]; then
        print_check "All Shell Scripts ShellCheck" "PASS" "All ${script_count} scripts passed comprehensive validation"
    else
        # Count different types of issues
        local error_count warning_count info_count style_count
        error_count=$(shellcheck_level_count "${shellcheck_output}" "error")
        warning_count=$(shellcheck_level_count "${shellcheck_output}" "warning")
        info_count=$(shellcheck_level_count "${shellcheck_output}" "info")
        style_count=$(shellcheck_level_count "${shellcheck_output}" "style")

        local total_issues=$((error_count + warning_count + info_count + style_count))

        if [[ ${error_count} -gt 0 ]]; then
            print_check "All Shell Scripts ShellCheck" "FAIL" \
                "${total_issues} issues across ${script_count} scripts (${error_count} errors, ${warning_count} warnings, ${info_count} info, ${style_count} style)"
            echo -e "${RED}   Sample issues:${NC}"
            shellcheck_level_sample "${shellcheck_output}" 5 "error"
        elif [[ ${warning_count} -gt 0 ]]; then
            print_check "All Shell Scripts ShellCheck" "WARN" \
                "${total_issues} issues across ${script_count} scripts (${warning_count} warnings, ${info_count} info, ${style_count} style)"
            echo -e "${YELLOW}   Sample issues:${NC}"
            shellcheck_level_sample "${shellcheck_output}" 3 "warning"
        elif [[ $((info_count + style_count)) -gt 0 ]]; then
            print_check "All Shell Scripts ShellCheck" "WARN" \
                "${total_issues} issues across ${script_count} scripts (${info_count} info, ${style_count} style)"
            echo -e "${YELLOW}   Sample style/info issues:${NC}"
            shellcheck_level_sample "${shellcheck_output}" 3 "info" "style"
        else
            # A nonzero status and nothing to count: ShellCheck could not read or parse something
            print_check "All Shell Scripts ShellCheck" "FAIL" "ShellCheck exited with status ${shellcheck_exit_code} and no finding to count: ${shellcheck_output//$'\n'/ }"
        fi
        
        # Provide command for detailed analysis
        if [[ ${total_issues} -gt 10 ]]; then
            echo -e "${CYAN}   For detailed analysis, run: find . -name '*.sh' -exec shellcheck --check-sourced --enable=all {} +${NC}"
        fi
    fi
    end_category "All Shell Scripts"
}

# Function to run VS Code extension compatible ShellCheck
check_vscode_shellcheck() {
    print_section "VS CODE EXTENSION COMPATIBLE SHELLCHECK"
    begin_category
    
    if shellcheck_missing "VS Code ShellCheck Compatibility"; then
        end_category "VS Code ShellCheck"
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
    end_category "VS Code ShellCheck"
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
                status="${SCRIPT_STATUS[${script_name}]:-PASS}"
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
            status="${SCRIPT_STATUS[${script_name}]:-PASS}"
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

# print_check, named for the checks that report through a category: print_check
# counts the result for the category being run (begin_category .. end_category)
category_check() {
    print_check "$@"
}

SECURITY_STACK_DIR="deathstar-pi-hole-setup/stack/internet-monitoring"

#-------------------------------------------------------------------------------
# The pinned container images: lib/stack_versions.sh is the one list
#-------------------------------------------------------------------------------

declare -A STACK_IMAGE=()
declare -A STACK_BY_REPO=()
STACK_VERSIONS_LOADED="false"

# Reads the list once into STACK_IMAGE (service -> image) and STACK_BY_REPO (image
# name without tag -> image). The library is sourced in a subshell, as check_ntop_urls
# does with security_stack.sh, and only its data comes back
load_stack_versions() {
    local listing service image repo

    if [[ "${STACK_VERSIONS_LOADED}" == "true" ]]; then
        return 0
    fi
    if ! listing=$(
        # shellcheck disable=SC1091
        source "deathstar-pi-hole-setup/lib/stack_versions.sh" || exit 1
        while IFS= read -r service; do
            image=$(ds_stack_image "${service}") || exit 1
            repo=$(ds_image_repo "${image}") || exit 1
            printf '%s\t%s\t%s\n' "${service}" "${image}" "${repo}"
        done < <(ds_stack_services || true)
    ); then
        return 1
    fi
    while IFS=$'\t' read -r service image repo; do
        if [[ -n "${service}" ]]; then
            STACK_IMAGE["${service}"]="${image}"
            STACK_BY_REPO["${repo}"]="${image}"
        fi
    done <<<"${listing}"
    STACK_VERSIONS_LOADED="true"
    [[ ${#STACK_IMAGE[@]} -gt 0 ]]
}

# The image names of the list as one regular expression: a|b|c, dots escaped
stack_repo_regex() {
    local repo alt=""
    for repo in "${!STACK_BY_REPO[@]}"; do
        alt+="|${repo//./\\.}"
    done
    printf '%s\n' "${alt#|}"
}

# Prints "<service><TAB><line><TAB><image>" for every service of a compose file that has an
# image: line. Quotes and a trailing comment are dropped
compose_service_images() {
    awk '
        /^services:/ { in_services = 1; next }
        /^[^[:space:]#]/ { in_services = 0 }
        in_services && /^  [A-Za-z0-9_.-]+:[[:space:]]*(#.*)?$/ { service = $1; sub(/:$/, "", service); next }
        in_services && service != "" && /^    image:/ {
            image = $0
            sub(/^    image:[[:space:]]*/, "", image)
            sub(/[[:space:]]+#.*$/, "", image)
            gsub(/["\047]/, "", image)
            sub(/[[:space:]]+$/, "", image)
            print service "\t" NR "\t" image
        }
    ' "$1"
}

# The service names of a compose file, one per line
compose_service_names() {
    awk '
        /^services:/ { in_services = 1; next }
        /^[^[:space:]#]/ { in_services = 0 }
        in_services && /^  [A-Za-z0-9_.-]+:[[:space:]]*(#.*)?$/ { name = $1; sub(/:$/, "", name); print name }
    ' "$1"
}

# One service of a compose file: from its key to the next service key. Whole-line comments are
# left out, so a setting that is only mentioned in a comment (a commented-out max-size, a
# CMD-SHELL kept as a note) is not read as set
compose_service_block() {
    awk -v wanted="$2" '
        /^[^[:space:]#]/ { in_service = 0 }
        $0 ~ "^  " wanted ":[[:space:]]*(#.*)?$" { in_service = 1; next }
        in_service && /^  [^ #]/ { exit }
        in_service && /^[[:space:]]*#/ { next }
        in_service { print }
    ' "$1"
}

# The files that ship, as an array: everything git would add except the tests (they hold the
# old compose shapes on purpose) and this script (it names what it hunts for). Binary files
# are left out
declare -a SHIPPED_FILES=()
load_shipped_files() {
    local file

    if [[ ${#SHIPPED_FILES[@]} -gt 0 ]]; then
        return 0
    fi
    while IFS= read -r -d '' file; do
        case "${file}" in
            tests/* | integrity-check.sh) continue ;;
            *) ;;
        esac
        if [[ -f "${file}" ]] && grep -qI . -- "${file}"; then
            SHIPPED_FILES+=("${file}")
        fi
    done < <(list_repository_files || true)
}

# The shipped Unbound settings: custom.conf.d/deathstar.conf is mounted into the klutchell
# image, whose own config supplies everything else. The two TCP values the Pi runs with, the
# unit of the timeout written down, nothing the image owns, and unbound-checkconf
check_unbound_config() {
    local dir="${SECURITY_STACK_DIR}/unbound/custom.conf.d"
    local conf="${dir}/deathstar.conf"
    local owned_re='^[[:space:]]*(root-hints|auto-trust-anchor-file|directory|username|chroot|pidfile):'
    local lines value commented owned

    if [[ ! -f "${conf}" ]]; then
        category_check "Unbound config exists" "FAIL" "${conf} not found"
        return
    fi

    lines=$(grep -E '^[[:space:]]*tcp-idle-timeout:' "${conf}" || true)
    value=$(sed -E 's/^[[:space:]]*tcp-idle-timeout:[[:space:]]*//; s/[[:space:]]*(#.*)?$//' <<<"${lines}")
    if [[ "${value}" =~ ^[0-9]+$ && "${value}" -ge 120000 ]]; then
        category_check "Unbound tcp-idle-timeout is in milliseconds" "PASS" \
            "${value} ms; Unbound caps it at 120000 (2 minutes), which is what the audit expects"
    else
        category_check "Unbound tcp-idle-timeout is in milliseconds" "FAIL" \
            "Expected one numeric tcp-idle-timeout of at least 120000 (milliseconds; 300 would be 300 ms). Found: ${lines//$'\n'/; }"
    fi

    # The comment block right above the setting must name the unit
    commented=$(awk '/^[[:space:]]*#/ { block = block " " $0; next } /^[[:space:]]*tcp-idle-timeout:/ { print tolower(block); exit } { block = "" }' "${conf}")
    if [[ "${commented}" == *milliseconds* ]]; then
        category_check "Unbound tcp-idle-timeout unit is commented" "PASS" "The config says the value is in milliseconds"
    else
        category_check "Unbound tcp-idle-timeout unit is commented" "FAIL" "Add a comment above tcp-idle-timeout saying the value is in milliseconds"
    fi

    if [[ "$(grep -cE '^[[:space:]]*incoming-num-tcp:[[:space:]]*100[[:space:]]*$' "${conf}" || true)" -eq 1 ]]; then
        category_check "Unbound incoming-num-tcp is 100" "PASS" "100 buffers per thread"
    else
        category_check "Unbound incoming-num-tcp is 100" "FAIL" "Expected exactly one 'incoming-num-tcp: 100' line"
    fi
    if [[ "$(grep -cE '^[[:space:]]*port:[[:space:]]*5335[[:space:]]*$' "${conf}" || true)" -eq 1 ]]; then
        category_check "Unbound listens on 5335" "PASS" "Pi-hole's upstream is unbound#5335"
    else
        category_check "Unbound listens on 5335" "FAIL" "Expected exactly one 'port: 5335' line: Pi-hole's upstream is unbound#5335"
    fi

    owned=$(grep -nE "${owned_re}" "${conf}" || true)
    if [[ -z "${owned}" ]]; then
        category_check "Unbound config carries only our settings" "PASS" "Root hints, trust anchor, user and paths come from the image's own config"
    else
        category_check "Unbound config carries only our settings" "FAIL" "The image owns these settings: ${owned//$'\n'/; }"
    fi

    check_unbound_checkconf "${dir}"
}

# unbound-checkconf over the shipped folder: in the pinned image when it is already on this
# machine (the real layout: /etc/unbound/unbound.conf includes custom.conf.d/), otherwise with
# the host's own tool and a wrapper config that includes the same folder
check_unbound_checkconf() {
    local dir
    local name="Unbound config passes unbound-checkconf"
    local image output rc tmp_conf

    dir="$(cd "$1" && pwd)"
    load_stack_versions || true
    image="${STACK_IMAGE[unbound]:-}"
    if [[ -n "${image}" ]] && command -v docker >/dev/null 2>&1 && docker image inspect "${image}" >/dev/null 2>&1; then
        rc=0
        output=$(timeout 60 docker run --rm --pull=never --network none --entrypoint unbound-checkconf \
            -v "${dir}:/etc/unbound/custom.conf.d:ro" "${image}" /etc/unbound/unbound.conf 2>&1) || rc=$?
        case "${rc}" in
            0)
                category_check "${name}" "PASS" "No errors (checked in ${image}, as a recreate would load it)"
                return
                ;;
            1)
                category_check "${name}" "FAIL" "${output//$'\n'/ }"
                return
                ;;
            *) ;; # Docker could not run it: fall back to the host's tool
        esac
    fi
    if ! command -v unbound-checkconf >/dev/null 2>&1; then
        category_check "${name}" "WARN" "Neither ${image:-the Unbound image} nor unbound-checkconf is available here - skipped"
        return
    fi
    if ! tmp_conf=$(mktemp "${TMPDIR:-/tmp}/unbound-check.XXXXXX"); then
        category_check "${name}" "WARN" "Could not create a temporary file - skipped"
        return
    fi
    # The image's own paths (user, chroot, directory) do not exist here
    printf 'server:\n    username: ""\n    chroot: ""\n    directory: ""\ninclude-toplevel: "%s/*.conf"\n' "${dir}" >"${tmp_conf}"
    if output=$(unbound-checkconf "${tmp_conf}" 2>&1); then
        category_check "${name}" "PASS" "No errors (checked with the host's unbound-checkconf)"
    else
        category_check "${name}" "FAIL" "${output//${tmp_conf}/unbound.conf}"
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
    if ! output=$(docker compose -f "${compose}" config -q 2>&1); then
        category_check "${name}" "FAIL" "${output//$'\n'/ }"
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
    local file
    if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        git ls-files -z --cached --others --exclude-standard
    else
        # Without a usable git (not installed, or another user's checkout) the paths lose their ./
        # so that the callers see the same names either way
        while IFS= read -r -d '' file; do
            printf '%s\0' "${file#./}"
        done < <(find . -type f -not -path './.git' -not -path './.git/*' -print0 || true)
    fi
}

# No private key, key file, token, credential, host key or Tailscale state may be committed, and
# no password may be written into a file as a literal value
check_no_secret_files() {
    local key_re='-----BEGIN ([A-Z ]*PRIVATE KEY|CERTIFICATE)-----'
    local token_re='tskey-[A-Za-z0-9-]{16,}|tk_[a-z0-9]{29}|gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,}'
    token_re+='|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|[Bb]earer[[:space:]]+[A-Za-z0-9._~+/-]{20,}'
    local secret_re='(PASSWORD|PASSWD|SECRET|API_?KEY|PASSPHRASE|TOKEN)[A-Za-z0-9_]*["'\'']?[[:space:]]*[=:][[:space:]]*["'\'']?[A-Za-z0-9+/_.!@#%^&*-]{8,}'
    local placeholder_re='placeholder|changeme|change-me|change_me|example|your[-_]|xxxx|redacted'
    local file hit flagged="" scanned=0

    while IFS= read -r -d '' file; do
        if [[ ! -f "${file}" ]]; then
            continue
        fi
        scanned=$((scanned + 1))
        if [[ "${file}" == gatekeeper/token ]]; then
            flagged+=" ${file}"
            continue
        fi
        case "${file##*/}" in
            "fing_api_key" | "local_config.json" | *.key | *.pem | *.p12 | *.pfx | *.crt | *.csr | *.rdb | *.pcap | *.db | *.sqlite* | .env | *.env)
                flagged+=" ${file}"
                continue
                ;;
            ssh_host_* | id_rsa* | id_ed25519* | id_ecdsa* | tailscaled.state | authorized_keys | *known_hosts* | *passkey* | *credential*)
                flagged+=" ${file}"
                continue
                ;;
            *) ;;
        esac
        if grep -qIE -e "${key_re}" -e "${token_re}" -- "${file}"; then
            flagged+=" ${file}"
            continue
        fi
        # NOPASSWD: is a sudoers tag (bridge/app.py shows the rule for its reboot button), not a password,
        # and an anchored regular expression (_ANNOUNCE_TOKEN_RE) is the shape of a token, not one
        hit=$(sed -e 's/NOPASSWD://g' -e 's/_RE = re\.compile(r"\^\[[^"]*\$")//g' -- "${file}" | grep -IE -e "${secret_re}" | grep -Eiv -e "${placeholder_re}" || true)
        if [[ -n "${hit}" ]]; then
            flagged+=" ${file}"
        fi
    done < <(list_repository_files || true)

    if [[ -z "${flagged}" ]]; then
        category_check "No secrets, keys or credential files in the repository" "PASS" \
            "Scanned ${scanned} files for key files, private keys, tokens and literal passwords"
    else
        category_check "No secrets, keys or credential files in the repository" "FAIL" "Remove:${flagged}"
    fi
}

# An address that may appear in a public repository: loopback, the network and mask addresses
# of the private ranges, the reserved documentation ranges (RFC 5737), public resolvers, router
# examples, and the two addresses that were public before this check existed. The tailnet
# address of the ntfy bind default may only stay where it already was
ip_is_allowed() {
    local ip="$1" file="$2"

    case "${ip}" in
        127.* | 255.* | 0.0.0.0 | 192.168.0.0 | 169.254.0.0 | 172.16.0.0 | 10.0.0.0) return 0 ;;
        192.0.2.* | 198.51.100.* | 203.0.113.*) return 0 ;;
        1.1.1.1 | 1.0.0.1 | 8.8.8.8 | 8.8.4.4 | 9.9.9.9 | 192.168.0.1 | 192.168.1.1 | 192.168.122.159) return 0 ;;
        100.115.237.31)
            case "${file}" in
                "${SECURITY_STACK_DIR}/docker-compose.security.yml" | deathstar-pi-hole-setup/lib/security_stack.sh) return 0 ;;
                README.md | docs/pi/README.md | integrity-check.sh) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        # The tailnet range in the gatekeeper API's and the Bridge's address checks, not a machine's address
        100.64.0.[0]) [[ "${file}" == gatekeeper/gatekeeper_api.py || "${file}" == bridge/gatekeeper_tab.py ]] ;;
        # The example placeholder in the Command tab's enroll form
        192.168.0.[5]0) [[ "${file}" == bridge/index.html ]] ;;
        *) return 1 ;;
    esac
}

# Is the text (a string like host.service.d) a systemd unit name, not an email domain?
domain_is_unit_name() {
    case "${1##*.}" in
        service | socket | timer | target | mount | path | slice | scope | d | conf) return 0 ;;
        *) return 1 ;;
    esac
}

# A public repository must not carry a personal email address, a Tailscale name or a real
# network address. Placeholders (example.*, *.invalid, documentation ranges) are fine
check_no_personal_data() {
    local name="No personal email or real network address in the repository"
    local email_re='[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+'
    local ip_re='[0-9]+(\.[0-9]+){3,}'
    local tailnet_re='[.]ts[.]net|fd7a:115c:a1e[0]'
    local file entry lineno match domain ip octet valid public_prefix hits="" scanned=0
    local -a octets=()

    while IFS= read -r -d '' file; do
        if [[ ! -f "${file}" ]] || ! grep -qI . -- "${file}"; then
            continue
        fi
        scanned=$((scanned + 1))
        # The gatekeeper API's source check names Tailscale's public IPv6 prefix
        public_prefix=""
        if [[ "${file}" == gatekeeper/gatekeeper_api.py ]]; then
            public_prefix='s|"fd7a:115c:a1e[0]::/48"||g'
        fi
        if grep -qE -e "${tailnet_re}" < <(sed -e "${public_prefix}" -- "${file}" || true); then
            hits+=" ${file}(tailnet name)"
        fi
        while IFS= read -r entry; do
            lineno="${entry%%:*}"
            match="${entry#*:}"
            domain="${match#*@}"
            case "${domain}" in
                example.* | *.example | *.example.com | *.example.org | *.example.net | *.invalid | *.test | *.local | *.lan) continue ;;
                github.com | *.github.com) continue ;;
                [0-9]*.[0-9]*.[0-9]*.[0-9]*) continue ;;
                *) ;;
            esac
            if domain_is_unit_name "${domain}"; then
                continue
            fi
            hits+=" ${file}:${lineno}(email)"
        done < <(grep -noE -e "${email_re}" -- "${file}" || true)
        while IFS= read -r entry; do
            lineno="${entry%%:*}"
            ip="${entry#*:}"
            IFS=. read -r -a octets <<<"${ip}"
            # Only four numbers of at most 255 are an address: 10.1.2.3.4 or 300.1.1.1 are not
            valid="false"
            if [[ ${#octets[@]} -eq 4 ]]; then
                valid="true"
                for octet in "${octets[@]}"; do
                    if (( 10#${octet} > 255 )); then
                        valid="false"
                    fi
                done
            fi
            if [[ "${valid}" == "true" ]] && ! ip_is_allowed "${ip}" "${file}"; then
                hits+=" ${file}:${lineno}(${ip})"
            fi
        done < <(grep -noE -e "${ip_re}" -- "${file}" || true)
    done < <(list_repository_files || true)

    if [[ -z "${hits}" ]]; then
        category_check "${name}" "PASS" "Scanned ${scanned} files: only placeholders, documentation ranges and the addresses that were already public"
    else
        category_check "${name}" "FAIL" "Replace with a placeholder or an .env value:${hits}"
    fi
}

# No script creates, edits or suggests a sudoers rule, and none passes a password along: a
# passwordless sudo rule is something its owner writes by hand. pi-audit.sh may read the
# rules (NOPASSWD is its only appearance); comment lines are not code
check_no_sudo_automation() {
    local name="No script writes a sudoers rule or passes a password"
    local password_re='visudo|sudo[[:space:]]+(-[A-Za-z]*S[A-Za-z]*|--stdin)|chpasswd|passwd[[:space:]]+--stdin'
    local write_re='(>>?[[:space:]]*[^[:space:]|;&]*|(^|[^A-Za-z])(tee|cp|mv|install|ln)[[:space:]][^|;&]*|sed[[:space:]]+-i[^|;&]*)sudoers'
    local file found="" scanned=0 hits

    while IFS= read -r -d '' file; do
        if [[ "${file}" != *.sh || "${file}" == tests/* || "${file}" == integrity-check.sh || ! -f "${file}" ]]; then
            continue
        fi
        scanned=$((scanned + 1))
        hits=$(grep -nE -e "${password_re}" -e "${write_re}" -- "${file}" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
        if [[ "${file}" != */pi-audit.sh ]]; then
            hits+=$(grep -n 'NOPASSWD' -- "${file}" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
        fi
        if [[ -n "${hits}" ]]; then
            found+=" ${file}"
        fi
    done < <(list_repository_files || true)

    if [[ -z "${found}" ]]; then
        category_check "${name}" "PASS" "Scanned ${scanned} scripts: none writes sudoers, pipes a password or mentions NOPASSWD outside the audit"
    else
        category_check "${name}" "FAIL" "These scripts must not touch sudoers or passwords:${found}"
    fi
}

# Nothing opens port 3000 in the firewall: ntopng binds localhost only, so a rule would just
# wait for something else to claim the port. Removing one (ufw delete) is fine
check_no_ufw_3000_rule() {
    local name="No script creates a firewall rule for port 3000"
    local rule_re='ufw[[:space:]].*(allow|limit|insert).*(^|[^0-9])3000([^0-9]|$)'
    local file found="" hits

    while IFS= read -r -d '' file; do
        if [[ "${file}" != *.sh || "${file}" == tests/* || "${file}" == integrity-check.sh || ! -f "${file}" ]]; then
            continue
        fi
        hits=$(grep -nE -e "${rule_re}" -- "${file}" | grep -vE '^[0-9]+:[[:space:]]*#' | grep -v 'delete' || true)
        if [[ -n "${hits}" ]]; then
            found+=" ${file}"
        fi
    done < <(list_repository_files || true)

    if [[ -z "${found}" ]]; then
        category_check "${name}" "PASS" "ntopng binds 127.0.0.1:3000 only; update.sh removes a stale rule"
    else
        category_check "${name}" "FAIL" "These scripts open port 3000:${found}"
    fi
}

#-------------------------------------------------------------------------------
# Container versions: the compose template against the one list
#-------------------------------------------------------------------------------

# The compose template is static YAML and cannot read lib/stack_versions.sh, so each of its
# image: lines is compared with the list and every service in it must be listed
check_template_versions() {
    local compose="${SECURITY_STACK_DIR}/docker-compose.security.yml"
    local name="Compose template tags match the version list"
    local service lineno image want service_name bad="" checked=0
    local -A has_image=()

    if [[ ! -f "${compose}" ]]; then
        category_check "${name}" "FAIL" "${compose} not found"
        return
    fi
    if ! load_stack_versions; then
        category_check "${name}" "FAIL" "Could not read the list in deathstar-pi-hole-setup/lib/stack_versions.sh"
        return
    fi
    while IFS=$'\t' read -r service lineno image; do
        checked=$((checked + 1))
        has_image["${service}"]="true"
        want="${STACK_IMAGE[${service}]:-}"
        if [[ -z "${want}" ]]; then
            bad+=" ${compose}:${lineno} ${service} is not in lib/stack_versions.sh;"
        elif [[ "${image}" != "${want}" ]]; then
            bad+=" ${compose}:${lineno} ${service} runs ${image} but the list pins ${want};"
        fi
    done < <(compose_service_images "${compose}" || true)
    while IFS= read -r service_name; do
        if [[ -z "${has_image[${service_name}]:-}" ]]; then
            bad+=" ${service_name} has no image: line;"
        fi
    done < <(compose_service_names "${compose}" || true)

    if [[ -z "${bad}" && "${checked}" -gt 0 ]]; then
        category_check "${name}" "PASS" "${checked} services in the template, every tag is the one in lib/stack_versions.sh"
    else
        category_check "${name}" "FAIL" "Make them agree (lib/stack_versions.sh is the list):${bad:- no image lines found}"
    fi
}

# No floating tag for an image of the list, anywhere that ships. The speedtest exporter's
# digest-pinned form (latest@sha256:...) and the Fing agent (not in the list) are the two
# named exceptions
check_no_floating_tags() {
    local name="No :latest tag for a pinned image"
    local alt floating_re untagged_re file hits found=""

    if ! load_stack_versions; then
        category_check "${name}" "FAIL" "Could not read the list in deathstar-pi-hole-setup/lib/stack_versions.sh"
        return
    fi
    load_shipped_files
    alt="$(stack_repo_regex)"
    floating_re="(${alt}):latest(\$|[^@A-Za-z0-9_.-])"
    untagged_re="image:[[:space:]]*['\"]?(${alt})['\"]?[[:space:]]*(#.*)?\$"
    for file in "${SHIPPED_FILES[@]}"; do
        hits=$(grep -nE -e "${floating_re}" -e "${untagged_re}" -- "${file}" | head -n 3 || true)
        if [[ -n "${hits}" ]]; then
            found+=" ${file}:${hits%%:*}"
        fi
    done

    if [[ -z "${found}" ]]; then
        category_check "${name}" "PASS" "Only the digest-pinned speedtest exporter and the Fing agent float"
    else
        category_check "${name}" "FAIL" "Pin them in lib/stack_versions.sh:${found}"
    fi
}

# Every image:tag the shipped files write down (docs and rollback notes included) is the pinned one
check_image_references_agree() {
    local name="Every image tag written in the repository is the pinned one"
    local alt ref_re file entry lineno ref base repo found="" checked=0

    if ! load_stack_versions; then
        category_check "${name}" "FAIL" "Could not read the list in deathstar-pi-hole-setup/lib/stack_versions.sh"
        return
    fi
    load_shipped_files
    alt="$(stack_repo_regex)"
    ref_re="(${alt}):[A-Za-z0-9_][A-Za-z0-9_.-]*(@sha256:[0-9a-f]{64})?"
    for file in "${SHIPPED_FILES[@]}"; do
        # The list itself (and the retired tags next to it) is the one place that may differ
        if [[ "${file}" == deathstar-pi-hole-setup/lib/stack_versions.sh ]]; then
            continue
        fi
        while IFS= read -r entry; do
            lineno="${entry%%:*}"
            ref="${entry#*:}"
            # A sentence can end right after a tag ("ntopng-arm64:7.1."): that dot is not part of it
            ref="${ref%"${ref##*[A-Za-z0-9_]}"}"
            base="${ref%%@*}"
            repo="${base%:*}"
            checked=$((checked + 1))
            if [[ "${ref}" != "${STACK_BY_REPO[${repo}]:-}" ]]; then
                found+=" ${file}:${lineno} has ${ref} (the list pins ${STACK_BY_REPO[${repo}]:-nothing});"
            fi
        done < <(grep -noE -e "${ref_re}" -- "${file}" || true)
    done

    if [[ -z "${found}" ]]; then
        category_check "${name}" "PASS" "${checked} image references outside lib/stack_versions.sh agree with it"
    else
        category_check "${name}" "FAIL" "Update them to the list, or drop the tag:${found}"
    fi
}

# The pinned-image table of README.md is generated from the list (ds_stack_markdown_table in
# lib/stack_versions.sh) and sits between two marker lines. check_image_references_agree only
# catches a tag that is stale; this one also catches a row nobody added, removed or reordered
check_readme_version_table() {
    local name="README pinned-image table matches the version list"
    local readme="README.md"
    local begin='<!-- stack-versions:begin -->' end='<!-- stack-versions:end -->'
    local want content have found="" shown=0 i rows
    local -a want_rows=() have_rows=()

    if [[ ! -f "${readme}" ]]; then
        category_check "${name}" "FAIL" "${readme} not found"
        return
    fi
    if ! want=$(
        # shellcheck disable=SC1091
        source "deathstar-pi-hole-setup/lib/stack_versions.sh" || exit 1
        ds_stack_markdown_table
    ); then
        category_check "${name}" "FAIL" "Could not read the list in deathstar-pi-hole-setup/lib/stack_versions.sh"
        return
    fi
    # Without carriage returns, so a Windows checkout compares the same
    content=$(tr -d '\r' <"${readme}")
    if [[ "$(grep -cxF -- "${begin}" <<<"${content}" || true)" != "1" || "$(grep -cxF -- "${end}" <<<"${content}" || true)" != "1" ]]; then
        category_check "${name}" "FAIL" "${readme} must have the lines ${begin} and ${end} once each, around the table"
        return
    fi
    have=$(awk -v b="${begin}" -v e="${end}" '$0 == b { on = 1; next } $0 == e { on = 0 } on' <<<"${content}")
    # Blank lines around the table (a Markdown table needs them) are not part of it
    have="${have#"${have%%[!$'\n']*}"}"
    mapfile -t want_rows <<<"${want}"
    mapfile -t have_rows <<<"${have}"
    rows=${#want_rows[@]}
    if [[ ${#have_rows[@]} -gt ${rows} ]]; then
        rows=${#have_rows[@]}
    fi
    for ((i = 0; i < rows; i++)); do
        if [[ "${want_rows[i]:-}" != "${have_rows[i]:-}" ]]; then
            shown=$((shown + 1))
            if [[ ${shown} -le 3 ]]; then
                found+=" line $((i + 1)) of the table has \"${have_rows[i]:-nothing}\" but the list gives \"${want_rows[i]:-nothing}\";"
            fi
        fi
    done

    if [[ ${shown} -eq 0 ]]; then
        category_check "${name}" "PASS" "${#want_rows[@]} lines, the same as ds_stack_markdown_table prints"
    else
        category_check "${name}" "FAIL" "Regenerate it (source deathstar-pi-hole-setup/lib/stack_versions.sh && ds_stack_markdown_table):${found}"
    fi
}

# The abandoned mvance Unbound image appears only where the migration and rollback need to name
# it: the code that recognises and swaps it, the audit's old-image notice and the notes
check_no_mvance() {
    local name="The abandoned Unbound image is named only where the migration needs it"
    local file allowed entry found=""
    local -a allowed_files=(
        "deathstar-pi-hole-setup/lib/stack_migration.sh"
        "deathstar-pi-hole-setup/lib/stack_versions.sh"
        "deathstar-pi-hole-setup/lib/security_stack.sh"
        "deathstar-pi-hole-setup/pi-audit.sh"
        "${SECURITY_STACK_DIR}/unbound/ROLLBACK.txt"
        "docs/pi/README.md"
        "README.md"
    )

    load_shipped_files
    for file in "${SHIPPED_FILES[@]}"; do
        if ! grep -qi 'mvance' -- "${file}"; then
            continue
        fi
        allowed="false"
        for entry in "${allowed_files[@]}"; do
            if [[ "${file}" == "${entry}" ]]; then
                allowed="true"
            fi
        done
        if [[ "${allowed}" == "false" ]]; then
            found+=" ${file}"
        fi
    done

    if [[ -z "${found}" ]]; then
        category_check "${name}" "PASS" "Not in the compose template, setup, update, config or any other file"
    else
        category_check "${name}" "FAIL" "The old image must not be shipped or pulled:${found}"
    fi
}

# Unbound's healthcheck runs drill directly (the image is distroless: no shell, so a CMD-SHELL
# check could never run) with -p before @server (this build's drill rejects the reverse)
check_unbound_healthcheck() {
    local compose="${SECURITY_STACK_DIR}/docker-compose.security.yml"
    local name="Unbound healthcheck is a CMD that runs drill"
    local test_re='test:[[:space:]]*\["CMD",[[:space:]]*"drill",[[:space:]]*"-p",[[:space:]]*"5335",[[:space:]]*"@127\.0\.0\.1"'
    local block

    block=$(compose_service_block "${compose}" unbound || true)
    if [[ -z "${block}" ]]; then
        category_check "${name}" "FAIL" "The unbound service was not found in ${compose}"
    elif [[ "${block}" == *CMD-SHELL* ]]; then
        category_check "${name}" "FAIL" "CMD-SHELL needs a shell and the image has none: use [\"CMD\", \"drill\", \"-p\", \"5335\", \"@127.0.0.1\", ...]"
    elif [[ "${block}" =~ ${test_re} ]]; then
        category_check "${name}" "PASS" "CMD drill -p 5335 @127.0.0.1: no shell involved, arguments in the order this drill accepts"
    else
        category_check "${name}" "FAIL" "Expected test: [\"CMD\", \"drill\", \"-p\", \"5335\", \"@127.0.0.1\", ...] for unbound"
    fi
}

# drill takes -p before @server in the klutchell build, and the old order is easy to write back
check_drill_argument_order() {
    local name="drill arguments are in the order the image accepts"
    local wrong_re='drill[^#]*@127\.0\.0\.1[^#]*[ ",]-p[ ",]'
    local file hits found=""

    load_shipped_files
    for file in "${SHIPPED_FILES[@]}"; do
        hits=$(grep -nE -e "${wrong_re}" -- "${file}" | head -n 1 || true)
        if [[ -n "${hits}" ]]; then
            found+=" ${file}:${hits%%:*}"
        fi
    done

    if [[ -z "${found}" ]]; then
        category_check "${name}" "PASS" "Every drill call writes -p 5335 before @127.0.0.1"
    else
        category_check "${name}" "FAIL" "Write -p 5335 @127.0.0.1, not @127.0.0.1 -p 5335:${found}"
    fi
}

# Every service of the template carries its own log limits. The renderer copies services into
# the override file, so an anchor at the top of the template would not travel with them
check_template_log_limits() {
    local compose="${SECURITY_STACK_DIR}/docker-compose.security.yml"
    local name="Every template service has log limits"
    local service block missing="" checked=0 anchors

    while IFS= read -r service; do
        block=$(compose_service_block "${compose}" "${service}" || true)
        checked=$((checked + 1))
        if [[ "${block}" != *"driver: json-file"* || "${block}" != *'max-size: "10m"'* || "${block}" != *'max-file: "3"'* ]]; then
            missing+=" ${service}"
        fi
    done < <(compose_service_names "${compose}" || true)
    anchors=$(grep -vE '^[[:space:]]*#' "${compose}" | grep -E 'x-logging|\*logging|&logging|<<:' || true)

    if [[ "${checked}" -eq 0 ]]; then
        category_check "${name}" "FAIL" "No services found in ${compose}"
    elif [[ -n "${missing}" ]]; then
        category_check "${name}" "FAIL" "json-file, max-size \"10m\" and max-file \"3\" are missing for:${missing}"
    elif [[ -n "${anchors}" ]]; then
        category_check "${name}" "FAIL" "Spell the logging block out per service: the renderer copies services, not the top-level anchor"
    else
        category_check "${name}" "PASS" "${checked} services: json-file, max-size 10m, max-file 3, written out per service"
    fi
}

#-------------------------------------------------------------------------------
# The tools pinned outside the compose stacks
#-------------------------------------------------------------------------------
# lib/stack_versions.sh holds Ansible's floor and PADD's pin. Ansible is only installed with a version named (the
# floor, or a newer one already there) and PADD at its pin: any other install would float past the list
check_pinned_tools() {
    local name="Ansible installs name a version and PADD is the pinned release"
    local file found="" hits pins
    local float_re='pi-hole/PADD/(master|development)|ansible-galaxy[^|;&]*--upgrade'
    float_re+='|pip[^|;&]*[[:space:]]install[[:space:]]+([^|;&]*[[:space:]])?"?ansible(["[:space:]]|$)'

    # shellcheck disable=SC1091
    pins=$(source "deathstar-pi-hole-setup/lib/stack_versions.sh" && printf '%s %s %s' "${DS_ANSIBLE_VERSION-}" "${DS_PADD_VERSION-}" "${DS_PADD_SHA256-}") || pins=""
    if [[ ! "${pins}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\ v[0-9]+\.[0-9]+(\.[0-9]+)?\ [0-9a-f]{64}$ ]]; then
        category_check "${name}" "FAIL" "lib/stack_versions.sh must set DS_ANSIBLE_VERSION, DS_PADD_VERSION (a release tag) and DS_PADD_SHA256"
        return
    fi
    load_shipped_files
    for file in "${SHIPPED_FILES[@]}"; do
        if [[ "${file}" != deathstar-pi-hole-setup/*.sh ]]; then
            continue
        fi
        hits=$(grep -nE -e "${float_re}" -- "${file}" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
        if [[ -n "${hits}" ]]; then
            found+=" ${file}:${hits%%:*}"
        fi
    done

    if [[ -z "${found}" ]]; then
        category_check "${name}" "PASS" "No script installs PADD from a branch, installs ansible without its version or upgrades the collections"
    else
        category_check "${name}" "FAIL" "These install a floating Ansible or PADD (use lib/stack_versions.sh):${found}"
    fi
}

check_stack_versions() {
    print_section "CONTAINER VERSIONS"
    begin_category
    check_template_versions
    check_no_floating_tags
    check_image_references_agree
    check_readme_version_table
    check_no_mvance
    check_unbound_healthcheck
    check_drill_argument_order
    check_template_log_limits
    check_pinned_tools
    end_category "Container Versions"
}

#-------------------------------------------------------------------------------
# The unit tests in tests/
#-------------------------------------------------------------------------------

# Runs every suite in tests/ and reads the line each prints: "<name>: N passed, M failed",
# plus " (K skipped)" when a check needed a tool this machine does not have. The suites work
# in their own scratch directories and change nothing else, so they run side by side
check_unit_tests() {
    print_section "UNIT TESTS"
    begin_category

    local out suite name rc summary line failures i
    local passed failed skipped
    local summary_re='^[^:]+: ([0-9]+) passed, ([0-9]+) failed( \(([0-9]+) skipped\))?$'
    local -a suites=() pids=() runner=(bash)

    while IFS= read -r -d '' suite; do
        suites+=("${suite}")
    done < <(find tests -maxdepth 1 -name '*-tests.sh' -print0 | sort -z || true)
    if [[ ${#suites[@]} -eq 0 ]]; then
        category_check "Unit tests exist" "FAIL" "No tests/*-tests.sh found"
        end_category "Unit Tests"
        return
    fi
    if ! out=$(mktemp -d "${TMPDIR:-/tmp}/integrity-tests.XXXXXX"); then
        category_check "Unit tests run" "WARN" "Could not create a temporary directory - skipped"
        end_category "Unit Tests"
        return
    fi
    if command -v timeout >/dev/null 2>&1; then
        runner=(timeout 600 bash)
    fi

    for suite in "${suites[@]}"; do
        name="${suite##*/}"
        name="${name%-tests.sh}"
        (
            rc=0
            "${runner[@]}" "${suite}" >"${out}/${name}.out" 2>&1 || rc=$?
            echo "${rc}" >"${out}/${name}.rc"
        ) &
        pids+=("$!")
    done
    for i in "${!pids[@]}"; do
        wait "${pids[${i}]}" || true
    done

    for suite in "${suites[@]}"; do
        name="${suite##*/}"
        name="${name%-tests.sh}"
        rc="$(cat "${out}/${name}.rc" 2>/dev/null || echo 1)"
        summary="$(grep -E "${summary_re}" "${out}/${name}.out" | tail -n 1 || true)"
        failures="$(grep -m 3 '^  FAIL:' "${out}/${name}.out" || true)"
        failures="${failures//$'\n'/ }"
        # Square brackets would be read as markup by the report
        failures="${failures//\[/(}"
        failures="${failures//\]/)}"
        if [[ "${rc}" == "124" ]]; then
            category_check "Unit tests: ${name}" "FAIL" "Timed out after 600 seconds"
        elif [[ ! "${summary}" =~ ${summary_re} ]]; then
            line="$(tail -n 1 "${out}/${name}.out" 2>/dev/null || true)"
            line="${line//\[/(}"
            line="${line//\]/)}"
            category_check "Unit tests: ${name}" "FAIL" "No result line (exit ${rc}). Last line: ${line}"
        else
            passed="${BASH_REMATCH[1]}"
            failed="${BASH_REMATCH[2]}"
            skipped="${BASH_REMATCH[4]:-0}"
            if [[ "${failed}" -gt 0 || "${rc}" != "0" ]]; then
                category_check "Unit tests: ${name}" "FAIL" "${failed} failed, ${passed} passed (exit ${rc}). ${failures}"
            elif [[ "${skipped}" -gt 0 ]]; then
                category_check "Unit tests: ${name}" "WARN" "${passed} passed, ${skipped} skipped because a tool is missing here (the suite names them)"
            else
                category_check "Unit tests: ${name}" "PASS" "${passed} passed"
            fi
        fi
    done
    rm -rf "${out:?}"
    end_category "Unit Tests"
}

check_security_stack() {
    print_section "SECURITY STACK CONFIGURATION"
    begin_category
    check_unbound_config
    check_security_compose
    check_ntopng_local_build
    check_no_secret_files
    check_no_personal_data
    check_no_sudo_automation
    check_no_ufw_3000_rule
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
    for rel in setup.sh lib/config.json stack/internet-monitoring/unbound/custom.conf.d/deathstar.conf; do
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

# count_noun <n> <singular> <plural>: "1 check", "3 checks"
count_noun() {
    if [[ "$1" -eq 1 ]]; then
        echo "$1 $2"
    else
        echo "$1 $3"
    fi
}

generate_report() {
    print_section "INTEGRITY CHECK REPORT"
    
    # Every category reported its own outcome (end_category), from the results of its own
    # checks. There is no matching of check names to categories to get wrong: a failure that
    # no name pattern knew used to be counted nowhere, and the summary said EXCELLENT over it.
    local total_categories=${TOTAL_CATEGORIES}
    local failed_categories=${FAILED_CATEGORIES}
    local warning_categories=${WARNING_CATEGORIES}
    local passed_categories=${PASSED_CATEGORIES}
    
    # A result is counted even if it was reported outside any category: FAILED_CHECKS goes up
    # for every FAIL, so such a failure still fails the run and is never called EXCELLENT
    if [[ ${FAILED_CHECKS} -gt 0 && ${failed_categories} -eq 0 ]]; then
        failed_categories=1
        total_categories=$((total_categories + 1))
    fi

    local success_rate=0
    if [[ ${total_categories} -gt 0 ]]; then
        success_rate=$((passed_categories * 100 / total_categories))
    fi

    # The status follows the exit status and what the run left out, so it never sounds surer than
    # the run was. A check that could not run here (no ShellCheck, no docker compose, ...) ends as a
    # warning, never as a pass, and --skip-tests leaves the unit tests out without any result at all:
    # either keeps the run from EXCELLENT and from "everything passed".
    local -a left_out=()
    if [[ ${WARNING_CHECKS} -gt 0 ]]; then
        left_out+=("$(count_noun "${WARNING_CHECKS}" warning warnings): a check that could not run here is a warning, not a pass (listed below)")
    fi
    if [[ "${RUN_UNIT_TESTS}" != "true" ]]; then
        left_out+=("the unit tests were left out (--skip-tests)")
    fi

    local overall_status status_message failed_noun category_noun
    if [[ ${FAILED_CHECKS} -gt 0 || ${failed_categories} -gt 0 ]]; then
        overall_status="NEEDS ATTENTION"
        failed_noun="$(count_noun "${FAILED_CHECKS}" check checks)"
        category_noun="$(count_noun "${failed_categories}" category categories)"
        status_message="${failed_noun} failed in ${category_noun} (exit status 1). Review the failed checks below."
    elif [[ ${#left_out[@]} -gt 0 ]]; then
        overall_status="GOOD"
        status_message="No check failed (exit status 0), but not everything was verified:"
        for item in "${left_out[@]}"; do
            status_message+=$'\n'"- ${item}"
        done
    else
        overall_status="EXCELLENT"
        status_message="No check failed and none was skipped (exit status 0)."
    fi
    
    # Use category-based summary for meaningful statistics
    rich_summary "${total_categories}" "${passed_categories}" "${warning_categories}" "${failed_categories}" "${success_rate}" "${overall_status}" "${status_message}"
    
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
    
    if [[ ${FAILED_CHECKS} -gt 0 || ${failed_categories} -gt 0 ]]; then
        echo -e "${RED}❌ Integrity check FAILED: ${FAILED_CHECKS} check(s) failed (exit status 1)${NC}"
        return 1
    fi
    
    if [[ ${#left_out[@]} -gt 0 ]]; then
        echo -e "${YELLOW}⚠️  Integrity check finished with no failed check (exit status 0), but it was not a clean pass: see the status above.${NC}"
    else
        echo -e "${GREEN}✨ Enhanced integrity check completed!${NC}"
    fi
}

show_usage() {
    cat <<'EOF'
Usage: ./integrity-check.sh [--urls] [--drift] [--online] [--skip-tests] [-h | --help]

Validates the scripts, the shipped security stack, the container versions, the deploy
set and the unit tests in tests/. It runs offline by default and never changes
anything outside its own temporary directories: it does not install anything
either. Three categories need ShellCheck; when it is missing they say so and are
skipped (a warning).

  --urls        also check that the pinned ntopng packages can still be downloaded
  --drift       also compare the scripts on the Pi with this repository (read-only
                SSH; DEATHSTAR_PI_HOST and DEATHSTAR_PI_USER come from .env)
  --online      both of the above
  --skip-tests  leave out the unit tests in tests/ (they take a few minutes)
  -h, --help    show this help

Exit status: 0 when no check failed (warnings are listed and do not fail the run),
1 when at least one check failed, or when it is run as root or from the wrong
directory, 64 for an unknown option.

The OVERALL STATUS line follows that and what the run left out: NEEDS ATTENTION when a
check failed (exit status 1); GOOD when none failed but there are warnings (a check that
could not run here is a warning, not a pass) or --skip-tests left the tests out; EXCELLENT
only when nothing failed and nothing was left out.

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
            "--skip-tests") RUN_UNIT_TESTS="false" ;;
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
    check_stack_versions           # NEW - compose template vs lib/stack_versions.sh, log limits
    check_deploy_set               # NEW - config.json lists vs the deploy set, drift logic

    # The unit tests in tests/ (--skip-tests leaves them out)
    if [[ "${RUN_UNIT_TESTS}" == "true" ]]; then
        check_unit_tests
    fi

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
    
    # Generate final report: its status is the exit status of the run
    # (1 when any check failed, 0 otherwise)
    generate_report
}

# Run when executed, also when piped into "bash -s" (which leaves BASH_SOURCE empty and would otherwise
# check nothing and exit 0), but not when the unit tests source the functions
if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
    # Check if running as root
    if [[ ${EUID} -eq 0 ]]; then
        echo -e "${RED}❌ This script should not be run as root${NC}"
        exit 1
    fi

    main "$@"
    exit $?
fi