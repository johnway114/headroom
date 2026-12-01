# Headroom

A native macOS menu bar extra that shows how much [Oh My Pi](https://github.com/can1357/oh-my-pi) usage you have left, per provider, at a glance.

Headroom shells `omp usage --json` on a schedule and renders the result as a status item plus popover. No browser, no Electron, no resident `omp` process — one small SwiftUI app.

## What it shows

- Authenticated providers except xAI, grouped and sorted so the tightest budget is on top (xAI is excluded from the menu bar indicator as well)
- Remaining percent per usage window and model tier
- Multiple accounts share a compact side-by-side grid: one row per usage window, with each account's remaining percentage, bar, and reset time kept separate. Hover a column heading for its full account identity; scroll horizontally when there are more accounts than fit.
- Reset times ("resets in 2h 10m") and snapshot age
- The menu bar mark tracks your tightest window, so a glance tells you whether you are about to hit a limit

## Requirements

- macOS 14 or newer
- Xcode command line tools with a Swift 6.2 toolchain
- [Oh My Pi](https://github.com/can1357/oh-my-pi) installed with providers already logged in

## Install

```sh
git clone https://github.com/johnway114/headroom.git
cd headroom
make install
open ~/Applications/Headroom.app
```

`make install` builds a release binary and assembles `Headroom.app` in `~/Applications`. The extra appears as a template portal mark in the menu bar; click it for the usage popover. Refresh and Quit are compact arrow/power icons; Keep awake on power and Open at login remain checkboxes in the footer.

If a menu bar manager (Hidden Bar, Bartender) swallows the extra, drag the mark out of the hidden section. When the front app's menus crowd the bar, macOS parks the item off screen on its own; `open -a Headroom` still opens the popover, which then drops from the right end of the menu bar.

### Calendar reset events

Calendar syncing runs automatically in the installed app. On first launch, macOS asks for **full Calendar access**, needed to find and update existing events rather than only add new ones. If access is denied, usage tracking continues and the popover shows how to restore permission in System Settings → Privacy & Security → Calendars.

Headroom creates its own **Headroom** calendar, preferring a local calendar source and falling back to the default calendar account's source. Local events stay on this Mac; events in an iCloud or other synced account follow that account's normal syncing. An existing calendar with the same name is not adopted.

Each eligible provider account and usage window gets one five-minute, free/busy-free event at its reported reset time, without alerts. **Five-hour windows, all OpenCode providers, and Fable usage are excluded from Calendar**; their existing managed entries are removed when reported, while Headroom's usage display is unchanged. A successful usage refresh moves the existing entry when the reset timestamp changes, including after a provider-side manual reset. Replenished usage does not imply a changed reset time: the provider's timestamp remains authoritative. A successful window reporting no reset or an elapsed reset removes that window's entry; other missing/failed windows and failed fetches retain the last known event.

Syncing runs after a fresh fetch on launch, every 15 minutes while Headroom is running, and when you click the refresh icon. It does not run while the app is quit or the Mac is asleep. Headroom only manages its marked events in its dedicated calendar; it does not inspect your other calendars or modify your appointments.

### Keeping the Mac awake with an external monitor

**Keep awake on power** is a reversible checkbox that prevents idle sleep while connected to external power. Turning it off or quitting Headroom releases its `caffeinate -s` assertion. It does not change global sleep settings or require administrator access.

For closed-display mode, connect an external monitor, power, and an external keyboard and mouse/trackpad before closing the lid. macOS handles this [supported closed-lid setup](https://support.apple.com/en-la/102501); approve accessories first if prompted. The toggle does not force headless closed-lid operation or prevent sleep when power is disconnected.

## Configuration

`omp` is resolved from `~/.local/bin/omp`, Homebrew, or a login shell `PATH`. Point Headroom at a specific binary with:

```sh
defaults write com.johnconway.headroom ompPath /path/to/omp
```

To hide specific provider accounts from Headroom without logging them out of
`omp`, set their email addresses or `provider:email` identifiers as a macOS preference:

```sh
defaults write com.johnconway.headroom hiddenUsageEmails -array "google-antigravity:user@example.com"
```

Headroom applies this to both fresh usage data and its cached snapshot. You can provide
either a plain email (to exclude across all providers) or prefix it with the provider/alias
(e.g. `google-antigravity:user@example.com`, `gemini:user@example.com`, `openai:user@example.com`).

### Antigravity CLI (`agy`) quota integration

Headroom also merges live Gemini quota snapshots written by the Antigravity CLI's custom `statusLine` hook into `~/Library/Caches/com.johnconway.headroom/antigravity.json`, without running Gemini through `omp`.

Install the capture script and enable it in `~/.gemini/antigravity-cli/settings.json`:

```sh
cp Scripts/antigravity-statusline.sh ~/.gemini/antigravity-cli/headroom-statusline.sh
chmod +x ~/.gemini/antigravity-cli/headroom-statusline.sh
```

```json
{
  "statusLine": {
    "type": "command",
    "command": "~/.gemini/antigravity-cli/headroom-statusline.sh",
    "enabled": true,
    "padding": 0,
    "stack_with_default": true
  }
}
```

Whenever `agy` runs in a terminal, it writes the latest quota snapshot atomically and Headroom picks it up automatically for the menu bar indicator, popover, and Calendar reset syncing. If a cached window's reset time passes while `agy` is closed, Headroom rolls that window back to 100% after a 60-second grace window until `agy` reports a new snapshot.


## Development

```sh
make test      # swift test
make install   # release .app into ~/Applications
make uninstall
```

The package splits into `HeadroomCore` (decoding and formatting of `omp usage --json`, unit tested against a fixture) and `Headroom` (the menu extra app).

## License

MIT — see [LICENSE](LICENSE).
