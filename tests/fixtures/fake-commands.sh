#!/bin/bash
#===============================================================================
# File: fake-commands.sh
# Project: Death Star Pi-hole Setup
# Description: A multi-call fake of the system commands the suites in tests/ run
#              the repo's code against. It is reached through symlinks named
#              after the command (t_fake_commands in tests/lib/harness.sh) and
#              acts as that command: ufw, systemctl, sshd, journalctl, crontab,
#              passwd, loginctl, getent, dpkg-query, apt-get, sudo, pgrep, ps,
#              vcgencmd, smartctl, nvme, rpi-eeprom-update, systemd-analyze,
#              docker, findmnt, lsblk, cryptsetup, lsinitramfs, unmkinitramfs,
#              uname, rpi-eeprom-config and tailscale.
#
#              What each one answers is a file in the directory FAKE_STATE (the
#              suites create them); every call is appended to FAKE_STATE/calls.log
#              so that a suite can say what was, and what was not, run. A command
#              that is not given its file fails the way a missing one would.
#              Nothing here touches the system it runs on.
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

set -u
cmd="${0##*/}"
S="${FAKE_STATE:?FAKE_STATE must name a directory}"
mkdir -p "${S}"
printf '%s %s\n' "${cmd}" "$*" >>"${S}/calls.log"

# The file FAKE_STATE/<name>, printed; fails when there is none
state_cat() {
    [[ -f "${S}/$1" ]] || return 1
    cat "${S}/$1"
}

# The first line of FAKE_STATE/<name>, or the default ($2) when there is no such file
state_val() {
    local v=""
    if [[ -f "${S}/$1" ]]; then
        read -r v <"${S}/$1" || true
    else
        v="$2"
    fi
    printf '%s' "${v}"
}

# ufw as far as the repo's code uses it. The rules live in FAKE_STATE/ufw.rules in the
# "ufw show added" notation. "ufw status" prints FAKE_STATE/ufw.status, which "enable"
# sets to active and "reset" and "disable" to inactive, as the real ufw does (a file
# "ufw.stayoff" makes enable succeed without turning it on). Reset, enable and disable
# are also appended to ufw.events. Each line of FAKE_STATE/ufw.fail is a glob matched
# against the arguments (without --force, joined by spaces): a call that matches prints
# an error, exits 1 and changes nothing, like ufw refusing a rule or the firewall.
fake_ufw() {
    local rules="${S}/ufw.rules" a line bare want tmp
    local -a args=()
    touch "${rules}"
    for a in "$@"; do
        if [[ "${a}" != "--force" ]]; then
            args+=("${a}")
        fi
    done
    set -- "${args[@]+"${args[@]}"}"
    if [[ -f "${S}/ufw.fail" ]]; then
        while IFS= read -r want; do
            [[ -n "${want}" ]] || continue
            # shellcheck disable=SC2254  # the line is a glob on purpose
            case "$*" in
                ${want})
                    echo "ERROR: fake ufw refuses: $*" >&2
                    exit 1
                    ;;
                *) ;;
            esac
        done <"${S}/ufw.fail"
    fi
    case "${1:-}" in
        show)
            if [[ "${2:-}" == "added" ]]; then
                echo "Added user rules (see 'ufw status' for running firewall):"
                if [[ -s "${rules}" ]]; then
                    cat "${rules}"
                else
                    echo "(None)"
                fi
            fi
            ;;
        status)
            state_cat ufw.status || echo "Status: inactive"
            ;;
        reset)
            : >"${rules}"
            echo "Status: inactive" >"${S}/ufw.status"
            echo reset >>"${S}/ufw.events"
            ;;
        enable)
            if [[ ! -f "${S}/ufw.stayoff" ]]; then
                echo "Status: active" >"${S}/ufw.status"
            fi
            echo enable >>"${S}/ufw.events"
            ;;
        disable)
            echo "Status: inactive" >"${S}/ufw.status"
            echo disable >>"${S}/ufw.events"
            ;;
        default) ;;
        delete)
            shift
            want="ufw $*"
            tmp="${S}/ufw.tmp"
            : >"${tmp}"
            while IFS= read -r line; do
                bare="${line%% comment \'*}"
                if [[ "${bare}" == "${want}" ]]; then
                    echo "deleted: ${line}" >>"${S}/ufw.events"
                    continue
                fi
                printf '%s\n' "${line}" >>"${tmp}"
            done <"${rules}"
            mv "${tmp}" "${rules}"
            if [[ -f "${S}/ufw.deletefail" ]]; then
                exit 1
            fi
            ;;
        allow | deny | limit | reject)
            line="ufw"
            while [[ $# -gt 0 ]]; do
                if [[ "$1" == "comment" && $# -ge 2 ]]; then
                    line+=" comment '$2'"
                    shift 2
                else
                    line+=" $1"
                    shift
                fi
            done
            printf '%s\n' "${line}" >>"${rules}"
            ;;
        *)
            echo "fake ufw: unsupported: $*" >&2
            exit 2
            ;;
    esac
}

# is-enabled and is-active print their answer and exit non-zero for anything
# but enabled / active, as systemctl does. FAKE_STATE/fail.disable makes every
# disable fail, and FAKE_STATE/fail.enable.<unit> makes enabling that unit fail.
fake_systemctl() {
    local sub="${1:-}" f unit v
    shift || true
    case "${sub}" in
        is-enabled)
            f="${S}/enabled.${1:-}"
            if [[ -f "${f}" ]]; then
                v=$(state_val "enabled.${1:-}" "")
                echo "${v}"
                [[ "${v}" == enabled ]]
                exit
            fi
            echo "Failed to get unit file state for ${1:-}: No such file or directory" >&2
            exit 1
            ;;
        is-active)
            f="${S}/active.${1:-}"
            if [[ -f "${f}" ]]; then
                v=$(state_val "active.${1:-}" "")
                echo "${v}"
                [[ "${v}" == active ]]
                exit
            fi
            echo inactive
            exit 3
            ;;
        disable)
            unit="${*: -1}"
            echo disabled >"${S}/enabled.${unit}"
            echo inactive >"${S}/active.${unit}"
            if [[ -f "${S}/fail.disable" ]]; then
                exit 1
            fi
            ;;
        enable)
            if [[ -f "${S}/fail.enable.${1:-}" ]]; then
                exit 1
            fi
            ;;
        restart | reload)
            if [[ -f "${S}/fail.${sub}.${1:-}" ]]; then
                exit 1
            fi
            echo "${sub} ${1:-}" >>"${S}/events"
            # journald makes the machine's directory once it is told to be persistent
            if [[ "${1:-}" == "systemd-journald" && -f "${DS_SYS_ROOT:-/nonexistent}/etc/systemd/journald.conf.d/99-persistent.conf" ]]; then
                read -r v <"${DS_SYS_ROOT}/etc/machine-id" || true
                mkdir -p "${DS_SYS_ROOT}/var/log/journal/${v}"
            fi
            ;;
        cat)
            [[ -f "${S}/unit.${1:-}" ]] || exit 1
            ;;
        daemon-reload)
            echo "daemon-reload" >>"${S}/autologin.order"
            ;;
        *) ;;
    esac
}

# sshd -T prints the settings in force (the first value wins, as in sshd); it
# fails the way sshd does for a user who cannot read the host keys when the
# state has no sshd.T and the suite has no DS_SYS_ROOT
fake_sshd() {
    local root f
    local -a files=()
    case "${1:-}" in
        -t)
            if [[ -f "${S}/sshd.reject" ]]; then
                echo "sshd: configuration rejected" >&2
                exit 255
            fi
            echo "sshd -t" >>"${S}/events"
            ;;
        -T)
            if state_cat sshd.T; then
                return 0
            fi
            if [[ -z "${DS_SYS_ROOT:-}" ]]; then
                echo "sshd: no hostkeys available -- exiting." >&2
                exit 255
            fi
            root="${DS_SYS_ROOT}/etc/ssh"
            for f in "${root}"/sshd_config.d/*.conf; do
                if [[ -f "${f}" ]]; then
                    files+=("${f}")
                fi
            done
            files+=("${root}/sshd_config")
            awk '
                /^[[:space:]]*#/ { next }
                tolower($1) == "x11forwarding" && x == "" { x = tolower($2) }
                tolower($1) == "pubkeyauthentication" && p == "" { p = tolower($2) }
                END { print "x11forwarding " (x == "" ? "no" : x); print "pubkeyauthentication " (p == "" ? "yes" : p) }' "${files[@]}"
            ;;
        *) ;;
    esac
}

fake_journalctl() {
    case "$*" in
        *--flush*) echo "flush" >>"${S}/events" ;;
        *-g*)
            if [[ -f "${S}/keylogin" ]]; then
                echo "Dec 19 10:00:00 pi sshd-session[1]: Accepted publickey for ${FAKE_USER:-tester} from 203.0.113.9"
            fi
            ;;
        *) ;;
    esac
}

fake_crontab() {
    local f="${S}/crontab"
    if [[ "${1:-}" == "-l" ]]; then
        # crontab.readfail: reading fails for a reason that is not "no crontab" (the file, if any, is still there)
        if [[ -f "${S}/crontab.readfail" ]]; then
            echo "crontab: you (${FAKE_USER:-tester}) are not allowed to use this program" >&2
            exit 1
        fi
        if [[ ! -f "${f}" ]]; then
            echo "no crontab for ${FAKE_USER:-tester}" >&2
            exit 1
        fi
        cat "${f}"
    elif [[ "${1:-}" == "-" ]]; then
        if [[ -f "${S}/crontab.writefail" ]]; then
            cat >/dev/null
            exit 1
        fi
        cat >"${f}"
    fi
}

fake_passwd() {
    local status
    [[ "${1:-}" == "-S" ]] || exit 2
    # passwd.status.<user> is another account's, which only root may ask about
    if [[ -f "${S}/passwd.status.${2:-}" ]]; then
        [[ "${FAKE_AS_ROOT:-}" == "1" ]] || exit 1
        status=$(state_val "passwd.status.${2:-}" P)
    else
        status=$(state_val passwd.status P)
    fi
    echo "${2:-} ${status} 2025-12-01 0 99999 7 -1"
}

fake_loginctl() {
    case "${1:-}" in
        show-user)
            if [[ -f "${S}/linger" ]]; then
                echo "Linger=yes"
            else
                echo "Linger=no"
            fi
            ;;
        enable-linger)
            echo "linger ${2:-}" >>"${S}/autologin.order"
            : >"${S}/linger"
            if [[ -f "${S}/fail.linger" ]]; then
                rm -f "${S}/linger"
                exit 1
            fi
            ;;
        *) ;;
    esac
}

fake_getent() {
    if [[ "${1:-}" == "passwd" && -f "${S}/getent.${2:-}" ]]; then
        state_cat "getent.${2:-}"
    elif [[ "${1:-}" == "passwd" && "${2:-}" == "${FAKE_USER:-tester}" ]]; then
        echo "${2}:x:1000:1000:Test User:${FAKE_HOME:?}:/bin/bash"
    else
        exit 2
    fi
}

# findmnt -no SOURCE /
fake_findmnt() {
    [[ "$*" == "-no SOURCE /" ]] || exit 1
    state_cat findmnt.source || exit 1
}

fake_lsblk() {
    case "$*" in
        "-snlpo NAME,TYPE "*) state_cat lsblk.tree || exit 1 ;;
        "-dnpo UUID "*) state_cat "lsblk.uuid.${3##*/}" || state_cat lsblk.uuid || exit 1 ;;
        "-dnpo LABEL "*) state_cat "lsblk.label.${3##*/}" || exit 1 ;;
        "-dnpo PARTLABEL "*) state_cat "lsblk.partlabel.${3##*/}" || exit 1 ;;
        "-dnpo PARTUUID "*) state_cat lsblk.partuuid || exit 1 ;;
        *) exit 1 ;;
    esac
}

# cryptsetup, root only and read only: luks.version (1 or 2; none is no header), luks.uuid and luks.dump.json.
# Any other command is refused, so a change would show
fake_cryptsetup() {
    local version
    if [[ "${FAKE_AS_ROOT:-}" != "1" ]]; then
        echo "fake cryptsetup: permission denied" >&2
        exit 1
    fi
    version=$(state_val luks.version "")
    case "${1:-}" in
        isLuks)
            [[ -n "${version}" ]] || exit 1
            [[ "$*" != *"--type luks2"* || "${version}" == 2 ]] || exit 1
            ;;
        luksUUID) state_cat luks.uuid || exit 1 ;;
        luksDump)
            [[ "${2:-}" == "--dump-json-metadata" ]] || exit 2
            state_cat luks.dump.json || exit 1
            ;;
        *)
            echo "fake cryptsetup: refused: $*" >&2
            exit 2
            ;;
    esac
}

# A stand-in initramfs is a text file: the paths it holds, and "#file <path> <line>" lines with the content that
# unmkinitramfs writes. A first line of CORRUPT is an image that cannot be read
fake_image_readable() {
    local first=""
    [[ -f "$1" ]] || return 1
    read -r first <"$1" || true
    [[ "${first}" != "CORRUPT" ]]
}

fake_lsinitramfs() {
    fake_image_readable "${1:-}" || exit 1
    grep -v '^#' "$1" || true
}

fake_unmkinitramfs() {
    local path text
    fake_image_readable "${1:-}" || exit 1
    [[ -d "${2:-}" ]] || exit 1
    while read -r _ path text; do
        mkdir -p "$2/${path%/*}"
        printf '%s\n' "${text}" >>"$2/${path}"
    done < <(grep '^#file ' "$1" || true)
}

# uname -r answers uname.r when there is one
fake_uname() {
    if [[ "$*" == "-r" && -f "${S}/uname.r" ]]; then
        state_cat uname.r
    else
        exec /usr/bin/uname "$@"
    fi
}

# tailscale status [--json], connected when there is a tailscale.json
fake_tailscale() {
    case "$*" in
        status) [[ -f "${S}/tailscale.json" ]] || exit 1 ;;
        "status --json") state_cat tailscale.json || exit 1 ;;
        *) exit 1 ;;
    esac
}

# rpi-eeprom-config with no argument prints the configuration (eeprom-config); it needs root unless there is
# eeprom-config.open. Anything else would change it and is refused
fake_rpi_eeprom_config() {
    if [[ $# -ne 0 ]]; then
        echo "fake rpi-eeprom-config: refused: $*" >&2
        exit 2
    fi
    if [[ "${FAKE_AS_ROOT:-}" != "1" && ! -f "${S}/eeprom-config.open" ]]; then
        exit 1
    fi
    state_cat eeprom-config || exit 1
}

# The audit asks for ${db:Status-Status} (just "installed"), the libraries for
# the full status line
fake_dpkg_query() {
    local pkg="${*: -1}"
    if [[ -f "${S}/pkg.${pkg}" ]]; then
        if [[ "$*" == *"db:Status-Status"* ]]; then
            printf 'installed'
        else
            printf 'install ok installed'
        fi
    else
        exit 1
    fi
}

fake_apt_get() {
    local pkg
    case "${1:-}" in
        update)
            echo "apt-update" >>"${S}/events"
            : >"${S}/apt.updated"
            ;;
        install)
            pkg="${*: -1}"
            if [[ -f "${S}/apt.fail.${pkg}" ]] && ! [[ -f "${S}/apt.updated" && -f "${S}/apt.heals.${pkg}" ]]; then
                exit 100
            fi
            : >"${S}/pkg.${pkg}"
            echo "install ${pkg}" >>"${S}/events"
            ;;
        *) ;;
    esac
}

# sudo -n <command>: runs the command as the caller, marked as run by root
# (FAKE_AS_ROOT=1, which the root-only fakes look for). FAKE_STATE/sudo.deny
# makes it fail the way a password prompt does under -n.
fake_sudo() {
    if [[ -f "${S}/sudo.deny" ]]; then
        echo "sudo: a password is required" >&2
        exit 1
    fi
    while [[ "${1:-}" == -* ]]; do
        shift
    done
    FAKE_AS_ROOT=1 exec "$@"
}

fake_pgrep() {
    [[ "${1:-}" == "-x" && -f "${S}/proc.${2:-}" ]]
}

# ps -ww -eo pid=,comm=,args=: the table in FAKE_STATE/ps.out, one process per line
# (pid, command name, arguments); fails without it, as a missing ps would
fake_ps() {
    state_cat ps.out || exit 1
}

# vcgencmd reads /dev/vcio, which is root-only on the live Pi: a bare call by the audit's user
# fails the way the real one does (nothing on stdout, status 1) and only a call made as root
# answers. A call is made as root when FAKE_AS_ROOT=1 is set (the fake sudo sets it, and so does a
# suite's stand-in for run_root). FAKE_STATE/vcgencmd.open makes the device readable by everyone, as
# it is for a user in the video group.
fake_vcgencmd() {
    local flags
    if [[ "${FAKE_AS_ROOT:-}" != "1" && ! -f "${S}/vcgencmd.open" ]]; then
        echo "fake vcgencmd: /dev/vcio is root-only: permission denied" >&2
        exit 1
    fi
    if [[ "${1:-}" == "get_throttled" ]]; then
        flags=$(state_val throttled 0x0)
        echo "throttled=${flags}"
    else
        exit 1
    fi
}

# smartctl's exit status is a bitmask: smartctl.rc sets it
fake_smartctl() {
    local rc
    state_cat smartctl.out || exit 1
    rc=$(state_val smartctl.rc 0)
    exit "${rc}"
}

fake_nvme() {
    [[ "${1:-}" == "smart-log" ]] || exit 1
    state_cat nvme.out || exit 1
}

fake_rpi_eeprom_update() {
    state_cat eeprom.out || exit 1
}

# systemd-analyze cat-config systemd/journald.conf: the merged configuration text
fake_systemd_analyze() {
    state_cat systemd-analyze.out || exit 1
}

# docker, answered from FAKE_STATE:
#   docker.image.<container>     what "docker inspect --format {{.Config.Image}}" prints
#   docker.mounts.<container>    the mount destinations, one per line
#   docker.port.<container>      "docker port" lines
#   docker.logs                  "docker logs" output
#   docker.exec.<binary>         stdout of "docker exec <container> <binary> ..." (the
#                                .rc file beside it, when there is one, is the exit status)
#   docker.exec.unbound-checkconf.<option>, docker.exec.pihole-FTL.<key>
#                                the same for "unbound-checkconf -o <option>" and
#                                "pihole-FTL --config <key>"
#   docker.noshell.<container>   a distroless image: sh and bash do not exist in it
# A binary without a docker.exec file is "not found" in the container (exit 127), as
# Docker reports it.
fake_docker() {
    local sub="${1:-}" ctr bin key rc
    shift || true
    case "${sub}" in
        inspect)
            ctr="${*: -1}"
            case "$*" in
                *".Config.Image"*) state_cat "docker.image.${ctr}" || exit 1 ;;
                *".State.Status"*) state_cat "docker.status.${ctr}" || exit 1 ;;
                *".Mounts"*) state_cat "docker.mounts.${ctr}" || true ;;
                *) exit 1 ;;
            esac
            ;;
        port) state_cat "docker.port.${1:-}" || true ;;
        logs) state_cat docker.logs || true ;;
        exec)
            ctr="${1:-}"
            bin="${2:-}"
            shift 2 || true
            key="docker.exec.${bin}"
            case "${bin}" in
                unbound-checkconf) [[ "${1:-}" == "-o" ]] && key+=".${2:-}" ;;
                pihole-FTL) [[ "${1:-}" == "--config" ]] && key+=".${2:-}" ;;
                *) ;;
            esac
            if [[ -f "${S}/docker.noshell.${ctr}" && ( "${bin}" == "sh" || "${bin}" == "bash" ) ]] || [[ ! -f "${S}/${key}" ]]; then
                echo "OCI runtime exec failed: exec: \"${bin}\": executable file not found in \$PATH: unknown" >&2
                exit 127
            fi
            cat "${S}/${key}"
            rc=$(state_val "${key}.rc" 0)
            exit "${rc}"
            ;;
        *) exit 1 ;;
    esac
}

case "${cmd}" in
    ufw) fake_ufw "$@" ;;
    systemctl) fake_systemctl "$@" ;;
    sshd) fake_sshd "$@" ;;
    journalctl) fake_journalctl "$@" ;;
    crontab) fake_crontab "$@" ;;
    passwd) fake_passwd "$@" ;;
    loginctl) fake_loginctl "$@" ;;
    getent) fake_getent "$@" ;;
    dpkg-query) fake_dpkg_query "$@" ;;
    apt-get) fake_apt_get "$@" ;;
    sudo) fake_sudo "$@" ;;
    pgrep) fake_pgrep "$@" ;;
    ps) fake_ps "$@" ;;
    vcgencmd) fake_vcgencmd "$@" ;;
    smartctl) fake_smartctl "$@" ;;
    nvme) fake_nvme "$@" ;;
    rpi-eeprom-update) fake_rpi_eeprom_update "$@" ;;
    systemd-analyze) fake_systemd_analyze "$@" ;;
    docker) fake_docker "$@" ;;
    findmnt) fake_findmnt "$@" ;;
    lsblk) fake_lsblk "$@" ;;
    cryptsetup) fake_cryptsetup "$@" ;;
    lsinitramfs) fake_lsinitramfs "$@" ;;
    unmkinitramfs) fake_unmkinitramfs "$@" ;;
    uname) fake_uname "$@" ;;
    tailscale) fake_tailscale "$@" ;;
    rpi-eeprom-config) fake_rpi_eeprom_config "$@" ;;
    *)
        echo "fake: unknown command ${cmd}" >&2
        exit 127
        ;;
esac

# the status of the command that was faked (pgrep's answer is its exit status)
exit "$?"
