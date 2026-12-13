#!/usr/bin/env bash
# Touchpad under Miriway: tap-to-click and pinch-to-zoom.
#
# 1. Tap-to-click (tap = left click, double tap = double click, two-finger
#    tap = right click, three-finger tap = middle click). libinput leaves
#    tapping off by default and Miriway does not turn it on, so only pressing
#    the touchpad clicks. Set with touchpad_tap_to_click=true in Miriway's
#    live settings file ~/.config/lxqt/miriway-shell.settings (applied at once).
#
# 2. Pinch-to-zoom. Symptom: pinching on the touchpad does not zoom in Firefox
#    or anywhere else.
#
# Cause: Miriway's compositor (Mir 2.29) does not implement the Wayland
# pointer-gestures protocol (zwp_pointer_gestures_v1; it is not even in
# "miriway-shell --help"'s list of extensions), so the pinch libinput
# recognises is dropped and never reaches an application.
#
# Fix: a small root service (touchpad/duet-pinch-zoom.py) opens its own
# libinput context next to Miriway's, watches for pinch gestures and sends
# Ctrl + mouse wheel on a virtual device, which applications treat as zoom.
# The touchpad is not grabbed: everything else keeps working as before.
# Works with the attached keyboard's touchpad; over Bluetooth the folio's
# touchpad is a plain mouse and has no gestures (see setup-bt-folio.sh).
#
# Usage (as your normal user; asks for sudo itself):
#   ./setup-touchpad.sh [STEP]       install (safe to rerun); STEP is the pinch
#                                    scale change per zoom step, default 1.15
#                                    (smaller = faster zoom, e.g. 1.08)
#   ./setup-touchpad.sh status       show whether the service runs
#   ./setup-touchpad.sh uninstall    remove the service and the tap setting
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "Do not run this with sudo: run it as your normal user: $0" >&2
    exit 1
fi

SRC="$(cd "$(dirname "$0")" && pwd)/touchpad"
NAME=duet-pinch-zoom
BIN=/usr/local/libexec/$NAME
UNIT=/etc/systemd/system/$NAME.service
DROPIN=/etc/systemd/system/$NAME.service.d/step.conf
SETTINGS="${XDG_CONFIG_HOME:-$HOME/.config}/lxqt/miriway-shell.settings"
CMD="${1:-install}"
STEP=1.15
if [[ $CMD =~ ^[0-9]+(\.[0-9]+)?$ ]]; then STEP=$CMD; CMD=install; fi

install_service() {
    if ! python3 -c "import sys; sys.exit(not float('$STEP') > 1.0)"; then
        echo "STEP must be a number greater than 1.0 (got $STEP)" >&2
        exit 2
    fi
    echo "==> Installing $BIN and $UNIT (needs sudo)"
    sudo install -D -m 755 "$SRC/$NAME.py" "$BIN"
    sudo install -m 644 "$SRC/$NAME.service" "$UNIT"
    sudo mkdir -p "${DROPIN%/*}"
    sudo tee "$DROPIN" >/dev/null <<EOF
# Written by setup-touchpad.sh: zoom step = pinch scale change of $STEP
[Service]
ExecStart=
ExecStart=$BIN --step $STEP
EOF
    sudo restorecon -R "$BIN" "$UNIT" "${DROPIN%/*}" 2>/dev/null || true
    sudo systemctl daemon-reload
    sudo systemctl enable "$NAME.service"
    sudo systemctl restart "$NAME.service"
}

# Removes our block and any other active touchpad_tap_to_click line.
remove_tap_setting() {
    [[ -f $SETTINGS ]] || return 0
    sed -i -E -e '/^# >>> setup-touchpad/,/^# <<< setup-touchpad/d' \
              -e '/^touchpad_tap_to_click=/d' "$SETTINGS"
}

install_tap_setting() {
    if [[ ! -f $SETTINGS ]]; then
        echo "Missing $SETTINGS - log in to the LXQt Wayland session once first." >&2
        exit 1
    fi
    echo "==> Tap-to-click in $SETTINGS"
    cp -a "$SETTINGS" "$SETTINGS.bak.$(date +%Y%m%d%H%M%S)"
    remove_tap_setting
    cat >> "$SETTINGS" <<'EOF'
# >>> setup-touchpad (managed by setup-touchpad.sh - edits here are overwritten)
touchpad_tap_to_click=true
# <<< setup-touchpad
EOF
}

status() {
    if [[ -f $UNIT && -f $BIN ]]; then
        echo "Installed: $BIN, $UNIT"
        grep -h '^ExecStart=.' "$DROPIN" 2>/dev/null | sed 's/^/  /'
    else
        echo "Not installed."
    fi
    if grep -qx 'touchpad_tap_to_click=true' "$SETTINGS" 2>/dev/null; then
        echo "Tap-to-click: on"
    else
        echo "Tap-to-click: off (not set in $SETTINGS)"
    fi
    local state
    state=$(systemctl is-active "$NAME.service" 2>/dev/null || true)
    echo "Service: $state"
    if grep -q 'Touchpad' /proc/bus/input/devices; then
        grep -o 'Name=".*Touchpad"' /proc/bus/input/devices | sed 's/^/Touchpad: /'
    else
        echo "Touchpad: none right now (keyboard detached?)"
    fi
    [[ $state == active ]]
}

case "$CMD" in
    install)
        install_tap_setting
        install_service
        echo
        status || { journalctl -u "$NAME.service" -n 10 --no-pager; exit 1; }
        echo
        echo "Done. Tapping clicks now; pinch over a window to zoom it (Ctrl + wheel)."
        ;;
    status)
        status
        ;;
    uninstall)
        echo "==> Removing $NAME (needs sudo)"
        sudo systemctl disable --now "$NAME.service" 2>/dev/null || true
        sudo rm -rf "$BIN" "$UNIT" "${DROPIN%/*}"
        sudo systemctl daemon-reload
        remove_tap_setting
        echo "Removed."
        ;;
    *)
        echo "Usage: $0 [STEP|install|status|uninstall]" >&2
        exit 2
        ;;
esac
