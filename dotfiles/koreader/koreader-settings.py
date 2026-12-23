#!/usr/bin/env python3
"""Compare, capture and install the KOReader settings kept in this folder. See README.md."""

import argparse
import base64
import json
import re
import shlex
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
READER = "settings.reader.lua"
GESTURES = "settings/gestures.lua"
STATE = "declared-settings"
SETTINGS_PATCH = "1-declared-settings.lua"
WIFI_PATCH = "2-wifi-off-after-sync.lua"
SOURCES_PATCH = "2-sync-sources.lua"
OFFLINE_PATCH = "20-offline-sync.lua"
PATCHES = {
    "kindle": [SETTINGS_PATCH, SOURCES_PATCH, WIFI_PATCH, OFFLINE_PATCH],
    "phone": [SETTINGS_PATCH, SOURCES_PATCH, OFFLINE_PATCH],
}
DEVICES = tuple(PATCHES)
UNSET = object()  # the key isn't there; null in the repo's JSON


class Error(Exception):
    pass


# --- What may go into the repo -------------------------------------------------------
# The repo is public. A setting is only ever shown, captured or installed if it is listed
# here and its value has the expected shape. Everything else is a name on your screen.


def is_bool(v):
    return isinstance(v, bool)


def number(low, high):
    return lambda v: isinstance(v, (int, float)) and not is_bool(v) and low <= v <= high


def one_of(*values):
    return lambda v: any(v == x and type(v) is type(x) for x in values)


def list_of(check, length):
    return lambda v: isinstance(v, list) and len(v) == length and all(check(x) for x in v)


def font_name(v):
    return isinstance(v, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 .+-]{0,59}", v) is not None


def gesture(v):
    """Actions with yes/no or number arguments. Text (profile, folder or book names) and
    actions named after a profile are refused."""
    if v == {} or v == []:
        return True
    if not isinstance(v, dict):
        return False
    options = v.get("settings", {})
    actions = {k: a for k, a in v.items() if k != "settings"}
    simple = lambda a: is_bool(a) or number(-10000, 10000)(a)
    named = lambda k: isinstance(k, str) and re.fullmatch(r"[a-z][a-z0-9_]*", k) and not k.startswith("profile")
    return (
        all(named(k) and simple(a) for k, a in actions.items())
        and isinstance(options, dict)
        and all(
            (k == "order" and isinstance(o, list) and all(x in actions for x in o)) or (named(k) and is_bool(o))
            for k, o in options.items()
        )
    )


FOOTER = [
    "all_at_once", "disable_progress_bar", "page_progress", "pages_left", "page_turning_inverted",
    "time", "battery", "percentage", "book_time_to_read", "chapter_time_to_read",
]  # fmt: skip
SCREENSAVERS = one_of(
    "cover", "document_cover", "random_image", "readingprogress", "bookstatus", "disable"
)
ALLOWED = {
    READER: {
        "twelve_hour_clock": is_bool,
        "hyphenation": is_bool,
        "reader_footer_mode": number(0, 50),
        **{f"footer/{name}": is_bool for name in FOOTER},
        "cre_font": font_name,
        "copt_font_size": number(5, 255),
        "copt_h_page_margins": list_of(number(0, 500), 2),
        "copt_t_page_margin": number(0, 500),
        "copt_b_page_margin": number(0, 500),
        "copt_sync_t_b_page_margins": one_of(0, 1),
        "copt_line_spacing": number(30, 400),
        "copt_font_gamma": number(0, 100),
        "copt_block_rendering_mode": one_of(0, 1, 2, 3),
        "screensaver_type": SCREENSAVERS,
        "night_mode": is_bool,
        "autowarmth_activate": one_of(0, 1, 2, 3, 4),
        "autowarmth_scheduler_times": list_of(lambda v: v is False or number(0, 24)(v), 11),
        "autowarmth_warmth": list_of(number(0, 1100), 11),
        "autowarmth_fl_off_during_day": is_bool,
    },
    GESTURES: {
        "gesture_reader/tap_top_left_corner": gesture,
        "gesture_reader/tap_left_bottom_corner": gesture,
    },
}
# Settings that only make sense on one device. The Kindle's schedule flips night_mode.
ONLY_ON = {
    "night_mode": "phone",
    "screensaver_type": "kindle",
    "autowarmth_scheduler_times": "kindle",
    "autowarmth_warmth": "kindle",
    "autowarmth_fl_off_during_day": "kindle",
}


def allowed_on(device, file, path):
    return path in ALLOWED[file] and ONLY_ON.get(path, device) == device


def valid(file, path, value):
    return value is UNSET or bool(ALLOWED[file][path](value))


# --- Lua data files (KOReader's `return { … }`), read without running them -----------

TOKEN = re.compile(
    r"""\s+ | --\[\[.*?\]\] | --[^\n]*
    | (?P<string>"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*')
    | (?P<number>-?(?:0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?))
    | (?P<name>[A-Za-z_]\w*) | (?P<mark>[{}\[\]=,;])""",
    re.X | re.S,
)
ESCAPES = {"n": "\n", "t": "\t", "r": "\r", "a": "\a", "b": "\b", "f": "\f", "v": "\v"}


def lua_string(token):
    def escape(m):
        code = m.group(1)
        return chr(int(code)) if code.isdigit() else ESCAPES.get(code, code)

    # Decimal escapes are bytes, so put them back together as bytes first.
    raw = token[1:-1].encode("utf-8", "surrogateescape").decode("latin-1")
    text = re.sub(r"\\(\d{1,3}|.)", escape, raw, flags=re.S)
    return text.encode("latin-1").decode("utf-8", "surrogateescape")


def parse_lua(text):
    tokens, pos = [], 0
    while pos < len(text):
        m = TOKEN.match(text, pos)
        if not m:
            raise ValueError("not a KOReader data file")
        if m.lastgroup:
            tokens.append((m.lastgroup, m.group()))
        pos = m.end()
    tokens.append(("end", ""))
    at = 0

    def take(expected=None):
        nonlocal at
        token = tokens[at]
        if expected and token[1] != expected:
            raise ValueError("not a KOReader data file")
        at += 1
        return token

    def value():
        kind, token = take()
        if kind == "string":
            return lua_string(token)
        if kind == "number":
            if "x" in token.lower():
                return int(token, 16)
            n = float(token)
            return int(n) if n.is_integer() else n
        if token in ("true", "false", "nil"):
            return {"true": True, "false": False, "nil": None}[token]
        if token != "{":
            raise ValueError("not a KOReader data file")
        table, position = {}, 1
        while tokens[at][1] != "}" or tokens[at][0] != "mark":
            if tokens[at] == ("mark", "["):
                take()
                key = value()
                take("]")
                take("=")
            elif tokens[at][0] == "name" and tokens[at + 1] == ("mark", "="):
                key = take()[1]
                take()
            else:
                key, position = position, position + 1
            item = value()
            if item is not None:
                table[key] = item
            if tokens[at] in (("mark", ","), ("mark", ";")):
                take()
            elif tokens[at] != ("mark", "}"):
                raise ValueError("not a KOReader data file")
        take("}")
        if table and all(type(k) is int for k in table) and sorted(table) == list(range(1, len(table) + 1)):
            return [table[i] for i in range(1, len(table) + 1)]
        return table

    take("return")
    data = value()
    if tokens[at][0] != "end":
        raise ValueError("not a KOReader data file")
    if data == []:
        data = {}
    if not isinstance(data, dict):
        raise ValueError("not a KOReader data file")
    return data


def to_lua(value, indent=0):
    if value is None:
        return "nil"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return repr(value)
    if isinstance(value, str):
        out = value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "\\r")
        return f'"{out}"'
    items = list(enumerate(value, 1)) if isinstance(value, list) else sorted(value.items(), key=lambda i: str(i[0]))
    if not items:
        return "{}"
    pad = "    " * (indent + 1)
    lines = "".join(f"{pad}[{to_lua(k)}] = {to_lua(v, indent + 1)},\n" for k, v in items)
    return "{\n" + lines + "    " * indent + "}"


def lua_file(data):
    return f"return {to_lua(data)}\n"


def same(a, b):
    if a is UNSET or b is UNSET:
        return a is b
    if a in ({}, []) and b in ({}, []):
        return True
    if is_bool(a) != is_bool(b):
        return False
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(map(same, a, b))
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(same(v, b[k]) for k, v in a.items())
    return a == b


def lookup(data, path):
    for part in path.split("/"):
        if not isinstance(data, dict) or part not in data:
            return UNSET
        data = data[part]
    return data


def entry(value):
    return {"unset": True} if value is UNSET else {"value": value}


def entry_value(e):
    return UNSET if e.get("unset") else e.get("value")


def show(value):
    return "(not set)" if value is UNSET else json.dumps(value, ensure_ascii=False)


# --- The repo's data files -----------------------------------------------------------


class Repo:
    def __init__(self, folder):
        self.folder = folder
        self.data = {}
        for name in ("shared", *DEVICES):
            path = folder / f"{name}.json"
            try:
                raw = json.loads(path.read_text())
            except (OSError, ValueError) as e:
                raise Error(f"{path}: {e}")
            self.data[name] = {
                file: {k: UNSET if v is None else v for k, v in keys.items()} for file, keys in raw.items()
            }
            self.check(name)

    def check(self, name):
        for file, keys in self.data[name].items():
            for path, value in keys.items():
                known = file in ALLOWED and path in ALLOWED[file]
                if not known or (name == "shared" and path in ONLY_ON) or (name != "shared" and not allowed_on(name, file, path)):
                    raise Error(f"{name}.json: {path} isn't allowed there (see ALLOWED and ONLY_ON in {Path(__file__).name})")
                if not valid(file, path, value):
                    raise Error(f"{name}.json: {path} has an unexpected value")

    def wanted(self, device):
        merged = {file: {} for file in ALLOWED}
        for name in ("shared", device):
            for file, keys in self.data[name].items():
                merged[file].update(keys)
        return merged

    def set(self, name, file, path, value):
        self.data[name].setdefault(file, {})[path] = value
        self.check(name)

    def save(self):
        for name, files in self.data.items():
            blocks = []
            for file, keys in files.items():
                lines = [f"    {json.dumps(k)}: {'null' if v is UNSET else json.dumps(v, ensure_ascii=False)}" for k, v in keys.items()]
                blocks.append(f"  {json.dumps(file)}: {{\n" + ",\n".join(lines) + "\n  }")
            text = "{\n" + ",\n".join(blocks) + "\n}\n"
            path = self.folder / f"{name}.json"
            if path.read_text() != text:
                path.write_text(text)
                print(f"wrote {path}")


# --- Reaching the device -------------------------------------------------------------

KINDLE_FOLDERS = "/Volumes/Kindle/koreader /run/media/*/Kindle/koreader /media/*/Kindle/koreader /mnt/us/koreader"
# adb, or a temporary one where it isn't installed.
ADB = 'if command -v adb >/dev/null; then exec adb "$@"; else exec nix-shell -p android-tools --run "adb $(printf " %q" "$@")"; fi'


class Target:
    """Runs small shell commands where KOReader's folder is: here, on another machine
    (--host, over ssh), or on the phone through adb on either."""

    def __init__(self, device, host=None, folder=None, serial=None):
        self.device, self.host, self.serial = device, host, serial
        self.adb = device == "phone" and folder is None
        self.root = folder or ("/sdcard/koreader" if self.adb else self.find_kindle())
        if self.run(f"[ -d {shlex.quote(self.root)} ]")[0] != 0:
            raise Error(f"no KOReader folder at {self.root}{f' on {host}' if host else ''}: is the {device} connected?")

    def find_kindle(self):
        _, out = self.run(f'for d in {KINDLE_FOLDERS}; do if [ -d "$d" ]; then echo "$d"; break; fi; done')
        if not out.strip():
            raise Error("no Kindle found: connect it as a USB drive, or give its koreader folder with --path")
        return out.decode().strip()

    def run(self, script, data=None):
        command = ["sh", "-c", script]
        if self.adb:
            serial = ["-s", self.serial] if self.serial else []
            command = ["bash", "-c", ADB, "adb", *serial, "shell", script]
        if self.host:
            command = ["ssh", self.host, shlex.join(command)]
        try:
            done = subprocess.run(command, input=data if data is not None else b"", stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        except OSError as e:
            raise Error(str(e))
        errors = done.stderr.decode(errors="replace").strip()
        if done.returncode == 255 or (self.adb and re.search(r"^(adb: |error: )", errors, re.M)):
            raise Error(errors or "connection failed")
        return done.returncode, done.stdout

    def read(self, name):
        """The file's text, or None if there is none. base64, so nothing alters it on the way."""
        path = shlex.quote(f"{self.root}/{name}")
        code, out = self.run(f"if [ -f {path} ]; then base64 < {path}; else exit 44; fi")
        if code == 44:
            return None
        if code != 0:
            raise Error(f"can't read {name}")
        return base64.b64decode(out).decode("utf-8", "surrogateescape")

    def write(self, name, text):
        path = f"{self.root}/{name}"
        tmp, final, folder = (shlex.quote(p) for p in (f"{path}.tmp", path, path.rsplit("/", 1)[0]))
        data = text.encode("utf-8", "surrogateescape")
        code, _ = self.run(f"mkdir -p {folder} && cat > {tmp} && mv -f {tmp} {final}", data)
        if code != 0 or self.read(name) != text:
            raise Error(f"can't write {name}")

    def remove(self, name):
        code, _ = self.run(f"rm -f {shlex.quote(f'{self.root}/{name}')} && sync")
        if code != 0:
            raise Error(f"can't remove {name}")

    def table(self, name):
        text = self.read(name)
        if text is None:
            return None
        try:
            return parse_lua(text)
        except ValueError as e:
            raise Error(f"{name} on the {self.device}: {e}")


# --- Comparing -----------------------------------------------------------------------


class State:
    """What's on the device, against the repo."""

    def __init__(self, target, repo):
        self.target, self.repo = target, repo
        self.device = target.device
        self.wanted = repo.wanted(self.device)
        self.live = {file: target.table(file) for file in ALLOWED}
        self.declared = target.table(f"{STATE}/declared.lua")
        self.applied = target.table(f"{STATE}/applied.lua") or {}
        self.pending = target.table(f"{STATE}/pending.lua") or {}
        self.changes = []  # made on the device: (file, path, value, note)
        self.waiting = []  # the repo's, not on the device yet: (file, path, value on the device)
        self.hidden = []  # names of allowed settings whose value doesn't look right
        for file in ALLOWED:
            for path in ALLOWED[file]:
                if allowed_on(self.device, file, path):
                    self.compare(file, path)

    def compare(self, file, path):
        live = lookup(self.live[file], path)
        want = self.wanted[file].get(path)
        last = self.applied.get(file, {}).get(path)
        saved = self.pending.get(file, {}).get(path)
        if want is None:  # nothing in the repo for this device
            if live is not UNSET:
                self.change(file, path, live, "not in the repo yet")
            return
        if not same(live, want):
            if last is None and live is not UNSET:
                self.change(file, path, live, "from before the repo's settings were installed")
                return
            if last is not None and not same(live, entry_value(last)):
                self.change(file, path, live, "changed on the device")
                return
            self.waiting.append((file, path, live))
        if saved is not None and not same(entry_value(saved), want):
            self.change(file, path, entry_value(saved), "changed on the device, then set back at a KOReader start")

    def change(self, file, path, value, note):
        if valid(file, path, value):
            self.changes.append((file, path, value, note))
        else:
            self.hidden.append(path)

    def names(self):
        """Every other setting's name: top level, the footer's and the gestures'."""
        reader, gestures = self.live[READER] or {}, self.live[GESTURES] or {}
        names = {str(k) for k in reader if k != "footer"}
        footer = reader.get("footer")
        names |= {f"footer/{k}" for k in footer} if isinstance(footer, dict) else set()
        for group, value in gestures.items():
            names |= {f"{group}/{k}" for k in value} if isinstance(value, dict) else {str(group)}
        return names - {p for keys in ALLOWED.values() for p in keys}

    def new_names(self):
        seen = self.target.read(f"{STATE}/seen.txt")
        names = self.names()
        return (names, None) if seen is None else (names, sorted(names - set(seen.splitlines())))

    def remember_names(self, names):
        seen = self.target.read(f"{STATE}/seen.txt")
        text = "".join(f"{n}\n" for n in sorted(names | set((seen or "").splitlines())) if "\n" not in n)
        if text != seen:
            self.target.write(f"{STATE}/seen.txt", text)

    def installed(self):
        """What an install would still change: files of ours that are missing or old."""
        old = [p for p in PATCHES[self.device] if self.target.read(f"patches/{p}") != patch_text(p)]
        return old + ([] if self.declared == self.declaration() else [f"{STATE}/declared.lua"])

    def declaration(self):
        return {f: {p: entry(v) for p, v in keys.items()} for f, keys in self.wanted.items() if keys}


def patch_text(name):
    return (HERE / "patches" / name).read_text()


def print_names(state, names, new, everything):
    if state.hidden:
        print(f"\nUnexpected value, not shown and not captured: {', '.join(sorted(set(state.hidden)))}")
    if everything:
        print("\nOther settings on the device (names only):\n  " + "\n  ".join(sorted(names)))
    elif new is None:
        print(f"\n{len(names)} other settings on the device aren't tracked (--names lists them).")
    elif new:
        print("\nNew settings on the device that aren't tracked (names only):\n  " + "\n  ".join(new))


def print_changes(state):
    width = max(len(path) for _, path, _, _ in state.changes)
    print(f"Different on the {state.device}:")
    for i, (file, path, value, note) in enumerate(state.changes, 1):
        want = state.wanted[file].get(path)
        print(f"  {i}. {path:<{width}}  {show(value)}  (repo: {'-' if want is None else show(want)}; {note})")


# --- Commands ------------------------------------------------------------------------


def diff(state, args):
    if state.changes:
        print_changes(state)
        print("\n`koreader-settings capture` puts the ones you choose into the repo.")
    for file, path, live in state.waiting:
        print(f"{path}: {show(live)} on the {state.device}, {show(state.wanted[file][path])} at the next KOReader start")
    old = state.installed()
    if old:
        print(f"Not installed or out of date: {', '.join(old)}. Run `koreader-settings install`.")
    if not (state.changes or state.waiting or old):
        print(f"The {state.device} matches the repo.")
    print_names(state, *state.new_names(), args.names)


def choose(state, args):
    """Returns {index: "shared" or the device} to keep, and the set of indexes to forget."""
    count = len(state.changes)

    def home(i):
        file, path, *_ = state.changes[i]
        in_shared = path in state.repo.data["shared"].get(file, {})
        in_device = path in state.repo.data[state.device].get(file, {})
        return "shared" if in_shared and not in_device else state.device

    def by_name(name):
        for i, (_, path, _, _) in enumerate(state.changes):
            if path == name:
                return i
        raise Error(f"{name} isn't among the differences")

    if args.keep or args.forget:
        keep = {}
        for item in args.keep:
            name, _, only = item.partition("@")
            if only not in ("", state.device):
                raise Error(f"{item}: only @{state.device} works here")
            keep[by_name(name)] = only or home(by_name(name))
        return keep, {by_name(n) for n in args.forget} - keep.keys()

    if not sys.stdin.isatty():
        raise Error("not a terminal: choose with --keep NAME and --forget NAME")
    print(f"\nKeep which? Numbers (1 3), or all; add d for the {state.device} only (1 3d). Enter keeps none.")
    while True:
        words = input("> ").replace(",", " ").split()
        if words == ["all"]:
            words = [str(i + 1) for i in range(count)]
        picks = [re.fullmatch(r"(\d+)(d?)", w) for w in words]
        if all(p and 1 <= int(p[1]) <= count for p in picks):
            break
        print("Numbers from the list, please.")
    keep = {int(p[1]) - 1: state.device if p[2] else home(int(p[1]) - 1) for p in picks}
    rest = set(range(count)) - keep.keys()
    pending = {i for i in rest if state.changes[i][1] in state.pending.get(state.changes[i][0], {})}
    if pending and input("Forget the saved changes you left out? [y/N] ").strip().lower() == "y":
        return keep, pending
    return keep, set()


def capture(state, args):
    names, new = state.new_names()
    if args.keep and not state.changes:
        raise Error("nothing to keep: no differences")
    if not state.changes:
        print(f"Nothing changed on the {state.device}.")
    else:
        print_changes(state)
        keep, forget = choose(state, args)
        for i, home in keep.items():
            file, path, value, _ = state.changes[i]
            state.repo.set(home, file, path, value)
            print(f"{path} = {show(value)} in {home}.json")
        state.repo.save()
        for i in keep.keys() | forget:
            file, path, *_ = state.changes[i]
            state.pending.get(file, {}).pop(path, None)
        if state.target.read(f"{STATE}/pending.lua") is not None:
            left = {f: keys for f, keys in state.pending.items() if keys}
            if left:
                state.target.write(f"{STATE}/pending.lua", lua_file(left))
            else:
                state.target.remove(f"{STATE}/pending.lua")
        if keep:
            print("\nLook at it with git diff and commit it, then run `koreader-settings install`:")
            print("until then the device keeps going back to what was installed last.")
    print_names(state, names, new, args.names)
    state.remember_names(names)


def install(state, args):
    target = state.target
    if target.read("patches/.patches_disabled") is not None:
        print("Patches are switched off on the device: turn them on in KOReader (Tools > More tools > Patch management).")
    if target.adb:
        _, packages = target.run("pm list packages org.koreader.launcher")
        if packages.split() == [b"package:org.koreader.launcher.fdroid"]:
            print("This looks like the F-Droid build of KOReader, which ignores patches: use the APK from GitHub.")
    # The data first: the patch does nothing without it.
    target.write(f"{STATE}/declared.lua", lua_file(state.declaration()))
    for name in sorted({p for patches in PATCHES.values() for p in patches}):
        if name in PATCHES[state.device]:
            target.write(f"patches/{name}", patch_text(name))
        elif target.read(f"patches/{name}") is not None:
            target.remove(f"patches/{name}")
    target.run("sync")
    if target.read(f"{STATE}/seen.txt") is None:
        state.remember_names(state.names())
    print(f"Installed on the {state.device}. Restart KOReader to apply it{' (eject the Kindle first)' if state.device == 'kindle' else ''}.")
    changed = [path for file, path, *_ in state.changes if path in state.wanted[file]]
    if changed:
        print("Changed on the device. KOReader saves these for `koreader-settings capture` before it sets them back:")
        print("  " + ", ".join(changed))


def main():
    parser = argparse.ArgumentParser(prog="koreader-settings", description="KOReader settings kept in the nixos-config repo.")
    commands = parser.add_subparsers(dest="command", required=True)
    for name, run, text in (
        ("diff", diff, "show what differs between the device and the repo"),
        ("capture", capture, "choose changes made in KOReader's menus and write them into the repo"),
        ("install", install, "copy the patches and settings to the device"),
    ):
        sub = commands.add_parser(name, help=text, description=text)
        sub.set_defaults(run=run)
        sub.add_argument("device", choices=DEVICES)
        sub.add_argument("--host", help="the machine the device is connected to, over ssh (default: this one)")
        sub.add_argument("--path", help="KOReader's folder, if it isn't found by itself")
        sub.add_argument("--serial", help="adb serial, with more than one phone connected")
        if name != "install":
            sub.add_argument("--names", action="store_true", help="list the names of all other settings on the device")
        if name == "capture":
            sub.add_argument("--keep", action="append", default=[], metavar="NAME", help="keep this one without asking; NAME@DEVICE for that device only")
            sub.add_argument("--forget", action="append", default=[], metavar="NAME", help="drop this saved change without asking")
    args = parser.parse_args()
    try:
        repo = Repo(HERE / "settings")
        args.run(State(Target(args.device, args.host, args.path, args.serial), repo), args)
    except Error as e:
        sys.exit(f"koreader-settings: {e}")
    except (KeyboardInterrupt, EOFError):
        sys.exit("\nkoreader-settings: stopped, nothing written")


if __name__ == "__main__":
    main()
