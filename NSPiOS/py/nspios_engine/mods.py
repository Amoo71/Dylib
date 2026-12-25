"""Mods for the nxnative route: code patches (IPS, IPS32, pchtxt) into the NSO modules and RomFS layers, before packing.

On the iPhone the game's code pages are signed: patches that change code (60 fps mods, fixes) therefore have to go
into the modules before the packer rewrites them. Atmosphère convention: a patch applies to the module whose build ID
(module ID) begins with the file name or `@nsobid-`; IPS offsets count from the beginning of the NSO file with its
0x100-byte header, and so do pchtxt offsets plus `@flag offset_shift` (default 0).
"""
import os, shutil, struct

NSO_HEADER = 0x100


# ---- NSO ----

def _lz4_decompress(data, size):
    from lz4 import block
    return block.decompress(data, uncompressed_size=size)


def read_nso(blob):
    """→ (header bytes, build ID hex, memory image, segments [(mem_off, size)], bss)"""
    if blob[:4] != b'NSO0':
        raise ValueError('not an NSO')
    flags = struct.unpack_from('<I', blob, 0xC)[0]
    segs = []
    for i, at in enumerate((0x10, 0x20, 0x30)):
        file_off, mem_off, size = struct.unpack_from('<III', blob, at)
        csize = struct.unpack_from('<I', blob, 0x60 + 4 * i)[0]
        raw = blob[file_off:file_off + (csize if flags >> i & 1 else size)]
        data = _lz4_decompress(raw, size) if flags >> i & 1 else raw
        if len(data) != size:
            raise ValueError('segment %d: %d bytes, header says %d' % (i, len(data), size))
        segs.append((mem_off, size, data))
    build_id = blob[0x40:0x60].hex().upper()
    end = max(m + s for m, s, _ in segs)
    image = bytearray(end)
    for m, s, d in segs:
        image[m:m + s] = d
    return bytearray(blob[:NSO_HEADER]), build_id, image, [(m, s) for m, s, _ in segs]


def _grow(image, segs, patches):
    """Patches behind the end of text or ro (code caves of mods, constants of 60 fps configs): on the console the rest of
    a segment's last page is there too, zero and unused. The segment gets that much longer; → new [(mem_off, size)]"""
    segs = list(segs)
    for i in (0, 1):
        m, s = segs[i]
        ends = [off - NSO_HEADER + len(data) for off, data in patches
                if off - NSO_HEADER + len(data) > m + s and m + s <= off - NSO_HEADER and off - NSO_HEADER + len(data) <= segs[i + 1][0]]
        if ends:
            end = min((max(ends) + 15) & ~15, segs[i + 1][0])
            segs[i] = (m, end - m)
    return segs


def write_nso(header, image, segs):
    """Uncompressed NSO: segments one after another behind the header, checksum flags off."""
    header = bytearray(header)
    struct.pack_into('<I', header, 0xC, 0)            # not compressed, no segment hash check
    out = bytearray(header)
    for i, (m, s) in enumerate(segs):
        file_off = len(out)
        struct.pack_into('<III', out, 0x10 + 0x10 * i, file_off, m, s)
        struct.pack_into('<I', out, 0x60 + 4 * i, s)
        out += image[m:m + s]
    return bytes(out)


# ---- Patches ----

def parse_ips(data):
    """IPS / IPS32 → [(offset, bytes)] (offsets as in the file: from the beginning of the NSO file with its header)."""
    if data[:5] == b'IPS32':
        pos, width, eof = 5, 4, b'EEOF'
    elif data[:5] == b'PATCH':
        pos, width, eof = 5, 3, b'EOF'
    else:
        raise ValueError('not an IPS patch')
    out = []
    while pos + width <= len(data):
        if data[pos:pos + width] == eof:
            break
        off = int.from_bytes(data[pos:pos + width], 'big'); pos += width
        size = int.from_bytes(data[pos:pos + 2], 'big'); pos += 2
        if size == 0:   # RLE
            count = int.from_bytes(data[pos:pos + 2], 'big'); value = data[pos + 2:pos + 3]; pos += 3
            out.append((off, value * count))
        else:
            out.append((off, bytes(data[pos:pos + size]))); pos += size
    return out


def parse_pchtxt(text):
    """pchtxt (IPSwitch) → [(build_id_prefix, [(offset, bytes)])]. Only enabled blocks (@enabled) count."""
    result, current, patches = [], None, []
    shift, enabled, stopped = 0, True, False

    def flush():
        if current and patches:
            result.append((current, list(patches)))

    for raw in text.splitlines():
        line = raw.split('//')[0].strip()
        if not line or stopped:
            continue
        low = line.lower()
        if low.startswith('@nsobid-'):
            flush(); patches = []
            current = line.split('-', 1)[1].strip().upper()
            enabled = True
        elif low.startswith('@flag'):
            parts = line.split()
            if len(parts) >= 3 and parts[1].lower() == 'offset_shift':
                shift = int(parts[2], 0)
        elif low.startswith('@enabled'):
            enabled = True
        elif low.startswith('@disabled'):
            enabled = False
        elif low.startswith('@stop'):
            stopped = True
        elif low.startswith('@') or line.startswith('['):
            continue
        elif enabled:
            parts = line.split(None, 1)
            if len(parts) != 2:
                continue
            try:
                off = int(parts[0], 16)
            except ValueError:
                continue
            value = parts[1].strip()
            if value.startswith('"'):
                data = value.strip('"').encode('utf-8').decode('unicode_escape').encode('latin-1') + b'\0'
            else:
                try:
                    data = bytes.fromhex(value.replace(' ', ''))
                except ValueError:
                    continue
            patches.append((off + shift, data))
    flush()
    return result


def collect_patches(paths):
    """→ {build ID prefix: [(offset from the beginning of the file, bytes)]}"""
    by_id = {}
    for path in paths:
        name = os.path.basename(path)
        with open(path, 'rb') as f:
            data = f.read()
        if name.lower().endswith('.ips'):
            prefix = os.path.splitext(name)[0].upper()
            by_id.setdefault(prefix, []).extend(parse_ips(data))
        elif name.lower().endswith('.pchtxt'):
            for prefix, patches in parse_pchtxt(data.decode('utf-8', 'replace')):
                by_id.setdefault(prefix, []).extend(patches)
    return by_id


def patch_exefs(src, out, paths):
    """Copies ExeFS to out and applies matching patches. → (modules, applied patches)."""
    if os.path.isdir(out):
        shutil.rmtree(out)
    os.makedirs(out)
    by_id = collect_patches(paths)
    touched, applied = [], 0
    for name in sorted(os.listdir(src)):
        path = os.path.join(src, name)
        target = os.path.join(out, name)
        with open(path, 'rb') as f:
            blob = f.read()
        if blob[:4] != b'NSO0':
            shutil.copy2(path, target)
            continue
        header, build_id, image, segs = read_nso(blob)
        wanted = [p for prefix, ps in by_id.items() if prefix.rstrip('0') and build_id.startswith(prefix.rstrip('0')) for p in ps]
        if not wanted:
            shutil.copy2(path, target)
            continue
        count = 0
        segs = _grow(image, segs, wanted)
        for off, data in wanted:
            mem = off - NSO_HEADER
            if mem < 0 or mem + len(data) > len(image):
                continue
            image[mem:mem + len(data)] = data
            count += 1
        with open(target, 'wb') as f:
            f.write(write_nso(header, image, segs))
        touched.append('%s (%s…, %d)' % (name, build_id[:16], count))
        applied += count
    return touched, applied


# ---- RomFS ----

def _link(src, dst):
    if os.path.lexists(dst):
        os.remove(dst)
    try:
        os.link(src, dst)
    except OSError:
        shutil.copy2(src, dst)


def layer_romfs(src, out, layers):
    """Hard-link tree of src with the mod layers on top (later ones win). → overlaid files."""
    if os.path.isdir(out):
        shutil.rmtree(out)
    for base, _dirs, files in os.walk(src, followlinks=True):
        rel = os.path.relpath(base, src)
        os.makedirs(os.path.join(out, rel), exist_ok=True)
        for name in files:
            _link(os.path.join(base, name), os.path.join(out, rel, name))
    replaced = 0
    for layer in layers:
        for base, _dirs, files in os.walk(layer, followlinks=True):
            rel = os.path.relpath(base, layer)
            os.makedirs(os.path.join(out, rel), exist_ok=True)
            for name in files:
                _link(os.path.join(base, name), os.path.join(out, rel, name))
                replaced += 1
    return replaced


def prepare(args):
    """args: exefs, exefs_out, patches[], romfs, romfs_out, layers[] → {exefs?, romfs?, report}"""
    result, report = {}, []
    if args.get('patches'):
        touched, applied = patch_exefs(args['exefs'], args['exefs_out'], args['patches'])
        result['exefs'] = args['exefs_out']
        report.append('code patches: %d applied in %s' % (applied, ', '.join(touched) or 'no module (build IDs do not match this version)'))
    if args.get('layers'):
        replaced = layer_romfs(args['romfs'], args['romfs_out'], args['layers'])
        result['romfs'] = args['romfs_out']
        report.append('romfs mods: %d files' % replaced)
    result['report'] = '; '.join(report)
    return result
