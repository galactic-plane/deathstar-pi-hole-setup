#!/bin/bash
#===============================================================================
# File: firewall-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the UFW handling in lib/system_hardening.sh: how a rule's
#              ports are read, which rules setup.sh keeps across "ufw --force
#              reset" (the Bridge's 8443 and 8080, Tor's 9050, the Fing agent's
#              44444: kept exactly as written, never created), and which rule
#              update.sh removes (an inbound allow for port 3000 alone).
#
#              UFW is the fake of tests/fixtures/fake-commands.sh: its rules are a
#              file in "ufw show added" notation, so a rule that survives a reset
#              can be compared byte for byte. No firewall is touched.
#
# Usage: ./tests/firewall-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# T_NAME, T_TMP and T_PI belong to lib/harness.sh and DS_SYS_PROBLEMS to the library under
# test; the command substitutions in the assertions are compared, never checked. A function that
# replaces one of the library's for a single test (_dsy_sudo) is called by the library, not here.
# shellcheck disable=SC2034,SC2154,SC2312,SC2317

T_NAME="firewall"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

export FAKE_STATE="${T_TMP}/env/state"
t_fake_commands ufw systemctl sshd journalctl crontab passwd loginctl getent dpkg-query apt-get
# shellcheck disable=SC1091
source "${T_PI}/lib/system_hardening.sh"

new_env() {
    rm -rf "${T_TMP}/env"
    export DS_SYS_ROOT="${T_TMP}/env/root" FAKE_STATE="${T_TMP}/env/state" FAKE_HOME="${T_TMP}/env/home" HOME="${T_TMP}/env/home"
    export DS_CONFIG_DIR="${T_TMP}/env/home" DS_BACKUP_DIR="${T_TMP}/env/backups"
    mkdir -p "${DS_SYS_ROOT}/etc/ufw" "${HOME}" "${FAKE_STATE}"
    DS_SYS_PROBLEMS=()
}

# seed <rule>...: the rules UFW holds ("ufw show added" notation)
seed() {
    printf '%s\n' "$@" >"${FAKE_STATE}/ufw.rules"
}

rules_file() {
    printf '%s' "${FAKE_STATE}/ufw.rules"
}

has_rule() {
    grep -qxF -- "$1" "$(rules_file)"
}

backups() {
    compgen -G "${DS_BACKUP_DIR}/ufw-added.*.txt"
}

backup_has() {
    grep -qF -- "$1" "${DS_BACKUP_DIR}"/ufw-added.*.txt
}

#===============================================================================
t_section "port matching"
#===============================================================================
ports() {
    local out
    out=$(ds_ufw_rule_ports "$1" | tr '\n' ' ')
    printf '%s' "${out% }"
}
t_eq "short rule" "$(ports "ufw allow 8443/tcp")" "8443"
t_eq "short rule with a comment" "$(ports "ufw allow 8443/tcp comment 'Bridge UI'")" "8443"
t_eq "ports in a comment are stripped first" "$(ports "ufw allow 8080/tcp comment 'not 3000 or 9050 or 44444'")" "8080"
t_eq "18080 is its own port" "$(ports "ufw allow 18080/tcp")" "18080"
t_eq "a combined list" "$(ports "ufw allow 8443,8080/tcp")" "8443 8080"
t_eq "a combined list with the stale port" "$(ports "ufw allow 3000,9050/tcp")" "3000 9050"
t_eq "no protocol" "$(ports "ufw allow 44444")" "44444"
t_eq "a range stays one item" "$(ports "ufw allow 6000:6007/tcp")" "6000:6007"
t_eq "full syntax, tailnet interface" "$(ports "ufw allow in on tailscale0 to any port 9050 proto tcp")" "9050"
t_eq "full syntax, from a network" "$(ports "ufw allow from 192.0.2.0/24 to any port 8080 proto tcp")" "8080"
t_eq "a source port is not the destination" "$(ports "ufw allow from any port 8080 to any port 22 proto tcp")" "22"
t_eq "an address-only rule has no port" "$(ports "ufw allow from 192.0.2.5")" ""
t_eq "an interface-only rule has no port" "$(ports "ufw allow in on tailscale0")" ""
t_eq "an outbound rule" "$(ports "ufw allow out 53")" "53"

verdict() {
    ds_ufw_rule_verdict "$1"
}
t_eq "Bridge 8443 is kept" "$(verdict "ufw allow 8443/tcp comment 'Death Star Bridge'")" keep
t_eq "Bridge 8080 is kept" "$(verdict "ufw allow 8080/tcp")" keep
t_eq "the Bridge's LAN rule is kept" "$(verdict "ufw allow from 192.0.2.0/24 to any port 8080 proto tcp")" keep
t_eq "18080 is not 8080" "$(verdict "ufw allow 18080/tcp")" other
t_eq "28443 is not 8443" "$(verdict "ufw allow 28443/tcp")" other
t_eq "8443 in a comment only is not 8443" "$(verdict "ufw allow 5201/tcp comment 'iperf, not 8443'")" other
t_eq "a list of kept ports is kept" "$(verdict "ufw allow 8443,8080/tcp")" keep
t_eq "a list of a kept and a managed port is mixed" "$(verdict "ufw allow 8443,22/tcp")" mixed
t_eq "Tor's tailnet rule is kept" "$(verdict "ufw allow in on tailscale0 to any port 9050 proto tcp")" keep
t_eq "Fing tcp is kept" "$(verdict "ufw allow 44444/tcp")" keep
t_eq "Fing udp is kept" "$(verdict "ufw allow 44444/udp")" keep
t_eq "Fing with no protocol is kept" "$(verdict "ufw allow 44444")" keep
t_eq "ssh is not on the list" "$(verdict "ufw allow 22/tcp")" other
t_eq "a range is not on the list" "$(verdict "ufw allow 8000:9000/tcp")" other
t_eq "a rule with no port is not on the list" "$(verdict "ufw allow in on tailscale0")" other

#===============================================================================
t_section "which rule is stale"
#===============================================================================
stale() {
    ds_ufw_rule_is_stale "$1"
}
t_ok "3000/tcp" stale "ufw allow 3000/tcp"
t_ok "3000 with no protocol" stale "ufw allow 3000"
t_ok "3000/udp" stale "ufw allow 3000/udp"
t_ok "3000 with a comment" stale "ufw allow 3000/tcp comment 'ntopng'"
t_ok "3000 from the LAN" stale "ufw allow from 192.0.2.0/24 to any port 3000 proto tcp"
t_ok "3000 on an interface" stale "ufw allow in on eth0 to any port 3000"
t_ok "limit 3000" stale "ufw limit 3000/tcp"
t_not "13000" stale "ufw allow 13000/tcp"
t_not "30000" stale "ufw allow 30000/tcp"
t_not "a range that contains 3000" stale "ufw allow 3000:3010/tcp"
t_not "a list that mixes 3000 with another port" stale "ufw allow 3000,9050/tcp"
t_not "a deny rule" stale "ufw deny 3000"
t_not "an outbound rule" stale "ufw allow out 3000"
t_not "a route rule" stale "ufw route allow proto tcp from any to any port 3000"
t_not "3000 only in a comment" stale "ufw allow 8080/tcp comment 'was 3000'"
t_not "3000 as the source port" stale "ufw allow from any port 3000 to any port 22 proto tcp"
t_ok "a list with 3000 is told apart as mixed" _dsy_ufw_rule_mixes_stale_port "ufw allow 3000,9050/tcp"
t_not "a rule for 3000 alone is not mixed" _dsy_ufw_rule_mixes_stale_port "ufw allow 3000/tcp"

#===============================================================================
t_section "setup: a reset keeps the live Pi's rules byte for byte"
#===============================================================================
new_env
LIVE=(
    "ufw allow 22/tcp"
    "ufw allow 53"
    "ufw allow 80/tcp"
    "ufw allow 3030/tcp"
    "ufw allow 8443/tcp comment 'Death Star Bridge'"
    "ufw allow 8080/tcp comment 'Bridge Cast announce'"
    "ufw allow in on tailscale0 to any port 9050 proto tcp comment 'Tor SOCKS tailnet'"
    "ufw allow 44444/tcp comment 'Fing agent'"
    "ufw allow 44444/udp comment 'Fing agent'"
    "ufw allow 18080/tcp"
    "ufw allow 3000/tcp"
    "ufw allow 5201/tcp comment 'iperf, not 8443'"
    "ufw allow 3000,9050/tcp"
)
seed "${LIVE[@]}"
ds_ufw_snapshot
t_eq "five rules are kept" "${#DS_UFW_KEPT_RULES[@]}" 5
t_eq "all thirteen were seen" "${#DS_UFW_BEFORE[@]}" 13
t_ok "the rules were backed up" backups
t_ok "the backup holds the stale rule too" backup_has "ufw allow 3000/tcp"
t_eq "the backup directory is private" "$(stat -c %a "${DS_BACKUP_DIR}")" 700

# the reset, then what setup.sh creates again, then the replay
ufw --force reset
ufw allow 22/tcp
ufw allow 53
ufw allow 80/tcp
ufw allow 3030/tcp
ds_ufw_replay >/dev/null
out="$(ds_ufw_report_dropped 2>&1)"
for rule in "${LIVE[@]:4:5}"; do
    t_ok "survived byte for byte: ${rule}" has_rule "${rule}"
done
t_not "the stale 3000 rule is gone" has_rule "ufw allow 3000/tcp"
t_not "18080 is not kept" grep -q 'ufw allow 18080/tcp' "$(rules_file)"
t_not "a comment that mentions 8443 does not keep a rule" grep -q 5201 "$(rules_file)"
t_has "the stale rule is reported as removed" "${out}" "Removed the firewall rule for port 3000"
t_has "18080 is reported with its restore command" "${out}" "sudo ufw allow 18080/tcp"
t_has "iperf is reported with its restore command" "${out}" "sudo ufw allow 5201/tcp comment 'iperf, not 8443'"
t_has "the mixed rule is reported" "${out}" "names several ports"
t_lacks "a rule setup creates again is not reported" "${out}" "allow 22/tcp"
t_eq "the Bridge's 8443 exists once" "$(grep -c 8443 "$(rules_file)")" 1

t_section "setup: the replay does not depend on what setup creates"
new_env
seed "ufw allow 22/tcp comment 'SSH'" "ufw allow 44444"
ds_ufw_snapshot
ufw --force reset
ufw allow 22/tcp
ds_ufw_replay >/dev/null
out="$(ds_ufw_report_dropped 2>&1)"
t_lacks "22 created again without its comment is not reported as dropped" "${out}" "allow 22/tcp"
t_ok "a bare 44444 is kept" has_rule "ufw allow 44444"

#===============================================================================
t_section "setup: a fresh install creates none of them"
#===============================================================================
new_env
seed
ds_ufw_snapshot
t_eq "nothing to keep" "${#DS_UFW_KEPT_RULES[@]}" 0
ufw --force reset
ufw allow 22/tcp
ufw allow 53
ds_ufw_replay >/dev/null
ds_ufw_report_dropped >/dev/null
for port in 8443 8080 9050 44444 3000; do
    t_not "a fresh install opens no ${port}" grep -q "${port}" "$(rules_file)"
done
t_not "no backup directory on a fresh install" test -d "${DS_BACKUP_DIR}"

t_section "no ufw installed"
new_env
mkdir -p "${T_TMP}/nobin"
for cmd in systemctl sshd journalctl crontab passwd loginctl getent dpkg-query apt-get; do
    ln -sf "$(t_fake_program)" "${T_TMP}/nobin/${cmd}"
done
(
    PATH="${T_TMP}/nobin:/usr/bin:/bin"
    ds_ufw_snapshot
    echo "kept=${#DS_UFW_KEPT_RULES[@]}" >"${T_TMP}/res"
    ds_ufw_remove_stale
    echo "rc=$?" >>"${T_TMP}/res"
)
t_eq "nothing is kept" "$(sed -n 's/^kept=//p' "${T_TMP}/res")" 0
t_eq "removing the stale rule succeeds" "$(sed -n 's/^rc=//p' "${T_TMP}/res")" 0

#===============================================================================
t_section "ufw only on sudo's PATH (/usr/sbin is not in a user's PATH on Debian)"
#===============================================================================
# A normal user's PATH has no sbin directories, yet sudo's secure_path has them. A "command -v ufw" in
# the user's shell said "no ufw", nothing was saved, and the reset deleted the Bridge's, Tor's and
# Fing's rules. The functions must ask ufw through sudo, which _dsy_sudo below emulates.
new_env
mkdir -p "${T_TMP}/sbin"
ln -sf "$(t_fake_program)" "${T_TMP}/sbin/ufw"
seed "ufw allow 22/tcp" "ufw allow 8443/tcp comment 'Death Star Bridge'" \
    "ufw allow in on tailscale0 to any port 9050 proto tcp comment 'Tor SOCKS tailnet'" "ufw allow 44444/udp" "ufw allow 3000/tcp"
(
    PATH="${T_TMP}/nobin:/usr/bin:/bin"
    _dsy_sudo() { PATH="${T_TMP}/sbin:${PATH}" "$@"; }
    if ! command -v ufw >/dev/null 2>&1; then
        echo "userpath=no-ufw" >"${T_TMP}/res"
    fi
    ds_ufw_snapshot
    echo "kept=${#DS_UFW_KEPT_RULES[@]}" >>"${T_TMP}/res"
    ds_ufw_remove_stale >/dev/null 2>&1
    echo "rc=$?" >>"${T_TMP}/res"
)
t_eq "the test's user PATH really has no ufw" "$(sed -n 's/^userpath=//p' "${T_TMP}/res")" "no-ufw"
t_eq "Bridge, Tor and Fing rules are all seen and kept" "$(sed -n 's/^kept=//p' "${T_TMP}/res")" 3
t_ok "the rules were backed up before a reset" backups
t_ok "the backup holds the Tor rule" backup_has "port 9050 proto tcp"
t_not "the stale 3000 rule is removed" has_rule "ufw allow 3000/tcp"
t_ok "the Bridge rule is intact" has_rule "ufw allow 8443/tcp comment 'Death Star Bridge'"
t_ok "Tor's rule is intact" has_rule "ufw allow in on tailscale0 to any port 9050 proto tcp comment 'Tor SOCKS tailnet'"
t_ok "Fing's rule is intact" has_rule "ufw allow 44444/udp"
t_ok "ssh is intact" has_rule "ufw allow 22/tcp"

#===============================================================================
t_section "update: the stale 3000 rule is removed, nothing else"
#===============================================================================
new_env
seed "ufw allow 22/tcp" "ufw allow 3000/tcp" "ufw allow 3000" "ufw allow 8443/tcp comment 'Death Star Bridge'" \
    "ufw allow 18080/tcp" "ufw allow 3000,9050/tcp" "ufw allow in on tailscale0 to any port 9050 proto tcp" \
    "ufw allow from 192.0.2.0/24 to any port 3000 proto tcp comment 'ntopng lan'" "ufw deny 3000/udp"
ds_ufw_remove_stale >"${T_TMP}/out" 2>&1
out="$(<"${T_TMP}/out")"
t_not "3000/tcp is deleted" has_rule "ufw allow 3000/tcp"
t_not "a bare 3000 is deleted" has_rule "ufw allow 3000"
t_not "the LAN rule for 3000 is deleted (its comment is ignored)" grep -q "port 3000 proto tcp" "$(rules_file)"
t_ok "the list with 9050 is left alone" has_rule "ufw allow 3000,9050/tcp"
t_ok "a deny rule is left alone" has_rule "ufw deny 3000/udp"
t_ok "the Bridge rule is intact" has_rule "ufw allow 8443/tcp comment 'Death Star Bridge'"
t_ok "18080 is intact" has_rule "ufw allow 18080/tcp"
t_ok "Tor's rule is intact" has_rule "ufw allow in on tailscale0 to any port 9050 proto tcp"
t_ok "ssh is intact" has_rule "ufw allow 22/tcp"
t_has "the mixed rule is warned about" "${out}" "mixes port 3000 with others"
t_ok "the rules were backed up first" backups
t_ok "the backup has the stale rule" backup_has "ufw allow 3000/tcp"
t_eq "no problem was recorded" "${#DS_SYS_PROBLEMS[@]}" 0
: >"${FAKE_STATE}/calls.log"
rm -rf "${DS_BACKUP_DIR}"
ds_ufw_remove_stale >/dev/null 2>&1
t_not "a second run deletes nothing" grep -q 'ufw --force delete\|ufw delete' "${FAKE_STATE}/calls.log"
t_not "a second run makes no new backup" test -d "${DS_BACKUP_DIR}"

t_section "update: a delete that fails is a problem, not a crash"
new_env
seed "ufw allow 3000/tcp"
: >"${FAKE_STATE}/ufw.deletefail"
ds_ufw_remove_stale >"${T_TMP}/out" 2>&1
rc=$?
t_eq "the call itself succeeds" "${rc}" 0
t_ok "a problem is recorded" test "${#DS_SYS_PROBLEMS[@]}" -ge 1
t_ok "the fix command is printed" grep -q 'sudo ufw --force delete allow 3000/tcp' "${T_TMP}/out"

t_section "update never creates a rule"
new_env
seed "ufw allow 22/tcp"
: >"${FAKE_STATE}/calls.log"
ds_ufw_remove_stale >/dev/null 2>&1
t_not "no ufw allow call at all" grep -q 'ufw allow' "${FAKE_STATE}/calls.log"

t_finish
