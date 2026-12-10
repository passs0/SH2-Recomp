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

---

## What it does

- **GOG `1.0.10` ready:** Remapped for the GOG Windows build (`79785`) with Steam checks removed, launching straight into an offline account without a sign-in prompt.
- **Native arm64 & Metal:** Unreal Engine 5.1 and game code run natively on Apple Silicon with authentic lighting, shadows, **true HDR10/EDR** (Rec. 2020 PQ output without the washed-out colors typical of Wine HDR), and a compact `11.5 MB` game image.
- **MetalFX upscaling & frame generation:** Hooks FSR 3.1 to drive Apple MetalFX temporal scaling (with highlight clamping and mip-bias tuning) plus MetalFX frame interpolation on macOS 26+.
- **Sharded pipeline cache:** Compiles and caches Metal pipelines in lock-free shards under `~/Library/Caches/sh2-recomp` to cut repeat-launch hitches.
- **Controller & audio fixes:** Maps DualSense and DualShock touchpad clicks to the inventory and fixes a macOS WASAPI audio startup crash.
- **Built-in cheats & tuning:** Use the **Cheats** menu bar item or press `F5` (God Mode), `F6` (Unlimited Ammo), or `F7` (Low Mesh Detail).

## Performance (M2 Pro)

Measured on an **M2 Pro** (Epic preset, MetalFX Balanced, Frame Interpolation on):

| Target | Input Res | Native Render | Interpolated | GPU Time | Memory |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **720p** (`1280×720`) | `753×424` | ~36 FPS | ~71 FPS | ~10.9 ms | ~3.7 GB Metal / ~5.6 GB App |
| **1080p** (`1920×1080`) | `1130×636` | ~29–32 FPS | ~58–63 FPS | ~14.1–14.6 ms | ~5.0 GB Metal / ~8.7 GB App |

- **Playable with Frame Generation, heavy natively:** Native rendering sits around **29–36 FPS** due to UE5.1's heavy Nanite/Lumen/VSM workload and single-threaded RHI command encoding; MetalFX Frame Interpolation brings output to **~60 FPS** at 1080p.
- **Shader/pipeline hitches:** New areas still compile DXIL → Metal shaders on first encounter (~1.2 GB cached across 9 shards after a session), so first-time traversal can hitch briefly before smoothing out on repeat runs.

## Install

Requires an Apple Silicon Mac (16 GB unified memory recommended), macOS 15.0+ (macOS 26.0+ for MetalFX frame generation), your own GOG Windows copy of *SILENT HILL 2* (`1.0.10`, build `79785`), Apple Command Line Tools, Python 3, [Metal Shader Converter](https://developer.apple.com/metal/shader-converter/), and the [Vulkan SDK](https://vulkan.lunarg.com/sdk/home).

```zsh
git clone --recursive https://github.com/passs0/SH2-macOS.git && cd SH2-macOS
scripts/build.sh "/path/to/SILENT HILL 2"
open "build/SILENT HILL 2.app"
```

- `scripts/build.sh` verifies your GOG executable, translates the game and its audio/TBB DLLs (~3 min), compiles the arm64 app (~15 min on a 10-core Mac), and outputs `build/SILENT HILL 2.app` (or run `setup/macos/build_installer.sh` for a standalone `.dmg`).
- Saves live in `~/Library/Application Support/sh2-recomp`; logs are written to `~/Library/Logs/SH2-recomp.log`.
- For the cleanest 1080p image, set **MetalFX Preset** to **Quality** and **Image Sharpening** to **Off** or **Low**. If interactables show a white dot, switch **Settings > Gameplay / HUD > Interaction Icon** to **Button Prompts**.

*No game assets or binaries are included. Generated C files and converted Metal shaders are derived from your own copy of SILENT HILL 2 and must not be redistributed.*

## Credits

- Upstream [NightSightProductions/SH2-Recomp](https://github.com/NightSightProductions/SH2-Recomp) and [Recomp-Framework](https://github.com/NightSightProductions/Recomp-Framework).
- Built with [Google Antigravity](https://antigravity.google) — GOG adaptation, MetalFX temporal upscaling & sharded pipeline caching, offline-account default, controller/audio fixes, and built-in cheats on top of upstream SH2-Recomp, steered and playtested by hand.

## License

[MIT](LICENSE)
