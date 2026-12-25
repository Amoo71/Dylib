"""60 fps for one game: turns a community frame-rate config or cheat into what works on an iPhone.

A config (FPSLocker-Warehouse, loaded by the app for the exact build ID, never bundled) has two parts:
  ALL_FPS       values written into the game's data while it runs → Atmosphère cheat code (the game shell runs those)
  MASTER_WRITE  changes to main itself (code and constants) → .pchtxt, built in with the game: its code is signed
The target is always 60 fps, so every expression becomes a constant here. A 60 fps cheat that rewrites code is split
the same way. What cannot be translated exactly is left out and reported, never approximated.
"""
import ast, math, re, struct

from .a64 import Unsupported, assemble

FPS = 60.0
NSO_HEADER = 0x100
TYPES = {'int8': 'b', 'uint8': 'B', 'int16': 'h', 'uint16': 'H', 'int32': 'i', 'uint32': 'I', 'int64': 'q', 'uint64': 'Q', 'float': 'f', 'double': 'd'}


# ---- The YAML the configs are written in (block maps and lists, flow lists over several lines, comments) ----

def _strip_comment(line):
    quote = None
    for i, c in enumerate(line):
        if quote:
            if c == quote: quote = None
        elif c in '"\'': quote = c
        elif c == '#' and (i == 0 or line[i - 1] in ' \t,[]'): return line[:i]
    return line


def _scalar(s):
    s = s.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in '"\'': return s[1:-1]
    if re.fullmatch(r'-?0[xX][0-9a-fA-F]+', s): return int(s, 16)
    if re.fullmatch(r'-?\d+', s): return int(s)
    if re.fullmatch(r'-?(\d+\.\d*|\.\d+)([eE][-+]?\d+)?', s): return float(s)
    return {'true': True, 'false': False, 'null': None, '~': None, '': None}.get(s.lower(), s)


def _flow(s):
    """[a, [b, 0x10], "!"], also with :label entries and commas missing after a label"""
    tokens = re.findall(r'"[^"]*"|\'[^\']*\'|[\[\],]|[^\[\],"\']+', s)
    pos = 0

    def items():
        nonlocal pos
        out = []
        while pos < len(tokens):
            t = tokens[pos]; pos += 1
            if t == '[': out.append(items())
            elif t == ']': return out
            elif t != ',' and t.strip(): out.append(_scalar(t))
        raise ValueError('list without its end')
    if tokens[:1] != ['[']: raise ValueError('not a list')
    pos = 1; result = items()
    if ''.join(tokens[pos:]).strip(): raise ValueError('text after a list')
    return result


def parse_yaml(text):
    lines = []
    for raw in text.lstrip('\ufeff').splitlines():
        line = _strip_comment(raw.replace('\t', '  ')).rstrip()
        if not line.strip() or line.strip() in ('---', '...'): continue
        # a flow list continues until its brackets are closed
        if lines and lines[-1][1].count('[') > lines[-1][1].count(']'): lines[-1][1] += ' ' + line.strip()
        else: lines.append([len(line) - len(line.lstrip()), line.strip()])
    pos = 0

    def value(s):
        return _flow(s) if s.startswith('[') else _scalar(s)

    def block(indent):
        nonlocal pos
        result = None
        while pos < len(lines) and lines[pos][0] == indent:
            text = lines[pos][1]
            if text == '-' or text.startswith('- '):
                if result is None: result = []
                if not isinstance(result, list): raise ValueError('list inside a map')
                rest = text[1:].lstrip()
                if not rest:
                    pos += 1
                    result.append(block(lines[pos][0]) if pos < len(lines) and lines[pos][0] > indent else None)
                elif re.match(r'[A-Za-z_]\w*\s*:(\s|$)', rest):
                    lines[pos] = [indent + len(text) - len(rest), rest]
                    result.append(block(lines[pos][0]))
                else:
                    pos += 1; result.append(value(rest))
            else:
                m = re.match(r'"?([A-Za-z_]\w*)"?\s*:(?:\s+(.*))?$', text)
                if not m: raise ValueError('line not understood: %s' % text[:60])
                if result is None: result = {}
                if not isinstance(result, dict): break   # the next key after a list at the same indent
                pos += 1
                if m[2]: result[m[1]] = value(m[2])
                elif pos < len(lines) and (lines[pos][0] > indent or lines[pos][0] == indent and lines[pos][1].startswith('-')):
                    result[m[1]] = block(lines[pos][0])
                else: result[m[1]] = None
        if pos < len(lines) and lines[pos][0] > indent: raise ValueError('indentation: %s' % lines[pos][1][:60])
        return result
    result = block(lines[0][0]) if lines else {}
    if pos != len(lines) or not isinstance(result, dict): raise ValueError('the config does not have the expected form')
    return result


# ---- Expressions, at 60 fps ----

GLOBALS = {'FPS_TARGET': FPS, 'FRAMETIME_TARGET': 1000.0 / FPS, 'VSYNC_TARGET': 1.0,
           'FPS_LOCK_TARGET': FPS + 2}   # the target equals the display's 60 Hz: FPSLocker adds 2 so that a lock does not stutter
FUNCTIONS = {'floor': (math.floor, 1), 'ceil': (math.ceil, 1), 'abs': (abs, 1), 'sqrt': (math.sqrt, 1),
             'TruncDec': (lambda v, d: math.trunc(v * 10 ** int(d)) / 10 ** int(d), 2)}


def evaluate(expression):
    if isinstance(expression, (int, float)) and not isinstance(expression, bool): return float(expression)

    def walk(n):
        if isinstance(n, ast.Constant) and type(n.value) in (int, float): return float(n.value)
        if isinstance(n, ast.Name) and n.id in GLOBALS: return GLOBALS[n.id]
        if isinstance(n, ast.UnaryOp) and isinstance(n.op, (ast.USub, ast.UAdd)): return walk(n.operand) * (-1 if isinstance(n.op, ast.USub) else 1)
        if isinstance(n, ast.BinOp):
            a, b = walk(n.left), walk(n.right)
            if isinstance(n.op, ast.Add): return a + b
            if isinstance(n.op, ast.Sub): return a - b
            if isinstance(n.op, ast.Mult): return a * b
            if isinstance(n.op, ast.Div) and b: return a / b
        if isinstance(n, ast.Call) and isinstance(n.func, ast.Name) and n.func.id in FUNCTIONS and not n.keywords:
            f, count = FUNCTIONS[n.func.id]
            if len(n.args) == count: return float(f(*map(walk, n.args)))
        raise Unsupported('expression %s' % expression)
    try:
        tree = ast.parse(str(expression).strip(), mode='eval')
    except SyntaxError:
        raise Unsupported('expression %s' % expression) from None
    return walk(tree.body)


def pack(value, kind):
    """A value as the bytes of its type; numbers with a fraction become whole ones as a C cast does"""
    if kind not in TYPES: raise Unsupported('type %s' % kind)
    if isinstance(value, bool) or not isinstance(value, (int, float)): raise Unsupported('value %s' % (value,))
    if kind in ('float', 'double'): return struct.pack('<' + TYPES[kind], value)
    size = struct.calcsize(TYPES[kind]); value = math.trunc(value)
    if not -(1 << 8 * size - 1) <= value < 1 << 8 * size: raise Unsupported('value %s for %s' % (value, kind))
    return (value & (1 << 8 * size) - 1).to_bytes(size, 'little')


def values(entry, expression):
    v = entry.get('value'); kind = entry.get('value_type')
    return [pack(evaluate(x) if expression else x, kind) for x in (v if isinstance(v, list) else [v])]


# ---- ALL_FPS → Atmosphère cheat code ----
# Registers C and D only: they are set before use and cleared at the end, because static writes of other cheats add R0.

A, B = 0xC, 0xD
CONDITIONS = {'>': 1, '>=': 2, '<': 3, '<=': 4, '==': 5, '!=': 6}


def _move(r, offset):
    """register += offset"""
    if not offset: return []
    if abs(offset) > 0xFFFFFFFF: raise Unsupported('offset %#x' % offset)
    return ['780%X%d000 %08X' % (r, offset < 0, abs(offset))]


def _pointer(address):
    """Follows [MAIN, a, b, c] up to the last offset → (code, register that holds the address before c, c). Each load goes
    into a register that was set to 0, so a pointer that is not there yet gives an address the shell refuses."""
    if not isinstance(address, list) or len(address) < 2 or address[0] != 'MAIN' or any(type(v) is not int for v in address[1:]):
        raise Unsupported('address %s' % (address,))
    offs = address[1:]
    if not 0 <= offs[0] < 1 << 32: raise Unsupported('address %s' % (address,))
    if len(offs) == 1: return [], None, offs[0]
    code = ['400%X0000 00000000 00000000' % A, '580%X0000 %08X' % (A, offs[0])]; r = A
    for off in offs[1:-1]:
        other = B if r == A else A
        code += ['400%X0000 00000000 00000000' % other] + _move(r, off if off < 0 else 0)
        code += ['580%X2%X00 %08X' % (other, r, max(off, 0))]; r = other
    return code, r, offs[-1]


def _store(address, chunks):
    code, r, off = _pointer(address)
    if r is None:
        code = ['400%X0000 00000000 00000000' % A]
        for data in chunks:
            n = len(data); v = int.from_bytes(data, 'little')
            code.append(('0%d0%X0000 %08X %08X %08X' % (n, A, off, v >> 32, v & 0xFFFFFFFF)) if n == 8 else '0%d0%X0000 %08X %08X' % (n, A, off, v))
            off += n
        return code
    code += _move(r, off)
    for k, data in enumerate(chunks):
        v = int.from_bytes(data, 'little')
        code.append('6%d0%X%d000 %08X %08X' % (len(data), r, k + 1 < len(chunks), v >> 32, v & 0xFFFFFFFF))   # 1 = go on to the next value
    return code


def _compare(entry):
    kind = entry.get('compare_value_type'); want = entry.get('compare_value'); c = CONDITIONS.get(entry.get('compare_type'))
    data = pack(want, kind)
    if c is None: raise Unsupported('comparison %s' % entry.get('compare_type'))
    if c < 5 and (want < 0 or kind == 'double' and want < 0): raise Unsupported('signed comparison')   # the codes compare without a sign
    code, r, off = _pointer(entry.get('compare_address'))
    n = len(data); v = int.from_bytes(data, 'little'); low = '%08X' % (v & 0xFFFFFFFF); word = '%08X %s' % (v >> 32, low) if n == 8 else low
    if r is None: return ['1%d0%d0000 %08X %s' % (n, c, off, word)]
    other = B if r == A else A
    code += ['400%X0000 00000000 00000000' % other] + _move(r, off if off < 0 else 0)
    return code + ['5%d0%X2%X00 %08X' % (n, other, r, max(off, 0)), 'C0%d%d%X400 %s' % (n, c, other, word)]


def runtime_codes(entries, notes):
    code = []
    for e in entries or []:
        kind = e.get('type')
        if kind == 'block': continue   # FPSLocker's own delay: the game shell has none
        if e.get('value_type') == 'refresh_rate':
            notes.append('cutscenes'); continue   # holds cutscenes at 30: no code can change the display's rate
        try:
            if kind in ('write', 'evaluate_write'):
                code += _store(e.get('address'), values(e, kind.startswith('evaluate')))
            elif kind in ('compare', 'evaluate_compare'):
                if (e.get('address') or [None])[0] == 'VARIABLE': notes.append('cutscenes'); continue
                code += _compare(e) + _store(e.get('address'), values(e, kind.startswith('evaluate'))) + ['20000000']
            else: raise Unsupported('entry %s' % kind)
        except Unsupported as why:
            notes.append('left out: %s' % why)
    if code: code += ['400%X0000 00000000 00000000' % r for r in (A, B)]
    return code


# ---- MASTER_WRITE → patch ----

def segments(path):
    """[(offset, size)] of text, ro and data from main's NSO header"""
    with open(path, 'rb') as f: head = f.read(NSO_HEADER)
    if head[:4] != b'NSO0' or len(head) < NSO_HEADER: raise ValueError('main is not an NSO')
    return [struct.unpack_from('<II', head, at + 4) for at in (0x10, 0x20, 0x30)]


def gaps(segs):
    """The unused rest of the last page behind text and behind ro: (from, to)"""
    return [((segs[i][0] + segs[i][1] + 15) & ~15, segs[i + 1][0]) for i in (0, 1)]


def master_patches(config, segs):
    """→ [(offset in main, bytes)]. Declared variables are constants at a fixed 60 fps and go behind the read-only data,
    declared functions behind the code."""
    entries = config.get('MASTER_WRITE') or []; declared = config.get('DECLARATIONS') or []
    if not entries: return []
    text = [e for e in entries + declared if e.get('instructions')]
    if any(e.get('type') == 'asm_a32' for e in entries): raise Unsupported('32-bit code')
    for e in text:
        for ins in e['instructions']:
            # a variable that the code itself writes, or whose address it hands on, needs memory of its own
            if isinstance(ins, list) and any('$' in str(v) for v in ins) and str(ins[0]).lower() not in ('adrp', 'ldr', 'ldrb', 'ldrh', 'mov', 'movk', 'movz'):
                raise Unsupported('the config keeps values of its own')
    (code_at, code_end), (data_at, data_end) = gaps(segs)
    names, consts, funcs, patches = {}, {}, {}, []
    for d in declared:
        name, kind = d.get('name'), d.get('type')
        if kind == 'const': consts['$%s' % name] = int(d.get('value'))
        elif kind == 'variable':
            data = pack(evaluate(d['evaluate']) if d.get('evaluate') is not None else d.get('default_value'), d.get('value_type'))
            data_at = (data_at + len(data) - 1) // len(data) * len(data)
            names['$%s' % name] = data_at; patches.append((data_at, data)); data_at += len(data)
        elif kind == 'code':
            funcs['_%s()' % name] = code_at; code_at += 4 * sum(isinstance(i, list) for i in d.get('instructions') or [])
        else: raise Unsupported('declaration %s' % kind)
    if data_at > data_end or code_at > code_end: raise Unsupported('no room in this version of the game')

    def resolve(name, use):
        table = {'const': consts, 'code': funcs}.get(use, names)
        if name not in table: raise Unsupported('name %s' % name)
        return table[name] & 0xFFF if use == 'low' else table[name]
    for d in declared:
        if d.get('type') == 'code': patches.append((funcs['_%s()' % d['name']], assemble(d.get('instructions') or [], funcs['_%s()' % d['name']], resolve)))
    own = len(patches)
    for e in entries:
        at = e.get('main_offset')
        if type(at) is not int: raise Unsupported('offset %s' % at)
        if e.get('type') == 'bytes': data = b''.join(values(e, False))
        elif e.get('type') == 'asm_a64':
            if at % 4: raise Unsupported('offset %#x' % at)
            data = assemble(e.get('instructions') or [], at, resolve)
        else: raise Unsupported('entry %s' % e.get('type'))
        if not any(o <= at and at + len(data) <= o + n for o, n in segs + [(a, b - a) for a, b in gaps(segs)]): raise Unsupported('offset %#x is outside main' % at)
        if any(at < o + len(p) and o < at + len(data) for o, p in patches[:own]): raise Unsupported('no room in this version of the game')
        patches.append((at, data))
    return [p for p in patches if p[1]]


def pchtxt(build_id, patches):
    if not patches: return ''
    return '\n'.join(['@nsobid-%s' % build_id, '@flag offset_shift 0x100', '@enabled']
                     + ['%08X %s' % (at, data.hex().upper()) for at, data in patches] + ['@stop', ''])


# ---- Calls from the app ----

def convert(args):
    """args: config (text), main (path of main), build_id → {codes, patch, complete, notes[]}"""
    try:
        config = parse_yaml(args['config'])
    except (ValueError, IndexError) as why:
        return {'codes': '', 'patch': '', 'complete': False, 'notes': ['config: %s' % why]}
    notes = []
    codes = runtime_codes(config.get('ALL_FPS'), notes); patch = ''; complete = True
    try:
        patch = pchtxt(args['build_id'], master_patches(config, segments(args['main'])))
    except (Unsupported, KeyError, TypeError, OverflowError) as why:
        notes.append('code: %s' % why); complete = False
    if any(n.startswith('left out') for n in notes): complete = False
    return {'codes': '\n'.join(codes), 'patch': patch, 'complete': complete, 'notes': sorted(set(notes))}


def _word_count(first):
    """Length of an Atmosphère instruction in 32-bit words"""
    op, width = first >> 28, first >> 24 & 0xF
    if op in (0, 1): return 4 if width == 8 else 3
    if op == 2 or op == 8: return 1
    if op == 3: return 1 if width else 2
    if op in (4, 6): return 3
    if op in (5, 7): return 2
    if op == 9: return 1 if not first >> 8 & 0xF else 3 if width == 8 else 2
    if op == 0xA: return 2 if first >> 8 & 0xF in (2, 4, 5) else 1
    if op == 0xC:
        kind, operand = first >> 24 & 0xF, first >> 8 & 0xF
        if kind == 0 and operand <= 5: return 1 if operand in (1, 3, 5) else 3 if operand == 4 and first >> 20 & 0xF == 8 else 2
        if kind in (1, 2, 3): return 1
        if kind == 4: return 3
    raise Unsupported('instruction %08X' % first)


def split_cheat(args):
    """A cheat that rewrites the game's code → {codes (what stays a cheat), patch (what is built in), complete}.
    args: code (without its name line), main, build_id. Only plain, unconditional writes can be built in."""
    segs = segments(args['main']); data_off = segs[2][0]
    words = [int(w, 16) for line in args['code'].splitlines() if not line.strip().startswith(('[', '{')) for w in line.split() if re.fullmatch('[0-9A-Fa-f]{8}', w)]
    rest, patches, pos, depth, complete, changed = [], [], 0, 0, True, set()
    try:
        while pos < len(words):
            w = words[pos]; n = _word_count(w); ins = words[pos:pos + n]; pos += n
            if len(ins) != n: raise Unsupported('cut short')
            op = w >> 28
            if op in (1, 8) or op == 3 and not w >> 24 & 0xF or w >> 24 in (0xC0, 0xC4): depth += 1
            elif op == 2 and not w >> 24 & 0xF or op == 3: depth = max(0, depth - 1)
            if op == 0 and w >> 20 & 0xF == 0:
                at = (w & 0xFF) << 32 | ins[1]
                if at < data_off:
                    size = w >> 24 & 0xF
                    if depth or w >> 16 & 0xF in changed: complete = False   # only while a button is held, or at a computed place
                    else:
                        v = ins[2] << 32 | ins[3] if size == 8 else ins[2]
                        patches.append((at, (v & (1 << 8 * size) - 1).to_bytes(size, 'little'))); continue
            if w >> 24 in (0xC1, 0xC2, 0xC3): changed |= set(range(16))
            if op in (4, 5, 6, 7, 9, 0xA): changed.add(w >> 16 & 0xF)
            rest.append(' '.join('%08X' % v for v in ins))
    except Unsupported:
        return {'codes': args['code'], 'patch': '', 'complete': False}
    return {'codes': '\n'.join(rest), 'patch': pchtxt(args['build_id'], patches), 'complete': complete}
