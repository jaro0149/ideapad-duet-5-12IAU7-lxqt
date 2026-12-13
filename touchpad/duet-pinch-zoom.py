#!/usr/bin/python3 -I
"""Touchpad pinch-to-zoom for Miriway (Mir), which does not forward pinches.

Mir has no zwp_pointer_gestures_v1, so the two-finger pinch that libinput
recognises on the touchpad never reaches any application. This service opens
its own libinput context (read-only: the touchpad is not grabbed, Miriway
keeps getting all its events), watches for pinch gestures and turns them into
Ctrl + mouse wheel on a virtual device, which nearly every application treats
as zoom (Firefox, Chromium, Qt and GTK viewers, LibreOffice, terminals, ...):

  fingers apart    Ctrl + wheel up    zoom in
  fingers together Ctrl + wheel down  zoom out

One wheel step is sent each time the pinch scale changes by the step factor
(default 1.15, i.e. 15 %; see --step). Runs as root: it needs to read
/dev/input/event* and write /dev/uinput. Uses libinput and libudev through
ctypes, so no Python packages are needed. Only gesture events are looked at;
nothing is stored or logged.
"""
import argparse
import ctypes
import ctypes.util
import fcntl
import math
import os
import select
import signal
import struct
import sys

# --- libinput (libinput.h) -------------------------------------------------
EVENT_DEVICE_REMOVED = 2
EVENT_GESTURE_PINCH_BEGIN = 803
EVENT_GESTURE_PINCH_UPDATE = 804
EVENT_GESTURE_PINCH_END = 805

OPEN_CB = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_void_p)
CLOSE_CB = ctypes.CFUNCTYPE(None, ctypes.c_int, ctypes.c_void_p)


class LibinputInterface(ctypes.Structure):
    _fields_ = [("open_restricted", OPEN_CB), ("close_restricted", CLOSE_CB)]


def _open_restricted(path, flags, _user_data):
    try:
        return os.open(path, flags)
    except OSError as e:
        return -e.errno


def _close_restricted(fd, _user_data):
    try:
        os.close(fd)
    except OSError:
        pass


def load_libinput():
    li = ctypes.CDLL(ctypes.util.find_library("input") or "libinput.so.10")
    udev = ctypes.CDLL(ctypes.util.find_library("udev") or "libudev.so.1")
    vp, i, d = ctypes.c_void_p, ctypes.c_int, ctypes.c_double
    udev.udev_new.restype = vp
    sigs = {
        "libinput_udev_create_context": (vp, [ctypes.POINTER(LibinputInterface), vp, vp]),
        "libinput_udev_assign_seat": (i, [vp, ctypes.c_char_p]),
        "libinput_get_fd": (i, [vp]),
        "libinput_dispatch": (i, [vp]),
        "libinput_get_event": (vp, [vp]),
        "libinput_event_get_type": (i, [vp]),
        "libinput_event_get_gesture_event": (vp, [vp]),
        "libinput_event_gesture_get_finger_count": (i, [vp]),
        "libinput_event_gesture_get_scale": (d, [vp]),
        "libinput_event_destroy": (None, [vp]),
    }
    for name, (res, args) in sigs.items():
        fn = getattr(li, name)
        fn.restype, fn.argtypes = res, args
    return li, udev


# --- uinput (legacy API, as in duet-keys/duet-fn-keys.py) ------------------
EV_SYN, EV_KEY, EV_REL = 0, 1, 2
REL_X, REL_Y, REL_WHEEL = 0, 1, 8
BTN_LEFT = 0x110
KEY_LEFTCTRL = 29
UI_SET_EVBIT = 0x40045564
UI_SET_KEYBIT = 0x40045565
UI_SET_RELBIT = 0x40045566
UI_DEV_CREATE = 0x5501
UI_DEV_DESTROY = 0x5502
BUS_VIRTUAL = 0x06
EVENT = struct.Struct("llHHi")


def uinput_device(name, product, keys=(), rels=()):
    fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
    if keys:
        fcntl.ioctl(fd, UI_SET_EVBIT, EV_KEY)
        for k in keys:
            fcntl.ioctl(fd, UI_SET_KEYBIT, k)
    if rels:
        fcntl.ioctl(fd, UI_SET_EVBIT, EV_REL)
        for r in rels:
            fcntl.ioctl(fd, UI_SET_RELBIT, r)
    # struct uinput_user_dev: name[80], input_id (4 x u16), ff_effects_max, 4 x 64 abs ints
    dev = struct.pack("80sHHHHi", name.encode(), BUS_VIRTUAL, 0x17EF, product, 1, 0)
    dev += b"\0" * (4 * 64 * 4)
    os.write(fd, dev)
    fcntl.ioctl(fd, UI_DEV_CREATE)
    return fd


def emit(fd, etype, code, value):
    os.write(fd, EVENT.pack(0, 0, etype, code, value))
    os.write(fd, EVENT.pack(0, 0, EV_SYN, 0, 0))


class Zoomer:
    """Ctrl on a virtual keyboard, wheel on a virtual mouse (like real hardware)."""

    def __init__(self, step):
        self.log_step = math.log(step)
        self.kbd = uinput_device("Duet 5 pinch-zoom keyboard", 0x7A01, keys=[KEY_LEFTCTRL])
        # REL_X/REL_Y and BTN_LEFT make libinput treat it as a pointer; never sent.
        self.mouse = uinput_device("Duet 5 pinch-zoom wheel", 0x7A02,
                                   keys=[BTN_LEFT], rels=[REL_X, REL_Y, REL_WHEEL])
        self.ctrl = False
        self.steps = 0

    def begin(self):
        self.steps = 0

    def update(self, scale):
        if scale <= 0:
            return
        target = int(math.log(scale) / self.log_step)  # truncates toward 0
        while self.steps != target:
            direction = 1 if target > self.steps else -1
            if not self.ctrl:
                emit(self.kbd, EV_KEY, KEY_LEFTCTRL, 1)
                self.ctrl = True
            emit(self.mouse, EV_REL, REL_WHEEL, direction)
            self.steps += direction

    def end(self):
        if self.ctrl:
            emit(self.kbd, EV_KEY, KEY_LEFTCTRL, 0)
            self.ctrl = False

    def close(self):
        self.end()
        for fd in (self.kbd, self.mouse):
            try:
                fcntl.ioctl(fd, UI_DEV_DESTROY)
                os.close(fd)
            except OSError:
                pass


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--step", type=float, default=1.15,
                    help="pinch scale change per zoom step (default 1.15 = 15%%)")
    ap.add_argument("--fingers", type=int, default=2,
                    help="react to pinches with this many fingers (default 2, 0 = any)")
    args = ap.parse_args()
    if args.step <= 1.0:
        ap.error("--step must be greater than 1.0")

    li, udev = load_libinput()
    iface = LibinputInterface(OPEN_CB(_open_restricted), CLOSE_CB(_close_restricted))
    ctx = li.libinput_udev_create_context(ctypes.byref(iface), None, udev.udev_new())
    if not ctx or li.libinput_udev_assign_seat(ctx, b"seat0") != 0:
        print("duet-pinch-zoom: cannot create libinput context", file=sys.stderr)
        return 1
    zoom = Zoomer(args.step)

    def stop(*_):
        zoom.close()
        sys.exit(0)
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    fd = li.libinput_get_fd(ctx)
    active = False
    try:
        while True:
            select.select([fd], [], [])
            li.libinput_dispatch(ctx)
            while ev := li.libinput_get_event(ctx):
                etype = li.libinput_event_get_type(ev)
                if etype == EVENT_GESTURE_PINCH_BEGIN:
                    g = li.libinput_event_get_gesture_event(ev)
                    n = li.libinput_event_gesture_get_finger_count(g)
                    active = args.fingers in (0, n)
                    if active:
                        zoom.begin()
                elif etype == EVENT_GESTURE_PINCH_UPDATE and active:
                    g = li.libinput_event_get_gesture_event(ev)
                    zoom.update(li.libinput_event_gesture_get_scale(g))
                elif etype in (EVENT_GESTURE_PINCH_END, EVENT_DEVICE_REMOVED) and active:
                    active = False
                    zoom.end()
                li.libinput_event_destroy(ev)
    finally:
        zoom.close()


if __name__ == "__main__":
    sys.exit(main())
