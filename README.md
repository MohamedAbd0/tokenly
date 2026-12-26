<p align="center"><img src="docs/icon.png" width="128" alt="Tokenly icon"></p>

# Tokenly

A tiny macOS menu-bar app that shows your **Claude Code**, **Codex** and **Antigravity (`agy`)** subscription limits as progress bars.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/menubar-dark.png">
    <img src="docs/menubar-light.png" height="44" alt="Menu bar: two bars per tool, green for the 5-hour window and purple for the weekly window">
  </picture>
  &nbsp;&nbsp;&nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/dropdown-dark.png">
    <img src="docs/dropdown-light.png" width="320" alt="Dropdown with the percentage and reset time of each window">
  </picture>
</p>

Green is the 5-hour window, purple the weekly one (red from 90 %).

- Two bars each for Claude and Codex in the menu bar (5h + week). The number is the 5h percentage.
- Antigravity's two quota groups (Gemini, Claude/GPT) are in the dropdown only, if `agy` is installed.
- Click it for a detail list: percentage and time until reset for each window.
- Refreshes every 5 seconds. Data older than an hour is dimmed.
- Claude's last live reading is kept across restarts. If the usage endpoint rate-limits Tokenly (HTTP 429), it waits 5 minutes before asking again.
- Notifications at **80 %** and **95 %** for the 5h and the weekly window, and when a window resets.
- The subscription plan is shown next to Claude and Codex (from `claude auth status` and the Codex limits reply). Antigravity doesn't expose its plan.
- Optional [**auto-start**](#-auto-start-your-next-5-hour-window-starts-without-you) of the next 5h window (off by default).

> **Unofficial.** Not affiliated with or endorsed by Anthropic or OpenAI. The Claude live source uses an undocumented endpoint that can change or stop working at any time. Use at your own risk.

## ⭐ Auto-start: your next 5-hour window starts without you

A 5-hour window only starts counting when you send a message. Auto-start sends one tiny message as soon as the old window is over, so the next reset arrives sooner.

<p align="center"><a href="https://github.com/MohamedAbd0/tokenly/blob/main/docs/autostart.mp4"><img src="docs/autostart-video.png" width="720" alt="Play the video: the same day with and without auto-start. Without it the window resets at 22:00, with it at 19:00."></a><br><sub>▶ Watch the video (37 s, with sound)</sub></p>

### The benefit

Your window ended at 14:00 and you come back at 17:00:

<p><img src="docs/autostart-benefit.svg" width="880" alt="Timeline: without auto-start the window starts when you return at 17:00 and resets at 22:00. With it, the window started at 14:00, resets at 19:00 and a fresh one follows."></p>

| | Without | **With auto-start** |
|---|---|---|
| Window you come back to resets at | 22:00 | **19:00** |
| Allowances you can use between 17:00 and 22:00 | 1 | **up to 2** |

It does not raise your limits, and the weekly limit still applies; it only moves **when** each 5-hour window starts.

<p><img src="docs/autostart-flow.svg" width="880" alt="How it works: 1) the 5h window is over, 2) weekly limit is left, 3) not too soon since the last success or try, 4) one tiny message is sent, 5) the new window is counting. If a check says no, nothing is sent; if the message fails you get an alert."></p>

**Turn it on** from the menu (each one is separate and off by default):

| Menu item | What it runs once |
|---|---|
| Auto-start Claude window | `claude -p ok --model haiku --no-session-persistence --tools "" …` |
| Auto-start Codex window | `codex exec … ok` |
| Auto-start Gemini window | `agy -p ok --mode plan --model <cheapest "-low" model> …` |

**Safety rules**

- Sends only when live data shows the 5h window is over. One exception: if Claude Code's saved login has expired (for example after a long sleep), no live data can come back until Claude Code runs, so the message is sent to renew it.
- Skips while the weekly limit is used up.
- Never sends again within 4 hours of a successful start (a window can't end sooner); a failure is retried no sooner than 10 minutes later.
- You get a silent notification on success and an audible one on failure.

**Good to know**

- Your Mac has to be awake and Tokenly running.
- It keeps starting windows while you are away, so those small messages count toward your weekly limit too.
- Each message uses a small slice of your quota (a Codex message is roughly 12k tokens because of its system prompt).
- Codex messages are saved in `~/.codex/sessions`, and each Gemini message adds a conversation to Antigravity's history.
- Gemini auto-start only runs when Antigravity reports a 5-hour window for your plan; with a weekly-only limit there is nothing to start. A successful Gemini start hasn't been verified yet.

## Install

Requirements: macOS with the Xcode command line tools (`xcode-select --install`), and Claude Code, Codex and/or Antigravity CLI already signed in.

```bash
git clone https://github.com/MohamedAbd0/tokenly.git
cd tokenly
bash Tokenly/install.sh
```

This builds the app, copies it to `~/Applications/Tokenly.app` and starts it at every login (a LaunchAgent).

Update:

```bash
git pull
bash Tokenly/install.sh
```

Uninstall (the last line removes your saved settings):

```bash
launchctl bootout gui/$(id -u)/local.tokenly
rm -rf ~/Applications/Tokenly.app ~/Library/LaunchAgents/local.tokenly.plist
defaults delete local.tokenly
```

## Where the numbers come from

| Tool | Source |
|------|--------|
| **Codex (live)** | Asks the official CLI (`codex app-server`, `account/rateLimits/read`) about once a minute. Same numbers as `/status`, including usage from other devices; uses no quota. |
| **Codex (fallback)** | If the CLI can't answer, the newest `rate_limits` event in `~/.codex/sessions/**/*.jsonl`. |
| **Claude (live)** | Tokenly reads Claude Code's own login from the macOS Keychain (`Claude Code-credentials`) **at runtime** and asks `api.anthropic.com/api/oauth/usage` about once a minute. This works from the CLI, the VS Code extension and the desktop app. macOS will ask you to allow Keychain access; choose *Always Allow*. |
| **Claude (CLI fallback)** | If the live source is unavailable, Tokenly reads `~/.claude/.usage.json`, written by Claude Code's status line (CLI sessions only). To enable it, add this right after `input=$(cat)` in your `~/.claude/statusline.sh` (needs `jq`): |

```bash
printf '%s' "$input" | jq -ce 'select(.rate_limits != null) | {ts: (now|floor), rate_limits: .rate_limits}' > ~/.claude/.usage.json.tmp 2>/dev/null && [ -s ~/.claude/.usage.json.tmp ] && mv ~/.claude/.usage.json.tmp ~/.claude/.usage.json
```

**Antigravity:** Tokenly runs `agy -p /usage` about once a minute (no tokens used; needs an `agy` version whose print mode supports `/usage`). Auto-start covers its Gemini group only.

The dropdown shows which source is in use (`live`, `CLI` or `sessions`) and the reason if the live source fails.

**Sign in needed?** When a CLI has no login, the menu bar shows `login` instead of a percentage, and the dropdown shows a warning and a **Sign in to …** button that opens the CLI's own login command in Terminal. For Claude, Tokenly uses the login of the Claude Code **CLI / VS Code extension**; the Claude desktop app keeps its own login, which Tokenly can't use.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/signin-dark.png">
    <img src="docs/signin-light.png" width="320" alt="Menu bar showing login in orange, and the dropdown with a sign-in warning and a Sign in button">
  </picture>
</p>

## Privacy and safety

- No telemetry, no accounts. The only network call Tokenly makes itself is the usage request to `api.anthropic.com`, with your own token (Codex and Antigravity limits are fetched by their own CLIs with their own logins). The token is read from the Keychain when needed, kept in memory, and never logged or written to disk.
- Tokenly doesn't modify your files. The one optional change (the status-line snippet above) is yours to make.
- Notifications are silent banners except the 95 % alert and auto-start failures.

## Development

One file, no dependencies: [`Tokenly/main.swift`](Tokenly/main.swift).

```bash
bash Tokenly/build.sh                          # builds Tokenly.app here
Tokenly.app/Contents/MacOS/Tokenly --selftest  # parser/alert/auto-start logic checks
Tokenly.app/Contents/MacOS/Tokenly --print     # print what the menu would show
Tokenly.app/Contents/MacOS/Tokenly --screenshots docs  # re-render the README images (sample data)
```

The icon is drawn by [`Tokenly/icon/make-icon.swift`](Tokenly/icon/make-icon.swift).

## License

[MIT](LICENSE)
