#!/usr/bin/env bash
# Automatic screen brightness from the ambient light sensor.
#
# The light sensor (iio "als", Intel sensor hub, top bezel next to the front
# camera) reads 0 lux when covered up to several thousand lux in daylight.
# The user service duet-auto-brightness (brightness/duet-auto-brightness.py)
# reads it through iio-sensor-proxy and sets the backlight through logind:
# brighter in bright light, darker in the dark, changing smoothly. When you
# change the brightness yourself (Fn+F5/F6), it learns that as your preference
# for that light. Runs all the time, keyboard attached or not.
#
# On/off: Meta+B, or "Auto brightness on/off" in the menu (handy in tablet
# mode); the choice is kept across reboots.
#
# Usage (as your normal user, no sudo needed):
#   ./setup-auto-brightness.sh             install and turn on (safe to rerun)
#   ./setup-auto-brightness.sh status      show state, light level, brightness
#   ./setup-auto-brightness.sh uninstall   remove service, shortcut and menu entry
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "Do not run this with sudo: run it as your normal user: $0" >&2
    exit 1
fi

SRC="$(cd "$(dirname "$0")" && pwd)/brightness"
NAME=duet-auto-brightness
BIN="$HOME/.local/bin"
UNIT="$HOME/.config/systemd/user/$NAME.service"
DESKTOP="$HOME/.local/share/applications/$NAME-toggle.desktop"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/$NAME"
SETTINGS="${XDG_CONFIG_HOME:-$HOME/.config}/lxqt/miriway-shell.settings"
CMD="${1:-install}"

remove_binding() {
    [[ -f $SETTINGS ]] && sed -i -e '/^# >>> auto-brightness/,/^# <<< auto-brightness/d' "$SETTINGS"
    return 0
}

status() {
    local state
    state=$(systemctl --user is-active "$NAME.service" 2>/dev/null || true)
    echo "Service: $state ($(systemctl --user is-enabled "$NAME.service" 2>/dev/null || echo not installed))"
    local b=/sys/class/backlight/intel_backlight
    echo "Brightness: $(( $(<$b/brightness) * 100 / $(<$b/max_brightness) ))%"
    echo "Light: $(awk '{printf "%.1f lux", $1/1000}' /sys/bus/iio/devices/iio:device*/in_illuminance_raw 2>/dev/null | head -1)"
    [[ -f $STATE/offset ]] && echo "Learned offset: $(<"$STATE/offset") % points"
    grep -q '^# >>> auto-brightness' "$SETTINGS" 2>/dev/null && echo "Shortcut: Meta+B"
    journalctl --user -u "$NAME.service" -b -n 3 --no-pager -o cat 2>/dev/null | sed 's/^/  log: /'
    [[ $state == active ]]
}

case "$CMD" in
    install)
        for p in iio-sensor-proxy python3-gobject libnotify; do
            rpm -q "$p" >/dev/null 2>&1 || { echo "Missing package $p: sudo dnf install $p" >&2; exit 1; }
        done
        if [[ ! -f $SETTINGS ]]; then
            echo "Missing $SETTINGS - log in to the LXQt Wayland session once first." >&2
            exit 1
        fi
        echo "==> $BIN/$NAME, $BIN/$NAME-toggle"
        install -D -m 755 "$SRC/$NAME.py" "$BIN/$NAME"
        install -D -m 755 "$SRC/$NAME-toggle.sh" "$BIN/$NAME-toggle"
        echo "==> User service $UNIT"
        install -D -m 644 "$SRC/$NAME.service" "$UNIT"
        systemctl --user daemon-reload
        systemctl --user enable "$NAME.service"
        systemctl --user restart "$NAME.service"
        echo "==> Menu entry $DESKTOP"
        install -D -m 644 "$SRC/$NAME-toggle.desktop" "$DESKTOP"
        echo "==> Meta+B in $SETTINGS"
        cp -a "$SETTINGS" "$SETTINGS.bak.$(date +%Y%m%d%H%M%S)"
        remove_binding
        cat >> "$SETTINGS" <<EOT
# >>> auto-brightness (managed by setup-auto-brightness.sh - edits here are overwritten)
command_meta=b:$BIN/$NAME-toggle
# <<< auto-brightness
EOT
        echo
        sleep 1
        status || { journalctl --user -u "$NAME.service" -n 10 --no-pager; exit 1; }
        echo
        echo "Done. Meta+B (or the menu entry) turns it on and off."
        ;;
    status)
        status
        ;;
    uninstall)
        echo "==> Removing $NAME"
        systemctl --user disable --now "$NAME.service" 2>/dev/null || true
        rm -f "$UNIT" "$BIN/$NAME" "$BIN/$NAME-toggle" "$DESKTOP"
        rm -rf "$STATE"
        systemctl --user daemon-reload
        remove_binding
        echo "Removed. The brightness stays where it is."
        ;;
    *)
        echo "Usage: $0 [install|status|uninstall]" >&2
        exit 2
        ;;
esac
