// The system's Metal cache: its limit, whether another folder can be set while running, and whether a compiled library can be kept as data of our own
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <dlfcn.h>
static NSString *cacheDir(void) { char b[1024] = ""; confstr(_CS_DARWIN_USER_CACHE_DIR, b, sizeof b); return @(b); }
static void tree(const char *what, NSString *d) {
    NSDirectoryEnumerator *en = [NSFileManager.defaultManager enumeratorAtPath:d];
    for (NSString *f in en) if ([en.fileAttributes.fileType isEqual:NSFileTypeRegular] && [f containsString:@"librar"]) printf("%s: %s/%s %.2f MB\n", what, d.UTF8String, f.UTF8String, en.fileAttributes.fileSize / 1048576.0);
}
static NSString *metalDir(void) { return [cacheDir() stringByAppendingPathComponent:@"com.apple.metal"]; }
static NSString *src(int i, int words) {
    NSMutableString *s = [NSMutableString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nconstant uint T[%d] = {", words]; uint32_t x = 2463534242u + (uint32_t)i * 7919u;
    for (int k = 0; k < words; k++) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; [s appendFormat:@"%u,", x]; }
    [s appendFormat:@"};\nkernel void f(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = T[(i * %du) %% %du]; }\n", i + 3, words]; return s;
}
static id<MTLDevice> dev;
static id<MTLLibrary> lib(NSString *s, double *ms) {
    MTLCompileOptions *o = [MTLCompileOptions new]; o.preserveInvariance = YES; NSError *e = nil; CFAbsoluteTime a = CFAbsoluteTimeGetCurrent();
    id<MTLLibrary> l = [dev newLibraryWithSource:s options:o error:&e]; if (ms) *ms = (CFAbsoluteTimeGetCurrent() - a) * 1e3; if (!l) printf("no library: %.200s\n", e.localizedDescription.UTF8String); return l;
}
static void fill(int n, int words) {
    for (int pass = 0; pass < 2; pass++) {
        int *hits = calloc(10, sizeof *hits); CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent(); dispatch_queue_t q = dispatch_queue_create("x", 0);
        for (int part = 0; part < 10; part++) {
            dispatch_apply(n / 10, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t k) { @autoreleasepool { double t; NSString *s = src((int)k + part * (n / 10), words); lib(s, &t); dispatch_sync(q, ^{ if (t < 25) hits[part]++; }); } });
            if (!pass) { printf("%d of %d, %.0f s\n", (part + 1) * (n / 10), n, CFAbsoluteTimeGetCurrent() - t0); tree("  size", metalDir()); }
            if (CFAbsoluteTimeGetCurrent() - t0 > 700) { printf("out of time\n"); return; }
        }
        printf("pass %d: %.1f s; from the cache by tenth:", pass, CFAbsoluteTimeGetCurrent() - t0); for (int i = 0; i < 10; i++) printf(" %d", hits[i]); printf("\n"); tree("after", metalDir());
    }
}
int main(int argc, char **argv) { @autoreleasepool {
    setvbuf(stdout, 0, _IOLBF, 0); dev = MTLCreateSystemDefaultDevice();
    if (argc > 2) { fill(atoi(argv[1]), atoi(argv[2])); return 0; }
    double t; id<MTLLibrary> l = lib(src(1, 64), &t); printf("library %s, %.1f ms\n", object_getClassName(l), t);
    for (Class c = object_getClass(l); c && c != NSObject.class; c = class_getSuperclass(c)) { unsigned n; Method *m = class_copyMethodList(c, &n); printf("== %s:", class_getName(c)); for (unsigned i = 0; i < n; i++) printf(" %s", sel_getName(method_getName(m[i]))); printf("\n"); }
    id<MTLFunction> fn = [l newFunctionWithName:@"f"];
    for (Class c = object_getClass(fn); c && c != NSObject.class; c = class_getSuperclass(c)) { unsigned n; Method *m = class_copyMethodList(c, &n); printf("== %s:", class_getName(c)); for (unsigned i = 0; i < n; i++) printf(" %s", sel_getName(method_getName(m[i]))); printf("\n"); }
    unsigned dn; for (Class c = object_getClass(dev); c && c != NSObject.class; c = class_getSuperclass(c)) { Method *m = class_copyMethodList(c, &dn); for (unsigned i = 0; i < dn; i++) { const char *s = sel_getName(method_getName(m[i])); if (strcasestr(s, "cache") || strcasestr(s, "ibraryWith")) printf("dev %s %s\n", class_getName(c), s); } }
    sleep(1); tree("default", metalDir());
    // the cache file: does it hold plain metallibs?
    NSDirectoryEnumerator *en = [NSFileManager.defaultManager enumeratorAtPath:metalDir()];
    for (NSString *f in en) if ([f hasSuffix:@"libraries.data"]) {
        NSData *d = [NSData dataWithContentsOfFile:[metalDir() stringByAppendingPathComponent:f]]; const uint8_t *b = d.bytes; int k = 0;
        printf("data head:"); for (int i = 0; i < 48 && i < (int)d.length; i++) printf(" %02x", b[i]); printf("\n");
        for (NSUInteger i = 0; i + 32 < d.length && k < 6; i++) if (!memcmp(b + i, "MTLB", 4)) { uint64_t sz; memcpy(&sz, b + i + 16, 8); k++; NSError *e = nil; id<MTLLibrary> x = nil;
            if (sz && i + sz <= d.length) x = [dev newLibraryWithData:dispatch_data_create(b + i, sz, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&e];
            printf("MTLB at %lu size %llu -> %s %s\n", (unsigned long)i, sz, x ? "loads:" : "refused:", x ? [x.functionNames componentsJoinedByString:@","].UTF8String : e.localizedDescription.UTF8String); }
        printf("%d metallibs seen\n", k);
    }
    // another folder while running
    NSString *(*get)(void) = (NSString *(*)(void))dlsym(RTLD_DEFAULT, "MTLGetShaderCachePath"); void (*set)(NSString *) = (void (*)(NSString *))dlsym(RTLD_DEFAULT, "MTLSetShaderCachePath");
    printf("path now: %s\n", get ? get().UTF8String : "?");
    for (int k = 0; k < 3 && set; k++) {
        NSString *d = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"probe%d", k % 2]]; [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
        set(d); printf("set %s -> %s\n", d.UTF8String, get ? get().UTF8String : "?"); double a, b; lib(src(100 + k % 2, 64), &a); lib(src(1, 64), &b); sleep(1); printf("  own %.1f ms, known to the default folder %.1f ms\n", a, b); tree("  set", d); tree("  default", metalDir());
    }
} return 0; }
