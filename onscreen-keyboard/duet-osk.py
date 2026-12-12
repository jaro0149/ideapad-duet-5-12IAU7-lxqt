#!/usr/bin/python3 -I
"""On-screen keyboard (Maliit) only while the Duet 5 keyboard is detached.

Maliit is an input-method keyboard: it pops up whenever a text field gets
focus. With the dock keyboard attached that is unwanted, and the tablet does
not report "tablet mode" to Linux. The dock keyboard (USB 17EF:6139) is present
only while attached, so this runs maliit-keyboard while it is absent and stops
it when it is attached. Re-checks on every USB add/remove (udevadm monitor).
"""
import glob
import os
import select
import signal
import subprocess
import sys
import time

VENDOR, PRODUCT = "17ef", "6139"
MALIIT_ENV = {"QT_QPA_PLATFORM": "wayland",
              "QT_WAYLAND_SHELL_INTEGRATION": "inputpanel-shell"}


def dock_attached():
    for d in glob.glob("/sys/bus/usb/devices/*/idVendor"):
        try:
            base = os.path.dirname(d)
            with open(d) as v, open(os.path.join(base, "idProduct")) as p:
                if v.read().strip() == VENDOR and p.read().strip() == PRODUCT:
                    return True
        except OSError:
            pass
    return False


class Maliit:
    def __init__(self):
        self.proc = None

    def running(self):
        return self.proc is not None and self.proc.poll() is None

    def start(self):
        if not self.running():
            env = dict(os.environ, **MALIIT_ENV)
            self.proc = subprocess.Popen(["maliit-keyboard"], env=env,
                                         stdin=subprocess.DEVNULL)
            print("keyboard detached: on-screen keyboard enabled", flush=True)

    def stop(self):
        if self.running():
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
            print("keyboard attached: on-screen keyboard disabled", flush=True)
        self.proc = None


def main():
    osk = Maliit()
    signal.signal(signal.SIGTERM, lambda *_: (osk.stop(), sys.exit(0)))
    mon = subprocess.Popen(["udevadm", "monitor", "--udev", "--subsystem-match=usb/usb_device"],
                           stdout=subprocess.PIPE, text=True)

    def update():
        time.sleep(1)  # let enumeration settle
        if dock_attached():
            osk.stop()
        else:
            osk.start()

    update()
    while True:
        ready, _, _ = select.select([mon.stdout], [], [], 5.0)
        if ready:
            if not os.read(mon.stdout.fileno(), 65536):
                return 1  # udevadm monitor exited
            update()  # any USB device added/removed: re-check the dock
        elif not osk.running() and not dock_attached():
            osk.start()  # Maliit exited or crashed: start it again


if __name__ == "__main__":
    sys.exit(main())
