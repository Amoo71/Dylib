"""py/nspios_engine/msl_workers.py: the shader translator's text rules in interpreters of their own give what they give here.

    python3 -IB scripts/test_msl_workers.py [packer]

Without a packer only made-up rules run. With one, every rule that takes a source runs on Metal shaders made here with
glslangValidator and spirv-cross (apt-get install glslang-tools spirv-cross), once directly and once through the workers.
"""
import importlib, inspect, os, pickle, shutil, subprocess, sys, tempfile, textwrap, threading, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / 'py'))
from nspios_engine import msl_workers as mw   # noqa: E402

fails = []
def check(what, ok, more=''):
    print(('ok   ' if ok else 'FAIL ') + what + (' ' + str(more) if more else ''), flush=True)
    if not ok: fails.append(what)

work = Path(tempfile.mkdtemp(prefix='msl-workers-'))
LONG = 'float4 a = foo(b.xyz, c[1]);\n' * 200

# --- made-up rules: what may go over and what has to stay
(work / 'fake').mkdir()
(work / 'fake' / 'dmsh_rewrite.py').write_text(textwrap.dedent('''
    import re, threading, _interpreters
    def where(src): return _interpreters.get_current()[0]
    def inner(src): return where(src)
    def outer(src): return where(src), inner(src)
    def swap(src, a, b='x'): return re.sub(a, b, src), {'n': len(src)}
    def refuses(src): raise ValueError('no such shape')
    def exits(src): raise SystemExit('[RED] no main')
    def changes(src, table): table['seen'] = 1; return len(table)
    def gives_function(src): return lambda: src
    def reads(src, table): return sorted(table)
    def slow(src):
        n = 0
        for i in range(1500000): n += i & 3
        return n
    CONST = 5
'''))
sys.path.insert(0, str(work / 'fake'))
said = []
with mw.active(said.append, 4) as on:
    check('several interpreters in one process', on.workers is not None, said)
    import dmsh_rewrite as r
    main = __import__('_interpreters').get_current()[0]
    check('a long source runs in another interpreter', r.where(LONG) != main)
    check('a short one stays here', r.where('x') == main)
    check('what a rule calls stays with it', len(set(r.outer(LONG))) == 1)
    check('arguments and results', r.swap(LONG, 'foo', b='bar') == (LONG.replace('foo', 'bar'), {'n': len(LONG)}))
    check('a constant is untouched', r.CONST == 5)
    check('the source of a rule can still be read', 're.sub(a, b, src)' in inspect.getsource(r.swap))
    try: r.refuses(LONG); check('an error comes through', False)
    except ValueError as e: check('an error comes through', str(e) == 'no such shape')
    try: r.exits(LONG); check('sys.exit comes through', False)
    except SystemExit as e: check('sys.exit comes through', str(e) == '[RED] no main' and not on.workers.never)
    t = {}
    check('a rule that changes its arguments runs here', r.changes(LONG, t) == 1 and t == {'seen': 1} and ('dmsh_rewrite', 'changes') in on.workers.never)
    check('a rule that returns a function runs here', r.gives_function(LONG)() == LONG and ('dmsh_rewrite', 'gives_function') in on.workers.never)
    check('a rule that only reads its table goes over', r.reads(LONG, {'b': 1, 'a': 2}) == ['a', 'b'] and ('dmsh_rewrite', 'reads') not in on.workers.never)
    i, q = on.workers.free[-1]   # an answer that its caller never took
    on.workers.Q.put(q, pickle.dumps((-1, 0, 'old')), 0, *on.workers.tail)
    check('a left-over answer is not mistaken for the next one', r.where(LONG) != 'old')

    def timed(n):
        t0 = time.time(); ts = [threading.Thread(target=r.slow, args=(LONG,)) for _ in range(n)]
        [x.start() for x in ts]; [x.join() for x in ts]
        return time.time() - t0
    timed(4); one, four = timed(1), timed(4)
    cores = len(os.sched_getaffinity(0)) if hasattr(os, 'sched_getaffinity') else os.cpu_count()
    check('four rules at a time', cores < 4 or four < 2.5 * one, '1: %.2f s, 4: %.2f s on %d cores' % (one, four, cores))
    out, bad = {}, []
    def many(k):
        for j in range(40):
            if r.swap(LONG + str(k * 100 + j), 'foo', b='q%d' % k)[0] != LONG.replace('foo', 'q%d' % k) + str(k * 100 + j): bad.append((k, j))
    ts = [threading.Thread(target=many, args=(k,)) for k in range(8)]
    [x.start() for x in ts]; [x.join() for x in ts]
    check('eight threads get their own answers', not bad, bad[:3])
check('closed again', 'dmsh_rewrite' not in sys.modules and not any(isinstance(f, mw._Finder) for f in sys.meta_path), said[-1:])
os.environ['NSPIOS_MSL_WORKERS'] = '0'
with mw.active(said.append) as on:
    import dmsh_rewrite as r
    check('switched off', on.workers is None and r.where(LONG) == main)
del os.environ['NSPIOS_MSL_WORKERS']
sys.modules.pop('dmsh_rewrite', None); sys.path.remove(str(work / 'fake'))

# --- the packer's own rules on real Metal sources
if len(sys.argv) > 1:
    tools = Path(sys.argv[1]) / 'dm' / 'gfx' / 'tools'
    sys.path.insert(0, str(tools)); sys.path.insert(0, str(Path(sys.argv[1]) / 'dm' / 'tools'))
    FS = '''#version 450
layout(set=0, binding=0, std140) uniform cb0 { vec4 c[64]; } cbuf0;
layout(set=0, binding=1, std140) uniform cb1 { ivec4 k[16]; } cbuf1;
layout(set=0, binding=8) uniform sampler2D t0; layout(set=0, binding=9) uniform sampler2D t1; layout(set=0, binding=10) uniform sampler2DArrayShadow t2;
layout(location=0) in vec4 in_attr0; layout(location=1) in vec4 in_attr1; layout(location=2) flat in ivec4 in_attr2;
layout(location=0) out vec4 out0; layout(location=1) out vec4 out1;
void main() {
  vec4 s = texture(t0, in_attr0.xy) * cbuf0.c[1]; float a = 0.0; int n = cbuf1.k[0].x;
%s
  if (s.w < cbuf0.c[3].x) discard;
  a += texture(t2, vec4(in_attr1.xyz, gl_FragCoord.z)); s.xyz = clamp(s.xyz * a, 0.0, 1.0);
  for (int i = 0; i < n; i++) { s += textureLod(t1, in_attr0.zw + cbuf0.c[i & 63].xy, 0.0); if ((in_attr2.x >> i & 1) != 0) break; }
  out0 = s; out1 = vec4(min(a, s.x), max(s.y, a), fract(s.z), 1.0);
}'''
    VS = '''#version 450
layout(set=0, binding=0, std140) uniform cb0 { vec4 c[64]; } cbuf0;
layout(location=0) in vec4 in_attr0; layout(location=1) in uvec4 in_attr1; layout(location=2) in vec4 in_attr2;
layout(location=0) out vec4 out_attr0; layout(location=1) out vec4 out_attr1;
void main() {
  vec4 p = in_attr0; vec4 s = in_attr2; float a = 1.0;
%s
  gl_Position = vec4(dot(p, cbuf0.c[0]), dot(p, cbuf0.c[1]), dot(p, cbuf0.c[2]), dot(p, cbuf0.c[3]));
  out_attr0 = s * a; out_attr1 = vec4(in_attr1) + cbuf0.c[in_attr1.x & 63u];
}'''
    CS = '''#version 450
layout(local_size_x=8, local_size_y=8) in; shared uint pile[64];
layout(set=0, binding=0, std140) uniform cb0 { vec4 c[64]; } cbuf0;
layout(set=1, binding=0, std430) buffer b0 { uint d[]; } sb0; layout(set=0, binding=9, rgba8) uniform writeonly image2D im;
void main() {
  vec4 s = vec4(gl_GlobalInvocationID, 1.0); float a = 0.5; uint i = gl_LocalInvocationIndex;
%s
  atomicAdd(pile[i], uint(s.x)); memoryBarrierShared(); barrier();
  while ((sb0.d[i] & 1u) == 0u) { sb0.d[i] += pile[i]; i++; if (i > 63u) break; }
  imageStore(im, ivec2(gl_GlobalInvocationID.xy), s * a);
}'''
    lines = '\n'.join('  s.%s = fma(s.%s, cbuf0.c[%d].%s, a) + min(s.w, cbuf0.c[%d].y); a = max(a * s.%s, 0.25);'
                      % ('xyzw'[k % 4], 'yzwx'[k % 4], k % 64, 'xyzw'[k % 4], (k * 7) % 64, 'zwxy'[k % 4]) for k in range(150))
    cross = shutil.which('spirv-cross'); glslang = shutil.which('glslangValidator')
    check('glslangValidator and spirv-cross', bool(cross and glslang))
    msl = {}
    for ext, src in (('frag', FS), ('vert', VS), ('comp', CS)) if cross and glslang else ():
        f = work / ('s.' + ext); f.write_text(src.replace('%s', lines))
        r1 = subprocess.run([glslang, '-V', str(f), '-o', str(f) + '.spv'], capture_output=True, text=True)
        r2 = subprocess.run([cross, str(f) + '.spv', '--msl', '--msl-version', '30000'], capture_output=True, text=True) if not r1.returncode else r1
        check('a Metal source for .' + ext, not r2.returncode, (r2.stderr or r1.stdout)[-300:] if r2.returncode else len(r2.stdout))
        msl[ext] = r2.stdout

    def answer(f, *a):
        try: v = f(*a)
        except BaseException as e: return 'raises ' + type(e).__name__ + ': ' + str(e)
        try: return pickle.dumps(v, 5)
        except Exception: return 'returns ' + type(v).__name__
    def rules():
        found = {}
        for m in mw.MODULES:
            if not (tools / (m + '.py')).is_file(): continue
            for n, f in vars(importlib.import_module(m)).items():
                if not inspect.isfunction(f) or f.__module__ != m or n.startswith('_'): continue
                need = [p for p in inspect.signature(f).parameters.values() if p.default is p.empty and p.kind in (p.POSITIONAL_ONLY, p.POSITIONAL_OR_KEYWORD)]
                if len(need) == 1 and need[0].name in ('src', 'msl', 'source', 'text', 's', 'full'): found[m, n] = f
        return found
    here, t0 = {}, time.time()
    for k, f in rules().items():
        for ext, src in msl.items(): here[(*k, ext)] = answer(f, src)
    t_here = time.time() - t0
    for m in mw.MODULES: sys.modules.pop(m, None)
    said.clear(); there, lock = {}, threading.Lock()
    with mw.active(said.append, 4) as on:
        todo = [((*k, ext), f, src) for k, f in rules().items() for ext, src in msl.items()]
        def runner(part):
            for k, f, src in part:
                v = answer(f, src)
                with lock: there[k] = v
        t0 = time.time(); ts = [threading.Thread(target=runner, args=(todo[k::4],)) for k in range(4)]
        [x.start() for x in ts]; [x.join() for x in ts]; t_there = time.time() - t0
        sent = on.workers.calls if on.workers else 0
        # the rate once everything is loaded: whole shaders (all rules one after the other), four at a time, with and without
        def rate(rounds=12):
            t0 = time.time(); ts = [threading.Thread(target=lambda: [answer(f, src) for _ in range(rounds) for _k, f, src in todo]) for _ in range(4)]
            [x.start() for x in ts]; [x.join() for x in ts]
            return time.time() - t0
        rate(1); with_w = rate(); mw._inline.on = True
        plain = [(k, inspect.unwrap(f), src) for k, f, src in todo]
        t0 = time.time(); [answer(f, src) for _ in range(12) for _k, f, src in plain]; one = time.time() - t0; mw._inline.on = False
        print('48 rounds: %.2f s on one core, %.2f s with 4 workers' % (one * 4, with_w))
        check('the workers are faster', cores < 4 or with_w < one * 4 * 0.7)
    diff = [k for k in here if pickle.loads(here[k]) != pickle.loads(there[k])] if all(isinstance(v, bytes) for v in here.values()) else \
           [k for k in here if (here[k] != there[k] if not (isinstance(here[k], bytes) and isinstance(there[k], bytes)) else pickle.loads(here[k]) != pickle.loads(there[k]))]
    print('%d rules, %.2f s here, %.2f s with 4 workers; %s' % (len(here), t_here, t_there, said))
    check('at least 30 of the packer\'s rules tried', len({k[:2] for k in here}) >= 30, len({k[:2] for k in here}))
    check('every rule answers the same', len(here) == len(there) and not diff, diff[:5])
    check('most of them ran in the workers', sent >= len(here) // 2, '%d of %d' % (sent, len(here)))
    build = (tools / 'dmsh_build.py').read_text(encoding='utf-8')
    check('dmsh_build.py still calls the rules through their modules', build.count('dmsh_rewrite.') >= 20 and 'import dmsh_geometry' in build)

shutil.rmtree(work, ignore_errors=True)
print('FAILED: ' + ', '.join(fails) if fails else 'all ok')
sys.exit(bool(fails))
