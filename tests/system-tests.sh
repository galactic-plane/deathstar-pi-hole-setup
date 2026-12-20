#!/bin/bash
#===============================================================================
# File: system-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the system hardening in lib/system_hardening.sh that
#              setup.sh applies and update.sh brings forward: the persistent
#              journal, the SSH X11 drop-in, the default Docker log limits in
#              daemon.json, ModemManager, and the diagnostic tools.
#
#              The system's own files are a tree under DS_SYS_ROOT and the
#              commands are the fakes of tests/fixtures/fake-commands.sh, so a
#              run reads and writes nothing outside a temporary directory.
#
# Usage: ./tests/system-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# T_NAME, T_TMP and T_PI belong to lib/harness.sh and DS_SYS_PROBLEMS to the library under
# test; the command substitutions in the assertions are compared, never checked
# shellcheck disable=SC2034,SC2154,SC2312

T_NAME="system"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

export FAKE_STATE="${T_TMP}/env/state"
t_fake_commands systemctl sshd journalctl apt-get dpkg-query
# shellcheck disable=SC1091
source "${T_PI}/lib/system_hardening.sh"

new_env() {
    rm -rf "${T_TMP}/env"
    export DS_SYS_ROOT="${T_TMP}/env/root" FAKE_STATE="${T_TMP}/env/state" FAKE_HOME="${T_TMP}/env/home" HOME="${T_TMP}/env/home"
    export DS_CONFIG_DIR="${T_TMP}/env/home" DS_BACKUP_DIR="${T_TMP}/env/backups"
    mkdir -p "${DS_SYS_ROOT}/etc/systemd/journald.conf.d" "${DS_SYS_ROOT}/etc/ssh/sshd_config.d" \
        "${DS_SYS_ROOT}/etc/docker" "${HOME}" "${FAKE_STATE}"
    echo 0123456789abcdef0123456789abcdef >"${DS_SYS_ROOT}/etc/machine-id"
    printf 'Include /etc/ssh/sshd_config.d/*.conf\nX11Forwarding yes\nPasswordAuthentication yes\n' >"${DS_SYS_ROOT}/etc/ssh/sshd_config"
    printf '[Journal]\nStorage=volatile\n' >"${DS_SYS_ROOT}/etc/systemd/journald.conf"
    DS_SYS_PROBLEMS=()
}

# The commands the fakes were asked to run, in order, as one line
events() {
    local text=""
    if [[ -f "${FAKE_STATE}/events" ]]; then
        text=$(tr '\n' ',' <"${FAKE_STATE}/events")
    fi
    printf '%s' "${text}"
}

calls_have() {
    grep -qF -- "$1" "${FAKE_STATE}/calls.log"
}

# json_get <file> <python expression on d>
json_get() {
    python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"
}

files_like() {
    compgen -G "$1" >/dev/null
}

#===============================================================================
t_section "persistent journal"
#===============================================================================
new_env
JD="${DS_SYS_ROOT}/etc/systemd/journald.conf.d"
# the live Pi: journald.conf says volatile, and an old setup.sh wrote clean.conf
printf '[Journal]\nSystemMaxUse=100M\nRuntimeMaxUse=50M\nMaxRetentionSec=7day\n' >"${JD}/clean.conf"
t_eq "the effective Storage before" "$(ds_sys_journal_effective Storage)" "volatile"
out="$(ds_sys_journal_apply 2>&1)"
t_eq "apply succeeds" "$?" 0
t_ok "the drop-in exists" test -f "${JD}/99-persistent.conf"
t_ok "the drop-in says Storage=persistent" grep -qx 'Storage=persistent' "${JD}/99-persistent.conf"
t_ok "the drop-in says SystemMaxUse=500M" grep -qx 'SystemMaxUse=500M' "${JD}/99-persistent.conf"
t_ok "the drop-in says MaxRetentionSec=30day" grep -qx 'MaxRetentionSec=30day' "${JD}/99-persistent.conf"
t_not "the old clean.conf (it would win over the drop-in) is retired" test -f "${JD}/clean.conf"
t_ok "the old clean.conf is kept as a backup" files_like "${JD}/clean.conf.bak.*"
t_eq "the effective Storage after" "$(ds_sys_journal_effective Storage)" "persistent"
t_eq "the effective SystemMaxUse after" "$(ds_sys_journal_effective SystemMaxUse)" "500M"
t_eq "the effective MaxRetentionSec after" "$(ds_sys_journal_effective MaxRetentionSec)" "30day"
t_eq "the journal directory is 2755" "$(stat -c %a "${DS_SYS_ROOT}/var/log/journal")" 2755
t_eq "journald is restarted, then the volatile logs are flushed" "$(events)" "restart systemd-journald,flush,"
: >"${FAKE_STATE}/events"
out="$(ds_sys_journal_apply 2>&1)"
t_eq "a second run succeeds" "$?" 0
t_eq "a second run restarts and flushes nothing" "$(events)" ""
t_has "a second run says it is already persistent" "${out}" "already persistent"

t_section "persistent journal: a clean.conf the user edited is only reported"
new_env
printf '[Journal]\nSystemMaxUse=2G\n' >"${DS_SYS_ROOT}/etc/systemd/journald.conf.d/clean.conf"
out="$(ds_sys_journal_apply 2>&1)"
t_ok "the edited clean.conf is kept" test -f "${DS_SYS_ROOT}/etc/systemd/journald.conf.d/clean.conf"
t_has "and reported" "${out}" "wins over it"

t_section "persistent journal: another file forces volatile"
new_env
printf '[Journal]\nStorage=volatile\n' >"${DS_SYS_ROOT}/etc/systemd/journald.conf.d/zz-volatile.conf"
out="$(ds_sys_journal_apply 2>&1)"
t_has "the override is reported" "${out}" "effective Storage is 'volatile'"

t_section "persistent journal: a 99-persistent.conf with other content is kept as a backup"
new_env
JD="${DS_SYS_ROOT}/etc/systemd/journald.conf.d"
printf '[Journal]\nStorage=persistent\nSystemMaxUse=2G\n' >"${JD}/99-persistent.conf"
out="$(ds_sys_journal_apply 2>&1)"
t_eq "apply succeeds" "$?" 0
t_ok "the drop-in has the shipped limit" grep -qx 'SystemMaxUse=500M' "${JD}/99-persistent.conf"
t_ok "the previous file is kept" files_like "${JD}/99-persistent.conf.bak.*"
t_ok "with its own limit" grep -qx 'SystemMaxUse=2G' "${JD}"/99-persistent.conf.bak.*
t_has "the backup is named" "${out}" "Kept your previous"
: >"${FAKE_STATE}/events"
ds_sys_journal_apply >/dev/null 2>&1
t_eq "a second run makes no further backup" "$(find "${JD}" -name '99-persistent.conf.bak.*' | wc -l | tr -d ' ')" 1

#===============================================================================
t_section "ssh: X11 forwarding off"
#===============================================================================
new_env
SSHD_DROPIN="${DS_SYS_ROOT}/etc/ssh/sshd_config.d/99-hardening.conf"
out="$(ds_sys_ssh_hardening_apply 2>&1)"
t_eq "apply succeeds" "$?" 0
t_ok "the drop-in says X11Forwarding no" grep -qx 'X11Forwarding no' "${SSHD_DROPIN}"
t_not "the drop-in does not set PasswordAuthentication" grep -qi 'PasswordAuthentication' "${SSHD_DROPIN}"
t_ok "the password setting of sshd_config is untouched" grep -qx 'PasswordAuthentication yes' "${DS_SYS_ROOT}/etc/ssh/sshd_config"
t_eq "sshd -t runs before the reload" "$(events)" "sshd -t,reload ssh,"
t_has "the result is reported" "${out}" "X11 forwarding is off"
: >"${FAKE_STATE}/events"
ds_sys_ssh_hardening_apply >/dev/null 2>&1
t_eq "a second run neither tests nor reloads" "$(events)" ""

t_section "ssh: sshd rejects the configuration"
new_env
: >"${FAKE_STATE}/sshd.reject"
out="$(ds_sys_ssh_hardening_apply 2>&1)"
t_eq "apply fails" "$?" 1
t_not "the drop-in is removed again" test -f "${DS_SYS_ROOT}/etc/ssh/sshd_config.d/99-hardening.conf"
t_not "ssh is not reloaded" grep -q reload "${FAKE_STATE}/events"
t_has "the rejection is reported" "${out}" "rejected the configuration"

t_section "ssh: an earlier drop-in wins (sshd keeps the first value)"
new_env
printf 'X11Forwarding yes\n' >"${DS_SYS_ROOT}/etc/ssh/sshd_config.d/50-cloud.conf"
out="$(ds_sys_ssh_hardening_apply 2>&1)"
t_has "the earlier file is flagged" "${out}" "sshd still has X11Forwarding yes"

t_section "ssh: no sshd_config"
new_env
rm -f "${DS_SYS_ROOT}/etc/ssh/sshd_config"
ds_sys_ssh_hardening_apply >/dev/null 2>&1
t_eq "apply succeeds" "$?" 0
t_not "no drop-in is written" test -f "${DS_SYS_ROOT}/etc/ssh/sshd_config.d/99-hardening.conf"

#===============================================================================
t_section "daemon.json: the default log limits"
#===============================================================================
new_env
DJ="${DS_SYS_ROOT}/etc/docker/daemon.json"
out="$(ds_sys_docker_defaults_merge 2>&1)"
t_eq "no file: succeeds" "$?" 0
t_ok "no file: it is created" test -f "${DJ}"
t_eq "no file: log-driver" "$(json_get "${DJ}" 'd["log-driver"]')" "json-file"
t_eq "no file: max-size" "$(json_get "${DJ}" 'd["log-opts"]["max-size"]')" "10m"
t_eq "no file: max-file" "$(json_get "${DJ}" 'd["log-opts"]["max-file"]')" "3"
t_not "docker is not restarted for it" calls_have "docker"
before="$(<"${DJ}")"
out="$(ds_sys_docker_defaults_merge 2>&1)"
t_eq "a second run leaves the file as it was" "$(<"${DJ}")" "${before}"
t_has "a second run says it is already set" "${out}" "already set"
t_not "a second run makes no backup" files_like "${DJ}.bak.*"

new_env
DJ="${DS_SYS_ROOT}/etc/docker/daemon.json"
printf '{\n  "dns": ["9.9.9.9"],\n  "log-opts": {"labels": "x"},\n  "experimental": true\n}\n' >"${DJ}"
ds_sys_docker_defaults_merge >/dev/null 2>&1
t_eq "merge: succeeds" "$?" 0
t_eq "merge keeps dns" "$(json_get "${DJ}" 'd["dns"][0]')" "9.9.9.9"
t_eq "merge keeps experimental" "$(json_get "${DJ}" 'd["experimental"]')" "True"
t_eq "merge keeps the other log option" "$(json_get "${DJ}" 'd["log-opts"]["labels"]')" "x"
t_eq "merge adds max-size" "$(json_get "${DJ}" 'd["log-opts"]["max-size"]')" "10m"
t_ok "merge makes a backup" files_like "${DJ}.bak.*"
t_ok "and the backup is the original" grep -q experimental "${DJ}".bak.*

new_env
DJ="${DS_SYS_ROOT}/etc/docker/daemon.json"
printf '{ "dns": ["9.9.9.9",\n' >"${DJ}"
original="$(<"${DJ}")"
out="$(ds_sys_docker_defaults_merge 2>&1)"
t_eq "invalid JSON: fails" "$?" 1
t_eq "invalid JSON: the file is untouched" "$(<"${DJ}")" "${original}"
t_has "invalid JSON: reported" "${out}" "not valid JSON"

new_env
DJ="${DS_SYS_ROOT}/etc/docker/daemon.json"
printf '{"log-driver": "journald", "log-opts": {"tag": "x"}}\n' >"${DJ}"
original="$(<"${DJ}")"
ds_sys_docker_defaults_merge >/dev/null 2>&1
t_eq "another log driver: succeeds" "$?" 0
t_eq "another log driver: the user's choice is respected" "$(<"${DJ}")" "${original}"

new_env
DJ="${DS_SYS_ROOT}/etc/docker/daemon.json"
printf '{"log-driver": "json-file", "log-opts": {"max-size": "50m", "max-file": "5"}}\n' >"${DJ}"
original="$(<"${DJ}")"
out="$(ds_sys_docker_defaults_merge 2>&1)"
t_eq "the user's own limits are respected" "$(<"${DJ}")" "${original}"
t_has "and noted" "${out}" "sets its own log options"

new_env
DJ="${DS_SYS_ROOT}/etc/docker/daemon.json"
printf '[1, 2]\n' >"${DJ}"
ds_sys_docker_defaults_merge >/dev/null 2>&1
t_eq "JSON that is not an object: fails" "$?" 1
t_eq "JSON that is not an object: untouched" "$(<"${DJ}")" "[1, 2]"

new_env
DJ="${DS_SYS_ROOT}/etc/docker/daemon.json"
: >"${DJ}"
ds_sys_docker_defaults_merge >/dev/null 2>&1
t_eq "an empty file: succeeds" "$?" 0
t_eq "an empty file: filled in" "$(json_get "${DJ}" 'd["log-driver"]')" "json-file"

#===============================================================================
t_section "ModemManager"
#===============================================================================
new_env
echo enabled >"${FAKE_STATE}/enabled.ModemManager.service"
echo active >"${FAKE_STATE}/active.ModemManager.service"
out="$(ds_sys_modemmanager_disable 2>&1)"
t_eq "enabled: succeeds" "$?" 0
t_has "enabled: disabled" "${out}" "Disabled ModemManager"
t_ok "enabled: stopped with it" calls_have "systemctl disable --now ModemManager.service"
: >"${FAKE_STATE}/calls.log"
out="$(ds_sys_modemmanager_disable 2>&1)"
t_has "a second run: already disabled" "${out}" "already disabled"
t_not "a second run: no disable call" calls_have "systemctl disable"

new_env
out="$(ds_sys_modemmanager_disable 2>&1)"
t_eq "not installed: succeeds" "$?" 0
t_has "not installed: said so" "${out}" "not installed"

new_env
echo disabled >"${FAKE_STATE}/enabled.ModemManager.service"
echo active >"${FAKE_STATE}/active.ModemManager.service"
out="$(ds_sys_modemmanager_disable 2>&1)"
t_has "disabled but still running: stopped" "${out}" "Disabled ModemManager"

new_env
echo enabled >"${FAKE_STATE}/enabled.ModemManager.service"
: >"${FAKE_STATE}/fail.disable"
ds_sys_modemmanager_disable >/dev/null 2>&1
t_eq "a failing disable is reported" "$?" 1

#===============================================================================
t_section "diagnostic tools"
#===============================================================================
new_env
ds_sys_diag_tools_install >/dev/null 2>&1
t_eq "all missing: succeeds" "$?" 0
for pkg in nvme-cli smartmontools raspi-utils rpi-eeprom; do
    t_ok "installs ${pkg}" grep -qx "install ${pkg}" "${FAKE_STATE}/events"
done
: >"${FAKE_STATE}/events"
ds_sys_diag_tools_install >/dev/null 2>&1
t_eq "all present: succeeds" "$?" 0
t_eq "all present: nothing is installed" "$(events)" ""

new_env
: >"${FAKE_STATE}/apt.fail.raspi-utils"
out="$(ds_sys_diag_tools_install 2>&1)"
t_eq "one package fails: reported" "$?" 1
t_has "the failed package is named" "${out}" "Could not install raspi-utils"
t_ok "the others are still installed" grep -qx 'install rpi-eeprom' "${FAKE_STATE}/events"

new_env
: >"${FAKE_STATE}/apt.fail.nvme-cli"
: >"${FAKE_STATE}/apt.heals.nvme-cli"
ds_sys_diag_tools_install >/dev/null 2>&1
t_eq "an apt update heals a stale index: succeeds" "$?" 0
t_eq "apt update ran once" "$(grep -c '^apt-update' "${FAKE_STATE}/events")" 1
t_not "and no upgrade ran" grep -q 'upgrade' "${FAKE_STATE}/calls.log"

t_finish
