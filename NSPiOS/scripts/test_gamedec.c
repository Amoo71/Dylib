// Test of nspios_gamedec_blocks (Native/gamedec.c): many files decoded side by side, with zlib in place of a game's decoder.
// macOS on Apple silicon only (scripts/test_ue_split.py builds and runs it).
#include "../Native/gamedec.c"
#include <zlib.h>

static __thread int g_flaky;
// Like LZ5_decompress_safe(source, dest, stored size, unpacked size). Uses the lane's scratch memory, as Oodle does.
static int fake_decoder(const uint8_t *src, uint8_t *dst, int clen, int rlen) {
    if (src[0] == 0xEE) return *(volatile int *)(uintptr_t)(16 + clen);      // a crash inside the game's code
    if (src[0] == 0xDD && g_flaky++ % 2 == 0) return -1;                     // works when tried again
    uint8_t *work = g_malloc((size_t)rlen);
    memset(work, 0xA5, (size_t)rlen);
    uLongf n = (uLongf)rlen;
    if (uncompress(work, &n, src + 1, (uLong)clen - 1) != Z_OK) return -2;
    memcpy(dst, work, n);
    return (int)n;
}

#define FILES 64
#define BLOCKS 40
#define SIZE 65536
static int fd; static gd_t *G;
static uint8_t *want; static uint64_t table[FILES][BLOCKS][4];
static _Atomic int next_file, wrong;

static void *work(void *arg) {
    (void)arg;
    uint8_t *out = malloc(BLOCKS * SIZE); char err[256];
    for (;;) {
        int k = next_file++;
        if (k >= FILES * 8) break;
        int f = k % FILES;
        int64_t n = nspios_gamedec_blocks(G, fd, &table[f][0][0], BLOCKS, out, err, sizeof err);
        if (n != BLOCKS || memcmp(out, want + (size_t)f * BLOCKS * SIZE, BLOCKS * SIZE)) { wrong++; printf("file %d: %lld %s\n", f, (long long)n, err); }
    }
    free(out);
    return NULL;
}

int main(void) {
    pthread_once(&g_handlers_once, install_handlers);
    char name[] = "/tmp/lanesXXXXXX"; fd = mkstemp(name); unlink(name);
    want = malloc((size_t)FILES * BLOCKS * SIZE);
    uint8_t *z = malloc(SIZE * 2); uint64_t at = 0;
    for (int f = 0; f < FILES; f++) for (int b = 0; b < BLOCKS; b++) {
        uint8_t *w = want + ((size_t)f * BLOCKS + (size_t)b) * SIZE;
        for (int i = 0; i < SIZE; i++) w[i] = (uint8_t)((i >> 5) * (f + 3) + b * 7 + (i & 3));
        int stored = b % 7 == 3; uLongf n = SIZE * 2 - 1;
        z[0] = b % 11 == 5 ? 0xDD : 1; compress2(z + 1, &n, w, SIZE, 1);
        uint64_t len = stored ? SIZE : n + 1;
        pwrite(fd, stored ? w : z, len, (off_t)at);
        uint64_t t[4] = { at, len, SIZE, (uint64_t)stored }; memcpy(table[f][b], t, sizeof t);
        at += len;
    }
    G = calloc(1, sizeof *G);
    pthread_mutex_init(&G->lock, NULL); pthread_mutex_init(&G->lane_lock, NULL); pthread_cond_init(&G->lane_free, NULL);
    G->lanes = MAX_LANES; G->kind = 3; G->base = 0; G->f_dec = (uint64_t)(uintptr_t)fake_decoder; G->scratch_size = 16ull << 20;
    pthread_t t[12];
    for (int i = 0; i < 12; i++) pthread_create(&t[i], NULL, work, NULL);
    for (int i = 0; i < 12; i++) pthread_join(t[i], NULL);
    if (wrong) return 1;
    // a crash, a refused block and a file that ends early are reported, and the lane still works afterwards
    uint8_t *out = malloc(BLOCKS * SIZE); char err[256];
    uint8_t bad = 0xEE; pwrite(fd, &bad, 1, (off_t)at);
    uint64_t row[4]; memcpy(row, table[5][8], sizeof row);
    uint64_t crash[4] = { at, 1, SIZE, 0 }, end[4] = { at + 100, 50, SIZE, 0 };
    memcpy(table[5][8], crash, sizeof crash);
    if (nspios_gamedec_blocks(G, fd, &table[5][0][0], BLOCKS, out, err, sizeof err) != 8 || !strstr(err, "crashed")) { printf("crash: %s\n", err); return 1; }
    memcpy(table[5][8], end, sizeof end);
    if (nspios_gamedec_blocks(G, fd, &table[5][0][0], BLOCKS, out, err, sizeof err) != 8 || !strstr(err, "read error")) { printf("end: %s\n", err); return 1; }
    memcpy(table[5][8], row, sizeof row);
    next_file = FILES * 7; work(NULL);
    if (wrong) return 1;
    printf("decoder lanes: ok\n");
    return 0;
}
