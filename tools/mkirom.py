#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""mkirom.py <nk.raw> <out irom.bin>

Make a stand-in for the Tegra AP16 boot ROM (1 MiB at PA 0xFFF00000).
On silicon, NvRm finds the chip's relocation table (module addresses and
interrupt routing) through a pointer at PA 0xFFFF0040 in the boot ROM.
We have no boot ROM, but NvRm also carries the AP16 table for emulation
builds; this copies it into the image and points 0xFFFF0040 at it.
No boot ROM code is included.
"""
import struct, sys

IROM = 0xFFF00000
TABLE_PA = 0xFFFF1000

d = open(sys.argv[1], 'rb').read()
base = struct.unpack_from('<I', d, 0x44)[0] - struct.unpack_from('<I', d, 0x48)[0]

def word(va):
    return struct.unpack_from('<I', d, va - base)[0]

def find_ap16_table():
    """Follow NvRm's table getter: 'cmp r3,#0x16; bne; bl get' -> 'ldr r0,[pc]' -> RAM VA,
    then map that RAM address back to its ROM copy section."""
    pat = bytes.fromhex('160053e3' '0100001a')
    o = d.find(pat)
    while o >= 0:
        bl = struct.unpack_from('<I', d, o + 8)[0]
        if bl >> 24 == 0xEB:
            off = bl & 0xFFFFFF
            if off & 0x800000: off -= 1 << 24
            getter = base + o + 8 + 8 + off * 4
            ldr = word(getter)
            if ldr & 0xFFFFF000 == 0xE59F0000:
                ram = word(getter + 8 + (ldr & 0xFFF))
                romhdr = word(base + 0x44)
                ncopy, copyoff = struct.unpack_from('<2I', d, romhdr - base + 32)
                for i in range(ncopy):
                    src, dst, clen, _ = struct.unpack_from('<4I', d, copyoff - base + 16 * i)
                    if dst <= ram < dst + clen:
                        return src + ram - dst
        o = d.find(pat, o + 4)
    raise SystemExit('AP16 relocation table not found')

def table_bytes(va):
    """Version word, (id, base, size) module triples to 0, interrupt words to 0."""
    assert word(va) == 1, 'unexpected relocation table version'
    p = va + 4
    while word(p): p += 12
    p += 4
    while word(p): p += 4
    p += 4
    return d[va - base:p - base]

va = find_ap16_table()
t = table_bytes(va)
img = bytearray(0x100000)
struct.pack_into('<I', img, 0xFFFF0040 - IROM, TABLE_PA)
img[TABLE_PA - IROM:TABLE_PA - IROM + len(t)] = t
open(sys.argv[2], 'wb').write(img)
print(f'AP16 relocation table from {va:#x}, {len(t)} bytes, at PA {TABLE_PA:#x}')
