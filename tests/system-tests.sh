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
# test; the command substitutions in the assertions are compared, never checked. The cp, cat and
# mv functions that make a command fail inside a subshell are called by the library, not here
# shellcheck disable=SC2034,SC2154,SC2312,SC2317

T_NAME="system"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

export FAKE_STATE="${T_TMP}/env/state"
t_fake_commands systemctl sshd journalctl apt-get dpkg-query crontab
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
t_has "the way back to the old limits names the retired clean.conf" "${out}" "sudo mv ${JD}/clean.conf.bak."
t_has "and the drop-in to remove" "${out}" "sudo rm /etc/systemd/journald.conf.d/99-persistent.conf"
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

t_section "persistent journal: a clean.conf that cannot be retired is reported"
# journald reads clean.conf after 99-persistent.conf, so its 100M / 7 day limits would win silently
new_env
JD="${DS_SYS_ROOT}/etc/systemd/journald.conf.d"
printf '[Journal]\nSystemMaxUse=100M\nRuntimeMaxUse=50M\nMaxRetentionSec=7day\n' >"${JD}/clean.conf"
(
    mv() { return 1; }
    ds_sys_journal_apply >"${T_TMP}/out" 2>&1
    echo "rc=$?" >"${T_TMP}/res"
    echo "problems=${#DS_SYS_PROBLEMS[@]}" >>"${T_TMP}/res"
)
t_ok "clean.conf is still there" test -f "${JD}/clean.conf"
t_eq "the journal step still succeeds (the drop-in was written)" "$(sed -n 's/^rc=//p' "${T_TMP}/res")" 0
t_eq "a problem is recorded" "$(sed -n 's/^problems=//p' "${T_TMP}/res")" 1
t_has "and the user is told, with the command" "$(<"${T_TMP}/out")" "Could not retire the old"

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

t_section "ssh: a drop-in that cannot be backed up is not replaced"
# Without the backup there is nothing to put back when sshd rejects the new file, and the old
# one would be deleted. cp fails here the way a full disk or a read-only directory makes it fail.
new_env
SSHD_DROPIN="${DS_SYS_ROOT}/etc/ssh/sshd_config.d/99-hardening.conf"
printf '# my own version\nX11Forwarding yes\nAllowTcpForwarding no\n' >"${SSHD_DROPIN}"
cp "${SSHD_DROPIN}" "${T_TMP}/sshd.dropin.orig"
(
    cp() { return 1; }
    ds_sys_ssh_hardening_apply >"${T_TMP}/out" 2>&1
    echo "rc=$?" >"${T_TMP}/res"
    echo "problems=${#DS_SYS_PROBLEMS[@]}" >>"${T_TMP}/res"
)
t_eq "a failed backup: apply fails" "$(sed -n 's/^rc=//p' "${T_TMP}/res")" 1
t_ok "the drop-in is exactly as it was" cmp -s "${SSHD_DROPIN}" "${T_TMP}/sshd.dropin.orig"
t_eq "sshd was not asked to test or reload anything" "$(events)" ""
t_eq "a problem is recorded" "$(sed -n 's/^problems=//p' "${T_TMP}/res")" 1
t_has "and it says why" "$(<"${T_TMP}/out")" "Could not back up the existing"
new_env
printf '# my own version\nX11Forwarding yes\nAllowTcpForwarding no\n' >"${SSHD_DROPIN}"
: >"${FAKE_STATE}/sshd.reject"
(
    cp() { return 1; }
    ds_sys_ssh_hardening_apply >/dev/null 2>&1
)
t_ok "a failed backup and a rejection: the user's drop-in is not deleted" cmp -s "${SSHD_DROPIN}" "${T_TMP}/sshd.dropin.orig"
# the same with a working backup: sshd rejects, the previous file is put back
new_env
printf '# my own version\nX11Forwarding yes\nAllowTcpForwarding no\n' >"${SSHD_DROPIN}"
: >"${FAKE_STATE}/sshd.reject"
ds_sys_ssh_hardening_apply >/dev/null 2>&1
t_eq "a rejection with a backup: apply fails" "$?" 1
t_ok "a rejection with a backup: the previous drop-in is back" cmp -s "${SSHD_DROPIN}" "${T_TMP}/sshd.dropin.orig"

t_section "ssh: a drop-in with other settings keeps them"
# PR #5 review: the drop-in was replaced whole, so the owner's own directives in it were lost
new_env
printf '# mine\nAllowUsers pi\nMatch User backup\n    PermitTTY no\n' >"${SSHD_DROPIN}"
chmod 600 "${SSHD_DROPIN}"
cp "${SSHD_DROPIN}" "${T_TMP}/sshd.dropin.orig"
out="$(ds_sys_ssh_hardening_apply 2>&1)"
t_eq "apply succeeds" "$?" 0
t_eq "X11Forwarding no comes first, ahead of the Match block" "$(grep -v '^#' "${SSHD_DROPIN}" | head -n 1)" "X11Forwarding no"
t_eq "the owner's lines follow, byte for byte" "$(tail -n 4 "${SSHD_DROPIN}")" "$(cat "${T_TMP}/sshd.dropin.orig")"
t_eq "the mode is kept" "$(stat -c %a "${SSHD_DROPIN}")" 600
t_eq "it is checked before the reload" "$(events)" "sshd -t,reload ssh,"
t_ok "the previous file is kept as a backup" files_like "${SSHD_DROPIN}.bak.*"
: >"${FAKE_STATE}/events"
ds_sys_ssh_hardening_apply >/dev/null 2>&1
t_eq "a second run changes nothing" "$(events)" ""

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

t_section "daemon.json: a file that cannot be read or backed up is left alone"
# An unreadable file is not an empty one: merged into "{}" it would be replaced by the two defaults and
# lose every other setting (dns, data-root, mirrors). The read fails once, the way a sudo that is
# refused for a moment does, and works afterwards.
new_env
DJ="${DS_SYS_ROOT}/etc/docker/daemon.json"
printf '{\n  "dns": ["9.9.9.9"],\n  "data-root": "/srv/docker"\n}\n' >"${DJ}"
cp "${DJ}" "${T_TMP}/daemon.orig"
(
    cat() {
        if [[ ! -e "${T_TMP}/cat.failed" ]]; then
            : >"${T_TMP}/cat.failed"
            return 1
        fi
        command cat "$@"
    }
    ds_sys_docker_defaults_merge >"${T_TMP}/out" 2>&1
    echo "rc=$?" >"${T_TMP}/res"
    echo "problems=${#DS_SYS_PROBLEMS[@]}" >>"${T_TMP}/res"
)
rm -f "${T_TMP}/cat.failed"
t_eq "a failed read: the merge fails" "$(sed -n 's/^rc=//p' "${T_TMP}/res")" 1
t_ok "a failed read: the file is exactly as it was" cmp -s "${DJ}" "${T_TMP}/daemon.orig"
t_eq "a failed read: a problem is recorded" "$(sed -n 's/^problems=//p' "${T_TMP}/res")" 1
t_has "a failed read: it says it could not read it" "$(<"${T_TMP}/out")" "Could not read"
t_not "a failed read: no backup is made of a file that was not read" files_like "${DJ}.bak.*"

new_env
DJ="${DS_SYS_ROOT}/etc/docker/daemon.json"
printf '{\n  "dns": ["9.9.9.9"],\n  "data-root": "/srv/docker"\n}\n' >"${DJ}"
cp "${DJ}" "${T_TMP}/daemon.orig"
(
    cp() { return 1; }
    ds_sys_docker_defaults_merge >"${T_TMP}/out" 2>&1
    echo "rc=$?" >"${T_TMP}/res"
    echo "problems=${#DS_SYS_PROBLEMS[@]}" >>"${T_TMP}/res"
)
t_eq "a failed backup: the merge fails" "$(sed -n 's/^rc=//p' "${T_TMP}/res")" 1
t_ok "a failed backup: the file is exactly as it was" cmp -s "${DJ}" "${T_TMP}/daemon.orig"
t_eq "a failed backup: a problem is recorded" "$(sed -n 's/^problems=//p' "${T_TMP}/res")" 1
t_has "a failed backup: it says why" "$(<"${T_TMP}/out")" "Could not back up"
ds_sys_docker_defaults_merge >/dev/null 2>&1
t_eq "and once the backup works the merge goes through" "$(json_get "${DJ}" 'd["log-opts"]["max-size"]')" "10m"
t_eq "keeping the other settings" "$(json_get "${DJ}" 'd["data-root"]')" "/srv/docker"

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
#===============================================================================
t_section "image CVE scan cron jobs: only where it is deployed, never duplicated"
#===============================================================================
# image_env: the monitoring stack, the Bridge's folder and the monitor with its tools
image_env() {
    new_env
    mkdir -p "${HOME}/internet-monitoring" "${HOME}/network-dashboard" "${HOME}/image-scan/bin"
    : >"${HOME}/internet-monitoring/docker-compose.yml"
    : >"${HOME}/image-scan/image_monitor.py"
    install -m 755 /dev/null "${HOME}/image-scan/bin/syft"
    install -m 755 /dev/null "${HOME}/image-scan/bin/grype"
}
scan_writes() {
    grep -c '^crontab -$' "${FAKE_STATE}/calls.log" 2>/dev/null || true
}
scan_upkeep() {
    ds_sys_image_monitor_upkeep >"${T_TMP}/out" 2>&1
    SCAN_RC=$?
}

image_env
scan_upkeep
t_eq "deployed: succeeds" "${SCAN_RC}" 0
t_ok "the daily job runs Monday to Saturday at 05:23" grep -qxF \
    "23 5 * * 1-6 nice -n 19 ionice -c 3 taskset -c 0-1 /usr/bin/python3 '${HOME}/image-scan/image_monitor.py' daily >>'${HOME}/image-scan/logs/monitor.log' 2>&1" \
    "${FAKE_STATE}/crontab"
t_ok "the weekly job runs Sunday at 05:43" grep -qxF \
    "43 5 * * 0 nice -n 19 ionice -c 3 taskset -c 0-1 /usr/bin/python3 '${HOME}/image-scan/image_monitor.py' weekly >>'${HOME}/image-scan/logs/monitor.log' 2>&1" \
    "${FAKE_STATE}/crontab"
t_ok "the log folder the jobs write to exists" test -d "${HOME}/image-scan/logs"
t_eq "one write" "$(scan_writes)" 1
: >"${FAKE_STATE}/calls.log"
scan_upkeep
t_eq "a second run writes nothing" "$(scan_writes)" 0

image_env
printf '%s\n' '17 3 * * * /usr/bin/something' "1 2 * * * ${HOME}/image-scan/my-wrapper.sh; python3 ${HOME}/image-scan/image_monitor.py daily" >"${FAKE_STATE}/crontab"
cp "${FAKE_STATE}/crontab" "${T_TMP}/cron.before"
scan_upkeep
t_ok "a job of the user's own that runs the monitor wins" cmp -s "${T_TMP}/cron.before" "${FAKE_STATE}/crontab"

image_env
mkdir -p "${DS_BACKUP_DIR}"
echo "before the Suricata jobs" >"${DS_BACKUP_DIR}/crontab.20260101-000000"
_dsy_stamp() { echo 20260101-000000; }
scan_upkeep
_dsy_stamp() { date +%Y%m%d-%H%M%S; }
t_eq "a crontab backup of the same second is not overwritten" \
    "$(<"${DS_BACKUP_DIR}/crontab.20260101-000000")" "before the Suricata jobs"

image_env
rm -f "${HOME}/image-scan/image_monitor.py"
scan_upkeep
t_eq "not deployed: succeeds" "${SCAN_RC}" 0
t_not "and adds no job" test -e "${FAKE_STATE}/crontab"

image_env
rm -f "${HOME}/image-scan/bin/grype"
scan_upkeep
t_not "without grype no job is added" test -e "${FAKE_STATE}/crontab"
t_has "and it says which tools are needed" "$(<"${T_TMP}/out")" "syft and grype"

image_env
rm -f "${HOME}/internet-monitoring/docker-compose.yml"
scan_upkeep
t_not "without the monitoring stack no job is added" test -e "${FAKE_STATE}/crontab"

image_env
echo '17 3 * * * /usr/bin/something' >"${FAKE_STATE}/crontab"
: >"${FAKE_STATE}/crontab.readfail"
scan_upkeep
t_eq "an unreadable crontab needs attention" "${SCAN_RC}" 1
t_eq "and is not written" "$(<"${FAKE_STATE}/crontab")" '17 3 * * * /usr/bin/something'

image_env
: >"${FAKE_STATE}/crontab.writefail"
scan_upkeep
t_eq "a crontab that cannot be written needs attention" "${SCAN_RC}" 1

#===============================================================================
t_section "the Versions cache safety net: beside the scan jobs, added once, never over the user's own"
#===============================================================================
# bridge_env: image_env with the Bridge's real Versions module deployed
bridge_env() {
    image_env
    cp "${T_ROOT}/bridge/versions_tab.py" "${HOME}/network-dashboard/"
}
versions_job() {
    printf "47 5,11,17,23 * * * flock -n '%s/versions-refresh.lock' /usr/bin/python3 '%s/versions_tab.py' --refresh-if-stale >>'%s/versions-refresh.log' 2>&1" \
        "${HOME}/network-dashboard" "${HOME}/network-dashboard" "${HOME}/network-dashboard"
}
versions_jobs() {
    grep -c 'versions_tab\.py' "${FAKE_STATE}/crontab" 2>/dev/null || true
}

bridge_env
scan_upkeep
t_eq "fresh install: succeeds" "${SCAN_RC}" 0
t_ok "the safety net runs at 05:47, 11:47, 17:47 and 23:47, under flock" \
    grep -qxF "$(versions_job)" "${FAKE_STATE}/crontab"
t_eq "with a marker naming this repo" "$(grep -B1 'versions_tab' "${FAKE_STATE}/crontab" | head -n1)" \
    "# deathstar-pi-hole-setup: Bridge Versions cache safety net (lib/system_hardening.sh)"
t_eq "beside the daily and weekly scan" "$(grep -c 'image_monitor\.py' "${FAKE_STATE}/crontab")" 2
t_eq "all three in one write" "$(scan_writes)" 1
t_has "and both are said" "$(<"${T_TMP}/out")" "Scheduled the Versions cache safety net"
: >"${FAKE_STATE}/calls.log"
scan_upkeep
t_eq "a second run writes nothing" "$(scan_writes)" 0
t_eq "and there is still one safety net job" "$(versions_jobs)" 1

bridge_env
printf '%s\n' "23 5 * * * /usr/bin/python3 ${HOME}/image-scan/image_monitor.py daily" >"${FAKE_STATE}/crontab"
cp "${FAKE_STATE}/crontab" "${T_TMP}/cron.before"
scan_upkeep
t_eq "an existing image scan job: succeeds" "${SCAN_RC}" 0
t_eq "still gains the safety net once" "$(versions_jobs)" 1
t_ok "the user's line is untouched" grep -qxF "$(<"${T_TMP}/cron.before")" "${FAKE_STATE}/crontab"
t_eq "no second image scan job" "$(grep -c 'image_monitor\.py' "${FAKE_STATE}/crontab")" 1
t_lacks "and none is claimed" "$(<"${T_TMP}/out")" "Scheduled the image CVE scan"
: >"${FAKE_STATE}/calls.log"
scan_upkeep
t_eq "the next run writes nothing" "$(scan_writes)" 0

bridge_env
# The form the live Pi runs
printf '%s\n' '47 5,11,17,23 * * * flock -n ~/network-dashboard/versions-refresh.lock /usr/bin/python3 ~/network-dashboard/versions_tab.py --refresh-if-stale >>~/network-dashboard/versions-refresh.log 2>&1 # mine' \
    >"${FAKE_STATE}/crontab"
scan_upkeep
t_eq "a safety net job of the user's own is not duplicated" "$(versions_jobs)" 1
t_eq "while the scan jobs are still added" "$(grep -c 'image_monitor\.py' "${FAKE_STATE}/crontab")" 2
t_has "and said" "$(<"${T_TMP}/out")" "refreshed by a cron job that already exists"

bridge_env
: >"${HOME}/network-dashboard/versions_tab.py"
scan_upkeep
t_eq "a Versions module without --refresh-if-stale gets no job" "$(versions_jobs)" 0
t_has "and it is said" "$(<"${T_TMP}/out")" "too old for --refresh-if-stale"

bridge_env
echo '17 3 * * * /usr/bin/something' >"${FAKE_STATE}/crontab"
: >"${FAKE_STATE}/crontab.readfail"
scan_upkeep
t_eq "an unreadable crontab changes nothing with the Bridge deployed" "${SCAN_RC}" 1
t_eq "(unchanged)" "$(<"${FAKE_STATE}/crontab")" '17 3 * * * /usr/bin/something'
t_eq "(never written)" "$(scan_writes)" 0

bridge_env
mv "${HOME}" "${T_TMP}/env/100%home"
export HOME="${T_TMP}/env/100%home" DS_CONFIG_DIR="${T_TMP}/env/100%home"
echo '17 3 * * * /usr/bin/something' >"${FAKE_STATE}/crontab"
scan_upkeep
t_eq "a home path with % is refused" "${SCAN_RC}" 1
t_eq "(unchanged)" "$(<"${FAKE_STATE}/crontab")" '17 3 * * * /usr/bin/something'
t_has "and both jobs are named to add by hand" "$(<"${T_TMP}/out")" "image scan and Versions refresh jobs by hand"

bridge_env
printf '%s\n' "23 5 * * * python3 ${HOME}/image-scan/image_monitor.py daily" >"${FAKE_STATE}/crontab"
: >"${FAKE_STATE}/crontab.writefail"
scan_upkeep
t_eq "a safety net that cannot be written needs attention" "${SCAN_RC}" 1
t_has "and names what failed" "$(<"${T_TMP}/out")" "Versions cache refresh: could not write"

(
    for fn in ds_sys_docker_defaults_merge ds_sys_journal_apply ds_sys_ssh_hardening_apply ds_ufw_remove_stale \
        ds_sys_modemmanager_disable ds_sys_diag_tools_install ds_sys_suricata_upkeep; do
        eval "${fn}() { :; }"
    done
    ds_sys_image_monitor_upkeep() { return 1; }
    ds_sys_apply_update
    echo "rc=$?"
) >"${T_TMP}/out" 2>&1
t_eq "update.sh's hardening pass runs the image scan step and counts its failure" "$(<"${T_TMP}/out")" "rc=1"

t_finish
