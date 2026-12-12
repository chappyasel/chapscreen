# Chapscreen

See and control your Macs from your phone over Tailscale. A small Swift helper on each Mac captures
one window or a whole display with ScreenCaptureKit, encodes it to H.264 with VideoToolbox, and
streams it over a WebSocket to a web page. The page decodes it with WebCodecs and sends taps,
scrolls and keys back, which the helper posts as mouse and keyboard events. An optional iOS app
shows the same page with native controls.

## Security: read this first

The helper has no login. Anyone who can reach a Mac's serve URL can see its screen and use its
mouse and keyboard. What keeps others out:

- The helper listens on `127.0.0.1` only. `tailscale serve` publishes it over HTTPS to devices
  on your tailnet, and nowhere else.
- Your tailnet's access rules. Every device and user that can reach the Mac on port 443 has full
  control of it. If you share the tailnet, or a device on it, with anyone, restrict access with
  Tailscale ACLs or grants first.
- Funnel stays off. Never run `tailscale funnel` for these ports: that puts the Mac's controls on
  the public internet.
- The helper accepts a WebSocket only from its own serve origin (`--origin`, which `mac.sh` sets)
  and answers only to known `Host` names. Browsers let any site open a WebSocket to any host, so
  without the origin check a page on another site, opened on any device on the tailnet, could
  control the Mac. Clients that send no `Origin` (scripts, not browsers) are allowed, which is
  why the tailnet itself is the boundary.

Hammerspoon runs the helper so it inherits Hammerspoon's Screen Recording and Accessibility
permissions. Granting those to Hammerspoon lets any of its scripts record the screen and control
the Mac, not only this one.

macOS shows its screen-recording indicator in the menu bar while the helper captures. The helper
captures only while a phone is connected and stops 10 seconds after the last one leaves.

## Requirements

- macOS 14 Sonoma or later on each Mac. Built and used on Apple silicon; Intel Macs are untested.
- Swift 5.9 or later on the Mac you build on (Xcode 15+ or its Command Line Tools), which also
  provide `/usr/bin/python3`.
- [Tailscale](https://tailscale.com) on each Mac and the phone, with MagicDNS and HTTPS
  certificates on (Tailscale admin console → DNS → HTTPS Certificates). The `tailscale` command
  must be on each Mac's `PATH` in a login shell (in the Tailscale app: Settings → Install CLI).
  Safari exposes WebCodecs only to HTTPS pages, so plain `http://` won't decode video.
- [Hammerspoon](https://www.hammerspoon.org) on each Mac, with Accessibility and Screen Recording
  granted to it in System Settings → Privacy & Security.
- SSH with key login from the Mac you build on to each other Mac (System Settings → General →
  Sharing → Remote Login on each one). Deploy runs `ssh -o BatchMode=yes`, so it never asks for a
  password.
- Optional: Node.js for `scripts/mac.sh check` and the test tools.
- Optional, for the iOS app: iOS 26, Xcode 26, [XcodeGen](https://github.com/yonaskolb/XcodeGen),
  and an Apple developer account (a free one works for your own phone).

## Install

1. Clone this repo on the Mac you build on.
2. List your Macs:

   ```sh
   mkdir -p ~/.config/chapscreen
   cp config.example.json ~/.config/chapscreen/config.json
   ```

   Each entry under `macs` is one Mac, by a key you choose:

   | key | meaning |
   | --- | --- |
   | `tailscale` | the Mac's Tailscale machine name, the first part of `<name>.<tailnet>.ts.net` |
   | `ssh` | how `ssh` reaches it: a host, `user@host`, or a `Host` alias from `~/.ssh/config` |
   | `label` | the name the page and the app show |
   | `hostnames` | the Mac's `scutil --get LocalHostName`, so the script knows when it runs on that Mac and skips SSH |
   | `symbol` | optional SF Symbol for the menu, such as `laptopcomputer` or `desktopcomputer` |
   | `role` | optional; `daily` sorts that Mac first |

   Optional top-level keys: `tailnet` (such as `example.ts.net`; by default the tailscale CLI's
   MagicDNS suffix), `build` (a command the release build runs under, as a list), `launch_agent`
   (the label for extra accounts' launch agents, default `local.chapscreen`), `accounts` (below),
   and `hosts` (a JSON file, or list of files, to read the Macs from instead of `macs`).
   `config.json` at the repo root, or `$CHAPSCREEN_CONFIG`, takes precedence over
   `~/.config/chapscreen/config.json`.

3. Deploy to each Mac and publish it on the tailnet:

   ```sh
   scripts/mac.sh studio deploy   # build, copy the helper and page over, install the Hammerspoon module, restart
   scripts/mac.sh studio serve    # tailscale serve: https://studio.<your tailnet>.ts.net/
   ```

   The first deploy adds `require("hs.ipc")` and `chapscreen = require("chapscreen")` to
   `~/.hammerspoon/init.lua`, keeping a backup. If it says Hammerspoon didn't answer, use Reload
   Config from Hammerspoon's menu bar icon once.

4. Check every Mac: `scripts/mac.sh check` streams 2 seconds from each and exits 1 if any fail.

5. On the phone, open a Mac's serve URL in Safari and use Share → Add to Home Screen.

Other commands:

```sh
scripts/mac.sh list            # the Macs, as the page and the app see them
scripts/mac.sh macs            # send that list to every Mac's page, without a deploy
scripts/mac.sh <mac> stop      # stop, and stay stopped across restarts
scripts/mac.sh <mac> start     # undo stop
scripts/mac.sh <mac> status
scripts/mac.sh <mac> logs
```

Deploy writes `web/macs.json` from the config, so the page's and the app's Mac menus pick up a new
Mac with its next deploy (or `scripts/mac.sh macs`), with no new app build.

Hammerspoon starts the helper when it opens and restarts it within 5 seconds if it exits
(`scripts/hammerspoon/chapscreen.lua`). A phone leaves when the page is hidden, which closes its
socket; the helper also drops a phone it hasn't heard from in 15 seconds. After 15 minutes without
a touch the page pauses and disconnects. `tailscale serve --bg` survives restarts.

## Peek

`peek <mac> [out.jpg] [--width N]` saves one still of a Mac's main display and prints its path.
It's read-only: the helper answers `GET /peek.jpg?w=<width>&by=<who>` with a single screenshot,
so nothing keeps capturing between requests, and logs every peek to
`~/.local/state/chapscreen/peeks.jsonl`. Deploy installs it as `~/.local/bin/peek` and copies
your config to `~/.config/chapscreen/config.json` on that Mac.

## Other accounts on a Mac

`accounts` in the config lists extra macOS accounts by Mac key, each with its own tile:

```json
"accounts": {"studio": [{"user": "alex", "label": "Studio · Alex", "port": 8766, "https_port": 8443}]}
```

`scripts/mac.sh studio/alex deploy` copies the helper into that account over `ssh alex@…` and loads
a launch agent in its login session on `port`; `scripts/mac.sh studio/alex serve` publishes that
port on `https_port` from your own login. macOS shows one account on the screen at a time: the
other account's helper waits, and its page says so instead of showing black video. The account
grants Screen Recording and Accessibility once, from the prompts the helper raises the first time
it runs while that account is on the screen.

## The iOS app (optional)

The app shows the same page in a full-screen web view and draws the bars and keyboard natively,
keeps the screen awake, and adds haptics. First set your own signing team: create
`ios/Local.xcconfig` (git ignores it) with

```
DEVELOPMENT_TEAM = ABCDE12345
BUNDLE_ID_PREFIX = com.yourname
```

Then, with the phone on USB or paired over Wi-Fi, run `ios/install.sh` to build, install and open
it. On first launch, enter one Mac's serve URL; the app reads the rest of your Macs from that
Mac's `macs.json`. `chapscreen://mac?name=<label>` opens one Mac by its label.

## Using it

Top bar: the Mac menu (with All Macs, a live tile of every Mac at 480 px and 5 fps), the display or
window to stream, a phone-size toggle that resizes the streamed window to the phone's shape, the
one-finger mode (tap and scroll, drag, or trackpad), and Fill.

On the video, one finger taps to click, double-taps to double-click and holds to right-click. Two
fingers pinch to zoom and pan. The key bar has the keyboard, paste from the phone's clipboard,
⌘ ⌥ ⌃ ⇧ (tap once for the next key, twice to lock), esc, tab, app switcher, Spotlight, Mission
Control, arrows and Return.

## Test tools

Run these on a Mac running the helper (in `~/Library/Caches/chapscreen/`).

- `node probe.mjs [ws-url] [seconds] [out.h264] [target]` records the stream.
- `node input-test.mjs <target> <text>` taps a window's center and types a line. Point it only at
  a window you opened for the test.
- `node browser-test.mjs [url] [out.png] [target]` loads the page in headless Chrome at iPhone
  size and reports the decoder state, frame rate and bitrate.

## Limits

- Typing uses US key codes. Characters outside that layout go through as Unicode only, which some
  apps ignore.
- Everyone connected sees the same window; picking a window switches it for all viewers.
- Video goes over TCP. On a weak connection the helper drops frames until the next keyframe rather
  than letting delay build up.

## Uninstall

On each Mac:

```sh
scripts/mac.sh <mac> stop                       # from the build Mac
tailscale serve --https=443 off                 # on the Mac; and --https=<port> off for each account
rm -rf ~/Library/Caches/chapscreen ~/.local/state/chapscreen ~/.config/chapscreen
rm -f ~/.hammerspoon/chapscreen.lua ~/.local/bin/peek
```

Then delete the two Chapscreen lines from `~/.hammerspoon/init.lua` (and `require("hs.ipc")` if
deploy added it), reload Hammerspoon's config, and remove Hammerspoon's Screen Recording and
Accessibility permissions if nothing else needs them. For an extra account, run
`launchctl bootout gui/$(id -u)/local.chapscreen` in that account and delete
`~/Library/LaunchAgents/local.chapscreen.plist`.

## License

MIT. See [LICENSE](LICENSE).
