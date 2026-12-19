"""Gemeinsam genutzte Dateien für die Thread-Worker des Packers.

Upstream laufen die Worker von shader_split.py als eigene Prozesse, jeder mit eigenen Dateiobjekten. Bei uns sind es
Threads in einem Prozess – und Caches auf Modulebene (shader_split._PAKS, Toc/Pak-Objekte, …) teilen ein einziges
geöffnetes Dateiobjekt zwischen allen Workern. Deren Muster `f.seek(off); f.read(n)` ist dann nicht mehr atomar: ein
anderer Thread setzt die Position dazwischen um, der Block kommt mit falschen Bytes an (Oodle „returned 0“, zlib
„unknown compression method“, 0 → n Byte-Anfragen) – je Lauf andere ~1 % der Dateien, bei jedem Spiel mit Paks.

install() ersetzt open()/io.open() für reines binäres Lesen ('rb') durch einen BufferedReader, der die Position pro
Thread führt und jedes Lesen unter einer Sperre an dieser Position ausführt. Für einen einzelnen Thread ändert sich
nichts; alle anderen Modi gehen unverändert an das originale open().
"""
import builtins, io, threading

_orig_open = io.open
_installed = False


class SharedReader(io.BufferedReader):
    def __init__(self, raw, buffer_size=io.DEFAULT_BUFFER_SIZE):
        super().__init__(raw, buffer_size)
        self._lk = threading.RLock()
        self._pos = {}          # Thread-ID → Position dieses Threads

    # Ein Thread, der die Datei noch nie positioniert hat, macht dort weiter, wo die Datei gerade steht (Übergabe)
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
