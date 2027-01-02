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

## When another device moved the place

Progress sync moves first, then shows a sheet: which app and device moved the place and when,
how many pages forward or back, and the old and the new place on a bar of the whole book.
**Keep** stays there, **Go back** returns to the exact place from before. A pull by hand
shows the same sheet.

![The sheet on the Kindle](screenshots/sync-kindle.png)

- A tap beside the sheet is Keep. If the place from before still has to be sent (see below),
  only the two buttons answer.
- A sheet that goes away without an answer, because KOReader ends or the book is closed, isn't
  an answer: the book is back at the place from before when it opens again, and the move is
  offered again. Sleep leaves the sheet open. Pages turned before the sheet comes don't
  answer either, and Go back skips them.
- After Go back it doesn't move to that same place again, until the other device gets there
  anew or you pull by hand. If nothing was read here, Go back sends nothing.
- "Also" names the latest other device that is at yet another place, if there is one.
- The plugin's settings for syncing to a newer or older state still decide. "Prompt" is the
  above. "Silently" moves and shows only the plugin's short message. "Never" never moves.
- The sync server (the plugin's custom server) must answer `/reading-sources`; the patch
  says how. It is asked in the background, for 4 seconds at most, and the sheet waits for
  that. Without an answer the sheet says "Your place moved", and that it couldn't load which
  device did it.
- The server can't always tell, or its place is more than 3 points from the one moved to. Then
  the sheet says so too.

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
- What was read here goes first, so the book isn't moved to the older place on the server. A
  book that was only opened sends nothing.
- If both devices moved, this one's place is sent only if it is both further and later.
  Otherwise it is held, and the sheet comes here, also if the plugin is set to move silently:
  Keep takes the other device's place, Go back returns to yours and sends it. Nothing is
  sent, dropped or overwritten until you answer. If the plugin is set to never move to such
  a place, the sheet asks before moving: "Stay" or "Go to".
- BookBridge gives its own place (from listening, say) a new time at every request. For such
  a place `/reading-sources` says when it really changed. Without its answer each
  new place is offered once.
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
`SCREENSHOTS=<folder>` keeps a picture of every sheet of the first; `SCENARIO=<name,name>`
picks scenarios of the second. With `ACCESS_PATCH=<file>`, a user patch that adds Cloudflare Access's
headers to KOReader's requests, it also runs the scenarios that go over https and through a
made-up Access (add `openssl` to the `-p` above); without it they are skipped.
