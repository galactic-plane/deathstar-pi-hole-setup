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

in_script 'generate_report; echo "RC=$?"'
t_has "a report with no category at all still returns 0" "${IN_OUT}" "RC=0"
t_lacks "and divides by nothing" "${IN_OUT}" "division by 0"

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
    t_has "and says it completed" "${RUN_OUT}" "Enhanced integrity check completed!"
    t_lacks "with no failed check" "${RUN_OUT}" "FAIL -"
    t_lacks "and no failure line in the report" "${RUN_OUT}" "Integrity check FAILED"

    run_result drifted
    t_eq "a drifted copy exits 1" "${RUN_RC}" "1"
    t_has "and prints the failed check" "${RUN_OUT}" "FAIL -"
    t_has "and names what drifted" "${RUN_OUT}" "klutchell/unbound:1.26.2"
    t_has "and ends with the failure line" "${RUN_OUT}" "Integrity check FAILED"
    t_lacks "and is never EXCELLENT" "${RUN_OUT}" "EXCELLENT"
    t_lacks "and never says it completed" "${RUN_OUT}" "completed!"

    run_result shellcheck-error
    t_eq "a ShellCheck error exits 1" "${RUN_RC}" "1"
    t_has "the ShellCheck category fails" "${RUN_OUT}" "FAIL - deathstar-pi-hole-setup/setup.sh ShellCheck"
    t_has "the comprehensive ShellCheck category fails" "${RUN_OUT}" "FAIL - All Shell Scripts ShellCheck"
    t_lacks "and is never EXCELLENT" "${RUN_OUT}" "EXCELLENT"
fi

t_finish
