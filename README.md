<p align="center">
  <img src="docs/logo.png" width="200" alt="SILENT HILL 2 Logo" />
</p>

<h1 align="center">SH2-macOS</h1>

<p align="center">
  Native Apple Silicon macOS port of the GOG release of <em>SILENT HILL 2</em> (2024) via static arm64-to-Metal recompilation, with no Wine or Rosetta.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-15.0%2B%20%7C%20Apple%20Silicon-black?logo=apple" alt="macOS 15.0+ | Apple Silicon" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License" /></a>
</p>

<p align="center">
  <img src="docs/screenshot.jpg" width="680" alt="SILENT HILL 2 running natively on Apple Silicon" />
</p>

---

## What it does

- **GOG `1.0.10` ready:** Remapped for the GOG Windows build (`79785`) with Steam checks removed, launching straight into an offline account without a sign-in prompt.
- **Native arm64 and Metal:** Unreal Engine 5.1 and the game code run natively on Apple Silicon with the game's own lighting, shadows and **true HDR10/EDR** (Rec. 2020 PQ output, without the washed-out colors typical of Wine HDR).
- **MetalFX upscaling and frame generation:** Apple's temporal scaler stands in for DLSS, and MetalFX frame interpolation doubles the output frame rate on macOS 26+.
- **No white outlines on dark edges:** The game's sharpening filter takes pixels next to pure black below zero, and Metal turned the resulting NaN into white where D3D stores black. Pixel shaders are now guarded against it.
- **Caches that stay small:** Converted shaders and Metal pipelines are cached under `~/Library/Caches/sh2-recomp`, by version; the caches of older versions are removed at start-up.
- **Controller and audio fixes:** DualSense and DualShock touchpad clicks open the inventory, and a macOS audio start-up crash is fixed.
- **Built-in cheats:** Use the **Cheats** menu bar item or press `F5` (God Mode), `F6` (Unlimited Ammo), or `F7` (Low Mesh Detail).

## Performance (M2 Pro)

Measured at 1080p with MetalFX Balanced (the game renders `1130x636`), Epic preset, in an apartment room:

| Mode | Render rate | Output | GPU time per rendered frame |
| :--- | :--- | :--- | :--- |
| Frame generation off | ~37 FPS | ~37 FPS | ~27 ms |
| Frame generation on | ~29 FPS | ~57 FPS | ~35 ms |

- **The GPU is the limit, not the port's CPU side.** The render thread needs about 19 ms of CPU per frame against 35 ms of GPU, and a profile-guided build of the translated code changed nothing measurable (19.2 to 18.8 ms).
- **Where the GPU time goes:** Lumen's screen probes, the volumetric fog pass (about 5 ms), and a full-resolution compute pass (about 3.4 ms). These are the game's own passes; an M2 Pro has a fraction of the power of the desktop GPUs it was tuned for.
- **First run:** every shader is converted when the game first asks for it (about 11,000 of them, a few minutes of stutter in the first levels); after that the cache is warm.

## Known limitations

- **Hitches while walking into new areas (100-800 ms, one every 5-10 s):** measured with `RT_RN_*` hitch logging, about 80% of each hitch is the engine's own translated CPU code and only about 15% is the Metal layer or pipeline creation, so there is no cheap fix in the renderer.
- **Frame rate:** GPU-bound by the engine's Lumen, volumetric fog and compute passes.

## Install

**Easiest:** download `SH2-Recomp-macOS.dmg` from the [latest release](https://github.com/passs0/SH2-macOS/releases/latest), open it and run the installer. It carries the Metal Shader Converter and DirectX Shader Compiler, asks for your GOG copy of the game, and builds the app on your Mac (about 20 minutes). Needs the Apple Command Line Tools and Python 3.12.

**From source:** requires an Apple Silicon Mac (16 GB unified memory recommended), macOS 15.0+ (macOS 26.0+ for MetalFX frame generation), your own GOG Windows copy of *SILENT HILL 2* (`1.0.10`, build `79785`), Apple Command Line Tools, Python 3.12, [Metal Shader Converter](https://developer.apple.com/metal/shader-converter/), and the [Vulkan SDK](https://vulkan.lunarg.com/sdk/home) (for the DirectX Shader Compiler).

```zsh
git clone --recursive https://github.com/passs0/SH2-macOS.git && cd SH2-macOS
scripts/build.sh "/path/to/SILENT HILL 2"
open "build/SILENT HILL 2.app"
```

- `scripts/build.sh` verifies your GOG executable, translates the game and its audio/TBB DLLs (~3 min), compiles the arm64 app (~15 min on a 10-core Mac), and outputs `build/SILENT HILL 2.app` (or run `setup/macos/build_installer.sh` for a standalone `.dmg`). The translator's Python packages (`lief` 0.16.6) have no build for Python 3.15 yet, so use 3.12.
- Saves live in `~/Library/Application Support/sh2-recomp`; logs are written to `~/Library/Logs/SH2-recomp.log`.
- For the cleanest 1080p image, set **MetalFX Preset** to **Quality**. If interactables show a white dot, switch **Settings > Gameplay / HUD > Interaction Icon** to **Button Prompts**.
- Debugging aids: `RT_RN_SHOT=<prefix>` saves the back buffer, `RT_RN_CVAR_FILE=<file>` sets console variables in a running game, `RT_RN_DUMP_PASSES=<folder>` with `RT_RN_DUMP_KEY=1` writes every render pass of one frame (hold `F9`).

*No game assets or binaries are included. Generated C files and converted Metal shaders are derived from your own copy of SILENT HILL 2 and must not be redistributed.*

## Credits

- Upstream [NightSightProductions/SH2-Recomp](https://github.com/NightSightProductions/SH2-Recomp) and [Recomp-Framework](https://github.com/NightSightProductions/Recomp-Framework).
- Built with [Google Antigravity](https://antigravity.google) — GOG adaptation, MetalFX temporal upscaling, the dark-edge shader fix, versioned caches, controller/audio fixes, and built-in cheats on top of upstream SH2-Recomp, steered and playtested by hand.

## License

[MIT](LICENSE)
</Content>
</invoke>
