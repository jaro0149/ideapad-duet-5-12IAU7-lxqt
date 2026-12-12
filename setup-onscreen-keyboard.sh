#!/usr/bin/env bash
# On-screen keyboard (Maliit) for the LXQt Wayland session on Miriway,
# active only while the Duet 5 keyboard is detached.
#
# Maliit is an input-method keyboard: it appears automatically when a text
# field gets focus (apps -> text-input protocol -> Miriway -> zwp_input_method_v1
# / zwp_input_panel_v1 -> Maliit). The user service duet-osk runs it only while
# the dock keyboard (USB 17EF:6139) is absent, i.e. in tablet use.
#
# Usage (as your normal user; asks for sudo to install packages):
#   ./setup-onscreen-keyboard.sh
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "Do not run this with sudo: run it as your normal user: $0" >&2
    exit 1
fi

SRC="$(cd "$(dirname "$0")" && pwd)/onscreen-keyboard"

echo "==> Packages: maliit-keyboard, qt5-qtwayland, qt5-qtsvg (Maliit is a Qt 5 app)"
MISSING=()
# qt5-qtsvg: Shift, Backspace and Enter are SVG icons (Breeze theme); without
# the Qt 5 SVG plugin those keys are blank.
for p in maliit-keyboard qt5-qtwayland qt5-qtsvg; do rpm -q "$p" >/dev/null 2>&1 || MISSING+=("$p"); done
if ((${#MISSING[@]})); then sudo dnf install -y "${MISSING[@]}"; else echo "already installed"; fi

echo "==> Helper, user service and session autostart"
install -D -m 755 "$SRC/duet-osk.py"      "$HOME/.local/bin/duet-osk"
install -D -m 644 "$SRC/duet-osk.service" "$HOME/.config/systemd/user/duet-osk.service"
install -D -m 644 "$SRC/duet-osk.desktop" "$HOME/.config/autostart/duet-osk.desktop"
systemctl --user daemon-reload

echo "==> Desktop icons: no on-screen keyboard"
# Qt treats the desktop icon view (pcmanfm-qt --desktop) as accepting text
# input ("type to find"), and the desktop has focus whenever no window does, so
# Maliit stayed up. Start the desktop with Qt's compose input context instead
# of Wayland text-input: dead keys still work, Maliit is not requested.
# Note: PCManFM-Qt file manager windows run in the same process, so they get
# no on-screen keyboard either (other apps are unaffected).
sed -E 's|^Exec=(.*)$|Exec=env QT_IM_MODULE=compose \1|' /etc/xdg/autostart/lxqt-desktop.desktop \
    > "$HOME/.config/autostart/lxqt-desktop.desktop"
grep '^Exec=' "$HOME/.config/autostart/lxqt-desktop.desktop"

echo "==> Keyboard size: device profile duet5 (30% of the screen height in"
echo "    landscape instead of 39%, 24% in portrait instead of 30%)"
# Maliit reads maliit/keyboard2/devices/<device>.json from the XDG data dirs;
# edit onscreen-keyboard/maliit-duet5.json and rerun to change the size.
install -D -m 644 "$SRC/maliit-duet5.json" \
    "${XDG_DATA_HOME:-$HOME/.local/share}/maliit/keyboard2/devices/duet5.json"
gsettings set org.maliit.keyboard.maliit device duet5

echo "==> Starting it now"
systemctl --user restart duet-osk.service
sleep 3
systemctl --user --no-pager status duet-osk.service | sed -n '1,3p'
journalctl --user -u duet-osk.service -n 3 --no-pager -o cat

echo
echo "Done. Detach the keyboard and tap into a text field to get the on-screen"
echo "keyboard; attach it again and the on-screen keyboard is switched off."
echo "Log out and back in once so the desktop restarts without the on-screen keyboard."
