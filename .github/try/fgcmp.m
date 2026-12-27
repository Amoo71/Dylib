// Two versions of fgwarp.metal on the same pictures: the generated frames must agree; GPU time of each
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <math.h>
typedef struct { int R, coarse, patch, sub; float lambda, zbias; int gx, gy; } P;
static id<MTLDevice> dev; static id<MTLCommandQueue> q;
static id<MTLTexture> tex(MTLPixelFormat f, NSUInteger w, NSUInteger h) { MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO]; d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite; d.storageMode = MTLStorageModeShared; return [dev newTextureWithDescriptor:d]; }
static float hs(int x, int y, int s) { uint32_t v = x * 374761393u + y * 668265263u + s * 2246822519u; v = (v ^ v >> 13) * 1274126177u; return ((v ^ v >> 16) & 0xffff) / 65535.f; }
static float nz(float x, float y, int s) { float r = 0, a = .5; for (int o = 0; o < 4; o++) { int i = floorf(x), j = floorf(y); float f = x - i, g = y - j; r += a * ((hs(i, j, s + o) * (1 - f) + hs(i + 1, j, s + o) * f) * (1 - g) + (hs(i, j + 1, s + o) * (1 - f) + hs(i + 1, j + 1, s + o) * f) * g); x *= 2; y *= 2; a *= .5; } return r; }
static const int W = 1280, H = 720;
static id<MTLTexture> frame(int sc, float t) {
    uint8_t *b = malloc(W * H * 4);
    dispatch_apply(H, dispatch_get_global_queue(0, 0), ^(size_t yy) { int y = (int)yy; for (int x = 0; x < W; x++) { float dx = 0, dy = 0;
        if (sc == 1) { dx = 18 * t; dy = 4 * t; } if (sc == 2) { dx = (x - 640) * .03f * t; dy = (y - 360) * .03f * t; } if (sc == 3) dx = 60 * t;
        float v = nz((x + dx) / 23, (y + dy) / 23, 1), u = nz((x + dx) / 11, (y + dy) / 11, 9);
        if (sc == 0) { float ox = 200 + 80 * t; if (x > ox && x < ox + 180 && y > 160 && y < 600) v = nz((x - ox) / 7, y / 7.f, 5); }
        if (y < 60 && x < 400) v = u = ((x / 6 + y / 6) & 1);
        uint8_t *p = b + 4 * (y * W + x); p[0] = fminf(v, 1) * 255; p[1] = fminf(u, 1) * 255; p[2] = fminf(.5f * (u + v), 1) * 255; p[3] = 255; } });
    id<MTLTexture> r = tex(MTLPixelFormatRGBA8Unorm, W, H); [r replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:b bytesPerRow:W * 4]; free(b); return r;
}
static NSDictionary *load(const char *path) {
    NSError *e = nil; MTLCompileOptions *o = [MTLCompileOptions new];
    id<MTLLibrary> l = [dev newLibraryWithSource:[NSString stringWithContentsOfFile:@(path) encoding:NSUTF8StringEncoding error:nil] options:o error:&e]; if (!l) { printf("FAIL %s: %s\n", path, e.description.UTF8String); exit(1); }
    NSMutableDictionary *d = [NSMutableDictionary dictionary]; for (NSString *n in l.functionNames) { d[n] = [dev newComputePipelineStateWithFunction:[l newFunctionWithName:n] error:&e]; if (!d[n]) { printf("FAIL %s: %s\n", n.UTF8String, e.description.UTF8String); exit(1); } }
    return d;
}
static id<MTLBuffer> pb; static NSDictionary *ps;
// GPU time of one dispatch (ms): the least of 30 command buffers with 6 of them each
static double go(NSString *n, NSArray *t, int pi, NSUInteger w, NSUInteger h, int timed) {
    double best = 1e9; const int in = timed ? 6 : 1; if (!ps[n]) { printf("FAIL no %s\n", n.UTF8String); exit(1); }
    P keep = ((P *)pb.contents)[6];
    for (int r = 0; r < (timed ? 30 : 1); r++) { id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder]; [e setComputePipelineState:ps[n]];
        for (NSUInteger i = 0; i < t.count; i++) [e setTexture:t[i] atIndex:i]; if (pi >= 0) [e setBuffer:pb offset:sizeof(P) * pi atIndex:0];
        for (int k = 0; k < in; k++) [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
        [e endEncoding]; [cb commit]; [cb waitUntilCompleted]; if (cb.error) { printf("FAIL %s: %s\n", n.UTF8String, cb.error.description.UTF8String); exit(1); }
        double x = (cb.GPUEndTime - cb.GPUStartTime) * 1e3 / in; if (x < best) best = x; }
    if (timed) ((P *)pb.contents)[6] = keep; return best;
}
static NSData *px(id<MTLTexture> t) { NSMutableData *d = [NSMutableData dataWithLength:W * H * 4]; [t getBytes:d.mutableBytes bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0]; return d; }
static NSString *cmp(NSData *x, NSData *y) { const uint8_t *u = x.bytes, *v = y.bytes; long n = 0, big = 0; int mx = 0; for (int i = 0; i < W * H * 4; i++) { int d = abs(u[i] - v[i]); n += d > 0; big += d > 2; if (d > mx) mx = d; } return [NSString stringWithFormat:@"%.3f %% differ, %.3f %% by more than 2, largest %d", 100. * n / (W * H * 4), 100. * big / (W * H * 4), mx]; }
int main(int argc, char **argv) { @autoreleasepool { (void)argc;
    dev = MTLCreateSystemDefaultDevice(); q = [dev newCommandQueue]; printf("%s\n", dev.name.UTF8String); ps = load(argv[1]); pb = [dev newBufferWithLength:sizeof(P) * 8 options:0]; P *pp = pb.contents;
    const char *nm[] = {"object moves", "camera pans", "camera forward"};
    for (int s = 0; s < 3; s++) { id<MTLTexture> p2 = frame(s, -1), a = frame(s, 0), b = frame(s, 1); printf("==== %s\n", nm[s]);
        __strong id<MTLTexture> A[5], B[5], mv[5]; int lw[5], lh[5];
        for (int l = 0; l < 5; l++) { lw[l] = W / 4 >> l; lh[l] = H / 4 >> l; A[l] = tex(MTLPixelFormatR16Float, lw[l], lh[l]); B[l] = tex(MTLPixelFormatR16Float, lw[l], lh[l]); }
        id<MTLTexture> c = tex(MTLPixelFormatR16Float, lw[0], lh[0]), f = tex(MTLPixelFormatRG16Float, lw[0], lh[0]), pin = tex(MTLPixelFormatRG16Float, lw[0], lh[0]), la = tex(MTLPixelFormatR16Float, W, H), lb = tex(MTLPixelFormatR16Float, W, H), la8 = tex(MTLPixelFormatR8Unorm, W, H), lb8 = tex(MTLPixelFormatR8Unorm, W, H);
        double t = go(@"fgw_luma0", @[b, B[0]], -1, lw[0], lh[0], 1); go(@"fgw_luma0", @[a, A[0]], -1, lw[0], lh[0], 0); double t2 = 0;
        for (int l = 1; l < 5; l++) { go(@"fgw_down2", @[A[l - 1], A[l]], -1, lw[l], lh[l], 0); t2 += go(@"fgw_down2", @[B[l - 1], B[l]], -1, lw[l], lh[l], 1); }
        printf("  luma0 %.3f, down2 %.3f ms\n", t, t2);
        NSData *ref = nil;
        for (NSString *v in @[@"", @"_1", @"_2", @"_3", @""]) {   // the plain one last again: its vectors go on
            double ts = 0; for (int l = 4; l >= 0; l--) { pp[l] = (P){l == 4 ? 4 : 1, l != 4, 1, l == 0, .02f, .005f, 0, 0}; mv[l] = tex(MTLPixelFormatRG16Float, lw[l], lh[l]);
                double x = go([@"fgw_search" stringByAppendingString:v], @[B[l], A[l], l == 4 ? mv[4] : mv[l + 1], mv[l]], l, lw[l], lh[l], 1); ts += x; }
            NSMutableData *m = [NSMutableData dataWithLength:lw[0] * lh[0] * 4]; [mv[0] getBytes:m.mutableBytes bytesPerRow:lw[0] * 4 fromRegion:MTLRegionMake2D(0, 0, lw[0], lh[0]) mipmapLevel:0]; if (!ref) ref = m;
            printf("  search%-3s %.3f ms  vectors %s\n", v.UTF8String, ts, [m isEqual:ref] ? "equal" : "DIFFER"); }
        double tm = go(@"fgw_median", @[mv[0], f], -1, lw[0], lh[0], 1); pp[6] = (P){0, 0, 0, 30, .6f, 1.2f, 0, 0}; go(@"fgw_conf", @[B[0], A[0], f, c], 6, lw[0], lh[0], 0);
        double c0 = go(@"fgw_conf", @[B[0], A[0], f, c], 6, lw[0], lh[0], 1), c1 = go(@"fgw_conf_1", @[B[0], A[0], f, c], 6, lw[0], lh[0], 1), tp = go(@"fgw_pin", @[f, c, pin], -1, lw[0], lh[0], 1);
        printf("  median %.3f, conf %.3f -> %.3f, pin %.3f ms\n", tm, c0, c1, tp);
        double tl = go(@"fgw_luma", @[b, lb], -1, W, H, 1), tl8 = go(@"fgw_luma", @[b, lb8], -1, W, H, 1); go(@"fgw_luma", @[a, la], -1, W, H, 0); go(@"fgw_luma", @[a, la8], -1, W, H, 0); printf("  luma at full size %.3f (R16F), %.3f (R8) ms\n", tl, tl8);
        id<MTLTexture> out = tex(MTLPixelFormatRGBA8Unorm, W, H), sel = tex(MTLPixelFormatRGBA32Float, W / 2, H / 2), sel0 = tex(MTLPixelFormatRGBA32Float, W / 2, H / 2), selrg = tex(MTLPixelFormatRG32Float, W / 2, H / 2);
        go(@"fgw_pick", @[a, b, pin, sel0], 6, W / 2, H / 2, 0); go(@"fgw_interp", @[a, b, sel0, out, p2], -1, W, H, 0); NSData *r0 = px(out);
        for (NSString *v in @[@"", @"_1", @"_2", @"_3", @"_4", @"_5", @"_5/8"]) { int l8 = [v hasSuffix:@"/8"], l = [v hasPrefix:@"_5"];
            double x = go([@"fgw_pick" stringByAppendingString:l ? @"_5" : v], @[l8 ? la8 : l ? la : a, l8 ? lb8 : l ? lb : b, pin, sel], 6, W / 2, H / 2, 1); go(@"fgw_interp", @[a, b, sel, out, p2], -1, W, H, 0);
            printf("  pick%-5s %.3f ms  %s\n", v.UTF8String, x, cmp(px(out), r0).UTF8String); }
        printf("  pick into RG32F %.3f ms, interp from it %.3f ms\n", go(@"fgw_pick", @[a, b, pin, selrg], 6, W / 2, H / 2, 1), go(@"fgw_interp", @[a, b, selrg, out, p2], -1, W, H, 1));
        for (NSString *v in @[@"", @"_1", @"_2", @"_3", @"_4"]) { double x = go([@"fgw_interp" stringByAppendingString:v], @[a, b, sel0, out, p2], -1, W, H, 1); printf("  interp%-3s %.3f ms  %s\n", v.UTF8String, x, cmp(px(out), r0).UTF8String); }
    }
    return 0;
} }
