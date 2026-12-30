#!/bin/bash
#===============================================================================
# File: remove-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the parts of remove.sh that changed: read_setup_fact (the
#              facts setup.sh recorded in its state file), restore_rpi_connect,
#              which puts Raspberry Pi Connect back the way it was before setup
#              ran (and does nothing at all when setup never touched it), and
#              remove_suricata_cron_jobs, which takes the two cron jobs that
#              setup/update added out of the crontab together with the
#              directory they run from, and nothing else.
#
#              remove.sh runs main unconditionally, so it is never sourced: each
#              function is cut out of the file with sed and run against mocks of
#              sudo, dpkg, systemctl and crontab.
#
# Usage: ./tests/remove-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# The variables belong to the functions cut out of remove.sh and the mocks are called by them,
# never directly; the command substitutions in the assertions are compared, never checked.
# shellcheck disable=SC2034,SC2154,SC2312,SC2317

T_NAME="remove"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/unlock.sh"

REMOVE="${T_PI}/remove.sh"
cut_fn() {
    sed -n "/^$1() {/,/^}/p" "${REMOVE}"
}

export HOME="${T_TMP}/home"
mkdir -p "${HOME}"
export DS_STATE_FILE="${T_TMP}/state"
PKGS="${T_TMP}/pkgs"
CALLS="${T_TMP}/calls"
OUT="${T_TMP}/out"

print_status() { echo "S: $*" >>"${OUT}"; }
print_success() { echo "OK: $*" >>"${OUT}"; }
print_warning() { echo "W: $*" >>"${OUT}"; }
sudo() {
    echo "sudo $*" >>"${CALLS}"
    return 0
}
dpkg() {
    local pkg
    while read -r pkg; do
        printf 'ii  %s  1.0  arm64  test package\n' "${pkg}"
    done <"${PKGS}"
}
systemctl() { return 0; }

# shellcheck disable=SC1090
source <(cut_fn read_setup_fact)
# shellcheck disable=SC1090
source <(cut_fn restore_rpi_connect)
# shellcheck disable=SC1090
source <(cut_fn remove_suricata_cron_jobs)
# shellcheck disable=SC1090
source <(cut_fn remove_monitoring_stack)
# shellcheck disable=SC1090
source <(cut_fn remove_image_scan_cron_jobs)
# What a removal records as unfinished
REMOVAL_INCOMPLETE=()
for fn in mark_incomplete category_incomplete print_incomplete project_leftovers remove_cleanup_file; do
    # shellcheck disable=SC1090
    source <(cut_fn "${fn}")
done
# The writers of the two cron jobs: the removal is tested on exactly what setup.sh and update.sh install
# shellcheck disable=SC1091
source "${T_PI}/lib/system_hardening.sh"

CONFIG_DIR="${HOME}"
MONITORING_PROJECT="internet-monitoring"
SECURITY_SERVICES_TEXT="the security services"
LEFT_IN_PLACE_TEXT="the things that stay"
MON="${CONFIG_DIR}/${MONITORING_PROJECT}"
CRON="${T_TMP}/crontab"
CRON_CALLS="${T_TMP}/cron-calls"
export DS_BACKUP_DIR="${T_TMP}/backups"

# A crontab that is a file; the marker files make it unreadable or unwritable
crontab() {
    echo "crontab $*" >>"${CRON_CALLS}"
    case "$1" in
        -l)
            if [[ -e "${T_TMP}/crontab.readfail" ]]; then
                echo "crontab: you (user) are not allowed to use this program" >&2
                return 1
            fi
            if [[ ! -f "${CRON}" ]]; then
                echo "no crontab for user" >&2
                return 1
            fi
            cat "${CRON}"
            ;;
        -r)
            rm -f "${CRON}"
            ;;
        -)
            if [[ -e "${T_TMP}/crontab.writefail" ]]; then
                return 1
            fi
            cat >"${CRON}"
            ;;
        *)
            return 2
            ;;
    esac
}

cron_reset() {
    : >"${OUT}"
    : >"${CRON_CALLS}"
    rm -rf "${CRON}" "${T_TMP}/crontab.readfail" "${T_TMP}/crontab.writefail" "${DS_BACKUP_DIR}"
}

# Whether the crontab was written (replaced or removed), not just read
cron_written() {
    grep -qE '^crontab (-|-r)$' "${CRON_CALLS}"
}

reset() {
    : >"${CALLS}"
    : >"${OUT}"
    : >"${PKGS}"
    rm -f "${DS_STATE_FILE}"
}

called() {
    grep -q -- "$1" "${CALLS}"
}

#===============================================================================
t_section "read_setup_fact"
#===============================================================================
reset
t_eq "a missing file gives the default" "$(read_setup_fact K dflt)" dflt
printf 'START\nK=one\nOTHER=2\nK=two\n' >"${DS_STATE_FILE}"
t_eq "the last value wins" "$(read_setup_fact K dflt)" two
t_eq "another key" "$(read_setup_fact OTHER dflt)" 2
t_eq "a missing key gives the default" "$(read_setup_fact NOPE dflt)" dflt
printf 'START\nEMPTY=\n' >"${DS_STATE_FILE}"
t_eq "an empty value gives the default" "$(read_setup_fact EMPTY dflt)" dflt
printf 'START\nKEY_X=a=b\n' >"${DS_STATE_FILE}"
t_eq "a value that holds an equals sign" "$(read_setup_fact KEY_X dflt)" "a=b"
printf 'START\nRPI_CONNECT_OPT_IN_EXTRA=true\n' >"${DS_STATE_FILE}"
t_eq "a longer key is not a match" "$(read_setup_fact RPI_CONNECT_OPT_IN dflt)" dflt

#===============================================================================
t_section "opted out: there is nothing to restore"
#===============================================================================
reset
printf 'HARDENING\nRPI_CONNECT_ORIGINALLY_INSTALLED=true\nRPI_CONNECT_LITE_ORIGINALLY_INSTALLED=false\nRPI_CONNECT_OPT_IN=false\n' >"${DS_STATE_FILE}"
echo "rpi-connect-lite" >"${PKGS}"
restore_rpi_connect
t_not "no sudo call at all" test -s "${CALLS}"
t_has "it says it changed nothing" "$(<"${OUT}")" "Setup did not change Raspberry Pi Connect"

t_section "opted in, nothing was there before: lite is removed"
reset
printf 'HARDENING\nRPI_CONNECT_ORIGINALLY_INSTALLED=false\nRPI_CONNECT_LITE_ORIGINALLY_INSTALLED=false\nRPI_CONNECT_OPT_IN=true\n' >"${DS_STATE_FILE}"
echo "rpi-connect-lite" >"${PKGS}"
restore_rpi_connect
t_ok "lite is removed" called 'apt remove -y rpi-connect-lite'
t_not "the full package is not installed" called 'apt install'

t_section "opted in, the full package was there before: it is restored"
reset
printf 'HARDENING\nRPI_CONNECT_ORIGINALLY_INSTALLED=true\nRPI_CONNECT_LITE_ORIGINALLY_INSTALLED=false\nRPI_CONNECT_OPT_IN=true\n' >"${DS_STATE_FILE}"
echo "rpi-connect-lite" >"${PKGS}"
restore_rpi_connect
t_ok "lite is removed" called 'apt remove -y rpi-connect-lite'
t_ok "the full package is installed again" called 'apt install -y rpi-connect$'

t_section "opted in, lite was there before: it stays"
reset
printf 'HARDENING\nRPI_CONNECT_ORIGINALLY_INSTALLED=false\nRPI_CONNECT_LITE_ORIGINALLY_INSTALLED=true\nRPI_CONNECT_OPT_IN=true\n' >"${DS_STATE_FILE}"
echo "rpi-connect-lite" >"${PKGS}"
restore_rpi_connect
t_not "lite is not removed" called 'apt remove'
t_has "it says it stays" "$(<"${OUT}")" "leaving it in place"

t_section "an old state file (no opt-in fact) keeps the old behaviour"
reset
printf 'HARDENING\n' >"${DS_STATE_FILE}"
echo "rpi-connect-lite" >"${PKGS}"
restore_rpi_connect
t_ok "lite is removed as before" called 'apt remove -y rpi-connect-lite'
reset
echo "rpi-connect-lite" >"${PKGS}"
restore_rpi_connect
t_ok "with no state file, lite is removed as before" called 'apt remove -y rpi-connect-lite'

#===============================================================================
t_section "the Suricata cron jobs go with the directory they run from"
#===============================================================================
cron_reset
{ echo '17 3 * * * /usr/bin/something'; _dsy_suricata_cron_rules "${MON}"; echo '@reboot /home/x/start.sh'; _dsy_suricata_cron_rotation "${MON}"; } >"${CRON}"
cp "${CRON}" "${T_TMP}/cron.before"
remove_suricata_cron_jobs "${MON}"
t_eq "only the user's own lines are left" "$(<"${CRON}")" $'17 3 * * * /usr/bin/something\n@reboot /home/x/start.sh'
t_ok "the crontab is saved first, as it was" cmp -s "${T_TMP}/cron.before" "${DS_BACKUP_DIR}"/crontab.*
t_has "the removal is reported" "$(<"${OUT}")" "Removed the 2 Suricata cron job(s)"

cron_reset
{ _dsy_suricata_cron_rules "${MON}"; _dsy_suricata_cron_rotation "${MON}"; } >"${CRON}"
remove_suricata_cron_jobs "${MON}"
t_not "a crontab that held nothing else is removed" test -e "${CRON}"
t_ok "with crontab -r, not an empty file" grep -q '^crontab -r$' "${CRON_CALLS}"

cron_reset
{ _dsy_suricata_cron_rules "${MON}" | sed '2s/^0 4 /15 3 /'; } >"${CRON}"
remove_suricata_cron_jobs "${MON}"
t_not "a job whose schedule the user changed is still removed" test -e "${CRON}"

t_section "the Suricata cron jobs: what is not setup's is not touched"
cron_reset
printf '%s\n' "0 4 * * * ${HOME}/netscan/update-rules.sh" "30 4 * * * ${HOME}/netscan/rotate-suricata-logs.sh >/dev/null" >"${CRON}"
cp "${CRON}" "${T_TMP}/cron.before"
remove_suricata_cron_jobs "${MON}"
t_ok "the user's own Suricata jobs (the live Pi's ~/netscan ones) stay" cmp -s "${T_TMP}/cron.before" "${CRON}"
t_not "and the crontab is not even written" cron_written
t_eq "and nothing is said" "$(<"${OUT}")" ""

cron_reset
{ echo '0 1 * * * /opt/x'; _dsy_suricata_cron_rules "${MON}" | sed -n 1p; echo '0 4 * * * /opt/my-own/update.sh'; } >"${CRON}"
cp "${CRON}" "${T_TMP}/cron.before"
remove_suricata_cron_jobs "${MON}"
t_ok "a marker over a job that does not run from the directory changes nothing" cmp -s "${T_TMP}/cron.before" "${CRON}"
t_not "and nothing is written" cron_written

cron_reset
{ echo '0 1 * * * /opt/x'; _dsy_suricata_cron_rotation "${MON}" | sed -n 1p; } >"${CRON}"
cp "${CRON}" "${T_TMP}/cron.before"
remove_suricata_cron_jobs "${MON}"
t_ok "a marker with no job after it (the last line) changes nothing" cmp -s "${T_TMP}/cron.before" "${CRON}"
t_not "and nothing is written" cron_written

cron_reset
{ _dsy_suricata_cron_rules "${MON}-old"; } >"${CRON}"
cp "${CRON}" "${T_TMP}/cron.before"
remove_suricata_cron_jobs "${MON}"
t_ok "internet-monitoring-old is not internet-monitoring" cmp -s "${T_TMP}/cron.before" "${CRON}"
t_has "but it is reported, as it names the project" "$(<"${OUT}")" "1 other cron job(s) mention internet-monitoring"

cron_reset
{ _dsy_suricata_cron_rotation "${MON}"; echo "5 5 * * * cd ~/internet-monitoring && docker compose pull"; } >"${CRON}"
remove_suricata_cron_jobs "${MON}"
t_eq "a job of the user's that names the project stays" "$(<"${CRON}")" "5 5 * * * cd ~/internet-monitoring && docker compose pull"
t_has "and is reported" "$(<"${OUT}")" "1 other cron job(s) mention internet-monitoring"

t_section "the Suricata cron jobs: a crontab that cannot be read or written is never replaced"
cron_reset
remove_suricata_cron_jobs "${MON}"
t_not "no crontab at all: nothing is written" cron_written
t_eq "and nothing is said" "$(<"${OUT}")" ""

cron_reset
_dsy_suricata_cron_rules "${MON}" >"${CRON}"
cp "${CRON}" "${T_TMP}/cron.before"
: >"${T_TMP}/crontab.readfail"
remove_suricata_cron_jobs "${MON}"
t_ok "an unreadable crontab is left as it was" cmp -s "${T_TMP}/cron.before" "${CRON}"
t_not "and is not written" cron_written
t_has "the user is told" "$(<"${OUT}")" "Could not read your crontab"
t_has "and how to go on" "$(<"${OUT}")" "crontab -e"

cron_reset
{ echo '1 1 * * * mine'; _dsy_suricata_cron_rules "${MON}"; } >"${CRON}"
cp "${CRON}" "${T_TMP}/cron.before"
: >"${T_TMP}/crontab.writefail"
remove_suricata_cron_jobs "${MON}"
t_ok "a crontab that refuses the write stays as it was" cmp -s "${T_TMP}/cron.before" "${CRON}"
t_ok "the copy was made before the write was tried" cmp -s "${T_TMP}/cron.before" "${DS_BACKUP_DIR}"/crontab.*
t_has "the failure is reported" "$(<"${OUT}")" "Could not remove the Suricata cron jobs"
t_lacks "with no success claimed" "$(<"${OUT}")" "Removed the"

# A PATH with no crontab in it is the point of this check
# shellcheck disable=SC2123
t_eq "no crontab command at all: nothing to do" "$(unset -f crontab; PATH="${T_TMP}/nobin"; remove_suricata_cron_jobs "${MON}"; echo "rc=$?")" "rc=0"

t_section "the Suricata cron jobs: removed only when the directory really is gone"
docker() { return 1; }
remove_service() {
    if [[ "${RS_REMOVES}" == "yes" ]]; then
        rm -rf "$1"
    fi
    return 0
}
cron_reset
mkdir -p "${MON}"
{ _dsy_suricata_cron_rules "${MON}"; _dsy_suricata_cron_rotation "${MON}"; } >"${CRON}"
cp "${CRON}" "${T_TMP}/cron.before"
RS_REMOVES=no
remove_monitoring_stack >/dev/null 2>&1
t_ok "a directory that could not be removed keeps its jobs" cmp -s "${T_TMP}/cron.before" "${CRON}"
RS_REMOVES=yes
remove_monitoring_stack >/dev/null 2>&1
t_not "once the directory is gone the jobs go" test -e "${CRON}"
t_not "the directory is gone" test -e "${MON}"

mkdir -p "${MON}/unbound"
echo "klutchell/unbound:latest" >"${MON}/unbound/replaced-image"
DS_UNBOUND_REPLACED_IMAGE=""
remove_monitoring_stack >/dev/null 2>&1
t_eq "the replaced Unbound image stays known to the Docker cleanup after the directory is gone" \
    "${DS_UNBOUND_REPLACED_IMAGE}" "klutchell/unbound:latest"

#===============================================================================
t_section "the summary says that the hardening stays in place"
#===============================================================================
# The text itself is read from remove.sh, so what is checked is what the script prints
# shellcheck disable=SC1090
source <(grep '^HARDENING_STAYS_TEXT' "${REMOVE}")
CYAN="" GREEN="" YELLOW="" NC=""
MONITORING_REMOVAL_RESULT=""
is_removal_enabled() { return 1; }
has_service_removals() { return 1; }
has_infrastructure_removals() { return 1; }
has_system_modification_removals() { return 1; }
# shellcheck disable=SC1090
source <(cut_fn print_hardening_note)
# shellcheck disable=SC1090
source <(cut_fn show_removal_summary)
t_has "the text names what stays" "${HARDENING_STAYS_TEXT}" "the firewall (UFW) rules, fail2ban"
SUMMARY="$(show_removal_summary "${T_TMP}/none.json" 2>&1)"
t_has "the summary says it stays in place" "${SUMMARY}" "System hardening stays in place:"
t_has "and names the firewall" "${SUMMARY}" "the firewall (UFW) rules"
t_has "and that remove.sh does not undo it" "${SUMMARY}" "remove.sh does not undo any of it"
t_eq "it is said once" "$(grep -c 'hardening stays in place' <<<"${SUMMARY}")" 1
is_removal_enabled() { return 0; }
has_service_removals() { return 0; }
has_infrastructure_removals() { return 0; }
has_system_modification_removals() { return 0; }
pihole_uses_unbound() { return 1; }
SUMMARY="$(show_removal_summary "${T_TMP}/none.json" 2>&1)"
t_eq "and once when everything was removed" "$(grep -c 'hardening stays in place' <<<"${SUMMARY}")" 1

# Refusing root must happen before the Rich installer can install packages.
# shellcheck disable=SC2016  # the pattern matches ${EUID} literally
ROOT_GUARD_LINE="$(grep -n '^if \[\[ ${EUID} -eq 0 \]\]; then$' "${REMOVE}" | cut -d: -f1)"
RICH_INSTALL_LINE="$(grep -n '^ensure_rich_available$' "${REMOVE}" | cut -d: -f1)"
t_ok "the root refusal precedes the Rich installer" test "${ROOT_GUARD_LINE}" -lt "${RICH_INSTALL_LINE}"

if ! command -v jq >/dev/null 2>&1; then
    t_skip "the removal-plan and full-removal checks" "jq is required to generate and inspect the removal plan"
    t_finish
    exit $?
fi

#===============================================================================
t_section "the confirmation list matches the actions the plan will run"
#===============================================================================
CYAN="" RED="" GREEN="" YELLOW="" NC=""
SECURITY_SERVICES_TEXT="security services"
LEFT_IN_PLACE_TEXT="Bridge and Fing agent"
# shellcheck disable=SC1090
source <(cut_fn is_removal_enabled)
# shellcheck disable=SC1090
source <(cut_fn service_removal_enabled)
# shellcheck disable=SC1090
source <(cut_fn show_enabled_removals)
pihole_uses_unbound() { return 1; }
PLAN="${T_TMP}/confirmation-plan.json"
jq -n '{
    removal_tree: {
        services: {enabled: true, children: {
            pi_hole: {enabled: false},
            internet_monitoring: {enabled: false},
            shelly_monitoring: {enabled: false},
            starlink_monitoring: {enabled: false},
            airgradient_monitoring: {enabled: false}
        }},
        infrastructure: {enabled: true, children: {
            docker: {enabled: false, children: {
                cleanup_resources: {enabled: false},
                remove_completely: {enabled: false}
            }},
            ansible: {enabled: false},
            internet_pi_repo: {enabled: false}
        }},
        system_modifications: {enabled: true, children: {
            hostname: {enabled: false},
            rpi_connect: {enabled: false},
            pi5_optimizations: {enabled: false},
            padd: {enabled: false},
            docker_group: {enabled: false}
        }},
        system_packages: {enabled: false},
        cleanup_files: {enabled: true},
        system_reboot: {enabled: false}
    }
}' >"${PLAN}"
REMOVAL_LIST="$(show_enabled_removals "${PLAN}")"
t_has "the whole services category names Pi-hole" "${REMOVAL_LIST}" "Pi-hole (DNS filtering will stop)"
t_has "the whole services category names monitoring" "${REMOVAL_LIST}" "Internet Monitoring"
t_has "the whole infrastructure category names Docker cleanup" "${REMOVAL_LIST}" "Docker cleanup"
t_has "the whole infrastructure category names Ansible" "${REMOVAL_LIST}" "Ansible"
t_has "the whole infrastructure category names internet-pi" "${REMOVAL_LIST}" "Internet-pi repository"
t_not "the infrastructure category does not claim Docker is removed completely" grep -q "Docker complete removal" <<<"${REMOVAL_LIST}"
t_has "the whole system category names its actions" "${REMOVAL_LIST}" "Hostname restoration"
t_has "cleanup explains compose and env preservation" "${REMOVAL_LIST}" "only for stacks selected for removal"

jq '.removal_tree.infrastructure.enabled = false
    | .removal_tree.infrastructure.children.docker.enabled = true
    | .removal_tree.system_modifications.enabled = false
    | .removal_tree.system_modifications.children.rpi_connect.enabled = true' "${PLAN}" >"${PLAN}.tmp"
mv "${PLAN}.tmp" "${PLAN}"
REMOVAL_LIST="$(show_enabled_removals "${PLAN}")"
t_has "a Docker parent with no selected child is explicit" "${REMOVAL_LIST}" "No action: enable a Docker child"
jq '.removal_tree.infrastructure.children.docker.children.cleanup_resources.enabled = true
    | .removal_tree.infrastructure.children.docker.children.remove_completely.enabled = true' "${PLAN}" >"${PLAN}.tmp"
DOCKER_LIST="$(show_enabled_removals "${PLAN}.tmp")"
t_has "cleanup says what it keeps" "${DOCKER_LIST}" \
    "the Fing agent, rollback images and declared local-build images are left in place"
t_has "complete removal says local-build copies go too" "${DOCKER_LIST}" \
    "every image, rollback and local-build copies included"
t_has "RPi Connect alone is explicit as a no-op" "${REMOVAL_LIST}" "RPi Connect alone does not trigger"
t_not "the no-op is not presented as an action" grep -q "RPi Connect console configuration" <<<"${REMOVAL_LIST}"

#===============================================================================
t_section "with everything selected, removal never touches the encryption layer"
#===============================================================================
# The whole script, with the installer, logging and configuration loading replaced by stubs and without its last
# line (main). Commands that change anything only log; sudo acts on files of the fake Pi alone
export FAKE_STATE="${T_TMP}/fake"
t_fake_commands "${UNLOCK_FAKES[@]}"
RM="${T_TMP}/rm"
PI="${T_TMP}/pi"
BOOT="${PI}/boot/firmware"
mkdir -p "${RM}/lib" "${T_TMP}/rm-cwd"
sed '/^main "\$@"$/d' "${REMOVE}" >"${RM}/remove.sh"
echo 'ensure_rich_available() { :; }' >"${RM}/lib/rich_installer.sh"
printf '%s() { :; }\n' log_init log_cleanup log_performance_start log_performance_end >"${RM}/lib/log_handler.sh"
echo 'load_deathstar_config() { :; }' >"${RM}/lib/config_loader.sh"
cp "${T_PI}/lib/boot_unlock.sh" "${T_PI}/lib/stack_hardening.sh" "${T_PI}/lib/security_stack.sh" \
    "${T_PI}/lib/stack_versions.sh" "${RM}/lib/"

# pi_layout <encrypted|plain>: a Pi with setup's settings in cmdline.txt and config.txt, and setup's backups of
# both from before it
pi_layout() {
    rm -rf "${PI}" "${FAKE_STATE}"
    unlock_layout "${PI}" "${FAKE_STATE}"
    echo 'console=tty1 root=/dev/mapper/cryptroot rootwait cgroup_memory=1 cgroup_enable=memory' >"${BOOT}/cmdline.txt"
    printf 'auto_initramfs=1\ngpu_mem=16\n' >"${BOOT}/config.txt"
    echo 'root=/dev/example-root rootwait' >"${BOOT}/cmdline.txt.backup.20251201"
    echo 'gpu_mem=64' >"${BOOT}/config.txt.backup.20251201"
    if [[ "$1" == "plain" ]]; then
        rm -f "${PI}/etc/crypttab"
        printf '/dev/example-root / ext4 defaults 0 1\n' >"${PI}/etc/fstab"
        echo /dev/nvme0n1p2 >"${FAKE_STATE}/findmnt.source"
        echo "/dev/nvme0n1p2 part" >"${FAKE_STATE}/lsblk.tree"
    fi
}

# full_removal: a plan with every item enabled, executed. The backups are found wherever the code looks for them.
# CLOBBER makes the edit of cmdline.txt destroy it; FAIL_SUDO is a pattern of sudo commands that fail;
# PARTIAL_TEE is one for the tee calls that write all but their last line and then fail;
# REAL_BOOT_SEARCH searches the fake boot partition instead of listing the backups of pi_layout.
# LEFT_CONTAINERS_OF and LEFT_VOLUMES_OF name a compose project that keeps one; DOCKER_DOWN makes Docker
# unreachable; DOCKER_FAIL is a pattern of docker commands that fail; CRON_UNREADABLE makes crontab -l fail;
# KEEP_PATH is a pattern of paths rm cannot remove; NO_ANSIBLE and NO_MONITORING leave them out;
# DPKG_EXTRA names one more installed package; STATE_IN_HOME puts setup's state file where cleanup removes it.
# ROLLBACK, LOCAL and UNUSED put a rollback image, the declared local builds and an ordinary unused registry image
# in Docker (the first two bring the unused one along); FING_RUNNING=absent means there is no Fing container
full_removal() {
    local home="${T_TMP}/rm-home"
    rm -rf "${home}"
    mkdir -p "${home}/pi-hole" "${home}/internet-monitoring" "${home}/internet-pi" "${home}/.ansible"
    : >"${home}/pi-hole/docker-compose.yml"
    [[ -z "${NO_MONITORING:-}" ]] || rmdir "${home}/internet-monitoring"
    : >"${CALLS}"
    (
        cd "${T_TMP}/rm-cwd" || exit 1
        export HOME="${home}" DS_CONFIG_DIR="${home}" DS_INTERNET_PI_DIR="${home}/internet-pi" DS_STATE_FILE="${home}/state"
        export DS_BOOT_DIR="${BOOT}" DS_UNLOCK_ROOT="${PI}" DS_ANSIBLE_LINK_DIR="${PI}/usr/local/bin"
        [[ -z "${STATE_IN_HOME:-}" ]] || export DS_STATE_FILE="${home}/.deathstar_setup_state"
        if [[ -n "${PREV_TARGET-multi-user.target}" ]]; then
            printf 'PI5_PREV_TARGET=%s\n' "${PREV_TARGET-multi-user.target}" >"${DS_STATE_FILE}"
        fi
        # shellcheck disable=SC1091
        source "${RM}/remove.sh"
        sudo() {
            echo "sudo $*" >>"${CALLS}"
            # shellcheck disable=SC2053  # FAIL_SUDO is a pattern
            if [[ -n "${FAIL_SUDO:-}" && "$*" == ${FAIL_SUDO} ]]; then
                return 1
            fi
            # shellcheck disable=SC2053  # PARTIAL_TEE is a pattern
            if [[ -n "${PARTIAL_TEE:-}" && "$1" == "tee" && "$*" == ${PARTIAL_TEE} ]]; then
                if [[ "$2" == "-a" ]]; then
                    sed '$d' >>"${*: -1}"
                else
                    sed '$d' >"${*: -1}"
                fi
                return 1
            fi
            if [[ -n "${CLOBBER:-}" && "$1" == "sed" && "${*: -1}" == "${BOOT}/cmdline.txt" ]]; then
                : >"${BOOT}/cmdline.txt"
            elif [[ "$1" == @(cp|rm|sed|tee|grep|cat|mktemp|mv) && "${*: -1}" == "${PI}/"* ]] ||
                [[ "$1" == "find" && "$2" == "${PI}/"* ]]; then
                "$@"
            fi
        }
        # "<id> <ref>" of each image
        fake_images() {
            [[ -z "${ROLLBACK:-}" ]] || echo "sha-r jasonish/suricata:8.0.9-rollback"
            [[ -z "${LOCAL:-}" ]] || printf '%s\n' \
                "sha-s deathstar/speedtest-exporter:2.1.2-local3" \
                "sha-k deathstar/speedtest-exporter-candidate:2.1.2-local4" \
                "sha-m deathstar/nmap:7.993-alpine3.25.1-patched" \
                "sha-t ntopng-arm64:7.1" \
                "sha-f fing-agent-patched:candidate-1" \
                "sha-g fing-agent-patched:candidate-2"
            [[ -z "${ROLLBACK:-}${LOCAL:-}${UNUSED:-}" ]] || echo "sha-p pihole/pihole:2024.01.0"
        }
        docker() {
            local ref
            echo "docker $*" >>"${CALLS}"
            if [[ -n "${DOCKER_DOWN:-}" && ( "$1" == "ps" || "$1" == "volume" ) ]]; then
                return 1
            fi
            # shellcheck disable=SC2053  # DOCKER_FAIL is a pattern
            if [[ -n "${DOCKER_FAIL:-}" && "$*" == ${DOCKER_FAIL} ]]; then
                return 1
            fi
            case "$*" in
                "ps -a --filter label=com.docker.compose.project=${LEFT_CONTAINERS_OF:-none} "*) echo "leftover-1" ;;
                "volume ls -q --filter label=com.docker.compose.project=${LEFT_VOLUMES_OF:-none}") echo "leftover_data" ;;
                "inspect --format {{.State.Running}} FingAgent")
                    [[ "${FING_RUNNING:-}" != "absent" ]] || return 1
                    echo "${FING_RUNNING:-}" ;;
                "images --format {{.Repository}}:{{.Tag}}") fake_images | awk '{ print $2 }' ;;
                "images --no-trunc --format {{.ID}} {{.Repository}}:{{.Tag}}") fake_images ;;
                "image inspect --format {{.Id}} "*)
                    for ref in "${@:5}"; do
                        fake_images | awk -v ref="${ref}" '$2 == ref { print $1 }'
                    done ;;
                *) ;;
            esac
        }
        rm() {
            # shellcheck disable=SC2053  # KEEP_PATH is a pattern
            if [[ -n "${KEEP_PATH:-}" && "${*: -1}" == ${KEEP_PATH} ]]; then
                return 1
            fi
            command rm "$@"
        }
        systemctl() { echo "systemctl $*" >>"${CALLS}"; }
        crontab() {
            if [[ -n "${CRON_UNREADABLE:-}" ]]; then
                echo "crontab: you (user) are not allowed to use this program" >&2
            else
                echo "no crontab for user" >&2
            fi
            return 1
        }
        pip3() {
            echo "pip3 $*" >>"${CALLS}"
            case "$1" in
                uninstall) [[ -z "${PIP_REFUSES:-}" ]] ;;
                show) [[ -n "${PIP_HAS_ANSIBLE:-}" ]] ;;
                *) ;;
            esac
        }
        dpkg() {
            printf 'ii  %s  1.0  arm64  test\n' vim unzip net-tools dnsutils htop iotop rpi-connect-lite
            [[ -z "${DPKG_EXTRA:-}" ]] || printf 'ii  %s  1.0  arm64  test\n' "${DPKG_EXTRA}"
        }
        groups() { echo "user sudo docker"; }
        hostname() { echo "deathstar-core"; }
        sleep() { :; }
        ansible() { :; }
        [[ -z "${NO_ANSIBLE:-}" ]] || unset -f ansible
        compgen() {
            [[ -n "${REAL_BOOT_SEARCH:-}" || "$*" != *".txt.backup."* ]] || return 0
            builtin compgen "$@"
        }
        find() {
            if [[ -n "${REAL_BOOT_SEARCH:-}" ]]; then
                command find "$@"
                return
            fi
            case "$*" in
                *"cmdline.txt.backup."*)
                    echo "1000 ${BOOT}/cmdline.txt.backup.20251201"
                    if [[ "${MULTI_BACKUPS:-}" == "1" ]]; then
                        echo "2000 ${BOOT}/cmdline.txt.backup.20260101"
                    fi
                    ;;
                *"config.txt.backup."*)
                    echo "1000 ${BOOT}/config.txt.backup.20251201"
                    if [[ "${MULTI_BACKUPS:-}" == "1" ]]; then
                        echo "2000 ${BOOT}/config.txt.backup.20260101"
                    fi
                    ;;
                *) command find "$@" ;;
            esac
        }
        PI5_DETECTED=true REMOVE_ALL=true
        if [[ -n "${RUN_MAIN:-}" ]]; then
            generate_removal_config "${REMOVAL_CONFIG_FILE}"
            main
            exit
        fi
        generate_removal_config "${T_TMP}/plan.json"
        PIHOLE_INSTALLED=true MONITORING_INSTALLED=true SHELLY_INSTALLED=true STARLINK_INSTALLED=true
        AIRGRADIENT_INSTALLED=true INTERNET_PI_INSTALLED=true
        execute_removal_plan "${T_TMP}/plan.json"
        show_removal_summary "${T_TMP}/plan.json"
    ) >"${T_TMP}/removal.out" 2>&1
    REMOVAL_RC=$?
}
CLOBBER=""

pi_layout encrypted
full_removal
t_eq "the removal runs to the end" "${REMOVAL_RC}" 0
if command -v jq >/dev/null 2>&1; then
    t_ok "with every item of the plan enabled" jq -e '[.. | objects | select(has("enabled")) | .enabled] | all' "${T_TMP}/plan.json"
    t_eq "no item of the plan names the encryption layer" \
        "$(jq -c '.removal_tree' "${T_TMP}/plan.json" | grep -ciE 'luks|crypt|initramfs|dropbear|pi-backup|eeprom')" 0
    t_has "and the plan says it is never touched" "$(jq -r '.instructions[]' "${T_TMP}/plan.json")" "Disk encryption is never touched"
    t_has "the plan explains the Docker parent exception" "$(jq -r '.instructions[]' "${T_TMP}/plan.json")" "infrastructure category includes Docker cleanup, but not Docker's complete removal"
    t_has "the cleanup item says what it keeps" \
        "$(jq -r '.. | .cleanup_resources? // empty | .description' "${T_TMP}/plan.json")" \
        "the Fing agent, rollback images and declared local-build images are left in place"
else
    t_skip "the jq plan assertions" "jq is missing"
fi
t_not "setup's old cmdline.txt and config.txt are not put back" grep -qE '^sudo cp [^ ]*\.backup\.' "${CALLS}"
t_eq "only setup's settings leave cmdline.txt" "$(<"${BOOT}/cmdline.txt")" "console=tty1 root=/dev/mapper/cryptroot rootwait"
t_eq "and config.txt" "$(<"${BOOT}/config.txt")" "auto_initramfs=1"
t_ok "with a copy of each from before" grep -q 'cgroup_memory=1' "${BOOT}/cmdline.txt.pre-remove"
t_not "no autoremove" grep -q 'autoremove' "${CALLS}"
t_ok "the named packages are still removed" grep -q '^sudo apt remove -y vim' "${CALLS}"
t_not "nothing run reaches the encryption layer" \
    grep -qE 'cryptsetup|crypttab|initramfs|dropbear|tailscale|pi-backup|rpi-eeprom|userdel|deluser' "${CALLS}"
t_has "the summary says what was left" "$(<"${T_TMP}/removal.out")" "The disk encryption is left as it is"
t_ok "the original boot target is restored rather than forcing graphical" grep -q '^sudo systemctl set-default multi-user.target$' "${CALLS}"

pi_layout plain
echo 'root=reset-root' >"${BOOT}/cmdline.txt.backup.20260101"
echo 'gpu_mem=32' >"${BOOT}/config.txt.backup.20260101"
MULTI_BACKUPS=1 full_removal
unset MULTI_BACKUPS
t_eq "the pre-setup cmdline backup is restored" "$(<"${BOOT}/cmdline.txt")" "root=/dev/example-root rootwait"
t_ok "the backup from a later reset is preserved" test -f "${BOOT}/cmdline.txt.backup.20260101"
t_ok "the original cmdline backup is removed only after it was restored" test ! -f "${BOOT}/cmdline.txt.backup.20251201"
t_eq "the pre-setup config backup is restored" "$(<"${BOOT}/config.txt")" "gpu_mem=64"
t_ok "the later config backup is preserved" test -f "${BOOT}/config.txt.backup.20260101"

PREV_TARGET="" full_removal
unset PREV_TARGET
t_not "unknown previous boot target is never forced to graphical" grep -q 'set-default graphical.target' "${CALLS}"

# A selected stack loses its files; a kept stack's compose definition and credentials survive.
CONFIG_DIR="${T_TMP}/cleanup-config"
HOME="${T_TMP}/cleanup-home"
INTERNET_PI_DIR="${T_TMP}/cleanup-internet-pi"
DS_REPO_BASE="${T_TMP}/cleanup-repo"
REMOVAL_CONFIG_FILE="${T_TMP}/cleanup-plan.json"
mkdir -p "${HOME}" "${INTERNET_PI_DIR}" "${DS_REPO_BASE}"
for stack in pi-hole internet-monitoring shelly-plug-prometheus starlink-exporter airgradient-prometheus; do
    mkdir -p "${CONFIG_DIR}/${stack}"
    : >"${CONFIG_DIR}/${stack}/docker-compose.yml"
    : >"${CONFIG_DIR}/${stack}/.env"
done
service_removal_enabled() { [[ "$2" == "pi_hole" || "$2" == "starlink_monitoring" ]]; }
# shellcheck disable=SC1090
source <(cut_fn perform_final_cleanup)
perform_final_cleanup >/dev/null 2>&1
for stack in pi-hole starlink-exporter; do
    t_not "${stack} compose removed" test -e "${CONFIG_DIR}/${stack}/docker-compose.yml"
    t_not "${stack} credentials removed" test -e "${CONFIG_DIR}/${stack}/.env"
done
for stack in internet-monitoring shelly-plug-prometheus airgradient-prometheus; do
    t_ok "${stack} compose survives" test -f "${CONFIG_DIR}/${stack}/docker-compose.yml"
    t_ok "${stack} credentials survive" test -f "${CONFIG_DIR}/${stack}/.env"
done

pi_layout encrypted
CLOBBER=yes
full_removal
CLOBBER=""
t_ok "a cmdline.txt that lost root= is put back" grep -q 'root=/dev/mapper/cryptroot' "${BOOT}/cmdline.txt"

pi_layout plain
full_removal
t_ok "unencrypted: setup's backups are restored as before" \
    grep -qE '^sudo cp [^ ]*/cmdline.txt.backup.20251201 [^ ]*/cmdline.txt$' "${CALLS}"
t_ok "and autoremove runs as before" grep -q '^sudo apt-get autoremove -y' "${CALLS}"
t_ok "after Ansible too" grep -q '^sudo apt autoremove -y' "${CALLS}"
t_lacks "with nothing said about encryption" "$(<"${T_TMP}/removal.out")" "disk encryption is left"

#===============================================================================
t_section "a later removal never restores a copy made after setup"
#===============================================================================
# reset_generations: the pre-setup copies, and two from later --reset runs, made after setup had tuned the files
reset_generations() {
    local gen
    pi_layout plain
    for gen in 20260101 20260201; do
        cp "${BOOT}/cmdline.txt" "${BOOT}/cmdline.txt.backup.${gen}"
        cp "${BOOT}/config.txt" "${BOOT}/config.txt.backup.${gen}"
    done
    for gen in 20251201 20260101 20260201; do
        touch -d "${gen}" "${BOOT}/cmdline.txt.backup.${gen}" "${BOOT}/config.txt.backup.${gen}"
    done
}

reset_generations
REAL_BOOT_SEARCH=1 full_removal
t_eq "the first removal restores the pre-setup cmdline.txt" "$(<"${BOOT}/cmdline.txt")" "root=/dev/example-root rootwait"
t_eq "and config.txt" "$(<"${BOOT}/config.txt")" "gpu_mem=64"
REAL_BOOT_SEARCH=1 full_removal
t_eq "the second removal does not put setup's cgroup flags back" "$(<"${BOOT}/cmdline.txt")" "root=/dev/example-root rootwait"
t_eq "or its gpu_mem" "$(<"${BOOT}/config.txt")" "gpu_mem=64"
t_ok "the later copies are still kept" test -f "${BOOT}/cmdline.txt.backup.20260101" -a -f "${BOOT}/config.txt.backup.20260201"

# A fresh setup later makes new copies before tuning; those are restored, the old ones stay used up
echo 'dtoverlay=disable-bt' >>"${BOOT}/config.txt"
cp "${BOOT}/cmdline.txt" "${BOOT}/cmdline.txt.backup.20260301"
cp "${BOOT}/config.txt" "${BOOT}/config.txt.backup.20260301"
sed -i 's/$/ cgroup_memory=1 cgroup_enable=memory/' "${BOOT}/cmdline.txt"
echo 'gpu_mem=16' >"${BOOT}/config.txt"
REAL_BOOT_SEARCH=1 full_removal
t_eq "after a new setup its own config.txt copy is restored" "$(<"${BOOT}/config.txt")" $'gpu_mem=64\ndtoverlay=disable-bt'
t_eq "and its cmdline.txt copy" "$(<"${BOOT}/cmdline.txt")" "root=/dev/example-root rootwait"

reset_generations
FAIL_SUDO='cp *.backup.20251201 *' REAL_BOOT_SEARCH=1 full_removal
REAL_BOOT_SEARCH=1 full_removal
t_eq "a failed restore uses nothing up: the next removal restores cmdline.txt" "$(<"${BOOT}/cmdline.txt")" "root=/dev/example-root rootwait"
t_eq "and config.txt" "$(<"${BOOT}/config.txt")" "gpu_mem=64"

reset_generations
FAIL_SUDO='tee *.restored-backups*' REAL_BOOT_SEARCH=1 full_removal
t_ok "when the used copies cannot be recorded, the pre-setup one is kept" test -f "${BOOT}/cmdline.txt.backup.20251201"
REAL_BOOT_SEARCH=1 full_removal
t_eq "so the next removal restores it, not a later one" "$(<"${BOOT}/cmdline.txt")" "root=/dev/example-root rootwait"

# The owner had the same settings before setup: what the first removal puts back is theirs
reset_generations
echo 'root=/dev/example-root rootwait cgroup_memory=1 cgroup_enable=memory' >"${BOOT}/cmdline.txt.backup.20251201"
echo 'gpu_mem=16' >"${BOOT}/config.txt.backup.20251201"
touch -d 20251201 "${BOOT}/cmdline.txt.backup.20251201" "${BOOT}/config.txt.backup.20251201"
REAL_BOOT_SEARCH=1 full_removal
REAL_BOOT_SEARCH=1 full_removal
t_eq "a second removal keeps the owner's own cgroup flags" "$(<"${BOOT}/cmdline.txt")" \
    "root=/dev/example-root rootwait cgroup_memory=1 cgroup_enable=memory"
t_eq "and their own gpu_mem" "$(<"${BOOT}/config.txt")" "gpu_mem=16"

# update_tuning: update.sh's Pi 5 check, answering yes, on the fake boot partition; sudo writes nowhere else
update_tuning() {
    (
        PI5_DETECTED=true
        print_error() { echo "E: $*" >>"${OUT}"; }
        sudo() {
            # shellcheck disable=SC2053  # FAIL_SUDO is a pattern
            if [[ -n "${FAIL_SUDO:-}" && "$*" == ${FAIL_SUDO} ]]; then
                return 1
            fi
            if [[ "${*: -1}" == "${BOOT}/"* ]]; then
                "$@"
            fi
        }
        # shellcheck disable=SC1090
        source <(sed -n '/^verify_pi5_optimizations() {/,/^}/p' "${T_PI}/update.sh" |
            sed "s#/boot/firmware/#${BOOT}/#g; s#/boot/cmdline\.txt#${BOOT}/cmdline.txt#g")
        verify_pi5_optimizations <<<y
    ) >>"${OUT}" 2>&1
}

# update.sh tunes the same files, so it copies each one first, as setup does
reset_generations
REAL_BOOT_SEARCH=1 full_removal
update_tuning
t_eq "control: update.sh tunes the restored files again" "$(cat "${BOOT}/cmdline.txt" "${BOOT}/config.txt")" \
    $'root=/dev/example-root rootwait cgroup_memory=1 cgroup_enable=memory\ngpu_mem=64\ngpu_mem=16'
REAL_BOOT_SEARCH=1 full_removal
t_eq "the next removal puts cmdline.txt back" "$(<"${BOOT}/cmdline.txt")" "root=/dev/example-root rootwait"
t_eq "and config.txt" "$(<"${BOOT}/config.txt")" "gpu_mem=64"

reset_generations
REAL_BOOT_SEARCH=1 full_removal
FAIL_SUDO='cp *' update_tuning
t_eq "update.sh changes no boot file it could not copy first" "$(cat "${BOOT}/cmdline.txt" "${BOOT}/config.txt")" \
    $'root=/dev/example-root rootwait\ngpu_mem=64'

# A removal from before the root was encrypted says nothing about what setup tuned since
pi_layout encrypted
touch "${BOOT}/cmdline.txt.restored-backups" "${BOOT}/config.txt.restored-backups"
full_removal
t_eq "an encrypted root still loses setup's cgroup flags" "$(<"${BOOT}/cmdline.txt")" "console=tty1 root=/dev/mapper/cryptroot rootwait"
t_eq "and setup's gpu_mem" "$(<"${BOOT}/config.txt")" "auto_initramfs=1"

#===============================================================================
t_section "a list of used copies that cannot be read restores nothing"
#===============================================================================
# retired: a removal has run, so the two copies that hold setup's tuning are listed; owner: what is in the files now
retired() {
    reset_generations
    REAL_BOOT_SEARCH=1 full_removal
    echo 'root=/dev/example-root rootwait owner=1' >"${BOOT}/cmdline.txt"
    echo 'gpu_mem=128' >"${BOOT}/config.txt"
    cp "${BOOT}/cmdline.txt.restored-backups" "${T_TMP}/list.before"
}

# nothing_restored <what was wrong>
nothing_restored() {
    t_not "$1: no copy is restored" grep -qE '^sudo cp [^ ]*\.backup\.' "${CALLS}"
    t_eq "$1: cmdline.txt is left as it is" "$(<"${BOOT}/cmdline.txt")" "root=/dev/example-root rootwait owner=1"
    t_eq "$1: and config.txt" "$(<"${BOOT}/config.txt")" "gpu_mem=128"
    t_has "$1: the user is told why" "$(<"${T_TMP}/removal.out")" "Could not read cmdline.txt.restored-backups"
    t_lacks "$1: nothing claims the optimizations are gone" "$(<"${T_TMP}/removal.out")" "Pi 5 optimizations removed"
    t_ok "$1: the list is as it was" cmp -s "${T_TMP}/list.before" "${BOOT}/cmdline.txt.restored-backups"
}

for failing in '@(grep|cat) *.restored-backups' 'find *.restored-backups'; do
    retired
    FAIL_SUDO="${failing}" REAL_BOOT_SEARCH=1 full_removal
    nothing_restored "sudo ${failing%% *} fails"
done

retired
chmod 000 "${BOOT}/cmdline.txt.restored-backups" "${BOOT}/config.txt.restored-backups"
if [[ -r "${BOOT}/cmdline.txt.restored-backups" ]]; then
    t_skip "the unreadable-list checks" "this user can read a mode 000 file"
else
    REAL_BOOT_SEARCH=1 full_removal
    chmod 644 "${BOOT}/cmdline.txt.restored-backups" "${BOOT}/config.txt.restored-backups"
    nothing_restored "an unreadable list"
fi

reset_generations
: >"${BOOT}/cmdline.txt.restored-backups"
cp "${BOOT}/cmdline.txt" "${T_TMP}/cmdline.before"
FAIL_SUDO='cat *cmdline.txt.restored-backups' REAL_BOOT_SEARCH=1 full_removal
t_ok "only that file is held back: cmdline.txt is untouched" cmp -s "${T_TMP}/cmdline.before" "${BOOT}/cmdline.txt"
t_eq "and config.txt is still restored" "$(<"${BOOT}/config.txt")" "gpu_mem=64"

#===============================================================================
t_section "the exit status says whether a list of used copies could not be read"
#===============================================================================
if command -v jq >/dev/null 2>&1; then
    for name in cmdline.txt config.txt; do
        retired
        RUN_MAIN=1 FAIL_SUDO="cat *${name}.restored-backups" REAL_BOOT_SEARCH=1 full_removal
        t_eq "unreadable ${name} list: the script exits 1" "${REMOVAL_RC}" 1
        t_not "unreadable ${name} list: no copy is restored" grep -qE '^sudo cp [^ ]*\.backup\.' "${CALLS}"
        t_has "unreadable ${name} list: with the same message" "$(<"${T_TMP}/removal.out")" \
            "Pi 5 removal is incomplete: fix the list of used copies named above"
        t_not "unreadable ${name} list: the plan is still cleaned up" test -e "${T_TMP}/rm-home/deathstar_removal_config.json"
    done
    retired
    RUN_MAIN=1 REAL_BOOT_SEARCH=1 full_removal
    t_eq "a readable list: the script exits 0" "${REMOVAL_RC}" 0
    t_has "after running to its end" "$(<"${T_TMP}/removal.out")" "Configuration file cleaned up"
    reset_generations
    RUN_MAIN=1 REAL_BOOT_SEARCH=1 full_removal
    t_eq "a first removal, with no list yet: exit 0" "${REMOVAL_RC}" 0
    t_eq "and the copy is restored" "$(<"${BOOT}/config.txt")" "gpu_mem=64"
else
    t_skip "the exit status of an incomplete removal" "jq is missing"
fi

#===============================================================================
t_section "the list of used copies is replaced whole or not at all"
#===============================================================================
# unchanged_after_failure <what failed> <pre-setup generation>: the original is still the one a removal restores
unchanged_after_failure() {
    t_ok "$1: the pre-setup copy is kept" test -f "${BOOT}/cmdline.txt.backup.$2" -a -f "${BOOT}/config.txt.backup.$2"
    t_eq "$1: no staged file is left behind" "$(command find "${BOOT}" -name '*.restored-backups.*')" ""
    echo 'tuned' >"${BOOT}/cmdline.txt"
    echo 'tuned' >"${BOOT}/config.txt"
    REAL_BOOT_SEARCH=1 full_removal
    t_eq "$1: the next removal restores the pre-setup cmdline.txt" "$(<"${BOOT}/cmdline.txt")" "root=/dev/example-root rootwait"
    t_eq "$1: and config.txt" "$(<"${BOOT}/config.txt")" "gpu_mem=64"
}

reset_generations
PARTIAL_TEE='*.restored-backups*' REAL_BOOT_SEARCH=1 full_removal
t_not "a write that stops part way creates no list" test -e "${BOOT}/cmdline.txt.restored-backups"
unchanged_after_failure "partial write" 20251201

# A list from an earlier removal, then a new setup's copy and a later tuned one
for failing in partial 'mktemp *.restored-backups.*' 'sync *.restored-backups.*' 'mv *.restored-backups'; do
    reset_generations
    REAL_BOOT_SEARCH=1 full_removal
    for gen in 20260301 20260401; do
        cp "${BOOT}/cmdline.txt" "${BOOT}/cmdline.txt.backup.${gen}"
        cp "${BOOT}/config.txt" "${BOOT}/config.txt.backup.${gen}"
        touch -d "${gen}" "${BOOT}/cmdline.txt.backup.${gen}" "${BOOT}/config.txt.backup.${gen}"
    done
    echo 'gpu_mem=16' >"${BOOT}/config.txt.backup.20260401"
    touch -d 20260401 "${BOOT}/config.txt.backup.20260401"
    cp "${BOOT}/cmdline.txt.restored-backups" "${T_TMP}/list.before"
    if [[ "${failing}" == "partial" ]]; then
        PARTIAL_TEE='*.restored-backups*' REAL_BOOT_SEARCH=1 full_removal
    else
        FAIL_SUDO="${failing}" REAL_BOOT_SEARCH=1 full_removal
    fi
    t_ok "${failing%% *}: the existing list is as it was" cmp -s "${T_TMP}/list.before" "${BOOT}/cmdline.txt.restored-backups"
    unchanged_after_failure "${failing%% *}" 20260301
done

reset_generations
REAL_BOOT_SEARCH=1 full_removal
cp "${BOOT}/cmdline.txt" "${BOOT}/cmdline.txt.backup.20260301"
REAL_BOOT_SEARCH=1 full_removal
t_eq "a replaced list keeps the earlier names and adds the new one" \
    "$(sort -u "${BOOT}/cmdline.txt.restored-backups")" \
    "$(printf 'cmdline.txt.backup.%s\n' 20251201 20260101 20260201 20260301)"

#===============================================================================
t_section "exit 0 only when everything selected was removed or restored"
#===============================================================================
# incomplete <what> <line the output must have>: the last full_removal (RUN_MAIN) says so and exits 1
incomplete() {
    local out
    out="$(<"${T_TMP}/removal.out")"
    t_eq "$1: the script exits 1" "${REMOVAL_RC}" 1
    t_has "$1: it says what is left" "${out}" "$2"
    t_has "$1: the last message says it is incomplete" "${out}" "Death Star Pi removal is INCOMPLETE"
    t_lacks "$1: it does not claim success" "${out}" "executed successfully"
}

pi_layout plain
RUN_MAIN=1 STATE_IN_HOME=1 full_removal
t_eq "a complete removal exits 0" "${REMOVAL_RC}" 0
t_has "and says so" "$(<"${T_TMP}/removal.out")" "removal plan executed successfully"
t_not "and removes the setup state file" test -e "${T_TMP}/rm-home/.deathstar_setup_state"

pi_layout plain
RUN_MAIN=1 LEFT_CONTAINERS_OF=pi-hole full_removal
incomplete "a Pi-hole container left" "Pi-hole: containers leftover-1 still there"

pi_layout plain
RUN_MAIN=1 STATE_IN_HOME=1 LEFT_CONTAINERS_OF=pi-hole full_removal
t_ok "leftovers found at the end keep the state file for the next run" test -f "${T_TMP}/rm-home/.deathstar_setup_state"

pi_layout plain
RUN_MAIN=1 STATE_IN_HOME=1 KEEP_PATH='*/pi-hole/.env' full_removal
incomplete "a failure in the final cleanup itself" "Leftover configuration in"
t_ok "keeps the state file too" test -f "${T_TMP}/rm-home/.deathstar_setup_state"

pi_layout plain
RUN_MAIN=1 LEFT_VOLUMES_OF=starlink-exporter full_removal
incomplete "a volume of a stack with no directory left" "Starlink Monitoring: volumes leftover_data still there"

pi_layout plain
RUN_MAIN=1 LEFT_CONTAINERS_OF=internet-monitoring full_removal
incomplete "a monitoring container left" "Internet Monitoring: containers leftover-1 still there"
t_has "the summary names it too" "$(<"${T_TMP}/removal.out")" "These monitoring containers are still there: leftover-1"

pi_layout plain
RUN_MAIN=1 DOCKER_DOWN=1 full_removal
incomplete "Docker unreachable" "Pi-hole: Docker is not reachable"

pi_layout plain
RUN_MAIN=1 KEEP_PATH='*/pi-hole' full_removal
incomplete "a service directory that stays" "rm-home/pi-hole is still there"

pi_layout plain
RUN_MAIN=1 KEEP_PATH='*/internet-pi' full_removal
incomplete "internet-pi that stays" "Internet-pi repository:"

pi_layout plain
RUN_MAIN=1 CRON_UNREADABLE=1 full_removal
incomplete "an unreadable crontab" "Suricata cron jobs: the crontab could not be read"

pi_layout plain
RUN_MAIN=1 CRON_UNREADABLE=1 NO_MONITORING=1 full_removal
incomplete "cron jobs of an earlier run, directory already gone" "Suricata cron jobs: the crontab could not be read"

pi_layout plain
RUN_MAIN=1 FAIL_SUDO='cp *config.txt.backup.20251201 *' full_removal
incomplete "a boot file copy that fails" "config.txt was not restored"

pi_layout plain
RUN_MAIN=1 FAIL_SUDO='tee *config.txt.restored-backups*' REAL_BOOT_SEARCH=1 full_removal
incomplete "used copies that cannot be recorded" "the used copies of config.txt could not be recorded"

pi_layout plain
RUN_MAIN=1 STATE_IN_HOME=1 FAIL_SUDO='systemctl set-default *' full_removal
incomplete "a boot target that stays" "the boot target was not restored to multi-user.target"
t_ok "the state file that holds the old target is kept" test -f "${T_TMP}/rm-home/.deathstar_setup_state"

pi_layout plain
rm -f "${BOOT}/config.txt.backup.20251201"
RUN_MAIN=1 REAL_BOOT_SEARCH=1 full_removal
incomplete "a boot file without a copy keeps setup's setting" "config.txt has no pre-setup copy and still holds gpu_mem=16"
RUN_MAIN=1 REAL_BOOT_SEARCH=1 full_removal
t_eq "the next run takes it out and exits 0" "${REMOVAL_RC}" 0
t_eq "config.txt no longer holds it" "$(<"${BOOT}/config.txt")" "auto_initramfs=1"

pi_layout encrypted
CLOBBER=yes
full_removal
CLOBBER=""
t_has "a cmdline.txt put back because it lost root= is listed as incomplete" "$(<"${T_TMP}/removal.out")" \
    "Pi 5: cmdline.txt lost its root= setting while setup's settings were taken out"

pi_layout plain
RUN_MAIN=1 FAIL_SUDO='hostnamectl *' full_removal
incomplete "a hostname that stays" "Hostname: still deathstar-core"

pi_layout plain
RUN_MAIN=1 FAIL_SUDO='sed -i s/deathstar-core/*' full_removal
incomplete "/etc/hosts that cannot be edited" "so the hostname was not changed"
t_not "the hostname is not changed, so a later run retries both" grep -q '^sudo hostnamectl' "${CALLS}"

pi_layout plain
RUN_MAIN=1 FAIL_SUDO='apt remove -y vim' full_removal
incomplete "a package that stays" "Package vim: apt could not remove it"

pi_layout plain
RUN_MAIN=1 FAIL_SUDO='apt-get purge *' full_removal
incomplete "a Docker purge that fails" "Docker: apt-get could not purge its packages"

pi_layout plain
RUN_MAIN=1 DPKG_EXTRA=docker.io full_removal
incomplete "a distribution Docker package" "Docker: a Docker package is still installed"

pi_layout plain
RUN_MAIN=1 DOCKER_FAIL='image prune *' full_removal
incomplete "a prune that fails" "Docker cleanup: a prune failed"

pi_layout plain
RUN_MAIN=1 NO_ANSIBLE=1 full_removal
incomplete "Ansible files with no ansible command" "rm-home/.ansible is still there"

# setup's links dangle once the virtual environment is gone, and then command -v finds no ansible
ansible_links() {
    local name
    mkdir -p "${PI}/usr/local/bin"
    for name in ansible ansible-playbook ansible-galaxy; do
        ln -s "${T_TMP}/no-venv/bin/${name}" "${PI}/usr/local/bin/${name}"
    done
}
links_left() { compgen -G "${PI}/usr/local/bin/ansible*" | wc -l | tr -d ' '; }

pi_layout plain
ansible_links
RUN_MAIN=1 NO_ANSIBLE=1 full_removal
t_eq "dangling Ansible links are removed with no ansible command" "$(links_left)" 0
t_lacks "and none is reported" "$(<"${T_TMP}/removal.out")" "is still there (sudo rm "

pi_layout plain
ansible_links
RUN_MAIN=1 full_removal
t_eq "with an ansible command the links go too" "$(links_left) ${REMOVAL_RC}" "0 0"

pi_layout plain
ansible_links
RUN_MAIN=1 FAIL_SUDO="rm -f ${PI}/usr/local/bin/*" full_removal
incomplete "an Ansible link that stays" "Ansible: ${PI}/usr/local/bin/ansible-playbook is still there (sudo rm"

pi_layout plain
ansible_links
RUN_MAIN=1 NO_ANSIBLE=1 FAIL_SUDO="rm -f ${PI}/usr/local/bin/*" full_removal
t_has "a dangling link that stays is reported with no ansible command" "$(<"${T_TMP}/removal.out")" \
    "Ansible: ${PI}/usr/local/bin/ansible is still there (sudo rm"

pi_layout plain
RUN_MAIN=1 FAIL_SUDO='gpasswd *' full_removal
incomplete "a docker group membership that stays" "Docker group:"

pi_layout plain
RUN_MAIN=1 FAIL_SUDO='apt remove -y rpi-connect-lite' full_removal
incomplete "Raspberry Pi Connect that stays" "rpi-connect-lite could not be removed"

pi_layout plain
RUN_MAIN=1 FAIL_SUDO='reboot' full_removal
incomplete "a reboot that fails" "Reboot: sudo reboot failed"

pi_layout plain
RUN_MAIN=1 PIP_REFUSES=1 full_removal
t_eq "pip refusing a Debian-packaged Ansible that apt then removes is no leftover" "${REMOVAL_RC}" 0
pi_layout plain
RUN_MAIN=1 PIP_HAS_ANSIBLE=1 full_removal
incomplete "a pip installation of Ansible that stays" "Ansible: a pip installation is still there"

pi_layout plain
DPKG_EXTRA=bind9-dnsutils full_removal
t_ok "dnsutils is removed by the package that provides it" grep -q '^sudo apt remove -y bind9-dnsutils$' "${CALLS}"

# A real docker on PATH: bash remembers its path, also after apt-get has removed it
DOCKER_BIN="${T_TMP}/docker-bin"
mkdir -p "${DOCKER_BIN}"
for tool in grep rm; do
    ln -sf "$(command -v "${tool}")" "${DOCKER_BIN}/${tool}"
done
printf '#!/bin/sh\nexit 0\n' >"${DOCKER_BIN}/docker"
chmod +x "${DOCKER_BIN}/docker"
(
    for fn in remove_docker_non_interactive unlock_safe_autoremove project_leftovers mark_incomplete; do
        # shellcheck disable=SC1090
        source <(cut_fn "${fn}")
    done
    unset -f docker
    PATH="${DOCKER_BIN}"
    REMOVAL_INCOMPLETE=()
    ds_unlock_is_encrypted() { return 1; }
    dpkg() { :; }
    sudo() {
        [[ "$1 $2" != "apt-get purge" ]] || rm -f "${DOCKER_BIN}/docker"
    }
    docker ps
    remove_docker_non_interactive >/dev/null 2>&1
    project_leftovers pi-hole >/dev/null
    echo "rc=$? left=${#REMOVAL_INCOMPLETE[@]}"
) >"${T_TMP}/docker-gone" 2>&1
t_eq "a removed Docker is seen as gone, not as unreachable" "$(<"${T_TMP}/docker-gone")" "rc=0 left=0"

#===============================================================================
t_section "a retry after the docker command is gone still checks Docker's leftovers"
#===============================================================================
NO_CLI_BIN="${T_TMP}/no-docker-bin"
mkdir -p "${NO_CLI_BIN}"
ln -sf "$(command -v grep)" "${NO_CLI_BIN}/grep"

# retry_docker <installed package or ""> <sudo pattern that fails or "">: prints what was left and run
retry_docker() {
    (
        for fn in remove_docker_non_interactive unlock_safe_autoremove mark_incomplete; do
            # shellcheck disable=SC1090
            source <(cut_fn "${fn}")
        done
        unset -f docker
        # shellcheck disable=SC2030  # only this subshell loses the other commands
        PATH="${NO_CLI_BIN}"
        REMOVAL_INCOMPLETE=()
        ds_unlock_is_encrypted() { return 1; }
        print_status() { :; }
        print_success() { echo "ok: $*"; }
        print_warning() { echo "warn: $*"; }
        dpkg() { [[ -z "${PKG}" ]] || printf 'ii  %s  1.0  arm64  test\n' "${PKG}"; }
        sudo() {
            echo "sudo $*"
            # shellcheck disable=SC2053  # FAIL is a pattern
            [[ -z "${FAIL}" || "$*" != ${FAIL} ]]
        }
        PKG="$1" FAIL="$2"
        remove_docker_non_interactive
        printf 'left=%s\n' "${REMOVAL_INCOMPLETE[@]}"
    ) 2>&1
}

out="$(retry_docker "" 'rm -rf /var/lib/docker')"
t_has "a directory that stays is reported" "${out}" "left=infrastructure|Docker: /var/lib/docker could not be removed"
t_lacks "and success is not claimed" "${out}" "ok: "
t_lacks "with no package installed nothing is purged" "${out}" "apt-get purge"
out="$(retry_docker "" "")"
t_has "the directories are removed" "${out}" "sudo rm -rf /var/lib/containerd"
t_has "a clean retry is complete" "${out}" "ok: "
out="$(retry_docker docker-ce "")"
t_has "a package that is still installed is purged by name" "${out}" "sudo apt-get purge -y docker-ce"
t_lacks "and only that one" "${out}" "containerd.io"

#===============================================================================
t_section "PADD in the Pi-hole container: a stopped container or a failing rm is incomplete"
#===============================================================================
FAIL_RM_BIN="${T_TMP}/fail-rm-bin"
mkdir -p "${FAIL_RM_BIN}"
printf '#!/bin/sh\nexit 1\n' >"${FAIL_RM_BIN}/rm"
printf '#!/bin/sh\nexit 0\n' >"${FAIL_RM_BIN}/ok-rm"
chmod +x "${FAIL_RM_BIN}/rm" "${FAIL_RM_BIN}/ok-rm"
PADD_HOME="${T_TMP}/padd-home"
mkdir -p "${PADD_HOME}"

# padd <running|stopped|absent> <rm fails: yes|no>. "docker exec" runs the command with a stand-in
# for rm that deletes nothing
padd() {
    (
        for fn in remove_padd mark_incomplete; do
            # shellcheck disable=SC1090
            source <(cut_fn "${fn}")
        done
        HOME="${PADD_HOME}" REMOVAL_INCOMPLETE=() STATE="$1" RM_FAILS="$2"
        print_status() { :; }
        print_success() { echo "ok: $*"; }
        print_warning() { echo "warn: $*"; }
        docker() {
            case "$1 $2" in
                "ps -q") [[ "${STATE}" != "running" ]] || echo abc123 ;;
                "ps -aq") [[ "${STATE}" == "absent" ]] || echo abc123 ;;
                "ps ") ;;
                "exec pihole")
                    shift 2
                    if [[ "${RM_FAILS}" == "yes" ]]; then
                        # shellcheck disable=SC2031  # the PATH here is the suite's own
                        PATH="${FAIL_RM_BIN}:${PATH}" "$@"
                    else
                        "$1" "$2" "rm() { \"${FAIL_RM_BIN}/ok-rm\"; }; $3"
                    fi
                    ;;
                *) return 1 ;;
            esac
        }
        remove_padd
        printf 'left=%s\n' "${REMOVAL_INCOMPLETE[@]}"
    ) 2>&1
}

out="$(padd stopped no)"
t_has "a stopped Pi-hole is reported" "${out}" "left=system|PADD: the Pi-hole container is stopped"
out="$(padd running yes)"
t_has "a failing rm in the container is reported" "${out}" "left=system|PADD: still in the Pi-hole container"
t_lacks "and not as removed" "${out}" "PADD removed"
out="$(padd running no)"
t_has "a removal that works says so" "${out}" "ok: ✅ PADD removed from Pi-hole container"
t_lacks "and leaves nothing" "${out}" "left=system"
out="$(padd absent no)"
t_lacks "no Pi-hole container, nothing left" "${out}" "left=system"

#===============================================================================
t_section "the image scan's cron jobs: only the two that setup added go"
#===============================================================================
IMG_HOME="${T_TMP}/img-home"
mkdir -p "${IMG_HOME}/image-scan/bin" "${IMG_HOME}/network-dashboard" "${IMG_HOME}/internet-monitoring"
: >"${IMG_HOME}/image-scan/image_monitor.py"
: >"${IMG_HOME}/internet-monitoring/docker-compose.yml"
install -m 755 /dev/null "${IMG_HOME}/image-scan/bin/syft"
install -m 755 /dev/null "${IMG_HOME}/image-scan/bin/grype"
# scan_removal: remove_image_scan_cron_jobs on the crontab as it is, with that home
scan_removal() {
    (
        HOME="${IMG_HOME}"
        remove_image_scan_cron_jobs
    )
}
cron_reset
echo '17 3 * * * /usr/bin/something' >"${CRON}"
(HOME="${IMG_HOME}" DS_CONFIG_DIR="${IMG_HOME}" ds_sys_image_monitor_upkeep >/dev/null 2>&1)
t_eq "setup's two jobs are there" "$(grep -c 'image_monitor' "${CRON}")" 2
echo "0 1 * * * python3 ${IMG_HOME}/image-scan/image_monitor.py manifest" >>"${CRON}"
cp "${CRON}" "${T_TMP}/cron.before"
# Setup's own backup has the same suffix: only removal's is compared below
rm -f "${DS_BACKUP_DIR}"/crontab.*-image-scan
scan_removal
t_eq "only the user's own lines are left" "$(<"${CRON}")" \
    "17 3 * * * /usr/bin/something"$'\n'"0 1 * * * python3 ${IMG_HOME}/image-scan/image_monitor.py manifest"
t_ok "the crontab is saved first" cmp -s "${T_TMP}/cron.before" "${DS_BACKUP_DIR}"/crontab.*-image-scan
t_has "and said" "$(<"${OUT}")" "Removed the 2 image scan cron job(s)"
t_ok "the scan state stays" test -f "${IMG_HOME}/image-scan/image_monitor.py"
cron_reset
echo '17 3 * * * /usr/bin/something' >"${CRON}"
scan_removal
t_not "nothing of setup's: the crontab is not written" cron_written
cron_reset
(HOME="${IMG_HOME}" DS_CONFIG_DIR="${IMG_HOME}" ds_sys_image_monitor_upkeep >/dev/null 2>&1)
cp "${CRON}" "${T_TMP}/cron.before"
: >"${T_TMP}/crontab.readfail"
REMOVAL_INCOMPLETE=()
scan_removal >/dev/null
t_ok "an unreadable crontab is left as it was" cmp -s "${T_TMP}/cron.before" "${CRON}"
t_has "and the user is told" "$(<"${OUT}")" "Could not read your crontab"

cron_reset
mkdir -p "${MON}"
RS_REMOVES=yes
(HOME="${IMG_HOME}" DS_CONFIG_DIR="${IMG_HOME}" ds_sys_image_monitor_upkeep >/dev/null 2>&1)
(
    HOME="${IMG_HOME}"
    remove_monitoring_stack >/dev/null 2>&1
)
t_not "they go with the monitoring stack" grep -q image_monitor "${CRON}"

cron_reset
cp "${T_ROOT}/bridge/versions_tab.py" "${IMG_HOME}/network-dashboard/"
(HOME="${IMG_HOME}" DS_CONFIG_DIR="${IMG_HOME}" ds_sys_image_monitor_upkeep >/dev/null 2>&1)
scan_removal
t_eq "the Bridge's Versions job stays with the Bridge" "$(grep -c 'versions_tab' "${CRON}")" 1
t_not "and the scan jobs still go" grep -q image_monitor "${CRON}"

#===============================================================================
t_section "Docker cleanup keeps the rollback images and the declared local builds"
#===============================================================================
LOCAL_BUILDS=(deathstar/speedtest-exporter:2.1.2-local3 deathstar/speedtest-exporter-candidate:2.1.2-local4
    deathstar/nmap:7.993-alpine3.25.1-patched ntopng-arm64:7.1 fing-agent-patched:candidate-1
    fing-agent-patched:candidate-2)

# Local builds only, no rollback image: the blanket prune would delete what no registry can give back
for fing in true absent false; do
    pi_layout plain
    RUN_MAIN=1 LOCAL=1 FING_RUNNING="${fing}" full_removal
    calls="$(grep '^docker ' "${CALLS}")"
    name="local builds only, Fing ${fing}"
    t_lacks "${name}: no prune of everything" "${calls}" "docker system prune"
    t_lacks "${name}: no blanket image prune" "${calls}" "docker image prune"
    for ref in "${LOCAL_BUILDS[@]}"; do
        t_lacks "${name}: ${ref} is kept" "${calls}" "docker rmi ${ref}"
    done
    t_has "${name}: an ordinary unused image is removed" "${calls}" "docker rmi pihole/pihole:2024.01.0"
    t_has "${name}: volumes are pruned" "${calls}" "docker volume prune -f"
    t_has "${name}: the build cache too" "${calls}" "docker builder prune -af"
    for step in "container prune -f" "network prune -f"; do
        if [[ "${fing}" == "false" ]]; then
            t_lacks "${name}: left alone: ${step}" "${calls}" "docker ${step}"
        else
            t_has "${name}: ${step}" "${calls}" "docker ${step}"
        fi
    done
done

# Neither: ordinary unused registry images are pruned as before
for fing in true absent; do
    pi_layout plain
    RUN_MAIN=1 UNUSED=1 FING_RUNNING="${fing}" full_removal
    calls="$(grep '^docker ' "${CALLS}")"
    t_has "nothing to keep, Fing ${fing}: the blanket prune" "${calls}" "docker system prune -af --volumes"
    t_lacks "nothing to keep, Fing ${fing}: no removal by name" "${calls}" "docker rmi"
    t_lacks "nothing to keep, Fing ${fing}: no stepwise prune" "${calls}" "docker container prune"
done

pi_layout plain
RUN_MAIN=1 ROLLBACK=1 FING_RUNNING=true full_removal
calls="$(grep '^docker ' "${CALLS}")"
t_lacks "no prune of everything" "${calls}" "docker system prune"
t_lacks "no blanket image prune" "${calls}" "docker image prune --all"
t_lacks "the rollback image is not removed" "${calls}" "docker rmi jasonish/suricata:8.0.9-rollback"
t_has "another unused image is" "${calls}" "docker rmi pihole/pihole:2024.01.0"
for step in "container prune -f" "network prune -f" "volume prune -f" "builder prune -af"; do
    t_has "the rest is cleaned: ${step}" "${calls}" "docker ${step}"
done
t_has "and it is said" "$(<"${T_TMP}/removal.out")" "Keeping the rollback and local-build image(s): jasonish/suricata:8.0.9-rollback"

pi_layout plain
RUN_MAIN=1 ROLLBACK=1 FING_RUNNING=false full_removal
calls="$(grep '^docker ' "${CALLS}")"
t_lacks "with Fing stopped, containers stay" "${calls}" "docker container prune"
t_lacks "and the rollback image too" "${calls}" "docker rmi jasonish/suricata:8.0.9-rollback"

pi_layout plain
RUN_MAIN=1 ROLLBACK=1 FING_RUNNING=true DOCKER_FAIL='rmi *' full_removal
incomplete "an unused image that stays" "Docker cleanup: a prune failed"
t_finish
