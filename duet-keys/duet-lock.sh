#!/bin/sh
# Lock the screen with swaylock, fully detached from the caller.
# lxqt-leave kills its child process and closes its pipes right after starting
# it, so swaylock must run in its own session with no inherited stdio; this
# script returns immediately. Output goes to $XDG_RUNTIME_DIR/duet-lock.log.
LOG="${XDG_RUNTIME_DIR:-/tmp}/duet-lock.log"
pgrep -u "$(id -u)" -x swaylock >/dev/null && exit 0
setsid -f swaylock -f -c 000000 </dev/null >>"$LOG" 2>&1
exit 0
