#!/usr/bin/env python3
"""The resolution variables of an Unreal main (ue_res.py), on a made-up module. Usage: test_ue_res.py <packer folder>"""
import hashlib, random, struct, sys, tempfile, time
from pathlib import Path

packer = Path(sys.argv[1]); tools = packer / 'dm' / 'tools'
sys.path[:0] = [str(Path(__file__).resolve().parents[1] / 'py'), str(tools)]
from nso_asm import ADDI, ADRP, BLR, LDRX, STRX
from nspios_engine import packer as engine, ue_res

ok = True
def check(what, good, more=''):
    global ok; ok &= bool(good); print('ok  ' if good else 'FAIL', what, '' if good else more, flush=True)

RET = 0xd65f03c0
def register(at, name, obj):   # UE 4.2x / 5: the name into x1, blr (register), the object into x19, blr (AsVariable), str x0, [x19, #0x10]
    w = [LDRX(8, 0), ADRP(1, at + 4, name), ADDI(1, 1, name & 0xfff), BLR(8)]
    a = at + 16
    return w + [ADRP(19, a, obj), ADDI(19, 19, obj & 0xfff), LDRX(8, 0), BLR(8), STRX(0, 19, 2), RET]

def module(names, text=0x40000):
    """An NSO with the names registered one after another: ({name: object}, bytes)."""
    ro, data = text, text + 0x4000; objs = {}
    img = bytearray(random.Random(1).randbytes(text // 4) * 4) + bytearray(0x8000)
    s, at = ro + 0x100, 0x1000
    for i, n in enumerate(names):
        raw = n.encode('utf-16-le') + b'\0\0'; img[s:s + len(raw)] = raw
        objs[n] = data + 0x108 + 0x40 * i
        w = register(at, s, objs[n]); struct.pack_into('<%dI' % len(w), img, at, *w)
        s += len(raw) + 6; at += 4 * len(w) + 0x40
    h = bytearray(0x100); h[:4] = b'NSO0'; body = b''
    for i, (o, n) in enumerate([(0, text), (ro, 0x4000), (data, 0x4000)]):
        struct.pack_into('<III', h, 0x10 + 16 * i, 0x100 + len(body), o, n); struct.pack_into('<I', h, 0x60 + 4 * i, n)
        h[0xa0 + 32 * i:0xc0 + 32 * i] = hashlib.sha256(img[o:o + n]).digest(); body += bytes(img[o:o + n])
    return objs, bytes(h) + body

with tempfile.TemporaryDirectory() as t:
    t = Path(t); out = t / 'patched'; out.mkdir(); app = t / 'app'
    names = ('rhi.SyncInterval', 't.MaxFPS') + ue_res.NAMES + ('r.ScreenPercentageX',)
    objs, nso_bytes = module(names); (t / 'main').write_bytes(nso_bytes)
    def fixups(rows): (out / 'main.fixups.tsv').write_text('# PATCH_OFF\t0x1\n' + ''.join('# UE_CVAR:%s\t%#x\n' % r for r in rows))
    fixups([(n, objs[n]) for n in names[:2]])
    (app / 'dm').mkdir(parents=True); env = app / 'dm' / 'env.txt'; env.write_text('DM_APP_POOL=0x1\n')
    say = ue_res.for_app(t / 'main', out, app, tools); want = {n: objs[n] for n in ue_res.NAMES}
    lines = env.read_text().splitlines()
    check('all five found', len(lines) == 2 and dict((a, int(b, 16)) for a, b in (x.split(':') for x in lines[1].split('=', 1)[1].split(','))) == want, (say, lines))
    check('the other lines stay', lines[0] == 'DM_APP_POOL=0x1')
    (t / 'main').write_bytes(b'x'); ue_res.for_app(t / 'main', out, app, tools)
    check('kept for the next time, one line', env.read_text().splitlines() == lines)
    (t / 'main').write_bytes(nso_bytes); fixups([('rhi.SyncInterval', objs['rhi.SyncInterval'] + 8)]); env.unlink()
    say = ue_res.for_app(t / 'main', out, app, tools)
    check('another layout than the rewriter: left alone', 'left alone' in say and not env.exists(), say)
    fixups([]); check('no Unreal game: nothing said, nothing written', ue_res.for_app(t / 'main', out, app, tools) == '' and not env.exists())

    # through the packer's own steps
    fixups([(n, objs[n]) for n in names[:2]]); (t / 'exefs').mkdir(); (t / 'exefs' / 'main').write_bytes(nso_bytes); said = []
    class Mod: pass
    mod = Mod(); mod.TOOLS = tools; mod.PY = sys.executable; mod.say = said.append; mod.warn = lambda x: said.append('[!] ' + x)
    mod.step_rewrite = lambda *a, **k: None; mod.step_guest = lambda *a: None; mod.romfs_source = mod.run = None
    mod.step_assemble = lambda shell, stage, game, patched, *a, **k: app
    engine._nro_hooks(mod); (out / 'nro-none.v2').write_text('')
    for shell, n in (('ns2ios-shell.zip', 0), ('nspios-shell-abc.zip', 1)):
        env.unlink(missing_ok=True); said.clear()
        mod.step_rewrite(t / 'exefs', ['main'], out, t, 'x'); r = mod.step_assemble(t / shell, t, t, out, ['main'])
        check('%s: %d line(s)' % (shell, n), r == app and env.exists() == bool(n) and not any('[!]' in s for s in said), said)

    objs, nso_bytes = module(names, text=100 << 20); (t / 'main').write_bytes(nso_bytes); fixups([(n, objs[n]) for n in names[:2]])
    t0 = time.time(); say = ue_res.for_app(t / 'main', out, app, tools); dt = time.time() - t0
    check('a main of 100 MB: %.1f s' % dt, all(n in say for n in ue_res.NAMES) and dt < 30, say)
print('all ok' if ok else 'FAILED'); sys.exit(not ok)
