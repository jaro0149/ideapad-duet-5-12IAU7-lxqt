#!/usr/bin/env bash
# Screen rotation of the built-in portrait panel (DSI-1), everywhere:
#   1. LUKS password prompt / boot splash (Plymouth) and text console:
#      kernel parameter video=DSI-1:panel_orientation=<value>
#      (Mir ignores this property, so the desktop session is not double-rotated)
#   2. SDDM login screen: SDDM's own Miriway gets a copy of the user's
#      ~/.config/miriway-shell.display-config, always with the docked
#      orientation (also when run in tablet mode with the screen turned).
#   3. Desktop: the root service duet-autorotate (autorotate/duet-autorotate.py)
#      - keyboard attached: keeps the docked orientation, i.e. the orientation
#        of DSI-1 in the display config when this script runs with the keyboard
#        attached (default layout; landscape is "right");
#      - keyboard detached (tablet mode): reads the accelerometer through
#        iio-sensor-proxy and, after the tablet is held still for a second,
#        writes the new orientation into the display config (Miriway applies
#        it at once);
#      - touchscreen and stylus (Himax HIMX1234): Miriway maps touches with the
#        physical output size while windows use the scaled (logical) size, so
#        with scale 1.5 every touch lands 1.5x farther from the top-left corner.
#        After every rotation the service writes a libinput calibration matrix
#        (udev LIBINPUT_CALIBRATION_MATRIX) that shrinks touches by 1/scale
#        around the device corner shown top-left, and reconnects the
#        touchscreen so Miriway reads it (about a second without touch).
#
# Usage:
#   ./setup-screen-rotation.sh [right_side_up|left_side_up|upside_down|normal]
#       install everything (safe to rerun). The argument is the boot/LUKS
#       screen orientation, default right_side_up; if that screen ends up
#       rotated the wrong way, rerun with left_side_up.
#       Rerun after changing scale or the docked orientation in the display
#       config (with the keyboard attached).
#   ./setup-screen-rotation.sh status
set -euo pipefail
ARGS=("$@")

CONNECTOR="DSI-1"
CMD="${1:-right_side_up}"
case "$CMD" in
    normal|upside_down|left_side_up|right_side_up|status) ;;
    *) echo "Usage: $0 [right_side_up|left_side_up|upside_down|normal|status]" >&2; exit 1 ;;
esac

# Run as your normal user: the script restarts itself with sudo (it asks for
# your password once). Starting it with sudo directly works too.
if [[ $EUID -ne 0 ]]; then
    exec sudo -- "$(readlink -f "$0")" ${ARGS[@]+"${ARGS[@]}"}
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
TARGET_USER="${SUDO_USER:-$(logname 2>/dev/null || echo root)}"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
USER_DISPLAY_CFG="$TARGET_HOME/.config/miriway-shell.display-config"
SDDM_DISPLAY_CFG="/etc/sddm/miriway-shell.display-config"
SDDM_CONF="/etc/sddm.conf.d/zz-miriway-rotation.conf"
TOUCH_RULE="/etc/udev/rules.d/71-duet-touch-calibration.rules"
SVC=duet-autorotate
SVC_BIN=/usr/local/libexec/$SVC
SVC_UNIT=/etc/systemd/system/$SVC.service
SVC_DROPIN=/etc/systemd/system/$SVC.service.d/config.conf

keyboard_attached() {
    local d
    for d in /sys/bus/usb/devices/*; do
        [[ $(cat "$d/idVendor" 2>/dev/null) == 17ef && $(cat "$d/idProduct" 2>/dev/null) == 6139 ]] && return 0
    done
    return 1
}

# orientation of the first DSI-1 entry (the "default" layout)
display_orientation() {
    awk -v c="$CONNECTOR:" '$1 == c {o = 1; next} o && $1 == "orientation:" {print $2; exit}' "$USER_DISPLAY_CFG"
}

# docked orientation from the installed service, if any
installed_docked() {
    sed -n 's/^ExecStart=.*--docked \([a-z]*\).*/\1/p' "$SVC_DROPIN" 2>/dev/null
}

status() {
    echo "Kernel parameter: $(grep -o "video=${CONNECTOR}:[^ ]*" /proc/cmdline || echo none) (running kernel)"
    echo "Login screen: $( [[ -f $SDDM_CONF ]] && echo "$SDDM_DISPLAY_CFG, orientation $(awk -v c="$CONNECTOR:" '$1 == c {o = 1; next} o && $1 == "orientation:" {print $2; exit}' "$SDDM_DISPLAY_CFG")" || echo "not set up")"
    echo "Autorotation service: $(systemctl is-active $SVC.service 2>/dev/null || true), docked orientation: $(installed_docked)"
    if keyboard_attached; then echo "Keyboard: attached (autorotation paused)"; else echo "Keyboard: detached (autorotation on)"; fi
    echo "Screen orientation (display config): $(display_orientation)"
    echo "Sensor orientation: $(gdbus introspect --system -d net.hadess.SensorProxy -o /net/hadess/SensorProxy -p 2>/dev/null |
        sed -n "s/.*AccelerometerOrientation = '\(.*\)';/\1/p")"
    echo "Touch calibration: $(grep -o 'MATRIX}="[^"]*"' "$TOUCH_RULE" 2>/dev/null | cut -d'"' -f2)"
    journalctl -u $SVC.service -b -n 3 --no-pager -o cat 2>/dev/null | sed 's/^/  log: /'
}

if [[ $CMD == status ]]; then
    status
    exit 0
fi
ORIENTATION=$CMD

if [[ ! -f "$USER_DISPLAY_CFG" ]]; then
    echo "Missing $USER_DISPLAY_CFG - configure rotation in your session first." >&2
    exit 1
fi

# The docked orientation: from the display config while the keyboard is
# attached, otherwise (screen may be turned) from the previous installation.
if keyboard_attached; then
    DOCKED="$(display_orientation)"; DOCKED="${DOCKED:-normal}"
elif [[ -n "$(installed_docked)" ]]; then
    DOCKED="$(installed_docked)"
else
    echo "Attach the keyboard and run this again: the screen orientation with" >&2
    echo "the keyboard attached is taken from $USER_DISPLAY_CFG." >&2
    exit 1
fi
case "$DOCKED" in
    normal|right|inverted|left) ;;
    *) echo "Unknown orientation '$DOCKED' in $USER_DISPLAY_CFG" >&2; exit 1 ;;
esac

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
echo "==> SDDM login screen: $SDDM_DISPLAY_CFG (orientation $DOCKED)"
install -d /etc/sddm
# copy of the user's config with the docked orientation in the first DSI-1 entry
awk -v c="$CONNECTOR:" -v o="$DOCKED" '
    $1 == c {in_out = 1}
    in_out && !done && $1 == "orientation:" {sub(/orientation:[ \t]*[^ \t#]+/, "orientation: " o); done = 1}
    {print}' "$USER_DISPLAY_CFG" > "$SDDM_DISPLAY_CFG"
chmod 644 "$SDDM_DISPLAY_CFG"
install -d /etc/sddm.conf.d
cat > "$SDDM_CONF" <<EOF
# Created by setup-screen-rotation.sh: rotate the login screen like the desktop.
[Wayland]
CompositorCommand=/usr/bin/miriway --add-wayland-extensions=zwlr_layer_shell_v1 --display-config=static=${SDDM_DISPLAY_CFG}
EOF
restorecon -R /etc/sddm "$SDDM_CONF" 2>/dev/null || true

# --- 3. Autorotation and touch calibration (service) --------------------------
echo "==> Autorotation service $SVC (docked orientation: $DOCKED)"
MISSING=()
for p in iio-sensor-proxy python3-gobject; do rpm -q "$p" >/dev/null 2>&1 || MISSING+=("$p"); done
if ((${#MISSING[@]})); then dnf install -y "${MISSING[@]}"; fi
install -D -m 755 "$HERE/autorotate/$SVC.py" "$SVC_BIN"
install -m 644 "$HERE/autorotate/$SVC.service" "$SVC_UNIT"
install -d "${SVC_DROPIN%/*}"
cat > "$SVC_DROPIN" <<EOF
# Written by setup-screen-rotation.sh
[Service]
ExecStart=
ExecStart=$SVC_BIN --config $USER_DISPLAY_CFG --docked $DOCKED
EOF
restorecon -R "$SVC_BIN" "$SVC_UNIT" "${SVC_DROPIN%/*}" 2>/dev/null || true
systemctl daemon-reload
systemctl enable $SVC.service
# On start the service writes the touch calibration for the current
# orientation and scale, and reconnects the touchscreen.
systemctl restart $SVC.service
sleep 3

echo
status
echo
echo "Kernel command line of default entry:"
grubby --info=DEFAULT | grep '^args'
echo
echo "Done. Desktop rotation and touch calibration work now; the boot/LUKS"
echo "screen and the login screen change at the next reboot."
echo "If the LUKS prompt is now upside down or rotated"
echo "the wrong way, run: $0 left_side_up"
