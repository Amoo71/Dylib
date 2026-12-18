"""compression.zstd (Python 3.14) / backports.zstd über libzstd in NSPiOSNative.framework.

Entpacken: decompress(), ZstdDecompressor (Streaming mit max_length, eof, needs_input, unused_data).
Packen: compress(), ZstdCompressor (compress(data, mode), flush(mode), CONTINUE/FLUSH_BLOCK/FLUSH_FRAME) –
der Shader-Cache des Packers (shader_cache.py) speichert seine Einträge damit.
Dazu ZstdDict, ZstdError, CompressionParameter, DecompressionParameter, Strategy.
"""
import ctypes, enum, os

__all__ = ['ZstdError', 'ZstdDict', 'ZstdDecompressor', 'ZstdCompressor', 'decompress', 'compress',
           'CompressionParameter', 'DecompressionParameter', 'Strategy', 'COMPRESSION_LEVEL_DEFAULT',
           'zstd_version', 'zstd_version_info', 'train_dict']

_lib = ctypes.CDLL(os.environ['NSPIOS_NATIVE_LIB'])


class _InBuffer(ctypes.Structure):
    _fields_ = [('src', ctypes.c_void_p), ('size', ctypes.c_size_t), ('pos', ctypes.c_size_t)]


class _OutBuffer(ctypes.Structure):
    _fields_ = [('dst', ctypes.c_void_p), ('size', ctypes.c_size_t), ('pos', ctypes.c_size_t)]


_lib.ZSTD_createDCtx.restype = ctypes.c_void_p
_lib.ZSTD_createDCtx.argtypes = []
_lib.ZSTD_freeDCtx.restype = ctypes.c_size_t
_lib.ZSTD_freeDCtx.argtypes = [ctypes.c_void_p]
_lib.ZSTD_DCtx_loadDictionary.restype = ctypes.c_size_t
_lib.ZSTD_DCtx_loadDictionary.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
_lib.ZSTD_DCtx_setParameter.restype = ctypes.c_size_t
_lib.ZSTD_DCtx_setParameter.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
_lib.ZSTD_decompressStream.restype = ctypes.c_size_t
_lib.ZSTD_decompressStream.argtypes = [ctypes.c_void_p, ctypes.POINTER(_OutBuffer), ctypes.POINTER(_InBuffer)]
_lib.ZSTD_isError.restype = ctypes.c_uint
_lib.ZSTD_isError.argtypes = [ctypes.c_size_t]
_lib.ZSTD_getErrorName.restype = ctypes.c_char_p
_lib.ZSTD_getErrorName.argtypes = [ctypes.c_size_t]
_lib.ZSTD_DStreamOutSize.restype = ctypes.c_size_t
_lib.ZSTD_getDictID_fromDict.restype = ctypes.c_uint
_lib.ZSTD_getDictID_fromDict.argtypes = [ctypes.c_char_p, ctypes.c_size_t]

_lib.ZSTD_createCCtx.restype = ctypes.c_void_p
_lib.ZSTD_createCCtx.argtypes = []
_lib.ZSTD_freeCCtx.restype = ctypes.c_size_t
_lib.ZSTD_freeCCtx.argtypes = [ctypes.c_void_p]
_lib.ZSTD_CCtx_setParameter.restype = ctypes.c_size_t
_lib.ZSTD_CCtx_setParameter.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
_lib.ZSTD_CCtx_loadDictionary.restype = ctypes.c_size_t
_lib.ZSTD_CCtx_loadDictionary.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
_lib.ZSTD_CCtx_refPrefix.restype = ctypes.c_size_t
_lib.ZSTD_CCtx_refPrefix.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
_lib.ZSTD_compressStream2.restype = ctypes.c_size_t
_lib.ZSTD_compressStream2.argtypes = [ctypes.c_void_p, ctypes.POINTER(_OutBuffer), ctypes.POINTER(_InBuffer), ctypes.c_int]
_lib.ZSTD_CStreamOutSize.restype = ctypes.c_size_t
_lib.ZSTD_CStreamOutSize.argtypes = []
_lib.ZSTD_versionNumber.restype = ctypes.c_uint
_lib.ZSTD_versionNumber.argtypes = []
_lib.ZSTD_defaultCLevel.restype = ctypes.c_int
_lib.ZSTD_defaultCLevel.argtypes = []

_WINDOWLOG_MAX = 100          # ZSTD_d_windowLogMax
_CHUNK = max(int(_lib.ZSTD_DStreamOutSize()), 1 << 17)


class ZstdError(Exception):
    pass


def _check(code, what='decompress'):
    if _lib.ZSTD_isError(code):
        raise ZstdError(f'Unable to {what} zstd data: ' + _lib.ZSTD_getErrorName(code).decode(errors='replace'))
    return code


_v = int(_lib.ZSTD_versionNumber())
zstd_version_info = (_v // 10000, _v // 100 % 100, _v % 100)
zstd_version = '%d.%d.%d' % zstd_version_info
COMPRESSION_LEVEL_DEFAULT = int(_lib.ZSTD_defaultCLevel())


class CompressionParameter(enum.IntEnum):   # Werte wie ZSTD_cParameter in zstd.h
    compression_level = 100
    window_log = 101
    hash_log = 102
    chain_log = 103
    search_log = 104
    min_match = 105
    target_length = 106
    strategy = 107
    enable_long_distance_matching = 160
    ldm_hash_log = 161
    ldm_min_match = 162
    ldm_bucket_size_log = 163
    ldm_hash_rate_log = 164
    content_size_flag = 200
    checksum_flag = 201
    dict_id_flag = 202
    nb_workers = 400
    job_size = 401
    overlap_log = 402


class DecompressionParameter(enum.IntEnum):
    window_log_max = 100


class Strategy(enum.IntEnum):
    fast = 1
    dfast = 2
    greedy = 3
    lazy = 4
    lazy2 = 5
    btlazy2 = 6
    btopt = 7
    btultra = 8
    btultra2 = 9


def train_dict(samples, dict_size):
    raise ZstdError('train_dict is not available on iOS (NSPiOS builds libzstd without the dictionary builder)')


class ZstdDict:
    def __init__(self, dict_content, /, *, is_raw=False):
        self.dict_content = bytes(dict_content)
        self.is_raw = is_raw
        self.dict_id = 0 if is_raw else int(_lib.ZSTD_getDictID_fromDict(self.dict_content, len(self.dict_content)))

    def __len__(self):
        return len(self.dict_content)

    # wie im Original: als Entpack-Wörterbuch einsetzbar
    @property
    def as_digested_dict(self):
        return (self, 0)

    @property
    def as_undigested_dict(self):
        return (self, 1)

    @property
    def as_prefix(self):
        return (self, 2)


def _dict_of(zstd_dict):
    if zstd_dict is None:
        return None
    if isinstance(zstd_dict, tuple):
        zstd_dict = zstd_dict[0]
    if isinstance(zstd_dict, (bytes, bytearray, memoryview)):
        zstd_dict = ZstdDict(zstd_dict)
    return zstd_dict


class ZstdDecompressor:
    """Entpackt genau einen Frame; danach ist eof wahr und unused_data hält die Bytes dahinter."""

    def __init__(self, zstd_dict=None, options=None):
        self._ctx = _lib.ZSTD_createDCtx()
        if not self._ctx:
            raise MemoryError('ZSTD_createDCtx')
        _check(_lib.ZSTD_DCtx_setParameter(self._ctx, _WINDOWLOG_MAX, 31))
        d = _dict_of(zstd_dict)
        if d is not None:
            _check(_lib.ZSTD_DCtx_loadDictionary(self._ctx, d.dict_content, len(d.dict_content)))
        self._pending = b''        # Eingabe, die noch nicht verbraucht ist
        self._eof = False
        self._unused = b''
        self._needs_input = True

    def __del__(self):
        ctx, self._ctx = getattr(self, '_ctx', None), None
        if ctx:
            _lib.ZSTD_freeDCtx(ctx)

    @property
    def eof(self):
        return self._eof

    @property
    def needs_input(self):
        return self._needs_input

    @property
    def unused_data(self):
        return self._unused

    def decompress(self, data, max_length=-1):
        if self._eof:
            raise EOFError('Already at the end of a zstd frame')
        data = self._pending + bytes(data) if self._pending else bytes(data)
        self._pending = b''
        limit = None if max_length is None or max_length < 0 else int(max_length)
        src = ctypes.create_string_buffer(data, len(data)) if data else None
        inb = _InBuffer(ctypes.cast(src, ctypes.c_void_p) if src is not None else None, len(data), 0)
        parts, total = [], 0
        while True:
            room = _CHUNK if limit is None else min(_CHUNK, limit - total)
            if room <= 0:
                break
            dst = ctypes.create_string_buffer(room)
            outb = _OutBuffer(ctypes.cast(dst, ctypes.c_void_p), room, 0)
            ret = _check(_lib.ZSTD_decompressStream(self._ctx, ctypes.byref(outb), ctypes.byref(inb)))
            if outb.pos:
                parts.append(dst.raw[:outb.pos])
                total += outb.pos
            if ret == 0:                       # Frame vollständig
                self._eof = True
                self._unused = data[inb.pos:]
                self._needs_input = False
                return b''.join(parts)
            if outb.pos < room and inb.pos >= inb.size:
                break                          # Eingabe aufgebraucht, keine Ausgabe mehr möglich
            if outb.pos == 0 and inb.pos >= inb.size:
                break
        self._pending = data[inb.pos:]
        # Weitere Eingabe nötig, wenn alles verbraucht ist und die Ausgabe nicht am Limit hängt
        self._needs_input = not self._pending and (limit is None or total < limit)
        return b''.join(parts)


_COUT = max(int(_lib.ZSTD_CStreamOutSize()), 1 << 17)


class ZstdCompressor:
    """Streaming-Packer wie compression.zstd.ZstdCompressor (ohne Worker-Threads: nb_workers wird ignoriert)."""
    CONTINUE = 0       # ZSTD_e_continue
    FLUSH_BLOCK = 1    # ZSTD_e_flush
    FLUSH_FRAME = 2    # ZSTD_e_end

    def __init__(self, level=None, options=None, zstd_dict=None):
        if level is not None and options is not None:
            raise TypeError('only one of level or options may be given')
        self._ctx = _lib.ZSTD_createCCtx()
        if not self._ctx:
            raise MemoryError('ZSTD_createCCtx')
        if level is not None:
            _check(_lib.ZSTD_CCtx_setParameter(self._ctx, 100, int(level)), 'compress')
        for k, v in (options or {}).items():
            k = int(k)
            if k in (400, 401, 402):           # Multithreading ist nicht eingebaut
                continue
            _check(_lib.ZSTD_CCtx_setParameter(self._ctx, k, int(v)), 'compress')
        self._dict = None
        if zstd_dict is not None:
            mode = zstd_dict[1] if isinstance(zstd_dict, tuple) else 0
            d = _dict_of(zstd_dict)
            self._dict = d.dict_content        # muss leben, solange der Kontext es braucht (Prefix)
            if mode == 2:
                _check(_lib.ZSTD_CCtx_refPrefix(self._ctx, self._dict, len(self._dict)), 'compress')
            else:
                _check(_lib.ZSTD_CCtx_loadDictionary(self._ctx, self._dict, len(self._dict)), 'compress')
        self.last_mode = self.FLUSH_FRAME

    def __del__(self):
        ctx, self._ctx = getattr(self, '_ctx', None), None
        if ctx:
            _lib.ZSTD_freeCCtx(ctx)

    def _run(self, data, mode):
        if mode not in (self.CONTINUE, self.FLUSH_BLOCK, self.FLUSH_FRAME):
            raise ValueError(f'invalid mode {mode!r}')
        data = bytes(data)
        src = ctypes.create_string_buffer(data, len(data)) if data else None
        inb = _InBuffer(ctypes.cast(src, ctypes.c_void_p) if src is not None else None, len(data), 0)
        parts = []
        dst = ctypes.create_string_buffer(_COUT)
        while True:
            outb = _OutBuffer(ctypes.cast(dst, ctypes.c_void_p), _COUT, 0)
            ret = _check(_lib.ZSTD_compressStream2(self._ctx, ctypes.byref(outb), ctypes.byref(inb), mode), 'compress')
            if outb.pos:
                parts.append(dst.raw[:outb.pos])
            if mode == self.CONTINUE:
                if inb.pos >= inb.size:
                    break
            elif ret == 0 and inb.pos >= inb.size:
                break
        self.last_mode = mode
        return b''.join(parts)

    def compress(self, data, mode=CONTINUE):
        return self._run(data, mode)

    def flush(self, mode=FLUSH_FRAME):
        if mode == self.CONTINUE:
            raise ValueError('flush() needs FLUSH_BLOCK or FLUSH_FRAME')
        return self._run(b'', mode)


def compress(data, level=None, options=None, zstd_dict=None):
    """Ein vollständiger Frame (wie compression.zstd.compress)."""
    return ZstdCompressor(level=level, options=options, zstd_dict=zstd_dict).compress(data, mode=ZstdCompressor.FLUSH_FRAME)


def _skippable(data, pos):
    if len(data) - pos >= 8 and data[pos + 1:pos + 4] == b'\x2a\x4d\x18' and (data[pos] & 0xF0) == 0x50:
        return 8 + int.from_bytes(data[pos + 4:pos + 8], 'little')
    return 0


def decompress(data, zstd_dict=None, options=None):
    """Alle Frames hintereinander (wie compression.zstd.decompress); Skippable-Frames werden übersprungen."""
    data = bytes(data)
    out, pos = [], 0
    while pos < len(data):
        skip = _skippable(data, pos)
        if skip:
            pos += skip
            continue
        d = ZstdDecompressor(zstd_dict=zstd_dict, options=options)
        out.append(d.decompress(data[pos:]))
        if not d.eof:
            raise ZstdError('Compressed data ended before the end-of-stream marker was reached')
        pos = len(data) - len(d.unused_data)
    return b''.join(out)
