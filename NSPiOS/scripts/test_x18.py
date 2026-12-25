#!/usr/bin/env python3
"""Checks Native/x18.c: code that uses register x18 as on a Switch must still be right where the kernel clears it.

Apple silicon: runs natively, under the real kernel. Linux: with qemu-aarch64, a signal clears x18 (apt: qemu-user
gcc-aarch64-linux-gnu libcapstone-dev; CLANG names a clang that builds for aarch64).
"""
import os, struct, subprocess, sys, tempfile
from pathlib import Path

here = Path(__file__).resolve().parent
native, src = here.parent / 'Native', here / 'x18_test'
mac = sys.platform == 'darwin'
clang = os.environ.get('CLANG', 'clang')
TRAMP = 0x10000
seconds = '5'


def run(*a, **k):
    return subprocess.run([str(x) for x in a], check=True, text=True, stdout=subprocess.PIPE, **k).stdout


def text_of(path):
    """(.text, {function: offset}) of an ELF object; it must need no relocation."""
    d = path.read_bytes()
    off, = struct.unpack_from('<Q', d, 40); size, count, names = struct.unpack_from('<HHH', d, 58)
    heads = [struct.unpack_from('<IIQQQQIIQQ', d, off + size * i) for i in range(count)]
    body = lambda h: d[h[4]:h[4] + h[5]]
    name = lambda table, at: table[at:table.index(b'\0', at)].decode()
    sect = {name(body(heads[names]), h[0]): (i, h) for i, h in enumerate(heads)}
    assert '.rela.text' not in sect, 'guest.c needs a relocation'
    text, table, strings, funcs = sect['.text'], body(sect['.symtab'][1]), body(sect['.strtab'][1]), {}
    for i in range(0, len(table), 24):
        n, info, _, sec, value, _ = struct.unpack_from('<IBBHQQ', table, i)
        if info & 15 == 2 and sec == text[0]:
            funcs[name(strings, n)] = value
    return body(text[1]), funcs


with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    # few free registers: the compiler then takes x18 more often
    run(clang, '--target=aarch64-linux-gnu', '-O2', '-ffreestanding', '-fno-builtin', '-fno-jump-tables', '-fPIC',
        *('-ffixed-x%d' % i for i in range(9, 16)), '-c', src / 'guest.c', '-o', tmp / 'guest.o')
    code, funcs = text_of(tmp / 'guest.o')
    (tmp / 'old').write_bytes(code)
    (tmp / 'starts').write_bytes(b''.join(struct.pack('<Q', v) for v in sorted(funcs.values())))
    if mac:
        cap = here.parent / 'Vendor/capstone'
        lz4 = here.parent / 'Vendor/lz4/lib'
        for name, more in (('rewrite', []), ('apply', ['-I', lz4, lz4 / 'lz4.c'])):
            run('clang', '-O2', '-w', '-DCAPSTONE_HAS_ARM64', '-DCAPSTONE_USE_SYS_DYN_MEM', '-I', cap / 'include', '-I', cap,
                src / (name + '.c'), native / 'x18.c', *(cap / f for f in ('cs.c', 'Mapping.c', 'MCInst.c', 'MCInstrDesc.c',
                'MCRegisterInfo.c', 'SStream.c', 'utils.c')), *(cap / 'arch/AArch64').glob('*.c'), *more, '-o', tmp / name)
        run('clang', '-O2', '-w', '-DREFERENCE', src / 'guest.c', src / 'run.c', '-o', tmp / 'run')
    else:
        run('gcc', '-O2', '-w', src / 'rewrite.c', native / 'x18.c', '-lcapstone', '-o', tmp / 'rewrite')
        run('aarch64-linux-gnu-gcc', '-O2', '-w', '-static', '-ffixed-x18', '-DREFERENCE', src / 'guest.c', src / 'run.c',
            '-o', tmp / 'run', '-lpthread')
    start = [] if mac else ['qemu-aarch64']
    slot = run(*start, tmp / 'run').strip()
    print(run(tmp / 'rewrite', tmp / 'old', tmp / 'starts', tmp / 'new', '0xd53bd060' if mac else '0xd53bd040', slot).strip())
    files = [('old', 0), ('new', TRAMP)]
    if mac:   # as gamedec.c does it: only what the entry reaches
        print(run(tmp / 'apply', tmp / 'old', tmp / 'starts', tmp / 'app', funcs['guest'], slot).strip())
        files.append(('app', 4 << 20))
    threads = str(3 * (os.cpu_count() or 4)) if mac else '4'
    calls = [subprocess.Popen([*start, str(tmp / 'run'), str(tmp / f), str(at + funcs['guest']), threads, seconds],
                              stdout=subprocess.PIPE, text=True) for f, at in files]
    said = [p.communicate(timeout=120)[0].strip() for p in calls]
    for (f, _), text in zip(files, said):
        print({'old': 'as it comes: ', 'new': 'rewritten:   ', 'app': 'by gamedec:  '}[f] + text)
    if any(p.returncode or ' 0 wrong answers, 0 crashes' not in t for p, t in list(zip(calls, said))[1:]):
        sys.exit('the rewritten code is wrong')
    print('test_x18: ok')
