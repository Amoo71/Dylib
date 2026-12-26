// What the system's Metal cache does with many shaders compiled from source: its size, what stays, and whether its limit can be raised
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <time.h>
static NSString *cacheDir(void) { char b[1024] = ""; confstr(_CS_DARWIN_USER_CACHE_DIR, b, sizeof b); return @(b); }
static void show(const char *what) {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *n in [fm contentsOfDirectoryAtPath:cacheDir() error:nil]) {
        if (![n containsString:@"cache_probe"] && ![n hasPrefix:@"com.apple.metal"]) continue;
        NSString *d = [cacheDir() stringByAppendingPathComponent:n]; NSDirectoryEnumerator *en = [fm enumeratorAtPath:d];
        for (NSString *f in en) if ([en.fileAttributes.fileType isEqual:NSFileTypeRegular]) printf("%s: %s/%s %.1f MB\n", what, n.UTF8String, f.UTF8String, en.fileAttributes.fileSize / 1048576.0);
    }
}
static NSString *src(int i, int lines) {
    NSMutableString *s = [NSMutableString stringWithString:@"#include <metal_stdlib>\nusing namespace metal;\nstruct C { float4 c[64]; };\nfragment float4 f(constant C &cb [[buffer(0)]], texture2d<float> t [[texture(0)]], sampler sm [[sampler(0)]], float4 p [[position]]) {\n float4 s = t.sample(sm, p.xy); float a = p.x;\n"];
    for (int k = 0; k < lines; k++) [s appendFormat:@" s.%c = fma(s.%c, cb.c[%d].%c, a) + min(s.w, cb.c[%d].y); a = max(a * s.%c, %d.25);\n", "xyzw"[k & 3], "yzwx"[k & 3], (k + i) & 63, "xyzw"[k & 3], (k * 7) & 63, "zwxy"[k & 3], i + k];
    [s appendString:@" return s; }\n"]; return s;
}
int main(int argc, char **argv) { @autoreleasepool {
    setvbuf(stdout, 0, _IOLBF, 0); int n = atoi(argv[1]), lines = atoi(argv[2]); const char *fn = argc > 3 ? argv[3] : ""; unsigned long long v = argc > 4 ? strtoull(argv[4], 0, 0) : 0;
    if (*fn) { void (*f)(unsigned long long) = (void (*)(unsigned long long))dlsym(RTLD_DEFAULT, fn); printf("%s %p (%llu)\n", fn, f, v); if (f) f(v); }
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); printf("device %s\n", dev.name.UTF8String); show("before");
    for (int pass = 0; pass < 2; pass++) {
        __block int slow = 0; __block double first = 0, last = 0; int fifth = n / 5; int *hits = calloc(5, sizeof *hits); CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent(); dispatch_queue_t q = dispatch_queue_create("x", 0);
        dispatch_apply(n, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) { @autoreleasepool {
            MTLCompileOptions *o = [MTLCompileOptions new]; o.preserveInvariance = YES; NSError *e = nil; NSString *s = src((int)i * 1000 + 7, lines); CFAbsoluteTime a = CFAbsoluteTimeGetCurrent();
            id l = [dev newLibraryWithSource:s options:o error:&e]; double t = CFAbsoluteTimeGetCurrent() - a; if (!l && !i) printf("%s\n", e.localizedDescription.UTF8String);
            dispatch_sync(q, ^{ if (t > 0.012) slow++; else hits[MIN(4, (int)i / fifth)]++; if (!i) first = t; last = t; });
        } });
        printf("pass %d: %d shaders in %.1f s, %d slow; quick by fifth %d %d %d %d %d (first %.1f ms, last %.1f ms)\n", pass, n, CFAbsoluteTimeGetCurrent() - t0, slow, hits[0], hits[1], hits[2], hits[3], hits[4], first * 1e3, last * 1e3);
        show("after");
    }
} return 0; }
