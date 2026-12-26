// Eight threads ask for the same 6 new libraries at once: each is compiled once, all get a usable one. Then low-priority threads beside normal ones.
#import <Metal/Metal.h>
id<MTLLibrary> nspios_library(id<MTLDevice> dev, NSString *src, MTLCompileOptions *o, NSError **err);
NSString *nspios_lib_report(void); int nspios_lib_busy(int d);
static NSString *src(int i) { NSMutableString *s = [NSMutableString stringWithString:@"#include <metal_stdlib>\nusing namespace metal;\nkernel void f(device float *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { float x = i;\n"];
    for (int k = 0; k < 900; k++) [s appendFormat:@"x = sin(x * %d.%d) + cos(x + o[%d]);\n", i + 1, k, k % 7]; [s appendString:@"o[i] = x; }\n"]; return s; }
int main(void) { @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); MTLCompileOptions *o = [MTLCompileOptions new]; __block _Atomic int bad = 0; int made = 0;
    for (int round = 0; round < 2; round++) {
        dispatch_group_t g = dispatch_group_create();
        for (int t = 0; t < 48; t++) { int low = round && t % 4 == 0;
            dispatch_group_async(g, dispatch_get_global_queue(low ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED, 0), ^{ @autoreleasepool { NSError *e = nil;
                id<MTLLibrary> l = nspios_library(dev, src(round * 10 + t / 8), o, &e); if (![l newFunctionWithName:@"f"]) bad++; } }); }
        if (dispatch_group_wait(g, dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC))) { printf("FAILED: stuck\n"); return 1; }
        NSString *r = nspios_lib_report(); printf("round %d: %d bad: %s\n", round, bad, r.UTF8String);
        NSRange a = [r rangeOfString:@"from the store, "]; int m = [[r substringFromIndex:NSMaxRange(a)] intValue]; if (!round && m != 6 && m) { printf("made %d instead of 6\n", m); bad++; } made = m;
    }
    (void)made; if (nspios_lib_busy(1) != 1 || nspios_lib_busy(-1) != 0) bad++;
    printf(bad ? "FAILED\n" : "ok\n"); return bad;
} }
