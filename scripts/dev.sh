#!/bin/bash
# Development run: build/boot on the game folder, offline from Steam, for SECONDS (default 60), then the log.
# What the process writes to stderr (Metal's and the system's own messages) goes to ~/Library/Logs/SH2-recomp.stderr.log.
# Usage: scripts/dev.sh [seconds] [game args...]     (SH2_GAME overrides the game folder; other RT_* settings pass through)
cd "$(dirname "$0")/.."
GAME="${SH2_GAME:-$HOME/Games/Heroic/SILENT HILL 2}"
SECS="${1:-60}"; shift || true
SH2_STEAM_OFFLINE="${SH2_STEAM_OFFLINE-1}" RT_LOGTIME=1 build/boot orig.exe "$GAME" "$@" >/dev/null 2>"$HOME/Library/Logs/SH2-recomp.stderr.log" &
pid=$!
for ((i = 0; i < SECS * 2; i++)); do kill -0 $pid 2>/dev/null || break; sleep 0.5; done
if kill -0 $pid 2>/dev/null; then echo "(still running after ${SECS}s: stopped)"; kill $pid 2>/dev/null; sleep 1; kill -9 $pid 2>/dev/null; fi
echo "log: $HOME/Library/Logs/SH2-recomp.log ($(wc -l < "$HOME/Library/Logs/SH2-recomp.log") lines)"
