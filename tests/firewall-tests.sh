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
t_section "ranges: which ports a rule opens"
#===============================================================================
# ds_ufw_rule_ports prints a range as one item ("3000:3010"), so comparing items finds only a rule
# that names the port; a rule that opens it through a range has to be found by the numbers.
covers() {
    ds_ufw_rule_covers "$1" "$2"
}
t_ok "an exact port" covers "ufw allow 3000/tcp" 3000
t_ok "a range starting at the port" covers "ufw allow 3000:3010/tcp" 3000
t_ok "a range ending at the port" covers "ufw allow 2000:3000/tcp" 3000
t_ok "a range through the port" covers "ufw allow 2990:3010/tcp" 3000
t_ok "a list with a range through the port" covers "ufw allow 8443,2990:3010/tcp" 3000
t_ok "the same list opens 8443 too" covers "ufw allow 8443,2990:3010/tcp" 8443
t_ok "a range with no protocol" covers "ufw allow 2990:3010" 3000
t_ok "a range in the full syntax" covers "ufw allow in on eth0 to any port 2990:3010 proto tcp" 3000
t_not "a range that stops short" covers "ufw allow 2000:2999/tcp" 3000
t_not "a range that starts after" covers "ufw allow 3001:3010/tcp" 3000
t_not "13000 is not 3000" covers "ufw allow 13000/tcp" 3000
t_not "a range far above" covers "ufw allow 30000:30010/tcp" 3000
t_not "a source port range is not the destination" covers "ufw allow from any port 2990:3010 to any port 22 proto tcp" 3000
t_not "a range in a comment" covers "ufw allow 8080/tcp comment 'was 2990:3010'" 3000
t_not "a rule with no port" covers "ufw allow in on tailscale0" 3000
# bash reads 0800 as octal in arithmetic, and 0850 is not even a number there
t_ok "a leading zero is decimal" covers "ufw allow 0800:0900/tcp" 850

t_ok "a range that includes 3000 opens it" _dsy_ufw_rule_mixes_stale_port "ufw allow 3000:3010/tcp"
t_ok "a range that ends at 3000" _dsy_ufw_rule_mixes_stale_port "ufw allow 2000:3000/tcp"
t_ok "a range through 3000" _dsy_ufw_rule_mixes_stale_port "ufw allow 2990:3010/tcp"
t_ok "a limit rule counts as opening it" _dsy_ufw_rule_mixes_stale_port "ufw limit 3000:3010/tcp"
t_ok "a limit rule in a list" _dsy_ufw_rule_mixes_stale_port "ufw limit 3000,9050/tcp"
t_not "a range that stops short does not" _dsy_ufw_rule_mixes_stale_port "ufw allow 2000:2999/tcp"
t_not "a range that starts after does not" _dsy_ufw_rule_mixes_stale_port "ufw allow 3001:3010/tcp"
t_not "a deny rule opens nothing" _dsy_ufw_rule_mixes_stale_port "ufw deny 3000:3010/tcp"
t_not "an outbound range opens nothing here" _dsy_ufw_rule_mixes_stale_port "ufw allow out 3000:3010/tcp"
t_not "a range is never the rule for 3000 alone" stale "ufw allow 3000:3010/tcp"

covered() {
    ds_ufw_rule_covered_preserved "$1"
}
t_eq "a range through the Bridge's 8443" "$(covered "ufw allow 8400:8500/tcp")" "8443 (the Death Star Bridge, HTTPS)"
t_eq "a range through two kept ports, in the order kept" "$(covered "ufw allow 8000:9100/tcp")" \
    "8443 (the Death Star Bridge, HTTPS), 8080 (the Death Star Bridge, plain HTTP), 9050 (Tor's SOCKS proxy)"
t_eq "a list and a range" "$(covered "ufw allow 8443,9000:9100/tcp")" "8443 (the Death Star Bridge, HTTPS), 9050 (Tor's SOCKS proxy)"
t_eq "a range through the Fing agent" "$(covered "ufw allow 40000:50000/udp")" "44444 (the Fing agent)"
t_eq "a range through none of them" "$(covered "ufw allow 5000:5100/tcp")" ""
t_eq "a rule with no port" "$(covered "ufw allow from 192.0.2.5")" ""
t_eq "a rule that names the port outright" "$(covered "ufw allow 8443/tcp")" "8443 (the Death Star Bridge, HTTPS)"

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

t_section "setup: a range is reported by name, never kept"
new_env
RANGES=(
    "ufw allow 8400:8500/tcp comment 'lab range'"
    "ufw allow 8443,9000:9100/tcp"
    "ufw allow 3000:3010/tcp"
    "ufw allow 5000:5100/tcp"
    "ufw allow 40000:50000/udp"
    "ufw allow 8443/tcp comment 'Death Star Bridge'"
)
seed "ufw allow 22/tcp" "${RANGES[@]}"
ds_ufw_snapshot
t_eq "only the rule that names 8443 outright is kept" "${#DS_UFW_KEPT_RULES[@]}" 1
ufw --force reset
ufw allow 22/tcp
ds_ufw_replay >/dev/null
ds_ufw_report_dropped >"${T_TMP}/out" 2>&1
out="$(<"${T_TMP}/out")"
for rule in "${RANGES[@]:0:5}"; do
    t_not "a range is not replayed as written: ${rule}" has_rule "${rule}"
done
t_ok "the rule that names 8443 outright survived" has_rule "ufw allow 8443/tcp comment 'Death Star Bridge'"
t_has "a range through 8443 names the Bridge" "${out}" "ufw allow 8400:8500/tcp comment 'lab range' (a range is not replayed as written); it opened 8443 (the Death Star Bridge, HTTPS)"
t_has "a list with a range names 8443 and Tor" "${out}" "it opened 8443 (the Death Star Bridge, HTTPS), 9050 (Tor's SOCKS proxy)"
t_has "a range through the Fing agent names it" "${out}" "it opened 44444 (the Fing agent)"
t_has "a range through none of them gets the generic message" "${out}" "did not carry this firewall rule over: ufw allow 5000:5100/tcp"
t_has "and its restore command" "${out}" "sudo ufw allow 5000:5100/tcp"
t_lacks "which does not claim to know what it was for" "${out}" "5000:5100/tcp (a range"
t_has "a range through 3000 says several ports or a range" "${out}" "ufw allow 3000:3010/tcp (it names several ports or a range"
t_has "and keeps 3000 out of what to add back" "${out}" "not 3000: ntopng listens on 127.0.0.1 only"
t_has "the way back for a range through a kept port" "${out}" "Put it back as it was (sudo ufw allow 8400:8500/tcp comment 'lab range') or open only what you need"

t_section "setup: a deny rule is not described as opening a port"
# The report said "it opened 8443" for every rule that reaches a kept port, so a "ufw deny 8400:8500/tcp" was
# described as having opened the Bridge's port, and told to be put back with "allow". A deny blocks, and is put back as a deny.
dropped_report() {
    new_env
    seed "ufw allow 22/tcp" "$@"
    ds_ufw_snapshot
    ufw --force reset
    ufw allow 22/tcp
    ds_ufw_replay >/dev/null
    ds_ufw_report_dropped 2>&1
}
out="$(dropped_report "ufw deny 8400:8500/tcp comment 'lab block'")"
t_has "a deny range through 8443 says it blocked the port" "${out}" \
    "ufw deny 8400:8500/tcp comment 'lab block' (a range is not replayed as written); it blocked 8443 (the Death Star Bridge, HTTPS)"
t_lacks "and not that it opened it" "${out}" "opened"
t_lacks "and does not suggest opening anything" "${out}" "sudo ufw allow"
t_has "it is put back as it was, a deny" "${out}" "Put it back as it was (sudo ufw deny 8400:8500/tcp comment 'lab block') or block only what you need: sudo ufw deny <port>/tcp"
out="$(dropped_report "ufw reject 40000:50000/udp")"
t_has "a reject range names the Fing agent as blocked" "${out}" "it blocked 44444 (the Fing agent)"
t_lacks "a reject is not an open either" "${out}" "opened"
out="$(dropped_report "ufw deny 8443,22/tcp")"
t_has "a deny list with a kept port and another says it blocked the kept one" "${out}" \
    "(it names several ports or a range, so it cannot be replayed as written); it blocked 8443 (the Death Star Bridge, HTTPS)"
t_lacks "and not that it opened it" "${out}" "opened"
t_has "its way back is a deny, port by port" "${out}" "Put back the ports you still want blocked one by one: sudo ufw deny <port>/tcp"
t_lacks "and it does not suggest an allow" "${out}" "sudo ufw allow"
t_lacks "or mention ntopng's port, which a deny does not open" "${out}" "ntopng listens"
out="$(dropped_report "ufw limit 8400:8500/tcp")"
t_has "a limit rule does open the port" "${out}" "it opened 8443 (the Death Star Bridge, HTTPS)"
out="$(dropped_report "ufw allow 8443,22/tcp")"
t_has "an allow list still says opened" "${out}" "it opened 8443 (the Death Star Bridge, HTTPS)"
t_has "and is added back with an allow" "${out}" "Add back the ports you still need one by one: sudo ufw allow <port>/tcp"
# a replay that failed was reported with its fix by the replay itself: the dropped report skips it, also for a deny
new_env
seed "ufw allow 22/tcp" "ufw deny 8443/tcp"
ds_ufw_snapshot
ufw --force reset
ufw allow 22/tcp
printf '%s\n' "deny 8443/tcp" >"${FAKE_STATE}/ufw.fail"
ds_ufw_replay >"${T_TMP}/out" 2>&1
out="$(ds_ufw_report_dropped 2>&1)"
t_has "the replay named the refused deny and its fix" "$(<"${T_TMP}/out")" "Add it by hand: sudo ufw deny 8443/tcp"
t_lacks "the report of what the reset dropped does not repeat it" "${out}" "ufw deny 8443/tcp"
rm -f "${FAKE_STATE}/ufw.fail"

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
    ds_ufw_snapshot >"${T_TMP}/snap.out" 2>&1
    echo "snapshot=$?" >"${T_TMP}/res"
    echo "kept=${#DS_UFW_KEPT_RULES[@]}" >>"${T_TMP}/res"
    echo "problems=${#DS_SYS_PROBLEMS[@]}" >>"${T_TMP}/res"
    ds_ufw_remove_stale
    echo "rc=$?" >>"${T_TMP}/res"
)
t_eq "nothing is kept" "$(sed -n 's/^kept=//p' "${T_TMP}/res")" 0
t_eq "removing the stale rule succeeds" "$(sed -n 's/^rc=//p' "${T_TMP}/res")" 0
t_eq "the snapshot says the rules could not be read: the caller must not reset" "$(sed -n 's/^snapshot=//p' "${T_TMP}/res")" 1
t_has "and says why" "$(<"${T_TMP}/snap.out")" "Could not read the firewall rules"
t_eq "and records a problem" "$(sed -n 's/^problems=//p' "${T_TMP}/res")" 1

#===============================================================================
t_section "setup: a ufw failure never leaves the firewall off or reset blind"
#===============================================================================
# setup.sh runs under "set -e" and "ufw --force reset" switches the firewall off, so a ufw command that
# failed between the reset and "ufw enable" ended the run right there: firewall off, the remaining rules
# never tried. The rest of this suite has no set -e and its fake ufw never fails, which is how that went
# unseen. So each case below runs in a subshell with set -e and pipefail on, calls the function as a
# bare statement the way setup.sh does, and has the fake ufw refuse chosen commands (FAKE_STATE/ufw.fail:
# one glob per line, matched against the arguments without --force).
fail_ufw() {
    printf '%s\n' "$@" >"${FAKE_STATE}/ufw.fail"
}

# run_reconfigure [args]: ds_ufw_reconfigure as setup.sh calls it. The "reached" line is only there when
# set -e did not end the shell inside the call.
run_reconfigure() {
    (
        set -e
        set -o pipefail
        ds_ufw_reconfigure "$@"
        echo "reached result=${DS_UFW_RESULT} problems=${#DS_SYS_PROBLEMS[@]} replay_failed=${#DS_UFW_REPLAY_FAILED_RULES[@]}"
        for p in "${DS_SYS_PROBLEMS[@]+"${DS_SYS_PROBLEMS[@]}"}"; do
            echo "problem: ${p}"
        done
    ) >"${T_TMP}/out" 2>&1
    RECON_RC=$?
    RECON_OUT="$(<"${T_TMP}/out")"
}

# the position of a ufw call in the order the fake saw them (0 when it never was called)
ufw_call() {
    local n
    n="$(grep -nF -m1 -- "ufw $1" "${FAKE_STATE}/calls.log" | cut -d: -f1)"
    echo "${n:-0}"
}

ufw_event() {
    grep -qx -- "$1" "${FAKE_STATE}/ufw.events" 2>/dev/null
}

# every ufw call that changes something, in order
ufw_changes() {
    grep '^ufw ' "${FAKE_STATE}/calls.log" | grep -v '^ufw show added$\|^ufw status$'
}

t_section "reconfigure: when nothing fails"
new_env
seed "ufw allow 22/tcp" "ufw allow 8443/tcp comment 'Death Star Bridge'" "ufw allow 3000/tcp"
run_reconfigure --grafana-port 3030 --tailscale
t_eq "it returns 0" "${RECON_RC}" 0
t_has "the firewall is reported active, with no problem" "${RECON_OUT}" "reached result=active problems=0"
t_eq "the rules are the managed ones, the kept one and Tailscale's, in that order" "$(<"$(rules_file)")" "ufw allow 22/tcp
ufw allow 80/tcp
ufw allow 53
ufw allow 3030/tcp
ufw allow 8443/tcp comment 'Death Star Bridge'
ufw allow in on tailscale0
ufw allow 41641/udp"
t_eq "the stale rule is not carried over" "$(grep -c 3000/tcp "$(rules_file)")" 0
t_eq "the last change is the enable" "$(ufw_changes | tail -n 1)" "ufw --force enable"
t_eq "and the first is the reset" "$(ufw_changes | head -n 1)" "ufw --force reset"
t_ok "the rules were read before the reset" test "$(ufw_call "show added")" -lt "$(ufw_call "--force reset")"
t_ok "the rules were backed up first" backup_has "ufw allow 3000/tcp"
t_has "the Bridge rule is reported as kept" "${RECON_OUT}" "Kept the firewall rule: ufw allow 8443/tcp comment 'Death Star Bridge'"
t_has "the stale rule is reported as removed" "${RECON_OUT}" "Removed the firewall rule for port 3000"

new_env
seed
run_reconfigure
t_has "a fresh install with neither option: SSH, web, DNS only" "$(<"$(rules_file)")" "ufw allow 22/tcp"
t_eq "three rules" "$(wc -l <"$(rules_file)" | tr -d ' ')" 3
t_has "and active" "${RECON_OUT}" "reached result=active problems=0"

t_section "reconfigure: one rule ufw refuses in the replay"
new_env
seed "ufw allow 22/tcp" "ufw allow 8443/tcp comment 'Death Star Bridge'" \
    "ufw allow in on tailscale0 to any port 9050 proto tcp comment 'Tor SOCKS tailnet'" "ufw allow 44444/udp"
fail_ufw "allow 8443/tcp*"
run_reconfigure --grafana-port 3030 --tailscale
t_has "set -e does not end the run on the refused rule" "${RECON_OUT}" "reached result=active"
t_eq "the function returns 0" "${RECON_RC}" 0
t_not "the refused rule is not there" has_rule "ufw allow 8443/tcp comment 'Death Star Bridge'"
t_ok "the rule after it was still put back" has_rule "ufw allow in on tailscale0 to any port 9050 proto tcp comment 'Tor SOCKS tailnet'"
t_ok "and the one after that" has_rule "ufw allow 44444/udp"
t_ok "the Tailscale rules after the replay were still added" has_rule "ufw allow 41641/udp"
t_ok "ufw was enabled" ufw_event enable
t_has "the refused rule is reported with the command that adds it" "${RECON_OUT}" "Add it by hand: sudo ufw allow 8443/tcp comment 'Death Star Bridge'"
t_has "and recorded as a problem" "${RECON_OUT}" "problem: UFW: could not put back the rule 'ufw allow 8443/tcp comment 'Death Star Bridge''"
t_has "and counted" "${RECON_OUT}" "replay_failed=1"
t_has "the user is told the firewall is on but a step failed" "${RECON_OUT}" "1 firewall step(s) above failed"
# the replay said it all: the report of what the reset dropped must not add the wrong explanation (it is not a range)
t_lacks "the refused rule is not reported a second time as dropped" "${RECON_OUT}" "did not carry this firewall rule over: ufw allow 8443/tcp"
t_lacks "and is not called a range" "${RECON_OUT}" "a range is not replayed as written"
t_lacks "and is not said to have opened a port" "${RECON_OUT}" "it opened 8443"

new_env
seed "ufw allow 8443/tcp" "ufw allow 44444/udp"
ds_ufw_snapshot
ufw --force reset
fail_ufw "allow 8443/tcp"
rm -f "${T_TMP}/replay.reached"
(
    set -e
    set -o pipefail
    ds_ufw_replay >/dev/null 2>&1
    echo reached >"${T_TMP}/replay.reached"
)
t_ok "ds_ufw_replay alone: a refused rule does not end a run under set -e" test -s "${T_TMP}/replay.reached"
t_ok "and the rule after it is put back" has_rule "ufw allow 44444/udp"

t_section "reconfigure: a rule ufw refuses is kept for the next run"
# The reset has already removed the rule from ufw when the replay fails, so "ufw show added" does not list it
# on the next run: without a copy that survives the run, trying again would find nothing to try and the rule
# would be gone for good. The copy is ufw-pending.txt in the backup directory.
pending() {
    printf '%s' "${DS_BACKUP_DIR}/ufw-pending.txt"
}
bridge="ufw allow 8443/tcp comment 'Death Star Bridge'"
new_env
seed "ufw allow 22/tcp" "${bridge}" "ufw allow 44444/udp"
fail_ufw "allow 8443/tcp*"
run_reconfigure
t_ok "the refused rule is saved for the next run" test -f "$(pending)"
t_eq "the file holds that rule, as ufw printed it, and only that rule" "$(<"$(pending)")" "${bridge}"
t_eq "the file is private" "$(stat -c %a "$(pending)")" 600
t_eq "and so is its directory" "$(stat -c %a "${DS_BACKUP_DIR}")" 700
t_has "the run says where it is saved and what happens next" "${RECON_OUT}" "saved in $(pending): the next run of setup tries them again"
t_has "and how to give the rule up" "${RECON_OUT}" "delete a line there to give that rule up"
rm -f "${FAKE_STATE}/ufw.fail"
run_reconfigure
t_has "the next run says it is trying the rule again" "${RECON_OUT}" "An earlier run could not put back this firewall rule, so it is tried again: ${bridge}"
t_ok "the rule is back, with its comment" has_rule "${bridge}"
t_eq "once" "$(grep -cxF -- "${bridge}" "$(rules_file)")" 1
t_eq "the rule that went back the first time is not doubled" "$(grep -cxF -- "ufw allow 44444/udp" "$(rules_file)")" 1
t_not "nothing is pending any more: the file is gone" test -e "$(pending)"
t_has "and the run has no problem to report" "${RECON_OUT}" "reached result=active problems=0 replay_failed=0"
run_reconfigure
t_lacks "a run after that has nothing to try again" "${RECON_OUT}" "tried again"

# refused again: still saved, once, and a problem again
new_env
seed "ufw allow 22/tcp" "${bridge}" "ufw allow 44444/udp"
fail_ufw "allow 8443/tcp*"
run_reconfigure
run_reconfigure
t_has "refused again: the retry is reported" "${RECON_OUT}" "so it is tried again: ${bridge}"
t_has "it is a problem again" "${RECON_OUT}" "problem: UFW: could not put back the rule '${bridge}'"
t_has "counted" "${RECON_OUT}" "replay_failed=1"
t_eq "the file still holds it once" "$(grep -cxF -- "${bridge}" "$(pending)")" 1
t_eq "and nothing else" "$(wc -l <"$(pending)" | tr -d ' ')" 1
t_ok "the other rule is still put back" has_rule "ufw allow 44444/udp"
rm -f "${FAKE_STATE}/ufw.fail"
run_reconfigure
t_ok "and once ufw takes it, it goes back and the file goes" has_rule "${bridge}"
t_not "the file is gone" test -e "$(pending)"

# two rules refused: both are saved; one taken later leaves the other pending
new_env
seed "ufw allow 22/tcp" "${bridge}" "ufw allow 44444/udp"
fail_ufw "allow 8443/tcp*" "allow 44444/udp"
run_reconfigure
t_eq "both refused rules are saved, in order" "$(<"$(pending)")" "${bridge}
ufw allow 44444/udp"
fail_ufw "allow 44444/udp"
run_reconfigure
t_ok "the next run puts back the one ufw takes now" has_rule "${bridge}"
t_eq "and only the one it still refuses stays pending" "$(<"$(pending)")" "ufw allow 44444/udp"

# the rule was added by hand in between (as the fix says): it is put back once
new_env
seed "ufw allow 22/tcp" "${bridge}"
fail_ufw "allow 8443/tcp*"
run_reconfigure
rm -f "${FAKE_STATE}/ufw.fail"
printf '%s\n' "${bridge}" >>"$(rules_file)"
run_reconfigure
t_eq "a rule that is both in ufw and in the file is put back once" "$(grep -cxF -- "${bridge}" "$(rules_file)")" 1
t_lacks "and is not announced as an earlier failure" "${RECON_OUT}" "tried again"
t_not "the file is gone" test -e "$(pending)"

# the file is plain text that a person may edit: only a rule setup keeps is put back, and nothing is run
new_env
seed "ufw allow 22/tcp"
mkdir -p "${DS_BACKUP_DIR}"
printf '%s\n' "ufw allow 5201/tcp" "ufw allow 8443,22/tcp" "ufw deny 22/tcp" "ufw allow 3000/tcp" "rm -rf /" "# a note" "" "   " \
    "ufw allow 44444/tcp comment 'Fing'" "ufw allow 8080/tcp" >"$(pending)"
printf '%s' "ufw allow 9050/tcp" >>"$(pending)"
run_reconfigure
t_not "an ordinary rule in the file is not put back" has_rule "ufw allow 5201/tcp"
t_not "a rule that mixes a kept port with another is not put back" has_rule "ufw allow 8443,22/tcp"
t_not "a deny for SSH is not put back" has_rule "ufw deny 22/tcp"
t_not "the stale 3000 rule is not put back" has_rule "ufw allow 3000/tcp"
t_not "a line that is no rule is not run" grep -q 'rm -rf' "${FAKE_STATE}/calls.log"
t_ok "a kept rule in it is put back, with its comment" has_rule "ufw allow 44444/tcp comment 'Fing'"
t_ok "the next one too" has_rule "ufw allow 8080/tcp"
t_ok "and the last line, which has no newline" has_rule "ufw allow 9050/tcp"
t_not "after a replay that refused nothing the file is gone" test -e "$(pending)"

# nothing refused, nothing saved: a fresh install makes no file and no directory
new_env
seed
run_reconfigure
t_not "no pending file" test -e "$(pending)"
t_not "and no backup directory" test -d "${DS_BACKUP_DIR}"
new_env
seed "ufw allow 22/tcp" "ufw allow 44444/udp"
run_reconfigure
t_not "every rule went back: no pending file" test -e "$(pending)"

# a run that does not reach the replay leaves what is saved alone
new_env
mkdir -p "${DS_BACKUP_DIR}"
printf '%s\n' "${bridge}" >"$(pending)"
seed "ufw allow 22/tcp"
fail_ufw "reset"
run_reconfigure
t_eq "ufw refuses the reset: the saved rule stays" "$(<"$(pending)")" "${bridge}"
new_env
mkdir -p "${DS_BACKUP_DIR}"
printf '%s\n' "${bridge}" >"$(pending)"
seed "ufw allow 22/tcp"
fail_ufw "show added"
run_reconfigure
t_eq "ufw cannot list its rules: the saved rule stays" "$(<"$(pending)")" "${bridge}"
t_ok "and nothing was reset" test "$(ufw_call "--force reset")" -eq 0

# the file cannot be written: the user is told, and it is a problem; the replay itself still ran
new_env
seed "ufw allow 22/tcp" "${bridge}" "ufw allow 44444/udp"
: >"${T_TMP}/notadir"
DS_BACKUP_DIR="${T_TMP}/notadir/backups"
fail_ufw "allow 8443/tcp*"
run_reconfigure
t_has "the user is told the next run will not know about the rule" "${RECON_OUT}" "so the next run will not know about them"
t_has "and it is a problem" "${RECON_OUT}" "problem: UFW: could not save the rules that were not put back to ${DS_BACKUP_DIR}/ufw-pending.txt"
t_ok "the rule after the refused one was still put back" has_rule "ufw allow 44444/udp"
t_ok "and ufw was still enabled" ufw_event enable

t_section "reconfigure: the rules cannot be read"
new_env
seed "ufw allow 22/tcp" "ufw allow 8443/tcp comment 'Death Star Bridge'"
cp "$(rules_file)" "${T_TMP}/rules.before"
fail_ufw "show added"
run_reconfigure --grafana-port 3030 --tailscale
t_has "the run goes on and says the firewall was left alone" "${RECON_OUT}" "reached result=untouched"
t_eq "it returns 0" "${RECON_RC}" 0
t_not "ufw was never reset" grep -q 'ufw --force reset' "${FAKE_STATE}/calls.log"
t_eq "no ufw command changed anything" "$(ufw_changes | wc -l | tr -d ' ')" 0
t_ok "the rules are exactly as they were" diff "${T_TMP}/rules.before" "$(rules_file)"
t_has "it says why" "${RECON_OUT}" "Could not read the firewall rules"
t_has "it says how to look" "${RECON_OUT}" "sudo ufw show added"
t_has "and records a problem" "${RECON_OUT}" "problem: UFW: the rules could not be read, so the firewall was not reset"
new_env
seed
ds_ufw_snapshot >/dev/null 2>&1
t_eq "an empty rule list is not an error" "$?" 0

t_section "reconfigure: ufw refuses to reset"
new_env
seed "ufw allow 22/tcp" "ufw allow 8443/tcp"
echo "Status: active" >"${FAKE_STATE}/ufw.status"
fail_ufw "reset"
run_reconfigure --grafana-port 3030
t_has "a firewall that is still on is untouched" "${RECON_OUT}" "reached result=untouched"
t_not "no rule is added on top of the old ones" grep -q '^ufw allow' "${FAKE_STATE}/calls.log"
t_has "the failure is reported" "${RECON_OUT}" "'ufw --force reset' failed"
t_has "and recorded" "${RECON_OUT}" "problem: UFW: the reset failed"
new_env
seed "ufw allow 22/tcp"
fail_ufw "reset"
run_reconfigure
t_has "a refused reset on a firewall that is off leaves it off" "${RECON_OUT}" "reached result=off"

t_section "reconfigure: ufw refuses to enable"
new_env
seed "ufw allow 8443/tcp"
fail_ufw "enable"
run_reconfigure --grafana-port 3030
t_has "the run goes on and says the firewall is off" "${RECON_OUT}" "reached result=off"
t_eq "it returns 0" "${RECON_RC}" 0
t_has "it says so" "${RECON_OUT}" "the firewall is OFF"
t_has "it prints the command" "${RECON_OUT}" "Fix: sudo ufw --force enable"
t_has "and records a problem" "${RECON_OUT}" "problem: UFW: the firewall could not be switched on"
t_ok "every rule was still added" has_rule "ufw allow 3030/tcp"

new_env
seed
: >"${FAKE_STATE}/ufw.stayoff"
run_reconfigure
t_has "an enable that succeeds without turning ufw on is caught by asking ufw" "${RECON_OUT}" "reached result=off"
t_has "and said" "${RECON_OUT}" "does not say the firewall is active"

t_section "reconfigure: SSH or DNS cannot be allowed"
# A deny-by-default firewall without them cuts off SSH and every DNS client: that is worse than the
# firewall staying off, so it is not enabled, and the rest of the rules are still added.
new_env
seed "ufw allow 8443/tcp"
fail_ufw "allow 22/tcp"
run_reconfigure --grafana-port 3030
t_has "SSH refused: the run goes on and the firewall is left off" "${RECON_OUT}" "reached result=off"
t_not "ufw was not enabled" ufw_event enable
t_has "it says it was held back and why" "${RECON_OUT}" "was NOT switched on: ufw could not allow SSH (22/tcp)"
t_has "it prints the failed command" "${RECON_OUT}" "Fix: sudo ufw allow 22/tcp"
t_ok "DNS was still allowed" has_rule "ufw allow 53"
t_ok "Grafana was still allowed" has_rule "ufw allow 3030/tcp"
t_ok "the Bridge rule was still put back" has_rule "ufw allow 8443/tcp"

new_env
seed
fail_ufw "allow 53"
run_reconfigure
t_has "DNS refused: the firewall is left off" "${RECON_OUT}" "reached result=off"
t_not "ufw was not enabled" ufw_event enable
t_has "and it names DNS" "${RECON_OUT}" "could not allow DNS (53)"

new_env
seed
fail_ufw "allow 22/tcp" "allow 53"
run_reconfigure
t_has "both refused: both are named" "${RECON_OUT}" "could not allow SSH (22/tcp), allow DNS (53)"

new_env
seed "ufw allow 8443/tcp"
fail_ufw "allow 80/tcp"
run_reconfigure --grafana-port 3030
t_has "the Pi-hole web port refused: the firewall is still enabled" "${RECON_OUT}" "reached result=active problems=1"
t_ok "ufw was enabled" ufw_event enable
t_has "and the failed step is named" "${RECON_OUT}" "Could not allow the Pi-hole web interface (80/tcp)"
t_ok "SSH and DNS are in" has_rule "ufw allow 53"

new_env
seed
fail_ufw "--force default*" "default*"
run_reconfigure
t_has "refused defaults do not stop the rules or the enable" "${RECON_OUT}" "reached result=active problems=2"

t_section "reconfigure: the ufw service cannot be enabled"
new_env
seed
: >"${FAKE_STATE}/fail.enable.ufw"
run_reconfigure
t_has "the firewall is still configured and enabled" "${RECON_OUT}" "reached result=active problems=1"
t_has "the user is warned it may not come back after a reboot" "${RECON_OUT}" "may not come back after a reboot"
t_has "with the command" "${RECON_OUT}" "Fix: sudo systemctl enable ufw"

t_section "the report of what the reset dropped, when the rules cannot be read back"
new_env
seed
DS_UFW_BEFORE=("ufw allow 18080/tcp")
fail_ufw "show added"
out="$(ds_ufw_report_dropped 2>&1)"
t_has "it says it could not look" "${out}" "Could not read the firewall rules back"
t_lacks "and does not report every rule as lost" "${out}" "did not carry this firewall rule over"
DS_UFW_BEFORE=()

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
# 3000 stays open through the list, so update must not report success: the one rule left alone is the one problem
t_eq "the list that still opens 3000 is the one problem recorded" "${#DS_SYS_PROBLEMS[@]}" 1
t_has "and it names the rule and the port" "${DS_SYS_PROBLEMS[0]}" "UFW: port 3000 is still open in a list with other ports: ufw allow 3000,9050/tcp"
: >"${FAKE_STATE}/calls.log"
rm -rf "${DS_BACKUP_DIR}"
ds_ufw_remove_stale >/dev/null 2>&1
t_not "a second run deletes nothing" grep -q 'ufw --force delete\|ufw delete' "${FAKE_STATE}/calls.log"
t_not "a second run makes no new backup" test -d "${DS_BACKUP_DIR}"

t_section "update: a range that includes 3000 is reported and left alone"
new_env
seed "ufw allow 22/tcp" "ufw allow 3000:3010/tcp" "ufw allow 2000:2999/tcp" "ufw allow 3001:3010/tcp" "ufw limit 2000:3000/tcp" \
    "ufw allow 8443,2990:3010/tcp" "ufw deny 3000:3010/udp"
: >"${FAKE_STATE}/calls.log"
ds_ufw_remove_stale >"${T_TMP}/out" 2>&1
out="$(<"${T_TMP}/out")"
t_ok "a range through 3000 is left alone" has_rule "ufw allow 3000:3010/tcp"
t_ok "a limit range ending at 3000 is left alone" has_rule "ufw limit 2000:3000/tcp"
t_ok "a list with a range is left alone" has_rule "ufw allow 8443,2990:3010/tcp"
t_ok "a range that stops short is left alone" has_rule "ufw allow 2000:2999/tcp"
t_ok "a range that starts after is left alone" has_rule "ufw allow 3001:3010/tcp"
t_ok "a deny rule is left alone" has_rule "ufw deny 3000:3010/udp"
t_not "nothing was deleted" grep -q 'ufw --force delete\|ufw delete' "${FAKE_STATE}/calls.log"
t_has "a range is named in a warning" "${out}" "opens port 3000 as part of a range, so it was left alone: ufw allow 3000:3010/tcp"
t_has "a range that ends at 3000 is named" "${out}" "left alone: ufw limit 2000:3000/tcp"
t_has "a list with a range is named" "${out}" "left alone: ufw allow 8443,2990:3010/tcp"
t_has "the warning says how to narrow it" "${out}" "narrow that range by hand so it no longer includes port 3000"
t_lacks "a range that stops short is not mentioned" "${out}" "2000:2999"
t_lacks "a range that starts after is not mentioned" "${out}" "3001:3010"
t_lacks "a deny rule is not mentioned" "${out}" "3000:3010/udp"
t_not "nothing was deleted, so nothing was backed up" test -d "${DS_BACKUP_DIR}"
# update deletes a rule for 3000 alone only, so a range that leaves 3000 open has to stop update from reporting success
t_eq "each rule that leaves 3000 open is a problem, and no other rule is" "${#DS_SYS_PROBLEMS[@]}" 3
t_has "a range through 3000 is recorded" "$(printf '%s\n' "${DS_SYS_PROBLEMS[@]}")" "UFW: port 3000 is still open through a range: ufw allow 3000:3010/tcp"
t_has "a limit range ending at 3000 is recorded" "$(printf '%s\n' "${DS_SYS_PROBLEMS[@]}")" "UFW: port 3000 is still open through a range: ufw limit 2000:3000/tcp"
t_has "a list with a range is recorded" "$(printf '%s\n' "${DS_SYS_PROBLEMS[@]}")" "UFW: port 3000 is still open through a range: ufw allow 8443,2990:3010/tcp"
t_lacks "a range that stops short is not" "$(printf '%s\n' "${DS_SYS_PROBLEMS[@]}")" "2000:2999"
t_lacks "a deny rule is not" "$(printf '%s\n' "${DS_SYS_PROBLEMS[@]}")" "deny"
# the same answer every run: nothing is deleted and the range is still there, so the next update says so again
DS_SYS_PROBLEMS=()
ds_ufw_remove_stale >/dev/null 2>&1
t_eq "a second run records them again" "${#DS_SYS_PROBLEMS[@]}" 3

new_env
seed "ufw allow 3000/tcp" "ufw allow 3000:3010/tcp"
ds_ufw_remove_stale >"${T_TMP}/out" 2>&1
t_not "the rule for 3000 alone goes next to a range" has_rule "ufw allow 3000/tcp"
t_ok "and the range stays" has_rule "ufw allow 3000:3010/tcp"
t_has "and is still reported" "$(<"${T_TMP}/out")" "as part of a range, so it was left alone"
t_eq "the delete is no problem, the range that is left is one" "${#DS_SYS_PROBLEMS[@]}" 1
t_ok "the rules were backed up before the delete" backups
t_ok "the backup holds the range too" backup_has "ufw allow 3000:3010/tcp"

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
