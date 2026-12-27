# SPDX-License-Identifier: GPL-2.0-only
"""zconfig.dat, the Zune HD's settings store (zconfig_serv.dll, \\Flash\\zconfig.dat).

  0x00 'ZMDB', 1, bytes in use (whole 4 KiB pages), 0x20, blocks, block bytes
  0x20 'ZSim', u16 2, u16, CRC of the pages in use (computed with this field -1)
  0x2C 'ZArr', u16 0, u16 8 (entry size), items, growth, offset of the table
  0x40 heap: u32 size (bit 31 = free) before each block, blocks 4-byte aligned
The table holds {u32 item id, u32 offset of its value}, sorted by the id
rotated right 24 bits.  The CRC is CRC-32 without the final inversion.
"""
import struct, zlib

SIZE, PAGE, GROW = 0x40000, 0x1000, 100
NOT_SET_UP = 0x17               # missing or non-zero: never set up with a PC
HOME_PAGE = 0x868               # the start page last seen: 1 pins and history, 2 the menu


class ConfigError(Exception): pass


def u32(d, o): return struct.unpack_from('<I', d, o)[0]


def crc(d):
    e = bytearray(d[:u32(d, 8)]); struct.pack_into('<I', e, 0x28, 0xffffffff)
    return zlib.crc32(e) ^ 0xffffffff


def empty():
    d = bytearray(SIZE); n = GROW * 8
    struct.pack_into('<4s5I', d, 0, b'ZMDB', 1, PAGE, 0x20, 1, n + 4)
    struct.pack_into('<4sHHI', d, 0x20, b'ZSim', 2, 0, 0)
    struct.pack_into('<4sHHIII', d, 0x2c, b'ZArr', 0, 8, 0, GROW, 0x44)
    struct.pack_into('<I', d, 0x40, n)
    struct.pack_into('<I', d, 0x44 + n, 0x80000000 | PAGE - (0x48 + n))
    struct.pack_into('<I', d, 0x28, crc(d))
    return d


def check(d):
    if len(d) != SIZE or d[:4] != b'ZMDB' or d[0x20:0x24] != b'ZSim' or d[0x2c:0x30] != b'ZArr' \
       or not PAGE <= u32(d, 8) <= SIZE or crc(d) != u32(d, 0x28):
        raise ConfigError("the Zune's settings file is damaged or was being written; start the Zune once and try again")


def table(d):
    n, o = u32(d, 0x34), u32(d, 0x3c)
    return [struct.unpack_from('<II', d, o + 8 * i) for i in range(n)]


def get(d, item):
    for i, o in table(d):
        if i == item: return bytes(d[o:o + (u32(d, o - 4) & 0xffffff)])
    return None


def put(d, item, value):
    """Store a value; a new one goes in the first free block, as the firmware does."""
    old = get(d, item)
    if old is not None:
        if len(old) != len(value): raise ConfigError(f'setting {item:#x} has an unexpected size')
        o = dict(table(d))[item]; d[o:o + len(value)] = value
    else:
        t = table(d); need = (len(value) + 3) & ~3; o = 0x40; end = u32(d, 8)
        if len(t) >= u32(d, 0x38): raise ConfigError("the Zune's settings table is full")
        while o < end:
            h = u32(d, o); size = (h & 0xffffff) + 3 & ~3
            if h >> 31 and size >= need + 8: break
            o += 4 + size
        else: raise ConfigError("the Zune's settings file is full")
        struct.pack_into('<I', d, o, len(value)); d[o + 4:o + 4 + len(value)] = value
        struct.pack_into('<I', d, o + 4 + need, 0x80000000 | size - need - 4)
        struct.pack_into('<II', d, 0x10, u32(d, 0x10) + 1, u32(d, 0x14) + need + 4)
        t = sorted(t + [(item, o + 4)], key=lambda e: (e[0] >> 24 | e[0] << 8) & 0xffffffff)
        for i, e in enumerate(t): struct.pack_into('<II', d, u32(d, 0x3c) + 8 * i, *e)
        struct.pack_into('<I', d, 0x34, len(t))
    struct.pack_into('<I', d, 0x28, crc(d))
