"""NUP-Container (.nup, SPEC v1: https://github.com/a55uka/nup) → das Layout, das NSPiOS sonst aus NSP/XCI entpackt.

Eine .nup enthält Basisspiel, Updates (je Version der vollständige, gepatchte Stand) und DLC, unverschlüsselt (keine
prod.keys nötig). Gelesen wird mit upstreams eigenem Reader (scripts/pack_nup.py im gebündelten nxnative-Packer), der
jede Datei gegen ihre SHA-256 prüft. Geschrieben wird lose, wie beim Entpacken eines NSP:

    <out>/exefs/, <out>/romfs/, <out>/control/control.nacp (+ icon), <out>/nspios-version.txt (bei Updates)
    <dlc_root>/<DLC-ID>/romfs/

So gelten Mods, Profile, Shader-Aufteilung und Neubau unverändert.
"""
import os, sys, threading, time
from pathlib import Path

VERSION_MARKER = 'nspios-version.txt'


def _reader(packer):
    scripts = str(Path(packer) / 'scripts')
    if scripts not in sys.path:
        sys.path.insert(0, scripts)
    import pack_nup
    return pack_nup


class Cancelled(Exception):
    pass


class _Progress:
    def __init__(self, path, cancel, total):
        self.path, self.cancel, self.total, self.done, self.last = path, cancel, total, 0, 0.0
        self.lock = threading.Lock()
        self.stopped = False

    def step(self, n, name):
        with self.lock:
            self._step(n, name)

    def _step(self, n, name):
        if self.stopped:
            raise Cancelled('cancelled')
        self.done += n
        now = time.monotonic()
        if now - self.last >= 0.25:
            self.last = now
            if self.cancel and os.path.exists(self.cancel):
                raise Cancelled('cancelled')
            if self.path:
                tmp = self.path + '.tmp'
                with open(tmp, 'w', encoding='utf-8') as f:
                    f.write('%d\t%d\t%s' % (self.done, self.total, name))
                os.replace(tmp, self.path)


class _Counting:
    """Datei-Ziel, das geschriebene Bytes meldet (pack_nup.Nup.copy schreibt blockweise)."""
    def __init__(self, f, progress, name):
        self.f, self.progress, self.name = f, progress, name

    def write(self, b):
        n = self.f.write(b)
        self.progress.step(len(b), self.name)
        return n


def _safe(name):
    s = os.fsdecode(name)
    if not s or s in ('.', '..') or '/' in s or '\\' in s or '\0' in s:
        raise ValueError('unsafe name in NUP: %r' % s)
    return s


def _walk(n, d, dst, rel, files):
    dst.mkdir(parents=True, exist_ok=True)
    for name, isdir, i in n.children(d):
        s = _safe(name)
        if isdir:
            _walk(n, i, dst / s, rel + s + '/', files)
        else:
            files.append((i, dst / s, rel + s))


def _tree(n, d, dst, progress, rel=''):
    """Ordner d des Containers lose nach dst (Inhalt gegen SHA-256 geprüft) – mehrere Dateien gleichzeitig:
    der Reader liest nur aus seiner mmap, zstd/SHA-256/Schreiben geben die GIL frei."""
    files = []
    _walk(n, d, dst, rel, files)
    files.sort(key=lambda f: -n.files[f[0]][1])   # große zuerst: am Ende wartet kein Thread auf eine einzelne große Datei

    def one(item):
        i, path, name = item
        with open(path, 'wb') as f:
            n.copy(i, _Counting(f, progress, name))

    workers = max(1, min(os.cpu_count() or 4, 6))
    if workers == 1 or len(files) < 2:
        for item in files:
            one(item)
        return
    import concurrent.futures as cf
    with cf.ThreadPoolExecutor(workers) as ex:
        futures = [ex.submit(one, item) for item in files]
        try:
            for fut in cf.as_completed(futures):
                fut.result()
        except BaseException:
            progress.stopped = True        # laufende Kopien brechen beim nächsten Block ab
            for fut in futures:
                fut.cancel()
            raise


def _info(pn, n):
    app, base, vers, dlc = pn.scan(n)
    return app, base, vers, dlc


def info(args):
    """{nup, packer} → Titel-ID, Versionen, Basis vorhanden, DLC-IDs, Name aus der NACP."""
    pn = _reader(args['packer'])
    with pn.Nup(args['nup']) as n:
        app, base, vers, dlc = _info(pn, n)
        name = None
        try:
            for k in [base] + [vers[v] for v in sorted(vers, reverse=True)]:
                if k is None:
                    continue
                raw = k.meta(say=lambda s: None).get(pn.T_NACP)
                if raw:
                    name = _nacp_name(raw)
                    if name:
                        break
        except Exception:
            name = None
        return {
            'title_id': '%016X' % app,
            'versions': sorted(vers),
            'has_base': base is not None,
            'dlc': ['%016X' % t for t in sorted(dlc)],
            'name': name or '',
        }


def _nacp_name(raw):
    # ApplicationControlProperty: 16 Titel zu 0x300 (Name 0x200, Herausgeber 0x100); Englisch (US) zuerst
    for lang in (0, 1) + tuple(range(2, 16)):
        b = raw[lang * 0x300: lang * 0x300 + 0x200].split(b'\0', 1)[0]
        if b:
            return b.decode('utf-8', 'replace').strip()
    return None


def extract(args):
    """{nup, packer, out, version (0 = Basisspiel, None = neueste), dlc_root, progress, cancel, with_dlc}
    → {title_id, version, out, dlc}. out wird als <out>.part geschrieben und erst am Ende umbenannt (macht der Aufrufer)."""
    pn = _reader(args['packer'])
    out = Path(args['out'])
    with pn.Nup(args['nup']) as n:
        app, base, vers, dlc = _info(pn, n)
        ver = args.get('version')
        ver = max(vers, default=0) if ver is None else int(ver)
        if ver and ver not in vers:
            raise ValueError('no update %d in this NUP (has: %s)' % (ver, ', '.join(map(str, sorted(vers))) or 'none'))
        k = vers[ver] if ver else base
        if k is None:
            raise ValueError('this NUP holds no base game (version 0)')
        romfs = pn.romfs_of(k, base)
        if k.exefs == pn.NO_DIR:
            raise ValueError('%s: no exefs/' % k.name)
        with_dlc = bool(args.get('with_dlc')) and args.get('dlc_root')
        total = n.tree_bytes(k.exefs) + n.tree_bytes(romfs)
        if with_dlc:
            total += sum(n.tree_bytes(p.romfs) for p in dlc.values())
        progress = _Progress(args.get('progress'), args.get('cancel'), total)

        _tree(n, k.exefs, out / 'exefs', progress, 'exefs/')
        _tree(n, romfs, out / 'romfs', progress, 'romfs/')
        control = out / 'control'
        control.mkdir(parents=True, exist_ok=True)
        pn.control(k, control, pn.app_package(n) if base is None else None, base, say=lambda s: None)
        if ver:
            (out / VERSION_MARKER).write_text('%d\n' % ver, encoding='utf-8')

        placed = []
        if with_dlc:
            root = Path(args['dlc_root'])
            for tid, p in sorted(dlc.items()):
                target = root / ('%016X' % tid)
                part = target / 'romfs.part'
                import shutil
                shutil.rmtree(part, ignore_errors=True)
                _tree(n, p.romfs, part, progress, 'dlc/%016X/' % tid)
                final = target / 'romfs'
                shutil.rmtree(final, ignore_errors=True)
                part.rename(final)
                placed.append('%016X' % tid)
        return {'title_id': '%016X' % app, 'version': ver, 'out': str(out), 'dlc': placed}
