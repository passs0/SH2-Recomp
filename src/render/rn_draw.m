#include <sys/stat.h>
// The command context on Metal: render passes, the state the engine sets between draws, and the draws. One context,
// one command buffer per frame (committed at the present, or at RHIEndFrame when a frame presents nothing).
//
// Binding follows Metal Shader Converter's model: each shader stage reads its resources through one "top-level
// argument buffer" (buffer index 2), a table of 24-byte entries whose layout the converter chose (RnShader.res). At
// a draw the table of each stage is written from what the engine bound to the D3D registers (t, s, b).
#import <MetalFX/MetalFX.h>
#import <Metal/Metal.h>
#include <stdlib.h>
#import <QuartzCore/CAMetalLayer.h>
#import <CoreGraphics/CoreGraphics.h>
#include <metal_irconverter/metal_irconverter.h>
#define IR_PRIVATE_IMPLEMENTATION
#include <metal_irconverter_runtime/metal_irconverter_runtime.h>
#include "rn.h"

enum { ST_VERTEX, ST_PIXEL, ST_COMPUTE, ST_GEOMETRY, ST_N, K_OBJECT = ST_N };   // K_OBJECT: a vertex shader as a mesh pipeline's object stage
enum { MAX_TEX = 128, MAX_SAMP = 32, MAX_CB = 16, MAX_UAV = 16, MAX_STATIC = 24, GLOBAL_CB_BYTES = 65536, CHUNK = 4 << 20 };
enum { VERTEX_BUFFER0 = 6, ZERO_BUFFER = 6 + 17, ARGS = 2 };
// FRHIRenderPassInfo: eight colour entries of 24 bytes (RenderTarget, ResolveTarget, ArraySlice, MipIndex, Action),
// then the depth-stencil entry (DepthStencilTarget, ResolveTarget, Action)
enum { RP_COLOR = 0x00, RP_DEPTH = 0xc0, RP_NUM_QUERIES = 0x12c };
enum { TEX_CLEAR = 0x20 + 0x08 };
enum { TEX_LAST_RENDER_TIME = 0x58,     // FRHITexture: LastRenderTime, a double
       TEXREF_TEXTURE = 0x60 };       // FRHITextureReference: ReferencedTexture, after the FRHITexture   // FRHITexture: its desc's FClearValueBinding (binding byte, then four floats / depth and stencil)

typedef struct { uint64_t tex[MAX_TEX], samp[MAX_SAMP], ub[MAX_CB], uav[MAX_UAV]; uint8_t global_set[MAX_CB]; uint8_t *global[MAX_CB]; uint32_t global_len[MAX_CB]; /* bytes ever written, the most */ } Stage;
static struct {
    id<MTLCommandQueue> queue;
    id<MTLCommandBuffer> cb, last;         // last: the one committed most recently
    id<MTLRenderCommandEncoder> enc;
    id<MTLComputeCommandEncoder> cenc;     // open between dispatches; never with enc
    RnRes *cpso;
    MTLRenderPassDescriptor *open, *made;   // made: the descriptor the open encoder was made with; open: set while its pass has ended and it may go on
    uint64_t statics[MAX_STATIC];          // RHISetStaticUniformBuffers: by static slot
    NSMutableArray *chunks; id<MTLBuffer> chunk; size_t chunk_used;   // per-frame memory for tables and constants
    id<MTLBuffer> zeros;
    RnRes *pso; uint32_t stencil_ref;
    MTLRenderPassDescriptor *rp;           // the open pass's, with its load actions turned to Load: to open it again
    struct { uint64_t buffer; uint32_t offset; } streams[17];
    Stage st[ST_N];
    MTLViewport viewport; MTLScissorRect scissor; int scissor_on; uint32_t rt_w, rt_h;
} X;
static _Atomic uint64_t ndraws, nskipped, npasses, nmissing, ndispatch, ndispatch_skipped, ncopies, nclears;
static _Atomic uint64_t miss_kind[4];    // constant buffers, views, unordered access views, samplers
static _Atomic uint64_t miss_why[3];     // views: register empty, object not ours, ours but unusable
void rn_draw_missing(uint64_t s[7]) { for (int i = 0; i < 4; i++) s[i] = miss_kind[i]; for (int i = 0; i < 3; i++) s[4 + i] = miss_why[i]; }
void rn_draw_stats(uint64_t s[8]) { s[0] = ndraws; s[1] = nskipped; s[2] = npasses; s[3] = nmissing; s[4] = ndispatch; s[5] = ndispatch_skipped; s[6] = ncopies; s[7] = nclears; }

static id<MTLDevice> dev(void) { return (__bridge id<MTLDevice>)rn_gpu.mtl; }
static _Atomic uint64_t cb_seq, cb_done, cb_committed;
static __weak id<MTLCommandBuffer> cb_ring[64];       // the last command buffers, by number (weak: Metal keeps one until it has run)
// The guard against hanging the GPU. A command buffer the GPU does not finish in RT_RN_GPU_TIMEOUT seconds (5) holds
// up everything else that draws, the window server included, and macOS ends the login session when that lasts: the
// process stops instead, and says what the command buffer held (the compute shaders and passes encoded in it).
#include <pthread.h>
#include <unistd.h>
static char cb_trace[64][4096]; static _Atomic uint32_t cb_trace_n[64]; static uint32_t cb_ops;
static void trace(const char *what) {
    cb_ops++;
    unsigned i = cb_seq & 63; uint32_t n = cb_trace_n[i]; size_t l = strlen(what);
    if (n + l + 2 >= sizeof cb_trace[0]) return;
    memcpy(cb_trace[i] + n, what, l); cb_trace[i][n + l] = ' '; cb_trace[i][n + l + 1] = 0; cb_trace_n[i] = n + (uint32_t)l + 1;
}
static void *gpu_guard(void *arg) {
    const char *e = getenv("RT_RN_GPU_TIMEOUT"); double limit = e ? atof(e) : 5;
    uint64_t seen = 0; double since = 0;
    for (;;) {
        usleep(250000);
        uint64_t done = cb_done, sent = cb_committed;
        struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); double now = ts.tv_sec + ts.tv_nsec / 1e9;
        if (sent <= done || done != seen || !since) { seen = done; since = now; continue; }
        if (limit <= 0 || now - since < limit) continue;
        RN_LOG("the GPU has not finished command buffer %llu in %.0f s (%llu sent): stopping, not to hang the display. It held: %s\n",
               (unsigned long long)done + 1, now - since, (unsigned long long)sent, cb_trace[(done + 1) & 63]);
        _exit(86);
    }
    return NULL;
}
static pthread_t enc_thread; static _Atomic int enc_known;
static pthread_t home_thread; static _Atomic int home_known;       // the thread that ends frames
// With the engine's RHI thread on, commands are encoded there while the render thread and the workers still call the
// RHI: such a caller must leave the command buffer alone (it may be in the middle of a pass).
static int away(void) {
    static int on = -1; if (on < 0) on = getenv("RT_RN_RHI_THREAD") && atoi(getenv("RT_RN_RHI_THREAD"));
    return on && home_known && !pthread_equal(home_thread, pthread_self());
}
static _Atomic int cb_open;
const char *rn_encoding_thread_name(void) { static char nm[64]; nm[0] = 0; if (enc_known) pthread_getname_np(enc_thread, nm, sizeof nm); return nm; }
int rn_on_encoding_thread(void) { return enc_known && pthread_equal(enc_thread, pthread_self()); }      // the thread commands are encoded on
static _Atomic uint64_t nflush[2];      // [1]: passes that went on in a new encoder after a copy in their middle
static int pass_open;                   // between RHIBeginRenderPass and RHIEndRenderPass
static _Atomic uint64_t nforeign;       // uses of the command buffer from another thread than the one that began it
const char *rn_encoding_thread_name(void);
id<MTLCommandBuffer> rn_cmd(void) {
    if (!X.queue) {
        X.queue = [dev() newCommandQueue]; X.zeros = [dev() newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        pthread_t t; pthread_create(&t, NULL, gpu_guard, NULL); pthread_detach(t);
    }
    if (!X.cb) {
        X.cb = [X.queue commandBuffer]; X.chunks = [NSMutableArray new]; X.chunk = nil;
        uint64_t seq = ++cb_seq; cb_ring[seq & 63] = X.cb; enc_thread = pthread_self(); enc_known = 1; cb_open = 1;
        cb_trace_n[seq & 63] = 0; cb_trace[seq & 63][0] = 0; cb_ops = 0;
        [X.cb addCompletedHandler:^(id<MTLCommandBuffer> b) { if (cb_done < seq) cb_done = seq; }];   // they complete in order
    }
    else if (!pthread_equal(enc_thread, pthread_self())) {      // two threads on one command buffer?
        static _Atomic int n; static char seen[12][140]; char me[64] = "", key[140]; pthread_getname_np(pthread_self(), me, sizeof me);
        snprintf(key, sizeof key, "%s|%s", me, rn_encoding_thread_name());
        int known = 0, k = n < 12 ? n : 12; for (int i = 0; i < k; i++) if (!strcmp(seen[i], key)) known = 1;
        if (!known && n < 12) { int i = n++; if (i < 12) { strcpy(seen[i], key); RN_LOG("commands encoded on thread \"%s\" into a command buffer begun on \"%s\" (encoder open: %s)\n", me, rn_encoding_thread_name(), X.enc ? "render" : X.cenc ? "compute" : "none"); } }
        nforeign++;
    }
    return X.cb;
}
// A resource the engine frees may still be read by command buffers not yet run (and through an argument buffer, by
// address, with nothing holding it): its Metal object is released when the GPU has run every command buffer that
// existed then, and the one being encoded.
#include <pthread.h>
static struct Later { void *obj; uint64_t seq; } *later; static size_t later_n, later_cap;
static pthread_mutex_t later_mu = PTHREAD_MUTEX_INITIALIZER;
static void later_drain(void) {
    pthread_mutex_lock(&later_mu);
    size_t k = 0; uint64_t done = cb_done;
    for (size_t i = 0; i < later_n; i++) { if (later[i].seq <= done) CFRelease(later[i].obj); else later[k++] = later[i]; }
    later_n = k;
    pthread_mutex_unlock(&later_mu);
}
size_t rn_later_count(void) { return later_n; }
// RT_RN_MEMTRACK=1: every Metal buffer and texture made here is remembered (weakly) by what it is for, and the memory line
// of the log says what is alive of each: to find what Metal holds that the counts here do not show.
static NSHashTable *track[8]; static pthread_mutex_t track_mu = PTHREAD_MUTEX_INITIALIZER;
static const char *track_names[8] = { "textures", "buffers", "uniform buffers", "frame chunks", "upload staging", "readbacks", "renamed buffers", "other" };
void rn_track(void *obj, int cat) {
    static int on = -1; if (on < 0) on = getenv("RT_RN_MEMTRACK") != NULL;
    if (!on || !obj) return;
    pthread_mutex_lock(&track_mu);
    if (!track[cat]) track[cat] = [NSHashTable weakObjectsHashTable];
    [track[cat] addObject:(__bridge id)obj];
    pthread_mutex_unlock(&track_mu);
}
void rn_track_report(void) {
    if (!getenv("RT_RN_MEMTRACK")) return;
    char line[600] = "";
    pthread_mutex_lock(&track_mu);
    for (int k = 0; k < 8; k++) { if (!track[k]) continue; uint64_t n = 0, bytes = 0;
        for (id o in track[k].allObjects) { n++; bytes += [o allocatedSize]; }
        snprintf(line + strlen(line), sizeof line - strlen(line), " %s %llu (%llu MB);", track_names[k], (unsigned long long)n, (unsigned long long)(bytes >> 20)); }
    pthread_mutex_unlock(&track_mu);
    RN_LOG("  alive in Metal:%s\n", line);
}
void rn_release_later(void *obj) {
    pthread_mutex_lock(&later_mu);
    if (later_n == later_cap) { later_cap = later_cap ? later_cap * 2 : 1024; later = realloc(later, later_cap * sizeof *later); }
    later[later_n++] = (struct Later){ obj, cb_seq + 1 };       // (+1: the one being encoded may not have its number yet)
    pthread_mutex_unlock(&later_mu);
}
// Command buffers are numbered: what is encoded now has run on the GPU once rn_cmd_done(rn_cmd_seq()).
uint64_t rn_cmd_seq(void) { if (away()) return cb_seq + !cb_open; rn_cmd(); return cb_seq; }    // (from another thread: the number it will get)
int rn_cmd_done(uint64_t seq) { return cb_done >= seq; }
// Waits for that one, if it has not run yet (the render thread's): for that command buffer alone, not for all that
// has been sent since. The engine fetches the last frame's occlusion queries, waiting, at the start of every frame;
// they are in a command buffer of their own (ctx_EndRenderPass), which the GPU has run long before the rest of that
// frame, so this thread prepares a frame while the GPU still draws the one before. RT_RN_WAIT_ALL=1: as it was.
static double secs(void);
static _Atomic uint64_t t_wait_us, t_waits;
int rn_cmd_wait(uint64_t seq) {     // 0: given up (from another thread than the RHI thread)
    if (rn_cmd_done(seq)) return 1;
    if (away()) {      // the RHI thread sends it: until then (the engine has flushed its commands to that thread before it waits)
        for (int i = 0; i < 5000 && seq > cb_committed; i++) usleep(100);
        if (seq > cb_committed) { static _Atomic int n; if (n++ < 8) RN_LOG("a wait for command buffer %llu from another thread than the RHI thread: not sent after half a second\n", (unsigned long long)seq); return 0; }
    }
    else if (seq > cb_committed || getenv("RT_RN_WAIT_ALL") || getenv("RT_RN_WAIT_FRAME")) { rn_gpu_wait(); return 1; }      // (_FRAME: the split stays, the wait is for all)      // still being encoded: send it and wait
    if (cb_seq - seq >= 64) { if (cb_done < seq) rn_gpu_wait(); return 1; }
    id<MTLCommandBuffer> b = cb_ring[seq & 63];
    if (!b) { if (cb_done < seq) rn_gpu_wait(); return 1; }
    double w = secs(); [b waitUntilCompleted]; t_wait_us += (uint64_t)((secs() - w) * 1e6); t_waits++;
    if (cb_done < seq) cb_done = seq;        // (its handler may run a moment later; they complete in order)
    return 1;
}
// (from any thread: the engine updates uniform buffers on its workers too)
void rn_keep_until_frame_end(void *obj) { rn_release_later(obj); }
// Under Metal's HUD (MTL_HUD_ENABLED=1) encoders carry the engine's pass names, for its times by label
// The chunks of a command buffer that the GPU has run are used again (making a buffer is a call into the kernel).
static NSMutableArray *chunk_pool; static pthread_mutex_t chunk_mu = PTHREAD_MUTEX_INITIALIZER;
static void chunks_done(NSArray *chunks) {
    pthread_mutex_lock(&chunk_mu);
    if (!chunk_pool) chunk_pool = [NSMutableArray new];
    for (id<MTLBuffer> b in chunks) if (b.length == CHUNK && chunk_pool.count < 16) [chunk_pool addObject:b];
    pthread_mutex_unlock(&chunk_mu);
}
static uint32_t enc_gen = 1;      // the encoder in use: counted up as each one is made (see use, prepare)
static int hud(void) { static int on = -1; if (on < 0) on = getenv("MTL_HUD_ENABLED") != NULL; return on; }
// RT_RN_HUD_ENCODERS=1: with the HUD, an encoder for each pass and dispatch, for its times by label. It costs a
// store and a load of the targets between passes that would go on in one encoder, so it is not the HUD's default.
static int hud_split(void) { static int on = -1; if (on < 0) on = hud() && getenv("RT_RN_HUD_ENCODERS") != NULL; return on; }
static _Atomic uint64_t nmerged;
void rn_end_pass(void);
static _Atomic uint64_t vis_stat[8];      // ..., [5] queries ended with nothing drawn, [6] passes cut while a query was open, [7] results of 1..15 samples
static int q_active, q_draws;
static uint64_t vis_age[8][2];
static void end_pass(void) { X.open = nil; if (X.enc && q_active) vis_stat[6]++; if (X.enc) { [X.enc endEncoding]; X.enc = nil; } if (X.cenc) { [X.cenc endEncoding]; X.cenc = nil; } }
// Commits the frame's command buffer. wait: until the GPU has run it (screenshots).
// Where a frame's time goes, logged every 200 frames: GPU time of the command buffers, and the time this thread waited for them.
#include <mach/mach_time.h>
static _Atomic uint64_t t_gpu_us, t_cbs;
static double secs(void) { static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb); return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9; }
      // occlusion query results: hidden, visible, not counted
// Where a frame's geometry is: one frame in 600, the vertices drawn by pass and the heaviest draws (logged at its end).
static struct { char pass[48]; uint64_t verts; uint32_t draws; } geo_pass[48]; static int geo_npass, geo_on;
static struct { uint64_t verts; uint32_t n, inst, times; char pass[48], vs[16]; } geo_top[12];
static pthread_mutex_t geo_mu = PTHREAD_MUTEX_INITIALIZER;
static void geo_stat(uint32_t n, uint32_t inst);
static void geo_frame(void);
static uint32_t geo_ind, geo_ind_unread; static uint64_t geo_ind_verts;
// an indirect draw's size is in its argument buffer (count, instances), read as the CPU sees it now
static void geo_indirect(id<MTLBuffer> b, uint64_t offset) {
    const uint32_t *q = b.storageMode == MTLStorageModePrivate || offset + 8 > b.length ? NULL : (const uint32_t *)((const uint8_t *)b.contents + offset);
    if (!q) { geo_ind_unread++; return; }
    geo_ind++; geo_ind_verts += (uint64_t)q[0] * q[1];
    geo_stat(q[0], q[1]);
}
static _Atomic uint64_t nindices[2];      // vertices drawn (direct draws): to other targets, to 1920-wide ones
static void frame_times(void) {
    static uint64_t frame; static double t0;
    if (++frame % 200) return;
    double t = secs();
    static uint64_t p0, m0;
    // the CPU time this thread (the engine's render thread) used: against the frame time it tells a thread that is
    // short of work from one that the system runs slowly or keeps waiting for a core
    { static uint64_t c0; uint64_t cn = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
      if (t0) RN_LOG("render thread: %.1f ms of CPU time a frame\n", (cn - c0) / 200e6); c0 = cn; }
    if (t0) RN_LOG("frame time: %.1f ms (%.1f a second); GPU %.1f ms in %.1f command buffers; %.1f ms waiting for the GPU in %.1f waits; %.0f passes, %.0f of them continued\n", (t - t0) * 5, 200 / (t - t0),
                   t_gpu_us / 200e3, t_cbs / 200.0, t_wait_us / 200e3, t_waits / 200.0, (npasses - p0) / 200.0, (nmerged - m0) / 200.0);
    { static uint64_t i0[2], d0; if (t0) RN_LOG("draws a frame: %.0f; vertices: %.2f million to 1920-wide targets, %.2f million to others\n", (ndraws - d0) / 200.0, (nindices[1] - i0[1]) / 200e6, (nindices[0] - i0[0]) / 200e6);
      i0[0] = nindices[0]; i0[1] = nindices[1]; d0 = ndraws; }
    { extern void rn_buffer_lock_stats(uint64_t s[6]); static uint64_t l0[6]; uint64_t l[6]; rn_buffer_lock_stats(l);
      if (t0) RN_LOG("buffer read locks: %.1f a frame\n", (l[5] - l0[5]) / 200.0);
      if (t0) RN_LOG("buffer write locks a frame: %.1f of a part copied in at the unlock, %.1f of a part renamed and copied, %.1f copied in from another thread, %.1f first writes, %.1f in other modes\n", (l[4] - l0[4]) / 200.0, (l[0] - l0[0]) / 200.0, (l[1] - l0[1]) / 200.0, (l[2] - l0[2]) / 200.0, (l[3] - l0[3]) / 200.0);
      memcpy(l0, l, sizeof l);
      static uint64_t f0[2]; if (t0) RN_LOG("passes that went on in a new encoder after a copy in their middle: %.1f a frame; uses of the command buffer from another thread: %llu so far\n", (nflush[1] - f0[1]) / 200.0, (unsigned long long)nforeign);
      f0[0] = nflush[0]; f0[1] = nflush[1]; }
    { extern void rn_query_none(uint64_t s[3]); static uint64_t n0[3]; uint64_t n[3]; rn_query_none(n);
      if (t0) RN_LOG("query fetches a frame with no result: %.1f not ended yet, %.1f not ended yet though waited for, %.1f not run yet\n", (n[0] - n0[0]) / 200.0, (n[1] - n0[1]) / 200.0, (n[2] - n0[2]) / 200.0);
      memcpy(n0, n, sizeof n); }
    { static uint64_t v0[8]; if (t0) RN_LOG("occlusion queries a frame: %.1f hidden, %.1f visible, %.1f not counted, in %.1f passes; %.1f changed their answer; %.1f ended with nothing drawn, %.1f cut by the end of their pass, %.1f saw 1 to 15 samples\n", (vis_stat[0] - v0[0]) / 200.0, (vis_stat[1] - v0[1]) / 200.0, (vis_stat[2] - v0[2]) / 200.0, (vis_stat[3] - v0[3]) / 200.0, (vis_stat[4] - v0[4]) / 200.0, (vis_stat[5] - v0[5]) / 200.0, (vis_stat[6] - v0[6]) / 200.0, (vis_stat[7] - v0[7]) / 200.0);
      for (int i = 0; i < 8; i++) v0[i] = vis_stat[i]; }
    if (t0) RN_LOG("occlusion results by age in frames (hidden/visible): 0: %llu/%llu, 1: %llu/%llu, 2: %llu/%llu, 3: %llu/%llu, 4: %llu/%llu, 5+: %llu/%llu\n", vis_age[0][0], vis_age[0][1], vis_age[1][0], vis_age[1][1], vis_age[2][0], vis_age[2][1], vis_age[3][0], vis_age[3][1], vis_age[4][0], vis_age[4][1], vis_age[5][0] + vis_age[6][0], vis_age[5][1] + vis_age[6][1]);
    memset(vis_age, 0, sizeof vis_age);
    { extern void rn_buffer_renames(uint64_t s[2]); static uint64_t r0[2]; uint64_t r[2]; rn_buffer_renames(r);
      if (t0) RN_LOG("buffers renamed on a write lock: %.1f a frame, %.0f KB a frame\n", (r[0] - r0[0]) / 200.0, (r[1] - r0[1]) / 200e3); r0[0] = r[0]; r0[1] = r[1]; }
    p0 = npasses; m0 = nmerged;
    t0 = t; t_gpu_us = t_cbs = t_wait_us = t_waits = 0;
}
void rn_cmd_commit(id<CAMetalDrawable> present, int wait) {
    end_pass();
    if (!X.cb) return;
    NSArray *keep = X.chunks;
    [X.cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        chunks_done(keep);
        t_gpu_us += (uint64_t)((b.GPUEndTime - b.GPUStartTime) * 1e6); t_cbs++;
        if (b.error) { static _Atomic int n; if (n++ < 8) RN_LOG("the GPU reports an error for a frame: %s\n", b.error.localizedDescription.UTF8String); }
    }];
    if (present) [X.cb presentDrawable:present];
    [X.cb commit]; cb_committed = cb_seq;
    if (wait) { double w = secs(); [X.cb waitUntilCompleted]; t_wait_us += (uint64_t)((secs() - w) * 1e6); t_waits++; }
    X.last = X.cb;
    cb_open = 0; X.cb = nil; X.chunks = nil; X.chunk = nil;
}
void rn_gpu_wait(void) {
    if (X.cb && !away()) rn_cmd_commit(nil, 1);
    else if (X.last) { double w = secs(); [X.last waitUntilCompleted]; t_wait_us += (uint64_t)((secs() - w) * 1e6); t_waits++; }
}
void rn_blit_buffer(id<MTLBuffer> from, uint64_t from_offset, id<MTLBuffer> to, uint64_t to_offset, uint64_t n) {
    end_pass();
    id<MTLBlitCommandEncoder> blit = [rn_cmd() blitCommandEncoder];
    [blit copyFromBuffer:from sourceOffset:from_offset toBuffer:to destinationOffset:to_offset size:n];
    [blit endEncoding];
}
// n mip levels of one 2D texture into another of the same format (texture streaming: the mips two sizes of a texture share)
void rn_blit_mips(void *from, unsigned from_level, void *to, unsigned to_level, unsigned n) {
    end_pass();
    id<MTLBlitCommandEncoder> blit = [rn_cmd() blitCommandEncoder];
    [blit copyFromTexture:(__bridge id<MTLTexture>)from sourceSlice:0 sourceLevel:from_level toTexture:(__bridge id<MTLTexture>)to destinationSlice:0 destinationLevel:to_level sliceCount:1 levelCount:n];
    [blit endEncoding];
}
// New contents for a texture that commands already encoded still read (a staging texture the engine fills, copies
// tiles out of, and fills again): the upload is a command too, after theirs.
static _Atomic uint64_t nordered;
void rn_blit_upload(id<MTLTexture> t, unsigned level, unsigned slice, const void *data, uint32_t pitch, uint32_t rows, MTLRegion reg) {
    id<MTLBuffer> b = [dev() newBufferWithBytes:data length:(NSUInteger)pitch * rows * reg.size.depth options:MTLResourceStorageModeShared];
    rn_track((__bridge void *)b, 4);
    end_pass();
    id<MTLBlitCommandEncoder> blit = [rn_cmd() blitCommandEncoder];
    [blit copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:(NSUInteger)pitch * rows sourceSize:reg.size
               toTexture:t destinationSlice:slice destinationLevel:level destinationOrigin:reg.origin];
    [blit endEncoding];
    if (++nordered == 1 || nordered == 1000) RN_LOG("texture uploads put in order after copies out of the texture: %llu\n", (unsigned long long)nordered);
}
// ---- RT_RN_GPU_PROFILE=1: GPU time by the engine's event names ----
// Each render pass and each dispatch goes in a command buffer of its own, and the time the GPU spent on it is added
// to the innermost event (RHIPushEvent) open at that point. Printed at frames 250 and 700, or every N frames (=N).
#include <pthread.h>
static int prof = -1;
static struct { char name[96]; double seconds; uint64_t n; } prof_t[512];
static int prof_n; static pthread_mutex_t prof_mu = PTHREAD_MUTEX_INITIALIZER;
static char ev[16][96]; static int ev_depth; static char pass_name[96];
void rn_cmd_commit(id<CAMetalDrawable> present, int wait);
// A pass that has ended stays open for the next to go on in (see continues), as it does without the profile: its
// name waits here, and its command buffer is cut when something else begins.
static char prof_pending[96];
static void prof_name(char *name, const char *kind) { snprintf(name, 96, "%s %s", kind, ev_depth ? ev[ev_depth < 16 ? ev_depth - 1 : 15] : !strcmp(kind, "pass") ? pass_name : "-"); }
static void prof_cut_name(const char *name);
static void prof_flush(void) { if (prof == 1 && prof_pending[0]) { char n[96]; memcpy(n, prof_pending, 96); prof_pending[0] = 0; prof_cut_name(n); } }
static void prof_cut(const char *kind) {
    if (prof == 2 && X.cb) { rn_cmd_commit(nil, 0); return; }      // RT_RN_SPLIT=1: a command buffer each, for the guard to name
    if (prof <= 0) { if (X.cb && !pass_open && cb_ops >= 96) rn_cmd_commit(nil, 0); return; }
    prof_flush();
    char name[96]; prof_name(name, kind);
    prof_cut_name(name);
}
static void prof_cut_name(const char *name) {
    if (!X.cb) return;
    end_pass();
    NSArray *keep = X.chunks; NSString *nm = @(name);
    [X.cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        chunks_done(keep);
        pthread_mutex_lock(&prof_mu);
        int i = 0; const char *n = nm.UTF8String;
        if (b.error) { static _Atomic int k; if (k++ < 12) RN_LOG("the GPU reports an error for %s: %s\n", n, b.error.localizedDescription.UTF8String); }
        while (i < prof_n && strcmp(prof_t[i].name, n)) i++;
        if (i == prof_n && prof_n < 512) snprintf(prof_t[prof_n++].name, 96, "%s", n);
        if (i < 512) { prof_t[i].seconds += b.GPUEndTime - b.GPUStartTime; prof_t[i].n++; }
        pthread_mutex_unlock(&prof_mu);
    }];
    [X.cb commit]; cb_committed = cb_seq;
    [X.cb waitUntilCompleted];      // one at a time: the times of command buffers in flight together overlap
    X.last = X.cb;
    cb_open = 0; X.cb = nil; X.chunks = nil; X.chunk = nil;
}
static void prof_frame(void) {
    static uint64_t frame;
    if (prof < 0) prof = getenv("RT_RN_SPLIT") ? 2 : getenv("RT_RN_GPU_PROFILE") != NULL;
    if (prof != 1) return;
    frame++;
    { static int every = -1; if (every < 0) every = atoi(getenv("RT_RN_GPU_PROFILE"));
      if (every > 1 ? frame % (unsigned)every : frame != 250 && frame != 700) return; }
    pthread_mutex_lock(&prof_mu);
    double total = 0; for (int i = 0; i < prof_n; i++) total += prof_t[i].seconds;
    RN_LOG("GPU time by event, frame %llu: %.1f s in all\n", (unsigned long long)frame, total);
    { static uint64_t last; double f = (double)(frame - last), kind[3] = { 0, 0, 0 }; last = frame;      // a frame's share, by kind
      for (int i = 0; i < prof_n; i++) kind[!strncmp(prof_t[i].name, "pass", 4) ? 0 : !strncmp(prof_t[i].name, "dispatch", 8) ? 1 : 2] += prof_t[i].seconds;
      RN_LOG("  a frame: %.2f ms in render passes, %.2f ms in dispatches, %.2f ms in the rest (%d names)\n", kind[0] / f * 1e3, kind[1] / f * 1e3, kind[2] / f * 1e3, prof_n); }
    for (int k = 0; k < 100; k++) {
        int best = -1;
        for (int i = 0; i < prof_n; i++) if (prof_t[i].seconds > 0 && (best < 0 || prof_t[i].seconds > prof_t[best].seconds)) best = i;
        if (best < 0) break;
        RN_LOG("  %7.3f s  %6llu x  %s\n", prof_t[best].seconds, (unsigned long long)prof_t[best].n, prof_t[best].name);
        prof_t[best].seconds = 0;
    }
    prof_n = 0; memset(prof_t, 0, sizeof prof_t);
    pthread_mutex_unlock(&prof_mu);
}
// void RHIPushEvent(const TCHAR *Name, FColor Color) / RHIPopEvent()
static void ctx_PushEvent(CPU *c) {
    if (ev_depth < 16) { char *d = ev[ev_depth]; int i = 0; for (; i < 95; i++) { unsigned ch = rd16(A1 + 2 * i); if (!ch) break; d[i] = ch < 127 ? (char)ch : '?'; } d[i] = 0; }
    ev_depth++;
}
static void ctx_PopEvent(CPU *c) { if (ev_depth) ev_depth--; }

// ---- RT_RN_DUMP_PASSES=folder, RT_RN_DUMP_AT=seconds: every render target of one frame ----
// From the first frame that starts after that many seconds, each pass is run to its end and its colour and depth
// attachments are written as <order>_<pass name>_<attachment>.tga (width at most 1024), with the range of their
// values in the log.
#include <math.h>
static int dump_state = -1;      // 0 waiting, 1 armed, 2 this frame, 3 done
// the dumped frame's occlusion queries: each one's first box, how many boxes, and (when the GPU has run them) its count
static struct { float lo[3], hi[3]; uint32_t boxes, slot; uint64_t *counts; } dbg_q[1024]; static int dbg_nq;
void rn_gpu_wait(void);
// RT_RN_PICK=x,y (with RT_RN_DUMP_PASSES): in the dumped frame, which draws of the G-buffer passes cover that pixel.
// Each indexed draw there is drawn again, cut to the pixel, with the samples it writes counted.
static int pick_x = -2, pick_y; static id<MTLBuffer> pick_cur; static uint32_t pick_slot;
static int pick_live, pick_now; static double pick_last;      // RT_RN_PICK=centre: the middle of the picture, every three seconds
static struct { uint64_t *counts; uint32_t slot, n, inst, stride0; char vs[41], ps[41], pass[40]; } picks[4096]; static int npicks;
static void dump_picks(void) {
    if (!npicks) return;
    rn_gpu_wait();
    for (int i = 0; i < npicks; i++) if (picks[i].counts[picks[i].slot])
        RN_LOG("  pick: draw %d in %s covers it (%llu samples): %u indices, %u instances, vertex shader %s, pixel shader %s\n", i, picks[i].pass, (unsigned long long)picks[i].counts[picks[i].slot],
               picks[i].n, picks[i].inst, picks[i].vs, picks[i].ps);
    if (!pick_live) RN_LOG("  pick: %d draws tried\n", npicks);
    npicks = 0; pick_cur = nil;
}
static void dump_queries(void) {
    if (!dbg_nq) return;
    rn_gpu_wait();
    for (int i = 0; i < dbg_nq; i++)
        RN_LOG("  query %d: %u boxes, the first %g %g %g to %g %g %g (%g x %g x %g): %llu samples\n", i, dbg_q[i].boxes, dbg_q[i].lo[0], dbg_q[i].lo[1], dbg_q[i].lo[2],
               dbg_q[i].hi[0], dbg_q[i].hi[1], dbg_q[i].hi[2], dbg_q[i].hi[0] - dbg_q[i].lo[0], dbg_q[i].hi[1] - dbg_q[i].lo[1], dbg_q[i].hi[2] - dbg_q[i].lo[2],
               (unsigned long long)dbg_q[i].counts[dbg_q[i].slot]);
    dbg_nq = 0;
}
static const char *dump_dir; static double dump_at, dump_t0; static int dump_seq;
static struct { id<MTLTexture> t; unsigned level, slice; } dump_att[9];
static struct { id<MTLTexture> t; id<MTLBuffer> b; uint32_t offset, slot; } dump_in[48]; static int dump_nin;   // what the pass's pixel shaders read
static float half_float(uint16_t h) {
    int e = h >> 10 & 31, m = h & 1023; float v = e == 0 ? ldexpf(m, -24) : e == 31 ? (m ? NAN : INFINITY) : ldexpf(m + 1024, e - 25);
    return h & 0x8000 ? -v : v;
}
static float small_float(unsigned v, int mbits) { int e = v >> mbits, m = v & ((1 << mbits) - 1); return e == 0 ? ldexpf(m, -14 - mbits) : e == 31 ? INFINITY : ldexpf(m + (1 << mbits), e - 15 - mbits); }
static void dump_texture(id<MTLTexture> t, unsigned level, unsigned slice, const char *pass, int att) {
    MTLPixelFormat f = t.pixelFormat; int bpp = 0, depth = 0;
    switch (f) {
    case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB: case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB:
    case MTLPixelFormatRG11B10Float: case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatR32Float: case MTLPixelFormatRG16Float:
    case MTLPixelFormatR32Uint: case MTLPixelFormatRG16Unorm: bpp = 4; break;
    case MTLPixelFormatRGBA16Float: case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRG32Float: bpp = 8; break;
    case MTLPixelFormatRGBA32Float: bpp = 16; break;
    case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Uint: bpp = 1; break;
    case MTLPixelFormatRG8Unorm: case MTLPixelFormatR16Float: case MTLPixelFormatR16Unorm: bpp = 2; break;
    case MTLPixelFormatDepth32Float: case MTLPixelFormatDepth32Float_Stencil8: bpp = 4; depth = 1; break;
    case MTLPixelFormatDepth16Unorm: bpp = 2; depth = 1; break;
    default: break;
    }
    NSUInteger w = MAX(t.width >> level, 1), h = MAX(t.height >> level, 1);
    // block-compressed (BC1..BC7): per mip, how many blocks are all zero; and the blocks of the first mip no wider than 512, raw
    if (f >= MTLPixelFormatBC1_RGBA && f <= MTLPixelFormatBC7_RGBAUnorm_sRGB && t.sampleCount == 1 && t.textureType == MTLTextureType2D) {
        NSUInteger bs = f == MTLPixelFormatBC1_RGBA || f == MTLPixelFormatBC1_RGBA_sRGB || f == MTLPixelFormatBC4_RUnorm || f == MTLPixelFormatBC4_RSnorm ? 8 : 16; int wrote = 0;
        char line[600]; int k = 0;
        for (NSUInteger m = 0; m < t.mipmapLevelCount; m++) {
            NSUInteger mw = MAX(t.width >> m, 1), mh = MAX(t.height >> m, 1), bw = (mw + 3) / 4, bh = (mh + 3) / 4;
            id<MTLBuffer> bb = [dev() newBufferWithLength:bw * bh * bs options:MTLResourceStorageModeShared];
            id<MTLCommandBuffer> cb = [X.queue commandBuffer]; id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit copyFromTexture:t sourceSlice:0 sourceLevel:m sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(mw, mh, 1) toBuffer:bb destinationOffset:0
                destinationBytesPerRow:bw * bs destinationBytesPerImage:bw * bh * bs];
            [blit endEncoding]; [cb commit]; [cb waitUntilCompleted];
            const uint8_t *q = bb.contents; NSUInteger zero = 0;
            for (NSUInteger i = 0; i < bw * bh; i++) { int z = 1; for (NSUInteger j = 0; j < bs; j++) if (q[i * bs + j]) { z = 0; break; } zero += z; }
            if (k < 560) k += snprintf(line + k, sizeof line - k, " %lu:%lu/%lu", (unsigned long)m, (unsigned long)zero, (unsigned long)(bw * bh));
            if (!wrote && mw <= 512) { wrote = 1;
                char nm[96]; int kk = 0; for (const char *c = pass; *c && kk < 60; c++) nm[kk++] = (*c >= 'a' && *c <= 'z') || (*c >= 'A' && *c <= 'Z') || (*c >= '0' && *c <= '9') ? *c : '_'; nm[kk] = 0;
                char path[1200]; snprintf(path, sizeof path, "%s/%03d_%s_%d.bc_f%lu_%lux%lu.bin", dump_dir, dump_seq, nm, att, (unsigned long)f, (unsigned long)mw, (unsigned long)mh);
                FILE *fp = fopen(path, "wb"); if (fp) { fwrite(q, 1, bw * bh * bs, fp); fclose(fp); } }
        }
        RN_LOG("  %03d %s [%d]: %lux%lu format %lu, %lu mips; all-zero blocks by mip:%s\n", dump_seq, pass, att, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)f, (unsigned long)t.mipmapLevelCount, line);
        return;
    }
    if (!bpp || t.sampleCount > 1) { RN_LOG("  %03d %s [%d]: %lux%lu format %lu, %lu samples: not read\n", dump_seq, pass, att, (unsigned long)w, (unsigned long)h, (unsigned long)f, (unsigned long)t.sampleCount); return; }
    id<MTLBuffer> buf = [dev() newBufferWithLength:w * h * bpp options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [X.queue commandBuffer]; id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:t sourceSlice:t.textureType == MTLTextureType3D ? 0 : slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, t.textureType == MTLTextureType3D ? slice : 0)
               sourceSize:MTLSizeMake(w, h, 1) toBuffer:buf destinationOffset:0 destinationBytesPerRow:w * bpp destinationBytesPerImage:w * h * bpp
                  options:f == MTLPixelFormatDepth32Float_Stencil8 ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone];
    [blit endEncoding]; [cb commit]; [cb waitUntilCompleted];
    const uint8_t *src = buf.contents;
    NSUInteger step = (w + 1023) / 1024, ow = w / step, oh = h / step;
    uint8_t *out = malloc(18 + ow * oh * 4); memset(out, 0, 18);
    out[2] = 2; out[12] = ow & 255; out[13] = ow >> 8; out[14] = oh & 255; out[15] = oh >> 8; out[16] = 32; out[17] = 0x28;
    float lo[4] = { INFINITY, INFINITY, INFINITY, INFINITY }, hi[4] = { -INFINITY, -INFINITY, -INFINITY, -INFINITY }; double sum[4] = { 0 }; uint64_t nan = 0;
    for (NSUInteger y = 0; y < h; y++) for (NSUInteger x = 0; x < w; x++) {
        const uint8_t *p = src + (y * w + x) * bpp; float v[4] = { 0, 0, 0, 1 }; uint32_t u; uint16_t q[4];
        switch (f) {
        case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB: v[0] = p[2] / 255.f; v[1] = p[1] / 255.f; v[2] = p[0] / 255.f; v[3] = p[3] / 255.f; break;
        case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: for (int i = 0; i < 4; i++) v[i] = p[i] / 255.f; break;
        case MTLPixelFormatRG11B10Float: memcpy(&u, p, 4); v[0] = small_float(u & 0x7ff, 6); v[1] = small_float(u >> 11 & 0x7ff, 6); v[2] = small_float(u >> 22, 5); break;
        case MTLPixelFormatRGB10A2Unorm: memcpy(&u, p, 4); v[0] = (u & 1023) / 1023.f; v[1] = (u >> 10 & 1023) / 1023.f; v[2] = (u >> 20 & 1023) / 1023.f; v[3] = (u >> 30) / 3.f; break;
        case MTLPixelFormatR32Float: case MTLPixelFormatDepth32Float: case MTLPixelFormatDepth32Float_Stencil8: memcpy(&v[0], p, 4); v[1] = v[2] = v[0]; break;
        case MTLPixelFormatR32Uint: memcpy(&u, p, 4); v[0] = v[1] = v[2] = (float)u; break;
        case MTLPixelFormatRG16Float: memcpy(q, p, 4); v[0] = half_float(q[0]); v[1] = half_float(q[1]); break;
        case MTLPixelFormatRG16Unorm: memcpy(q, p, 4); v[0] = q[0] / 65535.f; v[1] = q[1] / 65535.f; break;
        case MTLPixelFormatRGBA16Float: memcpy(q, p, 8); for (int i = 0; i < 4; i++) v[i] = half_float(q[i]); break;
        case MTLPixelFormatRGBA16Unorm: memcpy(q, p, 8); for (int i = 0; i < 4; i++) v[i] = q[i] / 65535.f; break;
        case MTLPixelFormatRG32Float: memcpy(v, p, 8); break;
        case MTLPixelFormatRGBA32Float: memcpy(v, p, 16); break;
        case MTLPixelFormatR8Unorm: v[0] = v[1] = v[2] = p[0] / 255.f; break;
        case MTLPixelFormatR8Uint: v[0] = v[1] = v[2] = p[0]; break;
        case MTLPixelFormatRG8Unorm: v[0] = p[0] / 255.f; v[1] = p[1] / 255.f; break;
        case MTLPixelFormatR16Float: memcpy(q, p, 2); v[0] = v[1] = v[2] = half_float(q[0]); break;
        default: memcpy(q, p, 2); v[0] = v[1] = v[2] = q[0] / 65535.f; break;      // R16Unorm, Depth16Unorm
        }
        for (int i = 0; i < 4; i++) { if (isnan(v[i])) { nan++; continue; } if (v[i] < lo[i]) lo[i] = v[i]; if (v[i] > hi[i]) hi[i] = v[i]; if (isfinite(v[i])) sum[i] += v[i]; }
        if (x % step == 0 && y % step == 0 && x / step < ow && y / step < oh) {
            uint8_t *o = out + 18 + ((y / step) * ow + x / step) * 4;
            for (int i = 0; i < 3; i++) {
                float c = v[i]; if (!(c > 0)) c = 0;
                if (depth) c = c > 0 ? 0.15f + 0.85f * powf(c, 0.15f) : 0;      // reversed Z: far is 0, most values tiny
                else if (c > 1) c = 1;
                o[2 - i] = (uint8_t)(powf(c, f == MTLPixelFormatRGBA16Float || f == MTLPixelFormatRG11B10Float || f == MTLPixelFormatRGBA32Float ? 1 / 2.2f : 1) * 255 + 0.5f);
            }
            // the real alpha (GBufferB's shading model id, the shadow mask's subsurface shadow...): viewers show the
            // picture as transparent, a script reads it
            { float a = v[3]; if (!(a > 0)) a = 0; if (a > 1) a = 1; o[3] = (uint8_t)(a * 255 + 0.5f); }
        }
    }
    char nm[96]; int k = 0; for (const char *c = pass; *c && k < 60; c++) nm[k++] = (*c >= 'a' && *c <= 'z') || (*c >= 'A' && *c <= 'Z') || (*c >= '0' && *c <= '9') ? *c : '_'; nm[k] = 0;
    char path[1200]; snprintf(path, sizeof path, "%s/%03d_%s_%d.tga", dump_dir, dump_seq, nm, att);
    FILE *fp = fopen(path, "wb"); if (fp) { fwrite(out, 1, 18 + ow * oh * 4, fp); fclose(fp); }
    free(out);
    double n = (double)w * h;
    RN_LOG("  %03d %s [%d]: %lux%lu format %lu mip %u slice %u; r %g..%g mean %g, g %g..%g mean %g, b %g..%g mean %g, a %g..%g%s\n", dump_seq, pass, att,
           (unsigned long)w, (unsigned long)h, (unsigned long)f, level, slice, lo[0], hi[0], sum[0] / n, lo[1], hi[1], sum[1] / n, lo[2], hi[2], sum[2] / n, lo[3], hi[3], nan ? " (NaNs)" : "");
}
// RT_RN_WATCH_PASS=start of a pass name (with RT_RN_DUMP_PASSES): the first four times such a pass runs, in any frame,
// its targets are written (for a volume, slices 0 and the middle one)
static const char *watch; static int watch_n; static id<MTLBuffer> watch_vis;
static void watch_pass(void) {
    if (!watch || !dump_dir || watch_n >= 4 || strncmp(pass_name, watch, strlen(watch))) return;
    rn_cmd_commit(nil, 1);
    char nm[96]; snprintf(nm, sizeof nm, "watch%d_%.60s", watch_n, pass_name);
    if (watch_vis) RN_LOG("watched pass %s: %llu samples written\n", pass_name, (unsigned long long)*(uint64_t *)watch_vis.contents);
    int seq = dump_seq; dump_seq = 900 + watch_n;
    for (int i = 0; i < 9; i++) if (dump_att[i].t) {
        id<MTLTexture> t = dump_att[i].t;
        RN_LOG("watched pass %s [%d]: %lux%lux%lu type %lu, %lu draws so far\n", pass_name, i, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.depth, (unsigned long)t.textureType, (unsigned long)ndraws);
        dump_texture(t, dump_att[i].level, dump_att[i].slice, nm, i);
        if (t.textureType == MTLTextureType3D && t.depth > 1) dump_texture(t, dump_att[i].level, (unsigned)t.depth / 2, nm, 10 + i);
    }
    dump_seq = seq; watch_n++;
}
static void dump_pass(void) {
    watch_pass();
    if (dump_state != 2) return;
    rn_cmd_commit(nil, 1);
    for (int i = 0; i < 9; i++) if (dump_att[i].t) dump_texture(dump_att[i].t, dump_att[i].level, dump_att[i].slice, pass_name, i);
    for (int i = 0; i < 8; i++) if (dump_att[i].t && dump_att[i].t.textureType == MTLTextureType3D && dump_att[i].t.depth > 8)      // a volume: deeper slices too
        for (unsigned k = 1; k <= 3; k++) dump_texture(dump_att[i].t, dump_att[i].level, (unsigned)(dump_att[i].t.depth * k / 4), pass_name, 100 * (int)k + i);
    const char *want = getenv("RT_RN_DUMP_INPUTS");       // =start of a pass name (or several, with | between): those passes' pixel shader inputs too
    int wanted = 0;
    for (const char *q = want; q && *q && !wanted; ) { const char *e = strchr(q, '|'); size_t n = e ? (size_t)(e - q) : strlen(q);
        if (n && !strncmp(pass_name, q, n)) wanted = 1;
        q = e ? e + 1 : q + n; }
    if (wanted) for (int i = 0; i < dump_nin; i++) {
        char nm[96];
        if (dump_in[i].t) {
            id<MTLTexture> t = dump_in[i].t;
            RN_LOG("    input t%u: texture %lux%lux%lu, type %lu, format %lu, %lu mips\n", dump_in[i].slot, (unsigned long)t.width, (unsigned long)t.height,
                   (unsigned long)t.depth, (unsigned long)t.textureType, (unsigned long)t.pixelFormat, (unsigned long)t.mipmapLevelCount);
            snprintf(nm, sizeof nm, "%.40s_in_t%u", pass_name, dump_in[i].slot);
            if (t.textureType == MTLTextureType2D || t.textureType == MTLTextureType3D) dump_texture(t, 0, 0, nm, 0);
            if (t.textureType == MTLTextureType3D) for (unsigned k = 1; k <= 4; k++) dump_texture(t, 0, (unsigned)(t.depth * k / 4 - 1), nm, (int)(t.depth * k / 4 - 1));   // deeper slices of a volume
            if (t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray)       // a cube: its faces at the top mip, one at the last
                for (unsigned k = 0; k < 7; k++) dump_texture(t, k < 6 ? 0 : (unsigned)t.mipmapLevelCount - 1, k < 6 ? k : 0, nm, (int)k);
        } else if (dump_in[i].b) {
            float f[8] = { 0 }; NSUInteger len = dump_in[i].b.length - dump_in[i].offset;
            memcpy(f, (uint8_t *)dump_in[i].b.contents + dump_in[i].offset, len < 32 ? len : 32);
            RN_LOG("    input t%u: buffer of %lu bytes: %g %g %g %g %g %g %g %g\n", dump_in[i].slot, (unsigned long)len, f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7]);
        }
    }
    for (int i = 0; i < dump_nin; i++) { dump_in[i].t = nil; dump_in[i].b = nil; }
    dump_nin = 0;
    dump_seq++;
}
static void dump_frame(void) {
    if (dump_state < 0) {
        dump_dir = getenv("RT_RN_DUMP_PASSES"); const char *at = getenv("RT_RN_DUMP_AT");
        dump_at = at ? atof(at) : 30; dump_t0 = CACurrentMediaTime(); dump_state = dump_dir ? 0 : 3;
        watch = getenv("RT_RN_WATCH_PASS");
        if (dump_dir) { mkdir(dump_dir, 0755); if (getenv("RT_RN_DUMP_KEY")) RN_LOG("frame capture armed: F9 or \\ writes one frame's passes to %s\n", dump_dir); }
    }
    if (dump_state == 2) { dump_state = 3; RN_LOG("render targets of one frame: %d passes written to %s\n", dump_seq, dump_dir); dump_queries(); dump_picks(); }
    else if (dump_state == 0 && getenv("RT_RN_DUMP_KEY")) {     // RT_RN_DUMP_KEY=1: the frame after F9 is pressed (instead of a time)
        if (CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, 0x65) || CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, 0x2a)) { dump_state = 2; RN_LOG("render targets of one frame, on the key:\n"); }
    }
    else if (dump_state == 0 && !getenv("RT_RN_DUMP_ON") && CACurrentMediaTime() - dump_t0 >= dump_at) { dump_state = 2; RN_LOG("render targets of one frame, %.0f s in:\n", dump_at); }
}

// n bytes of this frame's scratch memory, zeroed: the CPU pointer and where the GPU sees it
static void *scratch(size_t n, id<MTLBuffer> *buf, size_t *off) {
    n = (n + 255) & ~(size_t)255;
    if (!X.chunk || X.chunk_used + n > X.chunk.length) {
        X.chunk = nil;
        if (n <= CHUNK) { pthread_mutex_lock(&chunk_mu); if (chunk_pool.count) { X.chunk = chunk_pool.lastObject; [chunk_pool removeLastObject]; } pthread_mutex_unlock(&chunk_mu); }
        if (!X.chunk) { X.chunk = [dev() newBufferWithLength:n > CHUNK ? n : CHUNK options:MTLResourceStorageModeShared]; rn_track((__bridge void *)X.chunk, 3); }
        [X.chunks addObject:X.chunk]; X.chunk_used = 0;
    }
    *buf = X.chunk; *off = X.chunk_used; X.chunk_used += n;
    void *p = (uint8_t *)X.chunk.contents + *off; memset(p, 0, n);
    return p;
}

// ---- render passes ----
static MTLLoadAction load_action(unsigned a) { return a == 2 ? MTLLoadActionClear : a == 1 ? MTLLoadActionLoad : MTLLoadActionDontCare; }
static MTLStoreAction store_action(unsigned a) { return a == 0 ? MTLStoreActionDontCare : MTLStoreActionStore; }   // resolves: not yet
// void RHIBeginRenderPass(const FRHIRenderPassInfo &InInfo, const TCHAR *InName)
static void prof_flush(void);
void rn_end_pass(void) { prof_flush(); end_pass(); }
// A pass that ends is left open: if the next one draws to the same attachments and loads them, it goes on in the same
// encoder. The engine draws its base and depth passes as many passes in a row on the same targets ("Parallel"), and
// on this GPU each new one would store the whole G-buffer and load it again.
static int same_target(MTLRenderPassAttachmentDescriptor *a, MTLRenderPassAttachmentDescriptor *b) {
    if (a.texture != b.texture) return 0;
    if (!a.texture) return 1;
    return a.level == b.level && a.slice == b.slice && a.depthPlane == b.depthPlane && a.loadAction == MTLLoadActionLoad && a.storeAction == b.storeAction;
}
static int continues(MTLRenderPassDescriptor *rp) {
    if (!X.enc || !X.open || !X.rp || rp.renderTargetArrayLength != X.rp.renderTargetArrayLength || rp.visibilityResultBuffer) return 0;
    for (int i = 0; i < 8; i++) if (!same_target(rp.colorAttachments[i], X.open.colorAttachments[i])) return 0;
    return same_target(rp.depthAttachment, X.open.depthAttachment) && same_target(rp.stencilAttachment, X.open.stencilAttachment);
}
// ---- occlusion queries ----
// A pass that announces queries gets a visibility buffer of its own (Metal writes a pass's buffer whole when the pass
// ends: two passes cannot share one); each query counts the samples drawn between its begin and end into 8 bytes of
// it. The buffers are a ring of 8 frames: a result asked for later than that reads "visible", as does a query the
// pass had no room for.
enum { VIS_RING = 8, VIS_PASSES = 8, VIS_QUERIES = 16384 };
static id<MTLBuffer> vis_ring[VIS_RING][VIS_PASSES]; static uint32_t vis_frame = 1, vis_next, vis_passes; static int vis_pass;   // vis_pass: the open pass's buffer + 1
static id<MTLBuffer> vis_buffer(void) {
    if (vis_passes >= VIS_PASSES) return nil;
    unsigned i = vis_frame % VIS_RING, k = vis_passes;
    if (!vis_ring[i][k]) vis_ring[i][k] = [dev() newBufferWithLength:8 * VIS_QUERIES options:MTLResourceStorageModeShared];
    return vis_ring[i][k];
}
void rn_query_begin(RnRes *q) {
    q->width = q->height = 0;
    if (!X.enc || !vis_pass || vis_next >= VIS_QUERIES) return;
    q->width = vis_frame; q->height = (uint32_t)(vis_pass - 1) << 16 | (vis_next + 1);
    [X.enc setVisibilityResultMode:MTLVisibilityResultModeCounting offset:8 * (NSUInteger)vis_next++];
    q_active = 1; q_draws = 0;
}
void rn_query_end(RnRes *q) {
    if (q_active && !q_draws) vis_stat[5]++;
    q_active = 0;
    if (X.enc && vis_pass && q->height) [X.enc setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
}
// the samples a finished query counted; 1 when it was not counted or its frame's buffer has been used again
uint64_t rn_query_result(RnRes *q) {
    static int off = -1; if (off < 0) off = getenv("RT_RN_NO_OCCLUSION") != NULL;     // every query answers "visible"
    id<MTLBuffer> b = q->height ? vis_ring[q->width % VIS_RING][q->height >> 16 & (VIS_PASSES - 1)] : nil;
    if (off || !b || vis_frame - q->width >= VIS_RING - 1) { vis_stat[2]++; return 1; }
    uint64_t n = ((uint64_t *)b.contents)[(q->height & 0xffff) - 1];
    vis_age[(vis_frame - q->width) & 7][n != 0]++;
    vis_stat[n != 0]++; if (n && n < 16) vis_stat[7]++;
    if (q->depth && (q->depth == 2) != (n != 0)) vis_stat[4]++;     // not as this query object answered last time
    q->depth = n ? 2 : 1;
    return n;
}
static void ctx_BeginRenderPass(CPU *c) {
    uint64_t info = A1;
    pass_open = 1;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    for (int i = 0; i < 9; i++) dump_att[i].t = nil;
    int any = 0; X.rt_w = X.rt_h = 0;
    for (int i = 0; i < 8; i++) {
        uint64_t e = info + RP_COLOR + 24 * i, tex = rd64(e);
        if (!tex) break;
        RnRes *r = rn_res_find(tex);
        if (!r || !r->obj) continue;
        id<MTLTexture> t = (__bridge id<MTLTexture>)r->obj;
        if (!(t.usage & MTLTextureUsageRenderTarget)) continue;
        unsigned action = rd8(e + 21), mip = rd8(e + 20); int slice = (int)rd32(e + 16);
        MTLRenderPassColorAttachmentDescriptor *a = rp.colorAttachments[i];
        a.texture = t; a.level = mip;
        if (slice > 0) { if (t.textureType == MTLTextureType3D) a.depthPlane = slice; else a.slice = slice; }
        if (slice < 0) {     // every slice: a geometry shader chooses (a pipeline without one writes the first)
            NSUInteger layers = t.textureType == MTLTextureType3D ? MAX(t.depth >> mip, 1) : t.textureType == MTLTextureTypeCube ? 6
                              : t.textureType == MTLTextureTypeCubeArray ? 6 * t.arrayLength : t.textureType == MTLTextureType2DArray ? t.arrayLength : 0;
            if (layers > 1 && (!rp.renderTargetArrayLength || layers < rp.renderTargetArrayLength)) rp.renderTargetArrayLength = layers;
        }
        a.loadAction = load_action(action >> 2); a.storeAction = store_action(action & 3);
        dump_att[i].t = t; dump_att[i].level = mip; dump_att[i].slice = slice > 0 ? (unsigned)slice : 0;
        float cv[4]; memcpy(cv, PTR(tex + TEX_CLEAR + 4), 16);
        a.clearColor = MTLClearColorMake(cv[0], cv[1], cv[2], cv[3]);
        if (!any) { X.rt_w = (uint32_t)t.width >> mip ? (uint32_t)t.width >> mip : 1; X.rt_h = (uint32_t)t.height >> mip ? (uint32_t)t.height >> mip : 1; }
        any = 1;
    }
    uint64_t dtex = rd64(info + RP_DEPTH);
    RnRes *dr = dtex ? rn_res_find(dtex) : NULL;
    if (dr && dr->obj) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)dr->obj;
        unsigned action = rd8(info + RP_DEPTH + 16);
        float depth; memcpy(&depth, PTR(dtex + TEX_CLEAR + 4), 4);
        if (t.pixelFormat != MTLPixelFormatX32_Stencil8) {
            rp.depthAttachment.texture = t; rp.depthAttachment.loadAction = load_action(action >> 6); rp.depthAttachment.storeAction = store_action(action >> 4 & 3);
            rp.depthAttachment.clearDepth = depth;
        }
        if (t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 || t.pixelFormat == MTLPixelFormatX32_Stencil8) {
            rp.stencilAttachment.texture = t; rp.stencilAttachment.loadAction = load_action(action >> 2 & 3); rp.stencilAttachment.storeAction = store_action(action & 3);
            rp.stencilAttachment.clearStencil = rd32(dtex + TEX_CLEAR + 8);
        }
        dump_att[8].t = t; dump_att[8].level = 0; dump_att[8].slice = 0;
        if (!any) { X.rt_w = (uint32_t)t.width; X.rt_h = (uint32_t)t.height; }
        any = 1;
    }
    if (!any) return;       // a pass with no attachment of ours (compute-only, or targets not on Metal yet)
    {   // the interface goes onto the back buffer in passes of its own: frame generation keeps the picture as it was before them
        extern int rn_framegen_wants(uint64_t tex); uint64_t tex0 = rd64(info + RP_COLOR);
        if (tex0 && rn_framegen_wants(tex0)) {
            char nm[64]; int i = 0; uint64_t np = A2;
            for (; np && i < 63; i++) { unsigned ch = rd16(np + 2 * i); if (!ch) break; nm[i] = ch < 127 ? (char)ch : '?'; }
            nm[i] = 0;
            extern void rn_framegen_pass(void *texture, const char *name, int load);
            end_pass();
            rn_framegen_pass((__bridge void *)rp.colorAttachments[0].texture, nm, rp.colorAttachments[0].loadAction == MTLLoadActionLoad);
        }
    }
    {   // RT_RN_DUMP_ON=<start of a pass name>[:width]: the dump begins at the first such pass (after RT_RN_DUMP_AT), not at a frame's start
        static const char *on; static int init; if (!init) { on = getenv("RT_RN_DUMP_ON"); init = 1; }
        if (on && dump_state == 0 && CACurrentMediaTime() - dump_t0 >= dump_at) {
            char nm[64]; int i = 0; uint64_t np = A2;
            for (; np && i < 63; i++) { unsigned ch = rd16(np + 2 * i); if (!ch) break; nm[i] = ch < 127 ? (char)ch : '?'; }
            nm[i] = 0;
            const char *colon = strchr(on, ':'); size_t len = colon ? (size_t)(colon - on) : strlen(on);
            if (!strncmp(nm, on, len) && (!colon || X.rt_w == (uint32_t)atoi(colon + 1))) { dump_state = 2; RN_LOG("render targets from a %s pass on:\n", nm); }
        }
    }
    // FRHIRenderPassInfo::NumOcclusionQueries: the pass counts samples for the engine's occlusion queries
    int queries = rd32(info + RP_NUM_QUERIES) != 0 && !watch;
    if (queries && !(rp.visibilityResultBuffer = vis_buffer())) queries = 0;
    int watched = 0;
    if (watch) {     // the watched pass also counts the samples its draws write
        char nm[64]; int i = 0; uint64_t np = A2;
        for (; np && i < 63; i++) { unsigned ch = rd16(np + 2 * i); if (!ch) break; nm[i] = ch < 127 ? (char)ch : '?'; }
        nm[i] = 0;
        if (!strncmp(nm, watch, strlen(watch))) {
            if (!watch_vis) watch_vis = [dev() newBufferWithLength:8 options:MTLResourceStorageModeShared];
            memset(watch_vis.contents, 0, 8); rp.visibilityResultBuffer = watch_vis; watched = 1;
        }
    }
    if (pick_x == -2) { const char *e = getenv("RT_RN_PICK"); if (e && !strcmp(e, "centre")) { pick_live = 1; pick_x = 0; } else if (!e || sscanf(e, "%d,%d", &pick_x, &pick_y) != 2) pick_x = -1; }
    pick_cur = nil;
    if (pick_live && pick_now) { pick_x = (int)X.rt_w / 2; pick_y = (int)X.rt_h / 2; }
    if (pick_x >= 0 && (pick_live ? pick_now : dump_state == 2) && !rp.visibilityResultBuffer && rp.depthAttachment.texture && rp.colorAttachments[3].texture) {
        rp.visibilityResultBuffer = pick_cur = [dev() newBufferWithLength:8 * 4096 options:MTLResourceStorageModeShared]; pick_slot = 0;
        static NSMutableArray *keep; if (!keep) keep = [NSMutableArray new]; [keep addObject:pick_cur];     // (the records point into them)
    }
    if (continues(rp)) { X.open = nil; nmerged++; prof_pending[0] = 0; }
    else {
    prof_flush();
    end_pass();
    X.enc = [rn_cmd() renderCommandEncoderWithDescriptor:rp]; enc_gen++;
    [X.enc setBlendColorRed:0 green:0 blue:0 alpha:RN_GBUFFER_ID_SCALE];      // for GBufferB's alpha (rn_pipeline.m); the engine sets no blend colour
    X.made = [rp copy];
    if (hud()) X.enc.label = @(pass_name);
    }
    if (watched) [X.enc setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0];
    vis_pass = queries ? (int)++vis_passes : 0; vis_next = 0; vis_stat[3] += queries;
    rp.visibilityResultBuffer = nil;
    X.rp = [rp copy];
    for (int i = 0; i < 8; i++) if (X.rp.colorAttachments[i].texture) X.rp.colorAttachments[i].loadAction = MTLLoadActionLoad;
    if (X.rp.depthAttachment.texture) X.rp.depthAttachment.loadAction = MTLLoadActionLoad;
    if (X.rp.stencilAttachment.texture) X.rp.stencilAttachment.loadAction = MTLLoadActionLoad;
    if (prof > 0 || dump_state == 2 || watch || geo_on) {      // the pass's name and size stand in for an event name
        char nm[64]; int i = 0; uint64_t np = A2;
        for (; np && i < 63; i++) { unsigned ch = rd16(np + 2 * i); if (!ch) break; nm[i] = ch < 127 ? (char)ch : '?'; }
        nm[i] = 0; int nc = 0; for (int k = 0; k < 8; k++) if (rp.colorAttachments[k].texture) nc++;
        snprintf(pass_name, sizeof pass_name, "%s %ux%u (%d colour%s)", nm, X.rt_w, X.rt_h, nc, rp.depthAttachment.texture ? ", depth" : "");
        { char t[24]; snprintf(t, sizeof t, "[%.20s]", nm); trace(t); }
    }
    X.pso = NULL; X.scissor_on = 0;
    X.viewport = (MTLViewport){ 0, 0, X.rt_w, X.rt_h, 0, 1 };
    npasses++;
}
static void ctx_EndRenderPass(CPU *c) {
    pass_open = 0;
    // a pass with occlusion queries ends its command buffer: their results are there as soon as the GPU has run it,
    // not when it has run the whole frame (see rn_cmd_wait)
    if (vis_pass && X.enc && prof <= 0 && !dump_dir && !watch && !getenv("RT_RN_WAIT_ALL")) { vis_pass = 0; rn_cmd_commit(nil, 0); return; }
    if (X.enc && prof <= 0 && !dump_dir && !watch && !hud_split() && !getenv("RT_RN_NO_MERGE")) { X.open = X.made; return; }     // left open (see continues)
    if (X.enc && prof == 1 && !vis_pass && !dump_dir && !watch && !getenv("RT_RN_NO_MERGE")) { X.open = X.made; prof_name(prof_pending, "pass"); return; }
    end_pass(); prof_cut("pass"); dump_pass();
}

// ---- state ----
static float argf(CPU *c, int n) { float f; if (n < 4) memcpy(&f, &c->xmm[n], 4); else { uint32_t v = (uint32_t)AN(n); memcpy(&f, &v, 4); } return f; }
// void RHISetViewport(float MinX, float MinY, float MinZ, float MaxX, float MaxY, float MaxZ)
static void ctx_SetViewport(CPU *c) {
    float x0 = argf(c, 1), y0 = argf(c, 2), z0 = argf(c, 3), x1 = argf(c, 4), y1 = argf(c, 5), z1 = argf(c, 6);
    X.viewport = (MTLViewport){ x0, y0, x1 - x0, y1 - y0, z0, z1 };
    X.scissor_on = 0;       // as in D3D: setting the viewport resets the scissor to it
    if (X.enc) [X.enc setViewport:X.viewport];
}
// void RHISetScissorRect(bool bEnable, uint32 MinX, uint32 MinY, uint32 MaxX, uint32 MaxY)
static void ctx_SetScissorRect(CPU *c) {
    X.scissor_on = (int)A1 & 1;
    uint32_t x0 = (uint32_t)A2, y0 = (uint32_t)A3, x1 = (uint32_t)AN(4), y1 = (uint32_t)AN(5);
    X.scissor = (MTLScissorRect){ x0, y0, x1 > x0 ? x1 - x0 : 0, y1 > y0 ? y1 - y0 : 0 };
}
// void RHISetStreamSource(uint32 StreamIndex, FRHIBuffer *VertexBuffer, uint32 Offset)
static void ctx_SetStreamSource(CPU *c) { if (A1 < 17) { X.streams[A1].buffer = A2; X.streams[A1].offset = (uint32_t)A3; } }
// The static uniform buffers go to the buffer indices of a shader whose layouts have a static slot, when its pipeline is set
static void apply_statics(uint64_t shader, Stage *s) {
    RnRes *r = shader ? rn_res_find(shader) : NULL;
    RnSrt *t = r ? r->srt : NULL;
    if (!t) return;
    for (unsigned i = 0; i < t->nhash && i < MAX_CB; i++) {
        unsigned slot = t->hash[i] ? rn_static_slot(t->hash[i]) : 255;
        if (slot < MAX_STATIC && X.statics[slot]) { s->ub[i] = X.statics[slot]; s->global_set[i] = 0; }
    }
}
// void RHISetGraphicsPipelineState(FRHIGraphicsPipelineState *, uint32 StencilRef, bool bApplyAdditionalState)
static void ctx_SetGraphicsPipelineState(CPU *c) {
    X.pso = rn_res_find(A1); X.stencil_ref = (uint32_t)A2;
    if (X.pso && (X.pso->kind != RN_RES_PIPELINE || ((RnPipeline *)X.pso->data)->cs)) X.pso = NULL;
    if (X.pso) { RnPipeline *pl = X.pso->data; apply_statics(pl->vs, &X.st[ST_VERTEX]); apply_statics(pl->ps, &X.st[ST_PIXEL]); apply_statics(pl->gs, &X.st[ST_GEOMETRY]); }
}
// void RHISetComputePipelineState(FRHIComputePipelineState *)
static void ctx_SetComputePipelineState(CPU *c) {
    X.cpso = rn_res_find(A1);
    if (X.cpso && (X.cpso->kind != RN_RES_PIPELINE || !((RnPipeline *)X.cpso->data)->cs)) X.cpso = NULL;
    if (X.cpso) apply_statics(((RnPipeline *)X.cpso->data)->cs, &X.st[ST_COMPUTE]);
}
// void RHISetStaticUniformBuffers(const FUniformBufferStaticBindings &): TArray<FUniformBufferStaticSlot, TInlineAllocator<8>>
// Slots (inline 0, heap 8), TArray<FRHIUniformBuffer *, TInlineAllocator<8>> UniformBuffers (inline 0x18, heap 0x58, count 0x60),
// as D3D11's implementation in the exe reads it
static void ctx_SetStaticUniformBuffers(CPU *c) {
    uint64_t b = A1, slots = rd64(b + 8) ? rd64(b + 8) : b, ubs = rd64(b + 0x58) ? rd64(b + 0x58) : b + 0x18; int32_t n = (int32_t)rd32(b + 0x60);
    memset(X.statics, 0, sizeof X.statics);
    for (int32_t i = 0; i < n && i < 64; i++) {
        unsigned slot = rd8(slots + i);
        if (slot < MAX_STATIC) X.statics[slot] = rd64(ubs + 8 * i);
    }
}
static void ctx_SetStencilRef(CPU *c) { X.stencil_ref = (uint32_t)A1; if (X.enc) [X.enc setStencilReferenceValue:X.stencil_ref]; }
// the stage a shader object belongs to: what the converter said it is
static Stage *stage_of(uint64_t shader) {
    RnRes *r = rn_res_find(shader);
    if (!r || r->kind != RN_RES_SHADER) return NULL;
    unsigned s = ((RnShader *)r->data)->stage;
    return s == IRShaderStageVertex ? &X.st[ST_VERTEX] : s == IRShaderStageFragment ? &X.st[ST_PIXEL] : s == IRShaderStageCompute ? &X.st[ST_COMPUTE]
         : s == IRShaderStageGeometry ? &X.st[ST_GEOMETRY] : NULL;
}
// void RHISetShaderTexture(FRHIxxxShader *, uint32 TextureIndex, FRHITexture *)
static void ctx_SetShaderTexture(CPU *c) { Stage *s = stage_of(A1); if (s && A2 < MAX_TEX) s->tex[A2] = A3; }
// void RHISetShaderResourceViewParameter(FRHIxxxShader *, uint32 SamplerIndex, FRHIShaderResourceView *): the same registers
// void RHISetUAVParameter(FRHIxxxShader *, uint32 UAVIndex, FRHIUnorderedAccessView * [, uint32 InitialCount])
static void ctx_SetUAVParameter(CPU *c) { Stage *s = stage_of(A1); if (s && A2 < MAX_UAV) s->uav[A2] = A3; }
// void RHISetShaderSampler(FRHIxxxShader *, uint32 SamplerIndex, FRHISamplerState *)
static void ctx_SetShaderSampler(CPU *c) { Stage *s = stage_of(A1); if (s && A2 < MAX_SAMP) s->samp[A2] = A3; }
// void RHISetShaderUniformBuffer(FRHIxxxShader *, uint32 BufferIndex, FRHIUniformBuffer *)
static int watching(void);
static void ctx_SetShaderUniformBuffer(CPU *c) { Stage *s = stage_of(A1);
    if (watching() && watch_n < 1) RN_LOG("    SetShaderUniformBuffer(stage %d, b%u, %llx)\n", s ? (int)(s - X.st) : -1, (unsigned)A2, (unsigned long long)A3);
    if (s && A2 < MAX_CB) { s->ub[A2] = A3; s->global_set[A2] = 0; } }
// void RHISetShaderParameter(FRHIxxxShader *, uint32 BufferIndex, uint32 BaseIndex, uint32 NumBytes, const void *NewValue):
// loose constants, written into the stage's copy of constant buffer BufferIndex
static void ctx_SetShaderParameter(CPU *c) {
    Stage *s = stage_of(A1);
    uint32_t buf = (uint32_t)A2, base = (uint32_t)A3, n = (uint32_t)AN(4);
    if (watching() && watch_n < 1) RN_LOG("    SetShaderParameter(stage %d, b%u, offset %u, %u bytes): %g ...\n", s ? (int)(s - X.st) : -1, buf, base, n, n >= 4 ? *(float *)PTR(AN(5)) : 0.f);
    if (!s || buf >= MAX_CB || (uint64_t)base + n > GLOBAL_CB_BYTES) return;
    if (!s->global[buf]) s->global[buf] = calloc(1, GLOBAL_CB_BYTES);
    memcpy(s->global[buf] + base, PTR(AN(5)), n);
    if (base + n > s->global_len[buf]) s->global_len[buf] = base + n;
    s->global_set[buf] = 1;
}

// A typed buffer view (Buffer<float4>, Buffer<uint>...) is read by the converted shader as a texture buffer: made once
static id<MTLTexture> rn_typed_view(RnBufferView *v, id<MTLBuffer> mb, int write) {
    if (!v->format) return nil;
    if (v->typed && ((__bridge id<MTLTexture>)v->typed).buffer != mb) { rn_release_later(v->typed); v->typed = NULL; }   // the buffer was renamed or transferred
    if (!v->typed) {
        MTLPixelFormat pf = (MTLPixelFormat)rn_metal_format(v->format, 0);
        uint64_t info = 0x147e077e0ull + 0x30ull * v->format; uint32_t bytes = rd32(info + 0x18);   // GPixelFormats[].BlockBytes
        if (!pf || !bytes || mb.length <= v->offset) return nil;
        NSUInteger n = (mb.length - v->offset) / bytes;
        MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:pf width:n ? n : 1
                                    resourceOptions:mb.resourceOptions usage:MTLTextureUsageShaderRead | (write ? MTLTextureUsageShaderWrite : 0)
                                          | (write && (pf == MTLPixelFormatR32Uint || pf == MTLPixelFormatR32Sint) ? MTLTextureUsageShaderAtomic : 0)];   // InterlockedAdd (skin cache tangents)
        id<MTLTexture> t = [mb newTextureWithDescriptor:d offset:v->offset bytesPerRow:(n ? n : 1) * bytes];
        if (!t) return nil;
        v->typed = (void *)CFBridgingRetain(t);
    }
    return (__bridge id<MTLTexture>)v->typed;
}

static int watching(void) { return watch && X.enc && !strncmp(pass_name, watch, strlen(watch)); }

// ---- draws ----
// The registers a shader takes from the uniform buffers bound to it: Unreal's SetResourcesFromTables
static void from_tables(RnSrt *t, Stage *s) {
    if (!t || !t->bits) return;
    for (unsigned b = 0; b < MAX_CB; b++) {
        if (!(t->bits >> b & 1)) continue;
        RnRes *ur = rn_res_find(s->ub[b]);
        if (!ur || ur->kind != RN_RES_UNIFORM) continue;
        RnUB *u = ur->data;
        const struct { uint32_t *map, n; uint64_t *to; unsigned max; } maps[4] = {
            { t->tex, t->ntex, s->tex, MAX_TEX }, { t->srv, t->nsrv, s->tex, MAX_TEX }, { t->samp, t->nsamp, s->samp, MAX_SAMP },
            { t->uav, t->nuav, s->uav, MAX_UAV } };
        for (int m = 0; m < 4; m++) {
            if (b >= maps[m].n) continue;
            uint32_t o = maps[m].map[b];
            for (; o && o < maps[m].n && maps[m].map[o] >> 24 == b; o++) {
                uint32_t res = maps[m].map[o] >> 8 & 0xffff, bind = maps[m].map[o] & 0xff;
                if (res < u->nres && bind < maps[m].max) maps[m].to[bind] = u->res[res];
            }
        }
    }
}
// tells the open encoder that the pass reads (or writes) a resource it reaches only through an argument buffer
// useResource holds for the rest of its encoder, and a scene's draws name the same few resources over and over: one
// that this encoder (enc_gen: counted up as each encoder is made) has been told of for the same stage is not told
// again. (An entry another resource lands on is simply told again.)
static struct { void *r; uint32_t gen, mask; } used[8192];
static void use(id<MTLResource> r, int kind, int write) {
    { uint32_t bit = 1u << (2 * (kind & 7) + (write != 0)) | (write ? 1u << (2 * (kind & 7)) : 0);
      unsigned h = (unsigned)(((uintptr_t)(__bridge void *)r >> 4) * 0x9E3779B97F4A7C15ull >> 51);
      if (used[h].r == (__bridge void *)r && used[h].gen == enc_gen) { if ((used[h].mask & bit) == bit) return; used[h].mask |= bit; }
      else { used[h].r = (__bridge void *)r; used[h].gen = enc_gen; used[h].mask = bit; } }
    MTLResourceUsage u = MTLResourceUsageRead | (write ? MTLResourceUsageWrite : 0);
    if (kind == ST_COMPUTE) [X.cenc useResource:r usage:u];
    else [X.enc useResource:r usage:u stages:kind == ST_PIXEL ? MTLRenderStageFragment : kind == ST_GEOMETRY ? MTLRenderStageMesh : kind == K_OBJECT ? MTLRenderStageObject : MTLRenderStageVertex];
}
static unsigned dbg_slot; static const char *dbg_shader = "";
static int dump_in_ok = 1;      // RT_RN_INPUTS_PS=<start of a pixel shader's hash>: RT_RN_DUMP_INPUTS keeps only that shader's inputs
// RT_RN_DUMP_CS=<part of a compute shader's name> (with RT_RN_DUMP_PASSES): in the dumped frame, the textures each
// such dispatch writes are read back after it, with their statistics in the log
static struct { id<MTLTexture> t; unsigned slot; int write; } dump_cs[24]; static int dump_ncs;
static struct { id<MTLBuffer> b; uint64_t off; unsigned slot, fmt; int write; } dump_cb[24]; static int dump_ncb;   // and the buffers
static int fix_lut;      // the dispatch being set up is OctahedralSolidAngleCS (see fix_solid_angles)
// a texture, a texture view or a buffer view into a table entry; 0 if the engine's object has nothing of ours
static int mfx_watch;   // FSR 3 itself upscales, and the frames between are MetalFX's: its depth, motion vectors and jitter are noted
static int mfx_on;      // MetalFX upscales in FSR 3's place (below, by the dispatches)
static int set_view(IRDescriptorTableEntry *e, uint64_t guest, int kind, int write) {
    RnRes *r = guest ? rn_res_find(guest) : NULL;
    // an FRHITextureReference (streamed textures are bound through one): the texture it stands for at the moment
    int ref = 0;
    if (!r && guest && rd64(guest) == GA_TEXTURE_REFERENCE_VTABLE && rd64(guest + TEXREF_TEXTURE)) { r = rn_res_find(rd64(guest + TEXREF_TEXTURE)); ref = 1; }
    if (!r) return 0;
    // FRHITexture::SetLastRenderTime, as the D3D RHIs do for each texture they bind: the streamer gives a texture that
    // no component it tracks uses (a decal's) its mips only while this says the texture was drawn with lately
    if (ref || r->kind == RN_RES_TEXTURE) {
        double now = (double)(float)*(double *)PTR(GA_APP_CURRENT_TIME), *last = (double *)PTR(guest + TEX_LAST_RENDER_TIME);
        if (*last != now) *last = now;
    }
    if ((r->kind == RN_RES_TEXTURE || r->kind == RN_RES_SRV || r->kind == RN_RES_UAV) && r->obj) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)r->obj;
        if (write && !(t.usage & MTLTextureUsageShaderWrite)) return 0;
        IRDescriptorTableSetTexture(e, t, 0, 0);
        use(t, kind, write);
        if (((dump_state == 2 && (write || getenv("RT_RN_DUMP_CS_INPUTS"))) || (fix_lut && write) || mfx_on || mfx_watch) && kind == ST_COMPUTE && dump_ncs < 24) { dump_cs[dump_ncs].t = t; dump_cs[dump_ncs].write = write; dump_cs[dump_ncs++].slot = dbg_slot; }
        if (dump_state == 2 && kind == ST_PIXEL && dump_nin < 48 && dump_in_ok) { dump_in[dump_nin].t = t; dump_in[dump_nin++].slot = dbg_slot; }
        return 1;
    }
    if (r->kind == RN_RES_SRV_BUFFER || r->kind == RN_RES_UAV_BUFFER) {
        RnBufferView *v = r->data; RnRes *br = rn_res_find(v->buffer);
        if (!br || br->kind != RN_RES_BUFFER || !br->obj) return 0;
        id<MTLBuffer> mb = (__bridge id<MTLBuffer>)br->obj;
        if (v->offset >= mb.length) return 0;
        IRBufferView bv = { .buffer = mb, .bufferOffset = v->offset, .bufferSize = mb.length - v->offset,
                            .textureBufferView = rn_typed_view(v, mb, r->kind == RN_RES_UAV_BUFFER), .textureViewOffsetInElements = 0,
                            .typedBuffer = v->format != 0 };
        IRDescriptorTableSetBufferView(e, &bv);
        use(mb, kind, write);
        if (dump_state == 2 && kind == ST_PIXEL && dump_nin < 48 && dump_in_ok) { dump_in[dump_nin].b = mb; dump_in[dump_nin].offset = v->offset; dump_in[dump_nin++].slot = dbg_slot; }
        if (bv.textureBufferView) use(bv.textureBufferView, kind, write);
        if (dump_state == 2 && kind == ST_COMPUTE && dump_ncb < 24 && getenv("RT_RN_DUMP_CS")) { dump_cb[dump_ncb].b = mb; dump_cb[dump_ncb].off = v->offset; dump_cb[dump_ncb].fmt = v->format; dump_cb[dump_ncb].write = write; dump_cb[dump_ncb++].slot = dbg_slot; }
        return 1;
    }
    return 0;
}
// D3D12's root signatures carry six static samplers the engine never binds (D3D12RootSignature.cpp, D3DCommon.ush:
// registers s0 to s5 of space 1000): point, bilinear and trilinear, each wrapping and clamping. Lumen's shaders
// sample through them.
static id<MTLSamplerState> static_sampler(unsigned i) {
    static id<MTLSamplerState> made[6];
    if (!made[i]) {
        MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
        d.minFilter = d.magFilter = i >= 2 ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        d.mipFilter = i >= 4 ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
        d.sAddressMode = d.tAddressMode = d.rAddressMode = i & 1 ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeRepeat;
        d.supportArgumentBuffers = YES;
        made[i] = [dev() newSamplerStateWithDescriptor:d];
    }
    return made[i];
}
// Writes a stage's argument buffer from the engine's bindings and binds it. kind: ST_VERTEX, ST_PIXEL or ST_COMPUTE.
static void bind_stage(RnShader *sh, RnSrt *srt, Stage *s, int kind) {
    if (!sh->args_size) return;
    from_tables(srt, s);
    id<MTLBuffer> buf; size_t off;
    IRDescriptorTableEntry *table = scratch(sh->args_size, &buf, &off);
    for (uint32_t i = 0; i < sh->nres; i++) {
        IRDescriptorTableEntry *e = (IRDescriptorTableEntry *)((uint8_t *)table + sh->res[i].offset);
        unsigned slot = sh->res[i].slot;
        dbg_slot = slot;
        switch (sh->res[i].type) {
        case IRResourceTypeCBV:
            if (slot < MAX_CB && s->global_set[slot]) {      // loose constants: this draw's copy
                id<MTLBuffer> gb; size_t go;
                // as far as the engine has ever written them (a few hundred bytes; the rest of the 256 it rounds to is zero)
                uint32_t gl = s->global_len[slot] < GLOBAL_CB_BYTES / 16 ? s->global_len[slot] : GLOBAL_CB_BYTES / 16;
                float *gc = scratch(gl ? gl : 16, &gb, &go);
                memcpy(gc, s->global[slot], gl);
                IRDescriptorTableSetBuffer(e, gb.gpuAddress + go, 0);
            } else {
                RnRes *r = slot < MAX_CB ? rn_res_find(s->ub[slot]) : NULL;
                if (r && r->kind == RN_RES_UNIFORM && r->obj) { IRDescriptorTableSetBuffer(e, ((__bridge id<MTLBuffer>)r->obj).gpuAddress, 0); use((__bridge id<MTLBuffer>)r->obj, kind, 0); }
                else { IRDescriptorTableSetBuffer(e, X.zeros.gpuAddress, 0); nmissing++; miss_kind[0]++; }
            }
            break;
        case IRResourceTypeSRV:
            if (slot >= MAX_TEX || !set_view(e, s->tex[slot], kind, 0)) {
                nmissing++; miss_kind[1]++;
                uint64_t g = slot < MAX_TEX ? s->tex[slot] : 0; RnRes *r = g ? rn_res_find(g) : NULL;
                miss_why[!g ? 0 : !r ? 1 : 2]++;
                static _Atomic int logged;
                if (g && logged++ < 12) RN_LOG("view not bound: register t%u of a %s shader holds %llx (vtable %llx), %s\n", slot,
                    kind == ST_COMPUTE ? "compute" : kind == ST_PIXEL ? "pixel" : "vertex", (unsigned long long)g, (unsigned long long)rd64(g),
                    !r ? "an object with nothing of ours" : r->kind == RN_RES_TEXTURE ? "a texture without a Metal texture" : "one of ours that cannot be bound");
            }
            break;
        case IRResourceTypeUAV: if (slot >= MAX_UAV || !set_view(e, s->uav[slot], kind, 1)) { nmissing++; miss_kind[2]++; } break;
        case IRResourceTypeSampler: {
            if (sh->res[i].space == 232 && slot < 6) { IRDescriptorTableSetSampler(e, static_sampler(slot), 0); break; }   // (space 1000, as kept in a byte)
            RnRes *r = slot < MAX_SAMP ? rn_res_find(s->samp[slot]) : NULL;
            if (r && r->kind == RN_RES_SAMPLER) IRDescriptorTableSetSampler(e, (__bridge id<MTLSamplerState>)r->obj, 0);
            else {
                nmissing++; miss_kind[3]++;
                static _Atomic int logged; uint64_t g = slot < MAX_SAMP ? s->samp[slot] : 0;
                static char seen[64][16]; static int nseen; int known = 0; char key[16]; snprintf(key, sizeof key, "%.10s%u%d", kind == ST_COMPUTE ? dbg_shader : "px", slot, kind);
                for (int q = 0; q < nseen; q++) if (!strcmp(seen[q], key)) known = 1;
                if (!known && nseen < 64) { strcpy(seen[nseen++], key); logged = 0; } else logged = 99;
                if (logged < 16 && srt) {     // where the resource tables say it comes from
                    int found = 0;
                    for (unsigned b = 0; b < MAX_CB && b < srt->nsamp; b++) {
                        uint32_t o = srt->samp[b];
                        for (; o && o < srt->nsamp && srt->samp[o] >> 24 == b; o++) if ((srt->samp[o] & 0xff) == slot) {
                            RnRes *ur = rn_res_find(s->ub[b]); RnUB *u = ur && ur->kind == RN_RES_UNIFORM ? ur->data : NULL; uint32_t res = srt->samp[o] >> 8 & 0xffff;
                            RN_LOG("  s%u comes from uniform buffer %u (%s the shader's tables: bits %x), resource %u: buffer %llx, %s, %u resources, value %llx\n", slot, b,
                                   srt->bits >> b & 1 ? "in" : "NOT in", (unsigned)srt->bits, res, (unsigned long long)s->ub[b], !s->ub[b] ? "none bound" : !u ? "not one of ours" : "ours",
                                   u ? u->nres : 0, (unsigned long long)(u && res < u->nres ? u->res[res] : 0));
                            found = 1;
                        }
                    }
                    if (!found) RN_LOG("  s%u is in no resource table of the shader (%u sampler table words)\n", slot, srt->nsamp);
                }
                if (logged++ < 16) RN_LOG("sampler not bound: register s%u of %s shader %.12s %s holds %llx (vtable %llx), %s\n", slot,
                    kind == ST_COMPUTE ? "compute" : kind == ST_PIXEL ? "pixel" : "another", kind == ST_COMPUTE ? dbg_shader : "", sh->entry, (unsigned long long)g,
                    (unsigned long long)(g ? rd64(g) : 0), !g ? "nothing" : r ? "one of ours that is not a sampler" : "an object with nothing of ours");
            }
            break; }
        default: nmissing++; break;
        }
    }
    if (dump_state == 2 && kind == ST_COMPUTE && getenv("RT_RN_DUMP_CS_INPUTS") && getenv("RT_RN_DUMP_CS") && strstr(sh->entry, getenv("RT_RN_DUMP_CS"))) {
        for (uint32_t i = 0; i < sh->nres; i++) { uint64_t *q = (uint64_t *)((uint8_t *)table + sh->res[i].offset);
            RN_LOG("    argument %u: type %u space %u slot %u at %u: %llx %llx %llx\n", i, sh->res[i].type, sh->res[i].space, sh->res[i].slot, sh->res[i].offset,
                   (unsigned long long)q[0], (unsigned long long)q[1], (unsigned long long)q[2]); }
        RN_LOG("    argument buffer of %u bytes\n", sh->args_size);
    }
    if (kind == ST_COMPUTE) [X.cenc setBuffer:buf offset:off atIndex:ARGS];
    else if (kind == ST_PIXEL) [X.enc setFragmentBuffer:buf offset:off atIndex:ARGS];
    else if (kind == ST_GEOMETRY) [X.enc setMeshBuffer:buf offset:off atIndex:ARGS];
    else if (kind == K_OBJECT) [X.enc setObjectBuffer:buf offset:off atIndex:ARGS];
    else [X.enc setVertexBuffer:buf offset:off atIndex:ARGS];
}
// everything a draw needs on the encoder; 0 if this draw cannot be made yet
static int prepare(void) {
    if (dump_state == 2) { RnPipeline *q = X.pso ? X.pso->data : NULL; RnRes *qp = q && q->ps ? rn_res_find(q->ps) : NULL; static char last[48]; char now[96]; snprintf(now, sizeof now, "%s|%s", pass_name, qp ? qp->name : "none");
        if (strncmp(last, now, 47)) { RN_LOG("  draw in %s: pixel shader %.40s\n", pass_name, qp ? qp->name : "none"); snprintf(last, 48, "%s", now); } }
    { static const char *only; static int init; if (!init) { only = getenv("RT_RN_INPUTS_PS"); init = 1; }
      if (only) { RnPipeline *q = X.pso ? X.pso->data : NULL; RnRes *qp = q && q->ps ? rn_res_find(q->ps) : NULL; dump_in_ok = qp && !strncmp(qp->name, only, strlen(only)); } }
    if (watch && !strncmp(pass_name, watch, strlen(watch))) {
        RnPipeline *p = X.pso ? X.pso->data : NULL;
        RN_LOG("  draw in %s: encoder %d, pipeline %s, geometry shader %llx (%s), primitive %u, viewport %g,%g %gx%g, layers %lu\n", pass_name, X.enc != nil,
               !X.pso ? "none of ours" : X.pso->obj ? "built" : "not built", p ? (unsigned long long)p->gs : 0, p && p->geo ? "mesh pipeline" : "none", p ? p->primitive : 0,
               X.viewport.originX, X.viewport.originY, X.viewport.width, X.viewport.height, (unsigned long)X.rp.renderTargetArrayLength);
    }
    // A copy in the middle of a pass (a buffer's new contents, rn_buffer.m; a texture upload) ended its encoder: the
    // pass goes on in a new one, loading what it stored. (A pass with occlusion queries loses those that follow.)
    if (!X.enc && X.rp && pass_open) {
        nflush[1]++;
        end_pass();         // (a dispatch in the middle of the pass left its compute encoder open)
        X.enc = [rn_cmd() renderCommandEncoderWithDescriptor:X.rp]; enc_gen++;
        [X.enc setBlendColorRed:0 green:0 blue:0 alpha:RN_GBUFFER_ID_SCALE];
        if (hud()) X.enc.label = @(pass_name);
    }
    if (!X.enc || !X.pso || !X.pso->obj) { nskipped++; return 0; }
    RnPipeline *pl = X.pso->data;
    RnRes *vs = rn_res_find(pl->vs), *ps = pl->ps ? rn_res_find(pl->ps) : NULL;
    if (!vs) { nskipped++; return 0; }
    // state the encoder already has from its last draw is not set again
    static struct { uint32_t gen; void *pso, *ds; const void *rs; uint32_t stencil; int have_vp; MTLViewport vp; MTLScissorRect sc; } was;
    static int flip_init, flip_on; if (!flip_init) { flip_on = getenv("RT_RN_FLIP_VS") != NULL; flip_init = 1; }
    if (was.gen != enc_gen) { memset(&was, 0, sizeof was); was.gen = enc_gen; was.stencil = ~0u; }
    if (was.pso != X.pso->obj) { [X.enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)X.pso->obj]; was.pso = X.pso->obj; }
    RnRes *ds = rn_res_find(pl->depth_stencil), *rs = rn_res_find(pl->rasterizer);
    if (ds && ds->obj && was.ds != ds->obj) { [X.enc setDepthStencilState:(__bridge id<MTLDepthStencilState>)ds->obj]; was.ds = ds->obj; }
    if (was.stencil != X.stencil_ref) { [X.enc setStencilReferenceValue:X.stencil_ref]; was.stencil = X.stencil_ref; }
    if (rs && (flip_on || was.rs != rs->data)) {
        was.rs = rs->data;   // FRasterizerStateInitializerRHI: FillMode, CullMode, DepthBias, SlopeScaleDepthBias, DepthClipMode
        const uint8_t *r = rs->data; float bias, slope; memcpy(&bias, r + 4, 4); memcpy(&slope, r + 8, 4);
        // Unreal's D3D RHIs take counter-clockwise as the front face: CM_CW culls the back, CM_CCW the front
        [X.enc setFrontFacingWinding:MTLWindingCounterClockwise];
        [X.enc setCullMode:r[1] == 1 ? MTLCullModeBack : r[1] == 2 ? MTLCullModeFront : MTLCullModeNone];
        // RT_RN_FLIP_VS=<start of a vertex shader's hash>: its draws with the culling reversed (a test for inside-out geometry)
        { static const char *flip; static int init; if (!init) { flip = getenv("RT_RN_FLIP_VS"); init = 1; }
          // (and every other draw from the same vertex buffers: the depth prepass, velocities, shadows)
          static uint64_t fb[16]; static int nfb; int hit = 0; uint64_t b0 = X.streams[0].buffer;
          if (flip && !strncmp(vs->name, flip, strlen(flip))) { hit = 1; int known = 0; for (int i = 0; i < nfb; i++) if (fb[i] == b0) known = 1;
              if (!known && b0) { fb[nfb % 16] = b0; nfb++; if (nfb > 16) nfb = 16; } }
          for (int i = 0; flip && !hit && b0 && i < nfb && i < 16; i++) if (fb[i] == b0) hit = 1;
          if (hit) [X.enc setCullMode:r[1] == 1 ? MTLCullModeFront : r[1] == 2 ? MTLCullModeBack : MTLCullModeNone]; }
        [X.enc setTriangleFillMode:r[0] == 2 ? MTLTriangleFillModeFill : MTLTriangleFillModeLines];
        [X.enc setDepthBias:bias * 16777216.0f slopeScale:slope clamp:0];   // D3D's bias is in units of the depth buffer's smallest step
        [X.enc setDepthClipMode:r[12] ? MTLDepthClipModeClamp : MTLDepthClipModeClip];
    }
    if (!was.have_vp || memcmp(&was.vp, &X.viewport, sizeof was.vp)) { [X.enc setViewport:X.viewport]; was.vp = X.viewport; }
    MTLScissorRect sc = { 0, 0, X.rt_w, X.rt_h };
    if (X.scissor_on) {
        sc = X.scissor;
        if (sc.x > X.rt_w) sc.x = X.rt_w;
        if (sc.y > X.rt_h) sc.y = X.rt_h;
        if (sc.x + sc.width > X.rt_w) sc.width = X.rt_w - sc.x;
        if (sc.y + sc.height > X.rt_h) sc.height = X.rt_h - sc.y;
    }
    // RT_RN_GB_TEST=1 (a measurement): the base pass's draws are cut to one pixel, which leaves its vertex work
    { static int t = -1; if (t < 0) t = getenv("RT_RN_GB_TEST") ? atoi(getenv("RT_RN_GB_TEST")) : 0;
      if (t == 1 && X.rp.colorAttachments[4].texture) sc = (MTLScissorRect){ 0, 0, 1, 1 }; }
    if (!was.have_vp || memcmp(&was.sc, &sc, sizeof sc)) { [X.enc setScissorRect:sc]; was.sc = sc; }
    was.have_vp = 1;
    // RT_RN_LOG_DRAWS=<part of a pass's name> (with a frame dump): each draw of such passes in the dumped frame, with its state
    if (dump_state == 2) { static const char *want; static int init; if (!init) { want = getenv("RT_RN_LOG_DRAWS"); init = 1; }
        if (want && strstr(pass_name, want)) { char hex[80] = ""; const uint8_t *dd = ds ? ds->data : NULL, *rr = rs ? rs->data : NULL;
            for (int i = 0; dd && i < 28; i++) snprintf(hex + 2 * i, 3, "%02x", dd[i]);
            RN_LOG("  draw in %.24s: vs %.12s ps %.12s, cull %d, depth-stencil %s (%s), stencil ref %u, viewport %g,%g %gx%g z %g..%g, scissor %s %lu,%lu %lux%lu\n", pass_name, vs->name, ps ? ps->name : "none",
                   rr ? rr[1] : -1, hex, ds && ds->obj ? "built" : "none", X.stencil_ref, X.viewport.originX, X.viewport.originY, X.viewport.width, X.viewport.height, X.viewport.znear, X.viewport.zfar,
                   X.scissor_on ? "on" : "off", (unsigned long)sc.x, (unsigned long)sc.y, (unsigned long)sc.width, (unsigned long)sc.height); 
            Stage *vst = &X.st[ST_VERTEX]; char line[900]; int k = 0;
            if (vst->global[0]) { const float *f = (const float *)vst->global[0]; for (int i = 0; i < 40; i++) k += snprintf(line + k, sizeof line - k, "%g ", f[i]);
                RN_LOG("    vs loose constants (%s): %s\n", vst->global_set[0] ? "set" : "not set for this pipeline", line); }
            for (int b = 0; b < 3; b++) { RnRes *ur = rn_res_find(vst->ub[b]); const float *f = ur && ur->kind == RN_RES_UNIFORM && ur->obj ? (const float *)[(__bridge id<MTLBuffer>)ur->obj contents] : NULL;
                if (f) { k = 0; for (int i = 0; i < 16; i++) k += snprintf(line + k, sizeof line - k, "%g ", f[i]); RN_LOG("    vs uniform buffer %d: %s\n", b, line); } }
            Stage *pst = &X.st[ST_PIXEL];
            if (ps && pst->global[0]) { const float *f = (const float *)pst->global[0]; k = 0; for (int i = 0; i < 64; i++) k += snprintf(line + k, sizeof line - k, "%g ", f[i]);
                RN_LOG("    ps loose constants (%s): %s\n", pst->global_set[0] ? "set" : "not set for this pipeline", line);
                k = 0; for (int i = 176; i < 192; i++) k += snprintf(line + k, sizeof line - k, "%g/%d ", f[i], ((const int32_t *)f)[i]);
                RN_LOG("    ps loose constants 176..191 (float/int): %s\n", line); }
            for (int b = 0; ps && b < 3; b++) { RnRes *ur = rn_res_find(pst->ub[b]); id<MTLBuffer> mb = ur && ur->kind == RN_RES_UNIFORM && ur->obj ? (__bridge id<MTLBuffer>)ur->obj : nil;
                const float *f = mb ? (const float *)[mb contents] : NULL; int nf = mb ? (int)(mb.length / 4) : 0; if (nf > 64) nf = 64;
                if (f) { k = 0; for (int i = 0; i < nf; i++) k += snprintf(line + k, sizeof line - k, "%g ", f[i]); RN_LOG("    ps uniform buffer %d (%lu bytes): %s\n", b, (unsigned long)mb.length, line); } }
        } }
    if (pl->geo) {      // the object stage fetches vertices itself, from a table of the streams
        id<MTLBuffer> tb; size_t to;
        IRRuntimeVertexBuffer *vb = scratch(sizeof(IRRuntimeVertexBuffers), &tb, &to);
        for (int i = 0; i < 17; i++) {
            RnRes *b = X.streams[i].buffer ? rn_res_find(X.streams[i].buffer) : NULL;
            // (a stream left set by an earlier draw can name a buffer since released, its address now another object's)
            if (!b || b->kind != RN_RES_BUFFER || !b->obj) continue;
            id<MTLBuffer> mb = (__bridge id<MTLBuffer>)b->obj;
            if (X.streams[i].offset >= mb.length) continue;
            vb[i] = (IRRuntimeVertexBuffer){ mb.gpuAddress + X.streams[i].offset, (uint32_t)(mb.length - X.streams[i].offset), pl->geo->stride[i] };
            [X.enc useResource:mb usage:MTLResourceUsageRead stages:MTLRenderStageObject];
        }
        vb[17] = (IRRuntimeVertexBuffer){ X.zeros.gpuAddress, 16, 0 };      // inputs the declaration does not have
        [X.enc useResource:X.zeros usage:MTLResourceUsageRead stages:MTLRenderStageObject];
        [X.enc setObjectBuffer:tb offset:to atIndex:kIRVertexBufferBindPoint];
        RnRes *gs = rn_res_find(pl->gs);
        bind_stage(&pl->geo->vs, vs->srt, &X.st[ST_VERTEX], K_OBJECT);
        bind_stage(&pl->geo->gs, gs ? gs->srt : NULL, &X.st[ST_GEOMETRY], ST_GEOMETRY);
        if (watch && ps && !strncmp(pass_name, watch, strlen(watch))) {
            RnShader *psh = ps->data; Stage *st = &X.st[ST_PIXEL];
            { RnRes *g2 = rn_res_find(pl->gs); RN_LOG("    shaders: vs %s, gs %s, ps %s\n", vs->name, g2 ? g2->name : "", ps->name); }
            for (uint32_t i = 0; i < psh->nres; i++) {
                unsigned slot = psh->res[i].slot, type = psh->res[i].type;
                if (type == IRResourceTypeCBV && slot < MAX_CB) {
                    char line[700] = ""; int k = 0; const float *f = (const float *)st->global[slot];
                    if (f && st->global_set[slot] && watch_n < 1) for (int row = 0; row < 42; row++) {
                        const uint32_t *u = (const uint32_t *)f + 4 * row;
                        RN_LOG("      +%3d: %12g %12g %12g %12g   (%08x %08x %08x %08x)\n", 16 * row, f[4 * row], f[4 * row + 1], f[4 * row + 2], f[4 * row + 3], u[0], u[1], u[2], u[3]);
                    }
                    for (int j = 0; f && j < 48 && k < 680; j++) k += snprintf(line + k, sizeof line - k, "%g ", f[j]);
                    RN_LOG("    pixel shader b%u: %s, uniform buffer %llx: %s\n", slot, st->global_set[slot] ? "loose constants" : "no loose constants", (unsigned long long)st->ub[slot], line);
                    RnRes *ur = rn_res_find(st->ub[slot]);
                    if (ur && ur->kind == RN_RES_UNIFORM) {
                        uint64_t layout = ((RnUB *)ur->data)->layout, np = rd64(layout + 0x10); char name[64] = ""; k = 0;
                        for (int j = 0; np && j < 63; j++) { unsigned ch = rd16(np + 2 * j); if (!ch) break; name[j] = (char)ch; name[j + 1] = 0; }
                        const float *u = ur->obj ? (const float *)((__bridge id<MTLBuffer>)ur->obj).contents : NULL; NSUInteger len = ur->obj ? ((__bridge id<MTLBuffer>)ur->obj).length / 4 : 0;
                        line[0] = 0; for (NSUInteger j = 0; u && j < 24 && j < len && k < 680; j++) k += snprintf(line + k, sizeof line - k, "%g ", u[j]);
                        RN_LOG("      that uniform buffer: \"%s\", %lu bytes: %s\n", name, (unsigned long)len * 4, line);
                    } else RN_LOG("      that uniform buffer is not one of ours\n");
                } else RN_LOG("    pixel shader %s%u: %llx\n", type == IRResourceTypeSRV ? "t" : type == IRResourceTypeSampler ? "s" : "u", slot,
                              (unsigned long long)(type == IRResourceTypeSRV && slot < MAX_TEX ? st->tex[slot] : type == IRResourceTypeSampler && slot < MAX_SAMP ? st->samp[slot] : 0));
            }
        }
        if (ps) bind_stage(ps->data, ps->srt, &X.st[ST_PIXEL], ST_PIXEL);
        return 1;
    }
    for (int i = 0; i < 17; i++) {
        RnRes *b = X.streams[i].buffer ? rn_res_find(X.streams[i].buffer) : NULL;
        if (b && b->kind == RN_RES_BUFFER && b->obj) [X.enc setVertexBuffer:(__bridge id<MTLBuffer>)b->obj offset:X.streams[i].offset atIndex:VERTEX_BUFFER0 + i];
    }
    [X.enc setVertexBuffer:X.zeros offset:0 atIndex:ZERO_BUFFER];
    bind_stage(vs->data, vs->srt, &X.st[ST_VERTEX], ST_VERTEX);
    if (ps) bind_stage(ps->data, ps->srt, &X.st[ST_PIXEL], ST_PIXEL);
    return 1;
}
static MTLPrimitiveType primitive(unsigned prims, uint32_t *count) {   // EPrimitiveType of the bound pipeline
    switch (((RnPipeline *)X.pso->data)->primitive) {
    case 1: *count = prims + 2; return MTLPrimitiveTypeTriangleStrip;
    case 2: *count = prims * 2; return MTLPrimitiveTypeLine;
    case 4: *count = prims; return MTLPrimitiveTypePoint;
    default: *count = prims * 3; return MTLPrimitiveTypeTriangle;
    }
}
// A pipeline with a geometry shader is a mesh pipeline (rn_geometry.m): its draws go through the converter's helpers
static RnGeo *geo(void) { return X.pso && X.pso->obj ? ((RnPipeline *)X.pso->data)->geo : NULL; }
// A draw through a geometry emulation pipeline. As the converter's runtime header does it (IRRuntimeDraw...GeometryEmulation),
// but that puts the draw's instance count where the geometry shader's own instance count belongs (as its tessellation
// helpers do not), and every instance then comes out as many times as there are instances.
static void geo_draw(RnGeo *g, IRRuntimePrimitiveType prim, id<MTLBuffer> ib, MTLIndexType it, uint32_t instances, uint32_t count,
                     uint32_t start, int32_t base_vertex, uint32_t base_instance) {
    IRRuntimeDrawInfo di = IRRuntimeCalculateDrawInfoForGSEmulation(prim, ib ? it : (MTLIndexType)-1, g->vs_output_size, g->max_input_primitives, instances);
    di.gsInstanceCount = (uint16_t)g->gs_instances;
    MTLSize groups = IRRuntimeCalculateObjectTgCountForTessellationAndGeometryEmulation(count, di.objectThreadgroupVertexStride, prim, instances);
    uint32_t osize, msize; IRRuntimeCalculateThreadgroupSizeForGeometry(prim, g->max_input_primitives, di.objectThreadgroupVertexStride, &osize, &msize);
    IRRuntimeDrawParams dp;
    if (ib) { di.indexBuffer = ib.gpuAddress; dp.drawIndexed = (IRRuntimeDrawIndexedArgument){ count, instances, start, base_vertex, base_instance }; }
    else { di.indexType = kIRNonIndexedDraw; dp.draw = (IRRuntimeDrawArgument){ count, instances, (uint32_t)base_vertex, base_instance }; }
    [X.enc setObjectBytes:&di length:sizeof di atIndex:kIRArgumentBufferUniformsBindPoint];
    [X.enc setMeshBytes:&di length:sizeof di atIndex:kIRArgumentBufferUniformsBindPoint];
    [X.enc setObjectBytes:&dp length:sizeof dp atIndex:kIRArgumentBufferDrawArgumentsBindPoint];
    [X.enc setMeshBytes:&dp length:sizeof dp atIndex:kIRArgumentBufferDrawArgumentsBindPoint];
    [X.enc drawMeshThreadgroups:groups threadsPerObjectThreadgroup:MTLSizeMake(osize, 1, 1) threadsPerMeshThreadgroup:MTLSizeMake(msize, 1, 1)];
}
static IRRuntimePrimitiveType geo_primitive(void) {
    switch (((RnPipeline *)X.pso->data)->primitive) {
    case 1: return IRRuntimePrimitiveTypeTriangleStrip; case 2: return IRRuntimePrimitiveTypeLine; case 4: return IRRuntimePrimitiveTypePoint;
    default: return IRRuntimePrimitiveTypeTriangle;
    }
}
// void RHIDrawPrimitive(uint32 BaseVertexIndex, uint32 NumPrimitives, uint32 NumInstances)
static void ctx_DrawPrimitive(CPU *c) {
    if (!prepare()) return;
    uint32_t n; MTLPrimitiveType t = primitive((uint32_t)A2, &n);
    RnGeo *g = geo();
    if (g && t == MTLPrimitiveTypeTriangleStrip && n <= 258) {
        // a strip, as the triangle list it stands for (0 1 2, 2 1 3, 2 3 4, ...): the emulation is given lists only
        static id<MTLBuffer> strip;
        if (!strip) {
            uint16_t ix[256 * 3];
            for (int k = 0; k < 256; k++) { ix[3 * k] = (uint16_t)(k & 1 ? k + 1 : k); ix[3 * k + 1] = (uint16_t)(k & 1 ? k : k + 1); ix[3 * k + 2] = (uint16_t)(k + 2); }
            strip = [dev() newBufferWithBytes:ix length:sizeof ix options:MTLResourceStorageModeShared];
        }
        [X.enc useResource:strip usage:MTLResourceUsageRead stages:MTLRenderStageObject | MTLRenderStageMesh];
        geo_draw(g, IRRuntimePrimitiveTypeTriangle, strip, MTLIndexTypeUInt16, (uint32_t)A3 ? (uint32_t)A3 : 1, (n - 2) * 3, 0, (int32_t)A1, 0);
    } else if (g) geo_draw(g, geo_primitive(), nil, 0, (uint32_t)A3 ? (uint32_t)A3 : 1, n, 0, (int32_t)A1, 0);
    else
    IRRuntimeDrawPrimitives(X.enc, t, (uint32_t)A1, n, (uint32_t)A3 ? (uint32_t)A3 : 1, 0);
    q_draws++; ndraws++; nindices[X.rt_w == 1920] += (uint64_t)n * ((uint32_t)A3 ? (uint32_t)A3 : 1);
    if (geo_on) geo_stat(n, (uint32_t)A3 ? (uint32_t)A3 : 1);
}
// void RHIDrawIndexedPrimitive(FRHIBuffer *IndexBuffer, int32 BaseVertexIndex, uint32 FirstInstance, uint32 NumVertices,
//                              uint32 StartIndex, uint32 NumPrimitives, uint32 NumInstances)
static void ctx_DrawIndexedPrimitive(CPU *c) {
    RnRes *ib = rn_res_find(A1);
    if (!ib || !ib->obj) { nskipped++; return; }
    if (!prepare()) return;
    uint32_t n; MTLPrimitiveType t = primitive((uint32_t)AN(6), &n);
    uint32_t stride = rd32(A1 + 0x24), start = (uint32_t)AN(5), inst = (uint32_t)AN(7);
    if (q_active && dump_state == 2 && dbg_nq < 1024 && vis_pass) {
        RnRes *vb = X.streams[0].buffer ? rn_res_find(X.streams[0].buffer) : NULL;
        if (vb && vb->data && X.streams[0].offset + 96 <= vb->size) {
            const float *f = (const float *)((const uint8_t *)vb->data + X.streams[0].offset);
            memcpy(dbg_q[dbg_nq].lo, f, 12); memcpy(dbg_q[dbg_nq].hi, f + 21, 12);
            dbg_q[dbg_nq].boxes = (uint32_t)AN(6) / 12; dbg_q[dbg_nq].slot = vis_next - 1;
            dbg_q[dbg_nq].counts = (uint64_t *)vis_ring[vis_frame % VIS_RING][vis_pass - 1].contents; dbg_nq++;
            if (dbg_nq == 1 && ib->data && ib->size >= 160) { const uint16_t *ix = ib->data; RN_LOG("  occlusion indices (%llu bytes): %u %u %u %u %u %u .. box 1: %u %u %u %u %u %u .. box 2: %u %u %u\n", (unsigned long long)ib->size, ix[0], ix[1], ix[2], ix[3], ix[4], ix[5], ix[36], ix[37], ix[38], ix[39], ix[40], ix[41], ix[72], ix[73], ix[74]); }
            if (dbg_nq == 1) RN_LOG("  occlusion pass: viewport %g,%g %gx%g depth %g..%g, target %ux%u, stream offset %u of %llu, index stride %u start %u base %d\n", X.viewport.originX, X.viewport.originY,
                                    X.viewport.width, X.viewport.height, X.viewport.znear, X.viewport.zfar, X.rt_w, X.rt_h, X.streams[0].offset, (unsigned long long)vb->size, stride, start, (int32_t)A2);
        }
    }
    RnGeo *g = geo();
    if (g) {
        if (watch && !strncmp(pass_name, watch, strlen(watch))) { RnRes *rs = rn_res_find(((RnPipeline *)X.pso->data)->rasterizer); const uint8_t *r = rs ? rs->data : NULL;
            RN_LOG("  in %s: viewport %g,%g %gx%g, scissor %d, fill %d cull %d, primitive %u, vs %u resources (%u bytes), gs %u resources (%u bytes), base instance %u\n", pass_name, X.viewport.originX, X.viewport.originY, X.viewport.width, X.viewport.height, X.scissor_on, r ? r[0] : -1, r ? r[1] : -1, ((RnPipeline *)X.pso->data)->primitive, g->vs.nres, g->vs.args_size, g->gs.nres, g->gs.args_size, (uint32_t)A3); }
        [X.enc useResource:(__bridge id<MTLBuffer>)ib->obj usage:MTLResourceUsageRead stages:MTLRenderStageObject | MTLRenderStageMesh];
        geo_draw(g, geo_primitive(), (__bridge id<MTLBuffer>)ib->obj, stride == 2 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32, inst ? inst : 1, n, start, (int32_t)A2, (uint32_t)A3);
    } else
    IRRuntimeDrawIndexedPrimitives(X.enc, t, n, stride == 2 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32, (__bridge id<MTLBuffer>)ib->obj,
                                   (uint64_t)start * (stride == 2 ? 2 : 4), inst ? inst : 1, (int32_t)A2, (uint32_t)A3);
    if (!g && pick_cur && pick_slot < 4096 && npicks < 4096 && (uint32_t)pick_x + 2 <= X.rt_w && (uint32_t)pick_y + 2 <= X.rt_h) {
        [X.enc setScissorRect:(MTLScissorRect){ (NSUInteger)pick_x, (NSUInteger)pick_y, 2, 2 }];
        [X.enc setVisibilityResultMode:MTLVisibilityResultModeCounting offset:8 * pick_slot];
        IRRuntimeDrawIndexedPrimitives(X.enc, t, n, stride == 2 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32, (__bridge id<MTLBuffer>)ib->obj,
                                       (uint64_t)start * (stride == 2 ? 2 : 4), inst ? inst : 1, (int32_t)A2, (uint32_t)A3);
        [X.enc setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
        RnPipeline *pl = X.pso->data; RnRes *vs = rn_res_find(pl->vs), *ps = pl->ps ? rn_res_find(pl->ps) : NULL;
        picks[npicks].counts = pick_cur.contents; picks[npicks].slot = pick_slot++; picks[npicks].n = n; picks[npicks].inst = inst;
        snprintf(picks[npicks].vs, 41, "%s", vs ? vs->name : "?"); snprintf(picks[npicks].ps, 41, "%s", ps ? ps->name : "none"); snprintf(picks[npicks].pass, 40, "%s", pass_name);
        npicks++;
    }
    q_draws++; ndraws++; nindices[X.rt_w == 1920] += (uint64_t)n * (inst ? inst : 1);
    if (geo_on) geo_stat(n, inst ? inst : 1);
}
static MTLPrimitiveType primitive_type(void) { uint32_t n; return primitive(0, &n); }
// void RHIDrawPrimitiveIndirect(FRHIBuffer *ArgumentBuffer, uint32 ArgumentOffset)
static void ctx_DrawPrimitiveIndirect(CPU *c) {
    RnRes *ab = rn_res_find(A1);
    if (!ab || !ab->obj) { nskipped++; return; }
    if (!prepare()) return;
    if (dump_state == 2 && getenv("RT_RN_LOG_CS")) { const uint32_t *q = ab->obj ? (const uint32_t *)((const uint8_t *)[(__bridge id<MTLBuffer>)ab->obj contents] + (uint32_t)A2) : NULL;
        RnPipeline *pl = X.pso->data; RnRes *vs = rn_res_find(pl->vs), *ps = pl->ps ? rn_res_find(pl->ps) : NULL;
        RN_LOG("  indirect draw in %s: primitive type %lu, arguments at %u of %llu bytes (as the CPU sees them now: %u %u %u %u), vs %.12s ps %.12s\n", pass_name, (unsigned long)primitive_type(), (uint32_t)A2,
               (unsigned long long)ab->size, q ? q[0] : 0, q ? q[1] : 0, q ? q[2] : 0, q ? q[3] : 0, vs ? vs->name : "?", ps ? ps->name : "none"); }
    IRRuntimeDrawPrimitives(X.enc, primitive_type(), (__bridge id<MTLBuffer>)ab->obj, (uint64_t)(uint32_t)A2);
    ndraws++;
    if (geo_on) geo_indirect((__bridge id<MTLBuffer>)ab->obj, (uint32_t)A2);
}
static void indexed_indirect(uint64_t index, uint64_t args, uint64_t offset) {
    RnRes *ib = rn_res_find(index), *ab = rn_res_find(args);
    if (!ib || !ib->obj || !ab || !ab->obj) { nskipped++; return; }
    if (!prepare()) return;
    IRRuntimeDrawIndexedPrimitives(X.enc, primitive_type(), rd32(index + 0x24) == 2 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32,
                                   (__bridge id<MTLBuffer>)ib->obj, 0, (__bridge id<MTLBuffer>)ab->obj, offset);
    ndraws++;
    if (geo_on) geo_indirect((__bridge id<MTLBuffer>)ab->obj, offset);
}
// void RHIDrawIndexedPrimitiveIndirect(FRHIBuffer *IndexBuffer, FRHIBuffer *ArgumentBuffer, uint32 ArgumentOffset)
static void ctx_DrawIndexedPrimitiveIndirect(CPU *c) { indexed_indirect(A1, A2, (uint32_t)A3); }
// void RHIDrawIndexedIndirect(FRHIBuffer *IndexBuffer, FRHIBuffer *ArgumentsBuffer, int32 DrawArgumentsIndex, uint32 NumInstances)
static void ctx_DrawIndexedIndirect(CPU *c) { indexed_indirect(A1, A2, (uint64_t)(uint32_t)A3 * 20); }

// ---- compute ----
static id<MTLComputeCommandEncoder> compute(void) {
    prof_flush();
    if (X.enc) { [X.enc endEncoding]; X.enc = nil; }
    if (!X.cenc) { X.cenc = [rn_cmd() computeCommandEncoder]; enc_gen++; if (hud()) X.cenc.label = [NSString stringWithFormat:@"compute %.12s", X.cpso ? ({ RnRes *q = rn_res_find(((RnPipeline *)X.cpso->data)->cs); q ? q->name : "?"; }) : "clear"]; }
    return X.cenc;
}
static RnRes *prepare_compute(void) {
    RnRes *cs = X.cpso && X.cpso->obj ? rn_res_find(((RnPipeline *)X.cpso->data)->cs) : NULL;
    RnShader *sh = cs ? cs->data : NULL;
    if (!sh || !sh->tg[0]) {      // its shader did not convert: the pass is skipped. Which of the engine's passes, once each
        static char seen[32][96]; static int nseen;
        const char *e = ev_depth ? ev[ev_depth < 16 ? ev_depth - 1 : 15] : "-";
        int i = 0; while (i < nseen && strcmp(seen[i], e)) i++;
        if (i == nseen && nseen < 32) { snprintf(seen[nseen++], 96, "%s", e); RN_LOG("compute pass skipped, its shader %.12s did not convert: %s\n", cs ? cs->name : "(none)", e); }
        ndispatch_skipped++; return NULL;
    }
    [compute() setComputePipelineState:(__bridge id<MTLComputePipelineState>)X.cpso->obj];
    dbg_shader = cs->name; dump_ncs = 0; fix_lut = !strcmp(sh->entry, "OctahedralSolidAngleCS");
    bind_stage(cs->data, cs->srt, &X.st[ST_COMPUTE], ST_COMPUTE);
    return cs;
}
static uint32_t dump_groups[3];
// Lumen's table of the solid angles of an octahedral map's texels (OctahedralSolidAngleCS, run once into a 16x16
// R16F texture) comes out with NaN in four texels on Apple GPUs: the ones whose corners lie on one great circle, where
// the spherical excess takes the square root of a difference that rounds below zero. Every screen probe sums the
// whole table, so those four make all of Lumen's indirect lighting NaN. They are given the value of their mirror
// images (the table is symmetric in x and in y), which is what the texels hold on other GPUs.
static void fix_solid_angles(void) {
    end_pass(); rn_gpu_wait();
    for (int i = 0; i < dump_ncs; i++) {
        id<MTLTexture> t = dump_cs[i].t; NSUInteger w = t.width, h = t.height;
        if (!dump_cs[i].write || t.pixelFormat != MTLPixelFormatR16Float || t.storageMode != MTLStorageModeShared || w > 256 || h > 256) continue;
        uint16_t *p = malloc(w * h * 2); int fixed = 0;
        [t getBytes:p bytesPerRow:w * 2 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
        #define BAD(v) (((v) & 0x7c00) == 0x7c00)
        for (NSUInteger y = 0; y < h; y++) for (NSUInteger x = 0; x < w; x++) if (BAD(p[y * w + x])) {
            const uint16_t m[3] = { p[y * w + (w - 1 - x)], p[(h - 1 - y) * w + x], p[(h - 1 - y) * w + (w - 1 - x)] };
            uint16_t v = 0; for (int k = 0; k < 3; k++) if (!BAD(m[k])) { v = m[k]; break; }
            p[y * w + x] = v; fixed++;
        }
        #undef BAD
        if (fixed) [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:p bytesPerRow:w * 2];
        RN_LOG("Lumen's table of solid angles (%lux%lu): %d texels were not numbers, set from their mirror images\n", (unsigned long)w, (unsigned long)h, fixed);
        free(p);
    }
    fix_lut = 0;
}
static void dump_compute(RnShader *sh) {
    if (fix_lut) fix_solid_angles();
    const char *want = getenv("RT_RN_DUMP_CS");
    int hit = 0;      // (several parts, separated by commas)
    if (dump_state == 2 && want) { char w[256]; snprintf(w, sizeof w, "%s", want); char *save = NULL; for (char *q = strtok_r(w, ",", &save); q; q = strtok_r(NULL, ",", &save)) if (strstr(sh->entry, q)) hit = 1; }
    if (!hit && dump_state == 2 && want && strstr(want, "Skin"))      // and the passes that recompute the skin cache's tangents (both "MainCS")
        for (int i = 0; i < dump_ncb; i++) if (dump_cb[i].write && (dump_cb[i].fmt == 29 || dump_cb[i].fmt == 63)) hit = 1;
    if (!hit) { dump_ncs = dump_ncb = 0; return; }
    end_pass(); rn_gpu_wait();
    RN_LOG("  cs %s %.8s: threads per group %ux%ux%u, groups %ux%ux%u\n", sh->entry, dbg_shader, sh->tg[0], sh->tg[1], sh->tg[2], dump_groups[0], dump_groups[1], dump_groups[2]);
    for (int b = 0; b < MAX_CB; b++) if (X.st[ST_COMPUTE].global[b] && getenv("RT_RN_DUMP_CS_INPUTS")) {
        uint32_t *u = (uint32_t *)X.st[ST_COMPUTE].global[b]; char line[700]; int n = 0;
        for (int k = 0; k < 48; k++) n += snprintf(line + n, sizeof line - n, "%x ", u[k]);
        RN_LOG("    constants %d: %s\n", b, line);
    }
    for (int i = 0; i < dump_ncs; i++) {
        id<MTLTexture> t = dump_cs[i].t; char nm[96]; snprintf(nm, sizeof nm, "cs %.50s %.8s %c%u", sh->entry, dbg_shader, dump_cs[i].write ? 'u' : 't', dump_cs[i].slot);
        dump_texture(t, 0, 0, nm, 0);
        if (t.textureType == MTLTextureType3D && t.depth > 2) dump_texture(t, 0, (unsigned)t.depth / 2, nm, (int)t.depth / 2);
        dump_cs[i].t = nil;
    }
    for (int i = 0; i < dump_ncb; i++) {
        id<MTLBuffer> mb = dump_cb[i].b; const uint8_t *q = mb.contents; uint64_t len = mb.length, o = dump_cb[i].off, nz = 0, first = 0;
        if (!q) { RN_LOG("    %c%u: a buffer the CPU cannot read\n", dump_cb[i].write ? 'u' : 't', dump_cb[i].slot); continue; }
        for (uint64_t k = o; k < len; k++) if (q[k]) { if (!nz) first = k; nz++; }
        char line[400]; int n = 0;
        for (uint64_t k = first & ~15ull; k < len && k < (first & ~15ull) + 64; k++) n += snprintf(line + n, sizeof line - n, "%02x%s", q[k], k % 4 == 3 ? " " : "");
        RN_LOG("    %c%u: buffer of %llu bytes, view at %llu, format %u: %llu bytes not zero, the first at %llu: %s\n", dump_cb[i].write ? 'u' : 't', dump_cb[i].slot,
               (unsigned long long)len, (unsigned long long)o, dump_cb[i].fmt, (unsigned long long)nz, (unsigned long long)first, n ? line : "");
        if (dump_cb[i].write && dump_cb[i].fmt == 63) {      // skin cache tangents: two RGBA16 SNORM a vertex
            uint64_t none = 0, nox = 0, noz = 0, good = 0; const int16_t *t = (const int16_t *)(q + o);
            for (uint64_t k = 0; k + 16 <= len - o; k += 16, t += 8) {
                int x = t[0] || t[1] || t[2], z = t[4] || t[5] || t[6];
                if (x && z) good++; else if (x) noz++; else if (z) nox++; else none++;
            }
            RN_LOG("      tangents: %llu vertices whole, %llu without X, %llu without Z, %llu empty\n", (unsigned long long)good, (unsigned long long)nox, (unsigned long long)noz, (unsigned long long)none);
        }
        dump_cb[i].b = nil;
    }
    dump_ncs = dump_ncb = 0; dump_seq++;
}
// void RHIDispatchComputeShader(uint32 ThreadGroupCountX, uint32 ThreadGroupCountY, uint32 ThreadGroupCountZ)
// ---- MetalFX in FSR 3's place ----
// The game's "DLSS" choice (rn_cvar.c) turns the FSR 3 plugin on, which has the engine render small, jittered, and
// hands its RHI backend the frame: these compute passes, known by their shaders. The first two stay (velocity to
// motion vectors; depth and motion vectors dilated at the size rendered), the ones that keep FSR's own history are
// left out, and where the last ("accumulate") would write the picture at full size, MetalFX's temporal scaler does.
// The jitter and the motion vectors' scale are read from that pass's constants (FSR's: fJitter, fMotionVectorScale).
void rn_metalfx_set(int on) { if (on != mfx_on) RN_LOG("MetalFX upscaling %s\n", on ? "on (in FSR 3's place)" : "off"); mfx_on = on; }
static uint64_t mfx_stamp; static float mfx_jitter[2], mfx_tan_half_fov; static id<MTLTexture> mfx_frame_depth, mfx_frame_motion;      // for the frame between (rn_viewport.m)
static id<MTLFXTemporalScaler> mfx; static id<MTLTexture> mfx_depth, mfx_motion, mfx_tmp; static NSUInteger mfx_key[4]; static int mfx_reset;
static NSUInteger mfx_w, mfx_h, mfx_ow, mfx_oh;
static int mfx_probe; void rn_metalfx_probe(void) { mfx_probe = 400; }     // (rn_cvar.c: the next 400 dispatches are logged)
static int mfx_role(const char *name) {
    static const char *skip[] = { "1be206f34030", "9c67ea4f4ed5", "974310ae54b5", "3438752c8639", "dbd7278b2d2e" };
    if (!strncmp(name, "4c37d07b4c56", 12)) return 'p';
    if (!strncmp(name, "3c4bc4076a35", 12)) return 'a';
    for (int i = 0; i < 5; i++) if (!strncmp(name, skip[i], 12)) return 's';
    return 0;
}
static int mfx_is_hdr_color_fmt(MTLPixelFormat f) {
    switch (f) {
        case MTLPixelFormatRG11B10Float:
        case MTLPixelFormatRGBA16Float:
        case MTLPixelFormatRGBA32Float:
            return 1;
        default:
            return 0;
    }
}
static int mfx_is_color_fmt(MTLPixelFormat f) {
    if (mfx_is_hdr_color_fmt(f)) return 1;
    switch (f) {
        case MTLPixelFormatRGB10A2Unorm:
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB:
            return 1;
        default:
            return 0;
    }
}
static const void *cs_constants(RnShader *sh, int which, NSUInteger *len) {     // the which-th constant buffer of the compute shader
    Stage *st = &X.st[ST_COMPUTE]; int n = 0;
    for (uint32_t i = 0; i < sh->nres; i++) if (sh->res[i].type == IRResourceTypeCBV && sh->res[i].slot < MAX_CB) {
        unsigned slot = sh->res[i].slot;
        if (n++ != which) continue;
        if (st->global_set[slot]) { *len = GLOBAL_CB_BYTES / 16; return st->global[slot]; }
        RnRes *r = rn_res_find(st->ub[slot]);
        if (r && r->kind == RN_RES_UNIFORM && r->obj) { *len = ((__bridge id<MTLBuffer>)r->obj).length; return ((__bridge id<MTLBuffer>)r->obj).contents; }
        return NULL;
    }
    return NULL;
}
// Locate and validate cbFSR3Upscaler (supports both FSR 3.1 where iUpscaleSize is at +0x18 / cb[6..7]
// and FSR 3.0 where iUpscaleSize was at +0x10 / cb[4..5]; fJitter is at +0x40 / f[16..17], fTanHalfFOV at +0x68 / f[26]).
static const int32_t *mfx_fsr_constants(RnShader *sh, NSUInteger ref_w, NSUInteger ref_h, NSUInteger *out_w, NSUInteger *out_h) {
    for (int k = 0; k < 4; k++) {
        NSUInteger len = 0;
        const int32_t *q = cs_constants(sh, k, &len);
        if (!q || len < 128) continue;
        if (q[0] <= 0 || q[1] <= 0 || q[0] > (int32_t)ref_w || q[1] > (int32_t)ref_h) continue;
        int w_ok = (q[0] + 16 >= (int32_t)ref_w) || (q[4] > 0 && q[4] <= (int32_t)ref_w && q[4] + 16 >= (int32_t)ref_w);
        int h_ok = (q[1] + 16 >= (int32_t)ref_h) || (q[5] > 0 && q[5] <= (int32_t)ref_h && q[5] + 16 >= (int32_t)ref_h);
        if (!w_ok || !h_ok) continue;
        float f[32]; memcpy(f, q, sizeof f);
        if (!(f[26] > 0.05f && f[26] < 5.0f)) continue;           // fTanHalfFOV
        if (!(fabsf(f[16]) <= 1.0f && fabsf(f[17]) <= 1.0f)) continue;  // fJitter
        NSUInteger ow = 0, oh = 0;
        if (q[6] >= q[0] && q[6] <= 16384 && q[7] >= q[1] && q[7] <= 16384) { ow = (NSUInteger)q[6]; oh = (NSUInteger)q[7]; }      // FSR 3.1
        else if (q[4] >= q[0] && q[4] <= 16384 && q[5] >= q[1] && q[5] <= 16384) { ow = (NSUInteger)q[4]; oh = (NSUInteger)q[5]; } // FSR 3.0
        else continue;
        if (out_w) *out_w = ow;
        if (out_h) *out_h = oh;
        return q;
    }
    return NULL;
}
// a texture of exactly w x h (and required usage) for MetalFX: the engine's, or a copy of that corner
static id<MTLTexture> mfx_fit(id<MTLTexture> t, NSUInteger w, NSUInteger h, MTLTextureUsage req, int which) {
    static id<MTLTexture> own[3];
    if (t.width == w && t.height == h && (t.usage & req) == req) return t;
    id<MTLTexture> o = own[which];
    MTLTextureUsage u = req | MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    if (!o || o.width != w || o.height != h || o.pixelFormat != t.pixelFormat || (o.usage & u) != u) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:t.pixelFormat width:w height:h mipmapped:NO];
        td.usage = u; td.storageMode = MTLStorageModePrivate; o = own[which] = [dev() newTextureWithDescriptor:td];
    }
    id<MTLBlitCommandEncoder> blit = [rn_cmd() blitCommandEncoder];
    [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toTexture:o destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    return o;
}
// Sanitize SceneColor before MetalFX: UE5's RGBA16Float color buffer can carry negative values, NaNs, or
// extreme specular fireflies (which FSR 3's skipped PrepareInputs pass normally clamps) that bloom into bright
// white edge/sparkle artifacts in MetalFX temporal history.
static id<MTLTexture> mfx_sanitize_color(id<MTLTexture> t, NSUInteger w, NSUInteger h, MTLTextureUsage req) {
    static id<MTLComputePipelineState> pipe;
    static int tried;
    if (!tried) {
        tried = 1;
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void mfx_clean(texture2d<float, access::read> src [[texture(0)]],\n"
            "                      texture2d<float, access::write> dst [[texture(1)]],\n"
            "                      uint2 p [[thread_position_in_grid]]) {\n"
            "    if (p.x >= dst.get_width() || p.y >= dst.get_height()) return;\n"
            "    float4 c = src.read(p);\n"
            "    c.rgb = select(float3(0.0), clamp(c.rgb, 0.0, 64.0), isfinite(c.rgb));\n"
            "    c.a = isfinite(c.a) ? clamp(c.a, 0.0, 1.0) : 1.0;\n"
            "    dst.write(c, p);\n"
            "}\n";
        NSError *e = nil;
        id<MTLLibrary> lib = [dev() newLibraryWithSource:src options:nil error:&e];
        if (lib) pipe = [dev() newComputePipelineStateWithFunction:[lib newFunctionWithName:@"mfx_clean"] error:&e];
        if (!pipe) RN_LOG("MetalFX: colour sanitize kernel failed: %s\n", e.localizedDescription.UTF8String);
    }
    if (!pipe) return mfx_fit(t, w, h, req, 0);
    static id<MTLTexture> clean;
    MTLTextureUsage u = req | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    if (!clean || clean.width != w || clean.height != h || clean.pixelFormat != t.pixelFormat || (clean.usage & u) != u) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:t.pixelFormat width:w height:h mipmapped:NO];
        td.usage = u; td.storageMode = MTLStorageModePrivate;
        clean = [dev() newTextureWithDescriptor:td];
    }
    id<MTLComputeCommandEncoder> ce = [rn_cmd() computeCommandEncoder];
    [ce setComputePipelineState:pipe];
    [ce setTexture:t atIndex:0];
    [ce setTexture:clean atIndex:1];
    [ce dispatchThreadgroups:MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [ce endEncoding];
    return clean;
}
// Clamp MetalFX's signed RGBA16Float output to [0, HALF_MAX] (replacing NaN/Inf with 0) so temporal ringing next to
// pure black never feeds negative values or NaNs into downstream post-process passes or the tonemapper.
static int mfx_sanitize_output(id<MTLTexture> src, id<MTLTexture> dst, NSUInteger w, NSUInteger h) {
    if (!(dst.usage & MTLTextureUsageShaderWrite)) return 0;
    static id<MTLComputePipelineState> pipe;
    static int tried;
    if (!tried) {
        tried = 1;
        NSString *code = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void mfx_clean_out(texture2d<float, access::read> src [[texture(0)]],\n"
            "                          texture2d<float, access::write> dst [[texture(1)]],\n"
            "                          uint2 p [[thread_position_in_grid]]) {\n"
            "    if (p.x >= src.get_width() || p.y >= src.get_height()) return;\n"
            "    float4 c = src.read(p);\n"
            "    c.rgb = select(float3(0.0), clamp(c.rgb, 0.0, 65504.0), isfinite(c.rgb));\n"
            "    c.a = isfinite(c.a) ? clamp(c.a, 0.0, 1.0) : 1.0;\n"
            "    dst.write(c, p);\n"
            "}\n";
        NSError *e = nil;
        id<MTLLibrary> lib = [dev() newLibraryWithSource:code options:nil error:&e];
        if (lib) pipe = [dev() newComputePipelineStateWithFunction:[lib newFunctionWithName:@"mfx_clean_out"] error:&e];
        if (!pipe) RN_LOG("MetalFX: output sanitize kernel failed: %s\n", e.localizedDescription.UTF8String);
    }
    if (!pipe) return 0;
    id<MTLComputeCommandEncoder> ce = [rn_cmd() computeCommandEncoder];
    [ce setComputePipelineState:pipe];
    [ce setTexture:src atIndex:0];
    [ce setTexture:dst atIndex:1];
    [ce dispatchThreadgroups:MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [ce endEncoding];
    return 1;
}
static void mfx_fail(const char *why) { static const char *last; if (why != last) RN_LOG("MetalFX: no upscale: %s\n", why); last = why; }
static int mfx_upscale(RnShader *sh) {
    if (!mfx_depth || !mfx_motion) { mfx_fail("no dilated depth and motion vectors this frame"); return 0; }
    NSUInteger dw = MIN(mfx_depth.width, mfx_motion.width), dh = MIN(mfx_depth.height, mfx_motion.height);
    NSUInteger ow = 0, oh = 0;
    const int32_t *cb = mfx_fsr_constants(sh, dw, dh, &ow, &oh);
    if (!cb) {
        static int logged; if (!logged++) for (int k = 0; k < 4; k++) { NSUInteger len = 0; const int32_t *q = cs_constants(sh, k, &len);
            if (q && len >= 104) RN_LOG("  constant buffer %d (%lu bytes): %d %d %d %d %d %d %d %d\n", k, (unsigned long)len, q[0], q[1], q[2], q[3], q[4], q[5], q[6], q[7]); }
        mfx_fail("FSR's constants not found"); return 0;
    }
    NSUInteger w = (NSUInteger)cb[0], h = (NSUInteger)cb[1];
    // Identify rw_upscaled_output (u1, preferred) / rw_internal_upscaled_color (u0) and r_input_color_jittered
    // by format & dimensions rather than hardcoded register numbers (FSR 3.1 moves SRV/UAV layouts vs FSR 3.0).
    id<MTLTexture> u0 = nil, u1 = nil, color = nil, color_fallback = nil;
    unsigned color_slot = 999, out_slot = 999;
    int color_rank = -1;
    for (int i = 0; i < dump_ncs; i++) {
        id<MTLTexture> t = dump_cs[i].t;
        if (!dump_cs[i].write || !mfx_is_color_fmt(t.pixelFormat)) continue;
        if (t.width < ow || t.height < oh) continue;
        if (dump_cs[i].slot == 1) u1 = t;
        else if (dump_cs[i].slot == 0) u0 = t;
    }
    id<MTLTexture> out = u1 ? u1 : u0;
    out_slot = u1 ? 1 : (u0 ? 0 : 999);
    for (int i = 0; i < dump_ncs; i++) {
        id<MTLTexture> t = dump_cs[i].t;
        if (dump_cs[i].write || !mfx_is_color_fmt(t.pixelFormat)) continue;
        if (t.width < w || t.height < h) continue;
        if (t == u0 || t == u1) continue;
        if (dump_cs[i].slot == 3) { color_fallback = t; continue; }
        // Rank HDR floating-point scene colour (r_input_color_jittered, e.g. RGBA16F/RG11B10F at t8)
        // strictly above 8-bit UNORM masks (e.g. r_dilated_reactive_masks RGBA8Unorm at t1).
        int rank = (mfx_is_hdr_color_fmt(t.pixelFormat) ? 4 : 0)
                 + (out && t.pixelFormat == out.pixelFormat ? 2 : 0)
                 + (dump_cs[i].slot == 8 ? 1 : 0);
        uint64_t area = (uint64_t)t.width * t.height;
        uint64_t best_area = color ? (uint64_t)color.width * color.height : UINT64_MAX;
        if (!color || rank > color_rank || (rank == color_rank && area < best_area)) {
            color = t; color_slot = dump_cs[i].slot; color_rank = rank;
        }
    }
    if (!color && color_fallback) { color = color_fallback; color_slot = 3; }
    if (!color || !out) {
        static int logged; if (!logged++) for (int i = 0; i < dump_ncs; i++) RN_LOG("  the accumulate pass's %c%u: %lux%lu format %lu\n", dump_cs[i].write ? 'u' : 't', dump_cs[i].slot, (unsigned long)dump_cs[i].t.width, (unsigned long)dump_cs[i].t.height, (unsigned long)dump_cs[i].t.pixelFormat);
        mfx_fail("the pass's colour and output textures not found"); return 0;
    }
    if (ow > out.width) ow = out.width;
    if (oh > out.height) oh = out.height;
    float f[32]; memcpy(f, cb, sizeof f);
    float jx = f[16], jy = f[17];
    mfx_jitter[0] = jx; mfx_jitter[1] = jy; mfx_tan_half_fov = f[26];
    NSUInteger key[4] = { w, h, ow | (NSUInteger)color.pixelFormat << 32, oh | (NSUInteger)out.pixelFormat << 32 };     // (the formats too: the engine's change with its settings)
    if (!mfx || memcmp(key, mfx_key, sizeof key)) {
        MTLFXTemporalScalerDescriptor *d = [MTLFXTemporalScalerDescriptor new];
        d.colorTextureFormat = color.pixelFormat; d.depthTextureFormat = mfx_depth.pixelFormat; d.motionTextureFormat = mfx_motion.pixelFormat; d.outputTextureFormat = out.pixelFormat;
        d.inputWidth = w; d.inputHeight = h; d.outputWidth = ow; d.outputHeight = oh;
        // UE5 already pre-exposes SceneColor before upscaling; MetalFX autoExposure cranks gain to 48-71x in
        // dark interiors, causing FP16 overflow and bright white edge/specular artifacts.
        const char *ae = getenv("RT_RN_MFX_AUTO_EXPOSURE");
        d.autoExposureEnabled = (ae && atoi(ae)) ? YES : NO;
        mfx = [d newTemporalScalerWithDevice:dev()]; memcpy(mfx_key, key, sizeof key); mfx_reset = 1; mfx_tmp = nil;
        RN_LOG("MetalFX temporal scaler %lux%lu -> %lux%lu: %s (colour t%u %lux%lu fmt %lu, out u%u %lux%lu fmt %lu, depth %lux%lu fmt %lu, motion %lux%lu fmt %lu; jitter %g,%g)\n",
               (unsigned long)w, (unsigned long)h, (unsigned long)ow, (unsigned long)oh, mfx ? "made" : "refused",
               color_slot, (unsigned long)color.width, (unsigned long)color.height, (unsigned long)color.pixelFormat,
               out_slot, (unsigned long)out.width, (unsigned long)out.height, (unsigned long)out.pixelFormat,
               (unsigned long)mfx_depth.width, (unsigned long)mfx_depth.height, (unsigned long)mfx_depth.pixelFormat,
               (unsigned long)mfx_motion.width, (unsigned long)mfx_motion.height, (unsigned long)mfx_motion.pixelFormat, jx, jy);
        { char t[500] = ""; for (int k = 0; k < 32; k++) { if (k < 12) snprintf(t + strlen(t), sizeof t - strlen(t), " %d", cb[k]); else snprintf(t + strlen(t), sizeof t - strlen(t), " %g", f[k]); }
          RN_LOG("  FSR's constants:%s; u0=%lux%lu/%lu u1=%lux%lu/%lu\n", t,
                 (unsigned long)(u0 ? u0.width : 0), (unsigned long)(u0 ? u0.height : 0), (unsigned long)(u0 ? u0.pixelFormat : 0),
                 (unsigned long)(u1 ? u1.width : 0), (unsigned long)(u1 ? u1.height : 0), (unsigned long)(u1 ? u1.pixelFormat : 0)); }
        static int bindings_logged;
        if (!bindings_logged++) for (int i = 0; i < dump_ncs; i++) RN_LOG("  accumulate binding %c%u: %lux%lu fmt %lu\n", dump_cs[i].write ? 'u' : 't', dump_cs[i].slot, (unsigned long)dump_cs[i].t.width, (unsigned long)dump_cs[i].t.height, (unsigned long)dump_cs[i].t.pixelFormat);
        if (!mfx) { mfx_key[0] = 0; mfx_fail("the scaler was refused"); return 0; }
    }
    int need_sanitize_out = mfx_is_hdr_color_fmt(out.pixelFormat) && (out.usage & MTLTextureUsageShaderWrite);
    id<MTLTexture> target = out;
    if (need_sanitize_out || (out.usage & mfx.outputTextureUsage) != mfx.outputTextureUsage || out.width != ow || out.height != oh) {     // intermediate target so MetalFX output can be sanitized (or when out is incompatible/larger)
        if (!mfx_tmp) { MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:out.pixelFormat width:ow height:oh mipmapped:NO];
            td.usage = mfx.outputTextureUsage | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModePrivate; mfx_tmp = [dev() newTextureWithDescriptor:td]; }
        target = mfx_tmp;
    }
    // RT_RN_MFX_JITTER="x,y" and RT_RN_MFX_MOTION="x,y": factors, to try the conventions; RT_RN_MFX_CYCLE=seconds goes through the four jitter signs
    static float js[2] = { 0, 0 }, ms[2]; static double cycle = -1, t0;
    if (cycle < 0) { js[0] = js[1] = 1; ms[0] = ms[1] = 1;     // FSR's jitter as it is: measured with a still picture, the opposite sign is worse than none
        const char *e = getenv("RT_RN_MFX_JITTER"); if (e) sscanf(e, "%f,%f", &js[0], &js[1]);
        e = getenv("RT_RN_MFX_MOTION"); if (e) sscanf(e, "%f,%f", &ms[0], &ms[1]);
        e = getenv("RT_RN_MFX_CYCLE"); cycle = e ? atof(e) : 0; t0 = CACurrentMediaTime(); }
    if (cycle > 0) { static int was = -1; int v = (int)((CACurrentMediaTime() - t0) / cycle) % 4; static const float sx[4] = { -1, 1, -1, 1 }, sy[4] = { -1, 1, 1, -1 };
        js[0] = sx[v]; js[1] = sy[v]; if (v != was) { was = v; mfx_reset = 1; RN_LOG("MetalFX: jitter factors %g,%g\n", js[0], js[1]); } }
    end_pass();
    id<MTLTexture> c = mfx_sanitize_color(color, w, h, mfx.colorTextureUsage);
    id<MTLTexture> dp = mfx_fit(mfx_depth, w, h, mfx.depthTextureUsage, 1);
    id<MTLTexture> mv = mfx_fit(mfx_motion, w, h, mfx.motionTextureUsage, 2);
    mfx.colorTexture = c; mfx.depthTexture = dp; mfx.motionTexture = mv; mfx.outputTexture = target;
    mfx.preExposure = 1.0f;
    mfx.jitterOffsetX = js[0] * jx; mfx.jitterOffsetY = js[1] * jy;
    // FSR's dilated motion vectors: a fraction of the picture, towards where the pixel was (MetalFX's direction too)
    mfx.motionVectorScaleX = ms[0] * w; mfx.motionVectorScaleY = ms[1] * h;
    mfx.depthReversed = YES; mfx.reset = mfx_reset != 0; mfx_reset = 0;
    [mfx encodeToCommandBuffer:rn_cmd()];
    id<MTLTexture> clean_src = target;
    if (target != out) {
        if (need_sanitize_out && mfx_sanitize_output(target, out, ow, oh)) {
            clean_src = out;
        } else {
            id<MTLBlitCommandEncoder> blit = [rn_cmd() blitCommandEncoder];
            [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(ow, oh, 1) toTexture:out destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        }
    }
    // Also mirror to u0 (rw_internal_upscaled_color) when compatible, in case a later pass (e.g. RCAS) reads it
    if (u0 && u0 != out && u0.pixelFormat == out.pixelFormat && u0.width >= ow && u0.height >= oh) {
        id<MTLBlitCommandEncoder> blit = [rn_cmd() blitCommandEncoder];
        [blit copyFromTexture:clean_src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(ow, oh, 1) toTexture:u0 destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
    }
    mfx_frame_depth = dp; mfx_frame_motion = mv; mfx_jitter[0] = js[0] * jx; mfx_jitter[1] = js[1] * jy; mfx_stamp++;
    mfx_depth = mfx_motion = nil;
    return 1;
}
uint64_t rn_metalfx_stamp(void) { return mfx_stamp; }     // (rn_cvar.c: changes with each upscale)
// what the frame between two frames needs of the last upscale (rn_viewport.m); stamp: a number that changes with each upscale
int rn_metalfx_frame(void **depth, void **motion, float jitter[2], float *tan_half_fov, uint64_t *stamp) {
    if (!(mfx_on || mfx_watch) || !mfx_frame_depth) return 0;
    *depth = (__bridge void *)mfx_frame_depth; *motion = (__bridge void *)mfx_frame_motion; jitter[0] = mfx_jitter[0]; jitter[1] = mfx_jitter[1]; *tan_half_fov = mfx_tan_half_fov; *stamp = mfx_stamp;
    return 1;
}
// FSR 3 upscaling by itself, with frames made between (rn_cvar.c): after its accumulate pass, what the interpolator
// needs is taken from it as it is from MetalFX's upscale: the dilated depth and motion vectors, the jitter, the field of view.
void rn_fsr_watch_set(int on) { if (on != mfx_watch) RN_LOG("FSR 3: its depth and motion vectors are %s for the frames between\n", on ? "noted" : "no longer noted"); mfx_watch = on; if (!on && !mfx_on) mfx_frame_depth = mfx_frame_motion = nil; }
static void mfx_note(RnShader *sh) {
    if (!mfx_depth || !mfx_motion) return;
    NSUInteger dw = MIN(mfx_depth.width, mfx_motion.width), dh = MIN(mfx_depth.height, mfx_motion.height);
    const int32_t *cb = mfx_fsr_constants(sh, dw, dh, NULL, NULL);
    if (!cb) return;        // (not FSR's pass)
    NSUInteger w = (NSUInteger)cb[0], h = (NSUInteger)cb[1];
    float f[32]; memcpy(f, cb, sizeof f);
    end_pass();
    mfx_frame_depth = mfx_fit(mfx_depth, w, h, MTLTextureUsageShaderRead, 1); mfx_frame_motion = mfx_fit(mfx_motion, w, h, MTLTextureUsageShaderRead, 2);
    mfx_jitter[0] = f[16]; mfx_jitter[1] = f[17]; mfx_tan_half_fov = f[26]; mfx_stamp++;
    static int once; if (!once++) RN_LOG("FSR 3: frames between from its depth and motion vectors, %lux%lu (jitter %g,%g)\n", (unsigned long)w, (unsigned long)h, f[16], f[17]);
}
// 0: dispatch as usual; 1: the dispatch is not wanted
static int mfx_dispatch(RnRes *cs, RnShader *sh) {
    int role = mfx_role(cs->name);
    if (!mfx_on) return 0;
    if (role == 'p') {
        id<MTLTexture> d = nil, m = nil;
        for (int i = 0; i < dump_ncs; i++) if (dump_cs[i].write) { id<MTLTexture> t = dump_cs[i].t;
            if (t.pixelFormat == MTLPixelFormatR32Float) d = t; else if (t.pixelFormat == MTLPixelFormatRG16Float) m = t; }
        mfx_depth = d; mfx_motion = m;
        return 0;
    }
    if (role == 's') return 1;
    if (role == 'a') return mfx_upscale(sh);
    if (strcmp(sh->entry, "CS") != 0) return 0;
    // Dynamic FSR 3.1 prepare/dilate detection: writes R32Float depth + RG16Float motion of matching size with cbFSR3Upscaler
    id<MTLTexture> pd = nil, pm = nil;
    for (int i = 0; i < dump_ncs; i++) if (dump_cs[i].write) {
        id<MTLTexture> t = dump_cs[i].t;
        if (t.pixelFormat == MTLPixelFormatR32Float) pd = t;
        else if (t.pixelFormat == MTLPixelFormatRG16Float) pm = t;
    }
    if (pd && pm && pd.width == pm.width && pd.height == pm.height) {
        NSUInteger ow = 0, oh = 0;
        const int32_t *cb = mfx_fsr_constants(sh, pd.width, pd.height, &ow, &oh);
        if (cb) {
            mfx_depth = pd; mfx_motion = pm;
            mfx_w = (NSUInteger)cb[0]; mfx_h = (NSUInteger)cb[1]; mfx_ow = ow; mfx_oh = oh;
            static int prep_logged;
            if (!prep_logged++) RN_LOG("MetalFX: detected FSR3 prepare/dilate shader %.12s (%lux%lu -> %lux%lu)\n", cs->name, (unsigned long)mfx_w, (unsigned long)mfx_h, (unsigned long)mfx_ow, (unsigned long)mfx_oh);
            return 0;
        }
    }
    // Dynamic FSR 3.1 accumulate & intermediate pass handling (armed between prepare/dilate and accumulate in this frame)
    if (mfx_depth && mfx_motion && mfx_w && mfx_h) {
        NSUInteger ow = 0, oh = 0;
        const int32_t *cb = mfx_fsr_constants(sh, mfx_w, mfx_h, &ow, &oh);
        if (cb && (NSUInteger)cb[0] == mfx_w && (NSUInteger)cb[1] == mfx_h) {
            int has_u2 = 0, has_color_uav = 0, has_color_srv = 0;
            for (int i = 0; i < dump_ncs; i++) {
                id<MTLTexture> t = dump_cs[i].t;
                if (dump_cs[i].write) {
                    if (dump_cs[i].slot == 2) has_u2 = 1;
                    if ((dump_cs[i].slot == 0 || dump_cs[i].slot == 1) && mfx_is_color_fmt(t.pixelFormat) && t.width >= ow && t.height >= oh) has_color_uav = 1;
                } else if (dump_cs[i].slot != 3 && mfx_is_color_fmt(t.pixelFormat) && t.width >= mfx_w && t.height >= mfx_h) {
                    has_color_srv = 1;
                }
            }
            // FFXRHIAccumulateCS: 8x8x1, writes u0/u1 (upscaled colour) + u2 (rw_new_locks), reads jittered colour at render size
            if (sh->tg[0] == 8 && sh->tg[1] == 8 && sh->tg[2] == 1 && has_u2 && has_color_uav && has_color_srv) {
                static int acc_logged;
                if (!acc_logged++) RN_LOG("MetalFX: detected FSR3 accumulate shader %.12s (%lux%lu -> %lux%lu)\n", cs->name, (unsigned long)mfx_w, (unsigned long)mfx_h, (unsigned long)ow, (unsigned long)oh);
                return mfx_upscale(sh);
            }
            // Once MetalFX temporal scaler is active, skip FSR 3.1's private history/luma/reactivity passes between prepare and accumulate
            if (mfx && !has_color_uav) {
                static char skipped[16][13]; static int nskipped_fsr;
                int k = 0; while (k < nskipped_fsr && strncmp(skipped[k], cs->name, 12)) k++;
                if (k == nskipped_fsr && nskipped_fsr < 16) { snprintf(skipped[nskipped_fsr++], 13, "%.12s", cs->name); RN_LOG("MetalFX: skipping unused FSR3 pass %.12s\n", cs->name); }
                return 1;
            }
        }
    }
    return 0;
}
// RT_RN_LOG_CS=1 (with a frame dump and RT_RN_DUMP_CS_INPUTS=1): a line for each dispatch of the dumped frame: shader,
// entry point, the engine's event, and the textures it reads and writes
static void log_dispatch(RnRes *cs, RnShader *sh, uint32_t x, uint32_t y, uint32_t z) {
    static int on = -1; if (on < 0) on = getenv("RT_RN_LOG_CS") != NULL;
    if (!on || dump_state != 2) return;
    char line[900]; int k = snprintf(line, sizeof line, "  cs %.12s %s %ux%ux%u [%s]:", cs->name, sh->entry, x, y, z, ev_depth ? ev[ev_depth < 16 ? ev_depth - 1 : 15] : "-");
    for (int i = 0; i < dump_ncs && k < 840; i++) { id<MTLTexture> t = dump_cs[i].t;
        k += snprintf(line + k, sizeof line - k, " %s%u=%lux%lu/%lu(%p)", dump_cs[i].write ? "u" : "t", dump_cs[i].slot, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.pixelFormat, (__bridge void *)t); }
    RN_LOG("%s\n", line);
}
static void ctx_DispatchComputeShader(CPU *c) {
    uint32_t x = (uint32_t)A1, y = (uint32_t)A2, z = (uint32_t)A3;
    RnRes *cs = prepare_compute();
    dump_groups[0] = x; dump_groups[1] = y; dump_groups[2] = z;
    if (!cs) return;
    RnShader *sh = cs->data;
    { char nm[80]; snprintf(nm, sizeof nm, "%.12s(%ux%ux%u)", cs->name, x, y, z); trace(nm); }
    if (mfx_probe > 0) { mfx_probe--; RN_LOG("  probe: cs %.12s %s [%s] %ux%ux%u role %c\n", cs->name, sh->entry, ev_depth ? ev[ev_depth < 16 ? ev_depth - 1 : 15] : "-", x, y, z, mfx_role(cs->name) ? mfx_role(cs->name) : '-'); }
    if ((mfx_on || mfx_watch) && mfx_dispatch(cs, sh)) return;
    if (x && y && z) [X.cenc dispatchThreadgroups:MTLSizeMake(x, y, z) threadsPerThreadgroup:MTLSizeMake(sh->tg[0], sh->tg[1], sh->tg[2])];
    ndispatch++;
    if (mfx_watch && !mfx_on) {     // FSR 3 upscaling with MetalFX Frame Generation: capture dilated depth & motion vectors
        id<MTLTexture> d = nil, m = nil;
        for (int i = 0; i < dump_ncs; i++) if (dump_cs[i].write) { id<MTLTexture> t = dump_cs[i].t;
            if (t.pixelFormat == MTLPixelFormatR32Float) d = t; else if (t.pixelFormat == MTLPixelFormatRG16Float) m = t; }
        if (d && m && d.width == m.width && d.height == m.height) { mfx_depth = d; mfx_motion = m; mfx_note(sh); }
    }
    log_dispatch(cs, sh, x, y, z);
    dump_compute(sh);
    if (mfx_watch && !mfx_on && getenv("RT_RN_FSR_LOG")) {      // each compute shader once, with what it writes: to find FSR's passes
        static char seen[240][13]; static int nseen; int k = 0; while (k < nseen && strncmp(seen[k], cs->name, 12)) k++;
        if (k == nseen && nseen < 240) { snprintf(seen[nseen++], 13, "%.12s", cs->name); char line[600]; int n = snprintf(line, sizeof line, "FSR 3 watch: cs %.12s %s [%s] %ux%ux%u:", cs->name, sh->entry, ev_depth ? ev[ev_depth < 16 ? ev_depth - 1 : 15] : "-", x, y, z);
            for (int i = 0; i < dump_ncs && n < 540; i++) n += snprintf(line + n, sizeof line - n, " %s%u=%lux%lu/%lu", dump_cs[i].write ? "u" : "t", dump_cs[i].slot, (unsigned long)dump_cs[i].t.width, (unsigned long)dump_cs[i].t.height, (unsigned long)dump_cs[i].t.pixelFormat);
            RN_LOG("%s\n", line); }
    }
    if (hud_split()) end_pass();      // an encoder for each, for the HUD's times by label
    if (prof > 0) { char nm[64]; snprintf(nm, sizeof nm, "dispatch %.12s %ux%ux%u", cs->name, x * sh->tg[0], y * sh->tg[1], z * sh->tg[2]); prof_cut(nm); }
    else if (X.cb && !pass_open && cb_ops >= 96) rn_cmd_commit(nil, 0);
}
// void RHIDispatchIndirectComputeShader(FRHIBuffer *ArgumentBuffer, uint32 ArgumentOffset)
static void ctx_DispatchIndirectComputeShader(CPU *c) {
    RnRes *ab = rn_res_find(A1);
    if (!ab || !ab->obj) { ndispatch_skipped++; return; }
    // In an encoder of its own: the arguments are usually written by a dispatch just before, and are read when the
    // encoder they are used in starts
    if (X.cenc) end_pass();
    RnRes *cs = prepare_compute();
    if (!cs) return;
    RnShader *sh = cs->data;
    { char nm[80]; snprintf(nm, sizeof nm, "%.12s(indirect)", cs->name); trace(nm); }
    [X.cenc dispatchThreadgroupsWithIndirectBuffer:(__bridge id<MTLBuffer>)ab->obj indirectBufferOffset:(uint32_t)A2
                             threadsPerThreadgroup:MTLSizeMake(sh->tg[0], sh->tg[1], sh->tg[2])];
    ndispatch++;
    if (dump_state == 2 && getenv("RT_RN_LOG_CS")) RN_LOG("  (indirect, arguments at %u of a buffer of %llu bytes:)\n", (uint32_t)A2, (unsigned long long)ab->size);
    log_dispatch(cs, sh, 0, 0, 0);
    dump_compute(sh);
    if (hud_split()) end_pass();
    if (prof > 0) { char nm[64]; snprintf(nm, sizeof nm, "dispatch (indirect) %.12s", cs->name); prof_cut(nm); }
    else if (X.cb && !pass_open && cb_ops >= 96) rn_cmd_commit(nil, 0);
}

// ---- clears and copies ----
static _Atomic uint64_t npattern;
// void RHIClearUAVFloat(FRHIUnorderedAccessView *, const FVector4f &Values) / RHIClearUAVUint(.., const FUintVector4 &)
static void clear_uav(uint64_t uav, double v[4], const uint32_t raw[4]) {
    RnRes *r = rn_res_find(uav);
    if (!r) return;
    end_pass();
    if (r->kind == RN_RES_UAV && r->obj) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)r->obj;
        if (!(t.usage & MTLTextureUsageRenderTarget)) return;
        NSUInteger n = t.textureType == MTLTextureType3D ? t.depth : t.arrayLength * (t.textureType == MTLTextureTypeCube ? 6 : 1);
        for (NSUInteger i = 0; i < n; i++) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            MTLRenderPassColorAttachmentDescriptor *a = rp.colorAttachments[0];
            a.texture = t; a.loadAction = MTLLoadActionClear; a.storeAction = MTLStoreActionStore; a.clearColor = MTLClearColorMake(v[0], v[1], v[2], v[3]);
            if (t.textureType == MTLTextureType3D) a.depthPlane = i; else a.slice = i;
            [[rn_cmd() renderCommandEncoderWithDescriptor:rp] endEncoding];
        }
        nclears++; prof_cut("clear");
    } else if (r->kind == RN_RES_UAV_BUFFER) {
        RnBufferView *bv = r->data; RnRes *br = rn_res_find(bv->buffer);
        if (!br || !br->obj) return;
        id<MTLBuffer> mb = (__bridge id<MTLBuffer>)br->obj;
        // the element: the view's format gives its size (4 bytes for a structured or raw buffer); raw holds the four
        // components as the engine passed them (floats for a float clear)
        uint32_t eb = bv->format ? rd32(0x147e077e0ull + 0x30ull * bv->format + 0x18) : 4;
        uint8_t el[16]; memcpy(el, raw, 16);
        if (eb != 1 && eb != 2 && eb != 4 && eb != 8 && eb != 16) eb = 4;
        if (eb == 8 && bv->format && rd32(0x147e077e0ull + 0x30ull * bv->format + 0x1c) == 4) { for (int i = 0; i < 4; i++) memcpy(el + 2 * i, &raw[i], 2); }   // four 16-bit components
        int same = 1; for (uint32_t i = 1; i < eb; i++) if (el[i] != el[0]) same = 0;
        NSUInteger len = mb.length - (bv->offset < mb.length ? bv->offset : 0), at = mb.length - len;
        if (same) {
            id<MTLBlitCommandEncoder> blit = [rn_cmd() blitCommandEncoder];
            [blit fillBuffer:mb range:NSMakeRange(at, len) value:el[0]];
            [blit endEncoding];
        } else {        // a pattern: written to a buffer of its own and copied, in step with the commands around it
            id<MTLBuffer> src = [dev() newBufferWithLength:len options:MTLResourceStorageModeShared]; rn_track((__bridge void *)src, 4);
            uint8_t *p = src.contents; for (NSUInteger i = 0; i + eb <= len; i += eb) memcpy(p + i, el, eb);
            rn_blit_buffer(src, 0, mb, at, len);
            rn_release_later((void *)CFBridgingRetain(src));
            npattern++;
        }
        nclears++;
    }
}
static void ctx_ClearUAVFloat(CPU *c) { float f[4]; uint32_t u[4]; memcpy(f, PTR(A2), 16); memcpy(u, f, 16); double v[4] = { f[0], f[1], f[2], f[3] }; clear_uav(A1, v, u); }
static void ctx_ClearUAVUint(CPU *c) { uint32_t u[4]; memcpy(u, PTR(A2), 16); double v[4] = { u[0], u[1], u[2], u[3] }; clear_uav(A1, v, u); }
// void RHICopyTexture(FRHITexture *Source, FRHITexture *Dest, const FRHICopyTextureInfo &): FIntVector Size, SourcePosition,
// DestPosition; uint32 SourceSliceIndex, DestSliceIndex, NumSlices, SourceMipIndex, DestMipIndex, NumMips
static void ctx_CopyTexture(CPU *c) {
    RnRes *sr = rn_res_find(A1), *dr = rn_res_find(A2); uint64_t info = A3;
    if (!sr || !dr || !sr->obj || !dr->obj || sr->kind != RN_RES_TEXTURE || dr->kind != RN_RES_TEXTURE) return;
    id<MTLTexture> st = (__bridge id<MTLTexture>)sr->obj, dt = (__bridge id<MTLTexture>)dr->obj;
    if (st.sampleCount != dt.sampleCount) return;
    int32_t size[3], sp[3], dp[3]; memcpy(size, PTR(info), 12); memcpy(sp, PTR(info + 12), 12); memcpy(dp, PTR(info + 24), 12);
    uint32_t ss = rd32(info + 0x24), dsl = rd32(info + 0x28), nsl = rd32(info + 0x2c), sm = rd32(info + 0x30), dm = rd32(info + 0x34), nm = rd32(info + 0x38);
    uint64_t si = 0x147e077e0ull + 0x30ull * sr->format, di = 0x147e077e0ull + 0x30ull * dr->format;      // GPixelFormats[]: BlockSizeX, Y, BlockBytes
    uint32_t sbx = rd32(si + 0x0c), dbx = rd32(di + 0x0c), dby = rd32(di + 0x10), sbytes = rd32(si + 0x18), dbytes = rd32(di + 0x18);
    end_pass();
    id<MTLBlitCommandEncoder> blit = [rn_cmd() blitCommandEncoder];
    NSUInteger sslices = st.arrayLength * (st.textureType == MTLTextureTypeCube || st.textureType == MTLTextureTypeCubeArray ? 6 : 1),
               dslices = dt.arrayLength * (dt.textureType == MTLTextureTypeCube || dt.textureType == MTLTextureTypeCubeArray ? 6 : 1);
    for (uint32_t m = 0; m < (nm ? nm : 1); m++) {
        if (sm + m >= st.mipmapLevelCount || dm + m >= dt.mipmapLevelCount) break;
        NSUInteger sw = MAX(st.width >> (sm + m), 1), shh = MAX(st.height >> (sm + m), 1), sd = MAX(st.depth >> (sm + m), 1),
                   dw = MAX(dt.width >> (dm + m), 1), dh = MAX(dt.height >> (dm + m), 1), dd = MAX(dt.depth >> (dm + m), 1);
        NSUInteger w = size[0] > 0 ? MAX((NSUInteger)size[0] >> m, 1) : sw, h = size[0] > 0 ? MAX((NSUInteger)size[1] >> m, 1) : shh,
                   d = size[0] > 0 ? MAX((NSUInteger)size[2] >> m, 1) : sd;
        NSUInteger sx = (NSUInteger)sp[0] >> m, sy = (NSUInteger)sp[1] >> m, sz = (NSUInteger)sp[2] >> m, dx = (NSUInteger)dp[0] >> m, dy = (NSUInteger)dp[1] >> m, dz = (NSUInteger)dp[2] >> m;
        if (sx + w > sw || sy + h > shh || sz + d > sd || dx + w > dw || dy + h > dh || dz + d > dd) continue;
        if (dbx > 1 && sbx == 1 && sbytes == dbytes) {
            // Blocks a compute shader wrote as texels (a runtime virtual texture's tile, compressed on the GPU), into the
            // compressed texture they are blocks of: D3D copies between the two formats, a Metal blit only through a buffer.
            NSUInteger bw = size[0] > 0 ? MAX((NSUInteger)size[0] >> m, 1) : sw, bh = size[0] > 0 ? MAX((NSUInteger)size[1] >> m, 1) : shh;
            NSUInteger tw = MIN(bw * dbx, dw - MIN(dx, dw)), th = MIN(bh * dby, dh - MIN(dy, dh));
            { static int n; if (++n <= 4 || n == 1000) RN_LOG("copy %d of blocks into a compressed texture: %lux%lu of %lux%lu format %u at %lu,%lu -> %lux%lu format %u at %lu,%lu\n", n, (unsigned long)bw, (unsigned long)bh, (unsigned long)sw, (unsigned long)shh, sr->format, (unsigned long)sx, (unsigned long)sy, (unsigned long)dw, (unsigned long)dh, dr->format, (unsigned long)dx, (unsigned long)dy); }
            if (sx + bw > sw || sy + bh > shh || dx >= dw || dy >= dh || !tw || !th) continue;
            id<MTLBuffer> tmp = [dev() newBufferWithLength:bw * bh * sbytes options:MTLResourceStorageModePrivate]; rn_track((__bridge void *)tmp, 4);
            for (uint32_t i = 0; i < (nsl ? nsl : 1); i++) {
                if (ss + i >= sslices || dsl + i >= dslices) break;
                [blit copyFromTexture:st sourceSlice:ss + i sourceLevel:sm + m sourceOrigin:MTLOriginMake(sx, sy, 0) sourceSize:MTLSizeMake(bw, bh, 1)
                             toBuffer:tmp destinationOffset:0 destinationBytesPerRow:bw * sbytes destinationBytesPerImage:bw * bh * sbytes];
                [blit copyFromBuffer:tmp sourceOffset:0 sourceBytesPerRow:bw * sbytes sourceBytesPerImage:bw * bh * sbytes sourceSize:MTLSizeMake(tw, th, 1)
                           toTexture:dt destinationSlice:dsl + i destinationLevel:dm + m destinationOrigin:MTLOriginMake(dx, dy, 0)];
            }
            continue;
        }
        for (uint32_t i = 0; i < (nsl ? nsl : 1); i++) {
            if (ss + i >= sslices || dsl + i >= dslices) break;
            [blit copyFromTexture:st sourceSlice:ss + i sourceLevel:sm + m sourceOrigin:MTLOriginMake(sx, sy, sz) sourceSize:MTLSizeMake(w, h, d)
                        toTexture:dt destinationSlice:dsl + i destinationLevel:dm + m destinationOrigin:MTLOriginMake(dx, dy, dz)];
        }
    }
    [blit endEncoding];
    sr->copy_seq = rn_cmd_seq();
    { static int n; if (st.storageMode == MTLStorageModeShared && st.width >= 64 && !(st.usage & MTLTextureUsageRenderTarget) && (++n <= 12 || n == 200 || n == 2000)) RN_LOG("copy %d out of a CPU-written texture: %lux%lu format %u -> %lux%lu format %u, size %d,%d from %d,%d to %d,%d\n", n, (unsigned long)st.width, (unsigned long)st.height, sr->format, (unsigned long)dt.width, (unsigned long)dt.height, dr->format, size[0], size[1], sp[0], sp[1], dp[0], dp[1]); }
    ncopies++;
}
// void RHICopyBufferRegion(FRHIBuffer *Dest, uint64 DstOffset, FRHIBuffer *Source, uint64 SrcOffset, uint64 NumBytes)
static void ctx_CopyBufferRegion(CPU *c) {
    RnRes *dr = rn_res_find(A1), *sr = rn_res_find(A3); uint64_t doff = A2, soff = AN(4), n = AN(5);
    if (!sr || !dr || !sr->obj || !dr->obj || sr->kind != RN_RES_BUFFER || dr->kind != RN_RES_BUFFER) return;
    id<MTLBuffer> sb = (__bridge id<MTLBuffer>)sr->obj, db = (__bridge id<MTLBuffer>)dr->obj;
    if (!n || soff + n > sb.length || doff + n > db.length) return;
    end_pass();
    id<MTLBlitCommandEncoder> blit = [rn_cmd() blitCommandEncoder];
    [blit copyFromBuffer:sb sourceOffset:soff toBuffer:db destinationOffset:doff size:n];
    [blit endEncoding];
    ncopies++;
}
static void geo_stat(uint32_t n, uint32_t inst) {
    pthread_mutex_lock(&geo_mu);
    uint64_t v = (uint64_t)n * inst; int i = 0;
    char pass[48]; snprintf(pass, sizeof pass, "%.47s", pass_name);
    while (i < geo_npass && strcmp(geo_pass[i].pass, pass)) i++;
    if (i == geo_npass && geo_npass < 48) memcpy(geo_pass[geo_npass++].pass, pass, 48);
    if (i < 48) { geo_pass[i].verts += v; geo_pass[i].draws++; }
    RnRes *vs = X.pso && X.pso->data ? rn_res_find(((RnPipeline *)X.pso->data)->vs) : NULL;
    const char *vn = vs ? vs->name : "?";
    int k = 0, low = 0;      // the same mesh in the same pass with the same shader: one line
    for (; k < 12; k++) { if (geo_top[k].n == n && !strncmp(geo_top[k].vs, vn, 12) && !strcmp(geo_top[k].pass, pass)) break; if (geo_top[k].verts < geo_top[low].verts) low = k; }
    if (k < 12) { geo_top[k].verts += v; geo_top[k].inst += inst; geo_top[k].times++; }
    else if (v > geo_top[low].verts) { geo_top[low].verts = v; geo_top[low].n = n; geo_top[low].inst = inst; geo_top[low].times = 1; memcpy(geo_top[low].pass, pass, 48); snprintf(geo_top[low].vs, 16, "%.12s", vn); }
    pthread_mutex_unlock(&geo_mu);
}
static void geo_frame(void) {
    static uint64_t frame;
    if (geo_on) {
        geo_on = 0;
        pthread_mutex_lock(&geo_mu);
        uint64_t all = 0; for (int i = 0; i < geo_npass; i++) all += geo_pass[i].verts;
        RN_LOG("geometry of one frame: %.2f million vertices, %.2f million of them in %u indirect draws (%u more indirect draws not readable); by pass:\n", all / 1e6, geo_ind_verts / 1e6, geo_ind, geo_ind_unread);
        geo_ind = geo_ind_unread = 0; geo_ind_verts = 0;
        for (int r = 0; r < 10; r++) {
            int b = -1; for (int i = 0; i < geo_npass; i++) if (geo_pass[i].verts && (b < 0 || geo_pass[i].verts > geo_pass[b].verts)) b = i;
            if (b < 0) break;
            RN_LOG("  %6.2f million in %5u draws  %s\n", geo_pass[b].verts / 1e6, geo_pass[b].draws, geo_pass[b].pass); geo_pass[b].verts = 0;
        }
        RN_LOG("  the heaviest draws (not all of a mesh's draws need be counted in its line):\n");
        for (int r = 0; r < 12; r++) {
            int b = -1; for (int i = 0; i < 12; i++) if (geo_top[i].verts && (b < 0 || geo_top[i].verts > geo_top[b].verts)) b = i;
            if (b < 0) break;
            RN_LOG("  %6.2f million: %u indices, %u instances in %u draws, vertex shader %s, %s\n", geo_top[b].verts / 1e6, geo_top[b].n, geo_top[b].inst, geo_top[b].times, geo_top[b].vs, geo_top[b].pass);
            geo_top[b].verts = 0;
        }
        geo_npass = 0; memset(geo_pass, 0, sizeof geo_pass); memset(geo_top, 0, sizeof geo_top);
        pthread_mutex_unlock(&geo_mu);
    }
    { static int every; if (!every) every = getenv("RT_RN_GEO_EVERY") ? atoi(getenv("RT_RN_GEO_EVERY")) : 600; if (every < 2) every = 600; if (++frame % (unsigned)every == 0) geo_on = 1; }
}
// void RHIEndFrame(): a frame that presented nothing still has work to send
static void ctx_EndFrame(CPU *c) {
    home_thread = pthread_self(); home_known = 1;
    geo_frame();
    prof_flush(); rn_cmd_commit(nil, 0); frame_times(); prof_frame(); dump_frame();
    vis_frame++; vis_next = 0; vis_passes = 0;
    if (pick_live) {
        if (pick_now) { pick_now = 0; dump_picks(); }
        else if (secs() - pick_last >= 3) { pick_last = secs(); pick_now = 1; }
    }
    // (no pool of the frame's here any more: every RHI call has its own, rn_rhi.c; one kept from frame to frame on this
    // thread only left the other threads' autoreleased objects alive)
    later_drain();
    // (X.last stays: the next frame begins by asking for this one's occlusion results, and has to be able to wait for them)
}

void rn_draw_build(void) {
    rn_ctx_set(84, ctx_BeginRenderPass); rn_ctx_set(85, ctx_EndRenderPass);
    rn_ctx_set(63, ctx_SetViewport); rn_ctx_set(65, ctx_SetScissorRect); rn_ctx_set(62, ctx_SetStreamSource);
    rn_ctx_set(66, ctx_SetGraphicsPipelineState); rn_ctx_set(73, ctx_SetStencilRef);
    rn_ctx_set(67, ctx_SetShaderTexture); rn_ctx_set(15, ctx_SetShaderTexture);
    rn_ctx_set(68, ctx_SetShaderSampler); rn_ctx_set(16, ctx_SetShaderSampler);
    rn_ctx_set(71, ctx_SetShaderUniformBuffer); rn_ctx_set(20, ctx_SetShaderUniformBuffer);
    rn_ctx_set(72, ctx_SetShaderParameter); rn_ctx_set(21, ctx_SetShaderParameter);
    rn_ctx_set(75, ctx_DrawPrimitive); rn_ctx_set(78, ctx_DrawIndexedPrimitive);
    rn_ctx_set(70, ctx_SetShaderTexture); rn_ctx_set(19, ctx_SetShaderTexture);      // shader resource views
    rn_ctx_set(69, ctx_SetUAVParameter); rn_ctx_set(17, ctx_SetUAVParameter); rn_ctx_set(18, ctx_SetUAVParameter);
    rn_ctx_set(22, ctx_SetStaticUniformBuffers);
    rn_ctx_set(76, ctx_DrawPrimitiveIndirect); rn_ctx_set(77, ctx_DrawIndexedIndirect); rn_ctx_set(79, ctx_DrawIndexedPrimitiveIndirect);
    rn_ctx_set(3, ctx_SetComputePipelineState); rn_ctx_set(4, ctx_DispatchComputeShader); rn_ctx_set(5, ctx_DispatchIndirectComputeShader);
    rn_ctx_set(9, ctx_ClearUAVFloat); rn_ctx_set(10, ctx_ClearUAVUint);
    rn_ctx_set(87, ctx_CopyTexture); rn_ctx_set(88, ctx_CopyBufferRegion);
    rn_ctx_set(24, ctx_PushEvent); rn_ctx_set(25, ctx_PopEvent);
    rn_ctx_set(55, ctx_EndFrame);
}
