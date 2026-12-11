// Shaders. The engine hands the RHI each shader as Unreal's D3D shader code: a serialized shader resource table, the
// DXIL container (found by its "DXBC" magic), and optional data. The game has DXIL only, so each shader is converted
// to a Metal library with Apple's Metal Shader Converter (libmetalirconverter) the first time it is created, and the
// result is kept on disk under the shader's hash: ~/Library/Caches/<data_name>/shaders/<hash>.metallib and .refl.
// The engine-side object is still the Null RHI's; the Metal library and where each of the shader's D3D registers
// sits in its argument buffer are attached to it.
#import <Metal/Metal.h>
#include <dirent.h>
#include <removefile.h>
#include <pthread.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include <metal_irconverter/metal_irconverter.h>
#include "rn.h"
#include "game.h"

#define REFL_MAGIC 0x334c4652u   // "RFL3"
#define RN_IR_NAN_SAFE        (1u << 9)      // IRCompatibilityFlagDisableNanInfOptimization
#define RN_IR_SAMPLE_NAN_ZERO (1u << 5)      // IRCompatibilityFlagSampleNanToZero
#define RN_IR_FLAGS_DEFAULT   (RN_IR_NAN_SAFE | RN_IR_SAMPLE_NAN_ZERO)
unsigned rn_ir_flags(void);
#define ir_flags rn_ir_flags
const char *rn_cache_tag(void);
static char cache_dir[1024];
static _Atomic uint64_t nconverted, ncached, nfailed, nskipped;
static _Atomic uint64_t nwave_fixed;      // converted after their WaveSize attribute was taken off (rn_dxil_fix.mm)
static pthread_key_t compiler_key;
static pthread_once_t once = PTHREAD_ONCE_INIT;
static void compiler_free(void *p) { IRCompilerDestroy(p); }
static void init(void) {
    const char *home = getenv("HOME") ? getenv("HOME") : "/tmp";
    char p[1024];
    snprintf(p, sizeof p, "%s/Library/Caches/%s", home, rt_game.data_name); mkdir(p, 0755);
    // converted libraries (and the pipelines built from them) are only as good as the flags and the shader fixes they
    // were made with: each version has caches of its own, and the caches of every other version are removed
    char want_s[64], want_p[64]; snprintf(want_s, sizeof want_s, "shaders-%s", rn_cache_tag()); snprintf(want_p, sizeof want_p, "pipelines-%s", rn_cache_tag());
    DIR *d = opendir(p);
    if (d) { struct dirent *e; while ((e = readdir(d))) {
        int stale = (!strncmp(e->d_name, "shaders", 7) && strcmp(e->d_name, want_s)) || (!strncmp(e->d_name, "pipelines", 9) && strcmp(e->d_name, want_p));
        if (stale) { char q[1200]; snprintf(q, sizeof q, "%s/%s", p, e->d_name); removefile(q, NULL, REMOVEFILE_RECURSIVE); RN_LOG("removed the cache of an older version: %s\n", e->d_name); } }
        closedir(d); }
    snprintf(cache_dir, sizeof cache_dir, "%s/%s", p, want_s);
    mkdir(cache_dir, 0755);
    pthread_key_create(&compiler_key, compiler_free);
}
// Metal Shader Converter's compatibility flags. The default has the converter (and Metal's compiler) assume that no
// NaN or infinity ever occurs; D3D shaders do not: a sharpening filter dividing by the contrast of a pixel next to pure
// black (0/0) gave bright outlines on every dark edge. IRCompatibilityFlagDisableNanInfOptimization (1 << 9) keeps the
// semantics. RT_RN_IR_FLAGS=<n> sets others (0: the converter's defaults).
// SHADER_FIX: bumped with each change to what the converted shaders contain (rn_dxil_fix.mm's guards: 3 = auto-declare FMax, log/sqrt/rsqrt f32/f16 + CS + SampleNanToZero)
#define RN_SHADER_FIX 3
const char *rn_cache_tag(void) {
    static char tag[32];
    if (!tag[0]) { if (rn_ir_flags()) snprintf(tag, sizeof tag, "f%xg%d", rn_ir_flags(), RN_SHADER_FIX); else snprintf(tag, sizeof tag, "plain"); }
    return tag;
}
unsigned rn_ir_flags(void) {
    static unsigned f; static int init;
    if (!init) { init = 1; const char *e = getenv("RT_RN_IR_FLAGS"); f = e ? (unsigned)strtoul(e, NULL, 0) : RN_IR_FLAGS_DEFAULT; }
    return f;
}
static IRCompiler *compiler(void) {   // one per thread: the engine creates shaders from several
    IRCompiler *comp = pthread_getspecific(compiler_key);
    if (!comp) {
        comp = IRCompilerCreate();
        IRCompilerSetMinimumGPUFamily(comp, IRGPUFamilyMetal3);
        if (ir_flags()) IRCompilerSetCompatibilityFlags(comp, (IRCompatibilityFlags)ir_flags());
        pthread_setspecific(compiler_key, comp);
    }
    return comp;
}
static void *read_file(const char *path, size_t *n) {
    FILE *fp = fopen(path, "rb"); if (!fp) return NULL;
    fseek(fp, 0, SEEK_END); *n = (size_t)ftell(fp); rewind(fp);
    void *b = malloc(*n ? *n : 1);
    if (fread(b, 1, *n, fp) != *n) { free(b); b = NULL; }
    fclose(fp);
    return b;
}
static void write_file(const char *path, const void *b, size_t n) {   // whole or not at all
    char tmp[1100]; snprintf(tmp, sizeof tmp, "%s.%d.%p.tmp", path, getpid(), (void *)pthread_self());
    FILE *fp = fopen(tmp, "wb"); if (!fp) return;
    int good = fwrite(b, 1, n, fp) == n;
    fclose(fp);
    if (good) rename(tmp, path); else unlink(tmp);
}

// DXIL -> Metal library and reflection. Returns the library's bytes (malloc), or NULL.
// A pixel shader is converted so that its second output can be a blend source (dual-source blending): which it is
// is a function constant, given when a pipeline takes the function (rn_pipeline.m). The converter's default is "never".
extern void *rn_dxil_nan_guard(const void *dxil, size_t size, size_t *out_size);
static void *convert(const uint8_t *dxil, size_t size, const char *name, RnShader *sh, size_t *lib_size, int pixel, int guard) {
    // pixel shaders (log/sqrt/rsqrt + storeOutput) and compute shaders (log/sqrt/rsqrt) are guarded against NaN
    // (see rn_dxil_fix.mm); the unguarded code if nothing needed guarding or if DXC is unavailable
    size_t gsize = 0; void *guarded = guard && (rn_ir_flags() & RN_IR_NAN_SAFE) ? rn_dxil_nan_guard(dxil, size, &gsize) : NULL;
    IRObject *in = guarded ? IRObjectCreateFromDXIL(guarded, gsize, IRBytecodeOwnershipNone) : IRObjectCreateFromDXIL(dxil, size, IRBytecodeOwnershipNone);
    IRError *err = NULL;
    if (pixel) IRCompilerSetDualSourceBlendingConfiguration(compiler(), IRDualSourceBlendingConfigurationDecideAtRuntime);   // (reset by each compilation)
    IRObject *out = IRCompilerAllocCompileAndLink(compiler(), NULL, in, &err);
    void *bytes = NULL;
    if (!out) {
        static _Atomic int logged[32];
        unsigned code = err ? IRErrorGetCode(err) : 0;
        if (code < 32 && !logged[code]++)
            RN_LOG("shader %s does not convert: Metal Shader Converter error %u%s (logged once per error)\n", name, code,
                   code == IRErrorCodeUnsupportedWaveSize ? " (it needs a wave size other than 32)" : "");
        if (err) IRErrorDestroy(err);
    } else {
        IRShaderStage stage = IRObjectGetMetalIRShaderStage(out);
        IRMetalLibBinary *lib = IRMetalLibBinaryCreate();
        IRShaderReflection *refl = IRShaderReflectionCreate();
        if (IRObjectGetMetalLibBinary(out, stage, lib) && IRObjectGetReflection(out, stage, refl)) {
            *lib_size = IRMetalLibGetBytecodeSize(lib);
            bytes = malloc(*lib_size);
            IRMetalLibGetBytecode(lib, bytes);
            size_t n = IRShaderReflectionGetResourceCount(refl);
            IRResourceLocation *loc = calloc(n ? n : 1, sizeof *loc);
            IRShaderReflectionGetResourceLocations(refl, loc);
            memset(sh, 0, sizeof *sh);
            sh->magic = REFL_MAGIC; sh->stage = (uint32_t)stage;
            snprintf(sh->entry, sizeof sh->entry, "%s", IRShaderReflectionGetEntryPointFunctionName(refl));
            for (size_t i = 0; i < n && sh->nres < RN_SHADER_RES; i++) {
                sh->res[sh->nres].type = (uint8_t)loc[i].resourceType; sh->res[sh->nres].space = (uint8_t)loc[i].space;
                sh->res[sh->nres].slot = (uint16_t)loc[i].slot; sh->res[sh->nres].offset = loc[i].topLevelOffset; sh->nres++;
                if (loc[i].topLevelOffset + loc[i].sizeBytes > sh->args_size) sh->args_size = (uint32_t)(loc[i].topLevelOffset + loc[i].sizeBytes);
            }
            if (n > RN_SHADER_RES) RN_LOG("shader %s has %zu resources: only %d kept\n", name, n, RN_SHADER_RES);
            free(loc);
            IRVersionedVSInfo vs;
            if (stage == IRShaderStageVertex && IRShaderReflectionCopyVertexInfo(refl, IRReflectionVersion_1_0, &vs)) {
                for (size_t i = 0; i < vs.info_1_0.num_vertex_inputs && sh->nvin < 32; i++) {
                    const char *nm = vs.info_1_0.vertex_inputs[i].name; size_t l = strlen(nm), d = l;
                    while (d && nm[d - 1] >= '0' && nm[d - 1] <= '9') d--;
                    if (strncasecmp(nm, "ATTRIBUTE", 9)) RN_LOG("shader %s has a vertex input that is not an ATTRIBUTE: %s\n", name, nm);
                    sh->vin[sh->nvin].semantic_index = (uint8_t)atoi(nm + d); sh->vin[sh->nvin].attribute = vs.info_1_0.vertex_inputs[i].attributeIndex;
                    sh->nvin++;
                }
                IRShaderReflectionReleaseVertexInfo(&vs);
            }
            IRVersionedCSInfo cs;
            if (stage == IRShaderStageCompute && IRShaderReflectionCopyComputeInfo(refl, IRReflectionVersion_1_0, &cs)) {
                memcpy(sh->tg, cs.info_1_0.tg_size, sizeof sh->tg);
                IRShaderReflectionReleaseComputeInfo(&cs);
            }
        }
        IRShaderReflectionDestroy(refl);
        IRMetalLibBinaryDestroy(lib);
        IRObjectDestroy(out);
    }
    IRObjectDestroy(in); free(guarded);
    return bytes;
}

// FxxxShaderRHIRef RHICreatexxxShader(TArrayView<const uint8> Code, const FSHAHash &Hash)
static void create(CPU *c, int slot, const char *stage) {
    pthread_once(&once, init);
    uint64_t out = A1, view = A2, hash = A3;
    const uint8_t *code = PTR(rd64(view)); uint32_t n = rd32(view + 8);
    char name[48]; for (int i = 0; i < 20; i++) snprintf(name + 2 * i, 3, "%02x", rd8(hash + i));
    static const char *dump; static int dump_init;
    if (!dump_init) { dump = getenv("RT_RN_DUMP_SHADERS"); dump_init = 1; }   // =folder: the code as handed over, <hash>.<stage>.bin
    if (dump) { char p[1200]; snprintf(p, sizeof p, "%s/%s.%s.bin", dump, name, stage); write_file(p, code, n); }

    RnShader *sh = NULL; void *lib = NULL; size_t lib_size = 0;
    if (slot == 14) nskipped++;     // geometry shaders need the converter's emulation pipeline: not yet
    else {
        char lp[1200], rp[1200]; size_t rn = 0;
        const char *v = slot == 12 ? ".d" : "";      // pixel shaders: the second conversion (dual-source blending)
        snprintf(lp, sizeof lp, "%s/%s%s.metallib", cache_dir, name, v); snprintf(rp, sizeof rp, "%s/%s%s.refl", cache_dir, name, v);
        sh = read_file(rp, &rn);
        if (sh && (rn != sizeof *sh || sh->magic != REFL_MAGIC)) { free(sh); sh = NULL; }
        if (sh) lib = read_file(lp, &lib_size);
        if (lib) ncached++;
        else {
            if (!sh) sh = malloc(sizeof *sh);
            uint32_t o = 0;
            while (o + 32 <= n && memcmp(code + o, "DXBC", 4)) o++;
            uint32_t size = o + 32 <= n ? rd32(G(code + o + 24)) : 0;
            if (size && o + size <= n) lib = convert(code + o, size, name, sh, &lib_size, slot == 12, slot == 12 || slot == 18);
            if (!lib && size && o + size <= n && slot != 12) {      // a wave size other than 32, asked for but not used: without the attribute
                extern void *rn_dxil_without_wave_size(const void *dxil, size_t size, size_t *out_size);
                size_t fn = 0; void *fixed = rn_dxil_without_wave_size(code + o, size, &fn);
                if (fixed) { lib = convert(fixed, fn, name, sh, &lib_size, 0, slot == 18); free(fixed); if (lib) nwave_fixed++; }
            }
            if (lib) { nconverted++; write_file(lp, lib, lib_size); write_file(rp, sh, sizeof *sh); }
            else {
                nfailed++; free(sh); sh = NULL;
                const char *fd = getenv("RT_RN_DUMP_FAILED");      // =folder: the DXIL of each shader that does not convert
                if (fd && size) { char p[1200]; snprintf(p, sizeof p, "%s/%s.%s.dxil", fd, name, stage); write_file(p, code + o, size); }
            }
        }
    }
    id<MTLLibrary> ml = nil;
    if (lib) {
        dispatch_data_t d = dispatch_data_create(lib, lib_size, NULL, DISPATCH_DATA_DESTRUCTOR_FREE);
        NSError *e = nil;
        ml = [(__bridge id<MTLDevice>)rn_gpu.mtl newLibraryWithData:d error:&e];
        if (!ml) { RN_LOG("Metal does not load the library of shader %s: %s\n", name, e.localizedDescription.UTF8String); free(sh); sh = NULL; }
    }
    // the resource table at the head of the code: ResourceTableBits, then five arrays (count, uint32s): shader
    // resource views, samplers, unordered access views, layout hashes, textures
    RnSrt *srt = NULL;
    if ((ml || slot == 14) && n >= 24) {
        uint32_t o = 4, cnt[5], at[5]; int good = 1;
        for (int i = 0; i < 5 && good; i++) {
            if (o + 4 > n) { good = 0; break; }
            memcpy(&cnt[i], code + o, 4); at[i] = o + 4; o += 4 + 4 * cnt[i];
            if (cnt[i] > 4096 || o > n) good = 0;
        }
        if (good) {
            srt = malloc(sizeof *srt + o);
            uint8_t *copy = (uint8_t *)(srt + 1); memcpy(copy, code, o);
            memcpy(&srt->bits, code, 4);
            srt->srv = (uint32_t *)(copy + at[0]); srt->nsrv = cnt[0]; srt->samp = (uint32_t *)(copy + at[1]); srt->nsamp = cnt[1];
            srt->uav = (uint32_t *)(copy + at[2]); srt->nuav = cnt[2]; srt->hash = (uint32_t *)(copy + at[3]); srt->nhash = cnt[3];
            srt->tex = (uint32_t *)(copy + at[4]); srt->ntex = cnt[4];
        }
    }
    rn_null_call(c, slot);
    if (slot == 14) { sh = calloc(1, sizeof *sh); sh->stage = IRShaderStageGeometry; }     // converted with its pipeline (rn_geometry.m)
    if (ml || slot == 14) {
        RnRes *r = rn_res_attach(rd64(out), RN_RES_SHADER, ml ? (void *)CFBridgingRetain(ml) : NULL); r->data = sh; r->srt = srt; snprintf(r->name, sizeof r->name, "%s", name);
        if (slot == 13 || slot == 14) {     // a geometry pipeline converts both again
            uint32_t o = 0;
            while (o + 32 <= n && memcmp(code + o, "DXBC", 4)) o++;
            uint32_t size = o + 32 <= n ? rd32(G(code + o + 24)) : 0;
            if (size && o + size <= n) { r->dxil = malloc(size); memcpy(r->dxil, code + o, size); r->dxil_size = size; }
        }
    }
}
static void rhi_CreatePixelShader(CPU *c) { create(c, 12, "ps"); }
static void rhi_CreateVertexShader(CPU *c) { create(c, 13, "vs"); }
static void rhi_CreateGeometryShader(CPU *c) { create(c, 14, "gs"); }
static void rhi_CreateComputeShader(CPU *c) { create(c, 18, "cs"); }

void rn_shader_stats(uint64_t s[4]) { s[0] = nconverted; s[1] = ncached; s[2] = nfailed; s[3] = nskipped; }
void rn_shader_build(void) {
    rn_rhi_set(12, rhi_CreatePixelShader);
    rn_rhi_set(13, rhi_CreateVertexShader);
    rn_rhi_set(14, rhi_CreateGeometryShader);
    rn_rhi_set(18, rhi_CreateComputeShader);
}
