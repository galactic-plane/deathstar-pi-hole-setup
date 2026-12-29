#!/bin/bash
#===============================================================================
# File: integrity-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of integrity-check.sh itself: that its exit status follows its
#              results, that its summary cannot call a failed run EXCELLENT, that it
#              never installs ShellCheck, and that the ShellCheck categories count
#              what ShellCheck says.
#
#              Two kinds of test. The functions are exercised by sourcing the script
#              in a fresh bash (it runs nothing when sourced). The exit status is
#              tested on real runs: the script is copied into a scratch directory,
#              drifted on purpose and run as a process with --skip-tests, so the
#              runs never start this suite again. A run needs a user that is not
#              root (the script refuses root); as root only that refusal is tested.
#
#              The runs use a fake shellcheck that finds nothing (or one that
#              reports an error) and a fake python3 that makes the output plain
#              text. Nothing outside the scratch directory is touched.
#
# Usage: ./tests/integrity-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# The snippets handed to bash -c are code for the other shell, the globals come from the harness
# and the command substitutions in the assertions are compared, never checked.
# shellcheck disable=SC2016,SC2034,SC2154,SC2312

T_NAME="integrity"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

INTEGRITY="${T_ROOT}/integrity-check.sh"

if ! command -v jq >/dev/null 2>&1; then
    t_skip "every check" "jq is missing, and integrity-check.sh needs it to read config.json"
    t_finish
    exit $?
fi

strip_colours() {
    sed 's/\x1b\[[0-9;]*m//g'
}

# in_script <snippet>: runs the snippet in a fresh bash that has sourced integrity-check.sh, from
# IN_DIR (the scratch directory by default). The rich output is switched off so that the text is
# the same everywhere. The output (colours removed) is in IN_OUT and the status in IN_RC.
IN_DIR="${T_TMP}"
export INTEGRITY
in_script() {
    IN_OUT=$(cd "${IN_DIR}" && bash -c 'source "${INTEGRITY}"; use_rich_if_available() { return 1; }; '"$1" 2>&1)
    IN_RC=$?
    IN_OUT=$(strip_colours <<<"${IN_OUT}")
}

SUDO_LOG="${T_TMP}/sudo-calls"
export SUDO_LOG

#-------------------------------------------------------------------------------
t_section "generate_report: the exit status is the result of the checks"
#-------------------------------------------------------------------------------

in_script 'begin_category; print_check "demo check" "FAIL" "it is broken"; end_category "A Category No Pattern Knew"; generate_report; echo "RC=$?"'
t_has "a failed check makes the report return 1" "${IN_OUT}" "RC=1"
t_has "the report says it failed" "${IN_OUT}" "Integrity check FAILED"
t_lacks "a failed run is not called EXCELLENT" "${IN_OUT}" "EXCELLENT"
t_lacks "a failed run does not say it completed" "${IN_OUT}" "completed!"
t_has "the failed check is listed" "${IN_OUT}" "demo check"
t_has "the category is counted as failed" "${IN_OUT}" "Failed: 1"

in_script 'for c in one two three; do begin_category; print_check "check ${c}" "FAIL" "x"; end_category "Category ${c}"; done; generate_report; echo "RC=$?"'
t_has "three failed categories need attention" "${IN_OUT}" "NEEDS ATTENTION"
t_has "and the report still returns 1" "${IN_OUT}" "RC=1"

# The old summary looked for words in the names of the failures, so a failure whose name held
# none of them was counted nowhere. A failure outside any category is the extreme case.
in_script 'print_check "a loose check" "FAIL" "reported outside every category"; generate_report; echo "RC=$?"'
t_has "a failure outside any category fails the run" "${IN_OUT}" "RC=1"
t_lacks "and is not called EXCELLENT" "${IN_OUT}" "EXCELLENT"

in_script 'begin_category; print_check "fine" "PASS" "ok"; end_category "One"; generate_report; echo "RC=$?"'
t_has "a run with nothing wrong returns 0" "${IN_OUT}" "RC=0"
t_has "and is EXCELLENT" "${IN_OUT}" "EXCELLENT"
t_has "and says it completed" "${IN_OUT}" "completed!"
t_lacks "and does not say it failed" "${IN_OUT}" "FAILED"

in_script 'begin_category; print_check "meh" "WARN" "worth a look"; end_category "One"; generate_report; echo "RC=$?"'
t_has "a warning does not fail the run" "${IN_OUT}" "RC=0"
t_has "the warning is counted" "${IN_OUT}" "Warnings: 1"
t_has "the warning is listed" "${IN_OUT}" "meh"

in_script 'SCRIPTS=("deathstar-pi-hole-setup/setup.sh"); print_check "deathstar-pi-hole-setup/setup.sh check" "FAIL" "broken"; print_script_status_table'
SCRIPT_STATUS_ROW="$(grep 'setup.sh' <<<"${IN_OUT}")"
t_has "the per-script table shows a failure keyed by its filename" "${SCRIPT_STATUS_ROW}" "FAIL"
t_lacks "and does not show that failed script as passing" "${SCRIPT_STATUS_ROW}" "PASS"

# Only the table is printed, so a row cannot be mistaken for the line of the check itself
in_script 'SCRIPTS=("push_to_pi.sh" "connect_to_pi.sh" "config_loader.sh"); for s in "${SCRIPTS[@]}"; do print_check "${s} check" "FAIL" "broken" >/dev/null; done; print_script_status_table'
for script in push_to_pi.sh connect_to_pi.sh config_loader.sh; do
    SCRIPT_STATUS_ROW="$(grep -F "${script}" <<<"${IN_OUT}")"
    t_has "${script}: a name with underscores shows its failure in the table" "${SCRIPT_STATUS_ROW}" "FAIL"
    t_lacks "${script}: and is not shown as passing" "${SCRIPT_STATUS_ROW}" "PASS"
done

in_script 'SCRIPTS=("deathstar-pi-hole-setup/lib/rich_helper.py"); print_check "deathstar-pi-hole-setup/lib/rich_helper.py check" "FAIL" "broken" >/dev/null; print_script_status_table'
SCRIPT_STATUS_ROW="$(grep -F 'rich_helper.py' <<<"${IN_OUT}")"
t_has "a .py row shows its failure in the table" "${SCRIPT_STATUS_ROW}" "FAIL"
t_lacks "and is not shown as passing" "${SCRIPT_STATUS_ROW}" "PASS"

# Only the file a check names gets its result, not one whose name is part of it
in_script 'SCRIPTS=("setup.sh" "pre_setup.sh"); print_check "lib/pre_setup.sh check" "FAIL" "broken" >/dev/null; print_script_status_table'
t_has "a row is not marked by a longer name that ends in it" "$(grep -E '(^|[^_])setup\.sh' <<<"${IN_OUT}")" "PASS"
t_has "the named one is marked" "$(grep -F 'pre_setup.sh' <<<"${IN_OUT}")" "FAIL"

# The real check of the .py row: a file that does not parse, and one that does
PYDIR="${T_TMP}/pysyntax"
mkdir -p "${PYDIR}"
printf 'def broken(:\n    pass\n' >"${PYDIR}/broken_helper.py"
printf 'print("fine")\n' >"${PYDIR}/good_helper.py"
if python3 -c '' >/dev/null 2>&1; then
    IN_DIR="${PYDIR}"
    in_script 'SCRIPTS=("broken_helper.py" "good_helper.py" "gone_helper.py"); check_syntax >/dev/null; print_script_status_table; echo "FAILED=${FAILED_CHECKS}"'
    IN_DIR="${T_TMP}"
    t_has "a .py file that does not parse fails its row" "$(grep -F 'broken_helper.py' <<<"${IN_OUT}")" "FAIL"
    t_has "one that parses passes" "$(grep -F 'good_helper.py' <<<"${IN_OUT}")" "PASS"
    t_has "a missing one fails" "$(grep -F 'gone_helper.py' <<<"${IN_OUT}")" "FAIL"
    t_has "and both failures fail the run" "${IN_OUT}" "FAILED=2"
    t_not "checking writes no __pycache__" test -e "${PYDIR}/__pycache__"
else
    t_skip "the Python syntax check of a .py row" "python3 is missing"
fi

# A python3 that cannot run is a check that did not happen, not a broken file
IN_DIR="${PYDIR}"
in_script 'python3() { return 1; }; SCRIPTS=("good_helper.py"); check_syntax >/dev/null; print_script_status_table; echo "FAILED=${FAILED_CHECKS}"'
IN_DIR="${T_TMP}"
t_has "without a working python3 the .py row warns" "$(grep -F 'good_helper.py' <<<"${IN_OUT}")" "WARN"
t_has "and nothing fails" "${IN_OUT}" "FAILED=0"

# Without jq the script runs on the built-in list of config_loader.sh: every file it names must be there
IN_DIR="${T_ROOT}"
in_script 'check_jq_available() { return 1; }; SCRIPTS=(); load_scripts_from_config; check_syntax >/dev/null; echo "FAILED=${FAILED_CHECKS} ${FAILED_ITEMS[*]}"'
IN_DIR="${T_TMP}"
t_has "without jq, no file of the built-in list fails the syntax check" "${IN_OUT}" "FAILED=0"

in_script 'generate_report; echo "RC=$?"'
t_has "a report with no category at all still returns 0" "${IN_OUT}" "RC=0"
t_lacks "and divides by nothing" "${IN_OUT}" "division by 0"

#-------------------------------------------------------------------------------
t_section "generate_report: the status is no more confident than the exit status and the skipped checks"
#-------------------------------------------------------------------------------

# The tiers (EXCELLENT, GOOD, NEEDS ATTENTION) stay. What each may claim is tied to the run: a run
# that exits 1 is never GOOD or "minor", and a run that left checks out (a warning, which is what a
# check that could not run here ends as, or --skip-tests) is never EXCELLENT or "all passed".

in_script 'begin_category; print_check "demo check" "FAIL" "it is broken"; end_category "One"; generate_report; echo "RC=$?"'
t_has "one failed category needs attention" "${IN_OUT}" "OVERALL STATUS: NEEDS ATTENTION"
t_lacks "it is not called GOOD beside an exit status of 1" "${IN_OUT}" "OVERALL STATUS: GOOD"
t_lacks "it does not call the failure minor" "${IN_OUT}" "Minor"
t_has "the status line counts what failed" "${IN_OUT}" "1 check failed in 1 category (exit status 1)"
t_lacks "and does not claim that checks passed" "${IN_OUT}" "checks passed"

in_script 'for c in one two; do begin_category; print_check "check ${c}" "FAIL" "x"; end_category "Category ${c}"; done; generate_report; echo "RC=$?"'
t_has "two failed categories need attention as well" "${IN_OUT}" "OVERALL STATUS: NEEDS ATTENTION"
t_lacks "and are not GOOD" "${IN_OUT}" "OVERALL STATUS: GOOD"
t_has "the status line counts them" "${IN_OUT}" "2 checks failed in 2 categories (exit status 1)"

in_script 'begin_category; print_check "fine" "PASS" "ok"; end_category "One"; generate_report; echo "RC=$?"'
t_has "a clean run says that nothing failed and nothing was skipped" "${IN_OUT}" "No check failed and none was skipped (exit status 0)"
t_lacks "it no longer claims that the scripts are well-synchronized" "${IN_OUT}" "well-synchronized"
t_lacks "or that all the critical checks passed" "${IN_OUT}" "critical checks"
t_has "and still ends with the completion line" "${IN_OUT}" "Enhanced integrity check completed!"

# A warning is what a check that could not run here (no ShellCheck, no docker compose, ...) ends as
in_script 'begin_category; print_check "meh" "WARN" "worth a look"; end_category "One"; generate_report; echo "RC=$?"'
t_has "a warning makes the run GOOD" "${IN_OUT}" "OVERALL STATUS: GOOD"
t_lacks "and not EXCELLENT" "${IN_OUT}" "EXCELLENT"
t_has "the status line says that nothing failed and what the exit status is" "${IN_OUT}" "No check failed (exit status 0), but not everything was verified"
t_has "it counts the warning" "${IN_OUT}" "1 warning:"
t_has "and says that a check that could not run is a warning, not a pass" "${IN_OUT}" "a check that could not run here is a warning, not a pass"
t_lacks "the run does not end on the completion line" "${IN_OUT}" "completed!"
t_has "it ends on a line that says it was not a clean pass" "${IN_OUT}" "no failed check (exit status 0), but it was not a clean pass"
t_has "and the exit status is still 0" "${IN_OUT}" "RC=0"

in_script 'print_check "a loose warning" "WARN" "reported outside every category"; print_check "another" "WARN" "and again"; generate_report; echo "RC=$?"'
t_has "warnings outside any category keep the run from EXCELLENT too" "${IN_OUT}" "OVERALL STATUS: GOOD"
t_has "and are counted" "${IN_OUT}" "2 warnings:"

# --skip-tests leaves out the biggest part of the checks, and nothing else records that
in_script 'RUN_UNIT_TESTS=false; begin_category; print_check "fine" "PASS" "ok"; end_category "One"; generate_report; echo "RC=$?"'
t_has "a run without the unit tests is GOOD" "${IN_OUT}" "OVERALL STATUS: GOOD"
t_lacks "and not EXCELLENT" "${IN_OUT}" "EXCELLENT"
t_has "it says that the unit tests were left out" "${IN_OUT}" "the unit tests were left out (--skip-tests)"
t_lacks "and has no warning to count" "${IN_OUT}" "warning"
t_has "the exit status is still 0" "${IN_OUT}" "RC=0"

in_script 'RUN_UNIT_TESTS=false; begin_category; print_check "meh" "WARN" "worth a look"; end_category "One"; generate_report'
t_has "a warning and skipped tests are both said" "${IN_OUT}" "1 warning:"
t_has "together with the tests" "${IN_OUT}" "the unit tests were left out (--skip-tests)"

in_script 'RUN_UNIT_TESTS=false; begin_category; print_check "demo" "FAIL" "it is broken"; end_category "One"; generate_report; echo "RC=$?"'
t_has "skipped tests do not hide a failure" "${IN_OUT}" "OVERALL STATUS: NEEDS ATTENTION"
t_has "and the exit status is 1" "${IN_OUT}" "RC=1"

# With Rich the panel is drawn by rich_helper.py: the status and the sentence reach it as they are
in_script '
use_rich_if_available() { return 0; }
python3() { printf "python3"; printf " [%s]" "$@"; echo; }
begin_category; print_check "demo" "FAIL" "it is broken"; end_category "One"
generate_report | grep "\[summary\]"'
t_has "the Rich summary is given the status" "${IN_OUT}" "[--overall-status] [NEEDS ATTENTION]"
t_has "and the sentence that goes with it" "${IN_OUT}" "[--message] [1 check failed in 1 category (exit status 1)."
t_lacks "not a status word with the helper's own wording" "${IN_OUT}" "Minor issues"

if python3 -c 'import rich' >/dev/null 2>&1; then
    RICH_PY="${T_ROOT}/deathstar-pi-hole-setup/lib/rich_helper.py"
    # A wide terminal, so that the panel does not wrap the sentences under test
    rich_summary_panel() {
        COLUMNS=300 python3 "${RICH_PY}" summary --total 4 --passed "$1" --warnings "$2" --failed "$3" --rate 50 "${@:4}" 2>&1 | strip_colours
    }
    panel="$(rich_summary_panel 3 0 1 --overall-status "NEEDS ATTENTION" --message "1 check failed in 1 category (exit status 1).")"
    t_has "the Rich panel shows the status" "${panel}" "NEEDS ATTENTION"
    t_has "and the sentence it was given" "${panel}" "1 check failed in 1 category (exit status 1)."
    t_lacks "and nothing of its old wording" "${panel}" "Multiple issues"
    # Without a sentence the helper words it itself, and that wording is held to the same rule
    panel="$(rich_summary_panel 3 0 1 --overall-status "NEEDS ATTENTION")"
    t_has "without a sentence a failure still says that a check failed" "${panel}" "check failed"
    panel="$(rich_summary_panel 3 1 0 --overall-status GOOD)"
    t_lacks "without a sentence GOOD does not talk about failed checks" "${panel}" "failed checks"
    t_lacks "or about minor issues" "${panel}" "Minor"
    t_has "it says that no check failed" "${panel}" "No check failed"
    panel="$(rich_summary_panel 4 0 0 --overall-status EXCELLENT)"
    t_lacks "without a sentence EXCELLENT does not say the scripts are well-synchronized" "${panel}" "well-synchronized"
    t_lacks "or that all the critical checks passed" "${panel}" "critical checks"
    # With no status at all the helper chooses one from the counts
    panel="$(rich_summary_panel 3 0 1)"
    t_has "one failure makes the helper's own choice NEEDS ATTENTION" "${panel}" "NEEDS ATTENTION"
    panel="$(rich_summary_panel 3 1 0)"
    t_has "a warning makes it GOOD" "${panel}" "GOOD"
    t_lacks "and not EXCELLENT" "${panel}" "EXCELLENT"
    panel="$(rich_summary_panel 4 0 0)"
    t_has "and nothing at all makes it EXCELLENT" "${panel}" "EXCELLENT"
else
    t_skip "the Rich summary panel" "the rich module for python3 is not installed here"
fi

#-------------------------------------------------------------------------------
t_section "ShellCheck is looked for and never installed"
#-------------------------------------------------------------------------------

# command is shadowed so that shellcheck cannot be found, whatever this machine has installed
rm -f "${SUDO_LOG}"
in_script '
command() { if [[ "$1" == "-v" && "$2" == "shellcheck" ]]; then return 1; fi; builtin command "$@"; }
sudo() { echo "sudo $*" >>"${SUDO_LOG}"; return 0; }
apt-get() { echo "apt-get $*" >>"${SUDO_LOG}"; return 0; }
dnf() { echo "dnf $*" >>"${SUDO_LOG}"; return 0; }
pacman() { echo "pacman $*" >>"${SUDO_LOG}"; return 0; }
check_shellcheck; check_all_shell_scripts; check_vscode_shellcheck
generate_report; echo "RC=$?"'
t_not "sudo and the package managers were never called" test -e "${SUDO_LOG}"
t_has "the ShellCheck category says it was skipped" "${IN_OUT}" "WARN - ShellCheck: skipped"
t_has "the comprehensive category says it was skipped" "${IN_OUT}" "WARN - All Shell Scripts ShellCheck: skipped"
t_has "the VS Code category says it was skipped" "${IN_OUT}" "WARN - VS Code ShellCheck Compatibility: skipped"
t_has "the message tells the user to install it" "${IN_OUT}" "Install it yourself"
t_has "the three categories are warnings, not failures" "${IN_OUT}" "Warnings: 3"
t_has "and the run is not failed because ShellCheck is missing" "${IN_OUT}" "RC=0"
t_has "but it is GOOD, not EXCELLENT: three checks did not run" "${IN_OUT}" "OVERALL STATUS: GOOD"
t_lacks "and is not called EXCELLENT" "${IN_OUT}" "EXCELLENT"
t_has "the status line counts the three warnings" "${IN_OUT}" "3 warnings:"
t_has "and says that a check that could not run is not a pass" "${IN_OUT}" "a check that could not run here is a warning, not a pass"

#-------------------------------------------------------------------------------
t_section "The ShellCheck categories count what ShellCheck says"
#-------------------------------------------------------------------------------

# ShellCheck's tty format: the level is in parentheses. The old patterns, "\(error\):", were regex
# groups that never matched it, so every count was zero and a script with findings was reported clean.
SAMPLE=$'In ./a.sh line 3:\n  echo $a\n       ^-- SC2086 (info): Double quote to prevent globbing.\n\n'
SAMPLE+=$'In ./a.sh line 9:\n  foo\n  ^-- SC1234 (error): Something is wrong.\n  ^-- SC2250 (style): Prefer braces.\n'
SAMPLE+=$'  ^-- SC2312 (style): Consider invoking this separately.\n  ^-- SC2034 (warning): x appears unused.\n'
export SAMPLE
in_script 'echo "error=$(shellcheck_level_count "${SAMPLE}" error)"
echo "warning=$(shellcheck_level_count "${SAMPLE}" warning)"
echo "info=$(shellcheck_level_count "${SAMPLE}" info)"
echo "style=$(shellcheck_level_count "${SAMPLE}" style)"
echo "none=$(shellcheck_level_count "" error)"'
t_has "an error is counted" "${IN_OUT}" "error=1"
t_has "a warning is counted" "${IN_OUT}" "warning=1"
t_has "an info is counted" "${IN_OUT}" "info=1"
t_has "two style findings are counted" "${IN_OUT}" "style=2"
t_has "no output counts as zero" "${IN_OUT}" "none=0"

in_script 'shellcheck_level_sample "${SAMPLE}" 1 error; echo ---; shellcheck_level_sample "${SAMPLE}" 5 info style'
t_has "the sample shows the finding" "${IN_OUT}" "SC1234 (error)"
t_lacks "and only the level asked for" "${IN_OUT%%---*}" "SC2250"
t_has "a sample can mix levels" "${IN_OUT}" "SC2312 (style)"

#-------------------------------------------------------------------------------
t_section "Line length is counted in characters"
#-------------------------------------------------------------------------------

LINES_DIR="${T_TMP}/lines"
mkdir -p "${LINES_DIR}"
banner="$(printf '═%.0s' {1..120})"
ascii_200="$(printf 'a%.0s' {1..200})"
ascii_201="$(printf 'a%.0s' {1..201})"
printf '%s\n%s\n' "# ${banner}" "echo ok" >"${LINES_DIR}/banner.sh"
printf '%s\n%s\n' "# ${banner}" "# ${ascii_201}" >"${LINES_DIR}/long.sh"
printf '%s\n' "${ascii_200}" >"${LINES_DIR}/edge.sh"
export LINES_DIR

in_script 'long_lines_in "${LINES_DIR}/banner.sh"'
t_eq "a banner of box-drawing characters (three bytes each) is not a long line" "${IN_OUT}" ""
in_script 'long_lines_in "${LINES_DIR}/long.sh"'
t_eq "a line of 203 characters is reported, with its line number and length" "${IN_OUT}" "2: 203"
in_script 'long_lines_in "${LINES_DIR}/edge.sh"'
t_eq "a line of exactly 200 characters is fine" "${IN_OUT}" ""

#-------------------------------------------------------------------------------
t_section "Commented-out log limits do not pass"
#-------------------------------------------------------------------------------

STACK_REL="deathstar-pi-hole-setup/stack/internet-monitoring"
make_compose() {
    local dir="$1"
    shift
    mkdir -p "${dir}/${STACK_REL}"
    printf 'services:\n' >"${dir}/${STACK_REL}/docker-compose.security.yml"
    printf '%s\n' "$@" >>"${dir}/${STACK_REL}/docker-compose.security.yml"
}
limits_ok=(
    '  alpha:'
    '    image: example/alpha:1'
    '    logging:'
    '      driver: json-file'
    '      options:'
    '        max-size: "10m"'
    '        max-file: "3"'
)
limits_commented=(
    '  beta:'
    '    image: example/beta:1'
    '    logging:'
    '      driver: json-file'
    '      options:'
    '        # max-size: "10m"'
    '        # max-file: "3"'
)
make_compose "${T_TMP}/limits-ok" "${limits_ok[@]}"
make_compose "${T_TMP}/limits-commented" "${limits_ok[@]}" "${limits_commented[@]}"

IN_DIR="${T_TMP}/limits-ok"
in_script 'check_template_log_limits; echo "FAILS=${FAILED_CHECKS}"'
t_has "a service with its limits written out passes" "${IN_OUT}" "FAILS=0"
IN_DIR="${T_TMP}/limits-commented"
in_script 'check_template_log_limits; echo "FAILS=${FAILED_CHECKS}"'
t_has "limits that are only in a comment fail" "${IN_OUT}" "FAILS=1"
t_has "and the service is named" "${IN_OUT}" "beta"
IN_DIR="${T_TMP}"

#-------------------------------------------------------------------------------
t_section "The Bridge's real local_config.json may never be committed"
#-------------------------------------------------------------------------------

mkdir -p "${T_TMP}/local-config/bridge"
printf '{}\n' >"${T_TMP}/local-config/bridge/local_config.example.json"
IN_DIR="${T_TMP}/local-config"
in_script 'check_no_secret_files; echo "FAILS=${FAILED_CHECKS}"'
t_has "the example file passes" "${IN_OUT}" "FAILS=0"
printf '{}\n' >"${T_TMP}/local-config/bridge/local_config.json"
in_script 'check_no_secret_files; echo "FAILS=${FAILED_CHECKS}"'
t_has "a real one among the files git would add fails" "${IN_OUT}" "FAILS=1"
t_has "and is named" "${IN_OUT}" "bridge/local_config.json"
rm "${T_TMP}/local-config/bridge/local_config.json"
printf 'echo "user ALL=(ALL) NOPASSWD: /sbin/reboot"\n' >"${T_TMP}/local-config/bridge/app.py"
in_script 'check_no_secret_files; echo "FAILS=${FAILED_CHECKS}"'
t_has "a sudoers NOPASSWD tag is not read as a password" "${IN_OUT}" "FAILS=0"
# The variable name is assembled so that this file does not look like it holds a password
printf 'NOPASSWD: PASS%s=%s\n' 'WORD' 'abcdefgh1234' >"${T_TMP}/local-config/bridge/app.py"
in_script 'check_no_secret_files; echo "FAILS=${FAILED_CHECKS}"'
t_has "a literal password on a line with the tag still fails" "${IN_OUT}" "FAILS=1"
# The Bridge's announcement tokens are checked against a regular expression whose name says "token"
printf '_ANNOUNCE_TOKEN_RE = re.compile(r"^[0-9a-f]{32}$")\n' >"${T_TMP}/local-config/bridge/app.py"
in_script 'check_no_secret_files; echo "FAILS=${FAILED_CHECKS}"'
t_has "an anchored regular expression under a token name is not read as a secret" "${IN_OUT}" "FAILS=0"
printf 'ANNOUNCE_TOK%s_RE = re.compile("abcdefgh%s")\n' 'EN' '1234' >"${T_TMP}/local-config/bridge/app.py"
in_script 'check_no_secret_files; echo "FAILS=${FAILED_CHECKS}"'
t_has "a literal value compiled under such a name still fails" "${IN_OUT}" "FAILS=1"
IN_DIR="${T_TMP}"

#-------------------------------------------------------------------------------
t_section "The image monitor's generated state is never committed"
#-------------------------------------------------------------------------------

if git -C "${T_ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    for path in local_images_manifest.json image_scan_summary.json bridge/local_images_manifest.json \
        image-scan/sbom/pihole-0123456789ab.json image-scan/db/6/vulnerability.db image-scan/bin/grype; do
        t_ok "${path} is ignored" git -C "${T_ROOT}" check-ignore -q --no-index "${path}"
    done
    t_not "the monitor itself is tracked" git -C "${T_ROOT}" check-ignore -q --no-index bridge/image_monitor.py
else
    t_skip "the ignore rules" "not a git checkout"
fi

#-------------------------------------------------------------------------------
t_section "Every Bridge script is checked, with jq or without it"
#-------------------------------------------------------------------------------
bridge_files=$(cd "${T_ROOT}" && find bridge -maxdepth 1 \( -name '*.py' -o -name '*.sh' \) | LC_ALL=C sort)
listed=$(jq -r '.deployment.validation.pi_scripts[]' "${T_ROOT}/config.json" | grep '^bridge/' | LC_ALL=C sort)
fallback=$(bash -c 'source "$1/config_loader.sh"; check_jq_available() { return 1; }; get_validation_files pi_scripts' _ "${T_ROOT}" 2>/dev/null | grep '^bridge/' | LC_ALL=C sort)
t_eq "config.json lists every Bridge script" "${listed}" "${bridge_files}"
t_eq "the fallback without jq lists the same" "${fallback}" "${listed}"
gatekeeper_files=$(cd "${T_ROOT}" && for f in gatekeeper/* gatekeeper/unlock/*; do
    if [[ -f "${f}" && ("${f}" == *.py || "$(head -n 1 -- "${f}")" == '#!'*python3) ]]; then echo "${f}"; fi
done | LC_ALL=C sort)
listed=$(jq -r '.deployment.validation.pi_scripts[]' "${T_ROOT}/config.json" | grep '^gatekeeper/' | LC_ALL=C sort)
fallback=$(bash -c 'source "$1/config_loader.sh"; check_jq_available() { return 1; }; get_validation_files pi_scripts' _ "${T_ROOT}" 2>/dev/null | grep '^gatekeeper/' | LC_ALL=C sort)
t_eq "config.json lists every gatekeeper script" "${listed}" "${gatekeeper_files}"
t_eq "and so does the fallback" "${fallback}" "${listed}"

#-------------------------------------------------------------------------------
t_section "The gatekeeper API's source check may name the tailnet ranges; its token is never committed"
#-------------------------------------------------------------------------------
# Built here, so that no real-looking tailnet address is written into the repository
ranges="(\"100.$((64)).0.0/10\", \"fd7a:115c:a1e$((0))::/48\")"
mkdir -p "${T_TMP}/gatekeeper-scan/gatekeeper"
IN_DIR="${T_TMP}/gatekeeper-scan"
printf 'ALLOWED = %s\n' "${ranges}" >"${IN_DIR}/gatekeeper/gatekeeper_api.py"
in_script 'check_no_personal_data; echo "FAILS=${FAILED_CHECKS}"'
t_has "the two ranges in the API's source check pass" "${IN_OUT}" "FAILS=0"
for address in "100.$((64)).0.7" "\"fd7a:115c:a1e$((0))::7\""; do
    printf 'ALLOWED = %s\nHOME = %s\n' "${ranges}" "${address}" >"${IN_DIR}/gatekeeper/gatekeeper_api.py"
    in_script 'check_no_personal_data; echo "FAILS=${FAILED_CHECKS}"'
    t_has "a tailnet address there still fails (${address})" "${IN_OUT}" "FAILS=1"
done
rm "${IN_DIR}/gatekeeper/gatekeeper_api.py"
printf 'ALLOWED = %s\n' "${ranges}" >"${IN_DIR}/notes.py"
in_script 'check_no_personal_data; echo "FAILS=${FAILED_CHECKS}"'
t_has "the same ranges anywhere else fail" "${IN_OUT}" "FAILS=1"
printf '0123456789\n' >"${IN_DIR}/gatekeeper/token"
in_script 'check_no_secret_files; echo "FAILS=${FAILED_CHECKS}"'
t_has "a token file among the files git would add fails" "${IN_OUT}" "gatekeeper/token"
mkdir -p "${IN_DIR}/gatekeeper/unlock"
printf 'x\n' >"${IN_DIR}/gatekeeper/unlock/initramfs_known_hosts"
in_script 'check_no_secret_files; echo "FAILS=${FAILED_CHECKS}"'
t_has "so does the unlock page's pinned initramfs host key" "${IN_OUT}" "gatekeeper/unlock/initramfs_known_hosts"
IN_DIR="${T_TMP}"
mkdir -p "${T_TMP}/helper-syntax"
printf '#!/usr/bin/env python3\nif True\n' >"${T_TMP}/helper-syntax/maintenance"
if python3 -c '' >/dev/null 2>&1; then
    IN_DIR="${T_TMP}/helper-syntax"
    in_script 'SCRIPTS=(maintenance); check_syntax >/dev/null; echo "FAILS=${FAILED_CHECKS}"'
    t_has "a Python script without .py is compiled by its shebang" "${IN_OUT}" "FAILS=1"
    IN_DIR="${T_TMP}"
else
    t_skip "compiling a Python script without .py" "python3 does not run here"
fi
if git -C "${T_ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    t_ok "gatekeeper/token is ignored" git -C "${T_ROOT}" check-ignore -q --no-index gatekeeper/token
    t_not "the API itself is tracked" git -C "${T_ROOT}" check-ignore -q --no-index gatekeeper/gatekeeper_api.py
else
    t_skip "the gatekeeper ignore rules" "not a git checkout"
fi

#-------------------------------------------------------------------------------
t_section "The README's pinned-image table follows the version list"
#-------------------------------------------------------------------------------

# check_readme_version_table reads README.md and lib/stack_versions.sh from the directory it runs
# in. make_readme <dir> <table>: a scratch repository with the real list and a README whose
# marked block holds the table given
LIB_REL="deathstar-pi-hole-setup/lib"
make_readme() {
    mkdir -p "$1/${LIB_REL}"
    cp "${T_ROOT}/${LIB_REL}/stack_versions.sh" "$1/${LIB_REL}/stack_versions.sh"
    printf '%s\n' '# Demo' '' 'Text before.' '' '<!-- stack-versions:begin -->' '' "$2" '' '<!-- stack-versions:end -->' '' 'The end.' >"$1/README.md"
}
GOOD_TABLE="$(bash -c 'source "$1/deathstar-pi-hole-setup/lib/stack_versions.sh"; ds_stack_markdown_table' _ "${T_ROOT}")"
check_table_in() {
    IN_DIR="$1"
    in_script 'check_readme_version_table; echo "FAILS=${FAILED_CHECKS}"'
    IN_DIR="${T_TMP}"
}

t_has "the generator prints one row per image of the list" "${GOOD_TABLE}" "| \`unbound\` | \`klutchell/unbound:1.26.3\` |"
t_has "and a header" "${GOOD_TABLE}" "| Compose service | Pinned image |"

make_readme "${T_TMP}/table-ok" "${GOOD_TABLE}"
check_table_in "${T_TMP}/table-ok"
t_has "a README that holds the generated table passes" "${IN_OUT}" "FAILS=0"
t_has "and the check says so" "${IN_OUT}" "PASS - README pinned-image table matches the version list"

check_table_in "${T_ROOT}"
t_has "the table in this repository's README passes" "${IN_OUT}" "FAILS=0"

make_readme "${T_TMP}/table-tag" "${GOOD_TABLE//klutchell\/unbound:1.26.3/klutchell\/unbound:1.26.2}"
check_table_in "${T_TMP}/table-tag"
t_has "a tag that was not bumped in the README fails" "${IN_OUT}" "FAILS=1"
t_has "and the stale row is named" "${IN_OUT}" "klutchell/unbound:1.26.2"
t_has "and the way to regenerate it is given" "${IN_OUT}" "ds_stack_markdown_table"

make_readme "${T_TMP}/table-missing" "$(grep -vF '| `ntfy` |' <<<"${GOOD_TABLE}")"
check_table_in "${T_TMP}/table-missing"
t_has "a service missing from the README table fails" "${IN_OUT}" "FAILS=1"
t_has "and it is the missing one that is named" "${IN_OUT}" "ntfy"

make_readme "${T_TMP}/table-extra" "${GOOD_TABLE}"$'\n| `newsvc` | `example/newsvc:1` |'
check_table_in "${T_TMP}/table-extra"
t_has "a row the list does not have fails" "${IN_OUT}" "FAILS=1"
t_has "and the extra row is named" "${IN_OUT}" "newsvc"

SWAPPED="$(awk 'NR == 3 { first = $0; next } NR == 4 { print; print first; next } { print }' <<<"${GOOD_TABLE}")"
make_readme "${T_TMP}/table-order" "${SWAPPED}"
check_table_in "${T_TMP}/table-order"
t_has "rows in another order than the list fail" "${IN_OUT}" "FAILS=1"

make_readme "${T_TMP}/table-nomarkers" "${GOOD_TABLE}"
sed -i '/stack-versions/d' "${T_TMP}/table-nomarkers/README.md"
check_table_in "${T_TMP}/table-nomarkers"
t_has "a README without the markers fails, so the guarantee cannot be dropped silently" "${IN_OUT}" "FAILS=1"
t_has "and the message names the markers" "${IN_OUT}" "stack-versions:begin"

make_readme "${T_TMP}/table-twice" "${GOOD_TABLE}"
printf '%s\n' '<!-- stack-versions:begin -->' >>"${T_TMP}/table-twice/README.md"
check_table_in "${T_TMP}/table-twice"
t_has "a marker that appears twice fails" "${IN_OUT}" "FAILS=1"

make_readme "${T_TMP}/table-crlf" "${GOOD_TABLE}"
sed -i 's/$/\r/' "${T_TMP}/table-crlf/README.md"
check_table_in "${T_TMP}/table-crlf"
t_has "a README with Windows line endings still passes" "${IN_OUT}" "FAILS=0"

mkdir -p "${T_TMP}/table-noreadme/${LIB_REL}"
cp "${T_ROOT}/${LIB_REL}/stack_versions.sh" "${T_TMP}/table-noreadme/${LIB_REL}/stack_versions.sh"
check_table_in "${T_TMP}/table-noreadme"
t_has "a missing README fails" "${IN_OUT}" "FAILS=1"
t_has "and the message says so" "${IN_OUT}" "README.md not found"

#-------------------------------------------------------------------------------
t_section "A floating speedtest tag fails; only the digest-pinned form is excused"
#-------------------------------------------------------------------------------

# floating_check <image>: check_no_floating_tags over one compose line, with this repository's version list
floating_check() {
    printf '    image: %s\n' "$1" >"${T_TMP}/floating.yml"
    IN_DIR="${T_ROOT}"
    in_script "SHIPPED_FILES=('${T_TMP}/floating.yml'); check_no_floating_tags; echo \"FAILS=\${FAILED_CHECKS}\""
    IN_DIR="${T_TMP}"
}
floating_check "miguelndecarvalho/speedtest-exporter:latest"
t_has "speedtest:latest fails" "${IN_OUT}" "FAILS=1"
floating_check "miguelndecarvalho/speedtest-exporter"
t_has "an untagged speedtest fails" "${IN_OUT}" "FAILS=1"
floating_check "miguelndecarvalho/speedtest-exporter:latest@sha256:f1064d49124c7fc45faabb87c6c876a2fd04e92b3dc14d4b871301217ba30fed"
t_has "the digest-pinned form passes" "${IN_OUT}" "FAILS=0"

#-------------------------------------------------------------------------------
t_section "Ansible may only be installed with a version named, PADD at its pin"
#-------------------------------------------------------------------------------

# check_tools_in <dir>: check_pinned_tools over the scratch repository (or this one)
check_tools_in() {
    IN_DIR="$1"
    in_script 'check_pinned_tools; echo "FAILS=${FAILED_CHECKS}"'
    IN_DIR="${T_TMP}"
}
# tools_repo <name> <line of a script>
tools_repo() {
    mkdir -p "${T_TMP}/$1/${LIB_REL}"
    cp "${T_ROOT}/${LIB_REL}/stack_versions.sh" "${T_TMP}/$1/${LIB_REL}/stack_versions.sh"
    printf '%s\n' '#!/bin/bash' "$2" >"${T_TMP}/$1/deathstar-pi-hole-setup/demo.sh"
    check_tools_in "${T_TMP}/$1"
}

check_tools_in "${T_ROOT}"
t_has "this repository passes" "${IN_OUT}" "FAILS=0"
n=0
for line in 'curl -sSL https://raw.githubusercontent.com/pi-hole/PADD/master/padd.sh -o /usr/local/bin/padd.sh' \
    '"${venv}/bin/pip" install ansible' 'pip3 install --upgrade ansible "resolvelib<1.1.0"' \
    'ansible-galaxy collection install --upgrade community.docker'; do
    n=$((n + 1))
    tools_repo "tools-${n}" "${line}"
    t_has "fails: ${line}" "${IN_OUT}" "FAILS=1"
done
for target in DS_ANSIBLE_VERSION target_version target_ansible_version; do
    line="\"\${venv}/bin/pip\" install \"resolvelib>=0.5.3,<1.1.0\" \"ansible==\${${target}}\""
    tools_repo "tools-${target}" "${line}"
    t_has "passes: ${line}" "${IN_OUT}" "FAILS=0"
done
tools_repo tools-comment '# pip install ansible (how it was before the pin)'
t_has "a comment does not count" "${IN_OUT}" "FAILS=0"

#-------------------------------------------------------------------------------
t_section "Piped into a shell, the script still runs"
#-------------------------------------------------------------------------------
# PR #5: "bash -s" leaves BASH_SOURCE empty, so nothing ran and the status was 0
piped="$(cd "${T_ROOT}" && bash -s -- --help <integrity-check.sh 2>&1)"
t_has "bash -s -- --help prints the help" "${piped}" "Exit status:"

#-------------------------------------------------------------------------------
t_section "The help text and the option parser"
#-------------------------------------------------------------------------------

in_script 'show_usage'
t_has "the help documents the exit status" "${IN_OUT}" "Exit status:"
t_has "the help says it installs nothing" "${IN_OUT}" "it does not install anything"
t_has "the help lists --skip-tests" "${IN_OUT}" "--skip-tests"
in_script 'parse_args --no-such-option'
t_eq "an unknown option exits 64" "${IN_RC}" "64"

#-------------------------------------------------------------------------------
t_section "Real runs: the exit status of the script"
#-------------------------------------------------------------------------------

E2E="${T_TMP}/e2e"
mkdir -p "${E2E}/bin-clean" "${E2E}/bin-error"

# python3 that always fails: the script only uses it for rich output, and without it the output is plain
printf '#!/bin/bash\nexit 1\n' >"${E2E}/bin-clean/python3"
cp "${E2E}/bin-clean/python3" "${E2E}/bin-error/python3"
# a ShellCheck that finds nothing
printf '#!/bin/bash\nif [[ "$1" == "--version" ]]; then printf "ShellCheck\\nversion: 0.0.0\\n"; fi\nexit 0\n' >"${E2E}/bin-clean/shellcheck"
# a ShellCheck that reports an error in everything it is given
printf '%s\n' '#!/bin/bash' \
    'if [[ "$1" == "--version" ]]; then printf "ShellCheck\nversion: 0.0.0\n"; exit 0; fi' \
    'printf "In ./demo.sh line 1:\n  echo \$x\n       ^-- SC1234 (error): a pretend finding.\n"' \
    'exit 1' >"${E2E}/bin-error/shellcheck"
chmod 755 "${E2E}/bin-clean/"* "${E2E}/bin-error/"*

# make_copy <name>: the files of the repository, as they are now, in a scratch directory
make_copy() {
    local dest="${E2E}/$1"
    mkdir -p "${dest}"
    (
        cd "${T_ROOT}" || exit 1
        if ! git ls-files -z --cached --others --exclude-standard 2>/dev/null | tar --null -T - -cf - 2>/dev/null; then
            exit 1
        fi
    ) | tar -xf - -C "${dest}"
    if [[ ! -f "${dest}/integrity-check.sh" ]]; then
        # git is not usable here (not installed, or another user's checkout): copy the tree without .git and .env
        rm -rf "${dest}"
        mkdir -p "${dest}"
        (cd "${T_ROOT}" && find . -type f -not -path './.git/*' -not -name '.env' -print0 | tar --null -T - -cf -) | tar -xf - -C "${dest}"
    fi
}

# start_run <name> <bin dir>: runs the script as a process from the root of the copy, in the
# background; the output and the status are collected by finish_runs
start_run() {
    local name="$1" bin="$2"
    (
        cd "${E2E}/${name}" || exit 1
        rc=0
        PATH="${bin}:${PATH}" bash ./integrity-check.sh --skip-tests >"${E2E}/${name}.out" 2>&1 || rc=$?
        echo "${rc}" >"${E2E}/${name}.rc"
    ) &
}

# run_result <name>: RUN_OUT is the output (colours removed) and RUN_RC the exit status
run_result() {
    RUN_OUT="$(strip_colours <"${E2E}/$1.out")"
    RUN_RC="$(cat "${E2E}/$1.rc" 2>/dev/null || echo missing)"
}

if [[ "${EUID}" -eq 0 ]]; then
    # The script refuses root, with a status that is also the failure status: check what it says
    root_out="$(cd "${T_ROOT}" || exit 1; bash ./integrity-check.sh --skip-tests 2>&1 || true)"
    t_has "run as root, it refuses and says why" "${root_out}" "should not be run as root"
    t_skip "the real runs (clean, drifted, ShellCheck finding)" "this suite runs as root, and the script refuses root"
else
    make_copy clean
    make_copy drifted
    make_copy shellcheck-error
    # Drift on purpose: the template names an Unbound tag that lib/stack_versions.sh does not
    drift_target="${E2E}/drifted/${STACK_REL}/docker-compose.security.yml"
    sed -i 's|klutchell/unbound:1.26.3|klutchell/unbound:1.26.2|' "${drift_target}"
    if grep -q 'klutchell/unbound:1.26.2' "${drift_target}"; then
        t_pass
    else
        t_fail "the drift was not applied to the copy: the tag in the template changed"
    fi

    start_run clean "${E2E}/bin-clean"
    start_run drifted "${E2E}/bin-clean"
    start_run shellcheck-error "${E2E}/bin-error"
    wait

    run_result clean
    t_eq "a clean copy exits 0" "${RUN_RC}" "0"
    t_has "and says that no check failed" "${RUN_OUT}" "no failed check (exit status 0)"
    t_lacks "with no failed check" "${RUN_OUT}" "FAIL -"
    t_lacks "and no failure line in the report" "${RUN_OUT}" "Integrity check FAILED"
    # The runs use --skip-tests, so even a clean copy has left something out
    t_has "the status line says that the unit tests were left out" "${RUN_OUT}" "the unit tests were left out (--skip-tests)"
    t_lacks "and is not EXCELLENT" "${RUN_OUT}" "EXCELLENT"
    t_lacks "and does not end on the completion line" "${RUN_OUT}" "completed!"

    run_result drifted
    t_eq "a drifted copy exits 1" "${RUN_RC}" "1"
    t_has "and prints the failed check" "${RUN_OUT}" "FAIL -"
    t_has "and names what drifted" "${RUN_OUT}" "klutchell/unbound:1.26.2"
    t_has "and ends with the failure line" "${RUN_OUT}" "Integrity check FAILED"
    t_has "and its status is NEEDS ATTENTION" "${RUN_OUT}" "OVERALL STATUS: NEEDS ATTENTION"
    t_lacks "never GOOD" "${RUN_OUT}" "OVERALL STATUS: GOOD"
    t_lacks "and is never EXCELLENT" "${RUN_OUT}" "EXCELLENT"
    t_lacks "and never says it completed" "${RUN_OUT}" "completed!"

    run_result shellcheck-error
    t_eq "a ShellCheck error exits 1" "${RUN_RC}" "1"
    t_has "the ShellCheck category fails" "${RUN_OUT}" "FAIL - deathstar-pi-hole-setup/setup.sh ShellCheck"
    t_has "the comprehensive ShellCheck category fails" "${RUN_OUT}" "FAIL - All Shell Scripts ShellCheck"
    t_has "and its status is NEEDS ATTENTION" "${RUN_OUT}" "OVERALL STATUS: NEEDS ATTENTION"
    t_lacks "and is never EXCELLENT" "${RUN_OUT}" "EXCELLENT"
fi

t_finish
