// NSPiOSTV: NSPiOS puts it into every game app, where it is loaded along with the game (LC_LOAD_WEAK_DYLIB, GameLibrary.install).
//
// When the game plays on a TV (AirPlay or cable: the shell shows it there as a scene of its own) and a controller is
// connected, the iPhone no longer has to show anything: a black window covers everything. On OLED, black pixels are off,
// so this is practically "screen off" without iOS suspending the game (locking the phone would pause it).
// A double tap shows the picture for 10 seconds (e.g. for the gear menu). NSPIOS_TV_BLACK=0 in Documents/env.txt turns it off.
//
// Without a controller the iPhone stays the controller (the shell's touch gamepad) and the picture stays on the TV. If the shell
// does not put the picture on the TV itself (its TV scene never arrives, e.g. because LiveContainer hands it out differently, and
// iOS then only mirrors the iPhone with its controls), this takes over: a window of our own in the TV scene, the game view
// (DmGameView) moves there and the iPhone only shows the gamepad. Unplugging moves it back. NSPIOS_TV_MOVE=0 turns this fallback off.
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <dlfcn.h>

static UIWindow *g_black;
static NSTimer *g_peekTimer;
static BOOL g_peek;

static BOOL nspios_env_on(NSString *key) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/env.txt"];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    NSString *prefix = [key stringByAppendingString:@"="];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *l = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([l hasPrefix:prefix]) return ![[l substringFromIndex:prefix.length] isEqualToString:@"0"];
    }
    return YES;
}
// Touch = player 1, controllers from player 2 on (DM_PAD_TOUCH_SOLO=1, only when started with "Play on TV"): the iPhone is then
// player 1's controller and must not turn black
static BOOL nspios_touch_solo(void) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/env.txt"];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *l = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([l hasPrefix:@"DM_PAD_TOUCH_SOLO="]) return [[l substringFromIndex:18] isEqualToString:@"1"];
    }
    return NO;
}
static BOOL nspios_enabled(void) { return nspios_env_on(@"NSPIOS_TV_BLACK") && !nspios_touch_solo(); }

static BOOL nspios_tv_connected(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene.session.role isEqualToString:UIWindowSceneSessionRoleExternalDisplayNonInteractive]) return YES;
    }
    return NO;
}

// Only a real gamepad counts (as in the shell): a remote (microGamepad) does not replace the touch controls
static BOOL nspios_controller_connected(void) {
    for (GCController *c in GCController.controllers) {
        if (c.extendedGamepad) return YES;
    }
    return NO;
}

static UIWindowScene *nspios_tv_scene(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class] &&
            [scene.session.role isEqualToString:UIWindowSceneSessionRoleExternalDisplayNonInteractive]) return (UIWindowScene *)scene;
    }
    return nil;
}

static UIWindowScene *nspios_phone_scene(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class] &&
            [scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) return (UIWindowScene *)scene;
    }
    return nil;
}

static void nspios_update(void);

// MARK: - Fallback: put the game view on the TV ourselves

static UIWindow *g_tvWindow;          // our window in the TV scene (only if the shell has none)
static __weak UIView *g_gameView;     // DmGameView while it is on the TV
static __weak UIView *g_gameHome;     // where it was on the iPhone
static int g_modeWas = -1;            // console mode before the TV (shell: dm_opmode)

static void nspios_set_mode(int mode) {
    void (*setMode)(int) = (void (*)(int))dlsym(RTLD_DEFAULT, "dm_set_opmode");
    void (*changed)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "dm_gamepad_opmode_changed");
    if (setMode && changed) { setMode(mode); changed(); }
}

static UIView *nspios_find_game_view(UIView *root) {
    Class cls = NSClassFromString(@"DmGameView");
    if (cls && [root isKindOfClass:cls]) return root;
    for (UIView *v in root.subviews) {
        UIView *found = nspios_find_game_view(v);
        if (found) return found;
    }
    return nil;
}

static CGRect nspios_fit(CGRect bounds, CGFloat aspect) {
    if (aspect <= 0) aspect = 16.0 / 9.0;
    CGFloat w = bounds.size.width, h = w / aspect;
    if (h > bounds.size.height) { h = bounds.size.height; w = h * aspect; }
    return CGRectMake(bounds.origin.x + (bounds.size.width - w) / 2, bounds.origin.y + (bounds.size.height - h) / 2, w, h);
}

@interface NSPiOSTVHostController : UIViewController
@end

@implementation NSPiOSTVHostController
- (void)viewDidLoad { [super viewDidLoad]; self.view.backgroundColor = UIColor.blackColor; }
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    for (UIView *v in self.view.subviews) {
        // aspect ratio of the picture as the shell showed it so far (16:9, otherwise the game's)
        CGSize was = v.bounds.size;
        CGFloat aspect = was.width > 1 && was.height > 1 ? was.width / was.height : 16.0 / 9.0;
        v.frame = nspios_fit(self.view.bounds, aspect);
    }
}
@end

/// Has the shell taken over the TV scene itself (a visible window with content that is not ours)?
static BOOL nspios_shell_owns_tv(UIWindowScene *tv) {
    for (UIWindow *w in tv.windows) {
        if (w == g_tvWindow || w.hidden) continue;
        if (w.rootViewController.view.subviews.count > 0) return YES;
    }
    return NO;
}

static void nspios_tv_restore(void) {
    UIView *v = g_gameView, *home = g_gameHome;
    if (v && home && v.superview != home) {
        [home insertSubview:v atIndex:0];
        if ([v respondsToSelector:NSSelectorFromString(@"setMaxPixelWidth:")]) [v setValue:@0 forKey:@"maxPixelWidth"];
        [home setNeedsLayout];
        [v setNeedsLayout];
        NSLog(@"NSPiOS: TV gone, the picture is back on the phone");
    }
    if (g_modeWas >= 0) { nspios_set_mode(g_modeWas); g_modeWas = -1; }
    g_tvWindow.hidden = YES;
    g_tvWindow = nil;
    g_gameView = nil;
}

static void nspios_tv_move(void) {
    UIWindowScene *tv = nspios_tv_scene();
    if (!tv) { if (g_tvWindow || g_gameView) nspios_tv_restore(); return; }
    if (g_gameView && g_gameView.superview == g_tvWindow.rootViewController.view) return;   // already there
    if (!nspios_env_on(@"NSPIOS_TV_MOVE") || nspios_shell_owns_tv(tv)) return;
    UIWindowScene *phone = nspios_phone_scene();
    UIView *game = nil;
    for (UIWindow *w in phone.windows) {
        if (w == g_black) continue;
        game = nspios_find_game_view(w);
        if (game) break;
    }
    if (!game || !game.superview) return;
    if (!g_tvWindow || g_tvWindow.windowScene != tv) {
        g_tvWindow.hidden = YES;
        g_tvWindow = [[UIWindow alloc] initWithWindowScene:tv];
        g_tvWindow.rootViewController = [NSPiOSTVHostController new];
        g_tvWindow.hidden = NO;   // not key: the iPhone window keeps touch, keyboard and controller
    }
    g_gameHome = game.superview;
    g_gameView = game;
    // at most 1920 pixels wide (like the shell itself): a 4K picture only costs computing time and AirPlay bandwidth
    if ([game respondsToSelector:NSSelectorFromString(@"setMaxPixelWidth:")]) [game setValue:@1920 forKey:@"maxPixelWidth"];
    UIView *host = g_tvWindow.rootViewController.view;
    [host addSubview:game];
    [host setNeedsLayout];
    [g_gameHome setNeedsLayout];   // with a foreign superview the shell uses the whole iPhone for the gamepad
    [game setNeedsLayout];
    // console mode "Docked" if the shell offers it (otherwise the mode stays as it is)
    int (*getMode)(void) = (int (*)(void))dlsym(RTLD_DEFAULT, "dm_opmode");
    if (getMode && g_modeWas < 0) g_modeWas = getMode();
    nspios_set_mode(1);
    NSLog(@"NSPiOS: the shell did not take the TV, the picture moves there; the phone keeps the touch controls");
}

@interface NSPiOSBlackController : UIViewController
@end

@implementation NSPiOSBlackController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    UILabel *hint = [UILabel new];
    hint.text = @"TV · Double-tap to show the screen";
    hint.textColor = [UIColor colorWithWhite:1 alpha:0.35];
    hint.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:hint];
    [NSLayoutConstraint activateConstraints:@[
        [hint.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [hint.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
    ]];
    // hide the hint after 3 seconds: the screen is completely black from then on
    [UIView animateWithDuration:1.0 delay:3.0 options:0 animations:^{ hint.alpha = 0; } completion:nil];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(peek)];
    tap.numberOfTapsRequired = 2;
    [self.view addGestureRecognizer:tap];
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (void)peek {
    g_peek = YES;
    nspios_update();
    [g_peekTimer invalidate];
    g_peekTimer = [NSTimer scheduledTimerWithTimeInterval:10 repeats:NO block:^(NSTimer *t) {
        g_peek = NO;
        nspios_update();
    }];
}
@end

static void nspios_update(void) {
    nspios_tv_move();
    BOOL want = !g_peek && nspios_tv_connected() && nspios_controller_connected() && nspios_enabled();
    if (want && !g_black) {
        UIWindowScene *scene = nspios_phone_scene();
        if (!scene) return;
        g_black = [[UIWindow alloc] initWithWindowScene:scene];
        g_black.windowLevel = UIWindowLevelAlert + 100;
        g_black.backgroundColor = UIColor.blackColor;
        g_black.rootViewController = [NSPiOSBlackController new];
        g_black.hidden = NO;   // not key: the game windows keep keyboard and input
        NSLog(@"NSPiOS: TV and controller connected, the phone screen goes black");
    } else if (!want && g_black) {
        g_black.hidden = YES;
        g_black = nil;
        NSLog(@"NSPiOS: phone screen shown again");
    }
}

__attribute__((constructor)) static void nspios_tv_start(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        NSArray *names = @[UISceneWillConnectNotification, UISceneDidDisconnectNotification, UISceneDidActivateNotification,
                           GCControllerDidConnectNotification, GCControllerDidDisconnectNotification,
                           UIApplicationDidBecomeActiveNotification];
        for (NSString *name in names) {
            [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                // the shell only moves the picture after connecting: check once more shortly afterwards
                nspios_update();
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ nspios_update(); });
            }];
        }
        [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *t) { nspios_update(); }];
        nspios_update();
    });
}
