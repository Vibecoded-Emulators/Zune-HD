# Zune HD emulator

A Mac app that emulates the Zune HD, Microsoft's 2009 touchscreen media player.
It runs the original Zune software, and you can add your own music, photos and
videos by dropping them on the window.

The emulation is done by [QEMU](https://www.qemu.org), with the Zune HD's
hardware added to it.

<p>
  <img src="docs/zune-menu.png" width="160" alt="The main menu, with quickplay beside it">
  <img src="docs/zune-quickplay.png" width="160" alt="Quickplay: the album that is playing, and pinned albums">
  <img src="docs/zune-playing.png" width="160" alt="A song playing, with its album cover">
  <img src="docs/zune-albums.png" width="160" alt="The list of albums">
</p>

Add, remove and organise what is on the Zune in the media manager:

<p>
  <img src="docs/library-albums.png" width="480" alt="The media manager, showing albums with their covers">
</p>

Note: After adding media using the media manager, the Zune is restarted to pick
up library changes.

<details>
<summary>More screenshots</summary>

**Music and radio**

<p>
  <img src="docs/zune-artists.png" width="160" alt="The list of artists">
  <img src="docs/zune-controls.png" width="160" alt="The volume and playback controls">
  <img src="docs/zune-hold.png" width="160" alt="The menu for an album, with Pin to Quickplay">
  <img src="docs/zune-history.png" width="160" alt="Pins and history in quickplay">
</p>
<p>
  <img src="docs/zune-radio.png" width="160" alt="The radio, with the station's name and song">
</p>

**Pictures, videos and the web**

<p>
  <img src="docs/zune-pictures.png" width="160" alt="The folders of pictures">
  <img src="docs/zune-picture.png" width="160" alt="One picture">
  <img src="docs/zune-browser.png" width="160" alt="Typing an address in the web browser">
</p>
<p>
  <img src="docs/zune-video.png" width="320" alt="A video, with the Zune turned sideways">
</p>

**Media manager**

<p>
  <img src="docs/library-songs.png" width="400" alt="The media manager, showing the list of songs">
  <img src="docs/library-photos.png" width="400" alt="The media manager, showing photos">
</p>
<p>
  <img src="docs/library-radio.png" width="400" alt="The media manager, showing radio stations">
</p>
<p>
  <img src="docs/zune-updating.png" width="160" alt="The Zune window while the library is being changed">
</p>

</details>

The songs, covers, photos and video in these pictures are made up; the radio
stations are real.

Not made or endorsed by Microsoft. No Microsoft software is included.

## Setting up

Needs an Apple silicon Mac with macOS 14.4 or later, Homebrew and Apple's
command line tools (`xcode-select --install`).

1. `brew install ninja meson pkgconf glib pixman libslirp`
2. `qemu/build.sh` fetches QEMU 11.2.0 (the submodule `qemu/src`), applies
   `qemu/patches` to it and builds it.
3. Get version 4.5 of the Zune HD firmware, `PavoBaseline.cab`. Microsoft
   offered it at `http://resources.zune.net/PavoBaseline.cab`, but that server
   is gone, so you need your own copy. The right file has 28,384,856 bytes and
   the SHA-256
   `f674a79af0db514aa934e4a630ee385f0445f9fab33bfe632da328fe55fd1702`.
4. `tools/setup.sh PavoBaseline.cab` checks and unpacks it into `firmware/`,
   and makes an empty 16 GB disk, `disk/emmc-zb.img`. The disk takes up only
   as much room as what is on it.
5. `app/build.sh` builds `dist/Zune HD.app`.

If you move this folder, run `app/build.sh` again, or the app won't find the
emulator and the Zune's disk.
Git ignores `firmware/` and `disk/`: they hold Microsoft's software and your own
media, so don't share them.

## Using it

| On the Mac | On the Zune |
| --- | --- |
| Click, drag, scroll | Touch |
| Pinch on the trackpad | Pinch to zoom |
| H, Esc or F1 | Home button |
| Space, M or F2 | Media button: volume and playback |
| P or F4 | Power button: sleep, or hold it and swipe down to switch off |
| View > Turn Left, Turn Right | Hold it sideways, for videos and web pages |

- To wake it, swipe up on the lock screen.
- **Internet:** Settings > Wireless > Networks > QEMU, once. The Zune's browser
  knows no modern encryption, so the app fetches the pages for it, checks their
  certificates and hands them over in a form it can show. The app sees
  everything you type into a page: don't use it for passwords.
- **Radio:** in the media manager, open Radio and type a city or ZIP code, or use
  your location. The FM stations there that also broadcast on the internet appear
  on the Zune's dial at their own frequencies. Flick the dial to go to the next
  one. You can also add a station by the address of its MP3 or AAC stream.
- The battery shows the Mac's own charge, and charges while the Mac does. Then the
  icon changes between a bolt and the charge.

### What the radio sends

The location is rounded to a tenth of a degree (about 10 km). In the U.S. it goes
to the [FCC's list of FM stations](https://www.fcc.gov/media/radio/fm-query),
elsewhere to [Radio Browser](https://www.radio-browser.info), a free directory of
streams. Apple looks up places you type. In the U.S. the stream addresses come from
iHeartRadio's and Radio Browser's nationwide lists, and from the hosts Triton and
Audacy, which are asked for the nearby stations by their call letters. This happens
only when you search. While you listen, the station sees your internet address, as with
any web radio.

## What is where

- `qemu/`: QEMU, as a submodule, with the script and patches for the emulator
- `app/`: the Mac app
- `tools/setup.sh`: makes everything that comes from the firmware, with
  `b000ff.py` (unpacks it), `mkirom.py` (stands in for the chip's boot ROM) and
  `mkemmc.sh` (makes the disk)
- `tools/media/zunemedia.py`: adding and removing media, also without the app
- `docs/`: the pictures above

## Emulator limitations

PC sync, the marketplace, Zune Social and copy-protected media. Sites that need
scripts don't work in the browser. The radio leaves out
stations without a matching MP3 or AAC stream, and there are no HD Radio channels.
Outside the U.S. it finds few stations. The Zune saves its
play history only when it is switched off properly, which the app does when you
quit it.

## Licence

GPL version 2 only, see `LICENSE`. Files changed or added by the patches have
their own licences, given at their top. `zunehd-h264-tables.h` and
`zunehd-huffman.h` contain tables from FFmpeg, under the LGPL 2.1 or later.

Much of this code was written with an AI assistant. QEMU has its own rules about
such code; read them before sending any of it there.
