#!/usr/bin/env python3
"""Checks py/nspios_engine/ue_paks.py against the packer's uepak.py with artificial paks (no game data).

Usage: test_ue_paks.py <py/packer>
"""
import json, struct, sys, tempfile, types, zlib
from pathlib import Path

root = Path(__file__).resolve().parent.parent
gfx = Path(sys.argv[1]).resolve() / 'dm/gfx/tools'
sys.path[:0] = [str(root / 'py'), str(gfx), str(gfx.parents[1] / 'tools')]
import uepak
from nspios_engine import ue_paks


def fstr(s):
    return struct.pack('<i', len(s) + 1) + s.encode() + b'\0'


def pak(path, name, raw, method):
    """Version 11 pak with one file in one block."""
    body = zlib.compress(raw) if method == 'Zlib' else raw
    data = bytes(53 + 20) + body
    entry = struct.pack('<I', 0x3f | 1 << 6 | 1 << 23 | 7 << 29) + struct.pack('<IIII', 0x10000, 0, len(raw), len(body))
    dirs = struct.pack('<i', 1) + fstr('/') + struct.pack('<i', 1) + fstr(name) + struct.pack('<i', 0)
    head = fstr('../../../') + struct.pack('<iQii', 1, 0, 0, 1)
    tail = struct.pack('<i', len(entry)) + entry + struct.pack('<i', 0)
    index = head + struct.pack('<QQ', len(data) + len(head) + 36 + len(tail), len(dirs)) + bytes(20) + tail
    foot = bytes(17) + struct.pack('<IIQQ', uepak.PAK_MAGIC, 11, len(data), len(index)) + bytes(20)
    path.write_bytes(data + index + dirs + foot + method.encode().ljust(32, b'\0') + bytes(128))


def toc(path, method):
    """IoStore container (TOC version 3) with one export bundle."""
    head = bytearray(144)
    head[:16], head[16] = uepak.TOC_MAGIC, 3
    struct.pack_into('<9I', head, 20, 144, 1, 0, 12, 1, 32, 0x10000, 0, 1)
    path.write_bytes(bytes(head) + bytes(11) + b'\2' + bytes(10) + method.encode().ljust(32, b'\0'))


raw = b'material shader ' * 100
with tempfile.TemporaryDirectory() as tmp:
    for method, container, want in (('Zlib', None, set()), ('LZ4', None, set()), ('Oodle', None, {'Oodle'}),
                                    ('Zlib', 'Zlib', set()), ('Zlib', 'Oodle', {'Oodle'})):
        game = Path(tmp) / f'{method}-{container}'
        paks = game / 'RomFS/Game/Content/Paks'
        paks.mkdir(parents=True)
        (game / 'ExeFS').mkdir()
        (game / 'ExeFS/main').write_bytes(b'')
        pak(paks / 'Game-Switch.pak', 'Game/M.uexp', raw, method)
        if container:
            toc(paks / 'Game-Switch.utoc', container)
        if method == 'Zlib':
            assert uepak.Pak(str(paks / 'Game-Switch.pak')).read('Game/M.uexp') == raw
        got = ue_paks.decoder_methods(uepak, game / 'RomFS', [str(game / 'ExeFS/main')])
        assert got == want, (method, container, got)

        # The packer's own scan names the paks; without a need for the decoder the entry and the cached answer go away
        scan = game / 'cache/oodle/0100'
        scan.mkdir(parents=True)
        (scan / 'k.json').write_text(json.dumps({'archives': {'ue_legacy': 'x'}}))
        mod = types.SimpleNamespace(GFX=gfx, say=print, warn=print, romfs_source=lambda g: g / 'RomFS',
                                    shader_cache_root=lambda: game / 'cache', oodle_archives=lambda *a: {'ue_legacy': 'x'})
        ue_paks.hook(mod)
        assert bool(mod.oodle_archives(game, ['main'], '0100')) == bool(want)
        assert bool(json.loads((scan / 'k.json').read_text())['archives']) == bool(want)
        ue_paks.note(game / 'cache', '0100', {'ue_legacy': 'x'} if want else {})
        assert (scan / ue_paks.MARK).is_file() == bool(want)
print('test_ue_paks: ok')
