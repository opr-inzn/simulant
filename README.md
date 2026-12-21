# SImulant

A menu bar app for macOS that keeps coding agents running. It shows which Claude Code, Codex and T3 Code threads are working or waiting, and keeps the Mac awake for them, even with the lid closed.

Requires macOS 14 or later on Apple silicon.

## What it does

- **Active threads.** The panel lists the agent threads that are working or waiting, with their project and provider, and the recent ones that finished. The menu bar icon shows how many are active.
- **Lid closed while agents work.** With the lid closed, the Mac stays awake while an agent works and sleeps 2 minutes after the last one finishes. It sleeps anyway at 20% battery.
- **Stay awake.** Keeps the Mac from sleeping when idle, like `caffeinate`. Closing the lid still puts it to sleep.
- **Why the Mac is not sleeping.** The panel lists what keeps the Mac awake: agents, the wake link, Stay awake, and other apps that hold a sleep assertion.
- **Wake from iPhone.** A link (or a "Wake Mac" shortcut) that wakes the sleeping Mac within about 5 minutes and keeps it awake for 10 minutes so an agent can start.
- **Pause agents when hot.** When macOS reports the Mac as hot, or the battery passes a temperature you pick, SImulant stops the agent processes (`claude`, `codex` and their children) and continues them after 2 minutes of cool.
- **Reconnect Wi-Fi.** Turns Wi-Fi off and on when the Mac has had no internet for a minute while it is kept awake.
- **Lock Mac** from the panel.

## Install

Download `SImulant-<version>.zip` from the [latest release](https://github.com/opr-inzn/simulant/releases/latest), unzip it and move `SImulant.app` to Applications. Releases are signed with a Developer ID and notarized by Apple.

SImulant updates itself through [Sparkle](https://sparkle-project.org). Every 6 hours it checks the latest GitHub release and downloads a new version in the background; Update then appears in the top right corner of the panel and installs it. Check for Update in the same corner checks right away, and Settings has the switch. It installs an update only when the file carries a valid signature from SImulant's update key.

## The root helper

Keeping a Mac awake with its lid closed takes `pmset -a disablesleep 1`, which needs root. The first time you turn on lid mode or Wake from iPhone, SImulant asks for your password once and installs a small shell script as a launch daemon:

- `/Library/LaunchDaemons/local.simulant.lidguard.plist`
- `/Library/Application Support/SImulant/lid-guard.sh`, the script, which is also readable in [`Keeper.swift`](Sources/SImulant/Keeper.swift)
- `/Library/Application Support/SImulant/topics`, the Wake from iPhone topics, readable only by root

The helper turns sleep off only while SImulant is running and has asked for it, and turns it back on otherwise. It never writes to your files. A new version of SImulant whose helper differs asks for the password again.

To remove it:

```sh
sudo launchctl bootout system/local.simulant.lidguard
sudo rm -f /Library/LaunchDaemons/local.simulant.lidguard.plist
sudo rm -rf "/Library/Application Support/SImulant"
sudo pmset -a disablesleep 0
```

## Wake from iPhone

The Mac schedules a wake every 5 minutes and asks [ntfy.sh](https://ntfy.sh) whether the wake link was opened. Opening the link on the iPhone posts a message to a random topic that only this Mac knows. SImulant can also make a "Wake Mac" shortcut for Siri, the Action Button or the Lock Screen.

The topic in the link is the only thing that protects it: **anyone who has the link can wake your Mac** and keep it awake for 10 minutes. Treat it like a password. Don't paste it into chats, since apps that fetch link previews open it too.

To hear when the Mac woke, subscribe to the second topic shown under the link in the ntfy app. That topic only receives messages and cannot wake the Mac.

## Privacy

SImulant reads local state to find agent threads, read-only: `~/.claude*/projects`, `~/.codex/state_5.sqlite` and `~/.t3/userdata`. Nothing it reads leaves the Mac.

It connects to:

- `ntfy.sh`, only with Wake from iPhone on
- GitHub, for the daily update check
- Apple, to sign the "Wake Mac" shortcut, which includes the wake link. This happens the first time you show the wake link, and again whenever the link changes.

## Build from source

Needs Xcode 26 or later, for the Liquid Glass app icon.

```sh
./build-app.sh
```

This builds `build/SImulant.app`, copies it to `/Applications` and reopens SImulant if it was running. It signs with the first Developer ID Application certificate in your keychain, or `SIMULANT_SIGN_IDENTITY`, or ad hoc when there is none.

## Release

`./release.sh 0.1.1` tags the pushed commit as `v0.1.1`, builds, notarizes and staples the app, signs the zip with the update key and publishes it with `appcast.xml` as the latest GitHub release. The script lists what it needs at the top: a Developer ID certificate, the update key (`generate_keys --account simulant`) and a `notarytool` profile.

## License

[MIT](LICENSE)
