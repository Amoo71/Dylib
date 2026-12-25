"""Shared files for the packer's thread workers.

Upstream, the workers of shader_split.py run as processes, each with file objects of its own. Here they are
threads in one process, and module-level caches (shader_split._PAKS, Toc/Pak objects, …) share a single
open file object between all workers. Their pattern `f.seek(off); f.read(n)` is then no longer atomic: another
thread moves the position in between and the block arrives with wrong bytes (Oodle 'returned 0', zlib
'unknown compression method', 0 → n byte requests), another ~1 % of the files per run, in every game with paks.

install() replaces open()/io.open() for purely binary reading ('rb') with a BufferedReader that keeps the position per
thread and does every read under a lock at that position. For a single thread nothing changes;
all other modes go unchanged to the original open().
"""
import builtins, io, threading

_orig_open = io.open
_installed = False


class SharedReader(io.BufferedReader):
    def __init__(self, raw, buffer_size=io.DEFAULT_BUFFER_SIZE):
        super().__init__(raw, buffer_size)
        self._lk = threading.RLock()
        self._pos = {}          # thread ID → position of that thread

    # A thread that has never positioned the file continues where the file currently is (handover)
    def _go(self):
        t = threading.get_ident()
        p = self._pos.get(t)
        if p is not None and super().tell() != p:
            super().seek(p)
        return t

    def _done(self, t):
        self._pos[t] = super().tell()

    def seek(self, off, whence=0):
        with self._lk:
            t = self._go()
            r = super().seek(off, whence)
            self._pos[t] = r
            return r

    def tell(self):
        with self._lk:
            p = self._pos.get(threading.get_ident())
            return super().tell() if p is None else p

    def _call(self, fn, *a):
        with self._lk:
            t = self._go()
            try:
                return fn(*a)
            finally:
                self._done(t)

    def read(self, n=-1):
        return self._call(super().read, n)

    def read1(self, n=-1):
        return self._call(super().read1, n)

    def readinto(self, b):
        return self._call(super().readinto, b)

    def readinto1(self, b):
        return self._call(super().readinto1, b)

    def readline(self, limit=-1):
        return self._call(super().readline, limit)

    def readlines(self, hint=-1):
        return self._call(super().readlines, hint)

    def peek(self, n=0):
        return self._call(super().peek, n)

    def __next__(self):
        line = self.readline()
        if not line:
            raise StopIteration
        return line

    def __iter__(self):
        return self


def _open(file, mode='r', buffering=-1, encoding=None, errors=None, newline=None, closefd=True, opener=None):
    m = mode if isinstance(mode, str) else ''
    if buffering != 0 and m and set(m) <= set('rb') and 'b' in m and m.count('r') == 1:
        raw = io.FileIO(file, 'r', closefd, opener=opener)
        size = buffering if buffering and buffering > 1 else io.DEFAULT_BUFFER_SIZE
        try:
            return SharedReader(raw, size)
        except Exception:
            raw.close()
            raise
    return _orig_open(file, mode, buffering, encoding, errors, newline, closefd, opener)


def install():
    global _installed
    if _installed:
        return
    _installed = True
    builtins.open = _open
    io.open = _open
