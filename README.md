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
- Notifications at **80 %** and **95 %** for the 5h and the weekly window, and when a window resets.
- The subscription plan is shown next to Claude and Codex (from `claude auth status` and the Codex limits reply). Antigravity doesn't expose its plan.
- Optional [**auto-start**](#-auto-start-your-next-5-hour-window-starts-without-you) of the next 5h window (off by default).

> **Unofficial.** Not affiliated with or endorsed by Anthropic or OpenAI. The Claude live source uses an undocumented endpoint that can change or stop working at any time. Use at your own risk.

## ⭐ Auto-start: your next 5-hour window starts without you

A 5-hour window only starts counting when you send a message. Auto-start sends one tiny message as soon as the old window is over, so the next reset arrives sooner.

### The benefit

Your window ended at 14:00 and you come back at 17:00:

```mermaid
gantt
    dateFormat HH:mm
    axisFormat %H:%M
    section Without
    Waiting, nothing is counting            :done, 14:00, 17:00
    Window starts when you return           :17:00, 22:00
    section With auto-start
    Window already counting while away      :active, 14:00, 19:00
    Next window, fresh allowance            :active, 19:00, 23:59
```

| | Without | **With auto-start** |
|---|---|---|
| Window you come back to resets at | 22:00 | **19:00** |
| Allowances you can use between 17:00 and 22:00 | 1 | **up to 2** |

It does not raise your limits, and the weekly limit still applies; it only moves **when** each 5-hour window starts.

### How it works

```mermaid
flowchart TD
    A([Tokenly refreshes]) --> B{"Auto-start on, with live data?"}
    B -- no --> Z([Do nothing])
    B -- yes --> C{"5h window over?"}
    C -- no --> Z
    C -- yes --> D{"Weekly limit left?"}
    D -- no --> Z
    D -- yes --> E{"5h since last success and 10 min since last try?"}
    E -- no --> Z
    E -- yes --> F["Send one tiny message with the official CLI"]
    F --> G{"Worked?"}
    G -- yes --> H(["New window is counting, silent notification"])
    G -- no --> I(["Audible notification, try again later"])
```

**Turn it on** from the menu (each one is separate and off by default):

| Menu item | What it runs once |
|---|---|
| Auto-start Claude window | `claude -p ok --model haiku --no-session-persistence --tools "" …` |
| Auto-start Codex window | `codex exec … ok` |
| Auto-start Gemini window | `agy -p ok --model gemini-3.8-flash-low --mode plan …` |

**Safety rules**

- Sends only when live data shows the 5h window is over.
- Skips while the weekly limit is used up.
- Never sends again within 5 hours of a successful start; a failure is retried no sooner than 10 minutes later.
- You get a silent notification on success and an audible one on failure.

**Good to know**

- Your Mac has to be awake and Tokenly running.
- It keeps starting windows while you are away, so those small messages count toward your weekly limit too.
- Each message uses a small slice of your quota (a Codex message is roughly 12k tokens because of its system prompt).
- Codex messages are saved in `~/.codex/sessions`, and each Gemini message adds a conversation to Antigravity's history.
- Gemini auto-start is new: a successful start hasn't been verified yet.

## Install

Requirements: macOS with the Xcode command line tools (`xcode-select --install`), and Claude Code, Codex and/or Antigravity CLI already signed in.

```bash
git clone https://github.com/MohamedAbd0/tokenly.git
cd tokenly
bash Tokenly/install.sh
```

This builds the app, copies it to `~/Applications/Tokenly.app` and starts it at every login (a LaunchAgent). Re-run it to update.

Uninstall:

```bash
launchctl bootout gui/$(id -u)/local.tokenly
rm -rf ~/Applications/Tokenly.app ~/Library/LaunchAgents/local.tokenly.plist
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
