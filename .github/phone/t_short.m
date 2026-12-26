// The store across the change to shortened shaders. Steps: old (DM_MSL_OPT=0: what an older version left), play (old ones are taken, nothing built), prep (used ones are replaced), after, side
#import <Metal/Metal.h>
#include <sys/stat.h>
id<MTLLibrary> nspios_library(id<MTLDevice> dev, NSString *src, MTLCompileOptions *o, NSError **err); id<MTLLibrary> nspios_library_ex(id<MTLDevice> dev, NSString *src, MTLCompileOptions *o, int fresh, NSError **err);
int nspios_lib_has(NSString *src, MTLCompileOptions *o); int nspios_lib_short(NSString *src, MTLCompileOptions *o); NSString *nspios_lib_report(void);
static int bad; static void ck(int ok, const char *w) { printf("  %s %s\n", ok ? "ok  " : "FAIL", w); bad += !ok; }
static int strip(id<MTLLibrary> l) { return l && [l.functionNames containsObject:@"main0"] && [l newFunctionWithName:@"main0"].functionConstantsDictionary[@"dm_bz_fc"] != nil; }
int main(int c, char **v) { @autoreleasepool {
    const char *st = v[1]; id<MTLDevice> D = MTLCreateSystemDefaultDevice(); MTLCompileOptions *o = [MTLCompileOptions new]; o.preserveInvariance = YES; if (@available(macOS 15.0, *)) o.mathMode = MTLMathModeRelaxed;
    NSMutableArray *s = [NSMutableArray array]; for (int i = 2; i < c; i++) [s addObject:[NSString stringWithContentsOfFile:@(v[i]) encoding:NSUTF8StringEncoding error:nil]];
    NSString *f = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/nspios-metal/lib.data"]; struct stat a = {0}, b = {0}; stat(f.UTF8String, &a); printf("== %s\n", st); NSMutableArray *live = [NSMutableArray array]; NSError *e = nil;
    if (!strcmp(st, "old")) for (NSString *x in s) { id<MTLLibrary> l = nspios_library(D, x, o, &e); ck(l && [l.functionNames containsObject:@"main0_u"], "compiled as it is"); }
    if (!strcmp(st, "play")) { for (NSString *x in s) { ck(nspios_lib_has(x, o) && !nspios_lib_short(x, o), "the old one is known"); id<MTLLibrary> l = nspios_library(D, x, o, &e); ck(l && [l.functionNames containsObject:@"main0_u"], "the old one is taken"); [live addObject:l]; }
        id<MTLLibrary> n = nspios_library_ex(D, s[0], o, 1, &e); ck(strip(n), "a fresh one while the old one is in use"); ck([nspios_lib_report() containsString:@" 0 MB of older"], "the old one's bytes stay");
        ck([live[0] newFunctionWithName:@"main0" constantValues:[MTLFunctionConstantValues new] error:nil] != nil, "the old one still works"); }
    if (!strcmp(st, "prep")) for (NSString *x in s) { id<MTLLibrary> l = nspios_library_ex(D, x, o, 1, &e); ck(strip(l), "shortened"); }
    if (!strcmp(st, "after")) { for (NSString *x in s) { ck(nspios_lib_short(x, o), "known"); ck(strip(nspios_library(D, x, o, &e)), "shortened one is taken"); } ck([nspios_lib_report() containsString:@" 0 from"], "nothing built"); }
    if (!strcmp(st, "off")) for (NSString *x in s) ck(!nspios_lib_has(x, o), "the old records are gone");
    stat(f.UTF8String, &b); printf("  %s; on disk %lld -> %lld KB; %d bad\n", nspios_lib_report().UTF8String, a.st_blocks / 2, b.st_blocks / 2, bad); return bad != 0; } }
