"""The console variables an Unreal game takes its 3D resolution and its texture sizes from, for the game shell (ShellPatches/0008).

The rewriter names the variables its host writes itself (frame limit, texture pool) in main.fixups.tsv. The resolution's are
not among them, and the shells of games with a profile could not take them there (names too long for their table). So they go
into dm/env.txt as DM_UE_CVARS=<name>:<offset in main>,...: a shell that does not know the line ignores it, and neither the
rewritten modules nor any shader change."""
import re, sys
from pathlib import Path

NAMES = ('r.DynamicRes.OperationMode', 'r.DynamicRes.MinScreenPercentage', 'r.DynamicRes.MaxScreenPercentage',
         'r.ScreenPercentage', 'r.SecondaryScreenPercentage.GameViewport',
         'r.Streaming.MipBias', 'r.Streaming.Boost', 'r.Streaming.LimitPoolSizeToVRAM', 'r.Streaming.MaxEffectiveScreenSize',
         'r.Streaming.UsePerTextureBias')
KEY = 'DM_UE_CVARS'


def known(fixups):
    """{name: offset} of the console variables the rewriter found (empty: no Unreal game)."""
    out = {}
    for line in Path(fixups).read_text(encoding='utf-8', errors='replace').splitlines():
        m = re.match(r'# UE_CVAR:(\S+)\t(0x[0-9a-fA-F]+)', line)
        if m: out[m[1]] = int(m[2], 16)
    return out


def find(main, fixups, tools):
    """(the line for dm/env.txt or '', what the build log says). main: the game's own module, fixups: the rewriter's table."""
    have = known(fixups)
    if not have: return '', ''
    if str(tools) not in sys.path: sys.path.insert(0, str(tools))
    import mod_layout, nso, ue_cvar
    mod, _, _ = mod_layout.relayout_module(nso.read(str(main)))
    img, args = bytes(mod.image), (mod.text_end, mod.segments[1][0], mod.segments[2][0])
    del mod
    # The same search, the same layout? One variable the rewriter found has to come out at the same place.
    name = next((n for n in ('rhi.SyncInterval', 'nvn.SyncInterval', 't.MaxFPS') if n in have), next(iter(have)))
    at, _ = ue_cvar.find(img, *args, name)
    if at != have[name]:
        return '', 'Unreal resolution: %s is at %s here and at %#x for the rewriter, left alone' % (name, at if at is None else hex(at), have[name])
    found = {n: ue_cvar.find(img, *args, n)[0] for n in NAMES}
    found = {n: o for n, o in found.items() if o is not None}
    if not found: return '', 'Unreal resolution: none of its variables found in main'
    return KEY + '=' + ','.join('%s:%#x' % x for x in found.items()), 'Unreal resolution: ' + ', '.join(found)


def add_line(env_file, line):
    """Puts the line into dm/env.txt, in place of an earlier one."""
    p = Path(env_file)
    old = p.read_text(encoding='utf-8').splitlines() if p.is_file() else []
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text('\n'.join([l for l in old if not l.startswith(KEY + '=')] + [line]) + '\n', encoding='utf-8')


def for_app(main, patched, app, tools):
    """Called when the app is put together: finds the variables once per rewritten main and writes them into the app."""
    fixups, kept = Path(patched) / 'main.fixups.tsv', Path(patched) / 'nspios_ue_res.txt'
    if not fixups.is_file() or not Path(main).is_file(): return ''
    st = fixups.stat(); stamp = '1 %d %d' % (st.st_size, st.st_mtime_ns)
    old = kept.read_text(encoding='utf-8').split('\n') if kept.is_file() else []
    if len(old) >= 3 and old[0] == stamp: line, say = old[1], old[2]
    else:
        line, say = find(main, fixups, tools)
        kept.write_text('\n'.join((stamp, line, say)), encoding='utf-8')
    if line: add_line(Path(app) / 'dm' / 'env.txt', line)
    return say
