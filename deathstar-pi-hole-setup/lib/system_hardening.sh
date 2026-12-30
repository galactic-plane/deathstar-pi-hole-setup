#!/bin/bash
#===============================================================================
# File: system_hardening.sh
# Project: Death Star Pi-hole Setup
# Description: The operating-system side of the hardening that setup.sh applies
#              and update.sh brings an older install forward to. Every
#              function is safe to run any number of times and says what it
#              did. Nothing here restarts Docker, and nothing here touches
#              login behaviour except the guarded autologin offer that only
#              setup.sh calls.
#
#              Persistent journal      /etc/systemd/journald.conf.d/99-persistent.conf
#              SSH X11 forwarding off  /etc/ssh/sshd_config.d/99-hardening.conf
#              UFW                     rules this repo does not manage survive
#                                      "ufw --force reset"; a stale allow rule
#                                      for port 3000 (ntopng is localhost only)
#                                      is removed
#              Suricata upkeep         two cron jobs (rules 04:00, log rotation
#                                      every 6 hours) and the rotation script; an
#                                      existing setup of the user's wins
#              Image CVE scan          the daily and weekly cron jobs of
#                                      ~/image-scan/image_monitor.py, only where
#                                      it is deployed; a job of the user's wins
#              ModemManager            disabled (no modem), diagnostic tools
#                                      installed (EEPROM stays check-only)
#              Docker log defaults     merged into /etc/docker/daemon.json
#              Console autologin       setup.sh only, and only after the user
#                                      has a password and SSH key login works
#
#              Backups are timestamped copies next to the file (or in
#              ~/.deathstar-backups); a change that a validator rejects
#              (sshd -t, JSON parse) is undone on the spot.
#
#              Should be sourced by other scripts (setup.sh, update.sh).
#              Uses print_* helpers when the caller has them. The tests point
#              DS_SYS_ROOT at a scratch directory and put fake system commands
#              first in PATH; on a Pi it is empty.
#
# Target Environment:
#   OS: Raspberry Pi OS aarch64 (Debian 13 "trixie")
#   Host: Raspberry Pi 5 Model B Rev 1.1
#   Shell: bash
#   Dependencies: systemd, openssh-server, ufw, cron, python3, awk, sed, grep
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# Pipelines in command substitutions are intentional and guarded
# shellcheck disable=SC2312
# Literal ${VAR} placeholders in single quotes are intentional (dpkg-query)
# shellcheck disable=SC2016
# DS_BRIDGE_* and DS_FING_* come from security_stack.sh when it is loaded
# shellcheck disable=SC2154

if ! declare -F _dsh_info >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    source "$(dirname "${BASH_SOURCE[0]}")/stack_hardening.sh"
fi

# Where the shipped Suricata rotation script lives; security_stack.sh answers
# when it is loaded, so the same DS_STACK_ASSETS_DIR override applies
DSY_DEFAULT_ASSETS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/stack/internet-monitoring"

# What the functions here want the caller to look at, one line each
DS_SYS_PROBLEMS=()

#-------------------------------------------------------------------------------
# Paths and small helpers
#-------------------------------------------------------------------------------
DS_JOURNAL_DROPIN="/etc/systemd/journald.conf.d/99-persistent.conf"
DS_JOURNAL_LEGACY="/etc/systemd/journald.conf.d/clean.conf"
DS_SSH_DROPIN="/etc/ssh/sshd_config.d/99-hardening.conf"
DS_AUTOLOGIN_DROPIN="/etc/systemd/system/getty@tty1.service.d/autologin.conf"
DS_DOCKER_DAEMON_JSON="/etc/docker/daemon.json"

# Packages for the audit's NVMe, throttling and EEPROM checks
DS_DIAG_PACKAGES=(nvme-cli smartmontools raspi-utils rpi-eeprom)

# ntopng listens on 127.0.0.1 only, so an allow rule for its port is stale
DS_UFW_STALE_PORT="${DS_UFW_STALE_PORT:-3000}"

# The path inside the file system the functions work on (empty on a Pi)
_dsy_path() { printf '%s%s' "${DS_SYS_ROOT:-}" "$1"; }

# Run a command as root: directly when already root or under a test root,
# otherwise through sudo
_dsy_sudo() {
    if [[ -n "${DS_SYS_ROOT:-}" ]] || [[ "${EUID}" -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

_dsy_stamp() { date +%Y%m%d-%H%M%S; }
_dsy_problem() { DS_SYS_PROBLEMS+=("$1"); }
_dsy_backup_dir() { printf '%s' "${DS_BACKUP_DIR:-${HOME}/.deathstar-backups}"; }

# A backup name for a file that does not exist yet: <file>.bak.<timestamp>
_dsy_unique_backup() {
    local base cand n=0
    base="$1.bak.$(_dsy_stamp)"
    cand="${base}"
    while _dsy_sudo test -e "${cand}"; do
        n=$((n + 1))
        cand="${base}-${n}"
    done
    printf '%s' "${cand}"
}

# install <src> as <dst> (root-owned, creating parent directories)
_dsy_install() {
    local mode="$1" src="$2" dst="$3"
    if [[ -n "${DS_SYS_ROOT:-}" ]]; then
        install -D -m "${mode}" "${src}" "${dst}"
    else
        _dsy_sudo install -D -m "${mode}" -o root -g root "${src}" "${dst}"
    fi
}

# Write <content> to the logical path <dst> (mode 644 unless given).
# Returns 0 when the file was written, 2 when it already had this content,
# 1 on failure. A file that was there with other content is kept as
# <dst>.bak.<timestamp> first, like every other file these functions replace.
_dsy_put_file() {
    local dst real content="$2" mode="${3:-644}" tmp rc=0 backup
    dst="$1"
    real="$(_dsy_path "${dst}")"
    tmp="$(mktemp)" || return 1
    printf '%s\n' "${content}" >"${tmp}"
    if _dsy_sudo cmp -s "${tmp}" "${real}" 2>/dev/null; then
        rm -f "${tmp}"
        return 2
    fi
    if _dsy_sudo test -f "${real}"; then
        backup="$(_dsy_unique_backup "${real}")"
        if ! _dsy_sudo cp -p "${real}" "${backup}"; then
            rm -f "${tmp}"
            _dsh_err "Could not back up ${dst}, so it was left as it is"
            return 1
        fi
        _dsh_info "Kept your previous ${dst} as ${backup}"
    fi
    _dsy_install "${mode}" "${tmp}" "${real}" || rc=1
    rm -f "${tmp}"
    return "${rc}"
}

#===============================================================================
# Persistent journal
#===============================================================================
# journald.conf itself said Storage=volatile on the live Pi, so the 100M / 7 day
# limits of the clean.conf an earlier setup.sh wrote never kept anything across
# a reboot. A drop-in (not an edit of journald.conf) keeps undo to one delete.
_dsy_journal_dropin_text() {
    cat <<'EOF'
# Written by deathstar-pi-hole-setup (lib/system_hardening.sh) - delete this file to undo.
# Keep the journal across reboots: this Pi is the house DNS server, and a
# volatile journal takes its own history with it on every reboot or crash.
[Journal]
Storage=persistent
SystemMaxUse=500M
MaxRetentionSec=30day
EOF
}

# The clean.conf that setup.sh used to write, byte for byte
_dsy_journal_legacy_text() {
    printf '%s\n' '[Journal]' 'SystemMaxUse=100M' 'RuntimeMaxUse=50M' 'MaxRetentionSec=7day'
}

# The journald configuration in the order systemd reads it (the later value
# of a setting wins), from systemd-analyze when it can answer
_dsy_journal_config_text() {
    local etc f
    if [[ -z "${DS_SYS_ROOT:-}" ]] && command -v systemd-analyze >/dev/null 2>&1; then
        if systemd-analyze cat-config systemd/journald.conf 2>/dev/null; then
            return 0
        fi
    fi
    etc="$(_dsy_path /etc/systemd)"
    if [[ -f "${etc}/journald.conf" ]]; then
        cat "${etc}/journald.conf"
    fi
    for f in "${etc}"/journald.conf.d/*.conf; do
        if [[ -f "${f}" ]]; then
            cat "${f}"
        fi
    done
    return 0
}

# The effective value of a journald setting (empty when nothing sets it)
ds_sys_journal_effective() {
    local key="$1" text
    text="$(_dsy_journal_config_text)"
    awk -v key="${key}" '
        /^[[:space:]]*[#;]/ { next }
        index($0, "=") == 0 { next }
        {
            k = substr($0, 1, index($0, "=") - 1)
            v = substr($0, index($0, "=") + 1)
            gsub(/^[[:space:]]+/, "", k); gsub(/[[:space:]]+$/, "", k)
            gsub(/^[[:space:]]+/, "", v); gsub(/[[:space:]]+$/, "", v)
            if (k == key) val = v
        }
        END { print val }
    ' <<<"${text}"
}

# True when journald keeps a directory for this machine under /var/log/journal
_dsy_journal_persisted() {
    local id
    id="$(cat "$(_dsy_path /etc/machine-id)" 2>/dev/null)" || id=""
    [[ -n "${id}" && -d "$(_dsy_path /var/log/journal)/${id}" ]]
}

# /var/log/journal as root:systemd-journal 2755. Returns 2 when it already was.
_dsy_ensure_journal_dir() {
    local dir cur
    dir="$(_dsy_path /var/log/journal)"
    if [[ -d "${dir}" ]]; then
        cur="$(stat -c '%a %U:%G' "${dir}" 2>/dev/null)" || cur=""
        if [[ "${cur}" == "2755 root:systemd-journal" ]] || [[ -n "${DS_SYS_ROOT:-}" && "${cur%% *}" == "2755" ]]; then
            return 2
        fi
    fi
    if [[ -n "${DS_SYS_ROOT:-}" ]]; then
        install -d -m 2755 "${dir}"
    else
        _dsy_sudo install -d -m 2755 -o root -g systemd-journal "${dir}" || return 1
        _dsy_sudo systemd-tmpfiles --create --prefix /var/log/journal >/dev/null 2>&1 || true
    fi
}

#-------------------------------------------------------------------------------
# Function: ds_sys_journal_apply
# Makes the journal persistent: the drop-in, /var/log/journal, then a journald
# restart and "journalctl --flush" (a restart alone leaves the volatile logs in
# /run). Nothing is restarted when the drop-in and the directory were already
# right and journald has a directory for this machine.
# Returns 0, or 1 when the drop-in could not be written.
#-------------------------------------------------------------------------------
ds_sys_journal_apply() {
    local rc changed="false" legacy backup tmp storage

    rc=0
    _dsy_put_file "${DS_JOURNAL_DROPIN}" "$(_dsy_journal_dropin_text)" 644 || rc=$?
    case "${rc}" in
        0) changed="true"; _dsh_ok "Wrote ${DS_JOURNAL_DROPIN} (persistent journal, up to 500M, 30 days)" ;;
        2) ;;
        *) _dsh_err "Could not write ${DS_JOURNAL_DROPIN}"; _dsy_problem "Persistent journal: could not write ${DS_JOURNAL_DROPIN}"; return 1 ;;
    esac

    # journald reads its drop-ins in name order and the later value wins, so
    # clean.conf (c) would override the limits of 99-persistent.conf. Retire the
    # one an earlier setup.sh wrote (identical to what it wrote, so nothing of
    # the user's is lost); a clean.conf the user edited is only reported.
    legacy="$(_dsy_path "${DS_JOURNAL_LEGACY}")"
    if _dsy_sudo test -f "${legacy}"; then
        tmp="$(mktemp)"
        _dsy_journal_legacy_text >"${tmp}"
        if _dsy_sudo cmp -s "${tmp}" "${legacy}"; then
            backup="$(_dsy_unique_backup "${legacy}")"
            if _dsy_sudo mv "${legacy}" "${backup}"; then
                changed="true"
                _dsh_ok "Retired the old ${DS_JOURNAL_LEGACY} (100M / 7 days, it would override the new limits); kept as ${backup}"
                _dsh_info "Undo all of it: sudo rm ${DS_JOURNAL_DROPIN} && sudo mv ${backup} ${DS_JOURNAL_LEGACY} && sudo systemctl restart systemd-journald"
            else
                _dsh_warn "Could not retire the old ${DS_JOURNAL_LEGACY}: journald reads it after 99-persistent.conf, so its 100M / 7 day limits win"
                _dsh_fix "sudo mv ${DS_JOURNAL_LEGACY} ${backup} && sudo systemctl restart systemd-journald"
                _dsy_problem "Persistent journal: could not retire the old ${DS_JOURNAL_LEGACY}"
            fi
        elif _dsy_sudo grep -Eq '^[[:space:]]*(Storage|SystemMaxUse|MaxRetentionSec)=' "${legacy}"; then
            _dsh_warn "${DS_JOURNAL_LEGACY} also sets journald limits and, read after 99-persistent.conf, wins over it"
            _dsh_fix "Remove or edit the lines you do not want in ${DS_JOURNAL_LEGACY}, then: sudo systemctl restart systemd-journald"
        fi
        rm -f "${tmp}"
    fi

    rc=0
    _dsy_ensure_journal_dir || rc=$?
    case "${rc}" in
        0) changed="true"; _dsh_ok "/var/log/journal exists (root:systemd-journal, mode 2755)" ;;
        2) ;;
        *) _dsh_err "Could not create /var/log/journal"; _dsy_problem "Persistent journal: could not create /var/log/journal"; return 1 ;;
    esac

    if [[ "${changed}" == "true" ]] || ! _dsy_journal_persisted; then
        if _dsy_sudo systemctl restart systemd-journald; then
            # A restart alone does not move the logs held in /run (verified on
            # the live Pi): flush them to /var/log/journal
            if _dsy_sudo journalctl --flush; then
                _dsh_ok "journald restarted and flushed - the journal now survives reboots"
            else
                _dsh_warn "journald restarted, but 'journalctl --flush' failed"
                _dsy_problem "Persistent journal: 'sudo journalctl --flush' failed"
            fi
        else
            _dsh_warn "Could not restart systemd-journald - the journal becomes persistent at the next boot"
            _dsy_problem "Persistent journal: 'sudo systemctl restart systemd-journald' failed"
        fi
    else
        _dsh_ok "The journal is already persistent"
    fi

    storage="$(ds_sys_journal_effective Storage)"
    if [[ "${storage}" != "persistent" ]]; then
        _dsh_warn "journald's effective Storage is '${storage:-auto}', not persistent - another file read after 99-persistent.conf sets it"
        _dsh_fix "Find it: grep -rn '^Storage=' /etc/systemd/journald.conf /etc/systemd/journald.conf.d/"
        _dsy_problem "Persistent journal: another journald file overrides Storage=persistent"
    fi
    return 0
}

#===============================================================================
# SSH: X11 forwarding off
#===============================================================================
_dsy_ssh_dropin_text() {
    cat <<'EOF'
# Written by deathstar-pi-hole-setup (lib/system_hardening.sh) - delete this file to undo.
# sshd_config includes this directory at its top and sshd keeps the first value
# it reads, so this wins over the main file's X11Forwarding yes. Password
# authentication is deliberately not set here: it stays what the user chose.
X11Forwarding no
EOF
}

# The effective value of an sshd keyword, lower-cased ("" when unknown)
_dsy_sshd_effective() {
    local out
    out="$(_dsy_sudo sshd -T 2>/dev/null)" || out=""
    awk -v key="$1" 'tolower($1) == key { print tolower($2); exit }' <<<"${out}"
}

# True when the drop-in holds a directive of the owner's (anything but X11Forwarding), or cannot be read
_dsy_ssh_dropin_has_more() {
    local rc=0
    _dsy_sudo grep -qviE '^[[:space:]]*(#.*)?$|^[[:space:]]*x11forwarding([[:space:]=]|$)' "$1" || rc=$?
    [[ "${rc}" -ne 1 ]]
}

# The X11Forwarding the file's global part sets first ("" when none comes before a Match or an Include)
_dsy_ssh_first_x11() {
    _dsy_sudo awk '{ sub(/#.*/, ""); gsub(/[="]/, " "); k = tolower($1) }
        k == "match" || k == "include" { exit }
        k == "x11forwarding" { print tolower($2); exit }' "$1"
}

#-------------------------------------------------------------------------------
# Function: ds_sys_ssh_hardening_apply
# Installs the X11Forwarding drop-in, checks the configuration with sshd -t
# before ssh is reloaded (the change is undone when sshd rejects it) and checks
# that "no" is the value sshd actually uses. A drop-in of that name that holds
# other settings keeps all of them: "X11Forwarding no" goes in front of them,
# where sshd reads it first. Password authentication is never touched. Returns
# 0, or 1 when the drop-in could not be read or written, or sshd rejected it.
#-------------------------------------------------------------------------------
ds_sys_ssh_hardening_apply() {
    local real tmp backup="" rc=0 x11 mode=644 kept=""

    if [[ ! -f "$(_dsy_path /etc/ssh/sshd_config)" ]]; then
        _dsh_info "No sshd_config here - skipping the SSH X11 forwarding setting"
        return 0
    fi
    real="$(_dsy_path "${DS_SSH_DROPIN}")"

    tmp="$(mktemp)"
    _dsy_ssh_dropin_text >"${tmp}"
    # shellcheck disable=SC2310  # the answer decides the branch
    if _dsy_sudo test -f "${real}" && _dsy_ssh_dropin_has_more "${real}"; then
        kept="yes"
        : >"${tmp}"
        if [[ "$(_dsy_ssh_first_x11 "${real}")" != "no" ]]; then
            printf '# deathstar-pi-hole-setup: X11 forwarding off (the rest of this file is yours)\nX11Forwarding no\n' >"${tmp}"
        fi
        if ! _dsy_sudo cat "${real}" >>"${tmp}" || ! mode="$(_dsy_sudo stat -c '%a' "${real}")"; then
            rm -f "${tmp}"
            _dsh_err "Could not read the existing ${DS_SSH_DROPIN}, so it was left as it is"
            _dsy_problem "SSH: could not read ${DS_SSH_DROPIN}, so it was not changed"
            return 1
        fi
    fi
    if _dsy_sudo cmp -s "${tmp}" "${real}" 2>/dev/null; then
        rm -f "${tmp}"
    else
        if _dsy_sudo test -f "${real}"; then
            # A drop-in that is there and cannot be kept is not replaced: if sshd then rejected the new one,
            # there would be nothing to put back and the old one would be gone
            backup="$(_dsy_unique_backup "${real}")"
            if ! _dsy_sudo cp -p "${real}" "${backup}"; then
                rm -f "${tmp}"
                _dsh_err "Could not back up the existing ${DS_SSH_DROPIN}, so it was left as it is"
                _dsy_problem "SSH: could not back up ${DS_SSH_DROPIN}, so it was not changed"
                return 1
            fi
        fi
        _dsy_install "${mode}" "${tmp}" "${real}" || rc=1
        rm -f "${tmp}"
        if [[ "${rc}" -ne 0 ]]; then
            _dsh_err "Could not write ${DS_SSH_DROPIN}"
            _dsy_problem "SSH: could not write ${DS_SSH_DROPIN}"
            return 1
        fi
        # Check the whole configuration before anything reloads
        if ! _dsy_sudo sshd -t; then
            if [[ -n "${backup}" ]]; then
                _dsy_sudo mv -f "${backup}" "${real}" || true
            else
                _dsy_sudo rm -f "${real}" || true
            fi
            _dsh_err "sshd rejected the configuration (sshd -t) - ${DS_SSH_DROPIN} was put back as it was and ssh was not reloaded"
            _dsy_problem "SSH: sshd -t rejected the X11Forwarding drop-in (undone)"
            return 1
        fi
        if _dsy_sudo systemctl reload ssh 2>/dev/null || _dsy_sudo systemctl reload sshd 2>/dev/null; then
            if [[ -n "${kept}" ]]; then
                _dsh_ok "Added X11Forwarding no to the top of ${DS_SSH_DROPIN}, keeping your other settings (before: ${backup}), and reloaded ssh"
            else
                _dsh_ok "Wrote ${DS_SSH_DROPIN} (X11Forwarding no) and reloaded ssh"
            fi
        else
            _dsh_warn "Wrote ${DS_SSH_DROPIN}, but could not reload ssh - it applies at the next ssh restart"
            _dsy_problem "SSH: could not reload ssh after writing ${DS_SSH_DROPIN}"
        fi
    fi

    x11="$(_dsy_sshd_effective x11forwarding)"
    case "${x11}" in
        no) _dsh_ok "SSH X11 forwarding is off" ;;
        "") _dsh_info "Could not read sshd's effective settings (sshd -T) - X11 forwarding was not confirmed" ;;
        *)
            _dsh_warn "sshd still has X11Forwarding ${x11}: a file read before ${DS_SSH_DROPIN} sets it (sshd keeps the first value)"
            _dsh_fix "Find it: grep -rni 'X11Forwarding' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/"
            _dsy_problem "SSH: X11Forwarding is still ${x11} (an earlier sshd_config.d file wins)"
            ;;
    esac
    return 0
}

#===============================================================================
# UFW
#===============================================================================
# "ufw --force reset" deletes every rule, including the ones other software on
# the Pi relies on and this repo does not manage. Those are kept, exactly as
# written, and never created:
#   the Bridge        8443 (HTTPS UI) and 8080 (plain HTTP: the Cast announcement)
#   Tor's SOCKS proxy 9050 (tailnet-scoped)
#   the Fing agent    44444 (tcp and udp)
# A fresh install has no such rules, so it gets none. The port list is the whole
# policy: a rule is kept when EVERY destination port it names is on the list;
# anything else the reset drops is reported with the command to add it back. A
# range (8000:9000) is never kept - it may open far more than the ports kept
# here - and one that reaches a kept port is reported with that port by name.
ds_ufw_preserve_ports() {
    printf '%s\n' "${DS_BRIDGE_PORT:-8443}" "${DS_BRIDGE_HTTP_PORT:-8080}" "${DS_TOR_SOCKS_PORT:-9050}" "${DS_FING_AGENT_PORT:-44444}"
}

# The destination ports of one "ufw ..." line as "ufw show added" prints it,
# one per line ("8443", "6000:6007"). The comment is dropped first, so only the
# rule itself is matched; a port counts only as a whole word, so 18080 is not
# 8080; "8443,8080/tcp" is a list. Source ports and addresses are not ports.
ds_ufw_rule_ports() {
    awk '
        {
            line = $0
            i = index(line, " comment ")
            if (i > 0) line = substr(line, 1, i - 1)
            n = split(line, t, /[ \t]+/)
            mode = ""; ports = ""
            for (k = 1; k <= n; k++) {
                tok = t[k]
                if (tok == "from") { mode = "from"; k++; continue }
                if (tok == "to")   { mode = "to";   k++; continue }
                if (tok == "port") { k++; if (mode == "to") ports = t[k]; continue }
                if (tok == "on" || tok == "proto" || tok == "app") { k++; continue }
                if (mode == "" && tok ~ /^[0-9]/) ports = tok
            }
            m = split(ports, p, ",")
            for (j = 1; j <= m; j++) {
                v = p[j]
                sub(/\/.*$/, "", v)
                if (v != "") print v
            }
        }
    ' <<<"$1"
}

# allow | deny | reject | limit
ds_ufw_rule_action() {
    awk '{ for (k = 2; k <= NF; k++) if ($k == "allow" || $k == "deny" || $k == "reject" || $k == "limit") { print $k; exit } }' <<<"$1"
}

# True when a destination port of the rule is this port itself (not part of a range)
_dsy_ufw_rule_names() {
    local spec
    while IFS= read -r spec; do
        [[ "${spec}" == "$2" ]] && return 0
    done < <(ds_ufw_rule_ports "$1")
    return 1
}

# True when the rule opens this port: it names it, or names a range ("3000:3010") that includes it.
# ds_ufw_rule_ports prints a range as one item, so a plain comparison would miss it.
ds_ufw_rule_covers() {
    local spec lo hi
    while IFS= read -r spec; do
        [[ -n "${spec}" ]] || continue
        if [[ "${spec}" == "$2" ]]; then
            return 0
        fi
        if [[ "${spec}" =~ ^([0-9]+):([0-9]+)$ ]]; then
            lo="${BASH_REMATCH[1]}"
            hi="${BASH_REMATCH[2]}"
            # 10# so that a leading zero is not read as octal
            if ((10#${lo} <= 10#$2 && 10#$2 <= 10#${hi})); then
                return 0
            fi
        fi
    done < <(ds_ufw_rule_ports "$1")
    return 1
}

# What a preserved port is for, in the words the reports use
ds_ufw_preserve_name() {
    case "$1" in
        "${DS_BRIDGE_PORT:-8443}") printf '%s' "the Death Star Bridge, HTTPS" ;;
        "${DS_BRIDGE_HTTP_PORT:-8080}") printf '%s' "the Death Star Bridge, plain HTTP" ;;
        "${DS_TOR_SOCKS_PORT:-9050}") printf '%s' "Tor's SOCKS proxy" ;;
        "${DS_FING_AGENT_PORT:-44444}") printf '%s' "the Fing agent" ;;
        *) printf '%s' "a port that is kept" ;;
    esac
}

# The preserved ports a rule reaches, by name: "8443 (the Death Star Bridge, HTTPS), 9050 (Tor's SOCKS
# proxy)", or nothing. A rule that names only preserved ports is kept (ds_ufw_rule_verdict); one that
# reaches them through a range, or next to other ports, is not replayed as written, and this is how
# the report says what it was for. It does not look at the rule's action: a "deny" reaches a port
# without opening it, so the caller says "opened" or "blocked" (ds_ufw_report_dropped).
ds_ufw_rule_covered_preserved() {
    local rule="$1" port name out=""
    while IFS= read -r port; do
        [[ -n "${port}" ]] || continue
        if ds_ufw_rule_covers "${rule}" "${port}"; then
            name="$(ds_ufw_preserve_name "${port}")"
            out+="${out:+, }${port} (${name})"
        fi
    done < <(ds_ufw_preserve_ports)
    printf '%s' "${out}"
}

# keep   every destination port is on the preserve list
# mixed  some are, some are not (not kept: it cannot be replayed as written
#        without also carrying the others)
# other  none is, or the rule names no port
ds_ufw_rule_verdict() {
    local rule="$1" port total=0 hit=0 list
    list="$(ds_ufw_preserve_ports)"
    while IFS= read -r port; do
        [[ -n "${port}" ]] || continue
        total=$((total + 1))
        if grep -qxF -- "${port}" <<<"${list}"; then
            hit=$((hit + 1))
        fi
    done < <(ds_ufw_rule_ports "${rule}")
    if [[ "${total}" -gt 0 && "${hit}" -eq "${total}" ]]; then
        echo keep
    elif [[ "${hit}" -gt 0 ]]; then
        echo mixed
    else
        echo other
    fi
}

# True for a rule about traffic arriving at this Pi: not a forwarding ("route")
# rule and not an outbound one
_dsy_ufw_rule_inbound() {
    case "$1" in
        "ufw route "*) return 1 ;;
        *) ;;
    esac
    [[ " ${1%% comment *} " != *" out "* ]]
}

# True for an inbound allow rule whose destination ports are all the stale port.
# A rule that mixes in another port (3000,9050) or opens it through a range
# (3000:3010) is not stale: it is reported, never deleted, because deleting it
# would close more than the stale port. Forwarding ("route") and outbound rules are about
# other traffic than a listener on this Pi, so they are never stale either.
ds_ufw_rule_is_stale() {
    local rule="$1" action port total=0 hit=0
    _dsy_ufw_rule_inbound "${rule}" || return 1
    action="$(ds_ufw_rule_action "${rule}")"
    case "${action}" in
        allow|limit) ;;
        *) return 1 ;;
    esac
    while IFS= read -r port; do
        [[ -n "${port}" ]] || continue
        total=$((total + 1))
        if [[ "${port}" == "${DS_UFW_STALE_PORT}" ]]; then
            hit=$((hit + 1))
        fi
    done < <(ds_ufw_rule_ports "${rule}")
    [[ "${total}" -gt 0 && "${hit}" -eq "${total}" ]]
}

# "ufw show added" without its header: one "ufw ..." rule per line. Fails when
# ufw cannot answer (not installed, no sudo). There is no "command -v ufw"
# check on purpose: ufw lives in /usr/sbin, which is not in a normal user's PATH
# on Debian although it is in sudo's secure_path, so such a check would report
# "no ufw" on a Pi that has one, and the rules would be reset away unsaved.
_dsy_ufw_added() {
    local out
    out="$(_dsy_sudo ufw show added 2>/dev/null)" || return 1
    grep '^ufw ' <<<"${out}" || true
}

# What a rule line needs to be run again: its arguments and its comment
# (printed as "<arguments>" then a tab and "<comment>")
_dsy_ufw_split() {
    local main="${1#ufw }" comment=""
    if [[ "${main}" == *" comment '"*"'" ]]; then
        comment="${main#* comment \'}"
        comment="${comment%\'}"
        main="${main%% comment \'*}"
    fi
    printf '%s\t%s' "${main}" "${comment}"
}

# Rules read by ds_ufw_snapshot
DS_UFW_BEFORE=()
DS_UFW_KEPT_RULES=()
# Rules ds_ufw_replay could not put back (reported with their fix as they fail)
DS_UFW_REPLAY_FAILED_RULES=()
# What ds_ufw_reconfigure left the firewall as: untouched | active | off
DS_UFW_RESULT=""
# shellcheck disable=SC2034  # read by setup.sh
_dsy_ufw_result() { DS_UFW_RESULT="$1"; }

# Where ds_ufw_replay keeps the rules ufw refused, for the next run to try again
# (one "ufw ..." rule per line, as "ufw show added" prints it)
ds_ufw_pending_file() { printf '%s/ufw-pending.txt' "$(_dsy_backup_dir)"; }

# The rules in the pending file that this library would keep. The file is plain
# text a person may edit, so only a line that is a "ufw ..." rule whose ports are
# all kept ports counts; a note, an ordinary rule or any other line is ignored.
# A line is only ever handed to ufw as arguments, never to a shell.
_dsy_ufw_pending_rules() {
    local content line
    content="$(cat -- "$(ds_ufw_pending_file)" 2>/dev/null)" || return 0
    while IFS= read -r line; do
        [[ "${line}" == "ufw "* ]] || continue
        [[ "$(ds_ufw_rule_verdict "${line}")" == "keep" ]] || continue
        printf '%s\n' "${line}"
    done <<<"${content}"
}

# Add the rules an earlier run could not put back to DS_UFW_KEPT_RULES, so that
# this run tries them again. The reset removed them from ufw, so "ufw show added"
# no longer lists them and only the pending file remembers. A rule ufw has again
# (put back by hand since) is not added a second time. They are not added to
# DS_UFW_BEFORE: this reset does not drop them.
_dsy_ufw_pending_merge() {
    local rule kept bare have
    while IFS= read -r rule; do
        [[ -n "${rule}" ]] || continue
        bare="${rule%% comment \'*}"
        have=0
        for kept in "${DS_UFW_KEPT_RULES[@]+"${DS_UFW_KEPT_RULES[@]}"}"; do
            if [[ "${kept%% comment \'*}" == "${bare}" ]]; then
                have=1
                break
            fi
        done
        if [[ "${have}" -eq 0 ]]; then
            DS_UFW_KEPT_RULES+=("${rule}")
            _dsh_info "An earlier run could not put back this firewall rule, so it is tried again: ${rule}"
        fi
    done < <(_dsy_ufw_pending_rules)
}

# After a replay: the rules ufw refused are saved for the next run, and with none
# left the file goes (what it held was put back, or is in the list again). A file
# that cannot be written is a problem: without it the next run does not know the
# rule was lost.
_dsy_ufw_pending_save() {
    local file
    file="$(ds_ufw_pending_file)"
    if [[ ${#DS_UFW_REPLAY_FAILED_RULES[@]} -eq 0 ]]; then
        if [[ -e "${file}" ]] && ! rm -f -- "${file}"; then
            _dsh_warn "Could not delete ${file}: setup will try its rules again on the next run"
        fi
        return 0
    fi
    if mkdir -p "${file%/*}" && chmod 700 "${file%/*}" && (umask 077; printf '%s\n' "${DS_UFW_REPLAY_FAILED_RULES[@]}" >"${file}"); then
        _dsh_warn "The firewall rules ufw refused are saved in ${file}: the next run of setup tries them again (delete a line there to give that rule up)"
    else
        _dsh_warn "Could not save the firewall rules that were not put back to ${file}, so the next run will not know about them"
        _dsy_problem "UFW: could not save the rules that were not put back to ${file}"
    fi
}

# Save the rules before they are reset: a copy of "ufw show added" and of the
# two rule files in ~/.deathstar-backups, and the list of rules to replay: the
# kept ones ufw lists, and any an earlier run could not put back
# (_dsy_ufw_pending_merge).
# Sets DS_UFW_BEFORE and DS_UFW_KEPT_RULES. Nothing is created: a Pi without a
# rule for one of the ports gets none.
# Returns 1, after saying why, when ufw cannot be asked for its rules (not
# installed, sudo refuses): an unreadable list is not an empty one, and a
# firewall whose rules were never seen must not be reset.
ds_ufw_snapshot() {
    local added rule verdict
    DS_UFW_BEFORE=()
    DS_UFW_KEPT_RULES=()
    if ! added="$(_dsy_ufw_added)"; then
        _dsh_err "Could not read the firewall rules ('sudo ufw show added' failed), so they cannot be saved"
        _dsh_fix "Run 'sudo ufw show added' to see why (is ufw installed, does sudo work?), then run setup.sh again"
        _dsy_problem "UFW: the rules could not be read, so the firewall was not reset"
        return 1
    fi
    if [[ -n "${added}" ]]; then
        if ! _dsy_ufw_backup "${added}" >/dev/null; then
            _dsh_warn "Could not copy the firewall rules to $(_dsy_backup_dir); whatever the reset drops is listed at the end"
            _dsy_problem "UFW: the rules could not be copied to $(_dsy_backup_dir)"
        fi
        while IFS= read -r rule; do
            [[ -n "${rule}" ]] || continue
            DS_UFW_BEFORE+=("${rule}")
            verdict="$(ds_ufw_rule_verdict "${rule}")"
            if [[ "${verdict}" == "keep" ]]; then
                DS_UFW_KEPT_RULES+=("${rule}")
            fi
        done <<<"${added}"
    fi
    _dsy_ufw_pending_merge
    return 0
}

# Copy the rules somewhere a human can find them. Prints the text file's path.
_dsy_ufw_backup() {
    local added="$1" dir stamp txt f
    dir="$(_dsy_backup_dir)"
    stamp="$(_dsy_stamp)"
    mkdir -p "${dir}" && chmod 700 "${dir}" || return 1
    txt="${dir}/ufw-added.${stamp}.txt"
    (umask 077; printf '%s\n' "${added}" >"${txt}") || return 1
    for f in user.rules user6.rules; do
        if _dsy_sudo test -f "$(_dsy_path "/etc/ufw/${f}")"; then
            (umask 077; _dsy_sudo cat "$(_dsy_path "/etc/ufw/${f}")" >"${dir}/ufw-${f}.${stamp}") || true
        fi
    done
    printf '%s' "${txt}"
}

# Put the kept rules back exactly as they were written (comment included), after
# the managed rules and before ufw is enabled. It runs between "ufw reset" and
# "ufw enable", and setup.sh has "set -e" on: one rule ufw refuses must not end
# the run there with the firewall off and the other rules never tried. So each
# failure is reported with the command that adds the rule, recorded as a
# problem and listed in DS_UFW_REPLAY_FAILED_RULES, and the rest are still
# tried. The refused rules are also saved in the pending file (ds_ufw_pending_file),
# because the reset has removed them from ufw and nothing else remembers them.
# Always returns 0.
ds_ufw_replay() {
    local rule parts main comment out
    local -a args=()
    DS_UFW_REPLAY_FAILED_RULES=()
    for rule in "${DS_UFW_KEPT_RULES[@]+"${DS_UFW_KEPT_RULES[@]}"}"; do
        parts="$(_dsy_ufw_split "${rule}")"
        main="${parts%%$'\t'*}"
        comment="${parts#*$'\t'}"
        read -r -a args <<<"${main}"
        if [[ -n "${comment}" ]]; then
            args+=(comment "${comment}")
        fi
        if out="$(_dsy_sudo ufw "${args[@]}" 2>&1)"; then
            _dsh_info "Kept the firewall rule: ${rule}"
        else
            DS_UFW_REPLAY_FAILED_RULES+=("${rule}")
            _dsh_warn "Could not put back the firewall rule: ${rule}${out:+ (${out##*$'\n'})}"
            _dsh_fix "Add it by hand: sudo ${rule}"
            _dsy_problem "UFW: could not put back the rule '${rule}'"
        fi
    done
    _dsy_ufw_pending_save
    return 0
}

# After the reset and the replay: say what is gone. The stale rule is reported
# as removed; everything else comes with the command that adds it back. A rule
# that setup recreated (the same rule, whatever its comment) is not gone. A kept
# rule that ufw refused in ds_ufw_replay is not listed again: the replay already
# said so, with the command that adds it, and it is not a range or a list.
# What a rule that reaches a kept port did to it depends on its action: an allow
# or limit opened the port, a deny or reject blocked it, and the way back follows.
ds_ufw_report_dropped() {
    local after rule bare_after="" line covered action verb
    if ! after="$(_dsy_ufw_added)"; then
        _dsh_warn "Could not read the firewall rules back, so what the reset dropped is not listed here"
        _dsh_fix "Compare 'sudo ufw show added' with the copy in $(_dsy_backup_dir)"
        return 0
    fi
    while IFS= read -r line; do
        bare_after+="${line%% comment \'*}"$'\n'
    done <<<"${after}"
    for rule in "${DS_UFW_BEFORE[@]+"${DS_UFW_BEFORE[@]}"}"; do
        if grep -qxF -- "${rule%% comment \'*}" <<<"${bare_after}"; then
            continue
        fi
        # shellcheck disable=SC2310  # the answer is the result
        if _dsy_ufw_replay_failed "${rule}"; then
            continue
        fi
        covered="$(ds_ufw_rule_covered_preserved "${rule}")"
        action="$(ds_ufw_rule_action "${rule}")"
        case "${action}" in
            allow|limit) verb="opened" ;;
            deny|reject) verb="blocked" ;;
            *) verb="covered" ;;
        esac
        if ds_ufw_rule_is_stale "${rule}"; then
            _dsh_info "Removed the firewall rule for port ${DS_UFW_STALE_PORT} (${rule#ufw }): ntopng listens on 127.0.0.1 only"
        elif [[ "$(ds_ufw_rule_verdict "${rule}")" == "mixed" ]] || _dsy_ufw_rule_mixes_stale_port "${rule}"; then
            _dsh_warn "The reset did not carry this firewall rule over: ${rule} (it names several ports or a range, so it cannot be replayed as written)${covered:+; it ${verb} ${covered}}"
            if [[ "${verb}" == "blocked" ]]; then
                _dsh_fix "Put back the ports you still want blocked one by one: sudo ufw ${action} <port>/tcp"
            else
                _dsh_fix "Add back the ports you still need one by one: sudo ufw allow <port>/tcp (not ${DS_UFW_STALE_PORT}: ntopng listens on 127.0.0.1 only)"
            fi
        elif [[ -n "${covered}" ]]; then
            # a range that reaches a preserved port: kept ports must be named in the rule, a range
            # may open far more than the ones this repo knows, so it is reported by name instead
            _dsh_warn "The reset did not carry this firewall rule over: ${rule} (a range is not replayed as written); it ${verb} ${covered}"
            if [[ "${verb}" == "blocked" ]]; then
                _dsh_fix "Put it back as it was (sudo ${rule}) or block only what you need: sudo ufw ${action} <port>/tcp"
            else
                _dsh_fix "Put it back as it was (sudo ${rule}) or open only what you need: sudo ufw allow <port>/tcp"
            fi
        else
            _dsh_warn "The reset did not carry this firewall rule over: ${rule}"
            _dsh_fix "Add it back if you still need it: sudo ${rule}"
        fi
    done
    return 0
}

# True when ds_ufw_replay tried to put this rule back and ufw refused
_dsy_ufw_replay_failed() {
    local failed
    for failed in "${DS_UFW_REPLAY_FAILED_RULES[@]+"${DS_UFW_REPLAY_FAILED_RULES[@]}"}"; do
        if [[ "${failed}" == "$1" ]]; then
            return 0
        fi
    done
    return 1
}

# True for an inbound allow rule that opens the stale port without being a rule
# for it alone: it names it next to other ports (3000,9050), or reaches it through
# a range (3000:3010). ds_ufw_rule_is_stale is the rule for the port alone.
_dsy_ufw_rule_mixes_stale_port() {
    local action
    _dsy_ufw_rule_inbound "$1" || return 1
    action="$(ds_ufw_rule_action "$1")"
    [[ "${action}" == "allow" || "${action}" == "limit" ]] || return 1
    ! ds_ufw_rule_is_stale "$1" || return 1
    ds_ufw_rule_covers "$1" "${DS_UFW_STALE_PORT}"
}

# True when "ufw status" says the firewall is on. The answer is compared as text,
# not piped into grep -q: with pipefail, grep closing the pipe early can make a
# true answer look like a failure.
_dsy_ufw_active() {
    local out
    out="$(_dsy_sudo ufw status 2>/dev/null)" || return 1
    [[ "${out}" == *"Status: active"* ]]
}

# What a firewall that is switched on must allow, or it cuts the Pi off: SSH and
# DNS. _dsy_ufw_step lists the ones that could not be added.
DS_UFW_MISSING_ESSENTIAL=()

# One ufw command of the reconfiguration. $1 is "must" when the firewall cannot
# be switched on without the rule (SSH, DNS) and "may" otherwise, $2 says what
# the command does ("allow SSH (22/tcp)"), the rest is the ufw command. A failure
# is reported with the command that does it and recorded as a problem. Returns 0
# either way, so nothing here ends a caller that runs under "set -e".
_dsy_ufw_step() {
    local need="$1" what="$2" out
    shift 2
    if out="$(_dsy_sudo ufw "$@" 2>&1)"; then
        _dsh_info "Firewall: ${what}"
        return 0
    fi
    _dsh_warn "Could not ${what}${out:+ (${out##*$'\n'})}"
    _dsh_fix "sudo ufw $*"
    _dsy_problem "UFW: could not ${what}"
    if [[ "${need}" == "must" ]]; then
        DS_UFW_MISSING_ESSENTIAL+=("${what}")
    fi
    return 0
}

#-------------------------------------------------------------------------------
# Function: ds_ufw_reconfigure [--grafana-port <port>] [--tailscale]
# setup.sh: the whole firewall step. It saves the rules (ds_ufw_snapshot), resets
# ufw, adds the rules setup manages (SSH 22/tcp, Pi-hole's web interface 80/tcp,
# DNS 53, Grafana, Tailscale), puts the kept rules back (ds_ufw_replay), enables
# ufw and lists what the reset dropped (ds_ufw_report_dropped).
#
# It is written for "set -e", which setup.sh runs under, and for ufw failing.
# "ufw --force reset" also switches the firewall OFF, so an abort anywhere
# between the reset and "ufw enable" used to leave the Pi with no firewall and
# the remaining rules never tried. Nothing in here ends the caller: each ufw
# command is checked by hand, a failure is reported with the command that does
# it and recorded in DS_SYS_PROBLEMS, and the rest still runs. The function
# always returns 0; DS_UFW_RESULT says what happened:
#   untouched  ufw was left as it was: its rules could not be read (a list that
#              cannot be read is not an empty one, so nothing is reset blind),
#              or the reset itself was refused and the firewall is still on
#   active     the new rules are in and ufw is on
#   off        ufw is not on: the reset was refused while it was off, enable
#              failed, or enable was held back (next paragraph)
#
# "ufw --force enable" is the last step and always runs, with one exception: SSH
# (22/tcp) or DNS (53) could not be allowed. A deny-by-default firewall without
# them cuts off the only way into a headless Pi and every DNS client in the
# house, which is worse than a firewall that stays off while the exact commands
# to finish the job are printed.
#-------------------------------------------------------------------------------
ds_ufw_reconfigure() {
    local grafana_port="" tailscale=0 reset_out enable_out what missing="" enabled=0 problems_before failed
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --grafana-port)
                if [[ $# -ge 2 ]]; then
                    grafana_port="$2"
                    shift
                fi
                ;;
            --tailscale) tailscale=1 ;;
            *) ;;
        esac
        shift
    done
    _dsy_ufw_result untouched
    DS_UFW_MISSING_ESSENTIAL=()
    DS_UFW_REPLAY_FAILED_RULES=()
    problems_before=${#DS_SYS_PROBLEMS[@]}

    # shellcheck disable=SC2310  # ds_ufw_snapshot says why; a failure ends this step, not the caller
    if ! ds_ufw_snapshot; then
        return 0
    fi

    if ! _dsy_sudo systemctl enable ufw >/dev/null 2>&1; then
        _dsh_warn "Could not enable the ufw service, so the firewall may not come back after a reboot"
        _dsh_fix "sudo systemctl enable ufw"
        _dsy_problem "UFW: 'sudo systemctl enable ufw' failed"
    fi

    if ! reset_out="$(_dsy_sudo ufw --force reset 2>&1)"; then
        _dsh_err "'ufw --force reset' failed${reset_out:+ (${reset_out##*$'\n'})}, so the firewall rules were not replaced"
        _dsh_fix "Run it by hand to see why: sudo ufw --force reset"
        _dsy_problem "UFW: the reset failed"
        # shellcheck disable=SC2310  # the answer is the result; failing to read it counts as off
        if ! _dsy_ufw_active; then
            _dsy_ufw_result off
        fi
        return 0
    fi

    _dsy_ufw_step may "set the default for incoming traffic to deny" --force default deny incoming
    _dsy_ufw_step may "set the default for outgoing traffic to allow" --force default allow outgoing
    _dsy_ufw_step must "allow SSH (22/tcp)" allow 22/tcp
    _dsy_ufw_step may "allow the Pi-hole web interface (80/tcp)" allow 80/tcp
    _dsy_ufw_step must "allow DNS (53)" allow 53
    if [[ -n "${grafana_port}" ]]; then
        _dsy_ufw_step may "allow Grafana (${grafana_port}/tcp)" allow "${grafana_port}/tcp"
    fi
    # The rules for the Bridge, Tor and the Fing agent, exactly as they were
    ds_ufw_replay
    # The reset removed the Tailscale rules too
    if [[ "${tailscale}" -eq 1 ]]; then
        _dsy_ufw_step may "allow the tailnet (traffic in on tailscale0)" allow in on tailscale0
        _dsy_ufw_step may "allow Tailscale's own port (41641/udp)" allow 41641/udp
    fi

    if [[ ${#DS_UFW_MISSING_ESSENTIAL[@]} -gt 0 ]]; then
        for what in "${DS_UFW_MISSING_ESSENTIAL[@]}"; do
            missing+="${missing:+, }${what}"
        done
        _dsh_err "The firewall was NOT switched on: ufw could not ${missing}, and a firewall without them would cut off SSH and DNS"
        _dsh_fix "Run the failed commands above, then: sudo ufw --force enable"
        _dsy_problem "UFW: not switched on, could not ${missing}"
    elif enable_out="$(_dsy_sudo ufw --force enable <<<"y" 2>&1)"; then
        enabled=1
    else
        _dsh_err "'ufw --force enable' failed${enable_out:+ (${enable_out##*$'\n'})}: the firewall is OFF"
        _dsh_fix "sudo ufw --force enable"
        _dsy_problem "UFW: the firewall could not be switched on"
    fi

    ds_ufw_report_dropped

    # shellcheck disable=SC2310  # the answer is the result
    if _dsy_ufw_active; then
        _dsy_ufw_result active
        _dsh_ok "The firewall is active"
        failed=$((${#DS_SYS_PROBLEMS[@]} - problems_before))
        if [[ "${failed}" -gt 0 ]]; then
            _dsh_warn "${failed} firewall step(s) above failed; the command that does each one is printed with it"
        fi
    else
        _dsy_ufw_result off
        if [[ "${enabled}" -eq 1 ]]; then
            _dsh_err "'ufw --force enable' ran, but 'sudo ufw status' does not say the firewall is active"
            _dsh_fix "sudo ufw status verbose"
        fi
    fi
    return 0
}

#-------------------------------------------------------------------------------
# Function: ds_ufw_remove_stale
# update.sh: delete the allow rules for the stale port (v4 and v6 go together:
# "ufw delete" removes both), after saving the rules. Rules that only mention
# the stale port among others, or reach it through a range, are left alone,
# reported and recorded as a problem: deleting them would close more than the
# stale port, and the port stays open through them, so update must not report
# success. Safe to repeat.
#-------------------------------------------------------------------------------
ds_ufw_remove_stale() {
    local added rule parts main backup="" removed=0
    local -a stale=() args=()
    added="$(_dsy_ufw_added)" || return 0
    [[ -n "${added}" ]] || return 0

    while IFS= read -r rule; do
        [[ -n "${rule}" ]] || continue
        if ds_ufw_rule_is_stale "${rule}"; then
            stale+=("${rule}")
        elif _dsy_ufw_rule_mixes_stale_port "${rule}"; then
            if _dsy_ufw_rule_names "${rule}" "${DS_UFW_STALE_PORT}"; then
                _dsh_warn "Firewall rule mixes port ${DS_UFW_STALE_PORT} with others, so it was left alone: ${rule}"
                _dsh_fix "ntopng listens on 127.0.0.1 only - take port ${DS_UFW_STALE_PORT} out of that rule by hand"
                _dsy_problem "UFW: port ${DS_UFW_STALE_PORT} is still open in a list with other ports: ${rule}"
            else
                _dsh_warn "Firewall rule opens port ${DS_UFW_STALE_PORT} as part of a range, so it was left alone: ${rule}"
                _dsh_fix "ntopng listens on 127.0.0.1 only - narrow that range by hand so it no longer includes port ${DS_UFW_STALE_PORT}"
                _dsy_problem "UFW: port ${DS_UFW_STALE_PORT} is still open through a range: ${rule}"
            fi
        fi
    done <<<"${added}"

    if [[ ${#stale[@]} -eq 0 ]]; then
        return 0
    fi

    backup="$(_dsy_ufw_backup "${added}")" || backup=""
    for rule in "${stale[@]}"; do
        parts="$(_dsy_ufw_split "${rule}")"
        main="${parts%%$'\t'*}"
        read -r -a args <<<"${main}"
        if _dsy_sudo ufw --force delete "${args[@]}" >/dev/null 2>&1; then
            removed=$((removed + 1))
            _dsh_ok "Removed the stale firewall rule: ${rule} (ntopng listens on 127.0.0.1 only${backup:+; rules saved in ${backup}})"
        else
            _dsh_warn "Could not remove the firewall rule: ${rule}"
            _dsh_fix "sudo ufw --force delete ${main}"
            _dsy_problem "UFW: could not remove the stale rule '${rule}'"
        fi
    done

    # Both address families must be gone
    added="$(_dsy_ufw_added)" || added=""
    while IFS= read -r rule; do
        [[ -n "${rule}" ]] || continue
        if ds_ufw_rule_is_stale "${rule}"; then
            _dsy_problem "UFW: a rule for port ${DS_UFW_STALE_PORT} is still there: ${rule}"
        fi
    done <<<"${added}"
    return 0
}

#===============================================================================
# Suricata upkeep: rule updates and log rotation
#===============================================================================
# Cron lines that already take care of it, whoever wrote them (the user's
# crontab, /etc/crontab, /etc/cron.*). A match means the user has their own
# setup and it wins.
DS_SURICATA_RULES_PATTERN='suricata-update'
DS_SURICATA_ROTATE_PATTERN='rotate[-_.a-z]*suricata|suricata[-_.a-z]*rotat|reopen-log-files|eve\.json.*(rotat|gzip|truncate)|(rotat|gzip|truncate).*eve\.json'

# The user's crontab as ds_sys_suricata_upkeep read it
DSY_CRONTAB_TEXT=""

# Print the user's crontab (nothing when there is none). Fails when it cannot
# be read for any other reason (cron not allowed for the user, a spool that
# cannot be read): such a crontab is not empty, and "crontab -" would replace
# it with only the lines written here.
_dsy_crontab_read() {
    local text err errfile rc=0
    errfile="$(mktemp)" || return 1
    text="$(crontab -l 2>"${errfile}")" || rc=$?
    err="$(<"${errfile}")"
    rm -f "${errfile}"
    if [[ "${rc}" -eq 0 ]]; then
        printf '%s' "${text}"
        return 0
    fi
    [[ "${err,,}" == *"no crontab for"* ]]
}

# The non-comment lines of the user's crontab
_dsy_crontab_lines() {
    grep -Ev '^[[:space:]]*(#|$)' <<<"${DSY_CRONTAB_TEXT}" || true
}

# The non-comment lines of a script
_dsy_code_lines() {
    grep -Ev '^[[:space:]]*(#|$)' "$1" || true
}

# The existing .sh files the user's crontab runs, one per line: every word that
# is an absolute, ~/ or $HOME/ path, or a ./name after a "cd <dir>" on the
# same line. (The live Pi keeps its Suricata jobs as scripts in ~/netscan, and
# the cron line itself says nothing about suricata.)
_dsy_cron_scripts() {
    local line tok prev path cwd
    local -a toks=()
    while IFS= read -r line; do
        cwd=""
        prev=""
        read -r -a toks <<<"${line}"
        for tok in "${toks[@]}"; do
            tok="${tok//\'/}"
            tok="${tok//\"/}"
            tok="${tok//;/}"
            path=""
            case "${tok}" in
                \~/*)         path="${HOME}/${tok#\~/}" ;;
                '$HOME/'*)    path="${HOME}/${tok#\$HOME/}" ;;
                '${HOME}/'*)  path="${HOME}/${tok#\$\{HOME\}/}" ;;
                /*)           path="${tok}" ;;
                ./*)          if [[ -n "${cwd}" ]]; then path="${cwd}/${tok#./}"; fi ;;
                *)            ;;
            esac
            if [[ "${prev}" == "cd" && -n "${path}" ]]; then
                cwd="${path}"
            elif [[ "${path}" == *.sh && -f "${path}" ]]; then
                printf '%s\n' "${path}"
            fi
            prev="${tok}"
        done
    done < <(_dsy_crontab_lines)
}

# True when a cron job, a script a cron job runs, a /etc/cron.* script or a
# logrotate rule matches
_dsy_scheduled() {
    local pattern="$1" lines etc script code
    lines="$(_dsy_crontab_lines)"
    if grep -Eq "${pattern}" <<<"${lines}"; then
        return 0
    fi
    while IFS= read -r script; do
        [[ -n "${script}" ]] || continue
        code="$(_dsy_code_lines "${script}")"
        if grep -Eq "${pattern}" <<<"${code}"; then
            return 0
        fi
    done < <(_dsy_cron_scripts)
    etc="$(_dsy_path /etc)"
    grep -Erqs "^[^#]*(${pattern})" "${etc}/crontab" "${etc}/cron.d" "${etc}/cron.daily" "${etc}/cron.hourly" 2>/dev/null && return 0
    if [[ "${pattern}" == "${DS_SURICATA_ROTATE_PATTERN}" ]]; then
        grep -Erqs '^[^#]*(eve\.json|suricata/log)' "${etc}/logrotate.d" 2>/dev/null && return 0
    fi
    return 1
}

# True when the base file or the override defines a suricata service. The indentation of the services
# is whatever the file uses (two spaces, four, a tab-free odd width): the first line under the
# top-level "services:" sets it, and a key of that width named suricata (quoted or not) is the service.
_dsy_suricata_defined() {
    local dir file
    dir="$(ds_monitoring_dir)"
    for file in "${dir}/docker-compose.yml" "${dir}/docker-compose.override.yml"; do
        [[ -f "${file}" ]] || continue
        if awk '
            /^[[:space:]]*(#.*)?$/ { next }
            /^services:[[:space:]]*(#.*)?$/ { in_services = 1; width = 0; next }
            in_services {
                match($0, /^[[:space:]]*/)
                if (RLENGTH == 0) { in_services = 0; next }
                if (width == 0) width = RLENGTH
                if (RLENGTH == width && $0 ~ /^[[:space:]]*["\047]?suricata["\047]?[[:space:]]*:/) { found = 1; exit }
            }
            END { exit(found ? 0 : 1) }
        ' "${file}"; then
            return 0
        fi
    done
    return 1
}

_dsy_assets_dir() { printf '%s' "${DS_STACK_ASSETS_DIR:-${DSY_DEFAULT_ASSETS_DIR}}"; }

# True when this install has Suricata: the monitoring directory has a compose file that defines it.
# update.sh asks before and after the monitoring update, which is what adds Suricata to an install
# from before it was part of the stack.
ds_sys_suricata_present() {
    [[ -f "$(ds_monitoring_dir)/docker-compose.yml" ]] && _dsy_suricata_defined
}

# The rotation script the user's crontab runs: the first script of the crontab
# whose code (or whose cron line) is a Suricata log rotation
_dsy_rotation_script_from_cron() {
    local script code
    while IFS= read -r script; do
        [[ -n "${script}" ]] || continue
        code="$(_dsy_code_lines "${script}")"
        if grep -Eq "${DS_SURICATA_ROTATE_PATTERN}" <<<"${code}" || _dsy_cron_line_for_script_is_rotation "${script}"; then
            printf '%s' "${script}"
            return 0
        fi
    done < <(_dsy_cron_scripts)
    return 1
}

# True when a crontab line that names this script is itself a rotation job
# (the script's own name says so, e.g. rotate-suricata.sh)
_dsy_cron_line_for_script_is_rotation() {
    local lines
    lines="$(_dsy_crontab_lines)"
    grep -F -- "${1##*/}" <<<"${lines}" | grep -Eq "${DS_SURICATA_ROTATE_PATTERN}"
}

# True when the user's crontab holds a rotation job written straight into the
# crontab (no script to patch) that leaves stats.log out
_dsy_inline_rotation_misses_stats() {
    local lines
    lines="$(_dsy_crontab_lines | grep -E "${DS_SURICATA_ROTATE_PATTERN}" || true)"
    [[ -n "${lines}" ]] && ! grep -q 'stats\.log' <<<"${lines}"
}

#-------------------------------------------------------------------------------
# Adds stats.log after every whole-word suricata.log that sits in a list of
# Suricata's logs (eve.json or fast.log on the same or a neighbouring line),
# keeping the path prefix and the quoting of the item. Exit 3: nothing changed.
#-------------------------------------------------------------------------------
_dsy_stats_awk_program() {
    cat <<'AWK'
function find_word(s, w,    off, i, b, a, rest) {
    off = 0
    rest = s
    while ((i = index(rest, w)) > 0) {
        b = (off + i > 1) ? substr(s, off + i - 1, 1) : ""
        a = substr(s, off + i + length(w), 1)
        if ((b == "" || b ~ /[[:space:]"'=(\/]/) && (a == "" || a ~ /[[:space:]"';)\\,]/)) return off + i
        off += i
        rest = substr(s, off + 1)
    }
    return 0
}
function is_comment(s) { return s ~ /^[[:space:]]*#/ }
function near(n,    k) {
    for (k = n - 2; k <= n + 2; k++) {
        if (k < 1 || k > NR || is_comment(line[k])) continue
        if (find_word(line[k], "eve.json") || find_word(line[k], "fast.log")) return 1
    }
    return 0
}
function continued(n,    k) {
    for (k = n - 1; k >= 1; k--) {
        if (line[k] ~ /^[[:space:]]*$/ || is_comment(line[k])) continue
        return line[k] ~ /\\[[:space:]]*$/
    }
    return 0
}
function list_line(s) {
    if (s ~ /(^|[[:space:];(&|{"'])for[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]+in[[:space:]]/) return 1
    return s ~ /(^|[[:space:]])[A-Za-z_][A-Za-z0-9_]*\+?=/
}
function insert_after(s, p,    ts, pfx, qb, qa) {
    ts = p
    while (ts > 1 && substr(s, ts - 1, 1) !~ /[[:space:]"'=(]/) ts--
    pfx = substr(s, ts, p - ts)
    qb = (ts > 1) ? substr(s, ts - 1, 1) : ""
    qa = substr(s, p + 12, 1)
    if ((qb == "\"" || qb == "'") && qa == qb)
        return substr(s, 1, p + 12) " " qb pfx "stats.log" qb substr(s, p + 13)
    return substr(s, 1, p + 11) " " pfx "stats.log" substr(s, p + 12)
}
{ line[NR] = $0 }
END {
    solo = "^[[:space:]]*[\"']?([^[:space:]\"'=()]*/)?suricata\\.log[\"']?[[:space:]]*"
    for (n = 1; n <= NR; n++) {
        l = line[n]
        p = is_comment(l) ? 0 : find_word(l, "suricata.log")
        if (p == 0 || find_word(l, "stats.log") || !near(n)) { print l; continue }
        if (l ~ (solo "\\\\?[[:space:]]*$")) {
            # one name on a line (array element, continued list, heredoc): a line of its own
            changed++
            if (l !~ /\\[[:space:]]*$/ && continued(n)) {
                # last item of a backslash-continued list: the new one goes first, still continued
                nl = l
                sub(/suricata\.log/, "stats.log", nl)
                sub(/[[:space:]]+$/, "", nl)
                print nl " \\"
                print l
            } else {
                print l
                sub(/suricata\.log/, "stats.log", l)
                print l
            }
        } else if (list_line(l) || continued(n) || l ~ (solo "\\)[[:space:]]*$")) {
            # a name inside a list: stats.log goes right after it
            changed++
            print insert_after(l, p)
        } else if (l ~ /^[[:space:]]*(mv|cp|gzip|gunzip|truncate|rm|ln)[[:space:]]/) {
            # one command per log: repeat it for stats.log
            changed++
            print l
            gsub(/suricata\.log/, "stats.log", l)
            print l
        } else {
            print l
        }
    }
    if (!changed) exit 3
}
AWK
}

#-------------------------------------------------------------------------------
# Function: ds_sys_suricata_fix_rotation <script>
# A working rotation script of the user's (the live Pi keeps one in ~/netscan)
# that does not list stats.log lets that file grow without limit. Add it next
# to suricata.log wherever Suricata's logs are listed - in one line
# (for f in a b c; LOGS="a b c"; LOGS=(a b c)) or one name per line - keeping a
# backup, and undoing the change if bash -n rejects the result. A list of any
# other shape is reported and left alone.
# Returns 0 when nothing needed changing or it was changed, 1 when it was left.
#-------------------------------------------------------------------------------
ds_sys_suricata_fix_rotation() {
    local script="$1" backup tmp code prog first
    [[ -f "${script}" ]] || return 0
    _dsy_refresh_shipped_rotation "${script}"
    code="$(_dsy_code_lines "${script}")"
    if grep -q 'stats\.log' <<<"${code}"; then
        return 0
    fi
    if ! grep -q 'eve\.json' <<<"${code}" || ! grep -q 'suricata\.log' <<<"${code}"; then
        _dsh_info "Your rotation script ${script} does not name Suricata's logs the usual way - left alone"
        return 0
    fi
    first="$(head -n 1 "${script}")"
    if [[ "${first}" == '#!'* ]] && ! grep -Eq '^#![[:space:]]*(/[^[:space:]]*/)?(env[[:space:]]+(-S[[:space:]]+)?)?(ba|da|z|k)?sh([[:space:]]|$)' <<<"${first}"; then
        _dsh_warn "Your rotation script ${script} does not rotate stats.log, and it is not a shell script, so it was left alone"
        _dsh_fix "Add stats.log to its list of logs: left unrotated it can grow to gigabytes"
        return 1
    fi

    prog="$(_dsy_stats_awk_program)"
    tmp="$(mktemp)"
    if ! awk "${prog}" "${script}" >"${tmp}"; then
        rm -f "${tmp}"
        _dsh_warn "Your rotation script ${script} does not rotate stats.log, and its list of logs has a shape that is not recognised, so it was left alone"
        _dsh_fix "Add stats.log next to suricata.log in that script (left unrotated it can grow to gigabytes)"
        return 1
    fi
    if ! bash -n "${tmp}" 2>/dev/null; then
        rm -f "${tmp}"
        _dsh_warn "Adding stats.log to ${script} would break it (bash -n failed), so it was left alone"
        _dsh_fix "Add stats.log next to suricata.log in that script by hand"
        return 1
    fi
    backup="${script}.bak.$(_dsy_stamp)"
    if ! cp -p "${script}" "${backup}"; then
        rm -f "${tmp}"
        _dsh_warn "Could not back up ${script}, so it was left alone"
        return 1
    fi
    if ! _dsy_overwrite "${tmp}" "${script}"; then
        rm -f "${tmp}"
        # A write that dies part-way leaves a cut-off script that cron would
        # run at its next scheduled time, so it is put back from the backup
        if cmp -s "${backup}" "${script}"; then
            rm -f "${backup}"
            _dsh_warn "Could not write ${script} (is it read-only?), so it was left as it was"
        elif cp -p "${backup}" "${script}"; then
            rm -f "${backup}"
            _dsh_warn "Writing ${script} failed part-way; the original is back in place"
        else
            _dsh_warn "Writing ${script} failed part-way and the original could not be put back"
            _dsh_fix "cp -p ${backup} ${script}"
        fi
        _dsh_fix "Add stats.log next to suricata.log in that script by hand"
        return 1
    fi
    rm -f "${tmp}"
    _dsh_ok "Added stats.log to the logs ${script} rotates (it was missing; the old script is ${backup})"
    return 0
}

# Replace the contents of <dst> with <src> in place, so its mode and owner stay
_dsy_overwrite() {
    cat "$1" >"$2"
}

# The two cron entries this repo installs when the user has none
_dsy_suricata_cron_rules() {
    local dir="$1"
    printf '%s\n' "# deathstar-pi-hole-setup: Suricata rule update and reload (lib/system_hardening.sh)"
    printf '%s\n' "0 4 * * * cd '${dir}' && docker compose exec -T suricata suricata-update --fail --quiet && docker compose exec -T suricata suricatasc -c reload-rules >/dev/null"
}

_dsy_suricata_cron_rotation() {
    local dir="$1"
    printf '%s\n' "# deathstar-pi-hole-setup: Suricata log rotation (lib/system_hardening.sh)"
    printf '%s\n' "30 */6 * * * '${dir}/suricata/rotate-suricata-logs.sh' >/dev/null"
}

# Prints the crontab with setup's earlier daily rotation job moved to every 6 hours: only the
# marker followed by the exact line setup wrote, so a line changed by hand is left alone.
# Fails when there is none.
_dsy_suricata_move_daily_rotation() {
    local dir="$1" entry marker job old i found=1
    local -a lines=()
    entry="$(_dsy_suricata_cron_rotation "${dir}")"
    marker="${entry%%$'\n'*}"
    job="${entry#*$'\n'}"
    old="30 4 * * * '${dir}/suricata/rotate-suricata-logs.sh' >/dev/null"
    mapfile -t lines <<<"${DSY_CRONTAB_TEXT}"
    for ((i = 1; i < ${#lines[@]}; i++)); do
        if [[ "${lines[i - 1]}" == "${marker}" && "${lines[i]}" == "${old}" ]]; then
            lines[i]="${job}"
            found=0
        fi
    done
    [[ "${found}" -eq 0 ]] || return 1
    printf '%s\n' "${lines[@]}"
}

# SHA-256 of rotation scripts this repo shipped before. A copy that is byte for byte one of them was never edited,
# so the current script replaces it (after a backup); any other copy is the owner's and is kept.
DS_ROTATION_SUPERSEDED=(
    "cb1759724e48dfba8a6bb427b48edc05a018aae3ad6909ea5b3cb961889e8dd1" # exited 0 after a failed rename
    "383328a4aa9ab82d56982450c9a79874a5815f31519f80ab35868fe7dff9fca8" # daily, kept 7 archives
)

_dsy_refresh_shipped_rotation() {
    local script="$1" src sum backup
    src="$(_dsy_assets_dir)/suricata/rotate-suricata-logs.sh"
    [[ -f "${script}" && -f "${src}" ]] || return 0
    sum="$(sha256sum "${script}" 2>/dev/null)" || return 0
    [[ " ${DS_ROTATION_SUPERSEDED[*]} " == *" ${sum%% *} "* ]] || return 0
    bash -n "${src}" || return 0
    backup="${script}.bak.$(_dsy_stamp)"
    if ! cp -p "${script}" "${backup}"; then
        _dsh_warn "Could not back up ${script}, so the older shipped version was left in place"
        return 0
    fi
    if _dsy_overwrite "${src}" "${script}" && cmp -s "${src}" "${script}"; then
        _dsh_ok "Updated ${script}, an unedited earlier version of the shipped script (before: ${backup})"
    else
        cp -p "${backup}" "${script}" || true
        _dsh_warn "Could not update ${script}; the earlier version is back in place (copy: ${backup})"
    fi
}

# Install the shipped rotation script next to the Suricata data when it is
# missing. A copy that differs is the user's and is kept - but cron runs it
# directly (not through a shell), so it has to be executable: a job that points at a
# script without the executable bit fails every night without a word. Returns 1
# when the script cannot be used, so no job is added for it. ds_sys_suricata_upkeep
# then adds stats.log to a script that leaves it out (a copy this repo shipped
# before it rotated that log, or the user's own).
_dsy_install_rotation_script() {
    local src dst
    src="$(_dsy_assets_dir)/suricata/rotate-suricata-logs.sh"
    dst="$(ds_monitoring_dir)/suricata/rotate-suricata-logs.sh"
    if [[ ! -f "${src}" ]]; then
        _dsh_err "Missing ${src}"
        return 1
    fi
    if [[ -e "${dst}" ]]; then
        if [[ ! -f "${dst}" ]]; then
            _dsh_warn "${dst} exists but is not a file, so no Suricata log rotation job was added"
            _dsh_fix "Move it away, then re-run ./update.sh"
            return 1
        fi
        _dsy_refresh_shipped_rotation "${dst}"
        if ! cmp -s "${src}" "${dst}"; then
            _dsh_info "Kept your existing ${dst} (it differs from the copy in ${src}); the job runs it every 6 hours, so it should keep 28 archives for a week"
        fi
        if [[ ! -x "${dst}" ]]; then
            if ! chmod u+x "${dst}"; then
                _dsh_warn "${dst} is not executable and could not be made executable, so no Suricata log rotation job was added (cron would fail every night)"
                _dsh_fix "chmod +x '${dst}'   (then re-run ./update.sh)"
                return 1
            fi
            _dsh_ok "Made ${dst} executable (the cron job runs it directly)"
        fi
        return 0
    fi
    mkdir -p "$(dirname "${dst}")" || return 1
    install -m 755 "${src}" "${dst}" || return 1
    _dsh_ok "Installed ${dst}"
}

#-------------------------------------------------------------------------------
# Function: ds_sys_suricata_upkeep
# Install the two cron jobs that keep Suricata healthy, only when missing:
#   04:00  suricata-update, then reload the rules
#   */6 h  rotate eve.json, fast.log, suricata.log and stats.log (at :30)
# A job the user already has - in any form that matches - wins, nothing is
# duplicated, and a user's rotation script that forgets stats.log gets it added.
# Setup's own earlier daily rotation job is moved to every 6 hours.
# Returns 0, or 1 when something needs attention (it is in DS_SYS_PROBLEMS).
#-------------------------------------------------------------------------------
ds_sys_suricata_upkeep() {
    local dir existing original moved="" script backup new="" rc=0
    dir="$(ds_monitoring_dir)"
    if ! ds_sys_suricata_present; then
        _dsh_info "Suricata is not part of this install - no cron jobs for it"
        return 0
    fi
    if ! command -v crontab >/dev/null 2>&1; then
        _dsh_warn "cron is not installed, so Suricata's rules and logs cannot be kept up by cron jobs"
        _dsh_fix "sudo apt install cron   (then re-run ./update.sh)"
        _dsy_problem "Suricata upkeep: the crontab command is missing (sudo apt install cron)"
        return 1
    fi
    if [[ "${dir}" == *%* ]]; then
        _dsh_warn "${dir} contains a '%', which cron cannot take in a command - add the Suricata cron jobs by hand"
        _dsy_problem "Suricata upkeep: the path contains a '%'"
        return 1
    fi
    # An unreadable crontab is not an empty one: writing ours over it would
    # delete the user's jobs, and without it nothing can be checked for a duplicate
    if ! DSY_CRONTAB_TEXT="$(_dsy_crontab_read)"; then
        DSY_CRONTAB_TEXT=""
        _dsh_warn "Could not read your crontab (crontab -l failed), so it was left alone and the Suricata jobs were not checked"
        _dsh_fix "Look at what 'crontab -l' says, then re-run ./update.sh (or add the Suricata jobs yourself with 'crontab -e')"
        _dsy_problem "Suricata upkeep: could not read the crontab, so nothing was changed"
        return 1
    fi
    original="${DSY_CRONTAB_TEXT}"

    # Setup's earlier job ran daily. It moves to every 6 hours only with the shipped script, which keeps
    # 28 archives: an edited one may keep 7, less than two days at that pace
    if moved="$(_dsy_suricata_move_daily_rotation "${dir}")"; then
        script="${dir}/suricata/rotate-suricata-logs.sh"
        _dsy_refresh_shipped_rotation "${script}"
        if cmp -s "$(_dsy_assets_dir)/suricata/rotate-suricata-logs.sh" "${script}"; then
            DSY_CRONTAB_TEXT="${moved}"
        else
            moved=""
            _dsh_info "Your ${script} differs from the shipped one, so its job stays daily at 04:30. For every 6 hours, have it keep 28 archives and set the job to '30 */6 * * *' (crontab -e)"
        fi
    fi

    if _dsy_scheduled "${DS_SURICATA_RULES_PATTERN}"; then
        _dsh_ok "Suricata's rules are updated by a cron job that already exists"
    else
        new+="$(_dsy_suricata_cron_rules "${dir}")"$'\n'
    fi

    if _dsy_scheduled "${DS_SURICATA_ROTATE_PATTERN}"; then
        _dsh_ok "Suricata's logs are rotated by a job that already exists"
        if script="$(_dsy_rotation_script_from_cron)"; then
            if ! ds_sys_suricata_fix_rotation "${script}"; then
                rc=1
                _dsy_problem "Suricata upkeep: ${script} does not rotate stats.log"
            fi
        elif _dsy_inline_rotation_misses_stats; then
            _dsh_info "Your Suricata rotation cron job does not name stats.log - add it (an unrotated stats.log can grow to gigabytes)"
        fi
    else
        if _dsy_install_rotation_script; then
            new+="$(_dsy_suricata_cron_rotation "${dir}")"$'\n'
            # The job is added below, after the script is right: a copy that was already there is
            # not necessarily one that rotates stats.log
            script="${dir}/suricata/rotate-suricata-logs.sh"
            if ! ds_sys_suricata_fix_rotation "${script}"; then
                rc=1
                _dsy_problem "Suricata upkeep: ${script} does not rotate stats.log"
            fi
        else
            rc=1
            _dsy_problem "Suricata upkeep: could not install the rotation script"
        fi
    fi

    if [[ -n "${new}" || -n "${moved}" ]]; then
        existing="${DSY_CRONTAB_TEXT}"
        backup="$(_dsy_backup_dir)/crontab.$(_dsy_stamp)"
        if mkdir -p "$(_dsy_backup_dir)" && (umask 077; printf '%s\n' "${original}" >"${backup}") && \
           { [[ -z "${existing}" ]] && printf '%s' "${new}" || printf '%s\n%s' "${existing}" "${new}"; } | crontab - ; then
            if [[ -n "${moved}" ]]; then
                _dsh_ok "Moved setup's Suricata log rotation job to every 6 hours (crontab saved as ${backup})"
            fi
            if [[ -n "${new}" ]]; then
                _dsh_ok "Installed the Suricata cron job(s) (crontab saved as ${backup}): ${new//$'\n'/ | }"
            fi
        else
            _dsh_warn "Could not write the Suricata cron jobs"
            if [[ -n "${moved}" ]]; then
                _dsh_fix "Set the schedule of the rotate-suricata-logs.sh job to '30 */6 * * *' with 'crontab -e'"
            fi
            if [[ -n "${new}" ]]; then
                _dsh_fix "Add these lines with 'crontab -e': ${new//$'\n'/ | }"
            fi
            _dsy_problem "Suricata upkeep: could not write the crontab"
            rc=1
        fi
    fi
    return "${rc}"
}

#===============================================================================
# Image CVE scan: the cron jobs of bridge/image_monitor.py
#===============================================================================
# The monitor is deployed by hand (a reviewed copy to ~/image-scan, with Syft and Grype in its bin/).
# Only then, and only with the monitoring stack and the Bridge's folder (its reports go there), are
# its two jobs added, plus a safety net for the Bridge's Versions cache (the Bridge's own thread is
# the primary refresher). A job of the user's that already does either one wins.
ds_sys_image_monitor_upkeep() {
    local dir="${HOME}/image-scan" bridge="${HOME}/network-dashboard" script vscript entry new existing backup
    local scan_new="" versions_new="" what
    script="${dir}/image_monitor.py"
    vscript="${bridge}/versions_tab.py"
    if [[ ! -f "${script}" || ! -f "$(ds_monitoring_dir)/docker-compose.yml" || ! -d "${HOME}/network-dashboard" ]]; then
        _dsh_info "Image CVE scan is not deployed here (${script}, the monitoring stack and the Bridge's folder) - no cron jobs for it"
        return 0
    fi
    if [[ ! -x "${dir}/bin/syft" || ! -x "${dir}/bin/grype" ]]; then
        _dsh_info "Image CVE scan needs syft and grype in ${dir}/bin - no cron jobs for it yet (docs/pi/README.md, Image CVE scan)"
        return 0
    fi
    if ! command -v crontab >/dev/null 2>&1; then
        _dsh_warn "cron is not installed, so the image CVE scan cannot be scheduled"
        _dsh_fix "sudo apt install cron   (then re-run ./update.sh)"
        _dsy_problem "Image CVE scan: the crontab command is missing (sudo apt install cron)"
        return 1
    fi
    if [[ "${HOME}" == *[%\']* ]]; then
        _dsh_warn "${HOME} contains a '%' or a quote, which cron cannot take in a command - add the image scan and Versions refresh jobs by hand"
        _dsy_problem "Image CVE scan: the home path cannot be written into a cron job"
        return 1
    fi
    if ! DSY_CRONTAB_TEXT="$(_dsy_crontab_read)"; then
        DSY_CRONTAB_TEXT=""
        _dsh_warn "Could not read your crontab (crontab -l failed), so it was left alone and no image scan or Versions refresh job was added"
        _dsh_fix "Look at what 'crontab -l' says, then re-run ./update.sh"
        _dsy_problem "Image CVE scan: could not read the crontab, so nothing was changed"
        return 1
    fi
    if _dsy_scheduled 'image_monitor\.py'; then
        _dsh_ok "The image CVE scan is run by a cron job that already exists"
    elif ! mkdir -p "${dir}/logs"; then
        _dsh_warn "Could not create ${dir}/logs, so the image scan was not scheduled"
        _dsy_problem "Image CVE scan: could not create its log folder"
        return 1
    else
        entry="nice -n 19 ionice -c 3 taskset -c 0-1 /usr/bin/python3 '${script}'"
        scan_new="# deathstar-pi-hole-setup: image CVE scan, daily (lib/system_hardening.sh)"$'\n'
        scan_new+="23 5 * * 1-6 ${entry} daily >>'${dir}/logs/monitor.log' 2>&1"$'\n'
        scan_new+="# deathstar-pi-hole-setup: image CVE scan, weekly fresh SBOMs (lib/system_hardening.sh)"$'\n'
        scan_new+="43 5 * * 0 ${entry} weekly >>'${dir}/logs/monitor.log' 2>&1"$'\n'
    fi
    # Its marker must not start like the scan's: remove.sh takes those out, and the Bridge stays
    if _dsy_scheduled 'versions_tab.*(--refresh-if-stale|refresh_if_stale)'; then
        _dsh_ok "The Bridge's Versions cache is refreshed by a cron job that already exists"
    elif grep -qs -- '--refresh-if-stale' "${vscript}"; then
        versions_new="# deathstar-pi-hole-setup: Bridge Versions cache safety net (lib/system_hardening.sh)"$'\n'
        versions_new+="47 5,11,17,23 * * * flock -n '${bridge}/versions-refresh.lock' /usr/bin/python3 '${vscript}' --refresh-if-stale >>'${bridge}/versions-refresh.log' 2>&1"$'\n'
    else
        _dsh_info "No Versions refresh cron job: ${vscript} is missing or too old for --refresh-if-stale"
    fi
    new="${scan_new}${versions_new}"
    [[ -n "${new}" ]] || return 0
    existing="${DSY_CRONTAB_TEXT}"
    # Its own suffix: the Suricata step just before can save the crontab in the same second
    backup="$(_dsy_backup_dir)/crontab.$(_dsy_stamp)-image-scan"
    if mkdir -p "$(_dsy_backup_dir)" && (umask 077; printf '%s\n' "${existing}" >"${backup}") && \
       { [[ -z "${existing}" ]] && printf '%s' "${new}" || printf '%s\n%s' "${existing}" "${new}"; } | crontab - ; then
        if [[ -n "${scan_new}" ]]; then
            _dsh_ok "Scheduled the image CVE scan: daily Monday to Saturday 05:23, fresh SBOMs Sunday 05:43 (crontab saved as ${backup})"
        fi
        if [[ -n "${versions_new}" ]]; then
            _dsh_ok "Scheduled the Versions cache safety net: 05:47, 11:47, 17:47 and 23:47 (crontab saved as ${backup})"
        fi
        return 0
    fi
    what="Image CVE scan"
    [[ -n "${scan_new}" ]] || what="Versions cache refresh"
    _dsh_warn "${what}: could not write the cron job(s)"
    _dsh_fix "Add these lines with 'crontab -e': ${new//$'\n'/ | }"
    _dsy_problem "${what}: could not write the crontab"
    return 1
}

#===============================================================================
# ModemManager and the diagnostic tools
#===============================================================================
# There is no modem. Disabled, not removed: undo is "systemctl enable --now".
ds_sys_modemmanager_disable() {
    local enabled active
    # is-enabled and is-active print their answer ("disabled", "inactive") and
    # still exit non-zero, so the output is kept whatever the status
    enabled="$(_dsy_sudo systemctl is-enabled ModemManager.service 2>/dev/null || true)"
    active="$(_dsy_sudo systemctl is-active ModemManager.service 2>/dev/null || true)"
    if [[ -z "${enabled}" ]]; then
        _dsh_ok "ModemManager is not installed"
        return 0
    fi
    case "${enabled}" in
        enabled*|alias) ;;
        *)
            if [[ "${active}" != "active" && "${active}" != "activating" ]]; then
                _dsh_ok "ModemManager is already disabled"
                return 0
            fi
            ;;
    esac
    if _dsy_sudo systemctl disable --now ModemManager.service >/dev/null 2>&1; then
        _dsh_ok "Disabled ModemManager (there is no modem). Undo: sudo systemctl enable --now ModemManager"
    else
        _dsh_warn "Could not disable ModemManager"
        _dsh_fix "sudo systemctl disable --now ModemManager"
        _dsy_problem "ModemManager: could not disable it"
        return 1
    fi
    return 0
}

_dsy_pkg_installed() {
    local status
    status="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" || return 1
    [[ "${status}" == "install ok installed" ]]
}

#-------------------------------------------------------------------------------
# Function: ds_sys_diag_tools_install
# The audit checks NVMe SMART, throttling and the bootloader's EEPROM version
# with these. A package that is not available (not a Raspberry Pi OS repository)
# is only reported. The EEPROM is never updated from here: an update stages for
# the next reboot and changes boot behaviour, so the audit only reports one.
#-------------------------------------------------------------------------------
ds_sys_diag_tools_install() {
    local pkg refreshed="false" failed=0
    local -a missing=()
    for pkg in "${DS_DIAG_PACKAGES[@]}"; do
        if ! _dsy_pkg_installed "${pkg}"; then
            missing+=("${pkg}")
        fi
    done
    if [[ ${#missing[@]} -eq 0 ]]; then
        _dsh_ok "Diagnostic tools are installed (${DS_DIAG_PACKAGES[*]})"
        return 0
    fi
    for pkg in "${missing[@]}"; do
        if _dsy_sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkg}" >/dev/null 2>&1; then
            _dsh_ok "Installed ${pkg}"
            continue
        fi
        if [[ "${refreshed}" == "false" ]]; then
            refreshed="true"
            _dsy_sudo apt-get update -qq >/dev/null 2>&1 || true
            if _dsy_sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkg}" >/dev/null 2>&1; then
                _dsh_ok "Installed ${pkg}"
                continue
            fi
        fi
        failed=$((failed + 1))
        _dsh_warn "Could not install ${pkg} - the audit will say which check it cannot run"
        _dsh_fix "sudo apt install ${pkg}"
        _dsy_problem "Diagnostic tools: could not install ${pkg}"
    done
    [[ "${failed}" -eq 0 ]]
}

#===============================================================================
# Docker: default log limits in /etc/docker/daemon.json
#===============================================================================
# Containers outside compose (the Fing agent) get no logging: block, so the
# daemon default caps their logs whenever they are recreated. The keys are
# merged into the file - never overwritten - and Docker is NOT restarted: the
# default applies at the next daemon start, and a running container keeps its
# own configuration until it is recreated.
#
# Reads the file ($1), writes the merged JSON to $2 when something was added,
# and prints "status=<unchanged|changed|invalid>", "added=<keys>", "kept=<keys>".
_dsy_daemon_json_merge() {
    python3 - "$1" "$2" <<'PY'
import json, os, sys

src, dst = sys.argv[1], sys.argv[2]
want_opts = {"max-size": "10m", "max-file": "3"}
try:
    raw = open(src).read() if os.path.exists(src) and os.path.getsize(src) > 0 else "{}"
    data = json.loads(raw)
except Exception as exc:
    print("status=invalid")
    print("error=%s" % str(exc).replace("\n", " "))
    sys.exit(0)
if not isinstance(data, dict):
    print("status=invalid")
    print("error=the top level is not a JSON object")
    sys.exit(0)

before = json.loads(json.dumps(data))
added, kept = [], []
driver = data.get("log-driver")
if driver is None:
    data["log-driver"] = "json-file"
    driver = "json-file"
    added.append("log-driver")
elif driver != "json-file":
    kept.append("log-driver=%s" % driver)

# max-size and max-file are options of json-file (and local) only: for any other
# driver the daemon would refuse to start, so nothing is added
if driver in ("json-file", "local"):
    opts = data.get("log-opts")
    if opts is None:
        opts = {}
        data["log-opts"] = opts
    if isinstance(opts, dict):
        for key, value in want_opts.items():
            if key not in opts:
                opts[key] = value
                added.append("log-opts.%s" % key)
            elif str(opts[key]) != value:
                kept.append("log-opts.%s=%s" % (key, opts[key]))
    else:
        kept.append("log-opts")
    if "log-opts" in data and data["log-opts"] == {}:
        del data["log-opts"]

if not added:
    print("status=unchanged")
    print("kept=%s" % ",".join(kept))
    sys.exit(0)

text = json.dumps(data, indent=2) + "\n"
back = json.loads(text)
for key, value in before.items():
    if key not in ("log-driver", "log-opts") and back.get(key) != value:
        print("status=invalid")
        print("error=the merge would have changed %s" % key)
        sys.exit(0)
with open(dst, "w") as out:
    out.write(text)
print("status=changed")
print("added=%s" % ",".join(added))
print("kept=%s" % ",".join(kept))
PY
}

_dsy_json_valid() {
    python3 -c 'import json, sys; json.load(open(sys.argv[1]))' "$1" >/dev/null 2>&1
}

#-------------------------------------------------------------------------------
# Function: ds_sys_docker_defaults_merge
# Returns 0 when the defaults are there (or the file holds the user's own
# deliberate values), 1 when the file could not be merged.
#-------------------------------------------------------------------------------
ds_sys_docker_defaults_merge() {
    local real cur out new status added kept backup
    real="$(_dsy_path "${DS_DOCKER_DAEMON_JSON}")"
    if ! command -v python3 >/dev/null 2>&1; then
        _dsh_warn "python3 is missing, so ${DS_DOCKER_DAEMON_JSON} was not checked for the default log limits"
        _dsy_problem "Docker log defaults: python3 is missing"
        return 1
    fi
    cur="$(mktemp)"
    new="$(mktemp)"
    # A file that cannot be read is not an empty one: merged into "{}" it would be replaced by the
    # two defaults alone and every other setting in it (data-root, dns, mirrors) would be gone
    if _dsy_sudo test -f "${real}" && ! _dsy_sudo cat "${real}" >"${cur}" 2>/dev/null; then
        rm -f "${cur}" "${new}"
        _dsh_err "Could not read ${DS_DOCKER_DAEMON_JSON}, so it was left untouched"
        _dsh_fix "Check that 'sudo cat ${DS_DOCKER_DAEMON_JSON}' prints it, then re-run"
        _dsy_problem "Docker log defaults: could not read ${DS_DOCKER_DAEMON_JSON} (left untouched)"
        return 1
    fi
    out="$(_dsy_daemon_json_merge "${cur}" "${new}")" || out="status=invalid"
    status="$(sed -n 's/^status=//p' <<<"${out}")"
    added="$(sed -n 's/^added=//p' <<<"${out}")"
    kept="$(sed -n 's/^kept=//p' <<<"${out}")"

    case "${status}" in
        unchanged)
            if [[ -n "${kept}" ]]; then
                _dsh_info "${DS_DOCKER_DAEMON_JSON} sets its own log options (${kept}) - kept as they are"
            else
                _dsh_ok "Docker's default log limits are already set (json-file, 10m x 3)"
            fi
            rm -f "${cur}" "${new}"
            return 0
            ;;
        changed) ;;
        *)
            _dsh_err "${DS_DOCKER_DAEMON_JSON} is not valid JSON, so it was left untouched: $(sed -n 's/^error=//p' <<<"${out}")"
            _dsh_fix "Fix the file, then re-run. It must hold: { \"log-driver\": \"json-file\", \"log-opts\": { \"max-size\": \"10m\", \"max-file\": \"3\" } }"
            _dsy_problem "Docker log defaults: ${DS_DOCKER_DAEMON_JSON} is not valid JSON (left untouched)"
            rm -f "${cur}" "${new}"
            return 1
            ;;
    esac

    if ! _dsy_json_valid "${new}"; then
        _dsh_err "The merged ${DS_DOCKER_DAEMON_JSON} did not validate, so it was not installed"
        _dsy_problem "Docker log defaults: the merged JSON did not validate"
        rm -f "${cur}" "${new}"
        return 1
    fi
    backup=""
    if _dsy_sudo test -f "${real}"; then
        backup="$(_dsy_unique_backup "${real}")"
        if ! _dsy_sudo cp -p "${real}" "${backup}"; then
            rm -f "${cur}" "${new}"
            _dsh_err "Could not back up ${DS_DOCKER_DAEMON_JSON}, so it was left untouched"
            _dsy_problem "Docker log defaults: could not back up ${DS_DOCKER_DAEMON_JSON} (left untouched)"
            return 1
        fi
    fi
    if _dsy_install 644 "${new}" "${real}.new" && _dsy_sudo mv -f "${real}.new" "${real}"; then
        if ! _dsy_sudo cat "${real}" >"${cur}" 2>/dev/null || ! _dsy_json_valid "${cur}"; then
            if [[ -n "${backup}" ]]; then
                _dsy_sudo cp -p "${backup}" "${real}" || true
            fi
            _dsh_err "${DS_DOCKER_DAEMON_JSON} did not validate after the merge - the previous file was put back"
            _dsy_problem "Docker log defaults: the file did not validate after the merge (undone)"
            rm -f "${cur}" "${new}"
            return 1
        fi
        _dsh_ok "Set Docker's default log limits in ${DS_DOCKER_DAEMON_JSON} (${added})${backup:+; the old file is ${backup}}"
        _dsh_info "They apply when the Docker daemon next starts; Docker was not restarted, and running containers keep their own settings until they are recreated"
    else
        _dsh_err "Could not write ${DS_DOCKER_DAEMON_JSON}"
        _dsy_problem "Docker log defaults: could not write ${DS_DOCKER_DAEMON_JSON}"
        rm -f "${cur}" "${new}"
        return 1
    fi
    rm -f "${cur}" "${new}"
    return 0
}

#===============================================================================
# Console autologin (setup.sh only)
#===============================================================================
# The Pi logged its user in on tty1 with no password. With passwordless sudo
# for maintenance that is root for anyone with a keyboard and a monitor. The
# drop-in is removed only after the user has a usable password and SSH key
# login is known to work, so nobody locks themselves out. update.sh never
# calls this: it must not change login behaviour on a running system.
ds_sys_autologin_user() {
    local f
    f="$(_dsy_path "${DS_AUTOLOGIN_DROPIN}")"
    [[ -f "${f}" ]] || return 0
    # comment lines (# and ;) do not count; agetty takes --autologin <user> or -a <user>
    { grep -Ev '^[[:space:]]*[#;]' "${f}" || true; } |
        sed -nE 's/.*[[:space:]](--autologin[[:space:]=]+|-a[[:space:]]+)([A-Za-z0-9_.-]+).*/\2/p' | head -n 1
}

ds_sys_autologin_present() {
    [[ -n "$(ds_sys_autologin_user)" ]]
}

# 0 only when passwd -S says P (a usable password). The hash is never read.
_dsy_user_has_password() {
    local line
    line="$(_dsy_sudo passwd -S "$1" 2>/dev/null)" || return 1
    [[ "$(awk '{ print $2 }' <<<"${line}")" == "P" ]]
}

# The number of public keys in the user's authorized_keys (never printed)
_dsy_user_key_count() {
    local home file n content
    home="$(getent passwd "$1" 2>/dev/null | cut -d: -f6)"
    [[ -n "${home}" ]] || { echo 0; return 0; }
    file="${home}/.ssh/authorized_keys"
    if ! _dsy_sudo test -f "${file}"; then
        echo 0
        return 0
    fi
    # Comment lines do not count; only the fact that keys exist is used
    content="$(_dsy_sudo grep -Ev '^[[:space:]]*#' "${file}" 2>/dev/null || true)"
    n="$(grep -Ec '(^|[[:space:]])(ssh-(rsa|ed25519|dss)|ecdsa-sha2-nistp[0-9]+|sk-[a-z0-9@.-]+)[[:space:]]+[A-Za-z0-9+/=]{20,}' <<<"${content}" || true)"
    echo "${n:-0}"
}

# True when the log shows an accepted public-key login of the user. Only the
# fact is used: nothing of the line (an address) is printed. The unit filter
# keeps the search fast; "-n" is left out because how journalctl combines it
# with -g has differed between systemd versions.
_dsy_key_login_seen() {
    local out
    out="$(_dsy_sudo journalctl --no-pager -q -u ssh -u sshd -g "Accepted publickey for $1 " 2>/dev/null | head -n 1 || true)"
    [[ -n "${out}" ]]
}

# Set by ds_sys_autologin_verify: why the removal is not safe yet
DS_AUTOLOGIN_BLOCKERS=()

# A terminal to ask on (the tests replace this)
_dsy_have_tty() { [[ -t 0 ]]; }

# Returns 0 when removing the autologin cannot lock the user out. With "ask"
# and a terminal, a user who has not got a recent key login in the log is asked
# to confirm one.
ds_sys_autologin_verify() {
    local user="$1" mode="${2:-}" answer
    DS_AUTOLOGIN_BLOCKERS=()
    if ! _dsy_user_has_password "${user}"; then
        DS_AUTOLOGIN_BLOCKERS+=("${user} has no usable password (passwd -S does not say P) - set one first: sudo passwd ${user}")
    fi
    if [[ "$(_dsy_user_key_count "${user}")" -lt 1 ]]; then
        DS_AUTOLOGIN_BLOCKERS+=("no SSH public key in ~${user}/.ssh/authorized_keys - install yours first (ssh-copy-id from your computer)")
    fi
    if [[ "$(_dsy_sshd_effective pubkeyauthentication)" != "yes" ]]; then
        DS_AUTOLOGIN_BLOCKERS+=("sshd does not report public key authentication as on (sshd -T)")
    fi
    if [[ ${#DS_AUTOLOGIN_BLOCKERS[@]} -eq 0 ]] && ! _dsy_key_login_seen "${user}"; then
        if [[ "${mode}" == "ask" ]] && _dsy_have_tty; then
            read -r -p "No SSH key login of ${user} is in the log. Have you logged in to this Pi over SSH with your key from another computer, and did it work? (y/N): " answer
            case "${answer,,}" in
                y | yes) ;;
                *) DS_AUTOLOGIN_BLOCKERS+=("SSH key login was not confirmed - log in once from your computer with your key, then run setup again") ;;
            esac
        else
            DS_AUTOLOGIN_BLOCKERS+=("the log shows no accepted SSH key login of ${user} yet - log in once from your computer with your key first")
        fi
    fi
    [[ ${#DS_AUTOLOGIN_BLOCKERS[@]} -eq 0 ]]
}

# user services (PipeWire, ...) still start at boot without a console session
_dsy_enable_linger() {
    local user="$1" state
    state="$(_dsy_sudo loginctl show-user "${user}" -p Linger 2>/dev/null)" || state=""
    if [[ "${state}" == "Linger=yes" ]]; then
        return 0
    fi
    _dsy_sudo loginctl enable-linger "${user}"
}

# Linger first, then the backup, then the drop-in goes. The running console
# session is not touched: the change lands at the next boot.
ds_sys_autologin_remove() {
    local user="$1" real backup
    real="$(_dsy_path "${DS_AUTOLOGIN_DROPIN}")"
    if ! _dsy_enable_linger "${user}"; then
        _dsh_warn "Could not enable linger for ${user}, so the autologin was kept (user services would not start at boot)"
        _dsh_fix "sudo loginctl enable-linger ${user}"
        return 1
    fi
    backup="$(_dsy_unique_backup "${real}")"
    if ! _dsy_sudo cp -p "${real}" "${backup}"; then
        _dsh_warn "Could not back up ${DS_AUTOLOGIN_DROPIN}, so it was kept"
        return 1
    fi
    if ! _dsy_sudo rm -f "${real}"; then
        _dsh_warn "Could not remove ${DS_AUTOLOGIN_DROPIN}"
        return 1
    fi
    _dsy_sudo systemctl daemon-reload || true
    _dsh_ok "Removed the console autologin of ${user} on tty1; it takes effect at the next reboot (the running session is untouched)"
    _dsh_info "Log in on the console with ${user}'s password, or over SSH. Undo: sudo mv '${backup}' '${real}' && sudo systemctl daemon-reload"
    return 0
}

#-------------------------------------------------------------------------------
# Function: ds_sys_autologin_offer
# setup.sh: offer to remove the tty1 autologin. DS_REMOVE_AUTOLOGIN=yes removes
# it without asking (the safety checks still apply, with no confirmation
# question), =no keeps it. Without a terminal and without the variable nothing
# changes and the command is printed. At a terminal only Enter, y or yes agrees
# to the removal: any other answer, and the end of input, keeps the autologin.
# setup.sh makes the offer on every run, not only the one that applied the
# hardening: a decline, or a blocker whose message says to run setup again,
# must not use the offer up.
#-------------------------------------------------------------------------------
ds_sys_autologin_offer() {
    local user answer blocker choice="${DS_REMOVE_AUTOLOGIN:-}"
    if ! ds_sys_autologin_present; then
        _dsh_ok "No console autologin on tty1"
        return 0
    fi
    user="$(ds_sys_autologin_user)"
    _dsh_warn "Console autologin is on: ${user} is logged in on tty1 without a password. Anyone with a keyboard and a monitor has that account - and root, wherever sudo needs no password"
    case "${choice,,}" in
        no|n|0|false) _dsh_info "DS_REMOVE_AUTOLOGIN=no: keeping the autologin"; return 0 ;;
        *) ;;
    esac

    if [[ "${choice,,}" =~ ^(yes|y|1|true)$ ]]; then
        ds_sys_autologin_verify "${user}" || true
    else
        ds_sys_autologin_verify "${user}" ask || true
    fi
    if [[ ${#DS_AUTOLOGIN_BLOCKERS[@]} -gt 0 ]]; then
        _dsh_warn "Not removing the autologin yet, so nobody is locked out:"
        for blocker in "${DS_AUTOLOGIN_BLOCKERS[@]}"; do
            _dsh_info "  - ${blocker}"
        done
        _dsh_fix "When both work, remove it: sudo rm ${DS_AUTOLOGIN_DROPIN} && sudo systemctl daemon-reload (it lands at the next boot)"
        return 0
    fi

    if [[ ! "${choice,,}" =~ ^(yes|y|1|true)$ ]]; then
        if ! _dsy_have_tty; then
            _dsh_info "Checks passed (${user} has a password and SSH key login works). Remove the autologin with: sudo rm ${DS_AUTOLOGIN_DROPIN} && sudo systemctl daemon-reload"
            return 0
        fi
        read -r -p "Remove the console autologin now? ${user} keeps a password and SSH key login; it lands at the next reboot (Y/n): " answer || answer="no"
        # Enter is the default and agrees; so do y and yes in any case. Nothing else does: a typo, a stray
        # key or the end of input leaves the login as it is, and setup offers it again on its next run.
        case "${answer,,}" in
            "" | y | yes) ;;
            n | no)
                _dsh_info "Keeping the autologin. Run ./setup.sh again to be offered it once more (or set DS_REMOVE_AUTOLOGIN=yes)"
                return 0
                ;;
            *)
                _dsh_info "That was not a yes, so the autologin stays (answer y or yes, or press Enter). Run ./setup.sh again to be offered it once more (or set DS_REMOVE_AUTOLOGIN=yes)"
                return 0
                ;;
        esac
    fi
    ds_sys_autologin_remove "${user}" || return 1
    return 0
}

#===============================================================================
# update.sh: everything above that needs no question
#===============================================================================
# Never touches login behaviour (no autologin change) and never enables or
# disables Raspberry Pi Connect: the audit reports both. Returns 0 when nothing
# needs attention, otherwise the number of steps that failed (1 when a step
# only recorded a problem and still returned 0: a stale UFW rule that would not
# go, a drop-in that sshd rejected, a Suricata script that could not be fixed);
# DS_SYS_PROBLEMS says what.
ds_sys_apply_update() {
    local failed=0
    DS_SYS_PROBLEMS=()
    ds_sys_docker_defaults_merge || failed=$((failed + 1))
    ds_sys_journal_apply || failed=$((failed + 1))
    ds_sys_ssh_hardening_apply || failed=$((failed + 1))
    ds_ufw_remove_stale || failed=$((failed + 1))
    ds_sys_modemmanager_disable || failed=$((failed + 1))
    ds_sys_diag_tools_install || failed=$((failed + 1))
    ds_sys_suricata_upkeep || failed=$((failed + 1))
    ds_sys_image_monitor_upkeep || failed=$((failed + 1))
    if [[ "${failed}" -eq 0 && ${#DS_SYS_PROBLEMS[@]} -gt 0 ]]; then
        failed=1
    fi
    return "${failed}"
}
