#!/usr/bin/env bash
# Rotate the built-in portrait panel (DSI-1) for the screens that do not use
# the user's ~/.config/miriway-shell.display-config:
#   1. LUKS password prompt / boot splash (Plymouth) and text console:
#      kernel parameter video=DSI-1:panel_orientation=<value>
#      (Mir ignores this property, so the desktop session is not double-rotated)
#   2. SDDM login screen: SDDM's own Miriway gets a copy of the display config.
#   3. Touchscreen and stylus (Himax HIMX1234): Miriway maps touches with the
#      physical output size while windows use the scaled (logical) size, so with
#      scale 1.5 every touch lands 1.5x farther from the top-left corner. A
#      libinput calibration matrix (udev LIBINPUT_CALIBRATION_MATRIX) shrinks
#      touches by 1/scale around the device corner that is shown top-left.
#      Computed from the orientation and scale of DSI-1 in the display config;
#      rerun this script after changing either of them.
#
# Usage: sudo ./setup-screen-rotation.sh [right_side_up|left_side_up|upside_down|normal]
#   Default: right_side_up. If the boot/LUKS screen ends up rotated the wrong
#   way, rerun with left_side_up.
set -euo pipefail

CONNECTOR="DSI-1"
ORIENTATION="${1:-right_side_up}"
case "$ORIENTATION" in
    normal|upside_down|left_side_up|right_side_up) ;;
    *) echo "Invalid orientation: $ORIENTATION" >&2; exit 1 ;;
esac

if [[ $EUID -ne 0 ]]; then
    echo "Run as root: sudo $0 [orientation]" >&2
    exit 1
fi

TARGET_USER="${SUDO_USER:-$(logname 2>/dev/null || echo root)}"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
USER_DISPLAY_CFG="$TARGET_HOME/.config/miriway-shell.display-config"

# --- 1. Kernel parameter for Plymouth (LUKS prompt) and console -------------
ARG="video=${CONNECTOR}:panel_orientation=${ORIENTATION}"
echo "==> Kernel parameter: $ARG (all installed kernels)"
# Remove any previous video=DSI-1:... argument, then add the new one
for old in $(grep -o "video=${CONNECTOR}:[^ ]*" /proc/cmdline /boot/loader/entries/*.conf 2>/dev/null | cut -d: -f2- | sort -u); do
    grubby --update-kernel=ALL --remove-args="$old"
done
grubby --update-kernel=ALL --args="$ARG"

# Make future kernels inherit the parameter too
if [[ -f /etc/default/grub ]]; then
    sed -i -E "s/ ?video=${CONNECTOR}:[^ \"]*//g" /etc/default/grub
    sed -i -E "s/^(GRUB_CMDLINE_LINUX=\"[^\"]*)\"/\1 ${ARG}\"/" /etc/default/grub
fi
if [[ -f /etc/kernel/cmdline ]]; then
    sed -i -E "s/ ?video=${CONNECTOR}:[^ ]*//g; s/\$/ ${ARG}/" /etc/kernel/cmdline
fi

# --- 2. SDDM login screen -----------------------------------------------------
SDDM_DISPLAY_CFG="/etc/sddm/miriway-shell.display-config"
SDDM_CONF="/etc/sddm.conf.d/zz-miriway-rotation.conf"
echo "==> SDDM login screen: $SDDM_DISPLAY_CFG"
if [[ ! -f "$USER_DISPLAY_CFG" ]]; then
    echo "Missing $USER_DISPLAY_CFG - configure rotation in your session first." >&2
    exit 1
fi
install -D -m 644 "$USER_DISPLAY_CFG" "$SDDM_DISPLAY_CFG"
install -d /etc/sddm.conf.d
cat > "$SDDM_CONF" <<EOF
# Created by setup-screen-rotation.sh: rotate the login screen like the desktop.
[Wayland]
CompositorCommand=/usr/bin/miriway --add-wayland-extensions=zwlr_layer_shell_v1 --display-config=static=${SDDM_DISPLAY_CFG}
EOF
restorecon -R /etc/sddm "$SDDM_CONF" 2>/dev/null || true

# --- 3. Touchscreen / stylus calibration for display scaling -------------------
TOUCH_RULE="/etc/udev/rules.d/71-duet-touch-calibration.rules"
# orientation and scale of the first DSI-1 entry (the "default" layout)
read -r DISP_ORIENT DISP_SCALE < <(awk -v c="$CONNECTOR:" '
    $1 == c {in_out = 1; next}
    in_out && $1 == "orientation:" && !o {o = $2}
    in_out && $1 == "scale:" && !s {s = $2}
    o && s {exit}
    END {print (o ? o : "normal"), (s ? s : "1")}' "$USER_DISPLAY_CFG")
echo "==> Touch calibration for $CONNECTOR: orientation=$DISP_ORIENT scale=$DISP_SCALE"

# Device corner (normalised x y) that appears at the top-left of the screen.
# Verified for "right" on the Duet 5: top-left of the screen = device (1, 0).
case "$DISP_ORIENT" in
    normal)   ANCHOR="0 0" ;;
    right)    ANCHOR="1 0" ;;
    inverted) ANCHOR="1 1" ;;
    left)     ANCHOR="0 1" ;;
    *) echo "Unknown orientation '$DISP_ORIENT' in $USER_DISPLAY_CFG" >&2; exit 1 ;;
esac
MATRIX="$(awk -v s="$DISP_SCALE" -v a="$ANCHOR" 'BEGIN {
    split(a, p, " "); k = 1 / s
    printf "%.6f 0 %.6f 0 %.6f %.6f", k, p[1] * (1 - k), k, p[2] * (1 - k) }')"

if awk -v s="$DISP_SCALE" 'BEGIN {exit !(s == 1)}'; then
    echo "Scale is 1: no calibration needed"
    rm -f "$TOUCH_RULE"
else
    echo "LIBINPUT_CALIBRATION_MATRIX=\"$MATRIX\""
    cat > "$TOUCH_RULE" <<EOF
# Created by setup-screen-rotation.sh: compensate Miriway's touch mapping at
# scale $DISP_SCALE, orientation $DISP_ORIENT (touchscreen + stylus).
ACTION=="add|change", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="HIMX1234:00 *", ENV{LIBINPUT_CALIBRATION_MATRIX}="$MATRIX"
EOF
    restorecon "$TOUCH_RULE" 2>/dev/null || true
fi
udevadm control --reload
udevadm trigger --action=change --subsystem-match=input
udevadm settle

echo
echo "Kernel command line of default entry:"
grubby --info=DEFAULT | grep '^args'
echo
echo "Done. Reboot to apply (touch calibration: log out and back in is enough)."
echo "If the LUKS prompt is now upside down or rotated"
echo "the wrong way, run: sudo $0 left_side_up"
