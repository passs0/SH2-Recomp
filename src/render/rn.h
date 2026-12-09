// SILENT HILL 2's native Metal renderer: Unreal Engine 5.1's RHI implemented on Metal, in place of the engine's
// D3D12 RHI. The engine reaches its renderer through one interface, FDynamicRHI (and the command contexts it hands
// out), so that interface is where the port cuts: the D3D12 module's CreateRHI returns the object in rn_rhi.c, whose
// vtable holds natives. No Direct3D runs.
//
// Natives read the engine's arguments in place: guest memory is identity-mapped and the engine's structs keep their
// Win64 layout, so `PTR(A1)` is the engine's own data.
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include "rt.h"

enum { CTX_SLOT_COUNT_MAX = 128 };
#define RN_LOG(...) rt_log("[rn] " __VA_ARGS__)
#define RN_GBUFFER_ID_SCALE 0.999   // the blend colour's alpha: see the G-buffer's shading model id in rn_pipeline.m

// ---- addresses in SHProto-Win64-Shipping.exe (Steam build 17080069) ----
#define GA_D3D12_MODULE_VTABLE 0x1469151f0ull   // FD3D12DynamicRHIModule: [8] IsSupported(level), [9] IsSupported(), [10] CreateRHI
#define GA_D3D12_RHI_VTABLE    0x146911ea8ull   // FD3D12DynamicRHI (252 slots: FDynamicRHI's 218, then its own)
#define GA_D3D11_RHI_VTABLE    0x146903660ull   // FD3D11DynamicRHI
#define GA_APP_CURRENT_TIME 0x14808dbb0ull           // FApp::CurrentTime (a double)
#define GA_TEXTURE_REFERENCE_VTABLE 0x146a6b068ull   // FRHITextureReference's (its constructor is at 0x1439aa6b0)
#define GA_NULL_RHI_VTABLE     0x146900af8ull   // FNullDynamicRHI (218 slots, then its IRHICommandContext vtable)
#define GA_NULL_RHI_CREATE     0x14321b7e0ull   // FNullDynamicRHIModule::CreateRHI: new FNullDynamicRHI (0x170 bytes)
// engine globals that FD3D12DynamicRHIModule::CreateRHI (0x1432bfcc0) sets, read from its code
#define GA_SHADER_PLATFORM_FOR_FEATURE_LEVEL 0x147e28eb0ull   // EShaderPlatform GShaderPlatformForFeatureLevel[ERHIFeatureLevel::Num] (int32 each)
#define GA_MAX_RHI_FEATURE_LEVEL             0x147e28e68ull   // ERHIFeatureLevel::Type GMaxRHIFeatureLevel (int32)
#define GA_MAX_RHI_SHADER_PLATFORM           0x14825f4b4ull   // EShaderPlatform GMaxRHIShaderPlatform (int32)
#define GA_RHI_DEVICE_IS_INTEGRATED          0x14825f5e5ull   // bool GRHIDeviceIsIntegrated
#define GA_FMEMORY_MALLOC                    0x142bbfdd0ull   // void *FMemory::Malloc(SIZE_T)   (alignment defaulted)
#define GA_FMEMORY_FREE                      0x142c25480ull   // void FMemory::Free(void *)
// Unreal 5.1 enums, as the exe has them (the values CreateRHI writes)
enum { RN_FL_ES3_1 = 1, RN_FL_SM5 = 3, RN_FL_SM6 = 4, RN_FL_NUM = 5 };          // ERHIFeatureLevel
enum { RN_SP_PCD3D_SM5 = 0, RN_SP_PCD3D_ES3_1 = 14, RN_SP_PCD3D_SM6 = 49 };     // EShaderPlatform

// ---- the RHI object (rn_rhi.c) ----
// The engine's GDynamicRHI is the FNullDynamicRHI the Null module makes (rn_null), with its vtable replaced by ours:
// the engine's virtual calls, including those FDynamicRHI's own base functions make, all arrive in rn_rhi.c's table.
enum { RN_RHI_INTERFACE_METAL = 5 };     // ERHIInterfaceType::Metal

// A slot of the interface with no native yet: logs the slot and the engine's call site once (RT_RN_STRICT=1: stops
// there with a backtrace) and returns 0.
extern uint64_t rn_null;                 // the RHI object: an FNullDynamicRHI with our vtable
void rn_null_call(CPU *c, int slot);     // from a slot's native: run the Null RHI's function with the same arguments
void rn_trap(CPU *c, const char *iface, int slot, const char *name);
// installs a native in a slot (rn_rhi.c's table starts as all traps)
void rn_rhi_set(int slot, gfn fn);

// ---- the command context (rn_ctx.c) ----
// IRHICommandContext as the engine sees it (RHIContext.h): the vtable pointer and IRHIComputeContext's two members.
// One context for now, the immediate one: what RHIGetDefaultContext returns.
typedef struct RnCtx {
    uint64_t vtable;
    uint64_t tracker;            // RHIValidation::FTracker *: null, no validation RHI
    uint64_t wrapping_context;   // IRHIComputeContext *: null
} RnCtx;
extern RnCtx rn_ctx;
void rn_ctx_build(void);
void rn_ctx_set(int slot, gfn fn);
void rn_viewport_build(void);   // rn_viewport.m: the window's Metal layer and presents

// ---- engine resources and their Metal objects (rn_res.c) ----
enum { RN_RES_BUFFER = 1, RN_RES_TEXTURE, RN_RES_SHADER, RN_RES_SAMPLER, RN_RES_RASTERIZER, RN_RES_DEPTH_STENCIL, RN_RES_BLEND,
       RN_RES_VERTEX_DECL, RN_RES_PIPELINE, RN_RES_UNIFORM, RN_RES_SRV, RN_RES_SRV_BUFFER, RN_RES_UAV, RN_RES_UAV_BUFFER, RN_RES_STAGING, RN_RES_QUERY };
enum { RN_TEX_LOCKS = 16 };      // (a texture streaming in has every new mip locked at once)
// A shader's resource table (Unreal's FD3D12ShaderResourceTable, from the head of its code): for each uniform buffer
// index set in bits, each map holds, at [index], the offset of that buffer's run of tokens; a token is
// buffer index << 24 | resource index << 8 | register.
typedef struct RnSrt { uint32_t bits; uint32_t *srv, *samp, *uav, *hash, *tex; uint32_t nsrv, nsamp, nuav, nhash, ntex; } RnSrt;   // hash: of each buffer index's layout
typedef struct RnRes {
    struct RnRes *next;
    uint64_t guest;          // the engine's object (FRHIBuffer *, FRHITexture *...)
    uint64_t vtable;         // its own vtable (the object holds a copy with our destructor while it lives)
    int kind;
    void *obj;               // id<MTLBuffer> / id<MTLTexture> / id<MTLLibrary> / state object, retained; may be null
    char name[41];           // shader: its hash, as its files in the cache are named
    void *dxil; uint32_t dxil_size;   // vertex and geometry shaders: their DXIL container, for a geometry pipeline (malloc)
    RnSrt *srt;              // shader: its resource table (malloc, with the maps after it)
    void *fn, *fn_dual;      // shader: its id<MTLFunction>, retained, made when first needed; the dual-source blending variant
    uint64_t size;           // bytes
    void *data;              // buffer: its contents; shader: its RnShader; a state: the engine's initializer (malloc)
    uint32_t width, height, depth, format, dim;   // texture: mip 0, EPixelFormat, ETextureDimension
    struct { void *data; uint32_t level, slice; int read_only; } locks[RN_TEX_LOCKS];
    uint64_t copy_seq;       // texture: the command buffer of the last copy out of it (a later upload has to follow it)
} RnRes;
RnRes *rn_res_attach(uint64_t guest, int kind, void *obj);
RnRes *rn_res_find(uint64_t guest);
void rn_res_release(RnRes *r);            // rn_buffer.m: the engine destroyed the object
void rn_texture_released(RnRes *r);
void rn_buffer_build(void);
void rn_texture_build(void);
void rn_shader_build(void);
void rn_state_build(void);
void rn_pipeline_build(void);
void rn_release_later(void *obj);       // releases a retained Metal object once the GPU has run what may use it
uint64_t rn_cmd_seq(void); int rn_cmd_done(uint64_t seq); int rn_cmd_wait(uint64_t seq);   // rn_draw.m
void rn_cvar_build(void);        // rn_cvar.c: console variables the port sets
void rn_readback_build(void);    // rn_readback.m: staging buffers
void rn_readback_stats(uint64_t s[2]);
void rn_gpu_wait(void);          // rn_draw.m: until the GPU has run everything encoded so far
#ifdef __OBJC__
@protocol MTLBuffer;
void rn_blit_upload(id<MTLTexture> t, unsigned level, unsigned slice, const void *data, uint32_t pitch, uint32_t rows, MTLRegion reg);   // rn_draw.m
void rn_blit_buffer(id<MTLBuffer> from, uint64_t from_offset, id<MTLBuffer> to, uint64_t to_offset, uint64_t n);
#endif
void rn_uniform_build(void);     // rn_uniform.m: uniform buffers and views
void rn_uniform_stats(uint64_t s[4]);
unsigned rn_static_slot(uint32_t layout_hash);   // the static slot of a uniform buffer layout, 255 if it has none (or none was made yet)
void rn_keep_until_frame_end(void *obj);   // rn_draw.m: takes over a retained Metal object that encoded draws may still read
typedef struct RnUB { uint64_t layout; uint32_t nres, static_slot; uint64_t res[]; } RnUB;     // a uniform buffer's resource table: engine objects
typedef struct RnBufferView { uint64_t buffer; uint32_t offset, format; void *typed; } RnBufferView;   // typed: its texture-buffer view, retained
void rn_draw_build(void);        // rn_draw.m: the command context's passes, state and draws
void rn_shader_stats(uint64_t s[4]);      // converted, loaded from the cache, failed, skipped
// What the converter says about a shader (rn_shader.m; also the .refl file of the shader cache): where each D3D
// register the shader uses sits in its top-level argument buffer.
enum { RN_SHADER_RES = 128 };
typedef struct RnShader {
    uint32_t magic, stage;       // IRShaderStage
    char entry[64];              // the Metal function's name
    uint32_t nres, args_size;    // bytes of the argument buffer
    struct { uint8_t type, space; uint16_t slot; uint32_t offset; } res[RN_SHADER_RES];   // type: IRResourceType
    // vertex shaders: the inputs (Unreal's are all ATTRIBUTEn) and the Metal vertex attribute each is fetched from
    uint32_t nvin;
    struct { uint8_t semantic_index, attribute; } vin[32];
    uint32_t tg[3];              // compute shaders: threads per group
} RnShader;
// A pipeline with a geometry shader: the layouts of the vertex and geometry shaders as converted for it
typedef struct RnGeo { RnShader vs, gs; uint32_t vs_output_size, max_input_primitives, gs_instances, stride[17]; } RnGeo;
void *rn_geometry_pipeline(RnRes *vs, RnRes *gs, RnRes *ps, const uint8_t *decl, void *base_descriptor, RnGeo **out, char *why, size_t why_size);
// A pipeline state's side: what a draw needs besides the Metal state object (RnRes.data of an RN_RES_PIPELINE)
typedef struct RnPipeline {
    uint32_t primitive;                       // EPrimitiveType
    uint64_t vs, ps, cs;                      // the engine's shader objects (their RnRes hold the argument buffer layouts)
    uint64_t rasterizer, depth_stencil;       // the engine's state objects
    uint64_t gs;                              // with a geometry shader: a mesh pipeline (rn_geometry.m)
    struct RnGeo *geo;
} RnPipeline;
void rn_query_begin(RnRes *q); void rn_query_end(RnRes *q); uint64_t rn_query_result(RnRes *q);   // rn_draw.m: occlusion queries
void rn_format_caps_init(void);   // rn_texture.m: GPixelFormats[].Capabilities
unsigned rn_metal_format(unsigned engine_format, int srgb);   // rn_texture.m: MTLPixelFormat of an EPixelFormat
void rn_pipeline_stats(uint64_t s[6]);
double rn_pipeline_seconds(void);
extern _Atomic uint64_t rn_slot_calls[256];   // calls of FDynamicRHI slots (those still on the Null RHI, and shader creation)
void rn_buffer_stats(uint64_t *count, uint64_t *size);
void rn_texture_stats(uint64_t *count, uint64_t *size);

// ---- the GPU (rn_device.m) ----
typedef struct RnGpu {
    void *mtl;                // id<MTLDevice>, retained
    char name[256];
    uint64_t working_set;     // recommendedMaxWorkingSetSize: what the engine is told its video memory is
    bool metal4;
} RnGpu;
extern RnGpu rn_gpu;
void rn_gpu_init(void);

void rn_track(void *obj, int cat);     // rn_draw.m: RT_RN_MEMTRACK
void rn_track_report(void);
#define GA_RHI_SUPPORTS_TEXTURE_STREAMING 0x14825f524ull    // bool GRHISupportsTextureStreaming
#define GA_TEXTURE_POOL_SIZE             0x14825f530ull    // int64 GTexturePoolSize (bytes; the engine sets it from r.Streaming.PoolSize)
