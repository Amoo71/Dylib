"""The shader translator's text rules on all cores.

dmsh_build.py translates a shader in three steps: the translator and spirv-cross are native and run in parallel, then
about forty Python functions rewrite the Metal source (dmsh_rewrite, dmsh_entry, dmsh_reflect ...). Upstream forks worker
processes for these, because Python runs only one thread at a time; iOS cannot fork, so one core did it for all six
(Secret of the Mimic: 20,300 shaders in 14 minutes).

Python 3.12 and later can hold several interpreters in one process, each with a lock of its own, so they really run at the
same time. The rule functions are pure (text in, text and plain values out, no files, no state), so exactly these calls
move there: the arguments are pickled over, the result is pickled back, while the calling thread waits without holding the
lock. Everything else (files, cache, order of the results) stays as it is, and so do the packer's files and with them the
version of every finished shader.

When anything is in the way (no such interpreters, a call that cannot be pickled, a function that changes its arguments or
raises), the call runs here as before; so an error looks the same as without this module.
"""
import functools, importlib, importlib.util, os, pickle, sys, threading, types

MODULES = ('dmsh_rewrite', 'dmsh_entry', 'dmsh_reflect', 'dmsh_wide', 'dmsh_metalwa', 'dmsh_fetch', 'dmsh_side',
           'dmsh_pull', 'dmsh_vin', 'dmsh_atomic', 'dmsh_geometry')
MIN_TEXT = 1500   # shorter sources are done sooner than sent

# Runs in each worker interpreter. A result is (number of the call, state, value); state 0: done,
# 1: run it yourself, 2: and never ask again
WORKER = r'''
import pickle as _pickle, sys as _sys, importlib as _importlib
_mutable = (list, dict, set, bytearray)
def _work(data):
    n, path, mod, name, args, kw = _pickle.loads(data)
    if _sys.path != path: _sys.path[:] = path
    some = [a for a in (*args, *kw.values()) if isinstance(a, _mutable)]
    try:
        before = _pickle.dumps(some, 5) if some else None
        value = getattr(_importlib.import_module(mod), name)(*args, **kw)
        if some and _pickle.dumps(some, 5) != before: return _pickle.dumps((n, 2, None), 5)
    except BaseException: return _pickle.dumps((n, 1, None), 5)   # sys.exit as well: some rules end the build so
    try: return _pickle.dumps((n, 0, value), 5)
    except Exception: return _pickle.dumps((n, 2, None), 5)
'''

_inline = threading.local()   # .on: this thread runs a rule itself, so what the rule calls stays here too


class Workers:
    def __init__(self, count):
        import _interpreters, _interpqueues
        self.I, self.Q = _interpreters, _interpqueues
        self.lock, self.free, self.all, self.count = threading.Lock(), [], [], count
        self.never, self.calls, self.here, self.n = set(), 0, 0, 0
        self.tail = self._queue_args()
        self._give(self._new())   # fails here and now where this does not work

    def _new(self):
        i = self.I.create('isolated')
        try:
            q = self.Q.create(0, 0, *self.tail)
            err = self.I.exec(i, 'import _interpqueues as _q\n' + WORKER)
            if err is not None: raise RuntimeError(getattr(err, 'formatted', None) or str(err))
        except BaseException:
            self.I.destroy(i)
            raise
        self.all.append((i, q))
        return i, q

    def _queue_args(self):   # create(maxsize, fmt) and put(id, object, fmt) in the first 3.13 releases, with an unboundop later
        for tail in ((1,), ()):
            try: q = self.Q.create(0, 0, *tail)
            except TypeError: continue
            try:
                self.Q.put(q, b'x', 0, *tail)
                if self.Q.get(q)[0] == b'x': return tail
            except TypeError: continue
            finally: self.Q.destroy(q)
        raise RuntimeError('queues between interpreters are different here')

    def _take(self):
        with self.lock:
            if self.free: return self.free.pop()
            if len(self.all) >= self.count: return None
            try: return self._new()
            except Exception:   # no memory for one more: go on with those there are
                self.count = len(self.all)
                return None

    def _give(self, w):
        with self.lock: self.free.append(w)

    def run(self, mod, name, args, kw):
        """-> (True, value), or (False, None) when the caller has to do it."""
        if (mod, name) in self.never: return False, None
        with self.lock: self.n += 1; n = self.n
        try: data = pickle.dumps((n, sys.path, mod, name, args, kw), 5)
        except Exception:
            self.never.add((mod, name))
            return False, None
        w = self._take()
        if w is None: return False, None
        try:
            i, q = w
            err = self.I.exec(i, '_q.put(%d, _work(_data), 0%s)' % (q, ''.join(', %d' % t for t in self.tail)), {'_data': data})
            if err is not None:
                self.never.add((mod, name))
                return False, None
            while True:   # an answer nobody took (its caller was cancelled meanwhile) may come first
                got, state, value = pickle.loads(self.Q.get(q)[0])
                if got == n: break
        finally:
            self._give(w)
        if state == 2: self.never.add((mod, name))
        if state: return False, None
        self.calls += 1
        return True, value

    def close(self):
        with self.lock: everything, self.all, self.free = self.all, [], []
        for i, q in everything:
            for f, x in ((self.I.destroy, i), (self.Q.destroy, q)):
                try: f(x)
                except Exception: pass


def _text(args):
    for a in args:
        if isinstance(a, str) and len(a) >= MIN_TEXT: return True
    return False


def _wrap(workers, mod, name, fn):
    @functools.wraps(fn)
    def call(*args, **kw):
        if not getattr(_inline, 'on', False) and _text(args):
            done, value = workers.run(mod, name, args, kw)
            if done: return value
            workers.here += 1
        elif not _text(args): return fn(*args, **kw)
        was = getattr(_inline, 'on', False)
        _inline.on = True
        try: return fn(*args, **kw)
        finally: _inline.on = was
    return call


class _Finder:
    """Loads the rule modules as usual and puts the wrapped functions into them."""
    def __init__(self, workers): self.workers, self.busy = workers, threading.local()

    def find_spec(self, name, path=None, target=None):
        if name not in MODULES or getattr(self.busy, 'on', False): return None
        self.busy.on = True
        try: spec = importlib.util.find_spec(name)
        finally: self.busy.on = False
        if spec is None or spec.loader is None: return None
        load, workers = spec.loader.exec_module, self.workers

        class Loader:
            def create_module(self, spec): return None
            def exec_module(self, module):
                load(module)
                for n, f in list(vars(module).items()):
                    if isinstance(f, types.FunctionType) and f.__module__ == name and not n.startswith('_'):
                        setattr(module, n, _wrap(workers, name, n, f))
        spec.loader = Loader()
        return spec


class active:
    """with active(say): the rule modules imported inside use the workers."""
    def __init__(self, say=print, count=None):
        self.say, self.workers, self.finder = say, None, None
        self.count = count or min(os.cpu_count() or 4, 8) + 1   # one for each thread that finishes shaders, one for the translation beside them

    def __enter__(self):
        if os.environ.get('NSPIOS_MSL_WORKERS') == '0': return self
        try: self.workers = Workers(self.count)
        except Exception as e:
            self.say('shader text rules: on one core (%s: %s)' % (type(e).__name__, str(e)[:200]))
            return self
        self.finder = _Finder(self.workers)
        sys.meta_path.insert(0, self.finder)
        return self

    def __exit__(self, *_):
        if self.finder in sys.meta_path: sys.meta_path.remove(self.finder)
        for m in MODULES: sys.modules.pop(m, None)
        w = self.workers
        if w is None: return False
        if w.calls or w.here:
            self.say('shader text rules: %d calls on %d interpreters, %d here%s' % (
                w.calls, len(w.all), w.here, (', not sent: ' + ' '.join(sorted('.'.join(k) for k in w.never))) if w.never else ''))
        w.close()
        return False
