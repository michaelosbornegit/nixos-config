"""Runs the command and the patches against a real KOReader, with made-up settings.

    KOREADER=$(nix build --no-link --print-out-paths nixpkgs#koreader)/lib/koreader \
      python3 -m unittest discover -s dotfiles/koreader/tests
"""

import importlib.util
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KOREADER = os.environ.get("KOREADER")
spec = importlib.util.spec_from_file_location("ks", ROOT / "koreader-settings.py")
ks = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ks)

SETTINGS = {
    "footer": {"all_at_once": False, "time": True, "order": ["time", "battery"], "text_font_size": 14},
    "hyphenation": True,
    "copt_font_size": 30,
    "inverse_reading_order": True,
    "night_mode": False,
    "example_private": "do-not-show",
}
GESTURES = {
    "gesture_reader": {"tap_top_left_corner": {"toggle_bookmark": True}, "tap_top_right_corner": {"other": True}},
    "gesture_fm": {},
}


@unittest.skipUnless(KOREADER, "KOREADER isn't set")
class DeviceTest(unittest.TestCase):
    device = "kindle"

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.repo = self.tmp / "repo"
        shutil.copytree(ROOT, self.repo, ignore=shutil.ignore_patterns("tests", "__pycache__"))
        self.home = self.tmp / "koreader"
        (self.home / "settings").mkdir(parents=True)
        self.put(ks.READER, SETTINGS)
        self.put(ks.GESTURES, GESTURES)

    def put(self, name, data):
        (self.home / name).write_text(ks.lua_file(data))

    def get(self, name):
        return ks.parse_lua((self.home / name).read_text())

    def state(self, name):
        path = self.home / "declared-settings" / f"{name}.lua"
        return ks.parse_lua(path.read_text()) if path.exists() else None

    def data(self, name):
        return json.loads((self.repo / "settings" / f"{name}.json").read_text())

    def edit(self, **values):
        settings = self.get(ks.READER)
        for key, value in values.items():
            if value is None:
                settings.pop(key, None)
            else:
                settings[key] = value
        self.put(ks.READER, settings)

    def command(self, *args, ok=True):
        done = subprocess.run(
            ["python3", self.repo / "koreader-settings.py", args[0], self.device, "--path", self.home, *args[1:]],
            capture_output=True, text=True, stdin=subprocess.DEVNULL,
        )  # fmt: skip
        self.assertEqual(done.returncode == 0, ok, done.stdout + done.stderr)
        self.assertNotIn("do-not-show", done.stdout + done.stderr)
        return done.stdout + done.stderr

    def start(self):
        """What reader.lua does first: set up the paths, then apply the early patches."""
        code = 'require("setupkoenv"); local u = require("userpatch"); u.applyPatches(u.early); os.exit(0)'
        done = subprocess.run(
            ["./luajit", "-e", code], cwd=KOREADER, capture_output=True, text=True,
            env={**os.environ, "KO_HOME": str(self.home)},
        )  # fmt: skip
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("Patching failed", done.stdout + done.stderr)
        return done.stdout + done.stderr


class Patch(DeviceTest):
    def test_applies_and_keeps_the_rest(self):
        self.command("install")
        self.start()
        got = self.get(ks.READER)
        self.assertEqual(got["footer"]["all_at_once"], True)
        self.assertEqual(got["footer"]["order"], ["time", "battery"])
        self.assertEqual(got["footer"]["text_font_size"], 14)
        self.assertEqual(got["copt_h_page_margins"], [20, 20])
        self.assertEqual(got["autowarmth_scheduler_times"][4], 8.5)
        self.assertEqual(got["example_private"], "do-not-show")
        self.assertEqual(got["inverse_reading_order"], True)
        self.assertEqual(got["night_mode"], False)
        gestures = self.get(ks.GESTURES)["gesture_reader"]
        self.assertEqual(gestures["tap_top_left_corner"], {"toggle_inverse_reading_order": True})
        self.assertEqual(gestures["tap_top_right_corner"], {"other": True})
        saved = self.state("pending")[ks.READER]
        self.assertEqual(saved["copt_font_size"], {"value": 30})
        self.command("capture", *[f"--forget={p}" for f in self.state("pending").values() for p in f])
        self.assertIn("The kindle matches the repo", self.command("diff"))

    def test_second_start_writes_nothing(self):
        self.command("install")
        self.start()
        files = [p for p in self.home.rglob("*") if p.is_file()]
        before = {p: p.stat().st_mtime_ns for p in files}
        self.start()
        self.assertEqual(before, {p: p.stat().st_mtime_ns for p in self.home.rglob("*") if p.is_file()})

    def test_broken_or_missing_files_are_left_alone(self):
        self.command("install")
        (self.home / ks.READER).write_text("return { [\"footer\"] = {")
        (self.home / ks.GESTURES).unlink()
        self.start()
        self.assertEqual((self.home / ks.READER).read_text(), "return { [\"footer\"] = {")
        self.assertFalse((self.home / ks.GESTURES).exists())

    def test_missing_table_is_not_created(self):
        self.edit(footer=None)
        self.command("install")
        self.start()
        self.assertNotIn("footer", self.get(ks.READER))
        self.assertEqual(self.get(ks.READER)["copt_font_size"], 22)

    def test_nothing_is_overwritten_when_changes_cant_be_saved(self):
        self.command("install")
        (self.home / "declared-settings" / "pending.lua.declared-tmp").mkdir()
        before = (self.home / ks.READER).read_text()
        self.start()
        self.assertEqual((self.home / ks.READER).read_text(), before)

    def test_data_files_cant_run_code(self):
        self.command("install")
        marker = self.tmp / "ran"
        text = f'os.execute("touch {marker}") return {{}}'
        (self.home / ks.READER).write_text(text)
        self.start()
        self.assertFalse(marker.exists())
        self.assertEqual((self.home / ks.READER).read_text(), text)


class Capture(DeviceTest):
    def installed(self):
        self.command("install")
        self.start()
        self.command("capture", *[f"--forget={p}" for f in self.state("pending").values() for p in f])
        self.assertIsNone(self.state("pending"))

    def test_change_survives_restarts_until_captured(self):
        self.installed()
        self.edit(copt_font_size=26)
        self.start()
        self.start()
        self.assertEqual(self.get(ks.READER)["copt_font_size"], 22)
        self.assertIn("copt_font_size", self.command("diff"))
        self.command("capture", "--keep=copt_font_size")
        self.assertEqual(self.data("kindle")[ks.READER]["copt_font_size"], 26)
        self.assertIsNone(self.state("pending"))
        self.command("install")
        self.start()
        self.assertEqual(self.get(ks.READER)["copt_font_size"], 26)
        self.assertIsNone(self.state("pending"))

    def test_change_captured_before_a_restart(self):
        self.installed()
        self.edit(copt_font_size=27)
        self.command("capture", "--keep=copt_font_size")
        self.command("install")
        self.start()
        self.assertEqual(self.get(ks.READER)["copt_font_size"], 27)
        self.assertIsNone(self.state("pending"))

    def test_key_removed_in_the_menu(self):
        # KOReader's "on by default" switches delete the key instead of storing true.
        self.installed()
        self.edit(hyphenation=None)
        self.start()
        self.assertEqual(self.get(ks.READER)["hyphenation"], False)
        self.command("capture", "--keep=hyphenation")
        self.assertIsNone(self.data("shared")[ks.READER]["hyphenation"])
        self.command("install")
        self.start()
        self.assertNotIn("hyphenation", self.get(ks.READER))

    def test_repo_change_is_not_a_device_change(self):
        self.installed()
        path = self.repo / "settings" / "kindle.json"
        path.write_text(path.read_text().replace('"copt_font_size": 22', '"copt_font_size": 24'))
        self.assertIn("at the next KOReader start", self.command("diff"))
        self.assertIn("Nothing changed", self.command("capture"))
        self.command("install")
        self.start()
        self.assertEqual(self.get(ks.READER)["copt_font_size"], 24)
        self.assertIsNone(self.state("pending"))

    def test_one_device_only(self):
        self.installed()
        self.edit(copt_line_spacing=120)
        self.command("capture", "--keep=copt_line_spacing@kindle")
        self.assertEqual(self.data("shared")[ks.READER]["copt_line_spacing"], 105)
        self.assertEqual(self.data("kindle")[ks.READER]["copt_line_spacing"], 120)

    def test_new_names_once_and_never_values(self):
        self.installed()
        self.edit(another_private="do-not-show")
        self.assertIn("another_private", self.command("capture"))
        self.assertNotIn("another_private", self.command("capture"))
        self.assertIn("example_private", self.command("diff", "--names"))

    def test_gesture_that_could_name_something_private_is_hidden(self):
        self.installed()
        gestures = self.get(ks.GESTURES)
        for action in ({"profile_exec_do-not-show": True}, {"open_file": "do-not-show"}):
            gestures["gesture_reader"]["tap_top_left_corner"] = action
            self.put(ks.GESTURES, gestures)
            self.assertIn("not captured: gesture_reader/tap_top_left_corner", self.command("diff"))
            self.command("capture", "--keep=gesture_reader/tap_top_left_corner", ok=False)


class Phone(DeviceTest):
    device = "phone"

    def test_phone(self):
        self.command("install")
        self.assertFalse((self.home / "patches" / ks.WIFI_PATCH).exists())
        self.assertTrue((self.home / "patches" / ks.SOURCES_PATCH).exists())
        self.assertTrue((self.home / "patches" / ks.OFFLINE_PATCH).exists())
        self.start()
        got = self.get(ks.READER)
        self.assertEqual(got["night_mode"], True)
        self.assertEqual(got["autowarmth_activate"], 0)
        self.assertEqual(got["copt_font_size"], 30)
        self.assertNotIn("screensaver_type", got)
        self.assertIn("copt_font_size", self.command("diff"))
        self.command("capture", "--keep=copt_font_size")
        self.assertEqual(self.data("phone")[ks.READER]["copt_font_size"], 30)


class Repo(unittest.TestCase):
    def test_night_mode_is_refused_for_the_kindle(self):
        repo = ks.Repo(ROOT / "settings")
        with self.assertRaises(ks.Error):
            repo.set("kindle", ks.READER, "night_mode", True)
        with self.assertRaises(ks.Error):
            repo.set("shared", ks.READER, "night_mode", True)
        with self.assertRaises(ks.Error):
            repo.set("phone", ks.READER, "inverse_reading_order", True)

    def test_saving_keeps_the_files_as_they_are(self):
        with tempfile.TemporaryDirectory() as tmp:
            shutil.copytree(ROOT / "settings", tmp, dirs_exist_ok=True)
            ks.Repo(Path(tmp)).save()
            for path in (ROOT / "settings").iterdir():
                self.assertEqual(path.read_text(), (Path(tmp) / path.name).read_text())


if __name__ == "__main__":
    unittest.main()
