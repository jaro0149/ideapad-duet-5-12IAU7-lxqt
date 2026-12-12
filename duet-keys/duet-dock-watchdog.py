#!/usr/bin/python3 -I
"""Reset the Duet 5 dock keyboard (USB 17EF:6139) when its touchpad breaks.

After the keyboard has connected over Bluetooth while detached, it can come
back over USB in a state where it sends oversized interrupt packets: the kernel
logs "usb 1-3: input irq status -75" (EOVERFLOW) and drops the touchpad data,
so the touchpad stops working until reboot. A USB reset (usbreset) cures it.

This follows the kernel log and resets the keyboard when several overflow
errors from it arrive within a few seconds, at most once every COOLDOWN s.
"""
import re
import subprocess
import sys
import time

VENDOR, PRODUCT = "17ef", "6139"
BURST = 5          # errors ...
WINDOW = 5.0       # ... within this many seconds trigger a reset
COOLDOWN = 30.0    # minimum seconds between resets
LINE = re.compile(r"usb (\S+): input irq status -75")


def is_dock(port):
    try:
        with open(f"/sys/bus/usb/devices/{port}/idVendor") as v, \
             open(f"/sys/bus/usb/devices/{port}/idProduct") as p:
            return v.read().strip() == VENDOR and p.read().strip() == PRODUCT
    except OSError:
        return False


def main():
    log = subprocess.Popen(["journalctl", "-k", "-f", "-n", "0", "-o", "cat"],
                           stdout=subprocess.PIPE, text=True)
    errors, last_reset = [], 0.0
    for line in log.stdout:
        m = LINE.search(line)
        if not m or not is_dock(m.group(1)):
            continue
        now = time.monotonic()
        errors = [t for t in errors if now - t < WINDOW] + [now]
        if len(errors) >= BURST and now - last_reset > COOLDOWN:
            print(f"dock keyboard on {m.group(1)}: USB overflow errors, resetting it", flush=True)
            subprocess.run(["usbreset", f"{VENDOR}:{PRODUCT}"], check=False)
            last_reset, errors = time.monotonic(), []
    return 1


if __name__ == "__main__":
    sys.exit(main())
