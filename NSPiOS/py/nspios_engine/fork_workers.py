"""Worker processes for dmsh_build.py without processes.

The shader translator finishes shaders in worker processes (fin_worker): the native part of a shader is quick, the Python
part, which rewrites the Metal source, is not, and Python runs one thread at a time. The workers are forks, which iOS does
not allow, so NSPiOS ran them as threads: one core worked for all six (Secret of the Mimic: 20,300 shaders in 14 minutes).

Python 3.13 can hold several interpreters in one process, each with a lock of its own. Such an interpreter takes the place of
a fork here: it gets the script's functions (compiled from the same file) and a copy of its variables at the moment where
the script would fork, and the shader cache by the script's own route for forked workers (shader_cache.Served / Remote), over
a socket pair. The packer's files stay as they are, and with them the version of every finished shader.

Pool stands in for concurrent.futures.ProcessPoolExecutor when dmsh_build.py makes it. When anything does not work, the
script fails, `failed` says why, and packer._run_python runs it again with threads (what is finished is in the cache).
"""
import ast
import concurrent.futures as cf
import os, pickle, queue, socket, struct, symtable, sys, threading, types

SCRIPT = 'dmsh_build.py'
failed = []   # why the workers of the running script did not work


def wanted():
    """Whether this Python can do it at all."""
    if os.environ.get('NSPIOS_FORK_WORKERS') == '0': return False
    try: import _interpreters, _interpqueues   # noqa: F401
    except ImportError: return False
    return True


def ours(initializer):
    g = getattr(initializer, '__globals__', None)
    return bool(g) and getattr(initializer, '__name__', '') == 'worker_start' and os.path.basename(str(g.get('__file__'))) == SCRIPT


class Conn:
    """What multiprocessing.Pipe() ends offer, over a socket's descriptor (iOS has no _multiprocessing)."""
    def __init__(self, fd): self.fd = fd

    def send(self, obj):
        data = pickle.dumps(obj, 5); data = memoryview(struct.pack('<Q', len(data)) + data)
        while data: data = data[os.write(self.fd, data):]

    def _read(self, n):
        out = bytearray()
        while len(out) < n:
            part = os.read(self.fd, min(n - len(out), 1 << 20))
            if not part: raise EOFError
            out += part
        return bytes(out)

    def recv(self): return pickle.loads(self._read(struct.unpack('<Q', self._read(8))[0]))
    def close(self): pass   # the pool closes both ends once its interpreters are gone


_LOCK, _RLOCK = type(threading.Lock()), type(threading.RLock())


class _Pickler(pickle.Pickler):
    """The script's variables: its functions, modules, locks and the shader cache by name, all else by value."""
    def __init__(self, file, g, store):
        super().__init__(file, 5)
        self.g, self.store = g, store

    def persistent_id(self, o):
        if o is self.store: return 'store', None
        if isinstance(o, types.ModuleType):
            if sys.modules.get(o.__name__) is not o: raise pickle.PicklingError('module ' + o.__name__)
            return 'module', o.__name__
        if isinstance(o, _LOCK): return 'lock', None
        if isinstance(o, _RLOCK): return 'rlock', None
        if isinstance(o, types.FunctionType) and o.__globals__ is self.g:
            if self.g.get(o.__name__) is not o: raise pickle.PicklingError('function ' + o.__qualname__)
            return 'function', o.__name__
        return None


def bare(node):
    """A function without its annotations: they are evaluated when it is defined, and name things no worker has."""
    for n in ast.walk(node):
        if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)): n.returns = None
        elif isinstance(n, ast.arg): n.annotation = None
    return node


def needs(g, *starts):
    """The global names that these functions of the script and all functions they call read."""
    with open(g['__file__'], encoding='utf-8') as f: source = f.read()
    defs = {n.name: n for n in ast.parse(source).body if isinstance(n, (ast.FunctionDef, ast.ClassDef))}
    tables = {t.get_name(): t for t in symtable.symtable(source, g['__file__'], 'exec').get_children()}

    def read(t):
        names = {s.get_name() for s in t.get_symbols() if s.is_global()}
        for c in t.get_children(): names |= read(c)
        return names

    def when_defined(node):   # defaults and decorators are read where the function is defined
        parts = [] if isinstance(node, ast.ClassDef) else [*node.args.defaults, *(d for d in node.args.kw_defaults if d)]
        return {n.id for p in [*parts, *node.decorator_list] for n in ast.walk(p) if isinstance(n, ast.Name)}

    seen, todo = set(), list(starts)
    while todo:
        name = todo.pop()
        if name in seen: continue
        seen.add(name)
        if name in defs: todo += (read(tables[name]) | when_defined(bare(defs[name]))) & set(g)
    return seen


def _dump(value, g, store):
    import io
    f = io.BytesIO(); _Pickler(f, g, store).dump(value)
    return f.getvalue()


# In a worker's interpreter, once: _boot(data) builds the script there and returns what is wrong with it ('' = nothing)
WORKER = r'''
import _interpqueues, ast, builtins, importlib, io, os, pickle, sys, threading, traceback, types
_g = {}
class _Loader(pickle.Unpickler):
    store = None
    def persistent_load(self, pid):
        kind, name = pid
        if kind == 'store': return _Loader.store
        if kind == 'module': return importlib.import_module(name)
        if kind == 'lock': return threading.Lock()
        if kind == 'rlock': return threading.RLock()
        return lambda *a, **k: _g[name](*a, **k)   # the script's functions come after its variables
def _load(data): return _Loader(io.BytesIO(data)).load()
def _boot(data):
    boot = pickle.loads(data)
    sys.path[:] = boot['path']; sys.argv[:] = boot['argv']
    from nspios_engine import packer, fork_workers
    packer._install()
    side = None
    if boot['nometal']:   # as its main part does it (nometal_run.py)
        side = importlib.import_module('nometal_run'); import subprocess
        subprocess.run = side.run
        if not side.tools(): subprocess.Popen = side._ShimPopen
        side.patch_side_libraries()
    globals()['_side'] = side
    import shader_cache
    _Loader.store = shader_cache.Remote(fork_workers.Conn(boot['fd']), boot['v2'], boot['resets'])
    if boot['try']:   # which variables arrive one by one: the others are left out for every worker
        bad = []
        for name, one in boot['try'].items():
            try: _load(one)
            except Exception as e: bad.append(name)
        return bad
    _g.update({'__name__': 'dmsh_build_worker', '__file__': boot['file'], '__builtins__': builtins})
    _g.update(_load(boot['vars']))
    with open(boot['file'], encoding='utf-8') as f: tree = ast.parse(f.read(), boot['file'])
    tree.body = [fork_workers.bare(n) for n in tree.body if isinstance(n, (ast.FunctionDef, ast.ClassDef)) and n.name in boot['needs']]
    exec(compile(tree, boot['file'], 'exec'), _g)
    _g['pread'] = lambda fd, n, off: os.pread(fd, n, off)   # the descriptors are shared: no seek of another worker in between
    class Served:
        def worker(self): return _Loader.store
    _g['SERVED'] = Served()
    _g['worker_start']()
    return ''
def _work(data):
    n, args = pickle.loads(data)
    said, was = io.StringIO(), (sys.stdout, sys.stderr)
    sys.stdout = sys.stderr = said
    try:
        value, err = _g['fin_worker'](*args), None
    except BaseException: value, err = None, traceback.format_exc()
    finally: sys.stdout, sys.stderr = was
    keys, dirs = (sorted(_side.SIDE_KEYS), sorted(_side.SIDE_DIRS)) if _side else ([], [])
    if _side: _side.SIDE_KEYS.clear(); _side.SIDE_DIRS.clear()
    return pickle.dumps((n, value, err, said.getvalue(), keys, dirs), 5)
def _answer(q, tail, f, data):
    try: out = f(data)
    except BaseException: out = 'worker: ' + traceback.format_exc()
    _interpqueues.put(q, out if isinstance(out, bytes) else pickle.dumps(out, 5), 0, *tail)
'''


class Pool:
    """The part of ProcessPoolExecutor that dmsh_build.py uses: submit, shutdown."""
    def __init__(self, count, initializer):
        import _interpreters, _interpqueues
        self.I, self.Q, self.g = _interpreters, _interpqueues, initializer.__globals__
        self.idle, self.workers, self.lock, self.n, self.closed = queue.LifoQueue(), [], threading.Lock(), 0, False
        failed.clear()
        count = max(1, min(count, len(self.g.get('keys') or ()) // 12 + 1))   # an interpreter takes a moment to start
        try: self._start(count)
        except BaseException as e:
            failed.append('%s: %s' % (type(e).__name__, e))
            self.close()
            raise
        self.threads = cf.ThreadPoolExecutor(count, thread_name_prefix='dmsh-worker')
        live.append(self)
        print('NSPiOS: %d shader workers, each with a Python interpreter of its own' % count, flush=True)

    def _start(self, count):
        g, self.tail = self.g, self._queue_args()
        nometal = sys.modules['subprocess'].run.__globals__
        self.side = nometal if os.path.basename(str(nometal.get('__file__'))) == 'nometal_run.py' else None
        store, one = g['STORE'], {}
        need = needs(g, 'fin_worker', 'worker_start')
        for name in sorted(need & set(g)):   # only what the workers read: the script's tables are large
            value = g[name]
            if name in ('STORE', 'SERVED') or name.startswith('__') or isinstance(value, types.FunctionType) and value.__globals__ is g: continue
            try: one[name] = _dump(value, g, store)
            except Exception as e: raise RuntimeError('the workers would miss %s (%s)' % (name, str(e)[:200])) from None
        boot = {'path': sys.path, 'argv': sys.argv, 'file': g['__file__'], 'nometal': bool(self.side), 'v2': store.v2, 'resets': store.resets, 'needs': need, 'try': one}
        # One after another, before any of them runs: two interpreters made at the same moment can fail in Python's own start-up
        for _ in range(count): self._create()
        w = self._load(self.workers[0])
        bad = self._call(w, '_boot', self._boot_data(w, boot))   # whether each arrives, by name
        if bad: raise RuntimeError('the workers would miss ' + ', '.join(bad) if isinstance(bad, list) else str(bad)[-1500:])
        boot.update({'try': None, 'vars': _dump({n: g[n] for n in one} | {'STORE': store}, g, store)})   # in one piece: what two variables share stays shared
        def ready(v):
            if v is not w: self._load(v)
            err = self._call(v, '_boot', self._boot_data(v, boot))
            if err: raise RuntimeError(str(err)[-1500:])
            self.idle.put(v)
        with cf.ThreadPoolExecutor(count) as ex: list(ex.map(ready, self.workers))

    def _boot_data(self, w, boot): return pickle.dumps({**boot, 'fd': w['fd']}, 5)

    def _queue_args(self):   # (maxsize, fmt) in the first 3.13 releases, with an unboundop later
        for tail in ((1,), ()):
            try: q = self.Q.create(0, 0, *tail)
            except TypeError: continue
            try:
                self.Q.put(q, b'x', 0, *tail)
                if self.Q.get(q)[0] == b'x': return tail
            except TypeError: continue
            finally: self.Q.destroy(q)
        raise RuntimeError('queues between interpreters are different here')

    def _create(self):
        here, there = socket.socketpair()
        for s in (here, there):
            for opt in (socket.SO_SNDBUF, socket.SO_RCVBUF):
                try: s.setsockopt(socket.SOL_SOCKET, opt, 1 << 20)
                except OSError: pass
        w = {'here': here, 'there': there, 'fd': there.fileno(), 'id': self.I.create('isolated'), 'q': self.Q.create(0, 0, *self.tail)}
        self.workers.append(w)

    def _load(self, w):
        err = self.I.exec(w['id'], 'import sys\nsys.path[:] = %r\n' % (sys.path,) + WORKER)
        if err is not None: raise RuntimeError(getattr(err, 'formatted', None) or str(err))
        served = self.g['SERVED']   # answers this worker's calls to the shader cache, as for a forked one
        w['serve'] = threading.Thread(target=served._serve, args=(Conn(w['here'].fileno()),), daemon=True); w['serve'].start()
        return w

    def _call(self, w, f, data):
        err = self.I.exec(w['id'], '_answer(%d, %r, %s, _data)' % (w['q'], self.tail, f), {'_data': data})
        if err is not None: raise RuntimeError(getattr(err, 'formatted', None) or str(err))
        return pickle.loads(self.Q.get(w['q'])[0])

    def _run(self, args):
        with self.lock: self.n += 1; n = self.n
        data = pickle.dumps((n, args), 5)
        w = self.idle.get()
        try:
            out = self._call(w, '_work', data)
            while isinstance(out, tuple) and out[0] != n: out = pickle.loads(self.Q.get(w['q'])[0])   # of a call that was broken off
        except BaseException as e:
            failed.append('%s: %s' % (type(e).__name__, e))
            raise
        finally: self.idle.put(w)
        if not isinstance(out, tuple) or out[2]:
            failed.append(str(out if not isinstance(out, tuple) else out[2])[-1500:])
            raise RuntimeError(failed[-1])
        _, value, _, said, keys, dirs = out
        if said: sys.stdout.write(said)
        if self.side:
            with self.lock: self.side['SIDE_KEYS'].update(keys); self.side['SIDE_DIRS'].update(dirs)
        return value

    def submit(self, fn, *args):
        if fn is not self.g.get('fin_worker'): return self.threads.submit(fn, *args)   # the script's first call only starts the workers
        return self.threads.submit(self._run, args)

    def shutdown(self, wait=True, *, cancel_futures=False):
        if getattr(self, 'threads', None): self.threads.shutdown(wait=True, cancel_futures=cancel_futures)
        self.close()

    def close(self):
        with self.lock:
            if self.closed: return
            self.closed = True
        if self in live: live.remove(self)
        for w in self.workers:
            for f, x in ((self.I.destroy, w['id']), (self.Q.destroy, w['q'])):
                try: f(x)
                except Exception: pass
            w['there'].close()   # ends the thread that answers its calls
            if 'serve' in w: w['serve'].join(5)
            w['here'].close()


live = []   # pools that are not shut down: a build that was cancelled


def clean_up():
    for p in list(live): p.shutdown(cancel_futures=True)
