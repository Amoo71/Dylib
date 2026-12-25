// rewrite <code in> <starts in: u64...> <code out> <mrs, hex> <slot>: the blocks in front of the code (TRAMP bytes)
#include "../../Native/x18.h"
#include <stdio.h>
#include <stdlib.h>
#define TRAMP 0x10000
static uint8_t *slurp(const char *p, size_t *n) {
    FILE *f = fopen(p, "rb"); fseek(f, 0, SEEK_END); *n = (size_t)ftell(f); rewind(f);
    uint8_t *b = malloc(*n + 1); if (fread(b, 1, *n, f) != *n) exit(2); fclose(f); return b;
}
int main(int c, char **v) {
    size_t n, m; x18_stats st; static uint8_t tramp[TRAMP];
    if (c != 6) return 2;
    uint8_t *img = slurp(v[1], &n); uint64_t *starts = (uint64_t *)slurp(v[2], &m);
    if (x18_rewrite(img, n, starts, m / 8, NULL, tramp, -TRAMP, TRAMP, (uint32_t)strtoul(v[4], 0, 16), (uint32_t)atoi(v[5]), &st)) return 1;
    printf("x18: %u functions, %u places changed, %u functions left (%s), %llu bytes of blocks\n", st.functions, st.sites, st.skipped,
           st.first_skipped, (unsigned long long)st.used);
    FILE *f = fopen(v[3], "wb"); fwrite(tramp, 1, TRAMP, f); fwrite(img, 1, n, f); fclose(f);
    return st.functions && !st.skipped ? 0 : 1;
}
