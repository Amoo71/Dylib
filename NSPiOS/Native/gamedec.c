// gamedec, native: the game's own Oodle / LZ5 decoder run directly on the iPhone's CPU (JIT through StikDebug).
//
// nxnative decodes shaders that sit in Oodle-compressed archives (Stray, Octopath Traveler 0, Bayonetta 3, Pokémon
// Legends: Z-A ...) with the decoder linked into the game's own main: on a Mac dm/host/hle_oodle.c runs it natively, on
// Windows dm/tools/gamedec runs it under ARMeilleure. An iPhone is ARM64 like the Switch, so the same function runs here
// natively once the code may execute -- which iOS only allows with JIT (a debugger attached: StikDebug).
//
// This file follows dm/tools/gamedec (Nso.cs, Locate.cs, Guest.cs, Program.cs) rule for rule:
//   * main (NSO0) is loaded as one flat image, its relocations applied (RELATIVE / GLOB_DAT / JUMP_SLOT / ABS64 / RELR)
//   * the decoder: export LZ5_decompress_safe, else the only function referencing "OodleLZ_Decompress", else the
//     OodleLZDecoder trio (MemorySizeNeeded / Create / DecodeSome), found by the same signatures as Locate.cs
//   * imports: memcpy / memmove / memset / memcmp / strlen and the allocators are answered here (a linear heap given
//     back after every block); main's own allocators are taken over; any other import stops the block with its name
// Native-only additions: TPIDRRO_EL0 / TPIDR_EL0 reads point at a zeroed TLS page of our own (Horizon's TLS register
// means something else on iOS), svc becomes udf (a Horizon supervisor call must never reach the Darwin kernel), and a
// fault inside the guest fails the block instead of the app (sigsetjmp).
//
// Memory: iOS 26 with TXM gives executable memory only through StikDebug's script (brk #0xf00d, x16 = 1: PrepareRegion,
// the answer an RX mapping; a vm_remap alias makes it writable). Without TXM a debugged process may mprotect RW → RX.
#include <stdint.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <setjmp.h>
#include <signal.h>
#include <pthread.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <mach/mach.h>
#include <mach/ndr.h>
#include <mach/thread_status.h>
#include <libkern/OSCacheControl.h>
#include "lz4.h"
#include "x18.h"

#define PAGE16 0x4000ull
#define ROUND16(x) (((x) + PAGE16 - 1) & ~(PAGE16 - 1))

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#define CS_DEBUGGED 0x10000000u

// MARK: - Trace
// A crash kills the process before any message reaches the app, so the steps are written to a file as they happen
// (plain write(): the data is in the kernel the moment the call returns and survives the process). <path>.cur holds the
// block being decoded right now. The app reads both after an interrupted build.

static int g_trace_fd = -1, g_cur_fd = -1;

__attribute__((visibility("default"))) void nspios_gamedec_set_trace(const char *path) {
    if (g_trace_fd >= 0) close(g_trace_fd);
    if (g_cur_fd >= 0) close(g_cur_fd);
    g_trace_fd = g_cur_fd = -1;
    if (!path || !*path) return;
    g_trace_fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0644);
    char cur[1100];
    snprintf(cur, sizeof cur, "%s.cur", path);
    g_cur_fd = open(cur, O_WRONLY | O_CREAT | O_TRUNC, 0644);
}

__attribute__((format(printf, 1, 2))) static void tracef(const char *fmt, ...) {
    if (g_trace_fd < 0) return;
    char b[1024]; va_list ap; va_start(ap, fmt);
    int n = vsnprintf(b, sizeof b - 1, fmt, ap); va_end(ap);
    if (n < 0) return;
    if (n > (int)sizeof b - 2) n = (int)sizeof b - 2;
    b[n++] = '\n';
    (void)!write(g_trace_fd, b, (size_t)n);
}

__attribute__((format(printf, 1, 2))) static void trace_cur(const char *fmt, ...) {
    if (g_cur_fd < 0) return;
    char b[160]; memset(b, ' ', sizeof b); va_list ap; va_start(ap, fmt);
    int n = vsnprintf(b, sizeof b, fmt, ap); va_end(ap);
    if (n >= 0 && n < (int)sizeof b) b[n] = ' ';
    b[sizeof b - 1] = '\n';
    (void)!pwrite(g_cur_fd, b, sizeof b, 0);
}

// MARK: - JIT

__attribute__((visibility("default"))) int nspios_jit_debugged(void) {
    uint32_t flags = 0;
    if (csops(getpid(), 0, &flags, sizeof flags) != 0) return 0;
    return (flags & CS_DEBUGGED) != 0;
}

// Set by the app when it asked StikDebug for JIT with its iOS 26 script (universal.js): only then may brk #0xf00d be
// used -- a brk nobody answers kills the process.
static int g_script;
__attribute__((visibility("default"))) void nspios_jit_set_script(int on) { g_script = on; }

__attribute__((noinline, optnone, naked)) static void *jit26_prepare_region(void *address, size_t length) {
    __asm__ volatile("mov x16, #1\n"
                     "brk #0xf00d\n"
                     "ret\n");
}

__attribute__((noinline, optnone, naked)) static void jit26_detach(void) {
    __asm__ volatile("mov x16, #0\n"
                     "brk #0xf00d\n"
                     "ret\n");
}

// A region: [code part (RX once prepared) | data part (RW)], one contiguous range. rx is the code part, rw its writable
// alias (== rx when the code part is still RW); size is the code part, data the RW part right after it.
typedef struct { uint8_t *rx, *rw; size_t size, data; int script, pooled; } region_t;

static int region_ok(void *p) {
    uintptr_t v = (uintptr_t)p;
    return v != 0 && v != (uintptr_t)-1 && v != 0x690000e0u && (v & (PAGE16 - 1)) == 0;
}

// StikJIT's order (INTEGRATION.md): prepare every region right after the script attached, make the writable aliases,
// then detach. NSPiOS does that the moment it is back from StikDebug (nspios_jit_prepare_pool): minutes later, when the
// shader split first needs the decoder, StikDebug has long been in the background and a brk would end the app.
static region_t g_pool;
static int g_pool_state;   // 0 none, 1 ready, 2 handed out
static pthread_mutex_t g_pool_lock = PTHREAD_MUTEX_INITIALIZER;
#define POOL_DATA (256ull << 20)   // room for main's rodata/data/bss and the TLS page, right after the code part

static void *bless(void *at, size_t len) {
    for (int i = 0; i < 3; i++) {
        void *p = jit26_prepare_region(at, len);
        if (region_ok(p)) return p;
        usleep(50000);
    }
    return NULL;
}

static int exec_selftest(uint8_t *rx, uint8_t *rw, char *err, size_t el);

// The code part needs to be executable right where main's data can follow it: TXM lets nothing be mapped over a
// range StikDebug prepared (vm_allocate FIXED|OVERWRITE → 2). StikJIT's PrepareRegion only writes one byte into every
// 16 KB page through the debugger (that is what TXM accepts as JIT code) -- with NULL the debugserver first allocates
// an RX range itself, with an address the range must already be RX. Way 1: map everything, make the code part RX,
// bless it in place. Way 2: let the debugserver allocate and put the data in the free range right behind it.
// Each way is checked by running two instructions before it is taken.
static int prepare_script_region(region_t *r, size_t code, size_t data, char *err, size_t el) {
    char why1[160] = "", why2[160] = "";
    for (int way = 1; way <= 2; way++) {
        void *p = NULL;
        if (way == 1) {
            void *m = mmap(NULL, code + data, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            if (m == MAP_FAILED) { snprintf(why1, sizeof why1, "mmap of %zu MB failed", (code + data) >> 20); continue; }
            if (mprotect(m, code, PROT_READ | PROT_EXEC) != 0) {
                snprintf(why1, sizeof why1, "code part cannot be made RX (errno %d)", errno);
                munmap(m, code + data); continue;
            }
            p = bless(m, code);
            if (p != m) {
                snprintf(why1, sizeof why1, p ? "StikDebug answered %p for %p" : "StikDebug did not answer", p, m);
                munmap(m, code + data); continue;
            }
        } else {
            p = bless(NULL, code);
            if (!p) { snprintf(why2, sizeof why2, "StikDebug gave no executable memory (%zu MB asked for)", code >> 20); continue; }
            vm_address_t a = (vm_address_t)(uintptr_t)p + code;
            kern_return_t kr = vm_allocate(mach_task_self(), &a, data, VM_FLAGS_FIXED);
            if (kr != KERN_SUCCESS) { snprintf(why2, sizeof why2, "no free room for main's data behind the code (%d)", kr); continue; }
        }
        char *why = way == 1 ? why1 : why2;
        vm_address_t rw = 0;
        vm_prot_t cur = 0, max = 0;
        kern_return_t kr = vm_remap(mach_task_self(), &rw, code, 0, VM_FLAGS_ANYWHERE, mach_task_self(),
                                    (vm_address_t)(uintptr_t)p, FALSE, &cur, &max, VM_INHERIT_NONE);
        if (kr == KERN_SUCCESS) kr = vm_protect(mach_task_self(), rw, code, FALSE, VM_PROT_READ | VM_PROT_WRITE);
        if (kr != KERN_SUCCESS) { snprintf(why, 160, "writable alias failed (%d)", kr); continue; }
        if (exec_selftest(p, (uint8_t *)(uintptr_t)rw, why, 160) != 0) {
            vm_deallocate(mach_task_self(), rw, code);
            continue;
        }
        tracef("JIT memory way %d (%s): code %p, writable alias %p, self-test ran", way,
               way == 1 ? "RX mapping blessed in place" : "debugserver allocation", p, (void *)(uintptr_t)rw);
        r->rx = p; r->rw = (uint8_t *)(uintptr_t)rw; r->size = code; r->data = data; r->script = 1;
        return 0;
    }
    snprintf(err, el, "StikDebug's JIT memory does not run code: in place: %s; allocated: %s", why1, why2);
    tracef("failed: %s", err);
    return -1;
}

// Executable memory for the decoder, asked for now (StikDebug just attached its script), then the debugger is let go
// when detach is set. 0 on success; err says why not.
__attribute__((visibility("default"))) int nspios_jit_prepare_pool(size_t size, int detach, char *err, size_t el) {
    pthread_mutex_lock(&g_pool_lock);
    int rc = 0;
    if (g_pool_state) goto out;
    if (!g_script || !nspios_jit_debugged()) { snprintf(err, el, "no StikDebug script attached"); rc = -1; goto out; }
    region_t r; memset(&r, 0, sizeof r);
    if (prepare_script_region(&r, ROUND16(size), POOL_DATA, err, el) != 0) { rc = -1; goto out; }
    r.pooled = 1;
    g_pool = r; g_pool_state = 1;
    tracef("JIT pool: %zu MB code at %p (writable alias %p) + %zu MB data%s", r.size >> 20, (void *)r.rx, (void *)r.rw,
           r.data >> 20, detach ? ", debugger let go" : "");
    if (detach) { jit26_detach(); g_script = 0; }
out:
    pthread_mutex_unlock(&g_pool_lock);
    return rc;
}

// JIT usable: a prepared region waits, or a debugger is attached
__attribute__((visibility("default"))) int nspios_jit_ready(void) { return g_pool_state != 0 || nspios_jit_debugged(); }

static int region_get(region_t *r, size_t code, size_t data, char *err, size_t el) {
    memset(r, 0, sizeof *r);
    code = ROUND16(code); data = ROUND16(data);
    pthread_mutex_lock(&g_pool_lock);
    if (g_pool_state == 1) {
        if (code <= g_pool.size && data <= g_pool.data) {
            *r = g_pool; g_pool_state = 2;
            pthread_mutex_unlock(&g_pool_lock);
            return 0;
        }
        pthread_mutex_unlock(&g_pool_lock);
        snprintf(err, el, "main needs %zu MB code + %zu MB data, the JIT region holds %zu + %zu MB",
                 code >> 20, data >> 20, g_pool.size >> 20, g_pool.data >> 20);
        return -1;
    }
    int handed_out = g_pool_state == 2;
    pthread_mutex_unlock(&g_pool_lock);
    if (handed_out) { snprintf(err, el, "the JIT region is already in use by another decoder"); return -1; }
    if (!nspios_jit_debugged()) { snprintf(err, el, "JIT is not enabled (no debugger attached: start JIT through StikDebug)"); return -1; }
    if (g_script) return prepare_script_region(r, code, data, err, el);
    void *p = mmap(NULL, code + data, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) { snprintf(err, el, "mmap of %zu MB failed", (code + data) >> 20); return -1; }
    r->rx = r->rw = p; r->size = code; r->data = data; r->script = 0;
    return 0;
}

static void region_put(region_t *r) {
    if (r->pooled) {   // back to the pool: the next decoder writes code, data and bss afresh
        pthread_mutex_lock(&g_pool_lock);
        if (g_pool_state == 2) g_pool_state = 1;
        pthread_mutex_unlock(&g_pool_lock);
    } else {
        if (r->rw && r->rw != r->rx) vm_deallocate(mach_task_self(), (vm_address_t)(uintptr_t)r->rw, r->size);
        if (r->rx) vm_deallocate(mach_task_self(), (vm_address_t)(uintptr_t)r->rx, r->size + r->data);
    }
    r->rx = r->rw = NULL;
}

static int is_executable(const void *p) {
    vm_address_t a = (vm_address_t)(uintptr_t)p;
    vm_size_t s = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t n = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;
    if (vm_region_64(mach_task_self(), &a, &s, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &n, &obj) != KERN_SUCCESS) return 0;
    return (info.protection & VM_PROT_EXECUTE) != 0;
}

// MARK: - NSO

typedef struct { uint64_t off; uint32_t type; int sym; int64_t addend; } reloc_t;
typedef struct { const char *name; uint16_t shndx; uint64_t value; } sym_t;

typedef struct {
    uint8_t *img; uint64_t size, text_end, ro_off, data_off, mod0, ehs;
    sym_t *syms; uint64_t nsym;
    reloc_t *rel; uint64_t nrel, caprel;
} nso_t;

static inline uint32_t U32(const uint8_t *b, uint64_t o) { uint32_t v; memcpy(&v, b + o, 4); return v; }
static inline int32_t I32(const uint8_t *b, uint64_t o) { int32_t v; memcpy(&v, b + o, 4); return v; }
static inline uint64_t U64(const uint8_t *b, uint64_t o) { uint64_t v; memcpy(&v, b + o, 8); return v; }
static inline void P32(uint8_t *b, uint64_t o, uint32_t v) { memcpy(b + o, &v, 4); }
static inline void P64(uint8_t *b, uint64_t o, uint64_t v) { memcpy(b + o, &v, 8); }

static void rel_add(nso_t *n, uint64_t off, uint32_t type, int sym, int64_t add) {
    if (n->nrel == n->caprel) { n->caprel = n->caprel ? n->caprel * 2 : 4096; n->rel = realloc(n->rel, n->caprel * sizeof *n->rel); }
    n->rel[n->nrel++] = (reloc_t){ off, type, sym, add };
}

enum { R_ABS64 = 257, R_GLOB_DAT = 1025, R_JUMP_SLOT = 1026, R_RELATIVE = 1027 };

static void nso_free(nso_t *n) { free(n->img); free(n->syms); free(n->rel); memset(n, 0, sizeof *n); }

#define FAIL(...) do { snprintf(err, el, __VA_ARGS__); goto fail; } while (0)
#define IN(o, len) ((uint64_t)(o) <= n->size && (uint64_t)(len) <= n->size - (uint64_t)(o))

static int nso_load(nso_t *n, const char *path, char *err, size_t el) {
    memset(n, 0, sizeof *n);
    uint8_t *d = NULL; struct stat st;
    int fd = open(path, O_RDONLY);
    if (fd < 0) { snprintf(err, el, "%s: %s", path, strerror(errno)); return -1; }
    if (fstat(fd, &st) != 0 || st.st_size < 0x100) { close(fd); snprintf(err, el, "%s is not an NSO", path); return -1; }
    d = malloc((size_t)st.st_size);
    if (!d || pread(fd, d, (size_t)st.st_size, 0) != st.st_size) { close(fd); free(d); snprintf(err, el, "%s cannot be read", path); return -1; }
    close(fd);
    uint64_t fsz = (uint64_t)st.st_size;
    if (memcmp(d, "NSO0", 4)) FAIL("%s is not an NSO (the magic is not NSO0)", path);
    uint32_t flags = U32(d, 0xc), file[3], mem[3], size[3];
    for (int i = 0; i < 3; i++) { file[i] = U32(d, 0x10 + i * 0x10); mem[i] = U32(d, 0x14 + i * 0x10); size[i] = U32(d, 0x18 + i * 0x10); }
    uint64_t end = (uint64_t)mem[2] + size[2] + U32(d, 0x3c);
    n->size = (end + 0xfff) & ~0xfffull;
    if (n->size > (3ull << 30)) FAIL("main is too large (%llu MB)", (unsigned long long)(n->size >> 20));
    n->img = calloc(1, n->size);
    if (!n->img) FAIL("out of memory for main (%llu MB)", (unsigned long long)(n->size >> 20));
    n->text_end = (uint64_t)mem[0] + size[0]; n->ro_off = mem[1]; n->data_off = mem[2];
    for (int i = 0; i < 3; i++) {
        uint32_t csz = (flags >> i & 1) ? U32(d, 0x60 + i * 4) : size[i];
        if ((uint64_t)file[i] + csz > fsz || (uint64_t)mem[i] + size[i] > n->size) FAIL("main's segment %d lies outside the file", i);
        if (flags >> i & 1) {
            int got = LZ4_decompress_safe((const char *)d + file[i], (char *)n->img + mem[i], (int)csz, (int)size[i]);
            if (got != (int)size[i]) FAIL("main's segment %d: LZ4 gave %d bytes, not %u", i, got, size[i]);
        } else memcpy(n->img + mem[i], d + file[i], size[i]);
    }
    free(d); d = NULL;

    const uint8_t *b = n->img;
    n->mod0 = U32(b, 4);
    if (!IN(n->mod0, 0x1c) || memcmp(b + n->mod0, "MOD0", 4)) FAIL("main has no MOD0");
    uint64_t dyn = (uint64_t)((int64_t)n->mod0 + I32(b, n->mod0 + 4));
    n->ehs = (uint64_t)((int64_t)n->mod0 + I32(b, n->mod0 + 16));
    uint64_t rela = 0, relasz = 0, jmprel = 0, pltsz = 0, symtab = 0, strtab = 0, syment = 24, hash = 0, relr = 0, relrsz = 0, relrent = 8;
    for (uint64_t o = dyn; ; o += 16) {
        if (!IN(o, 16)) FAIL("main's dynamic section runs past its image");
        uint64_t tag = U64(b, o), val = U64(b, o + 8);
        if (tag == 0) break;
        switch (tag) {
            case 7: rela = val; break; case 8: relasz = val; break; case 23: jmprel = val; break; case 2: pltsz = val; break;
            case 6: symtab = val; break; case 5: strtab = val; break; case 11: syment = val; break; case 4: hash = val; break;
            case 36: relr = val; break; case 35: relrsz = val; break; case 37: relrent = val; break;
        }
    }
    n->nsym = hash ? U32(b, hash + 4) : (strtab > symtab && syment ? (strtab - symtab) / syment : 0);
    if (n->nsym > 4000000 || !IN(symtab, n->nsym * syment)) FAIL("main's symbol table is damaged");
    n->syms = calloc(n->nsym ? n->nsym : 1, sizeof *n->syms);
    for (uint64_t i = 0; i < n->nsym; i++) {
        uint64_t o = symtab + i * syment, so = strtab + U32(b, o);
        n->syms[i].name = so < n->size ? (const char *)b + so : "";
        memcpy(&n->syms[i].shndx, b + o + 6, 2);
        n->syms[i].value = U64(b, o + 8);
    }
    uint64_t starts[2] = { rela, jmprel }, sizes[2] = { relasz, pltsz };
    for (int t = 0; t < 2; t++) {
        if (!sizes[t]) continue;
        if (!IN(starts[t], sizes[t])) FAIL("main's relocations lie outside its image");
        for (uint64_t o = starts[t]; o + 24 <= starts[t] + sizes[t]; o += 24) {
            uint64_t off = U64(b, o), info = U64(b, o + 8); int64_t add = (int64_t)U64(b, o + 16);
            uint32_t type = (uint32_t)info, si = (uint32_t)(info >> 32);
            if (type == R_RELATIVE) { rel_add(n, off, type, -1, add); continue; }
            if (type != R_GLOB_DAT && type != R_JUMP_SLOT && type != R_ABS64) FAIL("main has a relocation type this tool does not know: %u", type);
            if (si >= n->nsym) FAIL("a relocation names symbol %u of %llu", si, (unsigned long long)n->nsym);
            rel_add(n, off, type, (int)si, add);
        }
    }
    if (relr) {
        if (relrent != 8 || !IN(relr, relrsz)) FAIL("main's DT_RELR is damaged");
        uint64_t where = 0; int have = 0;
        for (uint64_t o = relr; o < relr + relrsz; o += 8) {
            uint64_t e = U64(b, o);
            if (!(e & 1)) { if (!IN(e, 8)) FAIL("DT_RELR points outside main"); rel_add(n, e, R_RELATIVE, -1, (int64_t)U64(b, e)); where = e + 8; have = 1; continue; }
            if (!have) FAIL("main's DT_RELR starts with a bitmap");
            for (int k = 1; k < 64; k++) if (e >> k & 1) { uint64_t at = where + (uint64_t)(k - 1) * 8; if (!IN(at, 8)) FAIL("DT_RELR points outside main"); rel_add(n, at, R_RELATIVE, -1, (int64_t)U64(b, at)); }
            where += 63 * 8;
        }
    }
    for (uint64_t i = 0; i < n->nrel; i++) if (!IN(n->rel[i].off, 8)) FAIL("a relocation points outside main");
    return 0;
fail:
    free(d);
    nso_free(n);
    return -1;
}

static uint64_t nso_export(const nso_t *n, const char *name) {
    for (uint64_t i = 0; i < n->nsym; i++)
        if (n->syms[i].shndx != 0 && n->syms[i].value != 0 && !strcmp(n->syms[i].name, name)) return n->syms[i].value;
    return 0;
}

// MARK: - Locate (Locate.cs / hle_oodle.c)

static uint32_t W(const nso_t *m, uint64_t pc) { return U32(m->img, pc); }

static uint64_t eh_read(const nso_t *m, uint64_t *o, int enc, uint64_t ehs, int *bad) {
    const uint8_t *b = m->img; uint64_t at = *o, v = 0; int fmt = enc & 0xF, app = enc & 0x70;
    if (at + 8 > m->size) { *bad = 1; return 0; }
    if (fmt == 0x3) { v = U32(b, at); *o += 4; }
    else if (fmt == 0xB) { v = (uint64_t)(int64_t)I32(b, at); *o += 4; }
    else if (fmt == 0x4) { v = U64(b, at); *o += 8; }
    else { *bad = 1; return 0; }
    return app == 0x10 ? v + at : app == 0x30 ? v + ehs : v;
}

// [start, end) of the function holding off; the table is read once and cached.
typedef struct { uint64_t *starts; uint64_t n; } ftab_t;
static int cmp_u64(const void *a, const void *b) { uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b; return x < y ? -1 : x > y; }

static int ftab_load(const nso_t *m, ftab_t *t) {
    uint64_t ehs = m->ehs, o = ehs + 4; int bad = 0;
    if (ehs + 4 > m->size) return -1;
    int penc = m->img[ehs + 1], cenc = m->img[ehs + 2], tenc = m->img[ehs + 3];
    eh_read(m, &o, penc, ehs, &bad); uint64_t n = eh_read(m, &o, cenc, ehs, &bad);
    if (bad || n > 50000000) return -1;
    t->starts = malloc((n ? n : 1) * 8); t->n = 0;
    for (uint64_t i = 0; i < n; i++) {
        uint64_t s = eh_read(m, &o, tenc, ehs, &bad); eh_read(m, &o, tenc, ehs, &bad);
        if (bad) break;
        t->starts[t->n++] = s;
    }
    qsort(t->starts, t->n, 8, cmp_u64);
    return 0;
}
static void fspan(const nso_t *m, const ftab_t *t, uint64_t off, uint64_t *start, uint64_t *end) {
    uint64_t lo = 0, hi = t->n;   // last start <= off
    while (lo < hi) { uint64_t mid = (lo + hi) / 2; if (t->starts[mid] <= off) lo = mid + 1; else hi = mid; }
    *start = lo ? t->starts[lo - 1] : 0;
    uint64_t j = lo; while (j < t->n && t->starts[j] <= off) j++;
    *end = j < t->n ? t->starts[j] : m->text_end;
}

static int find_strs(const nso_t *m, const char *lit, int with_nul, uint64_t *out, int max) {
    size_t len = strlen(lit) + (with_nul ? 1 : 0);
    const uint8_t *ro = m->img + m->ro_off, *re = m->img + m->data_off, *p = ro;
    int n = 0;
    while (n < max && p < re && (p = memmem(p, (size_t)(re - p), lit, len))) {
        if (p > ro && p[-1] == 0) out[n++] = (uint64_t)(p - m->img);
        p += len;
    }
    return n;
}

static int ref_funcs(const nso_t *m, const ftab_t *t, const uint64_t *strs, int ns, uint64_t *fns, int max) {
    int nf = 0;
    if (!ns) return 0;
    for (uint64_t pc = 0; pc + 4 <= m->text_end; pc += 4) {
        uint32_t w = W(m, pc);
        if ((w & 0x9F000000) != 0x90000000) continue;
        int64_t imm = (int64_t)(((w >> 29) & 3) | (((w >> 5) & 0x7FFFF) << 2)); if (imm & (1 << 20)) imm -= 1 << 21;
        uint64_t page = (pc & ~0xFFFull) + (uint64_t)(imm << 12);
        for (uint64_t k = 1; k < 8 && pc + 4 * k + 4 <= m->text_end; k++) {
            uint32_t w2 = W(m, pc + 4 * k);
            if ((w2 & 0xFF800000) != 0x91000000 || ((w2 >> 5) & 31) != (w & 31)) continue;
            uint64_t a = page + ((w2 >> 10) & 0xFFF);
            for (int i = 0; i < ns; i++) if (strs[i] == a) {
                uint64_t f, e; fspan(m, t, pc + 4 * k, &f, &e);
                int seen = 0; for (int j = 0; j < nf; j++) if (fns[j] == f) seen = 1;
                if (!seen && nf < max) fns[nf++] = f;
            }
            break;
        }
    }
    return nf;
}

static int calls(const nso_t *m, const ftab_t *t, uint64_t f, uint64_t target) {
    uint64_t s, e; fspan(m, t, f, &s, &e);
    for (uint64_t pc = f; pc + 4 <= e; pc += 4) {
        uint32_t w = W(m, pc);
        if ((w & 0xFC000000) != 0x94000000 && (w & 0xFC000000) != 0x14000000) continue;
        int64_t imm = w & 0x3FFFFFF; if (imm & (1 << 25)) imm -= 1 << 26;
        if ((uint64_t)((int64_t)pc + imm * 4) == target) return 1;
    }
    return 0;
}

static int magic_funcs(const nso_t *m, const ftab_t *t, uint64_t *fns, int max) {
    int nf = 0;
    for (uint64_t pc = 4; pc + 4 <= m->text_end; pc += 4) {
        uint32_t w = W(m, pc), w0 = W(m, pc - 4);
        if ((w & 0xFFE00000) != 0xF2E00000 || ((w >> 5) & 0xFFFF) != 0xabad) continue;
        if ((w0 & 0xFFE00000) != 0xF2C00000 || ((w0 >> 5) & 0xFFFF) != 0xf00d || (w0 & 31) != (w & 31)) continue;
        uint64_t f, e; fspan(m, t, pc, &f, &e);
        int seen = 0; for (int j = 0; j < nf; j++) if (fns[j] == f) seen = 1;
        if (!seen && nf < max) fns[nf++] = f;
    }
    return nf;
}

typedef struct { uint64_t dec, some, msn, create; int n_dec, n_some, n_msn, n_create; } locate_t;

static int drop_callers(const nso_t *m, const ftab_t *t, uint64_t some, uint64_t *fns, int n) {
    int k = 0;
    for (int i = 0; i < n; i++) if (fns[i] != some && !calls(m, t, fns[i], some)) fns[k++] = fns[i];
    return k;
}

static void locate_run(const nso_t *m, const ftab_t *t, locate_t *L) {
    memset(L, 0, sizeof *L); L->n_dec = L->n_some = L->n_msn = L->n_create = -1;
    uint64_t s[8], f[8], f2[8];
    int ns = find_strs(m, "OodleLZ_Decompress", 1, s, 8);
    if (ns > 0) { int nf = ref_funcs(m, t, s, ns, f, 8); L->n_dec = nf; if (nf == 1) L->dec = f[0]; }
    uint64_t e1[8], e2[8];
    int n1 = find_strs(m, "OODLE ERROR : 1000 calls without progress!\n", 1, e1, 8);
    int n2 = find_strs(m, "OODLE ERROR : you didn't give me enough window!\n", 1, e2, 8);
    if (n1 > 0 && n2 > 0) {
        int a = ref_funcs(m, t, e1, n1, f, 8), b = ref_funcs(m, t, e2, n2, f2, 8);
        L->n_some = 0;
        for (int i = 0; i < a; i++) for (int j = 0; j < b; j++) if (f[i] == f2[j]) { L->some = f[i]; L->n_some++; }
        if (L->n_some != 1) L->some = 0;
    }
    if (!L->some) return;
    uint64_t e3[8];
    int n3 = find_strs(m, "OODLE ERROR : OodleLZ_Decompress: asked to decode Legacy", 0, e3, 8);
    if (n3 > 0) { int nf = drop_callers(m, t, L->some, f, ref_funcs(m, t, e3, n3, f, 8)); L->n_msn = nf; if (nf == 1) L->msn = f[0]; }
    int nc = drop_callers(m, t, L->some, f, magic_funcs(m, t, f, 8)); L->n_create = nc; if (nc == 1) L->create = f[0];
}

// MARK: - Oodle's printf plugin
// As dm/host/hle_oodle.c oodle_silence_printf: Oodle's error paths (a stream a blind scan only supposes -- most of
// them, in shader_split.py) ignore verbosity 0 and call OodleCore_Printf_Default, which goes into the SDK's stdout and
// its TLS: on the Mac an abort, here a fault (and with a debugger attached the end of the app). The plugin pointer that
// ooLogError tests (`cbz xR` past its __FILE__ load) is set to NULL before anything runs.

static uint64_t adrp_page(uint64_t pc, uint32_t w) {
    int64_t imm = (int64_t)(((w >> 29) & 3) | (((w >> 5) & 0x7FFFF) << 2));
    if (imm & (1 << 20)) imm -= 1 << 21;
    return (pc & ~0xFFFull) + (uint64_t)(imm << 12);
}
static int is_branch_insn(uint32_t w) {
    return (w & 0x7C000000) == 0x14000000 || (w & 0x7C000000) == 0x34000000 || (w & 0xFF000010) == 0x54000000 || (w & 0xFE000000) == 0xD6000000;
}
// The starts of the NUL-terminated strings of main's read-only data that contain needle
static int strs_containing(const nso_t *m, const char *needle, uint64_t *strs, int max) {
    const uint8_t *ro = m->img + m->ro_off, *re = m->img + m->data_off, *p = ro;
    size_t len = strlen(needle); int ns = 0;
    while (ns < max && p < re && (p = memmem(p, (size_t)(re - p), needle, len))) {
        const uint8_t *st = p; while (st > ro && st[-1]) st--;
        strs[ns++] = (uint64_t)(st - m->img);
        p += len;
    }
    return ns;
}
// The pointer slot loaded into reg before cbz_pc (direct adrp+add+ldr / adrp+ldr, or through the GOT): its offset in
// main's data, or -1. base: the address main's relocations were applied against.
static int64_t printf_slot_at(const nso_t *m, uint64_t base, uint64_t lo, uint64_t cbz_pc, unsigned reg) {
    const uint8_t *b = m->img; uint64_t data_end = m->size;
    uint64_t ldr1_pc = 0, off1 = 0; unsigned rb = 32;
    for (uint64_t q = cbz_pc; q > lo && cbz_pc - q <= 24; ) {
        q -= 4; uint32_t w = U32(b, q);
        if (is_branch_insn(w)) return -1;
        if ((w & 0xFFC00000) == 0xF9400000 && (w & 31) == reg) { ldr1_pc = q; rb = (w >> 5) & 31; off1 = ((uint64_t)((w >> 10) & 0xFFF)) * 8; break; }
    }
    if (rb > 30) return -1;
    uint64_t add_pc = 0, add_imm = 0, got_pc = 0, got_off = 0, adrp_pc = 0; unsigned preg = rb; int kind = 0;
    for (uint64_t q = ldr1_pc; q > lo && ldr1_pc - q <= 24; ) {
        q -= 4; uint32_t w = U32(b, q);
        if (is_branch_insn(w)) return -1;
        if ((w & 0x9F000000) == 0x90000000 && (w & 31) == rb) { adrp_pc = q; kind = 1; break; }
        if (!off1 && (w & 0xFFC00000) == 0x91000000 && (w & 31) == rb) { add_pc = q; preg = (w >> 5) & 31; add_imm = (w >> 10) & 0xFFF; kind = 2; break; }
        if (!off1 && (w & 0xFFC00000) == 0xF9400000 && (w & 31) == rb) { got_pc = q; preg = (w >> 5) & 31; got_off = ((uint64_t)((w >> 10) & 0xFFF)) * 8; kind = 3; break; }
    }
    if (!kind || preg > 30) return -1;
    if (kind != 1) {
        uint64_t start = kind == 2 ? add_pc : got_pc; int found = 0;
        for (uint64_t q = start; q > lo && start - q <= 24; ) {
            q -= 4; uint32_t w = U32(b, q);
            if (is_branch_insn(w)) return -1;
            if ((w & 0x9F000000) == 0x90000000 && (w & 31) == preg) { adrp_pc = q; found = 1; break; }
        }
        if (!found) return -1;
    }
    uint64_t page = adrp_page(adrp_pc, U32(b, adrp_pc)), off;
    if (kind == 1 || kind == 2) {
        off = page + (kind == 1 ? off1 : add_imm);
        if (off < m->data_off || off + 8 > data_end || (off & 7)) return -1;
    } else {
        uint64_t goff = page + got_off;
        if (goff < m->ro_off || goff + 8 > data_end || (goff & 7)) return -1;
        uint64_t v = U64(b, goff);
        if (v < base) return -1;
        off = v - base;
        if (off < m->data_off || off + 8 > data_end || (off & 7)) return -1;
    }
    uint64_t cur = U64(b, off);
    if (cur && (cur < base || cur >= base + m->text_end || (cur & 3))) return -1;
    return (int64_t)off;
}
static int printf_scan(const nso_t *m, uint64_t base, uint64_t lo, uint64_t hi, const uint64_t *strs, int ns, int64_t *out) {
    const uint8_t *b = m->img; int64_t found = -1; int matched = 0;
    for (uint64_t pc = lo; pc + 4 <= hi; pc += 4) {
        uint32_t w = U32(b, pc);
        if ((w & 0x9F000000) != 0x90000000) continue;
        uint64_t page = adrp_page(pc, w); int hit = 0;
        for (int k = 1; k < 8 && pc + 4 * k + 4 <= hi; k++) {
            uint32_t w2 = U32(b, pc + 4 * k);
            if ((w2 & 0xFF800000) != 0x91000000 || ((w2 >> 5) & 31) != (w & 31)) continue;
            uint64_t a = page + ((w2 >> 10) & 0xFFF);
            for (int i = 0; i < ns; i++) if (a == strs[i]) { hit = 1; break; }
            break;
        }
        if (!hit) continue;
        for (uint64_t cp = pc; cp > lo && pc - cp <= 32; ) {
            cp -= 4; uint32_t cw = U32(b, cp);
            if ((cw & 0xFF000000) != 0xB4000000) continue;   // cbz xR, rel19
            int64_t rel = (int64_t)((cw >> 5) & 0x7FFFF); if (rel & (1 << 18)) rel -= 1 << 19;
            uint64_t skip = cp + (uint64_t)(rel * 4);
            if (skip <= pc || skip > hi) continue;
            int64_t slot = printf_slot_at(m, base, lo, cp, cw & 31);
            if (slot < 0) break;
            if (found >= 0 && found != slot) return -1;   // disagreeing slots: fail closed
            found = slot; matched++;
            break;
        }
    }
    *out = found;
    return matched;
}

// MARK: - Guest heap and imports

typedef struct gd gd_t;
static __thread gd_t *t_gd;        // the decoder a block is running in (imports and the fault handler find it here)
static __thread sigjmp_buf *t_jb;
static __thread int t_fault_sig;
static __thread uint64_t t_fault_addr, t_unknown;

#define MAX_LANES 8
struct gd {
    region_t r;
    uint64_t base;                     // main's address: text at the end of the code part, data right after it
    uint64_t image_size, text_pages, stub_off, tls_off;
    int kind;                          // 1 OodleLZ_Decompress, 2 the Decoder trio, 3 LZ5_decompress_safe
    uint64_t f_dec, f_some, f_msn, f_create;
    int need;
    char **imports; int nimports;
    uint8_t *heap; uint64_t heap_size, brk, mark;
    uint64_t scratch; uint64_t scratch_size;
    char desc[1280];
    pthread_mutex_t lock;
    struct gd *lane[MAX_LANES]; int lane_busy[MAX_LANES];   // see nspios_gamedec_blocks
    pthread_mutex_t lane_lock; pthread_cond_t lane_free;
    int lanes;                         // how many may run side by side
};

// Memory with an unmapped page on both sides: code that runs past its end faults (the block fails) and changes nothing else
static uint8_t *guarded_map(uint64_t n) {
    uint8_t *p = mmap(NULL, n + 2 * PAGE16, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) return NULL;
    mprotect(p, PAGE16, PROT_NONE);
    mprotect(p + PAGE16 + n, PAGE16, PROT_NONE);
    return p + PAGE16;
}
static void guarded_unmap(uint8_t *p, uint64_t n) { if (p) munmap(p - PAGE16, n + 2 * PAGE16); }

static uint64_t heap_alloc(gd_t *g, uint64_t n, uint64_t align) {
    if (align < 16) align = 16;
    uint64_t a = (g->brk + align - 1) & ~(align - 1);
    if (a + n > g->heap_size) return 0;
    g->brk = a + n;
    return (uint64_t)(uintptr_t)(g->heap + a);
}

static void *g_malloc(size_t n) { gd_t *g = t_gd; return (void *)(uintptr_t)heap_alloc(g, n ? n : 1, 16); }
static void *g_calloc(size_t a, size_t b) { gd_t *g = t_gd; size_t n = a * b; void *p = (void *)(uintptr_t)heap_alloc(g, n ? n : 1, 16); if (p) memset(p, 0, n); return p; }
static void *g_aligned(size_t al, size_t n) { gd_t *g = t_gd; return (void *)(uintptr_t)heap_alloc(g, n ? n : 1, al); }
static int g_posix_memalign(void **out, size_t al, size_t n) { *out = g_aligned(al, n); return *out ? 0 : 12; }
static void *g_realloc(void *old, size_t n) {
    gd_t *g = t_gd;
    void *p = (void *)(uintptr_t)heap_alloc(g, n ? n : 1, 16);
    if (p && old) {
        uint64_t top = (uint64_t)(uintptr_t)(g->heap + g->brk), o = (uint64_t)(uintptr_t)old;
        uint64_t have = top > o ? top - o : 0;
        memmove(p, old, n < have ? n : have);
    }
    return p;
}
static void g_free(void *p) { (void)p; }   // a linear heap: everything is given back when the block ends

// An import this file does not answer: the stub puts its index in x9 and jumps here.
__attribute__((used, visibility("hidden"))) void gd_unknown_c(uint64_t idx);
__attribute__((used, visibility("hidden"))) void gd_unknown_c(uint64_t idx) {
    t_unknown = idx + 1;
    if (t_jb) siglongjmp(*t_jb, 3);
    abort();
}
__asm__(".text\n"
        ".p2align 2\n"
        "_nspios_gd_unknown_tramp:\n"
        "  mov x0, x9\n"
        "  b _gd_unknown_c\n");
extern void nspios_gd_unknown_tramp(void) __asm__("_nspios_gd_unknown_tramp");

static void *import_for(const char *name) {
    static const struct { const char *n; void *f; } t[] = {
        { "memcpy", (void *)memcpy }, { "memmove", (void *)memmove }, { "memset", (void *)memset },
        { "memcmp", (void *)memcmp }, { "strlen", (void *)strlen },
        { "malloc", (void *)g_malloc }, { "_Znwm", (void *)g_malloc }, { "_Znam", (void *)g_malloc },
        { "_ZnwmRKSt9nothrow_t", (void *)g_malloc }, { "_ZnamRKSt9nothrow_t", (void *)g_malloc },
        { "calloc", (void *)g_calloc }, { "realloc", (void *)g_realloc },
        { "aligned_alloc", (void *)g_aligned }, { "memalign", (void *)g_aligned }, { "posix_memalign", (void *)g_posix_memalign },
        { "free", (void *)g_free }, { "_ZdlPv", (void *)g_free }, { "_ZdaPv", (void *)g_free },
        { "_ZdlPvm", (void *)g_free }, { "_ZdaPvm", (void *)g_free },
    };
    for (size_t i = 0; i < sizeof t / sizeof t[0]; i++) if (!strcmp(t[i].n, name)) return t[i].f;
    return NULL;
}
static const char *const k_taken[] = { "malloc", "free", "calloc", "realloc", "aligned_alloc", "memalign",
                                       "_Znwm", "_Znam", "_ZdlPv", "_ZdaPv", "_ZdlPvm", "_ZdaPvm" };

// MARK: - Faults

static struct sigaction g_old[32];
static pthread_once_t g_handlers_once = PTHREAD_ONCE_INIT;

static void on_fault(int sig, siginfo_t *si, void *uc) {
    if (t_jb) {
        t_fault_sig = sig;
        t_fault_addr = (uint64_t)(uintptr_t)si->si_addr;
        siglongjmp(*t_jb, 2);
    }
    struct sigaction *old = &g_old[sig];
    if (old->sa_flags & SA_SIGINFO) { if (old->sa_sigaction) { old->sa_sigaction(sig, si, uc); return; } }
    else if (old->sa_handler != SIG_DFL && old->sa_handler != SIG_IGN && old->sa_handler) { old->sa_handler(sig); return; }
    signal(sig, SIG_DFL);
    raise(sig);
}
// With a debugger attached (StikDebug) a fault is a Mach exception that goes to the debugger before it could become a
// signal -- and a fault in the game's code then ends the app. A thread-level exception port comes before the
// debugger's task-level one: every decode thread gets ours, and the handler sends the faulting thread on to
// gd_exc_recover, which fails the block (siglongjmp) like the signal handler above.
#pragma pack(push, 4)
typedef struct {
    mach_msg_header_t head;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t thread;
    mach_msg_port_descriptor_t task;
    NDR_record_t ndr;
    exception_type_t exception;
    mach_msg_type_number_t code_count;
    int64_t code[2];
    char trailer[256];
} exc_req_t;
typedef struct { mach_msg_header_t head; NDR_record_t ndr; kern_return_t ret; } exc_rep_t;
#pragma pack(pop)

static mach_port_t g_exc_port = MACH_PORT_NULL;
static pthread_once_t g_exc_once = PTHREAD_ONCE_INIT;
static __thread uint64_t t_fault_pc;

__attribute__((used, noinline)) static void gd_exc_recover(uint64_t exc, uint64_t addr, uint64_t pc) {
    t_fault_sig = 100 + (int)exc;     // 100 + EXC_*: a Mach exception, not a signal
    t_fault_addr = addr;
    t_fault_pc = pc;
    if (t_jb) siglongjmp(*t_jb, 2);
    abort();
}

static void *exc_loop(void *arg) {
    (void)arg;
    for (;;) {
        exc_req_t req; memset(&req, 0, sizeof req);
        if (mach_msg(&req.head, MACH_RCV_MSG, 0, sizeof req, g_exc_port, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL) != KERN_SUCCESS) continue;
        kern_return_t ret = KERN_FAILURE;
        mach_port_t th = req.thread.name;
        arm_thread_state64_t st; mach_msg_type_number_t cnt = ARM_THREAD_STATE64_COUNT;
        if (thread_get_state(th, ARM_THREAD_STATE64, (thread_state_t)&st, &cnt) == KERN_SUCCESS) {
            uint64_t pc = (uint64_t)arm_thread_state64_get_pc(st);
            uint64_t sp = ((uint64_t)arm_thread_state64_get_sp(st) - 512) & ~15ull;
            st.__x[0] = (uint64_t)req.exception;
            st.__x[1] = req.code_count > 1 ? (uint64_t)req.code[1] : 0;
            st.__x[2] = pc;
            arm_thread_state64_set_sp(st, sp);
            arm_thread_state64_set_pc_fptr(st, (void *)gd_exc_recover);
            if (thread_set_state(th, ARM_THREAD_STATE64, (thread_state_t)&st, cnt) == KERN_SUCCESS) ret = KERN_SUCCESS;
        }
        mach_port_deallocate(mach_task_self(), req.thread.name);
        mach_port_deallocate(mach_task_self(), req.task.name);
        exc_rep_t rep; memset(&rep, 0, sizeof rep);
        rep.head.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(req.head.msgh_bits), 0);
        rep.head.msgh_remote_port = req.head.msgh_remote_port;
        rep.head.msgh_size = sizeof rep;
        rep.head.msgh_id = req.head.msgh_id + 100;
        rep.ndr = NDR_record;
        rep.ret = ret;
        mach_msg(&rep.head, MACH_SEND_MSG, sizeof rep, 0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    }
    return NULL;
}

static void exc_setup(void) {
    mach_port_t p = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &p) != KERN_SUCCESS) return;
    if (mach_port_insert_right(mach_task_self(), p, p, MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS) return;
    pthread_t t;
    g_exc_port = p;
    if (pthread_create(&t, NULL, exc_loop, NULL) != 0) { g_exc_port = MACH_PORT_NULL; return; }
    pthread_detach(t);
}

static void exc_guard_this_thread(void) {
    pthread_once(&g_exc_once, exc_setup);
    if (g_exc_port == MACH_PORT_NULL) return;
    mach_port_t self = mach_thread_self();
    thread_set_exception_ports(self, EXC_MASK_BAD_ACCESS | EXC_MASK_BAD_INSTRUCTION | EXC_MASK_ARITHMETIC | EXC_MASK_BREAKPOINT,
                               g_exc_port, (exception_behavior_t)(EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES), ARM_THREAD_STATE64);
    mach_port_deallocate(mach_task_self(), self);
}

typedef struct { uint8_t *rx; int sig; uint64_t addr, pc; uint64_t got; } selftest_t;
static void *selftest_thread(void *arg) {
    selftest_t *t = arg;
    exc_guard_this_thread();
    sigjmp_buf jb;
    if (sigsetjmp(jb, 1) == 0) {
        t_jb = &jb;
        t->got = ((uint64_t (*)(void))(void *)t->rx)();
        t_jb = NULL;
    } else {
        t_jb = NULL;
        t->sig = t_fault_sig; t->addr = t_fault_addr; t->pc = t_fault_pc;
    }
    return NULL;
}
static void install_handlers(void);
// Two instructions (mov w0, #42; ret) written through the alias and run at rx, on a guarded thread
static int exec_selftest(uint8_t *rx, uint8_t *rw, char *err, size_t el) {
    pthread_once(&g_handlers_once, install_handlers);
    P32(rw, 0, 0x52800540u);
    P32(rw, 4, 0xD65F03C0u);
    sys_dcache_flush(rw, 8);
    sys_icache_invalidate(rx, 8);
    selftest_t t = { rx, 0, 0, 0, 0 };
    pthread_t th;
    if (pthread_create(&th, NULL, selftest_thread, &t) != 0) { snprintf(err, el, "self-test thread failed"); return -1; }
    pthread_join(th, NULL);
    if (t.sig) { snprintf(err, el, "self-test faulted (%s %d at %llx)", t.sig >= 100 ? "Mach exception" : "signal",
                          t.sig >= 100 ? t.sig - 100 : t.sig, (unsigned long long)t.addr); return -1; }
    if (t.got != 42) { snprintf(err, el, "self-test returned %llu instead of 42", (unsigned long long)t.got); return -1; }
    return 0;
}

static void install_handlers(void) {
    int sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE };
    for (size_t i = 0; i < sizeof sigs / sizeof sigs[0]; i++) {
        struct sigaction sa; memset(&sa, 0, sizeof sa);
        sa.sa_sigaction = on_fault; sa.sa_flags = SA_SIGINFO | SA_NODEFER;
        sigemptyset(&sa.sa_mask);
        sigaction(sigs[i], &sa, &g_old[sigs[i]]);
    }
}

// MARK: - Register x18
// Apple's kernel clears x18 whenever a thread is interrupted; the decoder keeps values there (x18.c). Its functions are
// rewritten to keep them in a slot of the thread. Which functions: everything the decoder can reach by calls, jumps and
// function addresses in its code, and what lies around it (the rest of the Oodle library, reached through tables).

#define X18_ROOM (4ull << 20)          // for the blocks, right in front of main's code
#define X18_NEAR (1ull << 20)

static pthread_key_t g_x18_key;
static uint32_t g_x18_slot;            // byte offset from the thread register, 0: not known
static pthread_once_t g_x18_once = PTHREAD_ONCE_INIT;
static void x18_slot_setup(void) {
    if (pthread_key_create(&g_x18_key, NULL) != 0) return;
    uint64_t mark = 0x5a17c0de18ull, base;
    pthread_setspecific(g_x18_key, (void *)(uintptr_t)mark);
    __asm__("mrs %0, tpidrro_el0" : "=r"(base));
    base &= ~7ull;
    if (g_x18_key > 0 && g_x18_key < 4096 && *(volatile uint64_t *)(uintptr_t)(base + (uint64_t)g_x18_key * 8) == mark) g_x18_slot = (uint32_t)g_x18_key * 8;
    pthread_setspecific(g_x18_key, NULL);
}

static uint64_t ftab_index(const ftab_t *t, uint64_t off) {   // the function holding off, t->n when there is none
    uint64_t lo = 0, hi = t->n;
    while (lo < hi) { uint64_t mid = (lo + hi) / 2; if (t->starts[mid] <= off) lo = mid + 1; else hi = mid; }
    return lo ? lo - 1 : t->n;
}

static uint64_t ftab_end(const nso_t *m, const ftab_t *t, uint64_t f) { return f + 1 < t->n ? t->starts[f + 1] : m->text_end; }

// Marks in pick (1) every function reachable from those already marked; returns how many are marked
static uint64_t x18_reach(const nso_t *m, const ftab_t *t, uint8_t *pick) {
    uint64_t *todo = malloc((t->n + 1) * 8), n = 0, count = 0;
    if (!todo) return 0;
    for (uint64_t f = 0; f < t->n; f++) if (pick[f]) todo[n++] = f;
    while (n) {
        uint64_t f = todo[--n], a = t->starts[f], e = ftab_end(m, t, f);
        count++;
        if (a + 4 <= m->text_end && W(m, a) == 0x58000050u) { pick[f] = 0; count--; continue; }   // an allocator taken over (our jump, with an address in it)
        for (uint64_t pc = a; pc + 4 <= e; pc += 4) {
            uint32_t w = W(m, pc); uint64_t to;
            if ((w & 0x7C000000u) == 0x14000000u) {                       // b / bl
                int64_t imm = w & 0x3FFFFFF; if (imm & 1 << 25) imm -= 1 << 26;
                to = (uint64_t)((int64_t)pc + imm * 4);
            } else if ((w & 0x9F000000u) == 0x90000000u && pc + 8 <= e) {  // adrp + add: the address of a function
                uint32_t w2 = W(m, pc + 4); int k = 4;
                while (k < 32 && pc + (uint64_t)k + 4 < e && !((w2 & 0xFFC00000u) == 0x91000000u && (w2 >> 5 & 31) == (w & 31))) { k += 4; w2 = W(m, pc + (uint64_t)k); }
                if ((w2 & 0xFFC00000u) != 0x91000000u || (w2 >> 5 & 31) != (w & 31)) continue;
                int64_t imm = (int64_t)((w >> 29 & 3) | (w >> 5 & 0x7FFFF) << 2); if (imm & 1 << 20) imm -= 1 << 21;
                to = (uint64_t)((int64_t)(pc & ~0xFFFull) + imm * 4096) + (w2 >> 10 & 0xFFF);
                uint64_t i = to < m->text_end ? ftab_index(t, to) : t->n;
                if (i == t->n || t->starts[i] != to) continue;
            } else continue;
            if (to >= m->text_end || (to >= a && to < e)) continue;
            uint64_t i = ftab_index(t, to);
            if (i < t->n && !pick[i]) { pick[i] = 1; todo[n++] = i; }
        }
    }
    free(todo);
    return count;
}

// Rewrites main's image; blocks: X18_ROOM bytes that will stand right in front of it. 0 when all the decoder reaches is done.
static int x18_apply(gd_t *g, nso_t *m, ftab_t *t, uint8_t *blocks, char *say, size_t sl) {
    pthread_once(&g_x18_once, x18_slot_setup);
    if (!g_x18_slot) { snprintf(say, sl, "x18 NOT replaced (no thread slot)"); return -1; }
    if (!t->starts && ftab_load(m, t) != 0) { snprintf(say, sl, "x18 NOT replaced (no function table)"); return -1; }
    uint8_t *pick = calloc(t->n + 1, 1);
    uint64_t entry[4] = { g->f_dec, g->f_some, g->f_msn, g->f_create };
    if (!pick) { snprintf(say, sl, "x18 NOT replaced (no memory)"); return -1; }
    for (int i = 0; i < 4; i++) { uint64_t f = entry[i] ? ftab_index(t, entry[i]) : t->n; if (f < t->n) pick[f] = 1; }
    uint64_t reached = x18_reach(m, t, pick), mid = g->f_dec ? g->f_dec : g->f_some;
    // 1: the decoder itself; 2: what it reaches elsewhere in main (error paths) and its neighbours
    uint8_t *rest = calloc(t->n + 1, 1);
    x18_stats a, b;
    int rc = rest ? 0 : -1;
    for (uint64_t f = 0; rest && f < t->n; f++) {
        uint64_t s = t->starts[f];
        int near_it = s + X18_NEAR > mid && s < mid + X18_NEAR;
        rest[f] = near_it ? !pick[f] && s + 4 <= m->text_end && W(m, s) != 0x58000050u : pick[f];
        if (!near_it) pick[f] = 0;
    }
    int64_t at = -(int64_t)X18_ROOM;
    if (!rc) rc = x18_rewrite(m->img, m->text_end, t->starts, t->n, pick, blocks, at, X18_ROOM, 0xD53BD060u, g_x18_slot, &a);
    if (!rc) rc = x18_rewrite(m->img, m->text_end, t->starts, t->n, rest, blocks + a.used, at + (int64_t)a.used, X18_ROOM - a.used, 0xD53BD060u, g_x18_slot, &b);
    if (!rc) snprintf(say, sl, "x18 replaced in %u functions of the decoder (%u places), %u left%s%s; elsewhere %u (%u), %u left; %llu reached",
                      a.functions, a.sites, a.skipped, a.skipped ? ": main+" : "", a.skipped ? a.first_skipped : "",
                      b.functions, b.sites, b.skipped, (unsigned long long)reached);
    else snprintf(say, sl, "x18 NOT replaced (disassembler or memory)");
    free(rest);
    free(pick);
    return rc == 0 && !a.skipped ? 0 : -1;
}

// MARK: - Open

static void gd_free(gd_t *g) {
    if (!g) return;
    for (int i = 0; i < g->nimports; i++) free(g->imports[i]);
    free(g->imports);
    guarded_unmap(g->heap, g->heap_size);
    for (int i = 0; i < MAX_LANES; i++) if (g->lane[i]) { guarded_unmap(g->lane[i]->heap, g->lane[i]->heap_size); free(g->lane[i]); }
    region_put(&g->r);
    pthread_mutex_destroy(&g->lock);
    pthread_mutex_destroy(&g->lane_lock);
    pthread_cond_destroy(&g->lane_free);
    free(g);
}

__attribute__((visibility("default"))) void nspios_gamedec_close(void *h) { gd_free(h); }

__attribute__((visibility("default"))) const char *nspios_gamedec_info(void *h) { return h ? ((gd_t *)h)->desc : ""; }

#undef FAIL
#define FAIL(...) do { snprintf(err, el, __VA_ARGS__); goto fail; } while (0)

__attribute__((visibility("default"))) void *nspios_gamedec_open(const char *main_path, char *err, size_t el) {
    pthread_once(&g_handlers_once, install_handlers);
    nso_t n; ftab_t ft = { 0 };
    gd_t *g = NULL;
    tracef("open %s", main_path);
    if (nso_load(&n, main_path, err, el) != 0) { tracef("failed: %s", err); return NULL; }
    tracef("main loaded: %llu MB image, %llu relocations, %llu symbols", (unsigned long long)(n.size >> 20),
           (unsigned long long)n.nrel, (unsigned long long)n.nsym);
    g = calloc(1, sizeof *g);
    pthread_mutex_init(&g->lock, NULL);
    pthread_mutex_init(&g->lane_lock, NULL);
    pthread_cond_init(&g->lane_free, NULL);

    // The decoder
    uint64_t lz5 = nso_export(&n, "LZ5_decompress_safe");
    locate_t L; memset(&L, 0, sizeof L);
    if (lz5) { g->kind = 3; g->f_dec = lz5; }
    else {
        if (ftab_load(&n, &ft) != 0) FAIL("main's .eh_frame_hdr cannot be read, so its functions cannot be told apart");
        locate_run(&n, &ft, &L);
        if (L.dec) {
            if (L.some && !calls(&n, &ft, L.dec, L.some)) FAIL("OodleLZ_Decompress (main+%llx) does not call DecodeSome (main+%llx): the two rules disagree",
                                                              (unsigned long long)L.dec, (unsigned long long)L.some);
            g->kind = 1; g->f_dec = L.dec;
        } else if (L.some && L.msn && L.create) {
            g->kind = 2; g->f_some = L.some; g->f_msn = L.msn; g->f_create = L.create;
        } else if (L.n_dec == -1 && L.n_some == -1) {
            FAIL("main links no Oodle (neither \"OodleLZ_Decompress\" nor Oodle's error messages are in it)");
        } else {
            FAIL("no unique Oodle decoder in main: OodleLZ_Decompress %d, DecodeSome %d, MemorySizeNeeded %d, Create %d candidate(s)",
                 L.n_dec, L.n_some, L.n_msn, L.n_create);
        }
    }

    tracef("decoder: kind %d at main+%llx", g->kind, (unsigned long long)(g->kind == 2 ? g->f_some : g->f_dec));
    // Layout: [import stubs | text] (code part, RX) [rodata, data, bss | TLS page] (data part, RW) -- text ends where the
    // code part ends, so main's data lands at its own offset behind it while nothing is mapped over prepared memory
    g->image_size = ROUND16(n.size);
    g->text_pages = ROUND16(n.text_end);
    if (n.data_off < g->text_pages) FAIL("main's data starts inside its last code page (data at %llx, code ends at %llx)",
                                          (unsigned long long)n.data_off, (unsigned long long)n.text_end);
    // imports: one stub per undefined symbol
    int *imp_of_sym = calloc(n.nsym ? n.nsym : 1, sizeof(int));
    g->imports = calloc(n.nsym + 1, sizeof(char *));
    for (uint64_t i = 0; i < n.nrel; i++) {
        reloc_t *r = &n.rel[i];
        if (r->sym < 0 || n.syms[r->sym].shndx != 0) continue;
        if (!imp_of_sym[r->sym]) { g->imports[g->nimports] = strdup(n.syms[r->sym].name); imp_of_sym[r->sym] = ++g->nimports; }
    }
    uint64_t stub_bytes = (uint64_t)(g->nimports + 1) * 24;
    uint64_t code_need = ROUND16(stub_bytes) + X18_ROOM + g->text_pages, data_need = g->image_size - g->text_pages + PAGE16;
    g->stub_off = 0;                   // from the code part's start
    g->tls_off = g->image_size;        // from main's base
    tracef("asking for %llu MB of executable memory + %llu MB data (%s)", (unsigned long long)(code_need >> 20),
           (unsigned long long)(data_need >> 20), g_pool_state == 1 ? "prepared JIT region" : g_script ? "StikDebug script, brk #0xf00d" : "mprotect");
    if (region_get(&g->r, code_need, data_need, err, el) != 0) { free(imp_of_sym); goto fail; }
    uint8_t *rx = g->r.rx;
    g->base = (uint64_t)(uintptr_t)rx + g->r.size - g->text_pages;
    uint64_t base = g->base;
    uint64_t rw_off = (uint64_t)(uintptr_t)g->r.rw - (uint64_t)(uintptr_t)rx;   // code part: address + rw_off is writable
    tracef("executable memory at %p (writable alias %p), main at %llx", (void *)rx, (void *)g->r.rw, (unsigned long long)base);

    // relocations against the executable address
    for (uint64_t i = 0; i < n.nrel; i++) {
        reloc_t *r = &n.rel[i]; uint64_t v;
        if (r->type == R_RELATIVE) v = base + (uint64_t)r->addend;
        else if (n.syms[r->sym].shndx != 0) v = base + n.syms[r->sym].value + (uint64_t)r->addend;
        else {
            void *f = import_for(n.syms[r->sym].name);
            v = f ? (uint64_t)(uintptr_t)f + (uint64_t)r->addend
                  : (uint64_t)(uintptr_t)rx + g->stub_off + (uint64_t)(imp_of_sym[r->sym] - 1) * 24 + (uint64_t)r->addend;
        }
        P64(n.img, r->off, v);
    }
    free(imp_of_sym);
    // main's own allocators: taken over (ldr x16, #8; br x16; .quad ours)
    char taken[256] = "";
    for (size_t i = 0; i < sizeof k_taken / sizeof k_taken[0]; i++) {
        uint64_t at = nso_export(&n, k_taken[i]);
        if (!at || at + 16 > n.text_end) continue;
        P32(n.img, at, 0x58000050u); P32(n.img, at + 4, 0xD61F0200u); P64(n.img, at + 8, (uint64_t)(uintptr_t)import_for(k_taken[i]));
        if (strlen(taken) + strlen(k_taken[i]) + 3 < sizeof taken) { if (*taken) strcat(taken, " / "); strcat(taken, k_taken[i]); }
    }
    // Oodle's printf plugin: off (see printf_scan)
    char quiet[96] = "";
    if (g->kind == 1 || g->kind == 2) {
        uint64_t strs[16]; int ns = strs_containing(&n, "oodlelzcompressors.cpp", strs, 16);
        int64_t slot = -1; int hits = 0;
        if (ns) {
            uint64_t fs = 0, fe = 0;
            fspan(&n, &ft, g->kind == 1 ? g->f_dec : g->f_some, &fs, &fe);
            hits = printf_scan(&n, base, fs, fe, strs, ns, &slot);
            if (hits == 0) hits = printf_scan(&n, base, 0, n.text_end, strs, ns, &slot);
        }
        if (hits > 0 && slot >= 0) {
            P64(n.img, (uint64_t)slot, 0);
            snprintf(quiet, sizeof quiet, "; Oodle printf plugin silenced at main+%llx", (unsigned long long)slot);
        } else {
            snprintf(quiet, sizeof quiet, "; Oodle printf plugin NOT silenced (%s)", hits < 0 ? "disagreeing sites" : ns ? "not found" : "no oodlelzcompressors.cpp");
        }
        tracef("%s", quiet + 2);
    }
    // Horizon-only instructions in the code: TLS reads → our zeroed TLS page, TLS writes → nop, svc → udf
    uint64_t tls = base + g->tls_off;
    int tls_fix = 0, svc_fix = 0;
    for (uint64_t pc = 0; pc + 4 <= n.text_end; pc += 4) {
        uint32_t w = U32(n.img, pc);
        uint32_t rt = w & 31;
        if ((w & ~31u) == 0xD53BD060u || (w & ~31u) == 0xD53BD040u) {   // mrs xT, tpidrro_el0 / tpidr_el0
            int64_t delta = (int64_t)((tls & ~0xFFFull) - ((base + pc) & ~0xFFFull)) >> 12;
            uint32_t immlo = (uint32_t)(delta & 3), immhi = (uint32_t)((delta >> 2) & 0x7FFFF);
            P32(n.img, pc, 0x90000000u | immlo << 29 | immhi << 5 | rt);       // adrp xT, tls
            tls_fix++;
        } else if ((w & ~31u) == 0xD51BD040u) {                             // msr tpidr_el0, xT
            P32(n.img, pc, 0xD503201Fu); tls_fix++;                        // nop
        } else if ((w & 0xFFE0001Fu) == 0xD4000001u) {                     // svc #imm
            P32(n.img, pc, (w >> 5) & 0xFFFF); svc_fix++;                  // udf #imm
        }
    }

    uint8_t *blocks = calloc(1, X18_ROOM);
    char x18[256] = "x18 NOT replaced (no memory)";
    int steady = blocks && x18_apply(g, &n, &ft, blocks, x18, sizeof x18) == 0;
    const char *most = getenv("NSPIOS_DECODER_LANES");   // fewer after a build that did not end (ue_split.py)
    g->lanes = most && atoi(most) > 0 && atoi(most) < MAX_LANES ? atoi(most) : MAX_LANES;
    if (!steady && g->lanes > 2) g->lanes = 2;
    tracef("%s; up to %d file(s) at once", x18, g->lanes);

    // Copy into place: text and stubs through the writable alias, data, bss and TLS directly
    uint8_t *text_w = (uint8_t *)(uintptr_t)(base + rw_off);
    uint8_t *data = (uint8_t *)(uintptr_t)(base + g->text_pages);
    memcpy(text_w, n.img, g->text_pages < n.size ? g->text_pages : n.size);
    if (blocks) memcpy(text_w - X18_ROOM, blocks, X18_ROOM);
    free(blocks);
    if (n.size < g->text_pages) memset(text_w + n.size, 0, g->text_pages - n.size);
    uint64_t dlen = n.size > g->text_pages ? n.size - g->text_pages : 0;
    if (dlen) memcpy(data, n.img + g->text_pages, dlen);
    memset(data + dlen, 0, g->image_size - g->text_pages - dlen + PAGE16);   // bss and the TLS page
    uint8_t *stubs = g->r.rw + g->stub_off;
    for (int i = 0; i < g->nimports; i++) {
        uint8_t *s = stubs + (uint64_t)i * 24;
        P32(s, 0, 0xD2800009u | ((uint32_t)i & 0xFFFF) << 5);   // movz x9, #i
        P32(s, 4, 0x58000071u);                                 // ldr x17, #12
        P32(s, 8, 0xD61F0220u);                                 // br x17
        P32(s, 12, 0xD503201Fu);                                // nop
        P64(s, 16, (uint64_t)(uintptr_t)nspios_gd_unknown_tramp);
    }
    if (g->r.script) {
        sys_dcache_flush(stubs, ROUND16(stub_bytes));
        sys_dcache_flush(text_w - X18_ROOM, X18_ROOM + g->text_pages);
    } else {
        if (mprotect(rx, g->r.size, PROT_READ | PROT_EXEC) != 0 || !is_executable(rx))
            FAIL("this device does not let the code run (TXM): start JIT from NSPiOS so StikDebug loads its iOS 26 script");
    }
    tracef("code in place");
    sys_icache_invalidate(rx, ROUND16(stub_bytes));
    sys_icache_invalidate((void *)(uintptr_t)(base - X18_ROOM), X18_ROOM + g->text_pages);

    // Heap: 1 GB reserved, pages come when touched
    g->heap_size = 1ull << 30;
    g->heap = guarded_map(g->heap_size);
    if (!g->heap) FAIL("the decoder's heap cannot be reserved");
    g->scratch_size = 16ull << 20;
    t_gd = g;
    g->scratch = heap_alloc(g, g->scratch_size, 64);
    t_gd = NULL;
    g->mark = g->brk;

    const char *what = g->kind == 3 ? "LZ5_decompress_safe" : g->kind == 1 ? "OodleLZ_Decompress" : "OodleLZDecoder MemorySizeNeeded / Create / DecodeSome";
    uint64_t at = g->kind == 2 ? g->f_some : g->f_dec;
    snprintf(g->desc, sizeof g->desc, "%s at main+%llx, run natively (%s JIT, %d import(s)%s%s, %d TLS / %d svc instruction(s) adapted%s; %s; up to %d at once)",
             what, (unsigned long long)at, g->r.script ? "StikDebug iOS 26" : "debugger", g->nimports,
             *taken ? "; main's own allocators taken over: " : "", taken, tls_fix, svc_fix, quiet, x18, g->lanes);
    tracef("ready: %s", g->desc);
    free(ft.starts);
    nso_free(&n);
    return g;
fail:
    tracef("failed: %s", err);
    free(ft.starts);
    nso_free(&n);
    gd_free(g);
    return NULL;
}

// MARK: - Decode

typedef uint64_t (*fn2_t)(uint64_t, uint64_t);
typedef uint64_t (*fn4_t)(uint64_t, uint64_t, uint64_t, uint64_t);
typedef uint64_t (*fn12_t)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t);
typedef uint64_t (*fn14_t)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t);

typedef struct {
    gd_t *g; const uint8_t *comp; uint64_t clen; uint8_t *raw; uint64_t rlen; int legacy;
    int64_t got; char *err; size_t el;
} job_t;

static int64_t run_api(gd_t *g, uint64_t c, int64_t cl, uint64_t r, int64_t rl) {
    uint64_t base = g->base;
    if (g->need == 0) {
        g->need = (int)(uint32_t)((fn2_t)(base + g->f_msn))((uint64_t)-1, (uint64_t)-1);
        if (g->need <= 0 || (uint64_t)g->need + 64 > g->scratch_size) return -2;
    }
    uint64_t dec = ((fn4_t)(base + g->f_create))((uint64_t)-1, (uint64_t)rl, g->scratch, (uint64_t)g->need + 64);
    if (!dec) return -3;
    uint64_t outp = heap_alloc(g, 16, 16);
    if (!outp) return -6;
    int64_t pos = 0, cpos = 0; int rounds = 0;
    while (pos < rl) {
        memset((void *)(uintptr_t)outp, 0, 16);
        uint32_t ok = (uint32_t)((fn12_t)(base + g->f_some))(dec, outp, r, (uint64_t)pos, (uint64_t)rl, (uint64_t)(rl - pos),
                                                             c + (uint64_t)cpos, (uint64_t)(cl - cpos), 1, 0, 0, 3);
        if (!ok) return -4;
        int32_t done, used; memcpy(&done, (void *)(uintptr_t)outp, 4); memcpy(&used, (void *)(uintptr_t)(outp + 4), 4);
        if (done <= 0 || used < 0 || cpos + used > cl || ++rounds > 1000000) return -5;
        pos += done; cpos += used;
    }
    return pos;
}

__attribute__((noinline)) static void decode_one(job_t *j) {   // on a guarded thread with a stack of its own
    gd_t *g = j->g;
    sigjmp_buf jb;
    t_gd = g; t_unknown = 0; t_fault_sig = 0; t_fault_pc = 0;
    g->brk = g->mark;
    uint64_t c = heap_alloc(g, j->clen ? j->clen : 1, 16), r = heap_alloc(g, j->rlen + 0x10000, 16);
    if (!c || !r) { snprintf(j->err, j->el, "the decoder's heap is full (%llu → %llu bytes)", (unsigned long long)j->clen, (unsigned long long)j->rlen); j->got = -7; goto out; }
    memcpy((void *)(uintptr_t)c, j->comp, j->clen);
    uint64_t base = g->base;
    int why = sigsetjmp(jb, 1);
    if (why == 0) {
        t_jb = &jb;
        if (g->kind == 3) {
            j->got = j->clen > 0x7fffffff || j->rlen > 0x7fffffff ? -1
                   : (int32_t)(uint32_t)((fn4_t)(base + g->f_dec))(c, r, j->clen, j->rlen);
        } else if (g->kind == 1) {
            // fuzzSafe (0 for a legacy LZNA stream), no CRC check, silent, single-threaded (threadPhase 3)
            j->got = (int64_t)((fn14_t)(base + g->f_dec))(c, j->clen, r, j->rlen, j->legacy ? 0 : 1, 0, 0, 0, 0, 0, 0,
                                                          g->scratch, g->scratch_size, 3);
        } else {
            j->got = run_api(g, c, (int64_t)j->clen, r, (int64_t)j->rlen);
        }
        t_jb = NULL;
        if (j->got == (int64_t)j->rlen) memcpy(j->raw, (void *)(uintptr_t)r, j->rlen);
    } else {
        t_jb = NULL;
        j->got = -8;
        if (why == 3) {
            uint64_t i = t_unknown ? t_unknown - 1 : 0;
            snprintf(j->err, j->el, "the decoder called an import this tool does not implement: %s",
                     i < (uint64_t)g->nimports ? g->imports[i] : "?");
        } else {
            uint64_t a = t_fault_addr, pc = t_fault_pc;
            char where[64] = "";
            if (pc >= base && pc < base + g->image_size) snprintf(where, sizeof where, ", code at main+%llx", (unsigned long long)(pc - base));
            if (t_fault_sig >= 100)
                snprintf(j->err, j->el, "the decoder crashed (Mach exception %d, address %#llx%s)", t_fault_sig - 100,
                         (unsigned long long)a, where);
            else
                snprintf(j->err, j->el, "the decoder crashed (signal %d at %#llx%s)", t_fault_sig, (unsigned long long)a,
                         a >= base && a < base + g->image_size ? ", inside main" : "");
        }
    }
out:
    g->brk = g->mark;
    t_gd = NULL;
}

static void *decode_thread(void *arg) {
    exc_guard_this_thread();
    decode_one(arg);
    return NULL;
}

// One block: the decoded length (== rlen on success), or a negative value with err set.
__attribute__((visibility("default"))) int64_t nspios_gamedec_decode(void *h, const uint8_t *comp, uint64_t clen, uint8_t *raw,
                                                                    uint64_t rlen, int legacy, char *err, size_t el) {
    gd_t *g = h;
    if (!g) { snprintf(err, el, "no decoder"); return -1; }
    if (err && el) err[0] = 0;
    if (clen > (1ull << 32) || rlen > (1ull << 32)) { snprintf(err, el, "request too large"); return -1; }
    job_t j = { g, comp, clen, raw, rlen, legacy, -1, err, el };
    static uint64_t blocks, bad;
    uint64_t no = ++blocks;
    trace_cur("block #%llu: %llu -> %llu bytes%s, running", (unsigned long long)no, (unsigned long long)clen,
              (unsigned long long)rlen, legacy ? " (LZNA)" : "");
    // A failed block is run again: where x18 could not be replaced (x18_apply), a block can fail because the thread was
    // interrupted and decode on another try. Up to three more tries; the trace counts them.
    static uint64_t retried, rescued;
    int tries = 0;
    pthread_mutex_lock(&g->lock);
    for (;;) {
        if (err && el) err[0] = 0;
        j.got = -1;
        pthread_attr_t at; pthread_attr_init(&at);
        pthread_attr_setstacksize(&at, 64u << 20);   // the game's code expects a Switch-sized stack
        pthread_t th;
        if (pthread_create(&th, &at, decode_thread, &j) != 0) { pthread_attr_destroy(&at); pthread_mutex_unlock(&g->lock); snprintf(err, el, "no thread"); return -1; }
        pthread_attr_destroy(&at);
        pthread_join(th, NULL);
        if (j.got == (int64_t)rlen || tries >= 3) break;
        if (err && el && strstr(err, "does not implement")) break;   // the same every time
        if (tries++ == 0) retried++;
    }
    if (tries && j.got == (int64_t)rlen) rescued++;
    pthread_mutex_unlock(&g->lock);
    if (j.got != (int64_t)rlen && err && el && !err[0]) snprintf(err, el, "the decoder returned %lld", (long long)j.got);
    if (j.got != (int64_t)rlen) { if (++bad <= 20) tracef("block #%llu failed after %d tries: %s", (unsigned long long)no, tries + 1, err ? err : "?"); }
    else if (tries && rescued <= 10) tracef("block #%llu ok on try %d (%llu bytes)", (unsigned long long)no, tries + 1, (unsigned long long)rlen);
    else if (no <= 3) tracef("block #%llu ok (%llu bytes)", (unsigned long long)no, (unsigned long long)rlen);
    trace_cur("block #%llu done, %llu failed so far; %llu tried again, %llu of them decoded then", (unsigned long long)no,
              (unsigned long long)bad, (unsigned long long)retried, (unsigned long long)rescued);
    return j.got;
}

// MARK: - Many blocks at once
// An Unreal pak is hundreds of thousands of 64 KB blocks. One request per block, one at a time, keeps a single core busy
// for a long time. Here a whole file's blocks are read and decoded in one call, and several calls run side by side: each
// takes a lane, which shares main's code and data and has a heap and scratch memory of its own (the engine calls the same
// function from many threads too). A failure is only reported: the caller then takes the way above, block by block.

#define LANE_HEAP (96ull << 20)
#define LANE_BLOCK (24ull << 20)   // larger blocks go block by block

typedef struct { uint64_t off, clen, rlen, stored; } block_t;
typedef struct { gd_t *lane; int fd; const block_t *b; uint64_t n; uint8_t *out; int64_t done; char err[256]; } batch_t;

static int lane_take(gd_t *g) {
    int k = -1;
    pthread_mutex_lock(&g->lane_lock);
    for (;;) {
        for (int i = 0; i < g->lanes; i++) if (!g->lane_busy[i]) { k = i; g->lane_busy[i] = 1; break; }
        if (k >= 0) break;
        pthread_cond_wait(&g->lane_free, &g->lane_lock);
    }
    pthread_mutex_unlock(&g->lane_lock);
    if (g->lane[k]) return k;
    gd_t *l = calloc(1, sizeof *l);
    uint8_t *heap = l ? guarded_map(LANE_HEAP) : NULL;
    if (!heap) {
        free(l);
        pthread_mutex_lock(&g->lane_lock);
        g->lane_busy[k] = 0; pthread_cond_signal(&g->lane_free);
        pthread_mutex_unlock(&g->lane_lock);
        return -1;
    }
    l->base = g->base; l->image_size = g->image_size; l->kind = g->kind;
    l->f_dec = g->f_dec; l->f_some = g->f_some; l->f_msn = g->f_msn; l->f_create = g->f_create;
    l->imports = g->imports; l->nimports = g->nimports;
    l->heap = heap; l->heap_size = LANE_HEAP; l->scratch_size = g->scratch_size;
    l->scratch = heap_alloc(l, l->scratch_size, 64);
    l->mark = l->brk;
    g->lane[k] = l;
    return k;
}

static void lane_give(gd_t *g, int k) {
    pthread_mutex_lock(&g->lane_lock);
    g->lane_busy[k] = 0;
    pthread_cond_signal(&g->lane_free);
    pthread_mutex_unlock(&g->lane_lock);
}

static int read_all(int fd, uint8_t *to, uint64_t n, uint64_t off) {
    while (n) {
        ssize_t k = pread(fd, to, n, (off_t)off);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return -1;
        to += k; off += (uint64_t)k; n -= (uint64_t)k;
    }
    return 0;
}

static void *batch_thread(void *arg) {
    batch_t *t = arg;
    exc_guard_this_thread();
    uint64_t most = 0;
    for (uint64_t i = 0; i < t->n; i++) if (!t->b[i].stored && t->b[i].clen > most) most = t->b[i].clen;
    uint8_t *comp = malloc(most ? most : 1), *out = t->out;
    if (!comp) { snprintf(t->err, sizeof t->err, "no memory"); return NULL; }
    for (uint64_t i = 0; i < t->n; i++) {
        const block_t *b = &t->b[i];
        if (read_all(t->fd, b->stored ? out : comp, b->stored ? b->rlen : b->clen, b->off) != 0) {
            snprintf(t->err, sizeof t->err, "read error at %#llx", (unsigned long long)b->off); break;
        }
        if (!b->stored) {
            job_t j = { t->lane, comp, b->clen, out, b->rlen, 0, -1, t->err, sizeof t->err };
            for (int tries = 0; tries < 4; tries++) {   // again: see nspios_gamedec_decode
                j.got = -1; t->err[0] = 0;
                decode_one(&j);
                if (j.got == (int64_t)b->rlen) break;
            }
            if (j.got != (int64_t)b->rlen) {
                if (!t->err[0]) snprintf(t->err, sizeof t->err, "the decoder returned %lld", (long long)j.got);
                break;
            }
        }
        out += b->rlen;
        t->done++;
    }
    free(comp);
    return NULL;
}

// n blocks of the open file, decoded one after the other into out (the sum of all rlen). Blocks decoded; less than n: err says why.
__attribute__((visibility("default"))) int64_t nspios_gamedec_blocks(void *h, int fd, const uint64_t *table, uint64_t n, uint8_t *out,
                                                                    char *err, size_t el) {
    gd_t *g = h;
    const block_t *b = (const block_t *)table;
    if (err && el) err[0] = 0;
    if (!g) return -1;
    for (uint64_t i = 0; i < n; i++)
        if (!b[i].stored && (b[i].clen > LANE_BLOCK || b[i].rlen > LANE_BLOCK)) { snprintf(err, el, "block too large"); return -1; }
    int k = lane_take(g);
    if (k < 0) { snprintf(err, el, "no memory for a decoder lane"); return -1; }
    batch_t t = { g->lane[k], fd, b, n, out, 0, "" };
    pthread_attr_t at; pthread_attr_init(&at);
    pthread_attr_setstacksize(&at, 64u << 20);
    pthread_t th;
    int rc = pthread_create(&th, &at, batch_thread, &t);
    pthread_attr_destroy(&at);
    if (rc == 0) pthread_join(th, NULL);
    lane_give(g, k);
    if (rc != 0) { snprintf(err, el, "no thread"); return -1; }
    if (t.done != (int64_t)n) {
        static _Atomic int told;
        if (told++ < 20) tracef("batch of %llu blocks stopped at block %lld: %s", (unsigned long long)n, (long long)t.done, t.err);
        snprintf(err, el, "%s", t.err);
    }
    return t.done;
}
