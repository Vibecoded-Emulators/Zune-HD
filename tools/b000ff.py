#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Turn a Windows CE B000FF image (nk.bin) into a flat RAM image.

usage: b000ff.py nk.bin [out.raw]
Prints the records, ROMHDR summary and the entry point.  The flat image
starts at the image's own start address (virtual, cached).
"""
import struct, sys

def records(data):
    assert data[:7] == b"B000FF\n", "not a B000FF image"
    start, length = struct.unpack_from("<II", data, 7)
    pos, out = 15, []
    while pos < len(data):
        addr, size, csum = struct.unpack_from("<III", data, pos)
        pos += 12
        if addr == 0 and csum == 0:
            return start, length, size, out   # size holds the entry point
        chunk = data[pos:pos + size]
        assert (sum(chunk) & 0xFFFFFFFF) == csum, f"bad checksum at {addr:#x}"
        out.append((addr, chunk))
        pos += size
    raise ValueError("no end record")

def main():
    data = open(sys.argv[1], "rb").read()
    start, length, entry, recs = records(data)
    print(f"start {start:#010x} length {length:#x} entry {entry:#010x} records {len(recs)}")
    image = bytearray(length)
    for addr, chunk in recs:
        off = addr - start
        if off < 0 or off + len(chunk) > length:
            print(f"  outside image: {addr:#010x} +{len(chunk):#x}")
            continue
        image[off:off + len(chunk)] = chunk
    # ROMHDR is pointed to by the "ECEC" signature at start+0x40
    if image[0x40:0x44] == b"ECEC":
        romhdr, roff = struct.unpack_from("<II", image, 0x44)
        start = romhdr - roff          # virtual base: pointer minus its image offset
        print(f"virtual base {start:#010x}")
        r = struct.unpack_from("<17I", image, romhdr - start)
        names = ["dllfirst", "dlllast", "physfirst", "physlast", "nummods",
                 "ulRAMStart", "ulRAMFree", "ulRAMEnd", "ulCopyEntries",
                 "ulCopyOffset", "ulProfileLen", "ulProfileOffset", "numfiles",
                 "ulKernelFlags", "ulFSRamPercent", "ulDrivglobStart", "ulDrivglobLen"]
        print(f"ROMHDR at {romhdr:#010x}")
        for n, v in zip(names, r):
            print(f"  {n:16} {v:#010x}")
        nummods = r[4]
        toc = romhdr - start + 84  # sizeof(ROMHDR) on CE5
        mods = []
        for i in range(nummods):
            e = struct.unpack_from("<IIIIIII", image, toc + i * 32)
            name_ptr = e[4]
            o = name_ptr - start
            name = image[o:image.index(0, o)].decode("latin1") if 0 <= o < length else "?"
            mods.append(name)
        print("modules:", ", ".join(mods))
    if len(sys.argv) > 2:
        open(sys.argv[2], "wb").write(image)
        print("wrote", sys.argv[2])

main()
