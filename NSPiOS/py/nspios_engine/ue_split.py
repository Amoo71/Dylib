"""Unreal games with their shaders in the cooked packages: the shader split reads the whole pak much faster.

shader_split.py unpacks every file of every pak and searches it for shaders. With processes on a Mac that is fine. Here its
workers are threads of one Python, the game's Oodle decoder answered one 64 KB block at a time, and the search over
every byte held Python's lock: a pak of several gigabytes took most of an hour. hook() replaces only the reading:

  * a file's blocks are read and decoded in one native call, several files side by side (gamedec.decode_blocks)
  * a native scan first says whether a package can hold a shader at all (Native/ue_scan.c); the search of
    shader_split.py then runs on those packages only, unchanged
  * .ubulk/.uptnl are left out: the bulk data of textures, meshes and sounds; shader maps are in the .uexp
  * the number of files done goes to the log, where the app reads it

Whatever does not fit (encrypted, other methods, a block that fails) takes the way shader_split.py goes by itself.
"""
import array, contextlib, ctypes, os, re, threading, time

from . import gamedec

PLAIN = {'', 'Zlib', 'LZ4', 'Zstd'}
BULK = ('.ubulk', '.uptnl')
MAX_RAW = 1 << 31
NEEDED = ('ue_legacy_jobs', 'ue_legacy_shaders', 'ue_io_shaders', 'ue_packages', 'ue_inline_shaders', 'oodle',
          'oodle_supposed', 'uepak', '_PAKS', 'UE_LEGACY', 'UE_IO', 'main')


def _scanner():
    try:
        fn = ctypes.CDLL(os.environ['NSPIOS_NATIVE_LIB']).nspios_ue_scan
    except (OSError, AttributeError, KeyError):
        return None
    fn.argtypes, fn.restype = [ctypes.c_void_p, ctypes.c_uint64], ctypes.c_int

    def may_hold(d):
        if not d:
            return False
        at = ctypes.cast(ctypes.c_char_p(d), ctypes.c_void_p) if isinstance(d, bytes) else \
            ctypes.byref(ctypes.c_char.from_buffer(d))
        return bool(fn(at, len(d)))
    return may_hold


def _decoder():
    """Handle of the game's decoder for whole files, or None. Opened on the first file that needs it."""
    state, lock = [], threading.Lock()

    def get():
        if not state:
            with lock:
                if not state:
                    handle = None
                    try:
                        if os.environ.get('DM_OODLE_GAME') and hasattr(gamedec._lib(), 'nspios_gamedec_blocks'):
                            handle = gamedec.open_decoder(os.environ['DM_OODLE_GAME'])[0]
                    except Exception as e:   # noqa: BLE001 - the other way reports it as shader_split.py expects
                        gamedec.log('whole files are not decoded at once: %s' % e)
                    state.append(handle)
        return state[0]
    return get


def _place(f):
    """(first byte, size) of an open file inside its descriptor. A RomFS image (dm/tools/romfs.py) opens its files as
    ranges of the image; an ordinary file starts at 0 and any size is left to the read (None)."""
    raw = getattr(f, 'raw', f)
    return getattr(raw, 'start', 0), getattr(raw, 'length', None)


def pak_file(pk, name, decoder):
    """A file of a pak, all blocks in one call; None: read it with Pak.read."""
    e = pk.entry(name)
    raw, blocks = e.get('raw') or 0, e.get('blocks')
    if e.get('deleted') or e.get('encrypted') or e['method'] in PLAIN or not blocks or not 0 < raw < MAX_RAW:
        return None
    step, left, table = raw if len(blocks) == 1 else e['block_size'], raw, array.array('Q')
    base, end = _place(pk.f)
    for start, size in blocks:
        n = min(left, step)
        at = e['off'] + start
        if n <= 0 or size <= 0 or at < 0 or (end is not None and at + size > end):
            return None
        table.extend((base + at, size, n, 0))
        left -= n
    handle = None if left else decoder()
    return handle and gamedec.decode_blocks(handle, pk.f.fileno(), table, raw)


def toc_chunk(toc, i, decoder):
    """A chunk of an IoStore container likewise; None: read it with Toc.read."""
    off, ln = toc.ranges[i]
    if toc.encrypted or not 0 < ln < MAX_RAW:
        return None
    first, last = off // toc.block_size, (off + ln - 1) // toc.block_size
    table, part, total = array.array('Q'), None, 0
    for at, size, raw, m in toc.blocks[first:last + 1]:
        method = toc.methods[m - 1] if m else ''
        if method not in ('', 'Oodle') or (not method and size < raw) or part not in (None, at // toc.part_size) or not raw:
            return None
        part = at // toc.part_size
        table.extend((at % toc.part_size, size, raw, int(not method)))
        total += raw
    skip = off - first * toc.block_size
    f = toc.ucas(part)
    base, end = _place(f)
    if skip + ln > total or (end is not None and any(table[k] + table[k + 1] > end for k in range(0, len(table), 4))):
        return None
    for k in range(0, len(table) if base else 0, 4):
        table[k] += base
    handle = decoder()
    d = handle and gamedec.decode_blocks(handle, f.fileno(), table, total)
    if not d:
        return None
    return d if not skip and ln == total else d[skip:skip + ln]


class Progress:
    def __init__(self):
        self.lock, self.done, self.total, self.shown = threading.Lock(), 0, 0, 0.0

    def step(self):
        with self.lock:
            self.done += 1
            now = time.monotonic()
            if now - self.shown < 1 and self.done != self.total:
                return
            self.shown = now
            print('packages: %d/%d' % (self.done, self.total), flush=True)


def hook(g):
    """g: the globals of shader_split.py. Does nothing when that file has other functions than expected."""
    if any(n not in g for n in NEEDED):
        return False
    uepak, paks, oodle = g['uepak'], g['_PAKS'], g['oodle']
    find_jobs, search, supposed, main = g['ue_legacy_jobs'], g['ue_inline_shaders'], g['oodle_supposed'], g['main']
    may_hold, decoder, progress, opening = _scanner(), _decoder(), Progress(), threading.Lock()
    seeking = threading.RLock()

    def ue_legacy_jobs(*a, **k):
        jobs, taken = find_jobs(*a, **k)
        out = []
        for path, rel, what in jobs:
            if what[0] == g['UE_LEGACY']:
                names = tuple(n for n in what[1] if not n.lower().endswith(BULK))
                if not names:
                    continue
                what = (what[0], names, *what[2:])
            progress.total += len(what[1])
            out.append((path, rel, what))
        return out, taken

    def ue_inline_shaders(d, label, out):
        if may_hold and isinstance(d, (bytes, bytearray)) and not may_hold(d):
            return None
        return search(bytes(d) if isinstance(d, bytearray) else d, label, out)

    def cached(path, make):   # the threads share _PAKS: read a large index once, not once per thread
        with opening:
            if path not in paks:
                paks[path] = make()
            return paks[path]

    def reader(fast, slow, image):   # image: the files are ranges of a RomFS image, whose open files are not among
        #                              those shared_files.py keeps apart per thread: one reader at a time
        def read():
            try:
                try:
                    d = fast()
                except Exception:   # noqa: BLE001 - a damaged entry: the slow way says what is wrong with it
                    d = None
                if d is not None:
                    return d
                with seeking if image else contextlib.nullcontext():
                    return slow()
            finally:
                progress.step()
        return read

    def ue_legacy_shaders(path, rel, names, out, key=None):
        pk = cached(path, lambda: uepak.Pak(path, key))
        image = _place(pk.f)[1] is not None
        return g['ue_packages'](
            ((f'/{rel}#' + re.sub(r'^(\.\./)+', '', os.path.normpath(pk.mount + n)),
              reader(lambda n=n: pak_file(pk, n, decoder), lambda n=n: pk.read(n, decode=oodle), image)) for n in names), out)

    def ue_io_shaders(path, rel, chunks, out, key=None):
        def make():
            t = uepak.Toc(path, key)
            return t, t.names()
        t, names = cached(path, make)
        with opening, contextlib.suppress(OSError):   # ucas() opens a part when it is first asked for
            image = False
            image = _place(t.ucas(0))[1] is not None
        return g['ue_packages'](
            ((f'/{rel}#{names.get(i) or t.ids[i].hex()}',
              reader(lambda i=i: toc_chunk(t, i, decoder), lambda i=i: t.read(i, decode=oodle), image)) for i in chunks), out)

    def oodle_supposed(comp, n):
        gamedec.guess.on = True
        try:
            return supposed(comp, n)
        finally:
            gamedec.guess.on = False

    def run():
        try:
            return main()
        finally:
            if gamedec.asked:
                gamedec.log(gamedec.totals())

    g.update(ue_legacy_jobs=ue_legacy_jobs, ue_inline_shaders=ue_inline_shaders, ue_legacy_shaders=ue_legacy_shaders,
             ue_io_shaders=ue_io_shaders, oodle_supposed=oodle_supposed, main=run)
    return True
