#!/bin/bash
#===============================================================================
# File: login-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the console autologin guard in lib/system_hardening.sh and
#              of the bundle update.sh applies (ds_sys_apply_update).
#
#              The guard is the one place the repo changes how someone logs in, so
#              it is tested for what stops it: no usable password (passwd -S, a
#              hash is never read), no SSH public key, key login switched off, or
#              no recent key login. Linger is enabled before the drop-in goes, the
#              change lands at the next boot, and update.sh never touches login or
#              Raspberry Pi Connect.
#
#              The system's files are a tree under DS_SYS_ROOT and the commands are
#              the fakes of tests/fixtures/fake-commands.sh, so nothing outside a
#              temporary directory is read or written.
#
# Usage: ./tests/login-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# T_NAME, T_TMP and T_PI belong to lib/harness.sh and DS_SYS_PROBLEMS and DS_AUTOLOGIN_BLOCKERS to
# the library under test; the command substitutions in the assertions are compared, never checked.
# The single-quoted text in the drop-ins is systemd's, where %I and $TERM are meant literally.
# shellcheck disable=SC2016,SC2034,SC2154,SC2312

T_NAME="login"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

export FAKE_USER="tester"
export FAKE_STATE="${T_TMP}/env/state"
t_fake_commands ufw systemctl sshd journalctl crontab passwd loginctl getent dpkg-query apt-get
# shellcheck disable=SC1091
source "${T_PI}/lib/system_hardening.sh"
# no terminal unless a test says there is one (TTY_ON=1)
TTY_ON=0
# shellcheck disable=SC2317  # called by the library under test
_dsy_have_tty() { [[ "${TTY_ON}" == 1 ]]; }

new_env() {
    rm -rf "${T_TMP}/env"
    export DS_SYS_ROOT="${T_TMP}/env/root" FAKE_STATE="${T_TMP}/env/state" FAKE_HOME="${T_TMP}/env/home" HOME="${T_TMP}/env/home"
    export DS_CONFIG_DIR="${T_TMP}/env/home" DS_BACKUP_DIR="${T_TMP}/env/backups"
    export DS_STACK_ASSETS_DIR="${T_PI}/stack/internet-monitoring"
    unset DS_REMOVE_AUTOLOGIN
    mkdir -p "${DS_SYS_ROOT}/etc/systemd/journald.conf.d" "${DS_SYS_ROOT}/etc/ssh/sshd_config.d" \
        "${DS_SYS_ROOT}/etc/docker" "${HOME}/.ssh" "${FAKE_STATE}"
    echo 0123456789abcdef0123456789abcdef >"${DS_SYS_ROOT}/etc/machine-id"
    printf 'Include /etc/ssh/sshd_config.d/*.conf\nX11Forwarding yes\nPasswordAuthentication yes\n' >"${DS_SYS_ROOT}/etc/ssh/sshd_config"
    printf '[Journal]\nStorage=volatile\n' >"${DS_SYS_ROOT}/etc/systemd/journald.conf"
    DROPIN="${DS_SYS_ROOT}/etc/systemd/system/getty@tty1.service.d/autologin.conf"
    ORDER="${FAKE_STATE}/autologin.order"
    DS_SYS_PROBLEMS=()
}

mk_autologin() {
    mkdir -p "${DROPIN%/*}"
    printf '[Service]\nExecStart=\nExecStart=-/sbin/agetty --autologin tester --noclear %%I $TERM\n' >"${DROPIN}"
}

# An authorized_keys line made at run time: the tail is random, so nothing key-shaped is stored here
mk_keys() {
    KEY_B64="$(head -c 33 /dev/urandom | base64 | tr -d '\n=+/')"
    printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA%s lab@example.invalid\n' "${KEY_B64}" >"${HOME}/.ssh/authorized_keys"
}

# every condition met: autologin present, a key, and a recent key login in the log
mk_all_good() {
    mk_autologin
    mk_keys
    : >"${FAKE_STATE}/keylogin"
}

offer() {
    ds_sys_autologin_offer >"${T_TMP}/out" 2>&1
    rc=$?
}

backups() {
    local n
    n=$(find "${DROPIN%/*}" -name 'autologin.conf.bak*' 2>/dev/null | wc -l | tr -d ' ')
    printf '%s' "${n}"
}

calls_have() {
    grep -qF -- "$1" "${FAKE_STATE}/calls.log"
}

# every passwd call asked for the status (-S), never for a hash
only_passwd_status() {
    ! grep '^passwd' "${FAKE_STATE}/calls.log" | grep -qv '^passwd -S '
}

out_has() {
    grep -qF -- "$1" "${T_TMP}/out"
}

#===============================================================================
t_section "nothing to remove"
#===============================================================================
new_env
offer
t_eq "no drop-in: succeeds" "${rc}" 0
t_ok "no drop-in: says so" out_has "No console autologin"
t_not "no drop-in: nothing detected" ds_sys_autologin_present
mkdir -p "${DROPIN%/*}"
printf '[Service]\nExecStart=\nExecStart=-/sbin/agetty --noclear %%I $TERM\n' >"${DROPIN}"
t_not "a drop-in without --autologin is not autologin" ds_sys_autologin_present
offer
t_ok "and says so" out_has "No console autologin"

#===============================================================================
t_section "detection"
#===============================================================================
new_env
mk_autologin
t_ok "present" ds_sys_autologin_present
t_eq "the user" "$(ds_sys_autologin_user)" "tester"
printf '[Service]\nExecStart=\nExecStart=-/sbin/agetty --autologin=pi --noclear %%I $TERM\n' >"${DROPIN}"
t_ok "present with =" ds_sys_autologin_present
t_eq "the user with =" "$(ds_sys_autologin_user)" "pi"
printf '[Service]\nExecStart=\nExecStart=-/sbin/agetty -o "-p -- \\\\u" --noclear --autologin tester tty1 $TERM\n' >"${DROPIN}"
t_ok "present among other flags" ds_sys_autologin_present
t_eq "the user among other flags" "$(ds_sys_autologin_user)" "tester"
printf '[Service]\nExecStart=\nExecStart=-/sbin/agetty -a tester --noclear %%I $TERM\n' >"${DROPIN}"
t_ok "present with -a" ds_sys_autologin_present
t_eq "the user with -a" "$(ds_sys_autologin_user)" "tester"
printf '# --autologin tester\n[Service]\nExecStart=\nExecStart=-/sbin/agetty --noclear %%I $TERM\n' >"${DROPIN}"
t_not "a commented autologin is not autologin" ds_sys_autologin_present

#===============================================================================
t_section "blockers keep the autologin"
#===============================================================================
new_env
mk_all_good
echo NP >"${FAKE_STATE}/passwd.status"
DS_REMOVE_AUTOLOGIN=yes offer
t_eq "no password: succeeds" "${rc}" 0
t_ok "no password: the drop-in is kept" test -f "${DROPIN}"
t_ok "no password: reported" out_has "no usable password"
t_not "no password: linger is untouched" test -f "${ORDER}"
t_ok "no password: the manual removal command is printed" out_has "sudo rm /etc/systemd/system/getty@tty1.service.d/autologin.conf"

new_env
mk_all_good
echo L >"${FAKE_STATE}/passwd.status"
DS_REMOVE_AUTOLOGIN=yes offer
t_ok "a locked password: the drop-in is kept" test -f "${DROPIN}"
t_ok "a locked password: reported" out_has "no usable password"

new_env
mk_autologin
: >"${FAKE_STATE}/keylogin"
DS_REMOVE_AUTOLOGIN=yes offer
t_ok "no authorized_keys: the drop-in is kept" test -f "${DROPIN}"
t_ok "no authorized_keys: reported" out_has "no SSH public key"

new_env
mk_autologin
: >"${FAKE_STATE}/keylogin"
printf '# ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAcommentedoutkeyxxxxxxxxxxxxxxxxxxxxxxxx old\n\n' >"${HOME}/.ssh/authorized_keys"
DS_REMOVE_AUTOLOGIN=yes offer
t_ok "a commented-out key does not count" out_has "no SSH public key"

new_env
mk_autologin
: >"${FAKE_STATE}/keylogin"
printf 'restrict,command="/bin/true" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAoptionprefixedkeyxxxxxxxxxxxxxxxxxxx lab\n' >"${HOME}/.ssh/authorized_keys"
DS_REMOVE_AUTOLOGIN=yes offer
t_not "a key with an options prefix counts" out_has "no SSH public key"

new_env
mk_all_good
printf 'PubkeyAuthentication no\n' >"${DS_SYS_ROOT}/etc/ssh/sshd_config.d/10-x.conf"
DS_REMOVE_AUTOLOGIN=yes offer
t_ok "key login switched off: the drop-in is kept" test -f "${DROPIN}"
t_ok "key login switched off: reported" out_has "public key authentication"

new_env
mk_autologin
mk_keys
DS_REMOVE_AUTOLOGIN=yes offer
t_ok "no key login in the log: the drop-in is kept" test -f "${DROPIN}"
t_ok "no key login in the log: reported" out_has "no accepted SSH key login"

new_env
mk_autologin
echo NP >"${FAKE_STATE}/passwd.status"
DS_REMOVE_AUTOLOGIN=yes offer
t_eq "every blocker is listed" "${#DS_AUTOLOGIN_BLOCKERS[@]}" 2
t_ok "the password is named" out_has "no usable password"
t_ok "the missing key is named" out_has "no SSH public key"
t_not "no password hash is ever read" calls_have "shadow"
t_ok "only passwd -S is used" only_passwd_status

#===============================================================================
t_section "every check passes"
#===============================================================================
new_env
mk_all_good
offer
t_eq "no terminal and no variable: succeeds" "${rc}" 0
t_ok "no terminal and no variable: the drop-in is kept" test -f "${DROPIN}"
t_ok "no terminal and no variable: the command is printed" out_has "Remove the autologin with: sudo rm"
t_not "no terminal and no variable: linger is untouched" test -f "${ORDER}"
DS_REMOVE_AUTOLOGIN=no offer
t_ok "DS_REMOVE_AUTOLOGIN=no keeps it" test -f "${DROPIN}"
t_ok "DS_REMOVE_AUTOLOGIN=no says so" out_has "keeping the autologin"
t_not "DS_REMOVE_AUTOLOGIN=no leaves linger alone" test -f "${ORDER}"

t_section "removal"
cp "${DROPIN}" "${T_TMP}/dropin.orig"
DS_REMOVE_AUTOLOGIN=yes offer
t_eq "succeeds" "${rc}" 0
t_not "the drop-in is removed" test -f "${DROPIN}"
t_eq "linger first, daemon-reload last" "$(tr '\n' ',' <"${ORDER}")" "linger tester,daemon-reload,"
t_eq "one backup" "$(backups)" 1
t_ok "and the backup is the original" cmp -s "${DROPIN%/*}"/autologin.conf.bak.* "${T_TMP}/dropin.orig"
t_ok "it lands at the next boot" out_has "next reboot"
t_ok "the undo command is printed" out_has "Undo: sudo mv"
t_not "no key material is printed" out_has "${KEY_B64}"
t_not "no address is printed" out_has "203.0.113"
t_not "no session is ended" grep -q 'loginctl terminate\|pkill\|kill ' "${FAKE_STATE}/calls.log"
t_not "no reboot" grep -q 'reboot\|shutdown' "${FAKE_STATE}/calls.log"
offer
t_ok "afterwards there is nothing to do" out_has "No console autologin"

t_section "a user who already lingers"
new_env
mk_all_good
: >"${FAKE_STATE}/linger"
DS_REMOVE_AUTOLOGIN=yes offer
t_not "linger is not enabled again" grep -q '^linger' "${ORDER}"
t_not "the drop-in is removed" test -f "${DROPIN}"

t_section "linger fails: the autologin stays"
new_env
mk_all_good
: >"${FAKE_STATE}/fail.linger"
DS_REMOVE_AUTOLOGIN=yes offer
t_eq "it reports the failure" "${rc}" 1
t_ok "the drop-in is kept" test -f "${DROPIN}"
t_eq "no backup was made" "$(backups)" 0
t_not "no daemon-reload" grep -q 'daemon-reload' "${ORDER}"
t_ok "the fix is printed" out_has "enable-linger tester"

#===============================================================================
t_section "at a terminal"
#===============================================================================
TTY_ON=1
new_env
mk_all_good
ds_sys_autologin_offer <<<"n" >"${T_TMP}/out" 2>&1
t_ok "n to the removal question keeps it" test -f "${DROPIN}"
new_env
mk_all_good
ds_sys_autologin_offer <<<"" >"${T_TMP}/out" 2>&1
t_not "Enter takes the default (remove)" test -f "${DROPIN}"
new_env
mk_all_good
ds_sys_autologin_offer <<<"y" >"${T_TMP}/out" 2>&1
t_not "y removes it" test -f "${DROPIN}"
new_env
mk_autologin
mk_keys
ds_sys_autologin_offer <<<"n" >"${T_TMP}/out" 2>&1
t_ok "no key login in the log, not confirmed: kept" test -f "${DROPIN}"
t_ok "not confirmed: reported" out_has "not confirmed"
new_env
mk_autologin
mk_keys
ds_sys_autologin_offer <<<$'y\ny' >"${T_TMP}/out" 2>&1
t_not "no key login in the log, confirmed by hand, then removed" test -f "${DROPIN}"
new_env
mk_autologin
mk_keys
ds_sys_autologin_offer <<<$'y\nn' >"${T_TMP}/out" 2>&1
t_ok "confirmed by hand, removal declined: kept" test -f "${DROPIN}"
new_env
mk_autologin
mk_keys
echo NP >"${FAKE_STATE}/passwd.status"
ds_sys_autologin_offer <<<$'y\ny' >"${T_TMP}/out" 2>&1
t_ok "no password: a terminal does not override it" test -f "${DROPIN}"

# Only an explicit yes agrees to the removal, or Enter, the default the prompt shows as Y. n and no say so;
# everything else (a typo, a stray key, "maybe", "sure", an answer that merely starts with y or n) declines
# too, and says it was not a yes: it must never remove a login method that nobody agreed to remove
for answer in n N no No NO; do
    new_env
    mk_all_good
    ds_sys_autologin_offer <<<"${answer}" >"${T_TMP}/out" 2>&1
    t_ok "\"${answer}\" to the removal question keeps it" test -f "${DROPIN}"
    t_not "\"${answer}\" leaves linger alone" test -f "${ORDER}"
    t_ok "\"${answer}\" says how to be offered it again" out_has "Run ./setup.sh again"
    t_not "\"${answer}\" is a no, not a misunderstanding" out_has "not a yes"
done
for answer in nope maybe x sure ok yeah yep ye yy yes-please "y es" 0 1 true false "?"; do
    new_env
    mk_all_good
    ds_sys_autologin_offer <<<"${answer}" >"${T_TMP}/out" 2>&1
    t_ok "\"${answer}\" is not a yes: the autologin stays" test -f "${DROPIN}"
    t_not "\"${answer}\" leaves linger alone" test -f "${ORDER}"
    t_ok "\"${answer}\" says it was not a yes" out_has "not a yes"
    t_ok "\"${answer}\" says how to answer and to be offered it again" out_has "Run ./setup.sh again"
done
for answer in y Y yes Yes YES yEs ""; do
    new_env
    mk_all_good
    ds_sys_autologin_offer <<<"${answer}" >"${T_TMP}/out" 2>&1
    t_not "\"${answer}\" to the removal question removes it" test -f "${DROPIN}"
    t_not "\"${answer}\" is not called a misunderstanding" out_has "not a yes"
done
# end of input (Ctrl-D, a closed terminal) agrees to nothing
new_env
mk_all_good
ds_sys_autologin_offer </dev/null >"${T_TMP}/out" 2>&1
t_ok "end of input is not a yes: the autologin stays" test -f "${DROPIN}"
t_not "end of input leaves linger alone" test -f "${ORDER}"
t_ok "end of input says how to be offered it again" out_has "Run ./setup.sh again"
# the question is still asked once: a stray answer is not asked again
new_env
mk_all_good
ds_sys_autologin_offer <<<$'maybe\ny' >"${T_TMP}/out" 2>&1
t_ok "a first answer that is no yes ends the question; the second line is never read" test -f "${DROPIN}"

# The same for the confirmation that a key login worked: y and yes confirm, anything else does not
for answer in y yes Yes YES; do
    new_env
    mk_autologin
    mk_keys
    printf '%s\ny\n' "${answer}" | ds_sys_autologin_offer >"${T_TMP}/out" 2>&1
    t_not "\"${answer}\" confirms the key login: the autologin goes" test -f "${DROPIN}"
    t_not "\"${answer}\" leaves no blocker" out_has "not confirmed"
done
for answer in n no "" maybe; do
    new_env
    mk_autologin
    mk_keys
    printf '%s\ny\n' "${answer}" | ds_sys_autologin_offer >"${T_TMP}/out" 2>&1
    t_ok "\"${answer}\" does not confirm the key login: the autologin stays" test -f "${DROPIN}"
    t_ok "\"${answer}\" says so" out_has "not confirmed"
done
TTY_ON=0

#===============================================================================
t_section "the offer can be made again after a decline or a blocker"
#===============================================================================
# setup.sh makes the offer on every run. Each run is independent: nothing a decline or a blocker leaves
# behind may stop the next one from removing the autologin.
new_env
mk_autologin
mk_keys
echo NP >"${FAKE_STATE}/passwd.status"
DS_REMOVE_AUTOLOGIN=yes offer
t_ok "run 1: no password, so a blocker: kept" test -f "${DROPIN}"
t_ok "run 1: tells the user to run setup again" out_has "remove it: sudo rm"
echo P >"${FAKE_STATE}/passwd.status"
: >"${FAKE_STATE}/keylogin"
DS_REMOVE_AUTOLOGIN=yes offer
t_eq "run 2: succeeds" "${rc}" 0
t_not "run 2: DS_REMOVE_AUTOLOGIN=yes now removes it" test -f "${DROPIN}"
new_env
mk_all_good
DS_REMOVE_AUTOLOGIN=no offer
t_ok "run 1: declined by variable: kept" test -f "${DROPIN}"
DS_REMOVE_AUTOLOGIN=yes offer
t_not "run 2: DS_REMOVE_AUTOLOGIN=yes later removes it" test -f "${DROPIN}"
new_env
mk_all_good
TTY_ON=1
ds_sys_autologin_offer <<<"no" >"${T_TMP}/out" 2>&1
t_ok "run 1: declined at the terminal: kept" test -f "${DROPIN}"
ds_sys_autologin_offer <<<"yes" >"${T_TMP}/out" 2>&1
t_not "run 2: accepted at the terminal: removed" test -f "${DROPIN}"
TTY_ON=0

#===============================================================================
t_section "update.sh never touches login or Raspberry Pi Connect"
#===============================================================================
new_env
mk_all_good
printf 'ufw allow 3000/tcp\nufw allow 8443/tcp\nufw allow 9050 comment %s\n' "'x'" >"${FAKE_STATE}/ufw.rules"
echo enabled >"${FAKE_STATE}/enabled.ModemManager.service"
echo active >"${FAKE_STATE}/active.ModemManager.service"
echo enabled >"${FAKE_STATE}/enabled.rpi-connect.service"
echo active >"${FAKE_STATE}/active.rpi-connect.service"
echo enabled >"${FAKE_STATE}/enabled.rpi-connect-lite.service"
mkdir -p "${HOME}/internet-monitoring"
printf 'services:\n  suricata:\n    image: jasonish/suricata:8.0.9\n' >"${HOME}/internet-monitoring/docker-compose.yml"
cp "${DROPIN}" "${T_TMP}/dropin.before"
ds_sys_apply_update >"${T_TMP}/out" 2>&1
t_eq "the bundle succeeds" "$?" 0
t_eq "and records no problem" "${#DS_SYS_PROBLEMS[@]}" 0
t_ok "the autologin drop-in is unchanged" cmp -s "${DROPIN}" "${T_TMP}/dropin.before"
t_not "linger is not changed" calls_have "loginctl"
t_not "no daemon-reload for login" test -f "${ORDER}"
t_not "Connect is never touched" grep -qi 'rpi-connect' "${FAKE_STATE}/calls.log"
t_not "no password status is asked for" grep -q '^passwd' "${FAKE_STATE}/calls.log"
t_ok "the journal is persistent" grep -qx 'Storage=persistent' "${DS_SYS_ROOT}/etc/systemd/journald.conf.d/99-persistent.conf"
t_ok "ssh has its drop-in" grep -qx 'X11Forwarding no' "${DS_SYS_ROOT}/etc/ssh/sshd_config.d/99-hardening.conf"
t_not "the stale 3000 rule is gone" grep -q 3000 "${FAKE_STATE}/ufw.rules"
t_ok "the Bridge rule is kept" grep -q '8443' "${FAKE_STATE}/ufw.rules"
t_ok "the Tor rule is kept" grep -q '9050' "${FAKE_STATE}/ufw.rules"
t_ok "ModemManager is disabled" grep -qx disabled "${FAKE_STATE}/enabled.ModemManager.service"
t_ok "the diagnostic tools are installed" grep -qx 'install rpi-eeprom' "${FAKE_STATE}/events"
t_ok "daemon.json has the log defaults" grep -q 'max-size' "${DS_SYS_ROOT}/etc/docker/daemon.json"
t_ok "the Suricata rotation job exists" grep -q 'rotate-suricata-logs.sh' "${FAKE_STATE}/crontab"
t_not "Docker is not restarted" grep -qi 'restart docker' "${FAKE_STATE}/events"

t_section "update: a second run changes nothing"
# a digest of every file the bundle writes, the firewall rules and the events the fakes saw
snapshot() {
    (
        cd "${T_TMP}/env" || exit 1
        find root state/crontab home -type f ! -name calls.log -print0 | sort -z | xargs -0 sha256sum
        cat "${FAKE_STATE}/ufw.rules" "${FAKE_STATE}/events"
    ) | sha256sum
}
before="$(snapshot)"
ls "${DS_BACKUP_DIR}" >"${T_TMP}/backups.before" 2>/dev/null || true
events_before="$(wc -l <"${FAKE_STATE}/events")"
ds_sys_apply_update >"${T_TMP}/out2" 2>&1
t_eq "it succeeds" "$?" 0
t_eq "no file, rule or event changed" "$(snapshot)" "${before}"
t_eq "no restart, flush or install happened" "$(wc -l <"${FAKE_STATE}/events")" "${events_before}"
ls "${DS_BACKUP_DIR}" >"${T_TMP}/backups.after" 2>/dev/null || true
t_ok "no new backups" cmp -s "${T_TMP}/backups.before" "${T_TMP}/backups.after"

#===============================================================================
t_section "update: a step that records a problem is not reported as success"
#===============================================================================
# The stale-rule delete, the journal and sshd drop-ins and the Suricata script fix record a problem and
# still return 0. Unless the bundle says otherwise update.sh prints "up to date" and lists no follow-up.
new_env
mk_all_good
printf 'ufw allow 3000/tcp\n' >"${FAKE_STATE}/ufw.rules"
: >"${FAKE_STATE}/ufw.deletefail"
ds_sys_apply_update >"${T_TMP}/out" 2>&1
rc=$?
t_not "the bundle does not succeed" test "${rc}" -eq 0
t_eq "the problem is recorded once" "${#DS_SYS_PROBLEMS[@]}" 1
t_has "and names the rule" "${DS_SYS_PROBLEMS[0]}" "could not remove the stale rule"

# What update.sh makes of it: apply_system_hardening is cut out of the file (update.sh runs main unconditionally)
# shellcheck disable=SC2317  # the mocks are called by the function cut out of update.sh
update_hardening() {
    (
        print_status() { echo "STATUS: $*"; }
        print_success() { echo "OK: $*"; }
        print_warning() { echo "WARN: $*"; }
        UPDATE_ATTENTION=()
        # shellcheck disable=SC1090
        source <(sed -n '/^apply_system_hardening() {/,/^}/p' "${T_PI}/update.sh")
        apply_system_hardening
        printf 'ATTENTION: %s\n' "${UPDATE_ATTENTION[@]+"${UPDATE_ATTENTION[@]}"}"
    ) 2>&1
}
printf 'ufw allow 3000/tcp\n' >"${FAKE_STATE}/ufw.rules"
out="$(update_hardening)"
t_lacks "update.sh does not say it is up to date" "${out}" "System hardening is up to date"
t_has "update.sh asks for attention" "${out}" "need attention"
t_has "and lists the rule as a follow-up" "${out}" "ATTENTION: System hardening: UFW: could not remove the stale rule"

# a range that opens 3000 is left alone (deleting it would close the other ports in it), and update must not call that done
new_env
mk_all_good
printf 'ufw allow 22/tcp\nufw allow 3000:3010/tcp\n' >"${FAKE_STATE}/ufw.rules"
out="$(update_hardening)"
t_lacks "a range through 3000: update.sh does not say it is up to date" "${out}" "System hardening is up to date"
t_has "a range through 3000: update.sh asks for attention" "${out}" "need attention"
t_has "and lists the range as a follow-up" "${out}" "ATTENTION: System hardening: UFW: port 3000 is still open through a range: ufw allow 3000:3010/tcp"
t_ok "the range is still there: update never deletes it" grep -qx 'ufw allow 3000:3010/tcp' "${FAKE_STATE}/ufw.rules"

new_env
mk_all_good
out="$(update_hardening)"
t_has "no problem: update.sh says it is up to date" "${out}" "System hardening is up to date"
t_lacks "no problem: nothing needs attention" "${out}" "ATTENTION: System"

t_finish
