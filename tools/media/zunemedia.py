#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Put music, videos and pictures on an emulated Zune HD, list them, remove them.

  zunemedia.py IMAGE list
  zunemedia.py IMAGE add FILE|FOLDER...
  zunemedia.py IMAGE remove HANDLE...
  zunemedia.py IMAGE playlist new|HANDLE NAME [SONG...]
  zunemedia.py IMAGE setup

IMAGE is the eMMC image made by mkemmc.sh.  Files are converted as needed,
copied to the data partition, and entered in the Zune's own database
(zunedb.py).  The Zune reads that database only when it starts, and writes it
back from memory, so it has to be off while anything is changed; the app sees
to that by itself.  Results are JSON on stdout, progress is text on stderr.

With --json before IMAGE, for the app: one JSON event per line on stdout.  "list"
gives a "list" event and an "art" event for each picture that is not named
after it; "add" gives "progress", "failed", then "ready" and waits for a line
on stdin, for which the Zune must be off, then "copying" and "done"; "remove"
gives "removed"; "playlist" makes a playlist or changes its name and songs, and
gives "playlist"; "tidy", for use before the Zune starts, drops pins and history
of deleted media, opens the menu if the start page would be blank, and gives
"tidy".  Entries are handles in decimal: 123 a song, p123 a picture,
v123 a video, l123 a playlist, and an album's own handle for its cover.  SIGTERM stops the tool
where that is safe.  "setup" marks the Zune as set up with a PC,
which a first sync does; until then it locks Wi-Fi, the browser, some settings
and the video controls.  Use it with the emulator closed.  Needs macOS (exFAT driver, AVFoundation).
"""
import base64, contextlib, json, os, plistlib, re, shutil, signal, struct, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from zunedb import *
import zconfig

AUDIO = {'.mp3', '.m4a', '.m4b', '.aac', '.wma', '.wav', '.aif', '.aiff', '.aifc', '.flac', '.caf', '.alac'}
VIDEOS = {'.mp4', '.m4v', '.mov', '.wmv', '.3gp', '.mpg', '.mpeg'}
PICTURES = {'.jpg', '.jpeg', '.png', '.heic', '.heif', '.gif', '.bmp', '.tif', '.tiff', '.webp', '.jp2', '.dng'}
MP3, WMA, M4A, M4V, MP4, WMV = 0x3009, 0xb901, 0xb215, 0xb216, 0xb982, 0xb981
THUMB, TINY = 160, 64           # pixels; the UI scales, the sizes are a guess
PICTURE_MAX = 1600
KINDS = {TRACK: 'music', VIDEO: 'video', PICTURE: 'picture'}


class Failed(Exception):
    pass


JSON = False                    # events for the app, instead of text and one result


def say(*a):
    if not JSON: print(*a, file=sys.stderr, flush=True)


def emit(event, **more):
    if JSON: print(json.dumps({'event': event, **more}), flush=True)


class Stopped(BaseException):
    pass


class Stop:
    """SIGTERM: at once, except while the Zune's disk is being changed."""
    asked = hold = False

    @classmethod
    def signal(cls, *_):
        cls.asked = True
        if not cls.hold: raise Stopped


def run(*cmd):
    r = subprocess.run(cmd, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    if r.returncode: raise Failed((r.stderr or r.stdout).strip().split('\n')[-1] or f'{cmd[0]} failed')
    return r.stdout


def is_baseline(path):
    """Whether the H.264 track of an MP4 file is Baseline profile, all that the Zune HD decodes."""
    with open(path, 'rb') as f:
        def boxes(start, end):
            while start + 8 <= end:
                f.seek(start); size, kind = struct.unpack('>I4s', f.read(8)); head = 8
                if size == 1: size, head = struct.unpack('>Q', f.read(8))[0], 16
                elif size == 0: size = end - start
                if size < head: return
                yield kind, start + head, min(start + size, end)
                start += size
        def find(start, end):
            for kind, a, b in boxes(start, end):
                if kind in (b'moov', b'trak', b'mdia', b'minf', b'stbl'): yield from find(a, b)
                elif kind == b'stsd': yield from find(a + 8, b)
                elif kind == b'avc1': yield from find(a + 78, b)
                elif kind == b'avcC':
                    f.seek(a); yield f.read(4)
        found = list(find(0, os.path.getsize(path)))
    return bool(found) and all(len(c) == 4 and c[1] == 66 for c in found)


def convert_video(src, out, on_part):
    p = subprocess.Popen(['avconvert', '-p', 'PresetAppleM4ViPod', '-s', src, '-o', out, '--replace', '--progress'],
                         stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    text = b''
    try:
        while True:
            b = os.read(p.stdout.fileno(), 4096)
            if not b: break
            text = (text + b)[-2000:]
            seen = re.findall(rb'([0-9.]+) ?%', text)
            if seen: on_part(min(float(seen[-1]) / 100, 1))
    finally:
        if p.poll() is None and Stop.asked: p.terminate()
        p.wait()
    if p.returncode: raise Failed('macOS could not convert it')


def helper(*args):
    src = os.path.join(HERE, 'mediahelper.m'); exe = os.path.join(HERE, 'mediahelper')
    if not os.path.exists(exe) or os.path.getmtime(exe) < os.path.getmtime(src):
        tmp = f'{exe}.{os.getpid()}'
        run('clang', '-O1', '-fobjc-arc', '-o', tmp, src, *sum((['-framework', f] for f in (
            'Foundation', 'AVFoundation', 'ImageIO', 'CoreGraphics', 'CoreMedia')), []))
        os.replace(tmp, exe)
    return run(exe, *map(str, args))


# ---- the data partition ----

OS, DATA = 1, 2


def partition(image, n):
    with open(image, 'rb') as f: mbr = f.read(512)
    if len(mbr) < 512 or mbr[510:] != b'\x55\xaa': raise Failed('not a Zune eMMC image')
    parts = [struct.unpack_from('<II', mbr, 0x1be + 16 * i + 8) for i in range(4)]
    start, count = parts[n]
    if not count: raise Failed('the image is missing a partition')
    return start * 4, count * 4                 # 2 KiB card sectors; hdiutil counts 512 bytes


@contextlib.contextmanager
def mounted(image, write=False, part=DATA):
    start, count = partition(image, part)
    args = ['hdiutil', 'attach', '-nomount', '-plist', '-imagekey', 'diskimage-class=CRawDiskImage', '-section', f'{start},{count}']
    if not write: args.append('-readonly')
    info = plistlib.loads(run(*args, image).encode())
    dev = min((e['dev-entry'] for e in info['system-entities']), key=len)
    mnt = tempfile.mkdtemp(prefix='zunehd-')
    try:
        # not plain "hdiutil attach": its file system check refuses the Zune's 2 KiB sectors
        run('/sbin/mount_exfat', '-o', 'nobrowse' + ('' if write else ',rdonly'), dev, mnt)
        yield mnt
    finally:
        for i in range(10):
            if subprocess.run(['hdiutil', 'detach', dev] + ['-force'] * (i > 6), capture_output=True).returncode == 0: break
            time.sleep(0.5)
        with contextlib.suppress(OSError): os.rmdir(mnt)


def load(mnt):
    p = os.path.join(mnt, 'zunedb.dat')
    if not os.path.exists(p): return ZuneDB.new()
    with open(p, 'rb') as f: data = f.read()
    if not crc_ok(data): raise Failed('the Zune was writing its database; try again')
    return ZuneDB(data)


def ready():
    """With the app: wait until it has switched the Zune off."""
    if not JSON: return
    emit('ready')
    if not sys.stdin.readline(): raise Failed('cancelled')


def store(mnt, db):
    data = db.pack(); p = os.path.join(mnt, 'zunedb.dat')
    with open(p + '.new', 'wb') as f:
        f.write(data); f.flush(); os.fsync(f.fileno())
    os.replace(p + '.new', p)


# ---- reading the user's files ----

def filetime(t):
    return int(t * 10000000) + 116444736000000000


def asf_info(path):
    """Duration and names of a WMA or WMV file, which macOS cannot read."""
    d = {}
    with open(path, 'rb') as f: h = f.read(1 << 20)
    if h[:4] != bytes.fromhex('3026b275'): raise Failed('not a Windows Media file')
    o = 30
    while o + 24 <= len(h):
        g, n = h[o:o + 4].hex(), int.from_bytes(h[o + 16:o + 24], 'little')
        if n < 24: break
        if g == 'a1dcab8c':
            d['duration'] = max(0, int.from_bytes(h[o + 64:o + 72], 'little') // 10000 - int.from_bytes(h[o + 80:o + 88], 'little'))
        elif g == '3326b275':
            ln = struct.unpack_from('<5H', h, o + 24); q = o + 34
            for k, l in zip(('title', 'artist'), ln):
                v = h[q:q + l].decode('utf-16le', 'replace').strip('\0 '); q += l
                if v: d[k] = v
        o += n
    return d


def prepare(path, tmp, n, on_part=lambda part: None):
    """Convert one file; returns what to enter in the database."""
    ext = os.path.splitext(path)[1].lower(); base = os.path.splitext(os.path.basename(path))[0]
    out = os.path.join(tmp, f'{n}'); st = os.stat(path)
    it = {'name': base, 'date': filetime(st.st_mtime), 'thumbs': None, 'source': path}
    if ext in PICTURES:
        helper('jpeg', path, out + '.jpg', PICTURE_MAX)
        it.update(kind=PICTURE, file=out + '.jpg', album=os.path.basename(os.path.dirname(os.path.abspath(path))) or 'Pictures', thumbs=out + '.jpg')
        return it
    if ext in ('.wma', '.wmv'):
        i = asf_info(path)
        it.update(kind=TRACK if ext == '.wma' else VIDEO, file=path, format=WMA if ext == '.wma' else WMV, info=i)
    else:
        i = json.loads(helper('info', path, out + '.art')); art = out + '.art' if i.get('art') else None
        if i.get('protected'): raise Failed('it is copy-protected')
        if ext in AUDIO or 'video' not in i:
            if 'audio' not in i: raise Failed('macOS cannot read it')
            if ext == '.mp3': it.update(file=path, format=MP3)
            elif ext in ('.m4a', '.m4b') and i['audio'] == 'aac': it.update(file=path, format=M4A)
            else:
                run('afconvert', '-f', 'm4af', '-d', 'aac', '-b', '192000', path, out + '.m4a')
                it.update(file=out + '.m4a', format=M4A)
            it.update(kind=TRACK, info=i, art=art)
        else:
            if i['video'] == 'avc1' and ext in ('.mp4', '.m4v') and i['width'] <= 720 and is_baseline(path): it.update(file=path, format=MP4 if ext == '.mp4' else M4V)
            else:
                say(f'Converting {os.path.basename(path)} (this can take a while)')
                convert_video(path, out + '.m4v', on_part)
                it.update(file=out + '.m4v', format=M4V)
            try: helper('frame', path, out + '.jpg'); it['thumbs'] = out + '.jpg'
            except Failed: pass
            it.update(kind=VIDEO, info=i)
    if it['info'].get('title'): it['name'] = it['info']['title']
    return it


# ---- commands ----

def put(mnt, rec, kind, src):
    p = os.path.join(mnt, rec.path(kind)); os.makedirs(os.path.dirname(p), exist_ok=True)
    shutil.copyfile(src, p)


def put_thumbs(mnt, rec, src, tmp):
    for kind, size in (('thumb', THUMB), ('tiny', TINY)):
        helper('thumb', src, os.path.join(tmp, kind), size, size); put(mnt, rec, kind, os.path.join(tmp, kind))


def enter(mnt, db, it, tmp):
    size = os.path.getsize(it['file']); name = it['name']; typ = it['kind']; i = it.get('info', {})
    if is_there(db, it): raise Failed('it is already on the Zune')
    if typ == TRACK:
        artist = db.find_or_add(ARTIST, i.get('artist') or UNKNOWN, folder=ROOT_FOLDER)
        owner = db.find_or_add(ARTIST, i['albumartist'], folder=ROOT_FOLDER) if i.get('albumartist') else artist
        genre = db.find_or_add(GENRE, i.get('genre') or UNKNOWN)
        title = i.get('album') or UNKNOWN
        album = next((a for a in db.all(ALBUM) if a.name == title and a.get()['artist'] == owner.handle), None)
        if not album:
            album = db.add(ALBUM, title, artist=owner.handle, genre=genre.handle, folder=ROOT_FOLDER, date=it['date'])
        if it.get('art') and not os.path.exists(os.path.join(mnt, album.path('art'))):
            helper('jpeg', it['art'], os.path.join(tmp, 'art.jpg'), 480)
            put(mnt, album, 'art', os.path.join(tmp, 'art.jpg')); put_thumbs(mnt, album, os.path.join(tmp, 'art.jpg'), tmp)
        if os.path.exists(os.path.join(mnt, album.path('art'))): album.set_prop(HAS_ART, (1).to_bytes(4, 'little'))
        rec = db.add(TRACK, name, album=album.handle, artist=artist.handle, genre=genre.handle, folder=ROOT_FOLDER,
                     duration=i.get('duration', 0), size=size, track=min(i.get('track', 0), 0xffff), format=it['format'])
    elif typ == VIDEO:
        series = db.add(SERIES, name, category=VIDEO_CATEGORY)     # the sync service makes one for each video
        rec = db.add(VIDEO, name, folder=ROOT_FOLDER, series=series.handle, duration=i.get('duration', 0), date=it['date'],
                     size=size, format=it['format'], category=VIDEO_CATEGORY)
    else:
        album = db.find_or_add(PICALBUM, it['album'], parent=ROOT_PICFOLDER, date=it['date'])
        rec = db.add(PICTURE, name, folder=ROOT_FOLDER, album=album.handle, picfolder=ROOT_PICFOLDER, size=size, date=it['date'])
        db.file_pictures()
    put(mnt, rec, 'content', it['file'])
    if it['thumbs']: put_thumbs(mnt, rec, it['thumbs'], tmp)
    return rec


def is_there(db, it):
    size = os.path.getsize(it['file'])
    return any(r.name == it['name'] and r.get()['size'] == size for r in db.all(it['kind']))


VIDEO_CATEGORY = 1              # "Other" in the UI; 2 is Movies, 4 TV, 5 Music


def cmd_add(image, paths):
    files = []
    for p in paths:
        if os.path.isdir(p):
            files += sorted(os.path.join(d, f) for d, _, fs in os.walk(p) for f in fs
                            if not f.startswith('.') and os.path.splitext(f)[1].lower() in AUDIO | VIDEOS | PICTURES)
        else: files.append(p)
    added, failed, exists = [], [], 0
    def fail(path, why):
        failed.append({'file': path, 'why': why}); emit('failed', name=os.path.basename(path), reason=why)
    with tempfile.TemporaryDirectory(prefix='zunehd-') as tmp:
        items = []; db = None
        if JSON and files:              # to spare the Zune a restart when there is nothing new
            with contextlib.suppress(Failed, DBError), mounted(image) as mnt: db = load(mnt)
        for n, p in enumerate(files):
            name = os.path.basename(p); part = lambda v: emit('progress', done=n, total=len(files), name=name, part=v)
            say(f'Preparing {n + 1} of {len(files)}: {name}'); part(0)
            try:
                if os.path.splitext(p)[1].lower() not in AUDIO | VIDEOS | PICTURES: raise Failed('the Zune cannot use this kind of file')
                it = prepare(p, tmp, n, part)
                if db and is_there(db, it): exists += 1
                else: items.append(it)
            except (Failed, OSError) as e: fail(p, str(e))
        if items:
            ready(); emit('copying')
            Stop.hold = True
            with mounted(image, True) as mnt:
                db = load(mnt); need = sum(os.path.getsize(i['file']) for i in items)
                if need + (64 << 20) > shutil.disk_usage(mnt).free: raise Failed('there is not enough space on the Zune')
                for it in items:
                    if Stop.asked: break
                    say(f'Copying {it["name"]}')
                    try: added.append(f'{enter(mnt, db, it, tmp).handle:08x}')
                    except Failed as e: fail(it['source'], str(e))
                if added: store(mnt, db)
    emit('done', added=len(added), exists=exists, failed=len(failed))
    return {'added': added, 'failed': failed}


def cmd_remove(image, handles):
    Stop.hold = True
    with mounted(image, True) as mnt:
        db = load(mnt); gone = []
        for h in handles:
            h = handle(h)
            if h >> 24 not in KINDS and h >> 24 != PLAYLIST: raise Failed('only music, videos, pictures and playlists can be removed')
            if h in db.records: gone += db.remove(h)
        db.forget()
        # the database first: a file without an entry is only wasted space
        if gone: store(mnt, db)
        for r in gone:
            for kind in ('content', 'art', 'thumb', 'tiny'):
                if kind == 'content' and r.type not in KINDS: continue
                with contextlib.suppress(FileNotFoundError): os.remove(os.path.join(mnt, r.path(kind)))
    for r in gone:
        if r.type in KINDS or r.type == PLAYLIST: emit('removed', entry=entry(r))
    if gone and not db.all(*HISTORY): show_menu(image)
    return {'removed': [f'{r.handle:08x}' for r in gone]}


def handle(text):
    return int(text.lstrip('pvl')) if JSON else int(text, 16)


def cmd_playlist(image, args):
    which, name, songs = args[0], ' '.join(args[1].split()), [handle(s) for s in args[2:]]
    if not name: raise Failed('the playlist needs a name')
    Stop.hold = True
    with mounted(image, True) as mnt:
        db = load(mnt); h = 0 if which == 'new' else handle(which)
        if h and (h not in db.records or h >> 24 != PLAYLIST): raise Failed('that playlist is not on the Zune any more')
        r = db.set_playlist(h, name, [s for s in songs if s in db.records and s >> 24 == TRACK])
        store(mnt, db)
    emit('playlist', id=r.handle, title=name)
    return {'playlist': f'{r.handle:08x}'}


def entry(r):
    return {PICTURE: 'p', VIDEO: 'v', PLAYLIST: 'l'}.get(r.type, '') + str(r.handle)


def as_bmp(data):
    """The Zune's 16-bit thumbnail as a plain 24-bit BMP."""
    w, h = struct.unpack_from('<ii', data, 18); off, = struct.unpack_from('<I', data, 10); h = abs(h); src = (w * 2 + 3) & ~3
    if data[:2] != b'BM' or data[28] != 16 or len(data) < off + src * h: return None
    pad = bytes(-w * 3 % 4); rows = []
    for y in range(h - 1, -1, -1):
        px = struct.unpack_from(f'<{w}H', data, off + y * src)
        rows.append(b''.join(map(as_bmp.colour, px)) + pad)
    body = b''.join(rows)
    return struct.pack('<2sIIIIiiHHIIiiII', b'BM', 54 + len(body), 0, 54, 40, w, h, 1, 24, 0, len(body), 2835, 2835, 0, 0) + body


class Colours(dict):
    def __missing__(self, v):
        self[v] = c = bytes(x << 3 | x >> 2 for x in (v >> 1 & 31, v >> 6 & 31, v >> 11))
        return c


as_bmp.colour = Colours().__getitem__


def list_events(mnt, db, known):
    named = lambda h: '' if h not in db.records or db.records[h].name == UNKNOWN else db.records[h].name
    songs, photos, videos = [], [], []
    for r in db.all(*KINDS):
        f = r.get(); d = {'id': r.handle, 'title': r.name, 'seconds': f.get('duration', 0) // 1000}
        if r.type == TRACK:
            songs.append({**d, 'artist': named(f['artist']), 'album': named(f['album']), 'genre': named(f['genre']),
                          'track': f['track'], 'path': '', 'album_id': f['album'] if named(f['album']) else 0})
        elif r.type == VIDEO: videos.append(d)
        else: photos.append({'id': r.handle, 'title': r.name, 'folder': named(f['album']), 'date': f'{f["date"]:020d}'})
    playlists = [{'id': r.handle, 'title': r.name, 'songs': [s for s in r.songs if s in db.records]} for r in db.all(PLAYLIST) if r.name != NOW_PLAYING]
    u = shutil.disk_usage(mnt)
    emit('list', songs=songs, photos=photos, videos=videos, playlists=playlists, free=u.free, total=u.total)
    for r in db.all(ALBUM, VIDEO, PICTURE):
        if entry(r) in known: continue
        with contextlib.suppress(OSError):
            with open(os.path.join(mnt, r.path('art' if r.type == ALBUM else 'thumb')), 'rb') as f: data = f.read()
            if r.type != ALBUM: data = as_bmp(data)
            if data: emit('art', entry=entry(r), jpeg=base64.b64encode(data).decode())


def cmd_list(image, known=()):
    with mounted(image) as mnt:
        db = load(mnt); u = shutil.disk_usage(mnt)
        if JSON: return list_events(mnt, db, set(known))
    def nm(h):
        n = db.records[h].name if h in db.records else ''
        return 'Unknown' if n == UNKNOWN else n
    items = []
    for r in db.all(*KINDS):
        f = r.get(); d = {'handle': f'{r.handle:08x}', 'kind': KINDS[r.type], 'name': r.name, 'size': f['size']}
        if r.type == TRACK: d.update(artist=nm(f['artist']), album=nm(f['album']), genre=nm(f['genre']), track=f['track'])
        if r.type == PICTURE: d['album'] = nm(f['album'])
        if 'duration' in f: d['duration'] = f['duration']
        items.append(d)
    return {'items': items, 'free': u.free, 'total': u.total}


def read_settings(mnt):
    p = os.path.join(mnt, 'zconfig.dat')
    if not os.path.exists(p): return None
    with open(p, 'rb') as f: d = bytearray(f.read())
    zconfig.check(d)
    return d


def write_settings(mnt, d):
    p = os.path.join(mnt, 'zconfig.dat')
    with open(p + '.new', 'wb') as f:
        f.write(d); f.flush(); os.fsync(f.fileno())
    os.replace(p + '.new', p)


def show_menu(image):
    """Start with the menu: the page of pins and history is blank without any, and Home does not leave it."""
    with contextlib.suppress(zconfig.ConfigError):
        with mounted(image, False, OS) as mnt: d = read_settings(mnt)
        if not d or zconfig.get(d, zconfig.HOME_PAGE) != struct.pack('<I', 1): return False
        with mounted(image, True, OS) as mnt:
            zconfig.put(d, zconfig.HOME_PAGE, struct.pack('<I', 2)); write_settings(mnt, d)
        return True


def cmd_tidy(image):
    """Before the Zune starts: see that its start page has something to show, and pictures are in folders."""
    with mounted(image) as mnt: db = load(mnt)
    dead, filed = db.forget(), db.file_pictures()
    if dead or filed:
        Stop.hold = True
        with mounted(image, True) as mnt: store(mnt, db)
    menu = not db.all(*HISTORY) and show_menu(image)
    emit('tidy', forgotten=dead, menu=menu)
    return {'forgotten': dead, 'menu': menu}


def cmd_setup(image):
    if subprocess.run(['lsof', '-t', '--', image], capture_output=True).stdout: raise Failed('close the emulator first')
    with mounted(image, True, OS) as mnt:
        d = read_settings(mnt) or zconfig.empty()
        if zconfig.get(d, zconfig.NOT_SET_UP) == bytes(4): return {'setup': 'already done'}
        zconfig.put(d, zconfig.NOT_SET_UP, bytes(4))
        write_settings(mnt, d)
    return {'setup': 'done'}


def main(a):
    global JSON
    if a[:1] == ['--json']:
        JSON = True; a = a[1:]; signal.signal(signal.SIGTERM, Stop.signal)
        try: {'list': cmd_list, 'add': cmd_add, 'remove': cmd_remove, 'playlist': cmd_playlist,
              'tidy': lambda image, _: cmd_tidy(image)}[a[1]](a[0], a[2:])
        except (Failed, DBError, OSError) as e: emit('error', reason=str(e)[:1].upper() + str(e)[1:] + '.')
        except Stopped: pass
        return 0
    if len(a) < 2 or a[1] not in ('list', 'add', 'remove', 'playlist', 'tidy', 'setup') or (a[1] in ('list', 'tidy', 'setup')) != (len(a) == 2) or a[1] == 'playlist' and len(a) < 4: sys.exit(__doc__)
    try: r = {'list': cmd_list, 'add': cmd_add, 'remove': cmd_remove, 'playlist': cmd_playlist,
             'tidy': cmd_tidy, 'setup': cmd_setup}[a[1]](a[0], *([a[2:]] if len(a) > 2 else []))
    except (Failed, DBError, zconfig.ConfigError, OSError) as e: r = {'error': str(e)}
    json.dump(r, sys.stdout); print()
    return 'error' in r


if __name__ == '__main__': sys.exit(main(sys.argv[1:]))
