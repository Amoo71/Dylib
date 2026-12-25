"""Access to the native libraries in NSPiOSNative.framework (SPIRV-Cross, lz4, capstone)."""
import ctypes, os, tempfile, threading

_lib = ctypes.CDLL(os.environ['NSPIOS_NATIVE_LIB'])

_lib.nspios_spirv_cross_main.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_char_p)]
_lib.nspios_spirv_cross_main.restype = ctypes.c_int

REVISION = 'vulkan-sdk-1.4.357.0 (NSPiOS, in-process)'


def spirv_cross(args):
    """Runs the spirv-cross CLI inside the process. Returns (return value, output).

    Without --output it writes to a temp file and returns its content as 'stdout',
    so that parallel calls do not share the standard output.
    """
    args = [str(a) for a in args]
    if '--revision' in args or list(args) == ['--version']:   # the packer's tool fingerprint
        return 0, REVISION + '\n'
    tmp = None
    if '--output' not in args:
        fd, tmp = tempfile.mkstemp(suffix='.spvc')
        os.close(fd)
        args += ['--output', tmp]
    argv = [b'spirv-cross'] + [a.encode() for a in args]
    arr = (ctypes.c_char_p * len(argv))(*argv)
    rc = _lib.nspios_spirv_cross_main(len(argv), arr)
    out = ''
    if tmp:
        try:
            with open(tmp, encoding='utf-8', errors='replace') as f:
                out = f.read()
        finally:
            os.remove(tmp)
    return rc, out


def spirv_to_msl(spirv: bytes, extra=()):
    with tempfile.TemporaryDirectory() as d:
        src = os.path.join(d, 'in.spv')
        with open(src, 'wb') as f:
            f.write(spirv)
        rc, out = spirv_cross([src, '--msl', *extra])
        if rc != 0:
            raise RuntimeError(f'spirv-cross failed ({rc})')
        return out


# --- nxnative's shader translator (dmsh_xlate, NativeAOT) -------------------------------------------------------------

_xlate = None
_xlate_lock = threading.Lock()


def xlate_available():
    p = os.environ.get('NSPIOS_XLATE_LIB', '')
    return bool(p) and os.path.exists(p)


def dmsh_xlate(args):
    """Runs dmsh_xlate inside the process (like the CLI). Returns (return value, stdout, stderr).

    New builds: every call writes to temp files of its own (nspios_dmsh_xlate_run), so calls run in parallel.
    Older library (or NSPIOS_XLATE_SERIAL=1): redirect descriptors 1/2, one at a time.
    """
    global _xlate
    if not xlate_available():
        return 127, '', 'NSPiOS: the shader translator (NSPiOSXlate.framework) is missing from this build\n'
    if _xlate is None:
        _xlate = ctypes.CDLL(os.environ['NSPIOS_XLATE_LIB'])
        _xlate.nspios_dmsh_xlate_main.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_char_p)]
        _xlate.nspios_dmsh_xlate_main.restype = ctypes.c_int
    argv = [str(a).encode() for a in args]
    arr = (ctypes.c_char_p * max(len(argv), 1))(*argv)
    run_to = getattr(_xlate, 'nspios_dmsh_xlate_run', None)
    if run_to is not None and os.environ.get('NSPIOS_XLATE_SERIAL') != '1':
        # Output descriptors of its own per call: several translations run at the same time (ctypes releases the GIL),
        # so dmsh_build.py really uses its J threads
        run_to.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_char_p), ctypes.c_int, ctypes.c_int]
        run_to.restype = ctypes.c_int
        with tempfile.TemporaryFile() as fo, tempfile.TemporaryFile() as fe:
            rc = run_to(len(argv), arr, fo.fileno(), fe.fileno())
            fo.seek(0); fe.seek(0)
            out = fo.read().decode('utf-8', 'replace')
            err = fe.read().decode('utf-8', 'replace')
    else:
      with _xlate_lock:
          out_fd, out_path = tempfile.mkstemp(suffix='.out')
          err_fd, err_path = tempfile.mkstemp(suffix='.err')
          import sys
          for stream in (sys.stdout, sys.stderr):
              try:
                  stream.flush()
              except Exception:
                  pass
          saved_out, saved_err = os.dup(1), os.dup(2)
          try:
              os.dup2(out_fd, 1)
              os.dup2(err_fd, 2)
              rc = _xlate.nspios_dmsh_xlate_main(len(argv), arr)
          finally:
              os.dup2(saved_out, 1)
              os.dup2(saved_err, 2)
              os.close(saved_out)
              os.close(saved_err)
              os.close(out_fd)
              os.close(err_fd)
          with open(out_path, encoding='utf-8', errors='replace') as f:
              out = f.read()
          with open(err_path, encoding='utf-8', errors='replace') as f:
              err = f.read()
          os.remove(out_path)
          os.remove(err_path)
    # In case .NET writes through NSLog after all ("2026-01-01 12:00:00.000 NSPiOS[1:2] text"): remove the prefix, and
    # count output without [RED] as stdout (where the packer expects e.g. the source checksum).
    import re
    nslog = re.compile(r'^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+ \S+\[\d+:\d+\] ')
    if any(nslog.match(l) for l in err.splitlines()):
        lines = [nslog.sub('', l) for l in err.splitlines()]
        if not out.strip():
            out = ''.join(l + '\n' for l in lines if not l.startswith('[RED]'))
            err = ''.join(l + '\n' for l in lines if l.startswith('[RED]'))
        else:
            err = ''.join(l + '\n' for l in lines)
    return rc, out, err
