# KOReader settings

The KOReader settings I want on the Kindle and the phone. A small patch on each device
applies them at every KOReader start, so the repo wins. Everything not listed here stays as
it is on the device, including the look of books that were opened before.

- `settings/shared.json`: both devices. `kindle.json` and `phone.json` add to it or
  override it. A `/` goes one table down (`footer/time`), and `null` removes the key,
  which puts KOReader's own default back
- `patches/1-declared-settings.lua`: applies them
- `patches/2-sync-sources.lua`: both devices, see below
- `patches/2-wifi-off-after-sync.lua`: Kindle only, see below
- `patches/20-offline-sync.lua`: both devices, see below

This repo is public. Only the settings listed in `ALLOWED` in `koreader-settings.py` can go
in, and only with the kind of value expected there. For anything else the command prints
the name at most.

## Use

Connect the Kindle as a USB drive, or the phone with USB debugging on.

```sh
koreader-settings diff kindle      # what differs, both ways
koreader-settings capture kindle   # choose what to keep; writes it to settings/*.json
koreader-settings install kindle   # copy the patches and settings, then restart KOReader
```

The same for `phone`. If the device is connected to another machine, add `--host NAME`: it
works over ssh and needs nothing installed there. `--path` gives KOReader's folder if it
isn't found, `--names` lists the names of all other settings.

To change a setting for good: change it in KOReader, `capture`, commit, `install`.

- **Restarting KOReader before a capture loses nothing.** The patch remembers what it last
  applied, so it can tell a change made in the menus from a change in the repo. It saves
  menu changes to `koreader/declared-settings/pending.lua` before it sets them back, and
  `capture` offers those too. Only the latest value of each setting is kept.
- KOReader writes its settings when it sleeps, exits or, on the phone, goes to the
  background. Do one of those before a `capture`.
- On a new KOReader, start it once and open a book before the settings can all apply: the
  patch only changes files and tables that exist.
- Patches need KOReader's own APK from GitHub on the phone. The F-Droid build ignores them.

## Choices

- `inverse_reading_order` is never set: it changes by hand all the time.
- `night_mode` is phone only. On the Kindle the schedule switches it: on from 20:00 to 8:00
  (a warmth over 100 means night mode), frontlight off from 8:30 to 17:00. The place for
  the sun times is set on the device.
- `screensaver_type` is Kindle only: on Android, KOReader has no sleep screen.
- Size, margins and gamma aren't in `phone.json` yet, so `capture phone` offers them.

## Where the new place came from

When progress sync asks whether to move, the popup also says which app and device the place
came from and when, whether it moves you back, and where the other apps and devices are.
A pull by hand still moves without asking, and its message shows the same.

![The popups on the Kindle](screenshots/sync-kindle.png)

- The sync server (the plugin's custom server) must answer `/reading-sources`; the patch
  says how. It is asked only when a popup is due, in the background, for 4 seconds at most.
  Without an answer the normal popup comes, with a line that says so.
- "Unknown" means the server can't tell, or its place is more than 3 points from the one on offer.
- Cancel, OK and the plugin's settings for syncing forward and backward are untouched.

## Offline mode, and places reached offline

For a flight, turn on **Offline mode**: settings menu (the gear), just above Network, or put
"Toggle Offline mode" on a gesture. It stays on over a restart, and shows as "Offline" in the
status bar of a book and above the file list. While it is on, KOReader doesn't turn on Wi-Fi
or open Android's Wi-Fi settings by itself, and keeps the places you reach. Turning it off
sends them, then looks for a newer place. Wi-Fi you turn on yourself meanwhile still syncs;
a pull by hand without a connection says why it doesn't.

With or without Offline mode:

- A place is let go only once the sync server has confirmed it. A Wi-Fi sign-in page, a
  server that is down or no network at all lose nothing: it goes with the next sync.
- Sleeping without a network keeps the place too, not just closing the book.
- What was read here goes first, so the popup doesn't offer the older place on the server. A
  book that was only opened sends nothing.
- If both devices moved, this one's place is sent only if it is both further and later.
  Otherwise it is held, and the popup asks here: OK moves to the other device's place,
  Cancel keeps yours and sends it. Nothing is overwritten until you answer.
- BookBridge gives its own place (from listening, say) a new time at every request. For such
  a place `/reading-sources` says when it really changed. Without its answer you are asked
  about each new place once.
- A place the server refuses doesn't hold up the others. It is tried again at each sync, for
  four weeks.
- The phone never opens the Wi-Fi settings for an automatic sync. Android doesn't tell
  KOReader about a new network, so places go when you open a book or return to KOReader.
- The requests run in the background, so a bad network doesn't freeze the page. Leaving
  KOReader or turning Wi-Fi off in its menu waits up to 4 seconds to send the last place.

"Offline" in the status bar needs the bar to show all its items at once, as set in
`shared.json`.

## Wi-Fi off after sync (Kindle)

KOReader turns Wi-Fi on to sync reading progress and leaves it on. The patch turns it off
about 90 seconds after an automatic sync, if KOReader turned it on by itself and nothing is
using it. Wi-Fi that was already on stays on, so turn it off once by hand to start with.
The 90 seconds count from the wake if the Kindle slept, which gives other programs time to
use the connection. Sleeping with a book open syncs right away. So does closing a book, for
which KOReader turns Wi-Fi on if needed, except in Offline mode.

## Tests

```sh
export KOREADER=$(nix build --no-link --print-out-paths nixpkgs#koreader)/lib/koreader
nix-shell -p python3 --run 'python3 -m unittest discover -s dotfiles/koreader/tests'
```

`test_sync_sources.py` and `test_offline_sync.py` run KOReader without a window.
`SCREENSHOTS=<folder>` keeps a picture of every popup of the first; `SCENARIO=<name,name>`
picks scenarios of the second. With `ACCESS_PATCH=<file>`, a user patch that adds Cloudflare Access's
headers to KOReader's requests, it also runs the scenarios that go over https and through a
made-up Access (add `openssl` to the `-p` above); without it they are skipped.
