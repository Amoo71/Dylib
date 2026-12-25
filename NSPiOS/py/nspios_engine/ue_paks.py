"""Unreal games that keep their shaders inline in the cooked packages: is the game's own decoder (JIT) needed for them?

Upstream sends all of them through its Mac host. uepak.py unpacks Zlib, LZ4 and Zstd blocks by itself, so only other
methods (Oodle, LZ5) need the decoder from the game's code, which the iPhone runs with JIT (gamedec.py).
"""
import json, os, struct, sys
from pathlib import Path

PLAIN_PAK = {'', 'Zlib', 'LZ4', 'Zstd'}   # uepak.Pak.read
PLAIN_TOC = {'', 'Zlib', 'LZ4'}           # uepak.Toc.read
MARK = 'nspios-provisional.json'


def decoder_methods(uepak, romfs, mains=()):
    """Names of the compression methods in the paks with inline shaders, and in the containers beside them, that only
    the game's decoder unpacks. A pak or container that cannot be read counts as one ('unknown')."""
    need, folders, keys = set(), set(), uepak.Keys(mains)
    for path in uepak.unreal_paks(str(romfs), inline=True, mains=mains):
        folders.add(os.path.dirname(path))
        try:
            with open(path, 'rb') as f:
                *_, methods, version = uepak.footer(f)
            if version in uepak.LEGACY_FOOTER:   # no names in the footer: the entries say what is used
                pak = uepak.Pak(path, keys(path))
                with pak.f:
                    methods = {pak.entry(n)['method'] for n in pak.files}
            need |= set(methods) - PLAIN_PAK
        except (OSError, ValueError, KeyError, struct.error):
            need.add('unknown')
    for folder in folders:
        for name in sorted(os.listdir(folder)):
            if name.endswith('.utoc'):
                try:
                    toc = uepak.Toc(os.path.join(folder, name))
                    if toc.export_bundles():
                        need |= set(toc.methods) - PLAIN_TOC
                except (OSError, ValueError, struct.error):
                    need.add('unknown')
    return need


def note(cache, tid, archives):
    """Tells the app before the build whether the game needs JIT (JIT.oodleScanNamesArchives reads cache/oodle/<ID>/*.json)."""
    folder = Path(cache) / 'oodle' / tid
    try:
        if archives:
            folder.mkdir(parents=True, exist_ok=True)
            (folder / MARK).write_text(json.dumps({'archives': archives}), encoding='utf-8')
        else:
            (folder / MARK).unlink(missing_ok=True)
    except OSError:
        pass


def hook(mod):
    """nxn_pack.oodle_archives without the Unreal paks uepak.py unpacks itself: otherwise the pack stops without JIT."""
    orig = mod.__dict__.get('oodle_archives')
    if orig is None or 'romfs_source' not in mod.__dict__:
        return

    def oodle_archives(game, mods, tid):
        found = dict(orig(game, mods, tid) or {})
        if 'ue_legacy' not in found:
            return found
        try:
            if str(mod.GFX) not in sys.path:
                sys.path.insert(0, str(mod.GFX))
            import uepak
            need = decoder_methods(uepak, mod.romfs_source(game), [str(game / 'ExeFS' / 'main')])
        except Exception as e:   # noqa: BLE001 - as upstream decides it then
            mod.warn('could not read the compression of the Unreal paks (%s)' % e)
            return found
        if need:
            mod.say('Unreal paks with inline shaders, compressed with %s: the game\'s own decoder unpacks them' % ', '.join(sorted(need)))
            return found
        mod.say('Unreal paks with inline shaders, compressed with Zlib/LZ4 only: unpacked without the game\'s decoder')
        del found['ue_legacy']
        for p in (mod.shader_cache_root() / 'oodle' / str(tid)).glob('*.json'):   # the app reads the need for JIT from these
            try:
                data = json.loads(p.read_text(encoding='utf-8'))
                if (data.get('archives') or {}).pop('ue_legacy', None):
                    p.write_text(json.dumps(data), encoding='utf-8')
            except (OSError, ValueError):
                pass
        return found

    mod.oodle_archives = oodle_archives
