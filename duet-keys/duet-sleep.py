#!/usr/bin/python3 -I
"""Power button -> sleep, for the LXQt Wayland session on Miriway.

lxqt-powermanagement blocks logind's own power-key handling but, under Wayland,
never receives the key (lxqt-globalkeysd is X11-only), so Miriway calls this.
The screen is locked by LXQt's "lock before sleep" hook (lock_command_wayland).

The press that wakes the tablet can arrive after resume; presses within
HOLDOFF seconds of waking are ignored so it does not go straight back to sleep.
CLOCK_MONOTONIC stops during suspend, CLOCK_BOOTTIME does not.
"""
import os
import subprocess
import time

HOLDOFF = 10.0
STATE = os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "duet-sleep.state")

mono = time.clock_gettime(time.CLOCK_MONOTONIC)
slept = time.clock_gettime(time.CLOCK_BOOTTIME) - mono  # total time asleep since boot

try:
    with open(STATE) as f:
        last_mono, last_slept = map(float, f.read().split())
    # We slept since the last suspend request and have been awake < HOLDOFF s
    if slept - last_slept > 1.0 and mono - last_mono < HOLDOFF:
        raise SystemExit(0)
except (OSError, ValueError):
    pass

with open(STATE, "w") as f:
    f.write(f"{mono} {slept}")
# Lock first: "duet-lockscreen --daemonize" (or its fallback "swaylock -f")
# returns only after the lock is in place, so waiting for it guarantees a
# locked screen on wake.
if subprocess.run(["pgrep", "-u", str(os.getuid()), "-x", "duet-lockscreen|swaylock"],
                  stdout=subprocess.DEVNULL).returncode != 0:
    log = open(os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "duet-lock.log"), "a")
    try:
        subprocess.run([os.path.expanduser("~/.local/bin/duet-lockscreen"), "--daemonize"],
                       stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                       start_new_session=True, timeout=5)
    except subprocess.TimeoutExpired:
        pass
subprocess.run(["systemctl", "suspend"], check=False)
