#!/usr/bin/python3 -I
"""Screen autorotation for the Duet 5 in tablet mode (keyboard detached).

Miriway has no Wayland protocol for other programs to rotate the screen, but
it re-reads its display configuration file when the file changes. This
service:

  * watches whether the dock keyboard (USB 17EF:6139) is attached; the tablet
    has no tablet-mode switch. Over Bluetooth the folio counts as detached.
  * while detached, claims the accelerometer from iio-sensor-proxy (D-Bus
    net.hadess.SensorProxy) and, once an orientation has been steady for
    --settle seconds, writes it as "orientation:" of the panel (DSI-1) into
    the display configuration file;
  * when the keyboard is attached, releases the accelerometer (no polling, no
    battery cost) and returns the screen to --docked (default: right,
    landscape);
  * after each rotation rewrites the touchscreen/stylus calibration
    (udev LIBINPUT_CALIBRATION_MATRIX) for the
    new orientation and reconnects the touchscreen, so Miriway reads it.

Runs as root (udev rule, touchscreen rebind); the display configuration file
keeps its owner and mode. Nothing is logged except the rotations.
"""
import argparse
import glob
import os
import re
import sys
import time

from gi.repository import Gio, GLib

DOCK_VENDOR, DOCK_PRODUCT = "17ef", "6139"
DOCK_POLL_SECONDS = 2
CONNECTOR = "DSI-1"
TOUCH_RULE = "/etc/udev/rules.d/71-duet-touch-calibration.rules"
TOUCH_I2C = "i2c-HIMX1234:00"
SENSOR_BUS = "net.hadess.SensorProxy"
SENSOR_PATH = "/net/hadess/SensorProxy"

# iio-sensor-proxy orientation -> Miriway orientation of DSI-1.
# right-up and normal are verified on the Duet 5 (sensor frame = panel frame).
SENSOR_TO_OUTPUT = {
    "normal": "normal",
    "right-up": "right",
    "bottom-up": "inverted",
    "left-up": "left",
}
# Panel corner (normalised device x, y) shown at the top left of the screen.
# normal and right verified (as in setup-screen-rotation.sh).
ANCHOR = {"normal": (0, 0), "right": (1, 0), "inverted": (1, 1), "left": (0, 1)}


def log(msg):
    print(msg, flush=True)


def dock_attached():
    for d in glob.glob("/sys/bus/usb/devices/*/idVendor"):
        try:
            base = os.path.dirname(d)
            with open(d) as v, open(os.path.join(base, "idProduct")) as p:
                if v.read().strip() == DOCK_VENDOR and p.read().strip() == DOCK_PRODUCT:
                    return True
        except OSError:
            pass
    return False


# --- display configuration ---------------------------------------------------
def _output_block(lines):
    """Line range (start, end) of the first DSI-1 block (the default layout)."""
    for i, line in enumerate(lines):
        if line.strip() == CONNECTOR + ":":
            indent = len(line) - len(line.lstrip())
            j = i + 1
            while j < len(lines):
                s = lines[j]
                if s.strip() and not s.lstrip().startswith("#") and \
                        len(s) - len(s.lstrip()) <= indent:
                    break
                j += 1
            return i + 1, j
    raise ValueError(f"{CONNECTOR} not found")


def read_display(path):
    """(orientation, scale) of DSI-1 in the default layout."""
    with open(path) as f:
        lines = f.read().splitlines()
    start, end = _output_block(lines)
    orient, scale = "normal", 1.0
    for line in lines[start:end]:
        m = re.match(r"\s*(orientation|scale):\s*([^\s#]+)", line)
        if m and m.group(1) == "orientation":
            orient = m.group(2)
        elif m:
            scale = float(m.group(2))
    return orient, scale


def write_orientation(path, orient):
    with open(path) as f:
        text = f.read()
    lines = text.splitlines(keepends=True)
    start, end = _output_block([l.rstrip("\n") for l in lines])
    for i in range(start, end):
        m = re.match(r"(\s*orientation:\s*)([^\s#]+)(.*)", lines[i], re.S)
        if m:
            lines[i] = m.group(1) + orient + m.group(3)
            break
    else:
        indent = re.match(r"\s*", lines[start]).group(0) if start < len(lines) else "        "
        lines.insert(start, f"{indent}orientation: {orient}\n")
    # Replace the file (Miriway reacts to that reliably); keep owner and mode.
    st = os.stat(path)
    tmp = path + ".autorotate.tmp"
    with open(tmp, "w") as f:
        f.write("".join(lines))
    os.chown(tmp, st.st_uid, st.st_gid)
    os.chmod(tmp, st.st_mode & 0o7777)
    os.replace(tmp, path)


# --- touchscreen ---------------------------------------------------------------
def write_touch_rule(orient, scale):
    k = 1 / scale
    ax, ay = ANCHOR[orient]
    matrix = f"{k:.6f} 0 {ax * (1 - k):.6f} 0 {k:.6f} {ay * (1 - k):.6f}"
    rule = (
        "# Written by duet-autorotate (setup-screen-rotation.sh): compensate Miriway's\n"
        f"# touch mapping at scale {scale:g}, orientation {orient} (touchscreen + stylus).\n"
        'ACTION=="add|change", SUBSYSTEM=="input", KERNEL=="event*", '
        f'ATTRS{{name}}=="HIMX1234:00 *", ENV{{LIBINPUT_CALIBRATION_MATRIX}}="{matrix}"\n'
    )
    try:
        with open(TOUCH_RULE) as f:
            if f.read() == rule:
                return False
    except OSError:
        pass
    tmp = TOUCH_RULE + ".tmp"
    with open(tmp, "w") as f:
        f.write(rule)
    os.chmod(tmp, 0o644)
    os.replace(tmp, TOUCH_RULE)
    os.system(f"restorecon {TOUCH_RULE} 2>/dev/null")
    return True


def reconnect_touchscreen():
    """Unbind and bind the touchscreen so libinput (Miriway) re-reads udev."""
    os.system("udevadm control --reload")
    drv = os.path.realpath(f"/sys/bus/i2c/devices/{TOUCH_I2C}/driver")
    if not os.path.isdir(drv):
        return
    for action in ("unbind", "bind"):
        try:
            with open(os.path.join(drv, action), "w") as f:
                f.write(TOUCH_I2C)
        except OSError as e:
            log(f"touchscreen {action} failed: {e}")
        time.sleep(0.5)


# --- service -------------------------------------------------------------------
class AutoRotate:
    def __init__(self, args):
        self.config = args.config
        self.docked_orient = args.docked
        self.settle_ms = int(args.settle * 1000)
        self.bus = Gio.bus_get_sync(Gio.BusType.SYSTEM)
        self.proxy = None
        self.claimed = False
        self.docked = None
        self.pending = None
        self.settle_id = 0
        Gio.bus_watch_name_on_connection(self.bus, SENSOR_BUS, Gio.BusNameWatcherFlags.NONE,
                                         self.sensor_appeared, self.sensor_vanished)
        self.check_dock()
        GLib.timeout_add_seconds(DOCK_POLL_SECONDS, self.check_dock)

    def apply(self, orient, why):
        try:
            current, scale = read_display(self.config)
        except (OSError, ValueError) as e:
            log(f"cannot read {self.config}: {e}")
            return
        if current != orient:
            write_orientation(self.config, orient)
            log(f"{why}: screen {current} -> {orient}")
        if write_touch_rule(orient, scale):
            reconnect_touchscreen()

    # dock keyboard
    def check_dock(self):
        docked = dock_attached()
        if docked != self.docked:
            self.docked = docked
            self.cancel_pending()
            if docked:
                self.release()
                self.apply(self.docked_orient, "keyboard attached")
            else:
                log("keyboard detached: autorotation on")
                self.claim()
        return True

    # accelerometer
    def sensor_appeared(self, _conn, _name, _owner):
        self.proxy = Gio.DBusProxy.new_sync(self.bus, Gio.DBusProxyFlags.NONE, None,
                                            SENSOR_BUS, SENSOR_PATH, SENSOR_BUS)
        self.proxy.connect("g-properties-changed", self.properties_changed)
        self.claimed = False
        if self.docked is False:
            self.claim()

    def sensor_vanished(self, _conn, _name):
        self.proxy, self.claimed = None, False

    def claim(self):
        if self.proxy and not self.claimed:
            try:
                self.proxy.call_sync("ClaimAccelerometer", None, Gio.DBusCallFlags.NONE, -1, None)
                self.claimed = True
                self.orientation_changed(self.sensor_orientation())
            except GLib.Error as e:
                log(f"ClaimAccelerometer failed: {e.message}")

    def release(self):
        if self.proxy and self.claimed:
            try:
                self.proxy.call_sync("ReleaseAccelerometer", None, Gio.DBusCallFlags.NONE, -1, None)
            except GLib.Error:
                pass
        self.claimed = False

    def sensor_orientation(self):
        v = self.proxy.get_cached_property("AccelerometerOrientation") if self.proxy else None
        return v.unpack() if v else "undefined"

    def properties_changed(self, _proxy, changed, _invalidated):
        props = changed.unpack()
        if "AccelerometerOrientation" in props and self.claimed and not self.docked:
            self.orientation_changed(props["AccelerometerOrientation"])

    def orientation_changed(self, value):
        orient = SENSOR_TO_OUTPUT.get(value)
        if orient is None:  # "undefined": lying flat or unknown
            return
        self.cancel_pending()
        self.pending = orient
        self.settle_id = GLib.timeout_add(self.settle_ms, self.settled)

    def settled(self):
        self.settle_id = 0
        if self.pending and not self.docked:
            self.apply(self.pending, "tablet turned")
        self.pending = None
        return False

    def cancel_pending(self):
        if self.settle_id:
            GLib.source_remove(self.settle_id)
        self.settle_id, self.pending = 0, None


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--config", required=True,
                    help="Miriway display configuration file (the user's)")
    ap.add_argument("--docked", default="right", choices=sorted(ANCHOR),
                    help="orientation while the keyboard is attached (default right)")
    ap.add_argument("--settle", type=float, default=1.0,
                    help="seconds an orientation must be steady before rotating (default 1)")
    args = ap.parse_args()
    if not os.path.isfile(args.config):
        ap.error(f"{args.config} does not exist")
    AutoRotate(args)
    GLib.MainLoop().run()


if __name__ == "__main__":
    sys.exit(main())
