#!/usr/bin/env python3
"""Measure the 4x4 RGB-IR mosaic phase from one raw frame of the front camera.

Usage: rgbir-check.py FRAME WIDTH HEIGHT FORMAT [--red]

FORMAT is the libcamera raw format, e.g. SGRBG10 (16-bit little endian
samples) or SGRBG10_CSI2P (packed, 4 pixels in 5 bytes). The stride is derived
from the file size.

Prints the mean (black level subtracted) of each of the 16 positions of the
4x4 cell over the centre of the frame. The four infrared positions are the four
darkest ones under normal light. They fix the phase up to a red/blue swap; to
settle that, capture with something saturated red filling the view and pass
--red. The result is the value for "pattern:" in
/etc/libcamera/configuration.yaml (or LIBCAMERA_RGBIR_PATTERN).
"""
import os
import sys

DEFAULT = "GIGIRGBGGIGIBGRG"
BLACK = 64


def load(path, w, h, fmt):
    data = open(path, 'rb').read()
    stride = len(data) // h
    packed = fmt.endswith('P') or 'CSI2P' in fmt
    if (not packed and stride < w * 2) or (packed and stride < w * 5 // 4):
        sys.exit(f'file too small for {w}x{h} {fmt}: stride {stride}')

    def pix(x, y):
        row = y * stride
        if packed:
            b = row + (x // 4) * 5
            low = (data[b + 4] >> (2 * (x % 4))) & 3
            return (data[b + x % 4] << 2) | low
        o = row + 2 * x
        return data[o] | (data[o + 1] << 8)

    return pix


def main():
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    red = '--red' in sys.argv
    if len(args) != 4:
        sys.exit(__doc__)
    path, w, h, fmt = args[0], int(args[1]), int(args[2]), args[3].upper()
    pix = load(path, w, h, fmt)

    # centre crop, aligned to the 4x4 cell
    cw, ch = min(512, w // 2) & ~3, min(512, h // 2) & ~3
    x0, y0 = ((w - cw) // 2) & ~3, ((h - ch) // 2) & ~3
    sums = [0] * 16
    n = 0
    for y in range(y0, y0 + ch, 1):
        for x in range(x0, x0 + cw, 1):
            sums[(y % 4) * 4 + x % 4] += pix(x, y) - BLACK
    n = cw * ch // 16
    mean = [s / n for s in sums]

    print(f'{os.path.basename(path)}: {w}x{h} {fmt}, centre {cw}x{ch}, black {BLACK} subtracted')
    for r in range(4):
        print('   ' + '  '.join(f'{mean[r * 4 + c]:7.1f}' for c in range(4)))

    if max(mean) < 20:
        sys.exit('frame too dark to measure: point the camera at a lit scene')

    # Find the shift of DEFAULT whose IR positions are darkest.
    best = None
    for dy in range(4):
        for dx in range(4):
            pat = ''.join(DEFAULT[((y + dy) % 4) * 4 + (x + dx) % 4]
                          for y in range(4) for x in range(4))
            ir = [mean[i] for i in range(16) if pat[i] == 'I']
            other = [mean[i] for i in range(16) if pat[i] != 'I']
            score = sum(ir) / 4 - min(other)
            if best is None or score < best[0]:
                best = (score, pat)
    pat = best[1]
    ir_mean = sum(mean[i] for i in range(16) if pat[i] == 'I') / 4
    g_mean = sum(mean[i] for i in range(16) if pat[i] == 'G') / 8
    print(f'IR positions: mean {ir_mean:.1f}, green mean {g_mean:.1f} (IR/G {ir_mean / max(g_mean, 1e-6):.2f})')
    if ir_mean > 0.6 * g_mean:
        print('warning: IR positions are not clearly darker; the light may be IR rich (sun, tungsten)')

    swapped = pat.replace('R', 'x').replace('B', 'R').replace('x', 'B')
    rm = sum(mean[i] for i in range(16) if pat[i] == 'R') / 2
    bm = sum(mean[i] for i in range(16) if pat[i] == 'B') / 2
    if red:
        if bm > rm:
            pat, rm, bm = swapped, bm, rm
        print(f'red object: R positions {rm:.1f}, B positions {bm:.1f}')
        print(f'pattern: {pat}')
    else:
        print(f'pattern: {pat}   (or, with red and blue swapped: {swapped};')
        print('          rerun with --red and a red object in view to decide)')
    print('default pattern matches' if pat == DEFAULT else f'differs from the default {DEFAULT}')


if __name__ == '__main__':
    main()
