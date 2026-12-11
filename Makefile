# SILENT HILL 2 (2024) on Recomp-Framework (framework/, a git submodule): static recompilation of the Windows
# release to native arm64 macOS. The goal is a native Metal renderer, as in DOOM-Eternal-Recomp and RE1-Remake-Recomp:
# Unreal Engine 5.1's D3D12 RHI replaced at the engine's own RHI interface (tools/native.txt, tools/patches.txt ->
# src/render), so no Direct3D runs at all.
#   make gen                    translate SHProto-Win64-Shipping.exe (orig.exe) to C in gen/
#   make -j8 boot               build the runtime + translated game
#   make app                    build/SILENT HILL 2.app
#   make render                 compile check of the renderer alone
FW        = framework
PYTHON    = .venv/bin/python
BUILD     = build
GAME_EXE ?= orig.exe
APP_NAME  = SilentHill2
APP_FILE  = SILENT HILL 2
APP_DISPLAY = SILENT HILL 2
BUNDLE_ID = com.sh2-recomp.silent-hill-2
APP_CATEGORY = public.app-category.adventure-games
GAME_SRC  = src/game.c
NATIVE    = tools/native.txt
PATCHES   = tools/patches.txt

# The GOG 1.0.10 (build 79785) build of the exe that tools/ and src/render are mapped against.
SHA_GOG ?= 0ed4160d735a0f5ec44530e0a5979eee8c1c1bc12f447eb9bf1b20e2db6daf2c

# the native Metal renderer, and the game's DLLs that contain code the exe links against, translated as modules
EXTRA_LIBS_FORCE = $(BUILD)/librender.a $(BUILD)/libtbb.a
# Wwise's plugin DLLs (rules further down): module name (the DLL's, in lower case), DLL name, base
WWISE_PLUGINS = akcompressor:AkCompressor:161000000 akconvolutionreverb:AkConvolutionReverb:161100000 akdelay:AkDelay:161200000 \
    akflanger:AkFlanger:161300000 akguitardistortion:AkGuitarDistortion:161400000 akharmonizer:AkHarmonizer:161500000 \
    akmatrixreverb:AkMatrixReverb:161600000 akmotion:AkMotion:161700000 akparametriceq:AkParametricEQ:161800000 \
    akpeaklimiter:AkPeakLimiter:161900000 akpitchshifter:AkPitchShifter:161a00000 akreflect:AkReflect:161b00000 \
    akroomverb:AkRoomVerb:161c00000 aksilencegenerator:AkSilenceGenerator:161d00000 aksinetone:AkSineTone:161e00000 \
    akstereodelay:AkStereoDelay:161f00000 aktremolo:AkTremolo:162000000 masteringsuite:MasteringSuite:162100000
EXTRA_LIBS_FORCE += $(foreach p,$(WWISE_PLUGINS),$(BUILD)/lib$(word 1,$(subst :, ,$(p))).a)

# macOS 15 and later. Only MetalFX frame generation needs macOS 26 (checked when it is switched on, rn_viewport.m).
MACOS_MIN = 15.0
# The translated game is 94 MB of x86 code: debug info for it alone would take tens of GB of objects. The generated
# code is built without -g (GEN_DEBUG=-g1 or -g brings it back for a debugging session).
GEN_DEBUG ?=
GEN_CFLAGS = -O2 $(GEN_DEBUG) $(ARCH) -mmacosx-version-min=$(MACOS_MIN) $(GEN_WARN) -I$(FW)/runtime
include $(FW)/recomp.mk
CFLAGS := $(filter-out -O1 -g,$(CFLAGS)) -O3
LDFLAGS += -mmacosx-version-min=$(MACOS_MIN) -Wl,-dead_strip -Wl,-S,-x   # (-S -x: no debug info, no local symbols: 12 MB less)
# Apple's Metal Shader Converter (developer.apple.com/metal/shader-converter): the game's shaders are DXIL, and
# src/render/rn_shader.m converts them with its library. Its installer puts it in /usr/local.
# The installer brings its own copy (prebuilt/metal-shaderconverter, see setup/macos/build_installer.sh). The app
# carries the library in Contents/Frameworks, so it runs on a Mac that does not have the converter installed.
MSC ?= $(if $(wildcard prebuilt/metal-shaderconverter/include),prebuilt/metal-shaderconverter,/usr/local)
LDFLAGS += -L$(MSC)/lib -lmetalirconverter -Wl,-rpath,@executable_path/../Frameworks -Wl,-rpath,$(abspath $(MSC))/lib -lc++ -framework MetalFX -lz
APP_FLAGS += --lib $(MSC)/lib/libmetalirconverter.dylib
# The DirectX Shader Compiler (github.com/microsoft/DirectXShaderCompiler; the Vulkan SDK installs it in /usr/local):
# src/render/rn_dxil_fix.mm is compiled against its header and opens its library for the shaders that carry a wave
# size the converter refuses. The installer brings its own copy (prebuilt/dxc), and the app carries the library in
# Contents/Frameworks.
DXC ?= $(if $(wildcard prebuilt/dxc/include),prebuilt/dxc,/usr/local)
APP_FLAGS += --lib $(DXC)/lib/libdxcompiler.dylib
APP_FLAGS += --min-macos $(MACOS_MIN)
# No Vulkan: the framework's loader bridge (runtime/vulkan.c) is left out of the link, and src/render/rn_host.c
# provides what the window code expects from it. (recomp.mk already listed vulkan.o as a prerequisite of boot, so it
# is still compiled, but never linked.)
FW_RT_C := $(filter-out vulkan.c,$(FW_RT_C))
APP_FLAGS += --no-vulkan

# ---- the native Metal renderer (src/render): Objective-C and C, one static library, force-loaded so its natives
# (the names in tools/native.txt and tools/patches.txt) are linked
RENDER_SRC = $(wildcard src/render/*.m) $(wildcard src/render/*.c) $(wildcard src/render/*.mm)
RENDER_OBJ = $(patsubst %,$(BUILD)/render/%.o,$(notdir $(RENDER_SRC)))
RENDER_HDR = $(wildcard src/render/*.h) $(FW_HDR)
RENDER_CFLAGS = $(CFLAGS) -O3 -Isrc/render -I$(MSC)/include -Wall -Wno-unused-function -Wno-unused-variable -Wno-unused-but-set-variable \
                -Werror=implicit-function-declaration
$(BUILD)/render/%.m.o: src/render/%.m $(RENDER_HDR)
	@mkdir -p $(dir $@)
	$(CC) $(RENDER_CFLAGS) -fobjc-arc -c $< -o $@
# (C++ for the DirectX Shader Compiler's interfaces; its library is opened when a shader needs it)
$(BUILD)/render/%.mm.o: src/render/%.mm $(RENDER_HDR)
	@mkdir -p $(dir $@)
	@[ -f $(DXC)/include/dxc/dxcapi.h ] || { echo "error: the DirectX Shader Compiler's header was not found in $(DXC)/include/dxc (it comes with the Vulkan SDK, or set DXC=<its prefix>)" >&2; exit 1; }
	$(CXX) -std=c++17 -O3 -arch arm64 -mmacosx-version-min=$(MACOS_MIN) -I$(DXC)/include $(if $(wildcard $(DXC)/include/dxc/wsl/stubs),-I$(DXC)/include/dxc/wsl/stubs) -I$(MSC)/include -DRN_DXC_LIB='"$(abspath $(DXC))/lib/libdxcompiler.dylib"' -Wno-everything -c $< -o $@
$(BUILD)/render/%.c.o: src/render/%.c $(RENDER_HDR)
	@mkdir -p $(dir $@)
	$(CC) $(RENDER_CFLAGS) -c $< -o $@
$(BUILD)/librender.a: $(RENDER_OBJ)
	rm -f $@; ar rcs $@ $^
$(RENDER_OBJ): | check-msc
check-msc:
	@[ -f $(MSC)/include/metal_irconverter/metal_irconverter.h ] || { echo "error: Metal Shader Converter is not installed in $(MSC) (get it from developer.apple.com/metal/shader-converter)" >&2; exit 1; }
.PHONY: check-msc
render: $(BUILD)/librender.a
.PHONY: render

# Intel TBB (tbb.dll, next to the exe): the exe imports 14 of its functions (task groups, spin_rw_mutex). Its preferred
# base, 0x180000000, is where arm64 macOS maps its shared cache, so it is translated rebased into the framework's DLL
# range. Lock-free multithreaded C++: keeps x86 ordering.
TBB_DLL ?= orig_tbb.dll
$(eval $(call MODULE_RULES,tbb,$(TBB_DLL),gen_tbb,--rebase 160000000))
gen-dll: gen-tbb
.PHONY: gen-dll

# Wwise's effect and source plugins (SHProto/Plugins/Wwise/ThirdParty/x64_vc170/Release/bin): the sound engine loads
# each with LoadLibrary and takes its plugins from the exported g_pAKPluginList. Without them every sound, bus and
# music transition that uses one (the silence generator, EQ, compressor, limiter, reverbs...) fails. Each is a small
# DLL with a static CRT that imports only kernel32; name:base, 1 MB apart in the framework's DLL range.
define WWISE_RULE
$(eval $(call MODULE_RULES,$(1),orig_wwise_$(2).dll,gen_wwise_$(1),--rebase $(3)))
gen-dll: gen-$(1)
endef
$(foreach p,$(WWISE_PLUGINS),$(eval $(call WWISE_RULE,$(word 1,$(subst :, ,$(p))),$(word 2,$(subst :, ,$(p))),$(word 3,$(subst :, ,$(p))))))

# Translating with another build's addresses would replace the wrong functions: refuse an unknown exe.
gen: patch-framework check-exe
patch-framework:
	@if [ -f tools/framework.patch ] && [ -d $(FW)/runtime ]; then \
		patch -p1 -d $(FW) -f -R -s -C < tools/framework.patch >/dev/null 2>&1 || \
		patch -p1 -d $(FW) -f -N -s < tools/framework.patch; \
	fi
.PHONY: patch-framework
boot: patch-framework
runtime: patch-framework
check-exe:
	@if [ "$(SKIP_EXE_CHECK)" = "1" ]; then \
		echo "warning: skipping exe SHA-256 check (SKIP_EXE_CHECK=1)"; \
	elif [ -z "$(SHA_GOG)" ]; then \
		echo "error: SHA_GOG is not set in Makefile yet; remap tools/ and src/render/ against your GOG $(GAME_EXE) first (or pass SKIP_EXE_CHECK=1)" >&2; exit 1; \
	else \
		sha=$$(shasum -a 256 "$(GAME_EXE)" 2>/dev/null | cut -d' ' -f1); \
		[ "$$sha" = "$(SHA_GOG)" ] || { echo "error: $(GAME_EXE) is not the supported GOG release of SHProto-Win64-Shipping.exe (SHA-256 $$sha)" >&2; exit 1; }; \
	fi
.PHONY: check-exe

pack-image:
	python3 tools/pack_image.py "$(GAME_EXE)" "$(BUILD)/$(APP_FILE).app/Contents/Resources/game.rimg"
.PHONY: pack-image
