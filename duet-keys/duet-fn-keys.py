#!/usr/bin/python3 -I
"""Fn keys of the Lenovo Duet 5 dock keyboard (USB 17EF:6139) that the kernel drops.

Some Fn combinations send HID consumer usages above the logical maximum (0x23C)
in the keyboard's report descriptor, so the kernel discards them and no input
event is produced. This service reads the raw HID reports of the keyboard
interface and handles them:

  Fn+F8     usage 0x004000  toggle flight mode (rfkill, done here as root)
  Fn+PrtSc  usage 0x320010  emit KEY_SELECTIVE_SCREENSHOT on a virtual keyboard
                            (XF86SelectiveScreenshot, bound in Miriway)
  Fn+Insert usage 0x010010  emit KEY_EDITOR (XF86Editor -> FeatherPad in Miriway)

Only consumer reports (report ID 3) are parsed; nothing is stored or logged.
Exits when the keyboard is unplugged; systemd restarts it.
"""
import fcntl
import glob
import os
import struct
import subprocess
import sys
import time

HID_ID = "0003:000017EF:00006139"
KBD_DESCRIPTOR_PREFIX = bytes.fromhex("05010906")  # Generic Desktop / Keyboard
CONSUMER_REPORT_ID = 3
USAGE_AIRPLANE = 0x004000

# uinput (legacy API, no python-evdev needed)
EV_SYN, EV_KEY = 0, 1
KEY_SELECTIVE_SCREENSHOT = 0x27A
KEY_EDITOR = 0x1A6
# Dropped consumer usages -> key emitted on the virtual keyboard
VIRTUAL_KEYS = {
    0x320010: KEY_SELECTIVE_SCREENSHOT,  # Fn+PrtSc
    0x010010: KEY_EDITOR,                # Fn+Insert
}
UI_SET_EVBIT = 0x40045564
UI_SET_KEYBIT = 0x40045565
UI_DEV_CREATE = 0x5501
EVENT = struct.Struct("llHHi")


class VirtualKeys:
    def __init__(self, keys):
        self.fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
        fcntl.ioctl(self.fd, UI_SET_EVBIT, EV_KEY)
        for k in keys:
            fcntl.ioctl(self.fd, UI_SET_KEYBIT, k)
        # struct uinput_user_dev: name[80], input_id (4 x u16), ff_effects_max, 4 x 64 abs ints
        dev = struct.pack("80sHHHHi", b"Duet 5 dock extra keys", 0x06, 0x17EF, 0x6139, 1, 0)
        dev += b"\0" * (4 * 64 * 4)
        os.write(self.fd, dev)
        fcntl.ioctl(self.fd, UI_DEV_CREATE)

    def tap(self, key):
        for value in (1, 0):
            os.write(self.fd, EVENT.pack(0, 0, EV_KEY, key, value))
            os.write(self.fd, EVENT.pack(0, 0, EV_SYN, 0, 0))


def find_hidraw():
    for node in sorted(glob.glob("/sys/class/hidraw/hidraw*")):
        dev = os.path.join(node, "device")
        try:
            with open(os.path.join(dev, "uevent")) as f:
                if f"HID_ID={HID_ID}" not in f.read():
                    continue
            with open(os.path.join(dev, "report_descriptor"), "rb") as f:
                if f.read(4) != KBD_DESCRIPTOR_PREFIX:
                    continue
        except OSError:
            continue
        return "/dev/" + os.path.basename(node)
    return None


def wifi_on():
    # Wi-Fi works only if every wlan switch in the chain (ideapad_wlan and the
    # card's phy0) is unblocked; after a toggle one of them can be restored to
    # "unblocked" by systemd-rfkill while the other stays blocked.
    out = subprocess.run(["rfkill", "-n", "-o", "TYPE,SOFT"], capture_output=True, text=True).stdout
    states = [line.split()[1] for line in out.splitlines() if line.split()[:1] == ["wlan"]]
    return bool(states) and all(s == "unblocked" for s in states)


def toggle_radios():
    # Decide by Wi-Fi only; Bluetooth may legitimately be off on its own.
    if wifi_on():
        subprocess.run(["rfkill", "block", "all"], check=False)
        return
    # Unblocking the ideapad_* switches makes phy0/hci0 disappear and come back,
    # and systemd-rfkill restores their saved "blocked" state when they do.
    # Keep unblocking for a few seconds to catch the re-registered devices.
    for _ in range(10):
        subprocess.run(["rfkill", "unblock", "all"], check=False)
        time.sleep(0.5)


def main():
    path = find_hidraw()
    if not path:
        print("Duet 5 dock keyboard not found", file=sys.stderr)
        return 1
    keys = VirtualKeys(sorted(set(VIRTUAL_KEYS.values())))
    fd = os.open(path, os.O_RDONLY)
    pressed = None
    while True:
        try:
            data = os.read(fd, 64)
        except OSError:
            return 1  # keyboard detached
        if not data:
            return 1
        if data[0] != CONSUMER_REPORT_ID or len(data) < 4:
            continue
        usage = int.from_bytes(data[1:4], "little")
        if usage == 0:
            pressed = None
            continue
        if usage == pressed:
            continue
        pressed = usage
        if usage == USAGE_AIRPLANE:
            toggle_radios()
        elif usage in VIRTUAL_KEYS:
            keys.tap(VIRTUAL_KEYS[usage])


if __name__ == "__main__":
    sys.exit(main())
