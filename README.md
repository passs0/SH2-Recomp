<p align="center">
  <img src="docs/logo.png" width="200" alt="SILENT HILL 2 Logo" />
</p>

<h1 align="center">SILENT HILL 2 Recomp (GOG)</h1>

<p align="center">
  Native Apple Silicon macOS port of the GOG release of SILENT HILL 2 (2024), built by statically recompiling the Windows executable to arm64 and native Metal.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-15.0%2B%20%7C%20Apple%20Silicon-black?logo=apple" alt="macOS 15.0+ | Apple Silicon" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License" /></a>
</p>

<p align="center">
  <img src="docs/screenshot.jpg" width="680" alt="SILENT HILL 2 running natively on Apple Silicon" />
</p>

---

## Status

Playtested on Apple Silicon (M2 Pro) at 1080p with native MetalFX upscaling and macOS 26 frame generation.

- **GOG 1.0.10 (build 79785) ready:** Remapped for the GOG Windows build with Steam checks removed. Launches straight into an offline account without a GOG sign-in prompt.
- **Native arm64 & Metal:** Unreal Engine 5.1 and game code run natively on Apple Silicon with authentic lighting, shadows, and HDR output — no Wine, Rosetta, or Direct3D translation layer.
- **MetalFX upscaling & frame generation:** Uses Apple MetalFX temporal scaling in place of DLSS (with input sanitization and mip-bias tuning to avoid shimmering and white edge artifacts), plus MetalFX frame interpolation on macOS 26+.
- **Persistent sharded pipeline cache:** Compiled shaders and Metal pipelines are cached in background shards under `~/Library/Caches/sh2-recomp`, cutting repeat-launch hitches.
- **Controller & audio fixes:** DualSense and DualShock touchpad clicks open the inventory; fixed a WASAPI audio startup crash on macOS.
- **Built-in cheats & performance toggle:** Press `F5` (God Mode), `F6` (Unlimited Ammo), or `F7` (Low Mesh Detail), or use the **Cheats** menu bar item.

**Notes & tips:**
- You must supply your own legal GOG Windows copy of SILENT HILL 2 (`1.0.10`, build `79785`); no game assets or binaries are included here.
- For the cleanest 1080p image, set **MetalFX Preset** to **Quality** and **Image Sharpening** to **Off** or **Low**.
- If interactable objects show a plain white dot instead of button labels, change **Settings > Gameplay / HUD > Interaction Icon** to **Button Prompts**.

## Requirements

- Apple Silicon Mac with at least 16 GB unified memory recommended
- macOS 15.0 or later (macOS 26.0+ for MetalFX frame generation)
- Your own GOG Windows copy of SILENT HILL 2 (`1.0.10`, build `79785`)
- For building: Apple Command Line Tools (macOS 26 SDK), Python 3, [Metal Shader Converter](https://developer.apple.com/metal/shader-converter/), and the [Vulkan SDK](https://vulkan.lunarg.com/sdk/home) (for DirectX Shader Compiler)

## Build & Install

```zsh
git clone --recursive https://github.com/passs0/SH2-Recomp.git && cd SH2-Recomp
scripts/build.sh "/path/to/SILENT HILL 2"
open "build/SILENT HILL 2.app"
```

- `scripts/build.sh` verifies your GOG executable, translates the game and its audio/TBB DLLs (~3 min), compiles the arm64 app (~15 min on a 10-core Mac), and outputs `build/SILENT HILL 2.app`.
- You can also build a standalone local installer disk image with `setup/macos/build_installer.sh`.
- Saves and settings live in `~/Library/Application Support/sh2-recomp`; logs are written to `~/Library/Logs/SH2-recomp.log`.
- To launch with lower mesh detail from Terminal: `RT_RN_DETAIL=low "/Applications/SILENT HILL 2.app/Contents/MacOS/SilentHill2"`.

## Game files

SILENT HILL 2 and all of its original executables, DLLs, and assets belong to Konami and Bloober Team. Generated C files (`gen/`, `gen_*/`) and converted Metal shaders are derived from your copy of the game and must not be redistributed.

## Credits

- Upstream [NightSightProductions/SH2-Recomp](https://github.com/NightSightProductions/SH2-Recomp) and [Recomp-Framework](https://github.com/NightSightProductions/Recomp-Framework).
- Built with [Google Antigravity](https://antigravity.google) — GOG adaptation, MetalFX temporal upscaling & sharded pipeline caching, offline-account default, controller/audio fixes, and built-in cheats on top of upstream SH2-Recomp, steered and playtested by hand.

## License

[MIT](LICENSE)
