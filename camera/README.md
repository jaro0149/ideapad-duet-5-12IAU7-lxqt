# Cameras of the Lenovo IdeaPad Duet 5 12IAU7 (82TQ)

Installed and managed by `../setup-camera.sh`. Data from Windows that this is
based on: `../win11-dump/`.

## Hardware

| | |
|---|---|
| IPU | Intel IPU6EP, PCI 8086:465D, mainline `intel-ipu6` + linux-firmware |
| Front camera | ACPI `OVTI5678` at `\_SB.PC00.LNK0`, module CJFL515, "OV5678" |
| Sensor die | OV5675 (chip id 0x5675), 2 CSI-2 lanes, 19.2 MHz MCLK, 450 MHz link, 2592x1944 |
| Colour filter | **4x4 RGB-IR**: `G I G I / R G B G / G I G I / B G R G` (Intel: `GIGI_RGBG_GIGI_BGRG`) |
| Power/GPIO | discrete `INT3472:01` (`\_SB.PC00.DSC0`), works with mainline |
| Rear camera | ACPI `GCTI5035` at `\_SB.PC00.LNK1` (I2C 0x37), module CJAK519, GalaxyCore GC5035, plain Bayer GRBG |
| Rear sensor | chip id 0x5035, 2 CSI-2 lanes, 19.2 MHz MCLK, PLL 0xf8 = 0x58 (link 422.4 MHz, Windows), 2592x1944 or binned 1296x972 |
| Rear power/GPIO | discrete `INT3472:02` (`\_SB.PC00.DSC1`): pin 302 type 0x10 (dovdd), pin 333 type 0x08 ("Power1" in Intel's Windows driver, unknown to mainline; used as dvdd), pin 332 type 0x00 (reset) |

## What is wrong on stock Fedora, and the fixes

1. **No driver for OVTI5678, and ipu-bridge does not know it.** The IPU probes,
   the INT3472 probes, the sensor's i2c device exists, but nothing binds to it.
   * `kernel/ov5675-ovti5678.patch`: `ov5675` matches OVTI5678; exposes only the
     full-resolution mode for it (binning mixes IR into the colours;
     `ovti5678_binning=1` brings the binned mode back); defers its probe until
     the IPU has created the camera graph (stock `ov5675` fails for good when
     it probes before the IPU driver); drives an
     optional `powerdown` GPIO.
   * `kernel/ipu-bridge-patch.py`: Fedora patches `ipu-bridge` (it exports
     `ipu_bridge_get_ipu6` for `intel_cvs`), so instead of rebuilding it from
     kernel.org sources, Fedora's own module gets the OVTI5675 table entry
     (450 MHz, exactly what this sensor needs) renamed to OVTI5678, and the
     XMCC0003 entry renamed to GCTI5035 with its link frequency set to 422.4 MHz
     (rear camera). The script finds the entries through the module's ELF
     relocations and changes only those bytes.
   * All modules are built by DKMS (`duet5-camera/1.0`, `kernel/dkms-build.sh`) for every
     installed kernel and automatically for new ones, signed with the DKMS MOK
     key (`/var/lib/dkms/mok.pub`, enrolled once for Secure Boot), and preferred
     over the stock modules by `/etc/depmod.d/duet5-camera.conf`.
2. **RGB-IR read as Bayer**: the "blue" channel is pure infrared and "red" mixes
   red and blue, so every colour is wrong. Linux has no RGB-IR format.
   * `libcamera/0002-software_isp-rgbir-prepass.patch`: libcamera's CPU debayer
     converts each frame to a half-resolution (1296x972) Bayer image first: IR is
     subtracted, red/blue map 1:1, green is averaged, then temporal denoise.
     Statistics, AWB, CCM and debayering run on the converted image. The
     converter (`rgbir_to_bayer`, `temporal_denoise`) is from the Dell Latitude
     7320 Detachable port of the same sensor (githomeserver/latitude-7320-camera,
     LGPL-2.1+); the integration into libcamera 0.7.2's multithreaded debayer is new.
   * `libcamera/0001-ipa-simple-awb-raise-gain-limit.patch`: AWB gains up to 8 instead of 4.
   * Built from Fedora's own libcamera source RPM (same version + Fedora's patches)
     into `/opt/duet5-libcamera`; Fedora's libcamera package stays untouched.
     PipeWire and WirePlumber load it through `LD_LIBRARY_PATH`
     (`/etc/systemd/user/{pipewire,wireplumber}.service.d/50-duet5-camera.conf`).
   * Enabled in `/etc/libcamera/configuration.yaml` (`software_isp: rgbir:`).
2b. **Rear camera: no driver, no power.** (`issue 279` of intel/ipu6-drivers:
   Intel's 2023 gc5035 port failed with "Sensor ID check failed" because the
   INT3472 did not power the sensor.)
   * `kernel/int3472-gcti5035-power1.patch`: the INT3472 discrete driver (rebuilt
     from kernel.org sources of the running kernel, bundled v7.3.8 fallback in
     `kernel/int3472-v7.3.8/`) maps GPIO type 0x08 to a `dvdd` regulator for
     GCTI5035, and logs every GPIO it finds ("GPIO ... _DSM 0x... (type 0x..)").
   * `kernel/gc5035.c`: sensor driver for current kernels (based on the
     ChromeOS/Intel gc5035 driver): clock, supplies and GPIOs from INT3472,
     exposure, analogue + digital gain, vblank, test pattern, runtime PM.
     Mode registers come from the Windows driver of this very module
     (`tools/gc5035-win-regs.py` extracts them from your
     `win11-dump/05-drivers/gc5035.inf_*/gc5035.sys` at install
     time; they are not shipped); without it the Intel tables
     (`kernel/gc5035-intel-regs.h`, PLL adapted to 19.2 MHz) are used.
     Module parameters: `regs=intel|windows`, `binning=0`.
   * `libcamera/0004-software_isp-rgbir-per-sensor.patch`: the RGB-IR pre-pass
     applies only to sensors in `software_isp.rgbir.sensors` (default `ov5675`).
   * `libcamera/0005-ipa-libipa-add-gc5035-sensor-helper.patch`: gain model and
     black level of the gc5035 driver.
3. **No colour tuning.** `tools/make-tuning.py` decodes the colour matrices from
   Intel's Windows tuning file of this module (`OV5678_CJFL515_ADL.aiqb`, record
   25: 5 light sources, every matrix row checked to sum to 1) into
   `/etc/libcamera/ipa/simple/ov5675.yaml`, with labels matching libcamera's
   colour temperature estimate, plus the black level (64). Same for the rear
   camera from `gc5035_CJAK519_ADL.aiqb` into `/etc/libcamera/ipa/simple/gc5035.yaml`.
4. **Applications.** The ~30 raw IPU6 capture nodes are hidden from PipeWire
   (`/etc/wireplumber/wireplumber.conf.d/50-duet5-camera.conf`), the camera is
   offered by PipeWire's libcamera plugin, Firefox uses PipeWire for cameras
   (`/etc/firefox/policies/policies.json`), and a udev rule gives the logged-in
   user the DMA heap that libcamera's software ISP needs.
5. **No desktop portal in LXQt.** `xdg-desktop-portal` (which Firefox and
   Flatpak apps use to get the PipeWire camera) requires
   `graphical-session.target`, which the LXQt/Miriway session never starts;
   Firefox then opens `/dev/video*` directly and lists ~30 "ipu6" devices.
   `/etc/xdg/autostart/lxqt-wayland-session.desktop` starts
   `/etc/systemd/user/lxqt-wayland-session.target` (binds
   `graphical-session.target`) at login, and
   `/etc/xdg-desktop-portal/lxqt-portals.conf` selects the GTK portal backend.
6. **VLC** only opens V4L2 devices. `duet5-vlc` runs it under libcamera's V4L2
   compatibility layer (`libcamerify`), which shows the camera as
   `/dev/video0`. VLC normally routes V4L2 calls through libv4l2, which
   bypasses that layer, so the wrapper also puts an empty `libv4l2.so.0`
   (`/opt/duet5-libcamera/vlc/`) first in VLC's library path; VLC then uses
   plain libc calls. Only that wrapper is affected.
   Both cameras use the same IPU6 video nodes, so the layer always picked the
   first camera; `libcamera/0006-v4l2-select-camera-by-env.patch` adds
   `LIBCAMERA_V4L2_CAMERA` (camera id, `front` or `back`), which
   `duet5-vlc front|rear` sets.

## Commands

```
./setup-camera.sh               install/update (rerun after Fedora updates libcamera)
./setup-camera.sh status        check kernel, libcamera and PipeWire
./setup-camera.sh test [rear]   5 s of video, then a picture -> ~/Pictures/duet5-camera-test/test-front.ppm (test-rear.ppm)
./setup-camera.sh rgbir-check [--red]   measure the 4x4 filter phase from a raw frame
./setup-camera.sh uninstall
duet5-cam -l                    libcamera's cam tool using the patched libcamera
duet5-vlc [front|rear]          VLC showing a camera (menu: "Front/Rear Camera in VLC")
```

`camera/last-run.log` holds the output of the last install.

## Tuning knobs (`/etc/libcamera/configuration.yaml`, then `systemctl --user restart wireplumber pipewire`)

| key | default | meaning |
|---|---|---|
| `sensors` | `[ ov5675 ]` | sensor models that get the RGB-IR pre-pass (not the rear gc5035) |
| `pattern` | `GIGIRGBGGIGIBGRG` | the 4x4 filter, row major; `rgbir-check` measures it |
| `ir_subtract` | 1.0 | how much of the IR signal is removed from R, G, B |
| `denoise` | 0.35 | temporal denoise weight, lower = stronger, 1.0 = off |
| `chroma_blur` | 1 | colour noise smoothing radius (cells) |
| `sharpness` | 0.0 | 0..1, more green detail at the cost of noise |
| `threads` | 4 | threads for the conversion |

## Limits

* Rear camera: confirmed working 2026-12-12 (I2C 0x37, 28.8 fps, Windows
  register tables). Its INT3472 GPIOs: pin 302 type 0x10 (dovdd), pin 333
  type 0x08 (Power1 -> dvdd), pin 332 type 0x00 (reset). If it ever stops
  probing, `journalctl -k -b | grep -iE 'gc5035|int3472'` tells which step fails.

* Maximum resolution with correct colours is 1296x972 (the 4x4 filter has one
  red and one blue pair per 4x4 cell).
* No lens-shading correction yet (corners darker and slightly bluish).
* When Fedora updates libcamera, rerun `./setup-camera.sh`; until then PipeWire
  keeps using the old build (same 0.7 ABI) or, after a soname change, Fedora's
  (camera works, colours wrong). `status` reports this.
