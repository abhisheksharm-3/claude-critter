# claude-critter

A tiny pixel critter that lives in your Mac's menu bar and your MacBook's Touch Bar and shows what Claude Code is doing, in every app, without switching windows.

![The critter going from ready to working, asking for permission, and finishing](docs/demo.gif)

It sits in the Control Strip, so it stays put whether you are in a browser, Figma or Slack. Tap it and the whole Touch Bar turns into a live status line for your session.

## In the menu bar

![The critter in the menu bar](docs/menubar.gif)

With one session, the menu bar shows its critter, with the context ring and the tool in hand, and what it is doing ("Noodling… 1:45"). With several, it shows the whole team as tiny critters, one per session, each in its own colour and mood. A red **Needs you** pill appears whenever a session is waiting on you, and a gold **Done!** when one finishes.

Click it:

![The menu: a pixel stage of every session, then the session list](docs/menubar-list.png)

- **The stage.** Every open session stands on a little pixel stage, working ones holding their tools, a finished one sparkling, an idle one dozing. The one that needs you steps forward with its question in a speech bubble. Click a critter to open its terminal. By day in light mode, at dusk under the moon in dark mode.
- **The list.** Sessions sorted by what needs you. A waiting one expands with the exact command and Deny, Hold to allow and Open terminal. The rest are one line each with what they are doing, context and cost. Click a row to open its terminal.
- **Music.** Album art, the song, previous / play-pause / next and the pixel seek bar.
- **Limits.** Your 5-hour and 7-day usage with reset times.

The menu follows your system's light or dark theme. To hide the menu bar critter: `defaults write claude-critter hideMenuBar -bool YES && launchctl kickstart -k gui/$(id -u)/com.github.claude-critter`

### Between turns

![The reply ticker, changed files, a meeting reminder and the waiting-room game](docs/extras.gif)

- **Last reply.** When Claude finishes, its final message scrolls across the bar in place of "All finished", and stays until your next prompt.
- **Changed files.** A "3 files" chip shows what the turn touched. Tap it for a strip of the files with their added and removed lines, swipe through, and tap one to open it in Zed (or your default editor).
- **Meetings.** From 15 minutes before a calendar event, a "Standup in 4m" pill appears and the critter puts on a tiny tie. The first time, macOS asks for calendar access; say no and this simply stays off.
- **A game for long waits.** While Claude works, tap the pixel gamepad and the critter dashes along a little runner: tap to jump the pixel bugs. It keeps your best score and closes the moment Claude needs you or finishes.
- **Pet it.** Tap the critter on the Touch Bar for hearts, swipe across it to feed it a cookie. After about three hours in one session it looks tired, and the menu shows your daily streak.

### Music

![Album art, the music strip and the glow](docs/music.gif)

When Spotify or Apple Music is playing, the critter puts on headphones. While Claude is idle it bobs along with little notes floating up, the song shows in the menu bar, and the idle facts mention what you are listening to.

The song's album art appears on the Touch Bar whenever there's a track, dimmed while paused. Tap it and the stats make way for a media strip: the song and artist, previous, play/pause and next, and a seek slider with elapsed and total time. Tap ✕ to close it, or leave it and it tucks itself away after 20 seconds. The menu shows the same controls. The first time you use them, macOS asks once whether claude-critter may control Spotify or Music. While a song plays, soft clouds in the cover's own colours drift slowly behind the whole Touch Bar and the menu's music card, fading out when you pause: a glow made from the artwork itself, with nothing fetched from anywhere else.

## In the Control Strip

![The critter in the Control Strip with its context ring](docs/strip.gif)

The full critter bar stays pinned: it comes up at login and after your Mac wakes, in every app. Tap the critter in the Control Strip to switch to the current app's own Touch Bar buttons, and tap it again to bring the critter bar back. To have it appear only when you tap or when Claude needs you, run `defaults write claude-critter pinBar -bool NO`.

While any session is working, waiting on you, or just finished, the Touch Bar stays lit instead of dimming after a minute. This works by telling macOS you're active, so your screen stays awake during that time too; once every session is idle, normal sleep resumes. Turn it off with `defaults write claude-critter keepAwake -bool NO`.

Even folded down to one slot it tells you plenty. It holds whatever tool Claude is using, and a thin ring around it fills with the session's context, going from mint to gold, orange and red as it fills up.

## What it shows

| State | When | The critter |
| --- | --- | --- |
| **Ready** | Idle. The line underneath trades strange-but-true facts with facts about your own session ("This session holds about 2 copies of The Hobbit") | Breathes, blinks, and now and then stretches, yawns, waves or looks up at you |
| **Noodling…** | Working. The title picks from 130 words, one per turn, changing every 45 seconds, above the real activity and elapsed time ("Editing files · 14s") | Walks fast with a tool in hand |
| **Needs you** | A permission prompt is waiting | Hops with a blinking "?". The full bar pops up by itself and the trackpad taps you |
| **Done!** | The turn finished | Happy eyes and sparkles, then back to Ready |

### Idle facts

Every 15 seconds the idle line switches between an odd fact and one about your session: cost in coffees, lines written, how much of the chat comes from cache, how long you have been at it, or how many Claudes you have open. Tap a fact to open the whole thing across the bar.

Add your own facts, one per line, to `~/.claude/critter-facts.txt`. They mix in within a minute, no restart needed.

### Tools in hand

![Pencil, magnifier, terminal, hammer, flask, globe, brush and buddy props](docs/props.gif)

A pencil for edits, a magnifier for reading and searching, a terminal for commands, a hammer striking sparks for builds and installs, a bubbling flask for tests, a spinning globe for the web, a paintbrush for new files, and a little buddy hopping along while agents run.

### Moods from the real numbers

![The critter sweating, panicking, and fading](docs/moods.gif)

It sweats when context passes 80%, panics near the 5-hour limit, dozes off with drifting "z"s after ten idle minutes, and fades when the prompt cache has gone cold.

### Stats that only speak up when they matter

![The rotating stats slot](docs/rolling.gif)

Model and context are always there. One more fixed-width slot ticks through your 5-hour and 7-day limits with their reset times ("5H · 4H 8M"), the prompt cache once it has under 15 minutes left, lines changed once there are any, and cost. Numbers count up to new values, use fixed-width digits so nothing jitters, and are colored by how much they matter.

### A party for long runs

![Confetti after a long run finishes](docs/confetti.gif)

When a turn that took five minutes or more finishes, the bar pops up and throws pixel confetti. Short turns get a quiet "Done!", so the confetti stays special.

### Allow or deny from the Touch Bar

When Claude asks for permission, the bar shows the actual command ("Bash · rm -rf dist && npm run build") with three buttons:

- **Deny**: one tap.
- **Hold to allow**: fills green while you hold it and approves after 0.7 seconds, so a stray brush of the bar can never approve anything. It only appears when the whole request fits on screen: a single command, URL or search under 70 characters, with no `;`, `&&`, `|`, backticks or `$( )`. Longer or chained commands and file edits get Deny and Terminal only, so you never approve something you couldn't read.
- **Terminal**: steps aside and jumps you to the session to answer there.

The normal terminal prompt still works the whole time. If you answer there, or don't tap within 30 seconds, the bar steps back.

### Seasonal touches

All December the critter wears a Santa hat. Between 1 and 5am it switches to a nightcap and suggests you wrap up.

## Many sessions

![A second session asking for permission takes over, then hands back](docs/sessions.gif)

Every Claude Code session is tracked on its own, with its own critter color, so numbers never jump between sessions and you can tell threads apart at a glance.

- The bar follows the session that acted most recently, and a session waiting on permission always takes over.
- The thread name sits above the status, with `+2` when other sessions are open.
- **Swipe** across the status to step through sessions, or **tap the thread name or the critter**. Content slides the way your finger moved, and the critter's color cross-fades.
- **Tap the status text** to jump to that session's terminal: the exact tab in Apple Terminal, or the project's window in Zed.

## Install

You need a Mac and [Claude Code](https://claude.com/claude-code). The Touch Bar parts appear on MacBook Pros that have one.

With Homebrew:

```sh
brew install abhisheksharm-3/tap/claude-critter
claude-critter-setup
```

Or from source (needs the Xcode command line tools, `xcode-select --install`, and `jq`):

```sh
git clone https://github.com/abhisheksharm-3/claude-critter.git
cd claude-critter
./install.sh
```

Then start a new Claude Code session. Setup:

1. Starts the agent at login with a LaunchAgent.
2. Adds hooks to `~/.claude/settings.json` that record each session's state in `~/.claude/critter/`, plus a permission hook for the Allow and Deny buttons.
3. Wraps your statusline command, if you have one, so it can save the session stats. Your statusline looks exactly the same. A backup of your settings goes to `settings.json.bak-claude-critter`.

Re-running it is safe. To update, run `brew upgrade claude-critter`, or `git pull && ./install.sh`.

### Full-width mode

![Brightness and volume in full-width mode](docs/controls.gif)

Turn on **Full-width Touch Bar** at the bottom of the menu (or `defaults write claude-critter fullWidth -bool YES`) and the critter bar takes the entire Touch Bar: no ✕, no Control Strip, and the music glow runs edge to edge, fading into black at both ends. In their place, the right end gets a pixel sun and speaker: tap the sun for a brightness slider or the speaker for volume and mute, each sliding in where the stats were and tucking away after 15 seconds. ⌄ tucks the whole bar away when you need the current app's own Touch Bar buttons; tap the critter in the Control Strip to bring it back. The switch only appears on Macs that have a Touch Bar.

### Give it more room

The Control Strip has four slots. To put the critter where Play/Pause was:

```sh
defaults write com.apple.controlstrip MiniCustomized -array com.apple.system.brightness com.apple.system.volume com.apple.system.mute
killall ControlStrip
```

Or drag Play/Pause out in System Settings → Keyboard → Touch Bar Settings → Customize Control Strip.

## Uninstall

```sh
claude-critter-setup uninstall && brew uninstall claude-critter   # Homebrew
./uninstall.sh                                                      # from source
```

Either way it stops the agent, removes the hooks, and restores your original statusline.

## Design

The motion follows Benji's [Family Values](https://benji.org/family-values): simplicity through gradual revelation (stats appear only when relevant), fluidity that matches your gesture (swipes slide the way you moved, changed words animate in place while unchanged ones stay put), and delight rationed by rarity (small idle moments, confetti only for long runs). With Reduce Motion turned on in macOS, every move becomes a plain fade and the idle moments and confetti stop.

## How it works

- **Hooks** (`bin/claude-critter-hook`) write `<session>.state.json` on SessionStart, UserPromptSubmit, Pre/PostToolUse, Stop, permission prompts and SessionEnd, including the start of each shell command so builds and tests get the right prop, the transcript's location when a turn ends (for the reply ticker), and each turn's changed files in `<session>.files.json`.
- **The permission hook** (`bin/claude-critter-permission`) offers each PermissionRequest on the bar and returns Allow or Deny if you tap. It stays silent, leaving the decision to the normal prompt, when the agent isn't running, after 30 seconds, or once the session moves on.
- **The statusline wrapper** (`bin/claude-critter-statusline`) saves the JSON Claude Code already hands your statusline to `<session>.status.json`, then runs your own command.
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
