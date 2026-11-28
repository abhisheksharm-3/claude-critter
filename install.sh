#!/bin/sh
# Builds claude-touchbar, starts it at login, and wires it into Claude Code's hooks and statusline. Safe to re-run.
set -eu
cd "$(dirname "$0")"

BIN="$HOME/.local/bin"
DATA="$HOME/.claude/touchbar"
SETTINGS="$HOME/.claude/settings.json"
LABEL="com.github.claude-touchbar"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

[ "$(uname)" = Darwin ] || { echo "claude-touchbar needs macOS on a MacBook Pro with a Touch Bar." >&2; exit 1; }
command -v clang >/dev/null || { echo "clang not found. Install the Xcode command line tools: xcode-select --install" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq not found. Install it: brew install jq" >&2; exit 1; }

echo "Building..."
mkdir -p "$BIN" "$DATA" "$(dirname "$SETTINGS")" "$(dirname "$PLIST")"
clang -fobjc-arc -O2 -framework AppKit -framework QuartzCore -Wno-deprecated-declarations -o "$BIN/claude-touchbar" src/main.m
codesign --force --sign - "$BIN/claude-touchbar" 2>/dev/null
install -m 755 bin/claude-touchbar-hook bin/claude-touchbar-statusline "$BIN/"

echo "Wiring Claude Code hooks and statusline..."
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
cp "$SETTINGS" "$SETTINGS.bak-claude-touchbar"
[ -f "$DATA/original-statusline.json" ] || jq '.statusLine // null' "$SETTINGS" > "$DATA/original-statusline.json"
hook="$BIN/claude-touchbar-hook"
wrapper="$BIN/claude-touchbar-statusline"
jq --arg hook "$hook" --arg wrapper "$wrapper" '
  def entry: {hooks: [{type: "command", command: $hook, timeout: 3}]};
  .hooks = ((.hooks // {}) | with_entries(.value |= map(select(all(.hooks[]?; .command != $hook))) ))
  | reduce ("SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "SessionEnd") as $e (.; .hooks[$e] += [entry])
  | .hooks.Notification += [entry + {matcher: "permission_prompt"}]
  | if ((.statusLine.command // "") | startswith($wrapper)) then .
    else (.statusLine.command // "") as $own
      | .statusLine = ((.statusLine // {}) + {type: "command", command: ($wrapper + (if $own != "" then " " + ($own | @sh) else "" end))})
    end
' "$SETTINGS.bak-claude-touchbar" > "$SETTINGS"

echo "Starting the Touch Bar agent..."
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$BIN/claude-touchbar</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$DATA/agent.log</string>
</dict></plist>
PLIST
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do
  launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || break
  sleep 0.5
done
launchctl bootstrap "gui/$(id -u)" "$PLIST"

echo "Done. The critter lives in your Control Strip; start a new Claude Code session to wake it."
