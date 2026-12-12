#!/usr/bin/env bash
# Lenovo Duet 5 BT Folio (the keyboard cover) over Bluetooth.
#
# Symptom: the folio pairs and connects, but keys and touchpad do nothing.
# The kernel log shows
#   hid-multitouch 0005:17EF:6139.*: item fetching failed at offset 511/512
#   hid-multitouch 0005:17EF:6139.*: probe ... failed with error -22
#
# Cause: the folio's HID report descriptor is longer than the 512 bytes the
# Bluetooth spec allows. BlueZ stops every long GATT read at 512 bytes, so the
# kernel gets a descriptor cut in the middle of an item, cannot parse it and
# creates no input device. (Over Bluetooth the folio sends keys fine.)
#
# Fix: a HID-BPF program (bt-folio/Lenovo__Duet5-BT-Folio.bpf.c) trims the
# truncated descriptor to its first 244 bytes, which hold the complete
# keyboard, touchpad-as-mouse, media key and system key collections. The
# vendor-specific collections after that are dropped. udev loads the program
# with udev-hid-bpf each time the folio connects. It is built against the
# running kernel's BTF; HID-BPF programs do not depend on the exact kernel
# version, so kernel updates do not need a rebuild.
#
# Usage (as your normal user; asks for sudo itself):
#   ./setup-bt-folio.sh              build and install (safe to rerun)
#   ./setup-bt-folio.sh status       show whether the fix is installed and active
#   ./setup-bt-folio.sh uninstall    remove the program and udev rule
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "Do not run this with sudo: run it as your normal user: $0" >&2
    exit 1
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/bt-folio"
NAME=Lenovo__Duet5-BT-Folio
WORK="${XDG_CACHE_HOME:-$HOME/.cache}/duet5-bt-folio"
OBJ_DIR=/etc/udev-hid-bpf
OBJ="$OBJ_DIR/$NAME.bpf.o"
RULE=/etc/udev/rules.d/99-duet5-bt-folio.rules
MAC=C4:DD:C0:2B:43:00
MODALIAS='hid:b0005g*v000017EFp00006139'
CMD="${1:-install}"

folio_hid_devices() {
    ls -d /sys/bus/hid/devices/0005:17EF:6139.* 2>/dev/null || true
}

build() {
    echo "==> Build tools (needs sudo)"
    local pkgs=(udev-hid-bpf clang bpftool libbpf-devel)
    local missing=()
    for p in "${pkgs[@]}"; do rpm -q "$p" >/dev/null 2>&1 || missing+=("$p"); done
    if ((${#missing[@]})); then
        sudo dnf install -y "${missing[@]}"
    fi

    echo "==> Building $NAME.bpf.o"
    mkdir -p "$WORK"
    bpftool btf dump file /sys/kernel/btf/vmlinux format c > "$WORK/vmlinux.h"
    clang -O2 -g -Wall -Wno-missing-declarations -target bpf -D__TARGET_ARCH_x86 \
        -I "$WORK" -I "$SRC" \
        -c "$SRC/$NAME.bpf.c" -o "$WORK/$NAME.bpf.o"
    udev-hid-bpf inspect "$WORK/$NAME.bpf.o" | grep -E '"(name|bus|vid|pid)"'  || true
}

install_fix() {
    echo "==> Installing $OBJ and $RULE (needs sudo)"
    sudo install -D -m 644 "$WORK/$NAME.bpf.o" "$OBJ"
    sudo tee "$RULE" >/dev/null <<EOF
# Written by setup-bt-folio.sh: trims the Lenovo Duet 5 BT Folio's HID
# descriptor, which BlueZ cuts at 512 bytes (see bt-folio/$NAME.bpf.c).
ACTION!="add|remove", GOTO="duet5_bt_folio_end"
SUBSYSTEM!="hid", GOTO="duet5_bt_folio_end"
ACTION=="add", ENV{MODALIAS}=="$MODALIAS", RUN{program}+="/usr/bin/udev-hid-bpf add \$sys\$devpath $OBJ"
ACTION=="remove", ENV{MODALIAS}=="$MODALIAS", RUN{program}+="/usr/bin/udev-hid-bpf remove \$sys\$devpath"
LABEL="duet5_bt_folio_end"
EOF
    sudo udevadm control --reload

    echo "==> Trusting the folio, so it may reconnect by itself"
    bluetoothctl trust "$MAC" >/dev/null || true

    # A folio device that is already there (with the broken descriptor) gets
    # the program now; otherwise it applies at the next connection.
    local d
    for d in $(folio_hid_devices); do
        echo "==> Applying to ${d##*/}"
        sudo udevadm trigger --action=add "$d"
    done
    sudo udevadm settle
}

status() {
    local ok=1
    if [[ -f $OBJ && -f $RULE ]]; then
        echo "Installed: $OBJ, $RULE"
    else
        echo "Not installed."; ok=0
    fi
    local d drv found=0
    for d in $(folio_hid_devices); do
        found=1
        drv=$(readlink "$d/driver" 2>/dev/null || true)
        if [[ -n $drv ]]; then
            echo "Folio connected and WORKING: ${d##*/}, driver ${drv##*/}"
            ls "$d/input" 2>/dev/null | sed 's/^/  input device: /'
        else
            echo "Folio connected but NOT working: ${d##*/} has no driver (descriptor not fixed)"
            ok=0
        fi
    done
    ((found)) || echo "The folio is not connected over Bluetooth right now."
    journalctl -b -k --no-pager 2>/dev/null | grep '0005:17EF:6139' | tail -3 | sed 's/^/  log: /'
    ((ok))
}

case "$CMD" in
    install)
        build
        install_fix
        echo
        status || true
        echo
        echo "Done. If the folio does not work yet: detach it from the tablet and"
        echo "attach it again (that makes it reconnect), then run: $0 status"
        ;;
    status)
        status
        ;;
    uninstall)
        echo "==> Removing $OBJ and $RULE (needs sudo)"
        for d in $(folio_hid_devices); do
            sudo /usr/bin/udev-hid-bpf remove "$d" 2>/dev/null || true
        done
        sudo rm -f "$OBJ" "$RULE"
        sudo udevadm control --reload
        rm -rf "$WORK"
        echo "Removed. Build tools (clang, bpftool, libbpf-devel, udev-hid-bpf) stay installed."
        ;;
    *)
        echo "Usage: $0 [install|status|uninstall]" >&2
        exit 2
        ;;
esac
