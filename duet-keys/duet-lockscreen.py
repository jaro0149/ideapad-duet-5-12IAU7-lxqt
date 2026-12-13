#!/usr/bin/python3 -I
"""Touch-friendly lock screen with a PIN pad, for Miriway (Wayland).

swaylock only reads a physical keyboard, so with the keyboard detached the
screen could not be unlocked (the on-screen keyboard does not appear over a
lock screen). This lock screen draws its own number pad; digits on a physical
keyboard work too. It uses the ext-session-lock protocol through
gtk4-layer-shell, like swaylock. As with swaylock, Miriway ends the lock when
this program ends (that is also the way out of a stuck lock screen: pkill it
from a text console).

The PIN (4-8 digits) is set with "duet-lockscreen --set-pin" and stored only
as a scrypt hash in ~/.config/duet-lock/pin (mode 600). After 3 wrong PINs
each further try has to wait (5 s, 15 s, 45 s, ... up to 5 min); the count is
kept in ~/.local/state/duet-lock/failures, so restarting does not reset it.
Without a PIN set, swaylock (password) is used instead, so you are never
locked out by a missing PIN.

The background is the picture from ~/.config/swaylock/config (image=), as set
by setup-background.sh.

Usage:
  duet-lockscreen               lock the screen
  duet-lockscreen --daemonize   lock, return once the screen is locked (sleep)
  duet-lockscreen --set-pin     set or change the PIN (in a terminal)
  duet-lockscreen --preview     show the lock screen in a normal window, no lock
"""
import ctypes
import getpass
import hashlib
import hmac
import json
import os
import secrets
import select
import sys
import time

LAYER_SHELL_LIB = "/usr/lib64/libgtk4-layer-shell.so.0"
PROC_NAME = b"duet-lockscreen"   # what pgrep -x sees (max 15 characters)
HOME = os.path.expanduser("~")
CONF_DIR = os.path.join(os.environ.get("XDG_CONFIG_HOME", HOME + "/.config"), "duet-lock")
PIN_FILE = os.path.join(CONF_DIR, "pin")
STATE_DIR = os.path.join(os.environ.get("XDG_STATE_HOME", HOME + "/.local/state"), "duet-lock")
FAIL_FILE = os.path.join(STATE_DIR, "failures")
SWAYLOCK_CONF = os.path.join(os.environ.get("XDG_CONFIG_HOME", HOME + "/.config"), "swaylock/config")
PIN_MIN, PIN_MAX = 4, 8
SCRYPT_N, SCRYPT_R, SCRYPT_P = 2 ** 15, 8, 1
FREE_TRIES = 3
MAX_WAIT = 300


# --- PIN storage --------------------------------------------------------------
def pin_hash(pin, salt, n, r, p):
    return hashlib.scrypt(pin.encode(), salt=salt, n=n, r=r, p=p,
                          maxmem=128 * 1024 * 1024, dklen=32)


def load_pin():
    try:
        with open(PIN_FILE) as f:
            kind, n, r, p, salt, digest = f.read().strip().split("$")
        if kind != "scrypt":
            return None
        return int(n), int(r), int(p), bytes.fromhex(salt), bytes.fromhex(digest)
    except (OSError, ValueError):
        return None


def pin_ok(pin, rec):
    n, r, p, salt, digest = rec
    return hmac.compare_digest(pin_hash(pin, salt, n, r, p), digest)


def set_pin():
    while True:
        pin = getpass.getpass(f"New PIN ({PIN_MIN}-{PIN_MAX} digits): ")
        if not (pin.isdigit() and pin.isascii() and PIN_MIN <= len(pin) <= PIN_MAX):
            print(f"The PIN must be {PIN_MIN} to {PIN_MAX} digits.")
            continue
        if getpass.getpass("Repeat the PIN: ") != pin:
            print("The PINs differ, try again.")
            continue
        break
    salt = secrets.token_bytes(16)
    line = "$".join(["scrypt", str(SCRYPT_N), str(SCRYPT_R), str(SCRYPT_P), salt.hex(),
                     pin_hash(pin, salt, SCRYPT_N, SCRYPT_R, SCRYPT_P).hex()])
    os.makedirs(CONF_DIR, mode=0o700, exist_ok=True)
    tmp = PIN_FILE + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(line + "\n")
    os.replace(tmp, PIN_FILE)
    save_failures(0, 0.0)
    print(f"PIN saved ({PIN_FILE}). The lock screen uses it from now on.")


def load_failures():
    try:
        with open(FAIL_FILE) as f:
            d = json.load(f)
        return int(d["count"]), float(d["until"])
    except (OSError, ValueError, KeyError, TypeError):
        return 0, 0.0


def save_failures(count, until):
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        with open(FAIL_FILE + ".tmp", "w") as f:
            json.dump({"count": count, "until": until}, f)
        os.replace(FAIL_FILE + ".tmp", FAIL_FILE)
    except OSError:
        pass


def wait_after(count):
    """Seconds to wait after `count` consecutive wrong PINs."""
    if count < FREE_TRIES:
        return 0
    return min(MAX_WAIT, 5 * 3 ** (count - FREE_TRIES))


def background_picture():
    try:
        with open(SWAYLOCK_CONF) as f:
            for line in f:
                if line.startswith("image="):
                    path = line.split("=", 1)[1].strip()
                    return path if os.path.isfile(path) else None
    except OSError:
        pass
    return None


# --- user interface -------------------------------------------------------------
CSS = """
window.duet-lock { background-color: black; %s
    background-size: cover; background-position: center; background-repeat: no-repeat; }
.panel { background-color: rgba(0, 0, 0, 0.5); border-radius: 28px; padding: 28px 36px; }
.clock { font-size: 72px; font-weight: 300; color: white; }
.date { font-size: 22px; color: white; }
.dots { font-size: 36px; color: white; min-height: 52px; letter-spacing: 10px; }
.status { font-size: 18px; color: #ffcdc4; min-height: 26px; }
button.key { font-size: 34px; min-width: 104px; min-height: 84px; border-radius: 42px;
    background: rgba(255, 255, 255, 0.16); color: white; border: none; box-shadow: none; }
button.key:active { background: rgba(255, 255, 255, 0.38); }
button.key:disabled { color: rgba(255, 255, 255, 0.3); }
button.ok { background: rgba(80, 160, 255, 0.45); }
"""


class LockScreen:
    def __init__(self, Gtk, Gdk, GLib, rec, preview, on_unlock):
        self.Gtk, self.Gdk, self.GLib = Gtk, Gdk, GLib
        self.rec, self.preview, self.on_unlock = rec, preview, on_unlock
        self.entered = ""
        self.views = []   # per window: (clock, date, dots, status, keys)
        self.failures, self.until = load_failures()
        provider = Gtk.CssProvider()
        pic = background_picture()
        bg = 'background-image: url("file://%s");' % pic.replace('"', '\\"') if pic else ""
        provider.load_from_string(CSS % bg)
        Gtk.StyleContext.add_provider_for_display(Gdk.Display.get_default(), provider,
                                                  Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        GLib.timeout_add_seconds(1, self.tick)

    def make_window(self):
        Gtk = self.Gtk
        win = Gtk.Window()
        win.add_css_class("duet-lock")
        win.set_title("Lock screen")
        panel = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14,
                        halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER)
        panel.add_css_class("panel")
        clock, date = Gtk.Label(), Gtk.Label()
        clock.add_css_class("clock")
        date.add_css_class("date")
        dots, status = Gtk.Label(), Gtk.Label()
        dots.add_css_class("dots")
        status.add_css_class("status")
        grid = Gtk.Grid(row_spacing=14, column_spacing=18, halign=Gtk.Align.CENTER,
                        margin_top=8)
        keys = []
        layout = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "⌫", "0", "OK"]
        for i, label in enumerate(layout):
            b = Gtk.Button(label=label, focusable=False)
            b.add_css_class("key")
            if label == "OK":
                b.add_css_class("ok")
            b.connect("clicked", self.key_clicked, label)
            grid.attach(b, i % 3, i // 3, 1, 1)
            keys.append(b)
        for w in (clock, date, dots, status, grid):
            panel.append(w)
        win.set_child(panel)
        keyctl = Gtk.EventControllerKey()
        keyctl.connect("key-pressed", self.key_pressed)
        win.add_controller(keyctl)
        self.views.append((clock, date, dots, status, keys))
        self.refresh()
        return win

    # input
    def key_clicked(self, _button, label):
        self.press({"⌫": "back", "OK": "enter"}.get(label, label))

    def key_pressed(self, _ctl, keyval, _code, _state):
        name = self.Gdk.keyval_name(keyval) or ""
        if name.startswith("KP_") and name[3:].isdigit():
            name = name[3:]
        action = {"BackSpace": "back", "Return": "enter", "KP_Enter": "enter",
                  "Escape": "clear"}.get(name, name)
        if action in ("back", "enter", "clear") or (len(action) == 1 and action.isdigit()):
            self.press(action)
            return True
        return False

    def press(self, action):
        if self.waiting():
            return
        if action == "back":
            self.entered = self.entered[:-1]
        elif action == "clear":
            self.entered = ""
        elif action == "enter":
            self.check()
            return
        elif len(self.entered) < PIN_MAX:
            self.entered += action
        self.refresh(status="")

    def check(self):
        if not self.entered:
            return
        if pin_ok(self.entered, self.rec):
            self.entered = ""
            save_failures(0, 0.0)
            self.on_unlock()
            return
        self.entered = ""
        self.failures += 1
        wait = wait_after(self.failures)
        self.until = time.time() + wait
        save_failures(self.failures, self.until)
        self.refresh(status="Wrong PIN")

    # display
    def waiting(self):
        return time.time() < self.until

    def tick(self):
        self.refresh()
        return True

    def refresh(self, status=None):
        now = time.localtime()
        wait = int(self.until - time.time() + 0.999)
        for clock, date, dots, st, keys in self.views:
            clock.set_text(time.strftime("%H:%M", now))
            date.set_text(time.strftime("%A, %d %B %Y", now))
            dots.set_text("●" * len(self.entered) if self.entered else "Enter PIN")
            if wait > 0:
                st.set_text(f"Wrong PIN. Try again in {wait} s")
            elif status is not None:
                st.set_text(status)
            for k in keys:
                k.set_sensitive(wait <= 0)


# --- main -----------------------------------------------------------------------
def fallback_swaylock(daemonize):
    args = ["swaylock", "-c", "000000"]
    if daemonize:
        args.insert(1, "-f")
    os.execvp("swaylock", args)  # swaylock reads its background from its own config


def main():
    args = sys.argv[1:]
    if "--set-pin" in args:
        set_pin()
        return 0
    preview = "--preview" in args
    daemonize = "--daemonize" in args
    rec = load_pin()
    if rec is None and not preview:
        print("duet-lockscreen: no PIN set (duet-lockscreen --set-pin): using swaylock",
              file=sys.stderr, flush=True)
        fallback_swaylock(daemonize)
    if rec is None:
        print("No PIN set: run duet-lockscreen --set-pin first.", file=sys.stderr)
        return 1

    # gtk4-layer-shell must be loaded before libwayland-client
    if LAYER_SHELL_LIB not in os.environ.get("LD_PRELOAD", ""):
        env = dict(os.environ, LD_PRELOAD=LAYER_SHELL_LIB)
        os.execve(sys.executable, [sys.executable, "-I", os.path.abspath(__file__)] + args, env)

    notify_fd = None
    if daemonize:
        r, w = os.pipe()
        if os.fork():
            os.close(w)
            ready, _, _ = select.select([r], [], [], 10)
            return 0 if ready and os.read(r, 1) == b"1" else 1
        os.close(r)
        os.setsid()
        notify_fd = w

    try:
        ctypes.CDLL(None).prctl(15, PROC_NAME, 0, 0, 0)  # PR_SET_NAME
    except (OSError, AttributeError):
        pass

    import gi
    gi.require_version("Gtk", "4.0")
    gi.require_version("Gdk", "4.0")
    gi.require_version("Gtk4SessionLock", "1.0")
    from gi.repository import Gdk, GLib, Gtk, Gtk4SessionLock

    Gtk.init()
    loop = GLib.MainLoop()

    if preview:
        screen = LockScreen(Gtk, Gdk, GLib, rec, True, loop.quit)
        win = screen.make_window()
        win.set_default_size(800, 1100)
        win.connect("close-request", lambda *_: loop.quit() or False)
        win.present()
        loop.run()
        return 0

    if not Gtk4SessionLock.is_supported():
        print("duet-lockscreen: compositor has no ext-session-lock", file=sys.stderr)
        fallback_swaylock(daemonize)

    lock = Gtk4SessionLock.Instance.new()
    screen = LockScreen(Gtk, Gdk, GLib, rec, False, lambda: lock.unlock())

    def notify(ok):
        nonlocal notify_fd
        if notify_fd is not None:
            os.write(notify_fd, b"1" if ok else b"0")
            os.close(notify_fd)
            notify_fd = None

    def on_failed(_lock):
        print("duet-lockscreen: could not lock (another lock screen active?)",
              file=sys.stderr, flush=True)
        notify(False)
        loop.quit()

    lock.connect("monitor", lambda lk, monitor: lk.assign_window_to_monitor(screen.make_window(), monitor))
    lock.connect("locked", lambda _lk: notify(True))
    lock.connect("failed", on_failed)
    lock.connect("unlocked", lambda _lk: loop.quit())
    lock.lock()
    loop.run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
