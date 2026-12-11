#!/bin/bash
#
# Builds the port from YOUR copy of SILENT HILL 2 (2024, the Windows release from GOG). Nothing from the game is
# stored in this repository: everything is generated locally from your install, and the app reads the game data from
# your install at run time.
#
# Usage: scripts/build.sh [path/to/SILENT HILL 2]   (the folder with SHProto.exe)
#
# Progress lines start with "==> [n/6]" so an installer can follow along.

set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "error: $*" >&2; exit 1; }
step() { echo "==> [$1/6] $2"; }

EXE_REL="SHProto/Binaries/Win64/SHProto-Win64-Shipping.exe"
TBB_REL="SHProto/Binaries/Win64/tbb.dll"
find_game() {
    local c b
    for c in "$HOME/Games/Heroic/SILENT HILL 2" \
             "$HOME/Games/SILENT HILL 2"; do
        [[ -f "$c/$EXE_REL" ]] && { echo "$c"; return; }
    done
    for b in "$HOME/Library/Application Support/CrossOver/Bottles/"*/drive_c \
             "$HOME/Library/Containers/com.isaacmarovitz.Whisky/Bottles/"*/drive_c; do
        for c in "$b/GOG Games/SILENT HILL 2" \
                 "$b/Program Files (x86)/GOG Galaxy/Games/SILENT HILL 2" \
                 "$b/Program Files/GOG Galaxy/Games/SILENT HILL 2"; do
            [[ -f "$c/$EXE_REL" ]] && { echo "$c"; return; }
        done
    done
}
GAME="${1:-$(find_game || true)}"
[[ -n "$GAME" ]] || die "the game was not found. Pass the folder that contains SHProto.exe"

# GOG 1.0.10 (build 79785) release hashes (the Makefile checks the exe's hash again before translating).
SHA_EXE=0ed4160d735a0f5ec44530e0a5979eee8c1c1bc12f447eb9bf1b20e2db6daf2c
SHA_TBB=6fbb72516c91fd1085e0e9df6988c53b3e75cff5e42214920493356d8ba8745f

step 1 "Checking requirements"
for t in clang make python3 codesign ar; do
    command -v "$t" >/dev/null 2>&1 || die "'$t' was not found. Install Apple's Command Line Tools: xcode-select --install"
done
[[ "$(uname -m)" == "arm64" ]] || die "this build targets Apple Silicon Macs"

step 2 "Verifying your copy of the game"
sha_of() { shasum -a 256 "$GAME/$1" | awk '{print $1}'; }
for pair in "$EXE_REL:$SHA_EXE" "$TBB_REL:$SHA_TBB"; do
    f="${pair%%:*}"; want="${pair##*:}"
    [[ -f "$GAME/$f" ]] || die "$f was not found in: $GAME"
    sha="$(sha_of "$f")"
    if [[ -n "$want" ]]; then
        [[ "$sha" == "$want" ]] || die "$f is not from the supported GOG release (SHA-256 $sha). Make sure the game is fully updated and not modified."
    else
        echo "warning: $f SHA-256 not pinned yet (got $sha); remap addresses in tools/ and src/render/ before translating" >&2
        [[ "${SKIP_EXE_CHECK:-0}" == "1" ]] || die "GOG binary hashes/addresses are not configured yet (pass SKIP_EXE_CHECK=1 only when testing remapping)"
    fi
done

step 3 "Preparing the translator"
[[ -x "$ROOT/.venv/bin/python" ]] || python3 -m venv "$ROOT/.venv"
"$ROOT/.venv/bin/python" -m pip install --quiet --disable-pip-version-check "capstone>=5.0.6" "lief>=0.16.6"

cd "$ROOT"
ln -sf "$GAME/$EXE_REL" orig.exe
ln -sf "$GAME/$TBB_REL" orig_tbb.dll
for w in AkCompressor AkConvolutionReverb AkDelay AkFlanger AkGuitarDistortion AkHarmonizer AkMatrixReverb AkMotion AkParametricEQ AkPeakLimiter AkPitchShifter AkReflect AkRoomVerb AkSilenceGenerator AkSineTone AkStereoDelay AkTremolo MasteringSuite; do
    f="$GAME/SHProto/Plugins/Wwise/ThirdParty/x64_vc170/Release/bin/$w.dll"
    [[ -f "$f" ]] && ln -sf "$f" "orig_wwise_$w.dll"
done

step 4 "Translating the game's code to C (about 3 minutes, 2.4 GB)"
make -s gen
make -s gen-dll

step 5 "Compiling (about 15 minutes on a 10-core Mac)"
make -s -j"$(sysctl -n hw.ncpu)" boot
mkdir -p "$HOME/Library/Application Support/sh2-recomp"
printf '%s\n' "$GAME" > "$HOME/Library/Application Support/sh2-recomp/game-dir.txt"

step 6 "Packaging the app"
make -s app
make -s pack-image
if [[ "${SH2_NO_INSTALL:-0}" != "1" ]]; then
    DEST="/Applications/SILENT HILL 2.app"
    rm -rf "$DEST"
    cp -R "$ROOT/build/SILENT HILL 2.app" "$DEST"
    echo "Installed: $DEST"
else
    echo "Built: $ROOT/build/SILENT HILL 2.app"
fi
