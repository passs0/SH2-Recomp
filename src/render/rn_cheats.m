// In-game Cheats menu and F5-F10 hotkeys for SILENT HILL 2 (GOG 1.0.10).
// Dispatches built-in SHDebug_* exec commands on the game thread via GEngine->Exec.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#include <pthread.h>
#include <string.h>
#include "rn.h"

#define GA_GENGINE 0x1482d1c38ull
#define GA_GLOG_GET 0x142ced1d0ull

typedef struct {
    const char *title;
    const char *cmd;
    CGKeyCode keycode;
    const char *key_label;
    int is_toggle;
    int state;
} CheatEntry;

static CheatEntry g_cheats[] = {
    { "God Mode (F5)",             "SHDebug_Character_Health_GodMode",           0x60, "F5",  1, 0 },
    { "Unlimited Ammo (F6)",       "SHDebug_Character_Items_UnlimitedAmmo",      0x61, "F6",  1, 0 },
    { "Full Heal (F7)",            "SHDebug_Character_Health_FakeHeal",          0x62, "F7",  0, 0 },
    { "Give All Weapons (F8)",     "SHDebug_Character_Items_GiveAllWeapons",     0x64, "F8",  0, 0 },
    { "Give All Consumables (F9)", "SHDebug_Character_Items_GiveAllConsumables", 0x65, "F9",  0, 0 },
    { "Force Sprint (F10)",        "SHDebug_Character_Movement_ForceSprint",     0x6d, "F10", 1, 0 },
};
enum { CHEAT_COUNT = sizeof g_cheats / sizeof *g_cheats };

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

void rn_cheats_tick(CPU *c) {
    install_menu();

    // Poll F5-F10 only when the app is active (edge-triggered).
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

        CheatEntry *ch = &g_cheats[idx];
        uint64_t engine = rd64(GA_GENGINE);
        uint64_t view = engine ? rd64(engine + 0x9a0) : 0;
        uint64_t world = view ? rd64(view + 0x78) : 0;
        uint64_t glog = guest_call(c, GA_GLOG_GET, 0, NULL);
        uint64_t exec_fn = (engine && glog) ? rd64(rd64(engine + 0x28) + 8) : 0;
        if (!exec_fn) {
            RN_LOG("cheat %s: GEngine not ready\n", ch->cmd);
            continue;
        }
        static uint16_t wcmd[128];
        size_t len = strlen(ch->cmd);
        if (len >= 128) len = 127;
        for (size_t i = 0; i < len; i++) wcmd[i] = (uint8_t)ch->cmd[i];
        wcmd[len] = 0;

        uint64_t a[4] = { engine + 0x28, world, G(wcmd), glog };
        uint64_t ok = guest_call(c, exec_fn, 4, a) & 0xff;
        if (ok && ch->is_toggle) {
            ch->state = !ch->state;
            update_menu_state(idx, ch->state);
        }
        RN_LOG("cheat %s (%s): %s%s\n", ch->cmd, ch->key_label, ok ? "ok" : "not handled (load a save/in-game first)",
               (ok && ch->is_toggle) ? (ch->state ? " [ON]" : " [OFF]") : "");
    }
}
