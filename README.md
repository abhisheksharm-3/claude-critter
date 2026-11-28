# claude-touchbar

A tiny pixel critter that lives in your MacBook's Touch Bar and shows what Claude Code is doing, in every app, without switching windows.

![The critter thinking, asking for permission, finishing, and waiting](docs/demo.gif)

It sits in the Control Strip, so it stays put whether you are in a browser, Figma or Slack. Tap it and the whole Touch Bar turns into a live status line for your session.

## What it shows

| State | When | The critter |
| --- | --- | --- |
| **Ready** | Waiting for your prompt | Breathes slowly, blinks |
| **Thinking..** | Working, with the current activity and elapsed time ("Editing files · 14s") | Walks fast, glances around |
| **Needs you** | A permission prompt is waiting | Hops with a blinking "?", and the full bar pops up by itself |
| **Done!** | The turn finished | Happy eyes and sparkles, then back to Ready |

Next to it: the model and effort, a context bar (`82k/200k`), and one rotating slot that cycles through the 5-hour limit, when it resets, the prompt cache countdown, lines changed, and cost. Numbers are colored by how much they matter: mint, then gold from 50%, orange from 75%, red from 90%.

The critter also reacts to the numbers. It sweats when context passes 80%, panics near the 5-hour limit, dozes off after ten idle minutes, and fades when the prompt cache has gone cold.

## Many sessions

Every Claude Code session is tracked on its own, so numbers never jump between sessions.

- The bar follows the session that acted most recently, and a session waiting on permission always takes over.
- The thread name sits above the status, with `+2` when other sessions are open.
- **Tap the thread name or the critter** to step through sessions by hand.
- **Tap the status text** to jump to that session's terminal: the exact tab in Apple Terminal, or the project's window in Zed.
- A short trackpad tap plays when a session needs you (macOS only plays it while a finger rests on the trackpad).

## Install

You need a MacBook Pro with a Touch Bar, [Claude Code](https://claude.com/claude-code), the Xcode command line tools (`xcode-select --install`) and `jq` (`brew install jq`).

```sh
git clone https://github.com/abhisheksharm-3/claude-touchbar.git
cd claude-touchbar
./install.sh
```

Then start a new Claude Code session. The installer:

1. Builds the agent into `~/.local/bin/claude-touchbar` and starts it at login with a LaunchAgent.
2. Adds hooks to `~/.claude/settings.json` that record each session's state in `~/.claude/touchbar/`.
3. Wraps your statusline command, if you have one, so it can save the session stats. Your statusline looks exactly the same. A backup of your settings goes to `settings.json.bak-claude-touchbar`.

Re-running it is safe.

### Give it more room

The Control Strip has four slots. To put the critter where Play/Pause was:

```sh
defaults write com.apple.controlstrip MiniCustomized -array com.apple.system.brightness com.apple.system.volume com.apple.system.mute
killall ControlStrip
```

Or drag Play/Pause out in System Settings → Keyboard → Touch Bar Settings → Customize Control Strip.

## Uninstall

```sh
./uninstall.sh
```

It stops the agent, removes the hooks, and restores your original statusline.

## How it works

- **Hooks** (`bin/claude-touchbar-hook`) write `<session>.state.json` on SessionStart, UserPromptSubmit, Pre/PostToolUse, Stop, permission prompts and SessionEnd.
- **The statusline wrapper** (`bin/claude-touchbar-statusline`) saves the JSON Claude Code already hands your statusline to `<session>.status.json`, then runs your own command.
- **The agent** (`src/main.m`, one Objective-C file) reads those files once a second and draws the critter at 30 fps. It uses the private `DFRFoundation` Control Strip API, the same one other Touch Bar tools use, so a future macOS release could break it.

Everything stays on your machine. Nothing is sent anywhere.

## Known limits

- Zed has no way to focus a specific terminal tab from outside, so tapping jumps to the right Zed window, not the exact tab.
- "Lines" counts the whole session, because that is what Claude Code reports.
- The first jump to Apple Terminal asks for permission to control Terminal.

## License

MIT. Not affiliated with Anthropic.
