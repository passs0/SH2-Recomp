// Buffers (vertex, index, structured, byte address...): an MTLBuffer in shared storage for each FRHIBuffer. On Apple
// Silicon the CPU and the GPU see the same memory, so a lock is the buffer's contents. A write lock of a buffer that
// was written before gets a new MTLBuffer (as D3D12 renames a buffer on a write lock): draws and dispatches encoded
// earlier and not yet run still read the old one. Without that they see the new contents, and when those are the
// arguments of an indirect dispatch the GPU can be sent off on work that takes minutes.
#import <Metal/Metal.h>
#include "rn.h"

// FRHIBuffer after FRHIResource (0x20 bytes in this engine): Size, Stride, Usage
enum { BUF_SIZE = 0x20, BUF_STRIDE = 0x24, BUF_USAGE = 0x28 };
static _Atomic uint64_t nbuffers, bytes, nrenamed, renamed_bytes;
#include <pthread.h>
enum { PEND = 64 };
static struct { RnRes *r; void *staging; uint32_t offset, size; } pend[PEND];      // write locks that end in a copy (rhi_LockBuffer)
static pthread_mutex_t pend_mu = PTHREAD_MUTEX_INITIALIZER;
int rn_on_encoding_thread(void);
typedef struct { uint64_t magic; void *st, *to; uint32_t offset, size; } Token;      // a copy waiting in a command list
#define TOKEN_MAGIC 0x59504f4346554252ull
int rn_buffer_token(uint64_t g); uint64_t rn_null_slot(int slot);
static int ordered_on(void) { static int on = -1; if (on < 0) on = !getenv("RT_RN_NO_ORDERED_LOCKS"); return on; }
static _Atomic uint64_t lock_stat[5], reads;     // write locks: of part of a buffer (renamed), copies in from another thread, first writes in place, other modes in place, copied in at the unlock

void rn_res_release(RnRes *r) {
    if (r->kind == RN_RES_BUFFER) { nbuffers--; bytes -= r->size; }
    if (r->kind == RN_RES_TEXTURE) rn_texture_released(r);
    if (r->kind == RN_RES_SRV_BUFFER || r->kind == RN_RES_UAV_BUFFER) { RnBufferView *v = r->data; if (v && v->typed) rn_release_later(v->typed); }
    if (r->kind == RN_RES_PIPELINE && r->data) free(((RnPipeline *)r->data)->geo);
    if (r->kind >= RN_RES_SHADER) free(r->data);
    free(r->srt); free(r->dxil);
    if (r->obj) rn_release_later(r->obj);
    if (r->fn) CFRelease(r->fn);
    if (r->fn_dual) CFRelease(r->fn_dual);
}

// FBufferRHIRef RHICreateBuffer(FRHICommandListBase &, uint32 Size, EBufferUsageFlags, uint32 Stride, ERHIAccess,
//                              FRHIResourceCreateInfo &)
static void rhi_CreateBuffer(CPU *c) {
    uint64_t self = A0, out = A1, cl = A2, size = (uint32_t)A3, info = AN(7);
    uint64_t array = info ? rd64(info + 8) : 0;                 // FResourceArrayInterface *ResourceArray: initial contents
    int without = info ? rd8(info + 0x28) & 1 : 0;              // bWithoutNativeResource: a shell, filled by a transfer later
    id<MTLBuffer> b = nil;
    if (size && !without) {
        b = [(__bridge id<MTLDevice>)rn_gpu.mtl newBufferWithLength:size options:MTLResourceStorageModeShared];
        rn_track((__bridge void *)b, 1);
        if (array) {    // GetResourceData() and GetResourceDataSize() (vtable slots 2 and 3 in this engine), before the Null RHI discards the array
            uint64_t a[1] = { array };
            uint64_t data = guest_call(c, rd64(rd64(array) + 0x10), 1, a);
            uint64_t n = (uint32_t)guest_call(c, rd64(rd64(array) + 0x18), 1, a);
            if (data && n) { memcpy(b.contents, PTR(data), n < size ? n : size); without = 2; }
            c->rcx = self; c->rdx = out; c->r8 = cl; c->r9 = size;
        }
    }
    rn_null_call(c, 41);
    if (b) {
        RnRes *r = rn_res_attach(rd64(out), RN_RES_BUFFER, (void *)CFBridgingRetain(b));
        r->size = size; r->data = b.contents; r->width = without == 2;      // (width: written before)
        r->copy_seq = rn_cmd_seq();     // (for a buffer: the command buffer it was made in. One never written here may still have been written by the GPU since)
        nbuffers++; bytes += size;
    }
}
// void *RHILockBuffer(FRHICommandListBase &, FRHIBuffer *, uint32 Offset, uint32 Size, EResourceLockMode)
static void rhi_LockBuffer(CPU *c) {
    RnRes *r = rn_res_find(A2);
    if (!r || (uint32_t)A3 > r->size) { RN_LOG("lock of buffer %llx, which has no Metal buffer\n", (unsigned long long)A2); abort(); }
    uint32_t offset = (uint32_t)A3, size = (uint32_t)AN(4), mode = (uint32_t)AN(5);
    // Part of a buffer that is neither dynamic nor volatile (D3D12 gives upload memory and copies it in at the unlock,
    // in the order of the commands): the same here. A new buffer with the old contents copied would lose what the
    // GPU has still to write to it (commands sent and not yet run: the frame before is still drawn while this one is
    // prepared), which showed as geometry flickering.
    // written before, by a lock or, as far as is known here, by the GPU: the commands sent since it was made may use it
    int used = r->width || r->copy_seq != rn_cmd_seq();
    if (mode == 0) { reads++; static _Atomic int n; static uint32_t seen[16][2]; uint32_t u = rd32(A2 + BUF_USAGE); int known = 0, k = n < 16 ? n : 16;
        for (int i = 0; i < k; i++) if (seen[i][0] == u && seen[i][1] == r->size) known = 1;
        if (!known && n < 16) { int i = n++; if (i < 16) { seen[i][0] = u; seen[i][1] = (uint32_t)r->size; RN_LOG("buffer read lock: usage %x, %llu bytes, %u at %u, written by a lock before: %u\n", u, (unsigned long long)r->size, size, offset, r->width); } } }
    if (mode == 1 && used && r->obj && (offset || size < r->size) && size && !(rd32(A2 + BUF_USAGE) & 6) && ordered_on()) {
        id<MTLBuffer> st = [(__bridge id<MTLDevice>)rn_gpu.mtl newBufferWithLength:size options:MTLResourceStorageModeShared];
        rn_track((__bridge void *)st, 4);
        pthread_mutex_lock(&pend_mu);
        int i = 0; while (i < PEND && pend[i].r) i++;
        if (i < PEND) { pend[i].r = r; pend[i].staging = (void *)CFBridgingRetain(st); pend[i].offset = offset; pend[i].size = size; }
        pthread_mutex_unlock(&pend_mu);
        if (i < PEND) { lock_stat[4]++; RET(G(st.contents)); return; }
    }
    if (mode == 1 && used && r->obj) {      // RLM_WriteOnly
        id<MTLBuffer> b = [(__bridge id<MTLDevice>)rn_gpu.mtl newBufferWithLength:r->size options:MTLResourceStorageModeShared];
        rn_track((__bridge void *)b, 6);
        if (offset || size < r->size) memcpy(b.contents, r->data, r->size);     // the rest of it stays as it was
        rn_release_later(r->obj);
        r->obj = (void *)CFBridgingRetain(b); r->data = b.contents;
        nrenamed++; renamed_bytes += r->size;
        if (offset || size < r->size) { lock_stat[0]++; uint32_t u = rd32(A2 + BUF_USAGE);
            static _Atomic int n; static uint32_t seen[24][2]; int known = 0, k = n < 24 ? n : 24;
            for (int i = 0; i < k; i++) if (seen[i][0] == u && seen[i][1] == r->size) known = 1;
            if (!known && n < 24) { int i = n++; if (i < 24) { seen[i][0] = u; seen[i][1] = (uint32_t)r->size; RN_LOG("part of a buffer write-locked: usage %x, %llu bytes, stride %u, locked %u at %u\n", u, (unsigned long long)r->size, rd32(A2 + BUF_STRIDE), size, offset); } } }
    }
    else if (mode == 1) lock_stat[2]++;
    else if (mode) { lock_stat[3]++; static _Atomic int n; if (n++ < 12) RN_LOG("buffer lock mode %u: usage %x, %llu bytes, locked %u at %u, written before %u\n", mode, rd32(A2 + BUF_USAGE), (unsigned long long)r->size, size, offset, r->width); }
    if (mode) r->width = 1;
    RET(G((uint8_t *)r->data + offset));
}
void rn_buffer_renames(uint64_t s[2]) { s[0] = nrenamed; s[1] = renamed_bytes; }
void rn_buffer_lock_stats(uint64_t s[6]) { for (int i = 0; i < 5; i++) s[i] = lock_stat[i]; s[5] = reads; }
// void FRHICommand::ExecuteAndDestruct(FRHICommandListBase &, FRHICommandListDebugContext &) of the copy's command
static void copy_command(CPU *c) { rn_buffer_token(rd64(A0 + 0x10)); }
static void unlock(CPU *c, int bottom) {
    RnRes *r = rn_res_find(A2);
    if (!r) return;
    void *st = NULL; uint32_t offset = 0, size = 0;
    pthread_mutex_lock(&pend_mu);
    for (int i = 0; i < PEND; i++) if (pend[i].r == r) { st = pend[i].staging; offset = pend[i].offset; size = pend[i].size; pend[i].r = NULL; break; }
    pthread_mutex_unlock(&pend_mu);
    if (!st) return;
    // The copy belongs where this unlock is in the order of the engine's commands, and that is not now: worker
    // threads record command lists that the render thread replays later, and this is such a list (or the immediate
    // one, not yet flushed). It goes into the list as a command of its own, which makes the copy when it is replayed
    // (rn_buffer_token).
    Token *t = calloc(1, sizeof *t);
    t->magic = TOKEN_MAGIC; t->st = st; t->to = r->obj && r->kind == RN_RES_BUFFER && (uint64_t)offset + size <= r->size ? (void *)CFRetain(r->obj) : NULL;
    t->offset = offset; t->size = size;
    if (bottom) { rn_buffer_token(G(t)); return; }       // UnlockBuffer_BottomOfPipe: this is the place
    if (!rn_on_encoding_thread()) lock_stat[1]++;
    // FRHICommandListBase (as FDynamicRHI::RHIEndRenderQuery_TopOfPipe adds its command): commands come
    // from the list's memory stack (top at +0x48, end at +0x50; 0x142ce2d00 gets it a new chunk) and are linked
    // through the pointer at +8. A command: vtable (ExecuteAndDestruct first), next, then its own fields.
    static uint64_t vt[2];
    if (!vt[0]) { vt[1] = 0x140b60060ull; vt[0] = rt_host_fn(copy_command, "buffer copy command"); }
    uint64_t list = A1, top = (rd64(list + 0x48) + 7) & ~7ull;
    if (top + 0x18 > rd64(list + 0x50)) {
        uint64_t a[2] = { list + 0x48, 0x20 };
        guest_call(c, 0x142ce2d00ull, 2, a);
        top = (rd64(list + 0x48) + 7) & ~7ull;
    }
    wr64(list + 0x48, top + 0x18);
    wr64(rd64(list + 8), top); wr64(list + 8, top + 8);
    wr64(top + 8, 0); wr64(top + 0x10, G(t)); wr64(top, G(vt));
    // With the engine's RHI thread, every flush of the immediate command list leaves a "fence candidate" on it, and
    // what empties them is FRHICommandListImmediate::RHIThreadFence(true) (0x143fc23d0), which the base class's
    // RHIUnlockBuffer calls here. Left out, the list grows by hundreds a frame and each flush copies it.
    if (list == 0x14825ee78ull && rd8(0x14825f471ull) && rd32(list + 0x1e0)) {
        uint64_t ref[2] = { 0, 0 }, a[3] = { list, G(ref), 1 };
        guest_call(c, 0x143fc23d0ull, 3, a);
        if (ref[0] && __atomic_fetch_sub((uint32_t *)PTR(ref[0] + 0x38), 1, __ATOMIC_SEQ_CST) == 1) { uint64_t d[1] = { ref[0] }; guest_call(c, 0x142be4320ull, 1, d); }
    }
}
static void rhi_UnlockBuffer(CPU *c) { unlock(c, 0); }
static void rhi_UnlockBufferBottom(CPU *c) { unlock(c, 1); }
// the "query" of an end-query command is one of ours: the copy, here in the order of the commands. 1 if it was
int rn_buffer_token(uint64_t g) {
    Token *t = g ? PTR(g) : NULL;
    if (!t || t->magic != TOKEN_MAGIC) return 0;
    t->magic = 0;
    if (t->to) { rn_blit_buffer((__bridge id<MTLBuffer>)t->st, 0, (__bridge id<MTLBuffer>)t->to, t->offset, t->size); CFRelease(t->to); }
    CFRelease(t->st);      // (the command buffer holds both until the copy has run)
    free(t);
    return 1;
}
// void RHITransferBufferUnderlyingResource(FRHIBuffer *Dest, FRHIBuffer *Src): Dest takes Src's contents and
// description, and Src becomes an empty shell (FRHIBuffer::TakeOwnership / ReleaseOwnership)
static void rhi_TransferBuffer(CPU *c) {
    uint64_t dst = A1, src = A2;
    RnRes *d = rn_res_find(dst), *s = rn_res_find(src);
    if (d && d->obj) { rn_release_later(d->obj); nbuffers--; bytes -= d->size; d->obj = NULL; d->size = 0; d->data = NULL; }
    if (s) {
        if (!d) d = rn_res_attach(dst, RN_RES_BUFFER, NULL);
        d->obj = s->obj; d->size = s->size; d->data = s->data; d->width = 1;
        s->obj = NULL; s->size = 0; s->data = NULL;
    }
    for (int o = BUF_SIZE; o <= BUF_USAGE; o += 4) { wr32(dst + o, src ? rd32(src + o) : 0); if (src) wr32(src + o, 0); }
}
void rn_buffer_stats(uint64_t *count, uint64_t *size) { *count = nbuffers; *size = bytes; }

void rn_buffer_build(void) {
    rn_rhi_set(40, rhi_TransferBuffer);
    rn_rhi_set(41, rhi_CreateBuffer);
    rn_rhi_set(43, rhi_LockBuffer);
    rn_rhi_set(45, rhi_UnlockBuffer);
    rn_rhi_set(197, rhi_LockBuffer);     // LockBuffer_BottomOfPipe: same arguments
    rn_rhi_set(198, rhi_UnlockBufferBottom);
}
