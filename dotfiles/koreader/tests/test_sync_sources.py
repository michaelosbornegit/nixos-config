"""Runs patches/2-sync-sources.lua in a real KOReader, without a window, against a made-up
server. SCREENSHOTS=<folder> keeps a picture of every sheet."""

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
SIZES = {"kindle": (1072, 1448, 300), "phone": (1080, 2400, 420), "sideways": (2400, 1080, 420)}
WAIT = 4  # TIMEOUT in the patch
FAILED, UNKNOWN = "Couldn't load which device moved it.", "The server doesn't know which device moved it."
TITLE = "The Lantern Keeper's Atlas"


def at(days, hour, minute):
    day = datetime.now().replace(hour=hour, minute=minute, second=0, microsecond=0)
    return int((day - timedelta(days=days)).timestamp())


def source(id, app, device, when, percent, device_id=None):
    kind = "listen" if app == "Voice" else "read"
    return {"id": id, "app": app, "device": device, "deviceId": device_id, "kind": kind, "at": when,
            "sentAt": when, "percent": percent, "position": None}  # fmt: skip


def details(current, percent, *sources):
    return {"current": {"percent": percent, "source": current, "changedAt": at(0, 0, 1)}, "sources": list(sources)}


DEVICE_IDS = {"kindle": "made-up-kindle", "phone": "made-up-phone", "sideways": "made-up-phone"}


def cases(size):
    """The new place comes from another app, this device was read last night."""
    kindle = ("KOReader", "Kindle", DEVICE_IDS["kindle"])
    phone = ("KOReader", "Phone", DEVICE_IDS["phone"])
    voice = ("Voice", "Phone", None)
    new, here, old = (voice, kindle, phone) if size == "kindle" else (kindle, phone, voice)
    NEW = source("new", *new[:2], at(0, 6, 30), 31.4, new[2])
    HERE = source("here", *here[:2], at(1, 20, 39), 29.1, here[2])
    OLD = source("old", *old[:2], at(1, 9, 20), 24.2, old[2])
    LONG = {**NEW, "app": "Example Audiobook Player", "device": "The Old Tablet Beside the Kitchen Window"}
    elsewhere = {**OLD, "percent": 61}
    named = details("new", 41.4, OLD, NEW, HERE)
    return [
        {"name": "forward", "here": 29, "new": 41, "press": "Keep", "details": details("new", 41.4, NEW, HERE)},
        {"name": "back", "here": 63, "new": 24, "scrolled": True, "details": details("new", 24.2, elsewhere, NEW, HERE)},
        {"name": "back-older", "here": 29, "new": 24, "newer": True, "press": "Keep", "details": details("here", 24.2, HERE)},
        {"name": "near", "here": 29, "new": 31, "details": details("new", 31.4, NEW, {**OLD, "percent": 29.2})},
        {"name": "unknown", "here": 29, "new": 41, "details": details(None, 41.4, NEW, HERE, OLD)},
        {"name": "no-times", "here": 29, "new": 41, "details": details("new", 41.4, {**OLD, "at": None}, HERE, {**NEW, "at": None})},
        {"name": "moved-on", "here": 29, "new": 41, "details": details("here", 50, HERE)},
        {"name": "timeout", "here": 29, "new": 41, "turn": True, "reply": "hang"},
        {"name": "timeout-kept", "here": 29, "new": 41, "turn": True, "press": "Keep", "reply": "hang"},
        {"name": "slow", "here": 29, "new": 41, "slow": [1.7, 3], "details": named},
        {"name": "again", "here": 29, "new": 41, "again": 50, "details": named},
        {"name": "back-by-hand", "here": 29, "new": 41, "back_by_hand": True, "quiet": True, "details": named},
        {"name": "missing", "here": 29, "new": 24, "reply": "404"},
        {"name": "garbage", "here": 29, "new": 41, "reply": "garbage"},
        {"name": "wrong-shape", "here": 29, "new": 41, "details": {"current": None, "sources": [1]}},
        {"name": "by-hand", "here": 29, "new": 41, "by_hand": True, "press": "Keep", "details": named},
        {"name": "by-hand-back", "here": 29, "new": 24, "by_hand": True, "reply": "404"},
        {"name": "same", "here": 29, "new": 29, "by_hand": True},
        {"name": "beside", "here": 29, "new": 41, "press": "beside", "details": named},
        {"name": "beside-held", "here": 29, "new": 41, "press": "beside", "held": True, "details": named},
        {"name": "on-it", "here": 29, "new": 41, "press": "on it", "details": named},
        {"name": "gone", "here": 29, "new": 41, "press": "gone", "details": named},
        {"name": "never", "here": 29, "new": 41, "forward": 3, "quiet": True, "details": named},
        {"name": "never-older", "here": 29, "new": 24, "newer": True, "backward": 3, "quiet": True, "details": named},
        {"name": "silently", "here": 29, "new": 41, "forward": 2, "details": named},
        {"name": "ask-first", "here": 29, "new": 41, "ask_first": True, "details": named},
        {"name": "ask-first-go", "here": 29, "new": 41, "ask_first": True, "press": "Keep", "turn": True, "details": named},
        {"name": "night", "here": 29, "new": 41, "night": True, "details": named},
        {"name": "long", "here": 29, "new": 41, "title": "The Lantern Keeper's Atlas of Every Harbour, Tide and Sandbank Between Here and the End of the World",
         "details": details("new", 41.4, LONG, {**LONG, "id": "far", "percent": 80}, HERE)},
        {"name": "start-to-end", "here": 0.5, "new": 100, "details": details("new", 100, NEW)},
        {"name": "book-closed", "here": 29, "new": 41, "close": True, "quiet": True, "reply": "hang"},
    ]  # fmt: skip


def write_html(path, chapters=24):
    """A title and chapters."""
    text = "<p>" + "The keeper turned a page of the atlas, and beyond the glass the tide went out. " * 6 + "</p>\n"
    body = "".join(f"<h1>Chapter {i + 1}</h1>\n" + text * 24 for i in range(chapters))
    path.write_text(f"<html><head><title>{TITLE}</title></head><body>{body}</body></html>")


def write_txt(path):
    path.write_text("\n\n".join(f"Paragraph {i}. " + "Made-up words for a test. " * 12 for i in range(900)))


def write_pdf(path, pages=200):
    objects = ["<</Type/Catalog/Pages 2 0 R>>",
               f"<</Type/Pages/Count {pages}/Kids[{' '.join(f'{4 + 2 * i} 0 R' for i in range(pages))}]>>",
               "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>"]  # fmt: skip
    for i in range(pages):
        stream = f"BT /F1 24 Tf 72 700 Td (Made-up page {i + 1}) Tj ET"
        objects.append(f"<</Type/Page/Parent 2 0 R/MediaBox[0 0 612 792]/Resources<</Font<</F1 3 0 R>>>>/Contents {5 + 2 * i} 0 R>>")
        objects.append(f"<</Length {len(stream)}>>stream\n{stream}\nendstream")
    out, offsets = "%PDF-1.4\n", []
    for number, data in enumerate(objects, 1):
        offsets.append(len(out))
        out += f"{number} 0 obj{data}endobj\n"
    table = "".join(f"{offset:010} 00000 n \n" for offset in offsets)
    path.write_text(f"{out}xref\n0 {len(objects) + 1}\n0000000000 65535 f \n{table}trailer<</Size {len(objects) + 1}/Root 1 0 R>>\nstartxref\n{len(out)}\n%%EOF")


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


def play(size, book="book.html", names=None):
    chosen = [c for c in cases(size) if not names or c["name"] in names]
    width, height, dpi = SIZES[size]
    with tempfile.TemporaryDirectory() as tmp:
        home = Path(tmp)
        for folder in ("patches", "settings"):
            (home / folder).mkdir()
        shutil.copy(ROOT / "patches/2-sync-sources.lua", home / "patches")
        shutil.copy(ROOT / "tests/sync_sources_driver.lua", home / "patches/2-zz-driver.lua")
        (home / "cases.json").write_text(json.dumps(chosen))
        (home / "size.json").write_text(json.dumps({"size": "phone" if size == "sideways" else size}))
        {"html": write_html, "txt": write_txt, "pdf": write_pdf}[book.rsplit(".")[-1]](home / book)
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
                [Path(KOREADER).parent.parent / "bin/koreader", str(home / book)],
                cwd=KOREADER, env=env, capture_output=True, text=True, timeout=180, stdin=subprocess.DEVNULL,
            )  # fmt: skip
        finally:
            server.shutdown()
            server.server_close()
        log = done.stdout + done.stderr
        if not (home / "results.json").exists():
            raise AssertionError(log[-6000:])
        pictures = os.environ.get("SCREENSHOTS")
        if pictures:
            folder = Path(pictures) / (size if book == "book.html" else book)
            folder.mkdir(parents=True, exist_ok=True)
            for case in chosen:
                if (home / f"{case['name']}.png").exists():
                    shutil.copy(home / f"{case['name']}.png", folder)
        return {r["name"]: r for r in json.loads((home / "results.json").read_text())}, server.asked, log


class Case(unittest.TestCase):
    def shown(self, name):
        result = self.results[name]
        self.assertTrue(result["shown"], name)
        self.assertTrue(result["sheet"], result["text"])
        self.assertTrue(result["fits"], name)
        return result

    def text(self, name):
        return self.shown(name)["text"].replace("\xa0", " ").split("\n")

    def far(self, name):
        result = self.results[name]
        return f"{abs(result['to'] - result['from'])} pages"


@unittest.skipUnless(KOREADER, "KOREADER isn't set")
class Kindle(Case):
    size, this = "kindle", "This Kindle"
    new, old = "Voice on phone", "KOReader on phone"

    @classmethod
    def setUpClass(cls):
        cls.results, cls.asked, cls.log = play(cls.size)

    def test_forward(self):
        self.assertEqual(self.text("forward"), [f"{self.new} moved you {self.far('forward')} forward", "Today at 6:30 AM", ""])
        result = self.results["forward"]
        self.assertEqual((result["moved_at_once"], result["now"], result["percent"]), (41, result["to"], 41))

    def test_the_labels(self):
        texts = [t.replace("\xa0", " ") for t in self.shown("forward")["texts"]]
        self.assertEqual(texts[0], TITLE)
        i = texts.index(self.this)
        self.assertEqual([texts[i + 1], texts[i + 3], texts[i + 4]], ["29%", "Now", "41%"])
        for text, page in ((texts[i + 2], "from"), (texts[i + 5], "to")):
            self.assertRegex(text, rf"^Page {self.results['forward'][page]} · Chapter \d+$")
        self.assertEqual(texts[-2:], ["Go back", "Keep"])
        texts = self.shown("back")["texts"]  # left to right as on the bar
        self.assertLess(texts.index("Now"), texts.index(self.this))

    def test_back(self):
        self.assertEqual(
            self.text("back"),
            [f"{self.new} moved you {self.far('back')} back", "Today at 6:30 AM", f"Also: {self.old}, 61%, yesterday at 9:20 AM"],
        )
        self.assertEqual(self.text("back-older")[:2], [f"Your place moved {self.far('back-older')} back", "Yesterday at 8:39 PM"])
        self.assertEqual(self.results["back-older"]["percent"], 24)

    def test_go_back_is_exact(self):
        for name in ("back", "near", "unknown", "timeout", "slow", "again", "by-hand-back", "on-it", "gone", "ask-first", "start-to-end"):
            self.shown(name)
            self.assertTrue(self.results[name]["exactly_back"], name)
            self.assertTrue(self.results[name]["turned_kept"], name)  # not reading
        for name, result in self.results.items():
            self.assertFalse(result["pending"], name)

    def test_others_only_where_they_are_elsewhere(self):
        self.assertEqual(self.text("near")[2], "")  # at the old place
        self.assertEqual(self.text("no-times"), [f"{self.new} moved you {self.far('no-times')} forward", "", f"Also: {self.old}, 24%"])

    def test_unknown(self):
        self.assertEqual(self.text("unknown")[:2], [f"Your place moved {self.far('unknown')} forward", UNKNOWN])
        self.assertEqual(self.text("moved-on")[1], UNKNOWN)

    def test_no_details(self):
        for name, way in (("timeout", "forward"), ("missing", "back"), ("garbage", "forward"), ("wrong-shape", "forward")):
            self.assertEqual(self.text(name), [f"Your place moved {self.far(name)} {way}", FAILED, ""], name)

    def test_a_page_turned_while_waiting_is_no_answer(self):
        result = self.shown("timeout-kept")
        self.assertEqual(result["now"], result["to"] + 1)
        self.assertGreaterEqual(result["percent"], 41)

    def test_never_waits_long_or_blocks(self):
        for name, result in self.results.items():
            if name == "slow":
                continue
            self.assertLess(result["blocked"], 0.7, name)
            self.assertTrue(result["pulled"], name)
            if result["shown"]:
                self.assertLess(result["after"], WAIT + 1.5 if "timeout" in name else 1.5, name)
        self.assertGreater(self.results["timeout"]["after"], WAIT - 0.5)

    def test_a_slow_pull_leaves_the_details_their_time(self):
        self.assertIn(self.new, self.text("slow")[0])

    def test_a_newer_place_while_it_is_open(self):
        result = self.shown("again")
        self.assertTrue(result["same_leaves_it"])
        self.assertFalse(result["first_still_open"])
        self.assertIn(self.far("again"), self.text("again")[0])  # from where it all began
        self.assertEqual(round(100 * result["to"] / result["pages"]), 50)

    def test_nothing_if_the_place_is_the_same(self):
        self.assertFalse(self.results["back-by-hand"]["shown"])
        self.assertTrue(self.results["back-by-hand"]["exactly_back"])
        self.assertEqual(self.results["same"]["text"], "The progress has already been synchronized.")

    def test_by_hand(self):
        self.assertIn(f"{self.new} moved you", self.text("by-hand")[0])
        self.assertEqual((self.results["by-hand"]["moved_at_once"], self.results["by-hand"]["percent"]), (41, 41))
        self.assertIn("Your place moved", self.text("by-hand-back")[0])

    def test_beside_it_is_keep_unless_a_place_is_held(self):
        self.assertFalse(self.shown("beside")["still_open"])
        self.assertEqual(self.results["beside"]["percent"], 41)
        self.assertTrue(self.shown("beside-held")["still_open"])
        self.assertTrue(self.shown("on-it")["still_open"])

    def test_kosyncs_settings(self):
        for name in ("never", "never-older"):
            self.assertFalse(self.results[name]["shown"], name)
            self.assertTrue(self.results[name]["exactly_back"], name)
        self.assertEqual((self.results["silently"]["text"], self.results["silently"]["percent"]), ("Progress has been synchronized.", 41))

    def test_asking_first(self):
        result = self.shown("ask-first")
        self.assertEqual((result["moved_at_once"], result["now"]), (29, result["from"]))
        self.assertEqual(self.text("ask-first")[0], f"{self.new} is {self.far('ask-first')} ahead")
        self.assertEqual(result["texts"][-2:], ["Stay at 29%", "Go to 41%"])
        self.assertEqual(self.results["ask-first-go"]["percent"], 41)

    def test_long_names(self):
        headline, _, also = self.text("long")
        self.assertRegex(headline, r"^Example Audiobook Player on The Old.*… moved you \d+ pages forward$")
        self.assertIn("80%", also)

    def test_a_closed_book_gets_no_sheet(self):
        self.assertFalse(self.results["book-closed"]["shown"])

    def test_asks_only_for_a_sheet_and_without_the_login(self):
        silent = {"same", "never", "never-older", "silently"}
        self.assertEqual({a[0] for a in self.asked}, {c["name"] for c in cases(self.size)} - silent)
        self.assertEqual(len(self.asked), len(cases(self.size)) - len(silent) + 1)  # twice for "again"
        for _, path, user, key in self.asked:
            self.assertRegex(path, r"^/reading-sources\?document=[0-9a-f]{32}$")
            self.assertEqual((user, key), (None, None))

    def test_no_errors_in_the_log(self):
        self.assertNotIn("Patching failed", self.log)
        self.assertNotIn("WARN  sync-sources", self.log)


class Phone(Kindle):
    size, this = "phone", "This phone"
    new, old = "Kindle", "Voice on phone"


class Sideways(Phone):
    size = "sideways"


@unittest.skipUnless(KOREADER, "KOREADER isn't set")
class OtherBooks(Case):
    names = ["forward", "back", "by-hand-back", "ask-first"]

    def play(self, book):
        self.results, _, log = play("kindle", book, self.names)
        self.assertNotIn("WARN  sync-sources", log)
        for name in ("back", "by-hand-back", "ask-first"):
            self.shown(name)
            self.assertTrue(self.results[name]["exactly_back"], name)
        self.assertIn(self.far("forward"), self.text("forward")[0])
        texts = self.results["forward"]["texts"]
        self.assertIn(f"Page {self.results['forward']['to']}", texts)  # and no chapter

    def test_a_book_without_chapters(self):
        self.play("book.txt")

    def test_a_pdf(self):
        self.play("book.pdf")


if __name__ == "__main__":
    unittest.main()
