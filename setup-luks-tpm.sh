#!/usr/bin/env bash
# Automatic LUKS unlock with the TPM 2.0 chip via Clevis, bound to PCR 7
# (Secure Boot state and keys) only.
#
# Usage: ./setup-luks-tpm.sh [command] [--device /dev/XXX] [--force]
#   status   (default) show Secure Boot, TPM, LUKS device and Clevis bindings
#   bind     add a TPM2 key slot (asks once for your existing LUKS password)
#   rebind   re-seal the TPM2 binding to the current PCR 7 value; run this after
#            enabling Secure Boot, a firmware/BIOS update or a Secure Boot key
#            (db/dbx) update, i.e. whenever boot starts asking for the password
#   unbind   remove the TPM2 key slot (password-only unlock again)
#
#   --device  LUKS partition (default: taken from rd.luks.uuid on the kernel
#             command line, e.g. /dev/nvme0n1p3)
#   --force   allow bind/rebind while Secure Boot is disabled (NOT secure: with
#             Secure Boot off, PCR 7 does not depend on what is booted, so any
#             boot medium could make the TPM release the key)
#
# Your LUKS password is never removed; it always keeps working as a fallback.
set -euo pipefail
ARGS=("$@")

PCR_CONFIG='{"pcr_bank":"sha256","pcr_ids":"7"}'
CMD="status"
DEVICE=""
FORCE=0

while (($#)); do
    case "$1" in
        status|bind|rebind|unbind) CMD="$1" ;;
        --device) DEVICE="${2:?--device needs a value}"; shift ;;
        --force)  FORCE=1 ;;
        -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
        *) echo "Unknown argument: $1 (see --help)" >&2; exit 1 ;;
    esac
    shift
done

# Run as your normal user: the script restarts itself with sudo (it asks for
# your password once). Starting it with sudo directly works too.
if [[ $EUID -ne 0 ]]; then
    exec sudo -- "$(readlink -f "$0")" ${ARGS[@]+"${ARGS[@]}"}
fi

die()  { echo "Error: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

# --- Detection --------------------------------------------------------------
secure_boot_enabled() {
    mokutil --sb-state 2>/dev/null | grep -q 'SecureBoot enabled'
}

find_device() {
    [[ -n "$DEVICE" ]] && { echo "$DEVICE"; return; }
    local uuid
    uuid="$(grep -o 'rd\.luks\.uuid=[^ ]*' /proc/cmdline | head -n1 | cut -d= -f2)"
    uuid="${uuid#luks-}"
    [[ -n "$uuid" ]] || die "no rd.luks.uuid on the kernel command line; use --device"
    readlink -f "/dev/disk/by-uuid/$uuid"
}

# Key slots that hold a Clevis tpm2 binding
tpm2_slots() {
    clevis luks list -d "$DEV" 2>/dev/null | awk -F: '$2 ~ /^ *tpm2 / {print $1}'
}

require_secure_boot() {
    if secure_boot_enabled; then return; fi
    if ((FORCE)); then
        echo "WARNING: Secure Boot is disabled; binding anyway because of --force."
        echo "         The disk key is NOT protected until you enable Secure Boot"
        echo "         and run: $0 rebind"
        return
    fi
    die "Secure Boot is disabled. Enable it in the firmware setup (F2 at boot), boot
       Fedora, then run this again. (--force binds anyway, which is not secure.)"
}

ensure_packages() {
    local missing=()
    for p in clevis clevis-luks clevis-dracut tpm2-tools; do
        rpm -q "$p" >/dev/null 2>&1 || missing+=("$p")
    done
    if ((${#missing[@]})); then
        step "Installing ${missing[*]}"
        dnf install -y "${missing[@]}"
    fi
}

rebuild_initramfs() {
    step "Rebuilding the initramfs so early boot can unlock with the TPM"
    dracut -f --regenerate-all
    if lsinitrd "/boot/initramfs-$(uname -r).img" 2>/dev/null | grep -q 'clevis-decrypt-tpm2'; then
        echo "clevis TPM2 support is in the initramfs of $(uname -r)"
    else
        echo "WARNING: clevis was not found in the initramfs of $(uname -r)" >&2
    fi
}

[[ -e /dev/tpmrm0 ]] || die "no TPM 2.0 device (/dev/tpmrm0)"
DEV="$(find_device)"
[[ -b "$DEV" ]] || die "$DEV is not a block device"
cryptsetup isLuks "$DEV" || die "$DEV is not a LUKS device"

# --- Commands -----------------------------------------------------------------
case "$CMD" in
status)
    echo "LUKS device : $DEV ($(cryptsetup luksDump "$DEV" | awk '/^Version:/ {print "LUKS" $2}'))"
    echo "Secure Boot : $(secure_boot_enabled && echo enabled || echo DISABLED)"
    echo "TPM         : TPM $(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null).0"
    if command -v tpm2_pcrread >/dev/null; then
        echo "PCR 7 now   : $(tpm2_pcrread sha256:7 2>/dev/null | awk '/7 *:/ {print $3}')"
    fi
    echo "clevis-dracut: $(rpm -q clevis-dracut >/dev/null 2>&1 && echo installed || echo 'not installed')"
    echo
    echo "Clevis bindings:"
    clevis luks list -d "$DEV" 2>/dev/null | sed 's/^/  slot /' || true
    [[ -n "$(tpm2_slots)" ]] || echo "  (none - unlocking needs the password)"
    ;;

bind)
    require_secure_boot
    ensure_packages
    [[ -z "$(tpm2_slots)" ]] || die "already bound to the TPM (slot $(tpm2_slots | tr '\n' ' ')); use: $0 rebind"
    step "Binding $DEV to TPM2 PCR 7 - enter your existing LUKS password when asked"
    clevis luks bind -d "$DEV" tpm2 "$PCR_CONFIG"
    rebuild_initramfs
    step "Done. Bindings:"
    clevis luks list -d "$DEV"
    echo
    echo "Reboot to test: the disk should unlock without the password prompt."
    ;;

rebind)
    require_secure_boot
    ensure_packages
    SLOTS="$(tpm2_slots)"
    [[ -n "$SLOTS" ]] || die "no TPM binding yet; use: $0 bind"
    for s in $SLOTS; do
        step "Re-sealing slot $s to the current PCR 7 value (enter LUKS password if asked)"
        if ! clevis luks regen -q -d "$DEV" -s "$s"; then
            # regen can fail when the old binding no longer unseals: bind anew
            echo "regen failed; replacing the binding in slot $s"
            clevis luks unbind -f -d "$DEV" -s "$s"
            clevis luks bind -d "$DEV" tpm2 "$PCR_CONFIG"
        fi
    done
    rebuild_initramfs
    step "Done. Bindings:"
    clevis luks list -d "$DEV"
    ;;

unbind)
    SLOTS="$(tpm2_slots)"
    [[ -n "$SLOTS" ]] || { echo "No TPM binding on $DEV - nothing to do."; exit 0; }
    for s in $SLOTS; do
        step "Removing TPM binding from slot $s"
        clevis luks unbind -f -d "$DEV" -s "$s"
    done
    echo "Done. Unlocking at boot needs the password again."
    ;;
esac
