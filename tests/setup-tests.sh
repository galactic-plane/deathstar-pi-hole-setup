#!/bin/bash
#===============================================================================
# File: setup-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the parts of setup.sh that changed: the state file that
#              keeps the facts remove.sh needs, Raspberry Pi Connect being opt-in,
#              the default Docker log limits step, and harden_pi_security
#              (the firewall rules that survive a reset, the journal, ssh, the
#              diagnostic tools, what is left alone, and the autologin guard).
#
#              setup.sh runs main unconditionally, so it is never sourced: each
#              function is cut out of the file with sed and run against mocks of
#              the print helpers and sudo. The system's files are a tree under
#              DS_SYS_ROOT and the commands are the fakes of
#              tests/fixtures/fake-commands.sh. Nothing outside a temporary
#              directory is read or written and no firewall is touched.
#
# Usage: ./tests/setup-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# The variables below belong to the functions cut out of setup.sh and the mocks are called by
# them, never directly; the command substitutions in the assertions are compared, never checked.
# shellcheck disable=SC2016,SC2034,SC2154,SC2312,SC2317

T_NAME="setup"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

export USER="tester" FAKE_USER="tester"
export FAKE_STATE="${T_TMP}/env/state"
t_fake_commands ufw systemctl sshd journalctl crontab passwd loginctl getent dpkg-query apt-get
SETUP="${T_PI}/setup.sh"

cut_fn() {
    sed -n "/^$1() {/,/^}/p" "${SETUP}"
}

new_env() {
    rm -rf "${T_TMP}/env"
    export DS_SYS_ROOT="${T_TMP}/env/root" FAKE_STATE="${T_TMP}/env/state" FAKE_HOME="${T_TMP}/env/home" HOME="${T_TMP}/env/home"
    export DS_CONFIG_DIR="${T_TMP}/env/home" DS_BACKUP_DIR="${T_TMP}/env/backups"
    mkdir -p "${DS_SYS_ROOT}/etc/ssh" "${DS_SYS_ROOT}/etc/ufw" "${HOME}" "${FAKE_STATE}"
    echo "0123456789abcdef0123456789abcdef" >"${DS_SYS_ROOT}/etc/machine-id"
    printf 'Include /etc/ssh/sshd_config.d/*.conf\nX11Forwarding yes\n' >"${DS_SYS_ROOT}/etc/ssh/sshd_config"
    STATE_FILE="${T_TMP}/env/setup_state"
    OUT="${T_TMP}/env/out"
    : >"${OUT}"
    DRY_RUN=0
    DS_SYS_PROBLEMS=()
}

# --- the mocks the cut-out functions call ---
CYAN=""
NC=""
DRY_RUN=0
print_step() { echo "STEP: $*" >>"${OUT}"; }
print_status() { echo "STATUS: $*" >>"${OUT}"; }
print_success() { echo "OK: $*" >>"${OUT}"; }
print_warning() { echo "WARN: $*" >>"${OUT}"; }
print_error() { echo "ERR: $*" >>"${OUT}"; }
print_debug() { :; }
log_info() { :; }
is_state_complete() { return 1; }
command_exists() { [[ -n "${HAVE_TAILSCALE:-}" ]]; }
pgrep() { [[ -f "${FAKE_STATE}/rpi-connectd" ]]; }
# The commands the fakes know run; everything else is only logged
sudo() {
    echo "sudo $*" >>"${FAKE_STATE}/sudo.log"
    case "$1" in
        ufw | systemctl | apt-get | loginctl | journalctl | sshd) "$@" ;;
        apt) echo "apt $*" >>"${FAKE_STATE}/apt.log" ;;
        *) cat >/dev/null 2>&1 </dev/null || true ;;
    esac
    return 0
}

# shellcheck disable=SC1091
source "${T_PI}/lib/system_hardening.sh"
# the library prints with the caller's helpers when it has them
_dsh_info() { echo "INFO: $*" >>"${OUT}"; }
_dsh_ok() { echo "OK: $*" >>"${OUT}"; }
_dsh_warn() { echo "WARN: $*" >>"${OUT}"; }
_dsh_err() { echo "ERR: $*" >>"${OUT}"; }
_dsh_fix() { echo "FIX: $*" >>"${OUT}"; }

for fn in set_state record_state_fact get_current_state rpi_connect_pkg_installed rpi_connect_opted_in \
    configure_rpi_connect_for_console configure_docker_log_defaults harden_pi_security; do
    # shellcheck disable=SC1090
    source <(cut_fn "${fn}")
done

out_text() {
    cat "${OUT}"
}

state_has() {
    grep -qx -- "$1" "${STATE_FILE}"
}

file_has_text() {
    [[ -s "$1" ]]
}

#===============================================================================
t_section "the state file keeps the facts remove.sh needs"
#===============================================================================
new_env
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
echo "PI5_PREV_TARGET=graphical.target" >>"${STATE_FILE}"
set_state "RPI_CONNECT_CONSOLE"
t_eq "the state is line one" "$(head -n1 "${STATE_FILE}")" "RPI_CONNECT_CONSOLE"
t_eq "get_current_state reads only line one" "$(get_current_state)" "RPI_CONNECT_CONSOLE"
t_ok "a fact survives set_state" state_has "PI5_PREV_TARGET=graphical.target"
set_state "HOSTNAME_CHANGE"
t_eq "a fact survives twice" "$(grep -c '^PI5_PREV_TARGET=' "${STATE_FILE}")" 1
t_eq "there is still one state line" "$(grep -vc '=' "${STATE_FILE}")" 1
record_state_fact "RPI_CONNECT_OPT_IN" "false"
record_state_fact "RPI_CONNECT_OPT_IN" "true"
t_eq "a repeated key is replaced" "$(grep -c '^RPI_CONNECT_OPT_IN=' "${STATE_FILE}")" 1
t_ok "the latest value wins" state_has "RPI_CONNECT_OPT_IN=true"
t_eq "the state line stays first" "$(head -n1 "${STATE_FILE}")" "HOSTNAME_CHANGE"
rm -f "${STATE_FILE}"
record_state_fact "X_FACT" "1"
t_eq "a fact with no state file gets a START line" "$(head -n1 "${STATE_FILE}")" "START"
set_state "SYSTEM_UPDATE"
t_ok "and keeps the fact" state_has "X_FACT=1"
rm -f "${STATE_FILE}"
set_state "SYSTEM_UPDATE"
t_eq "no facts: one line" "$(wc -l <"${STATE_FILE}" | tr -d ' ')" 1

#===============================================================================
t_section "Raspberry Pi Connect is opt-in"
#===============================================================================
connect_run() {
    (
        set -e
        set -o pipefail
        configure_rpi_connect_for_console
    ) >/dev/null 2>&1 </dev/null
}

new_env
unset DS_ENABLE_RPI_CONNECT
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
connect_run
out="$(out_text)"
t_not "by default: no apt call at all" file_has_text "${FAKE_STATE}/apt.log"
t_not "by default: no sudo call at all" file_has_text "${FAKE_STATE}/sudo.log"
t_ok "by default: the opt-in is recorded as false" state_has "RPI_CONNECT_OPT_IN=false"
t_ok "by default: nothing was installed before" state_has "RPI_CONNECT_ORIGINALLY_INSTALLED=false"
t_ok "by default: lite was not installed before" state_has "RPI_CONNECT_LITE_ORIGINALLY_INSTALLED=false"
t_eq "by default: the step completes" "$(head -n1 "${STATE_FILE}")" "RPI_CONNECT_CONSOLE"
t_has "by default: it says Connect is off" "${out}" "Raspberry Pi Connect is off"
t_has "by default: it says how to opt in" "${out}" "DS_ENABLE_RPI_CONNECT=yes before this step runs"
t_lacks "by default: it does not tell a finished setup to re-run" "${out}" "re-run"
t_lacks "by default: no warning when nothing is installed" "${out}" "WARN:"

new_env
: >"${FAKE_STATE}/pkg.rpi-connect-lite"
: >"${FAKE_STATE}/rpi-connectd"
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
connect_run
out="$(out_text)"
t_not "installed and running: still no sudo call" file_has_text "${FAKE_STATE}/sudo.log"
t_has "installed and running: warns that the daemon runs" "${out}" "its daemon is running"
t_has "installed and running: names the off switch" "${out}" "rpi-connect off"
t_ok "installed and running: lite is recorded as there before" state_has "RPI_CONNECT_LITE_ORIGINALLY_INSTALLED=true"
t_ok "installed and running: the opt-in is false" state_has "RPI_CONNECT_OPT_IN=false"

new_env
: >"${FAKE_STATE}/pkg.rpi-connect"
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
connect_run
out="$(out_text)"
t_has "installed, not running: says so" "${out}" "installed but not running"
t_ok "the full package is recorded" state_has "RPI_CONNECT_ORIGINALLY_INSTALLED=true"
t_not "the full package is not removed by default" file_has_text "${FAKE_STATE}/sudo.log"

for answer in no NO n 0 false; do
    new_env
    echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
    DS_ENABLE_RPI_CONNECT="${answer}" connect_run
    t_ok "DS_ENABLE_RPI_CONNECT=${answer} stays off" state_has "RPI_CONNECT_OPT_IN=false"
    t_not "DS_ENABLE_RPI_CONNECT=${answer}: no sudo call" file_has_text "${FAKE_STATE}/sudo.log"
done
for answer in maybe "" 2 enable; do
    new_env
    echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
    DS_ENABLE_RPI_CONNECT="${answer}" connect_run
    t_ok "DS_ENABLE_RPI_CONNECT='${answer}' (not a yes) stays off" state_has "RPI_CONNECT_OPT_IN=false"
done
for answer in yes YES y 1 true True; do
    new_env
    echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
    DS_ENABLE_RPI_CONNECT="${answer}" connect_run
    t_ok "DS_ENABLE_RPI_CONNECT=${answer} opts in" state_has "RPI_CONNECT_OPT_IN=true"
    t_ok "DS_ENABLE_RPI_CONNECT=${answer} installs lite" grep -q 'apt install -y rpi-connect-lite' "${FAKE_STATE}/apt.log"
done

new_env
: >"${FAKE_STATE}/pkg.rpi-connect"
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
DS_ENABLE_RPI_CONNECT=yes connect_run
out="$(out_text)"
t_ok "opted in: the full package is swapped out" grep -q 'apt remove -y rpi-connect' "${FAKE_STATE}/apt.log"
t_ok "opted in: and remembered for remove.sh" state_has "RPI_CONNECT_ORIGINALLY_INSTALLED=true"
t_has "opted in: how to sign in" "${out}" "rpi-connect signin"
t_has "opted in: how to turn it off" "${out}" "rpi-connect off"
t_eq "opted in: the state advances" "$(head -n1 "${STATE_FILE}")" "RPI_CONNECT_CONSOLE"

new_env
: >"${FAKE_STATE}/pkg.rpi-connect-lite"
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
DS_ENABLE_RPI_CONNECT=yes connect_run
t_not "opted in with lite already there: no second install" grep -q 'install -y rpi-connect-lite' "${FAKE_STATE}/apt.log"
t_ok "lite is remembered" state_has "RPI_CONNECT_LITE_ORIGINALLY_INSTALLED=true"

t_section "Raspberry Pi Connect: the prompt needs a terminal and defaults to no"
# prompt_case <answer> [DS_ENABLE_RPI_CONNECT]: runs the step under a pseudo-terminal, types the
# answer when asked, and prints whether it asked at all
prompt_case() {
    local script="${T_TMP}/prompt.sh" preset="${2:-}"
    {
        echo 'set -u'
        echo "export PATH='${PATH}' FAKE_STATE='${FAKE_STATE}' HOME='${HOME}'"
        echo "STATE_FILE='${STATE_FILE}'; OUT='${OUT}'; DRY_RUN=0; CYAN=''; NC=''"
        echo 'print_step() { :; }; print_status() { :; }; print_success() { :; }; print_warning() { :; }; print_debug() { :; }; log_info() { :; }'
        echo 'is_state_complete() { return 1; }'
        echo 'pgrep() { return 1; }'
        echo 'sudo() { echo "sudo $*" >>"${FAKE_STATE}/sudo.log"; case "$1" in apt) echo "apt $*" >>"${FAKE_STATE}/apt.log";; esac; return 0; }'
        if [[ -n "${preset}" ]]; then
            echo "export DS_ENABLE_RPI_CONNECT='${preset}'"
        else
            echo 'unset DS_ENABLE_RPI_CONNECT'
        fi
        cut_fn set_state
        cut_fn record_state_fact
        cut_fn get_current_state
        cut_fn rpi_connect_pkg_installed
        cut_fn rpi_connect_opted_in
        cut_fn configure_rpi_connect_for_console
        echo 'configure_rpi_connect_for_console'
    } >"${script}"
    python3 - "${script}" "$1" <<'PY'
import os, pty, select, sys, time

script, answer = sys.argv[1], sys.argv[2]
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", script])
buf = b""
sent = False
deadline = time.time() + 20
while time.time() < deadline:
    ready, _, _ = select.select([fd], [], [], 0.5)
    if ready:
        try:
            data = os.read(fd, 4096)
        except OSError:
            break
        if not data:
            break
        buf += data
        if not sent and b"(y/N)" in buf:
            os.write(fd, answer.encode() + b"\n")
            sent = True
    else:
        try:
            done, _ = os.waitpid(pid, os.WNOHANG)
        except ChildProcessError:
            break
        if done:
            break
sys.stdout.write("prompted=%s\n" % ("yes" if b"(y/N)" in buf else "no"))
PY
}

new_env
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
res="$(prompt_case "")"
t_has "a terminal is asked" "${res}" "prompted=yes"
t_ok "an empty answer means no" state_has "RPI_CONNECT_OPT_IN=false"
t_not "an empty answer installs nothing" file_has_text "${FAKE_STATE}/apt.log"

new_env
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
prompt_case "n" >/dev/null
t_ok "n means no" state_has "RPI_CONNECT_OPT_IN=false"

new_env
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
prompt_case "y" >/dev/null
t_ok "y means yes" state_has "RPI_CONNECT_OPT_IN=true"
t_ok "y installs lite" grep -q 'apt install -y rpi-connect-lite' "${FAKE_STATE}/apt.log"

new_env
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
res="$(prompt_case "y" "no")"
t_has "an explicit no is not asked about again" "${res}" "prompted=no"
t_ok "and stays off" state_has "RPI_CONNECT_OPT_IN=false"

new_env
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
res="$(prompt_case "n" "yes")"
t_has "an explicit yes is not asked about again" "${res}" "prompted=no"
t_ok "and opts in" state_has "RPI_CONNECT_OPT_IN=true"

#===============================================================================
t_section "the default Docker log limits step"
#===============================================================================
new_env
DRY_RUN=1
configure_docker_log_defaults >>"${OUT}" 2>&1
t_has "a dry run says what it would do" "$(out_text)" "[DRY-RUN] Would merge"
t_not "a dry run writes nothing" test -e "${DS_SYS_ROOT}/etc/docker/daemon.json"
DRY_RUN=0
configure_docker_log_defaults >>"${OUT}" 2>&1
t_ok "daemon.json is written" test -s "${DS_SYS_ROOT}/etc/docker/daemon.json"
t_ok "and is JSON" python3 -c "import json, sys; json.load(open(sys.argv[1]))" "${DS_SYS_ROOT}/etc/docker/daemon.json"
t_not "Docker is not restarted" grep -q 'docker' "${FAKE_STATE}/events"

#===============================================================================
t_section "harden_pi_security: a fresh install"
#===============================================================================
new_env
CONFIG_FILE="${T_TMP}/env/config"
echo 'ENABLE_MONITORING=Y' >"${CONFIG_FILE}"
DS_GRAFANA_PORT=3030
unset DS_REMOVE_AUTOLOGIN
harden_pi_security >>"${OUT}" 2>&1
rules="$(<"${FAKE_STATE}/ufw.rules")"
out="$(out_text)"
t_has "ssh" "${rules}" "ufw allow 22/tcp"
t_has "the Pi-hole web port" "${rules}" "ufw allow 80/tcp"
t_has "dns" "${rules}" "ufw allow 53"
t_has "grafana" "${rules}" "ufw allow 3030/tcp"
t_lacks "no Bridge UI port" "${rules}" "8443"
t_lacks "no Bridge HTTP port" "${rules}" "8080"
t_lacks "no Tor port" "${rules}" "9050"
t_lacks "no Fing port" "${rules}" "44444"
t_lacks "no stale 3000 rule" "${rules}" "ufw allow 3000"
t_eq "exactly the managed rules" "$(wc -l <<<"${rules}" | tr -d ' ')" 4
t_lacks "nothing is reported dropped" "${out}" "did not carry this firewall rule over"
t_ok "the journal drop-in is written" test -f "${DS_SYS_ROOT}/etc/systemd/journald.conf.d/99-persistent.conf"
t_not "no clean.conf is written any more" test -e "${DS_SYS_ROOT}/etc/systemd/journald.conf.d/clean.conf"
t_ok "the persistent journal directory exists" test -d "${DS_SYS_ROOT}/var/log/journal"
t_ok "the ssh drop-in is written" test -f "${DS_SYS_ROOT}/etc/ssh/sshd_config.d/99-hardening.conf"
t_ok "and says X11Forwarding no" grep -qx 'X11Forwarding no' "${DS_SYS_ROOT}/etc/ssh/sshd_config.d/99-hardening.conf"
t_not "password authentication is not touched" grep -rqi 'PasswordAuthentication' "${DS_SYS_ROOT}/etc/ssh/sshd_config.d"
t_has "the ModemManager step ran" "${out}" "ModemManager"
t_ok "nvme-cli is installed" test -f "${FAKE_STATE}/pkg.nvme-cli"
t_ok "and all four diagnostic tools" test -f "${FAKE_STATE}/pkg.rpi-eeprom"
t_not "avahi is not disabled (the printer and the Cast devices need mDNS)" grep -q 'avahi' "${FAKE_STATE}/calls.log"
t_not "cups is not disabled" grep -qi 'cups' "${FAKE_STATE}/calls.log"
t_not "wpa_supplicant is not disabled" grep -q 'wpa_supplicant' "${FAKE_STATE}/calls.log"
t_not "exim4 is not disabled" grep -q 'exim4' "${FAKE_STATE}/calls.log"
t_has "the autologin was checked" "${out}" "No console autologin on tty1"
t_not "no sudoers command" grep -q 'sudoers\|visudo\|NOPASSWD' "${FAKE_STATE}/sudo.log"

#===============================================================================
t_section "harden_pi_security: the live Pi's rules"
#===============================================================================
new_env
CONFIG_FILE="${T_TMP}/env/config"
echo 'ENABLE_MONITORING=Y' >"${CONFIG_FILE}"
cat >"${FAKE_STATE}/ufw.rules" <<'EOF'
ufw allow 22/tcp
ufw allow 80/tcp
ufw allow 53
ufw allow 3030/tcp
ufw allow 8443/tcp comment 'Bridge UI'
ufw allow from 192.0.2.0/24 to any port 8080 proto tcp
ufw allow in on tailscale0 to any port 9050 proto tcp comment 'Tor SOCKS on the tailnet'
ufw allow 44444/tcp
ufw allow 44444/udp
ufw allow 3000/tcp
ufw allow 3000,9050/tcp
ufw allow 18080/tcp
ufw allow 5201/tcp comment 'iperf, not 8443'
EOF
before="$(<"${FAKE_STATE}/ufw.rules")"
HAVE_TAILSCALE=1
harden_pi_security >>"${OUT}" 2>&1
unset HAVE_TAILSCALE
rules="$(<"${FAKE_STATE}/ufw.rules")"
out="$(out_text)"
for want in "ufw allow 8443/tcp comment 'Bridge UI'" \
    "ufw allow from 192.0.2.0/24 to any port 8080 proto tcp" \
    "ufw allow in on tailscale0 to any port 9050 proto tcp comment 'Tor SOCKS on the tailnet'" \
    "ufw allow 44444/tcp" "ufw allow 44444/udp"; do
    t_ok "kept byte for byte: ${want}" grep -qxF -- "${want}" "${FAKE_STATE}/ufw.rules"
done
t_lacks "the stale 3000 rule is gone" "${rules}" "ufw allow 3000/tcp"
t_lacks "a mixed 3000,9050 rule is not carried" "${rules}" "3000,9050"
t_lacks "18080 is not the Bridge's" "${rules}" "18080"
t_lacks "a comment that mentions 8443 does not keep a rule" "${rules}" "5201"
t_has "the mixed rule is reported" "${out}" "ufw allow 3000,9050/tcp"
t_has "18080 is reported with its restore command" "${out}" "sudo ufw allow 18080/tcp"
t_has "5201 is reported" "${out}" "ufw allow 5201/tcp"
t_has "the stale rule is reported as removed" "${out}" "Removed the firewall rule for port 3000"
t_lacks "a managed rule is not reported as lost" "${out}" "did not carry this firewall rule over: ufw allow 22/tcp"
t_lacks "grafana is not reported as lost" "${out}" "did not carry this firewall rule over: ufw allow 3030/tcp"
t_ok "the tailscale rule is created again" grep -qx 'ufw allow in on tailscale0' "${FAKE_STATE}/ufw.rules"
t_ok "the rules were backed up" compgen -G "${DS_BACKUP_DIR}/ufw-added.*.txt"
t_eq "the backup holds every old rule, taken before the reset" "$(cat "${DS_BACKUP_DIR}"/ufw-added.*.txt)" "${before}"
t_not "setup never created a rule for 3000" grep -q 'ufw allow 3000' "${FAKE_STATE}/calls.log"
cp "${FAKE_STATE}/ufw.rules" "${T_TMP}/rules.after1"
: >"${OUT}"
HAVE_TAILSCALE=1 harden_pi_security >>"${OUT}" 2>&1
t_ok "a second run keeps the same rules" diff "${T_TMP}/rules.after1" "${FAKE_STATE}/ufw.rules"

#===============================================================================
t_section "harden_pi_security: the autologin is guarded"
#===============================================================================
new_env
CONFIG_FILE="${T_TMP}/env/config"
echo 'ENABLE_MONITORING=N' >"${CONFIG_FILE}"
DROPIN="${DS_SYS_ROOT}/etc/systemd/system/getty@tty1.service.d/autologin.conf"
mkdir -p "${DROPIN%/*}"
printf '[Service]\nExecStart=\nExecStart=-/sbin/agetty --autologin tester --noclear %%I $TERM\n' >"${DROPIN}"
DS_REMOVE_AUTOLOGIN=no harden_pi_security >>"${OUT}" 2>&1
t_ok "DS_REMOVE_AUTOLOGIN=no keeps the drop-in" test -f "${DROPIN}"
t_has "and says so" "$(out_text)" "keeping the autologin"
: >"${OUT}"
harden_pi_security >>"${OUT}" 2>&1 </dev/null
t_ok "no terminal and no variable: the drop-in stays" test -f "${DROPIN}"

t_finish
