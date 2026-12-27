#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Fetch QEMU (the submodule qemu/src), apply the Zune patches to it and build it.
# Result: qemu/src/build/qemu-system-arm
# Needs: brew install ninja meson pkgconf glib pixman libslirp
set -eu
cd -- "$(dirname -- "$0")"
[ -f src/configure ] || git submodule update --init --depth 1 src

patches=$(cat patches/*.patch | shasum -a 256 | cut -d' ' -f1)
if [ ! -f src/.zune-patches ]; then
    if [ -n "$(git -C src status --porcelain)" ]; then
        echo "qemu/src has changes of its own; the patches need a clean one." >&2
        exit 1
    fi
    cat patches/*.patch | git -C src apply --whitespace=nowarn
    echo "$patches" > src/.zune-patches
elif [ "$(cat src/.zune-patches)" != "$patches" ]; then
    echo "qemu/src has older patches.  To go back to a clean QEMU, losing any changes in it, run" >&2
    echo "  git -C qemu/src reset --hard && git -C qemu/src clean -fd" >&2
    echo "and then this again." >&2
    exit 1
fi

mkdir -p src/build
cd src/build
[ -f build.ninja ] || ../configure --target-list=arm-softmmu --disable-docs \
    --disable-werror --enable-cocoa --enable-slirp
ninja qemu-system-arm
