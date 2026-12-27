#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Get everything ready that is made from Microsoft's firmware.
#
# usage: tools/setup.sh PavoBaseline.cab
#
# Unpacks version 4.5 of the Zune HD firmware into firmware/ and makes an empty
# disk, disk/emmc-zb.img.  A disk that is already there is left as it is.
set -eu
[ $# = 1 ] && [ -f "$1" ] || { echo "usage: $0 PavoBaseline.cab" >&2; exit 1; }
cab=$(cd -- "$(dirname -- "$1")" && pwd -P)/$(basename -- "$1")
cd -- "$(dirname -- "$0")/.."

sum=f674a79af0db514aa934e4a630ee385f0445f9fab33bfe632da328fe55fd1702
[ "$(shasum -a 256 < "$cab" | cut -d' ' -f1)" = $sum ] ||
    { echo "$1 is not version 4.5 of the Zune HD firmware (its SHA-256 should be $sum)." >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p firmware/v4.5 disk
bsdtar -xf "$cab" -C "$work"
for name in NK EXT; do
    file=$(find "$work" -iname "$name.bin")
    python3 -I tools/b000ff.py "$file" "$work/$name.raw" > /dev/null
    cp "$file" "firmware/v4.5/$name.bin"
done
python3 -I tools/mkirom.py "$work/NK.raw" firmware/irom.bin > /dev/null

if [ ! -e disk/emmc-zb.img ]; then
    tools/mkemmc.sh "$work/disk.img" 16 512 "$work/NK.raw" "$work/EXT.raw"
    # Without this the Zune wants to be synced with a PC before it does anything
    tools/media/zunemedia.py "$work/disk.img" setup > /dev/null
    cp -c "$work/disk.img" disk/emmc-zb.img 2>/dev/null || mv "$work/disk.img" disk/emmc-zb.img
fi
echo "The firmware and the disk are ready."
