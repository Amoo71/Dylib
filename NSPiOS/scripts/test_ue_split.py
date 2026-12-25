#!/usr/bin/env python3
"""Checks the fast reading of Unreal paks (py/nspios_engine/ue_split.py, Native/ue_scan.c, Native/gamedec.c), no game data.

Usage: test_ue_split.py [<py/packer>]   (without the packer only the native scan is checked)
"""
import ctypes, os, platform, random, re, struct, subprocess, sys, tempfile, time, zlib
from pathlib import Path

root = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(root / 'py'))
tmp = tempfile.TemporaryDirectory()
lib = Path(tmp.name) / 'ue_scan.lib'
subprocess.run(['clang', '-O2', '-Wall', '-Werror', '-fPIC', '-shared', str(root / 'Native/ue_scan.c'), '-lz', '-o', str(lib)], check=True)
os.environ['NSPIOS_NATIVE_LIB'] = str(lib)
from nspios_engine import gamedec, ue_split

may_hold = ue_split._scanner()
assert may_hold


# 1. The native scan says yes wherever a search of shader_split.ue_inline_shaders could start
def candidate(d):
    if d.startswith(b'\x91\x68\x86\x19') or b'LSLG' in d[4:]:
        return True
    for m in re.finditer(b'\x78[\x01\x5e\x9c\xda]', d):
        i = m.start()
        n = int.from_bytes(d[i - 4:i], 'little') if i >= 4 else 0
        if 2 <= n <= len(d) - i:
            try:
                if zlib.decompressobj().decompress(d[i:i + n], 4) == b'LSLG':
                    return True
            except zlib.error:
                pass
    for m in re.finditer(b'\x8c[\x06\x0a\x0b\x0c]', d):
        i = m.start()
        if i < 12:
            continue
        count = int.from_bytes(d[i - 8:i - 4], 'little')
        at = i - 8 - 20 * count
        if 1 <= count <= 1 << 20 and at >= 4 and int.from_bytes(d[at - 4:at], 'little') == count:
            return True
        raw, n = struct.unpack_from('<QI', d, i - 12)
        if 8 <= n < raw <= 1 << 26 and n <= len(d) - i:
            return True
    return False


rnd = random.Random(7)
packed = zlib.compress(b'LSLG' + bytes(300))
other = zlib.compress(b'ABCD' + bytes(300))
pieces = [
    b'LSLG', struct.pack('<I', len(packed)) + packed, struct.pack('<I', len(other)) + other, packed, other,
    struct.pack('<I', len(packed) + 1) + packed, struct.pack('<I', 1 << 30) + packed,
    struct.pack('<QI', 5000, 40) + b'\x8c\x0a' + bytes(60), struct.pack('<QI', 40, 40) + b'\x8c\x0a' + bytes(60),
    struct.pack('<QI', 1 << 27, 40) + b'\x8c\x06' + bytes(60), struct.pack('<QI', 5000, 9000) + b'\x8c\x0c' + bytes(60),
    struct.pack('<I', 3) + b'h' * 60 + struct.pack('<II', 3, 900) + b'\x8c\x0b' + bytes(20),
    struct.pack('<I', 4) + b'h' * 60 + struct.pack('<II', 3, 900) + b'\x8c\x0b' + bytes(20),
    b'\x8c\x0a', b'\x78\x9c', b'L', b'LSL', b'\x91\x68\x86\x19']
yes = 0
for k in range(60000):
    d = b''.join(rnd.choice((rnd.choice(pieces), rnd.randbytes(rnd.randrange(24)), bytes(rnd.randrange(24))))
                 for _ in range(rnd.randrange(4)))
    if rnd.random() < .3 and d:
        d = d[:rnd.randrange(len(d)) + 1]
    want, got = candidate(d), may_hold(d if k & 1 else bytearray(d))
    assert got or not want, d.hex()
    # the other way only a few extra: a yes costs time, no more
    assert want or not got, d.hex()
    yes += got
assert 5000 < yes < 55000, yes
big = rnd.randbytes(16 << 20)
t = time.perf_counter(); may_hold(big); fast = time.perf_counter() - t
print('native scan: ok (%d of 60000 with a candidate; %.0f MB/s)' % (yes, 16 / fast))

# 2. Many decoders side by side (needs Apple's headers and an ARM CPU, as on the iPhone)
if sys.platform == 'darwin' and platform.machine() == 'arm64':
    exe, cap = Path(tmp.name) / 'lanes', root / 'Vendor/capstone'
    subprocess.run(['clang', '-O2', '-w', '-I', str(root / 'Vendor/lz4/lib'), '-DCAPSTONE_HAS_ARM64', '-DCAPSTONE_USE_SYS_DYN_MEM',
                    '-I', str(cap / 'include'), '-I', str(cap), str(root / 'scripts/test_gamedec.c'), str(root / 'Native/x18.c'),
                    *(str(cap / f) for f in ('cs.c', 'Mapping.c', 'MCInst.c', 'MCInstrDesc.c', 'MCRegisterInfo.c', 'SStream.c', 'utils.c')),
                    *map(str, (cap / 'arch/AArch64').glob('*.c')),
                    str(root / 'Vendor/lz4/lib/lz4.c'), '-lz', '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True, timeout=300)

# A build after one that was ended in the middle goes on from there, with fewer files at a time
game = Path(tmp.name) / 'game'
game.mkdir()
pak_file = game / 'a.pak'
pak_file.write_bytes(b'pak')
gamedec.LOG_PATH = str(game / 'gamedec.log')
asked = []


def session(jobs, end=True, bad=()):
    """One 'process' of the split over jobs; end=False: the app is gone before main returns."""
    def scan(job):
        asked.append(job[2][1])
        return job[1], {'k' + job[2][1][0]: (b'code', 1)}, {('a', 'b')}, ('unreadable', 'why', 1) if job[2][1] in bad else {}
    g = dict.fromkeys(ue_split.NEEDED, lambda *a: None)
    g.update(UE_LEGACY='L', UE_IO='I', _PAKS={}, scan_file=scan, __file__=__file__)
    g['main'] = lambda: [g['scan_file']((str(pak_file), 'a.pak', ('L', (n,)))) for n in jobs]
    assert ue_split.hook(g)
    if end:
        return g['main']()
    clear, unlink = ue_split.Parts.clear, ue_split.Lanes.end
    ue_split.Parts.clear = ue_split.Lanes.end = lambda self: None
    try:
        return g['main']()
    finally:
        ue_split.Parts.clear, ue_split.Lanes.end = clear, unlink


first = session('abc', end=False, bad=[('b',)])
assert len(asked) == 3 and os.environ['NSPIOS_DECODER_LANES'] == '8'
again = session('abcd', end=False)
assert asked[3:] == [('b',), ('d',)] and again[0] == first[0] and again[2] == first[2] and os.environ['NSPIOS_DECODER_LANES'] == '2'
pak_file.write_bytes(b'other')
session('a')
assert asked[5:] == [('a',)] and os.environ['NSPIOS_DECODER_LANES'] == '1'
assert sorted(p.name for p in game.iterdir()) == ['a.pak'], list(game.iterdir())
session('a')
assert len(asked) == 7 and os.environ['NSPIOS_DECODER_LANES'] == '8'
gamedec.LOG_PATH = None
print('interrupted builds: ok')
if len(sys.argv) < 2:
    sys.exit()

# 3. The same files reach the search as before, with the same bytes and names
gfx = Path(sys.argv[1]).resolve() / 'dm/gfx/tools'
sys.path[:0] = [str(gfx), str(gfx.parents[1] / 'tools')]
BLOCK = 0x10000


def fstr(s):
    return struct.pack('<i', len(s) + 1) + s.encode() + b'\0'


def pak(path, files, broken=()):
    """Version 11 pak; 'Oodle' here is zlib."""
    data, entries, listing = bytearray(), bytearray(), b''
    for name, raw in files.items():
        blocks = [zlib.compress(raw[i:i + BLOCK], 1) for i in range(0, len(raw), BLOCK)]
        if name in broken:
            blocks[-1] = b'\xff' * len(blocks[-1])
        listing += fstr(name) + struct.pack('<i', len(entries))
        entries += struct.pack('<IIII', BLOCK >> 11 | len(blocks) << 6 | 1 << 23 | 7 << 29, len(data), len(raw), sum(map(len, blocks)))
        if len(blocks) > 1:
            entries += b''.join(struct.pack('<I', len(b)) for b in blocks)
        data += bytes(53 + 4 + 16 * len(blocks)) + b''.join(blocks)
    dirs = struct.pack('<i', 1) + fstr('/') + struct.pack('<i', len(files)) + listing
    head = fstr('../../../') + struct.pack('<iQii', len(files), 0, 0, 1)
    tail = struct.pack('<i', len(entries)) + entries + struct.pack('<i', 0)
    index = head + struct.pack('<QQ', len(data) + len(head) + 36 + len(tail), len(dirs)) + bytes(20) + tail
    foot = bytes(17) + struct.pack('<IIQQ', uepak.PAK_MAGIC, 11, len(data), len(index)) + bytes(20)
    path.write_bytes(bytes(data) + index + dirs + foot + b'Oodle'.ljust(32, b'\0') + bytes(128))


def toc(path, chunks):
    """IoStore container (TOC version 3): export bundles in one stream, every third block stored."""
    stream = b''.join(chunks)
    blocks, ucas = b'', bytearray()
    for k, i in enumerate(range(0, len(stream), BLOCK)):
        raw = stream[i:i + BLOCK]
        d = raw if k % 3 == 2 else zlib.compress(raw, 1)
        blocks += len(ucas).to_bytes(5, 'little') + len(d).to_bytes(3, 'little') + len(raw).to_bytes(3, 'little') + bytes([k % 3 != 2])
        ucas += d + bytes(-len(d) % 16)
    head = bytearray(144)
    head[:16], head[16] = uepak.TOC_MAGIC, 3
    struct.pack_into('<9I', head, 20, 144, len(chunks), len(blocks) // 12, 12, 1, 32, BLOCK, 0, 1)
    ids = b''.join(struct.pack('<Q', k + 1) + bytes(3) + b'\2' for k in range(len(chunks)))
    ranges, at = b'', 0
    for c in chunks:
        ranges += at.to_bytes(5, 'big') + len(c).to_bytes(5, 'big'); at += len(c)
    path.write_bytes(bytes(head) + ids + ranges + blocks + b'Oodle'.ljust(32, b'\0'))
    path.with_suffix('.ucas').write_bytes(bytes(ucas))


# shader_split.py wants a game profile: one of our own
profile = Path(tmp.name) / 'profile/0100000000000001'
profile.mkdir(parents=True)
(profile / 'game.tsv').write_text('title_id\t0100000000000001\nname\ttest\nmodules\tmain\nshader_groups\t/=romfs\nshader_note\ttest\n')
os.environ.update(DM_GAME=profile.name, DM_GAMES_DIR=str(profile.parent))


def split_globals():
    """shader_split.py's globals without running it, the search replaced by a recorder."""
    script = gfx / 'shader_split.py'
    src = script.read_text(encoding='utf-8')
    mod = types.ModuleType('split')
    mod.__file__ = str(script)
    exec(compile(src[:src.rfind("\nif __name__ == '__main__':")] + '\n', str(script), 'exec'), mod.__dict__)
    g, seen = mod.__dict__, []

    def oodle(comp, n, **_):
        try:
            return zlib.decompress(comp)
        except zlib.error:
            raise SystemExit('the decoder failed')
    g['oodle'] = oodle
    g['ue_inline_shaders'] = lambda d, label, out: seen.append((label, d))
    return g, seen


def blocks_at_once(handle, fd, table, raw):
    out = bytearray()
    try:
        for i in range(0, len(table), 4):
            off, size, n, stored = table[i:i + 4]
            d = os.pread(fd, n if stored else size, off)
            out += d if stored else zlib.decompress(d)
    except zlib.error:
        return None
    assert len(out) == raw
    used.append(raw)
    return out


import types
import uepak
used = []
gamedec.decode_blocks, gamedec.open_decoder = blocks_at_once, lambda game: ('decoder', '')
gamedec._lib = lambda: types.SimpleNamespace(nspios_gamedec_blocks=None)
os.environ['DM_OODLE_GAME'] = tmp.name
paks = Path(tmp.name) / 'RomFS/Game/Content/Paks'
paks.mkdir(parents=True)
files = {}
for k in range(120):
    d = rnd.randbytes(64) * rnd.randrange(1, 6000)
    if k % 4 == 0:
        at = rnd.randrange(len(d)); d = d[:at] + rnd.choice(pieces[:2] + pieces[7:8] + pieces[11:12]) + d[at:]
    files['Game/Content/F%03d%s' % (k, ('.uexp', '.ubulk', '.umap', '.uasset')[k // 2 % 4])] = d
pak(paks / 'Game-Switch.pak', files, broken=('Game/Content/F000.uexp', 'Game/Content/F001.uexp'))
toc(paks / 'Game-Switch.utoc', [d for d in list(files.values())[:50]])
listing = [(str(p), p.relative_to(Path(tmp.name) / 'RomFS').as_posix()) for p in sorted(paks.iterdir())]


def everything(g, seen, listing):
    jobs, taken = g['ue_legacy_jobs'](listing)
    lost = 0
    for path, rel, what in jobs:
        out = []
        r = g['ue_legacy_shaders' if what[0] == g['UE_LEGACY'] else 'ue_io_shaders'](path, rel, what[1], out, *what[2:])
        lost += r[2] if r else 0
    return dict(seen), taken, lost


def compare(listing):
    g, seen = split_globals()
    before, taken, lost = everything(g, seen, listing)
    g2, seen2 = split_globals()
    assert ue_split.hook(g2), 'shader_split.py has other functions than expected'
    used.clear()
    after, taken2, lost2 = everything(g2, seen2, listing)
    assert taken == taken2 and lost == lost2 == 2, (lost, lost2)
    assert len(before) == 168 and any(l.endswith('.ubulk') for l in before), len(before)
    want = {l: d for l, d in before.items() if not l.endswith('.ubulk') and candidate(d)}
    assert after == want, (len(after), len(want))
    assert all(isinstance(d, bytes) for d in after.values())
    assert len(used) > 100, len(used)
    print('test_ue_split: ok (%d of %d packages left to search, %d files read at once)' % (len(after), len(before), len(used)))


compare(listing)
# the same game as one RomFS image: every file is a range of it
import romfs_image
image = Path(tmp.name) / 'RomFS.img'
romfs_image.pack(str(Path(tmp.name) / 'RomFS'), str(image))
compare([(str(image / rel), rel) for _, rel in listing])
