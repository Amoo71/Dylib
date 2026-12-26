// Draws every pixel shader before and after nspios_msl_opt with the same random inputs and compares the targets bit by bit; compute: the half conversion over all 2^32 floats
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include "nspios_msl_opt.h"
static id<MTLDevice> D; static id<MTLCommandQueue> Q; static id<MTLBuffer> U[4], Z; static id<MTLTexture> T2, TC, T3; static id<MTLSamplerState> S;
static MTLCompileOptions *opts(void) { MTLCompileOptions *o = [MTLCompileOptions new]; o.preserveInvariance = YES; o.mathMode = MTLMathModeRelaxed; return o; }
static id<MTLFunction> fn(NSString *src, NSString *name, int dyn, uint32_t bz, uint32_t rop, id<MTLLibrary> *lp) {
    NSError *e = nil; id<MTLLibrary> l = [D newLibraryWithSource:src options:opts() error:&e]; if (!l) { printf("FAIL compile: %s\n", e.localizedDescription.UTF8String); return nil; }
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new]; bool yes = true, no = false; uint32_t d = 0x80000000u;
    int nw = [src containsString:@"dm_bz_fc"];
    [cv setConstantValue:&yes type:MTLDataTypeBool atIndex:216]; for (int i = 218; i < 220; i++) [cv setConstantValue:&yes type:MTLDataTypeBool atIndex:i]; [cv setConstantValue:&no type:MTLDataTypeBool atIndex:220];
    if (nw) { [cv setConstantValue:dyn ? &d : &bz type:MTLDataTypeUInt atIndex:217]; [cv setConstantValue:dyn ? &d : &rop type:MTLDataTypeUInt atIndex:221]; } else [cv setConstantValue:&no type:MTLDataTypeBool atIndex:217];
    id<MTLFunction> f = [l newFunctionWithName:name constantValues:cv error:&e]; if (!f) printf("FAIL function: %s\n", e.localizedDescription.UTF8String); if (lp) *lp = l; return f;
}
static NSArray *ids(NSString *src) {   // the argument buffer's members: [type, id]
    NSRange a = [src rangeOfString:@"struct spvDescriptorSetBuffer0"]; NSRange b = [src rangeOfString:@"};" options:0 range:NSMakeRange(a.location, src.length - a.location)];
    NSString *t = [src substringWithRange:NSMakeRange(a.location, b.location - a.location)]; NSMutableArray *r = [NSMutableArray array];
    NSRegularExpression *x = [NSRegularExpression regularExpressionWithPattern:@"^ +(?:constant (\\w+)\\*|(texture\\w+|sampler)\\S*) (\\w+) \\[\\[id\\((\\d+)\\)\\]\\]" options:NSRegularExpressionAnchorsMatchLines error:nil];
    for (NSTextCheckingResult *m in [x matchesInString:t options:0 range:NSMakeRange(0, t.length)]) [r addObject:@[[m rangeAtIndex:1].length ? @"buf" : [t substringWithRange:[m rangeAtIndex:2]], [t substringWithRange:[m rangeAtIndex:3]], [t substringWithRange:[m rangeAtIndex:4]]]];
    return r;
}
static const char *VS = "\nstruct dm_vo { float4 p [[position]]; %s };\nvertex dm_vo dm_vs(uint v [[vertex_id]], constant float4* q [[buffer(0)]]) { dm_vo o = {}; float2 c = float2(v & 1, v >> 1) * 4.0 - 1.0; o.p = float4(c, 0.5, 1); %s return o; }\n";
static NSData *draw(NSString *src, NSString *entry, int dyn, uint32_t bz, uint32_t rop, const MTLPixelFormat *pf, int blend, id<MTLRenderPipelineState> *keep) {
    NSMutableString *io = [NSMutableString string], *as = [NSMutableString string]; NSRange a = [src rangeOfString:@"struct main0_in\n"]; int k = 1;
    if (a.length) { NSRange b = [src rangeOfString:@"};" options:0 range:NSMakeRange(a.location, src.length - a.location)]; NSString *t = [src substringWithRange:NSMakeRange(a.location, b.location - a.location)];
        for (NSTextCheckingResult *m in [[NSRegularExpression regularExpressionWithPattern:@"(float4) (\\w+) \\[\\[user\\((\\w+)\\)" options:0 error:nil] matchesInString:t options:0 range:NSMakeRange(0, t.length)]) {
            NSString *n = [t substringWithRange:[m rangeAtIndex:2]]; [io appendFormat:@"float4 %@ [[user(%@)]]; ", n, [t substringWithRange:[m rangeAtIndex:3]]]; [as appendFormat:@"o.%@ = q[(v + 1) * 37 + %d];", n, k++]; } }
    id<MTLFunction> f = fn(src, entry, dyn, bz, rop, NULL), v = [[D newLibraryWithSource:[@"#include <metal_stdlib>\nusing namespace metal;" stringByAppendingFormat:@(VS), io.UTF8String, as.UTF8String] options:nil error:nil] newFunctionWithName:@"dm_vs"]; if (!f || !v) return nil;
    enum { W = 512 }; NSError *e = nil; MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new]; d.vertexFunction = v; d.fragmentFunction = f; MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor new]; NSMutableArray *tx = [NSMutableArray array];
    for (int i = 0; i < 8 && pf[i]; i++) { d.colorAttachments[i].pixelFormat = pf[i];
        if (blend) { d.colorAttachments[i].blendingEnabled = YES; d.colorAttachments[i].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha; d.colorAttachments[i].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha; }
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf[i] width:W height:W mipmapped:NO]; t.usage = MTLTextureUsageRenderTarget; t.storageMode = MTLStorageModePrivate; id<MTLTexture> x = [D newTextureWithDescriptor:t]; [tx addObject:x];
        p.colorAttachments[i].texture = x; p.colorAttachments[i].loadAction = MTLLoadActionClear; p.colorAttachments[i].clearColor = MTLClearColorMake(.25, .5, .75, .125); p.colorAttachments[i].storeAction = MTLStoreActionStore; }
    id<MTLRenderPipelineState> ps = [D newRenderPipelineStateWithDescriptor:d error:&e]; if (!ps) { printf("FAIL pipeline: %s\n", e.localizedDescription.UTF8String); return nil; } if (keep) *keep = ps;
    id<MTLArgumentEncoder> ae = [f newArgumentEncoderWithBufferIndex:0]; id<MTLBuffer> ab = [D newBufferWithLength:ae.encodedLength + 256 options:0]; [ae setArgumentBuffer:ab offset:0]; int nb = 0;
    id<MTLCommandBuffer> c = [Q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:p];
    for (NSArray *m in ids(src)) { NSUInteger i = [m[2] integerValue];
        if ([m[0] isEqual:@"buf"]) { id<MTLBuffer> b = [m[1] isEqual:@"dm_border"] || [m[1] containsString:@"support"] ? Z : U[nb++ & 3]; if ([m[1] hasSuffix:@"_c25"]) b = Z; [ae setBuffer:b offset:0 atIndex:i]; [r useResource:b usage:MTLResourceUsageRead stages:MTLRenderStageFragment]; }
        else if ([m[0] hasPrefix:@"texture"]) { id<MTLTexture> t = [m[0] isEqual:@"texturecube"] ? TC : [m[0] isEqual:@"texture3d"] ? T3 : T2; [ae setTexture:t atIndex:i]; [r useResource:t usage:MTLResourceUsageRead stages:MTLRenderStageFragment]; }
        else [ae setSamplerState:S atIndex:i]; }
    uint32_t w[4] = {bz, rop, 0, 0}, al[2] = {4, 0x3e800000}, lop[36] = {0};
    [r setRenderPipelineState:ps]; [r setVertexBuffer:U[3] offset:4096 atIndex:0]; [r setFragmentBuffer:ab offset:0 atIndex:0]; [r setFragmentBytes:w length:16 atIndex:28]; [r setFragmentBytes:al length:8 atIndex:30]; [r setFragmentBytes:lop length:144 atIndex:29];
    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [r endEncoding];
    id<MTLBuffer> o = [D newBufferWithLength:W * W * 8 * tx.count options:0]; id<MTLBlitCommandEncoder> bl = [c blitCommandEncoder];
    for (NSUInteger i = 0; i < tx.count; i++) [bl copyFromTexture:tx[i] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, W, 1) toBuffer:o destinationOffset:W * W * 8 * i destinationBytesPerRow:W * 8 destinationBytesPerImage:0];
    [bl endEncoding]; [c commit]; [c waitUntilCompleted]; if (c.error) printf("FAIL gpu: %s\n", c.error.localizedDescription.UTF8String);
    return [NSData dataWithBytes:o.contents length:o.length];
}
static uint32_t rnd(void) { static uint32_t x = 2463534242u; x ^= x << 13; x ^= x >> 17; x ^= x << 5; return x; }
static int half_all(void) {   // the helper's old and new text over every float
    NSString *old = @"" MO_HALF_A "        uint4 t = u & ~((uint4(1u) << (126u - clamp(e, 103u, 113u))) - 1u);\n        t = select(t, sg, e < 103u);\n        t = select(t, sg | 0x477fe000u, e > 142u);\n" MO_HALF_Z "\n";
    NSString *s = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nstatic inline float4 A(float4 c) {\n%@}\nstatic inline float4 B(float4 c) {\n%s}\n"
        "kernel void k(uint i [[thread_position_in_grid]], constant uint& hi [[buffer(0)]], device atomic_uint* n [[buffer(1)]]) { uint4 u = uint4(i * 4u, i * 4u + 1u, i * 4u + 2u, i * 4u + 3u) + hi; float4 c = as_type<float4>(u);"
        " uint4 a = as_type<uint4>(A(c)), b = as_type<uint4>(B(c)); bool4 nan = (u & 0x7fffffffu) > 0x7f800000u; bool4 nb = (b & 0x7fffffffu) > 0x7f800000u; bool4 bad = select(a != b, !nb, nan);"
        " if (any(bad)) { atomic_fetch_add_explicit(n, 1u, memory_order_relaxed); atomic_store_explicit(n + 1, u[bad.x ? 0 : bad.y ? 1 : bad.z ? 2 : 3], memory_order_relaxed); } }", old, MO_HALF2];
    NSError *e = nil; id<MTLLibrary> l = [D newLibraryWithSource:s options:opts() error:&e]; if (!l) { printf("FAIL half: %s\n", e.localizedDescription.UTF8String); return 1; }
    id<MTLComputePipelineState> p = [D newComputePipelineStateWithFunction:[l newFunctionWithName:@"k"] error:&e]; id<MTLBuffer> n = [D newBufferWithLength:16 options:0];
    for (uint32_t h = 0; h < 64; h++) { uint32_t hi = h << 26; id<MTLCommandBuffer> c = [Q commandBuffer]; id<MTLComputeCommandEncoder> q = [c computeCommandEncoder]; [q setComputePipelineState:p]; [q setBytes:&hi length:4 atIndex:0]; [q setBuffer:n offset:0 atIndex:1];
        [q dispatchThreads:MTLSizeMake(1u << 24, 1, 1) threadsPerThreadgroup:MTLSizeMake(p.maxTotalThreadsPerThreadgroup, 1, 1)]; [q endEncoding]; [c commit]; [c waitUntilCompleted]; if (c.error) { printf("FAIL gpu: %s\n", c.error.localizedDescription.UTF8String); return 1; } }
    uint32_t *r = n.contents; printf("half conversion: %u differences in all 2^32 floats%s\n", r[0], r[0] ? " FAIL" : ""); if (r[0]) printf("  e.g. %08x\n", r[1]); return r[0] != 0;
}
int main(int c, char **v) { @autoreleasepool {
    D = MTLCreateSystemDefaultDevice(); Q = [D newCommandQueue]; printf("%s\n", D.name.UTF8String); int bad = half_all();
    Z = [D newBufferWithLength:1 << 16 options:0]; for (int i = 0; i < 73; i++) ((float *)Z.contents)[48 + 4 * i] = 1.0f;
    for (int b = 0; b < 4; b++) { U[b] = [D newBufferWithLength:1 << 16 options:0]; float *f = U[b].contents; for (int i = 0; i < 16384; i++) f[i] = (float)(rnd() % 4000) / 1000.0f - 1.0f; if (b == 2) ((int *)f)[512] = 5; }
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO]; T2 = [D newTextureWithDescriptor:t]; uint32_t px[64 * 64]; for (int i = 0; i < 4096; i++) px[i] = rnd();
    [T2 replaceRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0 withBytes:px bytesPerRow:256]; t = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm size:16 mipmapped:NO]; TC = [D newTextureWithDescriptor:t];
    for (int f = 0; f < 6; f++) [TC replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 slice:f withBytes:px + 256 * f bytesPerRow:64 bytesPerImage:1024]; t = [MTLTextureDescriptor new]; t.textureType = MTLTextureType3D; t.pixelFormat = MTLPixelFormatRGBA8Unorm; t.width = t.height = t.depth = 16; T3 = [D newTextureWithDescriptor:t];
    [T3 replaceRegion:MTLRegionMake3D(0, 0, 0, 16, 16, 16) mipmapLevel:0 slice:0 withBytes:px bytesPerRow:64 bytesPerImage:1024];
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new]; sd.supportArgumentBuffers = YES; sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear; sd.sAddressMode = sd.tAddressMode = sd.rAddressMode = MTLSamplerAddressModeRepeat; S = [D newSamplerStateWithDescriptor:sd];
    for (int i = 1; i < c; i++) @autoreleasepool {
        NSString *src = [NSString stringWithContentsOfFile:@(v[i]) encoding:NSUTF8StringEncoding error:nil]; if (![src containsString:@"fragment main0_out main0("]) continue;
        char *o = nspios_msl_opt(src.UTF8String); if (!o) { printf("FAIL %s: not changed\n", v[i]); bad++; continue; }
        NSString *nw = @(o); int n = 0; for (int j = 0; j < 8; j++) n += [src containsString:[NSString stringWithFormat:@"[[color(%d)]];", j]] ? 1 : 0;
        struct { MTLPixelFormat f; uint32_t r; } F[] = {{MTLPixelFormatRGBA8Unorm, 1}, {MTLPixelFormatRGBA16Float, 4}, {MTLPixelFormatRGB10A2Unorm, 3}, {MTLPixelFormatRGBA16Unorm, 2}, {MTLPixelFormatRG11B10Float, 0}};
        for (int in = 0; in < 4; in++) { for (int b = 0; b < 4; b++) { float *q = U[b].contents, lo[] = {-1, 0, 0.3f, -20}, sc[] = {4, 1, 0.6f, 60}; for (int i = 0; i < 16384; i++) q[i] = lo[in] + sc[in] * (float)(rnd() % 4001) / 4000.0f; if (b == 2) ((int *)q)[512] = 5; }
        for (int s = 0; s < 6; s++) { MTLPixelFormat pf[8] = {0}; uint32_t rop = 0, bz = 0; int blend = s == 5; for (int j = 0; j < n; j++) { int q = blend ? 1 : (s + j) % 5; pf[j] = F[q].f; if (blend) bz |= 1u << (2 * j); else rop |= F[q].r << (3 * j); }
            NSData *a = draw(src, @"main0", 1, bz, rop, pf, blend, NULL), *b = draw(nw, @"main0", 1, bz, rop, pf, blend, NULL), *d = draw(nw, @"main0", 0, bz, rop, pf, blend, NULL);
            const uint8_t *x = a.bytes, *y = b.bytes, *z = d.bytes; size_t m = MIN(a.length, d.length), e1 = 0, e2 = 0, var = 0; for (size_t q = 0; q < m; q++) { e1 += x[q] != y[q]; e2 += x[q] != z[q]; var += q > 8 && x[q] != x[q - 8]; }
            uint64_t big = 0; int shown = 0; size_t per = 512 * 512 * 8;
            for (int j = 0; j < n; j++) { const uint8_t *X = x + per * j, *Y = z + per * j; int mx = 0; size_t cnt = 0, bpp = pf[j] == MTLPixelFormatRGBA16Float || pf[j] == MTLPixelFormatRGBA16Unorm ? 8 : 4;
                for (size_t row = 0; row < 512; row++) for (size_t px = 0; px < 512; px++) { const uint8_t *P = X + row * 4096 + px * bpp, *G = Y + row * 4096 + px * bpp; if (!memcmp(P, G, bpp)) continue; int df = 0;
                    if (pf[j] == MTLPixelFormatRGBA8Unorm) for (int k = 0; k < 4; k++) df = MAX(df, abs(P[k] - G[k]));
                    else if (bpp == 8) for (int k = 0; k < 4; k++) df = MAX(df, abs(((uint16_t *)P)[k] - ((uint16_t *)G)[k]));
                    else { uint32_t p1 = *(uint32_t *)P, p2 = *(uint32_t *)G; int bits[2][4] = {{10, 10, 10, 2}, {11, 11, 10, 0}}, *bt = bits[pf[j] == MTLPixelFormatRG11B10Float], sh = 0; for (int k = 0; k < 4 && bt[k]; k++) { uint32_t mm = (1u << bt[k]) - 1; df = MAX(df, abs((int)(p1 >> sh & mm) - (int)(p2 >> sh & mm))); sh += bt[k]; } }
                    cnt++; mx = MAX(mx, df); if (shown++ < 3) printf("    target %d format %d pixel %zu,%zu: %08x %08x / %08x %08x\n", j, (int)pf[j], px, row, ((uint32_t *)P)[0], bpp == 8 ? ((uint32_t *)P)[1] : 0, ((uint32_t *)G)[0], bpp == 8 ? ((uint32_t *)G)[1] : 0); }
                if (cnt) printf("    target %d format %d: %zu of 262144 pixels, at most %d steps\n", j, (int)pf[j], cnt, mx); big = MAX(big, (uint64_t)mx); }
            int f = !a || !b || !d || e1 || big > 1; bad += f; printf("%s %s in %d set %d: %zu bytes, %zu vary, differ: dynamic %zu, constant %zu\n", f ? "FAIL" : "ok  ", v[i] + (strrchr(v[i], '/') ? strrchr(v[i], '/') - v[i] + 1 : 0), in, s, m, var, e1, e2); } }
        free(o); }
    printf("%d failures\n", bad); return bad != 0; } }
