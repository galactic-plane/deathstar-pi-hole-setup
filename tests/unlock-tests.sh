#!/bin/bash
#===============================================================================
# File: unlock-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of what protects the remote unlock of an encrypted root
#              (lib/boot_unlock.sh) when update.sh, setup.sh and remove.sh run
#              package operations, that an unencrypted machine behaves as
#              before, of the Ansible version floor of update.sh and setup.sh
#              and of the pinned PADD.
#
#              The scripts run main unconditionally, so they are never
#              sourced: their functions are cut out with sed. sudo is a
#              stand-in that logs every call; apt is a function that rebuilds
#              the boot files as the scenario says. The encrypted layout is in
#              tests/lib/unlock.sh.
#
# Usage: ./tests/unlock-tests.sh   (run by integrity-check.sh; changes nothing)
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# The variables belong to the harness, the fixture and the code under test; the mocks are
# called by that code, not here; command substitutions in assertions are compared, never checked
# shellcheck disable=SC2034,SC2154,SC2312,SC2317

T_NAME="unlock"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib/unlock.sh"

export FAKE_STATE="${T_TMP}/state"
export HOME="${T_TMP}/home"
t_fake_commands "${UNLOCK_FAKES[@]}"

# shellcheck disable=SC1091
source "${T_PI}/lib/stack_hardening.sh"
# shellcheck disable=SC1091
source "${T_PI}/lib/boot_unlock.sh"

ROOT="${T_TMP}/root"
FW="${ROOT}/boot/firmware"
SAVED="${ROOT}/var/backups/deathstar-initramfs"
LOG="${T_TMP}/log"
export DS_UNLOCK_ROOT="${ROOT}"
DS_UNLOCK_AS_ROOT=(sudo)

print_status() { echo "STATUS: $*"; }
print_success() { echo "OK: $*"; }
print_warning() { echo "WARN: $*"; }
print_error() { echo "ERR: $*"; }

# Every call is logged; apt is the stand-in below, reboot never happens, anything else runs, marked as run by root.
# SUDO_FAILS is a glob for calls that fail. ROOT_ONLY is a directory closed to everyone but a command run through
# sudo, as a boot partition mounted for root only is
sudo() {
    echo "sudo $*" >>"${LOG}"
    # shellcheck disable=SC2053  # a glob on purpose
    [[ -z "${SUDO_FAILS:-}" || "$*" != ${SUDO_FAILS} ]] || return 1
    case "$1" in
        apt | apt-get) fake_apt "${@:2}" ;;
        ln | reboot | shutdown | poweroff) return 0 ;;
        *)
            local rc=0
            [[ -z "${ROOT_ONLY:-}" ]] || chmod 755 "${ROOT_ONLY}"
            FAKE_AS_ROOT=1 "$@" || rc=$?
            [[ -z "${ROOT_ONLY:-}" ]] || chmod 000 "${ROOT_ONLY}"
            return "${rc}"
            ;;
    esac
}

# What the package operation does to the boot files (APT_DOES, a function name)
fake_apt() {
    [[ "$1" != "update" ]] || return 0
    [[ -z "${APT_DOES:-}" ]] || "${APT_DOES}"
}
rebuild_good() {
    unlock_image "${FW}/initramfs_2712"
    echo "usr/sbin/newer" >>"${FW}/initramfs_2712"
}
rebuild_without_dropbear() {
    unlock_image "${FW}/initramfs_2712" dropbear
    echo "kernel rebuilt" >"${FW}/kernel_2712.img"
}
rebuild_without_modules() {
    unlock_image "${FW}/initramfs_2712" tree
    echo "usr/sbin/newer" >>"${FW}/initramfs_2712"
}

new_env() {
    rm -rf "${ROOT}" "${FAKE_STATE}" "${HOME}"
    mkdir -p "${HOME}"
    unlock_layout "${ROOT}" "${FAKE_STATE}"
    cp "${FW}/initramfs_2712" "${T_TMP}/initramfs.orig"
    cp "${FW}/kernel_2712.img" "${T_TMP}/kernel.orig"
    cp "${FW}/cmdline.txt" "${T_TMP}/cmdline.orig"
    cp "${FW}/config.txt" "${T_TMP}/config.orig"
    : >"${LOG}"
    APT_DOES="" SUDO_FAILS="" ROOT_ONLY=""
    DS_UNLOCK_GUARDED=false DS_UNLOCK_SAVED=""
}

# The same Pi without encryption
plain_env() {
    new_env
    rm -f "${ROOT}/etc/crypttab" "${ROOT}/etc/initramfs-tools/hooks/"*
    printf 'PARTUUID=0a1b2c3d-02 / ext4 defaults,noatime 0 1\n' >"${ROOT}/etc/fstab"
    echo /dev/nvme0n1p2 >"${FAKE_STATE}/findmnt.source"
    printf '%s\n' "/dev/nvme0n1p2 part" "/dev/nvme0n1 disk" >"${FAKE_STATE}/lsblk.tree"
}

originals_are_back() {
    cmp -s "${FW}/initramfs_2712" "${T_TMP}/initramfs.orig" && cmp -s "${FW}/kernel_2712.img" "${T_TMP}/kernel.orig"
}

begin() { ds_unlock_update_begin >"${T_TMP}/out" 2>&1; }
verify() { ds_unlock_update_verify >"${T_TMP}/out" 2>&1; }

#===============================================================================
t_section "without an encrypted root nothing changes"
#===============================================================================
plain_env
t_ok "begin succeeds" begin
t_eq "and watches nothing" "${DS_UNLOCK_GUARDED}" false
t_eq "with no output" "$(<"${T_TMP}/out")" ""
t_eq "and no sudo at all" "$(<"${LOG}")" ""
t_not "nothing is saved" test -e "${SAVED}"
rebuild_without_dropbear
t_ok "and verify after a rebuild does not look either" verify
t_eq "still with no sudo" "$(<"${LOG}")" ""

#===============================================================================
t_section "before a package operation: hooks, the current image and a copy of the boot files"
#===============================================================================
new_env
t_ok "begin succeeds" begin
t_eq "and watches the rebuild" "${DS_UNLOCK_GUARDED}" true
saved="${DS_UNLOCK_SAVED}"
t_ok "the initramfs is saved" cmp -s "${saved}/initramfs_2712" "${FW}/initramfs_2712"
t_ok "with its kernel" cmp -s "${saved}/kernel_2712.img" "${FW}/kernel_2712.img"
t_ok "and the device tree" cmp -s "${saved}/bcm2712-rpi-5-b.dtb" "${FW}/bcm2712-rpi-5-b.dtb"
t_eq "only root can read the copies" "$(stat -c %a "${SAVED}")" 700
t_ok "verify without a rebuild passes" verify
t_eq "and does not inspect again" "$(<"${T_TMP}/out")" ""
for hook in tailscale pi-encryption-modules; do
    new_env
    rm -f "${ROOT}/etc/initramfs-tools/hooks/${hook}"
    t_not "a missing ${hook} hook stops it" begin
    t_has "naming ${hook}" "$(<"${T_TMP}/out")" "${hook} is missing"
    t_not "before anything is saved" test -e "${SAVED}"
done
new_env
chmod 644 "${ROOT}/etc/initramfs-tools/hooks/tailscale"
t_not "a hook that is not executable stops it" begin
t_has "saying so" "$(<"${T_TMP}/out")" "tailscale is not executable"
new_env
unlock_image "${FW}/initramfs_2712" dropbear
t_not "an image that already cannot unlock stops it" begin
t_has "saying what is missing" "$(<"${T_TMP}/out")" "already lacks Dropbear"

#===============================================================================
t_section "after a rebuild: the image is inspected, and a broken one is replaced by the saved files"
#===============================================================================
new_env
begin
rebuild_without_dropbear
t_not "verify fails" verify
t_has "saying why" "$(<"${T_TMP}/out")" "it lacks Dropbear"
t_ok "the previous initramfs and kernel are back, byte for byte" originals_are_back
t_has "with the command that rebuilds both" "$(<"${T_TMP}/out")" "sudo dpkg-reconfigure linux-image-${UNLOCK_KERNEL}"
t_not "no temporary file is left" compgen -G "${FW}/.*.restoring"
new_env
begin
echo CORRUPT >"${FW}/initramfs_2712"
t_not "an unreadable rebuilt image fails too" verify
t_ok "and is replaced" originals_are_back
new_env
begin
rebuild_good
cp "${FW}/initramfs_2712" "${T_TMP}/initramfs.new"
t_ok "a good rebuild passes" verify
t_ok "and stays" cmp -s "${FW}/initramfs_2712" "${T_TMP}/initramfs.new"
rebuild_without_dropbear
t_not "a later broken rebuild fails" verify
t_ok "and goes back to the verified image" cmp -s "${FW}/initramfs_2712" "${T_TMP}/initramfs.new"
new_env
begin
rebuild_without_dropbear
SUDO_FAILS="cp ${SAVED}/*"
t_not "a restore that cannot be done fails" verify
t_has "and says not to reboot" "$(<"${T_TMP}/out")" "DO NOT REBOOT"
new_env
cp "${FW}/config.txt" "${T_TMP}/config.orig"
begin
rebuild_without_dropbear
echo "initramfs other.img followkernel" >>"${FW}/config.txt"
t_not "a config.txt changed with the image fails" verify
t_ok "and goes back with it" cmp -s "${FW}/config.txt" "${T_TMP}/config.orig"

#===============================================================================
t_section "whatever config.txt calls the initramfs, and however the boot partition is mounted"
#===============================================================================
new_env
mkdir -p "${FW}/os"
mv "${FW}/initramfs_2712" "${FW}/os/initrd-custom"
printf 'initramfs os/initrd-custom followkernel\n' >"${FW}/config.txt"
t_ok "a custom initramfs: begin succeeds" begin
unlock_image "${FW}/os/initrd-custom" dropbear
t_not "a broken rebuild of it fails" verify
t_ok "and it is put back" cmp -s "${FW}/os/initrd-custom" "${T_TMP}/initramfs.orig"
new_env
chmod 000 "${FW}"
ROOT_ONLY="${FW}"
t_ok "a boot partition only root can read: begin succeeds" begin
chmod 755 "${FW}"
t_ok "with the initramfs it loads saved" cmp -s "${DS_UNLOCK_SAVED}/initramfs_2712" "${FW}/initramfs_2712"
rebuild_without_dropbear
chmod 000 "${FW}"
t_not "a broken rebuild there fails" verify
chmod 755 "${FW}"
t_ok "and the files are put back" originals_are_back
ROOT_ONLY=""

#===============================================================================
t_section "a listing that fails is never taken for an empty one"
#===============================================================================
new_env
(
    find() {
        [[ "$1" != "${FW}" ]] || return 1
        command find "$@"
    }
    begin
)
t_eq "a boot partition that cannot be listed: begin stops" "$?" 1
t_has "saying why" "$(<"${T_TMP}/out")" "could not save the boot files"
new_env
begin
rebuild_good
find() {
    [[ "$1" != "${FW}" ]] || return 1
    command find "$@"
}
t_ok "a rebuild that is good but cannot be saved passes" verify
unset -f find
t_has "saying so" "$(<"${T_TMP}/out")" "Could not save the rebuilt boot files"
rebuild_without_dropbear
t_not "a later broken one fails" verify
t_ok "and goes back to the files that were saved, not to an empty set" originals_are_back
new_env
begin
rebuild_without_dropbear
SUDO_FAILS="find ${SAVED}/*"
t_not "saved files that cannot be listed: verify fails" verify
t_has "and says not to reboot" "$(<"${T_TMP}/out")" "DO NOT REBOOT"
t_lacks "not that the files are back" "$(<"${T_TMP}/out")" "previous boot files are back"

#===============================================================================
t_section "the kernel the firmware loads is a copy of an installed one"
#===============================================================================
new_env
begin
rebuild_good
echo "kern" >"${FW}/kernel_2712.img"
t_not "a kernel cut short fails, however good the initramfs" verify
t_has "saying why" "$(<"${T_TMP}/out")" "not a copy of any installed kernel"
t_ok "and the previous files are back" originals_are_back
new_env
begin
newer="6.12.62+rpt-rpi-2712"
echo "kernel ${newer}" >"${ROOT}/boot/vmlinuz-${newer}"
cp "${ROOT}/boot/vmlinuz-${newer}" "${FW}/kernel_2712.img"
UNLOCK_KERNEL="${newer}" unlock_image "${FW}/initramfs_2712"
t_ok "a kernel upgrade with its own initramfs passes" verify
new_env
echo "kern" >"${FW}/kernel_2712.img"
cp "${FW}/kernel_2712.img" "${T_TMP}/kernel.orig"
t_ok "a kernel that already matched nothing is warned about, not refused" begin
t_has "naming it" "$(<"${T_TMP}/out")" "kernel_2712.img on the boot partition is not a copy of any installed kernel"
rebuild_good
t_ok "and an operation that leaves it alone passes" verify

#===============================================================================
t_section "how many copies are kept"
#===============================================================================
new_env
for stamp in 20250101-000000 20250102-000000 20250103-000000 20250104-000000; do
    mkdir -p "${SAVED}/${stamp}-aaaaaa"
done
begin
t_eq "the newest three" "$(find "${SAVED}" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" 3
t_ok "with the one just made" test -f "${DS_UNLOCK_SAVED}/initramfs_2712"
new_env
for stamp in 20990101-000000 20990102-000000 20990103-000000; do
    mkdir -p "${SAVED}/${stamp}-aaaaaa"
done
begin
t_ok "the copy a restore would use is kept whatever the other names say" test -f "${DS_UNLOCK_SAVED}/initramfs_2712"

#===============================================================================
t_section "the image must hold the boot kernel's modules, even when it holds none at all"
#===============================================================================
new_env
unlock_image "${FW}/initramfs_2712" tree
t_not "an image without any module tree stops it" begin
t_has "naming the kernel" "$(<"${T_TMP}/out")" "already lacks the modules of the boot kernel (${UNLOCK_KERNEL})"
new_env
begin
rebuild_without_modules
t_not "a rebuild without any module tree fails" verify
t_ok "and is replaced" originals_are_back
new_env
echo "kern" >"${FW}/kernel_2712.img"
unlock_image "${FW}/initramfs_2712" tree
t_not "with a kernel that matches no installed one, some module tree is still needed" begin
t_has "saying so" "$(<"${T_TMP}/out")" "already lacks kernel modules"

#===============================================================================
t_section "the modules are the boot kernel's, whatever config.txt calls the initramfs"
#===============================================================================
OLD_RELEASE="6.1.0+rpt-rpi-2712"
NEWER="6.12.62+rpt-rpi-2712"
new_env
printf 'initramfs initrd.img-%s followkernel\n' "${OLD_RELEASE}" >>"${FW}/config.txt"
unlock_image "${FW}/initrd.img-${OLD_RELEASE}" modules
t_not "an initramfs of an older release beside an upgraded kernel stops it" begin
t_has "naming the boot kernel" "$(<"${T_TMP}/out")" "already lacks the modules of the boot kernel (${UNLOCK_KERNEL})"
new_env
printf 'initramfs initrd.img-%s followkernel\n' "${UNLOCK_KERNEL}" >>"${FW}/config.txt"
unlock_image "${FW}/initrd.img-${UNLOCK_KERNEL}"
t_ok "one with the boot kernel's modules passes" begin
echo "kernel ${NEWER}" >"${ROOT}/boot/vmlinuz-${NEWER}"
cp "${ROOT}/boot/vmlinuz-${NEWER}" "${FW}/kernel_2712.img"
t_not "a kernel upgrade that leaves it behind fails" verify
t_ok "and the previous kernel is back" cmp -s "${FW}/kernel_2712.img" "${T_TMP}/kernel.orig"

#===============================================================================
t_section "a crypttab source that cannot be compared with the device is not trusted"
#===============================================================================
# source_image <source>: the boot image's crypttab names the container by it
source_image() { UNLOCK_IMAGE_SOURCE="$1" unlock_image "${FW}/initramfs_2712"; }
new_env
source_image "LABEL=other-disk"
t_not "a LABEL= that cannot be resolved stops it" begin
t_has "saying so" "$(<"${T_TMP}/out")" "cannot be told (a LABEL= source)"
t_not "before anything is saved" test -e "${SAVED}"
for kind in LABEL:label PARTLABEL:partlabel; do
    new_env
    echo cryptpi >"${FAKE_STATE}/lsblk.${kind#*:}.nvme0n1p2"
    source_image "${kind%:*}=cryptpi"
    t_ok "the container's own ${kind%:*}= passes" begin
    source_image "${kind%:*}=other-disk"
    t_not "another ${kind%:*}= fails" verify
    t_has "as another device" "$(<"${T_TMP}/out")" "it lacks a crypttab source that names /dev/nvme0n1p2"
done
new_env
begin
UNLOCK_IMAGE_SOURCE="LABEL=other-disk" rebuild_good
t_not "a rebuild whose source cannot be told fails" verify
t_ok "and is replaced" originals_are_back
new_env
: >"${FAKE_STATE}/lsblk.tree"
t_not "a root that cannot be traced to its device leaves the source unverified" begin
t_has "saying so" "$(<"${T_TMP}/out")" "cannot be told (/ is not on cryptroot now)"

#===============================================================================
t_section "the board, not the running kernel, says what the firmware boots"
#===============================================================================
V8="6.12.47+rpt-rpi-v8"
new_env
echo "${V8}" >"${FAKE_STATE}/uname.r"
printf '[pi4]\nkernel=other.img\n[all]\n' >>"${FW}/config.txt"
t_ok "a Pi 5 running the v8 kernel is checked by its own boot files" begin
t_ok "with its initramfs saved" test -f "${DS_UNLOCK_SAVED}/initramfs_2712"
new_env
echo "kernel ${V8}" >"${ROOT}/boot/vmlinuz-${V8}"
cp "${ROOT}/boot/vmlinuz-${V8}" "${FW}/kernel8.img"
UNLOCK_KERNEL="${V8}" unlock_image "${FW}/initramfs8"
rm -f "${FW}/kernel_2712.img" "${FW}/initramfs_2712"
t_ok "without kernel_2712.img a Pi 5 boots kernel8.img, and that is what is checked" begin
t_ok "with its initramfs8 saved" test -f "${DS_UNLOCK_SAVED}/initramfs8"

#===============================================================================
t_section "files that change while they are checked, or cannot be read, are not trusted"
#===============================================================================
new_env
(
    ds_unlock_cmdline_selects_root() { echo "rewritten meanwhile" >>"${FW}/initramfs_2712"; }
    begin
)
t_eq "an image rewritten between the check and the copy stops it" "$?" 1
t_has "saying so" "$(<"${T_TMP}/out")" "changed while they were checked"
new_env
begin
rebuild_good
(
    ds_unlock_cmdline_selects_root() { unlock_image "${FW}/initramfs_2712" dropbear; }
    verify
    echo "$?" >"${T_TMP}/first"
    verify
)
t_eq "one rewritten while a rebuild is verified fails" "$(<"${T_TMP}/first")" 1
t_ok "and never becomes the rollback: the next check restores the originals" originals_are_back
new_env
begin
(
    # shellcheck disable=SC2120  # the code under test passes the file
    sha256sum() {
        [[ "$*" != *.dtb ]] || return 1
        command sha256sum "$@"
    }
    verify
)
t_eq "a boot file that cannot be read fails verification" "$?" 1
t_has "saying so" "$(<"${T_TMP}/out")" "A boot file cannot be read"
new_env
begin
rebuild_good
(
    _dsu_save_boot_files() {
        echo "rewritten while being copied" >>"${FW}/initramfs_2712"
        return 1
    }
    verify
)
t_eq "an image rewritten while it is saved fails verification" "$?" 1
new_env
echo "kernel ${V8}" >"${ROOT}/boot/vmlinuz-${V8}"
cp "${ROOT}/boot/vmlinuz-${V8}" "${FW}/kernel8.img"
UNLOCK_KERNEL="${V8}" unlock_image "${FW}/initramfs8"
rm -f "${FW}/kernel_2712.img" "${FW}/initramfs_2712"
begin
echo "kern" >"${FW}/kernel_2712.img"
t_not "a kernel_2712.img cut short beside kernel8.img fails" verify
t_not "and is removed, so the Pi boots what was checked" test -e "${FW}/kernel_2712.img"

#===============================================================================
t_section "hooks only root can execute, and early mappings of other volumes"
#===============================================================================
new_env
chmod 644 "${ROOT}/etc/initramfs-tools/hooks/tailscale"
(
    sudo() {
        [[ "$*" != "test -x "*/tailscale ]] || return 0
        FAKE_AS_ROOT=1 "$@"
    }
    begin
)
t_eq "a hook root can execute is executable, as initramfs-tools runs it" "$?" 0
plain_env
printf 'data UUID=11111111-2222-3333-4444-555555555555 none luks,initramfs\n' >"${ROOT}/etc/crypttab"
t_ok "a plaintext root with an early-unlocked data volume: begin succeeds" begin
t_eq "without a guard, as before" "${DS_UNLOCK_GUARDED}" false

#===============================================================================
t_section "config.txt that boots other files than the ones checked is refused"
#===============================================================================
# config_case <name> <problem> <config.txt line>...
config_case() {
    local name="$1" problem="$2"
    shift 2
    new_env
    printf '%s\n' "$@" >>"${FW}/config.txt"
    t_not "${name}" begin
    t_has "${name}: says so" "$(<"${T_TMP}/out")" "${problem}"
    t_not "${name}: before anything is saved" test -e "${SAVED}"
}
config_case "an include stops it" "config.txt includes another file" "include extra.txt"
config_case "so does one in another model's section" "config.txt includes another file" "[pi4]" "include extra.txt"
config_case "os_prefix stops it" "config.txt sets os_prefix" "os_prefix=next/"
config_case "a kernel under an undecidable filter" "config.txt sets kernel under a filter that cannot be decided here" \
    "[0x12345678]" "kernel=other.img"
config_case "an initramfs for a compute module" "config.txt sets initramfs under a filter that cannot be decided here" \
    "[cm5]" "initramfs other.img followkernel"
config_case "two initramfs files" "config.txt loads more than one initramfs file" "initramfs a.img,b.img followkernel"
new_env
echo "tryboot_a_b=1" >"${FW}/autoboot.txt"
t_not "an autoboot.txt that switches partitions stops it" begin
t_has "saying so" "$(<"${T_TMP}/out")" "autoboot.txt selects the boot partition"
new_env
printf '%s\n' "os_prefix=" "# include old.txt" "[pi4]" "kernel=kernel8.img" "[cm4]" "otg_mode=1" "[cm5]" \
    "dtoverlay=dwc2,dr_mode=host" "[all]" "dtparam=pciex1" >>"${FW}/config.txt"
t_ok "what a default config.txt has, and other models' settings, pass" begin
new_env
begin
rebuild_good
echo "os_prefix=next/" >>"${FW}/config.txt"
t_not "an operation that moves the boot files elsewhere fails" verify
t_has "saying why" "$(<"${T_TMP}/out")" "can no longer be told: config.txt sets os_prefix"
t_ok "and config.txt goes back" cmp -s "${FW}/config.txt" "${T_TMP}/config.orig"

#===============================================================================
t_section "the kernel command line must select the encrypted root"
#===============================================================================
# cmdline <root= arguments>
cmdline() { printf 'console=tty1 %s rootfstype=ext4 rootwait\n' "$1" >"${FW}/cmdline.txt"; }
FS_UUID="5a5a5a5a-0000-4000-8000-000000000001"
new_env
cmdline "root=PARTUUID=0a1b2c3d-02"
t_not "one naming the raw partition stops it" begin
t_has "saying so" "$(<"${T_TMP}/out")" "root= does not select the encrypted root"
new_env
cmdline "root=/dev/nvme0n1p2"
t_not "so does the partition's device" begin
new_env
cmdline "root=/dev/mapper/cryptroot root=/dev/nvme0n1p2"
t_not "the last root= wins" begin
new_env
cmdline "root=/dev/nvme0n1p2 root=/dev/mapper/cryptroot"
t_ok "whichever way round" begin
new_env
echo "${FS_UUID}" >"${FAKE_STATE}/lsblk.uuid.cryptroot"
cmdline "root=UUID=${FS_UUID^^}"
t_ok "the root file system's UUID passes" begin
new_env
echo "${FS_UUID}" >"${FAKE_STATE}/lsblk.uuid.cryptroot"
cmdline "root=UUID=${UNLOCK_UUID}"
t_not "the LUKS container's UUID does not" begin
new_env
echo rootfs >"${FAKE_STATE}/lsblk.label.cryptroot"
cmdline "root=LABEL=rootfs"
t_ok "the file system's label passes" begin
new_env
printf 'console=tty1 root=/dev/mapper/cryptroot\nroot=/dev/nvme0n1p2\n' >"${FW}/cmdline.txt"
t_ok "only the first line counts, as the firmware reads it" begin
new_env
echo "cmdline=cmdline-next.txt" >>"${FW}/config.txt"
printf 'root=/dev/nvme0n1p2\n' >"${FW}/cmdline-next.txt"
t_not "the file config.txt names is the one read" begin
printf 'root=/dev/mapper/cryptroot\n' >"${FW}/cmdline-next.txt"
t_ok "and when it is right, it is saved" begin
t_ok "with the other boot files" cmp -s "${DS_UNLOCK_SAVED}/cmdline-next.txt" "${FW}/cmdline-next.txt"
new_env
begin
rebuild_good
cmdline "root=PARTUUID=0a1b2c3d-02"
t_not "an operation that points root= at the partition fails" verify
t_has "saying why" "$(<"${T_TMP}/out")" "root= no longer selects the encrypted root"
t_ok "and the previous command line is back" cmp -s "${FW}/cmdline.txt" "${T_TMP}/cmdline.orig"
t_eq "without the broken set becoming the rollback" "$(find "${SAVED}" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" 1

#===============================================================================
t_section "autoboot.txt is saved, checked and put back with the other boot files"
#===============================================================================
harmless_autoboot() {
    printf '[all]\n# nothing set\n' >"${FW}/autoboot.txt"
    cp "${FW}/autoboot.txt" "${T_TMP}/autoboot.orig"
}
switching_autoboot() { printf '[all]\nboot_partition=3\n' >"${FW}/autoboot.txt"; }
new_env
begin
switching_autoboot
t_not "one added during the run is caught" verify
t_has "saying why" "$(<"${T_TMP}/out")" "autoboot.txt selects the boot partition"
t_not "and is removed" test -e "${FW}/autoboot.txt"
t_has "which is said" "$(<"${T_TMP}/out")" "Removed ${FW}/autoboot.txt, which was not there before"
new_env
harmless_autoboot
begin
t_ok "one that was there is saved" cmp -s "${DS_UNLOCK_SAVED}/autoboot.txt" "${T_TMP}/autoboot.orig"
switching_autoboot
t_not "a change to it is caught" verify
t_ok "and the previous one is back" cmp -s "${FW}/autoboot.txt" "${T_TMP}/autoboot.orig"
new_env
harmless_autoboot
begin
rm -f "${FW}/autoboot.txt"
rebuild_without_dropbear
t_not "removed in a run that broke the image: fails" verify
t_ok "and is restored" cmp -s "${FW}/autoboot.txt" "${T_TMP}/autoboot.orig"
new_env
harmless_autoboot
begin
rm -f "${FW}/autoboot.txt"
t_ok "removing it alone passes" verify
rebuild_without_dropbear
t_not "a later broken rebuild fails" verify
t_not "and it stays removed, as last verified" test -e "${FW}/autoboot.txt"
new_env
switching_autoboot
(
    cat() {
        [[ "$*" != *autoboot.txt ]] || return 1
        command cat "$@"
    }
    begin
)
t_eq "one that cannot be read stops it" "$?" 1
t_has "saying so" "$(<"${T_TMP}/out")" "autoboot.txt cannot be read"

#===============================================================================
t_section "update.sh: the whole run"
#===============================================================================
# main and finish_update as they are in update.sh; the steps around the package operations are stand-ins. The last
# step before the services are checked can rebuild too (LATER_DOES). EUID is replaced so that root can run this

# The Rich bootstrap installs packages: it logs whether the guard watches and its EXIT trap is set, then does RICH_DOES
rich_bootstrap() {
    echo "rich guarded=${DS_UNLOCK_GUARDED} trap=$(trap -p EXIT | grep -c finish_)" >>"${LOG}"
    [[ -z "${RICH_DOES:-}" ]] || "${RICH_DOES}"
}
RICH_DOES=""
run_update() {
    (
        log_performance_start() { :; }
        log_performance_end() { :; }
        log_cleanup() { echo "log closed" >>"${LOG}"; }
        show_disclaimer() { :; }
        rich_header() { :; }
        update_fastfetch() { echo "step fastfetch" >>"${LOG}"; }
        update_ansible_venv() { :; }
        command() {
            [[ "$*" != "-v tailscale" ]] || return 1
            builtin command "$@"
        }
        docker() { [[ "$1" != "ps" ]] || echo "pihole"; }
        detect_installed_services() {
            PIHOLE_INSTALLED=true MONITORING_INSTALLED=false SHELLY_INSTALLED=false
            STARLINK_INSTALLED=false AIRGRADIENT_INSTALLED=false
        }
        choose_update_method() { UPDATE_METHOD=docker; }
        apply_system_hardening() { :; }
        verify_pi5_optimizations() { :; }
        ds_apply_stack_hardening() { :; }
        note_left_alone_definitions() { :; }
        update_service() { :; }
        check_pihole_dns_and_update_gravity() { :; }
        cleanup_docker() { :; }
        update_fing_agent() { :; }
        refresh_padd() { [[ -z "${LATER_DOES:-}" ]] || "${LATER_DOES}"; }
        sleep() { [[ "$1" != "5" || -z "${REBOOT_DOES:-}" ]] || "${REBOOT_DOES}"; }
        hostname() { echo "192.0.2.5"; }
        ensure_rich_available() { rich_bootstrap; }
        UPDATE_ATTENTION=()
        REBOOT_REQUIRED="${WANT_REBOOT:-false}" PI5_DETECTED=false CONFIG_DIR="${HOME}" NEW_HOSTNAME=deathstar
        GRAFANA_PORT=3030 PROMETHEUS_PORT=9090
        # shellcheck disable=SC1090,SC2016  # the sed scripts match ${...} literally
        source <(sed -n '/^finish_update() {/,/^}/p;/^main() {/,/^}/p' "${T_PI}/update.sh" | sed 's/\${EUID}/1000/')
        main <<<"y"
    ) >"${T_TMP}/update.out" 2>&1
    UPDATE_RC=$?
}
LATER_DOES="" WANT_REBOOT="" REBOOT_DOES=""

plain_env
APT_DOES=rebuild_without_dropbear
run_update
t_eq "unencrypted: the update completes" "${UPDATE_RC}" 0
t_eq "with the package calls it always made and nothing else as root" "$(grep '^sudo' "${LOG}")" $'sudo apt update\nsudo apt full-upgrade -y'
t_not "nothing is saved" test -e "${SAVED}"
t_lacks "and the log is closed by log_init's trap, not replaced" "$(<"${LOG}")" "log closed"

new_env
APT_DOES=rebuild_good
run_update
t_eq "encrypted, a good rebuild: the update completes" "${UPDATE_RC}" 0
t_has "after checking the new image" "$(<"${T_TMP}/update.out")" "The rebuilt boot image can unlock this Pi"
t_has "and the log is still closed" "$(<"${LOG}")" "log closed"

new_env
rm -f "${ROOT}/etc/initramfs-tools/hooks/pi-encryption-modules"
APT_DOES=rebuild_good
run_update
t_eq "a missing hook: the update stops" "${UPDATE_RC}" 1
t_not "before apt" grep -q '^sudo apt' "${LOG}"

new_env
APT_DOES=rebuild_without_dropbear
run_update
t_eq "a rebuild that cannot unlock: the update stops" "${UPDATE_RC}" 1
t_ok "with the previous files back" originals_are_back
t_not "and nothing after the packages runs" grep -q '^step fastfetch' "${LOG}"

new_env
APT_DOES="" LATER_DOES=rebuild_without_dropbear
run_update
t_eq "a later step that breaks the image: the update fails" "${UPDATE_RC}" 1
t_ok "with the previous files back" originals_are_back
t_lacks "and no success is claimed" "$(<"${T_TMP}/update.out")" "Death Star Pi Update Complete"
LATER_DOES=""

new_env
RICH_DOES=rebuild_without_dropbear
run_update
t_has "the Rich bootstrap runs under the guard, its EXIT trap set" "$(<"${LOG}")" "rich guarded=true trap=1"
t_eq "one that breaks the image fails the update" "${UPDATE_RC}" 1
t_ok "with the previous files back" originals_are_back
RICH_DOES=""

new_env
APT_DOES=rebuild_good WANT_REBOOT=true
run_update
t_ok "a reboot after a good update goes ahead" grep -q '^sudo reboot' "${LOG}"
new_env
APT_DOES=rebuild_good REBOOT_DOES=rebuild_without_dropbear
run_update
t_not "a rebuild while the reboot prompt waited: no reboot" grep -q '^sudo reboot' "${LOG}"
t_eq "and the update fails" "${UPDATE_RC}" 1
t_has "saying why" "$(<"${T_TMP}/update.out")" "it lacks Dropbear"
WANT_REBOOT="" REBOOT_DOES=""

#===============================================================================
t_section "setup.sh: the upgrade is guarded, and autoremove is left alone when encrypted"
#===============================================================================
# setup_step <function>: one setup.sh function, cut out, with its bookkeeping replaced
setup_step() {
    (
        is_state_complete() { return 1; }
        set_state() { echo "state $*" >>"${LOG}"; }
        print_step() { :; }
        wait_for_internet() { :; }
        log_info() { :; }
        LOG_FILE="${T_TMP}/setup.log"
        # shellcheck disable=SC1090
        source <(sed -n "/^$1() {/,/^}/p" "${T_PI}/setup.sh")
        "$1"
    ) >"${T_TMP}/setup.out" 2>&1
    SETUP_RC=$?
}
new_env
rm -f "${ROOT}/etc/initramfs-tools/hooks/tailscale"
begin
t_eq "a missing hook refuses the guard" "${DS_UNLOCK_GUARDED}" false
new_env
begin
APT_DOES=rebuild_without_dropbear
setup_step install_system_updates
t_eq "an upgrade that breaks the image stops setup at once" "${SETUP_RC}" 1
t_ok "with the previous files back" originals_are_back
t_not "and the step is not recorded" grep -q '^state SYSTEM_UPDATE' "${LOG}"
plain_env
setup_step install_system_updates
t_eq "unencrypted: the same two calls as before" "$(grep '^sudo' "${LOG}")" $'sudo apt update\nsudo apt upgrade -y'
new_env
setup_step cleanup_installation
t_not "encrypted: no autoremove" grep -q '^sudo apt autoremove' "${LOG}"
t_has "and the reason is given" "$(<"${T_TMP}/setup.out")" "autoremove is left to you"
plain_env
setup_step cleanup_installation
t_ok "unencrypted: autoremove as before" grep -q '^sudo apt autoremove -y' "${LOG}"

#===============================================================================
t_section "setup.sh: every later package step is guarded, and checked at every exit and reboot"
#===============================================================================
# setup_functions <name>...: the named functions of setup.sh, as they are
setup_functions() {
    local name script=""
    for name in start_unlock_guard finish_unlock_guard safe_reboot "$@"; do
        script+="/^${name}() {/,/^}/p;"
    done
    sed -n "${script}" "${T_PI}/setup.sh"
}
# run_setup: setup.sh's main; the phases are stand-ins that log their name. BREAKS and FAILS name the one that
# rebuilds an image that cannot unlock, or fails; REBOOTS=true asks for the reboot between the phases
run_setup() {
    (
        set -e
        set -o pipefail
        # shellcheck disable=SC1090
        source <(setup_functions main install_system_updates perform_reboot)
        phase() {
            echo "phase $1" >>"${LOG}"
            [[ "${BREAKS:-}" != "$1" ]] || rebuild_without_dropbear
            [[ "${FAILS:-}" != "$1" ]]
        }
        for name in install_core_packages install_fastfetch install_docker verify_docker configure_docker_log_defaults \
            install_ansible verify_ansible apply_pi5_optimizations configure_rpi_connect_for_console change_hostname \
            clone_internet_pi install_ansible_collections collect_user_preferences generate_ansible_config \
            run_ansible_playbook deploy_containers secure_service_stacks install_security_stack install_padd \
            verify_installation offer_autologin_removal setup_tailscale cleanup_installation show_completion_summary; do
            eval "${name}() { phase ${name}; }"
        done
        harden_pi_security() { phase harden_pi_security; : >"${T_TMP}/hardened"; }
        is_state_complete() { [[ "$1" == "HARDENING" && -e "${T_TMP}/hardened" ]]; }
        local reboot_checks=0
        check_reboot_required() {
            ((reboot_checks += 1))
            if [[ "${BREAKS:-}" == "apply_pi5_optimizations" && "${reboot_checks}" -eq 1 ]]; then
                return 1
            fi
            [[ "${REBOOTS:-}" == "true" ]]
        }
        init_logging() { trap 'log_cleanup' EXIT; }
        log_cleanup() { echo "log closed" >>"${LOG}"; }
        set_state() { :; }
        get_current_state() { :; }
        print_header() { :; }
        print_step() { :; }
        wait_for_internet() { :; }
        show_prominent_reboot_message() { :; }
        sleep() { :; }
        ensure_rich_available() { rich_bootstrap; }
        DRY_RUN=0 STATE_FILE="${T_TMP}/setup.state"
        rm -f "${T_TMP}/hardened"
        main
    ) >"${T_TMP}/setup.out" 2>&1
    SETUP_RC=$?
}
BREAKS="" FAILS="" REBOOTS=""
plain_env
run_setup
t_eq "unencrypted: setup completes" "${SETUP_RC}" 0
t_eq "with the same calls as root as before" "$(grep '^sudo' "${LOG}")" $'sudo apt update\nsudo apt upgrade -y'
t_not "and nothing is saved" test -e "${SAVED}"
new_env
run_setup
t_eq "encrypted: setup completes" "${SETUP_RC}" 0
t_has "after checking the unlock before the first package step" "$(<"${T_TMP}/setup.out")" "The boot image can unlock this Pi"
new_env
rm -f "${ROOT}/etc/initramfs-tools/hooks/tailscale"
run_setup
t_eq "a missing hook: setup stops" "${SETUP_RC}" 1
t_not "before any step" grep -qE '^(phase|sudo apt)' "${LOG}"
new_env
BREAKS=install_core_packages
run_setup
t_eq "a later package step that breaks the image: setup fails" "${SETUP_RC}" 1
t_ok "with the previous files back" originals_are_back
t_has "saying why" "$(<"${T_TMP}/setup.out")" "it lacks Dropbear"
new_env
BREAKS=install_ansible FAILS=install_ansible
run_setup
t_ok "a step that breaks it and fails: setup fails" test "${SETUP_RC}" -ne 0
t_ok "and the files are still put back" originals_are_back
t_has "with the log closed" "$(<"${LOG}")" "log closed"
new_env
BREAKS=apply_pi5_optimizations FAILS="" REBOOTS=true
run_setup
t_not "no reboot into an image that cannot unlock" grep -q '^sudo reboot' "${LOG}"
t_ok "the previous files are back" originals_are_back
new_env
BREAKS=""
run_setup
t_ok "a reboot with a good image goes ahead" grep -q '^sudo reboot' "${LOG}"
REBOOTS=""
new_env
RICH_DOES=rebuild_without_dropbear
run_setup
t_ok "with the previous files back" originals_are_back
RICH_DOES=""
new_env
BREAKS=cleanup_installation
run_setup
t_lacks "a last step that breaks the image: no success is claimed" "$(<"${T_TMP}/setup.out")" "completed successfully"
t_not "nor is setup recorded as complete" grep -q '^phase show_completion_summary' "${LOG}"
t_ok "with the previous files back" originals_are_back
BREAKS=""
for script in setup.sh update.sh; do
    t_eq "${script} bootstraps Rich nowhere before main's guard" "$(sed '/^main() {/,/^}/d' "${T_PI}/${script}" | grep -cE '^[[:space:]]*ensure_rich_available')" 0
done

# run_playbook: run_ansible_playbook after the guard, with a playbook that does PLAYBOOK_DOES and then fails
run_playbook() {
    (
        set -e
        # shellcheck disable=SC1090
        source <(setup_functions run_ansible_playbook)
        log_cleanup() { :; }
        is_state_complete() { return 1; }
        set_state() { :; }
        print_step() { :; }
        ds_playbook_guard() { :; }
        ds_security_override_pause() { :; }
        resume_security_override() { :; }
        show_prominent_reboot_message() { :; }
        sleep() { :; }
        ansible-playbook() { [[ -z "${PLAYBOOK_DOES:-}" ]] || "${PLAYBOOK_DOES}"; return 2; }
        DS_INTERNET_PI_DIR="${HOME}"
        start_unlock_guard
        run_ansible_playbook
    ) >"${T_TMP}/setup.out" 2>&1
}
new_env
PLAYBOOK_DOES=rebuild_without_dropbear
run_playbook
t_has "a failed playbook that broke the image is caught before the reboot" "$(<"${T_TMP}/setup.out")" "it lacks Dropbear"
t_not "which does not happen" grep -q '^sudo reboot' "${LOG}"
new_env
PLAYBOOK_DOES=""
run_playbook
t_ok "a failed playbook that left the image alone reboots as before" grep -q '^sudo reboot' "${LOG}"
t_eq "every reboot of setup.sh goes through the guard" "$(grep -cE '^[[:space:]]*(sudo )?reboot([[:space:]]|$)' "${T_PI}/setup.sh")" 1

#===============================================================================
t_section "remove.sh: its package operations are guarded, and checked before a reboot and on exit"
#===============================================================================
# run_removal: remove.sh's main with a plan already written; its steps are stand-ins and executing the plan is one
# apt call (APT_DOES). REBOOTS=true is a plan that reboots
run_removal() {
    (
        # shellcheck disable=SC1090,SC2016  # the sed scripts match ${...} literally
        source <(sed -n '/^finish_removal() {/,/^}/p;/^safe_reboot() {/,/^}/p;/^main() {/,/^}/p' "${T_PI}/remove.sh" |
            sed 's/\${EUID}/1000/')
        log_performance_start() { :; }
        log_performance_end() { :; }
        log_cleanup() { echo "log closed" >>"${LOG}"; }
        rich_header() { :; }
        read_removal_config() { echo "step read config" >>"${LOG}"; }
        show_removal_plan() { :; }
        has_any_removals_enabled() { :; }
        enable_all_removals() { :; }
        show_enabled_removals() { :; }
        detect_installed_services_quiet() { :; }
        execute_removal_plan() { sudo apt remove -y vim; }
        show_removal_summary() { :; }
        is_removal_enabled() { [[ "$2" == ".system_reboot" && "${REBOOTS:-}" == "true" ]]; }
        docker() { :; }
        sleep() { :; }
        trap 'log_cleanup' EXIT
        REMOVAL_CONFIG_FILE="${T_TMP}/removal.json" REMOVE_ALL=true PI5_DETECTED=false
        RED="" GREEN="" YELLOW="" BLUE="" PURPLE="" CYAN="" NC=""
        : >"${REMOVAL_CONFIG_FILE}"
        main
    ) >"${T_TMP}/remove.out" 2>&1
    REMOVE_RC=$?
}
REBOOTS=""
plain_env
APT_DOES=rebuild_without_dropbear
run_removal
t_eq "unencrypted: the removal runs" "${REMOVE_RC}" 0
t_eq "with its own calls as root and no others" "$(grep '^sudo' "${LOG}")" "sudo apt remove -y vim"
new_env
rm -f "${ROOT}/etc/initramfs-tools/hooks/tailscale"
run_removal
t_eq "a missing hook stops it" "${REMOVE_RC}" 1
t_not "before anything is installed or removed" grep -qE '^(step|sudo apt)' "${LOG}"
new_env
APT_DOES=rebuild_without_dropbear
run_removal
t_eq "a removal that leaves an image that cannot unlock fails" "${REMOVE_RC}" 1
t_lacks "no success is claimed" "$(<"${T_TMP}/remove.out")" "Removal Plan Executed"
t_ok "with the previous files back" originals_are_back
t_has "and the log closed" "$(<"${LOG}")" "log closed"
new_env
APT_DOES=rebuild_without_dropbear REBOOTS=true
run_removal
t_not "no reboot into it" grep -q '^sudo reboot' "${LOG}"
new_env
APT_DOES=rebuild_good REBOOTS=true
run_removal
t_ok "a reboot after a good rebuild goes ahead" grep -q '^sudo reboot' "${LOG}"
REBOOTS=""
t_eq "every reboot of remove.sh goes through the guard" "$(grep -cE '^[[:space:]]*(sudo )?reboot([[:space:]]|$)' "${T_PI}/remove.sh")" 1

#===============================================================================
t_section "the Rich bootstrap installs no package on an encrypted root without the guard"
#===============================================================================
# bootstrap [guarded] [dir of lib/] [function]: ensure_rich_available in a shell of its own, as status.sh and
# remove.sh run it, with pip3 missing
bootstrap() {
    : >"${LOG}"
    DS_UNLOCK_GUARDED="${1:-false}" bash -c '
        log="$2"
        source "$1/lib/rich_installer.sh"
        command() {
            [[ "$*" != "-v pip3" ]] || return 1
            builtin command "$@"
        }
        python3() { return 1; }
        pip3() { return 1; }
        sudo() { echo "sudo $*" >>"${log}"; }
        "$3"' _ "${2:-${T_PI}}" "${LOG}" "${3:-ensure_rich_available}" >"${T_TMP}/rich.out" 2>&1
}
new_env
bootstrap
t_not "encrypted and unguarded: no apt" grep -q '^sudo apt' "${LOG}"
t_has "and it says why" "$(<"${T_TMP}/rich.out")" "packages are only installed by update.sh and setup.sh"
bootstrap false "" install_rich_with_fallback
t_not "nor through the fallback installer" grep -q '^sudo apt' "${LOG}"
bootstrap true
t_ok "under the guard it installs pip" grep -q '^sudo apt install -y python3-pip' "${LOG}"
mkdir -p "${T_TMP}/lonely/lib"
cp "${T_PI}/lib/rich_installer.sh" "${T_TMP}/lonely/lib/"
bootstrap false "${T_TMP}/lonely"
t_not "without lib/boot_unlock.sh beside it, no apt rather than a guess" grep -q '^sudo apt' "${LOG}"
plain_env
bootstrap
t_ok "unencrypted: as before" grep -q '^sudo apt install -y python3-pip' "${LOG}"

#===============================================================================
t_section "Ansible: the version is a floor, never downgraded"
#===============================================================================
# The floor of these cases, whatever lib/stack_versions.sh says when they run
REAL_ANSIBLE_FLOOR="${DS_ANSIBLE_VERSION}"
DS_ANSIBLE_VERSION="15.1.0"
VENV="${T_TMP}/ansible-home/.local/venv-ansible"

# fake_venv <version in the metadata, or ""> [broken]: a venv with a python that reports the version (a broken
# one, as after an OS upgrade, fails at everything), a pip that logs and the three commands
fake_venv() {
    local name command_rc=0 site="${VENV}/lib/python3.11/site-packages"
    rm -rf "${VENV}"
    mkdir -p "${VENV}/bin" "${site}/ansible_core-2.22.1.dist-info"
    printf 'Version: 2.22.1\n' >"${site}/ansible_core-2.22.1.dist-info/METADATA"
    if [[ -n "$1" ]]; then
        mkdir -p "${site}/ansible-$1.dist-info"
        printf 'Metadata-Version: 2.1\nName: ansible\nVersion: %s\n' "$1" >"${site}/ansible-$1.dist-info/METADATA"
    fi
    if [[ "${2:-}" == "broken" ]]; then
        command_rc=1 # the commands run on that python, so they fail with it
        printf '#!/bin/bash\nexit 1\n' >"${VENV}/bin/python"
    else
        printf '#!/bin/bash\n[[ "$*" != *importlib* ]] || echo "%s"\n' "$1" >"${VENV}/bin/python"
    fi
    printf '#!/bin/bash\necho "pip $*" >>"%s"\n' "${LOG}" >"${VENV}/bin/pip"
    for name in ansible ansible-playbook ansible-galaxy; do
        printf '#!/bin/bash\nexit %s\n' "${command_rc}" >"${VENV}/bin/${name}"
    done
    chmod +x "${VENV}/bin/"*
    : >"${VENV}/original" # gone once the venv is rebuilt
}
# "python3 -m venv <dir>" for the runners below: a new venv with nothing installed in it
new_venv_python3() {
    [[ "$1 $2" == "-m venv" ]] || return 0
    fake_venv ""
    rm "${VENV}/original"
}

#-------------------------------------------------------------------------------
# the helpers of lib/stack_versions.sh
for case in 14.7.0:older 15.0.9:older 15.1.0:equal 15.2.0:newer 16.0.0:newer :unknown junk:unknown 15.1.0rc1:unknown; do
    t_eq "floor 15.1.0, installed '${case%:*}'" "$(ds_ansible_floor_decision "${case%:*}" 2>&1)" "${case#*:}"
done
fake_venv 15.2.0 broken
t_eq "a venv whose python fails still reports its version" "$(ds_ansible_installed_version "${VENV}" 2>&1)" "15.2.0"
fake_venv "" broken
t_eq "no metadata: no version" "$(ds_ansible_installed_version "${VENV}" 2>/dev/null; echo "rc=$?")" "rc=1"

#-------------------------------------------------------------------------------
# update.sh
run_ansible_update() {
    : >"${LOG}"
    # shellcheck disable=SC2329  # the mocks are called by the function cut out of update.sh
    (
        ANSIBLE_VENV="${VENV}"
        UPDATE_ATTENTION=()
        sudo() { echo "sudo $*" >>"${LOG}"; }
        python3() { new_venv_python3 "$@"; }
        # shellcheck disable=SC1090
        source <(sed -n '/^update_ansible_venv() {/,/^}/p' "${T_PI}/update.sh")
        update_ansible_venv
        for item in ${UPDATE_ATTENTION[@]+"${UPDATE_ATTENTION[@]}"}; do
            echo "ATTENTION: ${item}"
        done
    ) >"${T_TMP}/ansible.out" 2>&1
}
fake_venv 14.7.0
run_ansible_update
t_has "update, older: the floor is installed" "$(<"${LOG}")" "install ansible==15.1.0"
t_lacks "not the newest" "$(<"${LOG}")" "--upgrade"
fake_venv 15.1.0
run_ansible_update
t_eq "update, equal: pip is not run" "$(<"${LOG}")" ""
t_lacks "and nothing needs attention" "$(<"${T_TMP}/ansible.out")" "ATTENTION:"
for version in 15.2.0 16.0.0; do
    fake_venv "${version}"
    run_ansible_update
    t_eq "update, newer ${version}: pip is not run" "$(<"${LOG}")" ""
    t_has "${version}: it warns" "$(<"${T_TMP}/ansible.out")" "WARN: ⚠️ Ansible ${version} is newer than the floor 15.1.0"
    t_has "${version}: and needs attention" "$(<"${T_TMP}/ansible.out")" "ATTENTION: Ansible ${version} is newer"
done
for version in "" 15.x; do
    fake_venv "${version}"
    run_ansible_update
    t_eq "update, unknown '${version}': pip is not run" "$(<"${LOG}")" ""
    t_ok "'${version}': the venv is left alone" test -e "${VENV}/original"
    t_has "'${version}': it needs attention" "$(<"${T_TMP}/ansible.out")" "cannot be compared with the floor 15.1.0 - not changed"
done
fake_venv 15.2.0 broken
run_ansible_update
t_not "update, broken and newer: the venv is rebuilt" test -e "${VENV}/original"
t_has "at the installed version" "$(<"${LOG}")" "ansible==15.2.0"
t_lacks "not at the floor" "$(<"${LOG}")" "ansible==15.1.0"
t_has "and it needs attention" "$(<"${T_TMP}/ansible.out")" "ATTENTION: Ansible 15.2.0 is newer"
fake_venv 14.7.0 broken
run_ansible_update
t_has "update, broken and older: rebuilt at the floor" "$(<"${LOG}")" "ansible==15.1.0"
fake_venv 15.2.0rc1 broken
run_ansible_update
t_ok "update, broken and unparseable: not rebuilt over" test -e "${VENV}/original"
t_eq "and pip is not run" "$(<"${LOG}")" ""
t_has "it needs attention" "$(<"${T_TMP}/ansible.out")" "ATTENTION: Ansible venv is broken"

#-------------------------------------------------------------------------------
# setup.sh, under its own set -e and pipefail
run_ansible_install() {
    : >"${LOG}"
    # shellcheck disable=SC2329  # the mocks are called by the function cut out of setup.sh
    (
        set -e -o pipefail
        HOME="${T_TMP}/ansible-home"
        sudo() { echo "sudo $*" >>"${LOG}"; }
        python3() { new_venv_python3 "$@"; }
        dpkg() { :; }
        package_installed() { return 0; }
        is_state_complete() { return 1; }
        set_state() { echo "STATE: $1"; }
        print_step() { :; }
        # shellcheck disable=SC1090
        source <(sed -n '/^install_ansible() {/,/^}/p' "${T_PI}/setup.sh")
        install_ansible
    ) >"${T_TMP}/ansible.out" 2>&1
    SETUP_RC=$?
}
for version in 15.1.0 15.2.0; do
    fake_venv "${version}"
    run_ansible_install
    t_ok "setup, healthy ${version}: the venv is kept" test -e "${VENV}/original"
    t_lacks "${version}: no pip install" "$(<"${LOG}")" "pip "
    t_has "${version}: the links are refreshed" "$(<"${LOG}")" "sudo ln -sf ${VENV}/bin/ansible /usr/local/bin/ansible"
    t_has "${version}: the step is marked done" "$(<"${T_TMP}/ansible.out")" "STATE: ANSIBLE_INSTALL"
done
t_has "setup, newer: it warns" "$(<"${T_TMP}/ansible.out")" "WARN: Ansible 15.2.0 is newer than the floor 15.1.0"
fake_venv 15.2.0 broken
run_ansible_install
t_not "setup, newer but broken: the venv is rebuilt" test -e "${VENV}/original"
t_has "at the installed version" "$(<"${LOG}")" "pip install ansible==15.2.0"
t_lacks "not at the floor" "$(<"${LOG}")" "ansible==15.1.0"
for state in healthy broken; do
    fake_venv 15.2.0rc1 "${state}"
    run_ansible_install
    t_eq "setup, unparseable (${state}): refused" "${SETUP_RC}" 1
    t_ok "${state}: the venv is kept" test -e "${VENV}/original"
    t_lacks "${state}: no pip install" "$(<"${LOG}")" "pip "
    t_lacks "${state}: the step is not marked done" "$(<"${T_TMP}/ansible.out")" "STATE:"
done
fake_venv 14.7.0
run_ansible_install
t_has "setup, older: the floor is installed" "$(<"${LOG}")" "pip install ansible==15.1.0"
rm -rf "${VENV}"
run_ansible_install
t_eq "setup, no venv: it succeeds" "${SETUP_RC}" 0
t_has "and installs the floor" "$(<"${LOG}")" "pip install ansible==15.1.0"
DS_ANSIBLE_VERSION="${REAL_ANSIBLE_FLOOR}"

#===============================================================================
t_section "PADD comes from the pinned release and is checked before it is used"
#===============================================================================
# "docker exec pihole bash -c <script> _ <url> <sha256>": the script runs here, in a scratch /usr/local/bin
PADD_BIN="${T_TMP}/padd-bin"
_dsh_docker() { bash -c "${5//\/usr\/local\/bin/${PADD_BIN}}" "${@:6}"; }
curl() {
    echo "curl ${*: -3:1}" >>"${LOG}"
    printf '%s\n' "${PADD_BODY}" >"${*: -1}"
}
export -f curl
export LOG PADD_BODY="#!/bin/bash # padd"
mkdir -p "${PADD_BIN}"
: >"${LOG}"
DS_PADD_SHA256="$(printf '%s\n' "${PADD_BODY}" | sha256sum | cut -d' ' -f1)"
t_ok "the release that matches is installed" ds_install_padd
t_eq "from the pinned tag" "$(<"${LOG}")" "curl https://raw.githubusercontent.com/pi-hole/PADD/${DS_PADD_VERSION}/padd.sh"
t_ok "executable" test -x "${PADD_BIN}/padd.sh"
PADD_BODY="#!/bin/bash # something else"
t_not "a download that does not match is refused" ds_install_padd
t_eq "the installed copy is kept" "$(<"${PADD_BIN}/padd.sh")" "#!/bin/bash # padd"
t_not "and the download is removed" test -e "${PADD_BIN}/padd.sh.new"

t_finish
