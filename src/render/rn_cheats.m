// In-game Cheats & Performance menu and F5-F7 hotkeys for SILENT HILL 2 (GOG 1.0.10).
// Directly toggles component flags on the player's pawn (bypasses Shipping Exec stripping)
// and allows live toggling of Low Mesh Detail cvars.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#include <pthread.h>
#include <string.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include "rn.h"

#define GA_GENGINE                     0x1482d1c38ull
#define GA_GET_PLAYER_CONTROLLER       0x144aefde0ull   // UGameplayStatics::GetPlayerController(WorldContextObject, PlayerIndex)
#define GA_HEALTH_COMP_STATIC_CLASS    0x14290c050ull   // USHCharacterPlayHealthComponent::StaticClass()
#define GA_HEALTH_COMP_CLASS_FUNC      0x14290c080ull   // ClassFunc in ASHCharacterPlay::Health's property params
#define GA_ITEMS_COMP_STATIC_CLASS     0x142912d40ull   // USHCharacterPlayItemsComponent::StaticClass()
#define GA_ITEMS_COMP_CLASS_FUNC       0x142912d70ull   // ClassFunc in ASHCharacterPlay::Items's property params
#define GA_COMBAT_COMP_CLASS_FUNC      0x14290d4d0ull   // ClassFunc in ASHCharacterPlay::Combat's property params
#define GA_SET_HEALTH_VALUE            0x142a96650ull   // USHCharacterPlayHealthComponent::SetHealthValue(this, float)
#define OFF_PC_PAWN                    0x2f0            // AController::Pawn (verified at execGetPlayerCharacter 0x144b0c1fe)
#define OFF_PAWN_HEALTH                0x6b8            // ASHCharacterPlay::Health (verified at 0x14668b970 +0x38 & 0x142ac75a0)
#define OFF_PAWN_ITEMS                 0x6c0            // ASHCharacterPlay::Items  (verified at 0x14668b9c0 +0x38)
#define OFF_PAWN_COMBAT                0x6c8            // ASHCharacterPlay::Combat (verified at 0x14668ba10 +0x38 & 0x142aca7b5)
#define OFF_COMBAT_RECV_DAMAGE         0x1a8            // USHCharacterPlayCombatComponent::ReceiveDamage subcomponent (0x142aca7d2)
#define OFF_RECV_DAMAGE_OWNER          0x28             // ReceiveDamage subcomponent OwnerCharacter (0x142a909dd)
#define OFF_RECV_DAMAGE_BLOCK          0x38             // FSHBlockSystem::bIsBlocked checked at ReceiveDamage entry (0x142a90a10)
#define OFF_UOBJECT_CLASS              0x10             // UObjectBase::ClassPrivate (verified at 0x144b0c20f)
#define OFF_STRUCT_CHAIN_ARR           0x30             // FStructBaseChain::StructBaseChainArray (verified at 0x144b0c213)
#define OFF_STRUCT_CHAIN_IDX           0x38             // FStructBaseChain::NumStructBasesInChainMinusOne (verified at 0x144b0c217)
#define VOFF_VIEWPORT_GET_WORLD        0x188            // UGameViewportClient::GetWorld()
#define OFF_HEALTH_VALUE               0xf8             // USHCharacterPlayHealthComponent::HealthValue (float, 0..100)
#define OFF_DEATH_SEQ_BLOCK            0x118            // FSHBlockSystem::bIsBlocked checked in PlayDeathSequence (0x142a8dd3d)
#define OFF_DISABLE_DAMAGE_FX          0x171            // USHCharacterPlayHealthComponent::bDisableReceiveDamageEffects (0x142a8f1d7)
#define OFF_GOD_MODE                   0x172            // USHCharacterPlayHealthComponent::bGodMode
#define OFF_NOT_EVERYBODY_HURTS        0x173            // USHCharacterPlayHealthComponent::bNotEverybodyHurts
#define OFF_CANT_TOUCH_THIS            0x174            // USHCharacterPlayHealthComponent::bCantTouchThis
#define OFF_UNLIMITED_AMMO             0x279            // USHCharacterPlayItemsComponent::bUnlimitedAmmo (live at 0x142b1acb9, 0x142b321f0)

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

// Reads that cannot fault: a wrong guess yields 0 instead of a crash.
static int plausible(uint64_t p) { return p >= 0x100000000ull && p < 0x800000000000ull && !(p & 7); }
static int safe_read(uint64_t a, void *out, size_t n) {
    if (a < 0x100000000ull || a >= 0x800000000000ull) return 0;
    mach_vm_size_t got = 0;
    return mach_vm_read_overwrite(mach_task_self(), a, n, (mach_vm_address_t)out, &got) == KERN_SUCCESS && got == n;
}
static uint64_t safe_rd64(uint64_t a) { uint64_t v = 0; return (a & 7) == 0 && safe_read(a, &v, 8) ? v : 0; }
static uint32_t safe_rd32(uint64_t a) { uint32_t v = 0; return (a & 3) == 0 && safe_read(a, &v, 4) ? v : 0; }
static int safe_rd8(uint64_t a, uint8_t *out) { return safe_read(a, out, 1); }

// Exact UE 5.1 FStructBaseChain IsA check (verified at 0x144b0c20f..0x144b0c22b).
static int is_a_one(uint64_t obj, uint64_t want) {
    if (!plausible(obj) || !plausible(want)) return 0;
    uint64_t cls = safe_rd64(obj + OFF_UOBJECT_CLASS);
    if (!plausible(cls)) return 0;
    if (cls == want) return 1;
    int32_t widx = (int32_t)safe_rd32(want + OFF_STRUCT_CHAIN_IDX);
    int32_t cidx = (int32_t)safe_rd32(cls + OFF_STRUCT_CHAIN_IDX);
    if (widx >= 0 && widx <= cidx && widx < 64) {
        uint64_t arr = safe_rd64(cls + OFF_STRUCT_CHAIN_ARR);
        if (plausible(arr) && safe_rd64(arr + (uint64_t)widx * 8) == want + OFF_STRUCT_CHAIN_ARR) return 1;
    }
    return 0;
}
static int is_a(uint64_t obj, uint64_t want_a, uint64_t want_b) {
    return is_a_one(obj, want_a) || is_a_one(obj, want_b);
}

static uint64_t get_player_pawn(CPU *c, const char *tag) {
    uint64_t engine = rd64(GA_GENGINE);
    uint64_t view = plausible(engine) ? safe_rd64(engine + 0x9a0) : 0;
    uint64_t get_world = plausible(view) ? safe_rd64(safe_rd64(view) + VOFF_VIEWPORT_GET_WORLD) : 0;
    uint64_t world = get_world ? guest_call(c, get_world, 1, &view) : 0;
    uint64_t pc = 0, pawn = 0;
    if (plausible(world)) {
        uint64_t pc_args[2] = { world, 0 };
        pc = guest_call(c, GA_GET_PLAYER_CONTROLLER, 2, pc_args);
        pawn = plausible(pc) ? safe_rd64(pc + OFF_PC_PAWN) : 0;
    }
    if (!plausible(pawn) && tag) {
        RN_LOG("cheat %s: no player pawn (world=%llx pc=%llx pawn=%llx)\n", tag, (unsigned long long)world, (unsigned long long)pc, (unsigned long long)pawn);
    }
    return plausible(pawn) ? pawn : 0;
}

static uint64_t find_component(CPU *c, uint64_t pawn, uint32_t hint_off, uint64_t class_fn_a, uint64_t class_fn_b, uint32_t *cached_off, const char *tag) {
    if (!plausible(pawn)) return 0;
    uint64_t cls_a = class_fn_a ? guest_call(c, class_fn_a, 0, NULL) : 0;
    uint64_t cls_b = class_fn_b ? guest_call(c, class_fn_b, 0, NULL) : 0;
    if (!plausible(cls_a) && !plausible(cls_b)) {
        if (tag) RN_LOG("cheat %s: component class not found\n", tag);
        return 0;
    }
    uint32_t fast[2] = { *cached_off, hint_off };
    for (int i = 0; i < 2; i++) {
        if (!fast[i]) continue;
        uint64_t p = safe_rd64(pawn + fast[i]);
        if (plausible(p) && is_a(p, cls_a, cls_b)) {
            if (*cached_off != fast[i]) {
                *cached_off = fast[i];
                if (tag) RN_LOG("cheat %s: component at pawn+0x%x (%llx)\n", tag, fast[i], (unsigned long long)p);
            }
            return p;
        }
    }
    for (uint32_t off = 0x28; off < 0x1400; off += 8) {
        uint64_t p = safe_rd64(pawn + off);
        if (plausible(p) && is_a(p, cls_a, cls_b)) {
            if (*cached_off != off) {
                *cached_off = off;
                if (tag) RN_LOG("cheat %s: component at pawn+0x%x (%llx)\n", tag, off, (unsigned long long)p);
            }
            return p;
        }
    }
    if (tag) RN_LOG("cheat %s: no component of class %llx/%llx on pawn %llx\n", tag, (unsigned long long)cls_a, (unsigned long long)cls_b, (unsigned long long)pawn);
    return 0;
}

static uint32_t g_health_off, g_items_off, g_combat_off;
static uint64_t get_receive_damage_sub(CPU *c, uint64_t pawn) {
    uint64_t combat = find_component(c, pawn, OFF_PAWN_COMBAT, GA_COMBAT_COMP_CLASS_FUNC, 0, &g_combat_off, NULL);
    if (!plausible(combat)) return 0;
    uint64_t sub = safe_rd64(combat + OFF_COMBAT_RECV_DAMAGE);
    if (!plausible(sub)) return 0;
    // Extra safety: verify subcomponent's OwnerCharacter matches pawn (0x142a909dd).
    if (safe_rd64(sub + OFF_RECV_DAMAGE_OWNER) != pawn) return 0;
    uint8_t probe = 0;
    if (!safe_rd8(sub + OFF_RECV_DAMAGE_BLOCK, &probe)) return 0;
    return sub;
}

static void set_god(CPU *c, uint64_t pawn, uint64_t health, uint8_t on) {
    uint8_t probe = 0;
    if (!safe_rd8(health + OFF_CANT_TOUCH_THIS, &probe)) return;
    // Block incoming damage in Shipping (FSHBlockSystem::bIsBlocked at ReceiveDamage subcomponent +0x38).
    uint64_t dmg_sub = get_receive_damage_sub(c, pawn);
    if (dmg_sub) wr8(dmg_sub + OFF_RECV_DAMAGE_BLOCK, on);
    // Block death sequences in Shipping (FSHBlockSystem::bIsBlocked at HealthComponent +0x118).
    wr8(health + OFF_DEATH_SEQ_BLOCK, on);
    // Disable damage VFX in Shipping (+0x171) and toggle debug flags (+0x172..+0x174).
    wr8(health + OFF_DISABLE_DAMAGE_FX, on);
    wr8(health + OFF_GOD_MODE, on);
    wr8(health + OFF_NOT_EVERYBODY_HURTS, on);
    wr8(health + OFF_CANT_TOUCH_THIS, on);
    // When enabling God Mode, immediately restore health to 100.0f so critical red vignette clears.
    if (on) {
        uint32_t hp_raw = safe_rd32(health + OFF_HEALTH_VALUE);
        float hp = 0.0f;
        memcpy(&hp, &hp_raw, sizeof hp);
        if (hp < 99.5f) {
            uint64_t a[2] = { health, 0x42c80000ull }; // 100.0f IEEE 754 -> xmm1
            guest_call(c, GA_SET_HEALTH_VALUE, 2, a);
        }
    }
}

void rn_cheats_tick(CPU *c) {
    install_menu();
    // The pawn and its components are recreated on death, load, or level transition: keep active cheats applied.
    static unsigned ticks;
    if (++ticks % 15 == 0 && (g_cheats[CHEAT_GOD].state || g_cheats[CHEAT_AMMO].state)) {
        uint64_t pawn = get_player_pawn(c, NULL);
        if (pawn) {
            if (g_cheats[CHEAT_GOD].state) {
                uint64_t h = find_component(c, pawn, OFF_PAWN_HEALTH, GA_HEALTH_COMP_CLASS_FUNC, GA_HEALTH_COMP_STATIC_CLASS, &g_health_off, NULL);
                if (h) {
                    uint8_t cur = 0, dblk = 1;
                    uint64_t dmg_sub = get_receive_damage_sub(c, pawn);
                    uint32_t hp_raw = safe_rd32(h + OFF_HEALTH_VALUE);
                    float hp = 100.0f;
                    memcpy(&hp, &hp_raw, sizeof hp);
                    int need = !safe_rd8(h + OFF_DEATH_SEQ_BLOCK, &cur) || cur != 1 || hp < 99.5f;
                    if (dmg_sub && safe_rd8(dmg_sub + OFF_RECV_DAMAGE_BLOCK, &dblk) && dblk != 1) need = 1;
                    if (need) set_god(c, pawn, h, 1);
                }
            }
            if (g_cheats[CHEAT_AMMO].state) {
                uint64_t m = find_component(c, pawn, OFF_PAWN_ITEMS, GA_ITEMS_COMP_CLASS_FUNC, GA_ITEMS_COMP_STATIC_CLASS, &g_items_off, NULL);
                uint8_t cur = 0;
                if (m && safe_rd8(m + OFF_UNLIMITED_AMMO, &cur) && cur != 1) wr8(m + OFF_UNLIMITED_AMMO, 1);
            }
        }
    }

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
            rn_cvar_set(c, "r.StaticMeshLODDistanceScale", on ? "4" : "2.5");
            rn_cvar_set(c, "foliage.LODDistanceScale", on ? "0.25" : "0.4");
            rn_cvar_set(c, "r.SkeletalMeshLODBias", on ? "2" : "1");
            rn_cvar_set(c, "r.Lumen.DiffuseIndirect.Allow", on ? "0" : "1");
            rn_cvar_set(c, "r.Lumen.Reflections.Allow", "0");
            rn_cvar_set(c, "r.Shadow.MaxCSMResolution", on ? "256" : "512");
            rn_cvar_set(c, "r.VolumetricFog.GridPixelSize", on ? "64" : "32");
            update_menu_state(idx, on);
            show_toast(on ? "Low Mesh Detail: ON" : "Low Mesh Detail: OFF");
            RN_LOG("cheat Low Mesh Detail: %s\n", on ? "ON" : "OFF");
        } else if (idx == CHEAT_GOD) {
            uint64_t pawn = get_player_pawn(c, "God Mode");
            uint64_t comp = find_component(c, pawn, OFF_PAWN_HEALTH, GA_HEALTH_COMP_CLASS_FUNC, GA_HEALTH_COMP_STATIC_CLASS, &g_health_off, "God Mode");
            if (!comp) { show_toast("God Mode: not in-game yet"); continue; }
            uint8_t next = !g_cheats[idx].state;
            set_god(c, pawn, comp, next);
            g_cheats[idx].state = next;
            update_menu_state(idx, next);
            show_toast(next ? "God Mode: ON" : "God Mode: OFF");
            RN_LOG("cheat God Mode: %s (dmg_sub=%llx)\n", next ? "ON" : "OFF", (unsigned long long)get_receive_damage_sub(c, pawn));
        } else if (idx == CHEAT_AMMO) {
            uint64_t pawn = get_player_pawn(c, "Unlimited Ammo");
            uint64_t comp = find_component(c, pawn, OFF_PAWN_ITEMS, GA_ITEMS_COMP_CLASS_FUNC, GA_ITEMS_COMP_STATIC_CLASS, &g_items_off, "Unlimited Ammo");
            uint8_t probe = 0;
            if (!comp || !safe_rd8(comp + OFF_UNLIMITED_AMMO, &probe)) { show_toast("Unlimited Ammo: not in-game yet"); continue; }
            uint8_t next = !g_cheats[idx].state;
            wr8(comp + OFF_UNLIMITED_AMMO, next);
            g_cheats[idx].state = next;
            update_menu_state(idx, next);
            show_toast(next ? "Unlimited Ammo: ON" : "Unlimited Ammo: OFF");
            RN_LOG("cheat Unlimited Ammo: %s\n", next ? "ON" : "OFF");
        }
    }
}
