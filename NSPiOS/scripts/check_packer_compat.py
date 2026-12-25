"""Looks in the bundled nxnative packer for process functions NSPiOS does not re-create on iOS.

NSPiOS replaces subprocesses, process pools, multiprocessing and os.exec* in the interpreter (py/nspios_engine/packer.py).
Anything beyond that (os.fork, os.system, posix_spawn, pty, asyncio subprocesses, shared_memory …) would only fail
on the iPhone in the middle of a build. A new nxnative state with such a place therefore stops the build here
(no release), with file and line; the replacement is then added to packer.py and the place is listed below.
Usage: check_packer_compat.py <py/packer>
"""
import re, sys
from pathlib import Path

PATTERNS = [
    r'\bos\.(fork|forkpty|posix_spawnp?|system|popen|spawn[lvpe]+)\s*\(',
    r'\bpty\.\w+\s*\(',
    r'\bsubprocess\.(getoutput|getstatusoutput)\s*\(',
    r'\bcreate_subprocess_(exec|shell)\s*\(',
    r'\bshared_memory\b',
    r'\bmultiprocessing\.connection\b',
]
# What NSPiOS intercepts: os.exec* (packer._Exec), cf.process (replacement module), ProcessPoolExecutor/multiprocessing.Pool (threads)
HANDLED = [r'\bos\.exec[lvpe]+\s*\(']
SKIP_PARTS = {'tests', 'fuzz'}

root = Path(sys.argv[1])
found = []
for path in sorted(root.rglob('*.py')):
    if SKIP_PARTS & set(path.relative_to(root).parts):
        continue
    for n, line in enumerate(path.read_text(encoding='utf-8', errors='replace').splitlines(), 1):
        code = line.split('#', 1)[0]
        for pat in PATTERNS:
            if re.search(pat, code) and not any(re.search(h, code) for h in HANDLED):
                found.append(f'{path.relative_to(root)}:{n}: {line.strip()[:140]}')
# zstd: NSPiOS ships backports.zstd itself (py/backports/zstd.py). Every function of it the packer uses
# must exist there, otherwise e.g. the shader cache only fails on the iPhone ("no attribute ZstdCompressor").
shim = Path(__file__).resolve().parent.parent / 'py' / 'backports' / 'zstd.py'
if shim.is_file():
    shim_src = shim.read_text(encoding='utf-8')
    have = set(re.findall(r'^(?:class|def)\s+(\w+)', shim_src, re.M)) | set(re.findall(r'^(\w+)\s*=', shim_src, re.M))
    have |= set(re.findall(r'^\s+(CONTINUE|FLUSH_BLOCK|FLUSH_FRAME)\s*=', shim_src, re.M))
    for path in sorted(root.rglob('*.py')):
        if SKIP_PARTS & set(path.relative_to(root).parts):
            continue
        for n, line in enumerate(path.read_text(encoding='utf-8', errors='replace').splitlines(), 1):
            code = line.split('#', 1)[0]
            for name in re.findall(r'\b(?:zstd|zstd_mod\(\))\.([A-Za-z_]\w*)(?:\.([A-Z_]+)\b)?', code):
                for part in filter(None, name):
                    if part not in have and part not in ('exe',):
                        found.append(f'{path.relative_to(root)}:{n}: zstd.{part} is missing in py/backports/zstd.py')
if found:
    print('check_packer_compat: process APIs NSPiOS does not emulate on iOS:\n  ' + '\n  '.join(found))
    sys.exit(1)
print('check_packer_compat: ok')
