"""Game list for NSPiOS from the nxnative profiles (dm/games/<ID>/game.tsv): ID, name, graphics route, status,
version the profile was made for (decimal, 0 = base game) and its display name (e.g. 1.4.0).

Status: ok | mac_only (shaders only with the game's decoder on a Mac) | multi_program (launcher with several
programs, cannot be packed) | gl (OpenGL route, not in NSPiOS yet).
"""
import pathlib, sys

sources = [pathlib.Path(sys.argv[1]), *(pathlib.Path(p) for p in sys.argv[3:])]
out = pathlib.Path(sys.argv[2])

def rows(path):
    d = {}
    for line in path.read_text(encoding='utf-8', errors='replace').splitlines():
        if not line or line.startswith('#') or '\t' not in line:
            continue
        k, v = line.split('\t', 1)
        d.setdefault(k.strip(), v.strip())
    return d

def data_rows(path):
    if not path.is_file():
        return None
    return sum(1 for l in path.read_text(encoding='utf-8', errors='replace').splitlines() if l.strip() and not l.startswith('#'))

def builds(path):
    out = {}
    for line in path.read_text(encoding='utf-8', errors='replace').splitlines():
        f = line.split('\t')
        if len(f) >= 3 and f[0].strip() == 'build':
            out.setdefault(f[1].strip(), f[2].strip())
    return out

def version_number(v):
    v = (v or '').strip().lstrip('vV')
    return int(v) if v.isdigit() else 0

directories = {}
for src in sources:
    for d in sorted(p for p in src.iterdir() if (p / 'game.tsv').is_file()):
        directories.setdefault(d.name.upper(), d)

lines = ['# tid\tname\troute\tstatus\tversion\tversion_name\tshader_versions\tmain_builds']
for tid, d in sorted(directories.items()):
    r = rows(d / 'game.tsv')
    if (d / 'vk_capture.tsv').is_file():
        route = 'vulkan-capture'
    elif (d / 'gl_capture.tsv').is_file():
        route = 'gl'
    else:
        n = data_rows(d / 'shader_map.tsv')
        route = 'vulkan' if n is not None and n <= 1 else 'nvn'
    status = 'ok'
    if r.get('needs_mac_shaders', '').strip().lower() not in ('', '0', 'off', 'no', 'false'):
        status = 'mac_only'
    elif len(r.get('programs', '').split()) > 1:
        status = 'multi_program'
    elif route == 'gl':
        status = 'gl'
    name = r.get('name', d.name).replace('\t', ' ')
    pkg = (r.get('package', '').split() or [''])[0]
    ver = version_number(pkg)
    shown = builds(d / 'game.tsv').get(pkg, '') if ver else ''
    if shown.lstrip('vV').isdigit(): shown = ''
    # Versions the shader tables come from: all must be there when packing (Wonder: v0 + v327680)
    shader_versions = ' '.join(str(version_number(v)) for v in r.get('shader_versions', '').split()) or str(ver)
    # Build IDs of main from all build lines: NSPiOS recognises the same version under another title ID (other region) by them
    mains = []
    for line in (d / 'game.tsv').read_text(encoding='utf-8', errors='replace').splitlines():
        f = line.split('\t')
        if f and f[0].strip() == 'build':
            mains += [x.split('=', 1)[1].strip().lower() for x in f[3:] if x.startswith('main=') and x.split('=', 1)[1].strip()]
    lines.append(f'{tid}\t{name}\t{route}\t{status}\t{ver}\t{shown}\t{shader_versions}\t{" ".join(dict.fromkeys(mains))}')
out.write_text('\n'.join(lines) + '\n', encoding='utf-8')
print(f'profile index: {len(lines) - 1} games')
