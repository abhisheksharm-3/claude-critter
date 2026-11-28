#!/bin/sh
# Builds claude-touchbar into ~/.local/bin and wires it into Claude Code. Safe to re-run; it is also how you update.
set -eu
cd "$(dirname "$0")"
BIN="$HOME/.local/bin"
[ "$(uname)" = Darwin ] || { echo "claude-touchbar needs macOS on a MacBook Pro with a Touch Bar." >&2; exit 1; }
command -v clang >/dev/null || { echo "clang not found. Install the Xcode command line tools: xcode-select --install" >&2; exit 1; }
mkdir -p "$BIN"
echo "Building..."
clang -fobjc-arc -O2 -framework AppKit -framework QuartzCore -Wno-deprecated-declarations -o "$BIN/claude-touchbar" src/main.m
codesign --force --sign - "$BIN/claude-touchbar" 2>/dev/null
install -m 755 bin/claude-touchbar-hook bin/claude-touchbar-permission bin/claude-touchbar-statusline bin/claude-touchbar-setup "$BIN/"
"$BIN/claude-touchbar-setup"
