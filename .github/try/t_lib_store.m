// The shader store (nspios_lib_store.m) on a Mac: 1st start compiles and stores, 2nd takes everything from the store and draws the same numbers, a damaged library is compiled again,
// a cut-off index loses only its last record, and the system's cache may lose its libraries file. Usage: t_lib_store <step>
#import <Metal/Metal.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
id<MTLLibrary> nspios_library(id<MTLDevice> dev, NSString *src, MTLCompileOptions *o, NSError **err);
int nspios_lib_has(NSString *src, MTLCompileOptions *o); NSString *nspios_lib_report(void); int nspios_lib_complete(void);
static NSString *src(int i) {
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nconstant bool FC [[function_constant(0)]];\nstruct V { float4 p [[position, invariant]]; float2 u; };\n"
        "vertex V v(uint i [[vertex_id]]) { V o; o.p = float4(i & 1 ? 3 : -1, i & 2 ? 3 : -1, 0, 1); o.u = o.p.xy * %d.5; return o; }\nfragment float4 g(V i [[stage_in]]) { return float4(isnan(i.u.x) ? 0 : i.u.x, FC ? 1 : 0, %d, 1); }\n"
        "kernel void f(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i * %du + (FC ? 1000000u : 0u); }\n", i, i, i + 3];
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *step = argc > 1 ? argv[1] : "1"; enum { N = 120 };
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); id<MTLCommandQueue> q = [dev newCommandQueue];
    MTLCompileOptions *o = [MTLCompileOptions new]; o.preserveInvariance = YES; if (@available(macOS 15.0, *)) o.mathMode = MTLMathModeRelaxed;
    __block _Atomic int bad = 0, has = 0; CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    for (int i = 0; i < N; i++) has += nspios_lib_has(src(i), o);
    dispatch_apply(N, dispatch_get_global_queue(0, 0), ^(size_t i) { @autoreleasepool {
        NSError *e = nil; id<MTLLibrary> l = nspios_library(dev, src((int)i), o, &e); if (!l) { bad++; printf("%zu: %s\n", i, e.localizedDescription.UTF8String); return; }
        MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new]; bool on = i & 1; [cv setConstantValue:&on type:MTLDataTypeBool atIndex:0];
        id<MTLFunction> f = [l newFunctionWithName:@"f" constantValues:cv error:&e], v = [l newFunctionWithName:@"v"], g = [l newFunctionWithName:@"g" constantValues:cv error:&e];
        id<MTLComputePipelineState> ps = f ? [dev newComputePipelineStateWithFunction:f error:&e] : nil;
        MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new]; rd.vertexFunction = v; rd.fragmentFunction = g; rd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
        id<MTLRenderPipelineState> rs = v && g ? [dev newRenderPipelineStateWithDescriptor:rd error:&e] : nil;
        if (!ps || !rs || !v.vertexAttributes && 0) { bad++; printf("%zu: pipeline: %s\n", i, e.localizedDescription.UTF8String); return; }
        id<MTLBuffer> b = [dev newBufferWithLength:64 * 4 options:MTLResourceStorageModeShared]; id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
        [c setComputePipelineState:ps]; [c setBuffer:b offset:0 atIndex:0]; [c dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)]; [c endEncoding]; [cb commit]; [cb waitUntilCompleted];
        for (uint32_t k = 0; k < 64; k++) if (((uint32_t *)b.contents)[k] != k * (uint32_t)(i + 3) + (on ? 1000000u : 0u)) { bad++; printf("%zu: wrong number\n", i); break; }
    } });
    NSString *r = nspios_lib_report(); printf("step %s: %d known, %d bad, %.2f s, complete %d: %s\n", step, has, bad, CFAbsoluteTimeGetCurrent() - t0, nspios_lib_complete(), r.UTF8String);
    int want = !strcmp(step, "1") ? 0 : !strcmp(step, "cut") ? N - 1 : N;
    if (!strcmp(step, "damaged") && [r containsString:@" 0 damaged"]) bad++;
    if (!strcmp(step, "2") && ![r containsString:[NSString stringWithFormat:@"%d from the store, 0 from", N]]) bad++;
    printf(bad || has != want ? "FAILED\n" : "ok\n"); return bad || has != want;
} }
