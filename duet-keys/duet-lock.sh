#!/bin/sh
# Lock the screen with duet-lockscreen (PIN pad, works without a keyboard;
# falls back to swaylock while no PIN is set), fully detached from the caller.
# lxqt-leave kills its child process and closes its pipes right after starting
# it, so the lock screen must run in its own session with no inherited stdio;
# this script returns immediately. Output goes to $XDG_RUNTIME_DIR/duet-lock.log.
LOG="${XDG_RUNTIME_DIR:-/tmp}/duet-lock.log"
pgrep -u "$(id -u)" -x 'duet-lockscreen|swaylock' >/dev/null && exit 0
setsid -f "$HOME/.local/bin/duet-lockscreen" </dev/null >>"$LOG" 2>&1
exit 0
