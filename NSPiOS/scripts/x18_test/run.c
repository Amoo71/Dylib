// run slot: prints the byte offset of the thread's own slot.  run <code> <entry offset> <threads> <seconds>: calls the code over
// and over in several threads and counts wrong answers. On Linux a timer signal clears x18, as Apple's kernel does.
#define _GNU_SOURCE
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <setjmp.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
typedef uint64_t (*guest_t)(uint8_t *, uint64_t, uint64_t);
#define SIZE 4096
static guest_t G; static uint64_t want; static double secs;
static _Atomic long calls, wrong, crashed;
static __thread sigjmp_buf jb;
static void fault(int s) { (void)s; siglongjmp(jb, 1); }
#ifdef __APPLE__
#include <libkern/OSCacheControl.h>
static pthread_key_t key;
#else
#include <ucontext.h>
static __thread uint64_t own;
static void clear18(int s, siginfo_t *i, void *u) { (void)s; (void)i; ((ucontext_t *)u)->uc_mcontext.regs[18] = 0; }
#endif
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (double)t.tv_sec + (double)t.tv_nsec / 1e9; }
static uint64_t once(uint8_t *b) {
    uint64_t x = 88172645463325252ull;
    for (int i = 0; i < SIZE * 4 / 8; i++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; memcpy(b + i * 8, &x, 8); }
    for (int i = 0; i < 24; i++) { float f = (float)i; memcpy(b + SIZE + 1024 + SIZE + i * 4, &f, 4); }
    return G(b, SIZE, 20);
}
static void *work(void *a) {
    (void)a; double t = now();
    while (now() - t < secs) {
        uint8_t *m = mmap(NULL, 1 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), *b = m + (1 << 19);
        if (sigsetjmp(jb, 1) == 0) { if (once(b) != want) wrong++; } else crashed++;
        calls++;
        munmap(m, 1 << 20);
    }
    return NULL;
}
extern uint64_t guest(uint8_t *, uint64_t, uint64_t);
int main(int c, char **v) {
#ifdef __APPLE__
    pthread_key_create(&key, NULL);
    long slot = (long)key * 8;
#else
    long slot = (long)((char *)&own - (char *)__builtin_thread_pointer());
#endif
    if (c < 5) { printf("%ld\n", slot); return 0; }
    static uint8_t buf[SIZE * 8];
    G = guest; want = once(buf);                 // the same code, built here: without x18
    FILE *f = fopen(v[1], "rb"); fseek(f, 0, SEEK_END); size_t n = (size_t)ftell(f); rewind(f);
    uint8_t *x = mmap(NULL, n + 0x4000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (fread(x, 1, n, f) != n || mprotect(x, n + 0x4000, PROT_READ | PROT_EXEC)) { perror("code"); return 2; }
#ifdef __APPLE__
    sys_icache_invalidate(x, n);
#else
    __builtin___clear_cache((char *)x, (char *)x + n);
    struct sigaction s = { .sa_sigaction = clear18, .sa_flags = SA_SIGINFO | SA_RESTART }; sigaction(SIGPROF, &s, NULL);
#endif
    G = (guest_t)(void *)(x + strtoull(v[2], 0, 0));
    signal(SIGSEGV, fault); signal(SIGBUS, fault); signal(SIGILL, fault);
    pthread_t t[32]; int k = atoi(v[3]); secs = atof(v[4]);
    for (int i = 0; i < k; i++) pthread_create(&t[i], NULL, work, NULL);
#ifndef __APPLE__
    for (double e = now() + secs; now() < e; usleep(100)) for (int i = 0; i < k; i++) pthread_kill(t[i], SIGPROF);
#endif
    for (int i = 0; i < k; i++) pthread_join(t[i], NULL);
    printf("%ld calls, %ld wrong answers, %ld crashes\n", calls, wrong, crashed);
    return wrong || crashed ? 1 : 0;
}
