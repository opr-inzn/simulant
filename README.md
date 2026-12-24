# SImulant

SImulant is a macOS menu bar app for coding agents: Claude Code, Codex, T3 Code, Antigravity, Muse Code, and Mistral Vibe. It shows which agent threads are running or waiting and keeps your Mac awake for them, even with the lid closed. It also pauses the work Grok Build and Grok Bot do on your Mac when it gets hot.

Requires macOS 26 or later on Apple silicon.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/panel-dark.png">
    <img src="docs/panel-light.png" width="340" alt="The SImulant panel with three agents working, two finished threads, and the settings">
  </picture>
</p>

## What it does

- **Active and recent threads.** See which agent threads are working, waiting, or recently finished, along with their project and provider. The menu bar icon shows how many are active. Threads come from the Claude Code, Codex, Antigravity, Muse Code, and Mistral Vibe CLIs, the Codex app, and T3 Code with any provider it runs.
- **Lid closed while agents work.** Keeps your Mac awake with the lid closed while an agent works, then lets it sleep 2 minutes after the last one finishes. On battery, it lets the Mac sleep at 20%.
- **Stay awake.** Prevents idle sleep while the lid is open. Closing the lid still puts the Mac to sleep.
- **Why the Mac is awake.** Shows what is keeping your Mac awake: active agents, a Wake from iPhone request, Stay awake, or other apps.
- **Wake from iPhone.** Wake a sleeping Mac within about 5 minutes using a link or a "Wake Mac" shortcut, and keep it awake for 10 minutes so an agent can start.
- **Pause agents when hot, lid closed.** When the lid is closed and macOS reports the Mac is hot, or the battery reaches a temperature you choose, SImulant pauses running Claude Code, Codex, Antigravity, Muse Code, and Mistral Vibe processes (and their child processes), plus the commands Grok Build and Grok Bot run on your Mac, and resumes them after 2 minutes once the Mac cools down, or as soon as you open the lid. With the lid open, agents are never paused.
- **Reconnect Wi-Fi.** Turns Wi-Fi off and back on if Wi-Fi drops with no internet for a minute while SImulant is keeping the Mac awake.
- **Lock Mac.** Lock the screen from the panel.

## Install

1. Download `SImulant-<version>.zip` from the [latest release](https://github.com/opr-inzn/simulant/releases/latest).
2. Unzip it and move `SImulant.app` to your **Applications** folder.
3. Open **SImulant**. You can turn on **Open at login** in Settings.

SImulant checks for updates every 6 hours, downloads new versions in the background, and shows **Update** in the top right corner of the panel when one is ready.

## Quitting

Quitting SImulant undoes what it set: paused agents continue, the Mac can sleep again, and Wake from iPhone stops until you open SImulant again. Paused agents also continue if SImulant crashes or is force quit.

## Wake from iPhone

While asleep, your Mac wakes briefly every 5 minutes and checks [ntfy.sh](https://ntfy.sh) for a wake request. Open your wake link on your iPhone, or run the "Wake Mac" shortcut from Siri, the Action Button, Control Centre, or the Lock Screen. On the next check, your Mac wakes up and stays awake for 10 minutes so an agent can start.

**Treat your wake link like a password.** Anyone who has the link can wake your Mac and keep it awake for 10 minutes, as often as they like until the battery reaches 20%. They cannot unlock it, run anything, or see your files. Do not paste it into chat apps or notes that fetch link previews, because a preview opens the link and wakes the Mac. The "Wake Mac" shortcut contains the link, so do not share that either.

Every Mac makes its own random link. Nothing about you or your Mac is in it, and a Mac set up from a copy or backup of another one makes a new link when SImulant first opens.

If someone else gets your link, click **Reset Link…** next to it. The old link stops working, so scan the new one or add the shortcut again on your iPhone.

To get an alert when your Mac wakes up, subscribe to the second topic shown under the wake link in the ntfy app. That topic cannot wake your Mac, but anyone who has it can read your alerts and send you fake ones. **Reset Link…** does not change it.

## The root helper

Keeping a Mac awake with the lid closed requires changing macOS's sleep setting (`pmset -a disablesleep 1`), which needs administrator permission.

The first time you turn on **Lid closed while agents work** or **Wake from iPhone**, SImulant asks for your macOS password once and installs a small background helper:

- `/Library/LaunchDaemons/local.simulant.lidguard.plist` — starts the helper with macOS
- `/Library/Application Support/SImulant/lid-guard.sh` — the helper script (also readable in [`Keeper.swift`](Sources/SImulant/Keeper.swift))
- `/Library/Application Support/SImulant/topics` — your Wake from iPhone topics, readable only by root

The helper turns sleep off only while SImulant is running and requests it, and turns sleep back on otherwise. It never writes to your files. If a future update changes the helper, SImulant asks for your password again.

To remove the helper:

```sh
sudo launchctl bootout system/local.simulant.lidguard
sudo rm -f /Library/LaunchDaemons/local.simulant.lidguard.plist
sudo rm -rf "/Library/Application Support/SImulant"
sudo pmset -a disablesleep 0
```

## Privacy

SImulant reads local agent state on your Mac, read-only:

- `~/.claude*/projects`
- `~/.codex/state_5.sqlite` (and the session files it points to)
- `~/.t3/userdata`
- `~/.gemini/antigravity-cli` (conversation titles, folders, and step status)
- `~/.local/share/muse/sessions`
- `~/.vibe/logs/session`
- `~/.grok/agent-host-daemon/molten-daemon.pid` and `~/.grokbot/local-exec-supervisor.json` (only to find Grok's background processes when the Mac is hot)

Nothing it reads leaves your Mac.

SImulant connects to three services:

- **ntfy.sh** — only when **Wake from iPhone** is on.
- **GitHub** — every 6 hours to check for updates (can be turned off in Settings).
- **Apple** — to sign the "Wake Mac" shortcut, which includes your wake link. This happens the first time you show the wake link, and again if the link changes.

## License

[MIT](LICENSE)
