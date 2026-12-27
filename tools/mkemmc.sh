#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# mkemmc.sh <out.img> [size GiB] [OS partition MiB] [nk.raw ext.raw]
#
# Make a sparse raw eMMC image for the Zune HD emulator: an MBR with two
# exFAT partitions (type 0x07, which the registry maps to MSIFS -> exFAT),
# both in 2048-byte sectors: libnvemmc.dll reports 2 KiB sectors, and reads
# the card in 512-byte blocks at 4x the sector number.  The storage manager
# mounts them, in order, as \Flash (the OS partition) and \Flash2 (the data
# partition), the names in HKLM\Software\Microsoft\Zune\Directories.
#
# Each partition is formatted with macOS's newfs_exfat as a separate sparse
# image attached (not mounted) with hdiutil, and its non-zero blocks are
# copied into place.
#
# Given the flat NK and EXT images (tools/b000ff.py), a first, hidden ZBINFS
# partition (type 0x21) holds them the way ZBoot writes it: the regions of
# NK's XIP chain summary ("chain information": the chain region, NK, EXT)
# back to back from offset 0, each padded to its dwMaxLength, the chain
# region holding chain.bin (a count and an XIPCHAIN_ENTRY per image).
# zbinfs.dll serves the EXT modules (zuncab.exe, the UI) from it.  The raw
# partitions used by zpartstream.dll are left out.
set -e
OUT=$1; GIB=${2:-16}; OSMIB=${3:-512}; NK=$4; EXT=$5
[ -n "$OUT" ] || { echo "usage: $0 <out.img> [size GiB] [OS partition MiB] [nk.raw ext.raw]" >&2; exit 1; }
[ -e "$OUT" ] && { echo "$OUT exists" >&2; exit 1; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

python3 -I - "$OUT" "$GIB" "$OSMIB" "$TMP" $NK $EXT <<'PY'
import struct, sys
out, gib, osmib, tmp = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
imgs = [open(f, 'rb').read() for f in sys.argv[5:7]]
SS = 2048
total = gib * 2**30 // SS
align = 4 * 2**20 // SS
parts = []                                      # (type, start, sectors)
zbinfs = None
if imgs:
    nk = imgs[0]
    va = lambda d: struct.unpack_from('<I', d, 0x44)[0] - struct.unpack_from('<I', d, 0x48)[0]
    rd = lambda d, a, n=4: d[a - va(d):a - va(d) + n]
    u32 = lambda d, a: struct.unpack('<I', rd(d, a))[0]
    toc = struct.unpack_from('<I', nk, 0x44)[0]
    ext, summ = u32(nk, toc + 0x48), None
    while ext:
        if rd(nk, ext, 24).split(b'\0')[0] == b'chain information':
            summ = [struct.unpack('<IIHHI', rd(nk, u32(nk, ext + 28) + 16 * i, 16))
                    for i in range(u32(nk, ext + 32) // 16)]
            break
        ext = u32(nk, ext + 40)
    assert summ, 'no chain information in NK'
    byaddr = {va(d): d for d in imgs}
    chain = bytearray(struct.pack('<I', len(imgs)))
    for addr, maxlen, order, flags, _ in summ:
        d = byaddr.get(addr)
        if d is None:
            continue
        t = struct.unpack_from('<I', d, 0x44)[0]
        e = bytearray(660)
        struct.pack_into('<IIIHHI', e, 0, addr, u32(d, t + 12) - u32(d, t + 8), maxlen, order, flags, 0)
        e[20:52] = (b'nk.bin' if d is nk else b'ext.bin').ljust(32, b'\0')
        chain += e
    zb = bytearray()
    for addr, maxlen, order, flags, _ in summ:
        d = byaddr.get(addr, bytes(chain))
        assert len(d) <= maxlen
        zb += d + bytes(maxlen - len(d))
    zbinfs = bytes(zb)
    n = (len(zb) + SS - 1) // SS
    parts.append((0x21, align, (n + align - 1) // align * align))
s0 = parts[-1][1] + parts[-1][2] if parts else align
parts.append((0x07, s0, osmib * 2**20 // SS))
s1 = s0 + parts[-1][2]
parts.append((0x07, s1, (total - s1) // align * align))
def chs(lba):
    c, r = divmod(lba, 255 * 63)
    if c > 1023: return b'\xfe\xff\xff'
    h, s = divmod(r, 63)
    return bytes([h, ((c >> 2) & 0xC0) | (s + 1), c & 0xFF])
mbr = bytearray(512)
struct.pack_into('<I', mbr, 0x1B8, 0x5A554E45)  # disk signature
fat = 0
for i, (typ, start, n) in enumerate(parts):
    e = 0x1BE + 16 * i
    mbr[e + 1:e + 4] = chs(start)
    mbr[e + 4] = typ
    mbr[e + 5:e + 8] = chs(start + n - 1)
    struct.pack_into('<II', mbr, e + 8, start, n)
    if typ == 0x07:
        fat += 1
        with open(f'{tmp}/p{fat}', 'wb') as f:
            f.truncate(n * SS)
        open(f'{tmp}/p{fat}.off', 'w').write(str(start * SS))
mbr[510:512] = b'\x55\xaa'
with open(out, 'wb') as f:
    f.write(mbr)
    f.truncate(total * SS)
    if zbinfs:
        f.seek(parts[0][1] * SS)
        f.write(zbinfs)
PY

for i in 1 2; do
  if [ $i = 1 ]; then L=ZUNEOS; else L=ZUNEDATA; fi
  DEV=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$TMP/p$i" | awk 'NR==1{print $1}')
  case "$DEV" in /dev/disk[0-9]*) ;; *) echo "attach failed: $DEV" >&2; exit 1;; esac
  if ! newfs_exfat -S 2048 -v $L "$DEV" >/dev/null; then hdiutil detach "$DEV"; exit 1; fi
  hdiutil detach "$DEV" >/dev/null
  python3 -I - "$TMP/p$i" "$OUT" "$(cat "$TMP/p$i.off")" <<'PY'
import os, sys
src, dst, off = sys.argv[1], sys.argv[2], int(sys.argv[3])
with open(src, 'rb') as f, open(dst, 'r+b') as g:
    n, pos = os.fstat(f.fileno()).st_size, 0
    while pos < n:
        try:
            pos = os.lseek(f.fileno(), pos, os.SEEK_DATA)
        except OSError:
            break
        end = os.lseek(f.fileno(), pos, os.SEEK_HOLE)
        while pos < end:
            f.seek(pos); b = f.read(min(1 << 20, end - pos))
            if b.count(0) != len(b):
                g.seek(off + pos); g.write(b)
            pos += len(b)
PY
done
