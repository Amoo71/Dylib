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
static NSData *synth(NSDictionary *ps, id<MTLTexture> a, id<MTLTexture> b, id<MTLTexture> p2, int reps, double *ms) {
    id<MTLTexture> A[5], B[5], mv[5], out = tex(MTLPixelFormatRGBA8Unorm, W, H); int lw[5], lh[5];
    for (int l = 0; l < 5; l++) { lw[l] = MAX(1, W / 4 >> l); lh[l] = MAX(1, H / 4 >> l); A[l] = tex(MTLPixelFormatR16Float, lw[l], lh[l]); B[l] = tex(MTLPixelFormatR16Float, lw[l], lh[l]); mv[l] = tex(MTLPixelFormatRG16Float, lw[l], lh[l]); }
    id<MTLTexture> f = tex(MTLPixelFormatRG16Float, lw[0], lh[0]), pin = tex(MTLPixelFormatRG16Float, lw[0], lh[0]), c = tex(MTLPixelFormatR16Float, lw[0], lh[0]), ms2 = tex(MTLPixelFormatRGBA32Float, W / 2, H / 2);
    int top = 0; while (top + 1 < 5 && lw[top + 1] >= 12 && lh[top + 1] >= 8) top++;
    id<MTLBuffer> pb = [dev newBufferWithLength:sizeof(P) * 8 options:0]; P *pp = pb.contents; double best = 1e9;
    for (int r = 0; r < reps; r++) {
        for (int l = 0; l <= top; l++) pp[l] = (P){l == top ? (int)MIN(4, MAX(lw[top] / 4, 2)) : 1, l != top, 1, l == 0, .02f, .005f, 0, 0};
        pp[6] = (P){0, 0, 0, 30, .6f, 1.2f, 0, 0};
        id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        void (^go)(NSString *, NSArray *, int, NSUInteger, NSUInteger) = ^(NSString *n, NSArray *t, int pi, NSUInteger w, NSUInteger h) {
            [e setComputePipelineState:ps[n]]; for (NSUInteger i = 0; i < t.count; i++) [e setTexture:t[i] atIndex:i]; if (pi >= 0) [e setBuffer:pb offset:sizeof(P) * pi atIndex:0]; [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)]; };
        for (int k = 0; k < 2; k++) { __strong id<MTLTexture> *P_ = k ? B : A; go(@"fgw_luma0", @[k ? b : a, P_[0]], -1, lw[0], lh[0]); for (int l = 1; l < 5; l++) go(@"fgw_down2", @[P_[l - 1], P_[l]], -1, lw[l], lh[l]); }
        for (int l = top; l >= 0; l--) go(@"fgw_search", @[B[l], A[l], mv[l == top ? (l + 1 < 5 ? l + 1 : 0) : l + 1], mv[l]], l, lw[l], lh[l]);
        go(@"fgw_median", @[mv[0], f], -1, lw[0], lh[0]); go(@"fgw_conf", @[B[0], A[0], f, c], 6, lw[0], lh[0]); go(@"fgw_pin", @[f, c, pin], -1, lw[0], lh[0]);
        go(@"fgw_pick", @[a, b, pin, ms2], 6, W / 2, H / 2); go(@"fgw_interp", @[a, b, ms2, out, p2], -1, W, H);
        [e endEncoding]; [cb commit]; [cb waitUntilCompleted]; if (cb.error) { printf("FAIL %s\n", cb.error.description.UTF8String); exit(1); }
        double t = (cb.GPUEndTime - cb.GPUStartTime) * 1e3; if (t < best) best = t;
    }
    *ms = best; NSMutableData *d = [NSMutableData dataWithLength:W * H * 4]; [out getBytes:d.mutableBytes bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0]; return d;
}
int main(int argc, char **argv) { @autoreleasepool { (void)argc;
    dev = MTLCreateSystemDefaultDevice(); q = [dev newCommandQueue]; printf("%s\n", dev.name.UTF8String); NSDictionary *o = load(argv[1]), *n = load(argv[2]); int bad = 0;
    const char *nm[] = {"object moves", "camera pans", "camera forward", "fast pan", "still"};
    for (int s = 0; s < 5; s++) { id<MTLTexture> p = frame(s, -1), a = frame(s, 0), b = frame(s, 1); double mo, mn; NSData *x = synth(o, a, b, p, 12, &mo), *y = synth(n, a, b, p, 12, &mn);
        const uint8_t *u = x.bytes, *v = y.bytes; long diff = 0; int mx = 0; for (int i = 0; i < W * H * 4; i++) { int d = abs(u[i] - v[i]); diff += d > 0; if (d > mx) mx = d; }
        printf("%s %s: %ld of %d values differ, largest %d of 255; GPU %.2f -> %.2f ms\n", diff > W * H * 4 / 1000 ? "FAIL" : "PASS", nm[s], diff, W * H * 4, mx, mo, mn); bad += diff > W * H * 4 / 1000; }
    return bad;
} }
