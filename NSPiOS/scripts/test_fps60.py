"""Checks py/nspios_engine/{a64,fps60,mods}.py with made-up data: python3 -IB scripts/test_fps60.py
With a folder of community configs as argument, every one of them is converted too (none is in this repo)."""
import os, pathlib, struct, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / 'py'))
from nspios_engine import a64, fps60, mods

TEXT, RO, DATA = 0x1F40, 0x800, 0x400   # sizes; text at 0, ro at 0x2000, data at 0x3000
BID = '0123456789ABCDEF'


def nso():
    head = bytearray(0x100); head[:4] = b'NSO0'; body = b''
    for i, (mem, size) in enumerate(((0, TEXT), (0x2000, RO), (0x3000, DATA))):
        struct.pack_into('<III', head, 0x10 + 16 * i, 0x100 + len(body), mem, size); struct.pack_into('<I', head, 0x60 + 4 * i, size)
        body += bytes([i + 1]) * size
    head[0x40:0x60] = bytes.fromhex(BID) + b'\x55' * 24
    return bytes(head) + body


class VM:
    """Just enough of the reference cheat interpreter to run what fps60.py writes"""
    def __init__(self, mem): self.mem, self.base = mem, 0x10000

    def read(self, at, n):
        b = [self.mem.get(at + i) for i in range(n)]
        return None if None in b else int.from_bytes(bytes(b), 'little')

    def write(self, at, v, n):
        if any(at + i not in self.mem for i in range(n)): return
        for i, b in enumerate((v & (1 << 8 * n) - 1).to_bytes(n, 'little')): self.mem[at + i] = b

    def run(self, text):
        w = [int(x, 16) for x in text.split()]; r = [0] * 16; p = 0; skip = 0
        met = lambda c, a, b: (a > b, a >= b, a < b, a <= b, a == b, a != b)[c - 1]
        while p < len(w):
            i = w[p]; op, t, x = i >> 28, i >> 24 & 15, i >> 16 & 15; two = lambda k: w[p + k] << 32 | w[p + k + 1]
            n = fps60._word_count(i)
            if op == 0xC: t, op = i >> 20 & 15, 0xC0
            if op in (1, 0xC0):
                if skip: skip += 1
                else:
                    v = two(2 if op == 1 else 1) if t == 8 else w[p + (2 if op == 1 else 1)]
                    got = self.read(self.base + w[p + 1], t) or 0 if op == 1 else r[i >> 12 & 15] & (1 << 8 * t) - 1
                    skip = not met(x, got, v)
            elif op == 2: skip = max(0, skip - 1)
            elif skip: pass
            elif op == 0: self.write(self.base + w[p + 1] + r[x], two(2) if t == 8 else w[p + 2], t)
            elif op == 4: r[x] = two(1)
            elif op == 5:
                kind, s = i >> 12 & 15, i >> 8 & 15
                v = self.read({0: self.base, 1: r[x], 2: r[s]}[kind] + w[p + 1], t)
                if v is not None: r[x] = v
            elif op == 6: self.write(r[x], two(1), t); r[x] += t * (i >> 12 & 15)
            elif op == 7: r[x] = (r[x] + (w[p + 1] if not i >> 12 & 15 else -w[p + 1])) % (1 << 64)
            else: raise AssertionError('%08X' % i)
            p += n
        assert not skip and not any(r), 'state left behind'


def test_codes():
    mem = {0x10000 + i: 0 for i in range(0x100)}; mem.update({0x90000 + i: 0 for i in range(0x100)}); mem.update({0xA0000 + i: 0 for i in range(0x100)})
    vm = VM(mem); vm.write(0x10010, 0x90080, 8); vm.write(0x90088, 0xA0040, 8); vm.write(0x10020, 0x90020, 8)
    config = fps60.parse_yaml('''unsafeCheck: true
ALL_FPS:
  -
    type: evaluate_write
    address: [MAIN, 0x10, 0x8, -4]   # two pointers, a negative last step
    value_type: float
    value: FPS_LOCK_TARGET
  - type: evaluate_write
    address: [MAIN, 0x20, 0x10]
    value_type: float
    value: ["TruncDec(FRAMETIME_TARGET, 2)", FPS_TARGET]
  - type: write
    address: [MAIN, 0x40]
    value_type: int8
    value: [1, -1]
  - type: write
    address: [MAIN, 0x30, 0x10]      # this pointer is not there yet: nothing may happen
    value_type: int32
    value: 7
  - type: compare
    compare_address: [MAIN, 0x20, 0x10]
    compare_type: ">"
    compare_value_type: float
    compare_value: 1.5
    address: [MAIN, 0x50]
    value_type: uint64
    value: 0x1122334455667788
  - type: compare
    compare_address: [MAIN, 0x40]
    compare_type: "!="
    compare_value_type: uint8
    compare_value: 1
    address: [MAIN, 0x60]
    value_type: int32
    value: 5
  - {}
'''.replace('  - {}\n', '''  - type: block
    what: timing
'''))
    notes = []; vm.run('\n'.join(fps60.runtime_codes(config['ALL_FPS'], notes)))
    f = lambda at: struct.unpack('<f', vm.read(at, 4).to_bytes(4, 'little'))[0]
    assert not notes, notes
    assert f(0xA003C) == 62 and abs(f(0x90030) - 16.66) < 1e-5 and f(0x90034) == 60, (f(0xA003C), f(0x90030), f(0x90034))
    assert vm.read(0x10040, 2) == 0xFF01 and vm.read(0x10050, 8) == 0x1122334455667788 and vm.read(0x10060, 4) == 0


CONFIG = '''
DECLARATIONS:
  - type: variable
    name: target
    value_type: double
    default_value: 33.3
    evaluate: FRAMETIME_TARGET
  - type: code
    name: fix
    instructions: [
      [adrp, x8, $target],
      [ldr, d0, [x8, $target]],
      [cbz, w9, :skip],
      [fcvt, s0, d0],
      :skip, [ret]
    ]
MASTER_WRITE:
  - type: asm_a64
    main_offset: 0x100
    instructions: [ [bl, _fix()], [b, +8], [nop], [b.ne, -4] ]
  - type: bytes
    main_offset: 0x2010
    value_type: float
    value: [0.5, 2]
'''


def test_patch(tmp):
    exefs = tmp / 'exefs'; exefs.mkdir(); (exefs / 'main').write_bytes(nso())
    r = fps60.convert({'config': CONFIG, 'main': str(exefs / 'main'), 'build_id': BID})
    assert r['complete'] and not r['codes'], r
    patch = tmp / ('%s.pchtxt' % BID); patch.write_text(r['patch'])
    touched, applied = mods.patch_exefs(str(exefs), str(tmp / 'out'), [str(patch)])
    _, bid, image, segs = mods.read_nso((tmp / 'out/main').read_bytes())
    assert bid.startswith(BID) and applied == 4 and segs == [(0, 0x1F60), (0x2000, 0x810), (0x3000, DATA)], (applied, segs)
    at = lambda o: struct.unpack_from('<I', image, o)[0]
    assert [at(0x100 + 4 * i) for i in range(4)] == [0x94000000 | (0x1F40 - 0x100) // 4, 0x14000002, 0xD503201F, 0x54FFFFE1], [hex(at(0x100 + 4 * i)) for i in range(4)]
    assert struct.unpack_from('<d', image, 0x2800)[0] == 1000 / 60 and struct.unpack_from('<2f', image, 0x2010) == (0.5, 2)
    assert at(0x1F40) == 0xB0000008 and at(0x1F44) == 0xFD440100 and at(0x1F50) == 0xD65F03C0 and at(0x1F3C) == 0x01010101, hex(at(0x1F40))
    assert image[0x3000:] == b'\3' * DATA
    # nothing to grow: a config without declarations leaves the sizes alone
    keep = fps60.convert({'config': 'MASTER_WRITE:\n  - type: asm_a32\n    main_offset: 0\n    instructions: [[nop]]\n', 'main': str(exefs / 'main'), 'build_id': BID})
    assert not keep['complete'] and not keep['patch']
    c = fps60.split_cheat({'code': '[60 FPS]\n04000000 00000100 D503201F\n580F0000 00003010\n780F0000 00000010\n640F0000 00000000 00000001\n04000000 00003020 0000003C\n08000000 00000200 11111111 22222222',
                           'main': str(exefs / 'main'), 'build_id': BID})
    assert c['complete'] and '00000100 1F2003D5' in c['patch'] and '00000200 2222222211111111' in c['patch'] and '04000000 00003020 0000003C' in c['codes'] and '00000100' not in c['codes'], c
    held = fps60.split_cheat({'code': '80000040\n04000000 00000100 D503201F\n20000000', 'main': str(exefs / 'main'), 'build_id': BID})
    assert not held['complete'] and not held['patch'], held


def corpus(folder, main):
    n = whole = 0
    for path in sorted(pathlib.Path(folder).rglob('*.yaml')):
        r = fps60.convert({'config': path.read_text(encoding='utf-8'), 'main': main, 'build_id': path.stem}); n += 1; whole += r['complete']
    print('%d configs, %d completely' % (n, whole))


with tempfile.TemporaryDirectory() as t:
    test_codes(); test_patch(pathlib.Path(t))
    if len(sys.argv) > 1: corpus(sys.argv[1], os.path.join(t, 'exefs/main'))
print('fps60: ok')
