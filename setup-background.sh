#!/usr/bin/env bash
# One picture as the background of the SDDM login screen and the swaylock
# lock screen.
#
#  1. The picture is copied to /usr/share/backgrounds/duet5-background.<ext>:
#     the SDDM greeter runs as its own user and cannot read your home folder,
#     and the copy keeps working if the original is moved or deleted.
#  2. Login screen: Fedora's SDDM config names the theme "01-breeze-fedora",
#     which the LXQt spin does not install, so SDDM falls back to its embedded
#     theme, whose background cannot be changed. This selects the installed
#     "maldives" theme (it looks the same) in /etc/sddm.conf.d/10-theme.conf
#     and sets its background in theme.conf.user, which package updates keep.
#  3. Lock screen: image= and scaling=fill in ~/.config/swaylock/config.
#     duet-lock and duet-sleep (setup-duet-keys.sh) read it on every lock, so
#     rerunning setup-duet-keys.sh does not undo it. The black colour they pass
#     stays as the fallback if the picture cannot be loaded.
#
# Usage (as your normal user; asks for sudo itself):
#   ./setup-background.sh <picture>   set the background (JPEG, PNG; safe to rerun)
#   ./setup-background.sh status      show the current setup
#   ./setup-background.sh uninstall   back to the embedded login theme and a black lock screen
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "Do not run this with sudo: run it as your normal user: $0" >&2
    exit 1
fi

BG_BASE=/usr/share/backgrounds/duet5-background
THEME=maldives
THEME_DIR=/usr/share/sddm/themes/$THEME
THEME_USER_CONF=$THEME_DIR/theme.conf.user
SDDM_CONF=/etc/sddm.conf.d/10-theme.conf
SWAYLOCK_CONF="${XDG_CONFIG_HOME:-$HOME/.config}/swaylock/config"

step() { echo; echo "==> $*"; }

usage() {
    echo "Usage: $0 <picture> | status | uninstall" >&2
    exit 1
}

# Remove our image=/scaling= lines from the swaylock config; keep anything else
swaylock_clean() {
    [[ -f $SWAYLOCK_CONF ]] || return 0
    sed -i -e '/^# duet5-background$/d' -e '/^image=/d' -e '/^scaling=/d' "$SWAYLOCK_CONF"
    [[ -s $SWAYLOCK_CONF ]] || rm -f "$SWAYLOCK_CONF"
}

cmd_status() {
    step "Picture"
    ls -l "$BG_BASE".* 2>/dev/null || echo "not installed"
    step "Login screen (SDDM)"
    if [[ -f $SDDM_CONF ]]; then cat "$SDDM_CONF"; else echo "$SDDM_CONF: missing (embedded theme)"; fi
    if [[ -f $THEME_USER_CONF ]]; then cat "$THEME_USER_CONF"; else echo "$THEME_USER_CONF: missing"; fi
    step "Lock screen (swaylock)"
    if grep -E '^(image|scaling)=' "$SWAYLOCK_CONF" 2>/dev/null; then :; else echo "no picture set (black)"; fi
}

cmd_uninstall() {
    step "Login screen: back to SDDM's embedded theme"
    sudo rm -f "$SDDM_CONF" "$THEME_USER_CONF"
    step "Lock screen: back to black"
    swaylock_clean
    step "Remove the picture copy"
    sudo rm -f "$BG_BASE".*
    echo
    echo "Done."
}

cmd_install() {
    local src=$1
    [[ -f $src && -r $src ]] || { echo "Not a readable file: $src" >&2; exit 1; }
    local mime ext
    mime=$(file -b --mime-type -- "$src")
    case "$mime" in
        image/jpeg) ext=jpg ;;
        image/png)  ext=png ;;
        *) echo "Not a JPEG or PNG picture ($mime): $src" >&2; exit 1 ;;
    esac
    [[ -d $THEME_DIR ]] || { echo "SDDM theme $THEME not found in $THEME_DIR" >&2; exit 1; }
    command -v swaylock >/dev/null || echo "Warning: swaylock is not installed (run ./setup-duet-keys.sh)" >&2

    local dst=$BG_BASE.$ext
    step "Copy the picture to $dst"
    # Remove an older copy with another extension, and the file from the
    # earlier manual setup
    sudo rm -f "$BG_BASE".* /usr/share/backgrounds/sddm-login.jpg
    sudo install -D -m 644 -- "$src" "$dst"
    sudo restorecon "$dst" 2>/dev/null || true

    step "Login screen: theme $THEME with this background"
    printf '[General]\nbackground=%s\n' "$dst" | sudo tee "$THEME_USER_CONF" >/dev/null
    sudo mkdir -p "$(dirname "$SDDM_CONF")"
    printf '[Theme]\nCurrent=%s\n' "$THEME" | sudo tee "$SDDM_CONF" >/dev/null

    step "Lock screen: $SWAYLOCK_CONF"
    mkdir -p "$(dirname "$SWAYLOCK_CONF")"
    swaylock_clean
    printf '# duet5-background\nimage=%s\nscaling=fill\n' "$dst" >> "$SWAYLOCK_CONF"

    echo
    echo "Done. The lock screen uses it from the next lock (Meta+L);"
    echo "the login screen from the next logout or reboot."
}

case "${1:-}" in
    ""|-h|--help) usage ;;
    status)       cmd_status ;;
    uninstall)    cmd_uninstall ;;
    *)            cmd_install "$1" ;;
esac
