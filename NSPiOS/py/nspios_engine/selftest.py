"""Self-test of the engine: Python, capstone, lz4 and SPIRV-Cross inside the process."""
import struct, sys


def _minimal_compute_spirv():
    """Smallest valid SPIR-V compute shader (void main() {})."""
    def op(code, *words):
        return [((len(words) + 1) << 16) | code, *words]
    main_word = struct.unpack('<I', b'main')[0]
    words = [0x07230203, 0x00010000, 0, 5, 0]
    words += op(17, 1)                      # OpCapability Shader
    words += op(14, 0, 1)                   # OpMemoryModel Logical GLSL450
    words += op(15, 5, 1, main_word, 0)     # OpEntryPoint GLCompute %1 "main"
    words += op(16, 1, 17, 1, 1, 1)         # OpExecutionMode %1 LocalSize 1 1 1
    words += op(19, 2)                      # %2 = OpTypeVoid
    words += op(33, 3, 2)                   # %3 = OpTypeFunction %2
    words += op(54, 2, 1, 0, 3)             # %1 = OpFunction %2 None %3
    words += op(248, 4)                     # %4 = OpLabel
    words += op(253)                        # OpReturn
    words += op(56)                         # OpFunctionEnd
    return struct.pack(f'<{len(words)}I', *words)

# A script of the shape of dmsh_build.py, small, for fork_workers.py: here and in scripts/test_fork_workers.py
SMALL_CACHE = '''
import threading
class Store:
    v2, resets = True, 0
    def __init__(self): self.d, self.lock = {}, threading.Lock()
    def put(self, k, v): self.d[k] = v
    def get(self, k): return self.d.get(k)
    def forget(self): pass
class Served:
    def __init__(self, store, n): self.store = store
    def start(self): pass
    def _serve(self, conn):
        try:
            while True: op, a = conn.recv(); conn.send(getattr(self.store, op)(*a))
        except (EOFError, OSError): pass
class Remote:
    def __init__(self, conn, v2, resets): self.conn = conn
    def put(self, *a): self.conn.send(('put', a)); return self.conn.recv()
    def get(self, *a): self.conn.send(('get', a)); return self.conn.recv()
'''
SMALL_BUILD = '''
import collections, concurrent.futures as cf, json, multiprocessing, os, sys, threading, shader_cache, _interpreters
PROCS = int(os.environ.get('DMSH_PROCS', 0))
if PROCS and not hasattr(os, 'fork'): PROCS = 0
STORE = shader_cache.Store()
keys = ['k%d' % i for i in range(200)]
TABLE = {k: i for i, k in enumerate(keys)}; STATS = collections.Counter(); COUNTERS = (STATS,); GUARD = threading.Lock()
RULES = [(lambda x: x, 1)]   # cannot be copied, and no worker needs it
HANDLE = open(os.devnull)    # the same
def rule(n):
    s = 0
    for i in range(400000): s += i ^ n
    return s
def fin(key):
    with GUARD: STATS['n'] += 1
    STORE.put(key, rule(TABLE[key]))
    if key == os.environ.get('BREAK'): raise ValueError('broken shader')
    EXTRA
    if key == 'k7': print('a line from', key)
    return key, STORE.get(key), _interpreters.get_current()[0]
def worker_start():
    global STORE
    STORE = SERVED.worker()
def fin_worker(key):
    for c in COUNTERS: c.clear()
    return fin(key), [dict(c) for c in COUNTERS]
SERVED = shader_cache.Served(STORE, PROCS) if PROCS else None
px = cf.ProcessPoolExecutor(PROCS, mp_context=multiprocessing.get_context('fork'), initializer=worker_start) if PROCS else None
if px: px.submit(int).result(); SERVED.start()
if px:
    got = []
    for f in [px.submit(fin_worker, k) for k in keys]:
        r, counts = f.result(); got.append(r)
        for c, n in zip(COUNTERS, counts): c.update(n)
    px.shutdown()
else:
    with cf.ThreadPoolExecutor(4) as ex: got = list(ex.map(fin, keys))
print('RESULT', json.dumps([[g[:2] for g in got], STATS['n'], len(STORE.d), len({g[2] for g in got})]))
'''


def small_build(folder, extra='pass', env=None):
    """Runs it like the packer runs dmsh_build.py -> (return value, [results, count, stored, interpreters used] or None, seconds, output)"""
    import json, os, subprocess, time
    from nspios_engine import packer
    packer._install()
    with open(os.path.join(folder, 'shader_cache.py'), 'w') as f: f.write(SMALL_CACHE)
    script = os.path.join(folder, 'dmsh_build.py')
    with open(script, 'w') as f: f.write(SMALL_BUILD.replace('EXTRA', extra))
    t0 = time.time()
    rc, out, _ = packer._run_python([script], None, dict(os.environ, **(env or {})), subprocess.PIPE, subprocess.STDOUT)
    line = [l for l in out.splitlines() if l.startswith('RESULT ')]
    return rc, json.loads(line[-1][7:]) if line else None, time.time() - t0, out


def _step(name):
    print(f'[selftest] {name}', flush=True)


def run(_args=None):
    _step('python ' + sys.version.split()[0])
    result = {'python': sys.version.split()[0], 'platform': sys.platform}

    _step('ctypes')
    import ctypes, os
    ctypes.CDLL(os.environ['NSPIOS_NATIVE_LIB'])

    _step('capstone')

    import capstone
    md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM)
    code = bytes.fromhex('1f2003d5' 'e0031faa' 'c0035fd6')   # nop; mov x0, xzr; ret
    insns = [f'{i.mnemonic} {i.op_str}'.strip() for i in md.disasm(code, 0)]
    assert insns == ['nop', 'mov x0, xzr', 'ret'], insns
    result['capstone'] = '.'.join(map(str, capstone.cs_version()[:2]))

    _step('lz4')
    import lz4.block
    data = b'NSPiOS ' * 4096
    packed = lz4.block.compress(data, store_size=False)
    assert lz4.block.decompress(packed, uncompressed_size=len(data)) == data
    result['lz4'] = f'{len(data)} -> {len(packed)} B'

    _step('spirv-cross')
    from nspios_engine import native
    msl = native.spirv_to_msl(_minimal_compute_spirv())
    assert 'kernel void main0' in msl, msl[:200]
    result['spirv_cross'] = 'ok'

    if native.xlate_available():
        _step('dmsh_xlate')
        rc, out, err = native.dmsh_xlate(['--source-sha'])
        sha = out.strip()
        assert rc == 0 and len(sha) == 16, (rc, out, err)
        result['dmsh_xlate'] = sha
    else:
        result['dmsh_xlate'] = 'missing'
    _step('interpreters')   # the shader translation on all cores (fork_workers.py)
    import tempfile
    with tempfile.TemporaryDirectory() as d: rc, got, seconds, out = small_build(d)
    assert rc == 0 and got and got[1:3] == [200, 200], out[-2000:]
    assert got[3] >= 2, 'the shader workers fell back to threads: ' + out[-2000:]
    result['interpreters'] = '%d, %.1f s' % (got[3], seconds)
    _step('done')
    return result
