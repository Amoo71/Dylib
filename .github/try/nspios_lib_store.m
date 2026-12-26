// NSPiOS: compiled shader libraries, kept in a file of our own.
// The system's Metal cache stores compiled sources (com.apple.metal/<n>/libraries.data) up to 1024 MB; once it is full, nothing new goes in, and every later shader is compiled again
// at each start (measured with a generated set of 1.5 GB). A package made on the phone holds its shaders as source, and one Unreal game brings 20,000 of them, about 2 GB compiled.
// So the compiled library is written to Library/Application Support/nspios-metal/lib.data once, found again by the SHA-256 of its source, and handed to Metal as a slice of the mapped file.
// A failure anywhere falls back to newLibraryWithSource. DM_LIB_STORE=0 switches the store off.
#import <CommonCrypto/CommonDigest.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <errno.h>
#include <fcntl.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

enum { WIN_SHIFT = 26, NWIN = 256 };   // the data file grows in windows of 64 MB, each mapped as a whole; a library never crosses a window's end
#define WIN ((uint64_t)1 << WIN_SHIFT)
typedef struct { uint8_t key[32]; uint64_t off, size, sum, magic; } rec_t;   // one record of lib.idx, 64 bytes
#define REC_MAGIC 0x31534c4e50534eull
_Static_assert(sizeof(rec_t) == 64, "the index file's record");

static os_unfair_lock g_lk = OS_UNFAIR_LOCK_INIT;
static rec_t *g_rec; static uint32_t g_n, g_cap;      // every library stored, in the index file's order
static uint32_t *g_tab, g_tabn;                       // open addressing over g_rec: index + 1, 0 = empty
static uint64_t g_end, g_len;                         // end of the last library; length of the data file
static int g_fd = -1, g_fi = -1, g_state;             // g_state: 0 not opened, 1 ready, 2 off
static const uint8_t *g_win[NWIN];
static dispatch_data_t g_wd[NWIN];
static _Atomic uint64_t g_hit, g_made, g_kept, g_nobytes, g_bad, g_full;

static void say(NSString *s) { fprintf(stderr, "[dm] NSPiOS: shader store: %s\n", s.UTF8String); }
static uint64_t sum64(const uint8_t *p, size_t n) {
    uint64_t h = 0xcbf29ce484222325ull ^ n, w;
    for (; n >= 8; p += 8, n -= 8) { memcpy(&w, p, 8); h = (h ^ w) * 0x100000001b3ull; h ^= h >> 29; }
    for (; n; p++, n--) h = (h ^ *p) * 0x100000001b3ull;
    return h;
}
static uint32_t slot_of(const uint8_t key[32]) {   // the key's slot, or the empty one it would go to
    uint32_t h; memcpy(&h, key, 4);
    for (uint32_t i = h & (g_tabn - 1);; i = (i + 1) & (g_tabn - 1)) if (!g_tab[i] || !memcmp(g_rec[g_tab[i] - 1].key, key, 32)) return i;
}
static int add_rec(const rec_t *r) {   // a later record of the same key replaces the earlier one
    if (g_n == g_cap) {
        uint32_t c = g_cap ? g_cap * 2 : 4096; rec_t *p = realloc(g_rec, c * sizeof *p); if (!p) return 0;
        g_rec = p; g_cap = c;
    }
    if (!g_tab || (g_n + 1) * 2 > g_tabn) {
        uint32_t tn = g_tabn ? g_tabn * 2 : 16384, *t = calloc(tn, sizeof *t); if (!t) return 0;
        free(g_tab); g_tab = t; g_tabn = tn;
        for (uint32_t i = 0; i < g_n; i++) g_tab[slot_of(g_rec[i].key)] = i + 1;
    }
    g_rec[g_n++] = *r; g_tab[slot_of(r->key)] = g_n;
    return 1;
}
static NSString *store_dir(void) { return [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"nspios-metal"]; }
static int ready(void) {   // caller holds g_lk
    if (g_state) return g_state == 1;
    g_state = 2;
    const char *e = getenv("DM_LIB_STORE"); if (e && !strcmp(e, "0")) { say(@"off (DM_LIB_STORE=0)"); return 0; }
    NSString *dir = store_dir();
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSURL fileURLWithPath:dir isDirectory:YES] setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    g_fd = open([dir stringByAppendingPathComponent:@"lib.data"].fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    g_fi = open([dir stringByAppendingPathComponent:@"lib.idx"].fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    struct stat d, x;
    if (g_fd < 0 || g_fi < 0 || fstat(g_fd, &d) || fstat(g_fi, &x)) { say([NSString stringWithFormat:@"cannot be opened: %s", strerror(errno)]); return 0; }
    g_len = (uint64_t)d.st_size;
    size_t n = (size_t)x.st_size / sizeof(rec_t); rec_t *all = n ? malloc(n * sizeof *all) : NULL;
    if (n && (!all || pread(g_fi, all, n * sizeof *all, 0) != (ssize_t)(n * sizeof *all))) { free(all); say(@"its index cannot be read"); return 0; }
    for (size_t i = 0; i < n; i++) {
        const rec_t *r = &all[i];
        if (r->magic != REC_MAGIC || !r->size || r->size > WIN || r->off > g_len || r->size > g_len - r->off || (r->off & (WIN - 1)) + r->size > WIN) continue;
        if (!add_rec(r)) { free(all); return 0; }
        if (r->off + r->size > g_end) g_end = r->off + r->size;
    }
    free(all);
    if ((size_t)x.st_size != n * sizeof(rec_t)) (void)ftruncate(g_fi, (off_t)(n * sizeof(rec_t)));   // a record cut off when the app was ended
    g_state = 1;
    say([NSString stringWithFormat:@"%u compiled libraries, %.0f MB", g_n, g_end / 1048576.0]);
    return 1;
}
static void key_of(NSString *src, MTLCompileOptions *o, uint8_t key[32]) {
    CC_SHA256_CTX c; CC_SHA256_Init(&c);
    char opt[64]; int inv = o ? o.preserveInvariance : 0, mm = -1; if (@available(iOS 18.0, macOS 15.0, *)) mm = o ? (int)o.mathMode : -1;
    int n = snprintf(opt, sizeof opt, "v1 options %d %d %d\n", o != nil, inv, mm); CC_SHA256_Update(&c, opt, (CC_LONG)n);
    const char *s = src.UTF8String; CC_SHA256_Update(&c, s, (CC_LONG)strlen(s));
    CC_SHA256_Final(key, &c);
}
static dispatch_data_t slice(const rec_t *r) {   // the stored library's bytes; NULL when they cannot be read or are not what was written
    uint32_t w = (uint32_t)(r->off >> WIN_SHIFT); size_t in = (size_t)(r->off & (WIN - 1)); if (w >= NWIN) return nil;
    os_unfair_lock_lock(&g_lk);
    if (!g_win[w] && ((uint64_t)w + 1) << WIN_SHIFT <= g_len) {
        void *p = mmap(NULL, (size_t)WIN, PROT_READ, MAP_SHARED, g_fd, (off_t)((uint64_t)w << WIN_SHIFT));
        if (p != MAP_FAILED) { g_wd[w] = dispatch_data_create(p, (size_t)WIN, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{}); g_win[w] = p; }   // stays mapped
    }
    const uint8_t *b = g_win[w]; dispatch_data_t wd = g_wd[w];
    os_unfair_lock_unlock(&g_lk);
    if (b && wd) return !memcmp(b + in, "MTLB", 4) && sum64(b + in, (size_t)r->size) == r->sum ? dispatch_data_create_subrange(wd, in, (size_t)r->size) : nil;
    uint8_t *m = malloc((size_t)r->size); if (!m) return nil;   // no room to map the window
    if (pread(g_fd, m, (size_t)r->size, (off_t)r->off) != (ssize_t)r->size || memcmp(m, "MTLB", 4) || sum64(m, (size_t)r->size) != r->sum) { free(m); return nil; }
    return dispatch_data_create(m, (size_t)r->size, NULL, DISPATCH_DATA_DESTRUCTOR_FREE);
}
// The compiled library as bytes (MTLB). Metal has no public call for it, so each way is tried only if this system's class has it with the expected types
static NSData *nspios_lib_bytes(id<MTLLibrary> l) {
    Class c = object_getClass(l);
    for (NSString *n in @[@"libraryDataContents", @"libraryData", @"serializedData", @"data"]) {
        Method m = class_getInstanceMethod(c, NSSelectorFromString(n)); char t[8] = ""; if (!m) continue;
        method_getReturnType(m, t, sizeof t); if (t[0] != '@') continue;
        id d = ((id (*)(id, SEL))objc_msgSend)(l, NSSelectorFromString(n));
        if ([d isKindOfClass:NSData.class] && [d length] > 32 && !memcmp([d bytes], "MTLB", 4)) return d;
    }
    SEL se = NSSelectorFromString(@"serializeToURL:error:"); Method m = class_getInstanceMethod(c, se); char t[8] = "";
    if (m) method_getReturnType(m, t, sizeof t);
    if (t[0] == 'B' || t[0] == 'c') {
        static _Atomic unsigned n;
        NSURL *u = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"nspios-%d-%u.metallib", getpid(), atomic_fetch_add(&n, 1)]]];
        NSError *e = nil; NSData *d = ((BOOL (*)(id, SEL, NSURL *, NSError **))objc_msgSend)(l, se, u, &e) ? [NSData dataWithContentsOfURL:u] : nil;
        [NSFileManager.defaultManager removeItemAtURL:u error:nil];
        if (d) return d;
        static _Atomic int said; if (!atomic_exchange(&said, 1)) say([NSString stringWithFormat:@"a library cannot be written out: %@", e.localizedDescription ?: @"no reason given"]);
    }
    return nil;
}
static void keep(const uint8_t key[32], NSData *d) {
    if (d.length < 32 || d.length > WIN || memcmp(d.bytes, "MTLB", 4)) { if (!atomic_fetch_add(&g_nobytes, 1)) say(@"Metal does not hand out this library's bytes: it stays with the system's cache"); return; }
    rec_t r = {.size = d.length, .sum = sum64(d.bytes, d.length), .magic = REC_MAGIC}; memcpy(r.key, key, 32);
    os_unfair_lock_lock(&g_lk);
    uint64_t off = (g_end + 63) & ~63ull; if ((off & (WIN - 1)) + r.size > WIN) off = (off + WIN - 1) & ~(WIN - 1);
    int ok = (off + r.size) >> WIN_SHIFT < NWIN;
    if (ok && off + r.size > g_len) {
        struct statfs fs; static int said;
        uint64_t nl = (off + r.size + WIN - 1) & ~(WIN - 1);
        ok = !fstatfs(g_fd, &fs) && (uint64_t)fs.f_bavail * fs.f_bsize > 2 * 1073741824ull && !ftruncate(g_fd, (off_t)nl);   // the phone keeps 2 GB free
        if (ok) g_len = nl; else if (!said++) say(@"less than 2 GB of storage free (or the file cannot grow): new shaders are not kept");
    }
    if (ok) { r.off = off; g_end = off + r.size; }
    os_unfair_lock_unlock(&g_lk);
    if (!ok) { atomic_fetch_add(&g_full, 1); return; }
    if (pwrite(g_fd, d.bytes, d.length, (off_t)off) != (ssize_t)d.length) { atomic_fetch_add(&g_full, 1); return; }
    os_unfair_lock_lock(&g_lk);   // the record last: what it names is complete
    if (pwrite(g_fi, &r, sizeof r, lseek(g_fi, 0, SEEK_END)) == (ssize_t)sizeof r && add_rec(&r)) atomic_fetch_add(&g_kept, 1);
    os_unfair_lock_unlock(&g_lk);
}
static int find(const uint8_t key[32], rec_t *r) {
    os_unfair_lock_lock(&g_lk);
    int ok = ready(); uint32_t i = ok && g_tab ? g_tab[slot_of(key)] : 0; if (i) *r = g_rec[i - 1];
    os_unfair_lock_unlock(&g_lk);
    return i ? 1 : ok ? 0 : -1;   // -1: no store
}
int nspios_lib_has(NSString *src, MTLCompileOptions *o) {
    uint8_t key[32]; rec_t r; key_of(src, o, key); return find(key, &r) == 1;
}
id<MTLLibrary> nspios_library(id<MTLDevice> dev, NSString *src, MTLCompileOptions *o, NSError **err) {
    uint8_t key[32]; rec_t r; key_of(src, o, key); int f = find(key, &r);
    if (f == 1) {
        dispatch_data_t d = slice(&r); NSError *e = nil; id<MTLLibrary> l = d ? [dev newLibraryWithData:d error:&e] : nil;
        if (l) { atomic_fetch_add(&g_hit, 1); return l; }
        if (atomic_fetch_add(&g_bad, 1) < 5) say([NSString stringWithFormat:@"a stored library is not usable (%@): compiled again", e.localizedDescription ?: @"its bytes are damaged"]);
    }
    id<MTLLibrary> l = [dev newLibraryWithSource:src options:o error:err];
    if (l) atomic_fetch_add(&g_made, 1);
    if (l && f >= 0) @autoreleasepool { keep(key, nspios_lib_bytes(l)); }
    return l;
}
NSString *nspios_lib_report(void) {
    os_unfair_lock_lock(&g_lk); uint32_t n = g_n; uint64_t end = g_end; int st = g_state; os_unfair_lock_unlock(&g_lk);
    return [NSString stringWithFormat:@"%@, %u libraries, %.0f MB; this start: %llu from the store, %llu from the system or compiled, %llu of them stored, %llu without bytes, %llu damaged",
            st == 1 ? @"on" : @"off", n, end / 1048576.0, atomic_load(&g_hit), atomic_load(&g_made), atomic_load(&g_kept), atomic_load(&g_nobytes), atomic_load(&g_bad)];
}
int nspios_lib_complete(void) {   // whether everything asked for in this start is stored
    os_unfair_lock_lock(&g_lk); int st = g_state; os_unfair_lock_unlock(&g_lk);
    return st == 1 && !atomic_load(&g_nobytes) && !atomic_load(&g_full);
}
