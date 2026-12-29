#!/bin/bash
#===============================================================================
# File: suricata-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of the Suricata upkeep in lib/system_hardening.sh: the two
#              cron jobs (suricata-update plus rule reload at 04:00, log rotation
#              every 6 hours), the rotation script shipped in the repo, and the rule
#              that an existing setup of the user's wins (the live Pi keeps its
#              scripts in ~/netscan) and only gets stats.log added to its
#              rotation list. Also the first rule load in lib/security_stack.sh,
#              against a stand-in for the image's entrypoint.
#
#              The crontab is the fake of tests/fixtures/fake-commands.sh and the
#              system's files are a tree under DS_SYS_ROOT, so nothing outside a
#              temporary directory is read or written.
#
# Usage: ./tests/suricata-tests.sh   (run by integrity-check.sh)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# T_NAME, T_TMP and T_PI belong to lib/harness.sh and DS_SYS_PROBLEMS to the library under
# test; the command substitutions in the assertions are compared, never checked. The single-quoted
# scripts below are test data (shell that is written to a file, not run here), so "$f", ${LOGS} and a
# trailing backslash are meant literally. A function that replaces one of the library's for a single
# test (_dsy_overwrite) is called by the library, not here.
# shellcheck disable=SC1003,SC2016,SC2034,SC2154,SC2312,SC2317

T_NAME="suricata"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

export FAKE_STATE="${T_TMP}/env/state"
t_fake_commands crontab
# shellcheck disable=SC1091
source "${T_PI}/lib/system_hardening.sh"

SHIPPED_ROTATION="${T_PI}/stack/internet-monitoring/suricata/rotate-suricata-logs.sh"

new_env() {
    rm -rf "${T_TMP}/env"
    export DS_SYS_ROOT="${T_TMP}/env/root" FAKE_STATE="${T_TMP}/env/state" FAKE_HOME="${T_TMP}/env/home" HOME="${T_TMP}/env/home"
    export DS_CONFIG_DIR="${T_TMP}/env/home" DS_BACKUP_DIR="${T_TMP}/env/backups"
    export DS_STACK_ASSETS_DIR="${T_PI}/stack/internet-monitoring"
    MON="${HOME}/internet-monitoring"
    mkdir -p "${DS_SYS_ROOT}/etc" "${HOME}/netscan" "${FAKE_STATE}" "${MON}/suricata"
    printf 'services:\n  prometheus:\n    image: x\n  suricata:\n    image: jasonish/suricata:8.0.9\n' >"${MON}/docker-compose.yml"
    DS_SYS_PROBLEMS=()
}

cron() {
    if [[ -f "${FAKE_STATE}/crontab" ]]; then
        cat "${FAKE_STATE}/crontab"
    fi
}

# How many job lines (not comments) the crontab holds
cron_jobs() {
    local n
    n=$(cron | grep -vc '^#' || true)
    printf '%s' "${n}"
}

# How often the crontab was written
cron_writes() {
    local n=0
    if [[ -f "${FAKE_STATE}/calls.log" ]]; then
        n=$(grep -c '^crontab -$' "${FAKE_STATE}/calls.log" || true)
    fi
    printf '%s' "${n}"
}

count_in_crontab() {
    local n
    n=$(cron | grep -c -- "$1" || true)
    printf '%s' "${n}"
}

files_like() {
    compgen -G "$1" >/dev/null
}

# A PATH that has every command of this system except the one named
path_without() {
    local dir="${T_TMP}/nobin-$1" file base
    mkdir -p "${dir}"
    for file in /usr/bin/* /bin/*; do
        base="${file##*/}"
        if [[ "${base}" != "$1" && ! -e "${dir}/${base}" ]]; then
            ln -s "${file}" "${dir}/${base}" 2>/dev/null || true
        fi
    done
    printf '%s' "${dir}"
}

#===============================================================================
t_section "a fresh install gets both jobs and the rotation script"
#===============================================================================
new_env
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_eq "it succeeds" "$?" 0
t_eq "and records no problem" "${#DS_SYS_PROBLEMS[@]}" 0
t_ok "the rules job runs at 04:00" grep -qE \
    "^0 4 \* \* \* cd '${MON}' && docker compose exec -T suricata suricata-update --fail --quiet && docker compose exec -T suricata suricatasc -c reload-rules" \
    "${FAKE_STATE}/crontab"
t_ok "the rotation job runs every 6 hours" grep -qxF "30 */6 * * * '${MON}/suricata/rotate-suricata-logs.sh' >/dev/null" "${FAKE_STATE}/crontab"
t_ok "the rotation script is installed" test -f "${MON}/suricata/rotate-suricata-logs.sh"
t_ok "and executable" test -x "${MON}/suricata/rotate-suricata-logs.sh"
t_ok "and the shipped one" cmp -s "${MON}/suricata/rotate-suricata-logs.sh" "${SHIPPED_ROTATION}"
t_ok "the crontab was backed up" files_like "${DS_BACKUP_DIR}/crontab.*"
t_eq "two job lines" "$(cron_jobs)" 2
before="$(cron)"
rm -rf "${DS_BACKUP_DIR}"
: >"${FAKE_STATE}/calls.log"
ds_sys_suricata_upkeep >"${T_TMP}/out2" 2>&1
t_eq "a second run succeeds" "$?" 0
t_eq "a second run leaves the crontab as it was" "$(cron)" "${before}"
t_eq "a second run does not write the crontab" "$(cron_writes)" 0
t_not "a second run makes no backup" test -d "${DS_BACKUP_DIR}"
t_eq "a second run says both exist" "$(grep -c 'already exists' "${T_TMP}/out2")" 2

t_section "the user's own crontab entries are kept"
new_env
printf '%s\n' 'MAILTO=""' '# my jobs' '17 3 * * * /usr/bin/something' >"${FAKE_STATE}/crontab"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_ok "an entry" grep -qxF '17 3 * * * /usr/bin/something' "${FAKE_STATE}/crontab"
t_ok "MAILTO" grep -qxF 'MAILTO=""' "${FAKE_STATE}/crontab"
t_eq "their entries and the two new jobs" "$(cron_jobs)" 4

#===============================================================================
t_section "an existing setup of the user's wins (the live Pi keeps ~/netscan)"
#===============================================================================
new_env
cat >"${HOME}/netscan/update-rules.sh" <<'EOF'
#!/bin/bash
cd ~/internet-monitoring || exit 1
docker compose exec -T suricata suricata-update
docker compose exec -T suricata suricatasc -c reload-rules
EOF
cat >"${HOME}/netscan/logs.sh" <<'EOF'
#!/bin/bash
# keeps a week of logs
cd ~/internet-monitoring || exit 1
docker compose exec -T suricata sh -c 'cd /var/log/suricata && for f in eve.json fast.log suricata.log; do [ -s "$f" ] && mv "$f" "$f.old" && gzip -f "$f.old"; done'
docker compose exec -T suricata suricatasc -c reopen-log-files
EOF
chmod +x "${HOME}/netscan/"*.sh
printf '%s\n' '0 3 * * * ~/netscan/update-rules.sh >> ~/netscan/rules.log 2>&1' "30 3 * * * cd ~/netscan && ./logs.sh" >"${FAKE_STATE}/crontab"
before="$(cron)"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_eq "it succeeds" "$?" 0
t_eq "the crontab is untouched" "$(cron)" "${before}"
t_eq "and not written" "$(cron_writes)" 0
t_not "the shipped rotation script is not installed beside it" test -f "${MON}/suricata/rotate-suricata-logs.sh"
t_ok "stats.log is added to the user's rotation list" grep -q 'suricata.log stats.log; do' "${HOME}/netscan/logs.sh"
t_ok "the user's script was backed up first" files_like "${HOME}/netscan/logs.sh.bak.*"
t_ok "and still parses" bash -n "${HOME}/netscan/logs.sh"
t_ok "and keeps its mode" test -x "${HOME}/netscan/logs.sh"
t_not "the rules script is untouched" files_like "${HOME}/netscan/update-rules.sh.bak.*"
rm -f "${HOME}/netscan/"*.bak.*
cp "${HOME}/netscan/logs.sh" "${T_TMP}/logs.after"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_ok "a second run leaves the user's script alone" cmp -s "${HOME}/netscan/logs.sh" "${T_TMP}/logs.after"
t_not "and makes no new backup" files_like "${HOME}/netscan/logs.sh.bak.*"

t_section "only the missing job is added"
new_env
printf '%s\n' '0 5 * * * cd ~/x && docker compose exec -T suricata suricata-update' >"${FAKE_STATE}/crontab"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_eq "the rules job is not duplicated" "$(count_in_crontab suricata-update)" 1
t_ok "the rotation job is added" grep -q 'rotate-suricata-logs.sh' "${FAKE_STATE}/crontab"
new_env
printf '%s\n' "10 2 * * * ${MON}/suricata/rotate-suricata-logs.sh" >"${FAKE_STATE}/crontab"
cp "${SHIPPED_ROTATION}" "${MON}/suricata/"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_eq "the rotation job is not duplicated" "$(count_in_crontab rotate-suricata-logs)" 1
t_ok "the rules job is added" grep -q 'suricata-update' "${FAKE_STATE}/crontab"

t_section "a rotation script already at the install path is made right before cron points at it"
# Installed by an earlier setup, copied by hand, or the user's own: it is kept, but the job runs it directly
# and 04:30 would otherwise do nothing (not executable) or leave stats.log to grow (not listed)
new_env
ROT="${MON}/suricata/rotate-suricata-logs.sh"
printf '%s\n' '#!/bin/bash' 'for f in eve.json fast.log suricata.log; do echo "$f"; done' >"${ROT}"
chmod 644 "${ROT}"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_eq "it succeeds" "$?" 0
t_eq "and records no problem" "${#DS_SYS_PROBLEMS[@]}" 0
t_ok "stats.log is added to the script's list" grep -q 'suricata.log stats.log; do' "${ROT}"
t_ok "the user's script was backed up first" files_like "${ROT}.bak.*"
t_ok "it is made executable" test -x "${ROT}"
t_ok "it still parses" bash -n "${ROT}"
t_ok "the rotation job is added for it" grep -qxF "30 */6 * * * '${ROT}' >/dev/null" "${FAKE_STATE}/crontab"
t_ok "the change is reported" grep -q 'Made .* executable' "${T_TMP}/out"
rm -f "${ROT}".bak.*
cp "${ROT}" "${T_TMP}/rot.after"
: >"${FAKE_STATE}/calls.log"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_ok "a second run leaves the script alone" cmp -s "${ROT}" "${T_TMP}/rot.after"
t_not "and makes no new backup" files_like "${ROT}.bak.*"
t_eq "and does not write the crontab" "$(cron_writes)" 0

new_env
ROT="${MON}/suricata/rotate-suricata-logs.sh"
cp "${SHIPPED_ROTATION}" "${ROT}"
chmod 644 "${ROT}"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_ok "a current script that is not executable is made executable" test -x "${ROT}"
t_ok "and is otherwise untouched" cmp -s "${ROT}" "${SHIPPED_ROTATION}"
t_not "with no backup" files_like "${ROT}.bak.*"
t_ok "and the job is added" grep -qF "'${ROT}'" "${FAKE_STATE}/crontab"

new_env
ROT="${MON}/suricata/rotate-suricata-logs.sh"
printf '%s\n' '#!/bin/bash' 'echo rotate' >"${ROT}"
chmod 644 "${ROT}"
(
    chmod() { return 1; }
    ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
    echo "rc=$?" >"${T_TMP}/res"
    echo "problems=${#DS_SYS_PROBLEMS[@]}" >>"${T_TMP}/res"
)
t_eq "a script that cannot be made executable: the upkeep needs attention" "$(sed -n 's/^rc=//p' "${T_TMP}/res")" 1
t_not "no job is added for a script cron could not run" grep -qF "rotate-suricata-logs" "${FAKE_STATE}/crontab"
t_ok "and the by-hand fix is printed" grep -q "chmod +x" "${T_TMP}/out"
t_eq "and a problem is recorded" "$(sed -n 's/^problems=//p' "${T_TMP}/res")" 1

new_env
ROT="${MON}/suricata/rotate-suricata-logs.sh"
mkdir -p "${ROT}"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_eq "something that is not a file at the path: the upkeep needs attention" "$?" 1
t_not "no job is added for it" grep -qF "rotate-suricata-logs" "${FAKE_STATE}/crontab"
t_ok "the other job is still added" grep -q 'suricata-update' "${FAKE_STATE}/crontab"

new_env
ROT="${MON}/suricata/rotate-suricata-logs.sh"
printf '%s\n' '#!/usr/bin/env python3' 'for f in ["eve.json", "fast.log", "suricata.log"]: pass' >"${ROT}"
chmod 755 "${ROT}"
cp "${ROT}" "${T_TMP}/rot.python"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_eq "a script that is not shell and misses stats.log: needs attention" "$?" 1
t_ok "it is left as it was" cmp -s "${ROT}" "${T_TMP}/rot.python"
t_ok "a problem is recorded" test "${#DS_SYS_PROBLEMS[@]}" -ge 1
t_ok "and the job is still added, so the logs it does rotate are rotated" grep -qF "'${ROT}'" "${FAKE_STATE}/crontab"

t_section "comments do not count"
new_env
printf '%s\n' '# 0 4 * * * suricata-update' '# 30 4 * * * rotate-suricata-logs.sh' >"${FAKE_STATE}/crontab"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_eq "both jobs are added despite the comments" "$(cron_jobs)" 2

t_section "system cron and logrotate files count"
new_env
mkdir -p "${DS_SYS_ROOT}/etc/cron.d"
printf '%s\n' '0 4 * * * root /usr/local/bin/suricata-update-rules.sh' >"${DS_SYS_ROOT}/etc/cron.d/suricata"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_eq "the rules are covered by /etc/cron.d" "$(count_in_crontab suricata-update)" 0
new_env
mkdir -p "${DS_SYS_ROOT}/etc/logrotate.d"
printf '%s\n' '/home/x/internet-monitoring/suricata/log/eve.json {' '  daily' '}' >"${DS_SYS_ROOT}/etc/logrotate.d/suricata"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_eq "the rotation is covered by a logrotate rule" "$(count_in_crontab rotate-suricata)" 0

t_section "no Suricata, no jobs"
new_env
printf 'services:\n  prometheus:\n    image: x\n' >"${MON}/docker-compose.yml"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_eq "it succeeds" "$?" 0
t_not "no crontab is written" test -f "${FAKE_STATE}/crontab"
t_ok "and it says so" grep -q 'not part of this install' "${T_TMP}/out"
new_env
rm -f "${MON}/docker-compose.yml"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_eq "no compose file: succeeds" "$?" 0
t_not "no compose file: no crontab" test -f "${FAKE_STATE}/crontab"
new_env
printf 'services:\n  prometheus:\n    image: x\n' >"${MON}/docker-compose.yml"
printf 'services:\n  suricata:\n    image: jasonish/suricata:8.0.9\n' >"${MON}/docker-compose.override.yml"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_eq "a Suricata in the override counts" "$(cron_jobs)" 2

t_section "Suricata is found whatever the indentation of the compose file"
# a hand-written file is not always indented by two spaces; the first service under services: sets the width
for shape in "four spaces|services:\n    prometheus:\n        image: x\n    suricata:\n        image: y\n" \
    "three spaces|services:\n   suricata:\n      image: y\n" \
    "quoted key|services:\n  \"suricata\":\n    image: y\n" \
    "a comment after services:|services:   # the stack\n  prometheus:\n    image: x\n  suricata:\n    image: y\n" \
    "blank lines and a comment first|\n# stack\nservices:\n\n  # the monitor\n  prometheus:\n    image: x\n  suricata:\n    image: y\n" \
    "windows line endings|services:\r\n  suricata:\r\n    image: y\r\n"; do
    new_env
    printf '%b' "${shape#*|}" >"${MON}/docker-compose.yml"
    ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
    t_eq "${shape%%|*}: the two jobs are added" "$(cron_jobs)" 2
done
new_env
printf 'services:\n  prometheus:\n    image: x\n' >"${MON}/docker-compose.yml"
printf 'services:\n    suricata:\n        image: y\n' >"${MON}/docker-compose.override.yml"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_eq "an override indented by four spaces counts" "$(cron_jobs)" 2
for shape in "a key of that name inside another service|services:\n  prometheus:\n    suricata:\n      image: y\n" \
    "a top-level volume of that name|services:\n  prometheus:\n    image: x\nvolumes:\n  suricata:\n" \
    "a longer name|services:\n  suricata-x:\n    image: y\n" \
    "a commented-out service|services:\n  prometheus:\n    image: x\n  # suricata:\n"; do
    new_env
    printf '%b' "${shape#*|}" >"${MON}/docker-compose.yml"
    ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
    t_not "${shape%%|*}: is not the Suricata service, so no crontab is written" test -f "${FAKE_STATE}/crontab"
done

t_section "a path with a % is refused (cron would read it as a newline)"
new_env
export DS_CONFIG_DIR="${T_TMP}/env/ho%me"
mkdir -p "${DS_CONFIG_DIR}/internet-monitoring"
printf 'services:\n  suricata:\n    image: x\n' >"${DS_CONFIG_DIR}/internet-monitoring/docker-compose.yml"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_eq "it fails" "$?" 1
t_not "no crontab is written" test -f "${FAKE_STATE}/crontab"
t_ok "and the reason is reported" grep -q "contains a '%'" "${T_TMP}/out"

t_section "a crontab that cannot be written is a problem"
new_env
: >"${FAKE_STATE}/crontab.writefail"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_eq "it fails" "$?" 1
t_ok "how to add the jobs by hand is printed" grep -q "crontab -e" "${T_TMP}/out"
t_ok "a problem is recorded" test "${#DS_SYS_PROBLEMS[@]}" -ge 1

t_section "no crontab command"
new_env
NOBIN="$(path_without crontab)"
(
    PATH="${NOBIN}"
    ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
    echo "rc=$?" >"${T_TMP}/res"
)
t_eq "it fails" "$(sed -n 's/^rc=//p' "${T_TMP}/res")" 1
t_ok "installing cron is suggested" grep -q 'apt install cron' "${T_TMP}/out"

#===============================================================================
t_section "the rotation script gets stats.log next to suricata.log"
#===============================================================================
# shape <name> <text that must appear> <script line>...
# SHAPE_N is how often stats.log should be named in the result.
shape() {
    local name="$1" want="$2" f
    shift 2
    f="${T_TMP}/rot-${name}.sh"
    printf '%s\n' "$@" >"${f}"
    ds_sys_suricata_fix_rotation "${f}" >"${T_TMP}/shape.out" 2>&1
    t_eq "shape ${name}: succeeds" "$?" 0
    t_ok "shape ${name}: has the expected text" grep -qF -- "${want}" "${f}"
    t_eq "shape ${name}: stats.log is named" "$(grep -o 'stats\.log' "${f}" | wc -l | tr -d ' ')" "${SHAPE_N:-1}"
    t_ok "shape ${name}: parses" bash -n "${f}"
    t_ok "shape ${name}: backed up" files_like "${f}.bak.*"
}
new_env
shape for-in 'for f in eve.json fast.log suricata.log stats.log; do' '#!/bin/bash' 'for f in eve.json fast.log suricata.log; do' '  echo "$f"' 'done'
shape quoted-var 'LOGS="eve.json fast.log suricata.log stats.log"' '#!/bin/bash' 'LOGS="eve.json fast.log suricata.log"' 'for f in ${LOGS}; do echo "$f"; done'
shape array 'LOGS=(eve.json fast.log suricata.log stats.log)' '#!/bin/bash' 'LOGS=(eve.json fast.log suricata.log)' 'for f in "${LOGS[@]}"; do echo "$f"; done'
shape single-quoted-array "logs=('eve.json' 'fast.log' 'suricata.log' 'stats.log')" '#!/bin/bash' "logs=('eve.json' 'fast.log' 'suricata.log')" 'for f in "${logs[@]}"; do echo "$f"; done'
shape double-quoted-items 'for f in "eve.json" "fast.log" "suricata.log" "stats.log"; do' '#!/bin/bash' 'for f in "eve.json" "fast.log" "suricata.log"; do' 'echo "$f"; done'
shape prefixed '/var/log/suricata/suricata.log /var/log/suricata/stats.log' '#!/bin/bash' \
    'for f in /var/log/suricata/eve.json /var/log/suricata/fast.log /var/log/suricata/suricata.log; do' 'echo "$f"; done'
shape var-prefixed '$D/suricata.log $D/stats.log"' '#!/bin/bash' 'LOGS="$D/eve.json $D/fast.log $D/suricata.log"' 'for f in ${LOGS}; do echo "$f"; done'
shape docker-sh-c "suricata.log stats.log; do" '#!/bin/bash' "docker exec suricata sh -c 'for f in eve.json fast.log suricata.log; do mv \"\$f\" \"\$f.1\"; done'"
shape continued-list-last-solo '    stats.log \' '#!/bin/bash' 'for f in \' '    eve.json \' '    fast.log \' '    suricata.log' 'do' '  echo "$f"' 'done'
shape continued-list-middle-solo '    stats.log \' '#!/bin/bash' 'for f in \' '    suricata.log \' '    eve.json \' '    fast.log' 'do' '  echo "$f"' 'done'
shape continued-list-last-with-do 'suricata.log stats.log; do' '#!/bin/bash' 'for f in eve.json \' '         fast.log \' '         suricata.log; do' '  echo "$f"' 'done'
shape one-per-line-array "  'stats.log'" '#!/bin/bash' 'logs=(' "  'eve.json'" "  'fast.log'" "  'suricata.log'" ')' 'for f in "${logs[@]}"; do echo "$f"; done'
shape array-paren-on-last 'suricata.log stats.log)' '#!/bin/bash' 'logs=(' '  eve.json' '  fast.log' '  suricata.log)' 'for f in "${logs[@]}"; do echo "$f"; done'
shape heredoc-list 'stats.log' '#!/bin/bash' 'while read -r f; do echo "$f"; done <<EOF' 'eve.json' 'fast.log' 'suricata.log' 'EOF'
SHAPE_N=2 shape per-file-commands 'mv stats.log stats.log.1' '#!/bin/bash' 'mv eve.json eve.json.1' 'mv fast.log fast.log.1' 'mv suricata.log suricata.log.1'
shape no-shebang 'suricata.log stats.log' 'for f in eve.json fast.log suricata.log; do echo "$f"; done'
shape sh-shebang 'suricata.log stats.log' '#!/bin/sh' 'for f in eve.json fast.log suricata.log; do echo "$f"; done'
shape env-bash-shebang 'suricata.log stats.log' '#!/usr/bin/env bash' 'for f in eve.json fast.log suricata.log; do echo "$f"; done'
shape a-name-inside-another-word-is-not-a-log 'for f in eve.json fast.log suricata.log stats.log; do' '#!/bin/bash' \
    'for f in eve.json fast.log suricata.log; do echo "$f" "old-suricata.log.bak" "x.suricata.log"; done'

t_section "the rotation script is left alone when it should be"
new_env
f="${T_TMP}/covered.sh"
printf '%s\n' '#!/bin/bash' 'for f in eve.json fast.log suricata.log stats.log; do echo "$f"; done' >"${f}"
ds_sys_suricata_fix_rotation "${f}" >/dev/null 2>&1
t_eq "already covered: succeeds" "$?" 0
t_not "already covered: no backup" files_like "${f}.bak.*"

f="${T_TMP}/commented.sh"
printf '%s\n' '#!/bin/bash' '# stats.log is not rotated here' 'for f in eve.json fast.log suricata.log; do echo "$f"; done' >"${f}"
ds_sys_suricata_fix_rotation "${f}" >/dev/null 2>&1
t_ok "a comment that names stats.log does not count as covered" grep -q 'suricata.log stats.log; do' "${f}"

f="${T_TMP}/python.sh"
printf '%s\n' '#!/usr/bin/env python3' 'for f in ["eve.json", "fast.log", "suricata.log"]: pass' >"${f}"
cp "${f}" "${T_TMP}/python.orig"
ds_sys_suricata_fix_rotation "${f}" >"${T_TMP}/out" 2>&1
t_eq "a script that is not shell: reported" "$?" 1
t_ok "a script that is not shell: untouched" cmp -s "${f}" "${T_TMP}/python.orig"

f="${T_TMP}/other.sh"
printf '%s\n' '#!/bin/bash' 'logrotate /etc/logrotate.d/mine' >"${f}"
ds_sys_suricata_fix_rotation "${f}" >"${T_TMP}/out" 2>&1
t_eq "an unrelated script: succeeds" "$?" 0
t_ok "an unrelated script: left alone" grep -q 'left alone' "${T_TMP}/out"

f="${T_TMP}/comma.sh"
printf '%s\n' '#!/bin/bash' 'LOGS=eve.json,fast.log,suricata.log' 'IFS=, read -ra L <<<"$LOGS"' >"${f}"
cp "${f}" "${T_TMP}/comma.orig"
ds_sys_suricata_fix_rotation "${f}" >"${T_TMP}/out" 2>&1
t_eq "a list shape that is not recognised: reported" "$?" 1
t_ok "a list shape that is not recognised: untouched" cmp -s "${f}" "${T_TMP}/comma.orig"
t_ok "a list shape that is not recognised: says so" grep -q 'not recognised' "${T_TMP}/out"

ds_sys_suricata_fix_rotation "${T_TMP}/missing.sh" >/dev/null 2>&1
t_eq "a script that does not exist: nothing to do" "$?" 0

f="${T_TMP}/break.sh"
printf '%s\n' '#!/bin/bash' '[[ $1 == suricata.log ]] && y=eve.json' >"${f}"
cp "${f}" "${T_TMP}/break.orig"
ds_sys_suricata_fix_rotation "${f}" >"${T_TMP}/out" 2>&1
t_eq "a change that would break the script is refused" "$?" 1
t_ok "the file is untouched" cmp -s "${f}" "${T_TMP}/break.orig"
t_ok "and the refusal is reported" grep -q 'would break it' "${T_TMP}/out"
t_not "no backup is left behind" files_like "${f}.bak.*"

f="${T_TMP}/testline.sh"
printf '%s\n' '#!/bin/bash' 'if [ -s suricata.log ] && [ -s eve.json ]; then' '  echo x' 'fi' >"${f}"
cp "${f}" "${T_TMP}/testline.orig"
ds_sys_suricata_fix_rotation "${f}" >"${T_TMP}/out" 2>&1
t_eq "a test of the files is not a list" "$?" 1
t_ok "and is left alone" cmp -s "${f}" "${T_TMP}/testline.orig"

f="${T_TMP}/case.sh"
printf '%s\n' '#!/bin/bash' 'case "$1" in' '  eve.json|fast.log|suricata.log) echo rotate ;;' 'esac' >"${f}"
cp "${f}" "${T_TMP}/case.orig"
ds_sys_suricata_fix_rotation "${f}" >"${T_TMP}/out" 2>&1
t_eq "a case pattern is not a list" "$?" 1
t_ok "and is left alone" cmp -s "${f}" "${T_TMP}/case.orig"

t_section "an inline rotation job without a script"
new_env
printf '%s\n' "30 4 * * * cd ${MON} && docker compose exec -T suricata suricatasc -c reopen-log-files" >"${FAKE_STATE}/crontab"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_ok "the job that does not rotate stats.log is noted" grep -q 'does not name stats.log' "${T_TMP}/out"
t_eq "and is not duplicated" "$(count_in_crontab reopen-log-files)" 1

#===============================================================================
t_section "a crontab that cannot be read is never replaced"
#===============================================================================
# "crontab -l" also fails when cron is not allowed for the user or the spool cannot be read. That is not an
# empty crontab: writing the two new lines would delete every job the user has.
new_env
printf '%s\n' '17 3 * * * /usr/bin/something' '@reboot /home/x/start.sh' >"${FAKE_STATE}/crontab"
: >"${FAKE_STATE}/crontab.readfail"
before="$(cron)"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
rc=$?
t_eq "it fails" "${rc}" 1
t_eq "the user's crontab is untouched" "$(cron)" "${before}"
t_eq "and was not written" "$(cron_writes)" 0
t_not "the rotation script is not installed either" test -f "${MON}/suricata/rotate-suricata-logs.sh"
t_ok "a problem is recorded" test "${#DS_SYS_PROBLEMS[@]}" -ge 1
t_ok "the reason is reported" grep -q 'Could not read your crontab' "${T_TMP}/out"
t_ok "and how to go on" grep -q "crontab -e" "${T_TMP}/out"
rm -f "${FAKE_STATE}/crontab.readfail"
DS_SYS_PROBLEMS=()
ds_sys_suricata_upkeep >/dev/null 2>&1
t_eq "once it can be read the jobs are added" "$(cron_jobs)" 4
t_ok "and the user's lines are still there" grep -qxF '@reboot /home/x/start.sh' "${FAKE_STATE}/crontab"

new_env
ds_sys_suricata_upkeep >/dev/null 2>&1
t_eq "no crontab at all is an empty crontab" "$(cron_jobs)" 2

#===============================================================================
t_section "a rotation script that cannot be written is restored and reported"
#===============================================================================
# _dsy_overwrite is replaced by a write that fails: after writing nothing (a read-only script), and after
# writing part of the new text (a full disk), which would leave a cut-off script for cron to run at 04:30.
new_env
f="${HOME}/netscan/logs.sh"
printf '%s\n' '#!/bin/bash' 'for f in eve.json fast.log suricata.log; do echo "$f"; done' \
    'docker compose exec -T suricata suricatasc -c reopen-log-files' >"${f}"
chmod +x "${f}"
cp "${f}" "${T_TMP}/logs.orig"
printf '%s\n' '30 4 * * * ~/netscan/logs.sh' >"${FAKE_STATE}/crontab"
(
    _dsy_overwrite() { head -c 20 "$1" >"$2"; return 1; }
    ds_sys_suricata_fix_rotation "${f}" >"${T_TMP}/out" 2>&1
    echo "rc=$?" >"${T_TMP}/res"
)
t_eq "a write that dies part-way fails" "$(sed -n 's/^rc=//p' "${T_TMP}/res")" 1
t_ok "the original script is back, byte for byte" cmp -s "${f}" "${T_TMP}/logs.orig"
t_ok "and still runs" test -x "${f}"
t_not "no stray backup is left" files_like "${f}.bak.*"
t_ok "the failure is reported" grep -q 'failed part-way' "${T_TMP}/out"
t_not "no success is claimed" grep -q 'Added stats.log' "${T_TMP}/out"

(
    _dsy_overwrite() { return 1; }
    ds_sys_suricata_fix_rotation "${f}" >"${T_TMP}/out" 2>&1
    echo "rc=$?" >"${T_TMP}/res"
)
t_eq "a write that does not happen fails" "$(sed -n 's/^rc=//p' "${T_TMP}/res")" 1
t_ok "the script is as it was" cmp -s "${f}" "${T_TMP}/logs.orig"
t_not "no stray backup" files_like "${f}.bak.*"
t_ok "read-only is suggested" grep -q 'read-only' "${T_TMP}/out"
t_ok "the by-hand fix is printed" grep -q 'by hand' "${T_TMP}/out"

(
    _dsy_overwrite() { return 1; }
    ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
    echo "rc=$?" >"${T_TMP}/res"
)
t_eq "the upkeep reports it as a step that needs attention" "$(sed -n 's/^rc=//p' "${T_TMP}/res")" 1

#===============================================================================
t_section "update.sh: an install that gets Suricata from the monitoring update is scheduled in the same run"
#===============================================================================
# The hardening pass runs before the update and, on an install from before the security stack, finds no
# Suricata: the update is what adds it. update_monitoring_stack is cut out of update.sh (which runs main
# unconditionally) and its collaborators are mocks; ds_update_monitoring_stack writes the override that
# the real one renders. STACK_FAILS=yes makes the update report a failure after it added Suricata.
update_stack() {
    (
        print_status() { echo "STATUS: $*"; }
        print_success() { echo "OK: $*"; }
        print_warning() { echo "WARN: $*"; }
        check_directory() { [[ -d "$1" ]]; }
        ds_security_problems_text() { echo "the update said so"; }
        note_unbound_swap_outcome() { :; }
        ds_unbound_recreated_hint() { return 1; }
        ds_update_monitoring_stack() {
            if [[ "${ADD_SURICATA:-yes}" == "yes" ]]; then
                printf 'services:\n  suricata:\n    image: jasonish/suricata:8.0.9\n' >"${MON}/docker-compose.override.yml"
            fi
            [[ "${STACK_FAILS:-no}" != "yes" ]]
        }
        CONFIG_DIR="${HOME}"
        UPDATE_ATTENTION=()
        # shellcheck disable=SC1090
        source <(sed -n '/^add_attention() {/,/^}/p;/^schedule_suricata_upkeep() {/,/^}/p;/^update_monitoring_stack() {/,/^}/p' "${T_PI}/update.sh")
        update_monitoring_stack
        echo "RC=$?"
        printf 'ATTENTION: %s\n' "${UPDATE_ATTENTION[@]+"${UPDATE_ATTENTION[@]}"}"
    ) 2>&1
}

new_env
printf 'services:\n  prometheus:\n    image: x\n' >"${MON}/docker-compose.yml"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_has "the hardening pass finds no Suricata on the older install" "$(<"${T_TMP}/out")" "not part of this install"
t_eq "and schedules nothing" "$(cron_jobs)" 0
out="$(ADD_SURICATA=yes update_stack)"
t_has "the update succeeds" "${out}" "RC=0"
t_has "and says Suricata is new" "${out}" "Suricata is new on this install"
t_eq "the same run adds both jobs" "$(cron_jobs)" 2
t_ok "the rotation script is installed for them" test -x "${MON}/suricata/rotate-suricata-logs.sh"
t_lacks "nothing is left for the next run" "${out}" "ATTENTION: System hardening"
t_eq "and the crontab was written once" "$(cron_writes)" 1
out="$(ADD_SURICATA=yes update_stack)"
t_eq "a second update changes nothing" "$(cron_jobs)" 2
t_lacks "and does not claim Suricata is new again" "${out}" "Suricata is new"
t_eq "and writes no crontab" "$(cron_writes)" 1

new_env
ds_sys_suricata_upkeep >/dev/null 2>&1
before="$(cron)"
: >"${FAKE_STATE}/calls.log"
out="$(ADD_SURICATA=no update_stack)"
t_lacks "an install that already had Suricata is not scheduled again by the update" "${out}" "Suricata is new"
t_eq "and its crontab is as it was" "$(cron)" "${before}"

new_env
printf 'services:\n  prometheus:\n    image: x\n' >"${MON}/docker-compose.yml"
out="$(ADD_SURICATA=no update_stack)"
t_lacks "an update that adds no Suricata schedules nothing" "${out}" "Suricata is new"
t_eq "so there is no crontab" "$(cron_jobs)" 0

new_env
printf 'services:\n  prometheus:\n    image: x\n' >"${MON}/docker-compose.yml"
: >"${FAKE_STATE}/crontab.readfail"
out="$(ADD_SURICATA=yes update_stack)"
t_has "a crontab that cannot be read is a follow-up item" "${out}" "ATTENTION: System hardening: Suricata upkeep: could not read the crontab"
t_has "and the step says so" "${out}" "Suricata's cron jobs need attention"
t_has "the update itself still succeeds" "${out}" "RC=0"
t_eq "nothing was written over the crontab" "$(cron_writes)" 0

new_env
printf 'services:\n  prometheus:\n    image: x\n' >"${MON}/docker-compose.yml"
out="$(ADD_SURICATA=yes STACK_FAILS=yes update_stack)"
t_has "an update that failed after adding Suricata still schedules it" "${out}" "Suricata is new on this install"
t_eq "with both jobs" "$(cron_jobs)" 2
t_has "and reports the update's failure" "${out}" "ATTENTION: Internet Monitoring: the update said so"
t_has "and returns its status" "${out}" "RC=1"

#===============================================================================
t_section "the rotation itself: what runs inside the container"
#===============================================================================
# PR #5 review: the suite installed and scheduled the script but never ran it. docker is a stand-in that runs the
# in-container part with a scratch directory for /var/log/suricata; suricatasc answers ROT_REPLY, and ROT_PRELUDE
# can put a failing mv or gzip in front of it
export ROT_DIR="${T_TMP}/rot"
docker() {
    case "$*" in
        "compose ps --status running --services") echo suricata ;;
        "compose exec -T suricata sh -s -- "*)
            shift 7
            { printf '%s\n' "${ROT_PRELUDE:-}"; sed "s#cd /var/log/suricata#cd '${ROT_DIR}/log'#"; } | sh -s -- "$@"
            ;;
        *) return 1 ;;
    esac
}
export -f docker
printf '%s\n' '#!/bin/bash' 'printf "{\"return\": \"%s\"}\n" "${ROT_REPLY:-OK}"' >"${T_TMP}/bin/suricatasc"
chmod 755 "${T_TMP}/bin/suricatasc"
TODAY="$(date +%Y%m%d)"
ROT_LOGS=(eve.json fast.log suricata.log stats.log)

# rotate_env: the four logs written today, each with thirty older archives
rotate_env() {
    local log day
    rm -rf "${ROT_DIR}"
    mkdir -p "${ROT_DIR}/log" "${ROT_DIR}/project"
    : >"${ROT_DIR}/project/docker-compose.yml"
    for log in "${ROT_LOGS[@]}"; do
        echo "${log} today" >"${ROT_DIR}/log/${log}"
        for day in {01..30}; do
            : >"${ROT_DIR}/log/${log}.202001${day}.gz"
        done
    done
    : >"${ROT_DIR}/log/eve.json.keep.gz"
    export ROT_REPLY=OK ROT_PRELUDE=""
}
rotate() {
    ROT_OUT="$(DS_MONITORING_DIR="${ROT_DIR}/project" bash "${SHIPPED_ROTATION}" 2>&1)"
    ROT_RC=$?
}
archives() { compgen -G "${ROT_DIR}/log/$1.[0-9]*.gz" | wc -l | tr -d ' '; }

rotate_env
rotate
t_eq "a rotation succeeds" "${ROT_RC}" 0
for log in "${ROT_LOGS[@]}"; do
    t_eq "${log}: compressed under today's date, with what it held" "$(gzip -dc "${ROT_DIR}/log/${log}.${TODAY}.gz")" "${log} today"
    t_eq "${log}: 28 archives are kept, a week at four a day" "$(archives "${log}")" 28
done
t_not "the oldest archives go" test -e "${ROT_DIR}/log/eve.json.20200103.gz"
t_ok "the newer ones stay" test -e "${ROT_DIR}/log/eve.json.20200104.gz"
t_ok "a file that is not a dated archive is not touched" test -e "${ROT_DIR}/log/eve.json.keep.gz"

echo "eve.json again" >"${ROT_DIR}/log/eve.json"
rotate
t_eq "a second run the same day succeeds" "${ROT_RC}" 0
t_eq "the first archive of the day is not overwritten" "$(gzip -dc "${ROT_DIR}/log/eve.json.${TODAY}.gz")" "eve.json today"
t_ok "the second has the time in its name" compgen -G "${ROT_DIR}/log/eve.json.${TODAY}-*.gz"

rotate_env
export ROT_REPLY=NOK
rotate
t_eq "Suricata does not confirm the reopen: the run fails" "${ROT_RC}" 1
t_eq "the log is back under its name" "$(cat "${ROT_DIR}/log/eve.json")" "eve.json today"
t_not "nothing is compressed" test -e "${ROT_DIR}/log/eve.json.${TODAY}.gz"
t_eq "and no archive is removed" "$(archives eve.json)" 30

# Several rotations a day: the date-only name is that day's first, so it is its oldest
rotate_env
rm -f "${ROT_DIR}"/log/*.gz
: >"${ROT_DIR}/log/eve.json.20200101.gz"
: >"${ROT_DIR}/log/eve.json.20200101-063000.gz"
: >"${ROT_DIR}/log/eve.json.20200101-123000.gz"
DS_SURICATA_KEEP=2 rotate
t_ok "the newest of an earlier day is kept" test -e "${ROT_DIR}/log/eve.json.20200101-123000.gz"
t_not "the day's first rotation goes before the later ones" test -e "${ROT_DIR}/log/eve.json.20200101.gz"
t_not "as does the second" test -e "${ROT_DIR}/log/eve.json.20200101-063000.gz"

# KEEP=1 and several rotations in a day: pruning frees the date-only name, which sorts as the day's oldest,
# so a later run must not take it again
rotate_env
rm -f "${ROT_DIR}"/log/*.gz
for round in first second third fourth; do
    echo "${round}" >"${ROT_DIR}/log/eve.json"
    DS_SURICATA_KEEP=1 rotate
    t_eq "KEEP=1, the ${round} rotation of a day leaves one archive, holding that log" \
        "$(archives eve.json): $(gzip -dc "${ROT_DIR}"/log/eve.json.[0-9]*.gz 2>/dev/null)" "1: ${round}"
    sleep 1
done

# Two rotations in one second must not take the same name: gzip -f would replace the first archive
rotate_env
rm -f "${ROT_DIR}"/log/*.gz
export ROT_PRELUDE='date() { case "$1" in +%Y%m%d) echo 20200101 ;; *) echo 20200101-120000 ;; esac; }'
for round in first second third fourth; do
    echo "${round}" >"${ROT_DIR}/log/eve.json"
    rotate
done
t_eq "four rotations within one second keep four archives" \
    "$(for f in "${ROT_DIR}"/log/eve.json.20200101*.gz; do gzip -dc "${f}"; done | sort | tr '\n' ' ')" \
    "first fourth second third "

rotate_env
export ROT_PRELUDE='gzip() { case "$*" in *eve.json*) return 1 ;; esac; command gzip "$@"; }'
rotate
t_eq "a log that cannot be compressed: the run fails" "${ROT_RC}" 1
t_has "naming it" "${ROT_OUT}" "could not compress eve.json.${TODAY}"
t_ok "its uncompressed copy is kept" test -f "${ROT_DIR}/log/eve.json.${TODAY}"
t_ok "the others are still compressed" test -f "${ROT_DIR}/log/fast.log.${TODAY}.gz"

# PR #5 review: a rename that failed was ignored, so the run exited 0 while that log kept growing
rotate_env
export ROT_PRELUDE='mv() { case "$1" in fast.log) return 1 ;; esac; command mv "$@"; }'
rotate
t_eq "one log cannot be renamed: the run fails" "${ROT_RC}" 1
t_has "naming it" "${ROT_OUT}" "could not rename fast.log"
t_ok "the others are rotated all the same" test -f "${ROT_DIR}/log/eve.json.${TODAY}.gz"
t_eq "and it stays where it was" "$(cat "${ROT_DIR}/log/fast.log")" "fast.log today"
rotate_env
export ROT_PRELUDE='mv() { return 1; }'
rotate
t_eq "no log can be renamed: the run fails" "${ROT_RC}" 1
t_lacks "and does not say there was nothing to rotate" "${ROT_OUT}" "nothing to rotate"
unset -f docker
unset ROT_REPLY ROT_PRELUDE

#===============================================================================
t_section "an earlier shipped rotation script that was never edited is brought up to date"
#===============================================================================
shipped_before=("${DS_ROTATION_SUPERSEDED[@]}")
new_env
old="${T_TMP}/old-shipped.sh"
printf '%s\n' '#!/bin/bash' '# an earlier shipped version' 'echo stats.log' >"${old}"
DS_ROTATION_SUPERSEDED=("$(sha256sum "${old}" | cut -d' ' -f1)")
ROT="${MON}/suricata/rotate-suricata-logs.sh"
install -m 755 "${old}" "${ROT}"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_ok "it is replaced by the current one" cmp -s "${ROT}" "${SHIPPED_ROTATION}"
t_ok "which cron can run" test -x "${ROT}"
t_ok "with a backup of the old one" files_like "${ROT}.bak.*"
new_env
install -m 755 "${old}" "${ROT}"
printf '%s\n' "30 4 * * * ${ROT}" >"${FAKE_STATE}/crontab"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_ok "the same when cron already runs it" cmp -s "${ROT}" "${SHIPPED_ROTATION}"
new_env
{
    cat "${old}"
    echo "# my change"
} >"${T_TMP}/edited.sh"
install -m 755 "${T_TMP}/edited.sh" "${ROT}"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_ok "an edited copy is the owner's and is kept" cmp -s "${ROT}" "${T_TMP}/edited.sh"
DS_ROTATION_SUPERSEDED=("${shipped_before[@]}")

#===============================================================================
t_section "setup's earlier daily rotation job moves to every 6 hours"
#===============================================================================
# daily_crontab: the user's line, then the job as setup wrote it before
daily_crontab() {
    ROT="${MON}/suricata/rotate-suricata-logs.sh"
    printf '%s\n' '17 3 * * * /usr/bin/something' \
        "# deathstar-pi-hole-setup: Suricata log rotation (lib/system_hardening.sh)" \
        "30 4 * * * '${ROT}' >/dev/null" >"${FAKE_STATE}/crontab"
}
DS_ROTATION_SUPERSEDED=("$(sha256sum "${old}" | cut -d' ' -f1)")

new_env
daily_crontab
install -m 755 "${old}" "${ROT}"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_eq "it succeeds" "$?" 0
t_ok "the unedited earlier script is replaced" cmp -s "${ROT}" "${SHIPPED_ROTATION}"
t_ok "the job now runs every 6 hours" grep -qxF "30 */6 * * * '${ROT}' >/dev/null" "${FAKE_STATE}/crontab"
t_eq "the daily line is gone" "$(count_in_crontab '30 4 ')" 0
t_ok "the user's line is kept" grep -qxF '17 3 * * * /usr/bin/something' "${FAKE_STATE}/crontab"
t_eq "the missing rules job is added in the same write" "$(count_in_crontab suricata-update)" 1
t_eq "one write" "$(cron_writes)" 1
t_ok "the backup holds the crontab as it was" grep -qF "30 4 * * * '${ROT}'" "${DS_BACKUP_DIR}"/crontab.*
: >"${FAKE_STATE}/calls.log"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_eq "a second run writes nothing" "$(cron_writes)" 0

new_env
daily_crontab
{
    cat "${old}"
    echo "# my change"
} >"${ROT}"
chmod 755 "${ROT}"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_ok "an edited script keeps its daily job" grep -qxF "30 4 * * * '${ROT}' >/dev/null" "${FAKE_STATE}/crontab"
t_ok "and is told why" grep -q 'stays daily at 04:30' "${T_TMP}/out"

new_env
daily_crontab
sed -i 's/^30 4 /45 2 /' "${FAKE_STATE}/crontab"
cp "${SHIPPED_ROTATION}" "${ROT}"
ds_sys_suricata_upkeep >/dev/null 2>&1
t_ok "a schedule changed by hand is left alone" grep -qxF "45 2 * * * '${ROT}' >/dev/null" "${FAKE_STATE}/crontab"

new_env
daily_crontab
cp "${SHIPPED_ROTATION}" "${ROT}"
: >"${FAKE_STATE}/crontab.writefail"
ds_sys_suricata_upkeep >"${T_TMP}/out" 2>&1
t_eq "a crontab that cannot be written: needs attention" "$?" 1
t_ok "and says how to move the job by hand" grep -qF "'30 */6 * * *'" "${T_TMP}/out"
DS_ROTATION_SUPERSEDED=("${shipped_before[@]}")

#===============================================================================
t_section "first rule load (security_stack.sh): no sh -c script goes through the image"
#===============================================================================
# shellcheck disable=SC1091
source "${T_PI}/lib/security_stack.sh"

# The image's entrypoint runs the command it is given with an unquoted "exec $@"; the compose stub does the same
# with whatever follows the service name. suricata-update here only writes the rules file, and like the real one
# exits 0 with only the bundled rules when the download fails, unless it is given --fail.
mkdir -p "${T_TMP}/image"
printf '%s\n' '#!/bin/bash' 'exec $@' >"${T_TMP}/image/entrypoint.sh"
printf '%s\n' '#!/bin/bash' \
    'if [[ "${UPDATE_RC}" -ne 0 ]]; then' \
    '    echo "download failed"' \
    '    [[ " $* " != *" --fail "* ]] || exit "${UPDATE_RC}"' \
    'fi' \
    'echo "alert" >"${RULES}"' >"${T_TMP}/image/suricata-update"
chmod +x "${T_TMP}/image/suricata-update"
export RULES UPDATE_RC

ds_monitoring_has_service() { [[ "$1" == suricata ]]; }
_dss_compose() {
    { printf '<%s>' "$@"; echo; } >>"${T_TMP}/compose.log"
    case "$1" in
        ps) [[ -z "${CID}" ]] || echo "${CID}" ;;
        run)
            while [[ "$1" != suricata ]]; do shift; done
            shift
            PATH="${T_TMP}/image:${PATH}" bash "${T_TMP}/image/entrypoint.sh" "$@"
            ;;
        *) return 1 ;;
    esac
}
_dsh_docker() {
    case "$1" in
        exec) [[ -s "${RULES}" ]] ;;
        *) return 0 ;;
    esac
}
# load_rules <container id or empty> <suricata-update exit status>
load_rules() {
    CID="$1" UPDATE_RC="$2"
    : >"${T_TMP}/compose.log"
    ds_suricata_ensure_rules >"${T_TMP}/out" 2>&1
}
compose_runs() { grep '^<run>' "${T_TMP}/compose.log" || true; }

new_env
RULES="${MON}/suricata.rules"
load_rules "" 0
t_eq "a fresh install: it succeeds" "$?" 0
t_ok "and the rules are there" test -s "${RULES}"
t_eq "suricata-update is the compose command itself" "$(compose_runs)" \
    "<run><--rm><--no-deps><-T><suricata><suricata-update><--fail>"

echo "alert" >"${RULES}"
load_rules abc123 0
t_eq "a running container with rules: it succeeds" "$?" 0
t_eq "without another update" "$(compose_runs)" ""

new_env
load_rules "" 1
t_eq "a failed update: needs attention" "$?" 1
t_not "and no bundled-only rules are left as if loaded" test -e "${RULES}"
t_ok "with what suricata-update said" grep -qF 'download failed' "${T_TMP}/out"
t_ok "and the fix line" grep -qF "cd ${MON} && docker compose run --rm --no-deps suricata suricata-update --fail" "${T_TMP}/out"

t_finish
