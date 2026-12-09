// In-game Cheats & Performance menu and F5-F7 hotkeys for SILENT HILL 2 (GOG 1.0.10).
// Directly toggles component flags on the player's pawn (bypasses Shipping Exec stripping)
// and allows live toggling of Low Mesh Detail cvars.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#include <pthread.h>
#include <string.h>
#include "rn.h"

#define GA_GENGINE                     0x1482d1c38ull
#define GA_GET_PLAYER_CONTROLLER       0x144aefde0ull   // UGameplayStatics::GetPlayerController(WorldContextObject, PlayerIndex)
#define GA_HEALTH_COMP_STATIC_CLASS    0x14290c050ull   // USHCharacterPlayHealthComponent::StaticClass()
#define GA_ITEMS_COMP_STATIC_CLASS     0x142912d40ull   // USHCharacterPlayItemsComponent::StaticClass()
#define OFF_PC_CHARACTER               0x368            // AController::Character (verified via UGameplayStatics::execGetPlayerCharacter)
#define VOFF_VIEWPORT_GET_WORLD        0x188            // UGameViewportClient::GetWorld()
#define VOFF_ACTOR_GET_COMP_BY_CLASS   0x6b0            // AActor::GetComponentByClass(UClass*)
#define OFF_DISABLE_DAMAGE_FX          0x171            // USHCharacterPlayHealthComponent::bDisableReceiveDamageEffects
#define OFF_GOD_MODE                   0x172            // USHCharacterPlayHealthComponent::bGodMode (cannot die)
#define OFF_NOT_EVERYBODY_HURTS        0x173            // USHCharacterPlayHealthComponent::bNotEverybodyHurts
#define OFF_CANT_TOUCH_THIS            0x174            // USHCharacterPlayHealthComponent::bCantTouchThis (no damage/hit)
#define OFF_UNLIMITED_AMMO             0x279            // USHCharacterPlayItemsComponent::bUnlimitedAmmo

extern void rn_cvar_set(CPU *c, const char *name, const char *value);

typedef struct {
    const char *title;
    CGKeyCode keycode;
    int state;
} CheatEntry;

static CheatEntry g_cheats[] = {
    { "God Mode (F5)",               0x60, 0 },
    { "Unlimited Ammo (F6)",         0x61, 0 },
    { "Low Mesh Detail / High FPS (F7)", 0x62, 0 },
};
enum { CHEAT_GOD = 0, CHEAT_AMMO = 1, CHEAT_LOW_DETAIL = 2, CHEAT_COUNT = 3 };

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_queue[32];
static int g_qhead, g_qtail;
static NSMenuItem *g_items[CHEAT_COUNT];
static int g_menu_installed;
static uint8_t g_prev_key[CHEAT_COUNT];

static void enqueue_cheat(int idx) {
    if (idx < 0 || idx >= CHEAT_COUNT) return;
    pthread_mutex_lock(&g_mu);
    int next = (g_qtail + 1) % 32;
    if (next != g_qhead) {
        g_queue[g_qtail] = idx;
        g_qtail = next;
    }
    pthread_mutex_unlock(&g_mu);
}

@interface RnCheatMenuTarget : NSObject
- (void)cheatClicked:(NSMenuItem *)sender;
@end

@implementation RnCheatMenuTarget
- (void)cheatClicked:(NSMenuItem *)sender {
    enqueue_cheat((int)sender.tag);
}
@end

static RnCheatMenuTarget *g_target;

static void install_menu(void) {
    if (g_menu_installed) return;
    g_menu_installed = 1;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMenu *mainMenu = [NSApp mainMenu];
        if (!mainMenu) return;
        for (NSMenuItem *existing in mainMenu.itemArray) {
            if ([existing.title isEqualToString:@"Cheats"]) return;
        }
        g_target = [RnCheatMenuTarget new];
        NSMenuItem *top = [[NSMenuItem alloc] initWithTitle:@"Cheats" action:nil keyEquivalent:@""];
        NSMenu *sub = [[NSMenu alloc] initWithTitle:@"Cheats"];
        for (int i = 0; i < CHEAT_COUNT; i++) {
            NSString *title = [NSString stringWithUTF8String:g_cheats[i].title];
            NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:title action:@selector(cheatClicked:) keyEquivalent:@""];
            mi.target = g_target;
            mi.tag = i;
            [sub addItem:mi];
            g_items[i] = mi;
        }
        top.submenu = sub;
        [mainMenu addItem:top];
    });
}

static void update_menu_state(int idx, int on) {
    if (idx < 0 || idx >= CHEAT_COUNT) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_items[idx]) g_items[idx].state = on ? NSControlStateValueOn : NSControlStateValueOff;
    });
}

static void show_toast(const char *msg) {
    NSString *text = [NSString stringWithUTF8String:msg];
    dispatch_async(dispatch_get_main_queue(), ^{
        static NSPanel *panel;
        static NSTextField *label;
        static NSTimer *timer;
        if (!panel) {
            panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(24, 0, 260, 36)
                                               styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                 backing:NSBackingStoreBuffered
                                                   defer:NO];
            panel.level = NSScreenSaverWindowLevel;
            panel.opaque = NO;
            panel.backgroundColor = [NSColor clearColor];
            panel.ignoresMouseEvents = YES;
            panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
            NSVisualEffectView *bg = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 260, 36)];
            bg.material = NSVisualEffectMaterialHUDWindow;
            bg.state = NSVisualEffectStateActive;
            bg.wantsLayer = YES;
            bg.layer.cornerRadius = 10;
            label = [NSTextField labelWithString:@""];
            label.frame = NSMakeRect(14, 8, 232, 20);
            label.textColor = [NSColor whiteColor];
            label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
            [bg addSubview:label];
            panel.contentView = bg;
        }
        label.stringValue = text;
        [label sizeToFit];
        CGFloat w = label.frame.size.width + 28;
        NSScreen *scr = [NSApp keyWindow].screen ?: [NSScreen mainScreen];
        NSRect sf = scr ? scr.frame : NSMakeRect(0, 0, 1440, 900);
        [panel setFrame:NSMakeRect(sf.origin.x + 24, sf.origin.y + sf.size.height - 64, w, 36) display:YES];
        panel.contentView.frame = NSMakeRect(0, 0, w, 36);
        label.frame = NSMakeRect(14, 8, w - 28, 20);
        [panel orderFrontRegardless];
        [timer invalidate];
        timer = [NSTimer scheduledTimerWithTimeInterval:2.2 repeats:NO block:^(NSTimer *t) {
            [panel orderOut:nil];
        }];
    });
}

static uint64_t get_player_component(CPU *c, uint64_t static_class_fn, const char *tag) {
    uint64_t engine = rd64(GA_GENGINE);
    uint64_t view = engine ? rd64(engine + 0x9a0) : 0;
    uint64_t get_world = view ? rd64(rd64(view) + VOFF_VIEWPORT_GET_WORLD) : 0;
    uint64_t world = get_world ? guest_call(c, get_world, 1, &view) : 0;
    uint64_t pc = 0, pawn = 0, cls = 0, comp = 0;
    if (world) {
        uint64_t pc_args[2] = { world, 0 };
        pc = guest_call(c, GA_GET_PLAYER_CONTROLLER, 2, pc_args);
        pawn = pc ? rd64(pc + OFF_PC_CHARACTER) : 0;
    }
    if (pawn) {
        cls = guest_call(c, static_class_fn, 0, NULL);
        uint64_t get_comp = rd64(rd64(pawn) + VOFF_ACTOR_GET_COMP_BY_CLASS);
        if (cls && get_comp) {
            uint64_t comp_args[2] = { pawn, cls };
            comp = guest_call(c, get_comp, 2, comp_args);
        }
    }
    if (!comp) {
        RN_LOG("cheat %s: failed (engine=%llx view=%llx world=%llx pc=%llx pawn=%llx cls=%llx)\n",
               tag, (unsigned long long)engine, (unsigned long long)view, (unsigned long long)world,
               (unsigned long long)pc, (unsigned long long)pawn, (unsigned long long)cls);
    }
    return comp;
}

void rn_cheats_tick(CPU *c) {
    install_menu();

    if ([NSApp isActive]) {
        for (int i = 0; i < CHEAT_COUNT; i++) {
            uint8_t down = CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, g_cheats[i].keycode) ? 1 : 0;
            if (down && !g_prev_key[i]) enqueue_cheat(i);
            g_prev_key[i] = down;
        }
    } else {
        memset(g_prev_key, 0, sizeof g_prev_key);
    }

    for (;;) {
        int idx = -1;
        pthread_mutex_lock(&g_mu);
        if (g_qhead != g_qtail) {
            idx = g_queue[g_qhead];
            g_qhead = (g_qhead + 1) % 32;
        }
        pthread_mutex_unlock(&g_mu);
        if (idx < 0) break;

        if (idx == CHEAT_LOW_DETAIL) {
            g_cheats[idx].state = !g_cheats[idx].state;
            int on = g_cheats[idx].state;
            rn_cvar_set(c, "r.StaticMeshLODDistanceScale", on ? "4" : "2.0");
            rn_cvar_set(c, "foliage.LODDistanceScale", on ? "0.25" : "0.5");
            rn_cvar_set(c, "r.SkeletalMeshLODBias", on ? "2" : "1");
            rn_cvar_set(c, "r.Lumen.DiffuseIndirect.Allow", on ? "0" : "1");
            rn_cvar_set(c, "r.Lumen.Reflections.Allow", on ? "0" : "1");
            update_menu_state(idx, on);
            show_toast(on ? "Low Mesh Detail: ON" : "Low Mesh Detail: OFF");
            RN_LOG("cheat Low Mesh Detail: %s\n", on ? "ON" : "OFF");
        } else if (idx == CHEAT_GOD) {
            uint64_t comp = get_player_component(c, GA_HEALTH_COMP_STATIC_CLASS, "God Mode");
            if (!comp) { show_toast("God Mode: not in-game yet"); continue; }
            uint8_t next = !rd8(comp + OFF_GOD_MODE);
            wr8(comp + OFF_DISABLE_DAMAGE_FX, next);
            wr8(comp + OFF_GOD_MODE, next);
            wr8(comp + OFF_NOT_EVERYBODY_HURTS, next);
            wr8(comp + OFF_CANT_TOUCH_THIS, next);
            g_cheats[idx].state = next;
            update_menu_state(idx, next);
            show_toast(next ? "God Mode: ON" : "God Mode: OFF");
            RN_LOG("cheat God Mode: %s\n", next ? "ON" : "OFF");
        } else if (idx == CHEAT_AMMO) {
            uint64_t comp = get_player_component(c, GA_ITEMS_COMP_STATIC_CLASS, "Unlimited Ammo");
            if (!comp) { show_toast("Unlimited Ammo: not in-game yet"); continue; }
            uint8_t next = !rd8(comp + OFF_UNLIMITED_AMMO);
            wr8(comp + OFF_UNLIMITED_AMMO, next);
            g_cheats[idx].state = next;
            update_menu_state(idx, next);
            show_toast(next ? "Unlimited Ammo: ON" : "Unlimited Ammo: OFF");
            RN_LOG("cheat Unlimited Ammo: %s\n", next ? "ON" : "OFF");
        }
    }
}
