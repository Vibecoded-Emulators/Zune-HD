#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Build Zune HD.app into zunehd/dist.  The app runs the emulator, firmware, disk
# and tools of this project folder, so rebuild it if the folder moves.
# usage: build.sh [output folder]
set -eu
cd -- "$(dirname -- "$0")"
here=$(pwd -P)
root=$(dirname "$here")
out=${1:-$root/dist}
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT

# The newest SDK that the installed Swift can read
if [ -z "${SDKROOT:-}" ]; then
    for sdk in /Library/Developer/CommandLineTools/SDKs/MacOSX14.*.sdk; do SDKROOT=$sdk; done
    [ -d "${SDKROOT:-}" ] || SDKROOT=$(xcrun --show-sdk-path)
fi
overlay=
duplicate=/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap
if [ -f "$duplicate" ] && [ -f "${duplicate%/*}/bridging.modulemap" ]; then
    : > "$build/empty.modulemap"
    printf '{"version":0,"case-sensitive":"false","roots":[{"type":"file","name":"%s","external-contents":"%s"}]}\n' \
        "$duplicate" "$build/empty.modulemap" > "$build/overlay.yaml"
    overlay="-vfsoverlay $build/overlay.yaml -Xcc -ivfsoverlay -Xcc $build/overlay.yaml"
fi
# shellcheck disable=SC2086
compile() { swiftc -O -sdk "$SDKROOT" -target arm64-apple-macos14.4 $overlay "$@"; }

compile -module-name ZuneHD Sources/*.swift -o "$build/ZuneHD"
compile make-icon.swift -o "$build/make-icon"
"$build/make-icon" "$build/icon.iconset"
iconutil -c icns "$build/icon.iconset" -o "$build/icon.icns"

app="$build/Zune HD.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$out"
cp "$build/ZuneHD" "$app/Contents/MacOS/ZuneHD"
cp "$build/icon.icns" "$app/Contents/Resources/icon.icns"
cp Resources/Info.plist "$app/Contents/Info.plist"
plutil -replace ZuneRoot -string "$root" "$app/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$app"
rm -rf "$out/Zune HD.app"
mv "$app" "$out/Zune HD.app"
echo "Built $out/Zune HD.app"
