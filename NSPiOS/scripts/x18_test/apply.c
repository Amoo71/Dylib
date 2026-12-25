// apply <code in> <starts in> <code out> <entry> <slot>: as rewrite.c, but the way gamedec.c does it for a game's main (macOS)
#include "../../Native/gamedec.c"
static uint8_t *slurp(const char *p, size_t *n) {
    FILE *f = fopen(p, "rb"); fseek(f, 0, SEEK_END); *n = (size_t)ftell(f); rewind(f);
    uint8_t *b = calloc(1, *n + 64); if (fread(b, 1, *n, f) != *n) exit(2); fclose(f); return b;
}
int main(int c, char **v) {
    size_t n, k; char say[256];
    if (c != 6) return 2;
    nso_t m; memset(&m, 0, sizeof m); m.img = slurp(v[1], &n); m.size = m.text_end = n;
    ftab_t t; t.starts = (uint64_t *)slurp(v[2], &k); t.n = k / 8;
    gd_t *g = calloc(1, sizeof *g); g->kind = 1; g->f_dec = strtoull(v[4], 0, 0);
    uint8_t *blocks = calloc(1, X18_ROOM);
    int rc = x18_apply(g, &m, &t, blocks, say, sizeof say);
    printf("gamedec: %s\n", say);
    if (rc || g_x18_slot != (uint32_t)atoi(v[5])) { printf("rc %d, slot %u\n", rc, g_x18_slot); return 1; }
    FILE *f = fopen(v[3], "wb"); fwrite(blocks, 1, X18_ROOM, f); fwrite(m.img, 1, n, f); fclose(f);
    return 0;
}
