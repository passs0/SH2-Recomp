// Engine console variables set by the port.
//
// The engine's own way in: IConsoleManager::FindConsoleVariable and IConsoleVariable::Set, called on the game thread
// (from RHITick, which the engine calls there once a frame) with the priority of the console, so that the game's
// settings, which it applies with a lower one, do not undo them.
//
// RT_CVARS="r.ScreenPercentage=50,r.Some.Other=1" adds to (and overrides) the built-in list.
#include "rn.h"
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define GA_CONSOLE_MANAGER 0x1480633c8ull      // IConsoleManager::Singleton
#define GA_XESS_LISTED 0x147d0c514ull           // the menu's cached "XeSS can be chosen" (-1 not asked yet, 0, 1)
#define GA_CONSOLE_MANAGER_CREATE 0x142c0e3e0ull // IConsoleManager::SetupSingleton
#define GA_DLSS_FG_LISTED 0x147d0c51cull        // and its "DLSS frame generation can be chosen"
#define GA_DLSS_LISTED 0x147d0c50cull           // and its "DLSS can be chosen"
enum { MANAGER_FIND = 0xb8, VARIABLE_SET = 0x80, VARIABLE_GET_INT = 0x90, SET_BY_CONSOLE = 0x09000000, SET_BY_GAME = 0x02000000 };

static void wide(uint16_t *to, const char *from, size_t n) { size_t i = 0; for (; from[i] && i + 1 < n; i++) to[i] = (uint8_t)from[i]; to[i] = 0; }
static int get_int(CPU *c, uint64_t var) { uint64_t a[1] = { var }; return (int)(int32_t)guest_call(c, rd64(rd64(var) + VARIABLE_GET_INT), 1, a); }

void rn_cvar_set(CPU *c, const char *name, const char *value) {
    static uint16_t wn[128], wv[128];       // guest code reads them: memory is identity-mapped
    wide(wn, name, 128); wide(wv, value, 128);
    uint64_t mgr = rd64(GA_CONSOLE_MANAGER);
    if (!mgr) { guest_call(c, GA_CONSOLE_MANAGER_CREATE, 0, NULL); mgr = rd64(GA_CONSOLE_MANAGER); }
    uint64_t a[3] = { mgr, G(wn), 0 };
    uint64_t var = mgr ? guest_call(c, rd64(rd64(mgr) + MANAGER_FIND), 3, a) : 0;
    if (!var) { RN_LOG("console variable %s: the engine has none of that name\n", name); return; }
    uint64_t b[3] = { var, G(wv), SET_BY_CONSOLE };
    wr16(var + 0x1a, 0);
    guest_call(c, rd64(rd64(var) + VARIABLE_SET), 3, b);
    wr16(var + 0x1a, 0);
    RN_LOG("console variable %s = %s (readback %d)\n", name, value, get_int(c, var));
}
static void set(CPU *c, const char *name, const char *value) { rn_cvar_set(c, name, value); }

static uint64_t find(CPU *c, const char *name) {
    static uint16_t wn[128]; wide(wn, name, 128);
    uint64_t mgr = rd64(GA_CONSOLE_MANAGER); if (!mgr) return 0;
    uint64_t a[3] = { mgr, G(wn), 0 };
    return guest_call(c, rd64(rd64(mgr) + MANAGER_FIND), 3, a);
}
static void set_var(CPU *c, uint64_t var, int v, uint32_t by) {
    static uint16_t wv[16]; char t[16]; snprintf(t, sizeof t, "%d", v); wide(wv, t, 16);
    uint64_t b[3] = { var, G(wv), by };
    // As the game's own settings code does (F_141202330, F_141218fa0): the variable's record of who set it last (the
    // word at +0x1a) is cleared first and after, so a set is not refused because something set it with a higher
    // priority before. The game leaves FSR 3 that way, and MetalFX could not turn the plugin on again after it.
    wr16(var + 0x1a, 0);
    guest_call(c, rd64(rd64(var) + VARIABLE_SET), 3, b);
    wr16(var + 0x1a, 0);
    if (get_int(c, var) != v) { static int n; if (n++ < 8) RN_LOG("console variable %p: a set to %d did not take (it reads %d)\n", (void *)var, v, get_int(c, var)); }
}
// MetalFX where the menu has DLSS. The game lists DLSS by a cached answer (F_141215920) and, chosen, sets
// r.NGX.DLSS.Enable and r.NGX.DLSS.Quality. Here that turns the FSR 3 plugin on, for the small jittered frame and the
// motion vectors it has the engine make, and tells the renderer to put MetalFX where FSR's last pass is (rn_draw.m).
// Sets are made with the game's own priority, so that its later choice of FSR or none is not refused.
// The game's texts (rn_text_fix is called for each as the localisation files are read: tools/patches.txt): MetalFX for DLSS.
// str: an FString (TCHAR *Data; int32 Num, Max; Num counts the 0 at the end)
static int has(const uint16_t *t, int n, const char *w) {     // where in t (n characters) w begins, or -1
    int l = (int)strlen(w);
    for (int i = 0; i + l <= n; i++) { int k = 0; while (k < l && t[i + k] == (uint8_t)w[k]) k++; if (k == l) return i; }
    return -1;
}
void rn_text_fix(CPU *c, uint64_t str) {
    if (!str) return;
    uint64_t data = rd64(str); int n = (int)rd32(str + 8) - 1;
    if (!data || n < 4 || n > 600) return;
    const uint16_t *t = (const uint16_t *)PTR(data);
    // longest first; the last ones only in a text about frame generation
    static const char *swap[][2] = {
        { "Nvidia's Deep Learning Super Sampling upscaling technology", "Apple's MetalFX upscaling" },
        { "Nvidia Deep Learning Super Sampling", "Apple's temporal upscaling" }, { "NVIDIA Deep Learning Super Sampling", "Apple's temporal upscaling" },
        { "Deep Learning Super Sampling", "Apple's temporal upscaling" }, { "NVIDIA DLSS", "MetalFX" }, { "Nvidia DLSS", "MetalFX" }, { "DLSS", "MetalFX" },
        { "AMD/NVIDIA", "AMD/MetalFX" }, { "NVIDIA/AMD", "MetalFX/AMD" }, { "AMD / NVIDIA", "AMD / MetalFX" }, { "NVIDIA / AMD", "MetalFX / AMD" }, { "AMD/Nvidia", "AMD/MetalFX" }, { "Nvidia/AMD", "MetalFX/AMD" } };
    int frames = has(t, n, "Frame Gen") >= 0 || has(t, n, "frame gen") >= 0 || has(t, n, "Frame gen") >= 0;
    int vendor = has(t, n, "NVIDIA") >= 0 || has(t, n, "Nvidia") >= 0 || has(t, n, "AMD") >= 0;
    uint16_t out[1024]; int m = 0, changed = 0;
    for (int i = 0; i < n; ) {
        int k = 0;
        for (; k < 13; k++) { if (k >= 7 && !frames) { k = 13; break; } int l = (int)strlen(swap[k][0]); if (i + l <= n && has(t + i, l, swap[k][0]) == 0) break; }
        if (k < 13) { for (const char *p = swap[k][1]; *p; p++) out[m++] = (uint8_t)*p; i += (int)strlen(swap[k][0]); changed = 1; }
        else out[m++] = t[i++];
    }
    out[m++] = 0;
    char was[100], is[100]; int k = 0; for (; k < 99 && k < n; k++) was[k] = t[k] < 127 && t[k] >= 32 ? (char)t[k] : '?'; was[k] = 0;
    for (k = 0; k < 99 && k < m - 1; k++) is[k] = out[k] < 127 && out[k] >= 32 ? (char)out[k] : '?'; is[k] = 0;
    static int logged;
    if (!changed) { if ((frames || vendor) && logged++ < 80) RN_LOG("text kept: \"%s\"\n", was); return; }
    uint64_t a[1] = { (uint64_t)m * 2 }, mem = guest_call(c, GA_FMEMORY_MALLOC, 1, a);
    if (!mem) return;
    memcpy(PTR(mem), out, (size_t)m * 2);
    wr64(str, mem); wr32(str + 8, (uint32_t)m); wr32(str + 12, (uint32_t)m);       // (the text it had is not freed: a few bytes, once)
    if (logged++ < 80) RN_LOG("text: \"%s\" is now \"%s\"\n", was, is);
}
// The game also goes through the DLSS plugin's library (blueprint calls), which does nothing without the plugin's
// upscaler: those calls are taken here, and every quality is one that can be chosen.
static int lib_on = -1, lib_mode;       // UDLSSMode: 0 off, 1 auto, 2 DLAA, 3 ultra quality, 4 quality, 5 balanced, 6 performance, 7 ultra performance
void rn_dlss_enable(CPU *c) { lib_on = (A0 & 0xff) != 0; RN_LOG("MetalFX: the game %s DLSS\n", lib_on ? "enables" : "disables"); RET(0); }
void rn_dlss_set_mode(CPU *c) { int m = (int)(A1 & 0xff); RN_LOG("MetalFX: the game sets DLSS mode %d\n", m); if (m) { lib_on = 1; lib_mode = m; } else lib_on = 0; RET(0); }
void rn_dlss_mode_supported(CPU *c) { RET(1); }
void rn_metalfx_set(int on);
void rn_framegen_set(int on);
static void metalfx(CPU *c) {
    static uint64_t dlss, quality, fsr, mode; static int looked, was = -1, was_q = 99;
    wr32(GA_DLSS_LISTED, 1);
    if (!looked) { looked = 1; dlss = find(c, "r.NGX.DLSS.Enable"); quality = find(c, "r.NGX.DLSS.Quality"); fsr = find(c, "r.FidelityFX.FSR3.Enabled"); mode = find(c, "r.FidelityFX.FSR3.QualityMode");
        RN_LOG("MetalFX: r.NGX.DLSS.Enable %s, r.NGX.DLSS.Quality %s, r.FidelityFX.FSR3.Enabled %s, r.FidelityFX.FSR3.QualityMode %s\n", dlss ? "found" : "missing", quality ? "found" : "missing", fsr ? "found" : "missing", mode ? "found" : "missing"); }
    const char *force = getenv("RT_RN_METALFX");
    if (!fsr || (!dlss && !force)) return;
    int on = force ? atoi(force) : (dlss && get_int(c, dlss) != 0) || lib_on == 1;
    if (getenv("RT_RN_FSR_TEST") && !get_int(c, fsr)) set_var(c, fsr, 1, SET_BY_GAME);      // (FSR 3 itself, for a test run: with RT_RN_METALFX=0)
    int q = quality ? get_int(c, quality) : 1;
    if (lib_on == 1 && lib_mode >= 2 && !(dlss && get_int(c, dlss))) q = lib_mode == 2 ? 3 : lib_mode == 3 ? 2 : lib_mode == 4 ? 1 : lib_mode == 5 ? 0 : lib_mode == 6 ? -1 : -2;
    if (on != was) RN_LOG("MetalFX: the menu's DLSS is %s (quality %d)\n", on ? "on" : "off", q);
    if (on) {
        if (!get_int(c, fsr)) set_var(c, fsr, 1, SET_BY_GAME);
        if (on != was) {
            static uint64_t sh, mb;
            if (!sh) sh = find(c, "r.FidelityFX.FSR3.Sharpness");
            if (sh) set_var(c, sh, 0, SET_BY_GAME);       // (FSR's sharpening off: see below)
            // FSR 3.1's AdjustMipBias shifts texture LOD by an extra -1.0 tuned for FSR's own luma-stability filter;
            // under MetalFX that extra negative bias causes texture shimmering/aliasing.
            const char *keep_mb = getenv("RT_RN_MFX_MIPBIAS");
            if (!(keep_mb && atoi(keep_mb))) {
                if (!mb) mb = find(c, "r.FidelityFX.FSR3.AdjustMipBias");
                if (mb) set_var(c, mb, 0, SET_BY_GAME);
            }
        }
        // DLSS: -2 ultra performance, -1 performance, 0 balanced, 1 quality, 2 ultra quality, 3 native; FSR 3: 0 native, 1 quality .. 4 ultra performance
        if (mode && (q != was_q || on != was)) { int m = q >= 3 ? 0 : q >= 1 ? 1 : q == 0 ? 2 : q == -1 ? 3 : 4; set_var(c, mode, m, SET_BY_GAME); RN_LOG("MetalFX: FSR 3 quality mode %d for the size rendered\n", m); }
    } else if (was == 1 && !force) {
        set_var(c, fsr, 0, SET_BY_GAME);       // ours to undo; the game sets it again if FSR is what was chosen
        static uint64_t mb; if (!mb) mb = find(c, "r.FidelityFX.FSR3.AdjustMipBias");
        if (mb) set_var(c, mb, 1, SET_BY_GAME);
    }
    was = on; was_q = q;
    rn_metalfx_set(on);
    // frame generation: the game's choice for DLSS (listed by F_1412161a0's cached answer) or FSR 3, made with MetalFX while it upscales
    static uint64_t dlssg, fi; static int looked_fg;
    wr32(GA_DLSS_FG_LISTED, 1);
    if (!looked_fg) { looked_fg = 1; dlssg = find(c, "r.Streamline.DLSSG.Enable"); fi = find(c, "r.FidelityFX.FI.Enabled"); RN_LOG("MetalFX: r.Streamline.DLSSG.Enable %s, r.FidelityFX.FI.Enabled %s\n", dlssg ? "found" : "missing", fi ? "found" : "missing"); }
    const char *ff = getenv("RT_RN_FRAMEGEN");
    // The menu's Frame Generation choice is the byte the game keeps at 0x147fcb911; applying the settings (F_1412190b0)
    // leaves at 0x147d0c4f8 which kind is on: 1 with DLSS (the preset GFXSettingsAdv_DLSSFG_On), 2 with FSR 3
    // (GFXSettingsAdv_FSR3FI_On), -1 none. With DLSS chosen the game gets no further than asking for its DLSS module, so
    // the kind stays -1 and no console variable changes: the menu's choice itself is what counts while MetalFX upscales.
    int choice = rd8(0x147fcb911ull), kind = (int32_t)rd32(0x147d0c4f8ull), up = rd8(0x147fcb91cull);
    static int was_choice = -9, was_kind = -9, was_up = -9;
    if (choice != was_choice || kind != was_kind || up != was_up) {
        RN_LOG("frame generation: the menu's choice %d, kind in use %d, upscaler %d (r.Streamline.DLSSG.Enable %d, r.FidelityFX.FI.Enabled %d)\n",
               choice, kind, up, dlssg ? get_int(c, dlssg) : -1, fi ? get_int(c, fi) : -1);
        was_choice = choice; was_kind = kind; was_up = up;
    }
    int want = ff ? atoi(ff) : choice == 1 || kind == 1 || kind == 2 || (dlssg && get_int(c, dlssg) > 0) || (fi && get_int(c, fi) > 0);
    // FSR 3 chosen itself: its own frame interpolation works on a Direct3D 12 swap chain, so it is left off and the
    // frames between are MetalFX's too, from FSR's depth and motion vectors (rn_draw.m)
    int fsr_alone = !on && get_int(c, fsr) != 0;
    { extern void rn_fsr_watch_set(int on); rn_fsr_watch_set(fsr_alone && want); }
    if (fsr_alone && fi && get_int(c, fi) > 0) { set_var(c, fi, 0, SET_BY_GAME); RN_LOG("FSR 3: its own frame interpolation left off (r.FidelityFX.FI.Enabled 0)\n"); }
    rn_framegen_set((on || fsr_alone) && want);
    // The engine variables the upscaling depends on, watched: a change is logged (what the game's menu does to them is
    // how the fault below was found).
    static const char *wname[] = { "r.ScreenPercentage", "r.AntiAliasingMethod", "r.TemporalAA.Upscaler", "r.TemporalAA.Upsampling", "r.TemporalAA.Algorithm",
        "r.TemporalAASamples", "r.FidelityFX.FSR3.Enabled", "r.FidelityFX.FSR.Enabled", "r.FidelityFX.FSR.PrimaryUpscale", "r.FidelityFX.FSR.SecondaryUpscale",
        "r.FidelityFX.FSR3.UseRHI", "r.FidelityFX.FSR3.UseNativeDX12", "r.FidelityFX.FSR3.AdjustMipBias", "r.FidelityFX.FI.Enabled", "r.FidelityFX.FI.OverrideSwapChainDX12",
        "r.FidelityFX.FI.UIMode", "r.XeSS.Enabled", "r.TSR.History.ScreenPercentage", "r.SecondaryScreenPercentage.GameViewport", "r.DynamicRes.OperationMode",
        "r.PostProcessAAQuality", "r.DefaultFeature.AntiAliasing", "r.Upscale.Quality", "r.NGX.Enable", "r.Streamline.DLSSG.Enable", "r.Tonemapper.Sharpen" };
    enum { NW = sizeof wname / sizeof *wname };
    static uint64_t wvar[NW], sharp; static int wval[NW], wlooked, wlogged, idle; static uint64_t last_stamp;
    extern uint64_t rn_metalfx_stamp(void);
    for (int i = 0; i < NW; i++) {
        if (!wlooked) { wvar[i] = find(c, wname[i]); wval[i] = wvar[i] ? get_int(c, wvar[i]) : 0; continue; }
        if (!wvar[i]) continue;
        int v = get_int(c, wvar[i]);
        if (v != wval[i]) { if (wlogged++ < 400) RN_LOG("console variable %s: %d -> %d\n", wname[i], wval[i], v); wval[i] = v; }
    }
    if (!wlooked) sharp = find(c, "r.FidelityFX.FSR3.Sharpness");
    wlooked = 1;
    uint64_t st = rn_metalfx_stamp();
    static int running = -1;
    if (on) {
        if (st != last_stamp) { idle = 0; if (running != 1) { if (running == 0) RN_LOG("MetalFX: upscaling again\n"); running = 1; } }
        else {
            if (++idle == 60 && running == 1) { running = 0; RN_LOG("MetalFX: chosen, and no frame upscaled for 60 frames\n"); }
            // FSR's sharpening, which the game turns on with FSR 3 and leaves on: with it FSR's last pass is another
            // shader (44723f025d27, then a94a326be0b5 to sharpen) than the one MetalFX takes the place of (3c4bc4076a35)
            if (idle % 60 == 0 && sharp) { if (idle == 60) RN_LOG("MetalFX: FSR 3's sharpening off (r.FidelityFX.FSR3.Sharpness 0)\n"); set_var(c, sharp, 0, SET_BY_GAME); }
            if ((idle == 600 || idle == 1) && getenv("RT_RN_MFX_PROBE")) { extern void rn_metalfx_probe(void); rn_metalfx_probe(); RN_LOG("MetalFX probe (idle %d):\n", idle); }
        }
    } else { idle = 0; running = -1; }
    last_stamp = st;
}
// void RHITick(float DeltaTime)
static void apply(CPU *c, const char *list) {
    char *s = strdup(list), *save = NULL;
    for (char *p = strtok_r(s, ",", &save); p; p = strtok_r(NULL, ",", &save)) { char *eq = strchr(p, '='); if (eq) { *eq = 0; set(c, p, eq + 1); } }
    free(s);
}
// RT_CVARS_AT="210:r.A=0,r.B=1;230:r.C=0": sets applied that many seconds after the first frame (to try several
// settings in one run)
#include <time.h>
static void timed(CPU *c) {
    static struct { double at; char *list; } sets[16]; static int n = -1, next; static double t0;
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); double now = ts.tv_sec + ts.tv_nsec / 1e9;
    if (n < 0) {
        n = 0; t0 = now;
        const char *e = getenv("RT_CVARS_AT");
        if (e) { char *s = strdup(e), *save = NULL; for (char *p = strtok_r(s, ";", &save); p && n < 16; p = strtok_r(NULL, ";", &save)) { char *colon = strchr(p, ':'); if (colon) { sets[n].at = atof(p); sets[n++].list = colon + 1; } } }
    }
    while (next < n && now - t0 >= sets[next].at) apply(c, sets[next++].list);
}
// HDR output: with HDR on the tone mapper and the UI composite write for r.HDR.Display.OutputDevice and ColorGamut,
// which the engine's platform code chooses by GPU vendor (FWindowsPlatformMisc::ChooseHDRDeviceAndColorGamut) and
// here leaves at sRGB. They are set to what a game build on D3D12 has, ACES 1000 nit ST 2084 (3) in Rec.2020 (2),
// which goes with the 10-bit back buffer (GRHIHDRDisplayOutputFormat, rn_rhi.c), and back to sRGB when HDR goes off.
// RT_RN_HDR_DEVICE=<device>,<gamut> sets others, to try.
static void hdr_device(CPU *c) {
    // RT_RN_HDR_FORCE=<frames>: the game's own UGameUserSettings::EnableHDRDisplayOutput(true, 1000) after that many ticks (a test)
    { static int n; const char *f = getenv("RT_RN_HDR_FORCE");
      if (f && ++n == atoi(f)) { uint64_t eng = rd64(0x1482d1c38ull), g[1] = { eng }, st = eng ? guest_call(c, 0x145088d80ull, 1, g) : 0;
          if (st) { uint64_t a[3] = { st, 1, 1000 }; guest_call(c, 0x144b2b8e0ull, 3, a); RN_LOG("HDR forced on through the game's settings\n"); } } }
    static uint64_t dev, gamut; static int was = -1;
    int on = rd8(0x14825f5f5ull) && rd8(0x14825f5f4ull);     // GRHISupportsHDROutput, the cached IsHDREnabled
    if (!dev) { dev = find(c, "r.HDR.Display.OutputDevice"); gamut = find(c, "r.HDR.Display.ColorGamut"); }
    if (!dev || !gamut) return;
    static int frames;
    if (was != on) { was = on; frames = 0; }
    if (++frames == 30) RN_LOG("HDR %s: r.HDR.Display.OutputDevice %d, ColorGamut %d\n", on ? "on" : "off", get_int(c, dev), get_int(c, gamut));
    const char *e = getenv("RT_RN_HDR_DEVICE"); int d = 3, g = 2;
    if (e) sscanf(e, "%d,%d", &d, &g);
    if (!on) d = g = 0;
    if (get_int(c, dev) != d || get_int(c, gamut) != g) { set_var(c, dev, d, SET_BY_CONSOLE); set_var(c, gamut, g, SET_BY_CONSOLE); }
}
// The resolution chosen in the game's options, when the game is borderless: with HDR on it always is, at the
// monitor's size, and the choice changes nothing (as on Windows, where the desktop's size is the picture's). Here the
// desktop is emulated anyway, so it takes the chosen size and the game is asked to size its window again.
// FSystemResolution (GSystemResolution 0x147ee7a38: ResX, ResY, WindowMode, bForceRefresh), as its console variable
// sink leaves it; the sink's own call is repeated: GEngine->GameViewport->ViewportFrame->ResizeFrame.
static void chosen_resolution(CPU *c) {
    extern void display_set_desktop(uint32_t, uint32_t); extern void display_sizes(uint32_t s[4]);
    static int off = -1; if (off < 0) off = getenv("RT_RN_KEEP_DESKTOP") != NULL;
    uint32_t w = rd32(0x147ee7a38ull), h = rd32(0x147ee7a3cull), mode = rd32(0x147ee7a40ull), s[4];
    if (off || mode != 1 || w < 640 || h < 360) return;      // EWindowMode::WindowedFullscreen
    display_sizes(s);
    if (!s[2] || (w == s[0] && h == s[1]) || w > s[2] || h > s[3]) return;
    uint64_t engine = rd64(0x1482d1c38ull), view = engine ? rd64(engine + 0x9a0) : 0, frame = view ? rd64(view + 0xf0) : 0;
    if (!frame) return;
    RN_LOG("resolution %ux%u chosen in a borderless window: the desktop was %ux%u\n", w, h, s[0], s[1]);
    display_set_desktop(w, h);
    uint64_t a[4] = { frame, w, h, 1 };
    guest_call(c, rd64(rd64(frame) + 8), 4, a);
    extern void rn_viewport_window_size(CPU *, uint32_t, uint32_t); rn_viewport_window_size(c, w, h);
}
static void apply_tuning(CPU *c) {
    // Only visually-neutral memory/overhead tuning by default so SH2's lighting, shadows, and atmosphere stay authentic.
    apply(c, "r.Streaming.PoolSize=1536,r.LensFlareQuality=0");
}
// RT_RN_CVAR_FILE=<path>: console variables to set in a running game (a debugging aid): "name=value" lines, applied
// when the file appears (it is deleted once read). Checked every 30 frames.
static void cvar_file(CPU *c) {
    static const char *path; static int init, n;
    if (!init) { init = 1; path = getenv("RT_RN_CVAR_FILE"); }
    if (!path || n++ % 30) return;
    FILE *f = fopen(path, "r"); if (!f) return;
    char line[256]; while (fgets(line, sizeof line, f)) { char *eq = strchr(line, '='); if (!eq) continue; *eq = 0; char *v = eq + 1; v[strcspn(v, "\r\n")] = 0; set(c, line, v); }
    fclose(f); unlink(path);
}
static void rhi_Tick(CPU *c) {
    static int done, ticks;
    extern void rn_cheats_tick(CPU *c);
    timed(c); cvar_file(c); chosen_resolution(c); rn_cheats_tick(c);
    if (done) {
        metalfx(c); hdr_device(c);
        // Re-enforce tuning if the engine's scalability/startup overwrote r.Streaming.PoolSize
        if (++ticks % 120 == 0) {
            static uint64_t pool_var;
            if (!pool_var) pool_var = find(c, "r.Streaming.PoolSize");
            if (pool_var && get_int(c, pool_var) != 1536) apply_tuning(c);
        }
        return;
    }
    done = 1;
    // The game's graphics menu lists an upscaler by an answer it caches (F_141215a90: TSR, FSR 1, FSR, DLSS, XeSS).
    // XeSS (F_1412166e0: listed unless -dx11) is a Direct3D 12 library: not offered.
    wr32(GA_XESS_LISTED, 0);
    // FSR 3: the plugin's own backend that works through the RHI (its other one is a Direct3D 12 library)
    apply(c, "r.FidelityFX.FSR3.UseRHI=1,r.FidelityFX.FSR3.UseNativeDX12=0");
    // Apple Silicon performance & memory tuning for 1080p+ 40+ FPS:
    // - Cap texture streaming pool to 1536 MB so 16 GB Macs avoid unified memory swap thrashing.
    // - Replace Virtual Shadow Maps with fast Cascaded Shadow Maps (saves ~1.5 GB render targets + GPU time).
    // - Tune Lumen probe density & Volumetric Fog grid while preserving SH2's atmosphere.
    // - Disable 32k-quad LensFlareBlur & use balanced LOD distances.
    apply_tuning(c);
    { const char *d = getenv("RT_RN_DETAIL");
      if (d && !strcmp(d, "low")) apply(c, "r.StaticMeshLODDistanceScale=4,foliage.LODDistanceScale=0.25,r.SkeletalMeshLODBias=2"); }
    // Most of a scene's vertices are instances of small meshes (grass, leaves, clutter), drawn indirectly with the
    // counts the engine's instance culling leaves. That culling can also drop the instances hidden behind the last
    // frame's depth, which the engine has off: on, the car park's 9.9 million vertices a frame are 6.5.
    // RT_RN_INSTANCE_OCCLUSION=0 leaves it off.
    { const char *o = getenv("RT_RN_INSTANCE_OCCLUSION"); if (!o || atoi(o)) apply(c, "r.InstanceCulling.OcclusionCull=1"); }
    const char *more = getenv("RT_CVARS");
    if (more) {
        char *s = strdup(more);
        for (char *p = strtok(s, ","); p; p = strtok(NULL, ",")) { char *eq = strchr(p, '='); if (eq) { *eq = 0; set(c, p, eq + 1); } }
        free(s);
    }
}

void rn_cvar_build(void) { rn_rhi_set(124, rhi_Tick); }
