# fitlock

A macOS menu-bar agent: steps on your Fitbit buy time on your laptop, and the screen locks when the time runs out.

- 1,000 steps buy 1 hour of work, banked up to 2 hours.
- Only active laptop time spends the balance. At zero the screen locks; 250 steps lift it.
- After 4 hours away the balance starts full again.
- The screen never locks while you are in a meeting: a camera that is on, an app recording from the microphone, or a calendar event with other people or a video link. A lock that is already up steps aside and comes back afterwards.
- Each morning the screen stays locked until a short meditation and a typed list for the day. The list is split into tasks and placed on your Google Calendar.
- Both locks have an **Emergency unlock** at the bottom of the screen. It needs no network.
- `fitlock mcp` is a read-only MCP server, so Claude can read your balance, your tracker data and the day's list.

All numbers are settings in `~/.config/fitlock/config.json`.

## Install

Requires macOS 14.4 or later and a Fitbit account moved to Google.

1. With Homebrew:

   ```sh
   brew install --cask vood/tap/fitlock
   fitlock install
   ```

   Or download the disk image from [Releases](https://github.com/vood/fitlock/releases), open it, and run in Terminal:

   ```sh
   /Volumes/fitlock/fitlock install
   ```

   The image is signed and notarized. `install` copies fitlock to `~/.local/bin` and keeps it running in the menu bar.

2. Create your own Google OAuth client. In Google Cloud Console, enable the Google Health API and the Google Calendar API, create an OAuth client of type "Desktop app", and save its JSON as `~/.config/fitlock/client_secret.json`. fitlock asks for read-only Google Health scopes (activity, sleep, health metrics) and `calendar.events`.

3. Connect and check:

   ```sh
   ~/.local/bin/fitlock auth
   ~/.local/bin/fitlock status
   ```

Optional: put an Anthropic API key in `~/.config/fitlock/anthropic_key` so the morning list can be split into tasks. Without it fitlock uses the `claude` command if it is signed in.

## Commands

`fitlock help` lists them. The useful ones: `status`, `steps`, `meeting` (what fitlock sees right now), `lock-now`, `show`, `uninstall`.

To add the MCP server to Claude Code:

```sh
claude mcp add --scope user fitlock -- ~/.local/bin/fitlock mcp
```

## Build from source

```sh
./build.sh            # build/fitlock for this Mac
./package.sh 1.1.0    # universal binary in build/fitlock-1.1.0.dmg
./package.sh 1.1.0 "Developer ID Application" notarytool   # signed and notarized with your own identity and keychain profile
```

## Privacy

fitlock runs only on your Mac. It talks to Google (your steps, sleep and calendar) with your own OAuth client, and to Anthropic only to split the morning list. Tokens and state stay in `~/.config/fitlock` and `~/.local/state/fitlock`.
