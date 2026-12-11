// Some of the game's compute shaders carry [WaveSize(64)] (Apple GPUs have waves of 32, and Metal Shader Converter
// refuses the shader), most of them without using any wave operation. For those the attribute is taken off: the DXIL
// is disassembled, the entry point's WaveSize property (tag 11) removed, and the text assembled again, with the
// DirectX Shader Compiler's library: the app's own copy (Contents/Frameworks/libdxcompiler.dylib), else the one the
// build was made with (the Makefile's DXC). A shader that does use wave operations is left alone: with waves of 32
// it would compute something else.
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <cstdio>
#include <string>
#include <regex>
#include <cstdlib>
#include <cstring>
#include "dxc/dxcapi.h"
static DxcCreateInstanceProc dxc_create(void) {
    // C++11 thread-safe static initialization: UE5 creates shaders across worker threads simultaneously at startup,
    // so a plain `tried` flag would let sibling threads see `create == NULL` while dlopen() is still running.
    static DxcCreateInstanceProc create = []() -> DxcCreateInstanceProc {
        char own[4096], path[4200] = ""; uint32_t n = sizeof own; void *h = NULL;
        if (!_NSGetExecutablePath(own, &n)) { char *e = strrchr(own, '/'); if (e) { *e = 0; snprintf(path, sizeof path, "%s/../Frameworks/libdxcompiler.dylib", own); h = dlopen(path, RTLD_NOW | RTLD_LOCAL); } }
#ifdef RN_DXC_LIB
        if (!h) { snprintf(path, sizeof path, "%s", RN_DXC_LIB); h = dlopen(path, RTLD_NOW | RTLD_LOCAL); }
#endif
        DxcCreateInstanceProc fn = h ? (DxcCreateInstanceProc)dlsym(h, "DxcCreateInstance") : NULL;
        if (fn) fprintf(stderr, "[rn] DirectX Shader Compiler: %s\n", path);
        else fprintf(stderr, "[rn] DirectX Shader Compiler: libdxcompiler.dylib NOT FOUND: shaders that carry a wave size other than 32 will not convert, and what they draw will be missing\n");
        return fn;
    }();
    return create;
}
extern "C" void *rn_dxil_without_wave_size(const void *dxil, size_t size, size_t *out_size) {
    DxcCreateInstanceProc create = dxc_create();
    if (!create) return NULL;
    IDxcLibrary *lib = NULL; IDxcCompiler *comp = NULL; IDxcAssembler *as = NULL;
    void *result = NULL;
    if (create(CLSID_DxcLibrary, __uuidof(IDxcLibrary), (void **)&lib) < 0 || create(CLSID_DxcCompiler, __uuidof(IDxcCompiler), (void **)&comp) < 0
        || create(CLSID_DxcAssembler, __uuidof(IDxcAssembler), (void **)&as) < 0) goto done;
    {
        IDxcBlobEncoding *in = NULL, *text = NULL, *ll = NULL; IDxcOperationResult *r = NULL; IDxcBlob *out = NULL;
        if (lib->CreateBlobWithEncodingFromPinned(dxil, (UINT32)size, 0, &in) >= 0 && comp->Disassemble(in, &text) >= 0 && text) {
            std::string s((const char *)text->GetBufferPointer(), text->GetBufferSize());
            while (!s.empty() && s.back() == 0) s.pop_back();
            if (s.find("dx.op.wave") == std::string::npos) {
                std::string t = std::regex_replace(s, std::regex(", i32 11, ![0-9]+"), "", std::regex_constants::format_first_only);
                HRESULT st = -1;
                if (t != s && lib->CreateBlobWithEncodingOnHeapCopy(t.data(), (UINT32)t.size(), 65001, &ll) >= 0 && as->AssembleToContainer(ll, &r) >= 0 && r
                    && r->GetStatus(&st) >= 0 && st >= 0 && r->GetResult(&out) >= 0 && out) {
                    *out_size = out->GetBufferSize(); result = malloc(*out_size); memcpy(result, out->GetBufferPointer(), *out_size);
                }
            }
        }
        if (out) out->Release(); if (r) r->Release(); if (ll) ll->Release(); if (text) text->Release(); if (in) in->Release();
    }
done:
    if (as) as->Release(); if (comp) comp->Release(); if (lib) lib->Release();
    return result;
}

// White outlines along dark edges: sharpening or temporal ringing takes a pixel next to pure black below zero,
// log()/pow()/sqrt()/rsqrt() of that is NaN, and Metal turns NaN UV lookups and UNORM stores into white (D3D gives
// black). Guards applied to pixel shaders (and log/sqrt/rsqrt in compute shaders):
//   - log() (23) and rsqrt() (25) inputs clamped via FMax(x, FLT_MIN / HALF_MIN)
//   - sqrt() (24) inputs clamped via FMax(x, 0.0)
//   - every pixel shader storeOutput.{f32,f16} value goes through select(isnan(v), 0, v)
// When FMax is inserted into a module that does not already declare @dx.op.binary.{f32,f16}, the declaration is
// added so DXC assembly never fails silently. (Metal Shader Converter also keeps NaN semantics and clamps NaN
// sample coordinates to 0 via IRCompatibilityFlagDisableNanInfOptimization | IRCompatibilityFlagSampleNanToZero.)
// NULL: nothing to guard.
extern "C" void *rn_dxil_nan_guard(const void *dxil, size_t size, size_t *out_size) {
    DxcCreateInstanceProc create = dxc_create();
    if (!create) return NULL;
    IDxcLibrary *lib = NULL; IDxcCompiler *comp = NULL; IDxcAssembler *as = NULL;
    void *result = NULL;
    if (create(CLSID_DxcLibrary, __uuidof(IDxcLibrary), (void **)&lib) < 0 || create(CLSID_DxcCompiler, __uuidof(IDxcCompiler), (void **)&comp) < 0
        || create(CLSID_DxcAssembler, __uuidof(IDxcAssembler), (void **)&as) < 0) goto done;
    {
        IDxcBlobEncoding *in = NULL, *text = NULL, *ll = NULL; IDxcOperationResult *r = NULL; IDxcBlob *out = NULL;
        if (lib->CreateBlobWithEncodingFromPinned(dxil, (UINT32)size, 0, &in) >= 0 && comp->Disassemble(in, &text) >= 0 && text) {
            std::string s((const char *)text->GetBufferPointer(), text->GetBufferSize());
            while (!s.empty() && s.back() == 0) s.pop_back();
            std::string t; t.reserve(s.size() + 4096); int k = 0;
            bool has_bin_f32 = false, has_bin_f16 = false;
            bool used_bin_f32 = false, used_bin_f16 = false;
            size_t pos = 0;
            while (pos < s.size()) {
                size_t e = s.find('\n', pos); if (e == std::string::npos) e = s.size();
                std::string line = s.substr(pos, e - pos); pos = e + 1;
                if (line.find("declare ") != std::string::npos) {
                    if (line.find("@dx.op.binary.f32(") != std::string::npos) has_bin_f32 = true;
                    if (line.find("@dx.op.binary.f16(") != std::string::npos) has_bin_f16 = true;
                    t += line; t += '\n';
                    continue;
                }
                // Clamp domain-restricted unary f32 ops: Log (23) -> FLT_MIN, Sqrt (24) -> 0.0, Rsqrt (25) -> FLT_MIN.
                // Match @dx.op.unary.f32( directly so fast-math flags between 'call' and the symbol are not missed.
                size_t u32 = line.find("@dx.op.unary.f32(");
                if (u32 != std::string::npos) {
                    size_t p = u32 + 17;
                    const char *min_lit = NULL;
                    if (!line.compare(p, 14, "i32 23, float "))      { min_lit = "0x3810000000000000"; p += 14; }
                    else if (!line.compare(p, 14, "i32 24, float ")) { min_lit = "0.000000e+00";       p += 14; }
                    else if (!line.compare(p, 14, "i32 25, float ")) { min_lit = "0x3810000000000000"; p += 14; }
                    if (min_lit) {
                        size_t cl = line.find(')', p);
                        if (cl != std::string::npos && p < cl && line[p] == '%') {
                            std::string v = line.substr(p, cl - p); char nm[48]; snprintf(nm, sizeof nm, "%%rnlg%d", k++);
                            t += "  " + std::string(nm) + " = call float @dx.op.binary.f32(i32 35, float " + v + ", float " + min_lit + ")\n";
                            line = line.substr(0, p) + nm + line.substr(cl);
                            used_bin_f32 = true;
                        }
                    }
                }
                // Clamp domain-restricted unary f16 ops: Log (23) -> HALF_MIN, Sqrt (24) -> 0.0h, Rsqrt (25) -> HALF_MIN.
                size_t u16 = line.find("@dx.op.unary.f16(");
                if (u16 != std::string::npos) {
                    size_t p = u16 + 17;
                    const char *min_lit = NULL;
                    if (!line.compare(p, 13, "i32 23, half "))      { min_lit = "0xH0400"; p += 13; }
                    else if (!line.compare(p, 13, "i32 24, half ")) { min_lit = "0xH0000"; p += 13; }
                    else if (!line.compare(p, 13, "i32 25, half ")) { min_lit = "0xH0400"; p += 13; }
                    if (min_lit) {
                        size_t cl = line.find(')', p);
                        if (cl != std::string::npos && p < cl && line[p] == '%') {
                            std::string v = line.substr(p, cl - p); char nm[48]; snprintf(nm, sizeof nm, "%%rnlg%d", k++);
                            t += "  " + std::string(nm) + " = call half @dx.op.binary.f16(i32 35, half " + v + ", half " + min_lit + ")\n";
                            line = line.substr(0, p) + nm + line.substr(cl);
                            used_bin_f16 = true;
                        }
                    }
                }
                size_t a = line.find("@dx.op.storeOutput.f32(");
                if (a != std::string::npos) {
                    size_t close = line.find(')', a), f = close == std::string::npos ? std::string::npos : line.rfind("float ", close);
                    if (f != std::string::npos && f + 6 < close && line[f + 6] == '%') {
                        std::string v = line.substr(f + 6, close - f - 6); char nm[48];
                        snprintf(nm, sizeof nm, "%%rnnan%d", k++);
                        t += "  " + std::string(nm) + " = fcmp uno float " + v + ", " + v + "\n";
                        t += "  " + std::string(nm) + "v = select i1 " + nm + ", float 0.000000e+00, float " + v + "\n";
                        line = line.substr(0, f + 6) + nm + "v" + line.substr(close);
                    }
                }
                size_t a16 = line.find("@dx.op.storeOutput.f16(");
                if (a16 != std::string::npos) {
                    size_t close = line.find(')', a16), f = close == std::string::npos ? std::string::npos : line.rfind("half ", close);
                    if (f != std::string::npos && f + 5 < close && line[f + 5] == '%') {
                        std::string v = line.substr(f + 5, close - f - 5); char nm[48];
                        snprintf(nm, sizeof nm, "%%rnnan%d", k++);
                        t += "  " + std::string(nm) + " = fcmp uno half " + v + ", " + v + "\n";
                        t += "  " + std::string(nm) + "v = select i1 " + nm + ", half 0xH0000, half " + v + "\n";
                        line = line.substr(0, f + 5) + nm + "v" + line.substr(close);
                    }
                }
                t += line; t += '\n';
            }
            if (k) {
                std::string decls;
                if (used_bin_f32 && !has_bin_f32) decls += "declare float @dx.op.binary.f32(i32, float, float) nounwind readnone\n";
                if (used_bin_f16 && !has_bin_f16) decls += "declare half @dx.op.binary.f16(i32, half, half) nounwind readnone\n";
                if (!decls.empty()) {
                    size_t ins = t.find("\nattributes #");
                    if (ins == std::string::npos) ins = t.find("\n!llvm.");
                    if (ins == std::string::npos) ins = t.find("\n!dx.");
                    if (ins != std::string::npos) t.insert(ins + 1, decls);
                    else t += "\n" + decls;
                }
                HRESULT st = -1;
                if (lib->CreateBlobWithEncodingOnHeapCopy(t.data(), (UINT32)t.size(), 65001, &ll) >= 0 && as->AssembleToContainer(ll, &r) >= 0 && r
                    && r->GetStatus(&st) >= 0 && st >= 0 && r->GetResult(&out) >= 0 && out) {
                    *out_size = out->GetBufferSize(); result = malloc(*out_size); memcpy(result, out->GetBufferPointer(), *out_size);
                } else {
                    static int err_logged;
                    if (err_logged++ < 5) {
                        IDxcBlobEncoding *eb = NULL;
                        if (r && r->GetErrorBuffer(&eb) >= 0 && eb) {
                            fprintf(stderr, "[rn] rn_dxil_nan_guard assemble failed (st=0x%x): %.*s\n", (unsigned)st, (int)eb->GetBufferSize(), (const char *)eb->GetBufferPointer());
                            eb->Release();
                        } else {
                            fprintf(stderr, "[rn] rn_dxil_nan_guard assemble failed (st=0x%x)\n", (unsigned)st);
                        }
                    }
                }
            }
        }
        if (out) out->Release(); if (r) r->Release(); if (ll) ll->Release(); if (text) text->Release(); if (in) in->Release();
    }
done:
    if (as) as->Release(); if (comp) comp->Release(); if (lib) lib->Release();
    return result;
}
