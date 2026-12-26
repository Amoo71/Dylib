"""GLSL (own test shaders) → Maxwell code (uam) → the chain's translator and MSL rewrites → <out>/<name>.metal"""
import json, os, struct, subprocess, sys
from pathlib import Path
up, uam, src, out = map(Path, sys.argv[1:5]); T = up / 'dm/gfx/tools'; out.mkdir(parents=True, exist_ok=True)
sys.path.insert(0, str(T))
import dmsh_chain, dmsh_rewrite as R, dmsh_atomic, dmsh_wide, dmsh_reflect, dmsh_entry, dmsh_geometry, dmsh_side, dmsh_metalwa, dmsh_abi as abi
XL = os.environ.get('XLATE', str(T / 'dmsh_xlate_bin/dmsh_xlate')); SC = os.environ.get('SPIRV_CROSS', str(T / 'spirv_cross_bin/spirv-cross'))
ST = {'frag': ('frag', 'ps'), 'vert': ('vert', 'vs'), 'comp': ('comp', 'cs')}
TYPES = {'sampler2D': '2d', 'samplerCube': 'cube', 'sampler3D': '3d'}
import re
common = (src / 'common.inc').read_text()
for p in sorted(src.glob('*.*')):
    if p.suffix[1:] not in ST: continue
    us, st = ST[p.suffix[1:]]; key = p.stem; w = out / 'w'; w.mkdir(exist_ok=True)
    g = p.read_text(); (w / 'k.glsl').write_text('#version 460\n' + common + g)
    r = subprocess.run([str(uam), '-s', us, '-o', str(w / (key + '.dksh')), str(w / 'k.glsl')], capture_output=True, text=True)
    if r.returncode: print(key, 'uam:', (r.stdout + r.stderr)[-600:]); continue
    d = (w / (key + '.dksh')).read_bytes(); csz, = struct.unpack_from('<I', d, 8); ph = struct.unpack_from('<5I', d, struct.unpack_from('<I', d, 16)[0])
    (w / (key + '.bin')).write_bytes(d[csz + (0 if st == 'cs' else 0x30):]); c1 = d[csz + ph[3]:csz + ph[3] + ph[4]] if ph[4] else b''
    tex = {n: TYPES[t] for n, t in re.findall(r'binding=(\d+)\) uniform (sampler\w+)', g)}
    job = dict(key=key, stage=st, code=str(w / (key + '.bin')), tex=tex, img={'0': {'type': '2d', 'fmt': 'R16G16B16A16Float'}} if st == 'cs' else {}, attr={'4': 'sint'} if key == 'skin' else {}, fout={}, c1=c1.hex(), debug=True, reduced=True, **({'local': [16, 16, 1], 'shared': 0x1000} if st == 'cs' else {}))
    (w / 'j.json').write_text(json.dumps([job]))
    r = subprocess.run([XL, str(w / 'j.json'), str(w)], capture_output=True, text=True)
    if r.returncode or not (w / (key + '.spv')).exists(): print(key, 'xlate:', (r.stdout + r.stderr)[-600:]); continue
    r = subprocess.run([SC, *dmsh_chain.CROSS_MSL, '--msl-pad-fragment-output', str(w / (key + '.spv'))], capture_output=True, text=True)
    if r.returncode: print(key, 'cross:', r.stderr[-400:]); continue
    s = dmsh_atomic.check_msl(r.stdout); (out / (key + '.raw.metal')).write_text(s)
    for f in (R.precise, R.bit0_mask, R.select_guards, R.mul_extended, R.float_add_msl, R.gather_offsets, dmsh_reflect.pool_arrays, dmsh_wide.wide_loads): s = f(s)
    res = json.loads((w / (key + '.res.json')).read_text())
    ro = {i for i, b in enumerate(sorted(res['sbufs'], key=lambda b: b['binding'])) if not b['flags'] & 1 and b['cb_slot'] != abi.GMEM_MAP_CB_SLOT}
    s = R.border_emu(dmsh_wide.constant_reads(s, ro, dmsh_chain.storage_constant_mode()))
    if st == 'ps': s = R.frag_z_snap(s)[0]
    s = R.uniform_tests(s)
    if st == 'ps': s = R.discard_unify(R.discard_outputs(R.blend_zero(s)[0])[0])[0]
    if st != 'vs': s = dmsh_metalwa.apply(s)[0]
    if st == 'cs': s = R.compute_loops(s)[0]
    if st == 'vs': s = dmsh_entry.vs_base_instance(dmsh_entry.vs_layer(dmsh_entry.vs_init(s))); s = dmsh_entry.vs_depth(s)[1]
    if st == 'ps':
        fu = dmsh_entry.fs_uint(s); sh = dmsh_side.shared_body(s) if fu else None
        if sh: s = sh + fu
    (out / (key + '.metal')).write_text(s); print(key, 'ok', len(s))
