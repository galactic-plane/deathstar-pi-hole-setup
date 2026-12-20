#!/bin/bash
#===============================================================================
# File: harness.sh
# Project: Death Star Pi-hole Setup
# Description: Shared helpers for the suites in tests/: assertions, a scratch
#              directory and fake system commands.
#
#              A suite sources this file, sets T_NAME, runs its checks with the
#              t_* helpers and ends with t_finish, which prints
#              "<name>: N passed, M failed" (plus " (K skipped)" when a check
#              needed a tool that is missing) and returns non-zero when anything
#              failed. integrity-check.sh runs every suite and reads that line.
#
#              The suites change nothing outside the scratch directory: the
#              system commands (ufw, systemctl, sshd, docker, ...) are the fakes
#              of tests/fixtures/fake-commands.sh, and the code under test is
#              pointed at the scratch directory (DS_SYS_ROOT, DS_AUDIT_ROOT).
#              Nothing here touches a firewall, a container or a real service.
#
# Usage: source it from a suite in tests/ (it is not run on its own).
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# No suite reads its caller's input. A mock that drains its stdin (setup-tests.sh's sudo does, as the real one
# would) read the caller's open pipe to the end and never came back, so a suite run from a pipe hung.
exec </dev/null

T_PASS=0
T_FAIL=0
T_SKIP=0
T_NAME="${T_NAME:-suite}"
T_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC2034  # read by the suites that source this file
T_PI="${T_ROOT}/deathstar-pi-hole-setup"
T_FIXTURES="${T_ROOT}/tests/fixtures"
T_TMP="$(mktemp -d)"

t_cleanup() {
    rm -rf "${T_TMP}"
}
trap t_cleanup EXIT

t_section() {
    printf '== %s ==\n' "$1"
}

t_pass() {
    T_PASS=$((T_PASS + 1))
}

t_fail() {
    T_FAIL=$((T_FAIL + 1))
    printf '  FAIL: %s\n' "$1"
}

# t_skip <name> <reason>: a check that needs a tool this machine does not have.
# It is counted and named, never passed.
t_skip() {
    T_SKIP=$((T_SKIP + 1))
    printf '  skipped: %s (%s)\n' "$1" "$2"
}

# t_eq <name> <got> <want>
t_eq() {
    if [[ "$2" == "$3" ]]; then
        t_pass
    else
        t_fail "$1: got [$2] want [$3]"
    fi
}

# t_has <name> <text> <needle>: needle is a fixed string
t_has() {
    if [[ "$2" == *"$3"* ]]; then
        t_pass
    else
        t_fail "$1: [$3] is not in [$2]"
    fi
}

# t_lacks <name> <text> <needle>
t_lacks() {
    if [[ "$2" == *"$3"* ]]; then
        t_fail "$1: [$3] is in [$2]"
    else
        t_pass
    fi
}

# t_ok <name> <command...>: the command succeeds
t_ok() {
    local name="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        t_pass
    else
        t_fail "${name}"
    fi
}

# t_not <name> <command...>: the command fails
t_not() {
    local name="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        t_fail "${name}"
    else
        t_pass
    fi
}

# t_fake_program: prints the path of the fake-commands fixture as an executable copy in the suite's temporary
# directory. The fakes are this one program reached through symlinks named after the commands, so it has to be
# executable, and a checkout that did not keep the file's mode must not make every fake fail.
t_fake_program() {
    local program="${T_TMP}/fake-commands"
    if [[ ! -x "${program}" ]]; then
        install -m 755 "${T_FIXTURES}/fake-commands.sh" "${program}"
    fi
    printf '%s' "${program}"
}

# t_fake_commands <command>...: puts the fake version of each command first in
# PATH. FAKE_STATE (a directory) holds what they answer and what they were asked.
t_fake_commands() {
    local cmd program
    program="$(t_fake_program)"
    mkdir -p "${T_TMP}/bin" "${FAKE_STATE:?}"
    for cmd in "$@"; do
        ln -sf "${program}" "${T_TMP}/bin/${cmd}"
    done
    export PATH="${T_TMP}/bin:/usr/bin:/bin"
}

# t_finish: prints the suite's line and returns 1 when a check failed
t_finish() {
    printf '%s: %d passed, %d failed' "${T_NAME}" "${T_PASS}" "${T_FAIL}"
    if [[ "${T_SKIP}" -gt 0 ]]; then
        printf ' (%d skipped)' "${T_SKIP}"
    fi
    printf '\n'
    [[ "${T_FAIL}" -eq 0 ]]
}
