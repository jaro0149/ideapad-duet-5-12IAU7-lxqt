# Lenovo IdeaPad Duet 5 (82TQ) – Fedora setup

Scripts that set up Fedora on the Lenovo IdeaPad Duet 5 12IAU7 with its
detachable keyboard, running the **LXQt Wayland session on the Miriway
compositor**. Out of the box, much of this tablet does not work under Linux
or under LXQt on Wayland: the cameras, several Fn keys, the keyboard cover
over Bluetooth, touch at display scaling, the lock screen without a keyboard.
Each script fixes one area and can be run again safely.

## What this repository brings

**Hardware that does not work out of the box**

* **Front and rear cameras** (Intel IPU6, OV5678 RGB-IR and GC5035): kernel
  modules built by DKMS and signed for Secure Boot, a patched libcamera with
  RGB-IR colour conversion, colour tuning taken from the Windows driver, and
  PipeWire/Firefox integration.
* **Keyboard cover over Bluetooth**: its HID descriptor is longer than
  Bluetooth allows, so Linux ignored it; a HID-BPF program trims it.
* **Fn keys the kernel drops**: Fn+F8 (flight mode), Fn+PrtSc (area
  screenshot), Fn+Insert (editor); Fn+F4 remapped to mic mute.
* **Accelerometer and light sensor**: used for autorotation and automatic
  brightness.

**Bug fixes for LXQt on Wayland (Miriway)**

* **All media, brightness, lock, screenshot and power keys**: LXQt's key
  handling is X11-only, so under Wayland none of them did anything.
* **Screen lock and power button**: LXQt's lock command fails under Miriway,
  and the power button never reached LXQt; both now lock (and sleep).
* **Touch and stylus at display scale 1.5**: touches landed 1.5x too far from
  the top-left corner; a calibration matrix fixes it, in every orientation.
* **Touchpad**: tap-to-click was off, and pinch-to-zoom never reached apps
  (Miriway has no pointer-gestures protocol).
* **Dock touchpad dead after reattaching the keyboard**: a watchdog resets
  the keyboard when its USB packets overflow.
* **Sideways LUKS prompt and login screen** on the portrait panel.

**Tablet mode** (keyboard detached; the tablet has no tablet-mode switch, so
the absence of the USB keyboard is used)

* **Autorotation** from the accelerometer, with touch recalibrated on every
  turn; landscape again when the keyboard is attached.
* **On-screen keyboard** (Maliit), only while the keyboard is detached.
* **PIN lock screen** with a touch number pad: swaylock could not be unlocked
  without a physical keyboard.

**Improvements**

* Automatic disk unlock with the TPM (Clevis, bound to Secure Boot, PCR 7).
* Automatic screen brightness that learns your Fn+F5/F6 corrections
  (Meta+B on/off).
* Lenovo firmware power profiles in the LXQt battery tray icon.
* Per-core CPU, RAM, swap and iGPU load in the LXQt panel.
* One picture as login screen and lock screen background.
* Hold-to-repeat for the side volume buttons.
* Extra swap file on Btrfs next to zram; Bluetooth tray applet; keyboard
  layout, language, formats and timezone for any locale in one step.

## Supported device and system

The scripts are written for and tested on exactly this setup; on other
models or releases expect to adapt device IDs, kernel patches and paths.

| | |
|---|---|
| Device | Lenovo IdeaPad Duet 5 12IAU7, machine type **82TQ** (Intel Alder Lake, IPU6 cameras), with its detachable keyboard (USB 17EF:6139) |
| Operating system | **Fedora Linux 45, LXQt spin** (`VARIANT_ID=lxqt`), x86_64 |
| Desktop | LXQt 2.5 Wayland session on the Miriway 26.08 compositor |
| Kernel | 7.3.8-300.fc45 (camera modules are rebuilt for new kernels by DKMS) |

## Setup scripts

| Script | Description | Run as |
|---|---|---|
| `setup-locale.sh` | Keyboard layout (desktop, console, login screen), language, formats and timezone for a locale; hardware clock in UTC, NTP. Keyboard and timezone follow the locale's country unless given; e.g. `sk_SK --lang en_GB` = English with Slovak formats, keyboard and time | `./setup-locale.sh LOCALE [--lang LANG] [--keymap MAP] [--timezone TZ\|keep]` |
| `setup-swap.sh` | Extra 16 GiB swap file on Btrfs, used after the compressed RAM swap (zram); `status`, `remove`, `install [SIZE]` | `./setup-swap.sh [command]` |
| `setup-screen-rotation.sh` | Panel rotation for the LUKS prompt and the login screen; **autorotation in tablet mode**; touch/stylus calibration for display scaling; `status` | `./setup-screen-rotation.sh [right_side_up\|left_side_up]` |
| `setup-bluetooth.sh` | Blueman tray applet and manager (LXQt has none); enables the Bluetooth service | `./setup-bluetooth.sh` |
| `setup-bt-folio.sh` | **Keyboard cover over Bluetooth**: HID-BPF fix for its over-long HID descriptor; `status`, `uninstall` | `./setup-bt-folio.sh` |
| `setup-duet-keys.sh` | **All buttons and Fn keys**, screenshots, screen lock with **PIN pad**, power button → sleep (see [Buttons and keys](#buttons-and-keys)) | `./setup-duet-keys.sh` |
| `setup-touchpad.sh` | Touchpad **tap-to-click** and **pinch-to-zoom**; `status`, `uninstall` | `./setup-touchpad.sh [STEP]` |
| `setup-onscreen-keyboard.sh` | Maliit on-screen keyboard, active only while the keyboard is detached | `./setup-onscreen-keyboard.sh` |
| `setup-auto-brightness.sh` | **Automatic brightness** from the light sensor, on/off with Meta+B or a menu entry; `status`, `uninstall` | `./setup-auto-brightness.sh` (no sudo) |
| `setup-power-profiles.sh` | Lenovo firmware power profiles (battery saving / balanced / performance) in the LXQt battery tray icon | `./setup-power-profiles.sh` |
| `setup-sysmon.sh` | Per-core CPU, RAM and swap graphs and iGPU load in the LXQt panel; `status`, `uninstall` | `./setup-sysmon.sh` (no sudo) |
| `setup-background.sh` | One picture as login screen and lock screen background; `status`, `uninstall` | `./setup-background.sh <picture>` |
| `setup-camera.sh` | **Front and rear cameras**: kernel modules, libcamera, colour tuning, PipeWire; `status`, `test [rear]`, `rgbir-check`, `uninstall` | `./setup-camera.sh` |
| `setup-luks-tpm.sh` | Automatic LUKS disk unlock with the TPM (Clevis, PCR 7); `status`, `bind`, `rebind`, `unbind` | `./setup-luks-tpm.sh <command>` |

**Run every script as your normal user**, without `sudo`: each script asks
for your sudo password itself when it needs root (except the two marked
"no sudo"). Scripts that only change system settings (`setup-locale.sh`,
`setup-swap.sh`, `setup-screen-rotation.sh`, `setup-luks-tpm.sh`) restart
themselves with sudo at the start, so they ask once; the others configure
your desktop session and refuse to run with sudo. Each script can be run
again safely: settings are replaced, never duplicated.

## Installation order

On a fresh install, run the scripts in this order (the order of the table
above). **Hard** dependencies make a script fail or do only half its job;
the rest is the order that avoids extra work.

**Before you start**

* Log in to the **LXQt Wayland session** once. `setup-duet-keys.sh`,
  `setup-touchpad.sh` and `setup-auto-brightness.sh` need
  `~/.config/lxqt/miriway-shell.settings`, which Miriway creates then.
* Set the panel's orientation and scale by hand in
  `~/.config/miriway-shell.display-config`: for landscape with the keyboard,
  `orientation: right` and `scale: 1.5` under `DSI-1` in the `default`
  layout. Miriway applies the change at once. `setup-screen-rotation.sh`
  needs this file.
* Keep the **keyboard attached** during setup.

| # | Script | Why here / depends on |
|---|---|---|
| 1 | `setup-locale.sh` | First, so the keyboard layout is right in the desktop, the text console and the login screen for everything you type later. Log out and in afterwards. |
| 2 | `setup-swap.sh` | Independent; any time. |
| 3 | `setup-screen-rotation.sh` | **Hard:** needs `~/.config/miriway-shell.display-config`, and the keyboard attached on the first run (it takes the docked orientation from the display config). Installs the touch calibration that touch input relies on from here on. Reboot for the LUKS prompt and login screen. |
| 4 | `setup-bluetooth.sh` | Before `setup-bt-folio.sh`: the folio has to be paired over Bluetooth (in Blueman) for that script to trust it. |
| 5 | `setup-bt-folio.sh` | After `setup-bluetooth.sh` and pairing the folio (otherwise it cannot mark the folio as trusted, so it does not reconnect by itself). Needed before the keyboard, including its Fn keys, works over Bluetooth at all. |
| 6 | `setup-duet-keys.sh` | **Hard:** needs the LXQt Wayland session settings file. Then set a lock screen PIN: `duet-lockscreen --set-pin` (until then the lock screen falls back to swaylock, which needs the keyboard). |
| 7 | `setup-touchpad.sh` | **Hard:** needs the session settings file. |
| 8 | `setup-onscreen-keyboard.sh` | Independent; needed for typing in apps in tablet mode. |
| 9 | `setup-auto-brightness.sh` | **Hard:** needs the session settings file (for Meta+B). After `setup-duet-keys.sh`: it learns from your Fn+F5/F6 corrections, which that script makes work. |
| 10 | `setup-power-profiles.sh` | Independent. |
| 11 | `setup-sysmon.sh` | Independent (edits the LXQt panel). |
| 12 | `setup-background.sh` | After `setup-duet-keys.sh`: the lock screen it configures is installed there (it warns otherwise). |
| 13 | `setup-camera.sh` | Takes a few minutes. With Secure Boot on it enrolls a signing key (MOK) at the next reboot, which **changes PCR 7**. |
| 14 | `setup-luks-tpm.sh bind` | **Hard:** needs Secure Boot on (it refuses otherwise). **Last**, because it binds to the current PCR 7 value. Run before `setup-camera.sh` and you have to `rebind` after its key enrollment. |

## Repository layout

```
setup-*.sh            the setup scripts (table above)
duet-keys/            buttons, Fn keys, lock screen, power button   (setup-duet-keys.sh)
autorotate/           autorotation and touch calibration service    (setup-screen-rotation.sh)
touchpad/             pinch-to-zoom service                         (setup-touchpad.sh)
brightness/           automatic brightness service and toggle       (setup-auto-brightness.sh)
onscreen-keyboard/    Maliit only while the keyboard is detached    (setup-onscreen-keyboard.sh)
bt-folio/             HID-BPF fix for the keyboard over Bluetooth    (setup-bt-folio.sh)
sysmon/               iGPU load widget for the panel                (setup-sysmon.sh)
camera/               kernel modules, libcamera patches, tools      (setup-camera.sh, see camera/README.md)
win11-dump/           hardware data collected from Windows
```

## Automatic disk unlock (TPM + Clevis)

`setup-luks-tpm.sh` adds a Clevis `tpm2` key slot to the LUKS partition
(default: taken from `rd.luks.uuid`, i.e. `/dev/nvme0n1p3`). The TPM releases
the key only when **PCR 7** matches the value at binding time. PCR 7 records
the Secure Boot state, the Secure Boot keys (PK, KEK, db, dbx) and the
certificates used to verify the bootloader. Your password is never removed and
always works as a fallback.

1. Enable Secure Boot in the firmware setup (F2 at power-on), then boot Fedora.
   The script refuses to bind while Secure Boot is off, because PCR 7 then
   does not depend on what is booted. `--force` overrides this, which is not
   secure.
2. `./setup-luks-tpm.sh bind`: installs `clevis-dracut`, asks once for the
   LUKS password, binds the key and rebuilds the initramfs.
3. Reboot. The disk unlocks without the password prompt.

**When the password prompt comes back:** after a BIOS/firmware update, a
Secure Boot key or dbx update, or a Secure Boot on/off change, PCR 7 changes
and the TPM refuses to release the key. Type the password, then run
`./setup-luks-tpm.sh rebind` to seal the key to the new value.

`status` shows the Secure Boot state, the current PCR 7 value and the existing
bindings. `unbind` goes back to password-only unlock.

**Limitation of PCR 7 only:** any bootloader and kernel signed for Secure Boot
(for example Fedora's own) gets the disk unlocked, including with an edited
kernel command line in GRUB, such as `init=/bin/bash`. Set a GRUB password
(`sudo grub2-setpassword`) so the boot entries cannot be edited without it.

## Cameras

`setup-camera.sh` makes the front and rear cameras work in apps that use PipeWire
(Firefox, GNOME/KDE camera apps, OBS) and libcamera. Details of what is
installed and why: [camera/README.md](camera/README.md).

1. `./setup-camera.sh` installs build tools, builds and installs the kernel
   modules (DKMS) and a patched libcamera into `/opt/duet5-libcamera`
   (a few minutes), and configures PipeWire and Firefox.
2. With Secure Boot on, it asks you for a **one-time password** to enroll the
   DKMS signing key. Reboot; in the blue *MOK management* screen choose
   *Enroll MOK* -> *Continue* -> *Yes*, type that password, *Reboot*.
   Enrolling a key can change PCR 7: if the disk password prompt appears,
   type the password and run `./setup-luks-tpm.sh rebind`.
3. `./setup-camera.sh status` checks every layer; `./setup-camera.sh test`
   (front) and `./setup-camera.sh test rear` save a picture to
   `~/Pictures/duet5-camera-test/`.

The kernel modules are rebuilt automatically for new kernels. **After Fedora
updates libcamera, rerun `./setup-camera.sh`** (`status` tells you).
Apps: Snapshot (`sudo dnf install snapshot`), Firefox, OBS (*Video Capture
Device (PipeWire)*), and VLC through `duet5-vlc [front|rear]` / menu entries *Front Camera in VLC*,
*Rear Camera in VLC*.
Apps that open `/dev/video*` directly (guvcview, Kamoso, Cheese) do not work.
If colours look swapped (red and blue), run `./setup-camera.sh rgbir-check --red`
with something red filling the view and put the reported pattern in
`/etc/libcamera/configuration.yaml`. `./setup-camera.sh uninstall` removes
everything.

## Login and lock screen background

`./setup-background.sh ~/Pictures/Wallpapers/picture.jpg` puts one picture
behind both the login screen and the lock screen. Run it again with another
picture to change it; `uninstall` goes back to the stock look.

* The picture is copied to `/usr/share/backgrounds/duet5-background.jpg`
  (or `.png`). The login screen runs as the `sddm` user and cannot read your
  home folder. The copy also keeps working if you move or delete the original.
* **Login screen:** Fedora's SDDM config names the theme `01-breeze-fedora`,
  which the LXQt spin does not install. SDDM then falls back to its embedded
  theme, whose background cannot be changed. The script selects the installed
  `maldives` theme (it looks the same) in `/etc/sddm.conf.d/10-theme.conf` and
  sets its background in
  `/usr/share/sddm/themes/maldives/theme.conf.user`, which package updates
  leave alone. It shows from the next logout or reboot.
* **Lock screen:** `image=` and `scaling=fill` in `~/.config/swaylock/config`
  (read by both `duet-lockscreen` and its fallback swaylock).
  `duet-lock` and `duet-sleep` read it on every lock, so rerunning
  `setup-duet-keys.sh` keeps it. The picture fills the screen and is cropped,
  not stretched; if it cannot be loaded, the screen stays black.

## Touchscreen calibration

With display scaling (1.5), Miriway maps touches using the physical screen
size while windows use the scaled size. Each touch then lands 1.5x farther
from the top-left corner, and only that corner is accurate. This affects
finger and stylus alike. The service `duet-autorotate` (installed by
`setup-screen-rotation.sh`) writes
`/etc/udev/rules.d/71-duet-touch-calibration.rules` with a libinput
calibration matrix that shrinks touches by 1/scale around the panel corner
shown at the top-left. The matrix is computed from the orientation and
`scale:` of `DSI-1` in `~/.config/miriway-shell.display-config`. The service
rewrites it on start and after every rotation, and reconnects the
touchscreen (unbind and bind `i2c-HIMX1234:00`) so Miriway reads it at once.
After changing `scale:`, rerun `setup-screen-rotation.sh`.

## Autorotation in tablet mode

The tablet has no tablet-mode switch, so `duet-autorotate` treats "dock
keyboard (USB 17EF:6139) absent" as tablet mode; the folio over Bluetooth
counts as detached. Miriway has no Wayland protocol to rotate the screen from
outside, but it applies changes to its display config file at once.

* **Keyboard attached:** the accelerometer is not read (no battery cost) and
  the screen keeps the docked orientation: the orientation of `DSI-1` when
  `setup-screen-rotation.sh` last ran with the keyboard attached.
* **Keyboard detached:** the service reads the accelerometer (`iio:device0`
  "accel_3d", Intel sensor hub) through iio-sensor-proxy. When the tablet has
  been held still in a new position for a second, it writes the new
  `orientation:` of `DSI-1` into `~/.config/miriway-shell.display-config` and
  recalibrates touch (about a second without touch). Lying flat keeps the
  current orientation.
* The login screen always gets the docked orientation, also if the script
  runs in tablet mode with the screen turned.

## Keyboard cover over Bluetooth

While detached, the keyboard cover can connect over Bluetooth ("Lenovo Duet 5
BT Folio"). It pairs and connects, but keys and touchpad do nothing: its HID
report descriptor is longer than the 512 bytes Bluetooth allows, BlueZ cuts it
off, and the kernel cannot parse it ("item fetching failed at offset
511/512"). `setup-bt-folio.sh` builds a HID-BPF program (`bt-folio/`) that
trims the descriptor to its first 244 bytes: the complete keyboard, touchpad
(as a plain mouse, so no gestures), media key and system key parts. udev loads
it with udev-hid-bpf each time the folio connects; kernel updates need no
rebuild. Pair the folio first (Blueman); the script marks it as trusted so it
reconnects by itself.

## Touchpad

* **Tap-to-click** (tap = left click, two-finger tap = right click, three
  fingers = middle click, tap and drag): libinput leaves tapping off and
  Miriway does not turn it on. `setup-touchpad.sh` sets
  `touchpad_tap_to_click=true` in Miriway's live settings file
  `~/.config/lxqt/miriway-shell.settings` (applied at once).
* **Pinch to zoom**: Miriway (Mir) has no Wayland pointer-gestures protocol,
  so pinches never reach applications. The root service `duet-pinch-zoom`
  (`touchpad/`) reads the gestures through its own libinput context (the
  touchpad is not grabbed) and sends Ctrl + mouse wheel on a virtual device,
  which nearly every application treats as zoom. One zoom step per 15 % of
  pinch; `./setup-touchpad.sh 1.08` zooms faster.

## Automatic brightness

The ambient light sensor sits in the top bezel next to the front camera and
reads from 0 lux (covered) to thousands of lux in daylight. The user service
`duet-auto-brightness` (`brightness/`, installed by
`setup-auto-brightness.sh`) reads it through iio-sensor-proxy and sets the
backlight through systemd-logind (no root), on a logarithmic curve, never
below 3 %.

* **Your corrections win:** when you change the brightness yourself
  (Fn+F5/F6), the curve is shifted so it gives that brightness for the
  current light; this is kept in `~/.local/state/duet-auto-brightness/`.
* **Smoothing:** it follows brighter light within seconds, darker light over
  about 20 seconds, so a hand over the sensor does not dim the screen, and it
  glides instead of jumping.
* **On/off:** Meta+B, or "Auto brightness on/off" in the menu (handy in
  tablet mode); kept across reboots.

## Panel system monitor

`setup-sysmon.sh` adds LXQt "System Statistics" graphs to the panel, one per
CPU core plus RAM and swap, and an iGPU busy % text widget (Custom Command
plugin running `sysmon/sysmon-gpu`), first on the right side of the panel.

## Power profiles

The `ideapad_laptop` driver exposes Lenovo's firmware modes as the ACPI
platform profile, the same ones Lenovo Vantage switches on Windows:

| power-profiles-daemon | platform profile | Lenovo Vantage (Windows) |
|---|---|---|
| power-saver | `low-power` | Battery Saving |
| balanced | `balanced` | Intelligent Cooling |
| performance | `performance` | Extreme Performance |

`setup-power-profiles.sh` installs and enables `power-profiles-daemon`, which
also sets the CPU energy/performance preference (intel_pstate EPP). It enables
LXQt's battery tray icon (`showIcon=true`). Right-click the icon and use
**Power profile** to switch. From a terminal, use `powerprofilesctl`.

## Swap

Fedora already swaps to compressed RAM (zram, `/dev/zram0`, about the size of
RAM). `./setup-swap.sh` adds a 16 GiB swap file on the disk:

| Device | Priority | Used |
|---|---|---|
| `/dev/zram0` | 100 | first: compressed in RAM, fast |
| `/swap/swapfile` | 10 | only when zram is full |

The file lives in its own Btrfs subvolume `/swap` (not copy-on-write, not
compressed, left out of root snapshots) and is created with
`btrfs filesystem mkswapfile`. It sits on the LUKS volume, so swapped-out data
stays encrypted. Another size: `./setup-swap.sh install 8g`. Remove it
again with `./setup-swap.sh remove`.

## On-screen keyboard

Maliit (`maliit-keyboard`, a Qt 5 app, so `qt5-qtwayland` is needed) is an
input-method keyboard. Apps report a focused text field through the
`text-input` protocol, Miriway passes it on through `zwp_input_method_v1` and
`zwp_input_panel_v1`, and Maliit slides up. It hides again when the field
loses focus.

Shown on every text field it would be in the way with the keyboard attached,
and the tablet does not report "tablet mode" to Linux. The user service
`duet-osk` therefore runs Maliit only while the dock keyboard (USB
`17EF:6139`) is absent. It re-checks on every USB add/remove and restarts
Maliit if it exits. The service is started from
`~/.config/autostart/duet-osk.desktop`, so it gets the Wayland session's
environment.

The desktop icon view (`pcmanfm-qt --desktop`) counts as a text-input widget
in Qt ("type to find"). It has focus whenever no window does, so it kept
Maliit open. `~/.config/autostart/lxqt-desktop.desktop` overrides LXQt's
entry and starts it with `QT_IM_MODULE=compose`: dead keys still work, but the
on-screen keyboard is never requested. PCManFM-Qt file manager windows share
that process, so they do not get the on-screen keyboard either.

## Buttons and keys

| Key | Action | How it works |
|---|---|---|
| Volume side buttons | Volume up/down; **hold to repeat** | Miriway binding (one step per press) + user service `duet-volume-repeat` |
| Fn+F1 | Mute / unmute speakers | Miriway binding → `wpctl set-mute` |
| Fn+F2 / Fn+F3 | Volume down / up (5 % steps, max 100 %) | Miriway binding → `wpctl set-volume` |
| Fn+F4 | Mic mute | hwdb remaps usage 0x200 → `KEY_MICMUTE`, then Miriway binding |
| Fn+F5 / Fn+F6 | Brightness down / up (10 % steps, never below 3 %) | Miriway binding → `duet-brightness` (via systemd-logind, no root) |
| Fn+F7 | File manager (PCManFM-Qt) | Key sends Meta+P → Miriway binding |
| Fn+F8 | Flight mode (Wi-Fi + Bluetooth on/off) | Root service `duet-fn-keys` |
| Fn+F9 | Settings (LXQt Configuration Center) | Key sends Meta+I → Miriway binding |
| Fn+F10 | Lock screen (PIN pad) | Key sends Meta+L → Miriway binding → `duet-lock` |
| Fn+F11 | Switch windows | Handled by Miriway's built-in app switcher; not changed by this setup |
| Fn+F12 | Calculator (Qalculate!) | Miriway binding |
| Fn+Insert | Text editor (FeatherPad) | Root service `duet-fn-keys` emits `XF86Editor` → Miriway binding |
| PrtSc | Screenshot of the whole screen | Miriway binding → `duet-screenshot` (grim) |
| Fn+PrtSc or Meta+PrtSc | Screenshot of a selected area | `duet-fn-keys` emits `XF86SelectiveScreenshot` → `duet-screenshot region` (grim + slurp) |
| Power button (short press) | Lock and sleep | Miriway binding → `duet-sleep` |
| Power button (hold) | Force power off | Hardware, unchanged |

Screenshots are saved to `~/Pictures/Screenshots/` and copied to the clipboard.

All keys work the same with the keyboard attached and over Bluetooth (for
Bluetooth, run `setup-bt-folio.sh` first).

## Why this is needed

* **LXQt's key handling is X11-only.** LXQt handles volume, brightness, power,
  lock and PrtSc keys with `lxqt-globalkeysd`, which has `X-LXQt-X11-Only=true`
  and does not run under Wayland. The keys reach Linux, but nothing reacts to
  them. All bindings are therefore Miriway `command_*` bindings, kept in one
  marked block (`# >>> duet-keys` … `# <<< duet-keys`) in
  `~/.config/lxqt/miriway-shell.settings`. Miriway reloads this file
  automatically.
* **Some Fn keys are dropped by the kernel.** The dock keyboard (USB
  `17EF:6139`) sends Fn+F8 (0x4000), Fn+PrtSc (0x320010) and Fn+Insert
  (0x010010) as HID consumer usages above the keyboard's own declared maximum
  (0x23C), so the kernel throws them away. The root service `duet-fn-keys`
  reads the raw HID consumer reports and handles them. It parses only report
  ID 3 (media keys) and never stores or logs anything. Over Bluetooth the
  keyboard sends the same reports; the service reads the USB and Bluetooth
  devices at the same time and picks up a newly connected one within seconds.
* **Lock screen.** LXQt's `lxqt-leave --lockscreen` fails under Miriway
  ("Failed to run """), and Miriway runs it on every lock and idle timeout.
  `~/.local/bin/lxqt-leave` (ahead of `/usr/bin` in `PATH`) sends
  `--lockscreen` to `duet-lock`. `duet-lock` starts the lock screen fully
  detached from its caller, because LXQt kills the processes it starts.
* **PIN lock screen.** swaylock reads only a physical keyboard, and the
  on-screen keyboard does not appear over a lock screen (gtklock was tried),
  so with the keyboard detached there was no way to unlock. `duet-lockscreen`
  (Python, GTK4, ext-session-lock through gtk4-layer-shell) shows a clock and
  a large number pad over the lock-screen picture; digits, Backspace, Enter
  and Escape on a physical keyboard work too. Set the PIN (4-8 digits) with
  `duet-lockscreen --set-pin`; only a scrypt hash is stored, in
  `~/.config/duet-lock/pin` (mode 600). After 3 wrong PINs each try waits
  5 s, 15 s, 45 s, ... up to 5 minutes; the count survives restarts. The PIN
  replaces the password only on the lock screen: sudo still asks for the
  password. Without a PIN, swaylock (password) is used, as before.
  `duet-lockscreen --preview` shows it in a normal window to try it out.
* **Power button.** `lxqt-powermanagement` blocks systemd-logind's own
  power-key handling but never receives the key under Wayland. `duet-sleep`
  locks the screen, then suspends. It ignores presses during the first
  10 seconds after waking, so the press that wakes the tablet does not send
  it straight back to sleep.
* **Hold-to-repeat on the side buttons.** Miriway bindings fire once per
  press. The user service `duet-volume-repeat` reads only the built-in i8042
  device, which carries just the side buttons, and keeps stepping while a
  button is held. A udev `uaccess` rule gives the logged-in user read access
  to that one device; the dock keyboard is not affected.

## Files installed by setup-duet-keys.sh

```
duet-keys/
  61-duet5-dock-keyboard.hwdb      -> /etc/udev/hwdb.d/          Fn+F4 remap
  70-duet-volume-buttons.rules     -> /etc/udev/rules.d/         side-button access
  duet-fn-keys.py / .service       -> /usr/local/libexec, /etc/systemd/system
  duet-dock-watchdog.py / .service -> /usr/local/libexec, /etc/systemd/system  touchpad fix
  duet-volume-repeat.py / .service -> ~/.local/bin, ~/.config/systemd/user
  duet-brightness.sh               -> ~/.local/bin/duet-brightness
  duet-sleep.py                    -> ~/.local/bin/duet-sleep
  duet-lock.sh                     -> ~/.local/bin/duet-lock
  duet-lockscreen.py               -> ~/.local/bin/duet-lockscreen
  lxqt-leave-wrapper.sh            -> ~/.local/bin/lxqt-leave
  duet-screenshot.sh               -> ~/.local/bin/duet-screenshot
  tools/hidcap.py                  raw HID capture, for debugging new keys (not installed)
```

`win11-dump/05-drivers/` (Intel Windows camera drivers) is kept only locally,
not in git.

Packages installed: `gtk4-layer-shell`, `swaylock`, `grim`, `slurp`, `wl-clipboard`.

## Troubleshooting

**Find out what a key sends**

```
sudo timeout 10 libinput debug-events --show-keycodes 2>&1 | grep KEYBOARD_KEY
```

If nothing appears, check the raw HID reports of the dock keyboard. Find its
`hidraw` node with
`grep -l 6139 /sys/class/hidraw/*/device/uevent`; the keyboard interface is
usually the first one. Then run:

```
sudo python3 -I duet-keys/tools/hidcap.py /dev/hidraw3 15
```

**Adding a new Fn key**

* If `libinput` shows a normal key: add a `command_plain=<Keysym>:<command>`
  (or `command_meta=`) line inside the duet-keys block in `setup-duet-keys.sh`,
  then rerun the script.
* If only `hidcap.py` shows a `consumer` line `03 aa bb cc`: the usage is
  `0xccbbaa`. Add it to `VIRTUAL_KEYS` in `duet-keys/duet-fn-keys.py` with a
  kernel key code, bind the matching XF86 keysym in `setup-duet-keys.sh`, and
  rerun the script.

**Logs**

* Miriway and session messages: `~/.cache/wayland-errors`
* Lock screen: `/run/user/$UID/duet-lock.log`
* Services: `journalctl -u duet-fn-keys`, `journalctl -u duet-pinch-zoom`,
  `journalctl -u duet-autorotate`, `journalctl --user -u duet-auto-brightness` and
  `journalctl --user -u duet-volume-repeat`

**Stuck lock screen:** switch to a text console with Ctrl+Alt+F3, log in, run
`pkill duet-lockscreen` (or `pkill swaylock`), then go back with Ctrl+Alt+F1
or F2. **Forgotten PIN:** the same, then set a new one with
`duet-lockscreen --set-pin`.

**Wi-Fi stays off after flight mode:** `rfkill unblock all`.

**Touchpad dead after reattaching the keyboard:** while detached, the keyboard
connects over Bluetooth LE if it is paired ("Lenovo Duet 5 BT Folio"; usable
thanks to `setup-bt-folio.sh`). After reattaching, it can
send oversized USB packets ("usb 1-3: input irq status -75"), and the touchpad
data is lost. The root service `duet-dock-watchdog` (installed by
`setup-duet-keys.sh`) sees these errors and resets the keyboard with
`usbreset 17ef:6139`, which is the same as doing it by hand. Removing the
Bluetooth pairing of the folio avoids the problem entirely.

## License

The scripts, services, rules and tools here are under the MIT License, see
[LICENSE](LICENSE). Third-party material keeps its own license, see
[NOTICE](NOTICE): `win11-dump/` (Intel Windows drivers, proprietary, not
covered by the MIT License), the Linux kernel code in `camera/kernel/`
(GPL-2.0) and the libcamera patches in `camera/libcamera/` (LGPL-2.1-or-later).
