#!/usr/bin/python3 -I
"""Auto-repeat for the Lenovo Duet 5 side volume buttons.

Miriway's command shortcuts (see setup-duet-keys.sh) change the volume once
per press. This helper reads only the built-in i8042 "AT keyboard" device,
which on the Duet 5 carries just the side buttons, and keeps changing the
volume while a button is held. The first step on press is left to Miriway.
"""
import os
import select
import struct
import subprocess
import sys
import time

DEVICE = "/dev/input/by-path/platform-i8042-serio-0-event-kbd"
DELAY = 0.40      # seconds held before repeating starts
INTERVAL = 0.12   # seconds between repeated steps
STEP = os.environ.get("VOLUME_STEP", "5%")

EV_KEY = 1
KEY_VOLUMEDOWN, KEY_VOLUMEUP = 114, 115
EVENT = struct.Struct("llHHi")  # struct input_event on 64-bit


def step(code):
    if code == KEY_VOLUMEUP:
        cmd = ["wpctl", "set-volume", "-l", "1.0", "@DEFAULT_AUDIO_SINK@", STEP + "+"]
    else:
        cmd = ["wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@", STEP + "-"]
    subprocess.run(cmd, check=False)


def main():
    try:
        fd = os.open(DEVICE, os.O_RDONLY)
    except OSError as e:
        print(f"cannot open {DEVICE}: {e}", file=sys.stderr)
        return 1  # systemd restarts us (e.g. ACL not granted yet)

    held, next_at = None, 0.0
    buf = b""
    while True:
        timeout = max(0.0, next_at - time.monotonic()) if held else None
        ready, _, _ = select.select([fd], [], [], timeout)
        if not ready:
            step(held)
            next_at = time.monotonic() + INTERVAL
            continue
        data = os.read(fd, EVENT.size * 64)
        if not data:
            return 1
        buf += data
        while len(buf) >= EVENT.size:
            _, _, etype, code, value = EVENT.unpack_from(buf)
            buf = buf[EVENT.size:]
            if etype != EV_KEY or code not in (KEY_VOLUMEUP, KEY_VOLUMEDOWN):
                continue
            if value == 1:                      # pressed
                held, next_at = code, time.monotonic() + DELAY
            elif value == 0 and code == held:   # released
                held = None


if __name__ == "__main__":
    sys.exit(main())
