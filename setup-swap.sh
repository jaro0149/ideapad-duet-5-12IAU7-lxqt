#!/usr/bin/env bash
# Extra swap: a 16 GiB swap file on the Btrfs root, in addition to the
# compressed RAM swap (zram) Fedora sets up by default.
#
# How the two work together:
#   /dev/zram0       compressed RAM, priority 100 -> used first (fast)
#   /swap/swapfile   on disk,        priority 10  -> used only when zram is full
# zram (zram-generator, /usr/lib/systemd/zram-generator.conf) is left as is.
#
# Btrfs needs a swap file that is not copy-on-write, not compressed and not
# part of a snapshot, so it lives in its own subvolume /swap (snapshots of the
# root subvolume skip nested subvolumes) and is made with
# "btrfs filesystem mkswapfile", which sets NOCOW and allocates it contiguously.
# The disk is LUKS-encrypted, so whatever is swapped out stays encrypted.
#
# Usage: ./setup-swap.sh [install [SIZE]|status|remove]
#   install  (default) create and enable the swap file; SIZE default 16g
#            (rerun with a different SIZE to resize)
#   status   show zram, swap devices and memory
#   remove   disable the swap file and delete it with its subvolume
set -euo pipefail
ARGS=("$@")

SUBVOL="/swap"
SWAPFILE="$SUBVOL/swapfile"
PRIO=10
CMD="${1:-install}"
SIZE="${2:-16g}"

# Run as your normal user: the script restarts itself with sudo (it asks for
# your password once). Starting it with sudo directly works too.
if [[ $EUID -ne 0 ]]; then
    exec sudo -- "$(readlink -f "$0")" ${ARGS[@]+"${ARGS[@]}"}
fi

FSTAB_LINE="$SWAPFILE none swap defaults,pri=$PRIO 0 0"

status() {
    echo "==> Compressed RAM swap (zram)"
    zramctl || true
    echo
    echo "==> Swap devices (higher priority is used first)"
    swapon --show
    echo
    echo "==> Memory"
    free -h
    echo
    echo "==> fstab"
    grep -E "^[^#]*[[:space:]]swap[[:space:]]" /etc/fstab || echo "(no swap entries; zram comes from zram-generator)"
}

remove_swapfile() {
    if swapon --show=NAME --noheadings | grep -qx "$SWAPFILE"; then
        echo "==> swapoff $SWAPFILE (moves its pages back to RAM/zram, may take a while)"
        swapoff "$SWAPFILE"
    fi
    sed -i "\#^$SWAPFILE[[:space:]]#d" /etc/fstab
    rm -f "$SWAPFILE"
}

case "$CMD" in
    status)
        status
        exit 0
        ;;
    remove)
        remove_swapfile
        if btrfs subvolume show "$SUBVOL" >/dev/null 2>&1; then
            echo "==> Delete subvolume $SUBVOL"
            btrfs subvolume delete "$SUBVOL"
        fi
        systemctl daemon-reload
        echo
        status
        exit 0
        ;;
    install) ;;
    *)
        echo "Unknown command: $CMD (install [SIZE]|status|remove)" >&2
        exit 1
        ;;
esac

if [[ "$(findmnt -no FSTYPE /)" != "btrfs" ]]; then
    echo "Root file system is not Btrfs; this script only handles Btrfs." >&2
    exit 1
fi

# Size check: numfmt understands 16g / 16G style values
SIZE_BYTES="$(numfmt --from=iec "${SIZE^^}" 2>/dev/null || true)"
if [[ -z "$SIZE_BYTES" || "$SIZE_BYTES" -le 0 ]]; then
    echo "Invalid size: $SIZE (examples: 16g, 8G, 32g)" >&2
    exit 1
fi
FREE_BYTES="$(df --output=avail -B1 / | tail -1)"
if (( SIZE_BYTES + 10 * 1024**3 > FREE_BYTES )); then
    echo "Not enough free space on / for $SIZE plus 10 GiB reserve." >&2
    exit 1
fi

echo "==> Subvolume $SUBVOL"
if btrfs subvolume show "$SUBVOL" >/dev/null 2>&1; then
    echo "exists"
elif [[ -e "$SUBVOL" ]]; then
    echo "$SUBVOL exists but is not a Btrfs subvolume; move it away first." >&2
    exit 1
else
    btrfs subvolume create "$SUBVOL"
fi
chmod 700 "$SUBVOL"

echo "==> Swap file $SWAPFILE ($SIZE)"
CUR_BYTES="$(stat -c %s "$SWAPFILE" 2>/dev/null || echo 0)"
if [[ "$CUR_BYTES" == "$SIZE_BYTES" ]]; then
    echo "exists with the right size"
else
    remove_swapfile
    btrfs filesystem mkswapfile --size "$SIZE" "$SWAPFILE"
fi
chmod 600 "$SWAPFILE"

# SELinux: swapon from systemd needs the swapfile_t label
if command -v semanage >/dev/null 2>&1 && selinuxenabled 2>/dev/null; then
    echo "==> SELinux label swapfile_t"
    semanage fcontext -a -t swapfile_t "$SUBVOL(/.*)?" 2>/dev/null \
        || semanage fcontext -m -t swapfile_t "$SUBVOL(/.*)?"
    restorecon -RF "$SUBVOL"
fi

echo "==> /etc/fstab (pri=$PRIO, below zram's 100)"
sed -i "\#^$SWAPFILE[[:space:]]#d" /etc/fstab
echo "$FSTAB_LINE" >> /etc/fstab
systemctl daemon-reload

echo "==> Enable now"
if ! swapon --show=NAME --noheadings | grep -qx "$SWAPFILE"; then
    swapon --priority "$PRIO" "$SWAPFILE"
fi

echo
status
echo
echo "Done. zram is used first; the swap file takes over when zram is full."
