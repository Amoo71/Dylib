// The 120 Hz link of a 30 fps game: the callback counts ticks by the clock, so a game that waits 4 ticks a frame gets 30 frames a second whatever rate the system really calls back at
#include "../nvn/nvn_mtl.m"
@interface FakeUpdate : NSObject
@property id drawable;
@property CFTimeInterval targetPresentationTimestamp, targetTimestamp;
@end
@implementation FakeUpdate
@end
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int failed;
static double run(double hz, int timed) {   // frames a second of an acquire of 4 ticks (interval 2)
    static double t = 1000; NvMetalDisplayLinkDelegate *d = [NvMetalDisplayLinkDelegate new]; atomic_store(&g_link_timed, timed); int frames = 0; double t0 = t;
    while (t - t0 < 20) { t += 1 / hz; FakeUpdate *u = [FakeUpdate new]; u.targetPresentationTimestamp = t; u.targetTimestamp = t;
        [d metalDisplayLink:(CAMetalDisplayLink *)(id)u needsUpdate:(CAMetalDisplayLinkUpdate *)u];
        if (mtl_link_ready_tick(2)) { if (!mtl_link_wait_tick(2, 1000000)) { failed++; printf("FAIL wait\n"); } frames++; } }
    return frames / (t - t0);
}
int main(void) { @autoreleasepool {
    alarm(60); g_dm_present_link = 1; g_link = (CAMetalDisplayLink *)(id)[FakeUpdate new]; g_link_mode = 2; g_rescue_mode = 0;
    struct { double hz; int timed; double want; } c[] = {{120, 1, 30}, {60, 1, 30}, {119.88, 1, 29.97}, {59.94, 1, 29.97}, {30, 1, 30}, {120, 0, 30}, {60, 0, 15}};
    for (int i = 0; i < 7; i++) { double f = run(c[i].hz, c[i].timed); int ok = fabs(f - c[i].want) < 0.4; failed += !ok; printf("%s: %.2f callbacks a second, timed %d: %.2f frames a second\n", ok ? "PASS" : "FAIL", c[i].hz, c[i].timed, f); }
    printf("t_fine: %d failed\n", failed); return failed != 0;
} }
