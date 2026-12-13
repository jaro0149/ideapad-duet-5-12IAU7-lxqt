#!/usr/bin/env bash
# Turn automatic brightness on or off (also across reboots) and say so.
# Bound to Meta+B in Miriway; also in the menu as "Auto brightness on/off".
set -u
SVC=duet-auto-brightness.service
if systemctl --user is-active --quiet "$SVC"; then
    systemctl --user disable --now "$SVC"
    msg="Auto brightness OFF"; icon=display-brightness-symbolic
else
    systemctl --user enable --now "$SVC"
    msg="Auto brightness ON"; icon=display-brightness-symbolic
fi
notify-send -a "Auto brightness" -i "$icon" -t 2000 "$msg" 2>/dev/null || true
