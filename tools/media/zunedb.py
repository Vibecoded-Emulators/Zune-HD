# SPDX-License-Identifier: GPL-2.0-only
"""zunedb.py: read, edit and write the Zune HD media database (\\Flash2\\zunedb.dat).

File: 'ZMDB' header (0x20), 'ZMed' catalog (0x7ac), then a chain of heap blocks, each a
u32 header (bits 0-23 size, 24-30 tag, 31 free) + data padded to 4.  The catalog has one handle
table (handle, file offset; sorted by index then type) and 96 index tables of handles.
A record is: fixed struct for its type, NUL-terminated UTF-8 name (tag bit 0x40), then extra
properties stored backwards from the end: data, varint length, varint id.
Handles are type<<24 | index, and also give the content path: Content/TTHH/MM/LL.ext
"""
import struct, zlib

TRACK, VIDEO, PICTURE, FOLDER, ALBUM, PLAYLIST, ARTIST, GENRE, SERIES, PICALBUM, PICFOLDER = 1, 2, 3, 5, 6, 7, 8, 9, 10, 11, 12
ROOT_FOLDER, ROOT_PICFOLDER = 0x05ffffff, 0x0cffffff
HISTORY = 0x18, 0x19             # what the start page shows: pinned and lately played items
NOW_PLAYING = ' ' * 16 + '{2e3a158c-07aa-4014-8cfa-81586fbfa922}'   # the Zune's own playlist
UNKNOWN = ' ' * 16 + '{09316835-3188-481c-a359-0f8d2a937ac8}'  # the firmware shows this as "Unknown ..."
META, HDR = 0x7ac, 0x20
FIXED = {1: 0x20, 2: 0x2c, 3: 0x18, 4: 0x10, 5: 8, 6: 0x14, 7: 0xc, 8: 4, 9: 1, 0xa: 4, 0xb: 0xc, 0xc: 0xc, 0xd: 4,
         0xe: 0x14, 0xf: 8, 0x10: 0x24, 0x11: 8, 0x12: 0x24, 0x13: 0x20, 0x14: 0x20, 0x15: 0x20, 0x16: 0x18,
         0x17: 0x18, 0x18: 0xc, 0x19: 0xc, 0x1a: 4}
# index tables a visible record of each type belongs to
INDEXES = {TRACK: (0, 5, 7, 9), VIDEO: (11,), PICTURE: (15, 16), FOLDER: (12,), ALBUM: (2, 6), ARTIST: (3,),
           GENRE: (4,), SERIES: (20,), PICALBUM: (14,), PICFOLDER: (14,), PLAYLIST: (10,)}
SONGS, FILENAME = 0x01, 0x44    # a playlist's extra properties: u32 track handles, zero-padded to its room; UTF-16 name
HAS_ART = 0x1e                  # extra property, u32: without it now-playing shows a blank cover
# struct layouts; names are the firmware's properties
FIELDS = {
    TRACK: ('<IIIIIIHHHBB', 'album artist genre folder duration size track plays format rating flags'),
    VIDEO: ('<IIIIIIQIHHBBBx', 'folder series channel duration width_ pos_ date size format plays rating flags category'),
    PICTURE: ('<IIIIQ', 'folder album picfolder size date'),
    ALBUM: ('<IIIQ', 'artist genre folder date'),
    ARTIST: ('<I', 'folder'),
    GENRE: ('<B', 'pad'),
    SERIES: ('<Bxxx', 'category'),
    FOLDER: ('<II', 'folder parent'),
    PICALBUM: ('<IQ', 'parent date'),
    PICFOLDER: ('<IQ', 'parent date'),
    PLAYLIST: ('<III', 'count room folder'),
}
# what pins and history can point at
KEPT = TRACK, VIDEO, PICTURE, ALBUM, PLAYLIST, ARTIST, GENRE, SERIES, PICALBUM
EXT = {0x300a: 'avi', 0x3009: 'mp3', 0x3008: 'wav', 0x3801: 'jpg', 0xb215: 'm4a', 0xb216: 'm4v', 0xb901: 'wma',
       0xb903: 'aac', 0xb981: 'wmv', 0xb982: 'mp4'}


class DBError(Exception):
    pass


def _varint(n):
    """Bytes in file order; the firmware reads them from the end backwards."""
    if n < 0x80: return bytes([n])
    if n < 0x4000: return bytes([n >> 7, n & 0x7f | 0x80])
    return bytes([n >> 14, n >> 7 & 0x7f | 0x80, n & 0x7f | 0x80])


class Record:
    def __init__(self, handle, fixed, name=None, props=()):
        self.handle, self.fixed, self.name, self.props = handle, fixed, name, list(props)

    type = property(lambda s: s.handle >> 24)

    @classmethod
    def parse(cls, handle, tag, data):
        n = FIXED[handle >> 24]; end = len(data); start = n; name = None
        if tag & 0x40:
            z = data.index(0, n); name = data[n:z].decode('utf-8', 'replace'); start = z + 1
        props = []
        while end > start:
            def vi(maxb):
                nonlocal end
                end -= 1; v = data[end]
                if v & 0x80:
                    end -= 1; v = v & 0x7f | data[end] << 7
                    if maxb == 3 and v & 0x4000: end -= 1; v = v & 0x3fff | data[end] << 14
                return v
            pid = vi(2)
            if not pid: break
            size = vi(3)
            if size > end - start: raise DBError(f'record {handle:#010x}: bad property')
            props.append((pid, data[end - size:end])); end -= size
        return cls(handle, data[:n], name, reversed(props))

    def pack(self):
        d = self.fixed + (self.name.encode() + b'\0' if self.name is not None else b'')
        for pid, v in self.props: d += v + _varint(len(v)) + _varint(pid)
        return self.type | (0x40 if self.name is not None else 0), d

    def get(self):
        fmt, names = FIELDS[self.type]
        return dict(zip(names.split(), struct.unpack(fmt, self.fixed)))

    def set(self, **kw):
        fmt, names = FIELDS[self.type]; v = self.get(); v.update(kw)
        self.fixed = struct.pack(fmt, *(v[n] for n in names.split()))

    def set_prop(self, pid, data):
        self.props = [p for p in self.props if p[0] != pid] + [(pid, data)]

    @property
    def songs(self):
        """The track handles of a playlist, in order."""
        d = next((v for p, v in self.props if p == SONGS), b'')
        n = min(self.get()['count'], len(d) // 4)
        return list(struct.unpack_from(f'<{n}I', d))

    @songs.setter
    def songs(self, handles):
        # the firmware makes room for 32 more whenever it is full
        room = (len(handles) // 32 + 1) * 32
        self.set(count=len(handles), room=room)
        self.set_prop(SONGS, struct.pack(f'<{len(handles)}I', *handles) + bytes(4 * (room - len(handles))))

    def path(self, kind='content'):
        """Path below the data partition, as the firmware builds it."""
        h = self.handle; base = f'Content/{h >> 16:04x}/{h >> 8 & 0xff:02x}'; lo = f'{h & 0xff:02x}'
        if kind == 'art': return f'{base}/art/{lo}_art.jpg'
        if kind == 'thumb': return f'{base}/thumbs/{lo}_thumb.bmp'
        if kind == 'tiny': return f'{base}/tiny/{lo}_tiny.bmp'
        ext = 'jpg' if self.type == PICTURE else EXT.get(self.get()['format'], '')
        return f'{base}/{lo}.{ext}'


class ZuneDB:
    def __init__(self, data):
        if len(data) < HDR + META: raise DBError('too short')
        magic, ver, size, meta = struct.unpack_from('<4sIII', data)
        if magic != b'ZMDB' or ver != 1 or meta != META or size > len(data): raise DBError('not a Zune database')
        self.catalog = bytearray(data[HDR:HDR + META])
        if self.catalog[:4] != b'ZMed' or self.catalog[4] != 5: raise DBError('unknown catalog version')
        data = data[:size]
        def array(o):
            m, aid, esz, count, cap, off = struct.unpack_from('<4sHHIII', self.catalog, o)
            if m != b'ZArr' or off + count * esz > size: raise DBError('bad array')
            return aid, esz, count, cap, off
        _, _, n, self.hcap, off = array(0x18)
        self.records = {}
        for i in range(n):
            h, o = struct.unpack_from('<II', data, off + 8 * i)
            tag, = struct.unpack_from('<I', data, o - 4)
            self.records[h] = Record.parse(h, tag >> 24, data[o:o + (tag & 0xffffff)])
        self.index = []; self.caps = []
        for t in range(96):
            _, _, n, cap, off = array(0x2c + 20 * t)
            self.index.append(list(struct.unpack_from(f'<{n}I', data, off))); self.caps.append(cap)

    @classmethod
    def new(cls):
        """What the Zune itself starts with."""
        db = cls.__new__(cls); db.hcap = 8000; db.index = [[] for _ in range(96)]
        db.caps = [4000, 4000, 1000, 1000, 200, 4000, 1000, 4000, 200, 4000] + [200] * 5 + [4000] * 2 + [200] * 12 + [5] * 67
        db.catalog = bytearray(struct.pack('<4sII', b'ZMed', 5, 5).ljust(META, b'\0'))
        channel = struct.pack('<IIII', 0x17000002, 0x102001, 0x40000000, 0) + struct.pack('<II', 0, 0x8007065a)
        records = [Record(0x17000002, bytes(24), ' '), Record(0x17000003, channel, 'Marketplace'), Record(0x17000004, channel, 'Games'),
                   Record(PLAYLIST << 24 | 5, bytes(12), NOW_PLAYING), Record(ROOT_FOLDER, bytes(8), '', [(0x1f, (1).to_bytes(4, 'little'))]),
                   Record(ROOT_PICFOLDER, bytes(12), '')]
        db.records = {r.handle: r for r in records}
        db.index[10] = [records[3].handle]; db.index[23] = [r.handle for r in records[:3]]
        return db

    # -- queries
    def all(self, *types):
        return [r for r in self.records.values() if r.type in types]

    def find(self, typ, name):
        return next((r for r in self.all(typ) if r.name is not None and r.name.casefold() == name.casefold()), None)

    # -- edits
    def add(self, typ, name, **fields):
        last, = struct.unpack_from('<I', self.catalog, 8); last += 1
        while any((t << 24 | last) in self.records for t in range(1, 32)): last += 1
        if last >= 0xffff00: raise DBError('database is out of handles')
        struct.pack_into('<I', self.catalog, 8, last)
        r = Record(typ << 24 | last, bytes(FIXED[typ]), name); r.set(**fields)
        self.records[r.handle] = r
        for t in INDEXES[typ]: self.index[t].append(r.handle)
        return r

    def set_playlist(self, handle, name, songs):
        """Make a playlist, or with a handle change its name and songs."""
        r = self.records[handle] if handle else self.add(
            PLAYLIST, name, folder=self.find_or_add(FOLDER, 'Playlists', folder=ROOT_FOLDER).handle)
        r.name = name; r.songs = songs
        r.set_prop(FILENAME, f'{name}.pla\0'.encode('utf-16le'))
        return r

    def find_or_add(self, typ, name, **fields):
        return self.find(typ, name) or self.add(typ, name, **fields)

    def remove(self, handle):
        """Remove a record and any album, artist, genre or series it leaves empty; returns what went."""
        gone = [self.records.pop(handle)]
        for t in self.index:
            while handle in t: t.remove(handle)
        for p in self.all(PLAYLIST):
            if handle in p.songs: p.songs = [h for h in p.songs if h != handle]
        users = lambda h, typ, f: any(r.get()[f] == h for r in self.all(typ))
        f = gone[0].get() if gone[0].type in FIELDS else {}
        for key, typ, refs in (('album', ALBUM, ((TRACK, 'album'),)), ('genre', GENRE, ((TRACK, 'genre'), (ALBUM, 'genre'))),
                               ('artist', ARTIST, ((TRACK, 'artist'), (ALBUM, 'artist'))), ('series', SERIES, ((VIDEO, 'series'),)),
                               ('album', PICALBUM, ((PICTURE, 'album'),)), ('picfolder', PICFOLDER, ((PICTURE, 'picfolder'),))):
            h = f.get(key, 0)
            if h in self.records and h != ROOT_PICFOLDER and h >> 24 == typ and not any(users(h, t, k) for t, k in refs):
                gone += self.remove(h)
        return gone

    def file_pictures(self):
        """Put pictures that lie loose into the folder their album is named after; returns how many.
        The Zune's page "by folder" looks at the folder, and shows each loose picture by itself."""
        loose = [r for r in self.all(PICTURE) if r.get()['picfolder'] == ROOT_PICFOLDER and r.get()['album'] in self.records]
        for r in loose:
            album = self.records[r.get()['album']]
            r.set(picfolder=self.find_or_add(PICFOLDER, album.name, parent=ROOT_PICFOLDER, date=album.get()['date']).handle)
        return len(loose)

    def forget(self):
        """Drop pins and history of what is gone; the start page stays blank for them.  Returns how many.
        Radio stations and web pages have no entry of their own to be gone."""
        def gone(r):
            n = len(r.fixed) // 4
            media = [h for h in struct.unpack_from(f'<{n}I', r.fixed) if h >> 24 in KEPT]
            return media and not any(h in self.records for h in media)
        dead = [r.handle for r in self.all(*HISTORY) if gone(r)]
        for h in dead:
            del self.records[h]
            for t in self.index:
                while h in t: t.remove(h)
        return len(dead)

    # -- writing
    def pack(self):
        cat = bytearray(self.catalog); heap = bytearray(); blocks = 0
        base = HDR + META
        def block(tag, d):
            nonlocal blocks
            if len(d) > 0xffffff: raise DBError('block too large')
            heap.extend(struct.pack('<I', tag << 24 | len(d))); off = base + len(heap)
            heap.extend(d + bytes(-len(d) % 4)); blocks += 1
            return off
        grow = lambda n, cap, step: cap if n < cap else (n // step + 1) * step
        cap = grow(len(self.records), self.hcap, 0x7d0)
        hoff = block(0, bytes(8 * cap))
        struct.pack_into('<4sHHIII', cat, 0x18, b'ZArr', 0xd000, 8, len(self.records), cap, hoff)
        for t, (lst, c) in enumerate(zip(self.index, self.caps)):
            cap = grow(len(lst), c, 200)
            off = block(0, struct.pack(f'<{len(lst)}I', *lst) + bytes(4 * (cap - len(lst))))
            struct.pack_into('<4sHHIII', cat, 0x2c + 20 * t, b'ZArr', 0xe000 + t, 4, len(lst), cap, off)
        order = sorted(self.records, key=lambda h: (h & 0xffffff) << 8 | h >> 24)
        for i, h in enumerate(order):
            struct.pack_into('<II', heap, hoff - base + 8 * i, h, block(*self.records[h].pack()))
        used = len(heap)
        size = max(0x1000, base + used + 4)
        if size > 0x400000: raise DBError('database is full')
        heap += struct.pack('<I', 0x80000000 | size - base - used - 4) + bytes(size - base - used - 4)
        # A locale the device never uses makes the firmware re-sort every index by its own collation
        struct.pack_into('<II', cat, 0xc, 0, 0); struct.pack_into('<I', cat, 0x14, 0xffffffff)
        out = bytearray(struct.pack('<4sIIIIIII', b'ZMDB', 1, size, META, blocks, used, 0, 0) + cat + heap)
        struct.pack_into('<I', out, HDR + 0x14, zlib.crc32(out) ^ 0xffffffff)
        return bytes(out)


def crc_ok(data):
    d = bytearray(data[:struct.unpack_from('<I', data, 8)[0]]); want, = struct.unpack_from('<I', d, HDR + 0x14)
    struct.pack_into('<I', d, HDR + 0x14, 0xffffffff)
    return zlib.crc32(d) ^ 0xffffffff == want
