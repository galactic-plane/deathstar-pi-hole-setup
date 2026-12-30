#!/bin/bash
#===============================================================================
# File: remove.sh
# Project: Death Star Pi-hole Setup
# Description: Complete removal script that uninstalls all Death Star Pi
#              components and cleans up the system. Works even if setup was
#              never run - will attempt to remove everything.
#
#              The internet-monitoring stack also holds the five security
#              services (Unbound, Suricata, ntopng, Alertmanager and ntfy), so
#              removing the stack removes them too - the plan and the summary
#              say so. The Death Star Bridge, the Fing agent, pi-audit.sh and
#              the image CVE scan's state (~/image-scan) are not part of the
#              stack and are always left in place; only the cron jobs setup
#              added for the scan go with the monitoring stack. Docker cleanup
#              keeps images tagged as rollback copies and the declared
#              local-build images (DS_LOCAL_BUILD_IMAGE_GLOBS), which exist in
#              no registry to pull back; only removing Docker completely -
#              an explicit, separate plan item - deletes those.
#
#              REMOVE_ALL Flag: Set REMOVE_ALL=true at the top of this script
#              to automatically enable ALL removal options and skip ALL
#              confirmations. Use with EXTREME CAUTION - this will remove
#              everything without any user interaction!
#
# Target Environment:
#   OS: Raspberry Pi OS aarch64
#   Host: Raspberry Pi 5 Model B Rev 1.1
#   Shell: bash
#   Dependencies: log_handler.sh, config_loader.sh
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

if [[ ${EUID} -eq 0 ]]; then
    echo "This script should not be run as root" >&2
    echo "Run as a regular user - it will prompt for sudo when needed" >&2
    exit 1
fi

#===============================================================================
# REMOVE ALL FLAG - Set to true to skip all confirmations and remove everything
#===============================================================================
# When set to true, this flag will:
# - Skip the legal disclaimer confirmation
# - Skip the final removal confirmation
# - Enable ALL removal items in the configuration (overrides individual settings)
# - Proceed with complete Death Star Pi removal without user interaction
#
# ⚠️  WARNING: Only set this to true if you are ABSOLUTELY CERTAIN you want to
#              remove ALL Death Star Pi components without any confirmations!
#
# Default: false (safe mode - all confirmations required)
# To enable: Change to REMOVE_ALL=true
REMOVE_ALL=false

# Remove the exit on error for more resilient operation
# set -e  # Exit on any error

# The shared configuration comes first: without it every DS_* path and port is empty, so nothing may run
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/config_loader.sh" || exit 1
ds_refuse_on_gatekeeper
load_deathstar_config || exit 1

# Source the Rich installer utility first to ensure enhanced terminal output
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/rich_installer.sh"

# Ensure Rich library is available for enhanced terminal output
ensure_rich_available

# Load advanced logging system
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/log_handler.sh"

# The remote unlock of an encrypted root: removal never restores boot files or autoremoves packages there.
# Required: without it a removal could leave an encrypted Pi unable to unlock
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/lib/boot_unlock.sh" ]]; then
    # shellcheck disable=SC1091
    source "$(dirname "${BASH_SOURCE[0]}")/lib/boot_unlock.sh"
else
    echo "Error: lib/boot_unlock.sh is missing - re-run push_to_pi.sh" >&2
    exit 1
fi
# The guard reports through its _dsh_* helpers
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/lib/stack_hardening.sh" ]]; then
    # shellcheck disable=SC1091
    source "$(dirname "${BASH_SOURCE[0]}")/lib/stack_hardening.sh"
else
    echo "Error: lib/stack_hardening.sh is missing - re-run push_to_pi.sh" >&2
    exit 1
fi
# ds_rollback_images, ds_local_build_images and ds_prune_unused_images: the Docker
# cleanup keeps the rollback and declared local-build images
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/lib/security_stack.sh" ]]; then
    # shellcheck disable=SC1091
    source "$(dirname "${BASH_SOURCE[0]}")/lib/security_stack.sh"
else
    echo "Error: lib/security_stack.sh is missing - re-run push_to_pi.sh" >&2
    exit 1
fi

# Initialize logging for this script
log_init "remove"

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
            elif [[ "${disclaimer_type}" == "removal" ]]; then
            echo -e "${RED}"
            echo "══════════════════════════════════════════════════════════════════"
            echo "               🚨 COMPLETE REMOVAL CONFIRMATION 🚨               "
            echo ""
            echo "  This will COMPLETELY REMOVE all Death Star Pi components:      "
            echo "  • Docker and all containers                                     "
            echo "  • Ansible (if installed by this script)                        "
            echo "  • All configuration files and data                             "
            echo "  • System modifications and optimizations                       "
            echo ""
            echo "  Type 'REMOVE DEATH STAR' to proceed with complete removal,     "
            echo "  or anything else to use interactive mode.                       "
            echo ""
            echo "══════════════════════════════════════════════════════════════════"
            echo -e "${NC}"
            elif [[ "${disclaimer_type}" == "system_removal" ]]; then
            echo -e "${RED}"
            echo "══════════════════════════════════════════════════════════════════"
            echo "                    ⚠️  COMPLETE SYSTEM REMOVAL ⚠️                "
            echo ""
            echo "  This will completely remove all Death Star Pi components:      "
            echo "  • Pi-hole (DNS filtering)                                      "
            echo "  • Grafana & Prometheus (monitoring)                            "
            echo "  • Unbound, Suricata, ntopng, Alertmanager and ntfy             "
            echo "    (the security services in the monitoring stack)              "
            echo "  • All other monitoring services                                "
            echo "  • Docker containers, images, and volumes                       "
            echo "  • internet-pi repository and configurations                    "
            echo "  • Ansible collections and configurations                       "
            echo "  • System hostname and /etc/hosts changes                       "
            echo "  • Pi 5 boot optimizations (if applicable)                      "
            echo "  • PADD alias and customizations (if applicable)                "
            echo ""
            echo "  Left in place: the Death Star Bridge, the Fing agent and       "
            echo "  pi-audit.sh                                                    "
            echo ""
            echo "  ⚠️  THIS ACTION CANNOT BE UNDONE! ⚠️                            "
            echo "══════════════════════════════════════════════════════════════════"
            echo -e "${NC}"
        fi
    fi
}

# JSON configuration file for removal options
REMOVAL_CONFIG_FILE="${DS_CONFIG_DIR:-${HOME}/Repo}/deathstar_removal_config.json"

# Function to show completion message
show_completion_message() {
    echo -e "${GREEN}All Death Star Pi components have been removed:${NC}"
    echo -e "  ✅ All Docker containers stopped and removed"
    echo -e "  ✅ All Docker volumes and data deleted"
    echo -e "  ✅ All configuration directories removed"
    echo -e "  ✅ internet-pi repository removed"
    echo -e "  ✅ Ansible virtual environment and collections removed"
    echo -e "  ✅ Ansible symlinks and conflicting packages removed"
    echo -e "  ✅ PADD installations and aliases removed"
    echo -e "  ✅ Setup state and config files removed"
    echo -e "  ✅ System hostname restored (if changed)"
    echo -e "  ✅ /etc/hosts file cleaned up"
    echo -e "  ✅ Docker group membership removed"
}

# Configuration variables (from config)
CONFIG_DIR="${DS_CONFIG_DIR:-${HOME}}"
INTERNET_PI_DIR="${DS_INTERNET_PI_DIR:-${HOME}/Repo/internet-pi}"
NEW_HOSTNAME="${DS_NEW_HOSTNAME:-deathstar-core}"
ORIGINAL_HOSTNAME="${DS_ORIGINAL_HOSTNAME:-raspberrypi}"  # Default Pi hostname

# What removing the monitoring stack takes along, and what it never touches
SECURITY_SERVICES_TEXT="Unbound, Suricata, ntopng, Alertmanager and ntfy"
LEFT_IN_PLACE_TEXT="the Death Star Bridge, the Fing agent (FingAgent container), pi-audit.sh and the image scan's state (~/image-scan)"
# What setup.sh's hardening leaves behind: none of it is part of the removal, on purpose (a Pi that is taken
# apart should not lose its firewall or its SSH settings on the way)
HARDENING_STAYS_TEXT="the firewall (UFW) rules, fail2ban, the SSH and sysctl hardening, automatic security updates,"
HARDENING_STAYS_TEXT+=" the persistent journal, Docker's log defaults (daemon.json) and the disabled services"
# The disk encryption of an encrypted Pi is never part of a removal
UNLOCK_LEFT_TEXT="the LUKS container, /etc/crypttab, the initramfs hooks, Dropbear's initramfs config, the pi-backup user and the EEPROM boot order"
FING_CONTAINER="FingAgent"
MONITORING_PROJECT="internet-monitoring"
# Set by remove_monitoring_stack: removed, incomplete or unchecked
MONITORING_REMOVAL_RESULT=""
# Exit contract: 0 only when everything selected was removed or restored. Whatever was not is listed
# here as "category|what", and the run then exits 1. Categories: services, infrastructure, system,
# packages, cleanup and reboot
REMOVAL_INCOMPLETE=()

# Hardware detection (with better error handling)
if [[ -f /proc/device-tree/model ]]; then
    PI_MODEL=$(tr -d '\0' </proc/device-tree/model 2>/dev/null || echo "Unknown Hardware")
else
    PI_MODEL="Unknown Hardware"
fi

# Detect if running on Raspberry Pi 5
if [[ "${PI_MODEL}" =~ "Raspberry Pi 5" ]]; then
    PI5_DETECTED=true
else
    PI5_DETECTED=false
fi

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

mark_incomplete() {
    REMOVAL_INCOMPLETE+=("$1|$2")
}

category_incomplete() {
    local entry
    for entry in "${REMOVAL_INCOMPLETE[@]}"; do
        [[ "${entry}" != "$1|"* ]] || return 0
    done
    return 1
}

print_incomplete() {
    local entry
    echo -e "${YELLOW}⚠️  Not removed or restored:${NC}"
    for entry in "${REMOVAL_INCOMPLETE[@]}"; do
        echo "     • ${entry#*|}"
    done
}

# The containers and volumes of compose project $1 that are still there, one line per kind.
# Returns 2 when Docker is installed but cannot be asked
project_leftovers() {
    local containers volumes
    command -v docker >/dev/null 2>&1 || return 0
    containers=$(docker ps -a --filter "label=com.docker.compose.project=$1" --format '{{.Names}}' 2>/dev/null) || return 2
    volumes=$(docker volume ls -q --filter "label=com.docker.compose.project=$1" 2>/dev/null) || return 2
    [[ -z "${containers}" ]] || echo "containers ${containers//$'\n'/ }"
    [[ -z "${volumes}" ]] || echo "volumes ${volumes//$'\n'/ }"
    return 0
}

# Run after every removal step, so that a removal of Docker itself counts: what the plan selected for
# removal must really be gone, whether or not this run found its directory
verify_removals() {
    local config_file="$1" i dir left rc
    local -a children=(pi_hole internet_monitoring shelly_monitoring starlink_monitoring airgradient_monitoring)
    local -a stacks=(pi-hole internet-monitoring shelly-plug-prometheus starlink-exporter airgradient-prometheus)
    local -a names=("Pi-hole" "Internet Monitoring" "Shelly Plug Monitoring" "Starlink Monitoring" "AirGradient Monitoring")
    for i in "${!children[@]}"; do
        service_removal_enabled "${config_file}" "${children[i]}" || continue
        dir="${CONFIG_DIR}/${stacks[i]}"
        if [[ -e "${dir}" || -L "${dir}" ]]; then
            mark_incomplete services "${names[i]}: ${dir} is still there"
        fi
        rc=0
        left=$(project_leftovers "${stacks[i]}") || rc=$?
        if [[ ${rc} -ne 0 ]]; then
            mark_incomplete services "${names[i]}: Docker is not reachable, so its containers and volumes could not be checked"
        elif [[ -n "${left}" ]]; then
            mark_incomplete services "${names[i]}: ${left//$'\n'/ and } still there (docker rm -f, docker volume rm)"
        fi
    done
    if { is_removal_enabled "${config_file}" ".infrastructure" ||
        is_removal_enabled "${config_file}" ".infrastructure.children.internet_pi_repo"; } &&
        [[ -e "${INTERNET_PI_DIR}" || -L "${INTERNET_PI_DIR}" ]]; then
        mark_incomplete infrastructure "Internet-pi repository: ${INTERNET_PI_DIR} is still there"
    fi
}

# Function to check if directory exists
check_directory() {
    local dir="$1"
    if [[ -d "${dir}" ]]; then
        return 0
    else
        return 1
    fi
}

# Function to generate removal configuration JSON
generate_removal_config() {
    local config_file="$1"
    
    print_status "📋 Generating removal configuration file: ${config_file}"
    
    # Detect what's actually installed
    detect_installed_services_quiet
    
    # Create the JSON structure with dependency tree
    cat > "${config_file}" << 'EOF'
{
  "version": "1.0",
  "description": "Death Star Pi Removal Configuration",
  "instructions": [
    "Set 'enabled': true for items you want to remove",
    "Set 'enabled': false for items you want to keep",
    "Child items are dependencies of their parent",
    "Service categories remove whole selected services; service sub-items are not separate choices",
    "The infrastructure category includes Docker cleanup, but not Docker's complete removal",
    "Some child choices need their parent or another actionable item enabled to run",
    "Removing internet_monitoring also removes Unbound, Suricata, ntopng, Alertmanager and ntfy - they run in that stack",
    "The Death Star Bridge, the Fing agent, pi-audit.sh and the image scan's state (~/image-scan) are never removed by this script",
    "Disk encryption is never touched: LUKS, crypttab, the initramfs hooks, Dropbear, the pi-backup user and the EEPROM boot order"
  ],
  "removal_tree": {
    "services": {
      "enabled": false,
      "description": "Death Star Pi Services",
      "children": {
        "pi_hole": {
          "enabled": false,
          "description": "Pi-hole DNS filtering service",
          "path": "CONFIG_DIR/pi-hole",
          "impact": "DNS filtering will stop - update router DNS settings",
          "children": {
            "containers": {
              "enabled": false,
              "description": "Pi-hole Docker containers and volumes"
            },
            "configuration": {
              "enabled": false,
              "description": "Pi-hole configuration files and data"
            }
          }
        },
        "internet_monitoring": {
          "enabled": false,
          "description": "Internet monitoring stack: Grafana, Prometheus and the security services (Unbound, Suricata, ntopng, Alertmanager, ntfy)",
          "path": "CONFIG_DIR/internet-monitoring",
          "impact": "Removes every service of the stack, including the five security services. If Pi-hole uses Unbound, point it elsewhere first. The Bridge, Fing agent and pi-audit.sh stay",
          "children": {
            "containers": {
              "enabled": false,
              "description": "Monitoring and security Docker containers and volumes"
            },
            "configuration": {
              "enabled": false,
              "description": "Grafana, Prometheus and security service configuration files"
            },
            "data": {
              "enabled": false,
              "description": "Historical monitoring data, dashboards, Suricata logs and ntopng data"
            }
          }
        },
        "shelly_monitoring": {
          "enabled": false,
          "description": "Shelly Plug monitoring service",
          "path": "CONFIG_DIR/shelly-plug-prometheus",
          "impact": "Shelly device monitoring will stop",
          "children": {
            "containers": {
              "enabled": false,
              "description": "Shelly monitoring containers"
            },
            "configuration": {
              "enabled": false,
              "description": "Shelly monitoring configuration"
            }
          }
        },
        "starlink_monitoring": {
          "enabled": false,
          "description": "Starlink monitoring service",
          "path": "CONFIG_DIR/starlink-exporter",
          "impact": "Starlink monitoring will stop",
          "children": {
            "containers": {
              "enabled": false,
              "description": "Starlink monitoring containers"
            },
            "configuration": {
              "enabled": false,
              "description": "Starlink monitoring configuration"
            }
          }
        },
        "airgradient_monitoring": {
          "enabled": false,
          "description": "AirGradient air quality monitoring",
          "path": "CONFIG_DIR/airgradient-prometheus",
          "impact": "Air quality monitoring will stop",
          "children": {
            "containers": {
              "enabled": false,
              "description": "AirGradient monitoring containers"
            },
            "configuration": {
              "enabled": false,
              "description": "AirGradient monitoring configuration"
            }
          }
        }
      }
    },
    "infrastructure": {
      "enabled": false,
      "description": "Core Infrastructure Components",
      "children": {
        "docker": {
          "enabled": false,
          "description": "Docker container platform",
          "impact": "Will affect ANY other Docker containers on system",
          "children": {
            "cleanup_resources": {
              "enabled": false,
              "description": "Clean up unused Docker images, containers, networks (the Fing agent, rollback images and declared local-build images are left in place)"
            },
            "remove_completely": {
              "enabled": false,
              "description": "Remove Docker entirely from system",
              "impact": "DANGER: Removes Docker completely - affects all containers, including the Fing agent"
            }
          }
        },
        "ansible": {
          "enabled": false,
          "description": "Ansible automation platform",
          "impact": "Only remove if installed by Death Star Pi setup",
          "children": {
            "virtual_environment": {
              "enabled": false,
              "description": "Ansible virtual environment"
            },
            "collections": {
              "enabled": false,
              "description": "Ansible collections and configurations"
            },
            "system_packages": {
              "enabled": false,
              "description": "System-installed Ansible packages"
            }
          }
        },
        "internet_pi_repo": {
          "enabled": false,
          "description": "Internet-pi repository and files",
          "path": "INTERNET_PI_DIR",
          "impact": "Repository files will be permanently deleted",
          "children": {
            "source_code": {
              "enabled": false,
              "description": "Internet-pi source repository"
            },
            "configuration_files": {
              "enabled": false,
              "description": "Generated configuration files (inventory.ini, config.yml)"
            }
          }
        }
      }
    },
    "system_modifications": {
      "enabled": false,
      "description": "System-level modifications",
      "children": {
        "hostname": {
          "enabled": false,
          "description": "Restore original hostname",
          "details": "Changes hostname back from NEW_HOSTNAME to ORIGINAL_HOSTNAME"
        },
        "rpi_connect": {
          "enabled": false,
          "description": "RPI Connect console configuration",
          "details": "Only if setup installed it (opt-in): removes rpi-connect-lite and restores a rpi-connect that was there before"
        },
        "pi5_optimizations": {
          "enabled": false,
          "description": "Raspberry Pi 5 boot optimizations",
          "condition": "Only available on Raspberry Pi 5",
          "children": {
            "boot_configuration": {
              "enabled": false,
              "description": "Boot cmdline.txt and config.txt optimizations"
            },
            "gpu_memory": {
              "enabled": false,
              "description": "GPU memory allocation optimization"
            },
            "boot_target": {
              "enabled": false,
              "description": "Boot target (desktop vs console)"
            }
          }
        },
        "padd": {
          "enabled": false,
          "description": "PADD (Pi-hole statistics display)",
          "children": {
            "container_installation": {
              "enabled": false,
              "description": "PADD installation in Pi-hole container"
            },
            "bash_aliases": {
              "enabled": false,
              "description": "PADD aliases in ~/.bashrc"
            }
          }
        },
        "docker_group": {
          "enabled": false,
          "description": "Remove user from docker group",
          "impact": "Requires re-login to take effect"
        }
      }
    },
    "system_packages": {
      "enabled": false,
      "description": "System packages installed by setup",
      "impact": "Only removes packages that are less commonly used",
      "children": {
        "development_tools": {
          "enabled": false,
          "description": "Development and utility packages",
          "packages": ["vim", "htop", "iotop", "unzip", "net-tools", "dnsutils"],
          "note": "git, curl, wget, python3-pip are kept as commonly used"
        }
      }
    },
    "cleanup_files": {
      "enabled": false,
      "description": "Cleanup temporary and state files",
      "children": {
        "state_files": {
          "enabled": false,
          "description": "Death Star setup state files",
          "files": ["~/.deathstar_setup_state", "~/.deathstar_config"]
        },
        "temp_files": {
          "enabled": false,
          "description": "Temporary installation files",
          "files": ["get-docker.sh", "~/get-docker.sh"]
        },
        "docker_compose_files": {
          "enabled": false,
          "description": "Leftover Docker Compose files"
        },
        "empty_directories": {
          "enabled": false,
          "description": "Remove empty Repo directory if empty"
        }
      }
    },
    "system_reboot": {
      "enabled": false,
      "description": "Reboot system after removal",
      "impact": "Recommended for hostname and group membership changes"
    }
  }
}
EOF
    
    print_success "✅ Removal configuration file created: ${config_file}"
    
    # If REMOVE_ALL is true, enable ALL items in the configuration
    if [[ "${REMOVE_ALL}" == "true" ]]; then
        print_status "🤖 REMOVE_ALL=true: Enabling ALL removal items in configuration..."
        enable_all_removals "${config_file}"
        print_success "✅ All removal items enabled automatically"
    fi
    
    echo
    print_status "📝 Instructions:"
    echo -e "  ${CYAN}1. Edit the file: nano ${config_file}${NC}"
    echo -e "  ${CYAN}2. Set 'enabled': true for items you want to remove${NC}"
    echo -e "  ${CYAN}3. Set 'enabled': false for items you want to keep${NC}"
    echo -e "  ${CYAN}4. Run this script again to perform the removal${NC}"
    echo
    print_warning "⚠️ Parent items will remove all their children automatically!"
    print_warning "⚠️ Review the 'impact' fields carefully before enabling removal!"
    echo
}

# Function to enable ALL removals in the configuration when REMOVE_ALL=true
enable_all_removals() {
    local config_file="$1"
    
    # Use jq to recursively enable all "enabled": false to "enabled": true
    local temp_file="${config_file}.tmp"
    
    if ! jq '
        def enable_all:
            if type == "object" then
                (if has("enabled") then .enabled = true else . end) |
                with_entries(.value |= enable_all)
            elif type == "array" then
                map(enable_all)
            else
                .
            end;
        enable_all
    ' "${config_file}" > "${temp_file}"; then
        print_error "❌ Failed to enable all removals in configuration"
        rm -f "${temp_file}"
        return 1
    fi
    
    # Replace the original file
    mv "${temp_file}" "${config_file}"
    return 0
}

# Function to read removal configuration from JSON
read_removal_config() {
    local config_file="$1"
    
    if [[ ! -f "${config_file}" ]]; then
        return 1
    fi
    
    # Validate JSON syntax
    if ! jq . "${config_file}" >/dev/null 2>&1; then
        print_error "❌ Invalid JSON syntax in ${config_file}"
        return 1
    fi
    
    return 0
}

# Function to check if an item is enabled for removal
is_removal_enabled() {
    local config_file="$1"
    local json_path="$2"
    
    local enabled
    enabled=$(jq -r ".removal_tree${json_path}.enabled" "${config_file}" 2>/dev/null)
    
    if [[ "${enabled}" == "true" ]]; then
        return 0
    else
        return 1
    fi
}

# Function to check if parent is enabled (which forces children to be removed)
is_parent_enabled() {
    local config_file="$1"
    local parent_path="$2"
    
    local enabled
    enabled=$(jq -r ".removal_tree${parent_path}.enabled" "${config_file}" 2>/dev/null)
    
    if [[ "${enabled}" == "true" ]]; then
        return 0
    else
        return 1
    fi
}

# Quiet version of detect_installed_services for JSON generation
detect_installed_services_quiet() {
    SERVICES_FOUND=false
    
    # Check Pi-hole
    if check_directory "${CONFIG_DIR}/pi-hole"; then
        PIHOLE_INSTALLED=true
        SERVICES_FOUND=true
    else
        PIHOLE_INSTALLED=false
    fi
    
    # Check Internet Monitoring
    if check_directory "${CONFIG_DIR}/internet-monitoring"; then
        MONITORING_INSTALLED=true
        SERVICES_FOUND=true
    else
        MONITORING_INSTALLED=false
    fi
    
    # Check Shelly Plug
    if check_directory "${CONFIG_DIR}/shelly-plug-prometheus"; then
        SHELLY_INSTALLED=true
        SERVICES_FOUND=true
    else
        SHELLY_INSTALLED=false
    fi
    
    # Check Starlink
    if check_directory "${CONFIG_DIR}/starlink-exporter"; then
        STARLINK_INSTALLED=true
        SERVICES_FOUND=true
    else
        STARLINK_INSTALLED=false
    fi
    
    # Check AirGradient
    if check_directory "${CONFIG_DIR}/airgradient-prometheus"; then
        AIRGRADIENT_INSTALLED=true
        SERVICES_FOUND=true
    else
        AIRGRADIENT_INSTALLED=false
    fi
    
    # Check internet-pi repository
    if check_directory "${INTERNET_PI_DIR}"; then
        INTERNET_PI_INSTALLED=true
        SERVICES_FOUND=true
    else
        INTERNET_PI_INSTALLED=false
    fi
    
    return 0
}

# Function to show removal plan based on configuration
show_removal_plan() {
    local config_file="$1"
    
    echo -e "${CYAN}📋 Removal Plan Analysis:${NC}"
    echo
    
    # Check each major category
    check_category_status "${config_file}" ".services" "🕳️  Death Star Pi Services"
    check_category_status "${config_file}" ".infrastructure" "🐳 Infrastructure Components"
    check_category_status "${config_file}" ".system_modifications" "⚙️  System Modifications"
    check_category_status "${config_file}" ".system_packages" "📦 System Packages"
    check_category_status "${config_file}" ".cleanup_files" "🧹 Cleanup Files"
    check_category_status "${config_file}" ".system_reboot" "🔄 System Reboot"
    
    echo
}

# Function to check category status
check_category_status() {
    local config_file="$1"
    local category_path="$2"
    local category_name="$3"
    
    if is_removal_enabled "${config_file}" "${category_path}"; then
        echo -e "  ${RED}[REMOVE]${NC} ${category_name}"
    else
        echo -e "  ${GREEN}[KEEP]${NC} ${category_name}"
    fi
}

# Function to check if any removals are enabled
has_any_removals_enabled() {
    local config_file="$1"
    
    # Check if any top-level or specific items are enabled
    local enabled_count
    enabled_count=$(jq -r '[.. | objects | select(has("enabled")) | .enabled] | map(select(. == true)) | length' "${config_file}" 2>/dev/null)
    
    if [[ "${enabled_count}" -gt 0 ]]; then
        return 0
    else
        return 1
    fi
}

# A service is removed when its own flag or the parent "services" flag is set
service_removal_enabled() {
    local config_file="$1"
    local child="$2"
    is_removal_enabled "${config_file}" ".services" ||
    is_removal_enabled "${config_file}" ".services.children.${child}"
}

# Returns 0 when Pi-hole is running and sends its DNS lookups to Unbound
# (the upstream list holds port 5335), 1 otherwise or when Pi-hole cannot be asked
pihole_uses_unbound() {
    local upstreams
    command -v docker >/dev/null 2>&1 || return 1
    upstreams=$(docker exec pihole pihole-FTL --config dns.upstreams 2>/dev/null) || return 1
    [[ "${upstreams}" == *"5335"* ]]
}

# Unbound is part of the monitoring stack, so removing the stack takes away
# the resolver Pi-hole forwards to. The upstream is not changed for the user.
print_pihole_unbound_warning() {
    echo -e "${YELLOW}⚠️  Pi-hole forwards its DNS lookups to Unbound (port 5335). Unbound is removed with the${NC}"
    echo -e "${YELLOW}   monitoring stack, so DNS lookups on your network will fail until Pi-hole has another${NC}"
    echo -e "${YELLOW}   upstream. Point it at a resolver you trust, before or right after the removal:${NC}"
    echo -e "     docker exec pihole pihole-FTL --config dns.upstreams '[\"1.1.1.1\",\"1.0.0.1\"]'"
}

# Function to show what will be removed
show_enabled_removals() {
    local config_file="$1"
    
    # Services
    if is_removal_enabled "${config_file}" ".services" ||
    is_removal_enabled "${config_file}" ".services.children.pi_hole" ||
    is_removal_enabled "${config_file}" ".services.children.internet_monitoring" ||
    is_removal_enabled "${config_file}" ".services.children.shelly_monitoring" ||
    is_removal_enabled "${config_file}" ".services.children.starlink_monitoring" ||
    is_removal_enabled "${config_file}" ".services.children.airgradient_monitoring"; then
        
        echo -e "  ${RED}🕳️  SERVICES:${NC}"
        service_removal_enabled "${config_file}" pi_hole && echo "    • Pi-hole (DNS filtering will stop)"
        if service_removal_enabled "${config_file}" internet_monitoring; then
            echo "    • Internet Monitoring (Grafana, Prometheus and the security services)"
            echo "        also removes ${SECURITY_SERVICES_TEXT}: their containers, volumes and configuration"
            echo "        stays in place: ${LEFT_IN_PLACE_TEXT}"
        fi
        service_removal_enabled "${config_file}" shelly_monitoring && echo "    • Shelly Plug Monitoring"
        service_removal_enabled "${config_file}" starlink_monitoring && echo "    • Starlink Monitoring"
        service_removal_enabled "${config_file}" airgradient_monitoring && echo "    • AirGradient Monitoring"

        if service_removal_enabled "${config_file}" internet_monitoring &&
        ! service_removal_enabled "${config_file}" pi_hole && pihole_uses_unbound; then
            echo
            print_pihole_unbound_warning
        fi
    fi
    
    # Infrastructure
    if is_removal_enabled "${config_file}" ".infrastructure" ||
    is_removal_enabled "${config_file}" ".infrastructure.children.docker" ||
    is_removal_enabled "${config_file}" ".infrastructure.children.ansible" ||
    is_removal_enabled "${config_file}" ".infrastructure.children.internet_pi_repo"; then
        
        echo -e "  ${RED}🐳 INFRASTRUCTURE:${NC}"
        if is_removal_enabled "${config_file}" ".infrastructure" ||
            is_removal_enabled "${config_file}" ".infrastructure.children.docker.children.cleanup_resources"; then
            echo "    • Docker cleanup (unused resources; the Fing agent, rollback images and declared local-build images are left in place)"
        fi
        if is_removal_enabled "${config_file}" ".infrastructure.children.docker.children.remove_completely"; then
            echo "    • Docker complete removal (⚠️  DANGER - this also removes the Fing agent and every image, rollback and local-build copies included)"
        fi
        { is_removal_enabled "${config_file}" ".infrastructure" || is_removal_enabled "${config_file}" ".infrastructure.children.ansible"; } && echo "    • Ansible"
        { is_removal_enabled "${config_file}" ".infrastructure" || is_removal_enabled "${config_file}" ".infrastructure.children.internet_pi_repo"; } && echo "    • Internet-pi repository"
        if is_removal_enabled "${config_file}" ".infrastructure.children.docker" &&
            ! is_removal_enabled "${config_file}" ".infrastructure.children.docker.children.cleanup_resources" &&
            ! is_removal_enabled "${config_file}" ".infrastructure.children.docker.children.remove_completely" &&
            ! is_removal_enabled "${config_file}" ".infrastructure.children.ansible" &&
            ! is_removal_enabled "${config_file}" ".infrastructure.children.internet_pi_repo" &&
            ! is_removal_enabled "${config_file}" ".infrastructure"; then
            echo "    • No action: enable a Docker child to remove Docker resources"
        fi
    fi
    
    # System modifications
    if is_removal_enabled "${config_file}" ".system_modifications" ||
    is_removal_enabled "${config_file}" ".system_modifications.children.hostname" ||
    is_removal_enabled "${config_file}" ".system_modifications.children.pi5_optimizations" ||
    is_removal_enabled "${config_file}" ".system_modifications.children.padd" ||
    is_removal_enabled "${config_file}" ".system_modifications.children.docker_group"; then
        
        echo -e "  ${RED}⚙️  SYSTEM MODIFICATIONS:${NC}"
        { is_removal_enabled "${config_file}" ".system_modifications" || is_removal_enabled "${config_file}" ".system_modifications.children.hostname"; } && echo "    • Hostname restoration"
        { is_removal_enabled "${config_file}" ".system_modifications" || is_removal_enabled "${config_file}" ".system_modifications.children.pi5_optimizations"; } && echo "    • Pi 5 optimizations"
        { is_removal_enabled "${config_file}" ".system_modifications" || is_removal_enabled "${config_file}" ".system_modifications.children.padd"; } && echo "    • PADD installations"
        { is_removal_enabled "${config_file}" ".system_modifications" || is_removal_enabled "${config_file}" ".system_modifications.children.docker_group"; } && echo "    • Docker group membership"
        if is_removal_enabled "${config_file}" ".system_modifications" ||
            is_removal_enabled "${config_file}" ".system_modifications.children.rpi_connect"; then
            echo "    • RPi Connect console configuration"
        fi
    elif is_removal_enabled "${config_file}" ".system_modifications.children.rpi_connect"; then
        echo -e "  ${RED}⚙️  SYSTEM MODIFICATIONS:${NC}"
        echo "    • No action: RPi Connect alone does not trigger system-modification removal"
    fi
    
    # System packages
    if is_removal_enabled "${config_file}" ".system_packages"; then
        echo -e "  ${RED}📦 SYSTEM PACKAGES:${NC}"
        echo "    • Development tools (vim, htop, iotop, etc.)"
    fi
    
    # Cleanup files
    if is_removal_enabled "${config_file}" ".cleanup_files"; then
        echo -e "  ${RED}🧹 CLEANUP FILES:${NC}"
        echo "    • Setup state and config, temporary installer files, and an empty Repo directory"
        echo "    • Compose and .env files only for stacks selected for removal"
    fi
    
    # System reboot
    if is_removal_enabled "${config_file}" ".system_reboot"; then
        echo -e "  ${RED}🔄 SYSTEM REBOOT:${NC}"
        echo "    • Automatic reboot after removal"
    fi
}

# Function to execute the removal plan
execute_removal_plan() {
    local config_file="$1"
    
    echo -e "${CYAN}🚀 Executing removal plan...${NC}"
    echo
    
    # Remove services based on configuration
    if is_removal_enabled "${config_file}" ".services" || has_service_removals "${config_file}"; then
        echo
        print_status "🛑 Processing service removals..."
        
        # Individual service removals or parent removal
        if is_removal_enabled "${config_file}" ".services" || is_removal_enabled "${config_file}" ".services.children.pi_hole"; then
            [[ "${PIHOLE_INSTALLED}" == "true" ]] && remove_service "${CONFIG_DIR}/pi-hole" "Pi-hole"
        fi
        
        if is_removal_enabled "${config_file}" ".services" || is_removal_enabled "${config_file}" ".services.children.internet_monitoring"; then
            if [[ "${MONITORING_INSTALLED}" == "true" ]]; then
                remove_monitoring_stack
            else
                # Cron jobs an earlier, unfinished removal left behind
                remove_suricata_cron_jobs "${CONFIG_DIR}/${MONITORING_PROJECT}"
                remove_image_scan_cron_jobs
            fi
        fi
        
        if is_removal_enabled "${config_file}" ".services" || is_removal_enabled "${config_file}" ".services.children.shelly_monitoring"; then
            [[ "${SHELLY_INSTALLED}" == "true" ]] && remove_service "${CONFIG_DIR}/shelly-plug-prometheus" "Shelly Plug Monitoring"
        fi
        
        if is_removal_enabled "${config_file}" ".services" || is_removal_enabled "${config_file}" ".services.children.starlink_monitoring"; then
            [[ "${STARLINK_INSTALLED}" == "true" ]] && remove_service "${CONFIG_DIR}/starlink-exporter" "Starlink Monitoring"
        fi
        
        if is_removal_enabled "${config_file}" ".services" || is_removal_enabled "${config_file}" ".services.children.airgradient_monitoring"; then
            [[ "${AIRGRADIENT_INSTALLED}" == "true" ]] && remove_service "${CONFIG_DIR}/airgradient-prometheus" "AirGradient Monitoring"
        fi
    fi
    
    # Remove infrastructure components
    if is_removal_enabled "${config_file}" ".infrastructure" || has_infrastructure_removals "${config_file}"; then
        echo
        print_status "🐳 Processing infrastructure removals..."
        
        # Internet-pi repository
        if is_removal_enabled "${config_file}" ".infrastructure" || is_removal_enabled "${config_file}" ".infrastructure.children.internet_pi_repo"; then
            if [[ "${INTERNET_PI_INSTALLED}" == "true" ]]; then
                print_status "🗑️ Removing internet-pi repository..."
                if rm -rf "${INTERNET_PI_DIR}"; then
                    print_success "✅ Removed internet-pi repository"
                else
                    print_warning "⚠️ Could not remove the internet-pi repository"
                fi
            fi
        fi
        
        # Docker cleanup
        if is_removal_enabled "${config_file}" ".infrastructure" || is_removal_enabled "${config_file}" ".infrastructure.children.docker.children.cleanup_resources"; then
            if command -v docker >/dev/null 2>&1; then
                if docker ps >/dev/null 2>&1; then
                    cleanup_docker
                elif ! is_removal_enabled "${config_file}" ".infrastructure.children.docker.children.remove_completely"; then
                    print_warning "⚠️ Docker is not reachable - unused Docker resources were not cleaned up"
                    mark_incomplete infrastructure "Docker cleanup: Docker is not reachable"
                fi
            fi
        fi
        
        # Docker complete removal
        if is_removal_enabled "${config_file}" ".infrastructure.children.docker.children.remove_completely"; then
            remove_docker_non_interactive
            # The image scan reads Docker: its jobs have nothing left to scan
            remove_image_scan_cron_jobs
        fi
        
        # Ansible removal
        if is_removal_enabled "${config_file}" ".infrastructure" || is_removal_enabled "${config_file}" ".infrastructure.children.ansible"; then
            remove_ansible_non_interactive
        fi
    fi
    
    # System modifications
    if is_removal_enabled "${config_file}" ".system_modifications" || has_system_modification_removals "${config_file}"; then
        echo
        print_status "⚙️  Processing system modifications..."
        
        # Hostname restoration
        if is_removal_enabled "${config_file}" ".system_modifications" || is_removal_enabled "${config_file}" ".system_modifications.children.hostname"; then
            restore_hostname
        fi
        
        # RPI Connect configuration restoration
        if is_removal_enabled "${config_file}" ".system_modifications" || is_removal_enabled "${config_file}" ".system_modifications.children.rpi_connect"; then
            restore_rpi_connect
        fi
        
        # Pi 5 optimizations
        if is_removal_enabled "${config_file}" ".system_modifications" || is_removal_enabled "${config_file}" ".system_modifications.children.pi5_optimizations"; then
            remove_pi5_optimizations
        fi
        
        # PADD removal
        if is_removal_enabled "${config_file}" ".system_modifications" || is_removal_enabled "${config_file}" ".system_modifications.children.padd"; then
            remove_padd
        fi
        
        # Docker group removal
        if is_removal_enabled "${config_file}" ".system_modifications" || is_removal_enabled "${config_file}" ".system_modifications.children.docker_group"; then
            remove_docker_group
        fi
    fi
    
    # System packages
    if is_removal_enabled "${config_file}" ".system_packages"; then
        echo
        remove_system_packages_non_interactive
    fi
    
    # Checked before the final cleanup, which keeps setup's state file when anything is incomplete
    verify_removals "${config_file}"

    # Cleanup files
    if is_removal_enabled "${config_file}" ".cleanup_files"; then
        echo
        perform_final_cleanup
    fi
}

# Helper functions to check if categories have any removals
has_service_removals() {
    local config_file="$1"
    is_removal_enabled "${config_file}" ".services.children.pi_hole" ||
    is_removal_enabled "${config_file}" ".services.children.internet_monitoring" ||
    is_removal_enabled "${config_file}" ".services.children.shelly_monitoring" ||
    is_removal_enabled "${config_file}" ".services.children.starlink_monitoring" ||
    is_removal_enabled "${config_file}" ".services.children.airgradient_monitoring"
}

has_infrastructure_removals() {
    local config_file="$1"
    is_removal_enabled "${config_file}" ".infrastructure.children.docker" ||
    is_removal_enabled "${config_file}" ".infrastructure.children.ansible" ||
    is_removal_enabled "${config_file}" ".infrastructure.children.internet_pi_repo"
}

has_system_modification_removals() {
    local config_file="$1"
    is_removal_enabled "${config_file}" ".system_modifications.children.hostname" ||
    is_removal_enabled "${config_file}" ".system_modifications.children.pi5_optimizations" ||
    is_removal_enabled "${config_file}" ".system_modifications.children.padd" ||
    is_removal_enabled "${config_file}" ".system_modifications.children.docker_group"
}

# Non-interactive versions of removal functions

# Runs "apt autoremove" (the arguments) unless the root is encrypted: it could remove a package the remote unlock
# needs, or a kernel its initramfs was built for
unlock_safe_autoremove() {
    # shellcheck disable=SC2310  # the answer decides the branch
    if ds_unlock_is_encrypted; then
        print_status "🔐 Encrypted root: apt autoremove is not run (check what it would remove with: apt-get -s autoremove)"
        return 0
    fi
    "$@"
}

remove_docker_non_interactive() {
    print_status "🗑️ Removing Docker completely..."
    local before=${#REMOVAL_INCOMPLETE[@]} dir packages package
    local -a purge=()

    # An earlier run may have purged the docker command and still left packages or
    # directories, so nothing below depends on finding the command
    if command -v docker >/dev/null 2>&1; then
        purge=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)
    else
        packages=$(dpkg -l 2>/dev/null) || packages=""
        for package in docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; do
            if grep -qE "^ii[[:space:]]+${package//./\\.}(:[a-z0-9]+)?[[:space:]]" <<<"${packages}"; then
                purge+=("${package}")
            fi
        done
    fi

    if [[ ${#purge[@]} -gt 0 ]]; then
        # Stop Docker service
        sudo systemctl stop docker
        sudo systemctl disable docker

        # Remove Docker packages
        sudo apt-get purge -y "${purge[@]}" ||
            mark_incomplete infrastructure "Docker: apt-get could not purge its packages"
        unlock_safe_autoremove sudo apt-get autoremove -y
    fi

    # Remove Docker directories
    for dir in /var/lib/docker /var/lib/containerd /etc/docker; do
        sudo rm -rf "${dir}" || mark_incomplete infrastructure "Docker: ${dir} could not be removed"
    done

    # A distribution package (docker.io) is not among the names purged above
    packages=$(dpkg -l 2>/dev/null) || packages=""
    if grep -qE '^ii[[:space:]]+(docker\.io|docker-ce|containerd\.io)(:[a-z0-9]+)?[[:space:]]' <<<"${packages}"; then
        mark_incomplete infrastructure "Docker: a Docker package is still installed (dpkg -l 'docker*' 'containerd*')"
    fi

    # apt-get just took docker off the PATH; bash still remembers where it was
    hash -r

    if [[ ${#REMOVAL_INCOMPLETE[@]} -eq ${before} ]]; then
        print_success "✅ Docker completely removed"
    else
        print_warning "⚠️ Docker was not completely removed"
    fi
}

remove_ansible_non_interactive() {
    local venv_dir="${HOME}/.local/venv-ansible" before=${#REMOVAL_INCOMPLETE[@]} leftover packages ran=false
    local link_dir="${DS_ANSIBLE_LINK_DIR:-/usr/local/bin}" link
    local -a links=()
    if command -v ansible >/dev/null 2>&1; then
        print_status "🗑️ Removing Ansible..."
        ran=true
        
        # Remove virtual environment first (new installation method)
        if [[ -d "${venv_dir}" ]]; then
            print_status "🐍 Removing Ansible virtual environment..."
            rm -rf "${venv_dir}"
            print_success "✅ Ansible virtual environment removed"
        fi
        
        # Remove Ansible collections
        [[ -d "${HOME}/.ansible" ]] && rm -rf "${HOME}/.ansible"
        
        # Remove pip installations (a Debian-packaged Ansible refuses this; apt removes that one below)
        pip3 uninstall -y ansible ansible-core 2>/dev/null || pip3 uninstall --break-system-packages -y ansible ansible-core 2>/dev/null || true
        
        # Remove system packages
        sudo apt remove -y ansible ansible-core python3-resolvelib 2>/dev/null || true
        unlock_safe_autoremove sudo apt autoremove -y 2>/dev/null || true
        packages=$(dpkg -l 2>/dev/null) || packages=""
        if grep -qE '^ii[[:space:]]+ansible(-core)?(:[a-z0-9]+)?[[:space:]]' <<<"${packages}"; then
            mark_incomplete infrastructure "Ansible: its system package is still installed (sudo apt remove ansible ansible-core)"
        elif command -v pip3 >/dev/null 2>&1 && pip3 show ansible ansible-core >/dev/null 2>&1; then
            mark_incomplete infrastructure "Ansible: a pip installation is still there (pip3 uninstall ansible ansible-core)"
        fi
    fi

    # setup's links outlive the command: once the virtual environment is gone they dangle and command -v no
    # longer finds them, so they are looked for on every run
    for link in "${link_dir}/ansible" "${link_dir}/ansible-playbook" "${link_dir}/ansible-galaxy"; do
        [[ -L "${link}" || -e "${link}" ]] && links+=("${link}")
    done
    if [[ ${#links[@]} -gt 0 ]]; then
        ran=true
        sudo rm -f "${links[@]}" 2>/dev/null || true
        for link in "${links[@]}"; do
            if [[ -L "${link}" || -e "${link}" ]]; then
                mark_incomplete infrastructure "Ansible: ${link} is still there (sudo rm ${link})"
            fi
        done
    fi

    for leftover in "${venv_dir}" "${HOME}/.ansible"; do
        if [[ -e "${leftover}" ]]; then
            mark_incomplete infrastructure "Ansible: ${leftover} is still there (rm -rf ${leftover})"
        fi
    done

    if [[ ${#REMOVAL_INCOMPLETE[@]} -ne ${before} ]]; then
        print_warning "⚠️ Ansible was not completely removed"
    elif [[ "${ran}" == "true" ]]; then
        print_success "✅ Ansible removed"
    fi
}

remove_system_packages_non_interactive() {
    print_status "🗑️ Removing additional packages..."
    
    # Remove packages that are less commonly used
    local packages_to_remove=("vim" "unzip" "net-tools" "dnsutils")
    
    # Add Pi 5 specific packages
    if [[ "${PI5_DETECTED}" == "true" ]]; then
        packages_to_remove+=("htop" "iotop")
    else
        packages_to_remove+=("htop")
    fi
    
    # Remove packages that exist
    local before=${#REMOVAL_INCOMPLETE[@]}
    for package in "${packages_to_remove[@]}"; do
        local dpkg_check
        dpkg_check=$(dpkg -l) || true
        if echo "${dpkg_check}" | grep -q "^ii.*${package}"; then
            # On trixie "dnsutils" is only a name bind9-dnsutils provides: apt "removes" the name, keeps the package
            if [[ "${package}" == "dnsutils" ]] && grep -qE '^ii[[:space:]]+bind9-dnsutils(:[a-z0-9]+)?[[:space:]]' <<<"${dpkg_check}"; then
                package="bind9-dnsutils"
            fi
            print_status "Removing ${package}..."
            if ! sudo apt remove -y "${package}" 2>/dev/null; then
                print_warning "⚠️ Could not remove ${package}"
                mark_incomplete packages "Package ${package}: apt could not remove it"
            fi
        fi
    done
    
    unlock_safe_autoremove sudo apt autoremove -y || true
    if [[ ${#REMOVAL_INCOMPLETE[@]} -eq ${before} ]]; then
        print_success "✅ Additional packages removed"
    else
        print_warning "⚠️ Some additional packages were not removed"
    fi
}

# Removes a file of the final cleanup; ($2) is printed when it was there and is gone
remove_cleanup_file() {
    [[ -f "$1" ]] || return 0
    if rm -f "$1"; then
        [[ -z "${2:-}" ]] || print_success "$2"
    else
        print_warning "⚠️ Could not remove $1"
        mark_incomplete cleanup "$1 is still there"
    fi
}

perform_final_cleanup() {
    print_status "🧹 Performing final cleanup..."
    local before=${#REMOVAL_INCOMPLETE[@]}
    
    remove_cleanup_file "${HOME}/.deathstar_config" "✅ Removed setup config file"
    
    # Remove temporary installation files
    remove_cleanup_file "get-docker.sh" "✅ Removed Docker installation script"
    remove_cleanup_file "${HOME}/get-docker.sh" "✅ Removed Docker installation script from home"
    
    # Remove configuration files
    remove_cleanup_file "${INTERNET_PI_DIR}/inventory.ini"
    remove_cleanup_file "${INTERNET_PI_DIR}/config.yml"
    
    # Keep the compose definition and credentials of any service the user chose to keep.
    local stack child i
    local -a stacks=(pi-hole internet-monitoring shelly-plug-prometheus starlink-exporter airgradient-prometheus)
    local -a children=(pi_hole internet_monitoring shelly_monitoring starlink_monitoring airgradient_monitoring)
    for i in "${!stacks[@]}"; do
        child="${children[i]}"
        if service_removal_enabled "${REMOVAL_CONFIG_FILE}" "${child}"; then
            stack="${stacks[i]}"
            rm -f "${CONFIG_DIR}/${stack}/docker-compose.yml" "${CONFIG_DIR}/${stack}/.env" || {
                print_warning "Could not remove leftover configuration from ${CONFIG_DIR}/${stack}"
                mark_incomplete cleanup "Leftover configuration in ${CONFIG_DIR}/${stack}"
            }
        fi
    done
    
    # Clean up empty Repo directory
    REPO_BASE="${DS_REPO_BASE:-${HOME}/Repo}"
    if [[ -d "${REPO_BASE}" ]]; then
        local ls_output
        ls_output=$(ls -A "${REPO_BASE}" 2>/dev/null) || true
        if [[ -z "${ls_output}" ]]; then
            if rmdir "${REPO_BASE}" 2>/dev/null; then
                print_success "✅ Removed empty Repo directory"
            else
                print_warning "⚠️ Could not remove the empty directory ${REPO_BASE}"
                mark_incomplete cleanup "Empty directory ${REPO_BASE} is still there"
            fi
        fi
    fi
    
    # The state file goes last: whatever is unfinished, a later run reads it (the boot target,
    # Raspberry Pi Connect) and must not fall back to the legacy defaults
    if [[ ${#REMOVAL_INCOMPLETE[@]} -gt 0 && -f "${HOME}/.deathstar_setup_state" ]]; then
        print_warning "⚠️ Kept ${HOME}/.deathstar_setup_state: a later run needs it to finish this removal"
        mark_incomplete cleanup "Setup state file: kept for the run that finishes the removal"
    else
        remove_cleanup_file "${HOME}/.deathstar_setup_state" "✅ Removed setup state file"
    fi
    
    if [[ ${#REMOVAL_INCOMPLETE[@]} -eq ${before} ]]; then
        print_success "✅ Final cleanup completed"
    else
        print_warning "⚠️ Final cleanup is incomplete"
    fi
}

# The one note about the hardening: it is not undone, and the summary says so
print_hardening_note() {
    echo -e "${CYAN}🛡️  System hardening stays in place:${NC} ${HARDENING_STAYS_TEXT}."
    echo -e "   remove.sh does not undo any of it (what each piece is, and how to undo it: docs/pi/README.md in the repository)."
}

# On an encrypted root: what was left alone, and what the next reboot needs
print_unlock_note() {
    # shellcheck disable=SC2310  # the answer is the result
    ds_unlock_is_encrypted || return 0
    echo -e "${CYAN}🔐 The disk encryption is left as it is:${NC} ${UNLOCK_LEFT_TEXT}."
    echo -e "   A reboot of this Pi waits until you unlock it remotely."
}

# Function to show removal summary
show_removal_summary() {
    local config_file="$1"
    
    echo -e "${GREEN}📋 Removal Summary:${NC}"
    echo
    
    local removed_items=0
    
    # Check what was actually removed and show appropriate messages
    if is_removal_enabled "${config_file}" ".services" || has_service_removals "${config_file}"; then
        if category_incomplete services; then
            echo -e "  ${YELLOW}⚠️  Services processed, but parts of them were not removed (listed below)${NC}"
        else
            echo -e "  ✅ Services processed according to configuration"
        fi
        ((removed_items++))

        case "${MONITORING_REMOVAL_RESULT}" in
            removed)
                echo -e "     ✅ Internet monitoring removed, including ${SECURITY_SERVICES_TEXT}"
                ;;
            incomplete)
                echo -e "     ${YELLOW}⚠️  Internet monitoring removed, but some of its containers are still there (see above)${NC}"
                ;;
            unchecked)
                echo -e "     ${YELLOW}⚠️  Internet monitoring files removed; Docker was not reachable, so ${SECURITY_SERVICES_TEXT} may still be running${NC}"
                ;;
            *) ;;
        esac
        if [[ -n "${MONITORING_REMOVAL_RESULT}" ]]; then
            echo -e "     ℹ️  Left in place: ${LEFT_IN_PLACE_TEXT}"
            if pihole_uses_unbound; then
                echo
                print_pihole_unbound_warning
                echo
            fi
        fi
    fi
    
    if is_removal_enabled "${config_file}" ".infrastructure" || has_infrastructure_removals "${config_file}"; then
        if category_incomplete infrastructure; then
            echo -e "  ${YELLOW}⚠️  Infrastructure components processed, but parts of them were not removed${NC}"
        else
            echo -e "  ✅ Infrastructure components processed"
        fi
        ((removed_items++))
    fi
    
    if is_removal_enabled "${config_file}" ".system_modifications" || has_system_modification_removals "${config_file}"; then
        if category_incomplete system; then
            echo -e "  ${YELLOW}⚠️  System modifications processed, but parts of them were not restored${NC}"
        else
            echo -e "  ✅ System modifications processed"
        fi
        ((removed_items++))
    fi
    
    if is_removal_enabled "${config_file}" ".system_packages"; then
        if category_incomplete packages; then
            echo -e "  ${YELLOW}⚠️  Some system packages were not removed${NC}"
        else
            echo -e "  ✅ System packages removed"
        fi
        ((removed_items++))
    fi
    
    if is_removal_enabled "${config_file}" ".cleanup_files"; then
        if category_incomplete cleanup; then
            echo -e "  ${YELLOW}⚠️  Some cleanup files were not removed${NC}"
        else
            echo -e "  ✅ Cleanup files removed"
        fi
        ((removed_items++))
    fi
    
    if [[ ${removed_items} -eq 0 ]]; then
        echo -e "  ${YELLOW}ℹ️  No items were processed (configuration may have all items disabled)${NC}"
    fi
    
    if [[ ${#REMOVAL_INCOMPLETE[@]} -gt 0 ]]; then
        echo
        print_incomplete
    fi
    
    echo
    print_hardening_note
    print_unlock_note
    echo
    echo -e "${CYAN}💡 Next Steps:${NC}"
    echo -e "  • Configuration file will be automatically cleaned up"
    echo -e "  • Run removal script again to create fresh configuration"
    echo -e "  • Each run will detect current system state and create new configuration"
}

# Function to detect installed services
detect_installed_services() {
    print_status "🔍 Detecting installed Death Star Pi services..."
    
    SERVICES_FOUND=false
    
    # Check Pi-hole
    if check_directory "${CONFIG_DIR}/pi-hole"; then
        PIHOLE_INSTALLED=true
        SERVICES_FOUND=true
        print_status "  🕳️  Pi-hole found at ${CONFIG_DIR}/pi-hole"
    else
        PIHOLE_INSTALLED=false
    fi
    
    # Check Internet Monitoring
    if check_directory "${CONFIG_DIR}/internet-monitoring"; then
        MONITORING_INSTALLED=true
        SERVICES_FOUND=true
        print_status "  📊 Internet Monitoring found at ${CONFIG_DIR}/internet-monitoring"
    else
        MONITORING_INSTALLED=false
    fi
    
    # Check Shelly Plug
    if check_directory "${CONFIG_DIR}/shelly-plug-prometheus"; then
        SHELLY_INSTALLED=true
        SERVICES_FOUND=true
        print_status "  🔌 Shelly Plug Monitoring found at ${CONFIG_DIR}/shelly-plug-prometheus"
    else
        SHELLY_INSTALLED=false
    fi
    
    # Check Starlink
    if check_directory "${CONFIG_DIR}/starlink-exporter"; then
        STARLINK_INSTALLED=true
        SERVICES_FOUND=true
        print_status "  🛰️  Starlink Monitoring found at ${CONFIG_DIR}/starlink-exporter"
    else
        STARLINK_INSTALLED=false
    fi
    
    # Check AirGradient
    if check_directory "${CONFIG_DIR}/airgradient-prometheus"; then
        AIRGRADIENT_INSTALLED=true
        SERVICES_FOUND=true
        print_status "  🌡️  AirGradient Monitoring found at ${CONFIG_DIR}/airgradient-prometheus"
    else
        AIRGRADIENT_INSTALLED=false
    fi
    
    # Check internet-pi repository
    if check_directory "${INTERNET_PI_DIR}"; then
        INTERNET_PI_INSTALLED=true
        SERVICES_FOUND=true
        print_status "  📦 Internet-pi repository found at ${INTERNET_PI_DIR}"
    else
        INTERNET_PI_INSTALLED=false
    fi
    
    if [[ "${SERVICES_FOUND}" != "true" ]]; then
        print_warning "⚠️ No Death Star Pi services detected!"
        print_status "💡 Will attempt to clean up any remaining components anyway."
    fi
    
    return 0  # Always return success to continue cleanup
}

# Function to stop and remove a Docker Compose service
remove_service() {
    local service_dir="$1"
    local service_name="$2"
    
    if check_directory "${service_dir}"; then
        print_status "🛑 Stopping and removing ${service_name}..."
        cd "${service_dir}" || {
            print_warning "⚠️ Cannot access ${service_dir}, trying to remove anyway"
            # Container-created files (e.g. etc-pihole) are owned by root
            if rm -rf "${service_dir}" 2>/dev/null || sudo rm -rf "${service_dir}"; then
                print_success "✅ Removed ${service_name} directory"
            else
                print_warning "⚠️ Could not remove ${service_name} directory"
            fi
            return
        }
        
        # Stop containers and remove volumes (orphans: containers of this project
        # that the compose files no longer describe)
        if docker compose down -v --remove-orphans 2>/dev/null; then
            print_success "✅ Stopped ${service_name} containers and removed volumes"
        else
            print_warning "⚠️ Some issues stopping ${service_name} (may already be stopped)"
        fi
        
        # Remove the directory
        cd "${HOME}" || cd /
        # Container-created files (e.g. etc-pihole) are owned by root
        if rm -rf "${service_dir}" 2>/dev/null || sudo rm -rf "${service_dir}"; then
            print_success "✅ Removed ${service_name} directory: ${service_dir}"
        else
            print_warning "⚠️ Could not remove ${service_name} directory"
        fi
    else
        print_status "ℹ️  ${service_name} directory not found (may already be removed)"
    fi
}

# setup.sh and update.sh install two cron jobs for Suricata, each under a
# "# deathstar-pi-hole-setup: Suricata ..." marker comment, and both run from
# the monitoring directory. Once that directory is gone they would fail every
# night and mail the failure to the local mailbox. Only a marker followed by a
# job that runs from that directory is removed (after the crontab is saved);
# every other line stays, and a job of the user's own that still names the
# directory is reported.
remove_suricata_cron_jobs() {
    local dir="$1"
    local marker="# deathstar-pi-hole-setup: Suricata"
    local text errfile err backup i n next removed=0 stale=0 rc=0
    local -a lines=() keep=()

    command -v crontab >/dev/null 2>&1 || return 0
    errfile="$(mktemp)" || {
        mark_incomplete services "Suricata cron jobs: not checked (no temporary file)"
        return 0
    }
    text="$(crontab -l 2>"${errfile}")" || rc=$?
    err="$(<"${errfile}")"
    rm -f "${errfile}"
    if [[ "${rc}" -ne 0 ]]; then
        # Only "no crontab for <user>" means there is nothing to remove. Any other failure
        # says nothing about the crontab, and "crontab -" would replace it.
        if [[ "${err,,}" != *"no crontab for"* ]]; then
            print_warning "⚠️ Could not read your crontab, so the Suricata cron jobs were left in place"
            print_status "💡 Remove the lines under '${marker} ...' yourself with: crontab -e"
            mark_incomplete services "Suricata cron jobs: the crontab could not be read (crontab -e)"
        fi
        return 0
    fi
    [[ -n "${text}" ]] || return 0

    mapfile -t lines <<<"${text}"
    n="${#lines[@]}"
    for ((i = 0; i < n; i++)); do
        next="${lines[i + 1]:-}"
        if [[ "${lines[i]}" == "${marker}"* && "${next}" != "#"* && \
              ( "${next}" == *"cd '${dir}'"* || "${next}" == *"'${dir}/suricata/rotate-suricata-logs.sh'"* ) ]]; then
            removed=$((removed + 1))
            i=$((i + 1))
            continue
        fi
        keep+=("${lines[i]}")
        if [[ "${lines[i]}" != "#"* && "${lines[i]}" == *"${MONITORING_PROJECT}"* ]]; then
            stale=$((stale + 1))
        fi
    done

    if [[ "${stale}" -gt 0 ]]; then
        print_warning "⚠️ ${stale} other cron job(s) mention ${MONITORING_PROJECT} and may fail now that ${dir} is gone: crontab -e"
    fi
    [[ "${removed}" -gt 0 ]] || return 0

    backup="${DS_BACKUP_DIR:-${HOME}/.deathstar-backups}/crontab.$(date +%Y%m%d-%H%M%S)"
    if ! mkdir -p "$(dirname "${backup}")" || ! (umask 077; printf '%s\n' "${text}" >"${backup}"); then
        print_warning "⚠️ Could not save your crontab first, so the Suricata cron jobs were left in place: crontab -e"
        mark_incomplete services "Suricata cron jobs: the crontab could not be saved first (crontab -e)"
        return 0
    fi
    if [[ "${#keep[@]}" -eq 0 ]]; then
        crontab -r
    else
        printf '%s\n' "${keep[@]}" | crontab -
    fi || {
        print_warning "⚠️ Could not remove the Suricata cron jobs (they point into ${dir}): crontab -e"
        mark_incomplete services "Suricata cron jobs: still in the crontab (crontab -e)"
        return 0
    }
    print_success "✅ Removed the ${removed} Suricata cron job(s) that setup added (the crontab before: ${backup})"
}

# setup.sh and update.sh add the image CVE scan's daily and weekly cron jobs under
# "# deathstar-pi-hole-setup: image CVE scan" markers. Only a marker followed by a job that runs
# ~/image-scan/image_monitor.py is removed (after the crontab is saved). The scan's state in
# ~/image-scan and the Bridge's reports stay.
remove_image_scan_cron_jobs() {
    local marker="# deathstar-pi-hole-setup: image CVE scan"
    local script="${HOME}/image-scan/image_monitor.py"
    local text errfile err backup i n next removed=0 rc=0
    local -a lines=() keep=()

    command -v crontab >/dev/null 2>&1 || return 0
    errfile="$(mktemp)" || {
        mark_incomplete services "Image scan cron jobs: not checked (no temporary file)"
        return 0
    }
    text="$(crontab -l 2>"${errfile}")" || rc=$?
    err="$(<"${errfile}")"
    rm -f "${errfile}"
    if [[ "${rc}" -ne 0 ]]; then
        if [[ "${err,,}" != *"no crontab for"* ]]; then
            print_warning "⚠️ Could not read your crontab, so the image scan cron jobs were left in place"
            print_status "💡 Remove the lines under '${marker} ...' yourself with: crontab -e"
            mark_incomplete services "Image scan cron jobs: the crontab could not be read (crontab -e)"
        fi
        return 0
    fi
    [[ -n "${text}" ]] || return 0

    mapfile -t lines <<<"${text}"
    n="${#lines[@]}"
    for ((i = 0; i < n; i++)); do
        next="${lines[i + 1]:-}"
        if [[ "${lines[i]}" == "${marker}"* && "${next}" != "#"* && "${next}" == *"'${script}'"* ]]; then
            removed=$((removed + 1))
            i=$((i + 1))
            continue
        fi
        keep+=("${lines[i]}")
    done
    [[ "${removed}" -gt 0 ]] || return 0

    backup="${DS_BACKUP_DIR:-${HOME}/.deathstar-backups}/crontab.$(date +%Y%m%d-%H%M%S)-image-scan"
    if ! mkdir -p "$(dirname "${backup}")" || ! (umask 077; printf '%s\n' "${text}" >"${backup}"); then
        print_warning "⚠️ Could not save your crontab first, so the image scan cron jobs were left in place: crontab -e"
        mark_incomplete services "Image scan cron jobs: the crontab could not be saved first (crontab -e)"
        return 0
    fi
    if [[ "${#keep[@]}" -eq 0 ]]; then
        crontab -r
    else
        printf '%s\n' "${keep[@]}" | crontab -
    fi || {
        print_warning "⚠️ Could not remove the image scan cron jobs: crontab -e"
        mark_incomplete services "Image scan cron jobs: still in the crontab (crontab -e)"
        return 0
    }
    print_success "✅ Removed the ${removed} image scan cron job(s) that setup added; ~/image-scan stays (the crontab before: ${backup})"
}

# Function to remove the internet-monitoring stack. Its compose project holds
# the five security services next to Grafana and Prometheus, so
# "docker compose down -v" removes all of them together with their volumes.
remove_monitoring_stack() {
    local dir="${CONFIG_DIR}/${MONITORING_PROJECT}"
    local override="${dir}/docker-compose.override.yml"
    local leftovers

    print_status "🛡️ The monitoring stack includes ${SECURITY_SERVICES_TEXT} - they are removed with it"

    # setup.sh and update.sh set the override aside while they run. One left
    # behind by an interrupted run still describes the security services, and
    # compose only stops the services it can see.
    if [[ -f "${override}.paused" && ! -f "${override}" ]]; then
        if mv -f "${override}.paused" "${override}"; then
            print_status "↩️  Restored the compose override that an interrupted setup/update had set aside"
        fi
    fi

    # Read before the directory goes: the Docker cleanup still keeps the Unbound image it records
    if [[ -z "${DS_UNBOUND_REPLACED_IMAGE:-}" && -r "${dir}/unbound/replaced-image" ]]; then
        IFS= read -r DS_UNBOUND_REPLACED_IMAGE <"${dir}/unbound/replaced-image" || true
    fi

    remove_service "${dir}" "Internet Monitoring (with ${SECURITY_SERVICES_TEXT})"

    # The Suricata cron jobs run from that directory: only when it is really gone do they have no use.
    # The image scan's jobs are only added with the monitoring stack, so they go with it too
    if [[ ! -e "${dir}" ]]; then
        remove_suricata_cron_jobs "${dir}"
        remove_image_scan_cron_jobs
    fi

    # "down" errors are not shown above, so check that nothing of the project is left
    local rc=0 line
    if ! command -v docker >/dev/null 2>&1; then
        MONITORING_REMOVAL_RESULT="removed"
        return 0
    fi
    leftovers=$(project_leftovers "${MONITORING_PROJECT}") || rc=$?
    if [[ ${rc} -ne 0 ]]; then
        MONITORING_REMOVAL_RESULT="unchecked"
        print_warning "⚠️ Docker is not reachable - could not confirm that ${SECURITY_SERVICES_TEXT} are stopped"
    elif [[ -z "${leftovers}" ]]; then
        MONITORING_REMOVAL_RESULT="removed"
        print_success "✅ ${SECURITY_SERVICES_TEXT} are removed together with the monitoring stack"
    else
        MONITORING_REMOVAL_RESULT="incomplete"
        while IFS= read -r line; do
            print_warning "⚠️ These monitoring ${line%% *} are still there: ${line#* }"
            if [[ "${line}" == containers* ]]; then
                print_status "💡 Remove them with: docker rm -f ${line#* }"
            else
                print_status "💡 Remove them with: docker volume rm ${line#* }"
            fi
        done <<<"${leftovers}"
    fi

    print_status "ℹ️  Left in place: ${LEFT_IN_PLACE_TEXT}"
}

# Function to clean up Docker resources
cleanup_docker() {
    print_status "🧹 Cleaning up Docker resources..."
    
    # The Fing agent runs outside the compose stacks and stays. While it runs,
    # nothing below touches it. A stopped one would be pruned with the other
    # stopped containers, so then only images, volumes and build cache are
    # cleaned: the agent's container, image, volumes and networks all remain.
    # Images tagged as rollback copies (and Unbound's) and the declared
    # local-build images (speedtest, its candidate, nmap, ntopng, the Fing
    # patched derivative) are kept: with any of them present the steps of
    # "docker system prune -a" run one by one around them, because that
    # blanket prune would delete a local build no registry can give back.
    # Only with none of them present is the blanket prune used.
    local fing_running
    local -a keep=()
    mapfile -t keep < <(ds_rollback_images || true; ds_local_build_images || true)
    if fing_running=$(docker inspect --format '{{.State.Running}}' "${FING_CONTAINER}" 2>/dev/null) && [[ "${fing_running}" != "true" ]]; then
        print_warning "⚠️ ${FING_CONTAINER} is stopped - leaving stopped containers and networks alone so it stays in place"
        if ds_prune_unused_images 2>/dev/null && docker volume prune -f 2>/dev/null && docker builder prune -af 2>/dev/null; then
            print_success "✅ Cleaned up unused images, volumes and build cache"
        else
            print_warning "⚠️ Some Docker cleanup operations may have failed"
            mark_incomplete infrastructure "Docker cleanup: a prune failed"
        fi
    elif [[ ${#keep[@]} -gt 0 ]]; then
        if docker container prune -f 2>/dev/null && docker network prune -f 2>/dev/null &&
            ds_prune_unused_images 2>/dev/null && docker volume prune -f 2>/dev/null && docker builder prune -af 2>/dev/null; then
            print_success "✅ Cleaned up unused Docker resources; rollback and local-build images kept"
        else
            print_warning "⚠️ Some Docker cleanup operations may have failed"
            mark_incomplete infrastructure "Docker cleanup: a prune failed"
        fi
    # Remove all unused containers, networks, images, and build cache
    elif docker system prune -af --volumes 2>/dev/null; then
        print_success "✅ Cleaned up all unused Docker resources"
    else
        print_warning "⚠️ Some Docker cleanup operations may have failed"
        mark_incomplete infrastructure "Docker cleanup: the prune failed"
    fi
    
    # Show remaining Docker usage
    print_status "💾 Remaining Docker disk usage:"
    docker system df 2>/dev/null || print_warning "⚠️ Could not get Docker disk usage"
}

# Function to restore hostname
restore_hostname() {
    local current_hostname
    current_hostname=$(hostname)
    
    if [[ "${current_hostname}" == "${NEW_HOSTNAME}" ]]; then
        print_status "🏷️ Restoring hostname from ${NEW_HOSTNAME} to ${ORIGINAL_HOSTNAME}..."
        
        # /etc/hosts first: if either step fails, the hostname is still ${NEW_HOSTNAME}, so a later run retries
        print_status "📝 Cleaning up /etc/hosts file..."
        if ! sudo sed -i "s/${NEW_HOSTNAME}/${ORIGINAL_HOSTNAME}/g" /etc/hosts; then
            print_error "Could not clean up /etc/hosts; the hostname is left as ${NEW_HOSTNAME}"
            mark_incomplete system "Hostname: /etc/hosts still names ${NEW_HOSTNAME}, so the hostname was not changed"
            return
        fi

        # Change hostname back
        if ! sudo hostnamectl set-hostname "${ORIGINAL_HOSTNAME}"; then
            print_error "Could not restore the hostname to ${ORIGINAL_HOSTNAME}"
            mark_incomplete system "Hostname: still ${NEW_HOSTNAME}"
            return
        fi
        
        # Remove any Death Star specific entries that may have been added
        local pi_ip
        local hostname_output
        hostname_output=$(hostname -I) || true
        pi_ip=$(echo "${hostname_output}" | awk '{print $1}')
        if [[ -n "${pi_ip}" ]]; then
            sudo sed -i "/${pi_ip}.*${NEW_HOSTNAME}/d" /etc/hosts 2>/dev/null || true
        fi
        
        print_success "✅ Hostname restored to ${ORIGINAL_HOSTNAME}"
        print_success "✅ /etc/hosts file cleaned up"
    else
        print_status "ℹ️  Hostname is already ${current_hostname} (not ${NEW_HOSTNAME})"
    fi
}

# setup.sh and update.sh copy cmdline.txt and config.txt before they tune them. Only the oldest copy predates
# setup: later ones (from a --reset run or an update) can hold its tuning. So a removal that restores a file lists
# every copy present in <file>.restored-backups, and none of those is restored again; later copies are unlisted.

# Prints the names listed for boot file $1. An absent list prints nothing; a failed lookup returns non-zero.
# Read through sudo, as it is written. find tells an absent list from a sudo that failed; grep's status does not.
read_restored_backups() {
    local list="$1.restored-backups" found
    found=$(sudo find "${list%/*}" -maxdepth 1 -name "${list##*/}") || return 1
    [[ -z "${found}" ]] || sudo cat "${list}"
}

# Prints the pre-setup copy of boot file $1: its oldest backup that no earlier removal has used up.
# Returns 1 when there is none, and 2 when the list of used copies cannot be read.
pre_setup_boot_backup() {
    local file="$1" found line backup used
    # shellcheck disable=SC2310  # the failure is handled here
    if ! used=$(read_restored_backups "${file}"); then
        print_error "Could not read ${file##*/}.restored-backups; no copy of ${file##*/} is restored and the file is left as it is" >&2
        return 2
    fi
    found=$(find "${file%/*}" -maxdepth 1 -name "${file##*/}.backup.*" -type f -printf "%T@ %p\n" 2>/dev/null) || true
    found=$(sort -n <<<"${found}") || true
    while IFS= read -r line; do
        backup="${line#* }"
        if [[ -f "${backup}" && $'\n'"${used}"$'\n' != *$'\n'"${backup##*/}"$'\n'* ]]; then
            printf '%s\n' "${backup}"
            return 0
        fi
    done <<<"${found}"
    return 1
}

# After boot file $1 was restored from its pre-setup copy $2: lists the copies as used up, then deletes $2. The
# whole new list is staged next to the old one and renamed over it, so when they cannot be listed, the old list
# stays as it was and $2 is kept: it stays the one a removal restores.
retire_boot_backups() {
    local file="$1" original="$2" list="$1.restored-backups" backup used staged=""
    local -a names=()
    for backup in "${file}".backup.*; do
        names+=("${backup##*/}")
    done
    # shellcheck disable=SC2310  # the failure is handled here
    if ! used=$(read_restored_backups "${file}") ||
        ! staged=$(sudo mktemp "${list}.XXXXXX") ||
        ! printf '%s\n' ${used:+"${used}"} "${names[@]}" | sudo tee "${staged}" >/dev/null ||
        ! sudo sync "${staged}" ||
        ! sudo mv -f "${staged}" "${list}"; then
        [[ -z "${staged}" ]] || sudo rm -f "${staged}" || true
        print_error "Could not record the used backups of ${file##*/}; ${original} has been kept"
        mark_incomplete system "Pi 5: the used copies of ${file##*/} could not be recorded (${original##*/} kept)"
        return 1
    fi
    if sudo rm -f "${original}"; then
        print_success "✅ Restored ${file##*/} backup removed"
    fi
}

# Function to remove Pi 5 optimizations
remove_pi5_optimizations() {
    if [[ "${PI5_DETECTED}" == "true" ]]; then
        print_status "🔧 Removing Pi 5 optimizations..."
        local boot="${DS_BOOT_DIR:-/boot/firmware}" encrypted=false name
        local before=${#REMOVAL_INCOMPLETE[@]}
        # shellcheck disable=SC2310  # the answer is only recorded
        if ds_unlock_is_encrypted; then
            encrypted=true
            # setup.sh's copies of cmdline.txt and config.txt predate the encryption: put back, they would point the
            # kernel at a root that is gone and the Pi could not unlock it
            print_warning "⚠️ Encrypted root: setup's boot file backups are NOT restored (they predate the encryption); only setup's own settings are removed"
            for name in cmdline.txt config.txt; do
                if [[ -f "${boot}/${name}" ]]; then
                    sudo cp "${boot}/${name}" "${boot}/${name}.pre-remove"
                fi
            done
        fi

        # Restore original boot files from backups if they exist
        local cmdline_restored=false
        local config_restored=false
        
        # Restore the first (pre-setup) backup, not one made by a later --reset run.
        local original_cmdline_backup=""
        local original_config_backup=""
        local cmdline_unknown=false config_unknown=false lookup
        
        if [[ "${encrypted}" != "true" ]]; then
            lookup=0
            # shellcheck disable=SC2310,SC2311  # no copy to restore is an answer
            original_cmdline_backup=$(pre_setup_boot_backup "${boot}/cmdline.txt") || lookup=$?
            [[ ${lookup} -ne 2 ]] || cmdline_unknown=true
            lookup=0
            # shellcheck disable=SC2310,SC2311
            original_config_backup=$(pre_setup_boot_backup "${boot}/config.txt") || lookup=$?
            [[ ${lookup} -ne 2 ]] || config_unknown=true
        fi
        
        if [[ -n "${original_cmdline_backup}" ]]; then
            print_status "📝 Restoring cmdline.txt from backup: $(basename "${original_cmdline_backup}")"
            if sudo cp "${original_cmdline_backup}" "${boot}/cmdline.txt"; then
                print_success "✅ cmdline.txt restored from backup"
                cmdline_restored=true
            else
                print_error "Could not restore ${original_cmdline_backup}; it has been kept"
                mark_incomplete system "Pi 5: cmdline.txt was not restored from ${original_cmdline_backup##*/}"
            fi
        fi
        
        if [[ -n "${original_config_backup}" ]]; then
            print_status "🎮 Restoring config.txt from backup: $(basename "${original_config_backup}")"
            if sudo cp "${original_config_backup}" "${boot}/config.txt"; then
                print_success "✅ config.txt restored from backup"
                config_restored=true
            else
                print_error "Could not restore ${original_config_backup}; it has been kept"
                mark_incomplete system "Pi 5: config.txt was not restored from ${original_config_backup##*/}"
            fi
        fi
        
        # Restore original boot target
        print_status "🖥️  Restoring boot target..."
        local prev_target=""
        local state_file="${DS_STATE_FILE:-${HOME}/.deathstar_setup_state}"
        
        # Try to read the previous target from state file
        if [[ -f "${state_file}" ]]; then
            local grep_output
            grep_output=$(grep "^PI5_PREV_TARGET=" "${state_file}" 2>/dev/null) || grep_output=""
            prev_target=$(echo "${grep_output}" | cut -d'=' -f2-)
            [[ -z "${prev_target}" ]] && prev_target=""
        fi
        
        # If we have a stored previous target, restore it
        if [[ -n "${prev_target}" ]]; then
            local current_target
            current_target=$(systemctl get-default 2>/dev/null || echo "unknown")
            if [[ "${prev_target}" != "${current_target}" ]]; then
                print_status "🖥️  Restoring original boot target: ${prev_target}"
                if sudo systemctl set-default "${prev_target}"; then
                    print_success "✅ Boot target restored to: ${prev_target}"
                else
                    print_error "Could not restore the previous boot target: ${prev_target}"
                    mark_incomplete system "Pi 5: the boot target was not restored to ${prev_target}"
                fi
            else
                print_status "ℹ️  Boot target already set to: ${current_target}"
            fi
        else
            current_target=$(systemctl get-default 2>/dev/null || echo "unknown")
            print_status "ℹ️  Previous boot target is unknown; leaving ${current_target} unchanged"
        fi
        
        # If no backups found, fall back to manual removal
        if [[ -z "${original_cmdline_backup}" && -z "${original_config_backup}" ]]; then
            print_status "⚠️  No pre-setup boot file backup to restore, performing manual cleanup..."
            
            # What an earlier removal put back is the owner's: setup and update copy a file before they tune it, and
            # there is no unused copy. An encrypted root never gets copies back, so setup's settings are removed there
            local keep_cmdline=false keep_config=false
            if [[ "${encrypted}" != "true" ]]; then
                [[ ! -e "${boot}/cmdline.txt.restored-backups" ]] || keep_cmdline=true
                [[ ! -e "${boot}/config.txt.restored-backups" ]] || keep_config=true
            fi
            
            # Remove memory cgroups from cmdline.txt
            if [[ "${cmdline_unknown}" == "true" ]]; then
                print_warning "⚠️ cmdline.txt is left as it is"
            elif [[ "${keep_cmdline}" == "true" ]]; then
                print_status "ℹ️  cmdline.txt was restored by an earlier removal; left as it is"
            elif grep -q "cgroup_memory=1 cgroup_enable=memory" "${boot}/cmdline.txt"; then
                print_status "📝 Removing memory cgroups from boot configuration..."
                if sudo sed -i 's/ cgroup_memory=1 cgroup_enable=memory//g' "${boot}/cmdline.txt"; then
                    print_success "✅ Memory cgroups configuration removed"
                else
                    print_error "Could not edit ${boot}/cmdline.txt"
                    mark_incomplete system "Pi 5: the memory cgroup settings are still in cmdline.txt"
                fi
            fi
            
            # Remove GPU memory optimization (handle both old and new patterns)
            if [[ "${config_unknown}" == "true" ]]; then
                print_warning "⚠️ config.txt is left as it is"
            elif [[ "${keep_config}" == "true" ]]; then
                print_status "ℹ️  config.txt was restored by an earlier removal; left as it is"
            elif grep -q "^gpu_mem=16$" "${boot}/config.txt"; then
                print_status "🎮 Removing GPU memory optimization..."
                if sudo sed -i '/^gpu_mem=16$/d' "${boot}/config.txt"; then
                    print_success "✅ GPU memory configuration restored to default"
                else
                    print_error "Could not edit ${boot}/config.txt"
                    mark_incomplete system "Pi 5: gpu_mem=16 is still in config.txt"
                fi
                elif grep -q "gpu_mem=16" "${boot}/config.txt"; then
                print_status "🎮 Removing GPU memory optimization (legacy pattern)..."
                if sudo sed -i '/gpu_mem=16/d' "${boot}/config.txt"; then
                    print_success "✅ GPU memory configuration restored to default"
                else
                    print_error "Could not edit ${boot}/config.txt"
                    mark_incomplete system "Pi 5: gpu_mem=16 is still in config.txt"
                fi
            fi
            # The kernel command line of an encrypted root must still name it
            if [[ "${encrypted}" == "true" && -f "${boot}/cmdline.txt" ]] && ! grep -q 'root=' "${boot}/cmdline.txt"; then
                if sudo cp "${boot}/cmdline.txt.pre-remove" "${boot}/cmdline.txt"; then
                    print_error "❌ cmdline.txt lost its root= setting, so the copy from before was put back"
                else
                    print_error "❌ cmdline.txt lost its root= setting and the copy from before could not be put back: fix it before a reboot"
                fi
                mark_incomplete system "Pi 5: cmdline.txt lost its root= setting while setup's settings were taken out"
            fi
        else
            # Clean up backup files after successful restoration
            print_status "🧹 Cleaning up backup files..."
            
            if [[ "${cmdline_restored}" == "true" ]]; then
                retire_boot_backups "${boot}/cmdline.txt" "${original_cmdline_backup}"
            fi
            
            if [[ "${config_restored}" == "true" ]]; then
                retire_boot_backups "${boot}/config.txt" "${original_config_backup}"
            fi

            # With no pre-setup copy of one file, only the other was restored: the next run takes out the rest
            if [[ -z "${original_cmdline_backup}" && "${encrypted}" != "true" && "${cmdline_unknown}" != "true" &&
                ! -e "${boot}/cmdline.txt.restored-backups" ]] &&
                grep -q "cgroup_memory=1 cgroup_enable=memory" "${boot}/cmdline.txt" 2>/dev/null; then
                mark_incomplete system "Pi 5: cmdline.txt has no pre-setup copy and still holds the memory cgroup settings"
            fi
            if [[ -z "${original_config_backup}" && "${encrypted}" != "true" && "${config_unknown}" != "true" &&
                ! -e "${boot}/config.txt.restored-backups" ]] &&
                grep -q "gpu_mem=16" "${boot}/config.txt" 2>/dev/null; then
                mark_incomplete system "Pi 5: config.txt has no pre-setup copy and still holds gpu_mem=16"
            fi
        fi
        
        # Remove PADD alias
        if grep -q "alias padd=" "${HOME}/.bashrc" 2>/dev/null; then
            print_status "📊 Removing PADD alias..."
            # Remove PADD alias and comment
            sed -i '/# Pi-hole PADD.*alias/d' "${HOME}/.bashrc" 2>/dev/null || true
            sed -i '/alias padd=/d' "${HOME}/.bashrc" 2>/dev/null || true
            if grep -q "alias padd=" "${HOME}/.bashrc" 2>/dev/null; then
                mark_incomplete system "PADD alias: still in ${HOME}/.bashrc"
            else
                print_success "✅ PADD alias removed"
            fi
        fi
        
        if [[ "${cmdline_unknown}" == "true" || "${config_unknown}" == "true" ]]; then
            print_warning "⚠️ Pi 5 removal is incomplete: fix the list of used copies named above, then run the removal again"
            mark_incomplete system "Pi 5: a list of used boot file copies could not be read"
        elif [[ ${#REMOVAL_INCOMPLETE[@]} -ne ${before} ]]; then
            print_warning "⚠️ Pi 5 removal is incomplete (see above), then run the removal again"
        else
            print_success "✅ Pi 5 optimizations removed"
        fi
    else
        print_status "ℹ️  No Pi 5 optimizations to remove"
    fi
}

# Function to read one fact (KEY=value) that setup.sh recorded in its state file.
# Prints the last value recorded for the key, or the default when there is none.
read_setup_fact() {
    local key="$1"
    local default="$2"
    local state_file="${DS_STATE_FILE:-${HOME}/.deathstar_setup_state}"
    local line=""
    local value=""

    if [[ -f "${state_file}" ]]; then
        line=$(grep "^${key}=" "${state_file}" 2>/dev/null) || line=""
        # the last line wins when a key was recorded more than once
        line="${line##*$'\n'}"
        value="${line#*=}"
    fi
    if [[ -z "${value}" ]]; then
        value="${default}"
    fi
    echo "${value}"
}

# Function to restore RPI Connect configuration
restore_rpi_connect() {
    print_status "🔄 Restoring RPI Connect configuration..."
    local before=${#REMOVAL_INCOMPLETE[@]}
    
    # What setup recorded: whether Connect was asked for, and what was installed before.
    # "legacy" is a state file from before Connect became opt-in: it gets the old behaviour.
    local opted_in
    local originally_installed
    local lite_originally_installed
    opted_in=$(read_setup_fact "RPI_CONNECT_OPT_IN" "legacy")
    originally_installed=$(read_setup_fact "RPI_CONNECT_ORIGINALLY_INSTALLED" "false")
    lite_originally_installed=$(read_setup_fact "RPI_CONNECT_LITE_ORIGINALLY_INSTALLED" "false")

    # Raspberry Pi Connect is opt-in. Unless it was asked for, setup installed and
    # enabled nothing, so there is nothing to restore - and whatever is there is the
    # user's own choice to keep or turn off.
    if [[ "${opted_in}" == "false" ]]; then
        print_status "ℹ️  Setup did not change Raspberry Pi Connect (it is opt-in and was left off), so nothing is restored"
        print_status "ℹ️  Check it with ./pi-audit.sh (rpi-connect status can say it is not running while its daemon is connected); turn it off with: rpi-connect off"
        return 0
    fi
    
    # Check if rpi-connect-lite is installed and remove it (unless it was there before setup)
    local dpkg_output
    dpkg_output=$(dpkg -l) || true
    if [[ "${lite_originally_installed}" == "true" ]]; then
        print_status "ℹ️  rpi-connect-lite was installed before setup, leaving it in place"
    elif echo "${dpkg_output}" | grep -q "^ii.*rpi-connect-lite[[:space:]]"; then
        print_status "📦 Found rpi-connect-lite package installed, removing..."
        if sudo apt remove -y rpi-connect-lite; then
            print_success "✅ Successfully removed rpi-connect-lite package"
        else
            print_warning "⚠️  Failed to remove rpi-connect-lite package"
            mark_incomplete system "Raspberry Pi Connect: rpi-connect-lite could not be removed"
        fi
    else
        print_status "ℹ️  rpi-connect-lite package not found"
    fi

    # Stop and disable rpi-connect-lite service if it exists
    local systemctl_output
    systemctl_output=$(systemctl list-unit-files) || true
    if [[ "${lite_originally_installed}" != "true" ]] && echo "${systemctl_output}" | grep -q "rpi-connect-lite\.service"; then
        print_status "🛑 Stopping and disabling rpi-connect-lite service..."
        if sudo systemctl stop rpi-connect-lite.service 2>/dev/null &&
            sudo systemctl disable rpi-connect-lite.service 2>/dev/null; then
            print_success "✅ rpi-connect-lite service stopped and disabled"
        else
            print_warning "⚠️  Could not stop and disable the rpi-connect-lite service"
            mark_incomplete system "Raspberry Pi Connect: rpi-connect-lite.service is not stopped and disabled"
        fi
    fi

    # Only install standard rpi-connect if it was originally installed
    if [[ "${originally_installed}" == "true" ]]; then
        local dpkg_check2
        dpkg_check2=$(dpkg -l) || true
        if ! echo "${dpkg_check2}" | grep -q "^ii.*rpi-connect[[:space:]]"; then
            print_status "📦 Restoring original rpi-connect package..."
            if sudo apt update >/dev/null 2>&1; then
                if sudo apt install -y rpi-connect; then
                    print_success "✅ Successfully restored rpi-connect package"
                    
                    # Enable and start the service if it exists
                    local systemctl_output2
                    systemctl_output2=$(systemctl list-unit-files) || true
                    if echo "${systemctl_output2}" | grep -q "rpi-connect\.service"; then
                        print_status "🚀 Enabling rpi-connect service..."
                        if sudo systemctl enable rpi-connect.service; then
                            print_success "✅ rpi-connect service enabled"
                            print_status "ℹ️  Service will start automatically on next boot"
                        else
                            print_warning "⚠️  Failed to enable rpi-connect service"
                            mark_incomplete system "Raspberry Pi Connect: rpi-connect.service is not enabled"
                        fi
                    fi
                else
                    print_warning "⚠️  Failed to restore rpi-connect package"
                    mark_incomplete system "Raspberry Pi Connect: the rpi-connect package was not restored"
                fi
            else
                print_warning "⚠️  Failed to update package lists"
                mark_incomplete system "Raspberry Pi Connect: the rpi-connect package was not restored (apt update failed)"
            fi
        else
            print_status "ℹ️  rpi-connect package already installed"
            
            # Ensure the service is enabled if it exists
            local systemctl_output3
            systemctl_output3=$(systemctl list-unit-files) || true
            if echo "${systemctl_output3}" | grep -q "rpi-connect\.service"; then
                local is_enabled_result
                is_enabled_result=$(systemctl is-enabled rpi-connect.service 2>/dev/null) || is_enabled_result=""
                if [[ "${is_enabled_result}" != "enabled" ]]; then
                    print_status "🚀 Enabling rpi-connect service..."
                    if sudo systemctl enable rpi-connect.service 2>/dev/null; then
                        print_success "✅ rpi-connect service enabled"
                    else
                        print_warning "⚠️  Failed to enable rpi-connect service"
                        mark_incomplete system "Raspberry Pi Connect: rpi-connect.service is not enabled"
                    fi
                else
                    print_status "ℹ️  rpi-connect service already enabled"
                fi
            fi
        fi
    else
        print_status "ℹ️  rpi-connect was not originally installed, skipping installation"
        if [[ "${lite_originally_installed}" != "true" ]]; then
            print_status "ℹ️  Only removing rpi-connect-lite as requested"
        fi
    fi
    
    if [[ ${#REMOVAL_INCOMPLETE[@]} -ne ${before} ]]; then
        print_warning "⚠️ RPI Connect configuration is not fully restored (see above)"
    else
        print_success "✅ RPI Connect configuration restored"
    fi
}

# Function to remove PADD from containers
remove_padd() {
    print_status "📊 Checking for PADD installations..."
    
    # Check if Pi-hole container exists and is running
# shellcheck disable=SC2312
    if command -v docker >/dev/null 2>&1 && docker ps -q --filter "name=^pihole$" 2>/dev/null | grep -q .; then
        print_status "📊 Removing PADD from Pi-hole container..."
        # PADD is typically just a script, removing it by deleting downloaded files
        if docker exec pihole bash -c "rm -f /usr/local/bin/padd.sh /root/padd.sh" 2>/dev/null; then
            print_success "✅ PADD removed from Pi-hole container"
        else
            print_warning "⚠️ Could not remove PADD from the Pi-hole container"
            mark_incomplete system "PADD: still in the Pi-hole container"
        fi
    elif command -v docker >/dev/null 2>&1 && ! docker ps >/dev/null 2>&1; then
        print_warning "⚠️ Docker is not reachable - PADD in the Pi-hole container was not checked"
        mark_incomplete system "PADD: Docker is not reachable, so the Pi-hole container was not checked"
    elif command -v docker >/dev/null 2>&1 && docker ps -aq --filter "name=^pihole$" 2>/dev/null | grep -q .; then
        print_warning "⚠️ The Pi-hole container is stopped - PADD in it was not removed"
        mark_incomplete system "PADD: the Pi-hole container is stopped (docker start pihole, then run ./remove.sh again)"
    fi
    
    # Remove PADD alias from bashrc if it exists (covering all Pi models)
    if grep -q "alias padd=" "${HOME}/.bashrc" 2>/dev/null; then
        print_status "📊 Removing PADD alias from ~/.bashrc..."
        # Remove PADD alias and comment
        sed -i '/# Pi-hole PADD.*alias/d' "${HOME}/.bashrc" 2>/dev/null || true
        sed -i '/alias padd=/d' "${HOME}/.bashrc" 2>/dev/null || true
        if grep -q "alias padd=" "${HOME}/.bashrc" 2>/dev/null; then
            mark_incomplete system "PADD alias: still in ${HOME}/.bashrc"
        else
            print_success "✅ PADD alias removed"
        fi
    fi
}

# Function to remove user from docker group
remove_docker_group() {
    local groups_output
    groups_output=$(groups "${USER}") || true
    if echo "${groups_output}" | grep -q docker; then
        print_status "🔧 Removing ${USER} from docker group..."
        if sudo gpasswd -d "${USER}" docker; then
            print_success "✅ Removed ${USER} from docker group"
            print_warning "⚠️ You may need to log out and log back in for this to take effect"
        else
            print_warning "⚠️ Could not remove ${USER} from the docker group"
            mark_incomplete system "Docker group: ${USER} is still a member (sudo gpasswd -d ${USER} docker)"
        fi
    else
        print_status "ℹ️  User ${USER} is not in docker group"
    fi
}

# On an encrypted root removing and installing packages can rebuild the initramfs: as in update.sh, the unlock is
# checked and the boot files saved first, and what changed is checked before a reboot and when the run ends
finish_removal() {
    local status=$?
    ds_unlock_update_verify || status=1
    log_cleanup
    exit "${status}"
}

safe_reboot() {
    ds_unlock_update_verify || exit 1
    sudo reboot || {
        print_error "Could not reboot"
        mark_incomplete reboot "Reboot: sudo reboot failed"
    }
}

# Main removal function
main() {
    # Start performance monitoring for entire script
    log_performance_start "remove_total"
    
    # Check if removal configuration file exists
    if [[ ! -f "${REMOVAL_CONFIG_FILE}" ]]; then
        # First run - generate configuration file
        rich_header "💀 Death Star Pi Removal Configuration" "Generating removal configuration file"
        
        # Show REMOVE_ALL warning if enabled
        if [[ "${REMOVE_ALL}" == "true" ]]; then
            echo -e "${RED}═══════════════════════════════════════════════════════════════${NC}"
            echo -e "${RED}                    ⚠️  REMOVE ALL MODE ENABLED ⚠️                   ${NC}"
            echo -e "${RED}═══════════════════════════════════════════════════════════════${NC}"
            echo -e "${YELLOW}REMOVE_ALL=true detected - This will:${NC}"
            echo -e "${YELLOW}  • Skip all user confirmations${NC}"
            echo -e "${YELLOW}  • Enable EVERY removal option automatically${NC}"
            echo -e "${YELLOW}  • Proceed with COMPLETE Death Star Pi removal${NC}"
            echo -e "${RED}ALL Death Star Pi components will be PERMANENTLY REMOVED!${NC}"
            echo -e "${RED}═══════════════════════════════════════════════════════════════${NC}"
            echo
        fi
        
        print_status "🔍 This is your first time running the removal script."
        print_status "📋 I'll scan for installed components and create a configuration file."
        echo
        
        # Show legal disclaimer first
        rich_disclaimer "legal"
        echo
        
        # Check REMOVE_ALL flag for automatic acceptance
        if [[ "${REMOVE_ALL}" == "true" ]]; then
            echo -e "${YELLOW}🤖 REMOVE_ALL=true: Automatically accepting terms and proceeding...${NC}"
            echo
        else
            read -p "Do you accept these terms and wish to proceed? (yes/no): " -r
            echo
            if [[ ! ${REPLY} =~ ^[Yy][Ee][Ss]$ ]]; then
                echo -e "${YELLOW}Operation cancelled by user. Exiting safely.${NC}"
                exit 0
            fi
        fi
        echo -e "${GREEN}Terms accepted. Generating configuration file...${NC}"
        echo
        
        # Generate the configuration file
        generate_removal_config "${REMOVAL_CONFIG_FILE}"
        
        echo -e "${GREEN}🎯 Next Steps:${NC}"
        echo -e "  ${CYAN}1. Review and edit: ${REMOVAL_CONFIG_FILE}${NC}"
        echo -e "  ${CYAN}2. Set 'enabled': true for items you want to remove${NC}"
        echo -e "  ${CYAN}3. Run this script again: $0${NC}"
        echo
        echo -e "${YELLOW}💡 Pro Tips:${NC}"
        echo -e "  • The confirmation screen lists the actions that will run; some child choices need an actionable parent"
        echo -e "  • Read the 'impact' descriptions carefully"
        echo -e "  • Start with just services if unsure"
        echo -e "  • You can always run multiple times with different settings"
        echo
        
        # End performance monitoring
        log_performance_end "remove_total"
        exit 0
    fi
    
    # Second run - read configuration and perform removal
    rich_header "💀 Death Star Pi Removal" "Executing configured removal plan"
    
    # Show REMOVE_ALL warning if enabled
    if [[ "${REMOVE_ALL}" == "true" ]]; then
        echo -e "${RED}═══════════════════════════════════════════════════════════════${NC}"
        echo -e "${RED}                    ⚠️  REMOVE ALL MODE ENABLED ⚠️                   ${NC}"
        echo -e "${RED}═══════════════════════════════════════════════════════════════${NC}"
        echo -e "${YELLOW}REMOVE_ALL=true detected - Overriding all configuration settings${NC}"
        echo -e "${YELLOW}ALL Death Star Pi components will be enabled for removal${NC}"
        echo -e "${RED}Complete removal will proceed without confirmations!${NC}"
        echo -e "${RED}═══════════════════════════════════════════════════════════════${NC}"
        echo
    fi
    
    # Before the first package operation
    # shellcheck disable=SC2034  # read by lib/boot_unlock.sh
    DS_UNLOCK_AS_ROOT=(sudo)
    # shellcheck disable=SC2310  # it says why it refuses
    ds_unlock_update_begin || exit 1
    # shellcheck disable=SC2154  # DS_UNLOCK_GUARDED is set by lib/boot_unlock.sh
    if [[ "${DS_UNLOCK_GUARDED}" == "true" ]]; then
        trap 'finish_removal' EXIT
    fi

    # Read and validate configuration file
    if ! read_removal_config "${REMOVAL_CONFIG_FILE}"; then
        print_error "❌ Failed to read removal configuration file: ${REMOVAL_CONFIG_FILE}"
        print_status "💡 Delete the file to regenerate it: rm ${REMOVAL_CONFIG_FILE}"
        exit 1
    fi
    
    print_success "✅ Successfully loaded removal configuration"
    
    # If REMOVE_ALL is true, override configuration and enable all items
    if [[ "${REMOVE_ALL}" == "true" ]]; then
        print_status "🤖 REMOVE_ALL=true: Enabling ALL removal items in existing configuration..."
        if enable_all_removals "${REMOVAL_CONFIG_FILE}"; then
            print_success "✅ All removal items enabled automatically"
        else
            print_error "❌ Failed to enable all removal items"
            exit 1
        fi
    fi
    
    # Show what will be removed based on configuration
    print_status "📋 Analyzing removal configuration..."
    show_removal_plan "${REMOVAL_CONFIG_FILE}"
    
    # Check if anything is actually enabled for removal
    if ! has_any_removals_enabled "${REMOVAL_CONFIG_FILE}"; then
        print_warning "⚠️ No items are enabled for removal in your configuration."
        echo -e "${CYAN}Edit the configuration file and set items to 'enabled': true${NC}"
        echo -e "${CYAN}Configuration file: ${REMOVAL_CONFIG_FILE}${NC}"
        exit 0
    fi
    
    echo
    print_warning "⚠️ THE FOLLOWING WILL BE PERMANENTLY REMOVED:"
    show_enabled_removals "${REMOVAL_CONFIG_FILE}"
    echo
    
    # Final confirmation - check REMOVE_ALL flag
    if [[ "${REMOVE_ALL}" == "true" ]]; then
        echo -e "${YELLOW}🤖 REMOVE_ALL=true: Skipping final confirmation and proceeding with removal...${NC}"
        echo -e "${RED}🚀 EXECUTING REMOVAL PLAN AUTOMATICALLY${NC}"
        echo
    else
        echo -e "${RED}Are you absolutely sure you want to proceed with the configured removal plan?${NC}"
        echo -e "${YELLOW}Type 'EXECUTE REMOVAL PLAN' to confirm (case sensitive):${NC}"
        read -r confirmation
        
        if [[ "${confirmation}" != "EXECUTE REMOVAL PLAN" ]]; then
            print_status "❌ Removal cancelled by user"
            echo -e "${GREEN}Your Death Star remains operational! 🌟${NC}"
            echo -e "${CYAN}Edit configuration: ${REMOVAL_CONFIG_FILE}${NC}"
            exit 0
        fi
    fi
    
    echo
    print_status "🚀 Executing Death Star Pi removal plan..."
    
    if [[ "${PI5_DETECTED}" == "true" ]]; then
        print_status "🎯 Raspberry Pi 5 detected"
    fi
    
    # Detect installed services for removal logic
    detect_installed_services_quiet
    
    # Check Docker availability
    if ! command -v docker >/dev/null 2>&1; then
        print_warning "⚠️ Docker not found. Will only remove directories."
        elif ! docker ps >/dev/null 2>&1; then
        print_warning "⚠️ Cannot access Docker. Will only remove directories."
    fi
    
    # Execute removal plan based on configuration
    execute_removal_plan "${REMOVAL_CONFIG_FILE}"
    # Success is not reported over a boot image that cannot unlock
    # shellcheck disable=SC2310  # it says why
    ds_unlock_update_verify || exit 1
    
    # Success message
    echo
    if [[ ${#REMOVAL_INCOMPLETE[@]} -eq 0 ]]; then
        print_success "🎉 Death Star Pi Removal Plan Executed!"
    else
        print_warning "⚠️ Death Star Pi removal plan ran, but the removal is incomplete"
    fi
    echo
    echo -e "${BLUE}════════════════════════════════════════════════════════════════${NC}"
    if [[ ${#REMOVAL_INCOMPLETE[@]} -eq 0 ]]; then
        echo -e "${BLUE}                  💀 REMOVAL PLAN COMPLETED 💀                  ${NC}"
    else
        echo -e "${BLUE}                  ⚠️  REMOVAL INCOMPLETE  ⚠️                   ${NC}"
    fi
    echo -e "${BLUE}════════════════════════════════════════════════════════════════${NC}"
    echo
    
    # Show what was actually removed
    show_removal_summary "${REMOVAL_CONFIG_FILE}"
    
    # Handle reboot if configured
    if is_removal_enabled "${REMOVAL_CONFIG_FILE}" ".system_reboot"; then
        echo -e "${BLUE}🔄 System Reboot Configured${NC}"
        print_status "🔄 Rebooting system in 5 seconds (as configured)..."
        print_status "Press Ctrl+C to cancel..."
        sleep 5
        safe_reboot
    else
        # Ask about reboot if hostname or docker group was changed
        local reboot_recommended=false
        if is_removal_enabled "${REMOVAL_CONFIG_FILE}" ".system_modifications.hostname" ||
        is_removal_enabled "${REMOVAL_CONFIG_FILE}" ".system_modifications.docker_group"; then
            reboot_recommended=true
        fi
        
        if [[ "${reboot_recommended}" == "true" ]]; then
            echo -e "${BLUE}🔄 Reboot Recommendation${NC}"
            echo -e "${YELLOW}A reboot is recommended for hostname and group membership changes.${NC}"
            echo
            
            while true; do
                read -p "Would you like to reboot now? (Y/n): " -n 1 -r
                echo
                if [[ ${REPLY} =~ ^[Yy]$ ]] || [[ -z ${REPLY} ]]; then
                    print_status "🔄 Rebooting system in 5 seconds..."
                    print_status "Press Ctrl+C to cancel..."
                    sleep 5
                    safe_reboot
                    break
                    elif [[ ${REPLY} =~ ^[Nn]$ ]]; then
                    print_status "ℹ️  Reboot skipped. Remember to reboot later for complete effect."
                    break
                else
                    print_error "Please enter Y or N"
                fi
            done
        fi
    fi
    
    echo
    # End performance monitoring
    log_performance_end "remove_total"
    
    # Clean up the removal configuration file so it's regenerated fresh next time
    echo
    print_status "🧹 Cleaning up removal configuration file..."
    if [[ -f "${REMOVAL_CONFIG_FILE}" ]]; then
        rm -f "${REMOVAL_CONFIG_FILE}"
        print_success "✅ Removal configuration file deleted: ${REMOVAL_CONFIG_FILE}"
        print_status "💡 Configuration will be regenerated fresh on next run"
    else
        print_status "ℹ️  Configuration file not found (already cleaned up)"
    fi
    
    # Automation must be able to tell that part of the removal is still to be done
    if [[ ${#REMOVAL_INCOMPLETE[@]} -gt 0 ]]; then
        echo -e "${YELLOW}⚠️  Death Star Pi removal is INCOMPLETE: not everything selected was removed or restored.${NC}"
        print_incomplete
        echo -e "${YELLOW}Fix what is listed, then run ./remove.sh again and select those items again.${NC}"
        exit 1
    fi
    echo -e "${GREEN}Death Star Pi removal plan executed successfully! ⭐${NC}"
    echo -e "${GREEN}Configuration file cleaned up - will be regenerated fresh next time. 🌟${NC}"
}

# Run main function
main "$@"
