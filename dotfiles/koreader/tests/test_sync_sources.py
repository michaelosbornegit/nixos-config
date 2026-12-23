"""Runs patches/2-sync-sources.lua in a real KOReader, without a window, against a made-up
server. SCREENSHOTS=<folder> keeps a picture of every popup."""

import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KOREADER = os.environ.get("KOREADER")
SIZES = {"kindle": (1072, 1448, 300), "phone": (1080, 2400, 420)}
WAIT = 4  # TIMEOUT in the patch
UNAVAILABLE = "Details of where it came from aren't available."


def at(days, hour, minute):
    day = datetime.now().replace(hour=hour, minute=minute, second=0, microsecond=0)
    return int((day - timedelta(days=days)).timestamp())


def source(id, app, device, when, percent, device_id=None):
    kind = "listen" if app == "Voice" else "read"
    return {"id": id, "app": app, "device": device, "deviceId": device_id, "kind": kind, "at": when,
            "sentAt": when, "percent": percent, "position": None}  # fmt: skip


def details(current, percent, *sources):
    return {"current": {"percent": percent, "source": current, "changedAt": at(0, 0, 1)}, "sources": list(sources)}


DEVICE_IDS = {"kindle": "made-up-kindle", "phone": "made-up-phone"}


def cases(size):
    """The new place comes from another app, this device was read last night."""
    kindle = ("KOReader", "Kindle", DEVICE_IDS["kindle"])
    phone = ("KOReader", "Phone", DEVICE_IDS["phone"])
    voice = ("Voice", "Phone", None)
    new, here, old = (voice, kindle, phone) if size == "kindle" else (kindle, phone, voice)
    NEW = source("new", *new[:2], at(0, 6, 30), 31.4, new[2])
    HERE = source("here", *here[:2], at(1, 20, 39), 29.1, here[2])
    OLD = source("old", *old[:2], at(1, 9, 20), 24.2, old[2])
    return [
        {"name": "forward", "here": 29, "new": 31, "press": "OK", "details": details("new", 31.4, OLD, NEW, HERE)},
        {"name": "backward", "here": 29, "new": 24, "details": details("old", 24.2, NEW, HERE, OLD)},
        {"name": "backward-older", "here": 29, "new": 24, "newer": True, "press": "OK", "details": details("here", 24.2, HERE)},
        {"name": "unknown", "here": 29, "new": 31, "details": details(None, 31.4, NEW, HERE, OLD)},
        {"name": "no-times", "here": 29, "new": 31, "details": details("new", 31.4, {**OLD, "at": None}, HERE, {**NEW, "at": None, "sentAt": None})},
        {"name": "moved-on", "here": 29, "new": 31, "details": details("here", 40, HERE)},
        {"name": "timeout", "here": 29, "new": 31, "press": "OK", "turn": True, "reply": "hang"},
        {"name": "slow", "here": 29, "new": 31, "slow": [1.7, 3], "details": details("new", 31.4, NEW, HERE, OLD)},
        {"name": "again", "here": 29, "new": 31, "again": True, "details": details("new", 31.4, NEW, HERE, OLD)},
        {"name": "arrived", "here": 29, "new": 31, "arrive": True, "details": details("new", 31.4, NEW)},
        {"name": "missing", "here": 29, "new": 24, "reply": "404"},
        {"name": "garbage", "here": 29, "new": 31, "reply": "garbage"},
        {"name": "wrong-shape", "here": 29, "new": 31, "details": {"current": None, "sources": [1]}},
        {"name": "by-hand", "here": 29, "new": 31, "by_hand": True, "details": details("new", 31.4, NEW, HERE, OLD)},
        {"name": "by-hand-missing", "here": 29, "new": 24, "by_hand": True, "reply": "404"},
        {"name": "same", "here": 29, "new": 29, "by_hand": True},
        {"name": "book-closed", "here": 29, "new": 31, "close": True, "reply": "hang"},
    ]


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        answer = json.loads((self.server.home / "answer.json").read_text())
        if self.path.startswith("/syncs/progress/"):
            time.sleep(answer.get("slow", [0])[0])
            return self.reply(200, answer["progress"])
        self.server.asked.append((answer["name"], self.path, self.headers["x-auth-user"], self.headers["x-auth-key"]))
        reply = answer.get("reply")
        time.sleep(answer.get("slow", [0, 0])[1])
        if reply == "hang":
            time.sleep(WAIT + 2)
        elif reply == "404":
            self.reply(404, {"error": "unknown book"})
        elif reply == "garbage":
            self.reply(200, None, b"<html>not JSON")
        else:
            self.reply(200, answer["details"])

    def do_PUT(self):
        self.rfile.read(int(self.headers["content-length"] or 0))
        self.reply(200, {})

    def reply(self, code, data, raw=None):
        body = raw or json.dumps(data).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def play(size):
    width, height, dpi = SIZES[size]
    with tempfile.TemporaryDirectory() as tmp:
        home = Path(tmp)
        for folder in ("patches", "settings"):
            (home / folder).mkdir()
        shutil.copy(ROOT / "patches/2-sync-sources.lua", home / "patches")
        shutil.copy(ROOT / "tests/sync_sources_driver.lua", home / "patches/2-zz-driver.lua")
        (home / "cases.json").write_text(json.dumps(cases(size)))
        (home / "book.txt").write_text("\n\n".join(f"Paragraph {i}. " + "Made-up words for a test. " * 12 for i in range(900)))
        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        server.daemon_threads, server.block_on_close = True, False
        server.home, server.asked = home, []
        threading.Thread(target=server.serve_forever, daemon=True).start()
        (home / "settings.reader.lua").write_text(
            f'return {{ ["device_id"] = "{DEVICE_IDS[size]}", ["quickstart_shown_version"] = 999999999999, ["color_rendering"] = false, ["twelve_hour_clock"] = true }}'
        )
        (home / "settings/kosync.lua").write_text(
            'return { ["settings"] = { ["username"] = "reader", ["userkey"] = "made-up", ["auto_sync"] = false,'
            f' ["sync_forward"] = 1, ["sync_backward"] = 1, ["custom_server"] = "http://127.0.0.1:{server.server_port}/" }} }}'
        )
        env = {**os.environ, "KO_HOME": tmp, "KO_MULTIUSER": "1", "HOME": tmp, "SDL_VIDEO_DRIVER": "dummy", "SDL_VIDEODRIVER": "dummy",
               "SDL_RENDER_DRIVER": "software", "SDL_AUDIO_DRIVER": "dummy", "LC_ALL": "C.UTF-8", "EMULATE_READER_W": str(width),
               "EMULATE_READER_H": str(height), "EMULATE_READER_DPI": str(dpi)}  # fmt: skip
        try:
            done = subprocess.run(
                [Path(KOREADER).parent.parent / "bin/koreader", str(home / "book.txt")],
                cwd=KOREADER, env=env, capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL,
            )  # fmt: skip
        finally:
            server.shutdown()
            server.server_close()
        log = done.stdout + done.stderr
        if not (home / "results.json").exists():
            raise AssertionError(log[-6000:])
        pictures = os.environ.get("SCREENSHOTS")
        if pictures:
            folder = Path(pictures) / size
            folder.mkdir(parents=True, exist_ok=True)
            for case in cases(size):
                if (home / f"{case['name']}.png").exists():
                    shutil.copy(home / f"{case['name']}.png", folder)
        return {r["name"]: r for r in json.loads((home / "results.json").read_text())}, server.asked, log


@unittest.skipUnless(KOREADER, "KOREADER isn't set")
class Kindle(unittest.TestCase):
    size = "kindle"
    new, here, old = "Voice on phone", "Kindle (this device)", "KOReader on phone"

    @classmethod
    def setUpClass(cls):
        cls.results, cls.asked, cls.log = play(cls.size)

    def text(self, name):
        self.assertTrue(self.results[name]["shown"], name)
        return re.sub("[\ufff1-\ufff3]", "", self.results[name]["text"]).replace("\xa0", " ")  # bold

    def test_forward(self):
        text = self.text("forward")
        self.assertEqual(
            text,
            f"Move to 31%?\nYou are at 29% here.\n\nFrom: {self.new}, today 6:30 AM\n\n"
            f"{self.here}: last night 8:39 PM, 29%\n{self.old}: yesterday 9:20 AM, 24%",
        )
        self.assertEqual(self.results["forward"]["percent"], 31)

    def test_backward(self):
        for name in ("backward", "backward-older"):
            self.assertIn("Move BACK to 24%?\nYou are at 29% here.", self.text(name))
        self.assertIn(f"From: {self.old}, yesterday 9:20 AM\n\n{self.new}: today", self.text("backward"))
        self.assertIn(f"From: {self.here}, last night 8:39 PM", self.text("backward-older"))
        self.assertFalse(self.results["backward"]["moved"])
        self.assertEqual(self.results["backward-older"]["percent"], 24)

    def test_unknown(self):
        self.assertIn(f"Where it came from is unknown.\n\n{self.new}: today 6:30 AM, 31%", self.text("unknown"))
        self.assertIn("Where it came from is unknown.", self.text("moved-on"))

    def test_unknown_times_come_last(self):
        text = self.text("no-times")
        self.assertIn(f"From: {self.new}, time unknown\n\n{self.here}: last night 8:39 PM, 29%\n{self.old}: time unknown, 24%", text)

    def test_no_details(self):
        for name in ("timeout", "missing", "garbage", "wrong-shape"):
            text = self.text(name)
            self.assertTrue(text.startswith("Sync to latest location "), text)
            self.assertIn("from device 'Example Bridge'?", text)
            self.assertTrue(text.endswith(UNAVAILABLE), text)
            self.assertTrue(self.results[name]["question"])
        self.assertIn("This moves you BACK: you are at 29% here.", self.text("missing"))
        self.assertEqual(self.results["timeout"]["percent"], 31)

    def test_never_waits_long_or_blocks(self):
        for name, result in self.results.items():
            if name == "slow":
                continue
            self.assertLess(result["blocked"], 0.7, name)
            self.assertTrue(result["pulled"], name)
            if result["shown"]:
                self.assertLess(result["after"], WAIT + 1.5 if name == "timeout" else 1.5, name)
        self.assertGreater(self.results["timeout"]["after"], WAIT - 0.5)

    def test_a_slow_pull_leaves_the_details_their_time(self):
        self.assertIn(f"From: {self.new}, today", self.text("slow"))

    def test_a_newer_popup_replaces_the_older_one(self):
        self.assertTrue(self.results["again"]["shown"])
        self.assertFalse(self.results["again"]["first_still_open"])  # not even while the newer one waits

    def test_no_question_once_you_are_there(self):
        self.assertFalse(self.results["arrived"]["shown"])

    def test_by_hand(self):
        for name, percent in (("by-hand", 31), ("by-hand-missing", 24)):
            self.assertEqual(self.results[name]["moved_at_once"], percent)
            self.assertFalse(self.results[name]["question"])
        self.assertIn(f"Moved to 31%.\nYou were at 29%.\n\nFrom: {self.new}, today", self.text("by-hand"))
        self.assertIn("Moved BACK to 24%.", self.text("by-hand-missing"))
        self.assertIn(UNAVAILABLE, self.text("by-hand-missing"))

    def test_other_messages_and_a_closed_book_are_left_alone(self):
        self.assertEqual(self.text("same"), "The progress has already been synchronized.")
        self.assertFalse(self.results["book-closed"]["shown"])

    def test_asks_only_for_a_popup_and_without_the_login(self):
        self.assertEqual({a[0] for a in self.asked}, {c["name"] for c in cases(self.size)} - {"same"})
        self.assertEqual(len(self.asked), len(cases(self.size)))  # not for "same", twice for "again"
        for _, path, user, key in self.asked:
            self.assertRegex(path, r"^/reading-sources\?document=[0-9a-f]{32}$")
            self.assertEqual((user, key), (None, None))

    def test_no_errors_in_the_log(self):
        self.assertNotIn("Patching failed", self.log)
        self.assertNotIn("WARN  sync-sources", self.log)


class Phone(Kindle):
    size = "phone"
    new, here, old = "Kindle", "KOReader on phone (this device)", "Voice on phone"


if __name__ == "__main__":
    unittest.main()
