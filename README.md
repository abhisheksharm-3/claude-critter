# claude-touchbar

A tiny pixel critter that lives in your MacBook's Touch Bar and shows what Claude Code is doing, in every app, without switching windows.

![The critter going from ready to working, asking for permission, and finishing](docs/demo.gif)

It sits in the Control Strip, so it stays put whether you are in a browser, Figma or Slack. Tap it and the whole Touch Bar turns into a live status line for your session.

## In the Control Strip

![The critter in the Control Strip with its context ring](docs/strip.gif)

Even folded down to one slot it tells you plenty. It holds whatever tool Claude is using, and a thin ring around it fills with the session's context, going from mint to gold, orange and red as it fills up.

## What it shows

| State | When | The critter |
| --- | --- | --- |
| **Ready** | Waiting for your prompt | Breathes, blinks, and now and then stretches, yawns, waves or looks up at you |
| **Noodling…** | Working. The title cycles through 130 words, one per turn, changing every few seconds, above the real activity and elapsed time ("Editing files · 14s") | Walks fast with a tool in hand |
| **Needs you** | A permission prompt is waiting | Hops with a blinking "?". The full bar pops up by itself and the trackpad taps you |
| **Done!** | The turn finished | Happy eyes and sparkles, then back to Ready |

### Tools in hand

![Pencil, magnifier, terminal, hammer, flask, globe, brush and buddy props](docs/props.gif)

A pencil for edits, a magnifier for reading and searching, a terminal for commands, a hammer striking sparks for builds and installs, a bubbling flask for tests, a spinning globe for the web, a paintbrush for new files, and a little buddy hopping along while agents run.

### Moods from the real numbers

![The critter sweating, panicking, and fading](docs/moods.gif)

It sweats when context passes 80%, panics near the 5-hour limit, dozes off with drifting "z"s after ten idle minutes, and fades when the prompt cache has gone cold.

### Stats that only speak up when they matter

![The rotating stats slot](docs/rolling.gif)

Model and context are always there. One more slot ticks through what is worth knowing right now: the 5-hour limit and its reset once you pass 50%, the prompt cache once it has under 15 minutes left, lines changed once there are any, and cost. Numbers count up to new values, use fixed-width digits so nothing jitters, and are colored by how much they matter.

### A party for long runs

![Confetti after a long run finishes](docs/confetti.gif)

When a turn that took five minutes or more finishes, the bar pops up and throws pixel confetti. Short turns get a quiet "Done!", so the confetti stays special.

## Many sessions

![A second session asking for permission takes over, then hands back](docs/sessions.gif)

Every Claude Code session is tracked on its own, with its own critter color, so numbers never jump between sessions and you can tell threads apart at a glance.

- The bar follows the session that acted most recently, and a session waiting on permission always takes over.
- The thread name sits above the status, with `+2` when other sessions are open.
- **Swipe** across the status to step through sessions, or **tap the thread name or the critter**. Content slides the way your finger moved, and the critter's color cross-fades.
- **Tap the status text** to jump to that session's terminal: the exact tab in Apple Terminal, or the project's window in Zed.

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

Re-running it is safe, and it is how you update after a `git pull`.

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

## Design

The motion follows Benji's [Family Values](https://benji.org/family-values): simplicity through gradual revelation (stats appear only when relevant), fluidity that matches your gesture (swipes slide the way you moved, changed words animate in place while unchanged ones stay put), and delight rationed by rarity (small idle moments, confetti only for long runs). With Reduce Motion turned on in macOS, every move becomes a plain fade and the idle moments and confetti stop.

## How it works

- **Hooks** (`bin/claude-touchbar-hook`) write `<session>.state.json` on SessionStart, UserPromptSubmit, Pre/PostToolUse, Stop, permission prompts and SessionEnd, including the start of each shell command so builds and tests get the right prop.
- **The statusline wrapper** (`bin/claude-touchbar-statusline`) saves the JSON Claude Code already hands your statusline to `<session>.status.json`, then runs your own command.
- **The agent** (`src/main.m`, one Objective-C file) reads those files once a second and draws at 30 fps. It uses the private `DFRFoundation` Control Strip API, the same one other Touch Bar tools use, so a future macOS release could break it.

Everything stays on your machine. Nothing is sent anywhere.

## Known limits

- Zed has no way to focus a specific terminal tab from outside, so tapping jumps to the right Zed window, not the exact tab.
- The working words are this project's own. Claude Code's spinner words never reach hooks.
- "Lines" counts the whole session, because that is what Claude Code reports.
- The first jump to Apple Terminal asks for permission to control Terminal.
- The trackpad tap only plays while a finger rests on the trackpad.

## License

MIT. Not affiliated with Anthropic.
