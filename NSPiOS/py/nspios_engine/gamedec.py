"""gamedec on the iPhone: the game's Oodle/LZ5 decoder runs natively (Native/gamedec.c, JIT through StikDebug).

The packer (nxn_pack.py → uepak.OodleHost / shader_split.oodle_ask) starts `gamedec <game folder>` with
DM_OODLE_SERVE=1 and talks over stdin/stdout: request u64 compressed length, u64 unpacked length (bit 63 = legacy
LZNA), the bytes; reply u64 unpacked length (0 = failed), the bytes. There are no processes on iOS, so this
replacement for Popen answers the requests inside the process as soon as they are completely written.

The packer finds 'gamedec' through --tools (packer.py creates an empty file of that name for it when JIT works).
"""
import ctypes, io, os, struct, threading

_lock = threading.Lock()
_handles = {}        # path of main → (handle, description)
_fn = None

TOOL_NAMES = ('gamedec', 'gamedec.exe')

# Own log (packer.pack sets the path): what the decoder loaded, errors, counters. The packer's stderr file is only read
# by whoever asks after an error; a decoder failing silently (shaders are then simply missing) would stay invisible.
LOG_PATH = None

# Requests of this run over all threads (the app reads them from the log): answered or not, failed, and guesses refused.
# A blind scan only supposes many streams (shader_split.oodle_supposed); that the decoder refuses one is no failure.
_count_lock = threading.Lock()
asked = failed = refused = 0
guess = threading.local()       # .on: the request of this thread is such a guess


def new_run():
    global asked, failed, refused
    with _count_lock:
        asked = failed = refused = 0


def count(n=1, bad=0, no=0):
    global asked, failed, refused
    with _count_lock:
        before, asked = asked, asked + n
        failed += bad
        refused += no
        if asked in (1, 10, 100, 1000) or before // 50000 != asked // 50000:
            log('DM_OODLE_SERVE: %d requests so far, %d failed' % (asked, failed))
        return before, failed


def totals():
    return 'DM_OODLE_SERVE: %d requests, %d failed (%d guesses refused)' % (asked, failed, refused)


def log(text):
    if not LOG_PATH:
        return
    try:
        import time
        with open(LOG_PATH, 'a', encoding='utf-8') as f:
            f.write(time.strftime('[%H:%M:%S] ') + text.rstrip('\n') + '\n')
    except OSError:
        pass


def _lib():
    global _fn
    if _fn is None:
        lib = ctypes.CDLL(os.environ['NSPIOS_NATIVE_LIB'])
        lib.nspios_jit_debugged.restype = ctypes.c_int
        lib.nspios_jit_ready.restype = ctypes.c_int
        lib.nspios_gamedec_open.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t]
        lib.nspios_gamedec_open.restype = ctypes.c_void_p
        lib.nspios_gamedec_info.argtypes = [ctypes.c_void_p]
        lib.nspios_gamedec_info.restype = ctypes.c_char_p
        lib.nspios_gamedec_decode.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint64, ctypes.c_void_p,
                                              ctypes.c_uint64, ctypes.c_int, ctypes.c_char_p, ctypes.c_size_t]
        lib.nspios_gamedec_decode.restype = ctypes.c_int64
        try:
            lib.nspios_gamedec_blocks.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p, ctypes.c_uint64,
                                                  ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
            lib.nspios_gamedec_blocks.restype = ctypes.c_int64
        except AttributeError:
            pass
        _fn = lib
    return _fn


def available():
    """JIT works (a debugger is attached to the process) and the native library knows gamedec."""
    try:
        return bool(_lib().nspios_jit_ready())
    except (OSError, AttributeError, KeyError):
        return False


def main_of(game):
    """ExeFS/main of the unpacked game folder (like dm/tools/gamedec Program.cs MainOf)."""
    game = os.fspath(game)
    if os.path.isfile(game):
        return game
    for rel in (os.path.join('ExeFS', 'main'), os.path.join('exefs', 'main'), 'main'):
        p = os.path.join(game, rel)
        if os.path.isfile(p):
            return p
    raise FileNotFoundError('no ExeFS/main (or exefs/main, or main) under %s' % game)


def open_decoder(game):
    path = os.path.realpath(main_of(game))
    with _lock:
        if path in _handles:
            return _handles[path]
        err = ctypes.create_string_buffer(1024)
        if LOG_PATH:
            try:   # trace of the native side (also survives a crash): next to the log
                fn = _lib().nspios_gamedec_set_trace
                fn.argtypes = [ctypes.c_char_p]
                fn(os.path.join(os.path.dirname(LOG_PATH), 'gamedec.trace').encode())
            except AttributeError:
                pass
        h = _lib().nspios_gamedec_open(path.encode(), err, len(err))
        if not h:
            raise RuntimeError(err.value.decode(errors='replace') or 'gamedec: the decoder could not be loaded')
        info = (_lib().nspios_gamedec_info(h) or b'').decode(errors='replace')
        _handles[path] = (h, info)
        return _handles[path]


def decode(handle, comp, n, legacy=False):
    """One block → bytes or None (with an error text)."""
    raw = ctypes.create_string_buffer(max(n, 1))
    err = ctypes.create_string_buffer(512)
    got = _lib().nspios_gamedec_decode(handle, bytes(comp), len(comp), raw, n, 1 if legacy else 0, err, len(err))
    if got == n:
        return raw.raw[:n], ''
    return None, err.value.decode(errors='replace')


def decode_blocks(handle, fd, table, raw):
    """Blocks [offset, stored size, unpacked size, 1 when not compressed] of an open file (array 'Q', four values each)
    → their `raw` bytes (bytearray), or None. Runs beside other calls and without Python's lock (Native/gamedec.c)."""
    out = bytearray(raw)
    err = ctypes.create_string_buffer(256)
    n = len(table) // 4
    if _lib().nspios_gamedec_blocks(handle, fd, table.buffer_info()[0], n, ctypes.byref(ctypes.c_char.from_buffer(out)),
                                    err, len(err)) != n:
        return None
    count(n)
    return out


class Popen:
    """Replacement for subprocess.Popen([gamedec, game folder], stdin=PIPE, stdout=PIPE, stderr=…)."""

    def __init__(self, args, stdin=None, stdout=None, stderr=None, **_):
        self.args = args
        self.pid = os.getpid()
        self.returncode = None
        # Here the packer's workers are threads and share this object (shader_split.py keeps one decoder per
        # 'process'): request and reply buffers are therefore per thread, otherwise the bytes of two requests get mixed up
        self._tls = threading.local()
        self._closed = False
        self._bad = 0
        self._err = stderr if hasattr(stderr, 'write') else None
        argv = [os.fspath(a) for a in args]
        self.stdin = _In(self)
        self.stdout = _Out(self)
        self.stderr = None
        try:
            self._h, info = open_decoder(argv[1] if len(argv) > 1 else '.')
            self._say('DM_OODLE_SERVE: %s, waiting for requests on stdin (NSPiOS, native)\n' % info)
        except Exception as e:
            self._h = None
            self._say('[RED] gamedec: %s\n' % e)
            self.returncode = 1
            self._closed = True

    def _say(self, text):
        log(text)
        if self._err is None:
            return
        try:
            data = text.encode('utf-8', 'replace')
            try:
                self._err.write(data)
            except TypeError:
                self._err.write(text)
            self._err.flush()
        except Exception:
            pass

    def _bufs(self):
        t = self._tls
        if not hasattr(t, 'buf'):
            t.buf, t.out = bytearray(), bytearray()
        return t.buf, t.out

    def _feed(self, data):
        if self._h is None:
            raise BrokenPipeError('gamedec is not running')
        buf, out = self._bufs()
        buf += data
        while len(buf) >= 16:
            cl, rl = struct.unpack_from('<QQ', buf, 0)
            legacy = bool(rl >> 63)
            rl &= (1 << 63) - 1
            if len(buf) < 16 + cl:
                break
            comp = bytes(buf[16:16 + cl])
            del buf[:16 + cl]
            body, why = decode(self._h, comp, rl, legacy) if rl else (b'', '')   # C side: a mutex of its own
            guessed = body is None and getattr(guess, 'on', False)
            n, bad = count(1, int(body is None and not guessed), int(guessed))
            if body is None:
                if not guessed:
                    self._bad += 1
                if not guessed and bad <= 8:
                    self._say('[RED] DM_OODLE_SERVE: request %d (%d -> %d bytes) failed: %s\n' % (n, cl, rl, why))
                out += struct.pack('<Q', 0)
            else:
                out += struct.pack('<Q', rl) + body

    def _read(self, n=-1):
        _, out = self._bufs()
        if n is None or n < 0:
            data = bytes(out)
            out.clear()
            return data
        data = bytes(out[:n])
        del out[:n]
        return data

    def _close_in(self):
        if not self._closed:
            self._closed = True
            self._say(totals() + '\n')
            if self.returncode is None:
                self.returncode = 1 if self._bad else 0

    def poll(self):
        return self.returncode

    def wait(self, timeout=None):
        self._close_in()
        return self.returncode

    def communicate(self, input=None, timeout=None):
        if input:
            self._feed(input)
        self._close_in()
        return self._read(), None

    def kill(self):
        self._closed = True
        if self.returncode is None:
            self.returncode = -9

    terminate = kill

    def send_signal(self, sig):
        pass

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self._close_in()
        return False


class _In(io.RawIOBase):
    def __init__(self, owner):
        self._o = owner

    def writable(self):
        return True

    def write(self, data):
        self._o._feed(bytes(data))
        return len(data)

    def flush(self):
        pass

    def close(self):
        self._o._close_in()
        super().close()


class _Out(io.RawIOBase):
    def __init__(self, owner):
        self._o = owner

    def readable(self):
        return True

    def read(self, n=-1):
        return self._o._read(n)

    def readinto(self, b):
        data = self._o._read(len(b))
        b[:len(data)] = data
        return len(data)
