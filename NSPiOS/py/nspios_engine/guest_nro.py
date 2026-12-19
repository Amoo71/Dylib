"""Guest.framework mit NRO-Modulen (nn::ro, zur Laufzeit geladen – z. B. Outlasts PhysX-Module).

Upstreams guest_dylib.py (dm/tools) schreibt nur die festen Module (main, subsdk*, sdk). Der Lader der Shell
(loader.c "NRO modules", nro_pieces) sucht NROs aber im Spielbild in denselben gepackten Abschnitten, die gen_embed.py
für eingebettete Spiele schreibt:
  __TEXT,__dm_nro_x0 / __DM_NRO_W,__img / __TEXT,__dm_nro_x1   die Stücke aller NROs hintereinander, je 16K ausgerichtet
  __DATA,__dm_nro_tab                                         je NRO 32 Byte Name, dann (Offset, Länge) von x0, W, x1 (u64)
Dieses Modul baut die Bibliothek wie guest_dylib.build und hängt diese Abschnitte an. Ohne NRO-Zeilen in nro.tsv ist
die Ausgabe bis auf das Byte die von guest_dylib.build.
"""
import hashlib, os, struct

PG = 0x4000
MIN_IOS = 26 << 16


def r16(x): return (x + PG - 1) & ~(PG - 1)


def s16(s):
    b = s.encode(); assert len(b) <= 16, s; return b.ljust(16, b'\0')


def segment(name, addr, size, fileoff, filesize, prot, sects):
    b = struct.pack('<II16sQQQQiiII', 0x19, 72 + 80 * len(sects), s16(name), addr, size, fileoff, filesize, prot, prot, len(sects), 0)
    for sn, a, sz, flags in sects:
        b += struct.pack('<16s16sQQIIIIIIII', s16(sn), s16(name), a, sz, a, 14, 0, 0, flags, 0, 0, 0)
    return b


def dylib_cmd(cmd, name):
    name += b'\0' * (8 - len(name) % 8)
    return struct.pack('<IIIIII', cmd, 24 + len(name), 24, 2, 0x10000, 0x10000) + name


def adhoc_sig(data, text_size, ident=b'Guest'):
    ident = ident + b'\0'
    n = (len(data) + 4095) // 4096; hdr = struct.calcsize('>IIIIIIIIIBBBBIIIIQQQQ')
    cd = struct.pack('>IIIIIIIIIBBBBIIIIQQQQ', 0xfade0c02, hdr + len(ident) + 32 * n, 0x20400, 0x20002, hdr + len(ident), hdr, 0, n, len(data), 32, 2, 0, 12, 0, 0, 0, 0, 0, 0, text_size, 0)
    cd += ident + b''.join(hashlib.sha256(data[i:i + 4096]).digest() for i in range(0, len(data), 4096))
    return struct.pack('>IIIII', 0xfade0cc0, 20 + len(cd), 1, 0, 20) + cd


def nro_names(out):
    """Die NRO-Module aus <out>/nro.tsv (ohne 'refused'-Zeilen der Online-SDKs), in Tabellenreihenfolge."""
    tab = os.path.join(out, 'nro.tsv')
    if not os.path.isfile(tab): return []
    with open(tab, encoding='utf-8', errors='replace') as f:
        return [l.split('\t')[0] for l in f if l.strip() and not l.startswith('#') and not l.startswith('refused\t')]


def pieces(out, n):
    """Die Stücke (x0, W, x1) eines umgeschriebenen Moduls als Bytes, jedes auf 16K aufgefüllt."""
    hdr = dict(l[2:].split() for l in open(os.path.join(out, n + '.fixups.tsv')) if l.startswith('# '))
    te, po = int(hdr['TEXT_END'], 16), int(hdr['PATCH_OFF'], 16)
    img = open(os.path.join(out, n + '.patched.bin'), 'rb').read(); sz = len(img); a, end = r16(te), r16(sz)
    cut = lambda lo, hi: img[lo:min(hi, sz)].ljust(hi - lo, b'\0')
    if po < 0:
        fil = int(hdr['FILE_IMAGE_LEN'], 16)
        if int(hdr.get('BACK_LEN', '0'), 16): raise ValueError('%s: a back patch area, which the packed NRO sections do not hold' % n)
        assert a <= fil <= sz, (n, hex(a), hex(fil), hex(sz))
        return cut(0, a), cut(a, fil), cut(fil, end)
    assert po % PG == 0 and a <= po <= end, (n, hex(te), hex(po), hex(sz))
    return cut(0, a), cut(a, po), cut(po, end)


def build(out, names, fwn='Guest'):
    text, wsegs = [], []
    for n in names:
        x0, w, x1 = pieces(out, n)
        text += [('__dm%sx0' % n, x0), ('__dm%sx1' % n, x1)]
        wsegs.append(('__DM%sW' % n, w))
    nros = nro_names(out); tab = b''
    if nros:
        parts = [pieces(out, n) for n in nros]
        at = [0, 0, 0]
        rows = []
        for n, p in zip(nros, parts):
            nb = n.encode(); assert len(nb) < 32, n
            row = nb.ljust(32, b'\0')
            for i in range(3):
                row += struct.pack('<QQ', at[i], len(p[i])); at[i] += len(p[i])
            rows.append(row)
        text += [('__dm_nro_x0', b''.join(p[0] for p in parts)), ('__dm_nro_x1', b''.join(p[2] for p in parts))]
        wsegs.append(('__DM_NRO_W', b''.join(p[1] for p in parts)))
        tab = b''.join(rows)
    off = PG; tsects = []; body = b''
    for sn, b in text:
        tsects.append((sn, off, len(b), 0x80000400)); body += b; off += len(b)
    cmds = [segment('__TEXT', 0, off, 0, off, 5, tsects)]; tsz = off
    for sn, b in wsegs:
        cmds.append(segment(sn, off, len(b), off, len(b), 3, [('__img', off, len(b), 0)])); body += b; off += len(b)
    if tab:
        b = tab.ljust(r16(len(tab)), b'\0')
        cmds.append(segment('__DATA', off, len(b), off, len(b), 3, [('__dm_nro_tab', off, len(tab), 0)])); body += b; off += len(b)
    strtab = b'\0' * 8
    cs_off = (off + len(strtab) + 15) & ~15; cs_size = (((cs_off // 4096 + 1) * 52 + 4095) & ~4095) + 0x40000
    uuid = hashlib.sha256(body).digest()[:16]
    cmds += [segment('__LINKEDIT', off, r16(cs_off + cs_size - off), off, cs_off + cs_size - off, 1, []),
             dylib_cmd(0xd, ('@rpath/%s.framework/%s' % (fwn, fwn)).encode()),
             struct.pack('<II10I', 0x80000022, 48, *([0] * 10)),
             struct.pack('<IIIIII', 0x2, 24, off, 0, off, len(strtab)),
             struct.pack('<II18I', 0xb, 80, *([0] * 18)),
             struct.pack('<II16s', 0x1b, 24, uuid),
             struct.pack('<IIIIII', 0x32, 24, 2, MIN_IOS, MIN_IOS, 0),
             dylib_cmd(0xc, b'/usr/lib/libSystem.B.dylib'),
             struct.pack('<IIII', 0x1d, 16, cs_off, cs_size)]
    lc = b''.join(cmds); assert 32 + len(lc) <= PG
    mh = struct.pack('<IiiIIIII', 0xfeedfacf, 0x0100000c, 0, 6, len(cmds), len(lc), 0x00100085, 0)
    data = ((mh + lc).ljust(PG, b'\0') + body + strtab).ljust(cs_off, b'\0')
    return (data + adhoc_sig(data, tsz, fwn.encode())).ljust(cs_off + cs_size, b'\0')
