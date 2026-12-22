#!/bin/bash
#===============================================================================
# File: unlock-tests.sh
# Project: Death Star Pi-hole Setup
# Description: Tests of what protects the remote unlock of an encrypted root
#              (lib/boot_unlock.sh) when update.sh and setup.sh run package
#              operations, that an unencrypted machine behaves as before, and
#              of the pinned Ansible and PADD of update.sh.
#
#              update.sh and setup.sh run main unconditionally, so they are
#              never sourced: their functions are cut out with sed. sudo is a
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

# Every call is logged; apt is the stand-in below, anything else runs, marked as run by root. SUDO_FAILS is a
# glob for calls that fail. ROOT_ONLY is a directory closed to everyone but a command run through sudo, as a boot
# partition mounted for root only is
sudo() {
    echo "sudo $*" >>"${LOG}"
    # shellcheck disable=SC2053  # a glob on purpose
    [[ -z "${SUDO_FAILS:-}" || "$*" != ${SUDO_FAILS} ]] || return 1
    case "$1" in
        apt | apt-get) fake_apt "${@:2}" ;;
        ln) return 0 ;;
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

new_env() {
    rm -rf "${ROOT}" "${FAKE_STATE}" "${HOME}"
    mkdir -p "${HOME}"
    unlock_layout "${ROOT}" "${FAKE_STATE}"
    cp "${FW}/initramfs_2712" "${T_TMP}/initramfs.orig"
    cp "${FW}/kernel_2712.img" "${T_TMP}/kernel.orig"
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
ran() { echo "ran $*" >>"${LOG}"; return 7; }
ds_unlock_guarded ran a b
t_eq "the guarded command runs as it is and keeps its status" "$? $(<"${LOG}")" "7 ran a b"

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
t_section "one guarded command"
#===============================================================================
new_env
rm -f "${ROOT}/etc/initramfs-tools/hooks/tailscale"
(ds_unlock_guarded ran x >"${T_TMP}/out" 2>&1)
t_eq "a refused guard stops the script" "$?" 1
t_not "before the command runs" grep -q '^ran' "${LOG}"
new_env
(ds_unlock_guarded rebuild_without_dropbear >"${T_TMP}/out" 2>&1)
t_eq "a command that breaks the image stops the script" "$?" 1
t_ok "after the previous files are back" originals_are_back
new_env
ds_unlock_guarded ran y >"${T_TMP}/out" 2>&1
t_eq "a command that fails without breaking anything keeps its status" "$?" 7

#===============================================================================
t_section "update.sh: the whole run"
#===============================================================================
# main and finish_update as they are in update.sh; the steps around the package operations are stand-ins. The last
# step before the services are checked can rebuild too (LATER_DOES). EUID is replaced so that root can run this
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
        sleep() { :; }
        hostname() { echo "192.0.2.5"; }
        UPDATE_ATTENTION=()
        REBOOT_REQUIRED=false PI5_DETECTED=false CONFIG_DIR="${HOME}" NEW_HOSTNAME=deathstar
        GRAFANA_PORT=3030 PROMETHEUS_PORT=9090
        # shellcheck disable=SC1090,SC2016  # the sed scripts match ${...} literally
        source <(sed -n '/^finish_update() {/,/^}/p;/^main() {/,/^}/p' "${T_PI}/update.sh" | sed 's/\${EUID}/1000/')
        main
    ) >"${T_TMP}/update.out" 2>&1
    UPDATE_RC=$?
}
LATER_DOES=""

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
setup_step install_system_updates
t_eq "a missing hook stops setup" "${SETUP_RC}" 1
t_not "before the upgrade" grep -q '^sudo apt upgrade' "${LOG}"
new_env
APT_DOES=rebuild_without_dropbear
setup_step install_system_updates
t_eq "an upgrade that breaks the image stops setup" "${SETUP_RC}" 1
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
t_section "Ansible is installed at the pinned version only"
#===============================================================================
# venv <installed ansible version>: ~/.venv with a python that answers it and a pip that logs
venv() {
    rm -rf "${T_TMP}/venv"
    mkdir -p "${T_TMP}/venv/bin"
    printf '#!/bin/bash\n[[ "$*" != *importlib* ]] || echo "%s"\nexit 0\n' "$1" >"${T_TMP}/venv/bin/python"
    printf '#!/bin/bash\necho "pip $*" >>"%s"\n' "${LOG}" >"${T_TMP}/venv/bin/pip"
    chmod +x "${T_TMP}/venv/bin/python" "${T_TMP}/venv/bin/pip"
    : >"${LOG}"
}
run_ansible_update() {
    (
        ANSIBLE_VENV="${T_TMP}/venv"
        # shellcheck disable=SC1090
        source <(sed -n '/^update_ansible_venv() {/,/^}/p' "${T_PI}/update.sh")
        update_ansible_venv
    ) >"${T_TMP}/ansible.out" 2>&1
}
venv "${DS_ANSIBLE_VERSION}"
run_ansible_update
t_eq "at the pin: pip is not run" "$(<"${LOG}")" ""
venv "12.0.0"
run_ansible_update
t_has "another version: the pinned one is installed" "$(<"${LOG}")" "install ansible==${DS_ANSIBLE_VERSION}"
t_lacks "not the newest" "$(<"${LOG}")" "--upgrade"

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
