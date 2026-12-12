#!/usr/bin/env python3
"""Make the distribution's own ipu-bridge module recognise the Duet 5 cameras.

Usage: ipu-bridge-patch.py <stock ipu-bridge.ko[.xz|.zst|.gz]> <output .ko>

ipu-bridge only builds the camera graph for ACPI HIDs in its
ipu_supported_sensors[] table. Fedora patches ipu-bridge (it exports extra
symbols used by intel_cvs), so rebuilding it from kernel.org sources would not
match; instead two entries of sensors this machine does not have are reused
in the stock module:

  OVTI5675 (OV5675, 1 link frequency, 450 MHz)
      -> OVTI5678: the front camera is an OV5675 die and needs exactly this.
  XMCC0003 (Toshiba T4KA3, 1 link frequency, 321.468 MHz)
      -> GCTI5035 with 422.4 MHz: the GC5035 rear camera, whose PLL setting
         from the Windows driver (0xf8 = 0x58 at 19.2 MHz) gives 844.8 Mbps
         per lane.

The HID strings are renamed in place (same length). The link frequency is
changed only after following the ELF relocation of the entry's .hid pointer
to the donor string, so the u64 that is changed is provably that entry's
link_freqs[0]. The module signature, which the change invalidates, is
removed; DKMS signs the result with its MOK key.
"""
import re
import struct
import subprocess
import sys

MAGIC = b"~Module signature appended~\n"

# (donor HID, new HID, expected donor link freq, new link freq or None)
EDITS = [
    ("OVTI5675", "OVTI5678", 450000000, None),
    ("XMCC0003", "GCTI5035", 321468000, 422400000),
]

# struct ipu_sensor_config { const char *hid; const u16 *pci_ids;
#                            const u32 flags; const u8 nr_link_freqs;
#                            const u64 link_freqs[]; }
OFF_NR = 8 + 8 + 4
OFF_FREQS = 24


def read_module(path):
    if path.endswith(".xz"):
        cmd = ["xz", "-dc", path]
    elif path.endswith(".zst"):
        cmd = ["zstd", "-qdc", path]
    elif path.endswith(".gz"):
        cmd = ["gzip", "-dc", path]
    else:
        with open(path, "rb") as f:
            return f.read()
    return subprocess.run(cmd, check=True, stdout=subprocess.PIPE).stdout


def strip_signature(data):
    if not data.endswith(MAGIC):
        return data
    # struct module_signature: algo, hash, id_type, signer_len, key_id_len,
    # pad[3], __be32 sig_len -- 12 bytes, right before the magic string.
    sig = data[-len(MAGIC) - 12:-len(MAGIC)]
    signer_len, key_id_len = sig[3], sig[4]
    (sig_len,) = struct.unpack(">I", sig[8:12])
    total = len(MAGIC) + 12 + sig_len + signer_len + key_id_len
    if total > len(data) or not data[:4] == b"\x7fELF":
        sys.exit("unexpected module signature layout")
    return data[:-total]


class Elf:
    def __init__(self, data):
        if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
            sys.exit("not a 64-bit little-endian ELF module")
        self.d = data
        shoff, = struct.unpack_from("<Q", data, 0x28)
        shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x3a)
        self.sh = []
        for i in range(shnum):
            name, typ, flags, addr, off, size, link, info, align, entsize = \
                struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize)
            self.sh.append(dict(name=name, type=typ, off=off, size=size,
                                link=link, info=info, entsize=entsize))
        strtab = self.sh[shstrndx]
        for s in self.sh:
            end = data.index(b"\0", strtab["off"] + s["name"])
            s["n"] = data[strtab["off"] + s["name"]:end].decode()

    def section(self, name):
        for i, s in enumerate(self.sh):
            if s["n"] == name:
                return i, s
        sys.exit(f"no {name} section")

    def symbol(self, symtab, index):
        off = symtab["off"] + index * 24
        _, _, _, shndx, value, _ = struct.unpack_from("<IBBHQQ", self.d, off)
        return shndx, value

    def table_entries(self):
        """Yield (file offset of the struct, HID string) for .rodata entries
        whose first field is relocated to a string."""
        ro_idx, ro = self.section(".rodata")
        _, rela = self.section(".rela.rodata")
        symtab = self.sh[rela["link"]]
        for i in range(rela["size"] // 24):
            r_off, r_info, r_add = struct.unpack_from("<QQq", self.d, rela["off"] + 24 * i)
            shndx, value = self.symbol(symtab, r_info >> 32)
            if shndx == 0 or shndx >= len(self.sh):
                continue
            tgt = self.sh[shndx]
            p = tgt["off"] + value + r_add
            if not (tgt["off"] <= p < tgt["off"] + tgt["size"]):
                continue
            end = self.d.find(b"\0", p, p + 16)
            if end < 0:
                continue
            s = self.d[p:end]
            if re.fullmatch(rb"[A-Z0-9]{7,8}", s):
                yield ro["off"] + r_off, s.decode(), p


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    data = bytearray(strip_signature(read_module(sys.argv[1])))
    elf = Elf(bytes(data))
    entries = list(elf.table_entries())
    hids = {hid for _, hid, _ in entries}

    for donor, new, old_freq, new_freq in EDITS:
        if new in hids:
            print(f"ipu-bridge already knows {new}, entry left unmodified")
            continue
        found = [(o, p) for o, hid, p in entries if hid == donor]
        if len(found) != 1:
            sys.exit(f"expected exactly one {donor} entry in ipu-bridge, found {len(found)}")
        struct_off, str_off = found[0]
        nr = data[struct_off + OFF_NR]
        freq, = struct.unpack_from("<Q", data, struct_off + OFF_FREQS)
        if nr != 1 or freq != old_freq:
            sys.exit(f"{donor} entry is not as expected ({nr} link freqs, first {freq})")
        if len(donor) != len(new):
            sys.exit("internal error: HID lengths differ")
        data[str_off:str_off + len(new)] = new.encode()
        msg = f"ipu-bridge: {donor} entry renamed to {new}"
        if new_freq:
            struct.pack_into("<Q", data, struct_off + OFF_FREQS, new_freq)
            msg += f", link frequency {old_freq} -> {new_freq}"
        print(msg)

    with open(sys.argv[2], "wb") as f:
        f.write(data)


if __name__ == "__main__":
    main()
