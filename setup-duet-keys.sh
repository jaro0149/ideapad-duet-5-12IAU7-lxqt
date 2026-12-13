#!/usr/bin/env bash
# Configure all buttons and Fn keys of the Lenovo IdeaPad Duet 5 (82TQ) and its
# detachable keyboard for the LXQt Wayland session on Miriway (Fedora).
# See README.md for what each key does and why it needs this.
#
# Usage (as your normal user; asks for sudo where needed): ./setup-duet-keys.sh
# Safe to run again: everything is replaced, not duplicated.
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "Do not run this with sudo: run it as your normal user: $0" >&2
    exit 1
fi

SRC="$(cd "$(dirname "$0")" && pwd)/duet-keys"
BIN="$HOME/.local/bin"
CFG="${XDG_CONFIG_HOME:-$HOME/.config}/lxqt"
SETTINGS="$CFG/miriway-shell.settings"
STAMP="$(date +%Y%m%d%H%M%S)"

if [[ ! -f "$SETTINGS" ]]; then
    echo "Missing $SETTINGS - log in to the LXQt Wayland session once first." >&2
    exit 1
fi

step() { echo; echo "==> $*"; }

# ---------------------------------------------------------------------------
# 1. System part (sudo)
# ---------------------------------------------------------------------------
step "Packages: gtk4-layer-shell (PIN lock screen), swaylock (its fallback), grim + slurp + wl-clipboard (screenshots), usbutils (usbreset)"
PKGS=(gtk4-layer-shell python3-gobject swaylock grim slurp wl-clipboard usbutils)  # usbutils: usbreset for duet-dock-watchdog
MISSING=()
for p in "${PKGS[@]}"; do rpm -q "$p" >/dev/null 2>&1 || MISSING+=("$p"); done
if ((${#MISSING[@]})); then sudo dnf install -y "${MISSING[@]}"; else echo "already installed"; fi

step "Fn+F4: remap dock keyboard usage 0x200 to Mic Mute (hwdb)"
sudo install -m 644 "$SRC/61-duet5-dock-keyboard.hwdb" /etc/udev/hwdb.d/61-duet5-dock-keyboard.hwdb
sudo systemd-hwdb update

step "Side volume buttons: allow the logged-in user to read the i8042 device (udev)"
sudo install -m 644 "$SRC/70-duet-volume-buttons.rules" /etc/udev/rules.d/70-duet-volume-buttons.rules
sudo restorecon /etc/udev/hwdb.d/61-duet5-dock-keyboard.hwdb \
                /etc/udev/rules.d/70-duet-volume-buttons.rules 2>/dev/null || true
sudo udevadm control --reload
sudo udevadm trigger --action=change --subsystem-match=input
udevadm settle

step "Fn+F8 / Fn+PrtSc / Fn+Insert: root service duet-fn-keys"
# Older versions of this setup used a service called duet-airplane-key
if [[ -e /etc/systemd/system/duet-airplane-key.service ]]; then
    sudo systemctl disable --now duet-airplane-key.service 2>/dev/null || true
    sudo rm -f /etc/systemd/system/duet-airplane-key.service /usr/local/libexec/duet-airplane-key
fi
sudo install -D -m 755 "$SRC/duet-fn-keys.py" /usr/local/libexec/duet-fn-keys
sudo install -m 644 "$SRC/duet-fn-keys.service" /etc/systemd/system/duet-fn-keys.service
sudo restorecon /usr/local/libexec/duet-fn-keys /etc/systemd/system/duet-fn-keys.service 2>/dev/null || true
sudo systemctl daemon-reload
sudo systemctl enable duet-fn-keys.service
sudo systemctl restart duet-fn-keys.service

step "Dock touchpad: watchdog that resets the keyboard on USB overflow errors"
sudo install -D -m 755 "$SRC/duet-dock-watchdog.py" /usr/local/libexec/duet-dock-watchdog
sudo install -m 644 "$SRC/duet-dock-watchdog.service" /etc/systemd/system/duet-dock-watchdog.service
sudo restorecon /usr/local/libexec/duet-dock-watchdog /etc/systemd/system/duet-dock-watchdog.service 2>/dev/null || true
sudo systemctl daemon-reload
sudo systemctl enable duet-dock-watchdog.service
sudo systemctl restart duet-dock-watchdog.service

# ---------------------------------------------------------------------------
# 2. User part
# ---------------------------------------------------------------------------
step "Helper commands in $BIN"
install -D -m 755 "$SRC/duet-brightness.sh"     "$BIN/duet-brightness"
install -D -m 755 "$SRC/duet-sleep.py"          "$BIN/duet-sleep"
install -D -m 755 "$SRC/duet-lock.sh"           "$BIN/duet-lock"
install -D -m 755 "$SRC/duet-lockscreen.py"     "$BIN/duet-lockscreen"
install -D -m 755 "$SRC/duet-screenshot.sh"     "$BIN/duet-screenshot"
install -D -m 755 "$SRC/duet-volume-repeat.py"  "$BIN/duet-volume-repeat"
# Shadows /usr/bin/lxqt-leave: Miriway runs "lxqt-leave --lockscreen" on every
# lock and idle timeout, and LXQt's own lock fails under Miriway.
install -D -m 755 "$SRC/lxqt-leave-wrapper.sh"  "$BIN/lxqt-leave"
ls -1 "$BIN"/duet-* "$BIN/lxqt-leave"

step "Side volume buttons: hold-to-repeat user service"
install -D -m 644 "$SRC/duet-volume-repeat.service" "$HOME/.config/systemd/user/duet-volume-repeat.service"
systemctl --user daemon-reload
systemctl --user enable duet-volume-repeat.service
systemctl --user restart duet-volume-repeat.service

step "LXQt: use duet-lock as the Wayland screen locker"
python3 -I - "$CFG/lxqt.conf" "$BIN/duet-lock" <<'PY'
import configparser, os, sys
path, cmd = sys.argv[1], sys.argv[2]
cp = configparser.RawConfigParser(); cp.optionxform = str
if os.path.exists(path): cp.read(path)
if not cp.has_section("Screensaver"): cp.add_section("Screensaver")
cp.set("Screensaver", "lock_command_wayland", cmd)
with open(path, "w") as f: cp.write(f, space_around_delimiters=False)
PY

step "Miriway key bindings ($SETTINGS): Fn+F1..F12, PrtSc, power and volume buttons"
cp -a "$SETTINGS" "$SETTINGS.bak.$STAMP"
# Remove our previous block and any binding of the same keys left by older
# versions of this setup (or LXQt defaults that do not work under Wayland).
sed -i -E \
    -e '/^# >>> duet-keys/,/^# <<< duet-keys/d' \
    -e '/^command_plain=(XF86Audio(RaiseVolume|LowerVolume|Mute|MicMute)|XF86MonBrightness(Up|Down)|XF86PowerOff|XF86Calculator|XF86Editor|XF86SelectiveScreenshot|Print):/d' \
    -e '/^command_(shell_)?meta=(l|i|p|Print):/d' \
    "$SETTINGS"
cat >> "$SETTINGS" <<EOF
# >>> duet-keys (managed by setup-duet-keys.sh - edits here are overwritten)
# Fn+F1 / Fn+F2 / Fn+F3: mute / volume down / volume up
# (volume down/up are also the side buttons, held: duet-volume-repeat)
command_plain=XF86AudioMute:wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle
command_plain=XF86AudioLowerVolume:wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-
command_plain=XF86AudioRaiseVolume:wpctl set-volume -l 1.0 @DEFAULT_AUDIO_SINK@ 5%+
# Fn+F4: mic mute
command_plain=XF86AudioMicMute:wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle
# Fn+F5 / Fn+F6: brightness
command_plain=XF86MonBrightnessDown:$BIN/duet-brightness down
command_plain=XF86MonBrightnessUp:$BIN/duet-brightness up
# Fn+F7 (sends Meta+P): file manager
command_meta=p:pcmanfm-qt
# Fn+F9 (sends Meta+I): settings
command_meta=i:lxqt-config
# Fn+F10 (sends Meta+L): lock screen
command_meta=l:$BIN/duet-lock
# Fn+F12: calculator
command_plain=XF86Calculator:qalculate-qt
# Fn+Insert (XF86Editor from duet-fn-keys): text editor
command_plain=XF86Editor:featherpad
# PrtSc: whole screen; Meta+PrtSc and Fn+PrtSc: select an area
command_plain=Print:$BIN/duet-screenshot
command_meta=Print:$BIN/duet-screenshot region
command_plain=XF86SelectiveScreenshot:$BIN/duet-screenshot region
# Power button: lock + sleep
command_plain=XF86PowerOff:$BIN/duet-sleep
# <<< duet-keys
EOF
echo "backup: $SETTINGS.bak.$STAMP"

# ---------------------------------------------------------------------------
step "Status"
printf '%-28s %s\n' "duet-fn-keys (system)" "$(systemctl is-active duet-fn-keys.service)"
printf '%-28s %s\n' "duet-dock-watchdog (system)" "$(systemctl is-active duet-dock-watchdog.service)"
printf '%-28s %s\n' "duet-volume-repeat (user)" "$(systemctl --user is-active duet-volume-repeat.service)"
echo
if [[ ! -f "${XDG_CONFIG_HOME:-$HOME/.config}/duet-lock/pin" ]]; then
    echo "Lock screen: no PIN set yet, so it uses swaylock (password, needs the"
    echo "keyboard). Set a PIN for the touch lock screen: duet-lockscreen --set-pin"
    echo
fi
echo "Done. Miriway reloads key bindings automatically. If Fn+F4 is not yet"
echo "recognised as Mic Mute, unplug and replug the keyboard (or reboot)."
