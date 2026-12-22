#!/bin/bash
#===============================================================================
# File: unlock.sh
# Project: Death Star Pi-hole Setup
# Description: A stand-in for an encrypted Raspberry Pi 5 with the remote unlock
#              that lib/boot_unlock.sh knows, for audit-tests.sh, unlock-tests.sh
#              and remove-tests.sh: crypttab, fstab, the two hooks, the boot
#              partition, the pull-backup account and what the fakes of
#              tests/fixtures/fake-commands.sh answer. Every value is made up.
#
# Usage: source it after lib/harness.sh (it is not run on its own).
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

UNLOCK_UUID="0f0f0f0f-1111-2222-3333-444444444444"
UNLOCK_KERNEL="6.12.47+rpt-rpi-2712"
# The fakes the layout needs
# shellcheck disable=SC2034  # read by the suites
UNLOCK_FAKES=(findmnt lsblk cryptsetup lsinitramfs unmkinitramfs uname rpi-eeprom-config getent passwd)

# unlock_image <file> [part to leave out]...: a stand-in initramfs, the paths lsinitramfs lists and "#file <path>
# <line>" lines that unmkinitramfs turns into files. Parts: dropbear tailscaled state cryptsetup keys-file
# (no authorized_keys) keys (an empty one) crypttab, modules (those of another kernel instead) and tree (no
# module tree at all). UNLOCK_IMAGE_SOURCE is the source in the image's crypttab
unlock_image() {
    local file="$1" omit keys="root-Abc123/.ssh/authorized_keys" release="${UNLOCK_KERNEL}"
    shift
    omit=" $* "
    [[ "${omit}" != *" modules "* ]] || release="6.1.0+rpt-rpi-2712"
    mkdir -p "${file%/*}"
    {
        echo "usr/sbin"
        [[ "${omit}" == *" dropbear "* ]] || echo "usr/sbin/dropbear"
        [[ "${omit}" == *" tailscaled "* ]] || echo "usr/sbin/tailscaled"
        [[ "${omit}" == *" state "* ]] || echo "var/lib/tailscale/tailscaled.state"
        [[ "${omit}" == *" cryptsetup "* ]] || echo "usr/sbin/cryptsetup"
        [[ "${omit}" == *" tree "* ]] || echo "usr/lib/modules/${release}/kernel/drivers/md/dm-crypt.ko.xz"
        if [[ "${omit}" != *" keys-file "* ]]; then
            echo "${keys}"
            echo "#file ${keys} # the owner's keys"
            if [[ "${omit}" != *" keys "* ]]; then
                echo "#file ${keys} ssh-ed25519 AAAAFAKEUNLOCKKEYONE owner-laptop"
                echo "#file ${keys} no-port-forwarding ssh-ed25519 AAAAFAKEUNLOCKKEYTWO owner-phone"
            fi
        fi
        if [[ "${omit}" != *" crypttab "* ]]; then
            echo "cryptroot/crypttab"
            echo "#file cryptroot/crypttab cryptroot ${UNLOCK_IMAGE_SOURCE:-UUID=${UNLOCK_UUID}} none luks,initramfs"
        fi
    } >"${file}"
}

# unlock_luks_json [keyslots] [cipher] [KDF of the last keyslot]: cryptsetup luksDump --dump-json-metadata
# shellcheck disable=SC2120  # the suites pass the arguments
unlock_luks_json() {
    local slots="${1:-2}" cipher="${2:-aes-xts-plain64}" last="${3:-argon2id}" i kdf list="" ids=""
    for ((i = 0; i < slots; i++)); do
        kdf="argon2id"
        ((i == slots - 1)) && kdf="${last}"
        list+="${list:+,}\"${i}\":{\"type\":\"luks2\",\"key_size\":64,\"kdf\":{\"type\":\"${kdf}\"}}"
        ids+="${ids:+,}\"${i}\""
    done
    printf '{"keyslots":{%s},"tokens":{},' "${list}"
    printf '"segments":{"0":{"type":"crypt","offset":"16777216","size":"dynamic","encryption":"%s"}},' "${cipher}"
    printf '"digests":{"0":{"type":"pbkdf2","keyslots":[%s],"segments":["0"]}},"config":{}}\n' "${ids}"
}

# unlock_layout <root> <fake state>: the healthy layout
unlock_layout() {
    local root="$1" state="$2" fw hook
    fw="${root}/boot/firmware"
    mkdir -p "${root}/etc/initramfs-tools/hooks" "${root}/proc/device-tree" "${fw}" "${state}"
    printf 'cryptroot UUID=%s none luks,initramfs\n' "${UNLOCK_UUID}" >"${root}/etc/crypttab"
    printf '/dev/mapper/cryptroot / ext4 defaults,noatime 0 1\n' >"${root}/etc/fstab"
    for hook in tailscale pi-encryption-modules; do
        printf '#!/bin/sh\nexit 0\n' >"${root}/etc/initramfs-tools/hooks/${hook}"
        chmod 755 "${root}/etc/initramfs-tools/hooks/${hook}"
    done
    printf 'auto_initramfs=1\n' >"${fw}/config.txt"
    printf 'console=tty1 root=/dev/mapper/cryptroot rootfstype=ext4 rootwait\n' >"${fw}/cmdline.txt"
    echo "kernel ${UNLOCK_KERNEL}" >"${fw}/kernel_2712.img"
    echo "kernel ${UNLOCK_KERNEL}" >"${root}/boot/vmlinuz-${UNLOCK_KERNEL}"
    echo "device tree" >"${fw}/bcm2712-rpi-5-b.dtb"
    unlock_image "${fw}/initramfs_2712"
    printf 'Raspberry Pi 5 Model B Rev 1.1\0' >"${root}/proc/device-tree/model"

    echo /dev/mapper/cryptroot >"${state}/findmnt.source"
    printf '%s\n' "/dev/mapper/cryptroot crypt" "/dev/nvme0n1p2 part" "/dev/nvme0n1 disk" >"${state}/lsblk.tree"
    echo "${UNLOCK_UUID}" >"${state}/luks.uuid"
    echo 2 >"${state}/luks.version"
    unlock_luks_json >"${state}/luks.dump.json"
    printf '[all]\nBOOT_UART=1\nBOOT_ORDER=0xf146\n' >"${state}/eeprom-config"
    echo "${UNLOCK_KERNEL}" >"${state}/uname.r"
}

# unlock_backup_user <root> <fake state> [authorized_keys line]...: the pull-backup account, locked; without a line
# its one key has both restrictions
unlock_backup_user() {
    local root="$1" state="$2"
    shift 2
    echo "pi-backup:x:995:995::/var/lib/pi-backup:/bin/sh" >"${state}/getent.pi-backup"
    echo L >"${state}/passwd.status.pi-backup"
    mkdir -p "${root}/var/lib/pi-backup/.ssh"
    if [[ $# -eq 0 ]]; then
        set -- 'restrict,command="/usr/local/bin/backup-read",from="192.0.2.10" ssh-ed25519 AAAAFAKEBACKUPKEY backup-host'
    fi
    printf '%s\n' "$@" >"${root}/var/lib/pi-backup/.ssh/authorized_keys"
}
