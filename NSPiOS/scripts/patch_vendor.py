"""Adapts the third-party sources for NSPiOS (idempotent)."""
import pathlib, sys

root = pathlib.Path(__file__).resolve().parent.parent

def patch(path, old, new, marker):
    p = root / path
    text = p.read_text()
    if marker in text:
        return
    if old not in text:
        sys.exit(f'patch_vendor: place not found in {path}: {old[:60]!r}')
    p.write_text(text.replace(old, new))

# capstone: the library is in NSPiOSNative.framework instead of libcapstone.dylib
patch('py/capstone/__init__.py',
'''for _path in _path_list:
    if _path is None: continue
    _cs = _load_lib(_path)
    if _cs is not None: break
else:
    raise ImportError("ERROR: fail to load the dynamic library.")
''',
'''if os.getenv('NSPIOS_NATIVE_LIB'):  # NSPiOS: capstone is linked into NSPiOSNative.framework
    _cs = ctypes.CDLL(os.environ['NSPIOS_NATIVE_LIB'])
else:
    for _path in _path_list:
        if _path is None: continue
        _cs = _load_lib(_path)
        if _cs is not None: break
    else:
        raise ImportError("ERROR: fail to load the dynamic library.")
''', 'NSPIOS_NATIVE_LIB')

# SPIRV-Cross: CLI as a function; exit() would end the whole app → exception (caught in main)
main = root / 'Vendor/SPIRV-Cross/main.cpp'
text = main.read_text()
if 'nspios_spirv_cross_main' not in text:
    if 'int main(int argc, char *argv[])' not in text:
        sys.exit('patch_vendor: main() in SPIRV-Cross not found')
    text = '#include <stdexcept>\n' + text
    text = text.replace('exit(EXIT_FAILURE);', 'throw std::runtime_error("spirv-cross: invalid input or arguments");')
    text = text.replace('int main(int argc, char *argv[])', 'extern "C" int nspios_spirv_cross_main(int argc, char *argv[])')
    main.write_text(text)
# ns2ios-shell: the folder route reads the title ID in lower case (main.npdm), all profiles and the NSP route write it in upper case.
# On a case-sensitive file system (iOS) the packer otherwise does not find the profile.
if (root / 'py/packer/scripts/nxn_pack.py').is_file():
    patch('py/packer/scripts/nxn_pack.py',
          "    return '%016x' % struct.unpack_from('<Q', d, off + 0x10)[0]",
          "    return '%016X' % struct.unpack_from('<Q', d, off + 0x10)[0]   # NSPiOS: upper case, as the profile folders",
          'NSPiOS: upper case')

# ns2ios-shell, route without Apple's compiler (nometal_run.py): there is no side library <key>_bx; the typed entry
# (main0_u, integer G-buffers, e.g. Luigi's Mansion 3) is in the single <key>_b library. dmsh_build.py still writes
# entry_u_side into the reflection, and the shell then only looks for it in <key>_bx: every G-buffer shader fails (no textures).
# dmsh_mtlcache.py is not part of the translation chain (dmsh_chain.FILES): the chain version stays the same.
if (root / 'py/packer/dm/gfx/tools/dmsh_mtlcache.py').is_file():
    patch('py/packer/dm/gfx/tools/dmsh_mtlcache.py',
          'def _replace(src, dst, tries=40):\n',
          'def _nspios_one_library(path):\n'
          '    """NSPiOS: no side library on this route, the typed-output entry point is in the base library (see patch_vendor.py)."""\n'
          '    try:\n'
          '        with open(path, encoding="utf-8") as f: value = json.load(f)\n'
          '    except (OSError, ValueError): return\n'
          '    if isinstance(value, dict) and value.pop("entry_u_side", None) is not None:\n'
          '        with open(path, "w", encoding="utf-8") as f: json.dump(value, f, ensure_ascii=False, indent=1)\n'
          '\n\n'
          'def _replace(src, dst, tries=40):\n'
          '    if str(dst).endswith("_b.json") and os.environ.get("NSPIOS_ONE_LIBRARY") == "1": _nspios_one_library(src)\n',
          'NSPiOS: no side library')

# TT Games archives (LEGO CITY UNDERCOVER GAME0.DAT): files that are no shaders may share a name hash. The reader refused the
# whole archive then, and all its shaders were missing. As later upstream: only a shader whose own hash is shared is an error.
# ttdat.py is not part of the translation chain: finished shaders of all games stay valid.
TTDAT = 'py/packer/dm/gfx/tools/ttdat.py'
if (root / TTDAT).is_file() and 'ambiguous' not in (root / TTDAT).read_text():
    patch(TTDAT, '    hashes = {}\n    for i in range(count):\n',
          '    hashes, shared = {}, set()   # NSPiOS: shared file hashes\n    for i in range(count):\n', 'NSPiOS: shared file hashes')
    patch(TTDAT, "        if key in hashes: raise ValueError(f'{path}: duplicate CC4 file hash')\n",
          '        if key in hashes: shared.add(key)   # NSPiOS: no error yet\n', 'NSPiOS: no error yet')
    patch(TTDAT, "        if key not in hashes: raise ValueError(f'{path}/{full}: no matching CC4 file hash')\n",
          "        if key not in hashes: raise ValueError(f'{path}/{full}: no matching CC4 file hash')\n"
          "        if key in shared: raise ValueError(f'{path}/{full}: its CC4 file hash is shared by several files')   # NSPiOS: shared shader hash\n",
          'NSPiOS: shared shader hash')
# The kept shader split does not know ttdat.py: a game with such archives would get the old, incomplete split again. Only those get a new key.
if (root / 'py/packer/scripts/nxn_pack.py').is_file():
    patch('py/packer/scripts/nxn_pack.py',
          "    return h.hexdigest()[:16]\n\n\ndef split_cache_lookup(",
          "    if any(next(Path(romfs_source(dirs[v])).glob('GAME*.DAT'), None) for v in versions):   # NSPiOS: split key of TT Games\n"
          "        h.update(b'\\0ttdat.py\\0' + (GFX / 'ttdat.py').read_bytes())\n"
          "    return h.hexdigest()[:16]\n\n\ndef split_cache_lookup(",
          'NSPiOS: split key of TT Games')

print('patch_vendor: ok')
