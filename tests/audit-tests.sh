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
# this file sources; the command substitutions in the assertions are compared, never checked
# shellcheck disable=SC2034,SC2154,SC2312

T_NAME="audit"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

export FAKE_STATE="${T_TMP}/state"
export HOME="${T_TMP}/home"
export DS_AUDIT_ROOT="${T_TMP}/root"
t_fake_commands sudo systemctl sshd dpkg-query pgrep vcgencmd smartctl nvme rpi-eeprom-update systemd-analyze docker ufw

# shellcheck disable=SC1091
source "${T_PI}/pi-audit.sh"

# The tests are the same for root and for a user: reads that need root are allowed or
# denied here, not by sudo
ROOT_ACCESS=allowed
run_root() {
    [[ "${ROOT_ACCESS}" == "allowed" ]] || return 1
    "$@"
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
t_has "clean.conf sorts after 99-persistent.conf and its limits win" "${OUT}" "limit 100M, kept 7day"
t_lacks "the storage stays persistent" "${OUT}" "[WARN]"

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
ROOT_ACCESS=allowed

ufw_status "22/tcp                     ALLOW       Anywhere
8443/tcp                   ALLOW       Anywhere                   # Bridge
18080                      ALLOW       Anywhere
13000                      ALLOW       Anywhere
30000/tcp                  ALLOW       Anywhere
2000:3000/tcp              ALLOW       Anywhere
3000                       ALLOW OUT   Anywhere
3000                       ALLOW FWD   Anywhere
9050/tcp                   ALLOW       192.0.2.0/24"
run check_ufw_stale_port
t_has "ports that only contain 3000" "${OUT}" "[PASS] No UFW rule opens port 3000"
counts "18080, 13000, 30000, a range, OUT and FWD" 1 0 0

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
state "docker.port.${UB}" "5335/tcp -> 127.0.0.1:5335"
run check_unbound
t_has "published on loopback is a note" "${OUT}" "[INFO] Unbound is published on 127.0.0.1:5335"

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
t_section "the live Pi is healthy"
#===============================================================================
# The state the Pi is in after 2026-12-19: persistent journal, no autologin, a hand-made
# NOPASSWD rule, Connect installed but off, no rule for 3000, X11 off, ModemManager off,
# a healthy NVMe, no throttling, a current EEPROM, the new Unbound with the old shim
# mounted, Pi-hole blocking switched off by its owner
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
state docker.exec.grep "0"
state docker.exec.pihole-FTL.dns.blocking.active "false"

PASS_COUNT=0 WARN_COUNT=0 FAIL_COUNT=0
{
    check_system_hardening
    check_throttling
    check_nvme
    check_eeprom
    check_unbound
    check_pihole_details pihole
} >"${T_TMP}/out" 2>&1
OUT=$(<"${T_TMP}/out")
t_lacks "no warning anywhere" "${OUT}" "[WARN]"
t_lacks "no failure anywhere" "${OUT}" "[FAIL]"
t_eq "no warning or failure counted" "${WARN_COUNT} ${FAIL_COUNT}" "0 0"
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

t_finish
