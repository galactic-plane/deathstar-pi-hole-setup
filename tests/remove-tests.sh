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
cp "${T_PI}/lib/boot_unlock.sh" "${T_PI}/lib/stack_hardening.sh" "${RM}/lib/"

# pi_layout <encrypted|plain>: a Pi with setup's settings in cmdline.txt and config.txt, and setup's backups of
# both from before it
pi_layout() {
    rm -rf "${PI}" "${FAKE_STATE}"
    unlock_layout "${PI}" "${FAKE_STATE}"
    echo 'console=tty1 root=/dev/mapper/cryptroot rootwait cgroup_memory=1 cgroup_enable=memory' >"${BOOT}/cmdline.txt"
    printf 'auto_initramfs=1\ngpu_mem=16\n' >"${BOOT}/config.txt"
    echo 'root=PARTUUID=0a1b2c3d-02 rootwait' >"${BOOT}/cmdline.txt.backup.20251201"
    echo 'gpu_mem=64' >"${BOOT}/config.txt.backup.20251201"
    if [[ "$1" == "plain" ]]; then
        rm -f "${PI}/etc/crypttab"
        printf 'PARTUUID=0a1b2c3d-02 / ext4 defaults 0 1\n' >"${PI}/etc/fstab"
        echo /dev/nvme0n1p2 >"${FAKE_STATE}/findmnt.source"
        echo "/dev/nvme0n1p2 part" >"${FAKE_STATE}/lsblk.tree"
    fi
}

# full_removal: a plan with every item enabled, executed. The backups are found wherever the code looks for them.
# CLOBBER makes the edit of cmdline.txt destroy it
full_removal() {
    local home="${T_TMP}/rm-home"
    rm -rf "${home}"
    mkdir -p "${home}/pi-hole" "${home}/internet-monitoring" "${home}/internet-pi" "${home}/.ansible"
    : >"${home}/pi-hole/docker-compose.yml"
    : >"${CALLS}"
    (
        cd "${T_TMP}/rm-cwd" || exit 1
        export HOME="${home}" DS_CONFIG_DIR="${home}" DS_INTERNET_PI_DIR="${home}/internet-pi" DS_STATE_FILE="${home}/state"
        export DS_BOOT_DIR="${BOOT}" DS_UNLOCK_ROOT="${PI}"
        # shellcheck disable=SC1091
        source "${RM}/remove.sh"
        sudo() {
            echo "sudo $*" >>"${CALLS}"
            if [[ -n "${CLOBBER:-}" && "$1" == "sed" && "${*: -1}" == "${BOOT}/cmdline.txt" ]]; then
                : >"${BOOT}/cmdline.txt"
            elif [[ "$1" == @(cp|rm|sed) && "${*: -1}" == "${PI}/"* ]]; then
                "$@"
            fi
        }
        docker() { echo "docker $*" >>"${CALLS}"; }
        systemctl() { echo "systemctl $*" >>"${CALLS}"; }
        crontab() { echo "no crontab for user" >&2; return 1; }
        pip3() { echo "pip3 $*" >>"${CALLS}"; }
        dpkg() { printf 'ii  %s  1.0  arm64  test\n' vim unzip net-tools dnsutils htop iotop rpi-connect-lite; }
        groups() { echo "user sudo docker"; }
        hostname() { echo "deathstar-core"; }
        sleep() { :; }
        ansible() { :; }
        compgen() {
            [[ "$*" != *".txt.backup."* ]] || return 0
            builtin compgen "$@"
        }
        find() {
            case "$*" in
                *"cmdline.txt.backup."*) echo "1000 ${BOOT}/cmdline.txt.backup.20251201" ;;
                *"config.txt.backup."*) echo "1000 ${BOOT}/config.txt.backup.20251201" ;;
                *) command find "$@" ;;
            esac
        }
        PI5_DETECTED=true REMOVE_ALL=true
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
t_ok "with every item of the plan enabled" jq -e '[.. | objects | select(has("enabled")) | .enabled] | all' "${T_TMP}/plan.json"
t_eq "no item of the plan names the encryption layer" \
    "$(jq -c '.removal_tree' "${T_TMP}/plan.json" | grep -ciE 'luks|crypt|initramfs|dropbear|pi-backup|eeprom')" 0
t_has "and the plan says it is never touched" "$(jq -r '.instructions[]' "${T_TMP}/plan.json")" "Disk encryption is never touched"
t_not "setup's old cmdline.txt and config.txt are not put back" grep -qE '^sudo cp [^ ]*\.backup\.' "${CALLS}"
t_eq "only setup's settings leave cmdline.txt" "$(<"${BOOT}/cmdline.txt")" "console=tty1 root=/dev/mapper/cryptroot rootwait"
t_eq "and config.txt" "$(<"${BOOT}/config.txt")" "auto_initramfs=1"
t_ok "with a copy of each from before" grep -q 'cgroup_memory=1' "${BOOT}/cmdline.txt.pre-remove"
t_not "no autoremove" grep -q 'autoremove' "${CALLS}"
t_ok "the named packages are still removed" grep -q '^sudo apt remove -y vim' "${CALLS}"
t_not "nothing run reaches the encryption layer" \
    grep -qE 'cryptsetup|crypttab|initramfs|dropbear|tailscale|pi-backup|rpi-eeprom|userdel|deluser' "${CALLS}"
t_has "the summary says what was left" "$(<"${T_TMP}/removal.out")" "The disk encryption is left as it is"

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
t_finish
