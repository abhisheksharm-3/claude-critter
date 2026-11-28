#!/bin/sh
# Stops claude-touchbar and removes its binary, hooks and statusline wrapper, restoring your original statusline.
set -eu
BIN="$HOME/.local/bin"
DATA="$HOME/.claude/touchbar"
SETTINGS="$HOME/.claude/settings.json"
LABEL="com.github.claude-touchbar"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist" "$BIN/claude-touchbar"

if [ -f "$SETTINGS" ]; then
  original=$(cat "$DATA/original-statusline.json" 2>/dev/null || echo null)
  cp "$SETTINGS" "$SETTINGS.bak-claude-touchbar"
  jq --arg hook "$BIN/claude-touchbar-hook" --argjson original "$original" '
    .hooks |= ((. // {}) | with_entries(.value |= map(select(all(.hooks[]?; .command != $hook)))) | with_entries(select(.value | length > 0)))
    | if $original == null then del(.statusLine) else .statusLine = $original end
  ' "$SETTINGS.bak-claude-touchbar" > "$SETTINGS"
fi
rm -f "$BIN/claude-touchbar-hook" "$BIN/claude-touchbar-statusline"
rm -rf "$DATA"
echo "claude-touchbar removed."
