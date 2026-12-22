#!/bin/bash
#===============================================================================
# File: boot_unlock.sh
# Project: Death Star Pi-hole Setup
# Description: The remote unlock of an encrypted root: what pi-audit.sh checks
#              and what update.sh, setup.sh and remove.sh protect.
#
#              The layout this knows (set up by hand, never by this repo): the
#              root file system is on a LUKS container that /etc/crypttab opens
#              from the initramfs, which joins the tailnet and runs Dropbear so
#              the owner can type the passphrase remotely. Two hooks of the
#              owner's put Tailscale and the encryption modules into the
#              initramfs (DS_UNLOCK_HOOKS).
#
#              Nothing here creates, changes or removes a LUKS container, a
#              key, crypttab or a hook: they are only read. ds_unlock_update_*
#              copy the boot partition's kernel, initramfs, device trees,
#              config.txt and cmdline.txt before a package operation can change
#              them, and put the copies back when the rebuilt image could not
#              unlock the Pi.
#
#              The image is listed with lsinitramfs and unpacked with
#              unmkinitramfs (initramfs-tools), the documented tools for it. An
#              unpacked image holds key material, so it is made in a private
#              temporary directory that is removed before the function returns;
#              only the number of keys and the crypttab's names and sources
#              leave it.
#
#              Should be sourced by other scripts. Prints nothing until called.
#              The ds_unlock_update_* functions report through
#              stack_hardening.sh's _dsh_* helpers.
#
# Target Environment:
#   OS: Raspberry Pi OS aarch64 (Debian 13 "trixie")
#   Host: Raspberry Pi 5 Model B Rev 1.1
#   Shell: bash
#   Dependencies: findmnt, lsblk, initramfs-tools-core; cryptsetup for the header
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# Pipelines in command substitutions are intentional and guarded
# shellcheck disable=SC2312

# A prefix for every file read or written (the tests); empty on a Pi
DS_UNLOCK_ROOT="${DS_UNLOCK_ROOT:-}"

# How a command that needs root is run. The default is direct as root, else "sudo -n"; pi-audit.sh sets its
# run_root, and update.sh and setup.sh set a sudo that may ask for the password
_dsu_sudo_n() {
    if [[ "${EUID}" -eq 0 ]]; then
        "$@"
    else
        sudo -n "$@"
    fi
}
DS_UNLOCK_AS_ROOT=(_dsu_sudo_n)

# The hooks of this layout. initramfs-tools runs only executable hooks: without one of them the next rebuild
# leaves out part of the remote unlock
DS_UNLOCK_HOOKS=("/etc/initramfs-tools/hooks/tailscale" "/etc/initramfs-tools/hooks/pi-encryption-modules")

# Where the boot files are copied before they can be rebuilt. Root only: an initramfs holds the SSH host keys and
# the Tailscale state
DS_UNLOCK_BACKUP_DIR="/var/backups/deathstar-initramfs"
DS_UNLOCK_BACKUPS_KEPT=3

# Set by ds_unlock_inspect: what the image lacks, how many keys it authorizes, and what kind of crypttab source it
# could not compare with the device
DS_UNLOCK_MISSING=()
DS_UNLOCK_KEYS=0
DS_UNLOCK_UNVERIFIED=""

# Set by ds_unlock_update_begin: whether a rebuild is being watched, the boot partition, where the copies are, and
# what was there
DS_UNLOCK_GUARDED=false
DS_UNLOCK_FW=""
DS_UNLOCK_SAVED=""
DS_UNLOCK_SEEN=""

_dsu_path() { printf '%s%s' "${DS_UNLOCK_ROOT}" "$1"; }
_dsu_root() { "${DS_UNLOCK_AS_ROOT[@]}" "$@"; }

# A file's content, read directly when it can be, else as root
_dsu_cat() {
    if [[ -r "$1" ]]; then
        cat "$1"
    else
        _dsu_root cat "$1" </dev/null
    fi
}

# Whether the file exists, looked at as root when the boot partition is mounted for root only
_dsu_is_file() { [[ -f "$1" ]] || _dsu_root test -f "$1" </dev/null 2>/dev/null; }

_dsu_same() {
    if [[ -r "$1" && -r "$2" ]]; then
        cmp -s "$1" "$2"
    else
        _dsu_root cmp -s "$1" "$2" </dev/null 2>/dev/null
    fi
}

#===============================================================================
# Is the root encrypted, and how
#===============================================================================
# The device / is mounted from, without a btrfs subvolume
ds_unlock_root_source() {
    local src
    src="$(findmnt -no SOURCE / 2>/dev/null)" || return 1
    src="${src%%\[*}"
    [[ -n "${src}" ]] || return 1
    printf '%s\n' "${src}"
}

# "<name> <device>": the dm-crypt mapping under / (directly, or below a logical volume) and the device it is
# opened from. Fails when / is not on one
ds_unlock_root_mapping() {
    local src device type name=""
    src="$(ds_unlock_root_source)" || return 1
    while read -r device type; do
        if [[ -n "${name}" ]]; then
            printf '%s %s\n' "${name}" "${device}"
            return 0
        fi
        if [[ "${type}" == "crypt" ]]; then
            name="${device##*/}"
        fi
    done < <(lsblk -snlpo NAME,TYPE "${src}" 2>/dev/null)
    return 1
}

# The entries of /etc/crypttab as "name source keyfile options", without comments
_dsu_crypttab() {
    local file
    file="$(_dsu_path /etc/crypttab)"
    [[ -f "${file}" ]] || return 0
    _dsu_cat "${file}" 2>/dev/null | awk 'NF && $1 !~ /^#/ { print $1, $2, (NF > 2 ? $3 : "none"), $4 }'
}

# The crypttab entry of mapping $1 (nothing when there is none)
ds_unlock_crypttab_entry() {
    _dsu_crypttab | awk -v name="$1" '$1 == name && !done { print; done = 1 }'
}

# The mapping crypttab sets up for /: the one /etc/fstab mounts / from, else one with the initramfs option unless
# fstab names / by its partition or disk (then the early mapping is for something else).
# Prints its name; fails when this machine is not set up for an encrypted root
ds_unlock_expected_mapping() {
    local fstab mounted_from=""
    fstab="$(_dsu_path /etc/fstab)"
    if [[ -f "${fstab}" ]]; then
        mounted_from="$(awk '$1 !~ /^#/ && $2 == "/" && !done { print $1; done = 1 }' "${fstab}")"
    fi
    _dsu_crypttab | awk -v root="${mounted_from}" '
        root == "/dev/mapper/" $1 { mounted = $1 }
        ("," $4 ",") ~ /,initramfs,/ && early == "" { early = $1 }
        END {
            if (root ~ /^(PARTUUID=|PARTLABEL=|\/dev\/(sd|nvme|mmcblk|disk\/by-part(uuid|label)\/))/) early = ""
            name = (mounted != "") ? mounted : early
            if (name == "") exit 1
            print name
        }'
}

# True when this machine has an encrypted root: / is on dm-crypt, or crypttab sets one up
ds_unlock_is_encrypted() {
    ds_unlock_root_mapping >/dev/null || ds_unlock_expected_mapping >/dev/null
}

# The LUKS UUID of device $1: from the header (root), else udev's copy
ds_unlock_luks_uuid() {
    local uuid
    uuid="$(_dsu_root cryptsetup luksUUID "$1" </dev/null 2>/dev/null)" || uuid=""
    if [[ -z "${uuid}" ]]; then
        uuid="$(lsblk -dnpo UUID "$1" 2>/dev/null)" || uuid=""
    fi
    printf '%s\n' "${uuid}"
}

# Whether crypttab source $1 names the device $2, whose LUKS UUID is $3. Returns 0 yes, 1 no, 2 cannot tell
ds_unlock_source_matches() {
    local source="$1" device="$2" uuid="$3" got=""
    case "${source}" in
        UUID=*)
            got="${uuid}"
            source="${source#UUID=}"
            ;;
        /dev/disk/by-uuid/*)
            got="${uuid}"
            source="${source##*/}"
            ;;
        PARTUUID=*)
            got="$(lsblk -dnpo PARTUUID "${device}" 2>/dev/null)" || got=""
            source="${source#PARTUUID=}"
            ;;
        /dev/disk/by-partuuid/*)
            got="$(lsblk -dnpo PARTUUID "${device}" 2>/dev/null)" || got=""
            source="${source##*/}"
            ;;
        # Labels are case-sensitive, so they are compared as they are
        LABEL=* | PARTLABEL=*)
            got="$(lsblk -dnpo "${source%%=*}" "${device}" 2>/dev/null)" || got=""
            [[ -n "${got}" ]] || return 2
            [[ "${got}" == "${source#*=}" ]]
            return
            ;;
        /dev/*)
            got="$(readlink -f "${device}")" || got=""
            source="$(readlink -f "${source}")" || source=""
            ;;
        *) return 2 ;;
    esac
    [[ -n "${got}" ]] || return 2
    [[ "${got,,}" == "${source,,}" ]]
}

# One line per hook that is missing or not executable; fails when there is one
ds_unlock_hook_problems() {
    local hook file rc=0
    for hook in "${DS_UNLOCK_HOOKS[@]}"; do
        file="$(_dsu_path "${hook}")"
        if [[ ! -f "${file}" ]]; then
            printf '%s is missing\n' "${hook}"
            rc=1
        elif [[ ! -x "${file}" ]] && ! _dsu_root test -x "${file}" </dev/null 2>/dev/null; then
            # initramfs-tools runs hooks as root, so one that only root can execute does run
            printf '%s is not executable\n' "${hook}"
            rc=1
        fi
    done
    return "${rc}"
}

#===============================================================================
# The initramfs the firmware loads
#===============================================================================
# The Raspberry Pi boot partition: the directory of config.txt. Fails on other machines
ds_unlock_firmware_dir() {
    local dir
    for dir in /boot/firmware /boot; do
        # shellcheck disable=SC2310  # the answer decides
        if _dsu_is_file "$(_dsu_path "${dir}")/config.txt"; then
            _dsu_path "${dir}"
            printf '\n'
            return 0
        fi
    done
    return 1
}

# The board family the firmware picks the kernel and the config.txt filters by ("pi5" or "pi4"): from the device
# tree's model, not the running kernel; without a known model, from the running kernel's flavour
_dsu_board() {
    local model release
    model="$(tr -d '\0' 2>/dev/null <"$(_dsu_path /proc/device-tree/model)")" || model=""
    case "${model}" in
        *"Pi 5"* | *"Compute Module 5"*)
            echo "pi5"
            return
            ;;
        *"Pi 4"* | *"Compute Module 4"*)
            echo "pi4"
            return
            ;;
        *) ;;
    esac
    release="$(uname -r)"
    case "${release}" in
        *-rpi-2712) echo "pi5" ;;
        *-rpi-v8) echo "pi4" ;;
        *) return 1 ;;
    esac
}

# The kernel flavour Raspberry Pi OS builds for this board ("2712" on a Pi 5, "v8" on a Pi 4)
_dsu_flavour() {
    case "$(_dsu_board)" in
        pi5) echo "2712" ;;
        pi4) echo "v8" ;;
        *) return 1 ;;
    esac
}

# config.txt (stdin) as "<applies><TAB><key><TAB><value>", one line per setting. Conditional filters combine until
# [all]; "this" is this Pi's model filter and "variants" the filters only some boards of its family match. applies is
# yes, no (another model's filter, [none] or [tryboot]) or maybe (a filter that cannot be decided here: a serial
# number, EDID, GPIO, boot variable or such a variant)
# shellcheck disable=SC2016  # an awk program: its $ fields are not shell variables
_DSU_CONFIG_AWK='
BEGIN {
    split("pi0 pi0w pi02 pi1 pi2 pi3 pi3+ pi4 pi400 pi5 pi500 cm1 cm3 cm3+ cm4 cm4s cm5", list, " ")
    for (i in list) models[list[i]] = 1
    split(variants, list2, " ")
    for (i in list2) variant[list2[i]] = 1
}
{ sub(/#.*/, ""); gsub(/\r/, ""); sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "") }
/^$/ { next }
/^\[.*\]$/ {
    filter = tolower(substr($0, 2, length($0) - 2))
    if (filter == "all") { model = ""; none = 0; unknown = 0 }
    else if (filter == "none" || filter == "tryboot") none = 1
    else if (filter in models) model = filter
    else unknown = 1
    next
}
{
    if (none || (this != "" && model != "" && model != this && !(model in variant))) applies = "no"
    else if (unknown || (model != "" && (this == "" || model in variant))) applies = "maybe"
    else applies = "yes"
    if ($1 == "include" || $1 == "initramfs") { key = $1; value = $2 }
    else if ((i = index($0, "=")) > 0) { key = substr($0, 1, i - 1); value = substr($0, i + 1) }
    else next
    sub(/[ \t]+$/, "", key)
    sub(/^[ \t]+/, "", value)
    printf "%s\t%s\t%s\n", applies, key, value
}'

# config.txt of boot partition $1, as _DSU_CONFIG_AWK reads it
_dsu_config() {
    local this="" variants=""
    case "$(_dsu_flavour)" in
        2712) this="pi5" variants="cm5 pi500" ;;
        v8) this="pi4" variants="cm4 cm4s pi400" ;;
        *) ;;
    esac
    _dsu_cat "$1/config.txt" 2>/dev/null | awk -v this="${this}" -v variants="${variants}" "${_DSU_CONFIG_AWK}"
}

# The last value config.txt of boot partition $1 gives $2 in the sections that apply to this Pi
_dsu_config_value() {
    _dsu_config "$1" | awk -F'\t' -v key="$2" '$1 == "yes" && $2 == key { value = $3 } END { print value }'
}

# Settings that make the firmware load other files than the ones audited and guarded here, one line each; fails when
# there is one. An include is not followed: the Pi 5's bootloader does not read included files, older firmware does
ds_unlock_boot_config_problems() {
    local fw problems auto
    fw="$(ds_unlock_firmware_dir)" || return 0
    problems="$(_dsu_config "${fw}" | awk -F'\t' '
        $2 == "include" { print "config.txt includes another file"; next }
        $1 == "no" { next }
        ($2 == "os_prefix" || $2 == "ramfsfile") && $3 != "" { print "config.txt sets " $2; next }
        $2 == "boot_ramdisk" && $3 == "1" { print "config.txt sets boot_ramdisk=1"; next }
        $2 == "initramfs" && $3 ~ /,/ { print "config.txt loads more than one initramfs file"; next }
        $1 == "maybe" && $2 ~ /^(kernel|initramfs|auto_initramfs|cmdline)$/ {
            print "config.txt sets " $2 " under a filter that cannot be decided here"
        }' | sort -u)"
    # autoboot.txt can boot from another partition than this one (A/B updates)
    auto=""
    # shellcheck disable=SC2310  # the answer decides
    if _dsu_is_file "${fw}/autoboot.txt" && ! auto="$(_dsu_cat "${fw}/autoboot.txt" 2>/dev/null)"; then
        problems+="${problems:+$'\n'}autoboot.txt cannot be read"
    fi
    if grep -qE '^[[:space:]]*(boot_partition|tryboot_a_b)[[:space:]]*=' <<<"${auto}"; then
        problems+="${problems:+$'\n'}autoboot.txt selects the boot partition"
    fi
    [[ -n "${problems}" ]] || return 0
    printf '%s\n' "${problems}"
    return 1
}

# The kernel the firmware loads from boot partition $1: config.txt's "kernel" line, else this Pi's default
_dsu_boot_kernel() {
    local kernel
    kernel="$(_dsu_config_value "$1" kernel)"
    if [[ -z "${kernel}" ]]; then
        case "$(_dsu_flavour)" in
            2712)
                kernel="kernel_2712.img"
                # Without it the firmware of a Pi 5 loads the common 64-bit kernel
                # shellcheck disable=SC2310  # the answer decides
                _dsu_is_file "$1/${kernel}" || kernel="kernel8.img"
                ;;
            v8) kernel="kernel8.img" ;;
            *) return 1 ;;
        esac
    fi
    printf '%s/%s\n' "$1" "${kernel}"
}

# The initramfs the firmware loads: config.txt's "initramfs" line, or the one auto_initramfs names after the
# kernel. Fails when config.txt loads none or which one cannot be told. Away from a Pi: the newest initrd.img
ds_unlock_boot_image() {
    local fw value kernel name
    if ! fw="$(ds_unlock_firmware_dir)"; then
        value="$(compgen -G "$(_dsu_path /boot)/initrd.img-*" | sort -V | tail -n 1)"
        [[ -n "${value}" ]] && printf '%s\n' "${value}"
        return
    fi
    value="$(_dsu_config_value "${fw}" initramfs)"
    if [[ -n "${value}" ]]; then
        printf '%s/%s\n' "${fw}" "${value%%,*}"
        return 0
    fi
    [[ "$(_dsu_config_value "${fw}" auto_initramfs)" == "1" ]] || return 1
    kernel="$(_dsu_boot_kernel "${fw}")" || return 1
    # auto_initramfs: next to the kernel, "kernel" in its name replaced by "initramfs" and without its extension
    kernel="${kernel#"${fw}/"}"
    name="${kernel##*/}"
    name="${name%.*}"
    printf '%s/%s%s\n' "${fw}" "${kernel%"${kernel##*/}"}" "${name/#kernel/initramfs}"
}

# The release of the installed kernel (/boot/vmlinuz-<release>) that file $1 is a copy of; fails when it is none
_dsu_installed_release() {
    local file
    # shellcheck disable=SC2310  # the answer decides
    _dsu_is_file "$1" || return 1
    for file in "$(_dsu_path /boot)"/vmlinuz-*; do
        # shellcheck disable=SC2310
        if _dsu_same "${file}" "$1"; then
            printf '%s\n' "${file##*/vmlinuz-}"
            return 0
        fi
    done
    return 1
}

# Prints the name of the kernel the firmware loads when it is not a copy of any installed kernel, as raspi-firmware
# makes it: a copy cut short, or a file put there by hand. Returns 1 when it is one or there is nothing to compare,
# 2 when an installed kernel cannot be read
ds_unlock_stray_kernel() {
    local fw kernel file
    fw="$(ds_unlock_firmware_dir)" || return 1
    kernel="$(_dsu_boot_kernel "${fw}")" || return 1
    compgen -G "$(_dsu_path /boot)/vmlinuz-*" >/dev/null || return 1
    for file in "$(_dsu_path /boot)"/vmlinuz-*; do
        [[ -r "${file}" ]] || _dsu_root true </dev/null 2>/dev/null || return 2
    done
    # shellcheck disable=SC2310  # the answer decides
    ! _dsu_installed_release "${kernel}" >/dev/null || return 1
    printf '%s\n' "${kernel##*/}"
}

# The release of the kernel loaded with initramfs $1, to compare its modules with. On a Raspberry Pi that is the kernel
# the firmware loads, whatever config.txt calls the initramfs; elsewhere initrd.img-<release> names it. Fails when it
# cannot be told
ds_unlock_boot_kernel_release() {
    local name="${1##*/}" fw kernel
    if fw="$(ds_unlock_firmware_dir)"; then
        kernel="$(_dsu_boot_kernel "${fw}")" || return 1
        _dsu_installed_release "${kernel}"
        return
    fi
    [[ "${name}" == initrd.img-* ]] || return 1
    printf '%s\n' "${name#initrd.img-}"
}

# The kernel command line file of boot partition $1: config.txt's "cmdline", else cmdline.txt
_dsu_cmdline_file() {
    local name
    name="$(_dsu_config_value "$1" cmdline)"
    printf '%s/%s\n' "$1" "${name:-cmdline.txt}"
}

# Whether the next boot's kernel command line selects the encrypted root: the root= of its first line (the firmware
# reads no more; the last one wins) must name the file system / is on, by a path to its device, UUID or label. A
# PARTUUID names a partition, so it cannot. Returns 0 yes, 1 no, 2 cannot tell
ds_unlock_cmdline_selects_root() {
    local fw file text root source mapping got
    fw="$(ds_unlock_firmware_dir)" || return 2
    file="$(_dsu_cmdline_file "${fw}")"
    # shellcheck disable=SC2310  # the answer decides
    _dsu_is_file "${file}" || return 1
    text="$(_dsu_cat "${file}" 2>/dev/null)" || return 2
    root="$(awk 'NR == 1 { gsub(/\r/, ""); for (i = 1; i <= NF; i++) if ($i ~ /^root=/) v = substr($i, 6) }
        END { print v }' <<<"${text}")"
    root="${root#\"}"
    root="${root%\"}"
    # The file system / is on now; when / is not on the encrypted mapping, the one crypttab sets up
    if ds_unlock_root_mapping >/dev/null; then
        source="$(ds_unlock_root_source)" || return 2
    else
        mapping="$(ds_unlock_expected_mapping)" || return 2
        source="/dev/mapper/${mapping}"
    fi
    case "${root}" in
        UUID=*)
            got="$(lsblk -dnpo UUID "${source}" 2>/dev/null)" || got=""
            got="${got,,}"
            root="${root#UUID=}"
            root="${root,,}"
            ;;
        LABEL=*)
            got="$(lsblk -dnpo LABEL "${source}" 2>/dev/null)" || got=""
            root="${root#LABEL=}"
            ;;
        /dev/*)
            [[ "${root}" != "${source}" ]] || return 0
            got="$(readlink -m "${source}")"
            root="$(readlink -m "${root}")"
            ;;
        *) return 1 ;;
    esac
    [[ -n "${got}" ]] || return 2
    [[ "${root}" == "${got}" ]]
}

#===============================================================================
# What is inside the image
#===============================================================================
# The paths in initramfs $1, as lsinitramfs lists them. Returns 2 when this machine cannot look (no lsinitramfs
# or no permission), 3 when the image is missing or is not a readable initramfs
ds_unlock_list_image() {
    local list
    command -v lsinitramfs >/dev/null 2>&1 || return 2
    # shellcheck disable=SC2310  # the answer decides
    _dsu_is_file "$1" || return 3
    if [[ -r "$1" ]]; then
        list="$(lsinitramfs "$1" 2>/dev/null)" || return 3
    else
        _dsu_root true </dev/null 2>/dev/null || return 2
        list="$(_dsu_root lsinitramfs "$1" </dev/null 2>/dev/null)" || return 3
    fi
    [[ -n "${list}" ]] || return 3
    printf '%s\n' "${list}"
}

# Runs in a shell of its own (bash -c, as root when the image needs it). Unpacks image $1 into a private directory
# that is removed when the shell exits, and prints "keys <n>" and "crypttab <name> <source>" for each entry of its
# cryptroot/crypttab. dropbear-initramfs writes authorized_keys even when there is no key, so keys are counted.
# dsu_dir is not local: the EXIT trap runs after the function has returned
_dsu_unpack() {
    umask 077
    dsu_dir="$(mktemp -d)" || exit 1
    trap 'rm -rf "${dsu_dir}"' EXIT
    unmkinitramfs "$1" "${dsu_dir}" >/dev/null 2>&1 || exit 1
    printf 'keys %s\n' "$(find "${dsu_dir}" -type f -name authorized_keys -exec cat {} + |
        grep -cE '^([^#[:blank:]].* )?(ssh-(rsa|ed25519)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh[.]com) ')"
    find "${dsu_dir}" -type f -path '*/cryptroot/crypttab' -exec awk 'NF && $1 !~ /^#/ { print "crypttab", $1, $2 }' {} +
}

# The facts _dsu_unpack prints for image $1; fails when it cannot be unpacked
ds_unlock_image_facts() {
    local script
    script="$(declare -f _dsu_unpack); _dsu_unpack \"\$1\""
    if [[ -r "$1" ]]; then
        bash -c "${script}" _ "$1" </dev/null
    else
        _dsu_root bash -c "${script}" _ "$1" </dev/null
    fi
}

# Inspects boot image $1 for what the remote unlock needs; $2 is the mapping it must unlock and $3 the device that
# mapping is on (either may be empty). Sets DS_UNLOCK_MISSING, DS_UNLOCK_KEYS and DS_UNLOCK_UNVERIFIED. Returns 0
# complete, 1 something is missing, 2 this machine cannot look, 3 the image is missing or not a readable initramfs,
# 4 nothing is missing but whether its crypttab source names that device cannot be told
ds_unlock_inspect() {
    local image="$1" mapping="$2" device="$3" list facts keys source="" release match=0 rc=0
    DS_UNLOCK_MISSING=()
    DS_UNLOCK_KEYS=0
    DS_UNLOCK_UNVERIFIED=""
    list="$(ds_unlock_list_image "${image}")" || return
    command -v unmkinitramfs >/dev/null 2>&1 || return 2
    facts="$(ds_unlock_image_facts "${image}")" || rc=$?
    [[ "${rc}" -eq 0 ]] || return 3

    grep -qE '(^|/)s?bin/dropbear$' <<<"${list}" || DS_UNLOCK_MISSING+=("Dropbear")
    grep -qE '(^|/)s?bin/tailscale(d|\.combined)$' <<<"${list}" || DS_UNLOCK_MISSING+=("the Tailscale daemon")
    grep -qE 'tailscale[^[:space:]]*\.state$' <<<"${list}" || DS_UNLOCK_MISSING+=("the Tailscale state")
    grep -qE '(^|/)s?bin/cryptsetup$' <<<"${list}" || DS_UNLOCK_MISSING+=("cryptsetup")
    if ! grep -qE '(^|/)authorized_keys$' <<<"${list}"; then
        DS_UNLOCK_MISSING+=("authorized_keys")
    else
        keys="$(awk '$1 == "keys" { print $2 }' <<<"${facts}")"
        DS_UNLOCK_KEYS="${keys:-0}"
        ((DS_UNLOCK_KEYS > 0)) || DS_UNLOCK_MISSING+=("a key in authorized_keys")
    fi
    if [[ -n "${mapping}" ]]; then
        source="$(awk -v name="${mapping}" '$1 == "crypttab" && $2 == name { print $3 }' <<<"${facts}")"
        if [[ -z "${source}" ]]; then
            DS_UNLOCK_MISSING+=("${mapping} in its cryptroot/crypttab")
        elif [[ -z "${device}" ]]; then
            DS_UNLOCK_UNVERIFIED="/ is not on ${mapping} now"
        else
            ds_unlock_source_matches "${source}" "${device}" "$(ds_unlock_luks_uuid "${device}")" || match=$?
            case "${match}" in
                0) ;;
                1) DS_UNLOCK_MISSING+=("a crypttab source that names ${device}") ;;
                # Its kind only: the value itself is this machine's identifier
                *)
                    case "${source}" in
                        *=*) DS_UNLOCK_UNVERIFIED="a ${source%%=*}= source" ;;
                        *) DS_UNLOCK_UNVERIFIED="a source that cannot be compared" ;;
                    esac
                    ;;
            esac
        fi
    fi
    # A kernel cannot load the modules another kernel's initramfs holds, and without any it cannot reach the disk
    if release="$(ds_unlock_boot_kernel_release "${image}")"; then
        grep -qF "lib/modules/${release}/" <<<"${list}" || DS_UNLOCK_MISSING+=("the modules of the boot kernel (${release})")
    elif ! grep -qE 'lib/modules/[^/]+/.' <<<"${list}"; then
        DS_UNLOCK_MISSING+=("kernel modules")
    fi
    [[ ${#DS_UNLOCK_MISSING[@]} -eq 0 ]] || return 1
    [[ -z "${DS_UNLOCK_UNVERIFIED}" ]] || return 4
}

ds_unlock_missing_text() {
    local text="" item
    for item in "${DS_UNLOCK_MISSING[@]}"; do
        text+="${text:+, }${item}"
    done
    printf '%s' "${text}"
}

# The command that rebuilds the newest installed kernel of this Pi's flavour with its initramfs and copies both to
# the boot partition, so that they cannot get out of step
ds_unlock_rebuild_command() {
    local flavour newest=""
    if flavour="$(_dsu_flavour)"; then
        newest="$(compgen -G "$(_dsu_path /boot)/vmlinuz-*-rpi-${flavour}" | sort -V | tail -n 1)"
    fi
    if [[ -n "${newest}" ]]; then
        printf 'sudo dpkg-reconfigure linux-image-%s' "${newest##*/vmlinuz-}"
    else
        printf 'sudo update-initramfs -u -k all'
    fi
}

#===============================================================================
# Package operations: save the boot files first, check what was rebuilt
#===============================================================================
# The boot partition's files a package operation can replace, and the initramfs $2, the kernel the firmware loads, its
# command line and autoboot.txt, whatever they are called: initramfs images, kernels, device trees, config.txt and
# cmdline.txt. Listed as root when needed; fails when they cannot be listed
_dsu_boot_files() {
    local fw="$1" image="${2:-}" kernel cmdline found file
    local -a list=(find "${fw}" -maxdepth 1 -type f "(" -name "initramfs*" -o -name "kernel*.img" -o -name "*.dtb"
        -o -name config.txt -o -name cmdline.txt ")")
    if [[ -r "${fw}" && -x "${fw}" ]]; then
        found="$("${list[@]}")" || return 1
    else
        found="$(_dsu_root "${list[@]}" </dev/null)" || return 1
    fi
    kernel="$(_dsu_boot_kernel "${fw}")" || kernel=""
    cmdline="$(_dsu_cmdline_file "${fw}")"
    for file in "${image}" "${kernel}" "${cmdline}" "${fw}/autoboot.txt"; do
        # shellcheck disable=SC2310  # the answer decides
        if [[ -n "${file}" ]] && _dsu_is_file "${file}"; then
            found+=$'\n'"${file}"
        fi
    done
    [[ -n "${found}" ]] || return 1
    awk 'NF && !seen[$0]++' <<<"${found}"
}

# A checksum of each of them, to tell whether anything changed. Fails with 2 when they cannot be listed, and with 1
# when one cannot be read
_dsu_boot_state() {
    local list file
    list="$(_dsu_boot_files "$1" "$2")" || return 2
    while IFS= read -r file; do
        if [[ -r "${file}" ]]; then
            sha256sum "${file}" || return 1
        else
            _dsu_root sha256sum "${file}" </dev/null || return 1
        fi
    done <<<"${list}"
}

# Copies the boot files of $1 (with the initramfs $2) into a new directory only root can read, compares every copy
# and prints the directory
_dsu_save_boot_files() {
    local fw="$1" image="$2" list root dir file copy
    list="$(_dsu_boot_files "${fw}" "${image}")" || return 1
    root="$(_dsu_path "${DS_UNLOCK_BACKUP_DIR}")"
    _dsu_root install -d -m 700 "${root}" </dev/null || return 1
    dir="$(_dsu_root mktemp -d "${root}/$(date +%Y%m%d-%H%M%S)-XXXXXX" </dev/null)" || return 1
    while IFS= read -r file; do
        copy="${dir}/${file#"${fw}/"}"
        _dsu_root mkdir -p "${copy%/*}" </dev/null || return 1
        _dsu_root cp "${file}" "${copy}" </dev/null || return 1
        _dsu_root cmp -s "${file}" "${copy}" </dev/null || return 1
    done <<<"${list}"
    printf '%s\n' "${dir}"
}

# Keeps the newest DS_UNLOCK_BACKUPS_KEPT saved sets, and always the one a restore would use
_dsu_prune_saved() {
    local root old
    root="$(_dsu_path "${DS_UNLOCK_BACKUP_DIR}")"
    while IFS= read -r old; do
        [[ "${old}" == "${DS_UNLOCK_SAVED}" ]] || _dsu_root rm -rf "${old}" </dev/null
    done < <(_dsu_root find "${root}" -mindepth 1 -maxdepth 1 -type d -name '????????-??????-??????' </dev/null |
        sort -r | tail -n "+$((DS_UNLOCK_BACKUPS_KEPT + 1))")
}

# Puts the saved files in $1 back on the boot partition $2, by a rename where there is room for a second copy,
# and compares every one. An autoboot.txt or kernel_2712.img that was not there before is removed. Fails when the
# saved files cannot be listed, so that nothing restored is never success
_dsu_restore_boot_files() {
    local saved="$1" fw="$2" list file name target temp rc=0
    list="$(_dsu_root find "${saved}" -type f </dev/null)" || return 1
    [[ -n "${list}" ]] || return 1
    # New ones would change what boots: autoboot.txt picks the partition, and a Pi 5 loads kernel_2712.img in
    # preference to kernel8.img
    for name in autoboot.txt kernel_2712.img; do
        # shellcheck disable=SC2310  # the answer decides
        if ! grep -qxF "${saved}/${name}" <<<"${list}" && _dsu_is_file "${fw}/${name}"; then
            if _dsu_root rm -f "${fw}/${name}" </dev/null && ! _dsu_is_file "${fw}/${name}"; then
                _dsh_info "Removed ${fw}/${name}, which was not there before"
            else
                rc=1
            fi
        fi
    done
    while IFS= read -r file; do
        target="${fw}/${file#"${saved}/"}"
        temp="${target%/*}/.${target##*/}.restoring"
        if _dsu_root cmp -s "${file}" "${target}" </dev/null; then
            continue
        fi
        if _dsu_root cp "${file}" "${temp}" </dev/null && _dsu_root cmp -s "${file}" "${temp}" </dev/null; then
            _dsu_root mv -f "${temp}" "${target}" </dev/null || rc=1
        else
            # No room for a second copy: writing over the file frees its space first
            _dsu_root rm -f "${temp}" </dev/null
            _dsu_root cp "${file}" "${target}" </dev/null || rc=1
        fi
        _dsu_root cmp -s "${file}" "${target}" </dev/null || rc=1
    done <<<"${list}"
    _dsu_root sync </dev/null || true
    return "${rc}"
}

# After a package operation: the kernel the firmware loads must be a copy of an installed one, or still the saved
# one. A copy cut short (a full boot partition) is neither
_dsu_boot_kernel_intact() {
    local kernel rc=0
    # shellcheck disable=SC2310  # the status is the answer
    ds_unlock_stray_kernel >/dev/null || rc=$?
    [[ "${rc}" -ne 1 ]] || return 0
    kernel="$(_dsu_boot_kernel "$1")" || return 0
    # shellcheck disable=SC2310
    _dsu_same "${kernel}" "${DS_UNLOCK_SAVED}/${kernel#"$1/"}"
}

# Before a package operation that can rebuild the initramfs. Without an encrypted root it does nothing and returns
# 0. On an encrypted one it checks the hooks and the boot image and saves the boot files; it returns 1, having said
# why, when the operation must not run
ds_unlock_update_begin() {
    local mapping="" device="" problems line fw image state saved stray rc=0
    DS_UNLOCK_GUARDED=false
    ds_unlock_is_encrypted || return 0

    _dsh_info "🔐 Encrypted root: checking the remote unlock before anything can rebuild the initramfs..."
    if ! problems="$(ds_unlock_hook_problems)"; then
        while IFS= read -r line; do
            _dsh_err "${line}"
        done <<<"${problems}"
        _dsh_err "Stopped before changing anything: an initramfs rebuilt now would leave out part of the remote unlock"
        _dsh_fix "Restore the hook or make it executable (sudo chmod +x <hook>), check with ./pi-audit.sh and run this again"
        return 1
    fi
    if ! problems="$(ds_unlock_boot_config_problems)"; then
        while IFS= read -r line; do
            _dsh_err "${line}"
        done <<<"${problems}"
        _dsh_err "Stopped before changing anything: which files the firmware boots cannot be told, so they cannot be protected"
        _dsh_fix "Use plain boot settings (auto_initramfs=1 or one initramfs line; no include, os_prefix or filtered boot settings)"
        return 1
    fi
    if ! fw="$(ds_unlock_firmware_dir)" || ! image="$(ds_unlock_boot_image)"; then
        _dsh_err "Stopped before changing anything: cannot tell which initramfs this machine boots (config.txt on a Raspberry Pi boot partition)"
        return 1
    fi
    # As they are before the checks: whatever rewrites them while they are checked and copied is caught below
    if ! state="$(_dsu_boot_state "${fw}" "${image}")"; then
        _dsh_err "Stopped before changing anything: could not save the boot files under ${DS_UNLOCK_BACKUP_DIR} (they cannot all be read)"
        return 1
    fi
    read -r mapping device < <(ds_unlock_root_mapping) || true
    if [[ -z "${mapping}" ]]; then
        mapping="$(ds_unlock_expected_mapping)" || mapping=""
    fi
    ds_unlock_inspect "${image}" "${mapping}" "${device}" || rc=$?
    case "${rc}" in
        0) ;;
        1)
            _dsh_err "Stopped before changing anything: the current boot image already lacks $(ds_unlock_missing_text)"
            _dsh_fix "Do not reboot yet. Fix that, rebuild with: $(ds_unlock_rebuild_command) and check with ./pi-audit.sh"
            return 1
            ;;
        4)
            _dsh_err "Stopped before changing anything: whether the current boot image's ${mapping} entry opens ${device:-its container} cannot be told (${DS_UNLOCK_UNVERIFIED})"
            _dsh_fix "Use UUID= for ${mapping} in /etc/crypttab, rebuild with: $(ds_unlock_rebuild_command) and check with ./pi-audit.sh"
            return 1
            ;;
        *)
            _dsh_err "Stopped before changing anything: ${image} could not be inspected (lsinitramfs, initramfs-tools-core)"
            return 1
            ;;
    esac
    rc=0
    ds_unlock_cmdline_selects_root || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        _dsh_err "Stopped before changing anything: the kernel command line's root= does not select the encrypted root (or that cannot be told)"
        _dsh_fix "Set root= in cmdline.txt on the boot partition to the file system of the encrypted root (findmnt -no SOURCE /)"
        return 1
    fi
    if ! saved="$(_dsu_save_boot_files "${fw}" "${image}")"; then
        _dsh_err "Stopped before changing anything: could not save the boot files under ${DS_UNLOCK_BACKUP_DIR}"
        return 1
    fi
    # shellcheck disable=SC2310  # the state is compared, not checked
    if [[ "$(_dsu_boot_state "${fw}" "${image}")" != "${state}" ]]; then
        _dsh_err "Stopped before changing anything: the boot files changed while they were checked (another package run?)"
        _dsh_fix "Run this again once it has finished"
        return 1
    fi
    DS_UNLOCK_SEEN="${state}"
    DS_UNLOCK_FW="${fw}"
    DS_UNLOCK_SAVED="${saved}"
    DS_UNLOCK_GUARDED=true
    _dsu_prune_saved
    _dsh_ok "The boot image can unlock this Pi (${DS_UNLOCK_KEYS} authorized key(s)); the boot files are saved to ${saved}"
    if stray="$(ds_unlock_stray_kernel)"; then
        _dsh_warn "${stray} on the boot partition is not a copy of any installed kernel (a copy cut short?): check before any reboot"
        _dsh_fix "This copies the newest installed kernel and its initramfs again: $(ds_unlock_rebuild_command)"
    fi
}

# After a package operation: when the boot files changed, the rebuilt image, the kernel, the boot settings and the
# kernel command line are inspected as the audit does it, and ones that could not unlock or boot the Pi are replaced
# by the saved files. Returns 1 then
ds_unlock_update_verify() {
    local mapping="" device="" fw image="" state="" saved problems="" reason="" rc=0
    [[ "${DS_UNLOCK_GUARDED}" == "true" ]] || return 0
    fw="${DS_UNLOCK_FW}"
    if ds_unlock_firmware_dir >/dev/null; then
        image="$(ds_unlock_boot_image)" || image=""
    fi
    state="$(_dsu_boot_state "${fw}" "${image}")" || rc=$?
    case "${rc}" in
        0) [[ "${state}" != "${DS_UNLOCK_SEEN}" ]] || return 0 ;;
        1) reason="A boot file cannot be read, so the boot files are not trusted" ;;
        # They cannot be listed: what can still be checked is checked
        *) state="" ;;
    esac
    rc=0

    _dsh_info "🔐 The boot partition's files changed: inspecting the initramfs, kernel and boot settings..."
    read -r mapping device < <(ds_unlock_root_mapping) || true
    if [[ -z "${mapping}" ]]; then
        mapping="$(ds_unlock_expected_mapping)" || mapping=""
    fi
    if [[ -n "${reason}" ]]; then
        :
    elif ! problems="$(ds_unlock_boot_config_problems)"; then
        reason="Which files the firmware boots can no longer be told: ${problems//$'\n'/; }"
    elif [[ -n "${image}" ]]; then
        ds_unlock_inspect "${image}" "${mapping}" "${device}" || rc=$?
        case "${rc}" in
            0) ;;
            1) reason="The rebuilt boot image cannot unlock this Pi: it lacks $(ds_unlock_missing_text)" ;;
            4) reason="Whether the rebuilt boot image's ${mapping} entry opens ${device:-its container} cannot be told (${DS_UNLOCK_UNVERIFIED}), so it is not trusted" ;;
            *) reason="The rebuilt boot image cannot be inspected, so it is not trusted" ;;
        esac
    else
        reason="Which initramfs the firmware loads cannot be told, so it is not trusted"
    fi
    # shellcheck disable=SC2310  # the answer decides
    if [[ -z "${reason}" ]] && ! _dsu_boot_kernel_intact "${fw}"; then
        reason="The boot partition's kernel is not a copy of any installed kernel (a copy cut short?), so it is not trusted"
    fi
    # shellcheck disable=SC2310
    if [[ -z "${reason}" ]] && ! ds_unlock_cmdline_selects_root; then
        reason="The kernel command line's root= no longer selects the encrypted root (or that cannot be told)"
    fi
    if [[ -z "${reason}" ]]; then
        # What was just verified is what a later failure goes back to, unless something rewrote it meanwhile
        saved="$(_dsu_save_boot_files "${fw}" "${image}")" || saved=""
        # shellcheck disable=SC2310  # the state is compared, not checked
        if [[ -n "${state}" && "$(_dsu_boot_state "${fw}" "${image}")" != "${state}" ]]; then
            _dsh_err "The boot files changed while they were checked (another package run?), so they are not verified"
            DS_UNLOCK_SEEN=""
            return 1
        elif [[ -z "${saved}" ]]; then
            _dsh_warn "Could not save the rebuilt boot files: a later failure goes back to those saved before"
        else
            DS_UNLOCK_SAVED="${saved}"
            _dsu_prune_saved
        fi
        DS_UNLOCK_SEEN="${state}"
        _dsh_ok "The rebuilt boot image can unlock this Pi (${DS_UNLOCK_KEYS} authorized key(s))"
        return 0
    fi

    DS_UNLOCK_GUARDED=false
    _dsh_err "${reason}"
    if _dsu_restore_boot_files "${DS_UNLOCK_SAVED}" "${fw}"; then
        _dsh_ok "The previous boot files are back on ${fw}: the next boot unlocks as before"
    else
        _dsh_err "THE PREVIOUS FILES COULD NOT BE PUT BACK - DO NOT REBOOT until this is fixed"
        _dsh_fix "sudo cp -r ${DS_UNLOCK_SAVED}/. ${fw}/ && sync (and delete autoboot.txt or kernel_2712.img from ${fw} if ${DS_UNLOCK_SAVED} has none)"
    fi
    _dsh_fix "Fix what broke it (the hooks, Dropbear's initramfs config, cmdline.txt, a full boot partition), then rebuild kernel and initramfs together: $(ds_unlock_rebuild_command)"
    return 1
}
