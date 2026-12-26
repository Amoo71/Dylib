"""On-device packer: runs nxn_pack.py (ns2ios-shell) in the embedded interpreter.

iOS does not allow subprocesses. The packer however starts its steps as `[python, script.py, ...]` and calls
spirv-cross. Both are redirected here: Python scripts run in the same interpreter (like a process of their own:
own argv/env/cwd/output, freshly imported helper modules), spirv-cross runs in NSPiOSNative.framework.
"""
import contextlib, io, json, os, runpy, signal, subprocess, sys, traceback
from pathlib import Path

# sys.executable stays unchanged: Python on iOS finds its native modules (frameworks) relative to it.
# The packer calls `[sys.executable, script.py, ...]`; exactly that is recognised and run in the interpreter.
SPIRV = '/nspios/bin/spirv-cross'   # SPIRV_CROSS for the shader tools (_install creates a real placeholder file)

_installed = False
_real_run = subprocess.run


class Packed(Exception):
    pass


class _Exec(BaseException):
    """os.exec* in an embedded 'process': command and environment for the restart."""
    def __init__(self, argv, env):
        super().__init__(argv)
        self.argv, self.env = argv, env


class _Result:
    """What Pool.apply_async/map_async return, on top of a future."""
    def __init__(self, future, one=True):
        self._f, self._one = future, one

    def get(self, timeout=None):
        return self._f.result(timeout)

    def wait(self, timeout=None):
        import concurrent.futures as cf
        cf.wait([self._f], timeout)

    def ready(self):
        return self._f.done()

    def successful(self):
        return self._f.done() and self._f.exception() is None


class ThreadPoolAsMPPool:
    """multiprocessing.Pool with threads: same calls, same order of the results."""
    def __init__(self, processes=None, initializer=None, initargs=(), maxtasksperchild=None, context=None):
        import concurrent.futures as cf
        self._ex = cf.ThreadPoolExecutor(max_workers=processes or int(os.environ.get('J', '4')),
                                         initializer=initializer, initargs=initargs)
        self._closed = False

    def apply(self, func, args=(), kwds={}):
        return self._ex.submit(func, *args, **kwds).result()

    def apply_async(self, func, args=(), kwds={}, callback=None, error_callback=None):
        f = self._ex.submit(func, *args, **kwds)
        if callback or error_callback:
            def done(fut):
                e = fut.exception()
                if e is None:
                    if callback: callback(fut.result())
                elif error_callback:
                    error_callback(e)
            f.add_done_callback(done)
        return _Result(f)

    def map(self, func, iterable, chunksize=None):
        return list(self._ex.map(func, iterable))

    def map_async(self, func, iterable, chunksize=None, callback=None, error_callback=None):
        items = list(iterable)
        return self.apply_async(self.map, (func, items),
                                callback=callback, error_callback=error_callback)

    def imap(self, func, iterable, chunksize=1):
        return self._ex.map(func, iterable)

    def imap_unordered(self, func, iterable, chunksize=1):
        import concurrent.futures as cf
        fs = [self._ex.submit(func, x) for x in iterable]
        return (f.result() for f in cf.as_completed(fs))

    def starmap(self, func, iterable, chunksize=None):
        return [r for r in self._ex.map(lambda a: func(*a), iterable)]

    def starmap_async(self, func, iterable, chunksize=None, callback=None, error_callback=None):
        items = list(iterable)
        return self.apply_async(self.starmap, (func, items), callback=callback, error_callback=error_callback)

    def close(self):
        self._closed = True

    def terminate(self):
        self._ex.shutdown(wait=False, cancel_futures=True)

    def join(self):
        self._ex.shutdown(wait=True)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.terminate()   # like multiprocessing.Pool: __exit__ ends the pool


_clonefile = None


def _clone(src, dst):
    """APFS clonefile(2) for a regular file (iOS/macOS); False if it does not work (it is then copied normally)."""
    global _clonefile
    if _clonefile is None:
        try:
            import ctypes
            fn = ctypes.CDLL(None, use_errno=True).clonefile
            fn.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
            fn.restype = ctypes.c_int
            _clonefile = fn
        except (OSError, AttributeError):
            _clonefile = False
    if not _clonefile:
        return False
    try:
        real = os.path.realpath(src)
        if not os.path.isfile(real) or os.path.isdir(dst):
            return False
        if os.path.lexists(dst):
            os.remove(dst)
        return _clonefile(os.fsencode(real), os.fsencode(dst), 0) == 0
    except OSError:
        return False


def _is_romfs(src, dst):
    return any(os.path.basename(os.path.normpath(os.fspath(p))) == 'romfs' or os.sep + 'romfs' + os.sep in os.fspath(p)
               for p in (src, dst))


def _link_tree(src, dst, symlinks, dirs_exist_ok, copy_one):
    """shutil.copytree for a RomFS: every file as a hard link, several threads.

    copytree went file by file through realpath, lexists, isdir and link (about ten system calls per file, one after another):
    13 s for Outlast 2 alone. Here scandir already says what a real file is; one link() per file is left."""
    from concurrent.futures import ThreadPoolExecutor
    pairs, dirs, stack = [], [], [(src, dst)]
    while stack:
        a, b = stack.pop()
        os.makedirs(b, exist_ok=dirs_exist_ok or b != dst)
        dirs.append((a, b))
        with os.scandir(a) as it:
            for e in it:
                t = os.path.join(b, e.name)
                if e.is_symlink():
                    if symlinks:
                        if os.path.lexists(t):
                            os.remove(t)
                        os.symlink(os.readlink(e.path), t)
                        continue
                    if e.is_dir():
                        stack.append((os.path.realpath(e.path), t))
                        continue
                    pairs.append((os.path.realpath(e.path), t))
                elif e.is_dir():
                    stack.append((e.path, t))
                else:
                    pairs.append((e.path, t))

    def link(part):
        for a, t in part:
            try:
                os.link(a, t)
            except OSError:         # already there, another volume …: the thorough way
                copy_one(a, t)
    parts = [pairs[i:i + 256] for i in range(0, len(pairs), 256)]
    if len(parts) > 1:
        with ThreadPoolExecutor(4) as ex:
            list(ex.map(link, parts))
    else:
        for part in parts:
            link(part)
    import shutil
    for a, b in reversed(dirs):
        try:
            shutil.copystat(a, b)
        except OSError:
            pass
    return dst


def _make_spirv_stub():
    """Placeholder file for spirv-cross: tool checks (which, fingerprint by file hash) need a real
    file. It is never executed; _run redirects calls of this path to NSPiOSNative.framework."""
    global SPIRV
    import tempfile
    from . import native
    d = os.path.join(tempfile.gettempdir(), 'nspios-bin')
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, 'spirv-cross')
    body = '#!/bin/sh\n# spirv-cross %s\n' % native.REVISION
    try:
        with open(path) as f:
            same = f.read() == body
    except OSError:
        same = False
    if not same:
        with open(path, 'w') as f:
            f.write(body)
    try:
        os.chmod(path, 0o755)
    except OSError:
        pass
    SPIRV = path


def _install():
    """Once: redirect subprocesses, make signals tolerant, set the environment."""
    global _installed
    if _installed:
        return
    _installed = True
    _make_spirv_stub()
    os.environ['SPIRV_CROSS'] = SPIRV
    os.environ['DM_REWRITE_J'] = '1'       # no fork workers (not possible on iOS)
    os.environ['DMSH_PROCS'] = '0'         # dmsh_build.py: finish shaders in threads instead of processes
    os.environ['NXN_METAL_TOOLS'] = 'off'  # no Metal compiler: sources go into the package, the device compiles them on the first start
    os.environ['NSPIOS_ONE_LIBRARY'] = '1' # reflection without entry_u_side (no <key>_bx, see scripts/patch_vendor.py)
    # threads for translation/spirv-cross: all cores (the translator now runs in parallel, see native.dmsh_xlate)
    os.environ.setdefault('J', str(max(2, min(os.cpu_count() or 4, 8))))
    # dmsh_build.py gets J = JT (nxn_pack XLATE_JOBS): used to be fixed at 4 although the translator runs in parallel; now like J
    os.environ.setdefault('JT', os.environ['J'])

    # Process pools (shader_split.py and others) → thread pools: iOS starts no extra processes.
    import concurrent.futures as cf

    class ThreadPoolAsProcessPool(cf.ThreadPoolExecutor):
        def __new__(cls, max_workers=None, mp_context=None, initializer=None, initargs=(), **_):
            from nspios_engine import fork_workers   # dmsh_build.py's forked workers: interpreters of their own
            if initializer is not None and fork_workers.ours(initializer):
                return fork_workers.Pool(max_workers or 4, initializer)   # not of this class: __init__ below does not run
            return super().__new__(cls)

        def __init__(self, max_workers=None, mp_context=None, initializer=None, initargs=(), **_):
            super().__init__(max_workers=max_workers or int(os.environ.get('J', '4')),
                             initializer=initializer, initargs=initargs)
    cf.ProcessPoolExecutor = ThreadPoolAsProcessPool

    # multiprocessing.Pool (c1_guard.py, patch_nso.py) → threads. multiprocessing.pool.ThreadPool would not work either:
    # it creates process locks internally, and _multiprocessing for those is missing on iOS.
    import multiprocessing, multiprocessing.context
    from . import mp_threads
    mp_threads.install(ThreadPoolAsMPPool)

    # The workers share (as threads) the file objects of the module-level caches (shader_split._PAKS …):
    # seek+read must apply per thread, otherwise they read each other's wrong blocks (shared_files.py)
    from . import shared_files
    shared_files.install()

    # os.execv*/execve: a script that restarts itself (patch_nso.py with large code) would replace NSPiOS.
    # Instead the 'process' stops and _run_python runs the new command in the interpreter.
    def exec_instead(path, argv, env=None):
        raise _Exec(list(argv), dict(env) if env is not None else None)
    for name in ('execv', 'execve', 'execvp', 'execvpe'):
        setattr(os, name, exec_instead)

    real_signal = signal.signal

    def tolerant_signal(sig, handler):
        try:
            return real_signal(sig, handler)
        except ValueError:                  # not in the main thread: there are no signals here anyway
            return None
    signal.signal = tolerant_signal

    # Hard-link RomFS files instead of copying: the packer otherwise copies an unpacked RomFS completely into the app
    # (gigabytes twice). Only files under .../romfs/, which nothing changes in place afterwards.
    import shutil
    real_copy2 = shutil.copy2

    def link_or_copy2(src, dst, *, follow_symlinks=True):
        s = os.fspath(src)
        marker = os.sep + 'romfs' + os.sep
        if marker in s or marker in os.fspath(dst):
            target = os.path.join(dst, os.path.basename(s)) if os.path.isdir(dst) else os.fspath(dst)
            try:
                if os.path.lexists(target):
                    os.remove(target)
                os.link(os.path.realpath(s), target)
                return target
            except OSError:
                pass
        # Otherwise: APFS clone (instant, no storage used twice, copy on change, so safe for everything)
        target = os.path.join(dst, os.path.basename(s)) if os.path.isdir(dst) else os.fspath(dst)
        if _clone(s, target):
            try:
                shutil.copystat(s, target, follow_symlinks=follow_symlinks)
            except OSError:
                pass
            return target
        return real_copy2(src, dst, follow_symlinks=follow_symlinks)
    shutil.copy2 = link_or_copy2

    real_copyfile = shutil.copyfile

    def clone_copyfile(src, dst, *, follow_symlinks=True):
        if _clone(os.fspath(src), os.fspath(dst)):
            return dst
        return real_copyfile(src, dst, follow_symlinks=follow_symlinks)
    shutil.copyfile = clone_copyfile

    # copytree already binds copy2 as a default value when it is defined, so redirect it there too
    real_copytree = shutil.copytree

    def copytree(src, dst, symlinks=False, ignore=None, copy_function=None,
                 ignore_dangling_symlinks=False, dirs_exist_ok=False):
        if copy_function is None or copy_function is real_copy2:
            copy_function = link_or_copy2
            if ignore is None and _is_romfs(src, dst):
                return _link_tree(os.fspath(src), os.fspath(dst), symlinks, dirs_exist_ok, link_or_copy2)
        return real_copytree(src, dst, symlinks, ignore, copy_function, ignore_dangling_symlinks, dirs_exist_ok)
    shutil.copytree = copytree

    # spirv-cross is not a program in the PATH but runs inside the process: point the packer's search to it
    real_which = shutil.which

    def which(cmd, mode=os.F_OK | os.X_OK, path=None):
        if os.path.basename(str(cmd)).lower() in ('spirv-cross', 'spirv-cross.exe'):
            return SPIRV
        return real_which(cmd, mode, path)
    shutil.which = which

    subprocess.run = _run
    subprocess.call = lambda *a, **k: _run(*a, **k).returncode
    subprocess.check_call = lambda *a, **k: _run(*a, check=True, **k).returncode
    subprocess.check_output = lambda *a, **k: _run(*a, check=True, stdout=subprocess.PIPE, **k).stdout

    subprocess.Popen = _InProcessPopen

    # concurrent.futures.process cannot be loaded without _multiprocessing, but scripts catch
    # cf.process.BrokenProcessPool (dmsh_build.py). A small replacement module with that name is enough.
    import types
    proc_mod = types.ModuleType('concurrent.futures.process')
    proc_mod.BrokenProcessPool = type('BrokenProcessPool', (cf.BrokenExecutor,), {})
    proc_mod.ProcessPoolExecutor = ThreadPoolAsProcessPool
    sys.modules['concurrent.futures.process'] = proc_mod
    cf.process = proc_mod


class _InProcessPopen:
    """subprocess.Popen without a process: the command runs through _run at the first communicate()/wait()/read
    (Python scripts in the interpreter, spirv-cross and dmsh_xlate natively, small Unix commands re-created)."""

    def __new__(cls, args, *a, **k):
        # gamedec (the game's Oodle decoder): runs natively inside the process and answers requests continuously
        if argv_ok(args) and os.path.basename(_argv(args)[0]).lower() in ('gamedec', 'gamedec.exe'):
            from . import gamedec
            return gamedec.Popen(args, *a, **k)
        return super().__new__(cls)

    def __init__(self, args, bufsize=-1, executable=None, stdin=None, stdout=None, stderr=None, preexec_fn=None,
                 close_fds=True, shell=False, cwd=None, env=None, universal_newlines=None, startupinfo=None,
                 creationflags=0, restore_signals=True, start_new_session=False, pass_fds=(), *, text=None,
                 encoding=None, errors=None, **_):
        self.args = args
        self._kw = dict(stdin=stdin, stdout=stdout, stderr=stderr, cwd=cwd, env=env, text=text, encoding=encoding,
                        errors=errors, universal_newlines=universal_newlines)
        self._text = bool(text or encoding or errors or universal_newlines)
        self.returncode = None
        self.pid = os.getpid()
        self._out = self._err = None
        self._input = b'' if not self._text else ''
        # stdin=PIPE: what is written goes in as input when it runs
        self.stdin = self._Writer(self) if stdin == subprocess.PIPE else None
        if not argv_ok(args):
            raise FileNotFoundError('NSPiOS: empty command')
        prog = _argv(args)[0]
        base = os.path.basename(prog).lower()
        if not (prog == sys.executable or base.startswith('python') or prog == SPIRV
                or base in ('dmsh_xlate', 'dmsh_xlate.exe', 'spirv-cross', 'spirv-cross.exe')
                or base in ('zstd', 'zstd.exe', 'unzstd', 'zstdcat', 'cp', 'xattr', 'sysctl', 'which', 'uname', 'true', 'false', 'ln')):
            raise FileNotFoundError(f'NSPiOS: the program {prog!r} is not available on iOS')

    class _Writer:
        def __init__(self, owner): self.owner = owner
        def write(self, data): self.owner._input += data; return len(data)
        def flush(self): pass
        def close(self): pass

    def _execute(self):
        if self.returncode is not None:
            return
        kw = dict(self._kw)
        kw.pop('stdin', None)
        r = _run(self.args, input=self._input or None, **kw)
        self.returncode = r.returncode
        self._out, self._err = r.stdout, r.stderr

    def communicate(self, input=None, timeout=None):
        if input:
            self._input += input
        self._execute()
        return self._out, self._err

    def wait(self, timeout=None):
        self._execute()
        return self.returncode

    def poll(self):
        return self.returncode

    def _stream(self, data):
        import io
        if data is None:
            return None
        return io.StringIO(data) if isinstance(data, str) else io.BytesIO(data)

    @property
    def stdout(self):
        if self._kw.get('stdout') != subprocess.PIPE:
            return None
        self._execute()
        return self._stream(self._out)

    @property
    def stderr(self):
        if self._kw.get('stderr') != subprocess.PIPE:
            return None
        self._execute()
        return self._stream(self._err)

    def kill(self):
        if self.returncode is None:
            self.returncode = -9

    terminate = kill

    def send_signal(self, sig):
        pass

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        if self.returncode is None and not exc[0]:
            self._execute()
        return False


def argv_ok(cmd):
    return bool(cmd) if isinstance(cmd, (list, tuple)) else bool(str(cmd).strip())


def _argv(cmd):
    if isinstance(cmd, (list, tuple)):
        return [os.fspath(c) if not isinstance(c, str) else c for c in cmd]
    return str(cmd).split()


def _run(cmd, *args, stdin=None, input=None, stdout=None, stderr=None, capture_output=False, cwd=None, env=None,
         text=None, encoding=None, errors=None, universal_newlines=None, check=False, timeout=None, **_):
    argv = _argv(cmd)
    if not argv:
        raise FileNotFoundError('empty command')
    prog = argv[0]
    base = os.path.basename(prog).lower()
    as_text = bool(text or encoding or errors or universal_newlines)
    if capture_output:
        stdout = stderr = subprocess.PIPE

    if prog == sys.executable or base.startswith('python'):
        rc, out, err = _run_python(argv[1:], cwd, env, stdout, stderr)
    elif base in ('dmsh_xlate', 'dmsh_xlate.exe'):
        from nspios_engine import native
        rc, out, err = native.dmsh_xlate(argv[1:])
        for text, target in ((out, stdout), (err, stderr)):
            if text and target not in (subprocess.PIPE, None) and hasattr(target, 'write'):
                target.write(text)
        if stdout is None and out:
            sys.stdout.write(out)
        if stderr is None and err:
            sys.stderr.write(err)
    elif prog == SPIRV or base in ('spirv-cross', 'spirv-cross.exe'):
        from nspios_engine import native
        rc, out = native.spirv_cross(argv[1:])
        err = ''
        if stdout not in (subprocess.PIPE, None) and hasattr(stdout, 'write'):
            stdout.write(out); out = ''
        elif stdout is None:
            sys.stdout.write(out); out = ''
    else:
        res = _builtin_tool(base, argv, input, cwd)
        if res is None:
            raise FileNotFoundError(f'NSPiOS: the program {prog!r} is not available on iOS')
        rc, out, err = res
        out = _deliver(out, stdout, sys.stdout, stdout)
        err = _deliver(err, stderr, sys.stderr, stdout)

    if not as_text:
        out = out.encode() if isinstance(out, str) else out
        err = err.encode() if isinstance(err, str) else err
    result = subprocess.CompletedProcess(argv, rc,
                                         out if stdout == subprocess.PIPE else None,
                                         err if stderr == subprocess.PIPE else None)
    if check and rc:
        raise subprocess.CalledProcessError(rc, argv, result.stdout, result.stderr)
    return result


def _deliver(data, target, console, stdout_target):
    """Output of a built-in command to where a real process would have written it. → what stays in PIPE."""
    if not data or target == subprocess.PIPE:
        return data
    if target == subprocess.STDOUT:
        target = stdout_target
        if target == subprocess.PIPE:
            return data
    if target == subprocess.DEVNULL:
        return b'' if isinstance(data, bytes) else ''
    if target is None:
        target = console
    if isinstance(target, int):
        os.write(target, data if isinstance(data, bytes) else data.encode())
    else:
        try:
            target.write(data)
        except TypeError:
            target.write(data.decode(errors='replace') if isinstance(data, bytes) else data.encode())
    return b'' if isinstance(data, bytes) else ''


def _builtin_tool(base, argv, input, cwd):
    """Small Unix commands the packer calls, re-created inside the process. → (rc, stdout, stderr) or None."""
    import shutil
    here = lambda p: p if os.path.isabs(p) or not cwd else os.path.join(cwd, p)
    opts = [a for a in argv[1:] if a.startswith('-')]
    args = [a for a in argv[1:] if not a.startswith('-')]
    if base in ('zstd', 'zstd.exe', 'unzstd', 'zstdcat'):
        decomp = base != 'zstd' or any(o in ('-d', '--decompress') or (not o.startswith('--') and 'd' in o[1:]) for o in opts)
        to_stdout = base == 'zstdcat' or input is not None or any(o == '--stdout' or (not o.startswith('--') and 'c' in o[1:]) for o in opts)
        out_name = None
        if '-o' in argv[1:]:
            i = argv.index('-o')
            out_name = argv[i + 1] if i + 1 < len(argv) else None
            args = [a for a in args if a != out_name]
        level = next((int(o[1:]) for o in opts if o[1:].isdigit()), 3)
        from backports import zstd as z
        try:
            data = bytes(input) if input is not None else b''.join(open(here(a), 'rb').read() for a in args)
            res = z.decompress(data) if decomp else z.compress(data, level=level)
            if out_name:
                with open(here(out_name), 'wb') as f:
                    f.write(res)
                return 0, b'', ''
            if to_stdout or not args:
                return 0, res, ''
            for a in args:                                # file -> file.zst / file.zst -> file
                src = open(here(a), 'rb').read()
                dst = (a[:-4] if a.endswith('.zst') else a + '.out') if decomp else a + '.zst'
                with open(here(dst), 'wb') as f:
                    f.write(z.decompress(src) if decomp else z.compress(src, level=level))
            return 0, b'', ''
        except (z.ZstdError, OSError, ValueError) as e:
            return 1, b'', 'zstd: %s\n' % e
    if base == 'cp':
        if len(args) < 2:
            return 1, '', 'cp: missing operand\n'
        srcs, dst = [here(a) for a in args[:-1]], here(args[-1])
        recursive = any(o in ('-R', '-r', '-a') or ('R' in o and not o.startswith('--')) for o in opts)
        try:
            for src in srcs:
                target = os.path.join(dst, os.path.basename(src.rstrip('/'))) if os.path.isdir(dst) else dst
                if os.path.isdir(src):
                    if not recursive:
                        return 1, '', 'cp: %s is a directory\n' % src
                    shutil.copytree(src, target, symlinks=True, dirs_exist_ok=True)
                else:
                    shutil.copy2(src, target)
            return 0, '', ''
        except OSError as e:
            return 1, '', 'cp: %s\n' % e
    if base == 'xattr':
        return 1, '', 'xattr: no such xattr\n'            # iOS files carry no packer attributes
    if base == 'sysctl':
        name = args[0] if args else ''
        val = {'hw.optional.arm64': '1', 'hw.ncpu': str(os.cpu_count() or 4), 'hw.logicalcpu': str(os.cpu_count() or 4),
               'hw.physicalcpu': str(os.cpu_count() or 4), 'hw.perflevel0.physicalcpu': str(os.cpu_count() or 4)}.get(name)
        if val is None and name == 'hw.memsize':
            try:
                val = str(os.sysconf('SC_PAGE_SIZE') * os.sysconf('SC_PHYS_PAGES'))
            except (ValueError, OSError, AttributeError):
                val = str(6 << 30)
        if val is None:
            return 1, '', 'sysctl: unknown oid %r\n' % name
        return 0, (val if '-n' in opts else '%s: %s' % (name, val)) + '\n', ''
    if base == 'which':
        hits = [shutil.which(a) for a in args]
        return (0 if hits and all(hits) else 1), ''.join(h + '\n' for h in hits if h), ''
    if base == 'uname':
        return 0, ('arm64' if '-m' in opts or '-p' in opts else 'Darwin') + '\n', ''
    if base == 'true':
        return 0, '', ''
    if base == 'false':
        return 1, '', ''
    if base == 'ln':
        if len(args) != 2:
            return 1, '', 'ln: usage\n'
        try:
            dst = here(args[1])
            if os.path.isdir(dst) and not os.path.islink(dst):
                dst = os.path.join(dst, os.path.basename(args[0]))
            if '-f' in ''.join(opts) and os.path.lexists(dst):
                os.unlink(dst)
            (os.symlink if 's' in ''.join(opts) else os.link)(args[0] if 's' in ''.join(opts) else here(args[0]), dst)
            return 0, '', ''
        except OSError as e:
            return 1, '', 'ln: %s\n' % e
    return None


_MAIN_GUARD = "\nif __name__ == '__main__':\n    main()"


def _folder_identity(original):
    """romfs_index_identity for RomFS folders (dump route).

    Upstream only reads RomFS images for it ('[Errno 21] Is a directory') and then keeps neither the shader split nor
    the translated shader library, so every build started from scratch. For a folder the identity is the same as the
    index of an image: all file names with their sizes (not the content, not the times)."""
    import hashlib
    memo = {}

    def identity(image):
        path = os.fspath(image)
        if not os.path.isdir(path):
            return original(image)
        if path not in memo:
            h, count = hashlib.sha256(b'nspios-romfs-folder-1\0'), 0
            for top, dirs, files in os.walk(path):
                dirs.sort()
                rel = os.path.relpath(top, path)
                for name in sorted(files):
                    full = os.path.join(top, name)
                    try:
                        size = os.stat(full).st_size
                    except OSError:
                        continue
                    h.update(('%s/%s\0%d\0' % (rel, name, size)).encode('utf-8', 'surrogateescape'))
                    count += 1
            memo[path] = (count, count, h.hexdigest()[:16])
        return memo[path]
    return identity


def _patch_romfs_image(tools_dir):
    """romfs_image.pack checks after packing whether the source has changed (inode, size, mtime, ctime per file).

    On iOS the ctime of freshly copied files (DLC under aoc/) changes even without write access, and the build stopped with
    'RomFS changed while packing'. Content and size still count (inode, size, mtime), ctime does not; if something
    changes anyway, it is packed again once and the log says which file it was."""
    sys.path.insert(0, tools_dir)
    try:
        import romfs_image as ri
    except Exception:
        return
    finally:
        with contextlib.suppress(ValueError):
            sys.path.remove(tools_dir)
    if not (callable(getattr(ri, 'file_identity', None)) and callable(getattr(ri, 'pack', None))):
        return

    def file_identity(path):
        st = os.stat(path)
        return [st.st_ino, st.st_size, st.st_mtime_ns]
    ri.file_identity = file_identity

    original_pack = ri.pack

    def snapshot(src):
        try:
            return {os.fsdecode(e[1]): file_identity(e[1]) for e in ri.entries(src)}
        except OSError:
            return {}

    def pack(src, dst, *a, **k):
        before = snapshot(src)
        try:
            return original_pack(src, dst, *a, **k)
        except RuntimeError as e:
            if 'changed while packing' not in str(e):
                raise
            after = snapshot(src)
            changed = sorted(set(before) ^ set(after) | {p for p in before if p in after and before[p] != after[p]})
            print('[!] NSPiOS: %s looked changed while packing (%s): packing it again'
                  % (src, ', '.join(changed[:5]) or 'no file differs now'), flush=True)
            return original_pack(src, dst, *a, **k)
    ri.pack = pack


def _run_nxn_pack(script):
    """Run nxn_pack.py as __main__, but hook in the folder identity before main(). False: start as before."""
    import types
    try:
        src = Path(script).read_text(encoding='utf-8')
    except OSError:
        return False
    cut = src.rstrip().rfind(_MAIN_GUARD)
    if cut < 0 or src[cut + len(_MAIN_GUARD):].strip():
        return False
    _patch_romfs_image(str(Path(script).resolve().parent.parent / 'dm' / 'tools'))
    mod = types.ModuleType('__main__')
    mod.__file__, mod.__builtins__ = script, __builtins__
    saved_main = sys.modules.get('__main__')
    sys.modules['__main__'] = mod
    try:
        exec(compile(_fix_nxn_pack(src[:cut]) + '\n', script, 'exec'), mod.__dict__)
        if callable(mod.__dict__.get('romfs_index_identity')):
            mod.romfs_index_identity = _folder_identity(mod.romfs_index_identity)
        _nro_hooks(mod)
        from . import ue_paks
        ue_paks.hook(mod)
        mod.main()
    finally:
        if saved_main is not None:
            sys.modules['__main__'] = saved_main
    return True


def _run_shader_split(script):
    """Run shader_split.py as __main__ with the faster reading of Unreal paks (ue_split.py). The file itself stays as it
    is: its content is part of the key under which finished splits are kept. False: start as before."""
    import types
    try:
        src = Path(script).read_text(encoding='utf-8')
    except OSError:
        return False
    cut = src.rfind("\nif __name__ == '__main__':")
    if cut < 0:
        return False
    mod = types.ModuleType('__main__')
    mod.__file__, mod.__builtins__ = script, __builtins__
    saved_main = sys.modules.get('__main__')
    sys.modules['__main__'] = mod
    try:
        exec(compile(src[:cut] + '\n', script, 'exec'), mod.__dict__)
        try:
            from . import ue_split
            ue_split.hook(mod.__dict__)
        except Exception as e:   # noqa: BLE001 - slower, but complete
            print('Unreal paks are read the slow way (%s: %s)' % (type(e).__name__, e), flush=True)
        exec(compile('\n' * src.count('\n', 0, cut) + src[cut:], script, 'exec'), mod.__dict__)
    finally:
        if saved_main is not None:
            sys.modules['__main__'] = saved_main
    return True


# Unreal games with shaders directly in the paks (ue_legacy, e.g. Stray): step_ue_shaders only looks for shader archives
# (.ushaderbytecode) and stopped without one, although shader_split.py extracts these shaders itself (ue_legacy_jobs,
# with the game's decoder through gamedec). Without an archive but with inline shaders it therefore continues.
_UE_INLINE_OLD = """        if not listing:
            die('%s: the RomFS has Unreal paks, but none of them holds a shader code archive"""
_UE_INLINE_NEW = """        if not listing and uepak.unreal_paks(str(src), inline=True, mains=[str(game)]):
            say('%s: no shader code archive in its paks, its shaders are inline in the cooked packages: the shader split takes them' % v)
            continue
        if not listing:
            die('%s: the RomFS has Unreal paks, but none of them holds a shader code archive"""


# NRO modules (nn::ro): games load parts of their code at run time (Outlast: PhysX cooking/extensions). nxn_pack.py
# does not collect them; the host then reports "no rewritten NRO … not in the patched modules' nro.tsv" and the game
# crashes. Like build_ipa_from_nsp.py (collect_nros + rewrite): nro_collect.py finds them by the SHA-256 of the NRRs,
# patch_nso.py rewrites them, nro.tsv lies next to the modules. They only get into the app with our own shell
# (games without a profile): only its loader knows the packed NRO sections in Guest.framework (ShellPatches).
def _nro_hooks(mod):
    import shutil
    for name in ('step_rewrite', 'step_guest', 'step_assemble', 'romfs_source', 'run', 'say', 'warn', 'TOOLS', 'PY'):
        if name not in mod.__dict__:
            return
    state = {'own_shell': False, 'exefs': None}
    orig_rewrite, orig_guest, orig_assemble = mod.step_rewrite, mod.step_guest, mod.step_assemble

    def nros_complete(out):
        from . import guest_nro
        names = guest_nro.nro_names(str(out))
        return all((out / (n + s)).is_file() for n in names for s in ('.patched.bin', '.fixups.tsv', '.gates.tsv'))

    def step_rewrite(exe_dir, mods, out, work, tid, force=False):
        state['exefs'] = Path(exe_dir)
        orig_rewrite(exe_dir, mods, out, work, tid, force)
        out = Path(out)
        if not force and ((out / 'nro-none.v2').is_file() or ((out / 'nro.tsv').is_file() and nros_complete(out))):
            return
        # Dump folders are called exefs/romfs (lower case; DumpVersion), extracts ExeFS/RomFS or RomFS.img: iOS is case-sensitive
        parent = Path(exe_dir).parent
        romfs = next((c for c in (parent / 'RomFS.img', parent / 'RomFS', parent / 'romfs') if c.exists()), None)
        if romfs is None:
            mod.warn('NRO modules: no RomFS beside %s' % exe_dir)
            return
        try:   # romfs.py reads a RomFS image like a folder (as in nro_collect.py)
            sys.path.insert(0, str(mod.TOOLS))
            import romfs as rfs
            has_nrr = any(f.endswith('.nrr') for _, _, fs in rfs.os.walk(str(romfs)) for f in fs)
        except Exception:
            has_nrr = True
        if not has_nrr:
            (out / 'nro.tsv').unlink(missing_ok=True)
            (out / 'nro-none.v2').write_text('the game registers no NRO modules\n')
            mod.say('no NRO modules (no NRR file in %s)' % romfs.name)
            return
        tmp = Path(work) / 'nro'
        shutil.rmtree(tmp, ignore_errors=True)
        try:
            mod.run([mod.PY, mod.TOOLS / 'nro_collect.py', romfs, tmp, '--missing-ok'],
                    log=Path(work) / 'logs' / 'nro_collect.log', what='looking for NRO modules (nn::ro)')
        except BaseException as e:   # no NRR in the game (the normal case) or an error: continue without NROs
            if isinstance(e, KeyboardInterrupt): raise
            try: text = (Path(work) / 'logs' / 'nro_collect.log').read_text(errors='replace')
            except OSError: text = ''
            mod.warn('NRO modules not collected (%s): a game that loads one at run time stops there%s'
                     % (str(e) or type(e).__name__, ('\n' + text.strip()[-600:]) if text.strip() else ''))
            return
        from . import guest_nro
        names = guest_nro.nro_names(str(tmp))
        for n in names:
            mod.run([mod.PY, mod.TOOLS / 'patch_nso.py', tmp / (n + '.nro'), out, n],
                    log=Path(work) / 'logs' / ('rewrite_%s.log' % n), what='rewriting NRO %s' % n)
        shutil.copyfile(tmp / 'nro.tsv', out / 'nro.tsv')
        mod.say('NRO modules: %d rewritten%s' % (len(names), (' (%s)' % ', '.join(names)) if names else ''))
        if (tmp / 'missing.tsv').is_file():
            mod.warn('some registered NRO modules are in no file (the game decodes them at run time); they cannot be loaded')

    def step_assemble(shell, *a, **k):
        state['own_shell'] = Path(str(shell)).name.startswith('nspios-shell-')
        app = orig_assemble(shell, *a, **k)
        if state['own_shell'] and state['exefs'] is not None:
            try:   # a = stage, game, patched, ...
                from . import ue_res
                line = ue_res.for_app(state['exefs'] / 'main', a[2] if len(a) > 2 else k['patched'], app, mod.TOOLS)
                if line: mod.say(line)
            except Exception as e:   # only a setting: the game runs without it
                mod.warn('Unreal resolution: not looked up (%s: %s)' % (type(e).__name__, e))
        return app

    def step_guest(patched, mods, stage):
        from . import guest_nro
        names = guest_nro.nro_names(str(patched))
        if not names:
            return orig_guest(patched, mods, stage)
        if not state['own_shell']:
            mod.warn('the game loads %d NRO module(s), but this shell cannot hold them (only the NSPiOS shell for games '
                     'without a profile can): they stay out' % len(names))
            return orig_guest(patched, mods, stage)
        sys.path.insert(0, str(mod.TOOLS))
        import guest_dylib
        saved = guest_dylib.build
        guest_dylib.build = guest_nro.build
        try:
            orig_guest(patched, mods, stage)
        finally:
            guest_dylib.build = saved
        dm = Path(stage) / 'dm'; dm.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(Path(patched) / 'nro.tsv', dm / 'nro.tsv')
        for n in names:
            for suf in ('.fixups.tsv', '.gates.tsv', '.cuts.tsv', '.obs.tsv', '.changed.tsv'):
                s = Path(patched) / (n + suf)
                if s.is_file(): shutil.copyfile(s, dm / s.name)
        mod.say('NRO modules in the app: %s' % ', '.join(names))

    mod.step_rewrite, mod.step_guest, mod.step_assemble = step_rewrite, step_guest, step_assemble
    if 'step_shaders' in mod.__dict__:
        orig_shaders = mod.step_shaders

        def step_shaders(*a, **k):
            pkg, tb, diff = orig_shaders(*a, **k)
            cap = os.environ.get('NSPIOS_NVN_CAPTURE')
            try:   # Game without a profile, and the split found nothing in the files: look where the shaders are
                if _file_shader_rows(Path(tb)) == 0 and not (cap and (Path(cap) / 'reading.txt').is_file()):   # the reading is known: do not read gigabytes again
                    dirs, versions, work = a[0], a[1], Path(a[4])
                    for line in shader_probe([mod.romfs_source(dirs[v]) for v in versions], Path(cap) if cap else None,
                                             work / 'shader_probe.txt', work / 'logs' / 'shader_split.log', mod.TOOLS):
                        mod.say(line)
            except Exception as e:
                mod.warn('shader probe failed (%s)' % e)
            try:   # Oodle UE3 (Outlast 2): the search saw packages only the shell unpacks -> remember it (NSPiOS then sets
                   # DM_OODLE_UE3 even if open shaders were already read here)
                probe = Path(a[4]) / 'shader_probe.txt'
                if cap and probe.is_file() and 'DM_OODLE_UE3' in probe.read_text(encoding='utf-8', errors='replace'):
                    m = Path(cap) / 'oodle_packages.txt'
                    if not m.is_file(): Path(cap).mkdir(parents=True, exist_ok=True); m.write_text('shell\n')
            except Exception as e:
                mod.warn('Oodle marker not written (%s)' % e)
            try:   # open shaders (global UE3 shader cache) that the split did not take over
                if _file_shader_rows(Path(tb)) == 0:
                    dirs, versions, work = a[0], a[1], Path(a[4])
                    if not cap:
                        cap = str(work / 'raw_shaders'); os.environ['NSPIOS_NVN_CAPTURE'] = cap
                    rescue_raw_shaders([mod.romfs_source(dirs[v]) for v in versions], Path(cap), mod.TOOLS, mod.say)
            except Exception as e:
                mod.warn('open shaders not taken (%s)' % e)
            try:
                n = add_nvn_capture(Path(pkg), Path(tb), Path(cap) if cap else None)
                if n: mod.say('shaders captured while playing: %d added to the shader map' % n)
                for why, ks in sorted(_CAP_DROPPED.items(), key=lambda x: -len(x[1]))[:8]:
                    mod.say('  %d captured files left out: %s (%s%s)' % (len(ks), why, ', '.join(ks[:4]), ' …' if len(ks) > 4 else ''))
                cap_id[0] = _cap_identity(Path(tb)) if n else ''
            except Exception as e:
                mod.warn('captured shaders not added (%s)' % e)
            return pkg, tb, diff
        mod.step_shaders = step_shaders

    if 'step_translate' in mod.__dict__ and 'library_presence' in mod.__dict__:
        orig_translate = mod.step_translate

        def step_translate(pkg, work, xlate, iosout, *a, **k):
            try:   # the tables exist nowhere: translate everything once (the cache per shader makes that fast)
                tid = a[0] if a else k.get('tid'); root = os.environ.get('NXN_SHADER_CACHE')
                prof, store = Path(work) / 'profile' / str(tid), Path(root or '.') / str(tid) / 'tables'
                if root and tid and prof.is_dir() and not (prof / 'c1_full.tsv').is_file() and not (store / 'c1_full.tsv').is_file() \
                        and not (store / 'forced.txt').is_file():
                    store.mkdir(parents=True, exist_ok=True); (store / 'forced.txt').write_text('once\n')   # only once
                    if len(a) >= 2: a = (a[0], True) + tuple(a[2:])
                    else: k['force'] = True
                    mod.say('c1_full.tsv / cb_extent.tsv missing: translating in full once so they are written')
            except Exception:
                pass
            try: _stale_library(Path(work), Path(iosout), mod)
            except Exception as e: mod.warn('shader library not checked against the shader map (%s)' % e)
            r = orig_translate(pkg, work, xlate, iosout, *a, **k)
            try: _drop_untranslated(Path(work), Path(iosout), mod)
            except Exception as e: mod.warn('untranslated found shaders not checked (%s)' % e)
            try: _keep_tables(Path(work), a[0] if a else k.get('tid'), mod)
            except Exception as e: mod.warn('c1_full / cb_extent not kept (%s)' % e)
            return r
        mod.step_translate = step_translate
        cap_id = ['']
        if 'shader_cache_key' in mod.__dict__:
            orig_key = mod.shader_cache_key

            # The library cache only depends on chain + RomFS: with newly captured shaders the old, smaller library
            # would come back. The captured keys are therefore part of the key.
            def shader_cache_key(tid, chain, identity):
                return orig_key(tid, chain, (str(identity) + ' nvncap:' + cap_id[0]) if identity and cap_id[0] else identity)
            mod.shader_cache_key = shader_cache_key


# Shaders the game uses while running and the split did not find (Outlast: UE3 packages, 0 shaders):
# the shell saves them with DM_NVN_SHDUMP as <key>.ctl (control part) and <key>.code (code area), NSPiOS keeps them
# and passes the folder on when rebuilding. Here they are written into the package as records like shader_split.py
# write_packages does (BTCDBTCD, key +0x08, lengths +0x28/+0x2c, header 0x38, code, control part, as in dmsh_live.py)
# and get lines in shader_map.tsv; the translator finds a record by its key.
_CAP_SRC = '/nvn_capture/'
_CTL_MAGIC = b'\x34\x12\x76\x98'
_STAGES = {0: ('vs', 'vertex'), 1: ('vs', 'vertex'), 2: ('hs', 'hull'), 3: ('ds', 'domain'), 4: ('gs', 'geometry'), 5: ('ps', 'pixel')}


def _keep_tables(work, tid, mod):
    """Only a full translation run writes c1_full.tsv / cb_extent.tsv into the profile; if the library comes from the cache,
    they are missing, and the phone gives every c1 64 KiB of its own and copies uniform blocks whole. So keep them next to
    the library cache and put them back on a hit (the shell checks their header line against the library's stamp)."""
    import shutil
    root = os.environ.get('NXN_SHADER_CACHE')
    if not root or not tid: return
    prof, store = work / 'profile' / str(tid), Path(root) / str(tid) / 'tables'
    if not prof.is_dir(): return
    back = []
    for n in ('c1_full.tsv', 'cb_extent.tsv'):
        if (prof / n).is_file():
            store.mkdir(parents=True, exist_ok=True); shutil.copyfile(prof / n, store / n)
        elif (store / n).is_file():
            shutil.copyfile(store / n, prof / n); back.append(n)
    if back: mod.say('%s taken from the last full shader build (the library came from the cache)' % ' and '.join(back))


def _file_shader_rows(tb):
    smap = tb / 'shader_map.tsv'
    if not smap.is_file(): return -1
    return sum(1 for l in smap.read_text(encoding='utf-8', errors='replace').splitlines()
               if l and not l.startswith(('#', 'package\t')) and _CAP_SRC not in l)


_UE3_TAG = b'\xc1\x83\x2a\x9e'
_GFX_MAGIC, _CS_MAGIC = b'\x78\x56\x34\x12', b'\x79\x56\x34\x12'
_PROBE_FULL = 256 << 20     # files up to this size are read whole and searched for captured shaders
_PROBE_BUDGET = 6 << 30     # the search reads at most this much


def _block_kind(blk, c, u):
    if c == u: return 'stored'
    if len(blk) >= 2 and blk[0] & 0x0f == 8 and blk[0] >> 4 <= 7 and int.from_bytes(blk[:2], 'big') % 31 == 0: return 'zlib'
    if len(blk) >= 2 and blk[0] in (0x8c, 0xcc, 0x0c, 0x4c): return 'oodle'
    if blk[:3] == b'\x28\xb5\x2f' or blk[:4] == b'\x28\xb5\x2f\xfd': return 'zstd'
    return 'oodle/other'   # Oodle blocks begin with changing bytes; the shell unpacks them on the first start (DM_OODLE_UE3)


def _ue3_decode(d, budget):
    """A UE3 package with compressed chunks: (kind of blocks, unpacked content or None). Only zlib/stored is unpacked here."""
    import struct, zlib
    i = d.find(_UE3_TAG, 4)
    if i < 0: return 'not compressed', d
    kinds, out = set(), [d[:i]]
    while i + 16 <= len(d) and d[i:i + 4] == _UE3_TAG:
        wide = d[i + 4:i + 8] == bytes(4)
        w, fmt = (8, '<QQ') if wide else (4, '<II')
        bs, cs, us = struct.unpack_from('<QQQ' if wide else '<III', d, i + w)
        if not bs or us > 1 << 31: break
        nb = (us + bs - 1) // bs; t = i + 4 * w; o = t + 2 * w * nb
        for k in range(nb):
            if t + 2 * w * (k + 1) > len(d): return ','.join(sorted(kinds)) or '?', None
            c, u = struct.unpack_from(fmt, d, t + 2 * w * k)
            blk = d[o:o + c]; kind = _block_kind(blk, c, u); kinds.add(kind)
            if out is not None:
                if kind == 'stored': out.append(blk)
                elif kind == 'zlib':
                    try: out.append(zlib.decompress(blk))
                    except zlib.error: out = None
                else: out = None
            o += c
        i = o
        if out is not None and sum(map(len, out)) > budget: out = None
    return ','.join(sorted(kinds)) or '?', (b''.join(out) if out is not None else None)


def _code_for(d, c, ncode):
    """Where the code area (length ncode, magic 78563412/79563412) for the control part at c is: directly before it, before it
    with some padding/header in between, or behind it (control part first). → start or -1 (-2: lies outside d)."""
    a = c - ncode
    if a >= 0 and d[a:a + 4] in (_GFX_MAGIC, _CS_MAGIC): return a
    # before it, with up to 0x400 bytes between code and control part
    lo = max(0, c - ncode - 0x400)
    for mg in (_GFX_MAGIC, _CS_MAGIC):
        k = d.rfind(mg, lo, max(lo, c - ncode + 4))
        if k >= 0 and k + ncode <= c: return k
    # behind it: the next code area after the control part, without another control part in between
    end = min(len(d), c + 0x2000)
    nxt = d.find(_CTL_MAGIC, c + 4, end)
    lim = nxt if nxt >= 0 else end
    best = -1
    for mg in (_GFX_MAGIC, _CS_MAGIC):
        k = d.find(mg, c + 0x760, lim)
        if k >= 0 and (best < 0 or k < best): best = k
    if best >= 0: return best if best + ncode <= len(d) else -2
    if c - ncode < 0 or c + 0x2000 > len(d): return -2
    return -1


def _raw_records(d, start=0, final=True, why=None):
    """NVN shaders (control part + code area) in unpacked UE3 data from start. → (list [(control part, code)], continue from).
    Not final: a control part whose code is not completely there yet waits for the next blocks."""
    import struct
    out, c = [], d.find(_CTL_MAGIC, start)
    while c >= 0:
        if c + 0x880 > len(d):
            if not final: return out, c
            break
        own, ncode = struct.unpack_from('<I', d, c + 0x20)[0], struct.unpack_from('<I', d, c + 0x704)[0]
        nctl = own if 0x760 <= own < 0x880 else 0x880
        if 0 < ncode < (1 << 24):
            a = _code_for(d, c, ncode)
            if a == -2 and not final and len(d) - c < (8 << 20): return out, c
            if a >= 0: out.append((bytes(d[c:c + nctl]), bytes(d[a:a + ncode])))
            elif why is not None and len(why) < 3:
                near = [(k - c) for mg in (_GFX_MAGIC, _CS_MAGIC) for k in (d.rfind(mg, max(0, c - 0x40000), c), d.find(mg, c, c + 0x40000)) if k >= 0]
                why.append('control section at %#x: code length %#x, nearest code areas at %s, %s' % (c, ncode, ', '.join('%+#x' % n for n in sorted(near, key=abs)[:4]) or 'none', bytes(d[max(0, c - 32):c]).hex()))
        c = d.find(_CTL_MAGIC, c + 4)
    return out, len(d)


def _lz4_prefix(d, p, limit):
    """One LZ4 block from p without a known end: unpacks until limit bytes are there or the stream makes no more sense.
    → (bytes, reached limit cleanly)"""
    out, n = bytearray(), len(d)
    try:
        while len(out) < limit:
            t = d[p]; p += 1
            L = t >> 4
            if L == 15:
                while True:
                    b = d[p]; p += 1; L += b
                    if b != 255: break
            if p + L > n: return out, False
            out += d[p:p + L]; p += L
            if len(out) >= limit: break
            if p + 2 > n: return out, False
            off = d[p] | d[p + 1] << 8; p += 2
            if not off or off > len(out): return out, False
            M = t & 15
            if M == 15:
                while True:
                    b = d[p]; p += 1; M += b
                    if b != 255: break
            M += 4
            st = len(out) - off
            if off >= M: out += out[st:st + M]
            else:
                pat = bytes(out[st:])
                out += (pat * (M // off + 1))[:M]
    except IndexError:
        return out, False
    return out, True


def _lz4_shader_records(d, start=0, final=True):
    """Shaders whose code and control part together are an LZ4 stream of their own (Outlast: the control byte is directly
    before the code magic, which starts as a literal). A find only counts if the unpacked data contains a control part
    whose code length (+0x704) reaches exactly up to it. → ([(control part, code)], continue from)"""
    import struct
    out = []
    for mg in (_GFX_MAGIC, _CS_MAGIC):
        a = d.find(mg, max(2, start))
        while a >= 0:
            if not final and a > len(d) - (2 << 20): break
            for tp in (a - 1, a - 2):
                t = d[tp]
                L = t >> 4
                if tp == a - 1 and not 4 <= L < 15: continue
                if tp == a - 2 and not (L == 15 and d[a - 1] != 255): continue
                for limit in (0x10000, 0x40000, 0x100000):
                    body, clean = _lz4_prefix(d, tp, limit)
                    c, hit = body.find(_CTL_MAGIC, 4), None
                    while c >= 0 and c + 0x708 <= len(body):
                        if struct.unpack_from('<I', body, c + 0x704)[0] == c: hit = c; break
                        c = body.find(_CTL_MAGIC, c + 4)
                    if hit is not None:
                        own = struct.unpack_from('<I', body, hit + 0x20)[0]
                        nctl = own if 0x760 <= own < 0x880 else 0x880
                        if hit + nctl > len(body) and clean: continue   # control part not complete yet: keep unpacking
                        if hit + nctl <= len(body): out.append((bytes(body[hit:hit + nctl]), bytes(body[:hit])))
                        break
                    if not clean: break
                break
            a = d.find(mg, a + 4)
    if not final:
        return out, max(start, len(d) - (2 << 20))
    return out, len(d)


_DNBC_RE = None
def _dnbc_records(d, start=0, final=True):
    """UE3 shaders as small LZ4 blocks of their own (like upstream shader_split.py ue3_dnbc_shaders): u32 unpacked, u32 packed,
    then an LZ4 block starting with the literal 'DNBC'; unpacked per program {"DNBC", u32 1, u32 code length, code start,
    control length, control start, reflection length, reflection start}, then the three parts. → ([(control part, code)], continue from)"""
    import re, struct
    global _DNBC_RE
    if _DNBC_RE is None: _DNBC_RE = re.compile(b'[\x40-\xef]DNBC')
    import lz4.block as lz4b
    out, nxt = [], start
    for m in _DNBC_RE.finditer(d, max(8, start)):
        at = m.start()
        if at < nxt: continue
        raw, stored = struct.unpack_from('<II', d, at - 8)
        if not (0 < stored <= raw <= 0x400000): continue
        if at + stored > len(d):
            if not final: return out, at - 8
            continue
        try: body = lz4b.decompress(bytes(d[at:at + stored]), uncompressed_size=raw)
        except Exception: continue
        if not body.startswith(b'DNBC\x01\0\0\0'): continue
        pos = 0
        while pos + 32 <= len(body) and body[pos:pos + 8] == b'DNBC\x01\0\0\0':
            nk, co, nc, cto, nr, ro = struct.unpack_from('<6I', body, pos + 8)
            st0 = pos + 32
            if co != 0 or cto != nk or ro != cto + nc or st0 + ro + nr > len(body): break
            code, ctl = body[st0:st0 + nk], body[st0 + cto:st0 + cto + nc]
            if ctl[:4] == _CTL_MAGIC and len(ctl) >= 0x708:
                own = struct.unpack_from('<I', ctl, 0x20)[0]
                ctl = ctl[:own if 0x760 <= own < 0x880 else 0x880]
                out.append((bytes(ctl), bytes(code)))
            pos = st0 + ro + nr
        nxt = at + stored
    return out, max(nxt, len(d) - (1 << 20) if not final else len(d))


def _ue3_stream(f, size):
    """The unpacked pieces of a UE3 package with LZ4, zlib or unpacked chunks, in order.
    Raises ValueError for a block none of them unpacks (Oodle: the shell does that)."""
    import struct, zlib
    try: import lz4.block as lz4b
    except Exception: lz4b = None
    head = f.read(min(size, 1 << 20))
    i = head.find(_UE3_TAG, 4)

    def plain():   # unpacked (Engine.xxx, Startup.xxx): the file itself, in pieces
        f.seek(0)
        while True:
            piece = f.read(32 << 20)
            if not piece: return
            yield piece

    def sane(h):
        wide = h[4:8] == bytes(4)
        bs, cs, us = struct.unpack_from('<QQQ' if wide else '<III', h, 8 if wide else 4)
        return bs and not bs & (bs - 1) and bs <= 1 << 24 and 0 < us <= 1 << 30 and 0 < cs <= size and cs <= us + (us >> 4) + 4096
    if i < 0 or i + 32 > len(head) or not sane(head[i:i + 32]):
        yield from plain(); return
    while i + 32 <= size:
        f.seek(i); h = f.read(32)
        if h[:4] != _UE3_TAG: break
        wide = h[4:8] == bytes(4)
        w, fmt = (8, '<QQ') if wide else (4, '<II')
        bs, cs, us = struct.unpack_from('<QQQ' if wide else '<III', h, w)
        if not bs or us > 1 << 31: break
        nb = (us + bs - 1) // bs
        f.seek(i + 4 * w); tab = f.read(2 * w * nb)
        if len(tab) < 2 * w * nb: break
        for k in range(nb):
            c, u = struct.unpack_from(fmt, tab, 2 * w * k)
            blk = f.read(c)
            if c == u: yield blk; continue
            try:
                if blk[:1] == b'\x78': yield zlib.decompress(blk); continue
            except zlib.error: pass
            if lz4b is None: raise ValueError('lz4 missing')
            try: yield lz4b.decompress(blk, uncompressed_size=u)
            except Exception as e: raise ValueError('block %d of the chunk at %#x (%d -> %d bytes, starts %s): %s' % (k, i, c, u, blk[:12].hex(' '), e))
        i = f.tell()


def _map_keys(work):
    keys = set()
    for m in [m for m in work.rglob('shader_map.tsv') if 'cache' not in m.parts]:
        for l in m.read_text(encoding='utf-8', errors='replace').splitlines():
            c = l.split('\t')
            if len(c) >= 4 and not l.startswith('#'): keys.add(c[3])
    return keys


def _stale_library(work, iosout, mod):
    """nxn_pack considers the translation done as soon as b-<chain>.img is in the work folder, even if the shader table
    names new shaders by now (Outlast 2: 'already there', 28 without a library, build stopped). If the library lacks
    keys that were not already untranslatable once, it is removed: then cache search or translation as usual."""
    # nxn_pack checks 'done' at work/shader/cache/b-<chain>.img, the package takes build/ios/dmsh_b/b-<chain>.img:
    # both have to go, otherwise 'already there' and then 'no shader library' (Outlast 2, b157)
    dirs = [iosout, work / 'shader' / 'cache']
    imgs = sorted((p for d in dirs if d.is_dir() for p in d.glob('b-*.img')), key=lambda p: p.stat().st_mtime)
    if not imgs: return
    # the library that goes into the package (build/ios) is checked; only without it the one in the shader cache
    ship = [p for p in imgs if p.parent == iosout]
    have, slice_only = mod.library_presence((ship or imgs)[-1])
    bad_f = work / 'nspios_untranslated.txt'
    bad = set(bad_f.read_text().split()) if bad_f.is_file() else set()
    short = _map_keys(work) - set(have) - set(slice_only) - bad
    if not short: return
    for p in imgs: p.unlink()
    mod.say('the shader library here lacks %d shaders of the shader map: translating again' % len(short))


def _drop_untranslated(work, iosout, mod):
    """Shaders from the game files (rescue_raw_shaders, in static_keys.txt) that the translator did not translate:
    take them out of the shader table instead of letting the whole build fail, and say why in the log."""
    cap = os.environ.get('NSPIOS_NVN_CAPTURE')
    sk = Path(cap) / 'static_keys.txt' if cap else None
    static = set(sk.read_text().split()) if sk is not None and sk.is_file() else set()
    # Captured shaders too (/nvn_capture/): with Outlast 2 the shell's UE3 scan guesses where the code area is, and a
    # wrongly guessed pair does not translate; that must not stop the whole build (15 of 9238, "have no library")
    capd = set()
    for m in [m for m in work.rglob('shader_map.tsv') if 'cache' not in m.parts]:
        for l in m.read_text(encoding='utf-8', errors='replace').splitlines():
            c = l.split('\t')
            if len(c) >= 5 and _CAP_SRC in c[4]: capd.add(c[3])
    if not static and not capd: return
    static |= capd
    imgs = sorted(iosout.glob('b-*.img'), key=lambda p: p.stat().st_mtime)
    if not imgs: return
    have, slice_only = mod.library_presence(imgs[-1])
    maps = [m for m in work.rglob('shader_map.tsv') if 'cache' not in m.parts]
    gone, listed = set(), set()
    for m in maps:
        lines = m.read_text(encoding='utf-8', errors='replace').splitlines(True)
        keep = []
        for l in lines:
            c = l.split('\t')
            if len(c) >= 4 and c[3] in static: listed.add(c[3])
            if len(c) >= 4 and c[3] in static and c[3] not in have and c[3] not in slice_only: gone.add(c[3]); continue
            keep.append(l)
        if len(keep) != len(lines): m.write_text(''.join(keep), encoding='utf-8')
    if not gone: return
    try:   # no reason to redo the library because of them in the next build (_stale_library)
        bad_f = work / 'nspios_untranslated.txt'
        old = set(bad_f.read_text().split()) if bad_f.is_file() else set()
        bad_f.write_text(''.join(k + '\n' for k in sorted(old | gone)))
    except OSError: pass
    mod.say('%d shaders found in the game files or captured were not translated and are left out (%d of them translated; mostly records that only look like shaders)' % (len(gone), len(listed - gone)))
    log = work / 'logs' / 'shaders.log'
    if log.is_file():
        txt = log.read_text(encoding='utf-8', errors='replace').splitlines()
        shown = 0
        for key in sorted(gone)[:40]:
            hits = [l.strip() for l in txt if key in l][:2]
            for h in hits: mod.say('  ' + h[:300]); shown += 1
            if shown >= 6: break
        if not shown:
            for l in [l.strip() for l in txt if 'rror' in l or 'RED' in l or 'fail' in l.lower()][:6]: mod.say('  shaders.log: ' + l[:300])


def _calibrate(samples):
    """From shaders captured while playing that were found in the files: how the stored control part becomes
    the real one. Per 4-byte word of the real control part: a fixed value, the length of the code, or taken from the file at
    a fixed place behind the start of the control part. Only valid if it restores all examples exactly.
    → (rule as a dict, log line) or (None, log line)"""
    if len(samples) < 3: return None, 'layout: only %d captured shaders found in the files, too few to learn the stored form' % len(samples)
    n = min(len(c) for c, _, _, _ in samples)
    if any(len(c) != n for c, _, _, _ in samples): return None, 'layout: captured control sections differ in length'
    gaps = {dist - len(k) for _, k, dist, _ in samples}
    if len(gaps) != 1: return None, 'layout: the space between code and control varies (%s)' % sorted(gaps)[:6]
    rule, open_ = [], []
    for r in range(0, n, 4):
        vals = [c[r:r + 4] for c, _, _, _ in samples]
        same = all(v == vals[0] for v in vals)
        if same and vals[0] == bytes(4): rule.append(('k', vals[0])); continue
        if all(int.from_bytes(v, 'little') == len(k) for v, (_, k, _, _) in zip(vals, samples)): rule.append(('len', None)); continue
        best = None
        w0 = samples[0][3]
        for pos in ([r] if w0[r:r + 4] == vals[0] else []) + list(range(0, len(w0) - 3)):
            if w0[pos:pos + 4] != vals[0]: continue
            if all(len(w) >= pos + 4 and w[pos:pos + 4] == v for v, (_, _, _, w) in zip(vals, samples)): best = pos; break
        if best is not None: rule.append(('d', best))
        elif same: rule.append(('k', vals[0]))
        else: open_.append(r); rule.append(('?', None))
    if open_: return None, 'layout: %d control words not found in the stored form (first at %s)' % (len(open_), ', '.join('%#x' % r for r in open_[:8]))
    lay = {'n': n, 'gap': gaps.pop(), 'rule': [(t, v.hex() if t == 'k' else v) for t, v in rule]}
    ok = sum(1 for c, k, _, w in samples if _rebuild_ctl(lay, w, len(k)) == c)
    if ok != len(samples): return None, 'layout: the learned form rebuilds %d of %d captured control sections exactly' % (ok, len(samples))
    span = max([v for t, v in lay['rule'] if t == 'd'] + [0]) + 4
    lay['span'] = span
    return lay, 'layout: learned from %d captured shaders: code, then %#x bytes, then the stored control section (%#x bytes read); it rebuilds all of them exactly' % (len(samples), lay['gap'], span)


def _rebuild_ctl(lay, w, ncode):
    out = bytearray()
    for t, v in lay['rule']:
        if t == 'k': out += bytes.fromhex(v)
        elif t == 'len': out += ncode.to_bytes(4, 'little')
        elif t == 'd':
            if v + 4 > len(w): return None
            out += w[v:v + 4]
        else: return None
    return bytes(out)


def _learned_records(d, lay, start=0, final=True):
    """Shaders in the learned form: code area (magic), then gap bytes, then the stored control part."""
    out, c = [], d.find(_CTL_MAGIC, start)
    while c >= 0:
        if c + lay['span'] > len(d):
            if not final: return out, c
            break
        lo = max(0, c - (4 << 20))
        a = max(d.rfind(_GFX_MAGIC, lo, c), d.rfind(_CS_MAGIC, lo, c))
        if a >= 0 and d.rfind(_CTL_MAGIC, a, c) < 0:
            ncode = c - a - lay['gap']
            if ncode > 0x80:
                ctl = _rebuild_ctl(lay, bytes(d[c:c + lay['span']]), ncode)
                if ctl: out.append((ctl, bytes(d[a:a + ncode])))
        c = d.find(_CTL_MAGIC, c + 4)
    return out, len(d)


class _LayoutStudy:
    """How are the shaders captured while playing stored in the game files? Looks for their code areas (recognised by bytes
    0x80..0x88) and compares the surroundings with control part and code from memory: for a game whose
    files store the shaders differently from how the game passes them to NVN (Outlast: control parts of only ~0x240 bytes)."""
    def __init__(self, cap, static, skip=False):
        self.need, self.seen, self.lines, self.total, self.samples = {}, set(), [], 0, []
        for cp in ([] if skip else sorted(cap.glob('*.code'))):
            if cp.stem in static: continue
            code = cp.read_bytes(); ctlp = cp.with_suffix('.ctl')
            if len(code) < 0xc0 or not ctlp.is_file(): continue
            self.need.setdefault(code[0x80:0x88], (cp.stem, code, ctlp.read_bytes()))
        self.total = len(self.need)

    def scan(self, d, rel):
        if not self.need: return
        for mg in (_GFX_MAGIC, _CS_MAGIC):
            a = d.find(mg)
            while a >= 0:
                hit = self.need.get(bytes(d[a + 0x80:a + 0x88]))
                if hit and hit[0] not in self.seen: self.note(d, a, rel, *hit)
                a = d.find(mg, a + 4)

    def note(self, d, a, rel, key, code, ctl):
        self.seen.add(key)
        c = d.find(_CTL_MAGIC, a + 4, a + len(code) + 0x2000)
        if c >= 0 and len(self.samples) < 64 and bytes(d[a:a + len(code)]) == code:
            w = bytes(d[c:c + 0x1000])
            cut = [k for k in (w.find(_CTL_MAGIC, 4), w.find(_GFX_MAGIC, 4), w.find(_CS_MAGIC, 4)) if k > 0]
            self.samples.append((ctl, code, c - a, w[:min(cut)] if cut else w))   # only up to the next shader
        if len(self.lines) >= 40: return
        same = next((i for i in range(min(len(code), len(d) - a)) if d[a + i] != code[i]), min(len(code), len(d) - a))
        c = d.find(_CTL_MAGIC, a, a + len(code) + 0x2000)
        cb = d.rfind(_CTL_MAGIC, max(0, a - 0x2000), a)
        out = ['layout %s: shader %s (code %#x, control %#x bytes) in %s at %#x: code equal for %#x bytes'
               % (len(self.lines) // 5 + 1, key, len(code), len(ctl), rel, a, same),
               '  32 bytes before the code: %s' % bytes(d[max(0, a - 32):a]).hex()]
        for name, cc in (('after', c), ('before', cb)):
            if cc < 0: continue
            disk = bytes(d[cc:cc + 0x900])
            eq = next((i for i in range(min(len(ctl), len(disk))) if disk[i] != ctl[i]), min(len(ctl), len(disk)))
            nz = [i for i in range(len(ctl)) if ctl[i]]
            found = sum(1 for i in range(0, len(ctl) - 8, 8) if ctl[i:i + 8] != bytes(8) and ctl[i:i + 8] in disk)
            out.append('  control magic %s the code at %+#x: equal for %#x bytes; the real control section has %d nonzero bytes (last at %#x); %d of its nonzero 8-byte words occur there'
                       % (name, cc - a, eq, len(nz), nz[-1] if nz else 0, found))
            out.append('  disk control %s: %s' % (name, disk[:0x60].hex()))
        out.append('  real control: %s | +0x6f0: %s' % (ctl[:0x60].hex(), ctl[0x6f0:0x760].hex()))
        body, clean = _lz4_prefix(d, a - 1, len(code) + len(ctl) + 0x100)
        out.append('  as an LZ4 stream from the byte before the code: %#x bytes (%s), code %s, control %s'
                   % (len(body), 'clean' if clean else 'stops', 'equal' if body[:len(code)] == code else 'differs at %#x' % next((i for i in range(min(len(body), len(code))) if body[i] != code[i]), min(len(body), len(code))),
                      'equal' if body[len(code):len(code) + len(ctl)] == ctl else 'differs (%s)' % body[len(code):len(code) + 0x40].hex()))
        self.lines += out


def rescue_raw_shaders(roots, cap, tools=None, say=None):
    """Shaders from the game files that the split did not take over: open ones (global UE3 shader cache) and
    those in UE3 packages with LZ4 chunks (Outlast), into the capture folder like captured ones (<key>.ctl/.code,
    the same key as the shell). Packages already searched are listed in <cap>/ue3_lz4_done.txt."""
    import hashlib
    sys.path.insert(0, str(tools or Path(__file__).resolve().parent.parent / 'packer' / 'dm' / 'tools'))
    import romfs as rfs
    cap.mkdir(parents=True, exist_ok=True)
    done_f = cap / 'ue3_lz4_done.txt'
    sk = cap / 'static_keys.txt'
    if done_f.is_file() and not sk.is_file(): done_f.unlink()   # older runs without a key list: search again once
    done = set(done_f.read_text(encoding='utf-8', errors='replace').splitlines()) if done_f.is_file() else set()
    if sk.is_file() and any(not (cap / (k + '.ctl')).is_file() for k in sk.read_text().split()):
        done = set()   # a shader that was found is missing from the folder: read everything again instead of building on with gaps
    read_f = cap / 'reading.txt'   # the reading once confirmed (lz4s/dnbc): no more learning, no more searching again
    known = read_f.read_text().strip() if read_f.is_file() else ''
    if known and not sk.is_file(): known = ''
    study = _LayoutStudy(cap, set(sk.read_text().split()) if sk.is_file() else set(), skip=bool(known))
    if study.need and not (cap / 'layout_study.txt').is_file(): done = set()   # search everything once to find it
    import json
    lay_f = cap / 'layout.json'
    lay = None
    if lay_f.is_file():
        try: lay = json.loads(lay_f.read_text())
        except ValueError: lay = None
    st = dict(files=0, found=0, new=0, pk=0, failed=0, mb=0)
    why, bad, new_keys, opened, notes = [], [], set(), [], []
    skipped = [False]   # a package was skipped as done: then this is not a complete run
    dnbc, guessed, lz4s = [known in ('lz4s', 'dnbc')], set(), [known == 'lz4s']
    captured = {p.stem for p in cap.glob('*.ctl')} - (set(sk.read_text().split()) if sk.is_file() else set())

    def save(recs, from_dnbc=False):
        for ctl, code in recs:
            key = hashlib.sha256(ctl + code).hexdigest()[:16]
            st['found'] += 1; new_keys.add(key)
            cp = cap / (key + '.ctl')
            if cp.exists(): continue
            cp.write_bytes(ctl); (cap / (key + '.code')).write_bytes(code); st['new'] += 1

    def walk(lay, done):
        tag = 'lz4s2-' + (('L' + hashlib.sha256(json.dumps(lay, sort_keys=True).encode()).hexdigest()[:8]) if lay else 'raw')
        other = (lambda d, pos=0, final=True: _learned_records(d, lay, pos, final)) if lay else \
                (lambda d, pos=0, final=True: _raw_records(d, pos, final, why))

        def extract(d, pos=0, final=True):
            recs, p1 = _lz4_shader_records(d, pos, final)
            if recs: lz4s[0] = True
            if recs or lz4s[0]:
                dnbc[0] = True   # same treatment: only this reading, clean up earlier finds
                return recs, p1
            recs, p1 = _dnbc_records(d, pos, final)
            if recs: dnbc[0] = True
            if recs or dnbc[0]: return recs, p1   # the game stores them as DNBC: only read them that way
            recs, p2 = other(d, pos, final)
            for ctl, code in recs: guessed.add(hashlib.sha256(ctl + code).hexdigest()[:16])
            return recs, p2
        for root in roots:
            for top, _, names in rfs.walk(str(root)):
                for n in names:
                    pth = os.path.join(top, n)
                    rel = os.path.relpath(pth, str(root))
                    try: size = rfs.stat(pth).st_size
                    except OSError: continue
                    mark = '%s\t%d\t%s' % (rel, size, tag)
                    if mark in done: skipped[0] = True; continue
                    if size < 64: continue
                    with rfs.open(pth, 'rb') as f:
                        if f.read(4) != _UE3_TAG:
                            if size > (128 << 20) or not ('shader' in n.lower() or n.lower().endswith('.bin')):
                                done.add(mark); continue   # next build: do not even open it any more
                            f.seek(0); d = f.read()
                            study.scan(d, rel)
                            recs, _ = extract(d)
                            if recs: st['files'] += 1; save(recs)
                            if d.count(_CTL_MAGIC): opened.append('%s: %d of %d control sections taken' % (rel, len(recs), d.count(_CTL_MAGIC)))
                            if recs or dnbc[0]: done.add(mark)   # again next time with a learned reading
                            continue
                        f.seek(0)
                        buf, pos, ok = bytearray(), 0, True
                        try:
                            for piece in _ue3_stream(f, size):
                                buf += piece; st['mb'] += len(piece)
                                if len(buf) > (48 << 20):
                                    study.scan(buf, rel)
                                    recs, pos = extract(buf, pos, False); save(recs)
                                    drop = max(0, min(pos, len(buf) - (8 << 20)))
                                    del buf[:drop]; pos -= drop
                            study.scan(buf, rel)
                            recs, _ = extract(buf, pos, True); save(recs)
                            st['pk'] += 1
                        except ValueError as e:
                            ok = False; st['failed'] += 1
                            if len(bad) < 3: bad.append('%s: %s' % (rel, e))
                        if ok: done.add(mark)

    walk(lay, done)
    if dnbc[0] and (known or skipped[0]):   # the reading was already known or not everything was read: clean up nothing
        lay = known or 'dnbc'
        if not known: read_f.write_text('lz4s\n' if lz4s[0] else 'dnbc\n')
    elif dnbc[0]:   # DNBC read: remove what earlier, wrong readings had stored
        old = ((set(sk.read_text().split()) if sk.is_file() else set()) | guessed) - (new_keys - guessed) - captured
        new_keys -= guessed
        for k in old:
            for ext in ('.ctl', '.code'):
                try: (cap / (k + ext)).unlink()
                except OSError: pass
        if sk.is_file(): sk.write_text('')
        notes.append(('shaders stored as LZ4 streams of their own (code + control section)' if lz4s[0] else 'shaders stored as DNBC blocks (LZ4 inside the packages)') + ': %d of the %d shaders captured while playing are among them, the same key -- the reading is right%s'
                     % (len(captured & new_keys), len(captured), '' if captured & new_keys else ' only if this is not 0'))
        lay = 'dnbc'
        read_f.write_text('lz4s\n' if lz4s[0] else 'dnbc\n')
    if lay is None and study.samples:
        lay, line = _calibrate(study.samples)
        notes.append(line)
        if lay:   # learned: go through everything again right away in the right form
            lay_f.write_text(json.dumps(lay))
            for k in list(st): st[k] = 0
            opened.clear(); why.clear()
            walk(lay, done)
    done_f.write_text(''.join(m + '\n' for m in sorted(done)), encoding='utf-8')
    if new_keys or not sk.is_file():
        old = set(sk.read_text().split()) if sk.is_file() else set()
        sk.write_text(''.join(k + '\n' for k in sorted(old | new_keys)))
    if say:
        say('game files searched for shaders: %d packages read here (%d MB, LZ4/zlib/unpacked), %d could not be read; %d shader records, %d different shaders, %d new, added like captured ones'
            % (st['pk'], st['mb'] >> 20, st['failed'], st['found'], len(new_keys), st['new']))
        for o in opened: say('  open shader cache ' + o)
        for l in notes: say(l)
        if study.total and not dnbc[0]:
            say('shaders captured while playing found in the game files by their code: %d of %d' % (len(study.seen), study.total))
            for l in study.lines[:15]: say('  ' + l)
            (cap / 'layout_study.txt').write_text('\n'.join(study.lines) + '\n')
        for b in bad: say('  not unpacked: ' + b)
        for w in why: say('  no code area found: ' + w)
    return st


def _sample_block(d):
    """First packed block of a UE3 package: (header hex, packed, unpacked, what unpacks it)."""
    import struct, zlib
    i = d.find(_UE3_TAG, 4)
    if i < 0 or i + 16 > len(d): return None
    bs, cs, us = struct.unpack_from('<III', d, i + 4)
    if not bs or us > 1 << 31: return None
    nb = (us + bs - 1) // bs; o = i + 16 + 8 * nb
    for k in range(nb):
        if i + 16 + 8 * (k + 1) > len(d): return None
        c, u = struct.unpack_from('<II', d, i + 16 + 8 * k)
        if c != u:
            blk = d[o:o + c]
            if len(blk) < c: return (blk[:16].hex(' '), c, u, 'block beyond the sample')
            ok = []
            try:
                import lz4.block
                if len(lz4.block.decompress(blk, uncompressed_size=u)) == u: ok.append('lz4')
            except Exception: pass
            for w in (15, -15):
                try:
                    if len(zlib.decompress(blk, w)) == u: ok.append('zlib' if w > 0 else 'deflate')
                except Exception: pass
            return (blk[:16].hex(' '), c, u, ','.join(ok) or 'none of lz4/zlib/deflate')
        o += c
    return None


def shader_probe(roots, cap, cache, split_log, tools=None):
    """Where are the shaders of a game in whose files the split found none? Searches the RomFS for
    NVN control parts/code areas (raw and in zlib UE3 packages) and for pieces of the shaders captured while playing;
    returns log lines (only file names, sizes and counts). The result is kept for the next build."""
    import collections, hashlib
    needles = []
    if cap is not None and cap.is_dir():
        for cp in sorted(cap.glob('*.code'))[:24]:
            code = cp.read_bytes()
            if len(code) >= 0xc0: needles.append((cp.stem, code[0x80:0xa0]))
    key = hashlib.sha256(repr(['v2'] + [str(r) for r in roots] + [n for n, _ in needles]).encode()).hexdigest()[:16]
    if cache.is_file():
        t = cache.read_text(encoding='utf-8', errors='replace').splitlines()
        if t and t[0] == key: return t[1:]
    sys.path.insert(0, str(tools or Path(__file__).resolve().parent.parent / 'packer' / 'dm' / 'tools'))
    import romfs as rfs
    exts, files = collections.Counter(), []
    for root in roots:
        for top, _, names in rfs.walk(str(root)):
            for n in names:
                pth = os.path.join(top, n)
                try: size = rfs.stat(pth).st_size
                except OSError: continue
                ext = os.path.splitext(n)[1].lower() or '(none)'
                exts[ext] += 1
                files.append((pth, os.path.relpath(pth, str(root)), size, ext))
    lines = ['shader probe: %d files; by type %s' % (len(files), ', '.join('%s %d' % kv for kv in exts.most_common(8)))]
    shaderish = lambda rel: 'shader' in rel.lower()
    files.sort(key=lambda f: (not shaderish(f[1]), f[2]))
    kinds, hits, found, read = collections.Counter(), collections.Counter(), {}, 0
    for pth, rel, size, ext in files:
        if read >= _PROBE_BUDGET: lines.append('shader probe: stopped after %d MB read' % (read >> 20)); break
        whole = size <= _PROBE_FULL or shaderish(rel)
        with rfs.open(pth, 'rb') as f: d = f.read() if whole else f.read(1 << 16)
        read += len(d)
        body, kind = d, None
        if d[:4] == _UE3_TAG:
            kind, body = _ue3_decode(d, 1 << 30) if whole else (_ue3_decode(d, 0)[0], None)
            kinds[kind] += 1
        if body is None:
            if shaderish(rel): lines.append('shader probe: %s (%d MB, UE3 blocks %s): not readable here' % (rel, size >> 20, kind))
            continue
        nctl, ngfx = body.count(_CTL_MAGIC), body.count(_GFX_MAGIC) + body.count(_CS_MAGIC)
        mine = [n for n, nd in needles if nd in body]
        for n in mine: found.setdefault(n, rel)
        if nctl or ngfx or mine or shaderish(rel):
            hits[rel] = nctl + ngfx + 1000 * len(mine)
            lines.append('shader probe: %s (%d MB%s): control sections %d, code areas %d, captured shaders found %d of %d'
                         % (rel, size >> 20, ', UE3 blocks ' + kind if kind else '', nctl, ngfx, len(mine), len(needles)))
    samples = []
    for pth, rel, size, ext in files:
        if len(samples) >= 4: break
        try:
            with rfs.open(pth, 'rb') as f: h = f.read(4 << 20)
        except OSError: continue
        if h[:4] != _UE3_TAG: continue
        sb = _sample_block(h)
        if sb: samples.append(sb); lines.append('shader probe: %s first packed block %d -> %d bytes: %s (decodes with: %s)' % (rel, sb[1], sb[2], sb[0], sb[3]))
    if kinds: lines.append('shader probe: UE3 packages by block compression: %s' % ', '.join('%s %d' % kv for kv in kinds.most_common()))
    if any(k and 'oodle' in k for k in kinds):
        lines.append('shader probe: packed packages: LZ4 and zlib ones are unpacked by NSPiOS right after this (game files searched for shaders), Oodle ones by the game shell at its next start (DM_OODLE_UE3)')
    lines.append('shader probe: captured shaders located in the files: %d of %d' % (len(found), len(needles)))
    if len(lines) > 60: lines = lines[:1] + sorted(lines[1:-2], key=lambda l: 'found 0 of' in l)[:57] + lines[-2:]
    if split_log.is_file():
        reds = [l.strip() for l in split_log.read_text(encoding='utf-8', errors='replace').splitlines()
                if 'RED' in l or 'red' in l.split(':', 1)[0].lower() or 'rror' in l][-8:]
        lines += ['shader split said: ' + l[:300] for l in reds]
    try: cache.write_text(key + '\n' + '\n'.join(lines) + '\n', encoding='utf-8')
    except OSError: pass
    return lines


def _cap_identity(tb):
    import hashlib
    smap = tb / 'shader_map.tsv'
    rows = sorted(l for l in smap.read_text(encoding='utf-8', errors='replace').splitlines() if _CAP_SRC in l) if smap.is_file() else []
    return hashlib.sha256('\n'.join(rows).encode()).hexdigest()[:16] if rows else ''


_CAP_DROPPED = {}   # reason → keys of the captures the last run did not put into the table (for the pack log)


def _cap_stage(code, ctl=b''):
    """Stage as in nxnative's glslc_stage / sph_stage: type 0 (VertexA) is a vertex shader, and a compute shader can come
    without the header 0x12345679 (GLSLC of SDK 6 and older, e.g. Outlast 2 with SDK 4); then only the
    thread group in the control part (+0x748) gives it away. Both used to be dropped silently here, and the game skipped their work."""
    import struct
    if len(code) < 0x40: return None
    magic = struct.unpack_from('<I', code, 0)[0]
    if magic == 0x12345679: return ('cs', 'compute')
    if magic != 0x12345678:
        if len(ctl) < 0x758: return None
        x, y, z = struct.unpack_from('<3I', ctl, 0x748)   # limits of the console: otherwise it is a wrongly guessed pair
        return ('cs', 'compute') if 0 < x <= 1024 and 0 < y <= 1024 and 0 < z <= 64 and x * y * z <= 2048 else None
    if len(code) < 0x84: return None
    w = struct.unpack_from('<I', code, 0x30)[0]
    if (w >> 10) & 0xf == 0:
        if w & 0x1f != 1: return None
        if len(ctl) >= 0x760:   # with a VertexB part: the same limits as dmsh_build vertex_ab, which otherwise stops the whole build
            a, an, _, b, bn, _ = struct.unpack_from('<6I', ctl, 0x748); c1 = struct.unpack_from('<I', ctl, 0x700)[0]
            if any((a, an, b, bn)):
                bw = struct.unpack_from('<I', code, b)[0] if 0x80 <= b <= len(code) - 0x50 else 0
                if a != 0x30 or not a + an <= c1 <= b or b + bn > len(code) or bw & 0x1f != 1 or (bw >> 10) & 0xf != 1 \
                        or an < 0x50 or bn < 0x50 or (an - 0x50) % 32 or (bn - 0x50) % 32: return None
    return _STAGES.get((w >> 10) & 0xf)


def _cap_record(key, ctl_path, code_path):
    """One capture → (reason, text) = leave it out, or (package, line for shader_map, line for shader_facts, record)."""
    import struct
    if not code_path.is_file(): return 'no code area saved', key
    ctl, code = ctl_path.read_bytes(), code_path.read_bytes()
    if ctl[:4] != _CTL_MAGIC: return 'no control section', key
    if _CTL_MAGIC in code or b'BTCDBTCD' in code + ctl: return 'code area runs into another shader', key
    st = _cap_stage(code, ctl)
    if st is None: return 'unknown stage', '%s (code %s, header %s)' % (key, code[:4].hex(), code[0x30:0x34].hex())
    fact = ''
    if st[0] == 'cs':
        if len(ctl) < 0x758: return 'compute, control section too short', key
        x, y, z = struct.unpack_from('<3I', ctl, 0x748); sh = struct.unpack_from('<I', ctl, 0x754)[0]
        if not x * y * z: return 'compute, no thread group', key
        fact = '%s\t{"local": [%d, %d, %d], "shared": %d}\n' % (key, x, y, z, (sh + 15) // 16 * 16)
    name = '%s_nvncap.bin' % st[0]
    rec = bytearray(b'BTCDBTCD' + bytes.fromhex(key) + bytes(0x28)); struct.pack_into('<2I', rec, 0x28, len(ctl), len(code))
    # Index column fixed at 0: the translator (rec_of) and the shell find a record by its key. With a running
    # number every newly captured shader shifted the lines of all following ones; their cache keys
    # (dmsh_build shader_key includes the line) changed and ALL were translated again (Outlast 2: 6 min for +13)
    return name, '%s\t0\t%s\t%s\t%s%s\n' % (name, st[1], key, _CAP_SRC, key), fact, bytes(rec) + code + ctl


_CAP_VERSION = 'nvncap-v3'   # raise this when _cap_record / _cap_stage decide differently: old results are then no longer valid


def _cap_known(cdir):
    """Results per capture from the last build: key → [state of the files, result of _cap_record with (start, length)
    in the package instead of the record], plus the packages. With new shaders only the new files have to be read."""
    try:
        idx = json.loads((cdir / 'index.json').read_text())
        if idx.get('version') != _CAP_VERSION: return {}, {}
        bins = {n: (cdir / n).read_bytes() for n in idx['sizes']}
        if any(len(bins[n]) != size for n, size in idx['sizes'].items()): return {}, {}
        return idx['known'], bins
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return {}, {}


def add_nvn_capture(pkg, tb, cap):
    import re, shutil
    smap, facts = tb / 'shader_map.tsv', tb / 'shader_facts.tsv'
    for f in pkg.glob('*_nvncap.bin'): f.unlink()
    if smap.is_file():
        keep = [l for l in smap.read_text(encoding='utf-8', errors='replace').splitlines(True) if _CAP_SRC not in l]
        smap.write_text(''.join(keep), encoding='utf-8')
    mine = tb / 'nvncap_facts.txt'   # the keys of the fact lines that come from here (taken out again in the next run)
    if facts.is_file() and mine.is_file():
        old = set(mine.read_text().split())
        keep = [l for l in facts.read_text(encoding='utf-8', errors='replace').splitlines(True) if l.split('\t', 1)[0] not in old]
        facts.write_text(''.join(keep), encoding='utf-8')
    if mine.is_file(): mine.unlink()
    _CAP_DROPPED.clear()
    def drop(why, key): _CAP_DROPPED.setdefault(why, []).append(key)
    if cap is None or not cap.is_dir() or not smap.is_file(): return 0
    have = set()
    for l in smap.read_text(encoding='utf-8', errors='replace').splitlines():
        c = l.split('\t')
        if len(c) >= 4 and not l.startswith('#'): have.add(c[3])
    # Tens of thousands of small files are the slow part on the phone (Outlast: ~19000 pairs, ~90 s): the result stays in
    # the capture folder and is valid as long as the same files (name, size, time) and the same table keys are there
    import hashlib
    ent, stand = [], {}
    with os.scandir(cap) as it:
        for e in it:
            if e.name.endswith(('.ctl', '.code')) and e.is_file():
                stt = e.stat(); stand[e.name] = '%d %d' % (stt.st_size, stt.st_mtime_ns); ent.append('%s %s' % (e.name, stand[e.name]))
    sig = hashlib.sha256((_CAP_VERSION + '\n' + '\n'.join(sorted(ent)) + '\n--\n' + '\n'.join(sorted(have))).encode()).hexdigest()
    cdir = cap / '.nvncap_cache'
    if (cdir / 'sig.txt').is_file() and (cdir / 'sig.txt').read_text().strip() == sig:
        try:
            rows = (cdir / 'rows.tsv').read_text(encoding='utf-8')
            if (cdir / 'dropped.json').is_file(): _CAP_DROPPED.update(json.loads((cdir / 'dropped.json').read_text()))
            fact_text = (cdir / 'facts.tsv').read_text(encoding='utf-8') if (cdir / 'facts.tsv').is_file() else ''
            for b in cdir.glob('*_nvncap.bin'):
                if not _clone(b, pkg / b.name): shutil.copyfile(b, pkg / b.name)
            if rows:
                with open(smap, 'a', encoding='utf-8') as f: f.write(rows)
            if fact_text and facts.is_file():
                with open(facts, 'a', encoding='utf-8') as f: f.write(fact_text)
                mine.write_text(''.join(r.split('\t', 1)[0] + '\n' for r in fact_text.splitlines(True)))
            return rows.count('\n')
        except OSError:
            pass
    recs, rows, fact_rows = {}, [], []
    known, bins = _cap_known(cdir)
    index, sizes = {}, {}
    for ctl_name in sorted(n for n in stand if n.endswith('.ctl')):
        key = ctl_name[:-4].lower()
        code_name = ctl_name[:-4] + '.code'
        if not re.fullmatch('[0-9a-f]{16}', key) or key in have: continue
        state = '%s|%s' % (stand[ctl_name], stand.get(code_name))
        old = known.get(key)
        if old and old[0] == state:
            res = old[1]
            if len(res) == 4: res = (res[0], res[1], res[2], bins[res[0]][res[3][0]:res[3][0] + res[3][1]])
        else:
            res = _cap_record(key, cap / ctl_name, cap / code_name)
        if len(res) == 2:
            drop(*res); index[key] = [state, res]; continue
        name, row, fact, rec = res
        rows.append(row)
        if fact: fact_rows.append(fact)
        recs.setdefault(name, []).append(rec)
        at = sizes.get(name, 0); sizes[name] = at + len(rec)
        index[key] = [state, (name, row, fact, (at, len(rec)))]
        have.add(key)
    for name, lst in recs.items():
        (pkg / name).write_bytes(b''.join(lst))
    if rows:
        with open(smap, 'a', encoding='utf-8') as f: f.write(''.join(rows))
    if fact_rows and facts.is_file():
        with open(facts, 'a', encoding='utf-8') as f: f.write(''.join(fact_rows))
        mine.write_text(''.join(r.split('\t', 1)[0] + '\n' for r in fact_rows))
    try:   # for the next build (the packages by clonefile: no second copy on the phone)
        shutil.rmtree(cdir, ignore_errors=True); cdir.mkdir()
        for name in recs:
            if not _clone(pkg / name, cdir / name): shutil.copyfile(pkg / name, cdir / name)
        (cdir / 'rows.tsv').write_text(''.join(rows), encoding='utf-8')
        (cdir / 'facts.tsv').write_text(''.join(fact_rows), encoding='utf-8')
        (cdir / 'dropped.json').write_text(json.dumps(_CAP_DROPPED))
        (cdir / 'index.json').write_text(json.dumps({'version': _CAP_VERSION, 'sizes': sizes, 'known': index}))
        (cdir / 'sig.txt').write_text(sig + '\n')
    except OSError:
        shutil.rmtree(cdir, ignore_errors=True)
    return len(rows)


def _fix_nxn_pack(src):
    if src.count(_UE_INLINE_OLD) == 1:
        src = src.replace(_UE_INLINE_OLD, _UE_INLINE_NEW)
    return src


def _run_python(args, cwd, env, stdout, stderr):
    """A Python 'process' in the same interpreter. Returns (return value, stdout, stderr)."""
    from nspios_engine import fork_workers
    if not any(os.path.basename(str(a)) == fork_workers.SCRIPT for a in args[:3]) or not fork_workers.wanted():
        return _run_script(args, cwd, env, stdout, stderr)
    # The shader translator with its worker processes (as interpreters, fork_workers.py). When they do not work here, it
    # runs again with threads; what the first run finished is in the shader cache
    env = dict(os.environ if env is None else env)
    count = str(max(2, min(os.cpu_count() or 4, 8)))
    had_fork, fork_workers.failed[:] = hasattr(os, 'fork'), []
    if not had_fork:
        os.fork = lambda: (_ for _ in ()).throw(OSError('no processes on iOS'))   # the script asks whether it exists
    try:
        rc, out, err = _run_script(args, cwd, dict(env, DMSH_PROCS=count), stdout, stderr)
    finally:
        fork_workers.clean_up()
        if not had_fork: del os.fork
    if rc == 0 or not fork_workers.failed: return rc, out, err
    why = 'NSPiOS: the shader workers stopped, the translation goes on without them: %s\n' % fork_workers.failed[0].strip()
    rc, o2, e2 = _run_script(args, cwd, dict(env, DMSH_PROCS='0'), stdout, stderr)
    return rc, out + why + o2, err + e2


def _run_script(args, cwd, env, stdout, stderr):
    code = None
    i = 0
    while i < len(args) and args[i].startswith('-'):
        if args[i] == '-c':
            code = args[i + 1]
            i += 2
            break
        i += 2 if args[i] in ('-X', '-W') else 1
    script_args = args[i:]

    out_buf = io.StringIO() if stdout == subprocess.PIPE else None
    err_buf = io.StringIO() if stderr == subprocess.PIPE else None
    out_target = out_buf or (stdout if hasattr(stdout, 'write') else sys.stdout)
    if stderr == subprocess.STDOUT:
        err_target = out_target
    else:
        err_target = err_buf or (stderr if hasattr(stderr, 'write') else sys.stderr)

    saved_argv, saved_path, saved_cwd = sys.argv[:], sys.path[:], os.getcwd()
    saved_sub = (subprocess.run, subprocess.Popen, subprocess.call, subprocess.check_call, subprocess.check_output)
    saved_env = dict(os.environ)
    saved_modules = set(sys.modules)
    rc = 0
    again = None
    try:
        if env is not None:
            os.environ.clear()
            os.environ.update({k: str(v) for k, v in env.items()})
            os.environ.setdefault('NSPIOS_NATIVE_LIB', saved_env.get('NSPIOS_NATIVE_LIB', ''))
        if cwd:
            os.chdir(cwd)
        with contextlib.redirect_stdout(out_target), contextlib.redirect_stderr(err_target):
            try:
                if code is not None:
                    sys.argv = ['-c'] + script_args
                    exec(compile(code, '<string>', 'exec'), {'__name__': '__main__'})
                else:
                    script = os.path.abspath(script_args[0])
                    sys.argv = [script] + script_args[1:]
                    sys.path.insert(0, os.path.dirname(script))
                    if os.path.basename(script) == 'nxn_pack.py' and _run_nxn_pack(script):
                        pass
                    elif os.path.basename(script) == 'shader_split.py' and _run_shader_split(script):
                        pass
                    else:
                        runpy.run_path(script, run_name='__main__')
            except _Exec as e:
                again = e
            except SystemExit as e:
                if e.code is None:
                    rc = 0
                elif isinstance(e.code, int):
                    rc = e.code
                else:
                    print(e.code, file=sys.stderr)
                    rc = 1
            except BaseException:
                traceback.print_exc()
                rc = 1
    finally:
        sys.argv, sys.path[:] = saved_argv, saved_path
        (subprocess.run, subprocess.Popen, subprocess.call, subprocess.check_call, subprocess.check_output) = saved_sub
        os.chdir(saved_cwd)
        if env is not None:
            os.environ.clear()
            os.environ.update(saved_env)
        # forget the helper modules of the 'process' again so that the next one loads them fresh
        for name in list(sys.modules):
            if name not in saved_modules:
                del sys.modules[name]
    out_text, err_text = (out_buf.getvalue() if out_buf else ''), (err_buf.getvalue() if err_buf else '')
    if again is not None:
        prog = again.argv[0] if again.argv else ''
        if not (prog == sys.executable or os.path.basename(prog).lower().startswith('python')):
            return 1, out_text, err_text + 'NSPiOS: exec of %r is not possible on iOS\n' % prog
        rc, o2, e2 = _run_python(again.argv[1:], cwd, again.env if again.env is not None else env, stdout, stderr)
        return rc, out_text + o2, err_text + e2
    return rc, out_text, err_text


def prepare(args):
    """Copies the bundled packer to a writable folder (it writes into its profiles)."""
    import shutil
    src, dst = Path(args['bundle']), Path(args['dest'])
    tag = (src / 'NSPIOS_PACKER_TAG').read_text().strip() if (src / 'NSPIOS_PACKER_TAG').is_file() else '?'
    stamp = dst / 'NSPIOS_PACKER_TAG'
    if not (stamp.is_file() and stamp.read_text().strip() == tag):
        if dst.exists():
            shutil.rmtree(dst)
        shutil.copytree(src, dst)
    games = dst / 'dm' / 'games'
    if not any((d / 'game.tsv').is_file() for d in games.iterdir()):
        raise RuntimeError('no game profiles in the packer')
    return {'packer': str(dst), 'tag': tag}


# State of the shader libraries that NSPiOS corrects itself (entry_u_side, c1_full/cb_extent after the abort in c1_guard).
# A work folder of an older state is translated again (the shader cache stays, so it is fast).
SHADER_FIX = '2'


def _refresh_stale_shaders(dump):
    import shutil
    for work in Path(dump).glob('*_pack'):
        stamp = work / 'NSPIOS_SHADER_FIX'
        if stamp.is_file() and stamp.read_text().strip() == SHADER_FIX:
            continue
        shutil.rmtree(work / 'build' / 'ios' / 'dmsh_b', ignore_errors=True)
        cache = work / 'shader' / 'cache'
        for old in list(cache.glob('b-*')) if cache.is_dir() else []:
            if old.is_dir():
                shutil.rmtree(old, ignore_errors=True)
            else:
                old.unlink(missing_ok=True)


def _exefs_fingerprint(dump):
    import hashlib
    h = hashlib.sha256()
    dump = Path(dump)
    for exefs in sorted(list(dump.glob('base/exefs')) + list(dump.glob('updates/*/exefs'))):
        for f in sorted(exefs.iterdir()) if exefs.is_dir() else []:
            if f.is_file():
                h.update(f.name.encode() + b'\0')
                with open(f, 'rb') as fh:
                    for chunk in iter(lambda: fh.read(4 << 20), b''):
                        h.update(chunk)
    return h.hexdigest()


def _refresh_stale_rewrite(dump):
    """The packer takes rewritten modules from build/patched without checking their source: code mods or another
    state would otherwise be ignored. Remember the fingerprint of the ExeFS and have it rewritten when it changes."""
    import shutil
    fp = _exefs_fingerprint(dump)
    for work in Path(dump).glob('*_pack'):
        stamp = work / 'NSPIOS_EXEFS'
        old = stamp.read_text().strip() if stamp.is_file() else None
        if old != fp:
            shutil.rmtree(work / 'build' / 'patched', ignore_errors=True)
            try:
                stamp.write_text(fp + '\n')
            except OSError:
                pass


def _mark_shaders(dump):
    for work in Path(dump).glob('*_pack'):
        try:
            (work / 'NSPIOS_SHADER_FIX').write_text(SHADER_FIX + '\n')
        except OSError:
            pass


def _gamedec_tools(packer):
    """Folder with an empty file 'gamedec' when JIT works (otherwise None: the packer then reports what is missing)."""
    try:
        from . import gamedec
        if not gamedec.available():
            return None
    except Exception:
        return None
    d = Path(packer).parent / 'tools'
    try:
        d.mkdir(parents=True, exist_ok=True)
        f = d / 'gamedec'
        if not f.exists():
            f.write_text('NSPiOS: gamedec runs in-process (Native/gamedec.c)\n')
        os.chmod(f, 0o755)
    except OSError:
        return None
    return str(d)


class _PackCancelled(BaseException):
    """Thrown into the packer thread when NSPiOS reports 'Cancel build' (file args['cancel'])."""


@contextlib.contextmanager
def _cancel_watch(path):
    """Watches the cancel file and throws _PackCancelled into the calling thread (at the next Python step;
    running C calls such as zstd or SPIRV-Cross finish first). Returns a function: was it cancelled?"""
    import ctypes, threading
    state = {'hit': False}
    if not path:
        yield lambda: False
        return
    target = threading.get_ident()
    stop = threading.Event()

    def watch():
        while not stop.wait(0.5):
            if os.path.exists(path):
                state['hit'] = True
                ctypes.pythonapi.PyThreadState_SetAsyncExc(ctypes.c_ulong(target), ctypes.py_object(_PackCancelled))
                return

    t = threading.Thread(target=watch, name='nspios-cancel', daemon=True)
    t.start()
    try:
        yield lambda: state['hit']
    except _PackCancelled:
        state['hit'] = True
    finally:
        stop.set()
        t.join(1)
        if state['hit']:
            # take back an exception that has not been delivered yet
            ctypes.pythonapi.PyThreadState_SetAsyncExc(ctypes.c_ulong(target), None)


def pack(args):
    """Packs a game from an unpacked folder (base/exefs, base/romfs).

    args: packer (folder with scripts/nxn_pack.py), shell (shell ZIP), dump (game folder), log (log file),
          optional no_shaders (bool), vk_capture (folder), version (e.g. v0)
    Returns: {"app": path of the finished .app, "work": work folder, "rc": 0}
    """
    _install()
    try:
        from . import gamedec as _gd
        _gd.LOG_PATH = str(Path(args['dump']).parent / 'gamedec.log')
        open(_gd.LOG_PATH, 'w').close()
        _gd.new_run()
        _gd.log('JIT %s' % ('on' if _gd.available() else 'off'))
    except Exception:
        pass
    packer = Path(args['packer'])
    script = packer / 'scripts' / 'nxn_pack.py'
    # The packer otherwise puts its cache (rewritten modules, shader libraries) next to the working directory;
    # on the iPhone that is "/" and not writable
    cache = packer.parent / 'cache'
    cache.mkdir(parents=True, exist_ok=True)
    os.environ['NXN_SHADER_CACHE'] = str(cache)
    os.environ.setdefault('NXN_SHADER_CACHE_GB', '2')   # upstream: 12 GB, too much for an iPhone
    # dmsh_build.py says here how many shaders are translated; the app shows it (GameBuilder.translateProgress)
    done_file = Path(args['dump']).parent / 'shader_progress.json'
    done_file.unlink(missing_ok=True)
    os.environ['DMSH_PROGRESS'] = str(done_file)
    argv = [str(args['shell']), str(args['dump']), '--stop-after', 'assemble', '--keep-work']
    if args.get('no_shaders'):
        argv.append('--no-shaders')
    if args.get('vk_capture'):
        argv += ['--vk-capture', str(args['vk_capture'])]
    if args.get('nvn_capture'):
        os.environ['NSPIOS_NVN_CAPTURE'] = str(args['nvn_capture'])
    else:
        os.environ.pop('NSPIOS_NVN_CAPTURE', None)
    if args.get('version'):
        argv += ['-p', str(args['version'])]
    # Oodle games: with JIT the game's decoder runs natively (gamedec.py). The packer looks for "gamedec" in --tools
    tools = _gamedec_tools(packer)
    if tools:
        argv += ['--tools', tools]

    _refresh_stale_rewrite(args['dump'])
    if not args.get('no_shaders'):
        _refresh_stale_shaders(args['dump'])
    log = Path(args['log'])
    log.parent.mkdir(parents=True, exist_ok=True)
    with open(log, 'w', encoding='utf-8', errors='replace') as f, _cancel_watch(args.get('cancel')) as cancelled:
        rc, _, _ = _run_python([str(script)] + argv, None, None, f, subprocess.STDOUT)
    if cancelled():
        raise Packed('cancelled')
    if rc == 0:
        fp = _exefs_fingerprint(args['dump'])
        for work in Path(args['dump']).glob('*_pack'):
            try:
                (work / 'NSPIOS_EXEFS').write_text(fp + '\n')
            except OSError:
                pass
    if rc == 0 and not args.get('no_shaders'):
        _mark_shaders(args['dump'])
    if rc != 0:
        tail = log.read_text(encoding='utf-8', errors='replace').strip().splitlines()[-25:]
        raise Packed('\n'.join(tail) or f'nxn_pack.py exit {rc}')

    stage = Path(args['dump'])
    apps = sorted(stage.glob('*_pack/stage/Payload/*.app'))
    if not apps:
        raise Packed('the packer finished but left no app tree')
    return {'app': str(apps[-1]), 'work': str(apps[-1].parents[2]), 'rc': rc}


def smoke(args):
    """CI test in the simulator: fake game folder (title ID of Galaxy 2), packer until after the unpack step."""
    import struct, tempfile
    _install()
    root = Path(tempfile.mkdtemp(prefix='nspios-smoke-'))
    exefs, romfs = root / 'base' / 'exefs', root / 'base' / 'romfs'
    exefs.mkdir(parents=True)
    (romfs / 'data').mkdir(parents=True)
    npdm = bytearray(0xC0)
    npdm[0:4] = b'META'
    struct.pack_into('<II', npdm, 0x70, 0x80, 0x40)
    npdm[0x80:0x84] = b'ACI0'
    struct.pack_into('<Q', npdm, 0x90, 0x0100FD8022DAA000)
    (exefs / 'main.npdm').write_bytes(bytes(npdm))
    for m in ('main', 'sdk', 'subsdk0'):
        (exefs / m).write_bytes(b'NSO0' + bytes(0x100))
    (romfs / 'hagi.config').write_text('smoke\n')
    (romfs / 'data' / 'a.bin').write_bytes(bytes(4096))

    log = root / 'smoke.log'
    script = Path(args['packer']) / 'scripts' / 'nxn_pack.py'
    with open(log, 'w', encoding='utf-8', errors='replace') as f:
        rc, _, _ = _run_python([str(script), str(args['shell']), str(root), '--stop-after', 'extract', '--keep-work'],
                               None, None, f, subprocess.STDOUT)
    tail = log.read_text(encoding='utf-8', errors='replace').strip().splitlines()[-12:]
    if rc != 0:
        return {'rc': rc, 'log': '\n'.join(tail)}

    import shutil
    if shutil.which('spirv-cross') != SPIRV:
        return {'rc': 3, 'log': 'spirv-cross is not found through shutil.which'}
    import multiprocessing
    with multiprocessing.Pool() as pool:   # c1_guard.py: without _multiprocessing only with the thread replacement
        if pool.map(abs, [-1, -2], chunksize=64) != [1, 2]:
            return {'rc': 3, 'log': 'multiprocessing.Pool replacement is broken'}
    v = multiprocessing.get_context('fork').Value('i', 0)
    with v.get_lock():
        v.value += 1
    # Tool chain of the shader build as nxnative calls it (upstream's own helper functions, in the interpreter):
    # translator and spirv-cross through dmsh_pch.spawn_run (Popen), tool_lock --check-tools and dmsh_chain under nometal_run
    gfx = Path(args['packer']) / 'dm' / 'gfx' / 'tools'
    xlate = gfx / 'dmsh_xlate_bin' / 'dmsh_xlate'
    sys.path.insert(0, str(gfx))
    try:
        import dmsh_pch
        if hasattr(dmsh_pch, 'spawn_run'):
            r = dmsh_pch.spawn_run([str(xlate), '--source-sha'], capture_output=True, text=True)
            if r.returncode or len(r.stdout.strip()) != 16:
                return {'rc': 3, 'log': 'dmsh_xlate through spawn_run: rc %s %r %r' % (r.returncode, r.stdout[-200:], r.stderr[-200:])}
            r = dmsh_pch.spawn_run([SPIRV, '--revision'], capture_output=True, text=True)
            if r.returncode or not r.stdout.strip():
                return {'rc': 3, 'log': 'spirv-cross through spawn_run: rc %s' % r.returncode}
    finally:
        sys.path.remove(str(gfx))
        sys.modules.pop('dmsh_pch', None)
    genv = dict(os.environ, XLATE=str(xlate), DM_GAME='0100FD8022DAA000')
    for tool in (['tool_lock.py', '--update-lock'], ['dmsh_chain.py', '--header'], ['dmsh_chain.py']):
        with open(log, 'a', encoding='utf-8', errors='replace') as f:
            rc, _, _ = _run_python([str(gfx / 'nometal_run.py'), str(gfx / tool[0])] + tool[1:], None, genv, f, subprocess.STDOUT)
        if rc:
            return {'rc': rc, 'log': '%s failed:\n%s' % (' '.join(tool), '\n'.join(log.read_text(errors='replace').splitlines()[-15:]))}
    import concurrent.futures as _cf
    if not hasattr(_cf.process, 'BrokenProcessPool'):
        return {'rc': 3, 'log': 'concurrent.futures.process stand-in missing'}

    # zstd (game files), built-in commands and a script that restarts itself with os.execve
    from backports import zstd
    frame = bytes.fromhex('28b52ffd60e0009d0000604e5350694f53207a737464200100d1574b12')
    if zstd.decompress(frame) != b'NSPiOS zstd ' * 40:
        return {'rc': 3, 'log': 'zstd decompress is broken'}
    if subprocess.run(['zstd', '-d', '-c', '-q'], input=frame, capture_output=True).stdout != b'NSPiOS zstd ' * 40:
        return {'rc': 3, 'log': 'the zstd command is broken'}
    # Compression: the shader cache (dm/tools/shader_cache.py) stores every entry as a zstd frame
    blob = b'NSPiOS shader cache ' * 500
    c = zstd.ZstdCompressor(level=1)
    for _ in range(2):
        if zstd.decompress(c.compress(blob, mode=zstd.ZstdCompressor.FLUSH_FRAME)) != blob:
            return {'rc': 3, 'log': 'zstd compress is broken'}
    if zstd.decompress(subprocess.run(['zstd', '-c', '-q'], input=blob, capture_output=True).stdout) != blob:
        return {'rc': 3, 'log': 'the zstd command cannot pack'}
    # Folder identity (shader caches on the dump route): nxn_pack.py has to end the way _run_nxn_pack expects
    pack_src = (Path(args['packer']) / 'scripts' / 'nxn_pack.py').read_text(encoding='utf-8')
    if pack_src.rstrip().rfind(_MAIN_GUARD) < 0 or 'def romfs_index_identity(' not in pack_src:
        return {'rc': 3, 'log': 'nxn_pack.py changed: the RomFS folder identity hook no longer applies'}
    ri_src = (Path(args['packer']) / 'dm' / 'tools' / 'romfs_image.py').read_text(encoding='utf-8')
    if 'def file_identity(' not in ri_src or 'def pack(' not in ri_src or 'def entries(' not in ri_src:
        return {'rc': 3, 'log': 'romfs_image.py changed: the NSPiOS pack check hook no longer applies'}
    sc_dir = Path(args['packer']) / 'dm' / 'tools'
    if (sc_dir / 'shader_cache.py').is_file():
        sys.path.insert(0, str(sc_dir))
        try:
            import shader_cache as _sc
            if hasattr(_sc, '_encode') and hasattr(_sc, '_decode'):
                codec, payload = _sc._encode(blob)
                if _sc._decode(codec, payload) != blob or codec == getattr(_sc, 'RAW', None):
                    return {'rc': 3, 'log': 'shader_cache cannot store a compressed entry'}
        except Exception as e:
            return {'rc': 3, 'log': 'shader_cache: %r' % e}
        finally:
            sys.path.remove(str(sc_dir))
    import tempfile
    tdir = Path(tempfile.mkdtemp(prefix='nspios-smoke-'))
    (tdir / 'again.py').write_text("import os, sys\n"
                                   "if 'AGAIN' not in os.environ:\n"
                                   "    os.execve(sys.executable, [sys.executable] + sys.argv, dict(os.environ, AGAIN='1'))\n"
                                   "sys.exit(7)\n")
    if subprocess.run([sys.executable, str(tdir / 'again.py')], capture_output=True).returncode != 7:
        return {'rc': 3, 'log': 'os.execve re-run is broken'}
    if subprocess.run(['cp', '-c', str(tdir / 'again.py'), str(tdir / 'copy.py')]).returncode or not (tdir / 'copy.py').is_file():
        return {'rc': 3, 'log': 'the cp command is broken'}
    if subprocess.run(['sysctl', '-n', 'hw.optional.arm64'], capture_output=True, text=True).stdout.strip() != '1':
        return {'rc': 3, 'log': 'the sysctl command is broken'}
    import shutil as _sh
    _sh.rmtree(tdir, ignore_errors=True)

    # Shader translation as in the finished build: vk_shaders.py with a "capture" from a test shader
    from nspios_engine.selftest import _minimal_compute_spirv
    cap = root / 'vkcap'
    cap.mkdir()
    (cap / '0000000000000001.spv').write_bytes(_minimal_compute_spirv())
    out = root / 'vkout'
    vk = Path(args['packer']) / 'dm' / 'gfx' / 'tools' / 'vk_shaders.py'
    vlog = root / 'vk.log'
    with open(vlog, 'w', encoding='utf-8', errors='replace') as f:
        vrc, _, _ = _run_python([str(vk), str(romfs), str(cap), str(out), '--source-only'],
                                None, None, f, subprocess.STDOUT)
    vtail = vlog.read_text(encoding='utf-8', errors='replace').strip().splitlines()[-12:]
    table = out / 'vk' / 'vk_shaders.tsv'
    if vrc == 0 and not table.is_file():
        vrc = 2
        vtail.append('no vk_shaders.tsv written')
    return {'rc': vrc, 'log': '\n'.join(tail + ['--- vk_shaders.py ---'] + vtail)}
