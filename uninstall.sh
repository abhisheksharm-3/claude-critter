#!/bin/sh
# Stops claude-touchbar, removes its hooks, restores your original statusline, and deletes what install.sh put in ~/.local/bin.
set -eu
BIN="$HOME/.local/bin"
"$BIN/claude-touchbar-setup" uninstall
rm -f "$BIN/claude-touchbar" "$BIN/claude-touchbar-hook" "$BIN/claude-touchbar-permission" \
      "$BIN/claude-touchbar-statusline" "$BIN/claude-touchbar-setup"
echo "claude-touchbar removed."
