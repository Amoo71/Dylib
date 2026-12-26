"""Size of the GPU code (offline Apple GPU compiler) of every <dir>/*.metal, per variant (a function from text to text)"""
import json, os, re, subprocess, sys, tempfile, shutil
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
def size(name, s, keep=None):
    kind = 'fs' if re.search(r'^(\[\[early_fragment_tests\]\] )?fragment ', s, re.M) else 'cs' if re.search(r'^kernel ', s, re.M) else 'vs'
    d = tempfile.mkdtemp()
    try:
        Path(d, 'k.metal').write_text(s + (partner(s) if kind == 'fs' else ''))
        run(['xcrun', '-sdk', 'iphoneos', 'metal', '-c', '-w', '-O2', '-mios-version-min=26.0', '-fpreserve-invariance', '-fmetal-math-mode=relaxed', 'k.metal', '-o', 'k.air'], d)
        run(['xcrun', '-sdk', 'iphoneos', 'metallib', 'k.air', '-o', 'k.metallib'], d)
        L = {'libraries': {'paths': [{'path': 'k.metallib', 'label': 'L'}]}}
        L['pipelines'] = {'compute_pipelines': [{'compute_function': 'alias:L#main0'}]} if kind == 'cs' else {'render_pipelines': [
            {'vertex_function': 'alias:L#dm_vs', 'fragment_function': 'alias:L#main0', 'color_attachments': [{'pixel_format': f} for f in CF]}]}
        Path(d, 'p.mtlp-json').write_text(json.dumps(L))
        run([D / 'applegpu-nt', '-arch', ARCH, '-platform_version', 'ios', '26.0', '26.0', '-N', 'p.mtlp-json', 'k.metallib', '-o', 'k.bin'], d)
        if keep: shutil.copy(Path(d, 'k.bin'), keep)
        o = run([D / 'metal-objdump', '--all-headers', 'k.bin'], d)
        return o, Path(d, 'k.bin').stat().st_size
    finally: shutil.rmtree(d, ignore_errors=True)
CF = ['RGBA16Float', 'RGB10A2Unorm', 'RGBA8Unorm', 'RGBA8Unorm', 'RGBA8Unorm']
if __name__ == '__main__':
    src = Path(sys.argv[1])
    for p in sorted(src.glob('*.metal')):
        if p.name.endswith('.raw.metal'): continue
        s = host(p.read_text())
        if 'vertex main0_out' in s: continue
        try: o, n = size(p.stem, s, src / (p.stem + '.gpu'))
        except RuntimeError as e: print(p.stem, 'FAILED', e); continue
        print(p.stem, n)
        if p.stem in ('tonemap', 'tiled'): print(o[:6000])
    for a in (['-d'], ['--disassemble-all'], ['--macho', '-d'], ['--help']):
        r = subprocess.run([str(D / 'metal-objdump'), *a, str(src / 'tonemap.gpu')], capture_output=True, text=True); print(a, r.returncode, (r.stdout + r.stderr)[:2500])
