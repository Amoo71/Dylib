// Does an unpacked Unreal package hold anything the shader search has to look at?
//
// ue_inline_shaders (dm/gfx/tools/shader_split.py) runs several regular expressions over every byte of every package.
// In Python that is slow and only one thread at a time may do it. Nearly all packages (textures, sounds, meshes, maps)
// hold no shader, so this answers first, in one pass and without Python's lock. It says yes wherever one of those
// searches could start: the Python code then does its work on that package as before, and no shader can be missed.
#include <stdint.h>
#include <string.h>
#include <zlib.h>

static uint32_t rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint64_t rd64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }

// Does the zlib stream begin with LSLG once unpacked?
static int inflates_to_lslg(z_stream *z, int *ready, const uint8_t *p, uint64_t n) {
    uint8_t head[4];
    if (!*ready) {
        memset(z, 0, sizeof *z);
        if (inflateInit(z) != Z_OK) return 1;   // cannot tell: let Python look
        *ready = 1;
    } else if (inflateReset(z) != Z_OK) return 1;
    z->next_in = (Bytef *)p; z->avail_in = n > 0x7fffffff ? 0x7fffffff : (uInt)n;
    z->next_out = head; z->avail_out = 4;
    while (z->avail_out) if (inflate(z, Z_NO_FLUSH) != Z_OK) break;
    return z->avail_out == 0 && !memcmp(head, "LSLG", 4);
}

__attribute__((visibility("default"))) int nspios_ue_scan(const uint8_t *d, uint64_t len) {
    static const uint8_t glslc[4] = { 0x91, 0x68, 0x86, 0x19 };
    z_stream z; int ready = 0, hit = 0;
    if (len < 4) return 0;
    if (!memcmp(d, glslc, 4)) return 1;
    for (uint64_t i = 4; !hit && i + 1 < len; i++) {
        uint8_t a = d[i], b = d[i + 1];
        if (a == 0x78) {                       // a zlib stream with its length in front
            if (b != 0x01 && b != 0x5e && b != 0x9c && b != 0xda) continue;
            uint64_t n = rd32(d + i - 4);
            if (n >= 2 && n <= len - i) hit = inflates_to_lslg(&z, &ready, d + i, n);
        } else if (a == 'L') {                 // a stored record, or an LZ4 block that starts with one
            hit = b == 'S' && i + 4 <= len && !memcmp(d + i, "LSLG", 4);
        } else if (a == 0x8c && i >= 12) {     // an Oodle stream
            if (b != 0x06 && b != 0x0a && b != 0x0b && b != 0x0c) continue;
            uint64_t count = rd32(d + i - 8), n = rd32(d + i - 4), raw = rd64(d + i - 12);
            if (count >= 1 && count <= 1u << 20 && i - 8 >= 20 * count + 4)   // the table of a shader map
                hit = rd32(d + i - 12 - 20 * count) == count;
            if (n >= 8 && n < raw && raw <= 1u << 26 && n <= len - i) hit = 1;   // a frame {raw size, stored size}
        }
    }
    if (ready) inflateEnd(&z);
    return hit;
}
