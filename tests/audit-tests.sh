#!/bin/bash
#===============================================================================
# File: audit-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the checks pi-audit.sh gained or changed: Unbound without
#              a shell, the Pi-hole blocking line, Suricata log sizes, the vitals
#              (throttling, NVMe, EEPROM) and the system-hardening section
#              (journal, autologin, NOPASSWD, Connect, UFW port 3000, SSH X11,
#              ModemManager).
#
#              pi-audit.sh is sourced (it only runs main when executed) with
#              DS_AUDIT_ROOT pointing at a scratch directory and the fake
#              commands of tests/fixtures first in PATH. A check's text is read
#              back as "[LEVEL] message"; PASS_COUNT, WARN_COUNT and FAIL_COUNT
#              say whether a state counts as healthy.
#
# Usage: ./tests/audit-tests.sh   (run by integrity-check.sh; changes nothing)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# T_NAME, T_TMP and T_PI belong to lib/harness.sh and CONTAINER_TABLE to pi-audit.sh, which
# this file sources; the command substitutions in the assertions are compared, never checked,
# and the probe mocks are called by the audit's checks, not from here
# shellcheck disable=SC2034,SC2154,SC2312,SC2317

T_NAME="audit"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/unlock.sh"

export FAKE_STATE="${T_TMP}/state"
export HOME="${T_TMP}/home"
export DS_AUDIT_ROOT="${T_TMP}/root"
t_fake_commands sudo systemctl sshd dpkg-query pgrep ps vcgencmd smartctl nvme rpi-eeprom-update systemd-analyze docker ufw \
    crontab "${UNLOCK_FAKES[@]}"

# shellcheck disable=SC1091
source "${T_PI}/pi-audit.sh"

# The tests are the same for root and for a user: reads that need root are allowed or
# denied here, not by sudo. A command run through it is marked as run by root, which is
# what the fake vcgencmd needs to answer (/dev/vcio is root-only on the live Pi).
ROOT_ACCESS=allowed
run_root() {
    [[ "${ROOT_ACCESS}" == "allowed" ]] || return 1
    FAKE_AS_ROOT=1 "$@"
}

# Tools the audit is told are not installed (space separated)
HIDDEN=""
have() {
    [[ " ${HIDDEN} " != *" $1 "* ]] && command -v "$1" >/dev/null 2>&1
}

reset() {
    rm -rf "${FAKE_STATE}" "${DS_AUDIT_ROOT}" "${HOME}"
    mkdir -p "${FAKE_STATE}" "${DS_AUDIT_ROOT}/etc" "${HOME}"
    ROOT_ACCESS=allowed
    HIDDEN=""
    CONTAINER_TABLE=""
}

# put <file> <text>: writes a scratch file, making its directory
put() {
    mkdir -p "${1%/*}"
    printf '%s\n' "$2" >"$1"
}

# state <name> <text>: what a fake command answers
state() {
    put "${FAKE_STATE}/$1" "$2"
}

# run <check> [args]: runs a check here, its text in OUT and its counts in PASS_COUNT,
# WARN_COUNT and FAIL_COUNT
run() {
    PASS_COUNT=0 WARN_COUNT=0 FAIL_COUNT=0
    "$@" >"${T_TMP}/out" 2>&1
    OUT=$(<"${T_TMP}/out")
}

# counts <name> <pass> <warn> <fail>: the last run's tallies
counts() {
    t_eq "$1 (pass, warn, fail)" "${PASS_COUNT} ${WARN_COUNT} ${FAIL_COUNT}" "$2 $3 $4"
}

# The calls the fakes recorded
calls() {
    cat "${FAKE_STATE}/calls.log" 2>/dev/null || true
}

CALLS=""

#===============================================================================
t_section "the awk programs"
#===============================================================================
reset
put "${DS_AUDIT_ROOT}/etc/sudoers" "Defaults env_reset
root ALL=(ALL:ALL) ALL
%sudo ALL=(ALL:ALL) ALL
# tester ALL=(ALL) NOPASSWD: ALL
@includedir /etc/sudoers.d
#includedir /etc/sudoers.d"
put "${DS_AUDIT_ROOT}/etc/sudoers.d/README" "# This directory holds drop-ins. Never add NOPASSWD: here by accident."
t_eq "stock sudoers needs no password" "$(nopasswd_rules)" ""
put "${DS_AUDIT_ROOT}/etc/sudoers.d/010_tester-nopasswd" "tester ALL=(ALL) NOPASSWD: ALL"
t_eq "a NOPASSWD rule is named by file and user" "$(nopasswd_rules)" "${DS_AUDIT_ROOT}/etc/sudoers.d/010_tester-nopasswd: tester"
rm -f "${DS_AUDIT_ROOT}/etc/sudoers.d/010_tester-nopasswd"
put "${DS_AUDIT_ROOT}/etc/sudoers.d/old.bak" "tester ALL=(ALL) NOPASSWD: ALL"
put "${DS_AUDIT_ROOT}/etc/sudoers.d/editor~" "tester ALL=(ALL) NOPASSWD: ALL"
t_eq "sudo ignores file names with a dot or ending in ~" "$(nopasswd_rules)" ""
put "${DS_AUDIT_ROOT}/etc/sudoers.d/wheel" "%wheel ALL=(ALL) NOPASSWD: ALL
tester ALL=(ALL) ALL # NOPASSWD: ALL is only a comment here
# daniel ALL=(ALL) NOPASSWD: ALL"
t_eq "a group, and comments that mention NOPASSWD" "$(nopasswd_rules)" "${DS_AUDIT_ROOT}/etc/sudoers.d/wheel: %wheel"
put "${DS_AUDIT_ROOT}/etc/sudoers.d/wheel" "tester ALL=(ALL) \\
    NOPASSWD: ALL"
t_eq "a rule continued on the next line" "$(nopasswd_rules)" "${DS_AUDIT_ROOT}/etc/sudoers.d/wheel: tester"
put "${DS_AUDIT_ROOT}/etc/sudoers.d/wheel" "#1000 ALL=(ALL) NOPASSWD: ALL"
t_eq "#<digits> is a user ID, not a comment" "$(nopasswd_rules)" "${DS_AUDIT_ROOT}/etc/sudoers.d/wheel: #1000"
put "${DS_AUDIT_ROOT}/etc/sudoers.d/wheel" "Defaults:tester !authenticate"
t_eq "Defaults !authenticate skips the password too" "$(nopasswd_rules)" "${DS_AUDIT_ROOT}/etc/sudoers.d/wheel: Defaults:tester !authenticate"
put "${DS_AUDIT_ROOT}/etc/sudoers.d/wheel" "Defaults:tester lecture=never"
t_eq "other Defaults lines do not count" "$(nopasswd_rules)" ""

mkdir -p "${DS_AUDIT_ROOT}/dev"
reset
put "${DS_AUDIT_ROOT}/etc/systemd/system/getty@tty1.service.d/autologin.conf" "[Service]
ExecStart=
ExecStart=-/sbin/agetty -o '-p -- \\u' --noclear --autologin tester - \$TERM"
t_eq "agetty --autologin <user>" "$(autologin_users)" "tester"
put "${DS_AUDIT_ROOT}/etc/systemd/system/getty@tty1.service.d/autologin.conf" "ExecStart=-/sbin/agetty --autologin=tester --noclear - \$TERM"
t_eq "agetty --autologin=<user>" "$(autologin_users)" "tester"
put "${DS_AUDIT_ROOT}/etc/systemd/system/getty@tty1.service.d/autologin.conf" "ExecStart=-/sbin/agetty -a tester --noclear - \$TERM"
t_eq "agetty -a <user>" "$(autologin_users)" "tester"
put "${DS_AUDIT_ROOT}/etc/systemd/system/getty@tty1.service.d/autologin.conf" "#ExecStart=-/sbin/agetty --autologin tester --noclear - \$TERM
ExecStart=-/sbin/agetty --noclear - \$TERM"
t_eq "a commented autologin line does not count" "$(autologin_users)" ""
rm -f "${DS_AUDIT_ROOT}/etc/systemd/system/getty@tty1.service.d/autologin.conf"
put "${DS_AUDIT_ROOT}/etc/systemd/system/getty@tty1.service.d/autologin.conf.disabled" "ExecStart=-/sbin/agetty --autologin tester - \$TERM"
t_eq "only *.conf drop-ins are read by systemd" "$(autologin_users)" ""

#===============================================================================
t_section "console autologin and passwordless sudo"
#===============================================================================
reset
put "${DS_AUDIT_ROOT}/etc/sudoers" "root ALL=(ALL:ALL) ALL"
run check_login_posture
t_has "clean: no autologin" "${OUT}" "[PASS] No console autologin"
t_has "clean: no NOPASSWD" "${OUT}" "[PASS] No sudo rule skips the password"
counts "clean login posture" 2 0 0

put "${DS_AUDIT_ROOT}/etc/sudoers.d/010_tester-nopasswd" "tester ALL=(ALL) NOPASSWD: ALL"
run check_login_posture
t_has "NOPASSWD alone is shown" "${OUT}" "[INFO] Passwordless sudo is set up by hand"
t_lacks "NOPASSWD alone is not judged" "${OUT}" "[WARN]"
t_lacks "NOPASSWD alone does not fail" "${OUT}" "[FAIL]"
t_lacks "no revoke command is printed" "${OUT}" "visudo"
counts "NOPASSWD without autologin" 1 0 0

put "${DS_AUDIT_ROOT}/etc/systemd/system/getty@tty1.service.d/autologin.conf" "ExecStart=-/sbin/agetty --autologin tester --noclear - \$TERM"
run check_login_posture
t_has "autologin with NOPASSWD fails" "${OUT}" "[FAIL] Console autologin is on for tester on tty1 and sudo needs no password"
t_has "the fix names the drop-in" "${OUT}" "autologin.conf"
counts "autologin and NOPASSWD" 0 0 1

rm -f "${DS_AUDIT_ROOT}/etc/sudoers.d/010_tester-nopasswd"
run check_login_posture
t_has "autologin alone fails" "${OUT}" "[FAIL] Console autologin is on for tester on tty1: anyone with a keyboard and monitor is logged in with no password"
counts "autologin alone" 1 0 1

ROOT_ACCESS=denied
run check_login_posture
t_has "autologin with unreadable sudoers still fails" "${OUT}" "[FAIL] Console autologin is on for tester on tty1"
t_has "unreadable sudoers is said" "${OUT}" "sudoers could not be read"
t_has "unreadable sudoers is a note" "${OUT}" "[INFO] Could not read the sudoers files"
rm -f "${DS_AUDIT_ROOT}/etc/systemd/system/getty@tty1.service.d/autologin.conf"
run check_login_posture
t_lacks "unreadable sudoers without autologin is no failure" "${OUT}" "[FAIL]"
t_lacks "unreadable sudoers without autologin is no warning" "${OUT}" "[WARN]"

#===============================================================================
t_section "persistent journal"
#===============================================================================
reset
MID="0123456789abcdef0123456789abcdef"
put "${DS_AUDIT_ROOT}/etc/machine-id" "${MID}"
put "${DS_AUDIT_ROOT}/etc/systemd/journald.conf" "[Journal]
#Storage=auto
Storage=volatile"
run check_journal
t_has "volatile storage warns" "${OUT}" "[WARN] The journal is not persistent (Storage=volatile)"
t_has "the fix names the drop-in" "${OUT}" "99-persistent.conf"
counts "volatile" 0 1 0

put "${DS_AUDIT_ROOT}/etc/systemd/journald.conf.d/99-persistent.conf" "[Journal]
Storage=persistent
SystemMaxUse=500M
MaxRetentionSec=30day"
run check_journal
t_has "persistent but no directory yet" "${OUT}" "[WARN] The journal is set to persistent, but journald has no /var/log/journal directory"
counts "persistent without the directory" 0 1 0

mkdir -p "${DS_AUDIT_ROOT}/var/log/journal/${MID}"
run check_journal
t_has "persistent with its directory passes" "${OUT}" "[PASS] The journal is persistent (/var/log/journal; limit 500M, kept 30day)"
counts "persistent" 1 0 0

put "${DS_AUDIT_ROOT}/etc/systemd/journald.conf.d/clean.conf" "[Journal]
SystemMaxUse=100M
MaxRetentionSec=7day"
run check_journal
t_has "clean.conf sorts after 99-persistent.conf, so its limits are the effective ones" "${OUT}" "limits are below what setup.sh sets"
LOW_LIMITS="[WARN] The journal is persistent, but its effective limits are below what setup.sh sets"
t_has "and both are judged against what setup.sh writes" "${OUT}" "${LOW_LIMITS}: SystemMaxUse=100M (setup.sh writes 500M), MaxRetentionSec=7day (setup.sh writes 30day)"
t_has "the fix says how to find the file and names clean.conf" "${OUT}" "clean.conf, 100M and 7day, wins over 99-persistent.conf"
t_lacks "a journal with cut limits is not a pass" "${OUT}" "[PASS]"
counts "limits cut by a later drop-in" 0 1 0
rm -f "${DS_AUDIT_ROOT}/etc/systemd/journald.conf.d/clean.conf"

# The limits are judged on what journald applies, whatever file sets them and however they are written
journal_with() {
    put "${DS_AUDIT_ROOT}/etc/systemd/journald.conf.d/99-persistent.conf" "[Journal]
Storage=persistent${1:+
SystemMaxUse=$1}${2:+
MaxRetentionSec=$2}"
}
journal_with 200M 30day
run check_journal
t_has "only the size is low" "${OUT}" "effective limits are below what setup.sh sets: SystemMaxUse=200M (setup.sh writes 500M)"
t_lacks "and the retention, which is fine, is not named as low" "${OUT}" "MaxRetentionSec=30day"
journal_with 500M 2week
run check_journal
t_has "only the retention is low" "${OUT}" "effective limits are below what setup.sh sets: MaxRetentionSec=2week (setup.sh writes 30day)"
for pair in "500M 30day" "512000K 720h" "2G 90day" "1.5G 1month" "524288000 30d" "1T 1y" "500M 0"; do
    # shellcheck disable=SC2086  # the pair is two words on purpose
    journal_with ${pair}
    run check_journal
    t_has "limits at or above setup.sh's pass (${pair})" "${OUT}" "[PASS] The journal is persistent (/var/log/journal; limit ${pair% *}, kept ${pair#* })"
done
for pair in "400M 30day" "0.4G 30day" "500M 4w" "250000K 30day" "499M 1month" "1M 1y"; do
    # shellcheck disable=SC2086  # the pair is two words on purpose
    journal_with ${pair}
    run check_journal
    t_has "limits below setup.sh's warn (${pair})" "${OUT}" "[WARN] The journal is persistent, but its effective limits are below"
done
journal_with "" ""
run check_journal
t_has "limits nobody sets are journald's own defaults, which are generous" "${OUT}" "[PASS] The journal is persistent (/var/log/journal; limit default, kept default)"
journal_with lots 30day
run check_journal
t_has "a size this audit cannot read is a note" "${OUT}" "[INFO] The journal's SystemMaxUse=lots is not a size or time span this audit can compare"
t_has "and is not a verdict on the limit" "${OUT}" "[PASS] The journal is persistent"
journal_with 500M "30day 5 parsecs"
run check_journal
t_has "a retention that is not a time span is a note too" "${OUT}" "[INFO] The journal's MaxRetentionSec=30day 5 parsecs is not a size or time span"
journal_with 500M "1h 30min"
run check_journal
t_has "a retention in two parts is added up, and 90 minutes is low" "${OUT}" "MaxRetentionSec=1h 30min (setup.sh writes 30day)"
rm -f "${DS_AUDIT_ROOT}/etc/systemd/journald.conf.d/99-persistent.conf"
# the limits setup.sh writes are what the audit judges against
SETUP_DROPIN=$(sed -n '/^_dsy_journal_dropin_text() {/,/^}/p' "${T_PI}/lib/system_hardening.sh")
t_has "JOURNAL_MIN_USE is the SystemMaxUse setup.sh writes" "${SETUP_DROPIN}" "SystemMaxUse=${JOURNAL_MIN_USE}"
t_has "JOURNAL_MIN_KEEP is the MaxRetentionSec setup.sh writes" "${SETUP_DROPIN}" "MaxRetentionSec=${JOURNAL_MIN_KEEP}"
put "${DS_AUDIT_ROOT}/etc/systemd/journald.conf.d/99-persistent.conf" "[Journal]
Storage=persistent
SystemMaxUse=500M
MaxRetentionSec=30day"

put "${DS_AUDIT_ROOT}/etc/systemd/journald.conf.d/zz-late.conf" "[Journal]
Storage=volatile"
run check_journal
t_has "a later drop-in wins" "${OUT}" "[WARN] The journal is not persistent (Storage=volatile)"
rm -f "${DS_AUDIT_ROOT}/etc/systemd/journald.conf.d/zz-late.conf"

put "${DS_AUDIT_ROOT}/etc/systemd/journald.conf.d/99-persistent.conf" "[Journal]
#Storage=volatile
;Storage=none
Storage=auto"
rm -rf "${DS_AUDIT_ROOT}/var/log/journal"
run check_journal
t_has "auto without /var/log/journal is memory only" "${OUT}" "[WARN] The journal is in memory only (Storage=auto"
mkdir -p "${DS_AUDIT_ROOT}/var/log/journal/${MID}"
run check_journal
t_has "auto with /var/log/journal is persistent" "${OUT}" "[PASS] The journal is persistent"

put "${DS_AUDIT_ROOT}/etc/systemd/journald.conf.d/99-persistent.conf" "[Journal]
Storage=none"
run check_journal
t_has "Storage=none warns" "${OUT}" "[WARN] The journal is not persistent (Storage=none)"
put "${DS_AUDIT_ROOT}/etc/systemd/journald.conf.d/99-persistent.conf" "[Journal]
Storage=sometimes"
run check_journal
t_has "an unknown value is a note" "${OUT}" "[INFO] The journal's Storage setting is sometimes"

# On a Pi (no DS_AUDIT_ROOT) the merged configuration comes from systemd-analyze
state systemd-analyze.out "# /etc/systemd/journald.conf
[Journal]
#Storage=auto
Storage=volatile

# /etc/systemd/journald.conf.d/99-persistent.conf
[Journal]
Storage=persistent
SystemMaxUse=500M"
CAT_OUT=$(DS_AUDIT_ROOT="" bash -c 'source "$1"; journal_setting Storage; journal_setting SystemMaxUse' _ "${T_PI}/pi-audit.sh")
t_eq "systemd-analyze cat-config: the last value wins" "${CAT_OUT}" "persistent
500M"

#===============================================================================
t_section "Raspberry Pi Connect"
#===============================================================================
reset
run check_rpi_connect
t_has "not installed" "${OUT}" "[PASS] Raspberry Pi Connect is not installed"
counts "not installed" 1 0 0

: >"${FAKE_STATE}/pkg.rpi-connect-lite"
run check_rpi_connect
t_has "installed but off" "${OUT}" "[PASS] Raspberry Pi Connect is installed (rpi-connect-lite) but off"
counts "installed but off" 1 0 0

: >"${FAKE_STATE}/proc.rpi-connectd"
run check_rpi_connect
t_has "a running daemon warns" "${OUT}" "[WARN] Raspberry Pi Connect is running (rpi-connectd)"
t_has "the fix turns it off" "${OUT}" "rpi-connect off"
counts "running" 0 1 0
rm -f "${FAKE_STATE}/proc.rpi-connectd"

mkdir -p "${HOME}/.config/systemd/user/default.target.wants"
ln -s /usr/lib/systemd/user/rpi-connect.service "${HOME}/.config/systemd/user/default.target.wants/rpi-connect.service"
run check_rpi_connect
t_has "an enabled user unit warns" "${OUT}" "[WARN] Raspberry Pi Connect is enabled (rpi-connect.service)"
: >"${FAKE_STATE}/proc.rpi-connectd"
run check_rpi_connect
t_has "enabled and running" "${OUT}" "enabled (rpi-connect.service) and running (rpi-connectd)"
rm -f "${FAKE_STATE}/proc.rpi-connectd" "${HOME}/.config/systemd/user/default.target.wants/rpi-connect.service"

state enabled.rpi-connect-lite.service enabled
run check_rpi_connect
t_has "a system unit that is enabled warns" "${OUT}" "[WARN] Raspberry Pi Connect is enabled (rpi-connect-lite.service)"
state enabled.rpi-connect-lite.service disabled
run check_rpi_connect
t_has "a disabled unit is off" "${OUT}" "[PASS] Raspberry Pi Connect is installed (rpi-connect-lite) but off"

# Connect's units are per user: a daemon turned on for another account, or by the watcher .path
# unit that starts it with a screen-sharing session, is as much an open path as the Pi user's own
state enabled.rpi-connect-wayvnc-watcher.path enabled
run check_rpi_connect
t_has "the watcher .path unit enabled system-wide warns" "${OUT}" "[WARN] Raspberry Pi Connect is enabled (rpi-connect-wayvnc-watcher.path)"
state enabled.rpi-connect-wayvnc-watcher.path disabled

mkdir -p "${HOME}/.config/systemd/user/default.target.wants"
ln -s /usr/lib/systemd/user/rpi-connect-wayvnc-watcher.path "${HOME}/.config/systemd/user/default.target.wants/rpi-connect-wayvnc-watcher.path"
run check_rpi_connect
t_has "a .path unit linked for this user warns" "${OUT}" "[WARN] Raspberry Pi Connect is enabled (rpi-connect-wayvnc-watcher.path)"
t_lacks "this user's own link needs no owner" "${OUT}" " for "
rm -f "${HOME}/.config/systemd/user/default.target.wants/rpi-connect-wayvnc-watcher.path"

OTHER_WANTS="${DS_AUDIT_ROOT}/home/olduser/.config/systemd/user/default.target.wants"
mkdir -p "${OTHER_WANTS}"
ln -s /usr/lib/systemd/user/rpi-connect.service "${OTHER_WANTS}/rpi-connect.service"
run check_rpi_connect
t_has "another user's enabled Connect is found, with the user named" "${OUT}" "[WARN] Raspberry Pi Connect is enabled (rpi-connect.service for olduser)"
counts "another user's Connect" 0 1 0
rm -f "${OTHER_WANTS}/rpi-connect.service"
ln -s /usr/lib/systemd/user/rpi-connect-wayvnc-watcher.path "${OTHER_WANTS}/rpi-connect-wayvnc-watcher.path"
run check_rpi_connect
t_has "and so is another user's .path unit" "${OUT}" "[WARN] Raspberry Pi Connect is enabled (rpi-connect-wayvnc-watcher.path for olduser)"
rm -f "${OTHER_WANTS}/rpi-connect-wayvnc-watcher.path"
ln -s /usr/lib/systemd/user/unrelated.service "${OTHER_WANTS}/unrelated.service"
run check_rpi_connect
t_lacks "another user's unrelated units are not Connect" "${OUT}" "[WARN]"
rm -f "${OTHER_WANTS}/unrelated.service"

mkdir -p "${DS_AUDIT_ROOT}/root/.config/systemd/user/default.target.wants" "${DS_AUDIT_ROOT}/etc/systemd/user/default.target.wants"
ln -s /usr/lib/systemd/user/rpi-connect.service "${DS_AUDIT_ROOT}/root/.config/systemd/user/default.target.wants/rpi-connect.service"
run check_rpi_connect
t_has "root's own link is named too" "${OUT}" "enabled (rpi-connect.service for root)"
rm -f "${DS_AUDIT_ROOT}/root/.config/systemd/user/default.target.wants/rpi-connect.service"
ln -s /usr/lib/systemd/user/rpi-connect.service "${DS_AUDIT_ROOT}/etc/systemd/user/default.target.wants/rpi-connect.service"
run check_rpi_connect
t_has "a link for every user is named as such" "${OUT}" "enabled (rpi-connect.service for all users)"
rm -f "${DS_AUDIT_ROOT}/etc/systemd/user/default.target.wants/rpi-connect.service"

# Without root the other homes may not be readable: an installed, switched-off Connect says so
# rather than claiming every account was looked at
ROOT_ACCESS=denied
run check_rpi_connect
t_has "no root: the pass says other users' homes were not read" "${OUT}" "but off for this user and system-wide (other users' homes need root"
counts "no root, nothing found" 1 0 0
ROOT_ACCESS=allowed
run check_rpi_connect
t_has "with root the claim is plain" "${OUT}" "[PASS] Raspberry Pi Connect is installed (rpi-connect-lite) but off"
t_lacks "and carries no caveat" "${OUT}" "need root"
rm -rf "${DS_AUDIT_ROOT:?}/home" "${DS_AUDIT_ROOT:?}/root" "${DS_AUDIT_ROOT:?}/etc/systemd"
run check_rpi_connect
t_has "no other home to read, no caveat needed" "${OUT}" "[PASS] Raspberry Pi Connect is installed (rpi-connect-lite) but off"

#===============================================================================
t_section "UFW rule for port 3000"
#===============================================================================
ufw_status() {
    state ufw.status "Status: active

To                         Action      From
--                         ------      ----
$1"
}
reset
HIDDEN="ufw"
run check_ufw_stale_port
t_has "no ufw" "${OUT}" "[INFO] ufw is not installed"
HIDDEN=""
run check_ufw_stale_port
t_has "ufw inactive" "${OUT}" "[INFO] UFW is not active"
ROOT_ACCESS=denied
ufw_status "22/tcp                     ALLOW       Anywhere"
run check_ufw_stale_port
t_has "rules unreadable without root" "${OUT}" "[INFO] Could not read the firewall rules"
t_lacks "unreadable firewall rules are not reported as clear" "${OUT}" "[PASS] No UFW rule opens port 3000"
ROOT_ACCESS=allowed

ufw_status "8443,8080/tcp              ALLOW       Anywhere"
run check_ufw_stale_port
t_has "a comma-separated allow rule that excludes 3000 passes" "${OUT}" "[PASS] No UFW rule opens port 3000"
t_lacks "a comma-separated allow rule that excludes 3000 is not warned" "${OUT}" "[WARN] UFW has an allow rule for port 3000"

ufw_status "22/tcp                     ALLOW       Anywhere
8443/tcp                   ALLOW       Anywhere                   # Bridge
8443,8080/tcp              ALLOW       Anywhere
18080                      ALLOW       Anywhere
13000                      ALLOW       Anywhere
30000/tcp                  ALLOW       Anywhere
2000:2999/tcp              ALLOW       Anywhere
3001:3010/tcp              ALLOW       Anywhere
3000                       ALLOW OUT   Anywhere
3000                       ALLOW FWD   Anywhere
3000:3010/tcp              ALLOW FWD   Anywhere
9050/tcp                   ALLOW       192.0.2.0/24"
run check_ufw_stale_port
t_has "ports that only contain 3000" "${OUT}" "[PASS] No UFW rule opens port 3000"
counts "18080, 13000, 30000, ranges that stop short of 3000, OUT and FWD" 1 0 0

for rule in \
    "3000                       ALLOW       Anywhere" \
    "3000/tcp                   ALLOW       Anywhere" \
    "3000 (v6)                  ALLOW       Anywhere (v6)" \
    "3000/tcp on eth0           ALLOW       Anywhere" \
    "3000,9050/tcp              ALLOW       192.0.2.0/24" \
    "3000/tcp                   LIMIT       Anywhere"; do
    ufw_status "22/tcp                     ALLOW       Anywhere
${rule}"
    run check_ufw_stale_port
    t_has "stale 3000 is found: ${rule%% *}${rule:0:30}" "${OUT}" "[WARN] UFW has an allow rule for port 3000"
done
t_has "the fix says update.sh removes it" "${OUT}" "./update.sh removes a rule for port 3000 alone"

# A range that includes 3000 opens it as well: 3000:3010/tcp, 2000:3000/tcp, 2990:3010/tcp. update.sh does
# not delete a range (it would close the other ports in it), so the fix says that and what to do by hand.
for rule in \
    "3000:3010/tcp              ALLOW       Anywhere" \
    "2000:3000/tcp              ALLOW       Anywhere" \
    "2990:3010/tcp              ALLOW       192.0.2.0/24" \
    "3000:3010/tcp (v6)         ALLOW       Anywhere (v6)" \
    "3000:3010/udp on eth0      ALLOW       Anywhere" \
    "8443,2990:3010/tcp         ALLOW       Anywhere" \
    "03000:03010/tcp            ALLOW       Anywhere" \
    "3000:3010/tcp              LIMIT       Anywhere"; do
    ufw_status "22/tcp                     ALLOW       Anywhere
${rule}"
    run check_ufw_stale_port
    t_has "a range that includes 3000 is found: ${rule:0:30}" "${OUT}" "[WARN] UFW has an allow rule for a port range that includes 3000"
    t_lacks "and is not called a rule for 3000 alone: ${rule:0:30}" "${OUT}" "[WARN] UFW has an allow rule for port 3000"
    counts "a range that includes 3000: ${rule:0:30}" 0 1 0
done
t_has "the fix says update.sh leaves a range alone" "${OUT}" "./update.sh leaves a range alone"
ufw_status "22/tcp                     ALLOW       Anywhere
3000/tcp                   ALLOW       Anywhere
3000:3010/tcp              ALLOW       Anywhere"
run check_ufw_stale_port
t_has "the rule for 3000 and the range are both reported" "${OUT}" "[WARN] UFW has an allow rule for port 3000,"
t_has "and the range" "${OUT}" "[WARN] UFW has an allow rule for a port range that includes 3000"
counts "two findings" 0 2 0

#===============================================================================
t_section "SSH X11 forwarding"
#===============================================================================
reset
state sshd.T "x11forwarding no
pubkeyauthentication yes"
run check_ssh_x11
t_has "sshd -T says no" "${OUT}" "[PASS] SSH X11 forwarding is off"
state sshd.T "x11forwarding yes"
run check_ssh_x11
t_has "sshd -T says yes" "${OUT}" "[WARN] SSH X11 forwarding is on"
t_has "the fix names the drop-in" "${OUT}" "99-hardening.conf"
rm -f "${FAKE_STATE}/sshd.T"

ROOT_ACCESS=denied
put "${DS_AUDIT_ROOT}/etc/ssh/sshd_config" "Include /etc/ssh/sshd_config.d/*.conf
X11Forwarding yes
PasswordAuthentication no"
run check_ssh_x11
t_has "no drop-in: the file's yes" "${OUT}" "[WARN] SSH X11 forwarding is on"
put "${DS_AUDIT_ROOT}/etc/ssh/sshd_config.d/99-hardening.conf" "X11Forwarding no"
run check_ssh_x11
t_has "the Include is at the top, so the drop-in wins" "${OUT}" "[PASS] SSH X11 forwarding is off"
put "${DS_AUDIT_ROOT}/etc/ssh/sshd_config" "X11Forwarding yes
Include /etc/ssh/sshd_config.d/*.conf"
run check_ssh_x11
t_has "an Include below the setting loses: first value wins" "${OUT}" "[WARN] SSH X11 forwarding is on"
put "${DS_AUDIT_ROOT}/etc/ssh/sshd_config" "Include sshd_config.d/*.conf
x11forwarding=yes"
run check_ssh_x11
t_has "a relative Include is relative to /etc/ssh" "${OUT}" "[PASS] SSH X11 forwarding is off"
rm -rf "${DS_AUDIT_ROOT}/etc/ssh/sshd_config.d"
put "${DS_AUDIT_ROOT}/etc/ssh/sshd_config" "X11forwarding=Yes"
run check_ssh_x11
t_has "keyword case, = and Yes" "${OUT}" "[WARN] SSH X11 forwarding is on"
put "${DS_AUDIT_ROOT}/etc/ssh/sshd_config" "#X11Forwarding yes
PasswordAuthentication no"
run check_ssh_x11
t_has "a commented line is ignored: sshd's default is no" "${OUT}" "[PASS] SSH X11 forwarding is off"
put "${DS_AUDIT_ROOT}/etc/ssh/sshd_config" "PasswordAuthentication no
Match User kiosk
    X11Forwarding yes"
run check_ssh_x11
t_has "a Match block is not the global setting" "${OUT}" "[PASS] SSH X11 forwarding is off"
rm -f "${DS_AUDIT_ROOT}/etc/ssh/sshd_config"
run check_ssh_x11
t_has "no readable configuration" "${OUT}" "[INFO] Could not read"
ROOT_ACCESS=allowed
HIDDEN="sshd"
run check_ssh_x11
t_has "no sshd at all" "${OUT}" "[INFO] sshd is not installed"

#===============================================================================
t_section "ModemManager"
#===============================================================================
reset
run check_modemmanager
t_has "not installed" "${OUT}" "[PASS] ModemManager is not installed"
state enabled.ModemManager.service enabled
state active.ModemManager.service active
run check_modemmanager
t_has "enabled and active warns" "${OUT}" "[WARN] ModemManager is active (enabled)"
state active.ModemManager.service inactive
run check_modemmanager
t_has "enabled warns" "${OUT}" "[WARN] ModemManager is inactive (enabled)"
state enabled.ModemManager.service disabled
run check_modemmanager
t_has "disabled and stopped passes" "${OUT}" "[PASS] ModemManager is off (disabled)"
counts "disabled" 1 0 0

#===============================================================================
t_section "throttling, NVMe and EEPROM"
#===============================================================================
reset
HIDDEN="vcgencmd"
run check_throttling
t_has "no vcgencmd" "${OUT}" "[INFO] Throttling and under-voltage were not checked"
HIDDEN=""
state throttled 0x0
run check_throttling
t_has "no flags" "${OUT}" "[PASS] No under-voltage or throttling since boot"
state throttled 0x50005
run check_throttling
t_has "flags now" "${OUT}" "[WARN] The Pi is throttled right now: under-voltage, throttled (0x50005)"
state throttled 0x50000
run check_throttling
t_has "flags since boot only" "${OUT}" "[WARN] Since boot the Pi has had: under-voltage, throttled (0x50000); it is not happening now"
state throttled 0x80008
run check_throttling
t_has "soft temperature limit" "${OUT}" "soft temperature limit"
state throttled 0x20000
run check_throttling
t_has "frequency capped since boot" "${OUT}" "Arm frequency capped"
state throttled garbage
run check_throttling
t_has "unreadable flags" "${OUT}" "[INFO] Could not read the throttling flags"

# /dev/vcio is root-only on the live Pi, so the fake vcgencmd answers a call made as root and
# refuses a bare one: every check above read the flags through run_root, which is the fix. These
# say it on purpose, and that a Pi where root is not available says so instead of guessing.
reset
state throttled 0x0
ROOT_ACCESS=denied
run check_throttling
t_has "root-only device and no root: a note" "${OUT}" "[INFO] Could not read the throttling flags"
t_has "it says root is what is missing" "${OUT}" "needs root here"
t_lacks "it is not reported as healthy" "${OUT}" "[PASS]"
counts "an unreadable device" 0 0 0
ROOT_ACCESS=allowed
run check_throttling
t_has "with root the flags are read" "${OUT}" "[PASS] No under-voltage or throttling since boot"
state throttled 0x50005
run check_throttling
t_has "and a flag that is set is reported, not hidden by the permission" "${OUT}" "[WARN] The Pi is throttled right now: under-voltage, throttled (0x50005)"
ROOT_ACCESS=denied
: >"${FAKE_STATE}/vcgencmd.open"
run check_throttling
t_has "a user who can read the device (the video group) needs no root" "${OUT}" "[WARN] The Pi is throttled right now: under-voltage, throttled (0x50005)"
ROOT_ACCESS=allowed

SMART_OK="smartctl 7.4 2023-08-01 r5530 [aarch64-linux-6.12] (local build)
=== START OF SMART DATA SECTION ===
SMART overall-health self-assessment test result: PASSED

SMART/Health Information (NVMe Log 0x02)
Critical Warning:                   0x00
Temperature:                        38 Celsius
Available Spare:                    100%
Available Spare Threshold:          10%
Percentage Used:                    2%
Data Units Read:                    1,234,567 [632 GB]
Media and Data Integrity Errors:    0
Error Information Log Entries:      0"
mkdir -p "${DS_AUDIT_ROOT}/dev"
: >"${DS_AUDIT_ROOT}/dev/nvme0"
state smartctl.out "${SMART_OK}"
run check_nvme
t_has "healthy NVMe (smartctl)" "${OUT}" "[PASS] NVMe nvme0 SMART is healthy (via smartctl): 2% of its endurance used, 0 media errors, available spare 100%"
state smartctl.rc 64
run check_nvme
t_has "smartctl's exit status bits are ignored" "${OUT}" "[PASS] NVMe nvme0 SMART is healthy"
rm -f "${FAKE_STATE}/smartctl.rc"
t_lacks "no model or serial number is printed" "${OUT}" "Samsung"

state smartctl.out "${SMART_OK/0x00/0x04}"
run check_nvme
t_has "critical warning in hex fails" "${OUT}" "[FAIL] NVMe nvme0 reports a critical warning (0x04)"
state smartctl.out "${SMART_OK/PASSED/FAILED!}"
run check_nvme
t_has "a failed assessment fails" "${OUT}" "[FAIL] NVMe nvme0 SMART health assessment: FAILED!"
state smartctl.out "${SMART_OK/Available Spare:                    100%/Available Spare:                    5%}"
run check_nvme
t_has "spare below its threshold fails" "${OUT}" "[FAIL] NVMe nvme0's available spare (5%) is below its threshold (10%)"
state smartctl.out "${SMART_OK/Integrity Errors:    0/Integrity Errors:    3}"
run check_nvme
t_has "media errors warn" "${OUT}" "[WARN] NVMe nvme0 has logged 3 media and data integrity errors"
state smartctl.out "${SMART_OK/Percentage Used:                    2%/Percentage Used:                    93%}"
run check_nvme
t_has "endurance nearly used up warns" "${OUT}" "[WARN] NVMe nvme0 has used 93% of its rated endurance"

# A reading that lacks a value the verdict rests on is never a pass, and the counters smartctl
# groups by thousands are numbers
state smartctl.out "${SMART_OK/Integrity Errors:    0/Integrity Errors:    1,234}"
run check_nvme
t_has "a counter written 1,234 is read as 1234" "${OUT}" "[WARN] NVMe nvme0 has logged 1234 media and data integrity errors"
t_lacks "and it is not reported as healthy" "${OUT}" "[PASS]"
state smartctl.out "$(grep -v '^Percentage Used' <<<"${SMART_OK}")"
run check_nvme
t_has "without the endurance line the reading is incomplete" "${OUT}" "[WARN] NVMe nvme0's SMART reading (via smartctl) is incomplete - missing: percentage used - so its health is not judged"
t_lacks "an incomplete reading is not a pass" "${OUT}" "[PASS]"
counts "an incomplete reading" 0 1 0
state smartctl.out "$(grep -v '^Available Spare Threshold' <<<"${SMART_OK}")"
run check_nvme
t_has "without the spare threshold the spare cannot be judged" "${OUT}" "missing: spare threshold"
state smartctl.out "SMART overall-health self-assessment test result: PASSED"
run check_nvme
t_has "only the verdict line: all the numbers are missing" "${OUT}" "missing: critical warning, percentage used, available spare, spare threshold, media errors"
state smartctl.out "$(grep -v '^SMART overall-health' <<<"${SMART_OK}")"
run check_nvme
t_has "smartctl without its verdict line" "${OUT}" "missing: health assessment"
state smartctl.out "${SMART_OK/Percentage Used:                    2%/Percentage Used:                    n/a}"
run check_nvme
t_has "a value that is not a number counts as missing" "${OUT}" "missing: percentage used"
state smartctl.out "Critical Warning:                   0x04"
run check_nvme
t_has "a critical warning still fails when the rest is missing" "${OUT}" "[FAIL] NVMe nvme0 reports a critical warning (0x04)"
t_lacks "and is not also called incomplete" "${OUT}" "incomplete"
state smartctl.out "${SMART_OK}"

HIDDEN="smartctl"
state nvme.out "Smart Log for NVME device:nvme0 namespace-id:ffffffff
critical_warning			: 0
temperature				: 38 C (311 Kelvin)
available_spare				: 100%
available_spare_threshold		: 10%
percentage_used				: 1%
media_errors				: 0"
run check_nvme
t_has "nvme-cli is the fallback" "${OUT}" "[PASS] NVMe nvme0 SMART is healthy (via nvme-cli): 1% of its endurance used"
state nvme.out "critical_warning			: 0"
run check_nvme
t_has "a short nvme-cli log is incomplete" "${OUT}" "NVMe nvme0's SMART reading (via nvme-cli) is incomplete - missing: percentage used, available spare, spare threshold, media errors"
state nvme.out "Smart Log for NVME device:nvme0 namespace-id:ffffffff
critical_warning			: 0
temperature				: 38 C (311 Kelvin)
available_spare				: 100%
available_spare_threshold		: 10%
percentage_used				: 1%
media_errors				: 0"
state nvme.out "$(<"${FAKE_STATE}/nvme.out")
critical_warning			: 0"
state nvme.out "critical_warning			: 4
available_spare				: 100%
available_spare_threshold		: 10%
percentage_used				: 1%
media_errors				: 0"
run check_nvme
t_has "nvme-cli prints the critical warning in decimal" "${OUT}" "[FAIL] NVMe nvme0 reports a critical warning (4)"
HIDDEN="smartctl nvme"
run check_nvme
t_has "neither tool" "${OUT}" "[INFO] NVMe SMART was not checked: neither smartctl nor nvme is installed"
HIDDEN=""
rm -f "${FAKE_STATE}/smartctl.out" "${FAKE_STATE}/nvme.out"
run check_nvme
t_has "unreadable SMART data degrades to a note" "${OUT}" "[INFO] Could not read nvme0's SMART data"
rm -f "${DS_AUDIT_ROOT}/dev/nvme0"
run check_nvme
t_has "no NVMe drive" "${OUT}" "[INFO] No NVMe drive found"

state eeprom.out "BOOTLOADER: up to date
   CURRENT: Thu 12 Dec 2024 02:07:09 PM UTC (1733926029)
    LATEST: Thu 12 Dec 2024 02:07:09 PM UTC (1733926029)
   RELEASE: default (/usr/lib/firmware/raspberrypi/bootloader-2712/default)"
run check_eeprom
t_has "EEPROM up to date" "${OUT}" "[PASS] The EEPROM bootloader is up to date (Thu 12 Dec 2024 02:07:09 PM UTC (1733926029))"
state eeprom.out "BOOTLOADER: update available
   CURRENT: Thu 12 Dec 2024 02:07:09 PM UTC (1733926029)
    LATEST: Fri 13 Dec 2024 02:07:09 PM UTC (1734012429)"
run check_eeprom
t_has "an EEPROM update is only reported" "${OUT}" "[INFO] An EEPROM bootloader update is available"
t_lacks "an available update is not a warning" "${OUT}" "[WARN]"
t_has "applying it is left to the owner" "${OUT}" "no script here applies it"
CALLS=$(calls)
t_lacks "rpi-eeprom-update is never run with -a" "${CALLS}" "rpi-eeprom-update -a"
t_lacks "rpi-eeprom-update is never run with an option" "${CALLS}" "rpi-eeprom-update -"
HIDDEN="rpi-eeprom-update"
run check_eeprom
t_has "no rpi-eeprom-update" "${OUT}" "[INFO] The EEPROM version was not checked"
HIDDEN=""
rm -f "${FAKE_STATE}/eeprom.out"
run check_eeprom
t_has "no answer" "${OUT}" "[INFO] Could not read the EEPROM state"

#===============================================================================
t_section "Unbound without a shell"
#===============================================================================
UB="internet-monitoring-unbound-1"
unbound_live() {
    reset
    CONTAINER_TABLE="${UB}|internet-monitoring|unbound|running|Up 2 hours (healthy)
pihole|pihole|pihole|running|Up 2 hours (healthy)"
    : >"${FAKE_STATE}/docker.noshell.${UB}"
    state "docker.image.${UB}" "klutchell/unbound:1.26.3"
    state "docker.mounts.${UB}" "/etc/localtime
/etc/unbound/custom.conf.d"
    state docker.exec.unbound-checkconf "unbound-checkconf: no errors in /etc/unbound/unbound.conf"
    state docker.exec.unbound-checkconf.tcp-idle-timeout "120000"
    state docker.exec.unbound-checkconf.incoming-num-tcp "100"
    state docker.exec.drill ";; ->>HEADER<<- opcode: QUERY, rcode: NOERROR, id: 4242
;; flags: qr rd ra ad ; QUERY: 1, ANSWER: 1, AUTHORITY: 0, ADDITIONAL: 0
;; QUESTION SECTION:
;; cloudflare.com.	IN	A

;; ANSWER SECTION:
cloudflare.com.	300	IN	A	192.0.2.10"
    state docker.logs "[1700000000] unbound[1:0] info: start of service (unbound 1.26.3)."
    state docker.exec.pihole-FTL.dns.upstreams '[ "unbound#5335" ]'
}
unbound_live
run check_unbound
t_has "container is healthy" "${OUT}" "[PASS] Unbound: container ${UB}"
t_has "checkconf of the image's own config" "${OUT}" "[PASS] Unbound configuration is valid (unbound-checkconf)"
t_has "the effective 120000 is accepted" "${OUT}" "[PASS] Unbound tcp-idle-timeout is 120000 ms (120 s)"
t_has "incoming-num-tcp" "${OUT}" "[PASS] Unbound incoming-num-tcp is 100"
t_has "resolves" "${OUT}" "[PASS] Unbound resolves names"
t_has "validates DNSSEC" "${OUT}" "[PASS] Unbound validates DNSSEC"
t_has "publishes nothing" "${OUT}" "[PASS] Unbound publishes no port"
t_has "Pi-hole's upstream" "${OUT}" "[PASS] Pi-hole uses Unbound as its upstream"
t_lacks "no old-image warning" "${OUT}" "no longer maintained"
t_lacks "no shim note without the shim" "${OUT}" "audit shim"
counts "the live Unbound" 9 0 0
CALLS=$(calls)
t_has "checkconf runs the binary on the image's config path" "${CALLS}" "exec ${UB} unbound-checkconf /etc/unbound/unbound.conf"
t_has "drill: -p 5335 before @server" "${CALLS}" "exec ${UB} drill -p 5335 -D @127.0.0.1 cloudflare.com A"
t_lacks "no shell is ever run in Unbound (sh)" "${CALLS}" "exec ${UB} sh"
t_lacks "no shell is ever run in Unbound (bash)" "${CALLS}" "exec ${UB} bash"
t_lacks "no mvance path is read" "${CALLS}" "/opt/unbound"
t_lacks "the drill server is never first" "${CALLS}" "@127.0.0.1 -p"

state "docker.mounts.${UB}" "/etc/localtime
/etc/unbound/custom.conf.d
/opt/unbound/etc/unbound/unbound.conf"
run check_unbound
t_has "the old audit shim is only a note" "${OUT}" "[INFO] Unbound's container still mounts the old audit shim"
counts "with the shim mounted" 9 0 0

unbound_live
state "docker.image.${UB}" "mvance/unbound-rpi:1.22.0"
run check_unbound
t_has "the old image warns" "${OUT}" "[WARN] Unbound still runs mvance/unbound-rpi:1.22.0"
t_has "update.sh is the fix" "${OUT}" "./update.sh moves it over"
CALLS=$(calls)
t_has "the old image is checked at its own path" "${CALLS}" "unbound-checkconf /opt/unbound/etc/unbound/unbound.conf"

unbound_live
state docker.exec.unbound-checkconf "[1700000000] unbound-checkconf[1:0] error: unknown keyword 'bogus-option'
unbound-checkconf: 1 errors in /etc/unbound/unbound.conf"
state docker.exec.unbound-checkconf.rc 1
run check_unbound
t_has "an invalid config fails" "${OUT}" "[FAIL] Unbound configuration is not valid: unbound-checkconf: 1 errors"
# shellcheck disable=SC2088  # the literal text of a fix hint, not a path
t_has "the fix names the shipped file" "${OUT}" "~/internet-monitoring/unbound/custom.conf.d/deathstar.conf"
t_lacks "the fix does not name the old file" "${OUT}" "internet-monitoring/unbound/unbound.conf"

unbound_live
state docker.exec.unbound-checkconf.tcp-idle-timeout "500"
run check_unbound
t_has "under a second warns" "${OUT}" "[WARN] Unbound tcp-idle-timeout is 500"
state docker.exec.unbound-checkconf.tcp-idle-timeout "300000"
run check_unbound
t_has "300000 passes too" "${OUT}" "[PASS] Unbound tcp-idle-timeout is 300000 ms (300 s)"

unbound_live
state docker.exec.drill "$(sed 's/ra ad ;/ra ;/' "${FAKE_STATE}/docker.exec.drill")"
run check_unbound
t_has "no ad flag warns" "${OUT}" "[WARN] Unbound's answer was not DNSSEC-validated"
state docker.exec.drill ";; ->>HEADER<<- opcode: QUERY, rcode: SERVFAIL, id: 1
;; flags: qr rd ra ; QUERY: 1, ANSWER: 0"
run check_unbound
t_has "SERVFAIL fails" "${OUT}" "[FAIL] Unbound does not resolve names"
rm -f "${FAKE_STATE}/docker.exec.drill"
run check_unbound
t_has "no drill is a note" "${OUT}" "[INFO] Could not ask Unbound: its container has no drill command"

unbound_live
state "docker.port.${UB}" "5335/tcp -> 0.0.0.0:5335"
run check_unbound
t_has "published on all interfaces warns" "${OUT}" "[WARN] Unbound is published on 0.0.0.0:5335"
unbound_live
state "docker.port.${UB}" "5335/udp -> 0.0.0.0:5335"
run check_unbound
t_has "UDP-only publication is reported" "${OUT}" "[WARN] Unbound is published on UDP"
t_lacks "UDP-only publication is not treated as private" "${OUT}" "[PASS] Unbound publishes no port"
state "docker.port.${UB}" "5335/tcp -> 127.0.0.1:5335"
run check_unbound
t_has "published on loopback is a note" "${OUT}" "[INFO] Unbound is published on 127.0.0.1:5335"

# TCP and UDP decide the scope together: a resolver answering UDP on every interface is reachable, however its
# TCP port is bound
unbound_live
state "docker.port.${UB}" $'5335/tcp -> 127.0.0.1:5335\n5335/udp -> 0.0.0.0:5335'
run check_unbound
t_has "TCP on loopback with UDP on all interfaces warns" "${OUT}" "[WARN] Unbound is published on"
t_has "naming the reachable listener" "${OUT}" "UDP 0.0.0.0:5335"
t_has "other hosts can query it" "${OUT}" "other hosts can query it"
t_lacks "it is not called harmless" "${OUT}" "harmless"
t_has "with the fix" "${OUT}" "[FIX] Remove the ports: lines of the unbound service"
unbound_live
state "docker.port.${UB}" $'5335/tcp -> 127.0.0.1:5335\n5335/udp -> 192.0.2.5:5335'
run check_unbound
t_has "TCP on loopback with UDP on one address warns" "${OUT}" "[WARN] Unbound is published on"
unbound_live
state "docker.port.${UB}" $'5335/tcp -> 127.0.0.1:5335\n5335/udp -> 127.0.0.1:5335'
run check_unbound
t_has "both on loopback stay a note" "${OUT}" "[INFO] Unbound is published on TCP 127.0.0.1:5335; UDP 127.0.0.1:5335 - harmless"
t_lacks "without a warning" "${OUT}" "[WARN] Unbound is published"

#===============================================================================
t_section "Pi-hole blocking and Suricata log sizes"
#===============================================================================
reset
state docker.exec.test ""
state docker.exec.stat "$(date +%s)"
state docker.exec.date "2026-12-19"
state docker.exec.grep "0"
state docker.exec.pihole-FTL.dns.blocking.active "false"
run check_pihole_details pihole
t_has "blocking off is information" "${OUT}" "[INFO] Pi-hole blocking is off (your own switch: shown, never judged or changed)"
t_lacks "blocking off is not a warning" "${OUT}" "[WARN]"
t_lacks "blocking off has no fix" "${OUT}" "[FIX]"
counts "blocking off alone is healthy" 2 0 0
state docker.exec.pihole-FTL.dns.blocking.active "true"
run check_pihole_details pihole
t_has "blocking on is information" "${OUT}" "[INFO] Pi-hole blocking is on (your own switch"
rm -f "${FAKE_STATE}/docker.exec.pihole-FTL.dns.blocking.active"
run check_pihole_details pihole
t_has "unknown blocking state is information" "${OUT}" "[INFO] Could not read whether Pi-hole blocking is on or off"
t_lacks "no call enables blocking" "$(calls)" "enable"

reset
state docker.exec.stat "13631488 /var/log/suricata/eve.json
2048 /var/log/suricata/fast.log
524288 /var/log/suricata/suricata.log
1825361101 /var/log/suricata/stats.log"
run check_suricata_log_sizes suricata
t_has "stats.log at 1.7 GB warns" "${OUT}" "[WARN] Suricata's stats.log is 1740 MiB - nothing is rotating it"
counts "an unrotated stats.log" 0 1 0
state docker.exec.stat "13631488 /var/log/suricata/eve.json
2048 /var/log/suricata/fast.log
524288 /var/log/suricata/suricata.log
8388608 /var/log/suricata/stats.log"
run check_suricata_log_sizes suricata
t_has "rotated logs pass" "${OUT}" "[PASS] Suricata's logs are all under 1024 MiB (the largest is eve.json, 13 MiB)"
rm -f "${FAKE_STATE}/docker.exec.stat"
run check_suricata_log_sizes suricata
t_has "unreadable sizes" "${OUT}" "[INFO] Could not read the sizes of Suricata's logs"

#===============================================================================
t_section "FTL's \"Connection prematurely closed\" lines: a trickle is watched, not a warning"
#===============================================================================
# The count used to warn from the first line. A few dozen a day are background noise, so the warning
# starts at FTL_CLOSED_WARN and the failure at FTL_CLOSED_FAIL.
ftl_case() {
    reset
    state docker.exec.test ""
    state docker.exec.stat "$(date +%s)"
    state docker.exec.date "2026-12-19"
    state docker.exec.pihole-FTL.dns.blocking.active "true"
    state docker.exec.grep "$1"
    run check_pihole_details pihole
}
t_ok "the warning threshold is above a trickle and below the failure threshold" test "${FTL_CLOSED_WARN}" -ge 20 -a "${FTL_CLOSED_WARN}" -lt "${FTL_CLOSED_FAIL}"
ftl_case 0
t_has "none today" "${OUT}" "[PASS] Pi-hole FTL logged no \"Connection prematurely closed\" lines today"
ftl_case 1
t_has "a single line is not a warning" "${OUT}" "[PASS] Pi-hole FTL logged 1 \"Connection prematurely closed\" lines today"
t_lacks "no warning for one line" "${OUT}" "[WARN]"
ftl_case 37
t_has "a trickle is counted and shown" "${OUT}" "[PASS] Pi-hole FTL logged 37 \"Connection prematurely closed\" lines today (the usual trickle"
t_lacks "and is not a warning" "${OUT}" "[WARN]"
t_lacks "or a fix" "${OUT}" "[FIX]"
counts "a trickle is healthy: the gravity age and the count pass, blocking is a note" 2 0 0
ftl_case "${FTL_CLOSED_WARN}"
t_has "exactly at the warning threshold is still a trickle" "${OUT}" "[PASS] Pi-hole FTL logged ${FTL_CLOSED_WARN} "
ftl_case "$((FTL_CLOSED_WARN + 1))"
t_has "one above it warns" "${OUT}" "[WARN] Pi-hole FTL logged $((FTL_CLOSED_WARN + 1)) \"Connection prematurely closed\" lines today (a warning above ${FTL_CLOSED_WARN})"
t_has "with the command to look" "${OUT}" "[FIX] docker exec pihole grep 'Connection prematurely closed'"
ftl_case "${FTL_CLOSED_FAIL}"
t_has "at the failure threshold it is still a warning" "${OUT}" "[WARN] Pi-hole FTL logged ${FTL_CLOSED_FAIL} "
ftl_case "$((FTL_CLOSED_FAIL + 1))"
t_has "above the failure threshold it fails" "${OUT}" "[FAIL] Pi-hole FTL logged $((FTL_CLOSED_FAIL + 1)) \"Connection prematurely closed\" lines today (more than ${FTL_CLOSED_FAIL})"
ftl_case "not a number"
t_has "an unreadable count is a note" "${OUT}" "[INFO] Could not read today's lines of"

#===============================================================================
t_section "Prometheus targets: down is a failure, not scraped yet is a note"
#===============================================================================
# A target scraped hourly (the speedtest) has no health until its first scrape after a restart, and
# Prometheus lists it as "unknown". That is not a fault: only "down" is. When EVERY target is unknown the
# hourly one cannot be the reason (Prometheus scrapes itself at the global interval), so it is a note only
# while Prometheus has just started, and a warning once it has been up longer than the grace.
http_code() { echo 200; }
# the targets for any URL but the runtime information, which is its own file (prom.runtime)
http_body() {
    case "$1" in
        *status/runtimeinfo*) cat "${FAKE_STATE}/prom.runtime" 2>/dev/null || true ;;
        *) cat "${FAKE_STATE}/prom.targets" ;;
    esac
}
# prom_targets job:health ...: what /api/v1/targets?state=active answers
prom_targets() {
    local item sep="" json='{"status":"success","data":{"activeTargets":['
    for item in "$@"; do
        json+="${sep}{\"labels\":{\"job\":\"${item%%:*}\"},\"health\":\"${item#*:}\"}"
        sep=","
    done
    state prom.targets "${json}]}}"
}
# prom_started <seconds ago> [TZ]: what /api/v1/status/runtimeinfo answers for a Prometheus started that long
# ago, as Go writes the time: RFC 3339 with nine fractional digits, "Z" or an offset
prom_started() {
    local when
    if [[ -n "${2:-}" ]]; then
        when="$(TZ="$2" date -d "@$(($(date +%s) - $1))" +%Y-%m-%dT%H:%M:%S.123456789%:z)"
    else
        when="$(date -u -d "@$(($(date +%s) - $1))" +%Y-%m-%dT%H:%M:%S.123456789Z)"
    fi
    state prom.runtime "{\"status\":\"success\",\"data\":{\"startTime\":\"${when}\",\"CWD\":\"/prometheus\"}}"
}
reset
prom_targets ping:up nodeexp:up speedtest:up
run check_monitoring
t_has "all targets up" "${OUT}" "[PASS] All 3 Prometheus targets are up"
counts "all up: ready, targets, Grafana, node exporter" 4 0 0
prom_targets ping:up nodeexp:down speedtest:up
run check_monitoring
t_has "a target that is down fails, and its job is named" "${OUT}" "[FAIL] 1 of 3 Prometheus targets are down (jobs: nodeexp)"
counts "one down" 3 0 1
prom_targets ping:down ping:down nodeexp:down speedtest:up
run check_monitoring
t_has "three down targets are three, with their jobs named once each" "${OUT}" "[FAIL] 3 of 4 Prometheus targets are down (jobs: nodeexp, ping)"
prom_targets ping:up nodeexp:up speedtest:unknown
run check_monitoring
t_lacks "the speedtest waiting for its first scrape is not a failure" "${OUT}" "[FAIL]"
t_has "it is a note that names the job and says why" "${OUT}" "[INFO] 1 of 3 Prometheus targets have not been scraped yet (jobs: speedtest): normal for a target scraped hourly, like the speedtest"
t_has "the targets that were scraped are up" "${OUT}" "[PASS] All 2 Prometheus targets that have been scraped are up"
counts "a waiting target is healthy" 4 0 0
# the hourly target waits whatever the uptime: it is only when nothing at all has been scraped that time matters
prom_started 86400
run check_monitoring
t_lacks "a target waiting next to scraped ones is no warning, however long Prometheus has been up" "${OUT}" "[WARN]"
counts "still healthy after a day" 4 0 0
rm -f "${FAKE_STATE}/prom.runtime"
prom_targets ping:up nodeexp:down speedtest:unknown
run check_monitoring
t_has "a down target still fails next to a waiting one" "${OUT}" "[FAIL] 1 of 3 Prometheus targets are down (jobs: nodeexp)"
t_has "and the waiting one is still a note" "${OUT}" "[INFO] 1 of 3 Prometheus targets have not been scraped yet (jobs: speedtest)"
t_lacks "the waiting job is not counted as down" "${OUT}" "jobs: nodeexp, speedtest"

# every target unknown: a note just after a start, a warning when scraping has not begun
prom_targets speedtest:unknown
prom_started 5
run check_monitoring
t_lacks "just after a start with nothing scraped: no failure" "${OUT}" "[FAIL]"
t_lacks "and no warning" "${OUT}" "[WARN]"
t_lacks "and no claim that targets are up" "${OUT}" "targets are up"
t_has "only the note, which says how long Prometheus has been up" "${OUT}" "[INFO] 1 of 1 Prometheus targets have not been scraped yet (jobs: speedtest): Prometheus started less than a minute ago"
t_has "and when it becomes a warning" "${OUT}" "a warning after 10 minutes"
counts "a fresh start is healthy" 3 0 0
prom_targets ping:unknown nodeexp:unknown prometheus:unknown speedtest:unknown
prom_started $((PROM_FIRST_SCRAPE_GRACE - 10))
run check_monitoring
t_lacks "ten seconds inside the grace it is still only a note" "${OUT}" "[WARN]"
t_has "naming every job" "${OUT}" "[INFO] 4 of 4 Prometheus targets have not been scraped yet (jobs: nodeexp, ping, prometheus, speedtest): Prometheus started 9 minutes ago"
prom_started $((PROM_FIRST_SCRAPE_GRACE + 10))
run check_monitoring
jobs_line="nodeexp, ping, prometheus, speedtest"
warning="[WARN] None of the 4 Prometheus targets has been scraped (jobs: ${jobs_line})"
t_has "ten seconds past the grace it is a warning" "${OUT}" "${warning} although Prometheus has been up for 10 minutes: scraping has not started"
t_has "with where to look" "${OUT}" "[FIX] Open http://<pi>:9090/targets to see why, or: cd ~/internet-monitoring && docker compose logs --tail 50 prometheus"
t_lacks "and it is not also a note" "${OUT}" "[INFO] 4 of 4 Prometheus targets have not been scraped yet"
t_lacks "nor a failure" "${OUT}" "[FAIL]"
counts "past the grace: the warning is counted" 3 1 0
prom_started 10800
run check_monitoring
t_has "a Prometheus that has been up for hours says so" "${OUT}" "although Prometheus has been up for 3 hours: scraping has not started"
prom_started 345600
run check_monitoring
t_has "and for days" "${OUT}" "although Prometheus has been up for 4 days: scraping has not started"
prom_targets speedtest:unknown
prom_started 3600
run check_monitoring
t_has "a stack of one hourly target is the same: nothing at all was scraped for an hour" "${OUT}" "[WARN] None of the 1 Prometheus targets has been scraped"
# the start time as an offset instead of Z (a Prometheus container with a TZ), recent and old
prom_started 60 UTC-2
run check_monitoring
t_has "a recent start written with +02:00 is read as the same moment" "${OUT}" "Prometheus started 1 minute ago"
t_lacks "and is no warning" "${OUT}" "[WARN]"
prom_started 7200 UTC+5
run check_monitoring
t_has "an old start written with -05:00 is read as the same moment" "${OUT}" "although Prometheus has been up for 2 hours"
# no way to tell how long it has been up: staying quiet would hide a Prometheus that never scrapes
rm -f "${FAKE_STATE}/prom.runtime"
run check_monitoring
t_has "no runtime information: a warning, not silence" "${OUT}" "[WARN] None of the 1 Prometheus targets has been scraped (jobs: speedtest) and Prometheus's start time could not be read"
t_has "with the same fix" "${OUT}" "[FIX] Open http://<pi>:9090/targets"
state prom.runtime "not json"
run check_monitoring
t_has "an answer that is not JSON is the same" "${OUT}" "start time could not be read"
state prom.runtime '{"status":"success","data":{"startTime":"yesterday"}}'
run check_monitoring
t_has "a start time that is not a time is the same" "${OUT}" "start time could not be read"
state prom.runtime '{"status":"success","data":{}}'
run check_monitoring
t_has "an answer without a start time is the same" "${OUT}" "start time could not be read"
prom_started -3600
run check_monitoring
t_lacks "a start time in the future (a clock that moved) counts as just started" "${OUT}" "[WARN]"
t_has "and is a note" "${OUT}" "[INFO] 1 of 1 Prometheus targets have not been scraped yet"
# what a down target says is unchanged by any of it
prom_targets nodeexp:down speedtest:unknown
prom_started 7200
run check_monitoring
t_has "down targets next to a waiting one are still the failure" "${OUT}" "[FAIL] 1 of 2 Prometheus targets are down (jobs: nodeexp)"
t_lacks "and the waiting one is not warned about" "${OUT}" "[WARN]"
reset

#===============================================================================
t_section "the Bridge: exactly one copy, started by its full path"
#===============================================================================
# The crontab watchdog finds the Bridge by ${BRIDGE_DIR}/app.py in the process list and starts
# another copy when it does not see one. A Bridge started as "python3 app.py" from its own
# directory is that process the watchdog cannot see: resolving the relative name against the
# directory the process was started in made it look healthy, which is the regression.
# Only the process check is looked at here, so the probes it makes are faked.
BRIDGE_FNS=$(declare -f http_code lan_address tailnet_address)
http_code() { printf '200'; }
lan_address() { :; }
tailnet_address() { :; }
bridge_reset() {
    reset
    HIDDEN="openssl ufw"
    BRIDGE_APP="${BRIDGE_DIR}/app.py"
    put "${BRIDGE_APP}" "# the Bridge"
}
# bridge_ps <line>...: the process table; bridge_cwd <pid> <dir>: where a process was started
bridge_ps() {
    printf '%s\n' "$@" >"${FAKE_STATE}/ps.out"
}
bridge_cwd() {
    mkdir -p "${DS_AUDIT_ROOT}/proc/$1"
    ln -sfn "$2" "${DS_AUDIT_ROOT}/proc/$1/cwd"
}

bridge_reset
bridge_ps "    1 systemd         /sbin/init" " 1234 python3         /usr/bin/python3 ${BRIDGE_APP}"
run check_bridge
t_has "started by the full path: exactly one copy" "${OUT}" "[PASS] Exactly one Bridge process is running, started by its full path (PID 1234)"
t_lacks "and nothing to warn about" "${OUT}" "[WARN]"
counts "the full path, one copy" 3 0 0

bridge_ps " 1234 python          /usr/bin/python ${BRIDGE_DIR}/../network-dashboard/./app.py --port 8443"
run check_bridge
t_has "a path that is not tidy is the same file" "${OUT}" "[PASS] Exactly one Bridge process is running, started by its full path (PID 1234)"

bridge_ps " 1234 python3.13      python3.13 -u ${BRIDGE_APP}"
run check_bridge
t_has "interpreter flags and a versioned python are read" "${OUT}" "started by its full path (PID 1234)"

# The exact regression: a relative app.py in the Bridge's own directory
bridge_ps " 1234 python3         python3 app.py"
bridge_cwd 1234 "${BRIDGE_DIR}"
run check_bridge
t_has "a relative path is reported" "${OUT}" "[WARN] The Bridge (PID 1234) was started by a relative path (app.py), not ${BRIDGE_APP}: the crontab watchdog cannot see it and starts another copy"
t_has "the fix says to start it by its full path" "${OUT}" "Stop it and start it again by its full path"
t_lacks "it is never counted as started by the full path" "${OUT}" "Exactly one Bridge process"
counts "a relative path" 2 1 0
bridge_ps " 1234 python3         python3 ./app.py"
run check_bridge
t_has "./app.py is relative as well" "${OUT}" "[WARN] The Bridge (PID 1234) was started by a relative path (app.py"
bridge_ps " 1234 python3         python3 ../network-dashboard/app.py"
run check_bridge
t_has "so is a path that climbs out and back in" "${OUT}" "was started by a relative path"
t_lacks "and it does not count as the full path" "${OUT}" "Exactly one Bridge process"

# the audit's own directory is no evidence about another process's
bridge_ps " 1234 python3         python3 app.py"
bridge_cwd 1234 "/srv/another-project"
run check_bridge
t_lacks "a relative app.py started somewhere else is not the Bridge" "${OUT}" "relative path"
t_has "so no process is found" "${OUT}" "[WARN] The Bridge answers, but no Python process running ${BRIDGE_APP} was found"
rm -rf "${DS_AUDIT_ROOT}/proc"
OWN_DIR="${PWD}"
cd "${BRIDGE_DIR}" || exit 1
run check_bridge
cd "${OWN_DIR}" || exit 1
t_lacks "run from the Bridge's directory, a process whose start is unknown is still not the Bridge" "${OUT}" "Exactly one Bridge process"
t_has "it is not found at all" "${OUT}" "no Python process running ${BRIDGE_APP} was found"

# a relative copy next to a full-path one is two copies, and the relative one is named
bridge_ps " 1234 python3         ${BRIDGE_APP}" " 2345 python3         python3 app.py"
bridge_cwd 2345 "${BRIDGE_DIR}"
run check_bridge
t_has "two copies: the relative one is reported" "${OUT}" "[WARN] The Bridge (PID 2345) was started by a relative path"
t_has "and the copies are counted" "${OUT}" "[WARN] 2 copies of the Bridge are running (PIDs 1234 2345) - there must be exactly 1"
t_has "the fix lists both" "${OUT}" "ps -fp 1234,2345"
counts "a full-path and a relative copy" 2 2 0
bridge_ps " 1234 python3         ${BRIDGE_APP}" " 2345 python3         ${BRIDGE_APP}"
run check_bridge
t_has "two copies by the full path" "${OUT}" "[WARN] 2 copies of the Bridge are running (PIDs 1234 2345)"
t_lacks "none of them is relative" "${OUT}" "relative path"

# what is not the Bridge
bridge_ps " 1234 bash            bash -c python3 ${BRIDGE_APP}" " 2345 sudo            sudo python3 ${BRIDGE_APP}"
run check_bridge
t_has "a shell or sudo wrapper is not the interpreter" "${OUT}" "[WARN] The Bridge answers, but no Python process running ${BRIDGE_APP} was found"
bridge_ps " 1234 python3         /usr/bin/python3 /srv/another-project/app.py" " 2345 python3         python3 ${BRIDGE_APP}.bak"
run check_bridge
t_has "another project's app.py, and a different file, are not the Bridge" "${OUT}" "no Python process running ${BRIDGE_APP} was found"
bridge_ps " 1234 python3         /usr/bin/python3 -m http.server"
run check_bridge
t_has "a python on something else is not the Bridge" "${OUT}" "no Python process running ${BRIDGE_APP} was found"

# a Bridge that is down and not running is a failure by the port check and a note here
http_code() { printf '000'; }
bridge_ps " 1 systemd         /sbin/init"
run check_bridge
t_has "nothing answers and nothing runs" "${OUT}" "[INFO] No Bridge process is running (looked for python on ${BRIDGE_APP})"
http_code() { printf '200'; }
# without ps there is no verdict on the process either way
HIDDEN="openssl ufw ps"
run check_bridge
t_lacks "no ps: no claim about copies" "${OUT}" "Bridge process"
t_lacks "and no copies counted" "${OUT}" "copies of the Bridge"
t_lacks "and no warning about the process" "${OUT}" "no Python process"
rm -rf "${DS_AUDIT_ROOT}/proc"

#===============================================================================
t_section "the Bridge: check_bridge runs the tab checks"
#===============================================================================
(
    bridge_reset
    for name in cleanup gatekeeper command; do
        eval "check_bridge_${name}() { echo ran-${name}; }"
    done
    check_orphan_watchdog() { echo ran-watchdog; }
    run check_bridge
    printf '%s\n' "${OUT}" >"${T_TMP}/tab-checks"
)
for name in cleanup gatekeeper command watchdog; do
    t_has "check_bridge runs the ${name} check" "$(<"${T_TMP}/tab-checks")" "ran-${name}"
done

#===============================================================================
t_section "the Bridge: its port in a UFW port list"
#===============================================================================
bridge_reset
HIDDEN="openssl"
bridge_ps " 1234 python3         /usr/bin/python3 ${BRIDGE_APP}"
# bridge_rule <rule line of ufw status>
bridge_rule() {
    ufw_status "$1"
    run check_bridge
}
for rule in "8443/tcp                   ALLOW       Anywhere" \
    "8443,8080/tcp              ALLOW       Anywhere" \
    "8080,8443/tcp              ALLOW       192.0.2.0/24" \
    "8443,8080/tcp (v6)         ALLOW       Anywhere (v6)" \
    "8000:9000/tcp              ALLOW       Anywhere" \
    "22,8443/tcp on tailscale0  LIMIT IN    Anywhere" \
    "8443                       ALLOW       Anywhere"; do
    bridge_rule "${rule}"
    t_has "allowed: ${rule%% *}" "${OUT}" "[PASS] UFW allows the Bridge port 8443"
done
for rule in "8080,18443/tcp             ALLOW       Anywhere" \
    "8443/udp                   ALLOW       Anywhere" \
    "8443,8080/udp              ALLOW       Anywhere" \
    "8080,8444/tcp              ALLOW       Anywhere" \
    "8443,8080/tcp              DENY        Anywhere" \
    "8443,8080/tcp              ALLOW OUT   Anywhere"; do
    bridge_rule "${rule}"
    t_has "not allowed: ${rule}" "${OUT}" "[WARN] UFW is active but has no allow rule for the Bridge port 8443"
done
eval "${BRIDGE_FNS}"

#===============================================================================
t_section "piped into a shell, the audit still runs"
#===============================================================================
# PR #5: "bash -s" leaves BASH_SOURCE empty, so the audit ran nothing and exited 0
piped="$(bash -s -- --help <"${T_PI}/pi-audit.sh" 2>&1)"
t_eq "bash -s -- --help succeeds" "$?" 0
t_has "and prints the help" "${piped}" "Usage:"
piped="$(bash -s -- --nonsense <"${T_PI}/pi-audit.sh" 2>&1)"
t_eq "an unknown option is refused, not passed over" "$?" 64

#===============================================================================
t_section "SSH Include files are read in the order sshd reads them"
#===============================================================================
# PR #5 review: compgen answers in directory order, and sshd -T is root-only, so a later file could win
reset
ROOT_ACCESS=denied
put "${DS_AUDIT_ROOT}/etc/ssh/sshd_config" "Include /etc/ssh/sshd_config.d/*.conf"
put "${DS_AUDIT_ROOT}/etc/ssh/sshd_config.d/50-cloud.conf" "X11Forwarding yes"
put "${DS_AUDIT_ROOT}/etc/ssh/sshd_config.d/99-hardening.conf" "X11Forwarding no"
(
    compgen() { command compgen "$@" | sort -r; }
    check_ssh_x11
) >"${T_TMP}/out" 2>&1
t_has "50-cloud.conf is read first, so its yes wins" "$(<"${T_TMP}/out")" "[WARN] SSH X11 forwarding is on"

#===============================================================================
t_section "local AI, Tor and the network scan"
#===============================================================================
OPTIONAL_FNS=$(declare -f listen_addrs http_body)
listen_addrs() { cat "${FAKE_STATE}/ss.$1" 2>/dev/null || true; }
http_body() { cat "${FAKE_STATE}/body" 2>/dev/null || true; }
# Built here, so that no real-looking tailnet address is written into the repository
TS4="100.$((64)).0.7"
TS6="[fd7a:115c:a1e$((0))::7]"
optional_checks() {
    check_local_ai
    check_tor
    check_netscan
}

reset
BRIDGE_DIR="${HOME}/network-dashboard"
NETSCAN_DIR="${HOME}/netscan"
run optional_checks
for part in "Ollama" "The Bridge's Reactor Core tab" "The Bridge's Eye tab" "The Eye's model files" \
    "A local-AI Bridge tab to watch, or its idle watchdog," "Tor" "The nightly network scan"; do
    t_has "absent by choice: ${part}" "${OUT}" "[INFO] ${part} not found - optional, so its absence is not a problem"
done
counts "nothing optional installed" 0 0 0

# optional_live: the layer as the live Pi runs it
optional_live() {
    local file
    reset
    state enabled.ollama.service enabled
    state active.ollama.service active
    state ss.11434 "127.0.0.1:11434"
    state body '{"models":[{"name":"qwen3:4b-instruct-2507-q4_K_M","model":"qwen3:4b-instruct-2507-q4_K_M"}]}'
    put "${BRIDGE_DIR}/index.html" '<button data-tab="reactor">R</button><button data-tab="eye">E</button>'
    put "${BRIDGE_DIR}/reactor.py" "# reactor"
    put "${BRIDGE_DIR}/eye.py" "# eye"
    while IFS= read -r file; do
        put "${BRIDGE_DIR}/${file}" "model"
    done <<<"${EYE_ASSETS}"
    state crontab "* * * * * /usr/bin/python3 ${BRIDGE_DIR}/eye_cleanup.py >>${BRIDGE_DIR}/eye-cleanup.log 2>&1
0 3 * * * ${NETSCAN_DIR}/nightly-scan.sh"
    state enabled.tor.service enabled
    state active.tor.service active
    state unit.tor@default.service ""
    state active.tor@default.service active
    state ss.9050 "127.0.0.1:9050
[::1]:9050
${TS4}:9050
${TS6}:9050"
    put "${DS_AUDIT_ROOT}/etc/tor/torrc" "SocksPort 127.0.0.1:9050
#ORPort 9001
ORPort 0"
    put "${NETSCAN_DIR}/scans/scan-20260101.xml" "<nmaprun/>"
}

optional_live
run optional_checks
t_lacks "the live layer: no warning" "${OUT}" "[WARN]"
t_lacks "the live layer: no failure" "${OUT}" "[FAIL]"
counts "the live layer" 12 0 0

optional_live
state ss.11434 "0.0.0.0:11434"
run check_local_ai
t_has "Ollama beyond localhost fails" "${OUT}" "[FAIL] Ollama is reachable beyond localhost (0.0.0.0:11434)"
optional_live
state body '{"models":[{"name":"other:latest"}]}'
run check_local_ai
t_has "a missing model warns" "${OUT}" "[WARN] Ollama does not have the model qwen3:4b-instruct-2507-q4_K_M"
optional_live
state active.ollama.service inactive
state ss.11434 ""
run check_local_ai
t_has "a stopped Ollama warns" "${OUT}" "[WARN] ollama.service is inactive and enabled"
t_has "and its bind is not claimed" "${OUT}" "[WARN] Nothing listens on port 11434"
optional_live
rm -f "${FAKE_STATE}/enabled.ollama.service" "${FAKE_STATE}/ss.11434"
run check_local_ai
t_has "Reactor Core without Ollama warns" "${OUT}" "[WARN] The Bridge has Reactor Core, but Ollama is not installed"

optional_live
rm -f "${BRIDGE_DIR}/eye-assets/florence2-base/tokenizer.json"
run check_local_ai
t_has "a missing Eye model file is named" "${OUT}" "[WARN] The Eye's model files are incomplete, missing: eye-assets/florence2-base/tokenizer.json"
optional_live
rm -f "${BRIDGE_DIR}/eye.py"
run check_local_ai
t_has "a tab without its module warns" "${OUT}" "[WARN] The Bridge's page has the Eye tab, but eye.py is missing"

optional_live
state crontab "# * * * * * /usr/bin/python3 ${BRIDGE_DIR}/eye_cleanup.py"
run check_local_ai
t_has "a commented-out watchdog does not count" "${OUT}" "[WARN] No idle watchdog cron job (eye_cleanup.py)"
: >"${FAKE_STATE}/crontab.readfail"
run check_local_ai
t_has "an unreadable crontab is only noted" "${OUT}" "[INFO] Could not read the crontab, so the idle watchdog was not checked"
t_lacks "and not warned about" "${OUT}" "No idle watchdog"

for addr in "0.0.0.0:9050" "192.0.2.10:9050" "[::]:9050" "*:9050"; do
    optional_live
    state ss.9050 "127.0.0.1:9050
${addr}"
    run check_tor
    t_has "Tor on ${addr} fails" "${OUT}" "[FAIL] Tor's SOCKS port 9050 is reachable beyond localhost and the tailnet: ${addr}"
done
for line in "ORPort 9001" "  dirport 9030" "ExitRelay 1" "ORPort 0.0.0.0:9001" "DirPort 0.0.0.0:9030" "ORPort auto"; do
    optional_live
    put "${DS_AUDIT_ROOT}/etc/tor/torrc" "${line}"
    run check_tor
    t_has "a relay line fails: ${line}" "${OUT}" "[FAIL] Tor is configured as a relay"
done
optional_live
put "${DS_AUDIT_ROOT}/etc/tor/torrc" "ORPort 0 # off"
run check_tor
t_has "ORPort 0 with a comment is client-only" "${OUT}" "[PASS] Tor is client-only"
optional_live
state active.tor@default.service failed
run check_tor
t_has "a failed daemon under an active wrapper warns" "${OUT}" "[WARN] Tor is installed but not running (failed)"
t_lacks "and is not passed" "${OUT}" "[PASS] Tor is active"
optional_live
rm -f "${FAKE_STATE}/unit.tor@default.service" "${FAKE_STATE}/active.tor@default.service"
run check_tor
t_has "without a tor@default unit, tor.service is judged" "${OUT}" "[PASS] Tor is active"
optional_live
state active.tor.service inactive
state active.tor@default.service inactive
state ss.9050 ""
run check_tor
t_has "a stopped Tor warns" "${OUT}" "[WARN] Tor is installed but not running"
t_has "and its bind is not claimed" "${OUT}" "[WARN] Nothing listens on Tor's SOCKS port 9050"

optional_live
touch -d "5 days ago" "${NETSCAN_DIR}/scans/scan-20260101.xml"
run check_netscan
t_has "an old scan warns" "${OUT}" "[WARN] The last network scan is over the 2-day limit: 5 days and 0 hours old"
# scan_age <seconds>: check_netscan on a scan exactly that old, with the clock held still
scan_age() {
    optional_live
    touch -d "@$((1800000000 - $1))" "${NETSCAN_DIR}/scans/scan-20260101.xml"
    date() { if [[ "$*" == "+%s" ]]; then echo 1800000000; else command date "$@"; fi; }
    run check_netscan
    unset -f date
}
scan_age $((2 * 86400))
t_has "a scan exactly at the 2-day limit passes" "${OUT}" "[PASS] The last network scan is recent (2 days old)"
scan_age $((2 * 86400 + 1))
t_has "a second over the limit warns" "${OUT}" "[WARN] The last network scan is over the 2-day limit: 2 days and 0 hours old"
scan_age $((3 * 86400 - 3600))
t_has "2 days 23 hours is over a 2-day limit" "${OUT}" "[WARN] The last network scan is over the 2-day limit: 2 days and 23 hours old"
optional_live
rm -f "${NETSCAN_DIR}"/scans/*
state crontab "17 3 * * * /usr/bin/something"
run check_netscan
t_has "an unscheduled scan warns" "${OUT}" "[WARN] No cron job runs netscan/nightly-scan.sh"
t_has "and no results warn" "${OUT}" "[WARN] No scan results in ${NETSCAN_DIR}/scans"

# Tor reads what torrc %includes, so a relay line there counts and what cannot be read is not passed
TORD="${DS_AUDIT_ROOT}/etc/tor"
# tor_includes <line of torrc>: the live layer with that line added to torrc
tor_includes() {
    optional_live
    put "${TORD}/torrc" "SocksPort 127.0.0.1:9050
$1"
}
relay_found() {
    run check_tor
    t_has "$1: the relay is found" "${OUT}" "[FAIL] Tor is configured as a relay"
}
client_only() {
    run check_tor
    t_has "$1: client-only" "${OUT}" "[PASS] Tor is client-only"
    t_lacks "$1: nothing unread" "${OUT}" "not verified"
}
unverified() {
    run check_tor
    t_has "$1: not verified" "${OUT}" "[WARN] Tor's client-only setup is not verified: "
    t_has "$1: says why" "${OUT}" "$2"
    t_lacks "$1: never passed" "${OUT}" "[PASS] Tor is client-only"
}

tor_includes "%include /etc/tor/relay.conf"
put "${TORD}/relay.conf" "ORPort 9001"
relay_found "an included file"
tor_includes '%Include "/etc/tor/relay.conf" # mine'
put "${TORD}/relay.conf" "+ORPort 9001"
relay_found "a quoted path"
tor_includes "%include /etc/tor/one.conf"
put "${TORD}/one.conf" "%include /etc/tor/two.conf"
put "${TORD}/two.conf" "ExitRelay 1"
relay_found "a nested include"
tor_includes "%include /etc/tor/torrc.d/*.conf"
put "${TORD}/torrc.d/relay.conf" "DirPort 9030"
relay_found "a pattern"
tor_includes "%include /etc/tor/conf.d/"
put "${TORD}/conf.d/relay" "ORPort 9001"
relay_found "a directory"
tor_includes "%include /etc/tor/conf.d"
put "${TORD}/conf.d/.hidden" "ORPort 9001"
put "${TORD}/conf.d/sub/relay" "ORPort 9001"
client_only "dotfiles and subdirectories Tor skips"
tor_includes "%include /etc/tor/torrc.d/*.conf"
put "${TORD}/torrc.d/relay.disabled" "ORPort 9001"
client_only "a file the pattern does not match"
tor_includes "#%include /etc/tor/relay.conf"
put "${TORD}/relay.conf" "ORPort 9001"
client_only "a commented-out include"
tor_includes "%include /etc/tor/nothing.d/*.conf"
client_only "a pattern that matches nothing"

tor_includes "%include /etc/tor/gone.conf"
unverified "a missing file" "/etc/tor/gone.conf is missing"
tor_includes "%include relay.conf"
unverified "a relative path" "relative %include (relay.conf)"
tor_includes "%include /etc/tor/loop.conf"
put "${TORD}/loop.conf" "%include /etc/tor/loop.conf"
unverified "a file that includes itself" "/etc/tor/loop.conf includes itself"
if [[ "${EUID}" -eq 0 ]]; then
    t_skip "unreadable Tor includes" "root reads everything"
else
    tor_includes "%include /etc/tor/secret.conf"
    put "${TORD}/secret.conf" "ORPort 9001"
    chmod 000 "${TORD}/secret.conf"
    unverified "an unreadable file" "/etc/tor/secret.conf cannot be read"
    tor_includes "%include /etc/tor/private/*.conf"
    put "${TORD}/private/relay.conf" "ORPort 9001"
    chmod 000 "${TORD}/private"
    unverified "an unreadable directory behind a pattern" "/etc/tor/private/*.conf is in a directory that cannot be read"
    chmod 755 "${TORD}/private"
fi
eval "${OPTIONAL_FNS}"

#===============================================================================
t_section "the Bridge's Cleanup"
#===============================================================================
cleanup_bridge() {
    reset
    BRIDGE_DIR="${HOME}/network-dashboard"
    NETSCAN_DIR="${HOME}/netscan"
    put "${BRIDGE_DIR}/app.py" 'if self.path == "/api/cleanup":'
    put "${BRIDGE_DIR}/index.html" '<section class="card s12" id="cleanup">'
    cp "${T_ROOT}/bridge/cleanup.py" "${BRIDGE_DIR}/cleanup.py"
}

cleanup_bridge
run check_bridge_cleanup
t_has "a complete Cleanup passes" "${OUT}" "[PASS] The Bridge has Cleanup"
counts "a complete Cleanup" 1 0 0

reset
put "${BRIDGE_DIR}/app.py" "# an older Bridge"
run check_bridge_cleanup
t_has "a Bridge without Cleanup is only noted" "${OUT}" "[INFO] The Bridge's Cleanup not found"
counts "a Bridge without Cleanup" 0 0 0

cleanup_bridge
rm -f "${BRIDGE_DIR}/cleanup.py"
run check_bridge_cleanup
t_has "a missing module warns" "${OUT}" "[WARN] The Bridge's Cleanup is incomplete (cleanup.py: false"

cleanup_bridge
suricata_logs="${HOME}/internet-monitoring/suricata/log"
put "${suricata_logs}/eve.json.20261224.gz" "date-named, as rotate-suricata-logs.sh writes"
put "${suricata_logs}/eve.json.20261224-063000.gz" "date-named with a time"
run check_bridge_cleanup
t_lacks "date-named archives do not warn: Cleanup reads them as dates" "${OUT}" "[WARN]"
counts "Cleanup with date-named archives" 1 0 0

# An unreadable passkey store answers like an enrolled, closed Bridge
(
    http_redirect() { echo "302 /login"; }
    http_body() { echo '{"enrolled": true, "authenticated": false, "can_enroll": false, "credential_store_ok": false}'; }
    run check_bridge_login 192.0.2.1
    printf '%s' "${OUT}"
) >"${T_TMP}/store"
t_has "an unreadable passkey store fails" "$(<"${T_TMP}/store")" "[FAIL] The Bridge cannot read its passkey store"
t_lacks "and is not passed" "$(<"${T_TMP}/store")" "[PASS] The Bridge has a passkey enrolled"

#===============================================================================
t_section "the Bridge's Gatekeeper tab"
#===============================================================================
gatekeeper_bridge() {
    reset
    BRIDGE_DIR="${HOME}/network-dashboard"
    put "${BRIDGE_DIR}/index.html" '<button data-tab="gatekeeper">G</button>'
    put "${BRIDGE_DIR}/gatekeeper_tab.py" "# tab"
}

gatekeeper_bridge
run check_bridge_gatekeeper
t_has "the tab and its module pass" "${OUT}" "[PASS] The Bridge has the Gatekeeper tab (gatekeeper_tab.py)"
t_has "and the appliance is not claimed" "${OUT}" "[INFO] The gatekeeper appliance is a separate machine: this audit does not check it"
counts "the Gatekeeper tab" 1 0 0

reset
put "${BRIDGE_DIR}/index.html" "<button data-tab=\"eye\">E</button>"
run check_bridge_gatekeeper
t_has "a Bridge without the tab is only noted" "${OUT}" "[INFO] The Bridge's Gatekeeper tab not found"
t_lacks "with nothing about an appliance" "${OUT}" "appliance"
counts "a Bridge without the Gatekeeper tab" 0 0 0

gatekeeper_bridge
rm -f "${BRIDGE_DIR}/gatekeeper_tab.py"
run check_bridge_gatekeeper
t_has "the tab without its module warns" "${OUT}" "[WARN] The Bridge's page has the Gatekeeper tab, but gatekeeper_tab.py is missing"

#===============================================================================
t_section "the Command tab, the orphan watchdog and the unlock allowlist"
#===============================================================================
command_bridge() {
    reset
    BRIDGE_DIR="${HOME}/network-dashboard"
    UNLOCK_DIR="${HOME}/unlock"
    put "${BRIDGE_DIR}/index.html" '<button data-tab="command">C</button>'
    put "${BRIDGE_DIR}/command_tab.py" "# tab"
    put "${BRIDGE_DIR}/app.py" 'elif self.path == "/api/command":'
}

command_bridge
run check_bridge_command
t_has "the Command tab with its module and route passes" "${OUT}" "[PASS] The Bridge has the Command tab (command_tab.py)"
counts "the Command tab" 1 0 0
put "${BRIDGE_DIR}/app.py" "# an older app.py"
run check_bridge_command
t_has "a module app.py does not serve warns" "${OUT}" "[WARN] command_tab.py is present, but app.py does not serve /api/command"

# watchdog <state JSON> [crontab line]
watchdog() {
    command_bridge
    put "${BRIDGE_DIR}/orphan_watchdog.py" "# watchdog"
    state crontab "${2-*/5 * * * * /usr/bin/python3 ${BRIDGE_DIR}/orphan_watchdog.py}"
    [[ -z "$1" ]] || put "${BRIDGE_DIR}/orphan_watchdog_state.json" "$1"
    run check_orphan_watchdog
}

NOW="$(date +%s)"
watchdog "{\"last_run\": ${NOW}, \"candidates\": {}}"
t_has "a fresh state with its cron job passes" "${OUT}" "[PASS] The orphan watchdog ran"
counts "a healthy watchdog" 2 0 0
watchdog ""
t_has "a missing state is unknown, never fine" "${OUT}" "[WARN] The orphan watchdog's state is unknown"
watchdog "{nonsense"
t_has "so is an unreadable one" "${OUT}" "[WARN] The orphan watchdog's state is unknown"
watchdog "{\"last_run\": $((NOW + 3600)), \"candidates\": {}}"
t_has "and one from the future" "${OUT}" "[WARN] The orphan watchdog's state is unknown"
watchdog "{\"last_run\": $((NOW - 1200)), \"candidates\": {}}"
t_has "a 20-minute-old state warns" "${OUT}" "[WARN] The orphan watchdog last ran 20 minutes ago"
watchdog "{\"last_run\": ${NOW}, \"candidates\": {\"1:2\": {\"comm\": \"x\", \"cmdline\": \"secret-arg\"}}}"
t_has "a candidate warns" "${OUT}" "[WARN] The orphan watchdog tracks 1 busy-loop candidate(s)"
t_lacks "without its command line" "${OUT}" "secret-arg"
watchdog "{\"last_run\": ${NOW}, \"candidates\": {}}" "# */5 * * * * /usr/bin/python3 /x/orphan_watchdog.py"
t_has "a commented-out cron job warns" "${OUT}" "[WARN] No orphan watchdog cron job"
command_bridge
run check_orphan_watchdog
t_has "the Command tab without the watchdog warns" "${OUT}" "[WARN] The Bridge has the Command tab, but orphan_watchdog.py is missing"

# allowlist <user_version> <SQL columns> [rows]: an appliance's unlock folder
allowlist() {
    command_bridge
    put "${UNLOCK_DIR}/unlock_server.py" "# server"
    python3 - "${UNLOCK_DIR}/enrolled.db" "$1" "$2" "${3:-}" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE enrolled_devices (%s)" % sys.argv[3])
for ip in sys.argv[4].split():
    db.execute("INSERT INTO enrolled_devices (ip, label, enabled) VALUES (?, 'secret-label', 1)", (ip,))
db.execute("PRAGMA user_version = %d" % int(sys.argv[2]))
db.commit()
PY
    chmod 600 "${UNLOCK_DIR}/enrolled.db"
    run check_unlock_allowlist
}
COLUMNS_OK="id INTEGER PRIMARY KEY, ip TEXT, label TEXT, enabled INTEGER, source TEXT, created_at TEXT, updated_at TEXT"

if command -v python3 >/dev/null 2>&1; then
    allowlist 1 "${COLUMNS_OK}" "192.0.2.50 192.0.2.51"
    t_has "a readable allowlist passes with counts" "${OUT}" "[PASS] The enrolled-devices table is readable: 2 device(s), 2 enabled"
    t_lacks "and no address" "${OUT}" "192.0.2"
    t_lacks "or label" "${OUT}" "secret-label"
    allowlist 1 "${COLUMNS_OK}"
    t_has "an empty one warns" "${OUT}" "[WARN] The enrolled-devices table has no enabled device"
    allowlist 2 "${COLUMNS_OK}"
    t_has "a wrong version warns that the page refuses everyone" "${OUT}" "[WARN] The enrolled-devices database has the wrong version"
    allowlist 1 "name TEXT"
    t_has "so does a wrong schema" "${OUT}" "[WARN] The enrolled-devices database has the wrong schema"
    allowlist 1 "${COLUMNS_OK}" "192.0.2.50"
    printf 'junk' >"${UNLOCK_DIR}/enrolled.db"
    run check_unlock_allowlist
    t_has "an unreadable one is unknown" "${OUT}" "[WARN] The enrolled-devices database could not be read, so its state is unknown"
    rm -f "${UNLOCK_DIR}/enrolled.db"
    run check_unlock_allowlist
    t_has "a missing one warns, and is not created" "${OUT}" "[WARN] No enrolled-devices database"
    t_not "nothing created it" test -e "${UNLOCK_DIR}/enrolled.db"
else
    t_skip "the unlock allowlist checks" "python3 is missing"
fi
command_bridge
run check_unlock_allowlist
t_eq "a machine without the unlock page says nothing about it" "${OUT}" ""

#===============================================================================
t_section "gravity and rule ages are compared to the second: exactly the limit passes, over it warns"
#===============================================================================
NOW_HELD=1800000000
hold_clock() { date() { if [[ "$*" == "+%s" ]]; then echo "${NOW_HELD}"; else command date "$@"; fi; }; }
# gravity_age <seconds>: check_pihole_details on a gravity database exactly that old
gravity_age() {
    reset
    state docker.exec.test ""
    state docker.exec.stat "$((NOW_HELD - $1))"
    state docker.exec.date "2026-12-19"
    state docker.exec.grep "0"
    state docker.exec.pihole-FTL.dns.blocking.active "true"
    hold_clock
    run check_pihole_details pihole
    unset -f date
}
gravity_age $((10 * 86400))
t_has "gravity exactly at 10 days passes" "${OUT}" "[PASS] Pi-hole's gravity database is 10 days old"
gravity_age $((10 * 86400 + 1))
t_has "a second over warns" "${OUT}" "[WARN] Pi-hole's gravity database is over the 10-day limit: 10 days and 0 hours old"
gravity_age $((11 * 86400 - 3600))
t_has "10 days 23 hours is over a 10-day limit" "${OUT}" "[WARN] Pi-hole's gravity database is over the 10-day limit: 10 days and 23 hours old"

# rules_age <seconds>: check_suricata on rules exactly that old
rules_age() {
    reset
    CONTAINER_TABLE="internet-monitoring-suricata-1|internet-monitoring|suricata|running|Up 2 hours"
    state docker.exec.sh "50000"
    state docker.exec.stat "$((NOW_HELD - $1))"
    hold_clock
    run check_suricata
    unset -f date
}
rules_age $((7 * 86400))
t_has "rules exactly at 7 days pass" "${OUT}" "[PASS] Suricata's rules were updated 7 days ago"
rules_age $((7 * 86400 + 1))
t_has "a second over warns" "${OUT}" "[WARN] Suricata's rules are over the 7-day limit: 7 days and 0 hours old"
t_has "its fix fails when the download does" "${OUT}" "docker compose exec -T suricata suricata-update --fail (reloads them too)"
reset
CONTAINER_TABLE="internet-monitoring-suricata-1|internet-monitoring|suricata|running|Up 2 hours"
state docker.exec.sh "0"
run check_suricata
t_has "no rules: the fix fails when the download does" "${OUT}" "docker compose run --rm --no-deps suricata suricata-update --fail, then"
rules_age $((8 * 86400 - 3600))
t_has "7 days 23 hours is over a 7-day limit" "${OUT}" "[WARN] Suricata's rules are over the 7-day limit: 7 days and 23 hours old"

#===============================================================================
t_section "the image CVE scan (read from the monitor's files, as the Bridge does)"
#===============================================================================
# scan_pi: the monitor deployed, scheduled daily and weekly, with a fresh clean scan and manifest
scan_pi() {
    reset
    BRIDGE_DIR="${HOME}/network-dashboard"
    IMAGE_SCAN_DIR="${HOME}/image-scan"
    put "${IMAGE_SCAN_DIR}/image_monitor.py" "# monitor"
    state crontab "23 5 * * 1-6 nice -n 19 /usr/bin/python3 '${IMAGE_SCAN_DIR}/image_monitor.py' daily >>x 2>&1
43 5 * * 0 nice -n 19 /usr/bin/python3 '${IMAGE_SCAN_DIR}/image_monitor.py' weekly >>x 2>&1"
    write_summary 0 '{"name":"pihole","role":"running","fixable_critical":0,"fixable_high":0,"kev":0},
        {"name":"instrumentisto/nmap:latest","role":"cron","fixable_critical":0,"fixable_high":0,"kev":0},
        {"name":"old:rollback","role":"rollback","fixable_critical":3,"fixable_high":4,"kev":1}'
    write_manifest '{"name":"pihole","role":"running","upstream":{"state":"current"},"warnings":[]},
        {"name":"old:rollback","role":"rollback","upstream":{"state":"local-rollback"},"warnings":[]}' '[]'
}
# write_summary <age in seconds> <image objects> [grype_db_updated]
write_summary() {
    put "${BRIDGE_DIR}/image_scan_summary.json" \
        "{\"generated_at\": $((NOW_HELD - $1)), \"grype_db_updated\": ${3:-true}, \"images\": [$2]}"
}
# write_manifest <entry objects> <host browser list>
write_manifest() {
    put "${BRIDGE_DIR}/local_images_manifest.json" \
        "{\"generated_at\": ${NOW_HELD}, \"entries\": [$1], \"host_browsers\": $2}"
}
image_scan() {
    hold_clock
    run check_image_scan
    unset -f date
}

reset
BRIDGE_DIR="${HOME}/network-dashboard"
IMAGE_SCAN_DIR="${HOME}/image-scan"
image_scan
t_has "absent monitoring is only noted" "${OUT}" "[INFO] Image CVE monitoring not found"
counts "no image monitoring" 0 0 0

if ! command -v python3 >/dev/null 2>&1; then
    t_skip "the image scan's findings" "python3 is missing"
else
    scan_pi
    image_scan
    t_has "a fresh clean scan passes" "${OUT}" "[PASS] No fixable critical or high CVE and no known-exploited one in the 2 running and cron images"
    t_has "and the manifest too" "${OUT}" "[PASS] The local-images manifest reports no upstream drift"
    t_lacks "rollback images are not judged" "${OUT}" "old:rollback"
    counts "a healthy image scan" 3 0 0

    scan_pi
    write_summary 3600 '{"name":"FingAgent","role":"running","fixable_critical":19,"fixable_high":348,"kev":1}'
    image_scan
    t_has "fixable findings warn per image" "${OUT}" "[WARN] FingAgent: 19 fixable critical, 348 fixable high CVEs, 1 known-exploited (KEV)"
    t_lacks "and are not passed" "${OUT}" "[PASS] No fixable critical"

    scan_pi
    write_summary 3600 '{"name":"redis","role":"running","fixable_critical":0,"fixable_high":0,"kev":2}'
    image_scan
    t_has "a known-exploited CVE with no fix still warns" "${OUT}" "[WARN] redis: 0 fixable critical, 0 fixable high CVEs, 2 known-exploited (KEV)"

    scan_pi
    write_summary $((48 * 3600)) '{"name":"pihole","role":"running","fixable_critical":0,"fixable_high":0,"kev":0}'
    image_scan
    t_has "a scan exactly 48 hours old passes" "${OUT}" "[PASS] No fixable critical"
    write_summary $((48 * 3600 + 1)) '{"name":"pihole","role":"running","fixable_critical":0,"fixable_high":0,"kev":0}'
    image_scan
    t_has "a second over is unknown" "${OUT}" "[WARN] The last image CVE scan is over the 48-hour limit: 2 days and 0 hours old - CVE state is unknown, not all-clear"
    t_lacks "a stale scan is never an all-clear" "${OUT}" "[PASS] No fixable critical"

    scan_pi
    write_summary -3600 '{"name":"pihole","role":"running","fixable_critical":0,"fixable_high":0,"kev":0}'
    put "${BRIDGE_DIR}/local_images_manifest.json" \
        "{\"generated_at\": $((NOW_HELD + 3600)), \"entries\": [], \"host_browsers\": []}"
    image_scan
    t_has "a future-dated scan is unknown" "${OUT}" "[WARN] The last image CVE scan is dated in the future - CVE state is unknown, not all-clear"
    t_lacks "and is never an all-clear" "${OUT}" "[PASS] No fixable critical"
    t_has "a future-dated manifest is unknown too" "${OUT}" "or dated in the future - upstream state is unknown"
    t_lacks "and reports no absence of drift" "${OUT}" "[PASS] The local-images manifest"

    scan_pi
    rm -f "${BRIDGE_DIR}/image_scan_summary.json"
    image_scan
    t_has "a missing scan is unknown" "${OUT}" "[WARN] No image CVE scan on record"

    scan_pi
    put "${BRIDGE_DIR}/image_scan_summary.json" '{"generated_at": '
    image_scan
    t_has "an unreadable scan is unknown" "${OUT}" "[WARN] The image CVE scan summary cannot be read - CVE state is unknown"

    scan_pi
    write_summary 60 ''
    image_scan
    t_has "a scan of no running image (Docker was down) is unknown" "${OUT}" "[WARN] The last image CVE scan covered no running or cron image"
    t_lacks "not an all-clear" "${OUT}" "[PASS] No fixable critical"

    scan_pi
    write_summary 60 '{"name":"ntopng","role":"running","error":"syft failed: boom","fixable_critical":0,"fixable_high":0,"kev":0}' false
    image_scan
    t_has "a failed image scan warns" "${OUT}" "[WARN] ntopng: the CVE scan failed - its state is unknown (syft failed: boom)"
    t_has "a failed database update warns" "${OUT}" "[WARN] Grype's vulnerability database was not updated by the last scan"
    t_lacks "neither is an all-clear" "${OUT}" "[PASS] No fixable critical"

    scan_pi
    write_manifest '{"name":"suricata","role":"running","upstream":{"state":"repushed-unknown","detail":"same tag re-pushed"},"warnings":[]},
        {"name":"ntopng","role":"running","upstream":{"state":"drift","detail":"ntop index is newer"},"warnings":[]},
        {"name":"unbound","role":"running","upstream":{"state":"unknown","detail":"upstream check failed (URLError)"},"warnings":[]},
        {"name":"speedtest","role":"running","upstream":{"state":"current"},"warnings":["digest-pinned image is 500 days old (>90): pinned does not mean current"]}' \
        '[{"package":"firefox","installed":"162.0-1","upstream_latest":"162.0.2","state":"security-check-required"}]'
    image_scan
    t_has "a repush is unknown, to be inspected" "${OUT}" "[WARN] suricata: the same tag was re-pushed upstream - inspect before pulling"
    t_has "drift warns" "${OUT}" "[WARN] ntopng: a newer or re-pushed build is available upstream (ntop index is newer)"
    t_has "a failed upstream check is unknown" "${OUT}" "[WARN] unbound: upstream could not be checked - unknown"
    t_has "an old pinned image warns" "${OUT}" "[WARN] speedtest: digest-pinned image is 500 days old"
    t_has "a browser behind Mozilla needs a security check" "${OUT}" "[WARN] firefox 162.0-1 (Mozilla latest 162.0.2): security check required"
    t_lacks "the manifest is not passed" "${OUT}" "[PASS] The local-images manifest"

    scan_pi
    write_manifest '{"name":"ntopng","role":"running","upstream":{"state":"local-rollback","detail":"older local ntopng build without version labels"},"warnings":[]}' '[]'
    image_scan
    t_has "a running image never compared upstream is unknown" "${OUT}" "[WARN] ntopng: upstream could not be checked - unknown (older local ntopng build"

    scan_pi
    write_manifest '{"name":"mytool","role":"running","upstream":{"state":"local","detail":"built on the Pi; no registry upstream"},"warnings":[]}' '[]'
    image_scan
    t_has "a local build never compared upstream is unknown" "${OUT}" "[WARN] mytool: upstream could not be checked - unknown (built on the Pi; no registry upstream)"
    t_lacks "so the manifest is not passed" "${OUT}" "[PASS] The local-images manifest"

    scan_pi
    rm -f "${BRIDGE_DIR}/local_images_manifest.json"
    image_scan
    t_has "a missing manifest is unknown" "${OUT}" "[WARN] The local-images manifest is missing"
    scan_pi
    write_manifest '' '[]'
    image_scan
    t_has "an empty manifest (Docker was down) is unknown" "${OUT}" "[WARN] The local-images manifest lists no running or cron image"
    t_lacks "not a clean manifest" "${OUT}" "[PASS] The local-images manifest"

    # B-028: every running and cron image needs a scan row, and a scan row the newer manifest no longer
    # lists is not a current result
    entry() {
        printf '{"key":"running|%s","name":"%s","role":"running","ref":"%s","image_id":"%s","upstream":{"state":"current"}}' \
            "$1" "$1" "$2" "$3"
    }
    row() {
        printf '{"key":"running|%s","name":"%s","role":"running","ref":"%s","image_id":"%s","fixable_critical":%s,"fixable_high":0,"kev":0}' \
            "$1" "$1" "$2" "$3" "$4"
    }
    scan_pi
    write_manifest "$(entry pihole p:1 sha256:a),$(entry grafana g:1 sha256:g)" '[]'
    write_summary 3600 "$(row pihole p:1 sha256:a 0)"
    image_scan
    t_has "a container added since the scan is unknown" "${OUT}" "[WARN] grafana: no CVE scan on record"
    t_lacks "and the scan is no all-clear" "${OUT}" "[PASS] No fixable critical"
    scan_pi
    write_manifest "$(entry pihole-new p:1 sha256:a)" '[]'
    write_summary 3600 "$(row pihole p:1 sha256:a 0)"
    image_scan
    t_lacks "a renamed container of the identical image stays covered" "${OUT}" "no CVE scan on record"
    scan_pi
    write_manifest "$(entry pihole p:1 sha256:a)" '[]'
    write_summary 3600 "$(row pihole p:1 sha256:a 0),$(row old o:1 sha256:o 5)"
    image_scan
    t_has "a row the newer manifest no longer lists is unknown" "${OUT}" "[WARN] old: the newer local-images manifest no longer lists it"
    t_lacks "its counts are not current" "${OUT}" "old: 5 fixable critical"
    put "${BRIDGE_DIR}/local_images_manifest.json" \
        "{\"generated_at\": $((NOW_HELD - 7200)), \"entries\": [$(entry pihole p:1 sha256:a)], \"host_browsers\": []}"
    image_scan
    t_has "an older manifest proves nothing gone" "${OUT}" "[WARN] old: 5 fixable critical"

    # A run that failed (Docker down) marks the reports it kept, as image_monitor.py writes them
    MARK='"inventory_error": {"at": 1, "detail": "InventoryError: docker ps failed (rc=1)"}'
    scan_pi
    put "${BRIDGE_DIR}/image_scan_summary.json" \
        "{\"generated_at\": $((NOW_HELD - 3600)), \"grype_db_updated\": true, ${MARK}, \"images\": [{\"name\":\"FingAgent\",\"role\":\"running\",\"fixable_critical\":19,\"fixable_high\":348,\"kev\":1}]}"
    put "${BRIDGE_DIR}/local_images_manifest.json" \
        "{\"generated_at\": ${NOW_HELD}, ${MARK}, \"entries\": [{\"name\":\"pihole\",\"role\":\"running\",\"upstream\":{\"state\":\"current\"}}], \"host_browsers\": []}"
    image_scan
    t_has "a failed run is unknown, however fresh the kept reports" "${OUT}" "[WARN] The image monitor's last run failed (InventoryError: docker ps failed (rc=1))"
    t_has "the kept findings still warn" "${OUT}" "[WARN] FingAgent: 19 fixable critical"
    t_has "the fix names the monitor's log" "${OUT}" "${IMAGE_SCAN_DIR}/logs/monitor.log"
    t_lacks "the kept manifest is not passed" "${OUT}" "[PASS] The local-images manifest"
    counts "a failed run: once for both reports, plus the finding (the schedule passes)" 1 2 0

    scan_pi
    put "${BRIDGE_DIR}/image_scan_summary.json" \
        "{\"generated_at\": ${NOW_HELD}, ${MARK}, \"images\": [], \"totals_running_cron\": {}}"
    put "${BRIDGE_DIR}/local_images_manifest.json" \
        "{\"generated_at\": ${NOW_HELD}, ${MARK}, \"entries\": [], \"host_browsers\": []}"
    image_scan
    t_has "a failed first run is unknown" "${OUT}" "[WARN] The image monitor's last run failed"
    t_lacks "it never reached the database" "${OUT}" "Grype's vulnerability database"
    t_lacks "and nothing is passed" "${OUT}" "[PASS] No fixable critical"
    counts "a failed first run warns once" 1 1 0

    scan_pi
    put "${BRIDGE_DIR}/image_scan_summary.json" \
        "{\"generated_at\": $((NOW_HELD - 3600)), \"grype_db_updated\": true, ${MARK}, \"images\": [{\"name\":\"pihole\",\"role\":\"running\",\"fixable_critical\":0,\"fixable_high\":0,\"kev\":0}]}"
    image_scan
    t_has "a failed scan alone still warns" "${OUT}" "[WARN] The image monitor's last run failed"
    t_lacks "its kept clean result is not an all-clear" "${OUT}" "[PASS] No fixable critical"
    t_has "the manifest written by that run still passes" "${OUT}" "[PASS] The local-images manifest reports no upstream drift"

    # A scan counts only for the image_id it scanned: the manifest names the image there is now
    keyed() {
        printf '{"key":"running|pihole","name":"pihole","role":"running","image_id":"%s",%s}' "$1" "$2"
    }
    now_image=$(keyed sha256:b '"upstream":{"state":"current"},"warnings":[]')
    MISMATCH="[WARN] pihole: the image changed since the last scan - its CVE state is unknown until a rescan, not all-clear"
    scan_pi
    write_manifest "${now_image}" '[]'
    write_summary 3600 "$(keyed sha256:a '"fixable_critical":3,"fixable_high":4,"kev":1')"
    image_scan
    t_has "an image changed since the scan is unknown" "${OUT}" "${MISMATCH}"
    t_lacks "the old image's findings are not its own" "${OUT}" "3 fixable critical"
    write_summary 3600 "$(keyed sha256:a '"fixable_critical":0,"fixable_high":0,"kev":0')"
    image_scan
    t_has "and so after a clean scan of the image before" "${OUT}" "${MISMATCH}"
    t_lacks "which is no all-clear" "${OUT}" "[PASS] No fixable critical"
    write_summary 3600 '{"key":"running|pihole","name":"pihole","role":"running","fixable_critical":0,"fixable_high":0,"kev":0}'
    image_scan
    t_has "a scan without an image_id proves nothing" "${OUT}" "${MISMATCH}"
    write_summary 3600 "$(keyed sha256:b '"fixable_critical":0,"fixable_high":0,"kev":0')"
    image_scan
    t_has "the scanned image itself passes" "${OUT}" "[PASS] No fixable critical"
    t_lacks "with no mismatch" "${OUT}" "the image changed since the last scan"

    scan_pi
    state crontab "23 5 * * 1-6 /usr/bin/python3 ${IMAGE_SCAN_DIR}/image_monitor.py daily"
    image_scan
    t_has "a missing weekly job warns" "${OUT}" "[WARN] No weekly image scan cron job"
    t_lacks "the daily one is there" "${OUT}" "[WARN] No daily image scan"
    state crontab ""
    image_scan
    t_has "and a missing daily job" "${OUT}" "[WARN] No daily image scan cron job"
fi

#===============================================================================
t_section "OS updates"
#===============================================================================
reset
apt() { return 100; }
run check_os_updates
t_has "a failed apt list is unknown" "${OUT}" "[WARN] apt list --upgradable failed"
t_lacks "never no updates waiting" "${OUT}" "No package updates are waiting"
apt() { echo "Listing..."; }
run check_os_updates
t_has "apt listing nothing is up to date" "${OUT}" "[PASS] No package updates are waiting"
unset -f apt

#===============================================================================
t_section "disk encryption: an encrypted root as it should be"
#===============================================================================
FW="${DS_AUDIT_ROOT}/boot/firmware"
encrypted() {
    reset
    unlock_layout "${DS_AUDIT_ROOT}" "${FAKE_STATE}"
    unlock_backup_user "${DS_AUDIT_ROOT}" "${FAKE_STATE}"
}
encrypted
mkdir -p "${T_TMP}/unpack"
TMPDIR="${T_TMP}/unpack" run check_encryption
t_has "its own section" "${OUT}" "== Disk encryption =="
t_has "/ and crypttab agree" "${OUT}" "[PASS] / is on the dm-crypt mapping cryptroot, and its crypttab entry names the LUKS container it is opened from (/dev/nvme0n1p2)"
t_has "the initramfs option" "${OUT}" "[PASS] crypttab unlocks cryptroot in the initramfs"
t_has "the cipher" "${OUT}" "[PASS] The root is a LUKS2 container encrypted with aes-xts-plain64"
t_has "the KDF" "${OUT}" "[PASS] The keyslots derive their keys with Argon2id"
t_has "two keyslots" "${OUT}" "[PASS] 2 LUKS keyslots are in use"
t_has "the hooks" "${OUT}" "[PASS] The initramfs hooks of the remote unlock are in place and executable"
t_has "the image" "${OUT}" "[PASS] The boot image initramfs_2712 holds Dropbear, Tailscale, cryptsetup, the cryptroot entry and authorized_keys (2 key(s) authorized)"
t_has "the boot order" "${OUT}" "[PASS] EEPROM BOOT_ORDER is 0xf146: NVMe first"
t_has "the backup account is locked" "${OUT}" "[PASS] pi-backup is locked"
t_has "and its key restricted" "${OUT}" "[PASS] pi-backup's 1 authorized key(s) carry a forced command and a source restriction"
t_has "the command line" "${OUT}" "[PASS] The kernel command line's root= selects the encrypted root"
counts "healthy" 11 0 0
t_lacks "no key material is printed" "${OUT}" "AAAAFAKE"
t_lacks "nor a key's comment" "${OUT}" "owner-"
t_lacks "nor the LUKS UUID" "${OUT}" "${UNLOCK_UUID}"
t_eq "the unpacked image, which holds key material, is removed" "$(find "${T_TMP}/unpack" -mindepth 1 | wc -l | tr -d ' ')" 0

#===============================================================================
t_section "disk encryption: a machine without an encrypted root"
#===============================================================================
reset
put "${DS_AUDIT_ROOT}/etc/fstab" "PARTUUID=0a1b2c3d-02 / ext4 defaults,noatime 0 1"
state findmnt.source /dev/nvme0n1p2
state lsblk.tree "/dev/nvme0n1p2 part
/dev/nvme0n1 disk"
run check_encryption
t_has "it is said plainly" "${OUT}" "[INFO] The root file system is not encrypted (/ is on /dev/nvme0n1p2"
counts "and is not a finding" 0 0 0
t_eq "no header is read and no image opened" "$(calls | grep -cE '^(cryptsetup|lsinitramfs|unmkinitramfs) ' || true)" 0
put "${DS_AUDIT_ROOT}/etc/crypttab" "data /dev/sda1 /root/data.key luks"
run check_encryption
t_has "an encrypted data disk is not an encrypted root" "${OUT}" "[INFO] The root file system is not encrypted"
put "${DS_AUDIT_ROOT}/etc/crypttab" "data UUID=11111111-2222-3333-4444-555555555555 none luks,initramfs"
run check_encryption
t_has "nor one unlocked early, beside a root fstab names by its partition" "${OUT}" "[INFO] The root file system is not encrypted"

#===============================================================================
t_section "disk encryption: the LUKS container"
#===============================================================================
encrypted
unlock_luks_json 1 >"${FAKE_STATE}/luks.dump.json"
run check_encryption
t_has "a single keyslot fails" "${OUT}" "[FAIL] Only 1 LUKS keyslot is in use"
t_eq "and counts as a failure" "${FAIL_COUNT}" 1
encrypted
unlock_luks_json 2 aes-cbc-essiv:sha256 pbkdf2 >"${FAKE_STATE}/luks.dump.json"
run check_encryption
t_has "another cipher fails" "${OUT}" "[FAIL] The LUKS2 container is encrypted with aes-cbc-essiv:sha256, not aes-xts-plain64"
t_has "a PBKDF2 keyslot fails" "${OUT}" "[FAIL] A keyslot derives its key with argon2id,pbkdf2, not Argon2id"
encrypted
state luks.version 1
run check_encryption
t_has "LUKS1 fails" "${OUT}" "[FAIL] /dev/nvme0n1p2 holds a LUKS1 container, not LUKS2"
encrypted
rm -f "${FAKE_STATE}/luks.version"
run check_encryption
t_has "no LUKS header fails" "${OUT}" "[FAIL] /dev/nvme0n1p2 holds no LUKS header"
encrypted
ROOT_ACCESS=denied
run check_encryption
t_has "without root the header is not guessed at" "${OUT}" "[INFO] The LUKS header was not checked: reading it needs root"
t_eq "and nothing fails for want of root" "${FAIL_COUNT}" 0

#===============================================================================
t_section "disk encryption: crypttab and the root it names"
#===============================================================================
encrypted
printf 'cryptroot UUID=deadbeef-0000-0000-0000-000000000000 none luks,initramfs\n' >"${DS_AUDIT_ROOT}/etc/crypttab"
run check_encryption
t_has "another container's UUID fails" "${OUT}" "[FAIL] The crypttab entry of cryptroot does not name the LUKS container"
encrypted
printf 'cryptroot UUID=%s none luks\n' "${UNLOCK_UUID}" >"${DS_AUDIT_ROOT}/etc/crypttab"
run check_encryption
t_has "no initramfs option fails" "${OUT}" "[FAIL] The crypttab entry of cryptroot lacks the initramfs option"
encrypted
: >"${DS_AUDIT_ROOT}/etc/crypttab"
run check_encryption
t_has "no crypttab entry fails" "${OUT}" "[FAIL] / is on the dm-crypt mapping cryptroot (on /dev/nvme0n1p2), but /etc/crypttab has no entry for it"
encrypted
state findmnt.source /dev/nvme0n1p3
state lsblk.tree "/dev/nvme0n1p3 part"
run check_encryption
t_has "crypttab sets up a root that / is not on" "${OUT}" "[FAIL] crypttab sets up cryptroot as an encrypted root, but / is mounted from /dev/nvme0n1p3"

#===============================================================================
t_section "disk encryption: the hooks and the boot image"
#===============================================================================
encrypted
rm -f "${DS_AUDIT_ROOT}/etc/initramfs-tools/hooks/tailscale"
run check_encryption
t_has "a missing hook fails" "${OUT}" "[FAIL] /etc/initramfs-tools/hooks/tailscale is missing"
encrypted
chmod 644 "${DS_AUDIT_ROOT}/etc/initramfs-tools/hooks/pi-encryption-modules"
run check_encryption
t_has "a hook that is not executable fails" "${OUT}" "[FAIL] /etc/initramfs-tools/hooks/pi-encryption-modules is not executable"
for part in "dropbear:Dropbear" "tailscaled:the Tailscale daemon" "state:the Tailscale state" "cryptsetup:cryptsetup" \
    "keys-file:authorized_keys" "keys:a key in authorized_keys" "crypttab:cryptroot in its cryptroot/crypttab" \
    "modules:the modules of the boot kernel (${UNLOCK_KERNEL})"; do
    encrypted
    unlock_image "${FW}/initramfs_2712" "${part%%:*}"
    run check_encryption
    t_has "an image without ${part#*:} fails" "${OUT}" "[FAIL] The boot image initramfs_2712 lacks ${part#*:}"
done
encrypted
unlock_image "${FW}/initramfs_2712" tree
run check_encryption
t_has "an image with no module tree at all fails" "${OUT}" "[FAIL] The boot image initramfs_2712 lacks the modules of the boot kernel (${UNLOCK_KERNEL})"
encrypted
UNLOCK_IMAGE_SOURCE="UUID=deadbeef-0000-0000-0000-000000000000" unlock_image "${FW}/initramfs_2712"
run check_encryption
t_has "an image that unlocks another device fails" "${OUT}" "lacks a crypttab source that names /dev/nvme0n1p2"
encrypted
UNLOCK_IMAGE_SOURCE="LABEL=other-disk" unlock_image "${FW}/initramfs_2712"
run check_encryption
t_has "a source that cannot be compared is reported unchecked" "${OUT}" "but whether its cryptroot entry opens /dev/nvme0n1p2 was not checked (a LABEL= source)"
t_lacks "not as a complete image" "${OUT}" "[PASS] The boot image"
t_eq "as a warning" "${WARN_COUNT} ${FAIL_COUNT}" "1 0"
encrypted
state lsblk.label.nvme0n1p2 cryptpi
printf 'cryptroot LABEL=cryptpi none luks,initramfs\n' >"${DS_AUDIT_ROOT}/etc/crypttab"
UNLOCK_IMAGE_SOURCE="LABEL=cryptpi" unlock_image "${FW}/initramfs_2712"
run check_encryption
t_has "the container's label in crypttab is compared" "${OUT}" "[PASS] / is on the dm-crypt mapping cryptroot"
t_eq "and nothing is left unchecked" "${WARN_COUNT} ${FAIL_COUNT}" "0 0"
encrypted
printf 'initramfs initrd.img-6.1.0+rpt-rpi-2712 followkernel\n' >>"${FW}/config.txt"
unlock_image "${FW}/initrd.img-6.1.0+rpt-rpi-2712" modules
run check_encryption
t_has "an older release's initramfs beside a newer kernel fails" "${OUT}" \
    "[FAIL] The boot image initrd.img-6.1.0+rpt-rpi-2712 lacks the modules of the boot kernel (${UNLOCK_KERNEL})"
encrypted
rm -f "${FW}/config.txt"
unlock_image "${DS_AUDIT_ROOT}/boot/initrd.img-9.9.9-generic"
run check_encryption
t_has "away from a Pi the initrd's name still says which modules it needs" "${OUT}" \
    "lacks the modules of the boot kernel (9.9.9-generic)"
encrypted
echo CORRUPT >"${FW}/initramfs_2712"
run check_encryption
t_has "an unreadable image fails" "${OUT}" "[FAIL] The boot image initramfs_2712 is missing or is not a readable initramfs"
encrypted
: >"${FW}/config.txt"
run check_encryption
t_has "a config.txt that loads no initramfs fails" "${OUT}" "[FAIL] The firmware loads no initramfs"
encrypted
echo "kern" >"${FW}/kernel_2712.img"
run check_encryption
t_has "a kernel that is no copy of an installed one is a warning" "${OUT}" "[WARN] kernel_2712.img on the boot partition is not a copy of any installed kernel"
t_eq "and nothing fails" "${FAIL_COUNT}" 0

#===============================================================================
t_section "disk encryption: boot settings that load other files, and the kernel command line"
#===============================================================================
for line in "include extra.txt:config.txt includes another file" "os_prefix=next/:config.txt sets os_prefix"; do
    encrypted
    echo "${line%%:*}" >>"${FW}/config.txt"
    run check_encryption
    t_has "${line%%:*} fails" "${OUT}" "[FAIL] ${line#*:}: which files the firmware boots cannot be told"
    t_lacks "${line%%:*}: no image is certified" "${OUT}" "[PASS] The boot image"
    t_eq "${line%%:*}: one failure" "${FAIL_COUNT}" 1
done
encrypted
printf '[pi4]\nkernel=kernel8.img\n[all]\n' >>"${FW}/config.txt"
run check_encryption
t_has "another model's settings do not count" "${OUT}" "[PASS] The boot image initramfs_2712"
encrypted
printf 'console=tty1 root=PARTUUID=0a1b2c3d-02 rootwait\n' >"${FW}/cmdline.txt"
run check_encryption
t_has "a command line naming the raw partition fails" "${OUT}" "[FAIL] The kernel command line's root= does not select the encrypted root"
t_eq "and it is the only failure" "${FAIL_COUNT}" 1

#===============================================================================
t_section "disk encryption: the EEPROM boot order"
#===============================================================================
# boot_order <eeprom configuration>
boot_order() {
    encrypted
    state eeprom-config "$1"
    run check_encryption
}
boot_order "[all]
BOOT_ORDER=0xf1462"
t_has "a network-first order is a warning" "${OUT}" "[WARN] EEPROM BOOT_ORDER is 0xf1462: network boot is tried first"
t_eq "one warning, no failure" "${WARN_COUNT} ${FAIL_COUNT}" "1 0"
boot_order "[all]
BOOT_ORDER=0xf41"
t_has "another order is a warning" "${OUT}" "[WARN] EEPROM BOOT_ORDER is 0xf41, not the normal NVMe-first 0xf146"
boot_order "[all]
BOOT_UART=1"
t_has "no order at all is a warning" "${OUT}" "[WARN] The EEPROM sets no BOOT_ORDER"
boot_order "[pi4]
BOOT_ORDER=0xf41
[all]
BOOT_ORDER=0xf146"
t_has "another model's section is not read" "${OUT}" "[PASS] EEPROM BOOT_ORDER is 0xf146"
encrypted
printf 'Raspberry Pi 4 Model B Rev 1.5\0' >"${DS_AUDIT_ROOT}/proc/device-tree/model"
run check_encryption
t_has "on another model the Pi 5 order is not expected" "${OUT}" "[INFO] EEPROM BOOT_ORDER is 0xf146 (Raspberry Pi 4 Model B"
encrypted
HIDDEN="rpi-eeprom-config"
run check_encryption
t_has "without rpi-eeprom-config" "${OUT}" "[INFO] The EEPROM boot order was not checked"
t_eq "rpi-eeprom-config is only ever asked to print" "$(calls | grep -c '^rpi-eeprom-config .' || true)" 0

#===============================================================================
t_section "disk encryption: the pull-backup account"
#===============================================================================
encrypted
rm -f "${FAKE_STATE}/getent.pi-backup"
run check_encryption
t_has "no account is only said" "${OUT}" "[INFO] There is no pi-backup user"
t_eq "and is not a finding" "${WARN_COUNT} ${FAIL_COUNT}" "0 0"
for status in P NP; do
    encrypted
    echo "${status}" >"${FAKE_STATE}/passwd.status.pi-backup"
    run check_encryption
    t_has "a password status of ${status} fails" "${OUT}" "[FAIL] pi-backup is not locked: passwd -S shows ${status}"
done
# key_case <name> <expected line> <authorized_keys line>...
key_case() {
    local name="$1" want="$2"
    shift 2
    encrypted
    unlock_backup_user "${DS_AUDIT_ROOT}" "${FAKE_STATE}" "$@"
    run check_encryption
    t_has "${name}" "${OUT}" "${want}"
}
unrestricted="[FAIL] 1 of pi-backup's 1 authorized key(s) lack"
key_case "a plain key fails" "${unrestricted}" 'ssh-ed25519 AAAAFAKE backup-host'
key_case "no from= fails" "${unrestricted}" 'command="/usr/local/bin/backup-read" ssh-ed25519 AAAAFAKE backup-host'
key_case "no command= fails" "${unrestricted}" 'from="192.0.2.10" ssh-ed25519 AAAAFAKE backup-host'
key_case "from=\"*\" restricts nothing" "${unrestricted}" 'command="/bin/true",from="*" ssh-ed25519 AAAAFAKE backup-host'
key_case "nor does every address" "${unrestricted}" 'command="/bin/true",from="0.0.0.0/0,::/0" ssh-ed25519 AAAAFAKE backup-host'
key_case "an allow-all pattern opens a list" "${unrestricted}" 'command="/bin/true",from="192.0.2.10,*" ssh-ed25519 AAAAFAKE backup-host'
key_case "so does a wildcard-only address" "${unrestricted}" 'command="/bin/true",from="*.*.*.*" ssh-ed25519 AAAAFAKE backup-host'
key_case "or half of the internet" "${unrestricted}" 'command="/bin/true",from="0.0.0.0/1" ssh-ed25519 AAAAFAKE backup-host'
key_case "only exceptions restrict nothing" "${unrestricted}" 'command="/bin/true",from="!192.0.2.1" ssh-ed25519 AAAAFAKE backup-host'
key_case "exceptions to real networks are fine" "[PASS] pi-backup's 1 authorized key(s)" \
    'command="/bin/true",from="!192.0.2.1,192.0.2.0/24,10.0.0.0/8" ssh-ed25519 AAAAFAKE backup-host'
key_case "options inside a quoted command do not count" "${unrestricted}" 'command="x from=y",no-pty ssh-ed25519 AAAAFAKE backup-host'
key_case "quoted blanks and commas are part of the command" "[PASS] pi-backup's 1 authorized key(s)" \
    'command="rsync --server -logDtpr . /, x",from="192.0.2.10,198.51.100.0/24" ssh-ed25519 AAAAFAKE backup-host'
key_case "one restricted and one not" "[FAIL] 1 of pi-backup's 2 authorized key(s) lack" \
    'command="/bin/true",from="192.0.2.10" ssh-ed25519 AAAAFAKE backup-host' 'ssh-rsa AAAAFAKE someone'
key_case "no key is a warning" "[WARN] pi-backup has no authorized key" '# removed'

#===============================================================================
t_section "disk encryption: without the library"
#===============================================================================
encrypted
(
    unset -f ds_unlock_is_encrypted
    check_encryption
) >"${T_TMP}/out" 2>&1
t_has "an encrypted machine is not passed over silently" "$(<"${T_TMP}/out")" "[WARN] Disk encryption was not checked: lib/boot_unlock.sh"
reset
(
    unset -f ds_unlock_is_encrypted
    check_encryption
) >"${T_TMP}/out" 2>&1
t_has "without a crypttab entry it is only said" "$(<"${T_TMP}/out")" "[INFO] Disk encryption was not checked"

#===============================================================================
t_section "the unlock node is expected to be offline on an encrypted root"
#===============================================================================
t_fake_commands tailscale
tailnet='{"Self":{"ExitNodeOption":true},"Peer":{"a":{"HostName":"unlock-node","OS":"linux","Online":false,"Tags":["tag:initramfs"]},
    "b":{"HostName":"laptop","OS":"linux","Online":true}}}'
encrypted
state tailscale.json "${tailnet}"
run check_tailscale
t_has "its offline node is expected" "${OUT}" "[PASS] No tailnet device is offline unexpectedly (off as expected: unlock-node)"
t_eq "and not a warning" "${WARN_COUNT}" 0
state tailscale.json "${tailnet/\"Online\":true/\"Online\":false}"
run check_tailscale
t_has "another offline device still warns" "${OUT}" "[WARN] Tailnet devices that are offline: laptop (linux)"
reset
state tailscale.json "${tailnet}"
run check_tailscale
t_has "without an encrypted root it warns as before" "${OUT}" "[WARN] Tailnet devices that are offline: unlock-node (linux)"
rm -f "${T_TMP}/bin/tailscale"

#===============================================================================
t_section "the live Pi is healthy"
#===============================================================================
# The state the Pi is in after 2026-12-21: persistent journal, no autologin, a hand-made
# NOPASSWD rule, Connect installed but off, no rule for 3000, X11 off, ModemManager off,
# a healthy NVMe, no throttling (readable by root only, as /dev/vcio is), a current EEPROM, the
# new Unbound with the old shim mounted, Pi-hole blocking switched off by its owner, the two
# noises that are known and not faults: a trickle of FTL "Connection prematurely closed" lines
# and the speedtest target waiting for its first hourly scrape - and the LUKS2 root with its
# remote unlock and pull-backup account
unbound_live
state "docker.mounts.${UB}" "/etc/localtime
/etc/unbound/custom.conf.d
/opt/unbound/etc/unbound/unbound.conf"
put "${DS_AUDIT_ROOT}/etc/machine-id" "${MID}"
put "${DS_AUDIT_ROOT}/etc/systemd/journald.conf.d/99-persistent.conf" "[Journal]
Storage=persistent
SystemMaxUse=500M
MaxRetentionSec=30day"
mkdir -p "${DS_AUDIT_ROOT}/var/log/journal/${MID}" "${DS_AUDIT_ROOT}/dev"
: >"${DS_AUDIT_ROOT}/dev/nvme0"
put "${DS_AUDIT_ROOT}/etc/sudoers.d/010_tester-nopasswd" "tester ALL=(ALL) NOPASSWD: ALL"
: >"${FAKE_STATE}/pkg.rpi-connect-lite"
state enabled.rpi-connect-lite.service disabled
state enabled.ModemManager.service disabled
state active.ModemManager.service inactive
state sshd.T "x11forwarding no"
ufw_status "22/tcp                     ALLOW       Anywhere
8443/tcp                   ALLOW       Anywhere
8080/tcp                   ALLOW       192.0.2.0/24
9050/tcp                   ALLOW       198.51.100.0/24
44444                      ALLOW       192.0.2.0/24"
state smartctl.out "${SMART_OK}"
state throttled 0x0
state eeprom.out "BOOTLOADER: up to date
   CURRENT: Thu 12 Dec 2024 02:07:09 PM UTC (1733926029)"
state docker.exec.test ""
state docker.exec.stat "$(date +%s)"
state docker.exec.date "2026-12-19"
state docker.exec.grep "37"
state docker.exec.pihole-FTL.dns.blocking.active "false"
prom_targets prometheus:up nodeexp:up pihole:up ping:up speedtest:unknown
ROOT_ACCESS=allowed
rm -f "${FAKE_STATE}/vcgencmd.open"
unlock_layout "${DS_AUDIT_ROOT}" "${FAKE_STATE}"
unlock_backup_user "${DS_AUDIT_ROOT}" "${FAKE_STATE}"

PASS_COUNT=0 WARN_COUNT=0 FAIL_COUNT=0
{
    check_system_hardening
    check_encryption
    check_throttling
    check_nvme
    check_eeprom
    check_unbound
    check_pihole_details pihole
    check_monitoring
} >"${T_TMP}/out" 2>&1
OUT=$(<"${T_TMP}/out")
t_lacks "no warning anywhere" "${OUT}" "[WARN]"
t_lacks "no failure anywhere" "${OUT}" "[FAIL]"
t_eq "no warning or failure counted" "${WARN_COUNT} ${FAIL_COUNT}" "0 0"
t_has "the FTL trickle is counted, not warned about" "${OUT}" "[PASS] Pi-hole FTL logged 37 \"Connection prematurely closed\" lines today"
t_has "the speedtest waiting for its first scrape is a note" "${OUT}" "[INFO] 1 of 5 Prometheus targets have not been scraped yet (jobs: speedtest)"
t_has "the journal is persistent" "${OUT}" "[PASS] The journal is persistent"
t_has "autologin is off" "${OUT}" "[PASS] No console autologin"
t_has "the hand-made sudo rule is only shown" "${OUT}" "[INFO] Passwordless sudo is set up by hand"
t_has "Connect is off" "${OUT}" "[PASS] Raspberry Pi Connect is installed (rpi-connect-lite) but off"
t_has "no rule for 3000" "${OUT}" "[PASS] No UFW rule opens port 3000"
t_has "X11 is off" "${OUT}" "[PASS] SSH X11 forwarding is off"
t_has "ModemManager is off" "${OUT}" "[PASS] ModemManager is off"
t_has "NVMe" "${OUT}" "[PASS] NVMe nvme0 SMART is healthy"
t_has "no throttling" "${OUT}" "[PASS] No under-voltage or throttling since boot"
t_has "EEPROM" "${OUT}" "[PASS] The EEPROM bootloader is up to date"
t_has "the encrypted root can be unlocked remotely" "${OUT}" "[PASS] The boot image initramfs_2712 holds Dropbear"

t_finish
