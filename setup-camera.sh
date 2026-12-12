#!/usr/bin/env bash
# Front camera (OV5678 RGB-IR, ACPI OVTI5678) of the Lenovo IdeaPad Duet 5 12IAU7.
#
# What is broken on stock Fedora and what this installs (details in
# camera/README.md):
#  1. Kernel: no driver claims OVTI5678 and ipu-bridge does not know it.
#     -> DKMS package "duet5-camera": ov5675 with the OVTI5678 id (the module
#        is an OV5675 die), plus Fedora's own ipu-bridge with an OVTI5678
#        entry. Signed with the DKMS MOK key (Secure Boot), rebuilt
#        automatically for new kernels.
#  2. The sensor has a 4x4 RGB-IR colour filter, which libcamera reads as
#     Bayer: wrong colours. -> libcamera (same version as Fedora's) rebuilt
#     with an RGB-IR pre-pass into /opt/duet5-libcamera; PipeWire and
#     WirePlumber use it. Fedora's libcamera package is not touched.
#  3. Colour tuning from Intel's Windows tuning file for this module
#     (win11-dump/05-drivers/...aiqb) in
#     /etc/libcamera/ipa/simple/ov5675.yaml.
#  4. Applications: the camera appears in PipeWire ("Internal front camera");
#     the ~30 raw IPU6 video nodes are hidden; Firefox is told to use PipeWire
#     for cameras.
#
# Usage (as your normal user; asks for sudo itself):
#   ./setup-camera.sh              install or update everything (safe to rerun)
#   ./setup-camera.sh status       check every layer, kernel to PipeWire
#   ./setup-camera.sh test [rear]  capture a few frames to ~/Pictures and report fps
#   ./setup-camera.sh rgbir-check [--red]
#                                  measure the RGB-IR mosaic phase from a raw frame
#   ./setup-camera.sh uninstall    remove everything this script installed
#
# After the first install: if Secure Boot is on, the DKMS signing key must be
# enrolled. The script asks for a one-time password; at the next boot the blue
# "MOK management" screen appears: Enroll MOK -> Continue -> Yes -> type the
# password -> Reboot. Then run ./setup-camera.sh status.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PKG="$HERE/camera"
PORT="$HERE/win11-dump"
AIQB="$PORT/05-drivers/ov5678.inf_amd64_941c6d343dd80bdd/OV5678_CJFL515_ADL.aiqb"
REAR_DRV="$PORT/05-drivers/gc5035.inf_amd64_eaf225d951c19840"
REAR_AIQB="$REAR_DRV/gc5035_CJAK519_ADL.aiqb"
REAR_SYS="$REAR_DRV/gc5035.sys"
LOG="$PKG/last-run.log"

DKMS_NAME=duet5-camera
DKMS_VER=1.0
PREFIX=/opt/duet5-libcamera
WORK="${XDG_CACHE_HOME:-$HOME/.cache}/duet5-camera"
LC_CONF=/etc/libcamera/configuration.yaml
TUNING=/etc/libcamera/ipa/simple/ov5675.yaml
REAR_TUNING=/etc/libcamera/ipa/simple/gc5035.yaml
MOK_PUB=/var/lib/dkms/mok.pub
MARK="written by setup-camera.sh"
# libcamera camera ids (ACPI paths) of the front and rear camera
FRONT_ID='\_SB_.PC00.LNK0'
REAR_ID='\_SB_.PC00.LNK1'

if [[ $EUID -eq 0 ]]; then
    echo "Do not run this with sudo: run it as your normal user: $0" >&2
    exit 1
fi

say() { echo; echo "==> $*"; }
ok() { echo "    OK    $*"; }
bad() { echo "    FAIL  $*"; }
note() { echo "    $*"; }

check_machine() {
    local product
    product="$(cat /sys/class/dmi/id/product_version 2>/dev/null) $(cat /sys/class/dmi/id/product_name 2>/dev/null)"
    if [[ $product != *"Duet 5 12IAU7"* && $product != *82TQ* ]]; then
        echo "This is for the Lenovo IdeaPad Duet 5 12IAU7 (82TQ); this machine is: $product" >&2
        [[ ${FORCE:-0} == 1 ]] || { echo "Set FORCE=1 to continue anyway." >&2; exit 1; }
    fi
}

secure_boot_on() { mokutil --sb-state 2>/dev/null | grep -q 'SecureBoot enabled'; }

mok_enrolled() {
    local tmp rc=1
    tmp=$(mktemp)
    # shellcheck disable=SC2024  # root reads, we write our own temp file
    if cat "$MOK_PUB" > "$tmp" 2>/dev/null || sudo cat "$MOK_PUB" > "$tmp" 2>/dev/null; then
            # mokutil exits 1 even when it reports the key as enrolled
        [[ $(mokutil --test-key "$tmp" 2>/dev/null || true) == *"already enrolled"* ]] && rc=0
    fi
    rm -f "$tmp"
    return $rc
}

# ---------------------------------------------------------------------------
step_packages() {
    say "Packages"
    local want=(dkms "kernel-devel-$(uname -r)" kernel-devel-matched gcc make patch
        python3 openssl mokutil curl xz v4l-utils
        gcc-c++ meson ninja-build pkgconf-pkg-config libyaml-devel gnutls-devel
        python3-jinja2 python3-ply python3-pyyaml systemd-devel libevent-devel
        gstreamer1-devel gstreamer1-plugins-base-devel libatomic)
    local missing=() p
    for p in "${want[@]}"; do rpm -q "$p" >/dev/null 2>&1 || missing+=("$p"); done
    if ((${#missing[@]})); then
        if ! sudo dnf install -y "${missing[@]}"; then
            echo "Package installation failed. If kernel-devel-$(uname -r) is not available," >&2
            echo "update the system (sudo dnf upgrade --refresh), reboot and run this again." >&2
            exit 1
        fi
    else
        note "already installed"
    fi
}

# ---------------------------------------------------------------------------
step_kernel() {
    say "Kernel modules (DKMS $DKMS_NAME/$DKMS_VER: ov5675, gc5035, int3472, ipu-bridge)"
    local src=/usr/src/$DKMS_NAME-$DKMS_VER
    if sudo dkms status -m "$DKMS_NAME" -v "$DKMS_VER" 2>/dev/null | grep -q .; then
        sudo dkms remove -m "$DKMS_NAME" -v "$DKMS_VER" --all >/dev/null 2>&1 || true
    fi
    sudo rm -rf "$src"
    sudo install -d "$src"
    sudo cp -r "$PKG"/kernel/. "$src/"
    sudo chown -R root:root "$src"

    # Rear camera register tables: taken from the local copy of the Windows
    # driver (not shipped); without it gc5035.c uses the Intel/ChromeOS tables.
    local tmp
    tmp=$(mktemp)
    if [[ -f $REAR_SYS ]] && python3 "$PKG/tools/gc5035-win-regs.py" "$REAR_SYS" "$tmp"; then
        sudo install -m 644 "$tmp" "$src/gc5035-win-regs.h"
    else
        note "rear camera: Windows driver not found ($REAR_SYS), using the Intel register tables"
    fi
    rm -f "$tmp"

    # depmod: prefer these over the stock modules of the same name
    sudo tee /etc/depmod.d/duet5-camera.conf >/dev/null <<'EOF'
# Lenovo Duet 5 camera: DKMS modules (in extra/) win over the stock ones
override ov5675 * extra
override ipu-bridge * extra
override ipu_bridge * extra
override intel_skl_int3472_discrete * extra
EOF

    sudo dkms add -m "$DKMS_NAME" -v "$DKMS_VER"
    local k built=0
    for k in /lib/modules/*; do
        k=${k##*/}
        [[ -e /lib/modules/$k/build/Makefile ]] || continue
        if sudo dkms install -m "$DKMS_NAME" -v "$DKMS_VER" -k "$k" --force; then
            built=1
        else
            bad "DKMS build failed for kernel $k (see /var/lib/dkms/$DKMS_NAME/$DKMS_VER/build/make.log)"
        fi
    done
    ((built)) || { echo "No kernel module was built." >&2; exit 1; }
    sudo depmod -a "$(uname -r)"
    local m
    for m in ov5675 gc5035 intel_skl_int3472_discrete ipu_bridge; do
        note "$(printf '%-27s' "$m") -> $(modinfo -n "$m")"
    done
}

step_mok() {
    say "Secure Boot module signing key"
    if ! secure_boot_on; then
        note "Secure Boot is off: no key enrollment needed"
        return
    fi
    if ! sudo test -f "$MOK_PUB"; then
        bad "$MOK_PUB missing: DKMS did not create a signing key"
        exit 1
    fi
    if mok_enrolled; then
        ok "DKMS key is enrolled"
        return
    fi
    if mokutil --list-new 2>/dev/null | grep -q 'DKMS module signing key'; then
        note "enrollment already requested; finish it at the next boot"
        NEED_REBOOT=1
        return
    fi
    echo
    echo "    The modules are signed with the DKMS key ($MOK_PUB), which the firmware"
    echo "    does not trust yet. Choose a one-time password now; you will type it once"
    echo "    in the blue MOK management screen at the next boot:"
    echo "      Enroll MOK -> Continue -> Yes -> password -> Reboot"
    local tries
    for tries in 1 2 3; do
        sudo mokutil --import "$MOK_PUB" && break
        ((tries < 3)) || { bad "key enrollment not requested"; exit 1; }
        echo "    The passwords did not match; try again."
    done
    NEED_REBOOT=1
}

# ---------------------------------------------------------------------------
step_libcamera() {
    say "libcamera with the RGB-IR pre-pass ($PREFIX)"
    local vr id
    vr=$(rpm -q --qf '%{VERSION}-%{RELEASE}' libcamera)
    id="$vr $(cat "$PKG"/libcamera/*.patch | sha256sum | cut -c1-16)"
    if [[ -f $PREFIX/BUILD-ID && "$(cat "$PREFIX/BUILD-ID")" == "$id" && ${REBUILD:-0} != 1 ]]; then
        note "up to date (Fedora libcamera $vr); REBUILD=1 forces a rebuild"
        return
    fi

    local d="$WORK/libcamera-$vr"
    rm -rf "$d"
    mkdir -p "$d/srpm"
    (cd "$d/srpm" && dnf -q download --source "libcamera-$vr" >/dev/null)
    (cd "$d/srpm" && rpm2cpio ./*.src.rpm | cpio -idm --quiet)
    local tarball
    tarball=$(ls "$d"/srpm/libcamera-v*.tar.* | head -1)
    tar -xf "$tarball" -C "$d"
    local src
    src=$(find "$d" -maxdepth 1 -type d -name 'libcamera-v*' | head -1)
    [[ -d $src ]] || { bad "no source in $tarball"; exit 1; }

    local p
    for p in $(sed -n 's/^Patch[0-9]*:[[:space:]]*//p' "$d/srpm/libcamera.spec"); do
        patch -s -p1 -d "$src" < "$d/srpm/$p"
        note "Fedora patch $p"
    done
    for p in "$PKG"/libcamera/*.patch; do
        if ! patch -s -p1 -d "$src" --dry-run < "$p" >/dev/null; then
            bad "$(basename "$p") does not apply to Fedora's libcamera $vr."
            echo "    The camera works, but with wrong colours, until the patch is ported." >&2
            exit 1
        fi
        patch -s -p1 -d "$src" < "$p"
        note "applied $(basename "$p")"
    done

    meson setup "$src/build" "$src" --prefix="$PREFIX" --libdir=lib64 --sysconfdir=/etc \
        --buildtype=release -Dpipelines=simple,uvcvideo -Dipas=simple \
        -Dcam=enabled -Dqcam=disabled -Dgstreamer=enabled -Dv4l2=true -Dudev=enabled \
        -Dpycamera=disabled -Dlc-compliance=disabled -Ddocumentation=disabled \
        -Dtest=false -Dtracing=disabled -Dsoftisp-gpu=disabled >"$d/meson-setup.log" \
        || { tail -30 "$d/meson-setup.log"; exit 1; }
    note "building (a few minutes)"
    ninja -C "$src/build" >"$d/ninja.log" 2>&1 || { tail -40 "$d/ninja.log"; exit 1; }
    rm -rf "$d/stage"
    DESTDIR="$d/stage" meson install -C "$src/build" --no-rebuild >/dev/null
    echo "$id" > "$d/stage$PREFIX/BUILD-ID"
    sudo rm -rf "$PREFIX"
    sudo cp -a "$d/stage$PREFIX" "$PREFIX"
    sudo chown -R root:root "$PREFIX"
    sudo restorecon -R "$PREFIX" 2>/dev/null || true
    rm -rf "$d/stage"
    note "installed libcamera $vr + patches into $PREFIX"
}

# ---------------------------------------------------------------------------
step_config() {
    say "libcamera configuration and tuning"
    local pattern=GIGIRGBGGIGIBGRG
    if [[ -f $LC_CONF ]]; then
        if grep -q "$MARK" "$LC_CONF"; then
            # keep a pattern set with rgbir-check
            pattern=$(sed -n 's/^[[:space:]]*pattern:[[:space:]]*\([GIRBgirb]\{16\}\).*/\1/p' "$LC_CONF" | head -1)
            pattern=${pattern:-GIGIRGBGGIGIBGRG}
        else
            sudo cp -a "$LC_CONF" "$LC_CONF.before-duet5"
            note "kept your previous file as $LC_CONF.before-duet5"
        fi
    fi
    sudo install -d /etc/libcamera/ipa/simple
    sudo tee "$LC_CONF" >/dev/null <<EOF
# libcamera configuration, $MARK
# (Lenovo IdeaPad Duet 5: front OV5678 with 4x4 RGB-IR filter, driven as
# ov5675; rear GC5035, ordinary Bayer)
#
# rgbir options are read only by the patched libcamera in $PREFIX;
# sensors: the sensor models that get the RGB-IR pre-pass.
# pattern: the 4x4 colour filter, row major (G, I = infrared, R, B); measure it
# with ./setup-camera.sh rgbir-check. denoise: still-area weight of the
# temporal denoise, lower = stronger, 1.0 = off.
---
version: 1
configuration:
  software_isp:
    mode: cpu
    threads: 4
    rgbir:
      enable: true
      sensors: [ ov5675 ]
      pattern: $pattern
      black_level: 64
      ir_subtract: 1.0
      ir_adaptive: true
      sharpness: 0.0
      chroma_blur: 1
      threads: 4
      denoise: 0.35
      denoise_threshold: 40
EOF
    note "$LC_CONF (pattern $pattern)"

    local tmp
    tmp=$(mktemp)
    if [[ -f $AIQB ]]; then
        python3 "$PKG/tools/make-tuning.py" --aiqb "$AIQB" > "$tmp"
    else
        note "Windows tuning file not found ($AIQB): no colour matrices"
        python3 "$PKG/tools/make-tuning.py" > "$tmp"
    fi
    sudo install -m 644 "$tmp" "$TUNING"
    note "$TUNING ($(grep -c 'ct:' "$TUNING" || true) colour matrices)"

    if [[ -f $REAR_AIQB ]]; then
        python3 "$PKG/tools/make-tuning.py" --aiqb "$REAR_AIQB" > "$tmp"
    else
        note "rear camera tuning file not found ($REAR_AIQB): no colour matrices"
        python3 "$PKG/tools/make-tuning.py" > "$tmp"
    fi
    sudo install -m 644 "$tmp" "$REAR_TUNING"
    rm -f "$tmp"
    note "$REAR_TUNING ($(grep -c 'ct:' "$REAR_TUNING" || true) colour matrices)"

    # libcamera's software ISP allocates from /dev/dma_heap/system, which Fedora
    # restricts to the video group; give the logged-in user access like /dev/video*.
    sudo tee /etc/udev/rules.d/71-duet5-camera-dma-heap.rules >/dev/null <<'EOF'
# Lenovo Duet 5 camera: let the logged-in user's PipeWire use the DMA heap
SUBSYSTEM=="dma_heap", KERNEL=="system", TAG+="uaccess"
EOF
    sudo udevadm control --reload
    sudo udevadm trigger --subsystem-match=dma_heap || true
}

# xdg-desktop-portal (and so the camera portal, which Firefox and Flatpak
# apps use to reach the PipeWire camera) needs graphical-session.target,
# which the LXQt/Miriway session never starts. Without it Firefox falls back
# to opening /dev/video* directly and lists ~30 useless "ipu6" devices.
step_session() {
    say "Desktop portal for the LXQt session (camera access for Firefox and Flatpak apps)"
    sudo tee /etc/systemd/user/lxqt-wayland-session.target >/dev/null <<'EOF'
# written by setup-camera.sh: activates graphical-session.target for LXQt,
# so that xdg-desktop-portal can start; started from
# /etc/xdg/autostart/lxqt-wayland-session.desktop
[Unit]
Description=LXQt Wayland session
Documentation=man:systemd.special(7)
BindsTo=graphical-session.target
Wants=graphical-session-pre.target
After=graphical-session-pre.target
EOF
    sudo tee /etc/xdg/autostart/lxqt-wayland-session.desktop >/dev/null <<'EOF'
[Desktop Entry]
# written by setup-camera.sh
Type=Application
Name=Activate systemd graphical session
Comment=Lets xdg-desktop-portal start (camera, file chooser portals)
Exec=sh -c 'systemctl --user import-environment WAYLAND_DISPLAY DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE; dbus-update-activation-environment --systemd WAYLAND_DISPLAY DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE; systemctl --user restart lxqt-wayland-session.target'
OnlyShowIn=LXQt;
NoDisplay=true
X-LXQt-Need-Tray=false
EOF
    sudo install -d /etc/xdg-desktop-portal
    sudo tee /etc/xdg-desktop-portal/lxqt-portals.conf >/dev/null <<'EOF'
# written by setup-camera.sh: LXQt has no portal backend of its own here
[preferred]
default=gtk
EOF
    systemctl --user daemon-reload
    if [[ ${XDG_CURRENT_DESKTOP:-} == *LXQt* && -n ${WAYLAND_DISPLAY:-} ]]; then
        systemctl --user import-environment WAYLAND_DISPLAY DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE
        dbus-update-activation-environment --systemd WAYLAND_DISPLAY DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE
        systemctl --user restart lxqt-wayland-session.target
        systemctl --user restart xdg-desktop-portal.service 2>/dev/null || true
        note "activated for this session too"
    fi
}

step_apps() {
    say "PipeWire, WirePlumber and Firefox"
    local svc
    for svc in pipewire wireplumber; do
        sudo install -d "/etc/systemd/user/$svc.service.d"
        sudo tee "/etc/systemd/user/$svc.service.d/50-duet5-camera.conf" >/dev/null <<EOF
# Lenovo Duet 5 camera: use the libcamera with the RGB-IR pre-pass
[Service]
Environment=LD_LIBRARY_PATH=$PREFIX/lib64
EOF
    done
    note "PipeWire/WirePlumber load libcamera from $PREFIX"

    sudo install -d /etc/wireplumber/wireplumber.conf.d
    sudo tee /etc/wireplumber/wireplumber.conf.d/50-duet5-camera.conf >/dev/null <<'EOF'
# Lenovo Duet 5 camera: hide the raw IPU6 capture nodes (they cannot produce
# images by themselves); the camera is offered through libcamera instead.
monitor.v4l2.rules = [
  {
    matches = [
      { api.v4l2.cap.driver = "isys" }
    ]
    actions = {
      update-props = {
        device.disabled = true
      }
    }
  }
]
EOF
    note "raw IPU6 nodes hidden from PipeWire"

    # Firefox: use the camera through PipeWire (camera portal)
    local pol=/etc/firefox/policies/policies.json tmp
    tmp=$(mktemp)
    sudo install -d /etc/firefox/policies
    # shellcheck disable=SC2024  # reading as root into our own temp file is intended
    sudo cat "$pol" 2>/dev/null > "$tmp" || true
    python3 - "$tmp" <<'PY'
import json, sys
p = sys.argv[1]
try:
    data = json.load(open(p))
except Exception:
    data = {}
prefs = data.setdefault("policies", {}).setdefault("Preferences", {})
prefs["media.webrtc.camera.allow-pipewire"] = {"Value": True, "Status": "default"}
json.dump(data, open(p, "w"), indent=2)
PY
    sudo install -m 644 "$tmp" "$pol"
    rm -f "$tmp"
    note "Firefox: media.webrtc.camera.allow-pipewire = true ($pol)"

    # cam with the patched libcamera
    sudo tee /usr/local/bin/duet5-cam >/dev/null <<EOF
#!/bin/sh
# libcamera's cam tool, using the libcamera with the RGB-IR pre-pass
export LD_LIBRARY_PATH=$PREFIX/lib64\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}
exec $PREFIX/bin/cam "\$@"
EOF
    sudo chmod 755 /usr/local/bin/duet5-cam

    # VLC can only open V4L2 devices. libcamera's V4L2 compatibility layer
    # (libcamerify, LD_PRELOAD) shows the camera as /dev/video0, but VLC
    # routes its ioctls through libv4l2, which calls the kernel directly and
    # bypasses the layer. An empty libv4l2.so.0 seen only by this wrapper makes
    # VLC fall back to plain libc calls, which the layer intercepts.
    # Both cameras share the IPU6 video nodes; LIBCAMERA_V4L2_CAMERA (libcamera
    # patch 0006) picks which one /dev/video0 shows.
    local tmp
    tmp=$(mktemp -d)
    echo '/* empty on purpose: see setup-camera.sh (duet5-vlc) */' > "$tmp/stub.c"
    gcc -shared -fPIC -o "$tmp/libv4l2.so.0" "$tmp/stub.c"
    sudo install -d "$PREFIX/vlc"
    sudo install -m 755 "$tmp/libv4l2.so.0" "$PREFIX/vlc/libv4l2.so.0"
    rm -rf "$tmp"
    sudo tee /usr/local/bin/duet5-vlc >/dev/null <<EOF
#!/bin/sh
# VLC showing a Duet 5 camera (libcamera V4L2 compatibility layer).
# Usage: duet5-vlc [front|rear] [VLC arguments...]   (default: front)
# Other apps cannot use that camera meanwhile.
case "\$1" in
    rear|back) cam=back; shift ;;
    front) cam=front; shift ;;
    *) cam=front ;;
esac
export LIBCAMERA_V4L2_CAMERA=\$cam
export LD_LIBRARY_PATH=$PREFIX/vlc:$PREFIX/lib64\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}
exec $PREFIX/bin/libcamerify vlc v4l2:///dev/video0 :v4l2-width=1280 :v4l2-height=720 "\$@"
EOF
    sudo chmod 755 /usr/local/bin/duet5-vlc
    sudo install -d /usr/local/share/applications
    sudo tee /usr/local/share/applications/duet5-vlc-camera.desktop >/dev/null <<'EOF'
[Desktop Entry]
# written by setup-camera.sh
Type=Application
Name=Front Camera in VLC
Comment=Show the front camera in VLC
Exec=duet5-vlc front
Icon=vlc
Categories=AudioVideo;Video;
Terminal=false
EOF
    sudo tee /usr/local/share/applications/duet5-vlc-rear-camera.desktop >/dev/null <<'EOF'
[Desktop Entry]
# written by setup-camera.sh
Type=Application
Name=Rear Camera in VLC
Comment=Show the rear camera in VLC
Exec=duet5-vlc rear
Icon=vlc
Categories=AudioVideo;Video;
Terminal=false
EOF
    note "VLC: duet5-vlc [front|rear], or 'Front/Rear Camera in VLC' in the menu"

    systemctl --user daemon-reload
    systemctl --user restart wireplumber pipewire pipewire-pulse 2>/dev/null || true
    note "PipeWire restarted (audio may have paused for a moment)"
}

# ---------------------------------------------------------------------------
cmd_install() {
    check_machine
    exec > >(tee "$LOG") 2>&1
    echo "setup-camera.sh install, $(date), kernel $(uname -r)"
    NEED_REBOOT=0
    step_packages
    step_kernel
    step_mok
    step_libcamera
    step_config
    step_session
    step_apps

    say "Done"
    if ((NEED_REBOOT)); then
        echo "    Reboot now and enroll the key in the blue MOK screen"
        echo "    (Enroll MOK -> Continue -> Yes -> password -> Reboot)."
        echo "    If the disk password is asked for at that boot, type it, then run"
        echo "    sudo ./setup-luks-tpm.sh rebind"
    elif [[ ! -e /sys/bus/i2c/devices/i2c-OVTI5678:00/driver ]]; then
        echo "    Reboot to load the new kernel modules."
    fi
    echo "    Afterwards: ./setup-camera.sh status   and   ./setup-camera.sh test"
    echo "    Log: $LOG"
}

cmd_status() {
    local fail=0 dev
    say "Kernel"
    if secure_boot_on; then
        if mok_enrolled; then ok "Secure Boot on, DKMS key enrolled"
        else bad "Secure Boot on, DKMS key NOT enrolled (run ./setup-camera.sh, reboot, enroll)"; fail=1; fi
    else
        ok "Secure Boot off"
    fi
    local st
    st=$(dkms status -m "$DKMS_NAME" -k "$(uname -r)" 2>/dev/null || true)
    if [[ $st == *installed* ]]; then ok "DKMS: $st"; else bad "DKMS package not installed for $(uname -r)"; fail=1; fi
    local m
    for m in ov5675 gc5035 intel_skl_int3472_discrete ipu_bridge; do
        if [[ $(modinfo -n "$m" 2>/dev/null) == */extra/* ]]; then ok "$m: $(modinfo -n "$m")"
        else bad "$m resolves to $(modinfo -n "$m" 2>/dev/null) (expected extra/)"; fail=1; fi
    done
    local hid drv where
    for hid in OVTI5678:ov5675:front GCTI5035:gc5035:rear; do
        IFS=: read -r hid drv where <<< "$hid"
        dev=/sys/bus/i2c/devices/i2c-$hid:00
        if [[ ! -e $dev ]]; then
            bad "$where: no i2c-$hid:00 device (INT3472 control logic did not probe?)"; fail=1; continue
        fi
        if [[ -e $dev/driver ]]; then ok "$where: $hid bound to $(basename "$(readlink -f "$dev/driver")")"
        else bad "$where: $hid not bound to a driver (see the log lines below)"; fail=1; fi
        if grep -qs "^$drv" /sys/class/video4linux/v4l-subdev*/name; then
            ok "$where: media graph: $(grep -hs "^$drv" /sys/class/video4linux/v4l-subdev*/name | head -1)"
        else bad "$where: $drv not in the IPU6 media graph"; fail=1; fi
    done
    journalctl -k -b --no-pager 2>/dev/null |
        grep -iE 'ov5675|gc5035|ipu-bridge|ipu_bridge|int3472|ipu6.*(cameras|sensor)' |
        tail -20 | sed 's/^/    log   /' || true

    say "libcamera"
    if [[ -f $PREFIX/BUILD-ID ]]; then ok "$PREFIX ($(cat "$PREFIX/BUILD-ID" | cut -d' ' -f1))"
    else bad "$PREFIX not installed"; fail=1; fi
    local fedora_vr
    fedora_vr=$(rpm -q --qf '%{VERSION}-%{RELEASE}' libcamera)
    if [[ -f $PREFIX/BUILD-ID && $(cut -d' ' -f1 "$PREFIX/BUILD-ID") != "$fedora_vr" ]]; then
        bad "Fedora updated libcamera to $fedora_vr: run ./setup-camera.sh to rebuild"; fail=1
    fi
    [[ -f $TUNING ]] && ok "tuning $TUNING" || { bad "no $TUNING"; fail=1; }
    grep -qs 'enable: true' "$LC_CONF" && ok "RGB-IR enabled in $LC_CONF" || { bad "RGB-IR not enabled in $LC_CONF"; fail=1; }
    if [[ -x /usr/local/bin/duet5-cam ]]; then
        local cams
        cams=$(duet5-cam -l 2>/dev/null | grep -E '^[0-9]+:' || true)
        if [[ -n $cams ]]; then ok "cameras: $cams"; else bad "libcamera finds no camera"; fail=1; fi
    fi

    say "PipeWire"
    if pw-dump 2>/dev/null | python3 -c '
import json, sys
nodes = [o for o in json.load(sys.stdin) if o.get("type", "").endswith("Node")]
for o in nodes:
    p = (o.get("info") or {}).get("props") or {}
    if p.get("media.class") == "Video/Source":
        print(p.get("node.description", "?"), "|", p.get("node.name", "?"))
' | sed 's/^/    video source: /' | grep .; then :; else bad "no video source in PipeWire"; fail=1; fi
    if [[ $(gdbus call --session -d org.freedesktop.portal.Desktop -o /org/freedesktop/portal/desktop \
        -m org.freedesktop.DBus.Properties.Get org.freedesktop.portal.Camera IsCameraPresent 2>/dev/null) == *true* ]]; then
        ok "camera portal (Firefox, Flatpak) sees the camera"
    else
        bad "camera portal not running or sees no camera (log out and in, or rerun setup)"; fail=1
    fi
    tr '\0' '\n' 2>/dev/null < "/proc/$(pgrep -u "$USER" -x wireplumber | head -1)/environ" |
        grep -q "LD_LIBRARY_PATH=$PREFIX" && ok "WirePlumber uses $PREFIX" ||
        { bad "WirePlumber does not use $PREFIX (log out and in, or rerun setup)"; fail=1; }

    echo
    ((fail)) && echo "Some checks failed." || echo "All checks passed."
    return $fail
}

# Run the camera without saving anything for a few seconds, so that auto
# exposure and white balance settle; the sensor keeps exposure and gain for
# the next session. cam's -C/-F take optional arguments: use --capture=N.
settle() {
    duet5-cam -c "$1" -s role=viewfinder,width=1280,height=720,pixelformat=BGR888 \
        --capture=150 --metadata 2>&1
}

cmd_test() {
    local which=${1:-front} id dir="$HOME/Pictures/duet5-camera-test" out n fps gain keep
    case $which in
        front) id=$FRONT_ID ;;
        rear) id=$REAR_ID ;;
        *) echo "usage: $0 test [front|rear]" >&2; return 1 ;;
    esac
    mkdir -p "$dir"
    rm -f "$dir"/frame-*.ppm
    say "Running the $which camera for 5 s at 1280x720 (camera light turns on)"
    out=$(settle "$id") || true
    echo "$out" | grep -E 'Using camera|adjusted|invalid|^[0-9]+: ' | head -5 | sed 's/^/    /'
    n=$(echo "$out" | grep -c 'seq:' || true)
    if ((n == 0)); then
        echo "$out" | tail -15
        bad "no frames captured"
        return 1
    fi
    fps=$(echo "$out" | grep -oE '\([0-9.]+ fps\)' | tail -1)
    gain=$(echo "$out" | grep -oE 'AnalogueGain = [0-9.]+' | tail -1 | grep -oE '[0-9.]+$')
    note "$n frames, ${fps//[()]/}, analogue gain ${gain:-?}x (16x = maximum: a dark room)"
    out=$(duet5-cam -c "$id" -s role=viewfinder,width=1280,height=720,pixelformat=BGR888 \
        --capture=3 --file="$dir/frame-#.ppm" 2>&1) || true
    keep=$(ls "$dir"/frame-*.ppm 2>/dev/null | tail -1)
    if [[ -z $keep ]]; then
        echo "$out" | tail -15
        bad "no picture saved"
        return 1
    fi
    find "$dir" -name 'frame-*.ppm' ! -path "$keep" -delete
    mv "$keep" "$dir/test-$which.ppm"
    ok "picture: $dir/test-$which.ppm"
    xdg-open "$dir/test-$which.ppm" >/dev/null 2>&1 &
}

cmd_rgbir_check() {
    local dir="$WORK/raw" out fmt w h f
    rm -rf "$dir"
    mkdir -p "$dir"
    say "Capturing raw frames (point the camera at a lit scene${1:+; something red filling the view})"
    settle "$FRONT_ID" >/dev/null || true   # raw frames bypass auto exposure: set it first
    out=$(duet5-cam -c "$FRONT_ID" -s role=raw --capture=3 -I --file="$dir/raw-#.raw" 2>&1) || true
    fmt=$(echo "$out" | grep -oE '^[0-9]+: [0-9]+x[0-9]+-[A-Z0-9_]+' | head -1)
    [[ -n $fmt ]] || { echo "$out" | tail -15; bad "raw capture failed"; return 1; }
    w=$(echo "$fmt" | sed -E 's/^[0-9]+: ([0-9]+)x.*/\1/')
    h=$(echo "$fmt" | sed -E 's/^[0-9]+: [0-9]+x([0-9]+)-.*/\1/')
    f=$(echo "$fmt" | sed -E 's/.*-([A-Z0-9_]+)$/\1/')
    python3 "$PKG/tools/rgbir-check.py" "$(ls "$dir"/*.raw | tail -1)" "$w" "$h" "$f" ${1:+--red}
    echo
    echo "    To use a different pattern: edit 'pattern:' in $LC_CONF"
    echo "    (sudo), then restart PipeWire: systemctl --user restart wireplumber pipewire"
}

cmd_uninstall() {
    say "Removing the camera setup"
    sudo dkms remove -m "$DKMS_NAME" -v "$DKMS_VER" --all 2>/dev/null || true
    sudo rm -rf "/usr/src/$DKMS_NAME-$DKMS_VER" /etc/depmod.d/duet5-camera.conf
    sudo depmod -a "$(uname -r)"
    sudo rm -rf "$PREFIX" /usr/local/bin/duet5-cam "$TUNING" "$REAR_TUNING" \
        /usr/local/bin/duet5-vlc /usr/local/share/applications/duet5-vlc-camera.desktop \
        /usr/local/share/applications/duet5-vlc-rear-camera.desktop \
        /etc/systemd/user/pipewire.service.d/50-duet5-camera.conf \
        /etc/systemd/user/wireplumber.service.d/50-duet5-camera.conf \
        /etc/wireplumber/wireplumber.conf.d/50-duet5-camera.conf \
        /etc/udev/rules.d/71-duet5-camera-dma-heap.rules \
        /etc/systemd/user/lxqt-wayland-session.target \
        /etc/xdg/autostart/lxqt-wayland-session.desktop \
        /etc/xdg-desktop-portal/lxqt-portals.conf
    if grep -qs "$MARK" "$LC_CONF"; then
        sudo rm -f "$LC_CONF"
        [[ -f $LC_CONF.before-duet5 ]] && sudo mv "$LC_CONF.before-duet5" "$LC_CONF"
    fi
    note "Firefox policy and the enrolled MOK key are left in place"
    note "(remove the key with: sudo mokutil --delete $MOK_PUB)"
    systemctl --user daemon-reload
    systemctl --user restart wireplumber pipewire pipewire-pulse 2>/dev/null || true
    rm -rf "$WORK"
    echo "Reboot to go back to the stock kernel modules."
}

case "${1:-install}" in
    install) cmd_install ;;
    status) cmd_status ;;
    test) cmd_test "${2:-front}" ;;
    rgbir-check) cmd_rgbir_check "${2:+red}" ;;
    uninstall) cmd_uninstall ;;
    *) sed -n '2,32p' "$0"; exit 1 ;;
esac
