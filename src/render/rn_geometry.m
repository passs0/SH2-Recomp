// Pipelines with a geometry shader, through Metal Shader Converter's emulation: a Metal mesh pipeline whose object
// stage is the vertex shader (converted again for it, with a vertex-fetch function synthesized from the vertex
// declaration) and whose mesh stage is the geometry shader. The engine uses them to render into the slices of
// volumes (the colour-grading table, the translucency lighting volumes).
#import <Metal/Metal.h>
#include <stdlib.h>
#include <metal_irconverter/metal_irconverter.h>
#include "rn.h"

static IRFormat element_format(unsigned t) {     // EVertexElementType -> the DXGI format a D3D input layout would name
    static const IRFormat f[] = { 0, IRFormatR32Float, IRFormatR32G32Float, IRFormatR32G32B32Float, IRFormatR32G32B32A32Float,
        IRFormatR8G8B8A8Unorm, IRFormatR8G8B8A8Uint, IRFormatR8G8B8A8Unorm, IRFormatB8G8R8A8Unorm, IRFormatR16G16Sint, IRFormatR16G16B16A16Sint,
        IRFormatR16G16Snorm, IRFormatR16G16Float, IRFormatR16G16B16A16Float, IRFormatR16G16B16A16Snorm, IRFormatR16G16Uint,
        IRFormatR16G16B16A16Uint, IRFormatR16G16Unorm, IRFormatR16G16B16A16Unorm, IRFormatR10G10B10A2Unorm, IRFormatR32Uint };
    return t < sizeof f / sizeof *f ? f[t] : IRFormatUnknown;
}
static void reflect(IRShaderReflection *refl, IRShaderStage stage, RnShader *sh) {
    size_t n = IRShaderReflectionGetResourceCount(refl);
    IRResourceLocation *loc = calloc(n ? n : 1, sizeof *loc);
    IRShaderReflectionGetResourceLocations(refl, loc);
    memset(sh, 0, sizeof *sh);
    sh->stage = (uint32_t)stage;
    snprintf(sh->entry, sizeof sh->entry, "%s", IRShaderReflectionGetEntryPointFunctionName(refl));
    for (size_t i = 0; i < n && sh->nres < RN_SHADER_RES; i++) {
        sh->res[sh->nres].type = (uint8_t)loc[i].resourceType; sh->res[sh->nres].space = (uint8_t)loc[i].space;
        sh->res[sh->nres].slot = (uint16_t)loc[i].slot; sh->res[sh->nres].offset = loc[i].topLevelOffset; sh->nres++;
        if (loc[i].topLevelOffset + loc[i].sizeBytes > sh->args_size) sh->args_size = (uint32_t)(loc[i].topLevelOffset + loc[i].sizeBytes);
    }
    free(loc);
}
static id<MTLLibrary> library(IRMetalLibBinary *lib, const char *what) {
    size_t n = IRMetalLibGetBytecodeSize(lib);
    if (!n) return nil;
    void *b = malloc(n); IRMetalLibGetBytecode(lib, b);
    NSError *e = nil;
    id<MTLLibrary> ml = [(__bridge id<MTLDevice>)rn_gpu.mtl newLibraryWithData:dispatch_data_create(b, n, NULL, DISPATCH_DATA_DESTRUCTOR_FREE) error:&e];
    if (!ml) RN_LOG("geometry pipeline: Metal does not load the %s library: %s\n", what, e.localizedDescription.UTF8String);
    return ml;
}
static void fail(const char *what, IRError *err) {
    static _Atomic int n;
    if (n++ < 8) RN_LOG("geometry pipeline: %s (Metal Shader Converter error %u)\n", what, err ? IRErrorGetCode(err) : 0);
    if (err) IRErrorDestroy(err);
}

// decl: the engine's vertex declaration (FVertexDeclarationElementList: 8-byte elements, count at 0x88), or NULL.
// base: a mesh pipeline descriptor with everything but the functions. Returns the state, retained, and *out.
void *rn_geometry_pipeline(RnRes *vs, RnRes *gs, RnRes *ps, const uint8_t *decl, void *base_descriptor, RnGeo **out, char *why, size_t why_size) {
    *out = NULL; why[0] = 0;
    if (!vs->dxil || !gs->dxil || !ps->obj) { snprintf(why, why_size, "a shader's code is missing"); return NULL; }
    void *result = NULL;
    @autoreleasepool {
        IRCompiler *comp = IRCompilerCreate();
        IRCompilerSetMinimumGPUFamily(comp, IRGPUFamilyMetal3);
        { extern unsigned rn_ir_flags(void); if (rn_ir_flags()) IRCompilerSetCompatibilityFlags(comp, (IRCompatibilityFlags)rn_ir_flags()); }
        IRCompilerEnableGeometryAndTessellationEmulation(comp, true);
        IRCompilerSetStageInGenerationMode(comp, IRStageInCodeGenerationModeUseSeparateStageInFunction);
        IRCompilerSetInputTopology(comp, IRInputTopologyTriangle);
        IRError *err = NULL;
        IRObject *vin = IRObjectCreateFromDXIL(vs->dxil, vs->dxil_size, IRBytecodeOwnershipNone), *gin = IRObjectCreateFromDXIL(gs->dxil, gs->dxil_size, IRBytecodeOwnershipNone);
        IRObject *vout = IRCompilerAllocCompileAndLink(comp, NULL, vin, &err);
        if (!vout) fail("the vertex shader does not convert", err);
        err = NULL;
        IRObject *gout = vout ? IRCompilerAllocCompileAndLink(comp, NULL, gin, &err) : NULL;
        if (vout && !gout) fail("the geometry shader does not convert", err);
        if (vout && gout) {
            RnGeo *g = calloc(1, sizeof *g);
            IRMetalLibBinary *vlib = IRMetalLibBinaryCreate(), *glib = IRMetalLibBinaryCreate(), *slib = IRMetalLibBinaryCreate();
            IRShaderReflection *vrefl = IRShaderReflectionCreate(), *grefl = IRShaderReflectionCreate();
            IRObjectGetMetalLibBinary(vout, IRShaderStageVertex, vlib); IRObjectGetReflection(vout, IRShaderStageVertex, vrefl);
            IRObjectGetMetalLibBinary(gout, IRShaderStageGeometry, glib); IRObjectGetReflection(gout, IRShaderStageGeometry, grefl);
            reflect(vrefl, IRShaderStageVertex, &g->vs); reflect(grefl, IRShaderStageGeometry, &g->gs);
            IRVersionedVSInfo vi; IRVersionedGSInfo gi;
            if (IRShaderReflectionCopyVertexInfo(vrefl, IRReflectionVersion_1_0, &vi)) { g->vs_output_size = vi.info_1_0.vertex_output_size_in_bytes; IRShaderReflectionReleaseVertexInfo(&vi); }
            if (IRShaderReflectionCopyGeometryInfo(grefl, IRReflectionVersion_1_0, &gi)) { g->max_input_primitives = gi.info_1_0.max_input_primitives_per_mesh_threadgroup; g->gs_instances = gi.info_1_0.instance_count ? gi.info_1_0.instance_count : 1; IRShaderReflectionReleaseGeometryInfo(&gi); }
            // the input layout, as D3D12's RHI gives it: every element is ATTRIBUTE<AttributeIndex>
            IRVersionedInputLayoutDescriptor layout = { .version = IRInputLayoutDescriptorVersion_1 };
            unsigned nel = decl ? *(const uint32_t *)(decl + 0x88) : 0;
            for (unsigned i = 0; i < nel && i < 31; i++) {
                const uint8_t *e = decl + 8 * i; unsigned stride = e[4] | e[5] << 8, instanced = e[6] | e[7] << 8;
                layout.desc_1_0.semanticNames[i] = "ATTRIBUTE";
                layout.desc_1_0.inputElementDescs[i] = (IRInputElementDescriptor1){ .semanticIndex = e[3], .format = element_format(e[2]), .inputSlot = e[0],
                    .alignedByteOffset = e[1], .instanceDataStepRate = instanced ? 1 : 0,
                    .inputSlotClass = instanced ? IRInputClassificationPerInstanceData : IRInputClassificationPerVertexData };
                if (e[0] < 17) g->stride[e[0]] = stride;
                layout.desc_1_0.numElements = i + 1;
            }
            // An input the declaration does not have reads zeros, as in D3D: from stream 17, where a draw puts the
            // zero buffer (stride 0).
            const RnShader *plain = vs->data;
            for (unsigned i = 0; i < plain->nvin && layout.desc_1_0.numElements < 31; i++) {
                unsigned k = 0, n = layout.desc_1_0.numElements;
                while (k < nel && decl[8 * k + 3] != plain->vin[i].semantic_index) k++;
                if (k < nel) continue;
                layout.desc_1_0.semanticNames[n] = "ATTRIBUTE";
                layout.desc_1_0.inputElementDescs[n] = (IRInputElementDescriptor1){ .semanticIndex = plain->vin[i].semantic_index, .format = IRFormatR32G32B32A32Float,
                    .inputSlot = 17, .inputSlotClass = IRInputClassificationPerInstanceData, .instanceDataStepRate = 1 };
                layout.desc_1_0.numElements = n + 1;
            }
            if (!IRMetalLibSynthesizeStageInFunction(comp, vrefl, &layout, slib)) snprintf(why, why_size, "no vertex fetch function for its %u elements", nel);
            else {
                id<MTLLibrary> vl = library(vlib, "vertex"), gl = library(glib, "geometry"), sl = library(slib, "vertex fetch");
                NSError *e = nil;
                if (vl && gl && sl) {
                    MTLFunctionConstantValues *fc = [MTLFunctionConstantValues new];
                    BOOL tess = NO; int size = (int)g->vs_output_size;
                    [fc setConstantValue:&tess type:MTLDataTypeBool withName:@"tessellationEnabled"];
                    id<MTLFunction> vf = [vl newFunctionWithName:[NSString stringWithFormat:@"%s.dxil_irconverter_object_shader", g->vs.entry] constantValues:fc error:&e];
                    [fc setConstantValue:&size type:MTLDataTypeInt withName:@"vertex_shader_output_size_fc"];
                    id<MTLFunction> gf = vf ? [gl newFunctionWithName:@(g->gs.entry) constantValues:fc error:&e] : nil;
                    MTLFunctionConstantValues *pc = [MTLFunctionConstantValues new]; uint8_t no = 0;
                    [pc setConstantValue:&no type:MTLDataTypeBool withName:@"dualSourceBlendingEnabled"];
                    id<MTLFunction> ff = [(__bridge id<MTLLibrary>)ps->obj newFunctionWithName:@(((RnShader *)ps->data)->entry) constantValues:pc error:&e];
                    id<MTLFunction> sf = [sl newFunctionWithName:sl.functionNames.firstObject];
                    if (vf && gf && ff && sf) {
                        MTLMeshRenderPipelineDescriptor *d = (__bridge MTLMeshRenderPipelineDescriptor *)base_descriptor;
                        d.objectFunction = vf; d.meshFunction = gf; d.fragmentFunction = ff;
                        MTLLinkedFunctions *lf = [MTLLinkedFunctions new]; lf.functions = @[sf];
                        d.objectLinkedFunctions = lf;
                        id<MTLRenderPipelineState> st = [(__bridge id<MTLDevice>)rn_gpu.mtl newRenderPipelineStateWithMeshDescriptor:d options:MTLPipelineOptionNone reflection:nil error:&e];
                        if (st) result = (void *)CFBridgingRetain(st);
                    }
                }
                if (!result) snprintf(why, why_size, "%s", e ? e.localizedDescription.UTF8String : "a function is missing from a converted library");
            }
            if (result) *out = g; else free(g);
            IRShaderReflectionDestroy(vrefl); IRShaderReflectionDestroy(grefl);
            IRMetalLibBinaryDestroy(vlib); IRMetalLibBinaryDestroy(glib); IRMetalLibBinaryDestroy(slib);
        } else snprintf(why, why_size, "a shader does not convert for geometry emulation");
        if (vout) IRObjectDestroy(vout);
        if (gout) IRObjectDestroy(gout);
        IRObjectDestroy(vin); IRObjectDestroy(gin);
        IRCompilerDestroy(comp);
    }
    return result;
}
