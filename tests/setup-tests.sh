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

t_section "configuration loading fails clearly without jq"
printf '{}\n' >"${T_TMP}/config.json"
CONFIG_OUT=$(CONFIG_SCRIPT_DIR="${T_PI}/lib" CONFIG_JSON_FILE="${T_TMP}/config.json" PATH="${T_TMP}/empty-path" \
    /bin/bash -c 'source "$1"' _ "${T_PI}/lib/config_loader.sh" 2>&1)
CONFIG_RC=$?
t_not "missing jq is not a successful load" test "${CONFIG_RC}" -eq 0
t_has "the message names the missing dependency and ignored config" "${CONFIG_OUT}" "jq is required to read"
t_has "the message says configuration was not loaded" "${CONFIG_OUT}" "configuration was not loaded"

#===============================================================================
t_section "no Pi script does any work when its configuration cannot be loaded"
#===============================================================================
# Each runs as a whole script from a copy, with a PATH that has the tools it uses but no jq, so nothing real can be
# reached: sudo only logs. setup.sh is never run: its lines up to the last library it sources are, with one echo after
NOJQ="${T_TMP}/nojq"
mkdir -p "${NOJQ}/bin" "${NOJQ}/jqbin" "${NOJQ}/pristine"
cp -r "${T_PI}/." "${NOJQ}/pristine/"
rm -f "${NOJQ}/pristine/lib/"*.log
sed -n '1,/^# Set default values if config_loader.sh/p' "${T_PI}/setup.sh" >"${NOJQ}/pristine/setup-preamble.sh"
echo 'echo "went on past the configuration"' >>"${NOJQ}/pristine/setup-preamble.sh"
for tool in awk basename bash cat chmod cp cut date df dirname env find free grep head hostname id ls mkdir mv pgrep \
    python3 readlink rm sed sleep sort stat tail tee timeout touch tr uname uniq wc whoami; do
    tool_path="$(command -v "${tool}")" && ln -s "${tool_path}" "${NOJQ}/bin/${tool}"
done
printf '#!/bin/bash\necho "sudo $*" >>"%s"\nexit 1\n' "${NOJQ}/sudo.log" >"${NOJQ}/bin/sudo"
chmod +x "${NOJQ}/bin/sudo"

# run_pi_script <script> <PATH> [option...]: "yes" answers a disclaimer, so a script that goes on shows how far
run_pi_script() {
    rm -rf "${NOJQ:?}/pi" "${NOJQ:?}/home" "${NOJQ}/sudo.log"
    mkdir -p "${NOJQ}/pi" "${NOJQ}/home"
    cp -r "${NOJQ}/pristine/." "${NOJQ}/pi/"
    [[ -z "${NO_CONFIG_JSON:-}" ]] || rm -f "${NOJQ}/pi/lib/config.json"
    NOJQ_OUT="$(cd "${NOJQ}/home" && printf 'yes\n' |
        env -i HOME="${NOJQ}/home" USER=tester PATH="$2" timeout 60 bash "${NOJQ}/pi/$1" "${@:3}" 2>&1)"
    NOJQ_RC=$?
}
stopped_before_any_work() {
    t_eq "$1: it stops with 1" "${NOJQ_RC}" 1
    t_lacks "$1: before the Rich bootstrap" "${NOJQ_OUT}" "Rich"
    t_not "$1: before anything as root" test -e "${NOJQ}/sudo.log"
    t_eq "$1: nothing is written in the home directory" "$(ls -A "${NOJQ}/home")" ""
    t_eq "$1: no log is started" "$(cd "${NOJQ}/pi/lib" && ls -- *.log 2>/dev/null)" ""
}
for script in update.sh status.sh remove.sh setup-preamble.sh; do
    run_pi_script "${script}" "${NOJQ}/bin"
    stopped_before_any_work "${script} without jq"
    t_has "${script} without jq: it says why" "${NOJQ_OUT}" "jq is required to read"
    t_has "${script} without jq: and what to do" "${NOJQ_OUT}" "sudo apt install jq"
done
for option in -h --help; do
    run_pi_script status.sh "${NOJQ}/bin" "${option}"
    t_eq "status.sh ${option} without jq: exits 0" "${NOJQ_RC}" 0
    t_has "status.sh ${option} without jq: shows usage" "${NOJQ_OUT}" "Usage:"
    t_lacks "status.sh ${option} without jq: and asks for nothing" "${NOJQ_OUT}" "jq is required"
done
t_lacks "setup.sh goes no further than the failing source" "${NOJQ_OUT}" "went on past the configuration"
if jq_path="$(command -v jq)"; then
    ln -s "${jq_path}" "${NOJQ}/jqbin/jq"
    for script in update.sh status.sh remove.sh; do
        NO_CONFIG_JSON=1 run_pi_script "${script}" "${NOJQ}/jqbin:${NOJQ}/bin"
        stopped_before_any_work "${script} without config.json"
        t_has "${script} without config.json: it says why" "${NOJQ_OUT}" "configuration was not loaded"
    done
    run_pi_script setup-preamble.sh "${NOJQ}/jqbin:${NOJQ}/bin"
    t_has "control, setup.sh with jq and config.json: it goes on" "${NOJQ_OUT}" "went on past the configuration"
else
    t_skip "the missing config.json cases" "jq is not installed"
fi

#===============================================================================
t_section "a suite never waits on its caller's stdin"
#===============================================================================
# The sudo mock below drains its input, so a suite started with an open pipe on stdin (a CI step, a tool
# that keeps the pipe) read it to the end and hung. The harness points stdin at /dev/null: a program
# that reads it must end at once, whatever the caller left open. A FIFO held open here is that pipe.
mkfifo "${T_TMP}/stdin.fifo"
exec 9<>"${T_TMP}/stdin.fifo"
rc=0
timeout 10 bash -c 'source "$1"; cat >/dev/null' _ "${T_ROOT}/tests/lib/harness.sh" <&9 || rc=$?
exec 9>&-
t_eq "a suite that reads stdin ends at once with a pipe open on it (124 is the timeout)" "${rc}" 0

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
# The commands the fakes know run; everything else is only logged (and its input read, as the real one would:
# the harness points the suite's own stdin at /dev/null, so what is read here is only what the function piped in)
sudo() {
    echo "sudo $*" >>"${FAKE_STATE}/sudo.log"
    case "$1" in
        ufw | systemctl | apt-get | loginctl | journalctl | sshd) "$@" ;;
        apt) echo "apt $*" >>"${FAKE_STATE}/apt.log" ;;
        *) cat >/dev/null 2>&1 || true ;;
    esac
    return 0
}

# shellcheck disable=SC1091
source "${T_PI}/lib/system_hardening.sh"
# The unlock guard of an encrypted root: not this machine's disk but an unencrypted one here (the guard itself is
# tested in unlock-tests.sh)
# shellcheck disable=SC1091
source "${T_PI}/lib/boot_unlock.sh"
ds_unlock_is_encrypted() { return 1; }
# the library prints with the caller's helpers when it has them
_dsh_info() { echo "INFO: $*" >>"${OUT}"; }
_dsh_ok() { echo "OK: $*" >>"${OUT}"; }
_dsh_warn() { echo "WARN: $*" >>"${OUT}"; }
_dsh_err() { echo "ERR: $*" >>"${OUT}"; }
_dsh_fix() { echo "FIX: $*" >>"${OUT}"; }

for fn in set_state record_state_fact state_fact record_state_fact_once get_current_state rpi_connect_pkg_installed rpi_connect_opted_in \
    configure_rpi_connect_for_console configure_docker_log_defaults harden_pi_security offer_autologin_removal \
    normalize_prompt_answer answer_is_yes answer_is_no normalize_yes_no_choice; do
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

new_env
printf 'HOSTNAME_CHANGE\nRPI_CONNECT_OPT_IN=true\nRPI_CONNECT_OPT_IN_EXTRA=x\n' >"${STATE_FILE}"
t_eq "state_fact reads a recorded value" "$(state_fact RPI_CONNECT_OPT_IN)" "true"
t_eq "state_fact is exact: a longer key is not a match" "$(state_fact RPI_CONNECT)" ""
t_eq "state_fact of a key never recorded is empty" "$(state_fact NOT_THERE)" ""
rm -f "${STATE_FILE}"
t_eq "state_fact with no state file is empty" "$(state_fact RPI_CONNECT_OPT_IN)" ""
record_state_fact_once "ONCE_FACT" "first"
record_state_fact_once "ONCE_FACT" "second"
t_ok "a fact recorded once keeps its first value" state_has "ONCE_FACT=first"
t_eq "and has one line" "$(grep -c '^ONCE_FACT=' "${STATE_FILE}")" 1
record_state_fact_once "ONCE_FACT" "false"
t_ok "a first value of false is kept too" state_has "ONCE_FACT=first"
record_state_fact_once "FALSE_FACT" "false"
record_state_fact_once "FALSE_FACT" "true"
t_ok "a false is a recorded value that a later true does not replace" state_has "FALSE_FACT=false"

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

t_section "Raspberry Pi Connect: a run that resumes keeps what the first run recorded"
# A run that stops after the swap and is started again finds rpi-connect gone and rpi-connect-lite
# there. Recording that would tell remove.sh the full package was never installed.
new_env
: >"${FAKE_STATE}/pkg.rpi-connect"
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
(
    set_state() { return 1; }
    set -e
    DS_ENABLE_RPI_CONNECT=yes configure_rpi_connect_for_console
) >/dev/null 2>&1 </dev/null
t_eq "the first run stopped before the step was marked complete" "$(head -n1 "${STATE_FILE}")" "PI5_OPTIMIZATIONS"
t_ok "the first run recorded the full package as there before" state_has "RPI_CONNECT_ORIGINALLY_INSTALLED=true"
t_ok "the first run recorded that lite was not" state_has "RPI_CONNECT_LITE_ORIGINALLY_INSTALLED=false"
t_ok "the first run recorded the opt-in" state_has "RPI_CONNECT_OPT_IN=true"
rm -f "${FAKE_STATE}/pkg.rpi-connect"
: >"${FAKE_STATE}/pkg.rpi-connect-lite"
DS_ENABLE_RPI_CONNECT=yes connect_run
t_ok "the resumed run: the full package is still recorded as there before" state_has "RPI_CONNECT_ORIGINALLY_INSTALLED=true"
t_ok "the resumed run: lite is still recorded as not there before" state_has "RPI_CONNECT_LITE_ORIGINALLY_INSTALLED=false"
t_eq "the resumed run: one line for each fact" "$(grep -c '^RPI_CONNECT_ORIGINALLY_INSTALLED=' "${STATE_FILE}")" 1
t_eq "the resumed run completes the step" "$(head -n1 "${STATE_FILE}")" "RPI_CONNECT_CONSOLE"

# the same, when the resumed run no longer says yes: the swap already happened
new_env
: >"${FAKE_STATE}/pkg.rpi-connect"
echo "PI5_OPTIMIZATIONS" >"${STATE_FILE}"
(
    set_state() { return 1; }
    set -e
    DS_ENABLE_RPI_CONNECT=yes configure_rpi_connect_for_console
) >/dev/null 2>&1 </dev/null
rm -f "${FAKE_STATE}/pkg.rpi-connect"
: >"${FAKE_STATE}/pkg.rpi-connect-lite"
unset DS_ENABLE_RPI_CONNECT
connect_run
out="$(out_text)"
t_ok "no longer a yes: the opt-in stays recorded, remove.sh must put the packages back" state_has "RPI_CONNECT_OPT_IN=true"
t_ok "no longer a yes: the full package is still recorded as there before" state_has "RPI_CONNECT_ORIGINALLY_INSTALLED=true"
t_has "no longer a yes: it says the earlier run's setup stays recorded" "${out}" "An earlier run of this step set Connect up"
t_eq "no longer a yes: the step completes" "$(head -n1 "${STATE_FILE}")" "RPI_CONNECT_CONSOLE"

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
        cut_fn normalize_prompt_answer
        cut_fn answer_is_yes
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
t_lacks "the autologin question is not part of the hardening state" "${out}" "console autologin"
t_not "no sudoers command" grep -q 'sudoers\|visudo\|NOPASSWD' "${FAKE_STATE}/sudo.log"

#===============================================================================
t_section "harden_pi_security: on an encrypted root what the upgrade rebuilt is verified at once"
#===============================================================================
new_env
CONFIG_FILE="${T_TMP}/env/config"
echo 'ENABLE_MONITORING=Y' >"${CONFIG_FILE}"
(
    ds_unlock_update_verify() { return 1; }
    harden_pi_security >>"${OUT}" 2>&1
)
t_eq "an upgrade that left a broken boot image stops setup" "$?" 1
t_ok "right after the upgrade" grep -q 'apt-get upgrade' "${FAKE_STATE}/sudo.log"
t_not "before the firewall is touched" ufw_ran reset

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
t_section "harden_pi_security: a ufw failure never leaves the firewall off or reset blind"
#===============================================================================
# setup.sh runs under set -e and "ufw --force reset" switches the firewall off, so one rule ufw refused
# between the reset and the enable ended setup right there: firewall off, the later rules never tried. The
# cases above have no set -e and a ufw that never fails. These run the function the way main does (a plain
# statement under set -e) against a fake ufw that refuses chosen commands: FAKE_STATE/ufw.fail holds one
# glob per line, matched against the arguments without --force.
harden_env() {
    new_env
    CONFIG_FILE="${T_TMP}/env/config"
    echo 'ENABLE_MONITORING=Y' >"${CONFIG_FILE}"
    DS_GRAFANA_PORT=3030
    printf '%s\n' "ufw allow 22/tcp" "ufw allow 8443/tcp comment 'Bridge UI'" "ufw allow 44444/tcp" "ufw allow 3000/tcp" \
        >"${FAKE_STATE}/ufw.rules"
}

run_hardening() {
    rm -f "${T_TMP}/reached"
    (
        set -e
        harden_pi_security
        echo reached >"${T_TMP}/reached"
    ) >>"${OUT}" 2>&1
    HARDEN_RC=$?
}

ufw_ran() {
    grep -qx -- "$1" "${FAKE_STATE}/ufw.events" 2>/dev/null
}

# one rule ufw refuses: the firewall is still switched on and the rule after it is still tried
harden_env
echo 'allow 8443/tcp*' >"${FAKE_STATE}/ufw.fail"
run_hardening
out="$(out_text)"
t_eq "the step returns 0" "${HARDEN_RC}" 0
t_ok "set -e did not end the run at the refused rule" test -f "${T_TMP}/reached"
t_ok "ufw was enabled" ufw_ran enable
t_has "ufw reports itself active" "$(<"${FAKE_STATE}/ufw.status")" "Status: active"
t_ok "the rule after the refused one was put back" grep -qx 'ufw allow 44444/tcp' "${FAKE_STATE}/ufw.rules"
t_ok "the managed rules are in" grep -qx 'ufw allow 3030/tcp' "${FAKE_STATE}/ufw.rules"
t_has "the refused rule is reported" "${out}" "Could not put back the firewall rule: ufw allow 8443/tcp comment 'Bridge UI'"
t_has "with the command that adds it" "${out}" "sudo ufw allow 8443/tcp comment 'Bridge UI'"
t_not "a rule that would not go back keeps the step open: the hardening is not recorded as done" state_has "HARDENING"
t_has "the closing message says the hardening is not complete" "${out}" "Security hardening is not complete"
t_lacks "and it does not claim success" "${out}" "completed successfully"
t_has "the rules ufw would not take are listed at the end" "${out}" "ufw would not take them back"
t_has "with the command that adds each" "${out}" "STATUS:     sudo ufw allow 8443/tcp comment 'Bridge UI'"
t_has "the user is told the next run tries them again" "${out}" "it tries the rules above again"
t_has "and how to give one up" "${out}" "delete its line from ${DS_BACKUP_DIR}/ufw-pending.txt"
t_eq "the rule is saved for that run" "$(<"${DS_BACKUP_DIR}/ufw-pending.txt")" "ufw allow 8443/tcp comment 'Bridge UI'"
t_ok "the rest of the hardening ran: ssh" test -f "${DS_SYS_ROOT}/etc/ssh/sshd_config.d/99-hardening.conf"
t_has "sysctl" "$(<"${FAKE_STATE}/sudo.log")" "sudo tee /etc/sysctl.d/99-custom-hardening.conf"
t_has "fail2ban" "$(<"${FAKE_STATE}/sudo.log")" "sudo systemctl restart fail2ban"
t_lacks "the firewall is not reported off" "${out}" "The firewall is OFF"

# the next run tries the rule again, from the pending file: the reset had removed it from ufw, so ufw's own
# list no longer has it. Once ufw takes it the step completes and the file is gone.
rm -f "${FAKE_STATE}/ufw.fail"
: >"${OUT}"
run_hardening
out="$(out_text)"
t_has "the next run says it is trying the rule again" "${out}" "An earlier run could not put back this firewall rule, so it is tried again: ufw allow 8443/tcp comment 'Bridge UI'"
t_ok "the rule is back, with its comment" grep -qxF "ufw allow 8443/tcp comment 'Bridge UI'" "${FAKE_STATE}/ufw.rules"
t_ok "the hardening is recorded now" state_has "HARDENING"
t_has "and reported complete" "${out}" "Security hardening completed successfully"
t_lacks "with nothing left to attend to" "${out}" "Security hardening is not complete"
t_not "the pending file is gone" test -e "${DS_BACKUP_DIR}/ufw-pending.txt"

# refused again: still open, still saved (once), and the user can give the rule up by deleting its line
harden_env
echo 'allow 8443/tcp*' >"${FAKE_STATE}/ufw.fail"
run_hardening
: >"${OUT}"
run_hardening
out="$(out_text)"
t_not "refused again: the hardening is still not recorded" state_has "HARDENING"
t_has "and the user is told again" "${out}" "Security hardening is not complete"
t_eq "the rule is saved once, not twice" "$(grep -cxF "ufw allow 8443/tcp comment 'Bridge UI'" "${DS_BACKUP_DIR}/ufw-pending.txt")" 1
: >"${DS_BACKUP_DIR}/ufw-pending.txt"
: >"${OUT}"
run_hardening
out="$(out_text)"
t_ok "with the line deleted the step completes without the rule" state_has "HARDENING"
t_lacks "and does not try it" "${out}" "tried again"
t_not "the rule stays out" grep -qxF "ufw allow 8443/tcp comment 'Bridge UI'" "${FAKE_STATE}/ufw.rules"

# the file cannot be written: the user must be told the rule will not be tried again, not that it will
harden_env
: >"${T_TMP}/notadir"
DS_BACKUP_DIR="${T_TMP}/notadir/backups"
echo 'allow 8443/tcp*' >"${FAKE_STATE}/ufw.fail"
run_hardening
out="$(out_text)"
t_not "the hardening is still not recorded" state_has "HARDENING"
t_has "the closing message says the rules could not be saved" "${out}" "could not save the rules above"
t_lacks "and does not promise a retry that cannot happen" "${out}" "it tries the rules above again"
t_has "the commands that put them back are listed" "${out}" "STATUS:     sudo ufw allow 8443/tcp comment 'Bridge UI'"

# the rules cannot be read: nothing is reset, and setup says so instead of resetting blind
harden_env
echo 'show added' >"${FAKE_STATE}/ufw.fail"
cp "${FAKE_STATE}/ufw.rules" "${T_TMP}/rules.before"
run_hardening
out="$(out_text)"
t_ok "the run is not ended by set -e" test -f "${T_TMP}/reached"
t_not "ufw was never reset" ufw_ran reset
t_ok "the rules are exactly as they were" diff "${T_TMP}/rules.before" "${FAKE_STATE}/ufw.rules"
t_has "it says the rules could not be read" "${out}" "Could not read the firewall rules"
t_has "and that the firewall was not changed" "${out}" "The firewall was not changed"
t_not "the state is not advanced, so a second run tries again" state_has "HARDENING"
t_has "the user is told to run setup again" "${out}" "Run ./setup.sh again"
t_ok "the rest of the hardening still ran" test -f "${DS_SYS_ROOT}/etc/ssh/sshd_config.d/99-hardening.conf"
t_has "fail2ban" "$(<"${FAKE_STATE}/sudo.log")" "sudo systemctl restart fail2ban"

# ufw refuses to switch on: the firewall is off and setup says so, loudly, with the command
harden_env
echo 'enable' >"${FAKE_STATE}/ufw.fail"
run_hardening
out="$(out_text)"
t_ok "the run is not ended by set -e" test -f "${T_TMP}/reached"
t_has "ufw is off" "$(<"${FAKE_STATE}/ufw.status")" "Status: inactive"
t_has "setup says so" "${out}" "The firewall is OFF"
t_has "with the command that finishes it" "${out}" "sudo ufw --force enable"
t_not "the state is not advanced" state_has "HARDENING"
t_ok "every rule was still added" grep -qx 'ufw allow 3030/tcp' "${FAKE_STATE}/ufw.rules"
t_ok "and the kept rules were put back" grep -qx 'ufw allow 44444/tcp' "${FAKE_STATE}/ufw.rules"

# SSH cannot be allowed: a deny-by-default firewall would cut the Pi off, so it is not switched on
harden_env
echo 'allow 22/tcp' >"${FAKE_STATE}/ufw.fail"
run_hardening
out="$(out_text)"
t_ok "the run is not ended by set -e" test -f "${T_TMP}/reached"
t_not "ufw was not enabled" ufw_ran enable
t_has "setup says it was held back, and why" "${out}" "was NOT switched on: ufw could not allow SSH (22/tcp)"
t_has "the firewall is reported off" "${out}" "The firewall is OFF"
t_not "the state is not advanced" state_has "HARDENING"
t_ok "the other rules were still added" grep -qx 'ufw allow 53' "${FAKE_STATE}/ufw.rules"

# a firewall that is on and complete advances the state, as before
harden_env
run_hardening
t_ok "no failure: the state is advanced" state_has "HARDENING"
t_has "and ufw is active" "$(<"${FAKE_STATE}/ufw.status")" "Status: active"
t_not "nothing was reset twice or left disabled" ufw_ran disable

# DRY_RUN calls nothing
harden_env
DRY_RUN=1 run_hardening
t_not "dry run: ufw was not reset" ufw_ran reset
t_not "dry run: ufw was not enabled" ufw_ran enable
t_has "dry run: the plan is printed" "$(out_text)" "[DRY-RUN] Would save the firewall rules, reset ufw"
DRY_RUN=0

#===============================================================================
t_section "main: stops at the firewall step, and still runs it with set -e"
#===============================================================================
# main must run harden_pi_security as a plain statement: a function called from an "if" or an "||" list
# runs without set -e, which would quietly relax every step in it. When the firewall is not active the
# state is not advanced (the state is linear) and main must stop, or Tailscale and the steps after it would
# move the state past the firewall. Each step is a stub; the hardening stub decides what the state says.
# The autologin offer is a step of its own: the modes that start with the hardening already done
# (already-hardened, offer-*) are how a run after the one that applied it looks.
main_case() {
    local mode="$1"
    rm -f "${T_TMP}/hardened" "${T_TMP}/main.steps"
    : >"${OUT}"
    case "${mode}" in
        already-hardened | offer-*) : >"${T_TMP}/hardened" ;;
        *) ;;
    esac
    (
        set -e
        [[ "${mode}" != preview ]] || DRY_RUN=1
        is_state_complete() {
            [[ "$1" != "HARDENING" && "$1" != "TAILSCALE_SETUP" ]] || [[ "$1" == "HARDENING" && -f "${T_TMP}/hardened" ]] ||
                [[ "$1" == "TAILSCALE_SETUP" && -f "${T_TMP}/tailscale" ]]
        }
        for fn in init_logging print_header get_current_state start_unlock_guard configure_docker_log_defaults install_security_stack; do
            eval "${fn}() { :; }"
        done
        setup_tailscale() { echo tailscale >>"${T_TMP}/main.steps"; }
        if [[ "${mode}" != offer-* ]]; then
            offer_autologin_removal() { echo autologin >>"${T_TMP}/main.steps"; }
        fi
        harden_pi_security() {
            echo hardening >>"${T_TMP}/main.steps"
            case "${mode}" in
                completed) : >"${T_TMP}/hardened" ;;
                firewall-off) ;;
                step-fails)
                    false
                    echo "ran past a failing step" >>"${T_TMP}/main.steps"
                    ;;
                *) ;;
            esac
        }
        if [[ "${mode}" == reboot-early ]]; then
            check_reboot_required() { echo reboot-check >>"${T_TMP}/main.steps"; return 0; }
            perform_reboot() { echo reboot >>"${T_TMP}/main.steps"; exit 0; }
        fi
        # shellcheck disable=SC1090
        source <(cut_fn main)
        main
    ) >"${T_TMP}/main.out" 2>&1
    MAIN_RC=$?
    MAIN_OUT="$(<"${OUT}")"
    MAIN_STEPS="$(cat "${T_TMP}/main.steps" 2>/dev/null)"
}

main_case completed
t_eq "hardening done: main goes on" "${MAIN_RC}" 0
t_has "Tailscale runs after the hardening" "${MAIN_STEPS}" "tailscale"
t_eq "the autologin is offered after the hardening, before Tailscale" "$(tr '\n' ' ' <<<"${MAIN_STEPS}")" "hardening autologin tailscale "
main_case firewall-off
t_eq "the firewall is not active: main stops with 1" "${MAIN_RC}" 1
t_has "and says why" "${MAIN_OUT}" "Setup stopped at the firewall step"
t_has "and what to do" "${MAIN_OUT}" "run ./setup.sh again"
t_lacks "Tailscale did not run" "${MAIN_STEPS}" "tailscale"
t_lacks "nor the autologin offer, which comes after" "${MAIN_STEPS}" "autologin"
main_case step-fails
t_eq "a failing command in the hardening step still ends main under set -e" "${MAIN_RC}" 1
t_lacks "it did not run on past it" "${MAIN_STEPS}" "ran past a failing step"

# The hardening state is set once, but the offer has to be reachable again: a run that finds the
# hardening done must still make it
main_case already-hardened
t_eq "a later run, hardening already done: main goes on" "${MAIN_RC}" 0
t_lacks "the hardening is not run again" "${MAIN_STEPS}" "hardening"
t_has "but the autologin is offered again" "${MAIN_STEPS}" "autologin"
t_eq "in the same place" "$(tr '\n' ' ' <<<"${MAIN_STEPS}")" "autologin tailscale "

# A preview records nothing, so after its hardening step the state is not advanced: that is not a firewall
# that failed, and main must go on to preview the steps after it
main_case preview
t_eq "a preview, whose hardening records nothing: main goes on" "${MAIN_RC}" 0
t_lacks "it does not stop at the firewall step" "${MAIN_OUT}" "Setup stopped at the firewall step"
t_eq "the autologin offer and Tailscale are previewed after the hardening" "$(tr '\n' ' ' <<<"${MAIN_STEPS}")" "hardening autologin tailscale "
t_has "it says at the start that nothing is recorded" "${MAIN_OUT}" "nothing is recorded"
t_has "and says at the end that it was a preview" "${MAIN_OUT}" "Dry run finished"
t_lacks "it does not claim the setup completed" "${MAIN_OUT}" "setup completed successfully"
main_case completed
t_lacks "a real run prints no preview notice" "${MAIN_OUT}" "nothing is recorded"
t_has "and still says the setup completed" "${MAIN_OUT}" "setup completed successfully"
main_case reboot-early
t_eq "a required reboot exits successfully" "${MAIN_RC}" 0
t_eq "a required reboot happens before post-install setup steps" "$(<"${T_TMP}/main.steps")" "$(printf 'reboot-check\nreboot')"

#===============================================================================
t_section "the autologin offer: made on every run, and not by harden_pi_security"
#===============================================================================
new_env
CONFIG_FILE="${T_TMP}/env/config"
echo 'ENABLE_MONITORING=N' >"${CONFIG_FILE}"
DROPIN="${DS_SYS_ROOT}/etc/systemd/system/getty@tty1.service.d/autologin.conf"
mkdir -p "${DROPIN%/*}"
printf '[Service]\nExecStart=\nExecStart=-/sbin/agetty --autologin tester --noclear %%I $TERM\n' >"${DROPIN}"
# the hardening is the state-guarded step: it must not make the offer, or a decline would use it up
DS_REMOVE_AUTOLOGIN=yes harden_pi_security >>"${OUT}" 2>&1
t_ok "harden_pi_security does not remove the autologin, even when told to" test -f "${DROPIN}"
t_lacks "and does not mention it" "$(out_text)" "autologin"

: >"${OUT}"
DS_REMOVE_AUTOLOGIN=no offer_autologin_removal >>"${OUT}" 2>&1
t_ok "DS_REMOVE_AUTOLOGIN=no keeps the drop-in" test -f "${DROPIN}"
t_has "and says so" "$(out_text)" "keeping the autologin"
: >"${OUT}"
offer_autologin_removal >>"${OUT}" 2>&1 </dev/null
t_ok "no terminal and no variable: the drop-in stays" test -f "${DROPIN}"
t_has "and the command to remove it is printed" "$(out_text)" "sudo rm"
: >"${OUT}"
DRY_RUN=1 DS_REMOVE_AUTOLOGIN=yes offer_autologin_removal >>"${OUT}" 2>&1
t_ok "a dry run keeps the drop-in" test -f "${DROPIN}"
t_has "and prints the plan" "$(out_text)" "[DRY-RUN] Would offer to remove the tty1 autologin"
DRY_RUN=0

# A blocker is a warning, never an error that ends setup, and the next run may remove it. Nothing a
# decline or a blocker leaves behind (and no state) may use the offer up.
new_env
echo 'ENABLE_MONITORING=N' >"${CONFIG_FILE}"
DROPIN="${DS_SYS_ROOT}/etc/systemd/system/getty@tty1.service.d/autologin.conf"
mkdir -p "${DROPIN%/*}" "${HOME}/.ssh"
printf '[Service]\nExecStart=\nExecStart=-/sbin/agetty --autologin tester --noclear %%I $TERM\n' >"${DROPIN}"
echo NP >"${FAKE_STATE}/passwd.status"
DS_REMOVE_AUTOLOGIN=yes offer_autologin_removal >>"${OUT}" 2>&1
rc=$?
t_eq "a blocker does not fail the step" "${rc}" 0
t_ok "the drop-in is kept" test -f "${DROPIN}"
t_has "and the blocker is named" "$(out_text)" "no usable password"
echo "HARDENING" >"${STATE_FILE}"
echo P >"${FAKE_STATE}/passwd.status"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA%s lab@example.invalid\n' "$(head -c 33 /dev/urandom | base64 | tr -d '\n=+/')" >"${HOME}/.ssh/authorized_keys"
: >"${FAKE_STATE}/keylogin"
: >"${OUT}"
DS_REMOVE_AUTOLOGIN=yes offer_autologin_removal >>"${OUT}" 2>&1
t_not "a later run, with the hardening state complete: DS_REMOVE_AUTOLOGIN=yes removes it" test -f "${DROPIN}"

#===============================================================================
t_section "DRY_RUN=1: a preview records nothing, so a real run after it starts where the preview did"
#===============================================================================
# The state is one linear high-water mark. A preview that recorded a step it only printed (stack hardening, the
# security services, Tailscale, the firewall step) made the next real run skip that step, and every one before
# it that the preview had not reached, without a word. A preview writes neither the state nor a fact now.
for fn in secure_service_stacks install_security_stack setup_tailscale apply_pi5_optimizations perform_reboot safe_reboot; do
    # shellcheck disable=SC1090
    source <(cut_fn "${fn}")
done

# the chokepoint: nothing a step calls can record state in a preview
new_env
printf '%s\n%s\n' "CONTAINER_DEPLOYMENT" "PI5_PREV_TARGET=graphical.target" >"${STATE_FILE}"
cp "${STATE_FILE}" "${T_TMP}/state.before"
DRY_RUN=1 set_state "COMPLETE"
DRY_RUN=1 record_state_fact "RPI_CONNECT_OPT_IN" "true"
DRY_RUN=1 record_state_fact_once "RPI_CONNECT_ORIGINALLY_INSTALLED" "false"
t_ok "set_state and the fact writers leave the state file as it was" cmp -s "${STATE_FILE}" "${T_TMP}/state.before"
rm -f "${STATE_FILE}"
DRY_RUN=1 set_state "HARDENING"
DRY_RUN=1 record_state_fact "RPI_CONNECT_OPT_IN" "true"
t_not "and create none" test -e "${STATE_FILE}"
t_eq "so a first run is still at the start" "$(get_current_state)" "START"
set_state "SYSTEM_UPDATE"
t_eq "a real run records as before" "$(get_current_state)" "SYSTEM_UPDATE"
record_state_fact "RPI_CONNECT_OPT_IN" "true"
t_ok "and records facts as before" state_has "RPI_CONNECT_OPT_IN=true"

# each step that a preview prints instead of doing, run as a preview over a state file that already has a state and a fact
preview_step() {
    local label="$1" answers="${2:-}"
    shift 2
    printf '%s\n%s\n' "CONTAINER_DEPLOYMENT" "PI5_PREV_TARGET=graphical.target" >"${STATE_FILE}"
    cp "${STATE_FILE}" "${T_TMP}/state.before"
    (
        # as in setup.sh: a step that ends on a nonzero status ends the whole preview
        set -e
        DRY_RUN=1
        "$@"
        echo "reached the end of ${label}" >>"${OUT}"
    ) >>"${OUT}" 2>&1 <<<"${answers}"
    t_ok "${label}: the step gets through its preview under set -e" grep -qF "reached the end of ${label}" "${OUT}"
    t_ok "${label}: the state file is as it was" cmp -s "${STATE_FILE}" "${T_TMP}/state.before"
}

new_env
CONFIG_FILE="${T_TMP}/env/config"
echo 'ENABLE_MONITORING=Y' >"${CONFIG_FILE}"
preview_step "stack hardening" "" secure_service_stacks
t_has "stack hardening says what it would do" "$(out_text)" "[DRY-RUN] Would move passwords into .env files"
preview_step "the security services" "" install_security_stack
t_has "the security services say what they would do" "$(out_text)" "[DRY-RUN] Would add Unbound, Suricata, ntopng, Alertmanager and ntfy"
echo 'ENABLE_MONITORING=N' >"${CONFIG_FILE}"
preview_step "the security services, monitoring off" "" install_security_stack
echo 'ENABLE_MONITORING=Y' >"${CONFIG_FILE}"
preview_step "Tailscale, answered yes" "y" setup_tailscale
t_has "Tailscale says what it would do" "$(out_text)" "[DRY-RUN] Would install Tailscale and run tailscale up"
preview_step "Tailscale, answered no" "n" setup_tailscale

t_section "Tailscale negative answers are normalized"
new_env
(
    sudo() { printf 'sudo %s\n' "$*" >>"${FAKE_STATE}/tailscale.log"; return 0; }
    ip() {
        case "$*" in
            "-4 route show default") echo "default via 192.0.2.1 dev eth0" ;;
            "-4 route show dev eth0 proto kernel scope link") echo "192.0.2.0/24 dev eth0 proto kernel scope link" ;;
            *) ;;
        esac
    }
    tailscale() { :; }
    HAVE_TAILSCALE=1
    DS_NEW_HOSTNAME=""
    setup_tailscale
) >"${OUT}" 2>&1 <<< $'y\nNo\n NO \nno'
t_has "the setup remains opted in" "$(<"${FAKE_STATE}/tailscale.log")" "sudo tailscale set --accept-dns=false"
t_lacks "No declines Tailscale SSH" "$(<"${FAKE_STATE}/tailscale.log")" "--ssh"
t_lacks "trimmed uppercase NO declines subnet routing" "$(<"${FAKE_STATE}/tailscale.log")" "--advertise-routes="
t_lacks "no declines exit-node advertising" "$(<"${FAKE_STATE}/tailscale.log")" "--advertise-exit-node"

pi5_preview() {
    detect_pi_model() { echo pi5; }
    systemctl() { echo graphical.target; }
    apply_pi5_optimizations
}
preview_step "the Pi 5 optimizations (and the boot target they would have remembered)" "" pi5_preview
t_has "the Pi 5 step only prints its commands" "$(out_text)" "[DRY-RUN] sudo systemctl set-default multi-user.target"
for answer in yes no; do
    : >"${FAKE_STATE}/sudo.log"
    DS_ENABLE_RPI_CONNECT="${answer}" preview_step "Raspberry Pi Connect, DS_ENABLE_RPI_CONNECT=${answer}" "" configure_rpi_connect_for_console
done
t_not "a Connect preview installs nothing" grep -q 'apt install' "${FAKE_STATE}/apt.log"
harden_env
rm -f "${STATE_FILE}"
DRY_RUN=1 run_hardening
t_eq "the firewall and hardening step, previewed: returns 0" "${HARDEN_RC}" 0
t_not "the firewall and hardening step, previewed: records no state at all" test -e "${STATE_FILE}"
t_has "it says it was a preview" "$(out_text)" "previewed"
t_lacks "and does not claim the firewall is protecting the Pi" "$(out_text)" "now active and protecting"
DRY_RUN=0

# a preview never reboots (a reboot is what a preview is meant to spare the Pi)
new_env
(
    sleep() { :; }
    show_prominent_reboot_message() { echo "reboot banner" >>"${OUT}"; }
    DRY_RUN=1 perform_reboot
) >>"${OUT}" 2>&1
t_not "a preview does not reboot" grep -q 'sudo reboot' "${FAKE_STATE}/sudo.log"
t_has "it says it would have" "$(out_text)" "[DRY-RUN] Would reboot"
: >"${OUT}"
(
    sleep() { :; }
    show_prominent_reboot_message() { echo "reboot banner" >>"${OUT}"; }
    DRY_RUN=0 perform_reboot
) >>"${OUT}" 2>&1
t_ok "a real run still does" grep -q 'sudo reboot' "${FAKE_STATE}/sudo.log"

new_env
echo "DOCKER_VERIFY" >"${STATE_FILE}"
cp "${STATE_FILE}" "${T_TMP}/reboot-state.before"
(
    set -e
    ds_unlock_update_verify() { return 0; }
    sudo() { echo "sudo $*" >>"${FAKE_STATE}/sudo.log"; return 0; }
    safe_reboot
    echo "continued" >"${T_TMP}/after-reboot"
)
t_ok "a successful reboot request does not record a later step" cmp -s "${STATE_FILE}" "${T_TMP}/reboot-state.before"
t_not "setup does not continue after a successful reboot request" test -e "${T_TMP}/after-reboot"
REBOOT_RC=0
(
    set -e
    ds_unlock_update_verify() { return 0; }
    sudo() { return 42; }
    safe_reboot
) >/dev/null 2>&1 || REBOOT_RC=$?
t_eq "a failed reboot request remains a failure" "${REBOOT_RC}" 42

# The sequence this is for: a preview, then the real run, from a state before stack hardening. The real functions of the
# steps a preview prints run inside the real main; the steps that need a Pi (packages, Docker, the playbook, the containers)
# are stubs, and the ones that work on the stack log that they ran. The control is a real run with no preview before it:
# the real run after the preview must do exactly what the control did.
main_seq() {
    local dry="$1" answers="$2"
    : >"${OUT}"
    (
        set -e
        DRY_RUN="${dry}"
        HAVE_TAILSCALE=1
        eval "$(sed -n '/^STATES=(/,/^)/p' "${SETUP}")"
        for fn in is_state_complete main start_unlock_guard secure_service_stacks install_security_stack setup_tailscale harden_pi_security offer_autologin_removal; do
            # shellcheck disable=SC1090
            source <(cut_fn "${fn}")
        done
        for fn in init_logging print_header configure_docker_log_defaults; do
            eval "${fn}() { :; }"
        done
        install_padd() { echo "padd" >>"${T_TMP}/seq.steps"; }
        verify_installation() { echo "verification" >>"${T_TMP}/seq.steps"; }
        cleanup_installation() { echo "cleanup at $(get_current_state)" >>"${T_TMP}/seq.steps"; }
        show_completion_summary() { set_state "COMPLETE"; }
        # the answers are on stdin, and the suite's sudo mock drains its input, so the commands here must not see it
        sudo() {
            echo "sudo $*" >>"${FAKE_STATE}/sudo.log"
            [[ "$*" != *"tailscale set"* ]] || echo "tailscale" >>"${T_TMP}/seq.steps"
            case "$1" in
                ufw | systemctl | apt-get | loginctl | journalctl | sshd) "$@" </dev/null ;;
                *) ;;
            esac
            return 0
        }
        ds_shelly_dir() { echo "${T_TMP}/env/no-shelly"; }
        ds_security_override_pause() { :; }
        resume_security_override() { :; }
        ds_apply_stack_hardening() { echo "stack hardening" >>"${T_TMP}/seq.steps"; }
        ds_monitoring_dir() { echo "${HOME}/internet-monitoring"; }
        ds_security_deploy() { echo "security services" >>"${T_TMP}/seq.steps"; }
        ds_sys_suricata_upkeep() { echo "suricata upkeep" >>"${T_TMP}/seq.steps"; }
        ds_sys_image_monitor_upkeep() { echo "image scan upkeep" >>"${T_TMP}/seq.steps"; }
        ip() { :; }
        main
    ) >>"${OUT}" 2>&1 <<<"${answers}"
    SEQ_RC=$?
}

seq_env() {
    harden_env
    printf '%s\n%s\n' "CONTAINER_DEPLOYMENT" "PI5_PREV_TARGET=graphical.target" >"${STATE_FILE}"
    mkdir -p "${HOME}/internet-monitoring"
    : >"${HOME}/internet-monitoring/docker-compose.yml"
    : >"${T_TMP}/seq.steps"
}

# the commands that reached sudo, without the timestamps in the backups' names
seq_commands() {
    sed -E 's/[0-9]{8}_[0-9]{6}/TIMESTAMP/g' "${FAKE_STATE}/sudo.log" "${FAKE_STATE}/ufw.events" 2>/dev/null
}

seq_env
main_seq 0 $'y\nn\nn'
t_eq "control, a real run from before stack hardening: it reaches the end" "${SEQ_RC}" 0
t_eq "control: the setup is complete" "$(get_current_state)" "COMPLETE"
t_ok "control: the fact survived" state_has "PI5_PREV_TARGET=graphical.target"
t_has "control: stack hardening ran" "$(<"${T_TMP}/seq.steps")" "stack hardening"
t_has "control: the security services ran" "$(<"${T_TMP}/seq.steps")" "security services"
t_has "control: the image scan jobs are offered to setup too" "$(<"${T_TMP}/seq.steps")" "image scan upkeep"
t_ok "Tailscale is configured before ntfy is written" awk '/^tailscale$/ {ts=NR} /^security services$/ {security=NR} END {exit !(ts && security && ts < security)}' "${T_TMP}/seq.steps"
t_ok "control: the firewall was enabled" ufw_ran enable
t_has "control: Tailscale was set up" "$(seq_commands)" "sudo tailscale set"
cp "${STATE_FILE}" "${T_TMP}/control.state"
cp "${T_TMP}/seq.steps" "${T_TMP}/control.steps"
seq_commands >"${T_TMP}/control.commands"

for preview_answers in $'y\nn\nn' $'n'; do
    seq_env
    cp "${STATE_FILE}" "${T_TMP}/state.before"
    main_seq 1 "${preview_answers}"
    out="$(out_text)"
    t_eq "preview (Tailscale answered '${preview_answers%%$'\n'*}'): it reaches the end" "${SEQ_RC}" 0
    t_ok "preview: the state file is byte for byte as it was" cmp -s "${STATE_FILE}" "${T_TMP}/state.before"
    t_has "preview: stack hardening was only printed" "${out}" "[DRY-RUN] Would move passwords"
    t_lacks "preview: stack hardening did not run" "$(<"${T_TMP}/seq.steps")" "stack hardening"
    t_lacks "preview: the security services were not started" "$(<"${T_TMP}/seq.steps")" "security services"
    t_not "preview: the firewall was not reset" ufw_ran reset
    t_lacks "preview: it does not claim the setup completed" "${out}" "setup completed successfully"
    : >"${T_TMP}/seq.steps"
    main_seq 0 $'y\nn\nn'
    t_eq "the real run after it reaches the end" "${SEQ_RC}" 0
    t_has "the real run after it: stack hardening runs" "$(<"${T_TMP}/seq.steps")" "stack hardening"
    t_has "the real run after it: the security services run" "$(<"${T_TMP}/seq.steps")" "security services"
    t_ok "the real run after it: the firewall is hardened" ufw_ran enable
    t_has "the real run after it: Tailscale is offered and set up" "$(seq_commands)" "sudo tailscale set"
    t_ok "the real run after it ends in the state of the control" cmp -s "${STATE_FILE}" "${T_TMP}/control.state"
    t_ok "the real run after it did what the control did" diff -q "${T_TMP}/control.steps" "${T_TMP}/seq.steps"
    t_ok "and ran the same commands" diff -q "${T_TMP}/control.commands" <(seq_commands)
done

#===============================================================================
t_section "a state file written before the security stack moved: every later step still runs"
#===============================================================================
# The order of STATES gives every state file on disk its meaning. The setup that installed the security stack before
# PADD recorded SECURITY_STACK there, so a run interrupted at it had not reached PADD, the verification, the firewall
# or Tailscale
seq_env
printf '%s\n%s\n' "SECURITY_STACK" "PI5_PREV_TARGET=graphical.target" >"${STATE_FILE}"
main_seq 0 $'y\nn\nn'
t_eq "resumed at SECURITY_STACK: it reaches the end" "${SEQ_RC}" 0
t_has "PADD runs" "$(<"${T_TMP}/seq.steps")" "padd"
t_has "the verification runs" "$(<"${T_TMP}/seq.steps")" "verification"
t_ok "the firewall is hardened" ufw_ran enable
t_has "Tailscale is set up" "$(seq_commands)" "sudo tailscale set"
t_ok "the security services follow Tailscale" awk '/^tailscale$/ {ts=NR} /^security services$/ {security=NR} END {exit !(ts && security && ts < security)}' "${T_TMP}/seq.steps"
t_has "the security stack does not move the state back" "$(<"${T_TMP}/seq.steps")" "cleanup at TAILSCALE_SETUP"
t_eq "the setup completes" "$(get_current_state)" "COMPLETE"

seq_env
main_seq 0 $'y\nn\nn'
t_has "a first run announces the security services as an installation" "$(out_text)" "STEP: Installing the security services"
printf '%s\n' "COMPLETE" >"${STATE_FILE}"
: >"${T_TMP}/seq.steps"
main_seq 0 ""
t_has "a later run only checks them" "$(out_text)" "STATUS: Checking the security services..."
t_has "and still converges them" "$(<"${T_TMP}/seq.steps")" "security services"
t_eq "and leaves the state complete" "$(get_current_state)" "COMPLETE"

#===============================================================================
t_section "the verification runs before the security services are added, and does not report them missing"
#===============================================================================
# verify_run [<containers that exist but do not run>...]: the real verify_installation; grafana and prometheus run
verify_run() {
    new_env
    CONFIG_FILE="${T_TMP}/env/config"
    printf 'ENABLE_PIHOLE=N\nENABLE_MONITORING=Y\n' >"${CONFIG_FILE}"
    local -a stopped=("$@")
    (
        docker() {
            case "$*" in
                "ps -a "*) printf '%s\n' internet-monitoring-grafana-1 internet-monitoring-prometheus-1 "${stopped[@]}" ;;
                "ps --format "*) printf '%s\n' internet-monitoring-grafana-1 internet-monitoring-prometheus-1 ;;
                *) ;;
            esac
        }
        sleep() { :; }
        rich_check() { echo "CHECK $1|$2|$3" >>"${OUT}"; }
        DS_SECURITY_SERVICES=(unbound suricata ntopng alertmanager ntfy)
        # shellcheck disable=SC1090
        source <(cut_fn verify_installation)
        verify_installation
    ) >/dev/null 2>&1
}
verify_run
t_lacks "a fresh install: no security service is reported missing" "$(out_text)" "Container|WARN"
t_has "each is said to come later" "$(out_text)" "CHECK ntfy Container|INFO|Not installed yet: added after the Tailscale step"
t_has "and the containers that should run are said to run" "$(out_text)" "All expected containers are running"
verify_run internet-monitoring-ntfy-1
t_has "a container that exists but does not run is still a warning" "$(out_text)" "CHECK ntfy Container|WARN|Container not running"
t_has "and is counted" "$(out_text)" "Some containers are not running as expected"

# The end of a preview. show_completion_summary asked is_state_complete "HARDENING" as a plain statement right after
# set_state "COMPLETE". A preview records nothing, so from any state before the hardening that was a nonzero status,
# and set -e ended the preview with 1 before it said it was finished. The tests above stub the summary (main_seq) or
# the state (main_case), so this runs the real summary inside the real main over the real state functions. Every other
# function that main calls is a no-op (the steps have tests of their own), found in main's text so that a step added
# later is a no-op here too, and never the real thing.
eval "$(sed -n '/^STATES=(/,/^)/p' "${SETUP}")"
mapfile -t MAIN_STEPS < <(sed -n '/^main() {/,/^}/p' "${SETUP}" | grep -oE '[a-z][a-z_0-9]*' | sort -u |
    grep -xFf <(grep -oE '^[a-z][a-z_0-9]*\(\)' "${SETUP}" | tr -d '()'))
t_has "the steps main calls are found in its text" "${MAIN_STEPS[*]}" "harden_pi_security"
t_has "including the ones with a digit in their name" "${MAIN_STEPS[*]}" "apply_pi5_optimizations"

main_end() {
    local dry="$1" start="$2" answers="${3:-}"
    new_env
    CONFIG_FILE="${T_TMP}/env/config"
    printf 'ENABLE_MONITORING=N\nENABLE_PIHOLE=N\n' >"${CONFIG_FILE}"
    if [[ "${start}" == START ]]; then
        rm -f "${T_TMP}/state.before"
    else
        printf '%s\n%s\n' "${start}" "PI5_PREV_TARGET=graphical.target" >"${STATE_FILE}"
        cp "${STATE_FILE}" "${T_TMP}/state.before"
    fi
    (
        set -e
        DRY_RUN="${dry}"
        for step in "${MAIN_STEPS[@]}"; do
            case "${step}" in
                main | is_state_complete | get_current_state | set_state | show_completion_summary) ;;
                print_status | print_success | print_warning | print_error | print_step) ;;
                *) eval "${step}() { :; }" ;;
            esac
        done
        init_logging() { :; }
        use_rich_if_available() { return 1; }
        log_success() { :; }
        hostname() { :; }
        sleep() { :; }
        for fn in is_state_complete main show_completion_summary; do
            # shellcheck disable=SC1090
            source <(cut_fn "${fn}")
        done
        main
    ) >>"${OUT}" 2>&1 <<<"${answers}"
    END_RC=$?
    END_OUT="$(<"${OUT}")"
}

# no state file at all is "as it was" for a first run
state_unchanged() {
    if [[ -f "${T_TMP}/state.before" ]]; then
        cmp -s "${STATE_FILE}" "${T_TMP}/state.before"
    else
        [[ ! -e "${STATE_FILE}" ]]
    fi
}

for st in START "${STATES[@]}"; do
    main_end 1 "${st}"
    t_eq "preview from ${st}: main reaches its last line" "${END_RC}" 0
    t_has "preview from ${st}: and says it was a preview" "${END_OUT}" "Dry run finished"
    t_ok "preview from ${st}: the state is as it was" state_unchanged
done

# the other side of the same lines: a real run records the setup as complete, then offers the final reboot
main_end 0 TAILSCALE_SETUP $'n'
t_eq "a real run that gets to the summary: main reaches its last line" "${END_RC}" 0
t_eq "it records the setup as complete" "$(get_current_state)" "COMPLETE"
t_has "it says the setup completed" "${END_OUT}" "setup completed successfully"
t_has "it offers the final reboot, and a no leaves the Pi up" "${END_OUT}" "Manual reboot recommended"
t_not "a no does not reboot" grep -q 'sudo reboot' "${FAKE_STATE}/sudo.log"
main_end 0 TAILSCALE_SETUP $'y'
t_ok "a yes does" grep -q 'sudo reboot' "${FAKE_STATE}/sudo.log"

# --reset throws the state and the saved answers away, which is the opposite of a preview that changes nothing
# for the next run; the same goes for a DRY_RUN=1 --reset, so it only says what it would delete
# shellcheck disable=SC1090
source <(cut_fn generate_ansible_config)
new_env
CONFIG_FILE="${T_TMP}/env/config"
DS_INTERNET_PI_DIR="${T_TMP}/env/internet-pi"
mkdir -p "${DS_INTERNET_PI_DIR}" "${T_TMP}/env/pi-hole"
printf 'original compose\n' >"${T_TMP}/env/pi-hole/docker-compose.yml"
printf 'ENABLE_PIHOLE=Y\nENABLE_MONITORING=N\nENABLE_SHELLY=N\nENABLE_AIRGRADIENT=N\nENABLE_STARLINK=N\n' >"${CONFIG_FILE}"
DS_CONFIG_DIR="${T_TMP}/env"
PIHOLE_ENV_FILE="${DS_CONFIG_DIR}/pi-hole/.env"
get_timezone() { echo UTC; }
ds_pihole_dir() { echo "${DS_CONFIG_DIR}/pi-hole"; }
ds_env_ensure() { return 0; }
generate_ansible_config >/dev/null 2>&1
t_has "reset does not re-enable Pi-hole in the playbook config" "$(<"${DS_INTERNET_PI_DIR}/config.yml")" "pihole_enable: false"
t_eq "the existing compose file is preserved" "$(<"${DS_CONFIG_DIR}/pi-hole/docker-compose.yml")" "original compose"

# --reset throws away the state and the saved answers, which is the opposite of a preview that changes nothing
# for the next run; the same goes for a DRY_RUN=1 --reset, so it only says what it would delete
# shellcheck disable=SC1090
source <(cut_fn reset_setup_state)
new_env
CONFIG_FILE="${T_TMP}/env/config"
printf '%s\n%s\n' "TAILSCALE_SETUP" "PI5_PREV_TARGET=graphical.target" >"${STATE_FILE}"
echo 'ENABLE_MONITORING=Y' >"${CONFIG_FILE}"
cp "${STATE_FILE}" "${T_TMP}/state.before"
cp "${CONFIG_FILE}" "${T_TMP}/config.before"
DRY_RUN=1 reset_setup_state >"${OUT}" 2>&1
t_ok "DRY_RUN=1 --reset leaves the state file as it was" cmp -s "${STATE_FILE}" "${T_TMP}/state.before"
t_ok "and the saved answers" cmp -s "${CONFIG_FILE}" "${T_TMP}/config.before"
t_has "it says what it would have deleted" "$(out_text)" "[DRY-RUN] Would delete"
reset_setup_state >"${OUT}" 2>&1
t_not "a real --reset deletes the state file" test -e "${STATE_FILE}"
t_not "and the saved answers" test -e "${CONFIG_FILE}"

t_finish
