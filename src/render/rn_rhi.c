// The engine's FDynamicRHI, as an object of ours. tools/native.txt replaces FD3D12DynamicRHIModule::IsSupported and
// ::CreateRHI, so when the engine picks its default RHI ("D3D12") it gets this object, and every renderer call it
// makes arrives in the table below: a native where one is written, otherwise a trap that names the slot. One run
// therefore lists, in the order the engine reaches them, the parts of the RHI still to write (rhi_slots.h has the
// D3D12 RHI's implementation of each slot to read; Unreal's own MetalRHI is the model for the Metal side).
#include <pthread.h>
#include "rn.h"
#include <stdlib.h>

static uint64_t vtable[256];

// ---- traps ----
#define SEEN 1024
static struct { uint64_t site; int slot; const char *iface; } seen[SEEN];
static int nseen;
static pthread_mutex_t seen_mu = PTHREAD_MUTEX_INITIALIZER;
// Logs a call of a slot with no native yet, once per call site. RT_RN_STRICT=1 stops there with a backtrace.
void rn_trap(CPU *c, const char *iface, int slot, const char *name) {
    static int strict = -1, sites;
    if (strict < 0) { strict = getenv("RT_RN_STRICT") != NULL; sites = getenv("RT_RN_SITES") != NULL; }
    uint64_t ret = rd64(c->rsp), key = sites ? ret : 0;   // RT_RN_SITES=1: once per call site instead of once per slot
    pthread_mutex_lock(&seen_mu);
    int known = 0;
    for (int i = 0; i < nseen && !known; i++) known = seen[i].site == key && seen[i].slot == slot && seen[i].iface == iface;
    if (!known && nseen < SEEN) { seen[nseen].site = key; seen[nseen].slot = slot; seen[nseen].iface = iface; nseen++; }
    pthread_mutex_unlock(&seen_mu);
    if (!known) {
        RN_LOG("not implemented: %s slot %d %s, called from %llx (in F_%llx)\n", iface, slot, name,
               (unsigned long long)ret, (unsigned long long)c->fn);
        if (strict) { rt_backtrace(c); RN_LOG("RT_RN_STRICT: stopping at the first slot that is not implemented\n"); abort(); }
    }
    c->rax = 0;
}

// What a slot with no native does meanwhile: the engine's own Null RHI, which is linked into the exe. Its functions
// build real engine-side objects (an FRHITexture with the right description, a viewport, states: all with the
// engine's layouts and vtables) and do nothing on a GPU, so the engine keeps running, and each slot can be moved to
// Metal on its own. rn_null is an FNullDynamicRHI the Null module's CreateRHI made for us.
uint64_t rn_null;
uint64_t rn_null_slot(int slot) { return rd64(GA_NULL_RHI_VTABLE + 8 * (uint64_t)slot); }      // the Null RHI's own function, a guest address
void rn_null_call(CPU *c, int slot) {
    gfn f = rt_find_func(rd64(GA_NULL_RHI_VTABLE + 8 * (uint64_t)slot));
    f(c);           // a guest function pops its return address; the host-function call that brought us here will too
    c->rsp -= 8;
}
_Atomic uint64_t rn_slot_calls[256];   // calls of each FDynamicRHI slot that has no native yet
static void rhi_trap(CPU *c, int slot, const char *name) { rn_slot_calls[slot]++; rn_trap(c, "FDynamicRHI", slot, name); rn_null_call(c, slot); }
#define X(slot, name, d3d12, d3d11) static void trap_##slot(CPU *c) { rhi_trap(c, slot, #name); }
#include "rhi_slots.h"
#undef X

// Each native runs inside an autorelease pool of its own. The engine's threads have none, and Metal hands some
// objects back autoreleased (a texture view's buffer, for one): without a pool those were never let go, and every
// buffer renamed on a write lock stayed alive for good (9 GB in two and a half minutes of play).
extern void *objc_autoreleasePoolPush(void); extern void objc_autoreleasePoolPop(void *);
static gfn impl[256];
#define X(slot, name, d3d12, d3d11) static void pooled_##slot(CPU *c) { void *p = objc_autoreleasePoolPush(); impl[slot](c); objc_autoreleasePoolPop(p); }
#include "rhi_slots.h"
#undef X
static const gfn pooled[] = {
#define X(slot, name, d3d12, d3d11) [slot] = pooled_##slot,
#include "rhi_slots.h"
#undef X
};
// With an RHI thread the base class's _RenderThread forms of the creation calls stall that thread and then call the
// plain form. Worker threads create shaders that way while the RHI thread waits for worker tasks: neither goes on.
// The D3D RHIs have forms of their own that just create, and so does this one: the plain form is called with the
// same arguments less the command list (the third: the first two are this and the result).
#define DIRECT(X) X(152, 56) X(153, 54) X(154, 55) X(158, 13) X(159, 15) X(160, 16) X(161, 12) X(162, 14) X(163, 18) X(174, 19) X(175, 63) \
    X(176, 47) X(177, 48) X(178, 50) X(179, 52) X(180, 56) X(181, 54) X(182, 55) X(183, 53) X(184, 67) X(185, 68) X(186, 94)
static void direct(CPU *c, int slot, int plain) {
    rn_slot_calls[slot]++;
    uint64_t a[9] = { A0, A1, A3, AN(4), AN(5), AN(6), AN(7), AN(8), AN(9) };
    RET(guest_call(c, rd64(rd64(A0) + 8 * (uint64_t)plain), 9, a));
}
#define X(slot, plain) static void direct_##slot(CPU *c) { direct(c, slot, plain); }
DIRECT(X)
#undef X
// CreateBuffer_RenderThread: the plain form takes the command list too
static void direct_151(CPU *c) {
    rn_slot_calls[151]++;
    uint64_t a[9] = { A0, A1, A2, A3, AN(4), AN(5), AN(6), AN(7), AN(8) };
    RET(guest_call(c, rd64(rd64(A0) + 8 * 41), 9, a));
}
void rn_rhi_set(int slot, gfn fn);
void rn_rhi_thread_build(void) {
    if (!getenv("RT_RN_RHI_THREAD") || !atoi(getenv("RT_RN_RHI_THREAD"))) return;
#define X(slot, plain) rn_rhi_set(slot, direct_##slot);
    DIRECT(X)
#undef X
    rn_rhi_set(151, direct_151);
}
void rn_rhi_set(int slot, gfn fn) { impl[slot] = fn; vtable[slot] = rt_host_fn(pooled[slot], "FDynamicRHI (Metal)"); }

// ---- the slots written so far ----
static void rhi_Init(CPU *c) {            // slot 1: called right after CreateRHI, with GDynamicRHI set
    rn_gpu_init();
    // The Null RHI's Init does the engine-side part every RHI's Init does: the immediate command list's contexts,
    // FRenderResource::InitPreRHIResources, GIsRHIInitialized. It also names its own shader platforms: put ours back.
    uint32_t sp[RN_FL_NUM], max_sp = rd32(GA_MAX_RHI_SHADER_PLATFORM);
    for (int i = 0; i < RN_FL_NUM; i++) sp[i] = rd32(GA_SHADER_PLATFORM_FOR_FEATURE_LEVEL + 4 * i);
    uint64_t a[1] = { rn_null };
    guest_call(c, rd64(GA_NULL_RHI_VTABLE + 8 * 1), 1, a);
    for (int i = 0; i < RN_FL_NUM; i++) wr32(GA_SHADER_PLATFORM_FOR_FEATURE_LEVEL + 4 * i, sp[i]);
    wr32(GA_MAX_RHI_SHADER_PLATFORM, max_sp);
    // textures are streamed (rn_texture.m): the engine makes its streaming manager only if this says so. RT_RN_NO_STREAMING=1: as before
    if (!getenv("RT_RN_NO_STREAMING")) *(uint8_t *)PTR(GA_RHI_SUPPORTS_TEXTURE_STREAMING) = 1;
    RN_LOG("FDynamicRHI::Init: Metal device \"%s\" (%s), working set %llu MB\n", rn_gpu.name, rn_gpu.metal4 ? "Metal 4" : "Metal 3",
           (unsigned long long)(rn_gpu.working_set >> 20));
}
static void rhi_GetName(CPU *c) { static const uint16_t name[] = { 'M', 'e', 't', 'a', 'l', 0 }; RET(G(name)); }   // slot 4
static void rhi_GetInterfaceType(CPU *c) { RET(RN_RHI_INTERFACE_METAL); }                                          // slot 5
static void rhi_GetNonValidationRHI(CPU *c) { RET(A0); }                                                           // slot 6
// slot 2: after the engine has set up its shader maps; the D3D12 RHI precaches root signatures and pipelines here
static void rhi_PostInit(CPU *c) {}
// slot 116: the D3D RHIs leave it empty too (it is for RHIs that defer resource deletion to this point)
static void rhi_FlushResources(CPU *c) {}
static void rhi_GetDefaultContext(CPU *c) { RET(G(&rn_ctx)); }                                                    // slot 146

static void rhi_build(void) {
    static const gfn traps[] = {
#define X(slot, name, d3d12, d3d11) [slot] = trap_##slot,
#include "rhi_slots.h"
#undef X
    };
    static const char *const names[] = {
#define X(slot, name, d3d12, d3d11) [slot] = "FDynamicRHI::" #name " (not implemented)",
#include "rhi_slots.h"
#undef X
    };
    for (int i = 0; i < RHI_SLOT_COUNT; i++) vtable[i] = rt_host_fn(traps[i], names[i]);
    rn_rhi_thread_build();
    rn_rhi_set(1, rhi_Init);
    rn_rhi_set(4, rhi_GetName);
    rn_rhi_set(5, rhi_GetInterfaceType);
    rn_rhi_set(6, rhi_GetNonValidationRHI);
    rn_rhi_set(2, rhi_PostInit);
    rn_rhi_set(116, rhi_FlushResources);
    rn_rhi_set(146, rhi_GetDefaultContext);
    rn_ctx_build();
    rn_viewport_build();
    rn_buffer_build();
    rn_texture_build();
    rn_shader_build();
    rn_state_build();
    rn_pipeline_build();
    rn_uniform_build();
    rn_readback_build();
    rn_cvar_build();
    rn_draw_build();
}

// What FD3D12DynamicRHI's constructor tells the engine about the RHI (D3D12RHI.cpp), minus what is not true of this
// one yet (an RHI thread, parallel translation, timestamp queries, async compute, ray tracing).
static void rhi_globals(void) {
#define W(addr, bytes, value, is_or) if (bytes == 1) wr8(addr, is_or ? rd8(addr) | (value) : (value)); else wr32(addr, value);
#include "pixel_formats.h"
#undef W
    wr8(0x147e07a18ull, (rd8(0x147e07a18ull) & ~2) | 1);   // PF_DepthStencil: Supported, not bIs24BitUnormDepthStencil (it is D32 S8)
    { extern int rn_display_hdr(void); wr8(0x14825f5f5ull, rn_display_hdr() ? 1 : 0); }   // GRHISupportsHDROutput (rn_viewport.m)
    wr8(0x14825f4b8ull, 1);            // GRHISupportsMultithreading
    wr8(0x14825f4e6ull, 1);            // GRHISupportsMultithreadedResources
    wr8(0x14825f4d8ull, 1);            // GSupportsSeparateRenderTargetBlendState
    wr32(0x147e28ee8ull, 16384);       // GMaxTextureDimensions
    wr32(0x147e28f0cull, 16384);       // GMaxCubeTextureDimensions
    wr32(0x147e28e7cull, 2048);        // GMaxTextureArrayLayers
    wr8(0x14825f5f3ull, 1);            // GRHISupportsMSAADepthSampleAccess
    wr32(0x147e28e60ull, 15);          // GMaxTextureMipCount
    wr32(0x147e28ee0ull, 16384);       // GMaxShadowDepthBufferSizeX
    wr32(0x147e28ee4ull, 16384);       // GMaxShadowDepthBufferSizeY
    wr8(0x14825f60full, 1);            // GRHISupportsArrayIndexFromAnyShader
    for (int i = 0; i < 3; i++) wr32(0x14825cd38ull + 4 * i, 0xffff);   // GRHIMaxDispatchThreadGroupsPerDimension
    wr8(0x14825f4ecull, 1);            // GRHISupportsRawViewsForAnyBuffer
    wr8(0x14825f615ull, 1);            // GRHISupportsMapWriteNoOverwrite
    wr8(0x147e28e98ull, 18);           // GRHIHDRDisplayOutputFormat: PF_A2B10G10R10 (HDR10), as the D3D12 RHI sets it (the engine's default is PF_FloatRGBA, scRGB)
    if (getenv("RT_RN_RHI_THREAD") && atoi(getenv("RT_RN_RHI_THREAD"))) {
        wr8(0x14825f5f0ull, 1);        // GRHISupportsRHIThread: the engine runs the context's commands on a thread of their own
        // GSupportsParallelOcclusionQueries: without it the render thread stops the RHI thread (StallRHIThread,
        // a spin) for as long as it fetches the last frame's occlusion queries, a third of its time
        wr8(0x14825f4e2ull, 1);
    }
    wr8(0x14825f610ull, 1);            // GRHISupportsPipelineFileCache: the engine precompiles the game's recorded pipelines at start-up
}

// ---- the D3D12 module's entry points (tools/native.txt) ----
// bool FD3D12DynamicRHIModule::IsSupported() / IsSupported(ERHIFeatureLevel::Type): the original looks for a DXGI
// adapter that can do the feature level. Every Apple Silicon GPU does what the renderer needs.
void rn_rhi_supported(CPU *c) { RET(1); }
// FDynamicRHI *FD3D12DynamicRHIModule::CreateRHI(ERHIFeatureLevel::Type RequestedFeatureLevel)
// The original also tells the engine which shaders it will be given, and that stays as it is: the game ships one
// shader library, D3D SM6 (DXIL), so the Metal RHI presents itself to the engine as that platform and converts the
// shaders it is handed.
void rn_rhi_create(CPU *c) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, rhi_build);
    int level = (int)A1;
    // FNullDynamicRHIModule::CreateRHI: a Null RHI object for the slots not written yet (it sets GMaxRHIShaderPlatform
    // and the texture size limits; the lines below and Init overwrite them)
    if (!rn_null) { rn_null = guest_call(c, GA_NULL_RHI_CREATE, 0, NULL); wr64(rn_null, G(vtable)); }
    wr32(GA_SHADER_PLATFORM_FOR_FEATURE_LEVEL + 4 * RN_FL_ES3_1, RN_SP_PCD3D_ES3_1);
    wr32(GA_SHADER_PLATFORM_FOR_FEATURE_LEVEL + 4 * RN_FL_SM5, RN_SP_PCD3D_SM5);
    wr32(GA_SHADER_PLATFORM_FOR_FEATURE_LEVEL + 4 * RN_FL_SM6, RN_SP_PCD3D_SM6);
    if (level < 0 || level >= RN_FL_NUM) level = RN_FL_SM5;
    wr32(GA_MAX_RHI_FEATURE_LEVEL, (uint32_t)level);
    wr32(GA_MAX_RHI_SHADER_PLATFORM, rd32(GA_SHADER_PLATFORM_FOR_FEATURE_LEVEL + 4 * (uint32_t)level));
    rhi_globals();
    rn_format_caps_init();
    wr8(GA_RHI_DEVICE_IS_INTEGRATED, 0);   // as Unreal's own MetalRHI leaves it on Apple Silicon
    RN_LOG("CreateRHI(feature level %d): the engine's RHI is the native Metal one (shader platform %u; %d slots)\n",
           level, rd32(GA_MAX_RHI_SHADER_PLATFORM), RHI_SLOT_COUNT);
    RET(rn_null);
}
