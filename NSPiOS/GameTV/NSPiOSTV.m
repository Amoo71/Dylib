// NSPiOSTV: wird von NSPiOS in jede Spiel-App gelegt und dort mitgeladen (LC_LOAD_WEAK_DYLIB, GameLibrary.install).
//
// Spielt das Spiel auf einem Fernseher (AirPlay oder Kabel: die Shell zeigt es dort als eigene Szene) und ist ein
// Controller verbunden, braucht das iPhone nichts mehr zu zeigen: ein schwarzes Fenster liegt über allem. Auf OLED sind
// schwarze Pixel aus – praktisch „Bildschirm aus“, ohne dass iOS das Spiel anhält (Sperren würde es pausieren).
// Doppeltippen zeigt das Bild für 10 Sekunden (z. B. für das Zahnrad-Menü). NSPIOS_TV_BLACK=0 in Documents/env.txt schaltet es ab.
//
// Ohne Controller bleibt das iPhone die Steuerung (Touch-Gamepad der Shell), das Bild bleibt auf dem TV. Legt die Shell das
// Bild nicht selbst auf den TV (ihre TV-Szene kommt nicht an, z. B. weil LiveContainer sie anders verteilt – dann spiegelt iOS
// nur das iPhone samt Steuerung), übernimmt das hier: eigenes Fenster in der TV-Szene, das Spielbild (DmGameView) wandert
// dorthin, das iPhone zeigt nur noch das Gamepad. Abstecken legt es zurück. NSPIOS_TV_MOVE=0 schaltet diesen Rückfall ab.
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
// Touch = Spieler 1, Controller ab Spieler 2 (DM_PAD_TOUCH_SOLO=1, nur beim Start über „Auf TV spielen“): das iPhone ist dann
// die Steuerung von Spieler 1 und darf nicht schwarz werden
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

// Nur ein richtiges Gamepad zählt (wie bei der Shell): eine Fernbedienung (microGamepad) ersetzt die Touch-Steuerung nicht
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

// MARK: - Rückfall: Spielbild selbst auf den TV legen

static UIWindow *g_tvWindow;          // unser Fenster in der TV-Szene (nur wenn die Shell keins hat)
static __weak UIView *g_gameView;     // DmGameView, solange es auf dem TV liegt
static __weak UIView *g_gameHome;     // wo es auf dem iPhone lag
static int g_modeWas = -1;            // Konsolenmodus vor dem TV (Shell: dm_opmode)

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
        // Seitenverhältnis des Bildes, wie es die Shell bisher gezeigt hat (16:9, sonst das des Spiels)
        CGSize was = v.bounds.size;
        CGFloat aspect = was.width > 1 && was.height > 1 ? was.width / was.height : 16.0 / 9.0;
        v.frame = nspios_fit(self.view.bounds, aspect);
    }
}
@end

/// Hat die Shell die TV-Szene selbst übernommen (ein sichtbares Fenster mit Inhalt, das nicht unseres ist)?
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
    if (g_gameView && g_gameView.superview == g_tvWindow.rootViewController.view) return;   // liegt schon dort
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
        g_tvWindow.hidden = NO;   // nicht key: das iPhone-Fenster behält Touch, Tastatur und Controller
    }
    g_gameHome = game.superview;
    g_gameView = game;
    // höchstens 1920 Pixel breit (wie die Shell selbst): ein 4K-Bild kostet nur Rechenzeit und AirPlay-Bandbreite
    if ([game respondsToSelector:NSSelectorFromString(@"setMaxPixelWidth:")]) [game setValue:@1920 forKey:@"maxPixelWidth"];
    UIView *host = g_tvWindow.rootViewController.view;
    [host addSubview:game];
    [host setNeedsLayout];
    [g_gameHome setNeedsLayout];   // die Shell legt bei fremdem Superview das ganze iPhone fürs Gamepad an
    [game setNeedsLayout];
    // Konsolenmodus „Docked“, wenn die Shell ihn anbietet (sonst bleibt der Modus, wie er ist)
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
    // Hinweis nach 3 Sekunden ausblenden: danach ist der Bildschirm ganz schwarz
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
        g_black.hidden = NO;   // nicht key: die Spiel-Fenster behalten Tastatur und Eingaben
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
                // die Shell hängt das Bild erst nach dem Verbinden um: kurz danach noch einmal prüfen
                nspios_update();
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ nspios_update(); });
            }];
        }
        [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *t) { nspios_update(); }];
        nspios_update();
    });
}
