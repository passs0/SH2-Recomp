<p align="center"><img src="docs/logo.png" alt="SILENT HILL 2" width="256"></p>

# SILENT HILL 2 Recomp (GOG Fork)

> [!IMPORTANT]
> **Work in progress:** This fork adapts [NightSightProductions/SH2-Recomp](https://github.com/NightSightProductions/SH2-Recomp) for the **GOG** Windows release. Steam ownership checks, Steam library lookup, and Steam Play integration have been removed/replaced, **but the GOG binary SHA-256 hashes and hardcoded guest addresses in `tools/` and `src/render/` still need to be remapped against an actual GOG copy of `SHProto-Win64-Shipping.exe`**.

**SILENT HILL 2 Recomp** is a native Apple Silicon port of **SILENT HILL 2** (Bloober Team / Konami, 2024), made by
statically recompiling the original Windows release.

The game's own 64-bit Windows executable is translated, function by function, into C and compiled for arm64, so
Unreal Engine 5.1 and the game code run natively on macOS, with no Wine, no Rosetta and no x86 emulation at run
time. The parts that talked to Windows (windows and input, files, threads, audio, Steam) are replaced with native
implementations. The renderer runs natively on **Metal**: Unreal's Direct3D 12 backend is replaced as a whole, at
the engine's own `FDynamicRHI` interface, so no Direct3D runs, not even a translation layer.

This is an unofficial community project. It is not affiliated with or endorsed by Konami or Bloober Team.
**You need your own copy of the game**: none of the game's code or data files are included in this repository.

<p align="center"><img src="docs/screenshot.jpg" alt="SILENT HILL 2 running natively on Apple Silicon" width="800"></p>

## Requirements

  - A Mac with Apple Silicon.
  - 16 GB of memory is highly recommended as the minimum.
  - macOS 15 or later. MetalFX frame generation needs macOS 26.
  - Your own copy of SILENT HILL 2 from GOG (the Windows release, fully updated).

## Installation

  1. Install SILENT HILL 2 from GOG using [Heroic Games Launcher](https://heroicgameslauncher.com/),
     [CrossOver](https://www.codeweavers.com/crossover), or Whisky (or extract the GOG offline installer).
  2. Download `SH2-Recomp-macOS.dmg` from the Releases page.
  3. Open it and run **Install SILENT HILL 2 Recomp**. The installer finds your copy of the game, checks that it
     is the supported release, and builds the game on your Mac. The build takes about 20 minutes, needs about
     5 GB of temporary disk space, an internet connection and Apple's Command Line Tools (the installer
     offers to install them).
  4. Start **SILENT HILL 2** from Applications.

Note: release builds are not notarized by Apple yet, so macOS blocks the installer the first time it is opened.
To allow it, go to **System Settings > Privacy & Security** and click **Open Anyway**.

  - The installer contains no part of the game. The translated code is made on your Mac, from your own copy.
  - To remove the port, run the installer again and choose **Uninstall SILENT HILL 2 Recomp**. Your saved games
    and settings are kept.

## How It Works

SILENT HILL 2 Recomp is built on [Recomp-Framework](https://github.com/NightSightProductions/Recomp-Framework),
NightSightProductions' static recompiler, included as the `framework/` submodule.

  - The framework's translator reads the executable, Intel TBB and the Wwise plugin DLLs, and translates every
    function into C that runs against the original x86-64 register state, with guest memory mapped at the
    addresses the game expects.
  - The framework's runtime re-implements the Windows APIs the game imports: kernel32, user32 windows and messages
    on AppKit, files, input, XAudio2 on CoreAudio, and a Steam layer that bridges to the Steam for Mac client.
  - This repository holds what is specific to SILENT HILL 2:
    - `src/render/`: the native Metal RHI. The engine's `FDynamicRHI` and command-context functions are
      implemented natively (`tools/native.txt`, `tools/patches.txt`). The game's shaders are DXIL: each is
      converted to Metal with Apple's Metal Shader Converter when the game first asks for it, and cached in
      `~/Library/Caches/sh2-recomp`.
    - MetalFX upscaling and frame generation where the game has DLSS, and HDR output through EDR.
    - `src/game.c`: the game's settings for the runtime.

## Build Instructions

Building needs Apple's Command Line Tools with the macOS 26 SDK, Python 3, Apple's
[Metal Shader Converter](https://developer.apple.com/metal/shader-converter/) (its installer puts it in
`/usr/local`) and the DirectX Shader Compiler (`libdxcompiler.dylib` and `dxc/dxcapi.h`, which the
[Vulkan SDK](https://vulkan.lunarg.com/sdk/home) installs in `/usr/local`). The installer brings both with it.

  1. Clone the repository with its submodule:

     `git clone --recursive https://github.com/passs0/SH2-Recomp.git`

  2. Build the game from your copy (Heroic's `~/Games/Heroic` and GOG folders in CrossOver and Whisky
     bottles are searched if no path is given):

     `scripts/build.sh "/path/to/SILENT HILL 2"`

     This verifies the game files (`SHProto-Win64-Shipping.exe` and `tbb.dll`), translates the code
     (`make gen gen-dll`: about 3 minutes, 2.4 GB), compiles it (`make boot`: about 15 minutes on a 10-core
     Mac) and creates `build/SILENT HILL 2.app` (`make app`).

  3. Run it:

     `open "build/SILENT HILL 2.app"`

  4. To build the installer disk image, run:

     `setup/macos/build_installer.sh`

     The installer carries this project's source and Apple's Metal Shader Converter, and builds the game on the
     Mac it runs on, from that Mac's own copy of the game.

`scripts/dev.sh [seconds]` runs the build directly on the game folder for a number of seconds,
and prints where the log is (`~/Library/Logs/SH2-recomp.log`).

Saves and settings are stored under `~/Library/Application Support/sh2-recomp`.

## Executable check

  - **The game's executable.** `SHProto-Win64-Shipping.exe` has to match the supported GOG build, compared by its
    SHA-256. A modified or outdated file is refused with a message.
  - **No Steam requirement.** Steam ownership checks (`steam_require_ownership`) and Steam client requirements are
    disabled in this fork.

## Lower mesh detail

The port draws the game's own level of mesh detail. On a slower Mac, lower detail can be switched on for a higher
frame rate: meshes change to their simpler versions sooner, foliage thins out sooner, and characters use a simpler
model. It is set with an environment variable, `RT_RN_DETAIL=low`; there is no option for it in the game's menu.

  - Started from Terminal:

    `RT_RN_DETAIL=low "/Applications/SILENT HILL 2.app/Contents/MacOS/SilentHill2"`

## Game files

**SILENT HILL 2**, its executable, DLLs and data remain the property of their respective owners. The C code that
the build generates from the game's code (`gen/` and the `gen_*/` folders) and the Metal shaders it converts from
the game's shaders are derived from the game and **must not be redistributed**; the repository is set up so that
they are never committed.

The app and the installer carry Apple's [Metal Shader Converter](https://developer.apple.com/metal/shader-converter/)
library, under Apple's licence for it.
They also carry Microsoft's [DirectX Shader Compiler](https://github.com/microsoft/DirectXShaderCompiler) library,
under the University of Illinois/NCSA Open Source License (`setup/macos/licenses/DirectXShaderCompiler`).

The SILENT HILL 2 logo and screenshots are shown only to identify the game; the logo is a trademark of its
respective owners.
