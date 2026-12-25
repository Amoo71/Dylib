"""Test data for the NCZ decoder (Sources/NCZ.swift), without game data: an artificial 'NCA' with encrypted
sections (AES-CTR as in NCAs: counter = first 8 bytes of the section counter + offset/16, big endian) and NCZ files made
from it in the format of nsz, as a zstd stream (two frames one after another) and in block mode (NCZBLOCK, with blocks
stored uncompressed). The Swift test unpacks them and compares them byte for byte with the original NCA.

Usage: make_ncz.py <folder>   (needs: cryptography, zstandard)
"""
import os, random, struct, sys

import zstandard
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
rnd = random.Random(1234)

HEADER = 0x4000
# Content from 0x4000: well compressible parts mixed with random data, odd length, > 2 × 4 MB (the decoder's buffer limits)
parts = []
while sum(map(len, parts)) < 9 * 1024 * 1024 + 4321:
    if rnd.random() < 0.5:
        parts.append(rnd.randbytes(rnd.randint(1000, 70000)))
    else:
        parts.append((b'NSPiOS NCZ test %d ' % rnd.randint(0, 9999)) * rnd.randint(100, 6000))
body_plain = b''.join(parts)[:9 * 1024 * 1024 + 4321]
total = HEADER + len(body_plain)

# Sections (absolute NCA offsets): encrypted (3, 4), unencrypted (1), gaps in between
sections = [
    (HEADER + 0x200, 0x2F0000, 3),
    (HEADER + 0x300000, 0x10, 1),
    (HEADER + 0x300200, 0x400000 + 0x30, 4),     # does not end on a block boundary
    (HEADER + 0x800000, total - (HEADER + 0x800000), 3),
]
keys = [os.urandom(16) for _ in sections]
counters = [os.urandom(8) + bytes(8) for _ in sections]


def ctr(key, counter, offset, data):
    aligned = offset & ~15
    skip = offset - aligned
    nonce = counter[:8] + struct.pack('>Q', aligned >> 4)
    enc = Cipher(algorithms.AES(key), modes.CTR(nonce)).encryptor()
    return enc.update(bytes(skip) + data)[skip:]


header = os.urandom(HEADER)
nca = bytearray(header + body_plain)
for (off, size, kind), key, counter in zip(sections, keys, counters):
    if kind in (3, 4):
        nca[off:off + size] = ctr(key, counter, off, bytes(nca[off:off + size]))
open(os.path.join(out, 'orig.nca'), 'wb').write(nca)

table = b'NCZSECTN' + struct.pack('<Q', len(sections))
for (off, size, kind), key, counter in zip(sections, keys, counters):
    table += struct.pack('<QQQQ', off, size, kind, 0) + key + counter

# Stream: two frames one after another (nsz with several threads can write something like that)
cut = len(body_plain) // 3
cctx = zstandard.ZstdCompressor(level=3)
stream = cctx.compress(body_plain[:cut]) + cctx.compress(body_plain[cut:])
open(os.path.join(out, 'stream.ncz'), 'wb').write(header + table + stream)

# Blocks: 64 KB; what does not get smaller is stored raw
exp = 16
bs = 1 << exp
blocks = [body_plain[i:i + bs] for i in range(0, len(body_plain), bs)]
stored, sizes = [], []
for b in blocks:
    c = cctx.compress(b)
    if len(c) >= len(b):
        c = b
    stored.append(c)
    sizes.append(len(c))
raw = sum(1 for b, c in zip(blocks, stored) if b is c)
block = b'NCZBLOCK' + struct.pack('<BBBBIQ', 2, 1, 0, exp, len(blocks), len(body_plain)) + struct.pack('<%dI' % len(sizes), *sizes)
open(os.path.join(out, 'block.ncz'), 'wb').write(header + table + block + b''.join(stored))
print('ncz test data: %d bytes NCA, %d blocks (%d raw)' % (len(nca), len(blocks), raw))
