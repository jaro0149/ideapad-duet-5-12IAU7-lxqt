#!/usr/bin/env bash
# Set Slovak keyboard, Slovak timezone (Europe/Bratislava, CET/CEST with
# automatic summer/winter time) and synchronise the clock. Changes persist.
#
# Usage: sudo ./setup-slovak-locale.sh
set -euo pipefail

TZ_NAME="Europe/Bratislava"
KEYMAP="sk"
X11_MODEL="pc105"

if [[ $EUID -ne 0 ]]; then
    echo "Run as root: sudo $0" >&2
    exit 1
fi

# User whose desktop session config should be updated
TARGET_USER="${SUDO_USER:-$(logname 2>/dev/null || echo root)}"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"

echo "==> Keyboard: console + X11 -> $KEYMAP"
# Writes /etc/vconsole.conf and /etc/X11/xorg.conf.d/00-keyboard.conf
localectl set-keymap "$KEYMAP"
localectl set-x11-keymap "$KEYMAP" "$X11_MODEL"

echo "==> Keyboard: Miriway (Wayland) sessions for $TARGET_USER -> $KEYMAP"
# Mir uses the first config file it finds, so a user file must contain the
# full default config plus our keymap line.
#  - LXQt Wayland session: ~/.config/lxqt/miriway-shell.config
#    (lxqt-miriway-wrapper sets MIRIWAY_CONFIG_DIR=lxqt)
#  - plain Miriway session: ~/.config/miriway-shell.config
set_mir_keymap() {
    local user_cfg="$1" default_cfg="$2"
    if [[ -f "$user_cfg" ]]; then
        cp -a "$user_cfg" "$user_cfg.bak.$(date +%Y%m%d%H%M%S)"
    elif [[ -f "$default_cfg" ]]; then
        install -D -o "$TARGET_USER" -g "$(id -gn "$TARGET_USER")" -m 644 "$default_cfg" "$user_cfg"
    else
        return 0
    fi
    sed -i '/^keymap=/d' "$user_cfg"
    echo "keymap=$KEYMAP" >> "$user_cfg"
    chown "$TARGET_USER:" "$user_cfg"
}
set_mir_keymap "$TARGET_HOME/.config/lxqt/miriway-shell.config" \
               /usr/share/lxqt/wayland/miriway/miriway-shell.config
set_mir_keymap "$TARGET_HOME/.config/miriway-shell.config" \
               /etc/xdg/xdg-miriway/miriway-shell.config

# Miriway >= 26.08 keeps keymap in $XDG_CONFIG_HOME[/$MIRIWAY_CONFIG_DIR]/miriway-shell.settings
# (migrated once from miriway-shell.config). Miriway keeps existing keys and
# only appends commented defaults, so creating the file with keymap= is safe.
set_mir_settings_keymap() {
    local file="$1" owner="$2"
    install -d -o "$owner" -g "$(id -gn "$owner")" "$(dirname "$file")"
    if [[ -f "$file" ]]; then
        sed -i '/^keymap=/d' "$file"
    fi
    echo "keymap=$KEYMAP" >> "$file"
    chown "$owner:" "$file"
}
for f in "$TARGET_HOME/.config/lxqt/miriway-shell.settings" \
         "$TARGET_HOME/.config/miriway-shell.settings"; do
    [[ -f "$f" ]] && set_mir_settings_keymap "$f" "$TARGET_USER"
done

echo "==> Keyboard: SDDM login screen (Miriway as user sddm) -> $KEYMAP"
if getent passwd sddm >/dev/null; then
    SDDM_HOME="$(getent passwd sddm | cut -d: -f6)"
    set_mir_settings_keymap "$SDDM_HOME/.config/miriway-shell.settings" sddm
    restorecon -R "$SDDM_HOME/.config" 2>/dev/null || true
fi

echo "==> LXQt for $TARGET_USER: keyboard $KEYMAP, English language, Slovak formats"
# Note: "en_SK.UTF-8" (English (Slovakia) in the LXQt locale dialog) does not
# exist in glibc; use English messages + sk_SK formats instead.
LXQT_DIR="$TARGET_HOME/.config/lxqt"
if [[ -d "$LXQT_DIR" ]]; then
    sudo -u "$TARGET_USER" python3 -I - "$LXQT_DIR" "$KEYMAP" <<'PY'
import configparser, sys, os
d, layout = sys.argv[1], sys.argv[2]
loc = {"LANG": "en_GB.UTF-8", "LC_NUMERIC": "sk_SK.UTF-8", "LC_TIME": "sk_SK.UTF-8",
       "LC_MONETARY": "sk_SK.UTF-8", "LC_MEASUREMENT": "sk_SK.UTF-8", "LC_PAPER": "sk_SK.UTF-8"}
for fn, sec, vals in (("session.conf", "Keyboard", {"layout": layout}),
                      ("session.conf", "Environment", loc),
                      ("lxqt-config-locale.conf", "Formats", loc)):
    path = os.path.join(d, fn)
    cp = configparser.RawConfigParser(); cp.optionxform = str
    if os.path.exists(path): cp.read(path)
    if not cp.has_section(sec): cp.add_section(sec)
    for k, v in vals.items(): cp.set(sec, k, v)
    with open(path, "w") as f: cp.write(f, space_around_delimiters=False)
PY
fi

echo "==> Timezone -> $TZ_NAME (CET in winter, CEST in summer, switched automatically)"
timedatectl set-timezone "$TZ_NAME"

echo "==> Hardware clock -> UTC (required for correct DST switching)"
timedatectl set-local-rtc 0

echo "==> Time synchronisation (NTP)"
timedatectl set-ntp true
systemctl enable --now chronyd.service >/dev/null 2>&1 || true
if command -v chronyc >/dev/null; then
    chronyc -a 'burst 4/4' >/dev/null 2>&1 || true
    sleep 5
    chronyc -a makestep >/dev/null 2>&1 || true
fi
hwclock --systohc --utc

echo
localectl status
echo
timedatectl status
echo
echo "Done. Log out and back in (or reboot) for the desktop keyboard layout to apply."
