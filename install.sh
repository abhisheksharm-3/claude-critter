#!/bin/sh
# Builds claude-critter into ~/.local/bin and wires it into Claude Code. Safe to re-run; it is also how you update.
set -eu
cd "$(dirname "$0")"
BIN="$HOME/.local/bin"
[ "$(uname)" = Darwin ] || { echo "claude-critter needs macOS." >&2; exit 1; }
command -v clang >/dev/null || { echo "clang not found. Install the Xcode command line tools: xcode-select --install" >&2; exit 1; }
mkdir -p "$BIN"
echo "Building..."
clang -fobjc-arc -O2 -framework AppKit -framework QuartzCore -framework IOKit -framework EventKit -sectcreate __TEXT __info_plist src/Info.plist -Wno-deprecated-declarations -o "$BIN/claude-critter" src/main.m
codesign --force --sign - "$BIN/claude-critter" 2>/dev/null
rm -f "$BIN"/claude-touchbar "$BIN"/claude-touchbar-hook "$BIN"/claude-touchbar-permission "$BIN"/claude-touchbar-statusline "$BIN"/claude-touchbar-setup
install -m 755 bin/claude-critter-hook bin/claude-critter-permission bin/claude-critter-statusline bin/claude-critter-setup "$BIN/"
"$BIN/claude-critter-setup"
