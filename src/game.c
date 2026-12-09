// SILENT HILL 2 (2024, GOG) settings for the game-agnostic runtime (see framework/runtime/game.h).
#include "game.h"
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>
#include <CoreFoundation/CoreFoundation.h>

// If the game data is bundled inside <App>.app/Contents/Resources/game, use it automatically.
__attribute__((constructor)) static void bundled_game_dir(void) {
    char exe[PATH_MAX], dir[PATH_MAX], probe[PATH_MAX], cfg[PATH_MAX];
    uint32_t n = sizeof exe;
    if (_NSGetExecutablePath(exe, &n) != 0) return;
    char *slash = strrchr(exe, '/');
    if (!slash) return;
    *slash = 0; // Contents/MacOS
    slash = strrchr(exe, '/');
    if (!slash) return;
    *slash = 0; // Contents
    snprintf(dir, sizeof dir, "%s/Resources/game", exe);
    snprintf(probe, sizeof probe, "%s/SHProto/Binaries/Win64/SHProto-Win64-Shipping.exe", dir);
    if (access(probe, R_OK) != 0) return;
    setenv("SH2_GAME_DIR", dir, 1);
    const char *home = getenv("HOME");
    if (home) {
        snprintf(cfg, sizeof cfg, "%s/Library/Application Support/sh2-recomp/game-dir.txt", home);
        unlink(cfg);
    }
}

// An app started from Finder gets 256 file descriptors; Unreal keeps its pak and IoStore containers open.
__attribute__((constructor)) static void raise_file_limit(void) {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl)) return;
    rlim_t want = rl.rlim_max == RLIM_INFINITY || rl.rlim_max > 10240 ? 10240 : rl.rlim_max;
    if (rl.rlim_cur >= want) return;
    rl.rlim_cur = want;
    setrlimit(RLIMIT_NOFILE, &rl);
}

// After the app was stopped the hard way (a crash), macOS asks at the next start whether to
// reopen its windows, in a modal alert on the main thread: the game waits for the answer before it draws anything.
// A game has no windows to restore, so the question is never asked.
__attribute__((constructor)) static void no_window_restoring(void) {
    CFPreferencesSetAppValue(CFSTR("ApplePersistenceIgnoreState"), kCFBooleanTrue, kCFPreferencesCurrentApplication);
    CFPreferencesSetAppValue(CFSTR("NSQuitAlwaysKeepsWindows"), kCFBooleanFalse, kCFPreferencesCurrentApplication);
}

// Unreal's Windows splash screen decodes its image with WIC (COM) on a thread of its own and does not check that the
// imaging factory exists. The runtime has no WIC: no splash.
static const char *const extra_args[] = { "-nosplash", NULL };

const RtGame rt_game = {
    .name = "SILENT HILL 2",
    // The engine's executable. SHProto.exe in the game folder's root is Unreal's bootstrap launcher, which
    // only starts this one.
    .exe = "SHProto/Binaries/Win64/SHProto-Win64-Shipping.exe",
    .win_dir = "C:\\GOG Games\\SILENT HILL 2",
    .data_name = "sh2-recomp",
    .log_name = "SH2-recomp",
    .env_prefix = "SH2",
    .steam_folder = NULL,
    .steam_app_id = 0,
    .relaunch_prefix = "SHProto",
    .extra_args = extra_args,
    .cloud_save_dir = NULL,
    .cloud_prefix = NULL,
    .computer_name = "MAC",
    .pick_folder_msg = "Choose your GOG SILENT HILL 2 game folder: the one that contains SHProto.exe.",
    // Unreal reads LOCALAPPDATA and friends for its Saved folder, and drives the cursor itself
    .windows_env = 1,
    .win32_cursors = 1,
    // Unreal moves to SHProto\Binaries\Win64 at startup and names its files relative to that folder
    .guest_cwd = 1,
    .steam_offline_logged_off = 1,
    .offline_no_http = 1,
    // GOG 1.0.10 (build 79785), matching SHA_GOG in the Makefile.
    .exe_sha256 = "0ed4160d735a0f5ec44530e0a5979eee8c1c1bc12f447eb9bf1b20e2db6daf2c",
    .steam_require_ownership = 0,
};
