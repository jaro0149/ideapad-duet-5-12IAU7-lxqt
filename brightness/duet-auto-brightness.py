#!/usr/bin/python3 -I
"""Automatic screen brightness from the Duet 5 ambient light sensor.

The light sensor (iio "als", Intel sensor hub) sits in the top bezel next to
the front camera and reads from 0 lux (covered) to several thousand lux
(daylight). This user service reads it through iio-sensor-proxy and sets the
backlight through systemd-logind (no root), like duet-brightness.

  * Curve: brightness % = BASE + SLOPE * log10(1 + lux) + offset, at least
    3 % (the floor of duet-brightness), at most 100 %.
  * Your corrections win: when the brightness changes and this service did
    not do it (Fn+F5/F6, another tool), the offset is set so that the curve
    gives your brightness for the current light. The offset is kept in
    ~/.local/state/duet-auto-brightness/offset. On the very first start the
    offset is taken from the current brightness, so nothing jumps.
  * Smoothing: the light level is averaged on a log scale, quickly when it
    gets brighter (about 2 s) and slowly when it gets darker (about 20 s), so
    a hand or thumb over the top edge does not dim the screen. Brightness
    changes only when the target is more than HYSTERESIS points away, and
    then glides there instead of jumping.

Start/stop with duet-auto-brightness-toggle (Meta+B, or the menu entry).
"""
import math
import os
import sys
import time

from gi.repository import Gio, GLib

BACKLIGHT = "/sys/class/backlight/intel_backlight"
STATE_DIR = os.path.join(os.environ.get("XDG_STATE_HOME", os.path.expanduser("~/.local/state")),
                         "duet-auto-brightness")
OFFSET_FILE = os.path.join(STATE_DIR, "offset")

BASE, SLOPE = 12.0, 25.0         # curve in % of max brightness
MIN_PCT, MAX_PCT = 3.0, 100.0
TAU_BRIGHTER, TAU_DARKER = 2.0, 20.0   # seconds (light smoothing)
HYSTERESIS = 5.0                 # % points before brightness follows
GLIDE_PCT_PER_S = 8.0            # % points per second while gliding
TICK_MS = 100
MANUAL_TOLERANCE = 2             # raw units: more than this = someone else changed it


def log(msg):
    print(msg, flush=True)


class Backlight:
    def __init__(self, bus):
        self.name = os.path.basename(BACKLIGHT)
        with open(os.path.join(BACKLIGHT, "max_brightness")) as f:
            self.max = int(f.read())
        self.session = Gio.DBusProxy.new_sync(
            bus, Gio.DBusProxyFlags.DO_NOT_LOAD_PROPERTIES, None, "org.freedesktop.login1",
            "/org/freedesktop/login1/session/auto", "org.freedesktop.login1.Session")

    def read(self):
        with open(os.path.join(BACKLIGHT, "brightness")) as f:
            return int(f.read())

    def write(self, raw):
        self.session.call_sync("SetBrightness", GLib.Variant("(ssu)", ("backlight", self.name, raw)),
                               Gio.DBusCallFlags.NONE, -1, None)

    def to_pct(self, raw):
        return 100.0 * raw / self.max

    def to_raw(self, pct):
        return max(1, round(self.max * pct / 100.0))


def curve(level):
    """level = log10(1 + lux)"""
    return BASE + SLOPE * level


def load_offset():
    try:
        with open(OFFSET_FILE) as f:
            return float(f.read())
    except (OSError, ValueError):
        return None


def save_offset(offset):
    os.makedirs(STATE_DIR, exist_ok=True)
    tmp = OFFSET_FILE + ".tmp"
    with open(tmp, "w") as f:
        f.write(f"{offset:.2f}\n")
    os.replace(tmp, OFFSET_FILE)


class AutoBrightness:
    def __init__(self):
        system = Gio.bus_get_sync(Gio.BusType.SYSTEM)
        self.backlight = Backlight(system)
        self.sensor = Gio.DBusProxy.new_sync(system, Gio.DBusProxyFlags.NONE, None,
                                             "net.hadess.SensorProxy", "/net/hadess/SensorProxy",
                                             "net.hadess.SensorProxy")
        self.sensor.call_sync("ClaimLight", None, Gio.DBusCallFlags.NONE, -1, None)
        self.lux = None
        self.level = None          # smoothed log10(1 + lux)
        self.offset = load_offset()
        self.last_raw = self.backlight.read()   # what we expect the backlight to be
        self.pct = self.backlight.to_pct(self.last_raw)
        self.gliding = False
        self.last_tick = time.monotonic()
        self.sensor.connect("g-properties-changed", self.light_changed)
        self.sensor.connect("notify::g-name-owner", self.sensor_restarted)
        self.read_light()
        GLib.timeout_add(TICK_MS, self.tick)

    def read_light(self):
        v = self.sensor.get_cached_property("LightLevel")
        if v is not None:
            self.lux = max(0.0, v.unpack())

    def light_changed(self, _proxy, changed, _invalidated):
        if "LightLevel" in changed.unpack():
            self.read_light()

    def sensor_restarted(self, proxy, _pspec):
        """iio-sensor-proxy restarted: claims are lost, claim again."""
        if proxy.get_name_owner():
            try:
                proxy.call_sync("ClaimLight", None, Gio.DBusCallFlags.NONE, -1, None)
            except GLib.Error as e:
                log(f"ClaimLight failed: {e.message}")

    def release(self):
        try:
            self.sensor.call_sync("ReleaseLight", None, Gio.DBusCallFlags.NONE, -1, None)
        except GLib.Error:
            pass

    def tick(self):
        now = time.monotonic()
        dt, self.last_tick = now - self.last_tick, now
        if self.lux is None:
            return True
        measured = math.log10(1.0 + self.lux)
        if self.level is None:
            self.level = measured
        else:
            tau = TAU_BRIGHTER if measured > self.level else TAU_DARKER
            self.level += (measured - self.level) * (1.0 - math.exp(-dt / tau))

        raw = self.backlight.read()
        if raw == 0:          # backlight off (screen blanked): leave it alone
            self.gliding = False
            return True
        if self.offset is None or abs(raw - self.last_raw) > MANUAL_TOLERANCE:
            # first start, or brightness changed by the user: learn the offset
            self.offset = self.backlight.to_pct(raw) - curve(self.level)
            save_offset(self.offset)
            if self.last_raw != raw:
                log(f"brightness set to {self.backlight.to_pct(raw):.0f}% at {self.lux:.1f} lux:"
                    f" offset {self.offset:+.1f}")
            self.last_raw, self.pct, self.gliding = raw, self.backlight.to_pct(raw), False
            return True

        target = min(MAX_PCT, max(MIN_PCT, curve(self.level) + self.offset))
        diff = target - self.pct
        if not self.gliding and abs(diff) < HYSTERESIS:
            return True
        self.gliding = abs(diff) > 0.5
        step = GLIDE_PCT_PER_S * dt
        self.pct = target if abs(diff) <= step else self.pct + math.copysign(step, diff)
        new_raw = self.backlight.to_raw(self.pct)
        if new_raw != raw:
            try:
                self.backlight.write(new_raw)
                self.last_raw = new_raw
            except GLib.Error as e:
                log(f"SetBrightness failed: {e.message}")
                self.gliding = False
        if not self.gliding:
            log(f"{self.lux:.1f} lux: brightness {self.pct:.0f}%")
        return True


def main():
    ab = AutoBrightness()
    loop = GLib.MainLoop()
    try:
        from gi.repository import GLibUnix
        signal_add = GLibUnix.signal_add
    except ImportError:
        signal_add = GLib.unix_signal_add
    for sig in (2, 15):  # SIGINT, SIGTERM
        signal_add(GLib.PRIORITY_DEFAULT, sig, loop.quit)
    try:
        loop.run()
    finally:
        ab.release()


if __name__ == "__main__":
    sys.exit(main())
