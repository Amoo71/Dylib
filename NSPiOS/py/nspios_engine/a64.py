"""A small AArch64 assembler: the instructions that frame-rate configs of the community use, nothing else.

encode(instruction, pc, resolve) → 32-bit word. An instruction is a list as in the config ([ldr, s0, [x8, 0x10]]);
resolve(name, operand kind) answers `$variable` and `_function()` operands. Whatever is not known raises Unsupported:
a wrong word in the game's code would crash it, so there is no guessing.
"""
import re, struct


class Unsupported(ValueError):
    pass


COND = {n: i for i, ns in enumerate((('eq',), ('ne',), ('cs', 'hs'), ('cc', 'lo'), ('mi',), ('pl',), ('vs',), ('vc',), ('hi',),
                                     ('ls',), ('ge',), ('lt',), ('gt',), ('le',), ('al',), ('nv',))) for n in ns}
_REG = re.compile(r'([xwsdq])(\d+)$')


def reg(name, allowed):
    """→ (class, number); sp and wsp only where 'P' is allowed, xzr/wzr only where 'Z' is"""
    n = str(name).lower()
    if n in ('sp', 'wsp') and 'P' in allowed:
        return ('x' if n == 'sp' else 'w'), 31
    if n in ('xzr', 'wzr') and 'Z' in allowed:
        return n[0], 31
    if n == 'lr': n = 'x30'
    m = _REG.match(n)
    if not m or m[1] not in allowed or int(m[2]) > (30 if m[1] in 'xw' else 31):
        raise Unsupported('register %s' % name)
    return m[1], int(m[2])


def is_reg(v):
    try:
        reg(v, 'xwsdqPZ'); return True
    except Unsupported:
        return False


def fits(value, bits, what, signed=False, scale=1):
    lo, hi = (-(1 << bits - 1), (1 << bits - 1) - 1) if signed else (0, (1 << bits) - 1)
    if not isinstance(value, int) or isinstance(value, bool) or value % scale or not lo <= value // scale <= hi:
        raise Unsupported('%s %s' % (what, value))
    return value // scale & (1 << bits) - 1


def fp_imm8(value):
    """The 8-bit float immediate of fmov (±n/16 × 2^r, n 16…31, r −3…4), or Unsupported"""
    bits = struct.unpack('<I', struct.pack('<f', float(value)))[0]
    exp = bits >> 23 & 0xFF
    if struct.unpack('<f', struct.pack('<I', bits))[0] != float(value) or bits & 0x7FFFF or not 124 <= exp <= 131:
        raise Unsupported('fmov constant %s' % value)
    return bits >> 24 & 0x80 | (0x40 if exp < 128 else 0) | (exp & 3) << 4 | bits >> 19 & 0xF


FP2 = {'fmul': 0x1E200800, 'fdiv': 0x1E201800, 'fadd': 0x1E202800, 'fsub': 0x1E203800, 'fmaxnm': 0x1E206800, 'fminnm': 0x1E207800}
FP1 = {'fneg': 0x1E214000, 'fsqrt': 0x1E21C000, 'fabs': 0x1E20C000}
# name: (size and opc bits for the unsigned offset form, scale)
MEM = {('ldr', 'x'): (0xF9400000, 8), ('ldr', 'w'): (0xB9400000, 4), ('ldr', 's'): (0xBD400000, 4), ('ldr', 'd'): (0xFD400000, 8),
       ('ldr', 'q'): (0x3DC00000, 16), ('str', 'x'): (0xF9000000, 8), ('str', 'w'): (0xB9000000, 4), ('str', 's'): (0xBD000000, 4),
       ('str', 'd'): (0xFD000000, 8), ('str', 'q'): (0x3D800000, 16), ('ldrb', 'w'): (0x39400000, 1), ('strb', 'w'): (0x39000000, 1),
       ('ldrh', 'w'): (0x79400000, 2), ('strh', 'w'): (0x79000000, 2)}
PAIR = {'x': (0xA8000000, 8), 'w': (0x28000000, 4), 's': (0x2C000000, 4), 'd': (0x6C000000, 8), 'q': (0xAC000000, 16)}


def encode(ins, pc, resolve=None):
    op, a = str(ins[0]).lower(), list(ins[1:])

    def want(*counts):
        if len(a) not in counts: raise Unsupported('operands of %s' % ins)

    def value(v, kind):
        if isinstance(v, str) and v[:1] in '$_' and v[1:]:
            if resolve is None: raise Unsupported('name %s' % v)
            return resolve(v, kind)
        return v

    def target(v):
        """A branch target: +n / -n are relative (the parser keeps the plus sign), otherwise main's own offset"""
        v = value(v, 'code')
        if isinstance(v, str) and re.fullmatch(r'\+(0x[0-9a-fA-F]+|\d+)', v): v = pc + int(v[1:], 0)
        elif isinstance(v, int) and v < 0: v += pc
        if not isinstance(v, int): raise Unsupported('target %s' % v)
        return v - pc

    def regs(allowed, items):
        got = [reg(v, allowed) for v in items]
        if len({c for c, _ in got}) != 1: raise Unsupported('mixed registers in %s' % ins)
        return (got[0][0],) + tuple(n for _, n in got)

    def shift(rest):
        if not rest: return 0
        v = rest[0] if len(rest) == 1 else rest[1] if len(rest) == 2 and str(rest[0]).lower() == 'lsl' else None
        if not isinstance(v, int): raise Unsupported('shift in %s' % ins)
        return v

    if op in ('nop', 'ret') and not a: return 0xD503201F if op == 'nop' else 0xD65F03C0
    if op in ('ret', 'br', 'blr'):
        want(1); return {'ret': 0xD65F0000, 'br': 0xD61F0000, 'blr': 0xD63F0000}[op] | reg(a[0], 'x')[1] << 5
    if op in ('b', 'bl'):
        want(1); return (0x14000000 if op == 'b' else 0x94000000) | fits(target(a[0]), 26, 'distance', True, 4)
    if op.startswith('b.') and op[2:] in COND:
        want(1); return 0x54000000 | fits(target(a[0]), 19, 'distance', True, 4) << 5 | COND[op[2:]]
    if op in ('cbz', 'cbnz'):
        want(2); c, t = reg(a[0], 'xwZ')
        return (0x34000000 if op == 'cbz' else 0x35000000) | (c == 'x') << 31 | fits(target(a[1]), 19, 'distance', True, 4) << 5 | t
    if op in ('tbz', 'tbnz'):
        want(3); c, t = reg(a[0], 'xwZ'); bit = fits(a[1], 6 if c == 'x' else 5, 'bit')
        return (0x36000000 if op == 'tbz' else 0x37000000) | (bit >> 5) << 31 | (bit & 31) << 19 | fits(target(a[2]), 14, 'distance', True, 4) << 5 | t
    if op == 'adrp':
        want(2); page = value(a[1], 'page')
        if not isinstance(page, int): raise Unsupported('adrp %s' % a[1])
        pages = fits((page & ~0xFFF) - (pc & ~0xFFF), 21, 'page', True, 0x1000)
        return 0x90000000 | (pages & 3) << 29 | pages >> 2 << 5 | reg(a[0], 'xZ')[1]

    if op in ('add', 'sub', 'cmp', 'cmn', 'adds', 'subs'):
        flags = op in ('cmp', 'cmn', 'adds', 'subs'); minus = op in ('sub', 'cmp', 'subs')
        if op in ('cmp', 'cmn'):
            want(2, 3, 4); a = [('w' if reg(a[0], 'xwPZ')[0] == 'w' else 'x') + 'zr'] + a
        want(3, 4, 5); third = value(a[2], 'low')
        base = minus << 30 | flags << 29
        if isinstance(third, int):
            (c, d), (cn, n) = reg(a[0], 'xwZ' if flags else 'xwP'), reg(a[1], 'xwP')
            if c != cn: raise Unsupported('mixed registers in %s' % ins)
            if third < 0: base ^= 1 << 30; third = -third
            sh = shift(a[3:])
            if sh not in (0, 12): raise Unsupported('shift in %s' % ins)
            if not sh and third > 0xFFF and not third & 0xFFF: third >>= 12; sh = 12
            return 0x11000000 | (c == 'x') << 31 | base | (sh == 12) << 22 | fits(third, 12, 'constant') << 10 | n << 5 | d
        c, d, n, m = regs('xwZ', a[:3])
        return 0x0B000000 | (c == 'x') << 31 | base | m << 16 | fits(shift(a[3:]), 6 if c == 'x' else 5, 'shift') << 10 | n << 5 | d
    if op == 'mov' and len(a) >= 2 and isinstance(a[1], str) and is_reg(a[1]):
        want(2)
        if any(str(v).lower() in ('sp', 'wsp') for v in a):
            c, d, n = regs('xwP', a); return 0x11000000 | (c == 'x') << 31 | n << 5 | d
        c, d, m = regs('xwZ', a); return 0x2A0003E0 | (c == 'x') << 31 | m << 16 | d
    if op in ('mov', 'movz', 'movk', 'movn'):
        want(2, 3, 4); c, d = reg(a[0], 'xwZ'); width = 64 if c == 'x' else 32; sh = shift(a[2:])
        named = isinstance(a[1], str); v = value(a[1], 'const')
        if not isinstance(v, int) or sh not in range(0, width, 16): raise Unsupported('constant in %s' % ins)
        if named: v = v >> sh & 0xFFFF   # a declared 64-bit constant: the 16 bits this instruction puts in place
        code = {'mov': 0x52800000, 'movz': 0x52800000, 'movk': 0x72800000, 'movn': 0x12800000}[op]
        if op == 'mov' and not a[2:]:
            v &= (1 << width) - 1; inv = v ^ (1 << width) - 1
            for word, kind in ((v, 0x52800000), (inv, 0x12800000)):
                for s in range(0, width, 16):
                    if word == word & 0xFFFF << s: return kind | (c == 'x') << 31 | s // 16 << 21 | word >> s << 5 | d
            raise Unsupported('constant in %s' % ins)
        return code | (c == 'x') << 31 | sh // 16 << 21 | fits(v, 16, 'constant') << 5 | d
    if op in ('mul', 'madd', 'msub'):
        want(3 if op == 'mul' else 4); c, d, n, m, x = regs('xwZ', a + ['%szr' % str(a[0])[0]] * (op == 'mul'))
        return 0x1B000000 | (c == 'x') << 31 | m << 16 | (op == 'msub') << 15 | x << 10 | n << 5 | d
    if op in ('udiv', 'sdiv'):
        want(3); c, d, n, m = regs('xwZ', a); return 0x1AC00800 | (c == 'x') << 31 | m << 16 | (op == 'sdiv') << 10 | n << 5 | d
    if op in ('lsl', 'lsr'):
        want(3); c, d, n = regs('xwZ', a[:2]); bits = 64 if c == 'x' else 32
        if not isinstance(a[2], int) or not 0 <= a[2] < bits: raise Unsupported('shift in %s' % ins)
        immr, imms = ((bits - a[2]) % bits, bits - 1 - a[2]) if op == 'lsl' else (a[2], bits - 1)
        return 0x53000000 | (0x80400000 if c == 'x' else 0) | immr << 16 | imms << 10 | n << 5 | d
    if op == 'csel':
        want(4); c, d, n, m = regs('xwZ', a[:3])
        return 0x1A800000 | (c == 'x') << 31 | m << 16 | cond(a[3]) << 12 | n << 5 | d

    mem = MEM.get((op, str(a[0])[:1].lower())) or MEM.get((op.replace('ldur', 'ldr').replace('stur', 'str'), str(a[0])[:1].lower())) if a else None
    if mem and len(a) >= 2 and isinstance(a[1], list):
        code, scale = mem; t = reg(a[0], 'xwsdqZ')[1]; inner = a[1]
        if not 1 <= len(inner) <= 2 or len(a) > 3: raise Unsupported('address of %s' % ins)
        n = reg(inner[0], 'xP')[1]; off = value(inner[1], 'low') if len(inner) == 2 else 0
        small = code & ~0x01000000   # unscaled, before and after forms: 9-bit signed offset in bytes
        if len(a) == 3:
            if a[2] == '!': return small | 0xC00 | fits(off, 9, 'offset', True) << 12 | n << 5 | t
            if len(inner) != 1: raise Unsupported('address of %s' % ins)
            return small | 0x400 | fits(a[2], 9, 'offset', True) << 12 | n << 5 | t
        if 'ur' in op or not isinstance(off, int) or off < 0 or off % scale: return small | fits(off, 9, 'offset', True) << 12 | n << 5 | t
        return code | fits(off, 12, 'offset', False, scale) << 10 | n << 5 | t
    if op in ('ldp', 'stp'):
        want(3, 4)
        if not isinstance(a[2], list): raise Unsupported('address of %s' % ins)
        c, t, t2 = regs('xwsdqZ', a[:2]); code, scale = PAIR[c]; inner = a[2]
        if not 1 <= len(inner) <= 2: raise Unsupported('address of %s' % ins)
        off = inner[1] if len(inner) == 2 else 0; mode = 2
        if len(a) == 4:
            if a[3] == '!': mode = 3
            elif len(inner) == 1: mode, off = 1, a[3]
            else: raise Unsupported('address of %s' % ins)
        return code | (mode << 23) | (op == 'ldp') << 22 | fits(off, 7, 'offset', True, scale) << 15 | t2 << 10 | reg(inner[0], 'xP')[1] << 5 | t

    if op == 'fmov':
        want(2)
        if not isinstance(a[1], str):
            c, d = reg(a[0], 'sd'); return 0x1E201000 | (c == 'd') << 22 | fp_imm8(a[1]) << 13 | d
        (c, d), (cn, n) = reg(a[0], 'sdxwZ'), reg(a[1], 'sdxwZ')
        code = {'ss': 0x1E204000, 'dd': 0x1E604000, 'sw': 0x1E270000, 'ws': 0x1E260000, 'dx': 0x9E670000, 'xd': 0x9E660000}.get(c + cn)
        if code is None: raise Unsupported('%s' % ins)
        return code | n << 5 | d
    if op in FP2:
        want(3); c, d, n, m = regs('sd', a); return FP2[op] | (c == 'd') << 22 | m << 16 | n << 5 | d
    if op in FP1:
        want(2); c, d, n = regs('sd', a); return FP1[op] | (c == 'd') << 22 | n << 5 | d
    if op == 'fmadd':
        want(4); c, d, n, m, x = regs('sd', a); return 0x1F000000 | (c == 'd') << 22 | m << 16 | x << 10 | n << 5 | d
    if op == 'fcvt':
        want(2); (c, d), (cn, n) = reg(a[0], 'sd'), reg(a[1], 'sd')
        if c == cn: raise Unsupported('%s' % ins)
        return (0x1E22C000 if c == 'd' else 0x1E624000) | n << 5 | d
    if op in ('fcmp', 'fcmpe'):
        want(2); e = (op == 'fcmpe') << 4
        if not isinstance(a[1], str):
            if a[1] != 0: raise Unsupported('%s' % ins)
            c, n = reg(a[0], 'sd'); return 0x1E202008 | e | (c == 'd') << 22 | n << 5
        c, n, m = regs('sd', a); return 0x1E202000 | e | (c == 'd') << 22 | m << 16 | n << 5
    if op == 'fcsel':
        want(4); c, d, n, m = regs('sd', a[:3]); return 0x1E200C00 | (c == 'd') << 22 | m << 16 | cond(a[3]) << 12 | n << 5 | d
    if op in ('ucvtf', 'scvtf'):
        want(2); (c, d), (cn, n) = reg(a[0], 'sd'), reg(a[1], 'xwsdZ')
        if cn in 'sd':
            if cn != c: raise Unsupported('%s' % ins)
            return (0x7E21D800 if op == 'ucvtf' else 0x5E21D800) | (c == 'd') << 22 | n << 5 | d
        return (0x1E230000 if op == 'ucvtf' else 0x1E220000) | (cn == 'x') << 31 | (c == 'd') << 22 | n << 5 | d
    if op in ('fcvtzu', 'fcvtzs'):
        want(2); (c, d), (cn, n) = reg(a[0], 'xwZ'), reg(a[1], 'sd')
        return (0x1E390000 if op == 'fcvtzu' else 0x1E380000) | (c == 'x') << 31 | (cn == 'd') << 22 | n << 5 | d
    raise Unsupported('instruction %s' % op)


def cond(name):
    c = COND.get(str(name).lower())
    if c is None: raise Unsupported('condition %s' % name)
    return c


def assemble(items, at, resolve=None):
    """A list of instructions and ':label' marks at main's offset `at` → bytes"""
    labels, code = {}, []
    for item in items:
        if isinstance(item, str):
            if not item.startswith(':'): raise Unsupported('instruction %s' % item)
            labels[item] = at + 4 * len(code)
        elif isinstance(item, list) and item:
            code.append(item)
    out = bytearray()
    for k, item in enumerate(code):
        ins = [labels.get(v, v) if isinstance(v, str) and v.startswith(':') else v for v in item]
        out += struct.pack('<I', encode(ins, at + 4 * k, resolve))
    return bytes(out)
