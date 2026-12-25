"""Provisional nxnative profile for a game without one, on the iPhone, the way upstream does it on the Mac.

dm/games/profile_guess.py reads from the game files what can be derived from them: which modules are loaded, the
memory layout, engine presets and the graphics route (NVN, Vulkan with SPIR-V, Vulkan with capture, OpenGL).
The profile has no build line: nxn_pack.py derives a profile for the existing files from it and takes the
shader tables from exactly these files (the same way as for a version that is not registered).

Archives only the game's own decoder unpacks (Oodle, LZ5) are built with JIT (gamedec.py); the app learns that here, before the build.
What only works with a Mac (GLSL shaders compiled at run time, OpenGL games) or 32-bit code is detected beforehand and reported clearly instead of failing in the middle of the build.
"""
import json, os, re, sys
from pathlib import Path

PROVISIONAL_MARK = 'NSPIOS_PROVISIONAL'


def _paths(packer):
    for sub in ('dm/games', 'dm/tools', 'dm/gfx/tools', 'scripts'):
        p = str(packer / sub)
        if p not in sys.path:
            sys.path.insert(0, p)


def _ipa_name(name, tid):
    words = re.findall(r'[A-Za-z0-9]+', name.replace("'", '').replace('\u2019', ''))
    words = [w.capitalize() if w.isupper() and len(w) > 1 else w[:1].upper() + w[1:] for w in words]
    return (''.join(words)[:48] or tid) + '.ipa'


def make(args):
    """args: packer, tid, exefs, romfs, name, version (decimal) → {route, status, reason, profile}"""
    packer = Path(args['packer'])
    from nspios_engine import packer as engine
    engine._install()            # iOS replacement for subprocesses, zstd, multiprocessing, as when packing
    _paths(packer)
    import profile_guess as pg

    tid = args['tid'].upper()
    exefs, romfs = Path(args['exefs']), Path(args['romfs'])
    version = int(args.get('version') or 0)
    pdir = packer / 'dm' / 'games' / tid
    mark = pdir / PROVISIONAL_MARK

    def result(route, status, reason):
        info = {'route': route, 'status': status, 'reason': reason, 'profile': str(pdir), 'heap_check': heap_check}
        if status == 'provisional':
            mark.write_text(json.dumps(info), encoding='utf-8')
        return info

    if (pdir / 'game.tsv').is_file() and not mark.is_file():
        return {'route': '', 'status': 'registered', 'reason': 'the game has a real profile', 'profile': str(pdir)}

    # Virtual address memory + own heap: upstream measures the memory layout with a test run in the Mac host
    # (build_ipa_from_nsp.py heap_check). On the iPhone it stays a guess, often a black screen or a crash.
    try:
        heap_check = bool(pg.heap_check_needed(exefs))
    except Exception:
        heap_check = False

    if not pg.aarch64(exefs / 'main.npdm'):
        return result('', 'arm32', 'a 32-bit ARM program, which Apple chips cannot run')

    F = pg.facts_of(exefs, romfs)
    G = pg.guess(F)
    mods = G['modules'][0].split()
    S = pg.build_sources(exefs, romfs, mods)
    on = lambda k: bool(S.get(k, (False, ''))[0])
    why = lambda k: S.get(k, (None, ''))[1]
    graphics = S.get('graphics', ('nvn', ''))[0]

    if on('glslc_capture'):
        return result('', 'mac_only', why('glslc_capture'))
    if graphics == 'gl':
        return result('gl', 'gl', S['graphics'][1])
    route = 'nvn' if graphics == 'nvn' else ('vulkan-capture' if on('vk_capture') else 'vulkan')

    from nspios_engine import ue_paks
    archives = {'oodle_packs': why('oodle_packs')} if on('oodle_packs') else {}
    if on('ue_legacy'):
        sys.path.insert(0, str(packer / 'dm/gfx/tools'))
        import uepak
        methods = ue_paks.decoder_methods(uepak, romfs, [exefs / 'main'])
        if methods:
            archives['ue_legacy'] = 'Unreal paks with inline shaders, compressed with ' + ', '.join(sorted(methods))
    ue_paks.note(packer.parent / 'cache', tid, archives)

    # game.tsv as in scripts/build_ipa_from_nsp.py write_profile, without a build line (→ profile derived from the files)
    import shutil
    shutil.rmtree(pdir, ignore_errors=True)
    pdir.mkdir(parents=True, exist_ok=True)
    R = F['romfs']
    groups, seen = [], {'main', 'other'}
    for d, _ in R['dirs'].most_common(24):
        g = re.sub(r'[^a-z0-9]', '', d.lower())[:16] or 'g'
        while g in seen:
            g += 'x'
        seen.add(g)
        groups.append('/%s/=%s' % (d, g))
    store = sorted(e for e, b in R['extb'].items() if e and R['exts'][e] and (b / R['exts'][e] >= 1 << 20 or 2 * R['extc'][e] >= R['exts'][e]))
    name = args.get('name') or tid
    T = '\t'

    def key(k, default=None):
        v, reason = G[k] if k in G else (default, '')
        return [] if v is None else (['# %s' % reason] if reason else []) + ['%s%s%s' % (k, T, v)]

    lines = ['# Provisional game profile (NSPiOS, from the game files with dm/games/profile_guess.py, not checked by hand)',
             '# %s, SDK %s' % (name, F.get('sdk') or '?'), '',
             '# ---- Identity ----', 'title_id%s%s' % (T, tid), 'program_id%s%016X' % (T, F.get('program') or int(tid, 16)), '',
             '# ---- App ----', 'name%s%s' % (T, name), 'ipa%s%s' % (T, _ipa_name(name, tid)), 'app_category%spublic.app-category.games' % T,
             *key('pad_layout'), *key('op_mode'), '',
             '# ---- Versions ----', 'package%sv%d' % (T, version), 'shader_versions%sv%d' % (T, version), '',
             '# ---- Files ----', *key('modules'), 'romfs_marker%s%s' % (T, R['biggest'][1]), 'zip_store%s%s' % (T, ':'.join(store + ['.metallib'])), '',
             '# ---- Memory ----', *key('mem_reserve'), *key('mem_alias'), *key('mem_stack'), *key('app_pool'), *key('sys_resource'), '',
             '# ---- Shader split ----', *key('shader_groups', ' '.join(groups) or '/=romfs'), 'shader_note%s%s shaders' % (T, name)]
    for k, (v, reason) in G.items():   # engine presets (profile_guess.engine) that are not above
        if k not in ('modules', 'mem_reserve', 'mem_alias', 'mem_stack', 'app_pool', 'sys_resource', 'shader_groups', 'pad_layout', 'op_mode') and v is not None:
            lines += (['# %s' % reason] if reason else []) + ['%s%s%s' % (k, T, v)]
    (pdir / 'game.tsv').write_text('\n'.join(lines) + '\n', encoding='utf-8')

    # graphics route the way nxn_pack.py graphics_route reads it from the profile
    if route == 'vulkan':
        (pdir / 'shader_map.tsv').write_text('# Vulkan game: no NVN shaders (provisional profile)\npackage\tindex\tstage\tdm_ctl_sha16\tsource\n', encoding='utf-8')
    elif route == 'vulkan-capture':
        (pdir / 'vk_capture.tsv').write_text('# Vulkan game that makes its shaders at run time: captured on the phone (provisional profile)\n', encoding='utf-8')
    return result(route, 'provisional', S['graphics'][1])
