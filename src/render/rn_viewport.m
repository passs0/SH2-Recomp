// Viewports: the engine's FRHIViewport for a window, and what reaches the screen. The engine-side object is still
// the Null RHI's (a plain FRHIViewport); this file ties it to the window's CAMetalLayer and presents.
// For now a present shows a cleared drawable: the back buffer the engine draws to is not a Metal texture yet.
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CAEDRMetadata.h>
#import <AppKit/AppKit.h>
#include <pthread.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <unistd.h>
#include <math.h>
#include "rn.h"

extern void *rt_window_metal_layer(uint64_t hwnd);
extern uint64_t rt_last_surface_hwnd;

typedef struct { uint64_t rhi; uint64_t hwnd; void *layer; uint32_t w, h, format; int fullscreen; uint64_t presents; uint64_t back; uint32_t back_format; int hdr; } Viewport;   // back: the back buffer, an FRHITexture *
static Viewport viewports[8];
enum { GA_IAT_GETWINDOWLONGW = 0x145e432e0ull, GA_IAT_GETCLIENTRECT = 0x145e43358ull, GA_IAT_SETWINDOWPOS = 0x145e433e0ull };   // the game's own imports of user32
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
id<MTLCommandBuffer> rn_cmd(void);
void rn_cmd_commit(id<CAMetalDrawable> present, int wait);
void rn_draw_stats(uint64_t s[8]);
void rn_draw_missing(uint64_t s[7]);

static Viewport *find(uint64_t rhi) {
    for (int i = 0; i < 8; i++) if (viewports[i].rhi == rhi) return &viewports[i];
    return NULL;
}
// ---- HDR ----
// The engine has HDR output when GRHISupportsHDROutput says so and r.HDR.EnableHDROutput is set (the game's HDR
// option, which is there when the first is). Slate then asks for the viewport in GRHIHDRDisplayOutputFormat and the
// tonemapper writes for the display: PQ-encoded Rec. 2020 into a 10-bit back buffer (HDR10), or linear Rec. 709 where
// 1.0 is 80 nits into a 16-bit float one (scRGB). The layer shows either as extended dynamic range content.
// RT_RN_HDR=0: never; =1: also on a display that reports no HDR.
enum { GA_RHI_SUPPORTS_HDR_OUTPUT = 0x14825f5f5, GA_RHI_IS_HDR_ENABLED = 0x14825f5f4 };
int rn_display_hdr(void) {
    const char *e = getenv("RT_RN_HDR");
    if (e) return atoi(e) != 0;
    CGFloat most = 1;
    for (NSScreen *sc in NSScreen.screens) if (sc.maximumPotentialExtendedDynamicRangeColorComponentValue > most) most = sc.maximumPotentialExtendedDynamicRangeColorComponentValue;
    return most > 1.01;
}
// RT_RN_HDR_PROBE=1: what the game's own checks for its HDR option answer, once, some presents in
static void hdr_probe(CPU *c) {
    static int n; if (!getenv("RT_RN_HDR_PROBE") || ++n != 600) return;
    uint64_t a[1] = { (uint64_t)-1 }; uint64_t any = guest_call(c, 0x141215fd0ull, 1, a) & 0xff;
    a[0] = 0; uint64_t first = guest_call(c, 0x141215fd0ull, 1, a) & 0xff;
    uint32_t count = rd32(0x147fcb940ull); uint64_t list = rd64(0x147fcb938ull);
    RN_LOG("HDR probe: the game's check says %llu for any monitor, %llu for monitor 0; its list has %u\n", (unsigned long long)any, (unsigned long long)first, count);
    for (uint32_t i = 0; i < count && i < 4 && list; i++) { uint64_t e = list + 0x58ull * i;
        RN_LOG("HDR probe:   monitor %u: %d,%d..%d,%d primary %u, name length %u\n", i, (int)rd32(e + 0x30), (int)rd32(e + 0x34), (int)rd32(e + 0x38), (int)rd32(e + 0x3c), rd8(e + 0x50), rd32(e + 8)); }
    { static uint8_t dm[0x80]; memset(dm, 0, sizeof dm); uint64_t r[1] = { G(dm) }; guest_call(c, 0x142f2baa0ull, 1, r);
      RN_LOG("HDR probe: the engine's display metrics built now: %ux%u, %u monitors; the object the game asks is %llx (the RHI is %llx), the application %llx\n",
             rd32(G(dm)), rd32(G(dm) + 4), rd32(G(dm) + 0x10), (unsigned long long)rd64(0x14825f660ull), (unsigned long long)rn_null, (unsigned long long)rd64(0x14818d240ull));
      wr8(0x147fcb67bull, 0); guest_call(c, 0x141219ea0ull, 0, r);
      RN_LOG("HDR probe: the game's list built again has %u\n", rd32(0x147fcb940ull)); }
    uint64_t eng = rd64(0x1482d1c38ull), g[1] = { eng }, set = eng ? guest_call(c, 0x145088d80ull, 1, g) : 0;
    if (set) { uint64_t fn = rd64(rd64(set) + 0x340), s1[1] = { set };
        RN_LOG("HDR probe: settings %llx, its check is the function %llx, which says %llu; byte +0x10c is %u\n", (unsigned long long)set, (unsigned long long)fn, (unsigned long long)(guest_call(c, fn, 1, s1) & 0xff), rd8(set + 0x10c)); }
}
static int hdr_on(void) { return rd8(GA_RHI_SUPPORTS_HDR_OUTPUT) && rd8(GA_RHI_IS_HDR_ENABLED); }
static void set_color(Viewport *v) {
    if (!v->layer) return;
    CAMetalLayer *l = (__bridge CAMetalLayer *)v->layer;
    { static int was = -1; int now = rd8(GA_RHI_SUPPORTS_HDR_OUTPUT) | rd8(GA_RHI_IS_HDR_ENABLED) << 1;
      if (now != was) { was = now; RN_LOG("HDR: the display %s it, the engine has it %s (back buffer format %lu)\n", now & 1 ? "offers" : "does not offer", now & 2 ? "on" : "off", (unsigned long)l.pixelFormat); } }
    int mode = !hdr_on() ? 0 : l.pixelFormat == MTLPixelFormatRGBA16Float ? 2 : l.pixelFormat == MTLPixelFormatBGRA8Unorm ? 0 : 1;
    if (mode == v->hdr - 1) return;
    v->hdr = mode + 1;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(mode == 1 ? kCGColorSpaceITUR_2100_PQ : mode == 2 ? kCGColorSpaceExtendedLinearSRGB : kCGColorSpaceSRGB);
    // No EDR metadata: with it the system tone maps the picture for the display's headroom, on top of the game's own
    // tone mapping for the peak set in its HDR options, and the whole picture comes out darker (the Metal HUD too).
    // Without, the display gets the picture as the game wrote it, as on Windows. RT_RN_HDR_TONEMAP=1: with.
    const char *tm = getenv("RT_RN_HDR_TONEMAP"); int no_tm = !(tm && atoi(tm));
    dispatch_block_t apply = ^{
        l.wantsExtendedDynamicRangeContent = mode != 0;
        l.colorspace = cs;
        // (what 1.0 is in nits: for the system's own tone mapping when the display has less headroom than the picture)
        l.EDRMetadata = no_tm ? nil : mode == 1 ? [CAEDRMetadata HDR10MetadataWithMinLuminance:0.005f maxLuminance:1000 opticalOutputScale:100]
                      : mode == 2 ? [CAEDRMetadata HDR10MetadataWithMinLuminance:0.005f maxLuminance:1000 opticalOutputScale:80] : nil;
        CGColorSpaceRelease(cs);
    };
    if (NSThread.isMainThread) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
    RN_LOG("display output: %s\n", mode == 1 ? "HDR10 (Rec. 2020, PQ)" : mode == 2 ? "HDR, scRGB (linear, 1.0 = 80 nits)" : "SDR (sRGB)");
}
// EColorSpaceAndEOTF RHIGetColorSpace(FRHIViewport *): ERec709_sRGB whatever the output, as the D3D12 RHI answers (it
// keeps the base class's). Any other answer has Slate take the window for one whose system does the HDR encoding:
// the scene's view family is then marked bIsHDR and the tone mapper writes sRGB of nits / 160 for a conversion pass
// a game build does not have, while the UI composite it does have decodes the scene as PQ: a flat, grey picture.
uint32_t rn_viewport_color_space(uint64_t rhi) { (void)rhi; return 0x21; }
static void configure(Viewport *v, uint32_t w, uint32_t h) {
    v->w = w; v->h = h;
    if (!v->layer || !w || !h) return;
    CAMetalLayer *l = (__bridge CAMetalLayer *)v->layer;
    l.device = (__bridge id<MTLDevice>)rn_gpu.mtl;
    MTLPixelFormat f = (MTLPixelFormat)rn_metal_format(v->format, 0);
    l.pixelFormat = f == MTLPixelFormatRGB10A2Unorm || f == MTLPixelFormatRGBA16Float ? f : MTLPixelFormatBGRA8Unorm;
    l.framebufferOnly = NO;     // the back buffer is copied into the drawable
    l.drawableSize = CGSizeMake(w, h);
    set_color(v);
}

// The back buffer: an ordinary engine texture of the viewport's size, made through our own RHICreateTexture, that the
// engine renders its final image and UI to. A present copies it into the layer's drawable.
static uint64_t back_buffer(CPU *c, Viewport *v) {
    if (v->back) {
        RnRes *r = rn_res_find(v->back);
        if (r && r->width == v->w && r->height == v->h && v->back_format == v->format) return v->back;
        // resized: the old one keeps the reference this viewport held (it is not released yet: a leak per resize)
    }
    static const uint16_t name[] = { 'B', 'a', 'c', 'k', 'B', 'u', 'f', 'f', 'e', 'r', 0 };
    uint8_t desc[0x50] = { 0 };     // FRHITextureCreateDesc
    uint64_t flags = 1ull << 0 | 1ull << 3 | 1ull << 18;   // RenderTargetable, ShaderResource, Presentable
    uint32_t extent[2] = { v->w, v->h }, one = 1; float alpha = 1;
    memcpy(desc, &flags, 8);
    desc[0x08] = 1; memcpy(desc + 0x18, &alpha, 4);         // ClearValue: a colour, opaque black
    memcpy(desc + 0x20, extent, 8);
    desc[0x28] = 1; desc[0x2a] = 1; desc[0x2c] = 1; desc[0x2d] = 1;   // Depth, ArraySize, NumMips, NumSamples (2D)
    desc[0x2e] = (uint8_t)v->format;
    memcpy(desc + 0x30, &one, 4);                           // GPUMask
    uint64_t np = G(name); memcpy(desc + 0x40, &np, 8);
    uint64_t ref = 0, a[3] = { rn_null, G(&ref), G(desc) };
    guest_call(c, rd64(rd64(rn_null) + 8 * 63), 3, a);      // RHICreateTexture: ref holds one reference
    v->back = ref; v->back_format = v->format;
    return ref;
}
// FTexture2DRHIRef RHIGetViewportBackBuffer(FRHIViewport *)
static void rhi_GetViewportBackBuffer(CPU *c) {
    uint64_t out = A1, vp = A2, self = A0;
    pthread_mutex_lock(&mu);
    Viewport *v = find(vp);
    uint64_t tex = v && v->w && v->h ? back_buffer(c, v) : 0;
    pthread_mutex_unlock(&mu);
    if (!tex) { c->rcx = self; c->rdx = out; c->r8 = vp; rn_null_call(c, 101); return; }
    __atomic_add_fetch((uint32_t *)PTR(tex + 8), 1, __ATOMIC_SEQ_CST);     // TRefCountPtr: FRHIResource's reference count
    wr64(out, tex);
    RET(out);
}

// FViewportRHIRef RHICreateViewport(void *WindowHandle, uint32 SizeX, uint32 SizeY, bool bIsFullscreen, EPixelFormat)
static void rhi_CreateViewport(CPU *c) {
    uint64_t out = A1, hwnd = A2; uint32_t w = (uint32_t)A3, h = (uint32_t)AN(4), format = (uint8_t)AN(6); int fullscreen = (int)AN(5) & 1;
    rn_null_call(c, 118);            // the engine-side FRHIViewport
    uint64_t rhi = rd64(out);
    pthread_mutex_lock(&mu);
    Viewport *v = find(0);
    if (v) {
        v->rhi = rhi; v->hwnd = hwnd; v->layer = rt_window_metal_layer(hwnd); v->presents = 0; v->back = 0;
        v->format = rn_metal_format(format, 0) ? format : 2;     // PF_B8G8R8A8 when the engine has no preference
        configure(v, w, h); v->fullscreen = fullscreen;
        rt_last_surface_hwnd = hwnd;
    }
    pthread_mutex_unlock(&mu);
    RN_LOG("RHICreateViewport(hwnd %llx, %ux%u%s, format %u) -> %llx%s\n", (unsigned long long)hwnd, w, h, fullscreen ? ", fullscreen" : "", format,
           (unsigned long long)rhi, v && v->layer ? "" : " (no Metal layer for this window)");
}
// void RHIResizeViewport(FRHIViewport *, uint32 SizeX, uint32 SizeY, bool bIsFullscreen[, EPixelFormat])
static void resize(CPU *c, uint32_t format) {
    pthread_mutex_lock(&mu);
    Viewport *v = find(A1);
    int fullscreen = (int)AN(4) & 1, mode = 0;
    if (!format || !rn_metal_format(format, 0)) format = v ? v->format : 0;
    if (v && (v->w != (uint32_t)A2 || v->h != (uint32_t)A3 || v->fullscreen != fullscreen || v->format != format)) {
        v->format = format;
        configure(v, (uint32_t)A2, (uint32_t)A3);
        mode = v->fullscreen != fullscreen || fullscreen; v->fullscreen = fullscreen;
        RN_LOG("RHIResizeViewport(%llx, %ux%u%s, format %u)\n", (unsigned long long)A1, v->w, v->h, fullscreen ? ", fullscreen" : "", format);
    }
    uint32_t w = v ? v->w : 0, h = v ? v->h : 0; uint64_t hwnd = v ? v->hwnd : 0;
    pthread_mutex_unlock(&mu);
    // Exclusive fullscreen at a size is that display mode, as a D3D swap chain would switch it: the runtime shows the
    // mode scaled to the whole screen. Windowed again: the desktop's mode.
    if (mode) { extern void display_set_mode(uint32_t, uint32_t); display_set_mode(fullscreen ? w : 0, fullscreen ? h : 0); }
    // A borderless window (the game's windowed fullscreen) has the size of its back buffer. The engine sizes the
    // window to the monitor before it leaves exclusive fullscreen, which here is still the emulated mode's size, and
    // then asks for a back buffer of the desktop's: the picture was left in a window a quarter of the screen.
    if (!fullscreen && hwnd && w && h) {
        uint64_t a[7] = { hwnd, (uint64_t)-16 };                                    // GWL_STYLE
        uint32_t style = (uint32_t)guest_call(c, rd64(GA_IAT_GETWINDOWLONGW), 2, a);
        static int32_t rect[4];
        a[1] = G(rect); rect[2] = rect[3] = 0;
        guest_call(c, rd64(GA_IAT_GETCLIENTRECT), 2, a);
        if ((style & 0x80000000u) && !(style & 0x00c00000u) && (rect[2] != (int32_t)w || rect[3] != (int32_t)h)) {     // WS_POPUP, no WS_CAPTION
            RN_LOG("borderless window %dx%d -> the back buffer's %ux%u\n", rect[2], rect[3], w, h);
            uint64_t p[7] = { hwnd, 0, 0, 0, w, h, 0x14 };                          // SWP_NOZORDER | SWP_NOACTIVATE
            guest_call(c, rd64(GA_IAT_SETWINDOWPOS), 7, p);
        }
    }
}
// The game's window (the first viewport's) at w x h, if it is not: after the desktop took a chosen resolution
// (rn_cvar.c), where the engine does not size a borderless window down by itself. Its WM_SIZE resizes the viewport.
void rn_viewport_window_size(CPU *c, uint32_t w, uint32_t h) {
    pthread_mutex_lock(&mu);
    uint64_t hwnd = 0; for (int i = 0; i < 8 && !hwnd; i++) if (viewports[i].rhi) hwnd = viewports[i].hwnd;
    pthread_mutex_unlock(&mu);
    if (!hwnd) return;
    static int32_t rect[4]; rect[2] = rect[3] = 0;
    uint64_t a[2] = { hwnd, G(rect) };
    guest_call(c, rd64(GA_IAT_GETCLIENTRECT), 2, a);
    if (rect[2] == (int32_t)w && rect[3] == (int32_t)h) return;
    RN_LOG("the game's window %dx%d -> %ux%u\n", rect[2], rect[3], w, h);
    uint64_t p[7] = { hwnd, 0, 0, 0, w, h, 0x14 };
    guest_call(c, rd64(GA_IAT_SETWINDOWPOS), 7, p);
}
static void rhi_ResizeViewport(CPU *c) { resize(c, 0); }
static void rhi_ResizeViewportFormat(CPU *c) { resize(c, (uint8_t)AN(5)); }      // the overload with a preferred EPixelFormat
// RT_RN_SHOT=prefix: the back buffer at presents 300, 900 and 1800 is written to prefix_<n>.tga
static void shot(id<MTLTexture> t, uint64_t n) {
    const char *prefix = getenv("RT_RN_SHOT");
    if (!prefix || t.storageMode != MTLStorageModeShared) return;
    size_t w = t.width, h = t.height;
    uint8_t *px = malloc(w * h * 4);
    [t getBytes:px bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    char path[1200]; snprintf(path, sizeof path, "%s_%llu.tga", prefix, (unsigned long long)n);
    FILE *fp = fopen(path, "wb");
    if (fp) {
        uint8_t hd[18] = { 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, w & 255, w >> 8, h & 255, h >> 8, 32, 0x28 };
        fwrite(hd, 1, 18, fp);
        MTLPixelFormat f = t.pixelFormat;
        for (size_t i = 0; i < w * h; i++) {
            uint8_t *p = px + 4 * i, o[4];
            if (f == MTLPixelFormatRGB10A2Unorm) { uint32_t v; memcpy(&v, p, 4); o[2] = v >> 2; o[1] = v >> 12; o[0] = v >> 22; }
            else if (f == MTLPixelFormatRGBA8Unorm) { o[0] = p[2]; o[1] = p[1]; o[2] = p[0]; }
            else { o[0] = p[0]; o[1] = p[1]; o[2] = p[2]; }
            o[3] = 255; fwrite(o, 1, 4, fp);
        }
        fclose(fp);
        RN_LOG("screenshot %s (%zux%zu)\n", path, w, h);
    }
    free(px);
}
// ---- MetalFX frame generation ----
// With the game's frame generation chosen while MetalFX upscales (rn_cvar.c), a present shows two pictures: one
// MetalFX's frame interpolator makes between the last frame and this one, then this one half a frame time later.
// It is given the finished frames (interface included, for now), and the depth and motion vectors of the upscale.
// MetalFX's frame interpolator is new in macOS 26 (and in its SDK): on an older system, or built with an older SDK,
// there is no frame generation, and the game's option does nothing.
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
#define RN_FG 1
#else
#define RN_FG 0
#endif
static int fg_can(void) {
#if RN_FG
    if (@available(macOS 26.0, *)) return 1;
#endif
    return 0;
}
static int fg_on;
void rn_framegen_set(int on) {
    if (on && !fg_can()) { static int once; if (!once++) RN_LOG("MetalFX frame generation: needs macOS 26, not available here\n"); on = 0; }
    if (on != fg_on) RN_LOG("MetalFX frame generation %s\n", on ? "on" : "off"); fg_on = on;
}
int rn_metalfx_frame(void **depth, void **motion, float jitter[2], float *tan_half_fov, uint64_t *stamp);
#if RN_FG
static id<MTLFXFrameInterpolator> fg API_AVAILABLE(macos(26.0));
#endif
static id<MTLTexture> fg_prev, fg_out, fg_cur, fg_scene, fg_mix; static NSUInteger fg_key[6]; static uint64_t fg_stamp; static double fg_time; static int fg_have, fg_scene_have;
static id<MTLComputePipelineState> fg_pipe;
// The interface. The engine draws the frame to the back buffer, then the interface over it in passes named Slate...:
// the back buffer as it is when the first of them begins is the frame without interface, and that is what is
// interpolated. The picture between then gets this frame's interface: wherever the finished frame differs from the
// frame without interface, the finished frame is taken.
int rn_framegen_wants(uint64_t tex) {
    if (!fg_on) return 0;
    for (int i = 0; i < 8; i++) if (viewports[i].rhi && viewports[i].back == tex) return 1;
    return 0;
}
void rn_framegen_pass(void *texture, const char *name, int load) {
    static char seen[8][64]; static int nseen;
    int k = 0; while (k < nseen && strcmp(seen[k], name)) k++;
    if (k == nseen && nseen < 8) { snprintf(seen[nseen++], 64, "%s", name); RN_LOG("MetalFX frame generation: a pass on the back buffer: %s (%s what is there)\n", name, load ? "keeps" : "replaces"); }
    if (fg_scene_have || strncmp(name, "Slate", 5) || !load || !fg_scene) return;
    id<MTLTexture> t = (__bridge id<MTLTexture>)texture;
    if (t.width != fg_scene.width || t.height != fg_scene.height || t.pixelFormat != fg_scene.pixelFormat) return;
    id<MTLBlitCommandEncoder> blit = [rn_cmd() blitCommandEncoder]; [blit copyFromTexture:t toTexture:fg_scene]; [blit endEncoding];
    fg_scene_have = 1;
}
static id<MTLComputePipelineState> mix_pipeline(id<MTLDevice> dev) {
    static int tried; if (tried++) return fg_pipe;
    NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void mix_ui(texture2d<float, access::read> frame [[texture(0)]], texture2d<float, access::read> scene [[texture(1)]], texture2d<float, access::read> between [[texture(2)]],\n"
        "                   texture2d<float, access::write> o [[texture(3)]], uint2 p [[thread_position_in_grid]]) {\n"
        "    if (p.x >= o.get_width() || p.y >= o.get_height()) return;\n"
        "    float4 f = frame.read(p), s = scene.read(p), b = between.read(p);\n"
        "    float3 d = abs(f.rgb - s.rgb); float m = saturate(max(d.r, max(d.g, d.b)) * 48.0);\n"
        "    o.write(float4(mix(b.rgb, f.rgb, m), 1.0), p);\n}\n";
    NSError *e = nil; id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e];
    if (lib) fg_pipe = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"mix_ui"] error:&e];
    if (!fg_pipe) RN_LOG("MetalFX frame generation: the interface cannot be kept apart: %s\n", e.localizedDescription.UTF8String);
    return fg_pipe;
}
// the picture between, in a texture to copy to a drawable; nil when there is none this frame
#if RN_FG
static id<MTLTexture> framegen26(id<MTLTexture> src, double *dt) API_AVAILABLE(macos(26.0)) {
    void *dp = NULL, *mp = NULL; float jit[2], tan_half; uint64_t stamp;
    int scene_have = fg_scene_have; fg_scene_have = 0;
    if (!fg_on || !rn_metalfx_frame(&dp, &mp, jit, &tan_half, &stamp) || stamp == fg_stamp) { fg_have = 0; return nil; }
    id<MTLTexture> depth = (__bridge id<MTLTexture>)dp, motion = (__bridge id<MTLTexture>)mp;
    id<MTLDevice> dev = (__bridge id<MTLDevice>)rn_gpu.mtl;
    NSUInteger key[6] = { depth.width, depth.height, src.width, src.height, src.pixelFormat, depth.pixelFormat };
    if (!fg || memcmp(key, fg_key, sizeof key)) {
        memcpy(fg_key, key, sizeof key); fg_have = 0; fg = nil; fg_scene = nil;
        if (![MTLFXFrameInterpolatorDescriptor supportsDevice:dev]) { static int once; if (!once++) RN_LOG("MetalFX frame generation: not supported by this GPU\n"); return nil; }
        MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
        d.colorTextureFormat = src.pixelFormat; d.outputTextureFormat = src.pixelFormat; d.depthTextureFormat = depth.pixelFormat; d.motionTextureFormat = motion.pixelFormat;
        d.inputWidth = depth.width; d.inputHeight = depth.height; d.outputWidth = src.width; d.outputHeight = src.height;
        fg = [d newFrameInterpolatorWithDevice:dev];
        RN_LOG("MetalFX frame interpolator %lux%lu, picture %lux%lu (format %lu): %s\n", (unsigned long)key[0], (unsigned long)key[1], (unsigned long)key[2], (unsigned long)key[3], (unsigned long)key[4], fg ? "made" : "refused");
        if (!fg) return nil;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat width:src.width height:src.height mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = fg.colorTextureUsage | MTLTextureUsageShaderRead; fg_prev = [dev newTextureWithDescriptor:td]; fg_cur = [dev newTextureWithDescriptor:td]; fg_scene = [dev newTextureWithDescriptor:td];
        td.usage = fg.outputTextureUsage | MTLTextureUsageShaderRead; fg_out = [dev newTextureWithDescriptor:td];
        td.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead; fg_mix = [dev newTextureWithDescriptor:td];
        return nil;     // the frame without interface is kept from the next frame on
    }
    double now = CACurrentMediaTime(); *dt = now - fg_time; fg_time = now; fg_stamp = stamp;
    id<MTLCommandBuffer> cb = rn_cmd();
    id<MTLTexture> t = fg_prev; fg_prev = fg_cur; fg_cur = t;       // last frame's picture is the previous one now
    id<MTLTexture> scene = scene_have ? fg_scene : src;             // (no interface pass seen: the finished frame)
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder]; [blit copyFromTexture:scene toTexture:fg_cur]; [blit endEncoding];
    int had = fg_have; fg_have = 1;
    if (!had || *dt > 0.5) return nil;
    fg.colorTexture = fg_cur; fg.prevColorTexture = fg_prev; fg.depthTexture = depth; fg.motionTexture = motion; fg.outputTexture = fg_out;
    fg.motionVectorScaleX = depth.width; fg.motionVectorScaleY = depth.height;
    fg.jitterOffsetX = jit[0]; fg.jitterOffsetY = jit[1];
    fg.deltaTime = (float)*dt; fg.nearPlane = 10; fg.farPlane = 1e7f; fg.depthReversed = YES;
    fg.fieldOfView = tan_half > 0.05f && tan_half < 5 ? 2 * atanf(tan_half) * 57.29578f : 50; fg.aspectRatio = (float)src.width / src.height;
    fg.shouldResetHistory = NO;
    [fg encodeToCommandBuffer:cb];
    if (!scene_have || !mix_pipeline(dev)) return fg_out;
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:fg_pipe];
    [ce setTexture:src atIndex:0]; [ce setTexture:fg_cur atIndex:1]; [ce setTexture:fg_out atIndex:2]; [ce setTexture:fg_mix atIndex:3];
    [ce dispatchThreadgroups:MTLSizeMake((src.width + 15) / 16, (src.height + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [ce endEncoding];
    return fg_mix;
}
#endif
static id<MTLTexture> framegen(id<MTLTexture> src, double *dt) {
#if RN_FG
    if (@available(macOS 26.0, *)) return framegen26(src, dt);
#endif
    return nil;
}
// void IRHICommandContext::RHIEndDrawingViewport(FRHIViewport *, bool bPresent, bool bLockToVsync)
// A present that comes much later than the one before it is logged with what the renderer did in between (shaders
// converted, pipelines built, textures made and streamed): what a hitch is made of.
// What the render thread's guest code was doing during a hitch: a thread notes the function it last entered (CPU.fn)
// every 250 microseconds, and a hitch logs the functions it saw most.
static CPU *hitch_cpu; static _Atomic uint32_t hitch_head; static uint64_t hitch_ring[1 << 14];
static void *hitch_sampler(void *arg) {
    for (;;) { usleep(250); CPU *c = hitch_cpu; if (c) { uint32_t h = atomic_fetch_add(&hitch_head, 1); hitch_ring[h & ((1 << 14) - 1)] = c->fn; } }
    return NULL;
}
static void hitch_top(double secs, char *out, size_t n) {
    uint32_t head = hitch_head, count = (uint32_t)(secs * 4000); if (count > (1 << 14) - 8) count = (1 << 14) - 8;
    struct { uint64_t fn; uint32_t n; } top[512]; int nt = 0;
    for (uint32_t i = 0; i < count; i++) {
        uint64_t f = hitch_ring[(head - 1 - i) & ((1 << 14) - 1)]; int k = 0;
        while (k < nt && top[k].fn != f) k++;
        if (k == nt && nt < 512) top[nt++] = (typeof(top[0])){ f, 0 };
        if (k < nt) top[k].n++;
    }
    out[0] = 0; size_t len = 0;
    for (int r = 0; r < 6 && nt; r++) {
        int b = 0; for (int k = 1; k < nt; k++) if (top[k].n > top[b].n) b = k;
        len += (size_t)snprintf(out + len, n - len, " F_%llx:%u", (unsigned long long)top[b].fn, top[b].n); top[b].n = 0;
    }
}
extern uint64_t rn_native_ticks;
static void hitch_note(CPU *c) {
    static uint64_t nt0; static mach_timebase_info_data_t tbi; if (!tbi.denom) mach_timebase_info(&tbi);
    double nat = (double)(rn_native_ticks - nt0) * tbi.numer / tbi.denom / 1e6; nt0 = rn_native_ticks;
    static int started; if (!started && getenv("RT_RN_HITCH_PROFILE")) { started = 1; pthread_t t; pthread_create(&t, NULL, hitch_sampler, NULL); pthread_detach(t); }
    hitch_cpu = c;
    static double last, ms0; static uint64_t sh0, gp0, cp0, tx0, st0, n; double ms = rn_pipeline_seconds() * 1e3;
    double now = CACurrentMediaTime(), dt = last ? now - last : 0; last = now;
    uint64_t sh[4], ps[6], nt, tb, stt[3]; rn_shader_stats(sh); rn_pipeline_stats(ps); rn_texture_stats(&nt, &tb);
    { extern void rn_texture_streaming_stats(uint64_t s[3]); rn_texture_streaming_stats(stt); }
    if (n++ > 600 && dt > 0.09) { static int logged; char hot[400]; hitch_top(dt, hot, sizeof hot); if (logged++ < 400) RN_LOG("hot:%s\nhitch %.0f ms (%.0f ms in our natives, %.0f ms of it making pipelines): +%llu shaders converted, +%llu graphics and +%llu compute pipelines, %+lld textures, +%llu streamed in\n", hot, dt * 1e3, nat, ms - ms0,
        (unsigned long long)(sh[0] - sh0), (unsigned long long)(ps[0] - gp0), (unsigned long long)(ps[3] - cp0), (long long)nt - (long long)tx0, (unsigned long long)(stt[0] - st0)); }
    sh0 = sh[0]; gp0 = ps[0]; cp0 = ps[3]; tx0 = nt; st0 = stt[0]; ms0 = ms;
}
static void ctx_EndDrawingViewport(CPU *c) {
    hitch_note(c);
    if (getenv("RT_RN_HDR_PROBE")) { CPU saved = *c; hdr_probe(c); *c = saved; }
    pthread_mutex_lock(&mu);
    Viewport *v = find(A1);
    void *layer = v ? v->layer : NULL;
    if (v) set_color(v);
    uint64_t n = v ? ++v->presents : 0, back = v ? v->back : 0;
    pthread_mutex_unlock(&mu);
    @autoreleasepool {
        RnRes *br = back ? rn_res_find(back) : NULL;
        id<MTLTexture> src = br ? (__bridge id<MTLTexture>)br->obj : nil;
        int presented = 0; static uint64_t fg_shown; (void)presented;
        // bLockToVsync is the game's VSync option. A CAMetalLayer waits for the display's refresh by default, which
        // held every frame rate to the display's 60 whatever the option said. RT_RN_VSYNC=1 or 0 overrides the game.
        if (layer && (A2 & 1)) { extern void rn_splash_hide(int late); rn_splash_hide(n > 600); }
        if (layer && (A2 & 1)) {
            static int force = -2, was = -1; if (force == -2) { const char *e = getenv("RT_RN_VSYNC"); force = e ? atoi(e) != 0 : -1; }
            int sync = force >= 0 ? force : (int)(A3 & 1);
            if (sync != was) { ((__bridge CAMetalLayer *)layer).displaySyncEnabled = sync; was = sync; RN_LOG("presents %s the display's refresh\n", sync ? "wait for" : "do not wait for"); }
        }
        id<CAMetalDrawable> d = layer && (A2 & 1) ? [(__bridge CAMetalLayer *)layer nextDrawable] : nil;
        // RT_RN_SHOT_EVERY=seconds: by time instead (prefix_<seconds since the first present>.tga)
        static double every = -1, first, last; static uint64_t shot_name;
        if (every < 0) { const char *e = getenv("RT_RN_SHOT_EVERY"); every = e ? atof(e) : 0; first = last = CACurrentMediaTime(); }
        static double from = -1; if (from < 0) { const char *e = getenv("RT_RN_SHOT_FROM"); from = e ? atof(e) : 0; }    // RT_RN_SHOT_FROM=seconds: none before
        int want_shot = src && getenv("RT_RN_SHOT") && (every > 0 ? CACurrentMediaTime() - last >= every && CACurrentMediaTime() - first >= from : n == 300 || n == 900 || n == 1800);
        if (want_shot && every > 0) { last = CACurrentMediaTime(); shot_name = every < 1 ? (uint64_t)((last - first) * 1000) : (uint64_t)(last - first); }   // (milliseconds when more often than a second)
        if (d && src && src.pixelFormat == d.texture.pixelFormat && src.width == d.texture.width && src.height == d.texture.height) {
            rn_cmd_commit(nil, 0);      // ends the frame's last pass; the copy goes in a buffer of its own
            double dt = 0; id<MTLTexture> mid = framegen(src, &dt);
            if (mid) {      // d shows the picture between; this frame's goes to a drawable of its own, shown half a frame time after
                // (d is handed over before the second is asked for: a layer has three drawables, and with last
                // frame's two still on their way a second one held here was waited for until the wait gave up, a second)
                id<MTLBlitCommandEncoder> blit = [rn_cmd() blitCommandEncoder];
                [blit copyFromTexture:mid toTexture:d.texture]; [blit endEncoding];
                [rn_cmd() presentDrawable:d]; rn_cmd_commit(nil, 0);
                id<CAMetalDrawable> d2 = [(__bridge CAMetalLayer *)layer nextDrawable];
                if (d2) {
                    blit = [rn_cmd() blitCommandEncoder]; [blit copyFromTexture:src toTexture:d2.texture]; [blit endEncoding];
                    [rn_cmd() presentDrawable:d2 afterMinimumDuration:dt / 2];
                } else { static int once; if (!once++) RN_LOG("MetalFX frame generation: no second drawable for a frame\n"); }
                d = nil; presented = 1; fg_shown++;
            }
            if (!mid) {
            id<MTLBlitCommandEncoder> blit = [rn_cmd() blitCommandEncoder];
            [blit copyFromTexture:src toTexture:d.texture];
            [blit endEncoding];
            }
        } else if (d) {
            static int once; if (!once++ && src) RN_LOG("the back buffer (%lux%lu, Metal format %lu) does not match the drawable (%lux%lu, %lu): not shown\n",
                (unsigned long)src.width, (unsigned long)src.height, (unsigned long)src.pixelFormat, (unsigned long)d.texture.width,
                (unsigned long)d.texture.height, (unsigned long)d.texture.pixelFormat);
        }
        rn_cmd();
        rn_cmd_commit(d, want_shot);
        if (want_shot) shot(src, every > 0 ? shot_name : n);
        if (fg_on && n % 600 == 0) RN_LOG("MetalFX frame generation: %llu pictures made between frames so far\n", (unsigned long long)fg_shown);
        if (n == 1 || n % 600 == 0) {
            uint64_t nb, bb, nt, tb, sh[4], ps[6], ar[2], dr[8];
            rn_buffer_stats(&nb, &bb); rn_texture_stats(&nt, &tb); rn_shader_stats(sh); rn_pipeline_stats(ps); rn_draw_stats(dr);
            { extern void rn_pipeline_archive_stats(uint64_t s[2]); rn_pipeline_archive_stats(ar); }
            { extern void rn_texture_census(void); rn_texture_census(); }
            RN_LOG("present %llu: %llu buffers (%llu MB), %llu textures (%llu MB); shaders %llu converted, %llu cached, %llu failed; "
                   "pipelines %llu graphics, %llu compute, %llu refused (%llu archive hits, %llu misses), %.1f s in Metal\n", (unsigned long long)n, (unsigned long long)nb,
                   (unsigned long long)(bb >> 20), (unsigned long long)nt, (unsigned long long)(tb >> 20), (unsigned long long)sh[0],
                   (unsigned long long)sh[1], (unsigned long long)sh[2], (unsigned long long)ps[0], (unsigned long long)ps[3],
                   (unsigned long long)(ps[1] + ps[4]), (unsigned long long)ar[0], (unsigned long long)ar[1], rn_pipeline_seconds());
            { id<MTLDevice> dv = (__bridge id<MTLDevice>)rn_gpu.mtl; extern size_t rn_later_count(void);
              RN_LOG("  memory: Metal says %llu MB allocated on the device (buffers and textures counted here: %llu MB); %zu objects waiting to be released\n",
                     (unsigned long long)(dv.currentAllocatedSize >> 20), (unsigned long long)((bb + tb) >> 20), rn_later_count()); rn_track_report();
              uint64_t st[3]; extern void rn_texture_streaming_stats(uint64_t s[3]); rn_texture_streaming_stats(st);
              RN_LOG("  texture streaming: %llu textures given more mips, %llu fewer; the engine's pool is %llu MB\n", (unsigned long long)st[0], (unsigned long long)st[1], (unsigned long long)(st[2] >> 20)); }
            RN_LOG("  so far: %llu render passes, %llu draws, %llu draws skipped, %llu bindings missing\n", (unsigned long long)dr[2],
                   (unsigned long long)dr[0], (unsigned long long)dr[1], (unsigned long long)dr[3]);
            uint64_t ub[4]; rn_uniform_stats(ub);
            uint64_t mk[7]; rn_draw_missing(mk);
            RN_LOG("  missing: %llu constant buffers, %llu views, %llu unordered access views, %llu samplers; views: %llu registers empty, %llu not ours, %llu unusable\n",
                   (unsigned long long)mk[0], (unsigned long long)mk[1], (unsigned long long)mk[2], (unsigned long long)mk[3], (unsigned long long)mk[4],
                   (unsigned long long)mk[5], (unsigned long long)mk[6]);
            RN_LOG("  compute: %llu dispatches, %llu skipped; %llu copies, %llu clears\n", (unsigned long long)dr[4], (unsigned long long)dr[5],
                   (unsigned long long)dr[6], (unsigned long long)dr[7]);
            RN_LOG("  uniform buffers: %llu created, %llu updated; graph resources %llu, %llu of them ours\n", (unsigned long long)ub[0],
                   (unsigned long long)ub[1], (unsigned long long)ub[2], (unsigned long long)ub[3]);
        }
    }
}

// bool RHIGetAvailableResolutions(FScreenResolutionArray &Resolutions, bool bIgnoreRefreshRate)
// The sizes the game may run at: the usual ones up to the main display's own, and that one. The game keeps a saved
// resolution only if it is in this list (without one it takes the desktop's size every time). The window shows
// whatever size the game picks scaled to the screen.
#include <CoreGraphics/CoreGraphics.h>
#define GA_OPERATOR_NEW 0x142bbfdd0ull      // operator new(size_t): FMemory::Malloc, as a TArray's allocator frees
// The game's own addition to FDynamicRHI (slot 134): bool GetOutputInfo(int32 Index, FOutputInfo &Out), the DXGI
// output Index (-1: the first) of the adapter. FOutputInfo (0x58 bytes): FString DeviceName +0 (DXGI_OUTPUT_DESC's),
// FString MonitorName +0x10 (MONITORINFOEX's szDevice), rcMonitor +0x30, rcWork +0x40, bool bPrimary +0x50. The game
// replaces its monitor list with these, and offers HDR in its options only for the entry that is primary: with the
// null RHI's answer (no output) the option stayed grey. One output here, the runtime's first monitor.
enum { GA_FSTRING_PRINTF = 0x142bf1dc0ull, GA_WIDE_PERCENT_S = 0x145e700d4ull, GA_IAT_GETMONITORINFOW = 0x145e43160ull };
static void rhi_GetOutputInfo(CPU *c) {
    int32_t index = (int32_t)A1; uint64_t out = A2;
    if (index > 0 || !out) { RET(0); return; }
    static uint8_t mi[0x68];                    // MONITORINFOEXW: cbSize, rcMonitor +4, rcWork +20, dwFlags +36, szDevice +40
    static uint16_t name[32];
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mu);
    memset(mi, 0, sizeof mi); mi[0] = 0x68;
    uint64_t a[3] = { 0x4D4F4E0000000001ull, G(mi) };   // (the runtime's handle of monitor 0)
    guest_call(c, rd64(GA_IAT_GETMONITORINFOW), 2, a);
    memcpy(name, mi + 40, sizeof name); name[31] = 0;
    if (!name[0]) { static const uint16_t d[] = { '\\', '\\', '.', '\\', 'D', 'I', 'S', 'P', 'L', 'A', 'Y', '1', 0 }; memcpy(name, d, sizeof d); }
    memset(PTR(out), 0, 0x58);
    for (int i = 0; i < 2; i++) { uint64_t p[3] = { out + 0x10 * i, GA_WIDE_PERCENT_S, G(name) }; guest_call(c, GA_FSTRING_PRINTF, 3, p); }
    memcpy(PTR(out + 0x30), mi + 4, 32);
    wr8(out + 0x50, 1);
    pthread_mutex_unlock(&mu);
    RET(1);
}
static void rhi_GetAvailableResolutions(CPU *c) {
    uint64_t arr = A1;
    static const uint32_t usual[][2] = { { 1280, 720 }, { 1600, 900 }, { 1920, 1080 }, { 2560, 1440 }, { 3200, 1800 }, { 3840, 2160 } };
    uint32_t list[8][2]; unsigned n = 0, nw = 0, nh = 0;
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(CGMainDisplayID());
    if (m) { nw = (uint32_t)CGDisplayModeGetPixelWidth(m); nh = (uint32_t)CGDisplayModeGetPixelHeight(m); CGDisplayModeRelease(m); }
    for (unsigned i = 0; i < 6; i++) if (!nw || (usual[i][0] <= nw && usual[i][1] <= nh && !(usual[i][0] == nw && usual[i][1] == nh))) { list[n][0] = usual[i][0]; list[n][1] = usual[i][1]; n++; }
    if (nw) { list[n][0] = nw; list[n][1] = nh; n++; }
    uint64_t a[1] = { n * 12ull };
    uint64_t mem = guest_call(c, GA_OPERATOR_NEW, 1, a);
    if (!mem) { RET(0); return; }
    for (unsigned i = 0; i < n; i++) { wr32(mem + 12 * i, list[i][0]); wr32(mem + 12 * i + 4, list[i][1]); wr32(mem + 12 * i + 8, 60); }
    wr64(arr, mem); wr32(arr + 8, n); wr32(arr + 12, n);        // TArray: data, ArrayNum, ArrayMax (it comes empty)
    RET(1);
}

void rn_viewport_build(void) {
    rn_rhi_set(118, rhi_CreateViewport);
    rn_rhi_set(119, rhi_ResizeViewportFormat);
    rn_rhi_set(120, rhi_ResizeViewport);
    rn_rhi_set(133, rhi_GetAvailableResolutions); rn_rhi_set(134, rhi_GetOutputInfo);
    rn_rhi_set(101, rhi_GetViewportBackBuffer);
    rn_ctx_set(53, ctx_EndDrawingViewport);
}
