#!/usr/bin/env bash
# Keyboard layout, language, formats and timezone for a locale, everywhere:
# text console, desktop (LXQt on Miriway), SDDM login screen. Also sets the
# hardware clock to UTC and synchronises the time (NTP). Changes persist.
#
# Usage: ./setup-locale.sh LOCALE [--lang LANG] [--keymap MAP] [--timezone TZ|keep]
#   LOCALE      formats (numbers, dates, currency, units, paper), e.g. sk_SK
#   --lang      language of the desktop and apps, default LOCALE, e.g. en_GB
#   --keymap    keyboard layout (XKB), default from LOCALE's country (sk_SK -> sk)
#   --timezone  default from LOCALE's country if it has a single timezone
#               (sk_SK -> Europe/Bratislava); "keep" leaves it unchanged
# Examples:
#   ./setup-locale.sh sk_SK --lang en_GB   English, Slovak formats, keyboard, time
#   ./setup-locale.sh de_DE --timezone Europe/Berlin
#   ./setup-locale.sh en_GB --keymap us     British English, US keyboard
# Missing locales are installed (glibc-langpack-*). Safe to rerun.
set -euo pipefail
ARGS=("$@")

usage() {
    sed -n 's/^# \{0,1\}//; /^Usage:/,/^Missing/p' "$0" | sed '$d' >&2
    exit 2
}

LOCALE="" LANG_LOCALE="" KEYMAP="" TZ_NAME=""
while (($#)); do
    case "$1" in
        --lang)     LANG_LOCALE="${2:-}"; shift 2 || usage ;;
        --keymap)   KEYMAP="${2:-}"; shift 2 || usage ;;
        --timezone) TZ_NAME="${2:-}"; shift 2 || usage ;;
        -h|--help)  usage ;;
        -*)         echo "Unknown option: $1" >&2; usage ;;
        *)          [[ -z $LOCALE ]] || usage; LOCALE="$1"; shift ;;
    esac
done
[[ -n $LOCALE ]] || usage
X11_MODEL="pc105"

# Run as your normal user: the script restarts itself with sudo (it asks for
# your password once). Starting it with sudo directly works too.
if [[ $EUID -ne 0 ]]; then
    exec sudo -- "$(readlink -f "$0")" ${ARGS[@]+"${ARGS[@]}"}
fi

# sk_SK, sk_SK.UTF-8, sk_SK.utf8 -> sk_SK
normalize() {
    local l="${1%%.*}"
    [[ $l =~ ^[a-z]{2,3}_[A-Z]{2}(@[a-z]+)?$ ]] || { echo "Invalid locale '$1' (expected e.g. sk_SK)" >&2; exit 2; }
    echo "$l"
}
LOCALE="$(normalize "$LOCALE")"
LANG_LOCALE="$(normalize "${LANG_LOCALE:-$LOCALE}")"
COUNTRY="${LOCALE#*_}"; COUNTRY="${COUNTRY%%@*}"

# Make sure both locales exist (Fedora ships them as glibc-langpack-<language>)
have_locale() { locale -a 2>/dev/null | grep -qix "${1}.utf8"; }
for l in "$LOCALE" "$LANG_LOCALE"; do
    if ! have_locale "$l"; then
        echo "==> Installing locale $l (glibc-langpack-${l%%_*})"
        dnf install -y "glibc-langpack-${l%%_*}"
        have_locale "$l" || { echo "Locale $l.UTF-8 does not exist in glibc" >&2; exit 1; }
    fi
done

# Keyboard layout: XKB layout names mostly equal the country code
KEYMAP="${KEYMAP:-${COUNTRY,,}}"
if ! localectl list-x11-keymap-layouts | grep -qx "$KEYMAP"; then
    echo "Keyboard layout '$KEYMAP' does not exist; choose one with --keymap" >&2
    echo "(list: localectl list-x11-keymap-layouts)" >&2
    exit 1
fi

# Timezone: the country's only zone in zone.tab, or --timezone
if [[ -z $TZ_NAME ]]; then
    mapfile -t ZONES < <(awk -F'\t' -v c="$COUNTRY" '$1 == c {print $3}' /usr/share/zoneinfo/zone.tab)
    if ((${#ZONES[@]} == 1)); then
        TZ_NAME="${ZONES[0]}"
    else
        echo "Country $COUNTRY has ${#ZONES[@]} timezones; choose one with --timezone (or --timezone keep):" >&2
        printf '  %s\n' "${ZONES[@]}" >&2
        exit 1
    fi
fi
if [[ $TZ_NAME != keep ]] && ! timedatectl list-timezones | grep -qx "$TZ_NAME"; then
    echo "Unknown timezone '$TZ_NAME' (list: timedatectl list-timezones)" >&2
    exit 1
fi

echo "Locale: language $LANG_LOCALE.UTF-8, formats $LOCALE.UTF-8, keyboard $KEYMAP, timezone $TZ_NAME"

# User whose desktop session config should be updated
TARGET_USER="${SUDO_USER:-$(logname 2>/dev/null || echo root)}"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"

echo "==> Keyboard: console + X11 -> $KEYMAP"
# Writes /etc/X11/xorg.conf.d/00-keyboard.conf and, converted to the closest
# console keymap, /etc/vconsole.conf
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

echo "==> LXQt for $TARGET_USER: keyboard $KEYMAP, language $LANG_LOCALE, formats $LOCALE"
# Language and formats are separate: combinations such as "English (Slovakia)"
# (en_SK) offered by the LXQt locale dialog do not exist in glibc.
LXQT_DIR="$TARGET_HOME/.config/lxqt"
if [[ -d "$LXQT_DIR" ]]; then
    sudo -u "$TARGET_USER" python3 -I - "$LXQT_DIR" "$KEYMAP" "$LANG_LOCALE" "$LOCALE" <<'PY'
import configparser, sys, os
d, layout, lang, fmt = sys.argv[1:5]
loc = {"LANG": lang + ".UTF-8"}
loc.update({k: fmt + ".UTF-8" for k in
            ("LC_NUMERIC", "LC_TIME", "LC_MONETARY", "LC_MEASUREMENT", "LC_PAPER")})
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

if [[ $TZ_NAME == keep ]]; then
    echo "==> Timezone: unchanged ($(timedatectl show -p Timezone --value))"
else
    echo "==> Timezone -> $TZ_NAME (summer/winter time switched automatically)"
    timedatectl set-timezone "$TZ_NAME"
fi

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
