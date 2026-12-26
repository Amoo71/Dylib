"""py/nspios_engine/fork_workers.py: interpreters in place of the shader translator's forked workers.

    python3 -IB scripts/test_fork_workers.py [packer]

Part 1 runs a small script of the same shape as dmsh_build.py. Part 2 (with a packer; needs gcc, libzstd-dev, glslang-tools
and spirv-cross) runs dmsh_build.py itself on shaders made here, with workers and with threads: the same library, faster.
Only the translator from Switch code is a stand-in there; it hands out SPIR-V that glslangValidator made.
"""
import io, json, os, shutil, struct, subprocess, sys, tempfile, textwrap, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / 'py'))
work = Path(tempfile.mkdtemp(prefix='fork-workers-'))
fails = []
def check(what, ok, more=''):
    print(('ok   ' if ok else 'FAIL ') + what + (' ' + str(more) if more != '' else ''), flush=True)
    if not ok: fails.append(what)

# --- shaders for part 2
if len(sys.argv) > 1:
    packer = Path(sys.argv[1]).resolve(); gfx = packer / 'dm/gfx/tools'
    # made before the engine replaces subprocess and the file functions
    TID = '0100000000FA4E00'; game = packer / 'dm/games' / TID
    N = 200   # shaders of each kind, about as long as those of a large Unreal game
    lines = lambda seed, n=210: '\n'.join('  s.%s = fma(s.%s, cb0.c[%d].%s, a) + min(s.w, cb0.c[%d].y); a = max(a * s.%s, %d.25);' % (
        'xyzw'[k % 4], 'yzwx'[k % 4], (k + seed) % 64, 'xyzw'[k % 4], (k * 7) % 64, 'zwxy'[k % 4], seed) for k in range(n))
    HEAD = '#version 450\nlayout(set=0, binding=3, std140) uniform _cb0 { vec4 c[64]; } cb0;\n'
    SRC = {
        'ps': ('frag', HEAD + '''layout(set=2, binding=1) uniform sampler2D tex1;
layout(location=0) in vec4 in_attr0; layout(location=1) in vec4 in_attr1; layout(location=0) out vec4 out_attr0;
void main() {
  vec4 s = texture(tex1, in_attr0.xy) * cb0.c[1]; float a = in_attr1.x;
%s
  if (s.w < cb0.c[3].x) discard;
  out_attr0 = clamp(s, 0.0, 1.0);
}'''),
        'vs': ('vert', HEAD + '''layout(location=0) in vec4 in_attr0; layout(location=1) in vec4 in_attr1; layout(location=0) out vec4 out_attr0;
void main() {
  vec4 s = in_attr0; float a = in_attr1.x;
%s
  gl_Position = vec4(dot(s, cb0.c[0]), dot(s, cb0.c[1]), dot(s, cb0.c[2]), dot(s, cb0.c[3])); out_attr0 = s * a;
}'''),
        'cs': ('comp', '''#version 450
layout(local_size_x=8, local_size_y=8) in;
layout(set=0, binding=3, std140) uniform _cb0 { vec4 c[64]; } cb0; layout(set=1, binding=0, std430) buffer _sb0 { uint d[]; } sb0;
void main() {
  vec4 s = vec4(gl_GlobalInvocationID, 1.0); float a = 0.5; uint i = gl_LocalInvocationIndex;
%s
  while ((sb0.d[i] & 1u) == 0u) { sb0.d[i] += uint(s.x); i++; if (i > 63u) break; }
}''')}
    spv = work / 'spv'; spv.mkdir(); pkg = work / 'pkg'; pkg.mkdir()
    CTL = bytes.fromhex('34127698'); rows, facts, jobs = [], [], []
    for st, (ext, src) in SRC.items():
        blob = b''
        for i in range(N):
            key = '%02x%014x' % (('ps', 'vs', 'cs').index(st) + 0xa0, i * 0x10001 + 1)
            f = spv / (key + '.' + ext); f.write_text(src % lines(i))
            jobs.append((f, spv / (key + '.spv')))
            code = bytearray(0x30 + 0x50 + 0x40) if st != 'cs' else bytearray(0x140)
            struct.pack_into('<I', code, 0, 0x12345679 if st == 'cs' else 0x12345678)
            if st != 'cs': struct.pack_into('<I', code, 0x30, 1 | {'vs': 1, 'ps': 5}[st] << 10)
            if st == 'ps': struct.pack_into('<I', code, 0x30 + 18 * 4, 0xf)
            code[-8:] = struct.pack('<Q', i + 1)
            ctl = bytearray(0x800); ctl[:4] = CTL; struct.pack_into('<2I', ctl, 0x700, len(code), len(code))
            rec = bytearray(b'BTCDBTCD' + bytes.fromhex(key) + bytes(0x28)); struct.pack_into('<2I', rec, 0x28, len(ctl), len(code))
            blob += bytes(rec) + bytes(code) + bytes(ctl)
            rows.append('%s_test.bin\t0\t%s\t%s\ttest %s\n' % (st, {'ps': 'pixel', 'vs': 'vertex', 'cs': 'compute'}[st], key, key))
            if st == 'cs': facts.append('%s\t{"local": [8, 8, 1], "shared": 0}\n' % key)
        (pkg / (st + '_test.bin')).write_bytes(blob)
    said = []
    for at in range(0, len(jobs), 16):
        ps = [subprocess.Popen(['glslangValidator', '-V', str(a), '-o', str(b)], stdout=subprocess.PIPE, text=True) for a, b in jobs[at:at + 16]]
        said += [o for o, p in [(p.communicate()[0], p) for p in ps] if p.returncode]
    check('%d SPIR-V shaders made' % len(jobs), not said, said[:1])

# the native libraries of the app, as far as the translation needs them: programs of this machine
(work / 'native.c').write_text(r'''
#include <spawn.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>
extern char **environ;
static int go(const char *prog, int argc, const char **argv, int fo, int fe) {
    const char *a[256]; int n = 0; a[n++] = prog;
    for (int i = 0; i < argc && n < 255; i++) a[n++] = argv[i];
    a[n] = 0; pid_t p; int st; posix_spawn_file_actions_t f; posix_spawn_file_actions_init(&f);
    if (fo >= 0) { posix_spawn_file_actions_adddup2(&f, fo, 1); posix_spawn_file_actions_adddup2(&f, fe, 2); }
    if (posix_spawnp(&p, prog, &f, 0, (char **)a, environ)) return 127;
    waitpid(p, &st, 0); return WIFEXITED(st) ? WEXITSTATUS(st) : 1;
}
int nspios_spirv_cross_main(int argc, const char **argv) { return go("spirv-cross", argc - 1, argv + 1, -1, -1); }
int nspios_dmsh_xlate_run(int argc, const char **argv, int fo, int fe) { return go(getenv("STAND_IN_XLATE"), argc, argv, fo, fe); }
int nspios_dmsh_xlate_main(int argc, const char **argv) { return go(getenv("STAND_IN_XLATE"), argc, argv, -1, -1); }
''')
lib = work / 'libnative.so'
subprocess.run(['gcc', '-shared', '-fPIC', '-O1', '-o', str(lib), str(work / 'native.c'), '-Wl,--no-as-needed', *(['-lzstd'] if len(sys.argv) > 1 else [])], check=True)
os.environ['NSPIOS_NATIVE_LIB'] = os.environ['NSPIOS_XLATE_LIB'] = str(lib)
from nspios_engine import packer as engine, fork_workers   # noqa: E402
engine._install()

def run(args, env=None):
    t0 = time.time()
    rc, out, _ = engine._run_python([str(a) for a in args], None, dict(os.environ, **(env or {})), subprocess.PIPE, subprocess.STDOUT)
    return rc, out, time.time() - t0

# --- part 1: a script of the same shape
small = work / 'small'; small.mkdir()
from nspios_engine.selftest import small_build   # noqa: E402
def small_run(extra='pass', **env): return small_build(str(small), extra, env)
ident = os.fork if hasattr(os, 'fork') else None
rc, fast, t_fast, out = small_run()
check('the small script runs', rc == 0 and fast is not None, out[-1500:] if rc else '')
if fast:
    check('in several interpreters', fast[3] >= 2, fast[3])
    check('what a worker prints arrives', 'a line from k7' in out)
    os.environ['NSPIOS_FORK_WORKERS'] = '0'; rc, slow, t_slow, out = small_run(); del os.environ['NSPIOS_FORK_WORKERS']
    check('switched off: threads', rc == 0 and slow and slow[3] == 1)
    check('the same results', slow and fast[:3] == slow[:3])
    cores = len(os.sched_getaffinity(0)) if hasattr(os, 'sched_getaffinity') else os.cpu_count()
    check('faster', cores < 4 or t_fast < 0.6 * t_slow, '%.2f s, threads %.2f s, %d cores' % (t_fast, t_slow, cores))
starts, t0 = [], time.time()   # their start again and again: it must never depend on which one is first
while len(starts) < 40 and time.time() - t0 < 20:
    rc, got, _, out = small_run(BREAK=''); starts.append(rc == 0 and bool(got) and got[3] >= 2 and got[:3] == fast[:3])
check('%d starts in a row' % len(starts), all(starts), '%d without workers' % starts.count(False))
rc, got, _, out = small_run('HANDLE.fileno()')
check('a variable the workers cannot get: threads', rc == 0 and got and got[3] == 1 and got[1] == 200 and 'would miss HANDLE' in out, out[-300:] if rc else '')
rc, got, _, out = small_run(BREAK='k50')
check('an error of the script stays an error', rc == 1 and 'broken shader' in out)
check('nothing left behind', not fork_workers.live and (getattr(os, 'fork', None) is ident))

# --- part 2: dmsh_build.py itself
if len(sys.argv) > 1:
    game.mkdir(parents=True, exist_ok=True)
    (game / 'game.tsv').write_text('\n'.join('\t'.join(r) for r in (
        ('title_id', TID), ('program_id', TID), ('name', 'Test'), ('ipa', 'Test.ipa'), ('app_category', 'public.app-category.games'),
        ('package', 'v0'), ('shader_versions', 'v0'), ('modules', 'main'), ('romfs_marker', 'x'), ('zip_store', '.metallib'),
        ('shader_groups', '/=romfs'), ('shader_note', 'Test shaders'))) + '\n')
    (game / 'shader_map.tsv').write_text('package\tindex\tstage\tdm_ctl_sha16\tsource\n' + ''.join(rows))
    (game / 'shader_facts.tsv').write_text('# test\n' + ''.join(facts))
    xl = work / 'xlate.py'
    xl.write_text('#!%s -I\n' % sys.executable + textwrap.dedent('''
        import json, os, shutil, sys
        if '--source-sha' in sys.argv: print(os.environ['STAND_IN_SHA']); sys.exit()
        jobs, out = sys.argv[1:3]
        for j in json.load(open(jobs)):
            k = j['key']; shutil.copyfile(os.path.join(os.environ['STAND_IN_SPV'], k + '.spv'), os.path.join(out, k + '.spv'))
            json.dump({'key': k, 'stage': j['stage'], 'notes': [], 'cbufs': [{'binding': 3, 'slot': 0, 'fixed': 1024}],
                       'sbufs': [{'binding': 0, 'slot': 0, 'cb_slot': 0, 'cb_offset': 0x110, 'flags': 1}] if j['stage'] == 'cs' else [],
                       'textures': [{'binding': 1, 'type': 1, 'format': 'Unknown', 'cbuf_slot': -1, 'handle': 8, 'array': 1, 'separate': False, 'flags': 0}] if j['stage'] == 'ps' else [],
                       'images': [], 'geometry_stride': 0, 'uses_frag_coord': False, 'frag_out_map': 15}, open(os.path.join(out, k + '.res.json'), 'w'))
        '''))
    xl.chmod(0o755)
    sha = run([gfx / 'dmsh_chain.py', '--xlate-source-sha'], {'DM_GAME': TID})[1].strip()
    os.environ.update(STAND_IN_XLATE=str(xl), STAND_IN_SHA=sha, STAND_IN_SPV=str(spv))
    (gfx / 'dmsh_xlate_bin').mkdir(exist_ok=True); xlate = gfx / 'dmsh_xlate_bin/dmsh_xlate'; xlate.write_text('stand-in'); xlate.chmod(0o755)
    env = {'XLATE': str(xlate), 'DM_GAME': TID}; nometal = gfx / 'nometal_run.py'
    for tool in (['tool_lock.py', '--update-lock'], ['dmsh_chain.py', '--header']):
        rc, out, _ = run([nometal, gfx / tool[0], *tool[1:]], env)
        check(' '.join(tool), rc == 0, out[-800:] if rc else '')
    def build(name, off='', only=()):
        w = work / name; (w / 'cache').mkdir(parents=True); (w / 'tmp').mkdir()
        if off: os.environ['NSPIOS_FORK_WORKERS'] = '0'
        c0 = os.times()
        try: rc, out, t = run([nometal, gfx / 'dmsh_build.py', pkg, w / 'cache', *only], dict(env, IOSOUT=str(w / 'ios'), WORK=str(w / 'tmp'), J='4', DMSH_TARGETS='ios'))
        finally: os.environ.pop('NSPIOS_FORK_WORKERS', None)
        c1 = os.times(); print('%s: %.1f s, %.1f cores busy' % (name, t, sum(b - a for a, b in zip(c0[:4], c1[:4])) / t), flush=True)
        files = {}
        for p in sorted((w / 'ios').glob('b-*.img')): files[p.name] = p.read_bytes()
        return rc, out, t, files
    rc1, out1, t1, f1 = build('workers'); rc2, out2, t2, f2 = build('threads', 'off')
    head = lambda o: next((l for l in o.splitlines() if l.startswith('shaders ')), '-')
    check('dmsh_build.py with workers', rc1 == 0, out1[-3000:] if rc1 else head(out1))
    check('dmsh_build.py with threads', rc2 == 0, out2[-3000:] if rc2 else head(out2))
    check('the workers did it', 'shader workers, each with a Python interpreter' in out1 and 'go on without' not in out1 and 'goes on without' not in out1)
    check('most shaders translate here', ('ok %d' % len(jobs)) in head(out1), out1[-2500:] if ('ok %d' % len(jobs)) not in head(out1) else '')
    same = f1.keys() == f2.keys() and bool(f1) and all(f1[k] == f2[k] for k in f1)
    check('the same library, byte for byte', same, {k: (len(f1[k]), len(f2.get(k, b''))) for k in f1})
    drop = lambda o: sorted({l for l in o.splitlines() if 'NSPiOS:' not in l and str(work) not in l})   # a worker says once more what the script said
    check('the same summary', drop(out1) == drop(out2), [l for l in drop(out1) + drop(out2) if (l in drop(out1)) != (l in drop(out2))][:12])
    # what a build costs before its first shader does not count: a large game has twenty thousand
    b1 = build('workers, start', '', [k.stem for _, k in jobs[:16]])[2]; b2 = build('threads, start', 'off', [k.stem for _, k in jobs[:16]])[2]
    n = len(jobs) - 16; r1, r2 = (t1 - b1) / n * 1000, (t2 - b2) / n * 1000
    print('%d shaders: %.1f s with workers, %.1f s with threads; each further one %.1f / %.1f ms on %d logical cores' % (len(jobs), t1, t2, r1, r2, os.cpu_count()), flush=True)
    check('faster', t1 < t2 and r1 < 0.8 * r2)
    shutil.rmtree(game, ignore_errors=True)

shutil.rmtree(work, ignore_errors=True)
print('FAILED: ' + ', '.join(fails) if fails else 'all ok')
sys.exit(bool(fails))
