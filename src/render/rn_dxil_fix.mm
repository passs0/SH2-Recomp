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
    static DxcCreateInstanceProc create; static int tried;
    if (!tried) {
        tried = 1;
        char own[4096], path[4200] = ""; uint32_t n = sizeof own; void *h = NULL;
        if (!_NSGetExecutablePath(own, &n)) { char *e = strrchr(own, '/'); if (e) { *e = 0; snprintf(path, sizeof path, "%s/../Frameworks/libdxcompiler.dylib", own); h = dlopen(path, RTLD_NOW | RTLD_LOCAL); } }
#ifdef RN_DXC_LIB
        if (!h) { snprintf(path, sizeof path, "%s", RN_DXC_LIB); h = dlopen(path, RTLD_NOW | RTLD_LOCAL); }
#endif
        if (h) create = (DxcCreateInstanceProc)dlsym(h, "DxcCreateInstance");
        if (create) fprintf(stderr, "[rn] DirectX Shader Compiler: %s\n", path);
        else fprintf(stderr, "[rn] DirectX Shader Compiler: libdxcompiler.dylib NOT FOUND: shaders that carry a wave size other than 32 will not convert, and what they draw will be missing\n");
    }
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

// White outlines along every dark edge: the tonemapper's sharpening takes a pixel next to pure black a little below
// zero, its log() of that is NaN, and Metal turns what D3D stores as black into white. Two guards, found by capturing
// the frame and reading the shader: log() gets max(x, FLT_MIN), and every value a pixel shader stores goes through
// select(isnan(v), 0, v). The DXIL is disassembled, the guards put in, and the text assembled again. (The converter
// must keep NaN semantics for the second to survive: IRCompatibilityFlagDisableNanInfOptimization, rn_shader.m; it costs
// no measurable frame time.) NULL: nothing to guard.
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
            static const char key[] = "call void @dx.op.storeOutput.f32(";
            size_t pos = 0;
            while (pos < s.size()) {
                size_t e = s.find('\n', pos); if (e == std::string::npos) e = s.size();
                std::string line = s.substr(pos, e - pos); pos = e + 1;
                // log() of a value the sharpening pushed below zero is NaN: log(max(x, FLT_MIN)) is what it comes to once the
                // NaN is stored as zero (black)
                static const char lkey[] = "call float @dx.op.unary.f32(i32 23, float ";
                size_t lg = line.find(lkey);
                if (lg != std::string::npos) {
                    size_t as_ = lg + sizeof lkey - 1, cl = line.find(')', as_);
                    if (cl != std::string::npos && line[as_] == '%') {
                        std::string v = line.substr(as_, cl - as_); char nm[48]; snprintf(nm, sizeof nm, "%%rnlg%d", k++);
                        t += "  " + std::string(nm) + " = call float @dx.op.binary.f32(i32 35, float " + v + ", float 0x3810000000000000)\n";
                        line = line.substr(0, as_) + nm + line.substr(cl);
                    }
                }
                size_t a = line.find(key);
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
                t += line; t += '\n';
            }
            HRESULT st = -1;
            if (k && lib->CreateBlobWithEncodingOnHeapCopy(t.data(), (UINT32)t.size(), 65001, &ll) >= 0 && as->AssembleToContainer(ll, &r) >= 0 && r
                && r->GetStatus(&st) >= 0 && st >= 0 && r->GetResult(&out) >= 0 && out) {
                *out_size = out->GetBufferSize(); result = malloc(*out_size); memcpy(result, out->GetBufferPointer(), *out_size);
            }
        }
        if (out) out->Release(); if (r) r->Release(); if (ll) ll->Release(); if (text) text->Release(); if (in) in->Release();
    }
done:
    if (as) as->Release(); if (comp) comp->Release(); if (lib) lib->Release();
    return result;
}
