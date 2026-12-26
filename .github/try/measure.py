"""Size of the GPU code (offline Apple GPU compiler) of every <dir>/*.metal, per variant (a function from text to text)"""
import json, os, re, struct, subprocess, sys, tempfile, shutil
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
D = Path(subprocess.run(['xcrun', '-sdk', 'iphoneos', '-f', 'metal'], capture_output=True, text=True).stdout.strip()).parent
SDK = subprocess.run(['xcrun', '-sdk', 'iphoneos', '--show-sdk-path'], capture_output=True, text=True).stdout.strip()
ARCH = os.environ.get('GPU', 'applegpu_g17p'); ENV = dict(os.environ, SDKROOT=SDK)
def run(c, d):
    r = subprocess.run([str(x) for x in c], capture_output=True, text=True, cwd=d, env=ENV)
    if r.returncode: raise RuntimeError((r.stdout + r.stderr)[-1500:])
    return r.stdout + r.stderr
def host(s, **fc):   # the host's function constants as plain constants
    v = dict(dm_border_off='true', dm_blend_off='false', dm_pool_mark_off='true', dm_sparse_off='true', dm_mwa3_fc='false'); v.update(fc)
    for n, x in v.items():
        s = re.sub(r'constant (\w+) %s \[\[function_constant\(\d+\)\]\];' % n, lambda m: f'constant {m[1]} {n} = {x};', s); s = s.replace(f'is_function_constant_defined({n})', 'true')
    return s
def partner(s):   # a vertex function with the pixel shader's inputs
    m = re.search(r'struct main0_in\s*\{(.*?)\};', s, re.S); f = []
    for ty, nm, loc in re.findall(r'(\w+) (\w+) \[\[user\((\w+)\)', m[1]) if m else []: f.append((ty, nm, loc))
    return ('struct dm_vo { float4 p [[position]]; ' + ' '.join(f'{t} {n} [[user({l})]];' for t, n, l in f) + ' };\nvertex dm_vo dm_vs(uint vid [[vertex_id]], constant float4* q [[buffer(0)]]) { dm_vo o = {}; o.p = q[vid];'
            + ' '.join(f'o.{n} = {t}(q[vid + {i + 1}]{"" if t == "float4" else "." + "xyzw"[:int(t[-1]) if t[-1].isdigit() else 1]});' for i, (t, n, l) in enumerate(f)) + ' return o; }\n')
def text(b, sect):   # bytes of machine code in a pipeline's __vertex / __fragment / __compute part
    def segs(o):
        n, = struct.unpack_from('<I', b, o + 16); p = o + 32
        for _ in range(n):
            c, l = struct.unpack_from('<2I', b, p)
            if c == 0x19:
                for i in range(struct.unpack_from('<I', b, p + 64)[0]):
                    q = p + 72 + 80 * i; yield b[q:q + 16].rstrip(b'\0').decode(), struct.unpack_from('<Q', b, q + 40)[0], o + struct.unpack_from('<I', b, q + 48)[0]
            p += l
    r = 0
    for a, s, o in segs(0):
        if a == sect: r += sum(z for n, z, _ in segs(o) if n == '__text')
    return r
def size(name, s, flags=()):
    kind = 'fs' if re.search(r'^(\[\[early_fragment_tests\]\] )?fragment ', s, re.M) else 'cs' if re.search(r'^kernel ', s, re.M) else 'vs'
    d = tempfile.mkdtemp()
    try:
        if kind == 'vs':   # vertex fetch from a buffer: the same in every variant
            s = s.replace('main0_in in [[stage_in]]', 'constant main0_in* dm_in [[buffer(9)]], uint dm_vid [[vertex_id]]'); s = re.sub(r' \[\[attribute\(\d+\)\]\]', '', s)
            s = re.sub(r'^    main0_out out = \{\};$', '    main0_in in = dm_in[dm_vid]; main0_out out = {};', s, flags=re.M)
        Path(d, 'k.metal').write_text(s + (partner(s) if kind == 'fs' else ''))
        run(['xcrun', '-sdk', 'iphoneos', 'metal', '-c', '-w', '-O2', '-mios-version-min=26.0', '-fpreserve-invariance', *(flags or ['-fmetal-math-mode=relaxed']), 'k.metal', '-o', 'k.air'], d)
        run(['xcrun', '-sdk', 'iphoneos', 'metallib', 'k.air', '-o', 'k.metallib'], d)
        L = {'libraries': {'paths': [{'path': 'k.metallib', 'label': 'L'}]}}
        L['pipelines'] = {'compute_pipelines': [{'compute_function': 'alias:L#main0'}]} if kind == 'cs' else {'render_pipelines': [
            {'vertex_function': 'alias:L#dm_vs', 'fragment_function': 'alias:L#main0', 'color_attachments': [{'pixel_format': f} for f in CF.get(name, ['RGBA16Float'])]} if kind == 'fs' else
            {'vertex_function': 'alias:L#main0', 'color_attachments': [{'pixel_format': 'RGBA8Unorm'}]}]}
        Path(d, 'p.mtlp-json').write_text(json.dumps(L))
        run([D / 'applegpu-nt', '-arch', ARCH, '-platform_version', 'ios', '26.0', '26.0', '-N', 'p.mtlp-json', 'k.metallib', '-o', 'k.bin'], d)
        return text(Path(d, 'k.bin').read_bytes(), {'fs': '__fragment', 'vs': '__vertex', 'cs': '__compute'}[kind])
    except RuntimeError as e: return 'ERR ' + str(e)[-300:]
    finally: shutil.rmtree(d, ignore_errors=True)
CF = {'gbuffer': ['RG11B10Float', 'RGB10A2Unorm', 'RGBA8Unorm', 'RGBA8Unorm', 'RGBA8Unorm'], 'gbuffer16': ['RGBA16Float', 'RGB10A2Unorm', 'RGBA8Unorm', 'RGBA8Unorm', 'RGBA8Unorm'],
      'masked': ['RGBA16Float', 'RGB10A2Unorm', 'RGBA8Unorm', 'RGBA8Unorm'], 'tonemap': ['RGB10A2Unorm'], 'taa': ['RGBA16Float', 'RGBA16Float'], 'ssao': ['RGBA8Unorm']}
WORDS = {'gbuffer': (0, 0o11130), 'gbuffer16': (0, 0o11134), 'masked': (0, 0o1134), 'light': (0, 0), 'forward': (1, 0), 'tonemap': (0, 3), 'taa': (0, 0o44), 'ssao': (0, 1)}   # the host's blend words
def words(n, s):
    if n not in WORDS: return s
    z, r = WORDS[n]; return s.replace('uint m = dm_s.zero, r = dm_s.round;', f'constexpr uint m = {z}u, r = {r}u;')
def now(n, s): return s if n not in WORDS or WORDS[n] != (0, 0) else words(n, s)   # today: compiled out only where both words are 0
HALF = '''        half4 h = half4(c); float4 b = float4(h);   // nearest, then one step back toward zero where that lay beyond
        ushort4 k = as_type<ushort4>(h);
        return float4(as_type<half4>(select(k, k - ushort4(1), abs(b) > abs(c))));
    }
'''
def half(n, s): i = s.find('        uint4 u = as_type<uint4>(c), e ='); return s if i < 0 else s[:i] + HALF + s[s.index('    }\n', i) + 6:]
def sat(n, s): return re.sub(r'precise::clamp\(([^;]*), 0\.0f?, 1\.0f?\)', r'saturate(\1)', s)
def scale(n, s): return re.sub(r'\(\*spvDescriptorSet0\.support_buffer\)\._m5\[0\]\.x', '1.0', re.sub(r'support_buffer\._m5\[\w+\]\.x', '1.0', s))
def bounds(n, s): return re.sub(r'bool (_\d+) = uint\(_\d+\) < \(\(\*spvDescriptorSet0\.\w+_c25\)\._m0\[\d+\]\.\w >> 4u\);', r'bool \1 = true;', s)
def isn(n, s): return re.sub(r'select\((_\d+), float\d?\(0\.0\), isnan\(\1\)\)', r'\1', s)
def h8(n, s): return s.replace('    float4 s = m == 1u ?', '    if (m == 1u) return float4(half4(rint(saturate(c) * 255.0f)) * half4(1.0h / 255.0h));\n    float4 s = m == 1u ?')
SAFE = re.compile(r'(?:in\.\w+\.[xyzw]|gl_FragCoord\.[xyzw]|\(\*spvDescriptorSet0\.\w+\)\._m0\[\d+\]\.[xyzw]|_\d+|-?[0-9.]+(?:e-?\d+)?|fma|precise::clamp|precise::min|precise::max|floor|trunc|abs|cos|sin|float[234]?|[-+*(), ])+')
def isafe(n, s):   # no NaN from finite inputs: only sums, products, clamps of inputs, uniforms and constants
    ok = set()
    for m in re.finditer(r'^ *float[234]? (_\d+) = ([^;]*);$', s, re.M):
        if SAFE.fullmatch(m[2]) and all(x in ok for x in re.findall(r'_\d+', re.sub(r'\._?m\d*\[\d+\]|in\.\w+|spvDescriptorSet0\.\w+', '', m[2]))): ok.add(m[1])
    return re.sub(r'select\((_\d+), float\d?\(0\.0\), isnan\(\1\)\)', lambda m: m[1] if m[1] in ok else m[0], s)
def lite(n, s): return re.sub(r'select\(0\.0, (\(\*spvDescriptorSet0\.\w+\)\._m0\[(_\d+) \? _\d+ : 0\]\[_\d+\]), \2\)', r'\1', s)
def zero(n, s): return re.sub(r'(_\d+) = (_\d+) \? 0\.0 : (_\d+);(?=\n)', lambda m: f'{m[1]} = {m[3]};' if re.search(r'float %s = precise::max\(0\.0, ' % m[3], s) else m[0], s)
def loops(n, s): return re.sub(r' && dm_lg_go\([^)]*\)', '', s)
def flags_fast(n, s): return s
STEPS = [('now', now), ('words', words), ('half', half), ('scale', scale), ('h8', h8), ('isafe', isafe), ('isnan', isn), ('zero', zero), ('lite', lite), ('bounds', bounds), ('loops', loops)]
if __name__ == '__main__':
    src = Path(sys.argv[1]); jobs = {}
    with ThreadPoolExecutor(os.cpu_count()) as ex:
        T = {p.stem: host(p.read_text()) for p in sorted(src.glob('*.metal')) if not p.name.endswith('.raw.metal')}; T['gbuffer16'] = T['gbuffer']
        for n, s in T.items():
            jobs[n, 'now'] = ex.submit(size, n, now(n, s)); t = s
            for k, f in STEPS[1:]:
                u = f(n, t); jobs[n, k] = ex.submit(size, n, u) if u != t else None; t = u

            o = subprocess.run([sys.argv[2], str(src / (n.replace('16', '') + '.metal')), '0'], capture_output=True, text=True).stdout
            if o:
                z, r = WORDS.get(n, (0, 0)); o = host(o); o = o.replace('constant uint dm_bz_fc [[function_constant(217)]];', f'constant uint dm_bz_fc = {z}u;').replace('constant uint dm_rop_fc [[function_constant(221)]];', f'constant uint dm_rop_fc = {r}u;')
                for x in ('dm_bz_fc', 'dm_rop_fc'): o = o.replace(f'is_function_constant_defined({x})', 'true')
            jobs[n, 'OPT'] = ex.submit(size, n, o) if o else None
            jobs[n, 'none'] = ex.submit(size, n, t.replace('constexpr uint m = ', 'return; constexpr uint m = '))
    import time
    def comp(s, k):
        d = tempfile.mkdtemp(); Path(d, 'k.metal').write_text(s); t = time.time()
        for _ in range(3): run(['xcrun', '-sdk', 'iphoneos', 'metal', '-w', '-mios-version-min=26.0', '-fpreserve-invariance', '-fmetal-math-mode=relaxed', 'k.metal', '-o', 'k.metallib'], d)
        return (time.time() - t) / 3 * 1000, Path(d, 'k.metallib').stat().st_size
    def cut(s):
        i = s.find('fragment main0_out_u main0_u('); return s if i < 0 else s[:i] + s[s.index('\n}\n', i) + 3:]
    comp('kernel void a(){}', 0)
    for n, s in T.items(): print('compile', n, 'ms, bytes: empty %d %d  full %d %d  without main0_u %d %d' % (*comp('kernel void a(){}', 0), *comp(s, 0), *comp(cut(s), 0)))
    ks = [k for k, _ in STEPS] + ['none', 'OPT']; print('%-10s' % 'shader', *('%8s' % k for k in ks))
    for n in T: print('%-10s' % n, *('%8s' % (jobs[n, k].result() if jobs[n, k] else '.') for k in ks))
