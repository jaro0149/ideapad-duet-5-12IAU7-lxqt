#!/bin/sh
# Installed as ~/.local/bin/lxqt-leave (ahead of /usr/bin in PATH).
# Miriway runs "lxqt-leave --lockscreen" whenever the session locks or goes
# idle (--lockscreen-app in /usr/share/lxqt/wayland/miriway/lxqt-miriway-wrapper),
# but under Miriway LXQt fails with 'Failed to run ""'. Send --lockscreen to
# duet-lock (no-op if swaylock is already running); everything else goes to
# the real lxqt-leave.
for a in "$@"; do
    [ "$a" = "--lockscreen" ] && exec "$HOME/.local/bin/duet-lock"
done
exec /usr/bin/lxqt-leave "$@"
