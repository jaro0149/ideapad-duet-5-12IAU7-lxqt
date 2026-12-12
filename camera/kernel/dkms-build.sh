#!/bin/bash
# DKMS build step of the duet5-camera package (MAKE[0] in dkms.conf).
# Usage: dkms-build.sh <kernelver> <kernel_source_dir>
#
# Produces in build/ for <kernelver>:
#  - ov5675.ko: ov5675.c of that kernel version from kernel.org with
#    ov5675-ovti5678.patch (front camera); falls back to the bundled v7.3.8
#    source (Fedora does not modify ov5675.c).
#  - intel_skl_int3472_discrete.ko: the INT3472 discrete control logic of that
#    kernel version from kernel.org with int3472-gcti5035-power1.patch (power
#    for the rear camera); falls back to the bundled v7.3.8 sources (Fedora
#    does not modify them either).
#  - gc5035.ko: rear camera sensor driver (gc5035.c; uses gc5035-win-regs.h if
#    setup-camera.sh extracted it from the Windows driver).
#  - ipu-bridge.ko: Fedora's own module of that kernel with the OVTI5678 and
#    GCTI5035 entries, see ipu-bridge-patch.py.
set -euo pipefail

KVER="$1"
KDIR="$2"
HERE="$(pwd)"
OUT="$HERE/build"
log() { echo "duet5-camera: $*"; }

rm -rf "$OUT"
mkdir -p "$OUT"

# 7.3.8-300.fc45.x86_64 -> v7.3.8; 7.4.0-0.rc3.30.fc46.x86_64 -> v7.4-rc3
base="${KVER%%-*}"
rel="${KVER#*-}"
if [[ $base == *.0 ]]; then
    tag="v${base%.0}"
    [[ $rel =~ ^0\.rc([0-9]+) ]] && tag="$tag-rc${BASH_REMATCH[1]}"
else
    tag="v$base"
fi
KORG="https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git/plain"

# fetch <path in kernel tree> <dest>
fetch() { curl -fsSL --max-time 60 -o "$2" "$KORG/$1?h=$tag" 2>/dev/null; }

# --- ov5675 ------------------------------------------------------------------
if fetch drivers/media/i2c/ov5675.c "$OUT/ov5675.c" &&
   grep -q 'ov5675_acpi_ids' "$OUT/ov5675.c" &&
   patch -s -p1 -d "$OUT" --dry-run < "$HERE/ov5675-ovti5678.patch" >/dev/null 2>&1; then
    patch -s -p1 -d "$OUT" < "$HERE/ov5675-ovti5678.patch"
    log "ov5675.c from kernel.org $tag, patched"
else
    cp "$HERE/ov5675-v7.3.8.c" "$OUT/ov5675.c"
    patch -s -p1 -d "$OUT" < "$HERE/ov5675-ovti5678.patch"
    log "ov5675.c: using the bundled v7.3.8 source (kernel.org $tag not usable)"
fi

# --- int3472 discrete ----------------------------------------------------------
I=drivers/platform/x86/intel/int3472
ok=1
for f in discrete.c discrete_quirks.c clk_and_regulator.c led.c; do
    fetch "$I/$f" "$OUT/$f" || { ok=0; break; }
done
if [ "$ok" = 1 ] && grep -q 'int3472_gpio_map' "$OUT/discrete.c" &&
   patch -s -p1 -d "$OUT" --dry-run < "$HERE/int3472-gcti5035-power1.patch" >/dev/null 2>&1; then
    patch -s -p1 -d "$OUT" < "$HERE/int3472-gcti5035-power1.patch"
    log "int3472 discrete from kernel.org $tag, patched"
else
    cp "$HERE"/int3472-v7.3.8/*.c "$OUT/"
    patch -s -p1 -d "$OUT" < "$HERE/int3472-gcti5035-power1.patch"
    log "int3472 discrete: using the bundled v7.3.8 sources (kernel.org $tag not usable)"
fi

# --- gc5035 --------------------------------------------------------------------
cp "$HERE/gc5035.c" "$HERE/gc5035-intel-regs.h" "$OUT/"
if [ -f "$HERE/gc5035-win-regs.h" ]; then
    cp "$HERE/gc5035-win-regs.h" "$OUT/"
    log "gc5035: with the register tables of the Windows driver"
else
    log "gc5035: Windows register tables not available, using the Intel ones"
fi

rm -f "$OUT"/*.orig
cat > "$OUT/Makefile" <<'EOF'
obj-m += ov5675.o gc5035.o intel_skl_int3472_discrete.o
intel_skl_int3472_discrete-y := discrete.o discrete_quirks.o clk_and_regulator.o led.o
EOF
make -C "$KDIR" M="$OUT" modules

# --- ipu-bridge ----------------------------------------------------------------
# The stock module; once DKMS installed ours it keeps the original in its
# archive (setup-camera.sh removes the package first, which restores it).
stock=""
for f in /lib/modules/"$KVER"/kernel/drivers/media/pci/intel/ipu-bridge.ko{.xz,.zst,.gz,} \
         /var/lib/dkms/duet5-camera/original_module/"$KVER"/*/ipu-bridge.ko{.xz,.zst,.gz,}; do
    [ -f "$f" ] && { stock="$f"; break; }
done
[ -n "$stock" ] || { log "ERROR: no stock ipu-bridge module for $KVER"; exit 1; }
python3 "$HERE/ipu-bridge-patch.py" "$stock" "$OUT/ipu-bridge.ko"
