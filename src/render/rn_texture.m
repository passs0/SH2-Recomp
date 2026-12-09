// Textures: an MTLTexture for each FRHITexture. The engine-side object is the Null RHI's FNullTexture, which keeps the
// FRHITextureDesc the engine asked for at +0x20.
#import <Metal/Metal.h>
#include <stdlib.h>
#include "rn.h"

// FRHITextureDesc (0x38 bytes) and FRHITextureCreateDesc after it
enum { TD_FLAGS = 0x00, TD_EXTENT = 0x20, TD_DEPTH = 0x28, TD_ARRAY = 0x2a, TD_MIPS = 0x2c, TD_SAMPLES_DIM = 0x2d, TD_FORMAT = 0x2e,
       TCD_NAME = 0x40, TCD_BULK = 0x48, TEX_DESC = 0x20 };
enum { TEXF_RENDER_TARGET = 1 << 0, TEXF_RESOLVE_TARGET = 1 << 1, TEXF_DEPTH_STENCIL = 1 << 2, TEXF_SRGB = 1 << 4, TEXF_UAV = 1 << 17 };
enum { DIM_2D, DIM_2D_ARRAY, DIM_3D, DIM_CUBE, DIM_CUBE_ARRAY };
// FPixelFormatInfo (0x30 bytes): GPixelFormats[EPixelFormat]
#define GA_PIXEL_FORMATS 0x147e077e0ull
enum { PFI_BLOCK_X = 0x0c, PFI_BLOCK_Y = 0x10, PFI_BLOCK_Z = 0x14, PFI_BLOCK_BYTES = 0x18, PFI_PLATFORM = 0x24 };

static _Atomic uint64_t ntextures, bytes;
static MTLPixelFormat metal_format(unsigned fmt, int srgb);
unsigned rn_metal_format(unsigned engine_format, int srgb) { return (unsigned)metal_format(engine_format, srgb); }

// The Metal format of an engine format. The engine's table still says which DXGI format D3D12 uses for it
// (rhi_globals), and that is what is translated: it holds for whatever EPixelFormat values this engine has.
static MTLPixelFormat metal_format(unsigned fmt, int srgb) {
    switch (rd32(GA_PIXEL_FORMATS + 0x30ull * fmt + PFI_PLATFORM)) {
    case 2: return MTLPixelFormatRGBA32Float;       case 3: return MTLPixelFormatRGBA32Uint;
    case 10: return MTLPixelFormatRGBA16Float;      case 11: return MTLPixelFormatRGBA16Unorm;
    case 12: return MTLPixelFormatRGBA16Uint;       case 13: return MTLPixelFormatRGBA16Snorm;
    case 14: return MTLPixelFormatRGBA16Sint;       case 16: return MTLPixelFormatRG32Float;
    case 17: return MTLPixelFormatRG32Uint;         case 19: return MTLPixelFormatDepth32Float_Stencil8;
    case 22: return MTLPixelFormatX32_Stencil8;     case 24: return MTLPixelFormatRGB10A2Unorm;
    case 26: return MTLPixelFormatRG11B10Float;     case 27: return srgb ? MTLPixelFormatRGBA8Unorm_sRGB : MTLPixelFormatRGBA8Unorm;
    case 30: return MTLPixelFormatRGBA8Uint;        case 31: return MTLPixelFormatRGBA8Snorm;
    case 34: return MTLPixelFormatRG16Float;        case 35: return MTLPixelFormatRG16Unorm;
    case 36: return MTLPixelFormatRG16Uint;         case 37: return MTLPixelFormatRG16Snorm;
    case 41: return MTLPixelFormatR32Float;         case 42: return MTLPixelFormatR32Uint;
    case 43: return MTLPixelFormatR32Sint;          case 44: return MTLPixelFormatDepth32Float_Stencil8;   // D24 S8: not on Apple GPUs
    case 49: return MTLPixelFormatRG8Unorm;         case 50: return MTLPixelFormatRG8Uint;
    case 51: return MTLPixelFormatRG8Snorm;         case 53: return MTLPixelFormatDepth16Unorm;            // PF_ShadowDepth
    case 54: return MTLPixelFormatR16Float;         case 56: return MTLPixelFormatR16Unorm;
    case 57: return MTLPixelFormatR16Uint;          case 59: return MTLPixelFormatR16Sint;
    case 61: return MTLPixelFormatR8Unorm;          case 62: return MTLPixelFormatR8Uint;
    case 64: return MTLPixelFormatR8Sint;           case 65: return MTLPixelFormatA8Unorm;
    case 67: return MTLPixelFormatRGB9E5Float;
    case 70: return srgb ? MTLPixelFormatBC1_RGBA_sRGB : MTLPixelFormatBC1_RGBA;
    case 73: return srgb ? MTLPixelFormatBC2_RGBA_sRGB : MTLPixelFormatBC2_RGBA;
    case 76: return srgb ? MTLPixelFormatBC3_RGBA_sRGB : MTLPixelFormatBC3_RGBA;
    case 80: return MTLPixelFormatBC4_RUnorm;       case 83: return MTLPixelFormatBC5_RGUnorm;
    case 85: return MTLPixelFormatB5G6R5Unorm;      case 86: return MTLPixelFormatBGR5A1Unorm;
    case 90: return srgb ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm;
    case 95: return MTLPixelFormatBC6H_RGBUfloat;   case 97: return srgb ? MTLPixelFormatBC7_RGBAUnorm_sRGB : MTLPixelFormatBC7_RGBAUnorm;
    }
    return MTLPixelFormatInvalid;
}

// GPixelFormats[].Capabilities, which FD3D12DynamicRHI fills from the device's format support and the Null RHI
// leaves empty. The engine chooses features by them: Lumen, for one, needs typed UAV loads of PF_R16_UINT.
// What is advertised is what Apple GPUs do with the Metal format (read-write textures: the tier 2 list).
void rn_format_caps_init(void) {
    enum { T1D = 1 << 1, T2D = 1 << 2, T3D = 1 << 3, TCUBE = 1 << 4, RT = 1 << 5, DS = 1 << 6, MIPS = 1 << 7, LOAD = 1 << 8,
           SAMPLE = 1 << 9, GATHER = 1 << 10, TATOM = 1 << 11, BLEND = 1 << 12, TSTORE = 1 << 13, BUF = 1 << 14, VB = 1 << 15,
           IB = 1 << 16, BLOAD = 1 << 17, BSTORE = 1 << 18, BATOM = 1 << 19, UAV = 1 << 20, UAVLOAD = 1 << 21, UAVSTORE = 1 << 22 };
    for (unsigned f = 1; f < 86; f++) {
        uint64_t info = GA_PIXEL_FORMATS + 0x30ull * f;
        MTLPixelFormat m = metal_format(f, 0);
        if (m == MTLPixelFormatInvalid || !(rd8(info + 0x28) & 1)) continue;
        uint32_t caps = T1D | T2D | T3D | TCUBE | MIPS | LOAD;
        int bc = 0, depth = 0, integer = 0, rw = 0, atomic = 0;
        switch (m) {
        case MTLPixelFormatBC1_RGBA: case MTLPixelFormatBC2_RGBA: case MTLPixelFormatBC3_RGBA: case MTLPixelFormatBC4_RUnorm:
        case MTLPixelFormatBC5_RGUnorm: case MTLPixelFormatBC6H_RGBUfloat: case MTLPixelFormatBC7_RGBAUnorm: bc = 1; break;
        case MTLPixelFormatDepth32Float_Stencil8: case MTLPixelFormatX32_Stencil8: case MTLPixelFormatDepth16Unorm: depth = 1; break;
        case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: integer = rw = atomic = 1; break;
        case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA16Uint: case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRGBA8Uint:
        case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint: case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint: integer = rw = 1; break;
        case MTLPixelFormatRG32Uint: case MTLPixelFormatRG16Uint: case MTLPixelFormatRG8Uint: integer = 1; break;
        case MTLPixelFormatR32Float: case MTLPixelFormatRGBA32Float: case MTLPixelFormatRGBA16Float: case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatR16Float: case MTLPixelFormatR8Unorm: rw = 1; break;
        default: break;
        }
        if (bc) caps |= SAMPLE | GATHER;
        else if (depth) caps |= DS | SAMPLE | GATHER;
        else {
            caps |= RT | BUF | VB | BLOAD;
            if (!integer) caps |= SAMPLE | GATHER | BLEND;
            if (m == MTLPixelFormatR16Uint || m == MTLPixelFormatR32Uint) caps |= IB;
            if (m != MTLPixelFormatRGB9E5Float && m != MTLPixelFormatB5G6R5Unorm && m != MTLPixelFormatBGR5A1Unorm)
                caps |= TSTORE | BSTORE | UAV | UAVSTORE;
            if (rw) caps |= UAVLOAD;
            if (atomic) caps |= TATOM | BATOM;
        }
        wr32(info + 0x20, caps);
    }
}

typedef struct { uint32_t w, h, d, bx, by, pitch, rows, bytes; } Mip;   // one mip level of one slice, as the engine lays it out
static Mip mip_of(RnRes *r, unsigned level) {
    uint64_t info = GA_PIXEL_FORMATS + 0x30ull * r->format;
    Mip m;
    m.w = r->width >> level ? r->width >> level : 1; m.h = r->height >> level ? r->height >> level : 1;
    m.d = r->depth >> level ? r->depth >> level : 1;
    m.bx = rd32(info + PFI_BLOCK_X); m.by = rd32(info + PFI_BLOCK_Y);
    if (!m.bx) m.bx = 1;
    if (!m.by) m.by = 1;
    m.pitch = (m.w + m.bx - 1) / m.bx * rd32(info + PFI_BLOCK_BYTES);
    m.rows = (m.h + m.by - 1) / m.by;
    m.bytes = m.pitch * m.rows * m.d;
    return m;
}
static void dump(RnRes *r, const Mip *m, const void *data);
static void upload(RnRes *r, unsigned level, unsigned slice, const void *data, const Mip *m) {
    id<MTLTexture> t = (__bridge id<MTLTexture>)r->obj;
    // a compressed level smaller than a block is still one whole block
    MTLRegion reg = MTLRegionMake3D(0, 0, 0, m->w, m->h, m->d);
    if (t.storageMode != MTLStorageModeShared || (r->copy_seq && !rn_cmd_done(r->copy_seq))) {
        static _Atomic int np, nr; int priv = t.storageMode != MTLStorageModeShared, k = priv ? ++np : ++nr;
        if (k <= 3 || k == 100 || k == 1000) RN_LOG("upload %d after earlier commands (%s): %ux%u format %u level %u\n", k, priv ? "not CPU-visible" : "copies out of it pending", m->w, m->h, r->format, level);
        rn_blit_upload(t, level, slice, data, m->pitch, m->rows, reg); return;
    }
    if (r->copy_seq) { static _Atomic int n; if (++n <= 3 || n == 100 || n == 1000) RN_LOG("upload %d to a texture copied from before, its copies done: %ux%u format %u\n", n, m->w, m->h, r->format); }
    [t replaceRegion:reg mipmapLevel:level slice:slice withBytes:data bytesPerRow:m->bx > 1 ? m->pitch : m->pitch
       bytesPerImage:r->dim == DIM_3D ? m->pitch * m->rows : 0];
}

// What the texture memory is: bytes by class (render targets and UAVs; then sampled textures by their larger side)
static _Atomic uint64_t census[6], census_n[6];
static int tex_class(const RnRes *r) { unsigned m = r->width > r->height ? r->width : r->height; return r->name[0] ? 0 : m >= 4096 ? 1 : m >= 2048 ? 2 : m >= 1024 ? 3 : m >= 512 ? 4 : 5; }
void rn_texture_census(void) {
    static const char *nm[6] = { "targets", ">=4096", ">=2048", ">=1024", ">=512", "smaller" };
    char line[400]; int k = 0;
    for (int i = 0; i < 6; i++) k += snprintf(line + k, sizeof line - k, "%s %llu (%llu MB)%s", nm[i], (unsigned long long)census_n[i], (unsigned long long)(census[i] >> 20), i < 5 ? ", " : "");
    RN_LOG("  textures: %s\n", line);
}
void rn_texture_released(RnRes *r) {
    ntextures--; bytes -= r->size; census[tex_class(r)] -= r->size; census_n[tex_class(r)]--;
    for (int i = 0; i < RN_TEX_LOCKS; i++) { if (r->locks[i].data && getenv("RT_RN_LOG_LOCKS")) RN_LOG("released while locked: level %u at %llx (texture %llx)\n", r->locks[i].level, (unsigned long long)G(r->locks[i].data), (unsigned long long)r->guest); free(r->locks[i].data); r->locks[i].data = NULL; }
}
void rn_texture_stats(uint64_t *count, uint64_t *size) { *count = ntextures; *size = bytes; }

// FTextureRHIRef RHICreateTexture(const FRHITextureCreateDesc &CreateDesc)
static void rhi_CreateTexture(CPU *c) {
    uint64_t self = A0, out = A1, desc = A2;
    uint64_t flags = rd64(desc + TD_FLAGS);
    unsigned w = rd32(desc + TD_EXTENT), h = rd32(desc + TD_EXTENT + 4), depth = rd16(desc + TD_DEPTH), array = rd16(desc + TD_ARRAY),
             mips = rd8(desc + TD_MIPS), samples = rd8(desc + TD_SAMPLES_DIM) & 31, dim = rd8(desc + TD_SAMPLES_DIM) >> 5,
             format = rd8(desc + TD_FORMAT);
    uint64_t bulk = rd64(desc + TCD_BULK);
    MTLPixelFormat pf = metal_format(format, (flags & TEXF_SRGB) != 0);
    id<MTLTexture> t = nil;
    if (pf == MTLPixelFormatInvalid) {
        static _Atomic uint64_t warned[4];
        if (!(warned[format >> 6] & 1ull << (format & 63))) {
            warned[format >> 6] |= 1ull << (format & 63);
            RN_LOG("texture format %u (DXGI %u) has no Metal format yet: such textures stay empty\n", format,
                   rd32(GA_PIXEL_FORMATS + 0x30ull * format + PFI_PLATFORM));
        }
    } else if (w && h) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor new];
        d.textureType = dim == DIM_3D ? MTLTextureType3D : dim == DIM_CUBE ? MTLTextureTypeCube : dim == DIM_CUBE_ARRAY ? MTLTextureTypeCubeArray
                      : samples > 1 ? MTLTextureType2DMultisample : dim == DIM_2D_ARRAY ? MTLTextureType2DArray : MTLTextureType2D;
        d.pixelFormat = pf; d.width = w; d.height = h; d.depth = dim == DIM_3D ? depth : 1;
        d.mipmapLevelCount = mips ? mips : 1; d.sampleCount = samples > 1 ? samples : 1;
        d.arrayLength = dim == DIM_2D_ARRAY || dim == DIM_CUBE_ARRAY ? (array ? array : 1) : 1;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView
                | (flags & (TEXF_RENDER_TARGET | TEXF_RESOLVE_TARGET | TEXF_DEPTH_STENCIL) ? MTLTextureUsageRenderTarget : 0)
                | (flags & TEXF_UAV ? MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget : 0);   // RHIClearUAV clears with a pass
        // InterlockedAdd and the like on a 32-bit integer UAV are Metal's texture atomics, which need the usage declared
        if ((flags & TEXF_UAV) && (pf == MTLPixelFormatR32Uint || pf == MTLPixelFormatR32Sint)) d.usage |= MTLTextureUsageShaderAtomic;
        BOOL depth_format = pf == MTLPixelFormatDepth32Float_Stencil8 || pf == MTLPixelFormatDepth16Unorm || pf == MTLPixelFormatX32_Stencil8;
        d.storageMode = depth_format || samples > 1 ? MTLStorageModePrivate : MTLStorageModeShared;
        t = [(__bridge id<MTLDevice>)rn_gpu.mtl newTextureWithDescriptor:d];
        rn_track((__bridge void *)t, 0);
        if (!t) RN_LOG("Metal refused a texture: %ux%ux%u, %u mips, format %u, dimension %u, flags %llx\n", w, h, depth, mips, format, dim,
                       (unsigned long long)flags);
    }
    RnRes tmp = { .format = format, .width = w, .height = h, .depth = dim == DIM_3D ? depth : 1, .dim = dim };
    // FResourceBulkDataInterface: the first mip's contents (GetResourceBulkData, GetResourceBulkDataSize), read before
    // the Null RHI discards it
    if (bulk && t) {
        uint64_t a[1] = { bulk };
        uint64_t data = guest_call(c, rd64(rd64(bulk) + 8), 1, a);
        uint64_t n = (uint32_t)guest_call(c, rd64(rd64(bulk) + 0x10), 1, a);
        tmp.obj = (__bridge void *)t;
        Mip m = mip_of(&tmp, 0);
        unsigned slices = (dim == DIM_CUBE || dim == DIM_CUBE_ARRAY ? 6 : 1) * (unsigned)t.arrayLength;
        const uint8_t *p = PTR(data);
        // bulk data holds the mips of each slice in turn
        for (unsigned s = 0; data && s < slices; s++)
            for (unsigned l = 0; l < t.mipmapLevelCount; l++) {
                Mip lm = mip_of(&tmp, l);
                if ((uint64_t)(p - (const uint8_t *)PTR(data)) + lm.bytes > n) { s = slices; break; }
                upload(&tmp, l, s, p, &lm); if (!l) dump(&tmp, &lm, p);
                p += lm.bytes;
            }
        (void)m;
        c->rcx = self; c->rdx = out; c->r8 = desc;
    }
    rn_null_call(c, 63);
    if (t) {
        RnRes *r = rn_res_attach(rd64(out), RN_RES_TEXTURE, (void *)CFBridgingRetain(t));
        r->format = format; r->width = w; r->height = h; r->depth = tmp.depth; r->dim = dim;
        for (unsigned l = 0; l < t.mipmapLevelCount; l++) r->size += mip_of(r, l).bytes;
        r->size *= (dim == DIM_CUBE || dim == DIM_CUBE_ARRAY ? 6 : 1) * t.arrayLength * t.sampleCount;
        r->name[0] = (flags & (TEXF_RENDER_TARGET | TEXF_RESOLVE_TARGET | TEXF_DEPTH_STENCIL | TEXF_UAV)) != 0;   // (a texture has no name: its class for the census)
        ntextures++; bytes += r->size; census[tex_class(r)] += r->size; census_n[tex_class(r)]++;
    }
}

// ---- texture streaming ----
// With GRHISupportsTextureStreaming the engine keeps of each texture only the mips its place on screen calls for
// (within r.Streaming.PoolSize), and changes that as the camera moves: it asks for the same texture with another
// number of mips (RHIAsyncReallocateTexture2D), which is a new texture given the mips the two share; when it has
// more, the engine then locks the new ones and reads them from disk. Nothing here is asynchronous: the copy is a
// blit in command order, and the request is complete when this returns. (RHIAsyncCreateTexture2D is not offered:
// GRHISupportsAsyncTextureCreation stays false.)
void rn_blit_mips(void *from, unsigned from_level, void *to, unsigned to_level, unsigned n);
uint64_t rn_cmd_seq(void);
static _Atomic uint64_t nstream_in, nstream_out;
// FTexture2DRHIRef RHIAsyncReallocateTexture2D(FRHITexture2D *, int32 NewMipCount, int32 NewSizeX, int32 NewSizeY, FThreadSafeCounter *RequestStatus)
static void rhi_AsyncReallocateTexture2D(CPU *c) {
    uint64_t out = A1, tex = A2, status = AN(6);
    unsigned mips = (unsigned)A3, w = (unsigned)AN(4), h = (unsigned)AN(5);
    RnRes *old = rn_res_find(tex);
    uint8_t desc[0x50] = { 0 };     // FRHITextureCreateDesc: the texture's own description, with the new size
    static const uint16_t name[] = { 'S', 't', 'r', 'e', 'a', 'm', 'e', 'd', 0 };
    memcpy(desc, PTR(tex + TEX_DESC), 0x38);
    uint32_t extent[2] = { w, h }; memcpy(desc + TD_EXTENT, extent, 8); desc[TD_MIPS] = (uint8_t)mips;
    uint64_t np = G(name); memcpy(desc + TCD_NAME, &np, 8);
    uint64_t ref = 0, a[3] = { rn_null, G(&ref), G(desc) };
    guest_call(c, rd64(rd64(rn_null) + 8 * 63), 3, a);      // RHICreateTexture: ref holds one reference
    RnRes *nr = ref ? rn_res_find(ref) : NULL;
    if (old && nr && old->obj && nr->obj) {
        unsigned om = (unsigned)((__bridge id<MTLTexture>)old->obj).mipmapLevelCount, nm = (unsigned)((__bridge id<MTLTexture>)nr->obj).mipmapLevelCount;
        unsigned shared = om < nm ? om : nm;
        rn_blit_mips(old->obj, om - shared, nr->obj, nm - shared, shared);
        old->copy_seq = rn_cmd_seq();
        if (nm > om) nstream_in++; else nstream_out++;
        static _Atomic int logged; if (logged++ < 6) RN_LOG("texture streaming: %ux%u with %u mips becomes %ux%u with %u (format %u)\n", old->width, old->height, om, w, h, nm, old->format);
    } else { static _Atomic int n; if (n++ < 8) RN_LOG("texture streaming: a reallocation of a texture not on Metal (%llx: %s)\n", (unsigned long long)tex, old ? "no new texture" : "unknown"); }
    if (status) __atomic_fetch_sub((int32_t *)PTR(status), 1, __ATOMIC_SEQ_CST);
    wr64(out, ref);
    RET(out);
}
// ETextureReallocationStatus RHIFinalizeAsyncReallocateTexture2D / RHICancelAsyncReallocateTexture2D(FRHITexture2D *, bool bBlockUntilCompleted)
// FRHICalcTextureSizeResult RHICalcTexturePlatformSize(const FRHITextureDesc &, uint32 FirstMipIndex): { uint64 Size; uint32 Align; },
// the bytes of the texture's mips from FirstMipIndex on. The engine sizes memory by it: the stream-in of a volume
// texture allocates each new mip with the size returned here and has the disk read write into it, so an answer of 0
// (the null RHI's) is a read of the whole mip into an empty allocation.
static void rhi_CalcTexturePlatformSize(CPU *c) {
    uint64_t out = A1, desc = A2; unsigned first = (unsigned)A3;
    unsigned w = rd32(desc + TD_EXTENT), h = rd32(desc + TD_EXTENT + 4), depth = rd16(desc + TD_DEPTH), array = rd16(desc + TD_ARRAY),
             mips = rd8(desc + TD_MIPS), samples = rd8(desc + TD_SAMPLES_DIM) & 31, dim = rd8(desc + TD_SAMPLES_DIM) >> 5,
             format = rd8(desc + TD_FORMAT);
    uint64_t info = GA_PIXEL_FORMATS + 0x30ull * format, bytes = 0;
    uint32_t bx = rd32(info + PFI_BLOCK_X), by = rd32(info + PFI_BLOCK_Y), bb = rd32(info + PFI_BLOCK_BYTES);
    if (!bx) bx = 1;
    if (!by) by = 1;
    for (unsigned l = first; l < (mips ? mips : 1); l++) {
        uint64_t mw = w >> l ? w >> l : 1, mh = h >> l ? h >> l : 1, md = dim == DIM_3D ? (depth >> l ? depth >> l : 1) : 1;
        bytes += (mw + bx - 1) / bx * ((mh + by - 1) / by) * bb * md;
    }
    if (dim == DIM_2D_ARRAY || dim == DIM_CUBE_ARRAY) bytes *= array ? array : 1;
    if (dim == DIM_CUBE || dim == DIM_CUBE_ARRAY) bytes *= 6;
    if (samples > 1) bytes *= samples;
    wr64(out, bytes); wr32(out + 8, 0x10000);
    RET(out);
}
static void rhi_ReallocateDone(CPU *c) { RET(0); }      // TexRealloc_Succeeded
// void RHIGetTextureMemoryStats(FTextureMemoryStats &OutStats): what the streamer budgets with
static void rhi_GetTextureMemoryStats(CPU *c) {
    uint64_t o = A1;
    int64_t used = (int64_t)(bytes - census[0]);            // (render targets are not the streamer's)
    wr64(o + 0x00, rn_gpu.working_set); wr64(o + 0x08, 0); wr64(o + 0x10, 0); wr64(o + 0x18, rn_gpu.working_set);
    wr64(o + 0x20, (uint64_t)used); wr64(o + 0x28, (uint64_t)used);
    wr64(o + 0x30, rd64(GA_TEXTURE_POOL_SIZE)); wr32(o + 0x38, 0);
}
void rn_texture_streaming_stats(uint64_t s[3]) { s[0] = nstream_in; s[1] = nstream_out; s[2] = rd64(GA_TEXTURE_POOL_SIZE); }

// A lock gives the engine memory for one mip of one slice; the unlock copies it into the texture.
static uint64_t lock(RnRes *r, unsigned level, unsigned slice, int mode, uint64_t stride_out) {
    Mip m = mip_of(r, level);
    { static _Atomic int n; if (mode && r->copy_seq && (++n <= 12 || n == 200 || n == 2000)) RN_LOG("write lock %d of a texture copied from before: %ux%u format %u level %u, pitch %u, its copies %s\n", n, r->width, r->height, r->format, level, m.pitch, rn_cmd_done(r->copy_seq) ? "done" : "pending"); }
    if (stride_out) wr32(stride_out, m.pitch);
    for (int i = 0; i < RN_TEX_LOCKS; i++)
        if (!r->locks[i].data) {
            r->locks[i].level = level; r->locks[i].slice = slice; r->locks[i].read_only = mode == 0;   // RLM_ReadOnly
            r->locks[i].data = calloc(1, m.bytes ? m.bytes : 1);
            if (getenv("RT_RN_LOG_LOCKS") && r->width >= 256) RN_LOG("lock: %ux%u format %u level %u mode %d: %u bytes at %llx..%llx (texture %llx)\n", r->width, r->height, r->format, level, mode, m.bytes, (unsigned long long)G(r->locks[i].data), (unsigned long long)(G(r->locks[i].data) + m.bytes), (unsigned long long)r->guest);
            id<MTLTexture> t = (__bridge id<MTLTexture>)r->obj;
            if (mode == 0 && t.storageMode == MTLStorageModeShared && m.bx == 1)
                [t getBytes:r->locks[i].data bytesPerRow:m.pitch bytesPerImage:m.pitch * m.rows fromRegion:MTLRegionMake3D(0, 0, 0, m.w, m.h, m.d)
                  mipmapLevel:level slice:slice];
            return G(r->locks[i].data);
        }
    RN_LOG("too many locks of one texture\n"); abort();
}
// RT_RN_DUMP_TEX=folder: the first 40 uploads of a whole 32-bit mip 0 at least 256 texels wide are also written
// there as TGA files, to look at what the engine put in its textures.
static void dump(RnRes *r, const Mip *m, const void *data) {
    static const char *dir; static _Atomic int n, init;
    if (!init) { dir = getenv("RT_RN_DUMP_TEX"); init = 1; }
    id<MTLTexture> t = (__bridge id<MTLTexture>)r->obj;
    MTLPixelFormat f = t.pixelFormat;
    int bgra = f == MTLPixelFormatBGRA8Unorm || f == MTLPixelFormatBGRA8Unorm_sRGB, rgba = f == MTLPixelFormatRGBA8Unorm || f == MTLPixelFormatRGBA8Unorm_sRGB;
    if (!dir || m->w < 256 || !(bgra || rgba) || n >= 40) return;
    char path[1200]; snprintf(path, sizeof path, "%s/tex%02d_%ux%u.tga", dir, n++, m->w, m->h);
    FILE *fp = fopen(path, "wb");
    if (!fp) return;
    uint8_t hd[18] = { 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, m->w & 255, m->w >> 8, m->h & 255, m->h >> 8, 32, 0x28 };
    fwrite(hd, 1, 18, fp);
    for (uint32_t y = 0; y < m->h; y++) {
        const uint8_t *row = (const uint8_t *)data + (size_t)y * m->pitch;
        if (bgra) fwrite(row, 4, m->w, fp);
        else for (uint32_t x = 0; x < m->w; x++) { uint8_t px[4] = { row[4 * x + 2], row[4 * x + 1], row[4 * x], row[4 * x + 3] }; fwrite(px, 1, 4, fp); }
    }
    fclose(fp);
}
static void unlock(RnRes *r, unsigned level, unsigned slice) {
    for (int i = 0; i < RN_TEX_LOCKS; i++)
        if (r->locks[i].data && r->locks[i].level == level && r->locks[i].slice == slice) {
            Mip m = mip_of(r, level);
            id<MTLTexture> t = (__bridge id<MTLTexture>)r->obj;
            if (!r->locks[i].read_only) { upload(r, level, slice, r->locks[i].data, &m); if (!level) dump(r, &m, r->locks[i].data); }
            if (getenv("RT_RN_LOG_LOCKS") && r->width >= 256) RN_LOG("unlock: level %u at %llx (texture %llx)\n", level, (unsigned long long)G(r->locks[i].data), (unsigned long long)r->guest);
            free(r->locks[i].data); r->locks[i].data = NULL;
            return;
        }
}
// A lock of a texture that is not on Metal goes to the null RHI, which hands out one shared buffer: say so, since
// anything that fills that buffer later (the streamer's disk reads) is writing where it should not.
static void not_ours(CPU *c, int slot) {
    uint64_t tex = A1;
    static _Atomic int n; if (n++ < 40) RN_LOG("lock (slot %d) of a texture not on Metal: %llx, vtable %llx, mip %llu, called from %llx\n", slot, (unsigned long long)tex, (unsigned long long)(tex ? rd64(tex) : 0), (unsigned long long)A2, (unsigned long long)rd64(c->rsp));
    rn_null_call(c, slot);
}
// void *RHILockTexture2D(FRHITexture2D *, uint32 MipIndex, EResourceLockMode, uint32 &DestStride, bool bLockWithinMiptail)
static void rhi_LockTexture2D(CPU *c) {
    RnRes *r = rn_res_find(A1);
    if (!r) { not_ours(c, 74); return; }
    RET(lock(r, (unsigned)A2, 0, (int)A3, AN(4)));
}
static void rhi_UnlockTexture2D(CPU *c) { RnRes *r = rn_res_find(A1); if (r) unlock(r, (unsigned)A2, 0); }
// void RHIMapStagingSurface(FRHITexture *, FRHIGPUFence *, void *&OutData, int32 &OutWidth, int32 &OutHeight, uint32 GPUIndex):
// how FRHIGPUTextureReadback reads a texture (the exposure the eye adaptation settled on: the engine scales the
// scene's colours by it, and without it they leave the range of a 16-bit float). The engine maps once its fence
// has passed, so the copy into the texture has run.
static void map_surface(uint64_t tex, uint64_t out_data, uint64_t out_w, uint64_t out_h) {
    RnRes *r = rn_res_find(tex);
    if (!r || r->kind != RN_RES_TEXTURE || !r->obj) { wr64(out_data, 0); wr32(out_w, 0); wr32(out_h, 0); return; }
    uint64_t p = lock(r, 0, 0, 0, 0);
    wr64(out_data, p); wr32(out_w, r->width); wr32(out_h, r->height);
    static int k; if (getenv("RT_RN_DEBUG_READBACK") && k++ % 200 == 0) { float *f = PTR(p); RN_LOG("staging surface %ux%u format %u: %g %g %g %g\n", r->width, r->height, r->format, f[0], f[1], f[2], f[3]); }
}
static void rhi_MapStagingSurface(CPU *c) { map_surface(A1, A3, AN(4), AN(5)); }
static void rhi_UnmapStagingSurface(CPU *c) { RnRes *r = rn_res_find(A1); if (r) unlock(r, 0, 0); }
// (FRHICommandListImmediate &, FRHITexture *, uint32 GPUIndex, FRHIGPUFence *, void *&OutData, int32 &OutWidth, int32 &OutHeight)
static void rhi_MapStagingSurface_RenderThread(CPU *c) { map_surface(A2, AN(5), AN(6), AN(7)); }
static void rhi_UnmapStagingSurface_RenderThread(CPU *c) { RnRes *r = rn_res_find(A2); if (r) unlock(r, 0, 0); }
// void *RHILockTexture2DArray(FRHITexture2DArray *, uint32 TextureIndex, uint32 MipIndex, EResourceLockMode, uint32 &DestStride, bool)
static void rhi_LockTexture2DArray(CPU *c) {
    RnRes *r = rn_res_find(A1);
    if (!r) { not_ours(c, 76); return; }
    RET(lock(r, (unsigned)A3, (unsigned)A2, (int)AN(4), AN(5)));
}
static void rhi_UnlockTexture2DArray(CPU *c) { RnRes *r = rn_res_find(A1); if (r) unlock(r, (unsigned)A3, (unsigned)A2); }
// void *RHILockTextureCubeFace(FRHITextureCube *, uint32 FaceIndex, uint32 ArrayIndex, uint32 MipIndex, EResourceLockMode, uint32 &DestStride, bool)
static void rhi_LockTextureCubeFace(CPU *c) {
    RnRes *r = rn_res_find(A1);
    if (!r) { not_ours(c, 81); return; }
    RET(lock(r, (unsigned)AN(4), (unsigned)A3 * 6 + (unsigned)A2, (int)AN(5), AN(6)));
}
static void rhi_UnlockTextureCubeFace(CPU *c) { RnRes *r = rn_res_find(A1); if (r) unlock(r, (unsigned)AN(4), (unsigned)A3 * 6 + (unsigned)A2); }

// void RHIUpdateTexture2D(FRHITexture2D *, uint32 MipIndex, const FUpdateTextureRegion2D &, uint32 SourcePitch, const uint8 *SourceData)
// FUpdateTextureRegion2D: DestX, DestY, SrcX, SrcY, Width, Height. SourceData points at the region's first texel.
static void rhi_UpdateTexture2D(CPU *c) {
    RnRes *r = rn_res_find(A1);
    if (!r) return;
    id<MTLTexture> t = (__bridge id<MTLTexture>)r->obj;
    uint64_t reg = A3;
    if (rd32(reg + 16) >= 64) { extern void rn_splash_ready(void); rn_splash_ready(); }
    { static _Atomic int n; if (rd32(reg + 16) >= 64 && (++n <= 12 || n == 200 || n == 2000)) RN_LOG("UpdateTexture2D %d: %ux%u format %u level %u, region %u,%u %ux%u from %u,%u, pitch %u\n", n, r->width, r->height, r->format, (unsigned)A2, rd32(reg), rd32(reg + 4), rd32(reg + 16), rd32(reg + 20), rd32(reg + 8), rd32(reg + 12), (uint32_t)AN(4)); }
    if (t.storageMode != MTLStorageModeShared || (r->copy_seq && !rn_cmd_done(r->copy_seq))) {
        Mip m = mip_of(r, 0); uint32_t h = rd32(reg + 20);
        rn_blit_upload(t, (unsigned)A2, 0, PTR(AN(5)), (uint32_t)AN(4), (h + m.by - 1) / m.by, MTLRegionMake2D(rd32(reg), rd32(reg + 4), rd32(reg + 16), h));
        return;
    }
    [t replaceRegion:MTLRegionMake2D(rd32(reg), rd32(reg + 4), rd32(reg + 16), rd32(reg + 20)) mipmapLevel:(unsigned)A2 slice:0
           withBytes:PTR(AN(5)) bytesPerRow:(uint32_t)AN(4) bytesPerImage:0];
}
// void RHIUpdateTexture3D(FRHITexture3D *, uint32 MipIndex, const FUpdateTextureRegion3D &, uint32 SourceRowPitch,
//                         uint32 SourceDepthPitch, const uint8 *SourceData)
// FUpdateTextureRegion3D: DestX, DestY, DestZ, SrcX, SrcY, SrcZ, Width, Height, Depth
static void rhi_UpdateTexture3D(CPU *c) {
    RnRes *r = rn_res_find(A1);
    if (!r) return;
    id<MTLTexture> t = (__bridge id<MTLTexture>)r->obj;
    if (t.storageMode != MTLStorageModeShared) return;
    uint64_t reg = A3;
    [t replaceRegion:MTLRegionMake3D(rd32(reg), rd32(reg + 4), rd32(reg + 8), rd32(reg + 24), rd32(reg + 28), rd32(reg + 32))
         mipmapLevel:(unsigned)A2 slice:0 withBytes:PTR(AN(6)) bytesPerRow:(uint32_t)AN(4) bytesPerImage:(uint32_t)AN(5)];
}

void rn_texture_build(void) {
    rn_rhi_set(63, rhi_CreateTexture);
    rn_rhi_set(59, rhi_CalcTexturePlatformSize);
    rn_rhi_set(61, rhi_GetTextureMemoryStats);
    rn_rhi_set(71, rhi_AsyncReallocateTexture2D); rn_rhi_set(72, rhi_ReallocateDone); rn_rhi_set(73, rhi_ReallocateDone);
    rn_rhi_set(88, rhi_MapStagingSurface); rn_rhi_set(89, rhi_UnmapStagingSurface);
    rn_rhi_set(193, rhi_MapStagingSurface_RenderThread); rn_rhi_set(194, rhi_UnmapStagingSurface_RenderThread);
    rn_rhi_set(74, rhi_LockTexture2D);
    rn_rhi_set(75, rhi_UnlockTexture2D);
    rn_rhi_set(76, rhi_LockTexture2DArray);
    rn_rhi_set(77, rhi_UnlockTexture2DArray);
    rn_rhi_set(78, rhi_UpdateTexture2D);
    rn_rhi_set(80, rhi_UpdateTexture3D);
    rn_rhi_set(81, rhi_LockTextureCubeFace);
    rn_rhi_set(82, rhi_UnlockTextureCubeFace);
}

