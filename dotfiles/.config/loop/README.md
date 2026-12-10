# Loop

`loop.plist` holds Loop's trigger key, window shortcuts, and app preferences.
Home Manager imports it on a Mac where Loop has no shortcuts yet. Once Loop
has shortcuts, settings are managed in the app. See
`hosts/darwin-common/home.nix`.

After changing settings in Loop, run this from the repository root to update
the tracked preferences:

```bash
nix-shell -p python3 --run 'python3 -' <<'PY'
import plistlib
import subprocess
from pathlib import Path

keys = (
    "accentColorMode",
    "animateStashedWindows",
    "animateWindowResizes",
    "customAccentColor",
    "cycleModeRestartEnabled",
    "keybinds",
    "launchAtLogin",
    "moveCursorWithWindow",
    "patchesApplied",
    "previewVisibility",
    "trigger",
    "useGradient",
    "useScreenWithCursor",
    "useSystemWindowManagerWhenAvailable",
)
settings = plistlib.loads(subprocess.check_output([
    "/usr/bin/defaults", "export", "com.MrKai77.Loop", "-",
]))
tracked = {key: settings[key] for key in keys if key in settings}
Path("dotfiles/.config/loop/loop.plist").write_bytes(plistlib.dumps(tracked))
PY
```
