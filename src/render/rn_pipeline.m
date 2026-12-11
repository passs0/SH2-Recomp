// Pipeline states: an MTLRenderPipelineState for each FRHIGraphicsPipelineState and an MTLComputePipelineState for
// each FRHIComputePipelineState, from the converted shaders (rn_shader.m) and the state objects (rn_state.m). The
// engine creates nearly all of them during its start-up precompile of the game's recorded pipelines.
#import <Metal/Metal.h>
#include <dirent.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <metal_irconverter/metal_irconverter.h>
#include "rn.h"
#include "game.h"

// FGraphicsPipelineStateInitializer (RHIResources.h; the layout was checked against live data: it is stock 5.1.1)
enum { PI_VERTEX_DECL = 0x00, PI_VS = 0x08, PI_PS = 0x10, PI_SHADERS_END = 0x30, PI_BLEND = 0x30, PI_RASTERIZER = 0x38,
       PI_DEPTH_STENCIL = 0x40, PI_PRIMITIVE = 0x58, PI_NUM_TARGETS = 0x5c, PI_TARGET_FORMATS = 0x60, PI_TARGET_FLAGS = 0x68,
       PI_DEPTH_FORMAT = 0xa8, PI_NUM_SAMPLES = 0xc0 };
enum { VERTEX_BUFFER0 = 6, STAGE_IN_ATTRIBUTE0 = 11, ZERO_BUFFER = 6 + 17 };   // the converter's kIRVertexBufferBindPoint, kIRStageInAttributeStartIndex

// Sharded MTLBinaryArchive cache:
// - Each shard caps at AR_SHARD_MAX_PSOS (~50-70 MB), staying well below Apple gpuarchiver's LMDB MDB_MAP_FULL ceiling.
// - Loaded shards are immutable (lock-free parallel lookup across all threads).
// - Active write buckets are detached under a brief mutex and serialized on a background thread with ZERO locks held,
//   so serialization never stalls the game or render threads.
enum { AR_SHARD_MAX_PSOS = 3500, AR_MAX_SHARDS = 24, AR_IDLE_MIN_PSOS = 250 };
static const uint64_t AR_IDLE_NS = 10000000000ULL;   // 10 s idle before flushing a >=250 PSO partial shard

typedef struct ArBucket {
    void *ar;                   // retained id<MTLBinaryArchive>
    _Atomic uint32_t writers;   // active add* calls in flight on this bucket
    uint32_t reserved;          // slots claimed (guarded by ar_mu)
    _Atomic uint32_t added;     // completed add* calls
    struct ArBucket *next;      // save queue link (guarded by ar_mu)
} ArBucket;

static _Atomic uint64_t g_made, g_refused, g_missing, c_made, c_refused, c_missing, nanos;
static _Atomic uint64_t ar_hits, ar_misses, ar_last_add_ns;
static _Atomic int ar_stopping, ar_next_shard;
static int ar_enabled, ar_saver_started, ar_queued_count;
static char ar_dir[1024];
static NSArray<id<MTLBinaryArchive>> *ar_readonly;   // immutable snapshot array (pointer swap guarded by ar_mu)
static ArBucket *ar_cur, *ar_save_head, *ar_save_tail;
static pthread_mutex_t ar_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t ar_cond = PTHREAD_COND_INITIALIZER;
static pthread_t ar_saver_th;
static pthread_once_t ar_once = PTHREAD_ONCE_INIT;

void rn_pipeline_stats(uint64_t s[6]) { s[0] = g_made; s[1] = g_refused; s[2] = g_missing; s[3] = c_made; s[4] = c_refused; s[5] = c_missing; }
void rn_pipeline_archive_stats(uint64_t s[2]) { s[0] = ar_hits; s[1] = ar_misses; }
double rn_pipeline_seconds(void) { return nanos / 1e9; }
static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }
static void refused(const char *what, NSError *e) {
    static _Atomic int n;
    if (n++ < 12) RN_LOG("Metal refuses a %s pipeline: %s\n", what, e.localizedDescription.UTF8String);
}

static void archive_save_bucket(ArBucket *b) {
    if (!b) return;
    // Wait only for already-in-flight add* calls on this detached bucket; new PSOs go straight to a fresh bucket.
    while (atomic_load(&b->writers) > 0) usleep(2000);
    uint32_t added = atomic_load(&b->added);
    @autoreleasepool {
        id<MTLBinaryArchive> bar = CFBridgingRelease(b->ar);
        b->ar = NULL;
        if (added > 0 && ar_next_shard < AR_MAX_SHARDS) {
            int idx = ar_next_shard++;
            char dst[1100], tmp[1140];
            snprintf(dst, sizeof dst, "%s/shard_%03d.metallib", ar_dir, idx);
            snprintf(tmp, sizeof tmp, "%s.%d.tmp", dst, getpid());
            uint64_t t0 = now();
            NSError *se = nil;
            BOOL ok = [bar serializeToURL:[NSURL fileURLWithPath:@(tmp)] error:&se];
            bar = nil;   // release writable archive & its gpuarchiver scratch state immediately
            if (ok && rename(tmp, dst) == 0) {
                struct stat st;
                double mb = (stat(dst, &st) == 0) ? st.st_size / 1048576.0 : 0.0;
                RN_LOG("pipeline archive: saved shard_%03d (%u pipelines, %.1f MB in %.2f s)\n",
                       idx, added, mb, (now() - t0) / 1e9);
                id<MTLDevice> mtl = (__bridge id<MTLDevice>)rn_gpu.mtl;
                if (mtl && !ar_stopping) {
                    MTLBinaryArchiveDescriptor *ad = [MTLBinaryArchiveDescriptor new];
                    ad.url = [NSURL fileURLWithPath:@(dst)];
                    id<MTLBinaryArchive> ro = [mtl newBinaryArchiveWithDescriptor:ad error:nil];
                    if (ro) {
                        pthread_mutex_lock(&ar_mu);
                        ar_readonly = ar_readonly ? [ar_readonly arrayByAddingObject:ro] : @[ ro ];
                        pthread_mutex_unlock(&ar_mu);
                    }
                }
            } else {
                unlink(tmp);
                static _Atomic int logged;
                if (logged++ < 4) RN_LOG("pipeline archive: shard_%03d serialize failed: %s\n", idx, se ? se.localizedDescription.UTF8String : "rename failed");
            }
        }
    }
    free(b);
}

static void *archive_saver(void *arg) {
    (void)arg;
    pthread_setname_np("PipelineArchiveSaver");
    pthread_mutex_lock(&ar_mu);
    for (;;) {
        if (ar_save_head) {
            ArBucket *b = ar_save_head;
            ar_save_head = b->next;
            if (!ar_save_head) ar_save_tail = NULL;
            if (ar_queued_count > 0) ar_queued_count--;
            pthread_mutex_unlock(&ar_mu);
            archive_save_bucket(b);
            pthread_mutex_lock(&ar_mu);
            continue;
        }
        if (ar_stopping) {
            if (ar_cur) {
                ArBucket *b = ar_cur;
                ar_cur = NULL;
                pthread_mutex_unlock(&ar_mu);
                archive_save_bucket(b);
                pthread_mutex_lock(&ar_mu);
                continue;
            }
            break;
        }
        if (ar_cur && atomic_load(&ar_cur->added) >= AR_IDLE_MIN_PSOS) {
            uint64_t last = atomic_load(&ar_last_add_ns);
            if (last && (now() - last) >= AR_IDLE_NS) {
                ArBucket *b = ar_cur;
                ar_cur = NULL;
                pthread_mutex_unlock(&ar_mu);
                archive_save_bucket(b);
                pthread_mutex_lock(&ar_mu);
                continue;
            }
        }
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_sec += 2;
        pthread_cond_timedwait(&ar_cond, &ar_mu, &ts);
    }
    pthread_mutex_unlock(&ar_mu);
    return NULL;
}

static void archive_shutdown(void) {
    if (!ar_saver_started) return;
    pthread_mutex_lock(&ar_mu);
    ar_stopping = 1;
    pthread_cond_broadcast(&ar_cond);
    pthread_mutex_unlock(&ar_mu);
    pthread_join(ar_saver_th, NULL);
    ar_saver_started = 0;
}

static void archive_cleanup_dir(const char *dir, const char *suffix) {
    DIR *d = opendir(dir);
    if (!d) return;
    size_t slen = strlen(suffix);
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        size_t nlen = strlen(de->d_name);
        if (nlen >= slen && strcmp(de->d_name + nlen - slen, suffix) == 0) {
            char p[1200];
            snprintf(p, sizeof p, "%s/%s", dir, de->d_name);
            unlink(p);
        }
    }
    closedir(d);
}

static void archive_init(void) {
    const char *off = getenv("RT_RN_NO_PIPELINE_CACHE");
    if (off && atoi(off)) return;
    id<MTLDevice> mtl = (__bridge id<MTLDevice>)rn_gpu.mtl;
    if (!mtl) return;
    @autoreleasepool {
        const char *home = getenv("HOME") ? getenv("HOME") : "/tmp";
        char base[1024];
        snprintf(base, sizeof base, "%s/Library/Caches/%s", home, rt_game.data_name);
        mkdir(base, 0755);
        // Remove legacy monolithic pipelines.metallib and any stale temp .metallib files in base dir
        archive_cleanup_dir(base, ".metallib");
        { extern const char *rn_cache_tag(void); snprintf(ar_dir, sizeof ar_dir, "%s/pipelines-%s", base, rn_cache_tag()); }
        mkdir(ar_dir, 0755);
        archive_cleanup_dir(ar_dir, ".tmp");

        NSMutableArray<id<MTLBinaryArchive>> *loaded = [NSMutableArray new];
        double total_mb = 0.0;
        int max_idx = -1, bad = 0;
        for (int i = 0; i < AR_MAX_SHARDS; i++) {
            char p[1100];
            snprintf(p, sizeof p, "%s/shard_%03d.metallib", ar_dir, i);
            struct stat st;
            if (stat(p, &st) != 0 || st.st_size <= 0) continue;
            MTLBinaryArchiveDescriptor *ad = [MTLBinaryArchiveDescriptor new];
            ad.url = [NSURL fileURLWithPath:@(p)];
            NSError *e = nil;
            id<MTLBinaryArchive> sh = [mtl newBinaryArchiveWithDescriptor:ad error:&e];
            if (sh) {
                [loaded addObject:sh];
                total_mb += st.st_size / 1048576.0;
                max_idx = i;
            } else {
                bad++;
                unlink(p);
            }
        }
        ar_readonly = [loaded copy];
        ar_next_shard = max_idx + 1;
        if (bad) RN_LOG("pipeline archive: discarded %d incompatible/corrupt shard(s)\n", bad);
        if (loaded.count > 0) {
            RN_LOG("pipeline archive: loaded %lu shard(s) (%.1f MB) from %s\n",
                   (unsigned long)loaded.count, total_mb, ar_dir);
        } else {
            RN_LOG("pipeline archive: starting fresh in %s\n", ar_dir);
        }
        ar_enabled = 1;
        if (pthread_create(&ar_saver_th, NULL, archive_saver, NULL) == 0) {
            ar_saver_started = 1;
            atexit(archive_shutdown);
        }
    }
}

static NSArray<id<MTLBinaryArchive>> *archive_readonly_snapshot(void) {
    pthread_mutex_lock(&ar_mu);
    NSArray<id<MTLBinaryArchive>> *snap = ar_readonly;
    pthread_mutex_unlock(&ar_mu);
    return snap;
}

static ArBucket *archive_acquire_writer(id<MTLDevice> mtl) {
    pthread_mutex_lock(&ar_mu);
    if (ar_stopping || (ar_next_shard + ar_queued_count) >= AR_MAX_SHARDS) {
        pthread_mutex_unlock(&ar_mu);
        return NULL;
    }
    if (!ar_cur) {
        MTLBinaryArchiveDescriptor *ad = [MTLBinaryArchiveDescriptor new];
        id<MTLBinaryArchive> fresh = [mtl newBinaryArchiveWithDescriptor:ad error:nil];
        if (!fresh) { pthread_mutex_unlock(&ar_mu); return NULL; }
        ArBucket *nb = calloc(1, sizeof *nb);
        nb->ar = (void *)CFBridgingRetain(fresh);
        ar_cur = nb;
    }
    ArBucket *b = ar_cur;
    b->reserved++;
    atomic_fetch_add(&b->writers, 1);
    if (b->reserved >= AR_SHARD_MAX_PSOS) {
        ar_cur = NULL;
        b->next = NULL;
        if (ar_save_tail) ar_save_tail->next = b; else ar_save_head = b;
        ar_save_tail = b;
        ar_queued_count++;
        pthread_cond_signal(&ar_cond);
    }
    pthread_mutex_unlock(&ar_mu);
    return b;
}

static id<MTLRenderPipelineState> make_render_pso(id<MTLDevice> mtl, MTLRenderPipelineDescriptor *d, NSError **e) {
    pthread_once(&ar_once, archive_init);
    if (!ar_enabled) return [mtl newRenderPipelineStateWithDescriptor:d error:e];
    NSArray<id<MTLBinaryArchive>> *ro = archive_readonly_snapshot();
    if (ro.count > 0) {
        d.binaryArchives = ro;
        id<MTLRenderPipelineState> s = [mtl newRenderPipelineStateWithDescriptor:d options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:nil];
        if (s) { ar_hits++; return s; }
    }
    ar_misses++;
    id<MTLRenderPipelineState> s = nil;
    ArBucket *b = archive_acquire_writer(mtl);
    if (b) {
        id<MTLBinaryArchive> war = (__bridge id<MTLBinaryArchive>)b->ar;
        d.binaryArchives = @[ war ];
        if ([war addRenderPipelineFunctionsWithDescriptor:d error:nil]) {
            s = [mtl newRenderPipelineStateWithDescriptor:d options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:e];
            atomic_fetch_add(&b->added, 1);
            atomic_store(&ar_last_add_ns, now());
        }
        atomic_fetch_sub(&b->writers, 1);
    }
    if (!s) {
        d.binaryArchives = nil;
        s = [mtl newRenderPipelineStateWithDescriptor:d error:e];
    }
    return s;
}

static id<MTLComputePipelineState> make_compute_pso(id<MTLDevice> mtl, id<MTLFunction> f, NSError **e) {
    pthread_once(&ar_once, archive_init);
    if (!ar_enabled) return [mtl newComputePipelineStateWithFunction:f error:e];
    MTLComputePipelineDescriptor *cd = [MTLComputePipelineDescriptor new];
    cd.computeFunction = f;
    NSArray<id<MTLBinaryArchive>> *ro = archive_readonly_snapshot();
    if (ro.count > 0) {
        cd.binaryArchives = ro;
        id<MTLComputePipelineState> s = [mtl newComputePipelineStateWithDescriptor:cd options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:nil];
        if (s) { ar_hits++; return s; }
    }
    ar_misses++;
    id<MTLComputePipelineState> s = nil;
    ArBucket *b = archive_acquire_writer(mtl);
    if (b) {
        id<MTLBinaryArchive> war = (__bridge id<MTLBinaryArchive>)b->ar;
        cd.binaryArchives = @[ war ];
        if ([war addComputePipelineFunctionsWithDescriptor:cd error:nil]) {
            s = [mtl newComputePipelineStateWithDescriptor:cd options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:e];
            atomic_fetch_add(&b->added, 1);
            atomic_store(&ar_last_add_ns, now());
        }
        atomic_fetch_sub(&b->writers, 1);
    }
    if (!s) s = [mtl newComputePipelineStateWithFunction:f error:e];
    return s;
}

// The shader's Metal function, made once. A pixel shader that is blended with its second output (dual-source
// blending) is a variant of the function: the converter leaves that choice to a function constant.
static id<MTLFunction> function(RnRes *r, int dual) {
    void **slot = dual ? &r->fn_dual : &r->fn;
    @synchronized ((__bridge id)r->obj) {
        if (!*slot) {
            MTLFunctionDescriptor *fd = [MTLFunctionDescriptor functionDescriptor];
            fd.name = @(((RnShader *)r->data)->entry);
            if (((RnShader *)r->data)->stage == IRShaderStageFragment) {     // every pixel shader is converted with the choice left open
                MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
                uint8_t on = dual != 0;
                [cv setConstantValue:&on type:MTLDataTypeBool withName:@"dualSourceBlendingEnabled"];
                fd.constantValues = cv;
            }
            NSError *fe = nil;
            id<MTLFunction> f = [(__bridge id<MTLLibrary>)r->obj newFunctionWithDescriptor:fd error:&fe];
            if (f) *slot = (void *)CFBridgingRetain(f);
            if (!f) { static _Atomic int n; if (n++ < 6) RN_LOG("no Metal function for shader %s: %s\n", ((RnShader *)r->data)->entry, fe.localizedDescription.UTF8String); }
        }
    }
    return (__bridge id<MTLFunction>)*slot;
}

static int int_format(MTLPixelFormat f) {
    switch (f) {
        case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint: case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint:
        case MTLPixelFormatRG8Uint: case MTLPixelFormatRG8Sint: case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint:
        case MTLPixelFormatRG16Uint: case MTLPixelFormatRG16Sint: case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGBA8Sint:
        case MTLPixelFormatRGB10A2Uint: case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRGBA16Uint:
        case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: return 1;
        default: return 0;
    }
}
static MTLVertexFormat vertex_format(unsigned t) {   // EVertexElementType
    static const MTLVertexFormat m[] = { MTLVertexFormatInvalid, MTLVertexFormatFloat, MTLVertexFormatFloat2, MTLVertexFormatFloat3,
        MTLVertexFormatFloat4, MTLVertexFormatChar4Normalized /* PackedNormal: signed, as D3D's R8G8B8A8_SNORM (the shaders do not rescale) */, MTLVertexFormatUChar4,
        MTLVertexFormatUChar4Normalized, MTLVertexFormatUChar4Normalized_BGRA /* Color */, MTLVertexFormatShort2, MTLVertexFormatShort4,
        MTLVertexFormatShort2Normalized, MTLVertexFormatHalf2, MTLVertexFormatHalf4, MTLVertexFormatShort4Normalized,
        MTLVertexFormatUShort2, MTLVertexFormatUShort4, MTLVertexFormatUShort2Normalized, MTLVertexFormatUShort4Normalized,
        MTLVertexFormatUInt1010102Normalized, MTLVertexFormatUInt };
    return t < sizeof m / sizeof *m ? m[t] : MTLVertexFormatInvalid;
}
static MTLBlendFactor blend_factor(unsigned f) {   // EBlendFactor
    static const MTLBlendFactor m[16] = { MTLBlendFactorZero, MTLBlendFactorOne, MTLBlendFactorSourceColor, MTLBlendFactorOneMinusSourceColor,
        MTLBlendFactorSourceAlpha, MTLBlendFactorOneMinusSourceAlpha, MTLBlendFactorDestinationAlpha, MTLBlendFactorOneMinusDestinationAlpha,
        MTLBlendFactorDestinationColor, MTLBlendFactorOneMinusDestinationColor, MTLBlendFactorBlendColor, MTLBlendFactorOneMinusBlendColor,
        MTLBlendFactorSource1Color, MTLBlendFactorOneMinusSource1Color, MTLBlendFactorSource1Alpha, MTLBlendFactorOneMinusSource1Alpha };
    return m[f & 15];
}
static MTLBlendOperation blend_op(unsigned o) {    // EBlendOperation
    static const MTLBlendOperation m[5] = { MTLBlendOperationAdd, MTLBlendOperationSubtract, MTLBlendOperationMin, MTLBlendOperationMax,
        MTLBlendOperationReverseSubtract };
    return m[o < 5 ? o : 0];
}

// FGraphicsPipelineStateRHIRef RHICreateGraphicsPipelineState(const FGraphicsPipelineStateInitializer &)
static void rhi_CreateGraphicsPipelineState(CPU *c) {
    uint64_t out = A1, in = A2;
    { static int on = -1; if (on < 0) on = getenv("RT_RN_PSO_TRACE") != NULL;       // which threads make pipelines, and how long each takes
      if (on) { static _Atomic uint64_t n; char nm[64] = ""; pthread_getname_np(pthread_self(), nm, sizeof nm); uint64_t k = ++n;
                if (k > 3000 && k % 5 == 0) RN_LOG("pipeline %llu from thread \"%s\" (%p)\n", (unsigned long long)k, nm, (void *)pthread_self()); } }
    RnRes *decl = rn_res_find(rd64(in + PI_VERTEX_DECL)), *vs = rn_res_find(rd64(in + PI_VS)), *ps = rn_res_find(rd64(in + PI_PS)),
          *blend = rn_res_find(rd64(in + PI_BLEND));
    int other_stages = 0;   // mesh, amplification, geometry
    for (int o = PI_PS + 8; o < PI_SHADERS_END - 8; o += 8) other_stages |= rd64(in + o) != 0;
    RnRes *gs = rd64(in + PI_SHADERS_END - 8) ? rn_res_find(rd64(in + PI_SHADERS_END - 8)) : NULL;   // the geometry shader is the last stage
    if (rd64(in + PI_SHADERS_END - 8) && !gs) other_stages = 1;
    id<MTLRenderPipelineState> state = nil;
    RnPipeline *pl = NULL;
    if (!vs || other_stages || (rd64(in + PI_PS) && !ps)) g_missing++;
    else @autoreleasepool {
        RnShader *vsh = vs->data;
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = function(vs, 0);
        // Vertex fetch: each input of the shader is ATTRIBUTEn, which the declaration's element with that
        // AttributeIndex feeds. An input the declaration does not have reads zeros, as in D3D.
        const uint8_t *el = decl ? decl->data : NULL; unsigned nel = decl ? *(uint32_t *)((uint8_t *)decl->data + 0x88) : 0;
        MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
        for (unsigned i = 0; i < vsh->nvin; i++) {
            const uint8_t *e = NULL;
            for (unsigned k = 0; k < nel && !e; k++) if (el[8 * k + 3] == vsh->vin[i].semantic_index) e = el + 8 * k;
            MTLVertexAttributeDescriptor *a = vd.attributes[STAGE_IN_ATTRIBUTE0 + vsh->vin[i].attribute];   // the reflection counts from the first stage-in attribute
            MTLVertexFormat f = e ? vertex_format(e[2]) : MTLVertexFormatInvalid;
            if (f == MTLVertexFormatInvalid) {
                a.format = MTLVertexFormatFloat4; a.offset = 0; a.bufferIndex = ZERO_BUFFER;
                vd.layouts[ZERO_BUFFER].stride = 16; vd.layouts[ZERO_BUFFER].stepFunction = MTLVertexStepFunctionConstant;
                vd.layouts[ZERO_BUFFER].stepRate = 0;
            } else {
                unsigned stream = e[0], stride = e[4] | e[5] << 8, instanced = e[6] | e[7] << 8;
                a.format = f; a.offset = e[1]; a.bufferIndex = VERTEX_BUFFER0 + stream;
                vd.layouts[VERTEX_BUFFER0 + stream].stride = stride ? stride : 4;   // stride 0: one value for every vertex
                vd.layouts[VERTEX_BUFFER0 + stream].stepFunction = !stride ? MTLVertexStepFunctionConstant
                    : instanced ? MTLVertexStepFunctionPerInstance : MTLVertexStepFunctionPerVertex;
                vd.layouts[VERTEX_BUFFER0 + stream].stepRate = stride ? 1 : 0;
            }
        }
        // An input the shader declares as an integer cannot be fetched as floats (Metal refuses the pipeline): give
        // it the integer form of its format, and integer zeros where the declaration has nothing for it.
        for (MTLVertexAttribute *va in d.vertexFunction.vertexAttributes) {
            MTLDataType ty = va.attributeType; MTLVertexAttributeDescriptor *a = vd.attributes[va.attributeIndex];
            int u = ty >= MTLDataTypeUInt && ty <= MTLDataTypeUInt4, sg = ty >= MTLDataTypeInt && ty <= MTLDataTypeInt4;
            if (!u && !sg) continue;
            switch (a.format) {
                case MTLVertexFormatFloat: a.format = u ? MTLVertexFormatUInt : MTLVertexFormatInt; break;
                case MTLVertexFormatFloat2: a.format = u ? MTLVertexFormatUInt2 : MTLVertexFormatInt2; break;
                case MTLVertexFormatFloat3: a.format = u ? MTLVertexFormatUInt3 : MTLVertexFormatInt3; break;
                case MTLVertexFormatFloat4: a.format = u ? MTLVertexFormatUInt4 : MTLVertexFormatInt4; break;
                case MTLVertexFormatUChar4Normalized: case MTLVertexFormatUChar4Normalized_BGRA: a.format = MTLVertexFormatUChar4; break;
                case MTLVertexFormatChar4Normalized: a.format = MTLVertexFormatChar4; break;
                case MTLVertexFormatShort2Normalized: a.format = MTLVertexFormatShort2; break;
                case MTLVertexFormatShort4Normalized: a.format = MTLVertexFormatShort4; break;
                case MTLVertexFormatUShort2Normalized: a.format = MTLVertexFormatUShort2; break;
                case MTLVertexFormatUShort4Normalized: a.format = MTLVertexFormatUShort4; break;
                case MTLVertexFormatInt: case MTLVertexFormatUInt: a.format = u ? MTLVertexFormatUInt : MTLVertexFormatInt; break;
                default: break;
            }
        }
        d.vertexDescriptor = vd;
        unsigned targets = rd32(in + PI_NUM_TARGETS); if (targets > 8) targets = 8;
        const uint8_t *b = blend ? blend->data : NULL;
        int dual = 0;
        for (unsigned i = 0; i < targets; i++) {
            unsigned fmt = rd8(in + PI_TARGET_FORMATS + i);
            MTLRenderPipelineColorAttachmentDescriptor *a = d.colorAttachments[i];
            a.pixelFormat = fmt ? rn_metal_format(fmt, (rd64(in + PI_TARGET_FLAGS + 8 * i) & 1 << 4) != 0) : MTLPixelFormatInvalid;   // TexCreate_SRGB
            if (!b) continue;
            const uint8_t *t = b + 7 * (b[56] ? i : 0);   // bUseIndependentRenderTargetBlendStates
            a.rgbBlendOperation = blend_op(t[0]); a.sourceRGBBlendFactor = blend_factor(t[1]); a.destinationRGBBlendFactor = blend_factor(t[2]);
            a.alphaBlendOperation = blend_op(t[3]); a.sourceAlphaBlendFactor = blend_factor(t[4]); a.destinationAlphaBlendFactor = blend_factor(t[5]);
            a.writeMask = (t[6] & 1 ? MTLColorWriteMaskRed : 0) | (t[6] & 2 ? MTLColorWriteMaskGreen : 0) | (t[6] & 4 ? MTLColorWriteMaskBlue : 0)
                        | (t[6] & 8 ? MTLColorWriteMaskAlpha : 0);
            for (int k = 1; k <= 5; k += k == 2 ? 2 : 1) dual |= t[k] >= 12;   // BF_Source1Color and after
            a.blendingEnabled = !(t[0] == 0 && t[1] == 1 && t[2] == 0 && t[3] == 0 && t[4] == 1 && t[5] == 0);   // not "add, one, zero"
            if (int_format(a.pixelFormat)) a.blendingEnabled = NO;   // D3D ignores blending on integer targets; Metal asserts
        }
        // The G-buffer's shading model id. The game's base pass shaders write GBufferB's alpha (the id and the
        // selective output mask, an 8-bit integer) as (value + 0.5) / 255, and every reader takes it back as
        // uint(alpha * 255 + 0.5). Direct3D lets a value within 0.6 of two integers convert to either, and the GPUs the
        // game was made on take the lower; Apple's round to nearest, which stores value + 1: skin (5) read as foliage
        // and left unlit by the subsurface passes, cloth (8) as eye, hair (7) as cloth. Scaling that one channel by
        // 0.999 in the blender (RN_GBUFFER_ID_SCALE, the encoder's blend colour) lands value + 0.5 and value both
        // on value, for all 256. Known by the layout of the engine's G-buffer: A (10:10:10:2) at 1, B (8 bits) at 2.
        if (b && targets >= 4 && d.colorAttachments[1].pixelFormat == MTLPixelFormatRGB10A2Unorm) {
            MTLRenderPipelineColorAttachmentDescriptor *g = d.colorAttachments[2];
            if (g.pixelFormat == MTLPixelFormatBGRA8Unorm && !g.blendingEnabled && (g.writeMask & MTLColorWriteMaskAlpha)) {
                g.blendingEnabled = YES;
                g.rgbBlendOperation = g.alphaBlendOperation = MTLBlendOperationAdd;
                g.sourceRGBBlendFactor = MTLBlendFactorOne; g.destinationRGBBlendFactor = MTLBlendFactorZero;
                g.sourceAlphaBlendFactor = MTLBlendFactorBlendAlpha; g.destinationAlphaBlendFactor = MTLBlendFactorZero;
            }
        }
        if (b) d.alphaToCoverageEnabled = b[57] != 0;
        if (ps) d.fragmentFunction = function(ps, dual);
        unsigned depth = rd8(in + PI_DEPTH_FORMAT);
        if (depth) {
            MTLPixelFormat f = rn_metal_format(depth, 0);
            d.depthAttachmentPixelFormat = f;
            if (f == MTLPixelFormatDepth32Float_Stencil8) d.stencilAttachmentPixelFormat = f;
        }
        unsigned samples = rd16(in + PI_NUM_SAMPLES), prim = rd32(in + PI_PRIMITIVE);
        d.rasterSampleCount = samples > 1 ? samples : 1;
        d.inputPrimitiveTopology = prim == 2 ? MTLPrimitiveTopologyClassLine : prim == 4 ? MTLPrimitiveTopologyClassPoint
                                 : MTLPrimitiveTopologyClassTriangle;   // PT_LineList, PT_PointList
        NSError *e = nil; uint64_t t0 = now();
        RnGeo *geo = NULL; char why[300] = "";
        if (gs) {
            MTLMeshRenderPipelineDescriptor *md = [MTLMeshRenderPipelineDescriptor new];
            for (unsigned i = 0; i < targets; i++) md.colorAttachments[i] = [d.colorAttachments[i] copy];
            md.depthAttachmentPixelFormat = d.depthAttachmentPixelFormat; md.stencilAttachmentPixelFormat = d.stencilAttachmentPixelFormat;
            md.rasterSampleCount = d.rasterSampleCount; md.alphaToCoverageEnabled = d.alphaToCoverageEnabled;
            if (ps) state = CFBridgingRelease(rn_geometry_pipeline(vs, gs, ps, el, (__bridge void *)md, &geo, why, sizeof why));
            if (!state) { static _Atomic int n; if (n++ < 8) RN_LOG("a pipeline with a geometry shader is not built: %s\n", why); }
        } else
        state = make_render_pso((__bridge id<MTLDevice>)rn_gpu.mtl, d, &e);
        if (!state && dual && ps && !gs) {
            // The blend state reads the pixel shader's second output and the shader has none. D3D accepts that (the
            // value is undefined; drivers give zero): blend as if it were zero.
            for (unsigned i = 0; i < targets; i++) {
                MTLRenderPipelineColorAttachmentDescriptor *a = d.colorAttachments[i];
                #define NO_SRC1(p) if (a.p == MTLBlendFactorSource1Color || a.p == MTLBlendFactorSource1Alpha) a.p = MTLBlendFactorZero; \
                                   else if (a.p == MTLBlendFactorOneMinusSource1Color || a.p == MTLBlendFactorOneMinusSource1Alpha) a.p = MTLBlendFactorOne;
                NO_SRC1(sourceRGBBlendFactor) NO_SRC1(destinationRGBBlendFactor) NO_SRC1(sourceAlphaBlendFactor) NO_SRC1(destinationAlphaBlendFactor)
                #undef NO_SRC1
            }
            d.fragmentFunction = function(ps, 0);
            { static _Atomic int n; if (n++ < 6) RN_LOG("dual-source blending without a second output: %s (%s)\n", ((RnShader *)ps->data)->entry, e.localizedDescription.UTF8String); }
            state = make_render_pso((__bridge id<MTLDevice>)rn_gpu.mtl, d, &e);
        }
        nanos += now() - t0;
        if (state) {
            g_made++;
            pl = calloc(1, sizeof *pl);
            pl->primitive = prim; pl->vs = vs->guest; pl->ps = ps ? ps->guest : 0;
            pl->rasterizer = rd64(in + PI_RASTERIZER); pl->depth_stencil = rd64(in + PI_DEPTH_STENCIL);
            pl->gs = gs ? gs->guest : 0; pl->geo = geo;
        } else { g_refused++; refused("graphics", e); }
    }
    rn_slot_calls[33]++;
    rn_null_call(c, 33);
    if (state) rn_res_attach(rd64(out), RN_RES_PIPELINE, (void *)CFBridgingRetain(state))->data = pl;
}

// FComputePipelineStateRHIRef RHICreateComputePipelineState(FRHIComputeShader *)
static void rhi_CreateComputePipelineState(CPU *c) {
    uint64_t out = A1;
    RnRes *cs = rn_res_find(A2);
    id<MTLComputePipelineState> state = nil;
    if (!cs) c_missing++;
    else @autoreleasepool {
        NSError *e = nil; uint64_t t0 = now();
        id<MTLFunction> f = function(cs, 0);
        if (f) state = make_compute_pso((__bridge id<MTLDevice>)rn_gpu.mtl, f, &e);
        nanos += now() - t0;
        if (state) c_made++; else { c_refused++; if (e) refused("compute", e); }
    }
    rn_slot_calls[35]++;
    rn_null_call(c, 35);
    if (state) {
        RnPipeline *pl = calloc(1, sizeof *pl); pl->cs = cs->guest;
        rn_res_attach(rd64(out), RN_RES_PIPELINE, (void *)CFBridgingRetain(state))->data = pl;
    }
}

void rn_pipeline_build(void) {
    rn_rhi_set(33, rhi_CreateGraphicsPipelineState);
    rn_rhi_set(35, rhi_CreateComputePipelineState);
}
