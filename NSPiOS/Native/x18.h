#pragma once
#include <stdint.h>
#include <stddef.h>

typedef struct { uint32_t functions, sites, skipped; uint64_t used; char first_skipped[96]; } x18_stats;

// Takes register x18 out of the functions starts[0..n) (sorted offsets; each ends where the next begins, the last at end).
// img: the code, writable, offset 0 on a page boundary. tramp/tramp_at/tramp_size: room for the replacement blocks and its
// offset from img (may be negative). mrs: "mrs x0, <thread register>", slot: byte offset of a thread's own 8 bytes from there.
// pick: only functions with pick[i] != 0. A function with a use that cannot be replaced stays as it is (counted).
int x18_rewrite(uint8_t *img, uint64_t end, const uint64_t *starts, uint64_t n, const uint8_t *pick, uint8_t *tramp,
                int64_t tramp_at, size_t tramp_size, uint32_t mrs, uint32_t slot, x18_stats *st);
