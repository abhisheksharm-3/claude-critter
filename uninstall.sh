#!/bin/sh
# Stops claude-critter, removes its hooks, restores your original statusline, and deletes what install.sh put in ~/.local/bin.
set -eu
BIN="$HOME/.local/bin"
"$BIN/claude-critter-setup" uninstall
rm -f "$BIN/claude-critter" "$BIN/claude-critter-hook" "$BIN/claude-critter-permission" \
      "$BIN/claude-critter-statusline" "$BIN/claude-critter-setup"
echo "claude-critter removed."
