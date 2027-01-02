"""Runs patches/20-offline-sync.lua, with the other patches, in a real KOReader without a
window, with a made-up radio and sync server. The scenarios run side by side.

ACCESS_PATCH=<a user patch that adds Cloudflare Access's headers> also runs the scenarios that
go through https and a made-up Access. They need openssl."""

import atexit
import functools
import json
import os
import shutil
import signal
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KOREADER = os.environ.get("KOREADER")
ACCESS_PATCH = os.environ.get("ACCESS_PATCH")
KEY = {"CF-Access-Client-Id": "made-up-id", "CF-Access-Client-Secret": "made-up-secret"}
DAY = 86400
BRIDGE = "abs-kosync-bridge"  # what BookBridge calls itself where a device goes


class Server:
    """A sync server: the last place sent wins. `mode` says what is wrong with it.

    With `certificate` it speaks https, and stands behind an Access that wants the KEY and
    answers others as `denial` says: "redirect" to a sign-in page, 401 or 403."""

    def __init__(self, certificate=None):
        self.key, self.denial, self.denied, self.sources = KEY, "redirect", [], None
        self.places, self.log, self.mode, self.refused = {}, [], "ok", set()
        server = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path == "/sign-in":
                    return self.page()
                if self.trouble():
                    return
                digest = self.path.rsplit("/", 1)[1]
                if self.path.startswith("/reading-sources"):
                    return self.reply(200, server.sources) if server.sources else self.reply(404, {})
                server.log.append(("get", digest))
                if server.mode == "slow":
                    time.sleep(2)
                place = server.places.get(digest, {})
                if place.get("device_id") == BRIDGE:  # it writes its own place again before it answers
                    place["timestamp"] = int(time.time())
                self.reply(200, place)

            def do_PUT(self):
                body = json.loads(self.rfile.read(int(self.headers["content-length"])))
                if self.trouble():
                    return
                if server.mode == "killed before":
                    server.log.append(("reached",))
                    return time.sleep(5)
                if body["document"] in server.refused:
                    return self.reply(400, {"message": "no"})
                server.log.append(("put", body["document"], round(body["percentage"] * 100)))
                server.put(body["document"], body["percentage"], body["progress"], body["device"], body["device_id"])
                if server.mode == "killed after":
                    return time.sleep(5)
                self.reply(200, {"document": body["document"], "timestamp": int(time.time())})

            def trouble(self):
                if certificate and any(self.headers[name] != value for name, value in server.key.items()):
                    server.denied.append(self.path)
                    if server.denial == "redirect":
                        self.redirect()
                    else:
                        self.reply(server.denial, None, b"<html>Forbidden</html>", "text/html")
                    return True
                if server.mode == "sign-in":  # what most Wi-Fi with a sign-in page does
                    self.page()
                elif server.mode == "redirect":  # Cloudflare Access
                    self.redirect()
                elif server.mode == "down":
                    self.reply(502, None, b"<html>bad gateway</html>", "text/html")
                elif server.mode == "hang":
                    time.sleep(12)
                elif server.mode == "login":
                    self.reply(401, {"message": "Unauthorized"})
                return server.mode not in ("ok", "slow", "killed before", "killed after")

            def redirect(self):
                self.send_response(302)
                self.send_header("Location", "/sign-in")
                self.send_header("Content-Length", "0")
                self.end_headers()

            def page(self):
                self.reply(200, None, b"<html>Please sign in</html>", "text/html")

            def reply(self, code, data, raw=None, kind="application/json"):
                body = raw or json.dumps(data).encode()
                self.send_response(code)
                self.send_header("Content-Type", kind)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        class Quiet(ThreadingHTTPServer):
            daemon_threads, block_on_close = True, False

            def handle_error(self, *args):
                pass

        self.http = Quiet(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.http.server_port}/"
        if certificate:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(certificate)
            self.http.socket = context.wrap_socket(self.http.socket, server_side=True, do_handshake_on_connect=False)
            self.url = f"https://localhost:{self.http.server_port}/"
        threading.Thread(target=self.http.serve_forever, daemon=True).start()

    def put(self, digest, percentage, progress, device="Other", device_id="other"):
        self.places[digest] = {"percentage": percentage, "progress": progress, "device": device,
                               "device_id": device_id, "timestamp": int(time.time())}  # fmt: skip

    def percent(self, digest):
        return round(self.places[digest]["percentage"] * 100) if digest in self.places else None

    def puts(self):
        return [entry[1:] for entry in self.log if entry[0] == "put"]


class Reader:
    """KOReader on a made-up Kindle or phone; `with` starts it, leaving quits it."""

    def __init__(self, folder, server, kind, settings=""):
        self.home, self.server, self.kind = Path(folder), server, kind
        self.process, self.asked, self.output = None, 0, ""
        for name in ("patches", "settings"):
            (self.home / name).mkdir()
        shutil.copy(ROOT / "tests/offline_driver.lua", self.home / "patches/2-aa-driver.lua")
        patches = ["2-sync-sources.lua", "20-offline-sync.lua"] + ["2-wifi-off-after-sync.lua"] * (kind == "kindle")
        for name in patches:
            shutil.copy(ROOT / "patches" / name, self.home / "patches")
        if kind == "kindle":
            (self.home / "kindle").touch()
        (self.home / "settings.reader.lua").write_text(
            'return { ["device_id"] = "this", ["quickstart_shown_version"] = 999999999999, ["color_rendering"] = false,'
            f' ["wifi_enable_action"] = "turn_on", ["home_dir"] = "{self.home}", {settings} }}'
        )
        (self.home / "settings/kosync.lua").write_text(
            'return { ["settings"] = { ["username"] = "reader", ["userkey"] = "made-up", ["auto_sync"] = true,'
            f' ["sync_forward"] = 1, ["sync_backward"] = 1, ["custom_server"] = "{server.url}" }} }}'
        )
        for name in ("one", "two"):
            text = "\n\n".join(f"Paragraph {i} of {name}. " + "Made-up words for a test. " * 12 for i in range(300))
            (self.home / f"{name}.txt").write_text(text)

    def start(self, book=None):
        for path in [*self.home.glob("ask-*"), *self.home.glob("answer-*")]:
            path.unlink()
        env = {**os.environ, "KO_HOME": str(self.home), "KO_MULTIUSER": "1", "HOME": str(self.home),
               "SDL_VIDEO_DRIVER": "dummy", "SDL_VIDEODRIVER": "dummy", "SDL_RENDER_DRIVER": "software",
               "SDL_AUDIO_DRIVER": "dummy", "LC_ALL": "C.UTF-8", "EMULATE_READER_W": "600", "EMULATE_READER_H": "800"}  # fmt: skip
        self.asked = 0
        self.file = open(self.home / "output", "a")
        self.process = subprocess.Popen(
            [Path(KOREADER).parent.parent / "bin/koreader", str(self.home / f"{book}.txt" if book else self.home)],
            cwd=KOREADER, env=env, stdout=self.file, stderr=self.file, stdin=subprocess.DEVNULL,
            start_new_session=True,
        )  # fmt: skip
        self("return 1")
        if book:
            self.until(lambda: self("return T.reader() ~= nil and T.at() ~= nil"), "the book opens")
        return self

    def __call__(self, code):
        self.asked += 1
        ask, answer = self.home / f"ask-{self.asked}", self.home / f"answer-{self.asked}.json"
        ask.write_text(code)
        ask.rename(ask.with_suffix(".lua"))
        limit = time.time() + 40
        while not answer.exists():
            if self.process.poll() is not None or time.time() > limit:
                raise AssertionError(f"KOReader stopped at: {code}\n{self.log()[-3000:]}")
            time.sleep(0.02)
        data = json.loads(answer.read_text())
        assert data["ok"], f"{code}: {data['result']}"
        return None if data["result"] == "nil" else data["result"]

    def log(self):
        return (self.home / "output").read_text(errors="replace")

    def quit(self):
        self('require("ui/uimanager"):nextTick(function() T.event("Close") require("ui/uimanager"):quit(0) end)')
        self.process.wait(20)

    def kill(self):
        if self.process and self.process.poll() is None:
            os.killpg(self.process.pid, signal.SIGKILL)  # the launcher and KOReader
            self.process.wait()

    def until(self, check, what, seconds=12):
        limit = time.time() + seconds
        while not check():
            if time.time() > limit:
                raise AssertionError(f"never: {what}\nqueue {self.queue()}\nserver {self.server.log}\n{self.log()[-2500:]}")
            time.sleep(0.1)

    # What the user and the world do
    def network(self, there):
        path = self.home / "network"
        path.touch() if there else path.unlink(missing_ok=True)

    def wifi(self, on):  # the user turns it on in the system, or on the phone comes in reach
        self.network(on)
        self(f"T.radio({str(on).lower()})")

    def connect(self):  # Wi-Fi turned on in KOReader's menu
        self.network(True)
        self('require("ui/network/manager"):enableWifi(nil, true)')

    def open(self, name):
        self(f'require("apps/reader/readerui"):showReader("{self.home}/{name}.txt")')
        self.until(lambda: self(f'return T.reader() ~= nil and T.at() ~= nil and T.reader().document.file:match("{name}") ~= nil'), "opens")

    def close(self):
        self("T.reader():onClose() require('apps/filemanager/filemanager'):showFiles(T.home)")

    def go(self, percent):
        self(f"T.go({percent})")

    def at(self):
        return self("return T.at()")

    def digest(self):
        return self("return T.reader().kosync:getDocumentDigest()")

    def sleep(self):
        self('T.event("Suspend")')

    def wake(self):
        self('T.settle() T.event("Resume")')

    def offline(self):
        self('T.event("ToggleOfflineMode")')

    def queue(self):
        path = self.home / "settings/kosync_queue.lua"
        text = path.read_text() if path.exists() else ""
        return sorted(round(float(line.split("=")[1].strip(" ,")) * 100) for line in text.splitlines() if '"percentage"' in line)

    def windows(self):
        return self("return T.windows()") or []

    def question(self):
        return self("return T.question()")

    def elsewhere(self, digest, percent):
        """The other device reads the open book to `percent`."""
        page = f"math.floor(T.reader().document:getPageCount() * {percent} / 100 + 0.5)"
        self.server.put(digest, percent / 100, self(f"return T.reader().document:getPageXPointer({page})"))

    def listened(self, digest, percent, sources=True):
        """BookBridge carries listening in another app to `percent` of the open book."""
        self.elsewhere(digest, percent)
        self.server.places[digest].update(device=BRIDGE, device_id=BRIDGE)
        if sources:
            self.source(percent, "listen:player")

    def source(self, percent, source):
        self.server.sources = {"current": {"percent": percent, "source": source, "changedAt": int(time.time())}, "sources": []}

    def radio(self):
        return self("return T.log") or []

    def token(self, key):
        """The Access patch's settings."""
        (self.home / "settings/cloudflare-access.lua").write_text(
            'return { host = "localhost", client_id = "%s", client_secret = "%s" }' % tuple(key.values())
        )


SCENARIOS = {}
CERTIFICATE_LOCK = threading.Lock()


def scenario(kind="kindle", settings="", access=False):
    def add(run):
        SCENARIOS[run.__name__] = (run, kind, settings, access)
        return run

    return add


def same(got, want):
    assert got == want, f"{got!r} is not {want!r}"


def synced(r, percent=10):
    """Starts with book one, read here to `percent` and synced."""
    r.network(True)
    r.start("one")
    digest = r.digest()
    r.go(percent)
    r.sleep()
    r.until(lambda: r.server.percent(digest) == percent and not r.queue(), "synced")
    return digest


def quiet(r, seconds=3.0):
    """Nothing more happens: no question comes."""
    limit = time.time() + seconds
    while time.time() < limit:
        same(r.question(), None)
        time.sleep(0.2)


@scenario()
def flight_on_the_kindle(r):
    """Offline mode: no radio, everything kept; turned off: sent, and no old place offered."""
    one = synced(r)
    r.offline()
    assert any("still connected" in t for t in r.windows())
    r.wifi(False)
    r("T.log = {} T.clear()")
    r.go(20)
    r.sleep()
    r.wake()
    r.go(31)
    r.sleep()
    same(r.queue(), [31])  # one a day, without duplicates
    r.wake()
    r.close()
    r.open("two")
    two = r.digest()
    r.go(40)
    r.close()
    time.sleep(2)
    r.open("one")
    time.sleep(3)
    same(r.radio(), [])
    same(r.queue(), [31, 40])
    same((r.server.percent(one), r.server.percent(two)), (10, None))
    r.network(True)
    r.server.log.clear()
    r.offline()
    r.until(lambda: not r.queue(), "sent")
    same(r.radio(), ["radio on"])
    same((r.server.percent(one), r.server.percent(two)), (31, 40))
    same(r.server.log[0], ("get", one))
    quiet(r)
    same(r.at(), 31)


@scenario()
def restart_in_offline_mode(r):
    synced(r)
    r.offline()
    r.wifi(False)
    r.go(25)
    r.quit()
    same(r.queue(), [25])
    r.start("one")
    same(r("return G_reader_settings:isTrue('offline_mode')"), True)
    time.sleep(2)
    same(r.radio(), [])
    footer = r("local f = T.reader().view.footer f.settings.all_at_once = true f:updateFooterTextGenerator() return f:genAllFooterText()")
    assert "Offline" in footer, footer
    r.close()
    title = r("return require('apps/filemanager/filemanager').instance.title_bar.subtitle_widget.text")
    assert title.startswith("Offline mode · "), title
    r.network(True)
    r.offline()  # in the file browser: sends without a book
    r.until(lambda: not r.queue(), "sent from the file browser")
    title = r("return require('apps/filemanager/filemanager').instance.title_bar.subtitle_widget.text")
    assert "Offline" not in title, title


@scenario(settings='["auto_restore_wifi"] = true, ["wifi_was_on"] = true')
def offline_mode_restores_no_wifi(r):
    r.network(True)
    r.start("one")
    r.until(lambda: "radio restored" in r.radio(), "KOReader restores Wi-Fi")
    time.sleep(1)
    r.offline()
    r.wifi(False)
    r.quit()
    r.start("one")
    r("T.log = {}")
    r.sleep()
    r.wake()
    time.sleep(3)
    same(r.radio(), [])


@scenario()
def by_hand_in_offline_mode(r):
    """A connection made on purpose syncs; without one KOReader says why it doesn't."""
    one = synced(r)
    r.offline()
    r.wifi(False)
    r("T.log = {} T.clear()")
    r.go(22)
    r("T.reader().kosync:onKOSyncPushProgress()")
    assert "Your place is kept" in r.windows()[0]
    same(r.queue(), [22])
    r("T.clear() T.reader().kosync:onKOSyncPullProgress()")
    assert "Offline mode is on" in r.windows()[0]
    r("T.clear() require('ui/network/manager'):runWhenOnline(function() end)")
    assert "Offline mode is on" in r.windows()[0]
    same(r.radio(), [])
    r("T.clear() T.settle()")
    r.connect()
    r.until(lambda: r.server.percent(one) == 22, "syncs")
    same(r("return G_reader_settings:isTrue('offline_mode')"), True)
    same(r("return G_reader_settings:isTrue('wifi_was_on')"), False)
    r.go(24)
    r("require('ui/network/manager'):disableWifi(nil, true)")  # by hand: the last place still goes
    same(r.server.percent(one), 24)


@scenario()
def no_network_at_all(r):
    """Not in Offline mode: KOReader tries, keeps everything, and sends it later."""
    one = synced(r)
    r.wifi(False)
    r.go(30)
    r.sleep()
    same(r.queue(), [30])
    r.wake()
    time.sleep(2)
    same(r.queue(), [30])
    r.network(True)  # the attempt that is still running finds it
    r.until(lambda: r.server.percent(one) == 30 and not r.queue(), "sent")
    quiet(r)


def trouble(mode, says):
    def run(r):
        """Connected, but not to the sync server: nothing is lost, offered or frozen."""
        one = synced(r)
        r.server.mode = mode
        r.go(33)
        r.sleep()
        time.sleep(2)
        r("T.forget_late = true")
        r.wake()
        time.sleep(4)
        same(r.queue(), [33])
        same(r.question(), None)
        blocked = r("return T.late")
        assert blocked < 0.7, f"blocked for {blocked} s"
        r("T.reader().kosync:onKOSyncPullProgress()")
        r.until(lambda: any(says in t for t in r.windows()), says, 20)
        same(r.at(), 33)
        r.server.mode = "ok"
        r.wake()
        r.until(lambda: r.server.percent(one) == 33 and not r.queue(), "sent once it is back")
        quiet(r)

    run.__name__ = "trouble_" + mode.replace("-", "_")
    return run


for _mode, _says in {
    "sign-in": "may want you to sign in",
    "redirect": "may want you to sign in",
    "down": "not the sync server",
    "hang": "didn't answer",
    "login": "didn't accept the login",
}.items():
    scenario()(trouble(_mode, _says))


@scenario()
def two_books_and_two_days(r):
    one = synced(r)
    r.wifi(False)
    r.offline()
    r.go(20)
    r.sleep()
    path = r.home / "settings/kosync_queue.lua"
    text = path.read_text()
    stamp = text.split('"queued_at"] = ')[1].split(",")[0]
    path.write_text(text.replace(stamp, str(int(stamp) - DAY)))  # that was yesterday
    r.wake()
    r.go(28)
    r.close()
    r.open("two")
    two = r.digest()
    r.go(50)
    r.close()
    time.sleep(1.5)
    same(r.queue(), [20, 28, 50])
    r.server.log.clear()
    r.connect()  # with no book open
    r.until(lambda: not r.queue(), "sent")
    same(r.server.puts(), [(one, 28), (two, 50)])  # only the latest of each


@scenario()
def a_refused_place_blocks_nothing(r):
    one = synced(r)
    r.server.refused.add(one)
    r.wifi(False)
    r.offline()
    r.go(20)
    r.close()
    r.open("two")
    two = r.digest()
    r.go(50)
    r.close()
    time.sleep(1.5)
    r.connect()
    r.until(lambda: r.server.percent(two) == 50 and r.queue() == [20], "only the other one is sent")
    r.server.refused.clear()
    r.open("one")
    r.until(lambda: r.server.percent(one) == 20 and not r.queue(), "sent later")


@scenario()
def both_moved_there_further(r):
    """The other device is further: its place is offered, not overwritten; Go back keeps ours."""
    one = synced(r)
    r.offline()
    r.wifi(False)
    r.go(20)
    r.sleep()
    r.wake()
    r.elsewhere(one, 50)
    r("T.clear()")
    r.connect()
    r("T.settle()")
    r.until(r.question, "asked")
    assert "50%" in r.question(), r.question()
    same((r.at(), r.server.percent(one)), (50, 50))
    same(r.queue(), [20])
    r("return T.press(false)")
    same(r.at(), 20)
    r.until(lambda: r.server.percent(one) == 20 and not r.queue(), "the user chose this one")
    r.wake()
    quiet(r)


@scenario()
def both_moved_there_further_accepted(r):
    one = synced(r)
    r.wifi(False)
    r.offline()
    r.go(20)
    r.sleep()
    r.elsewhere(one, 50)
    r.quit()
    r.start("one")
    r.connect()
    r.until(r.question, "asked")
    r("return T.press(true)")
    same(r.at(), 50)
    r.server.log.clear()
    r.sleep()
    time.sleep(2)
    same((r.server.puts(), r.queue()), ([], []))


@scenario()
def both_moved_here_further(r):
    one = synced(r)
    r.offline()
    r.wifi(False)
    r.go(60)
    r.elsewhere(one, 35)
    r("T.settle()")
    r.connect()
    r.until(lambda: r.server.percent(one) == 60, "ours is sent")
    quiet(r)
    same(r.at(), 60)


@scenario()
def closed_book_behind_the_other_device(r):
    """Nobody to ask: ours is held, without connecting for it, until the book is opened."""
    one = synced(r)
    r.offline()
    r.wifi(False)
    r.go(20)
    r.elsewhere(one, 50)
    r.close()
    time.sleep(1.5)
    r.connect()
    r.until(lambda: "tried" in (r.home / "settings/kosync_queue.lua").read_text(), "held")
    same((r.server.percent(one), r.queue()), (50, [20]))
    r.offline()
    r.wifi(False)
    r.open("two")
    time.sleep(1.5)
    r("T.radio(false) T.log = {} require('ui/network/manager'):_abortWifiConnection() T.log = {}")
    r.close()
    time.sleep(2)
    same(r.radio(), [])
    r.wifi(True)
    r.open("one")
    r.until(r.question, "asked")
    assert "50%" in r.question()


@scenario()
def an_unread_book_sends_nothing(r):
    """Open, look, sleep, close and leave without reading: a place that is behind stays there."""
    one = synced(r, 40)
    r.elsewhere(one, 30)  # reading a part again on the other device
    r.server.log.clear()
    r.wake()
    r.until(r.question, "asked")
    r("return T.press(false)")
    r.sleep()
    r.close()
    time.sleep(1.5)
    r.open("one")
    time.sleep(2)
    r.quit()
    r.start("one")
    quiet(r)  # turned down: it doesn't move there again
    same(r.at(), 40)
    r.quit()
    same((r.server.puts(), r.server.percent(one)), ([], 30))


@scenario()
def a_page_turned_while_connecting(r):
    """It doesn't make an old place newer than the server's."""
    one = synced(r, 40)
    r.elsewhere(one, 30)
    r.wifi(False)
    r.wake()
    time.sleep(1.5)
    r.go(41)
    r.server.log.clear()
    r.network(True)
    r.until(r.question, "asked")
    assert "30%" in r.question()
    same(r.server.puts(), [])


@scenario()
def an_unanswered_question_protects_their_place(r):
    one = synced(r)
    r.elsewhere(one, 60)
    r.wake()
    r.until(r.question, "asked")
    r("T.clear()")  # gone without an answer: back
    r.until(lambda: r.at() == 10, "back")
    r.go(12)
    r.sleep()
    time.sleep(2.5)
    r.close()
    time.sleep(2.5)
    same((r.server.percent(one), r.queue()), (60, [12]))
    r.open("one")
    r.until(r.question, "asked again")


@scenario()
def their_later_place_isnt_overwritten_by_a_further_one(r):
    one = synced(r)
    r.offline()
    r.wifi(False)
    r.go(60)
    r.sleep()
    time.sleep(1.2)
    r.elsewhere(one, 20)  # later, going back
    r.wake()
    r.connect()
    r("T.settle()")
    r.until(r.question, "asked")
    same((r.server.percent(one), r.queue(), r.at()), (20, [60], 20))


@scenario()
def asks_whatever_kosync_is_set_to_for_older_places(r):
    """kosync's default is to ignore a place that is older than the last page turn."""
    kosync = r.home / "settings/kosync.lua"
    kosync.write_text(kosync.read_text().replace('["sync_backward"] = 1', '["sync_backward"] = 3'))
    one = synced(r)
    r.offline()
    r.wifi(False)
    r.elsewhere(one, 60)
    time.sleep(1.2)
    r.go(50)
    r("T.settle()")
    r.connect()
    r.until(r.question, "asked")
    assert "?" in r.question()  # so it doesn't move before the answer
    same((r.server.percent(one), r.queue(), r.at()), (60, [50], 50))


def always_asks(forward):
    def run(r):
        """Both moved: a question, also if kosync moves by itself. If it never moves, before moving."""
        kosync = r.home / "settings/kosync.lua"
        kosync.write_text(kosync.read_text().replace('["sync_forward"] = 1', f'["sync_forward"] = {forward}'))
        one = synced(r)
        r.offline()
        r.wifi(False)
        r.go(60)
        r.sleep()
        time.sleep(1.2)
        r.elsewhere(one, 20)
        r.wake()
        r("T.settle()")
        r.connect()
        r.until(r.question, "asked")
        same((r.at(), r.queue(), r("return T.reader().kosync.settings.sync_forward")), (60 if forward == 3 else 20, [60], forward))
        same("?" in r.question(), forward == 3)
        r("T.tap()")  # beside it: no answer
        time.sleep(1.5)
        assert r.question()
        same((r.server.percent(one), r.queue()), (20, [60]))

    run.__name__ = f"always_asks_{forward}"
    return run


scenario()(always_asks(2))
scenario()(always_asks(3))


@scenario()
def after_a_crash(r):
    """KOReader saved the place in the book, but died before queueing it."""
    one = synced(r)
    r.wifi(False)
    r.offline()
    r.go(55)
    r("T.reader():saveSettings()")
    r.kill()
    same(r.queue(), [])
    r.start("one")
    r.connect()
    r.until(lambda: r.server.percent(one) == 55 and not r.queue(), "sent")


@scenario()
def after_a_crash_theirs_is_later(r):
    one = synced(r)
    r.wifi(False)
    r.offline()
    r.go(55)
    r("T.reader():saveSettings()")
    r.elsewhere(one, 42)
    r.kill()
    r.start("one")
    r.connect()
    r.until(r.question, "asked")
    same((r.server.percent(one), r.queue()), (42, [55]))


@scenario()
def the_latest_of_several_days_decides(r):
    one = synced(r)
    r.offline()
    r.wifi(False)
    r.go(60)
    r.sleep()
    path = r.home / "settings/kosync_queue.lua"
    text = path.read_text()
    stamp = text.split('"queued_at"] = ')[1].split(",")[0]
    path.write_text(text.replace(stamp, str(int(stamp) - DAY)))
    r.wake()
    r.elsewhere(one, 50)
    r.go(30)
    r.server.log.clear()
    r("T.settle()")
    r.connect()
    r.until(r.question, "asked")
    same((r.server.puts(), r.queue()), ([], [30, 60]))


@scenario()
def back_from_the_endnotes(r):
    one = synced(r, 40)
    r.offline()
    r.wifi(False)
    r.go(98)
    r.sleep()
    r.wake()
    r.go(40)
    r.close()
    time.sleep(1.5)
    same(r.queue(), [40])
    r.connect()
    r.until(lambda: not r.queue(), "sent")
    same(r.server.percent(one), 40)


@scenario()
def by_hand_during_an_automatic_sync(r):
    one = synced(r)
    r.elsewhere(one, 60)
    r.go(50)
    r('T.settle() T.event("Resume")')
    r("T.reader().kosync:getProgress(true, false) T.reader().kosync:onKOSyncPushProgress()")
    r.until(lambda: any("Your place was sent" in t for t in r.windows()), "sent")
    same((r.server.percent(one), r.queue()), (50, []))


@scenario()
def offline_mode_leaves_the_users_connection_alone(r):
    r.network(True)
    r.start("one")
    r.until(lambda: r.server.log, "synced")
    r.offline()
    r.wifi(False)
    r('T.log = {} require("ui/network/manager"):enableWifi(nil, true)')  # still looking for a network
    r.offline()
    r.offline()
    same(r.radio(), ["radio on"])
    r.network(True)
    r.until(lambda: r("return require('ui/network/manager').pending_connection") is False, "connected")
    r.offline()
    time.sleep(1.5)
    r.wifi(False)
    r.wake()
    r.until(lambda: r.radio()[-1] == "radio on" and len(r.radio()) == 2, "KOReader connects by itself")
    r.offline()
    same(r.radio()[-1], "radio off")


@scenario()
def closed_before_the_connection_is_up(r):
    """The Wi-Fi patch still hears of it."""
    r.start("one")
    r("""local nm = require("ui/network/manager")
    nm.automaticSyncDone = function() table.insert(T.log, "done") end""")
    r.until(lambda: "radio on" in r.radio(), "connecting")
    r.close()
    r.network(True)
    r.until(lambda: "done" in r.radio(), "told")


@scenario()
def dns_comes_after_the_address(r):
    one = synced(r)
    r.wifi(False)
    url = r.server.url
    r('T.reader().kosync.settings.custom_server = "http://127.0.0.1:1/"')
    r.go(26)
    r.network(True)
    r.close()
    time.sleep(4)
    same(r.queue(), [26])
    r(f"""for _, p in ipairs(require("pluginloader").enabled_plugins) do
        if p.name == "kosync" then p.settings.custom_server = "{url}" end
    end""")
    r.until(lambda: r.server.percent(one) == 26 and not r.queue(), "tried again")


@scenario()
def by_hand(r):
    one = synced(r)
    r.elsewhere(one, 50)
    r.go(12)
    r("T.reader().kosync:onKOSyncPullProgress()")
    r.until(lambda: r.at() == 50, "moves at once")
    r.until(r.question, "the sheet")
    same((r.server.percent(one), r.queue()), (50, [12]))  # 12 isn't lost yet
    r("T.tap()")
    assert r.question()
    r("return T.press(true)")
    same((r.at(), r.queue()), (50, []))
    r.go(5)
    r("T.clear() T.reader().kosync:onKOSyncPushProgress()")
    r.until(lambda: r.server.percent(one) == 5, "sent, though it is behind")
    r.until(lambda: any("Your place was sent" in t for t in r.windows()), "said so")


@scenario()
def tells_the_wifi_patch(r):
    """Also after a failed sync, so that KOReader's own Wi-Fi goes off again (see wifi.lua)."""
    synced(r)
    r("""local nm = require("ui/network/manager")
    local done = nm.automaticSyncDone
    nm.automaticSyncDone = function(...) table.insert(T.log, "done") return done(...) end
    T.log = {}""")
    r.server.mode = "sign-in"
    r.go(15)
    r.sleep()
    time.sleep(3)
    same(r.queue(), [15])
    same(set(r.radio()), {"done"})


@scenario("phone")
def flight_on_the_phone(r):
    """Without a network the phone just queues: the Wi-Fi settings never open by themselves."""
    one = synced_phone(r)
    r.wifi(False)
    r.go(20)
    r.sleep()
    r.wake()
    r.close()
    r.open("two")
    two = r.digest()
    r.go(40)
    r.sleep()
    r.wake()
    time.sleep(3)
    same(r.radio(), [])
    same(r.queue(), [20, 40])
    r.wifi(True)  # Android doesn't tell KOReader
    r.wake()
    r.until(lambda: not r.queue(), "a wake sends it")
    same((r.server.percent(one), r.server.percent(two)), (20, 40))
    quiet(r)
    r.wifi(False)
    r("T.reader().kosync:onKOSyncPullProgress()")  # by hand they do
    same(r.radio(), ["wifi settings"])


@scenario("phone")
def offline_mode_on_the_phone(r):
    one = synced_phone(r)
    r.offline()
    r.wifi(False)
    r.go(20)
    r.sleep()
    r.quit()
    r.start()  # the file browser
    r.offline()
    assert "no network yet" in r.windows()[0]
    same((r.radio(), r.queue()), ([], [20]))
    r.wifi(True)
    r('T.event("Resume")')
    r.until(lambda: r.server.percent(one) == 20, "sent from the file browser")


@scenario("phone")
def leaving_sends_the_last_place(r):
    one = synced_phone(r)
    r.go(27)
    r.quit()
    same((r.server.percent(one), r.queue()), (27, []))


# Android ends an app that isn't in front, with no warning.


@scenario("phone")
def killed_with_a_place_queued(r):
    one = synced_phone(r)
    r.wifi(False)
    r.go(20)
    r.sleep()
    r.kill()
    same(r.queue(), [20])
    r.network(True)
    (r.home / "radio").touch()
    r.start("one")
    same(r.at(), 20)
    r.until(lambda: r.server.percent(one) == 20 and not r.queue(), "sent")
    quiet(r)


@scenario("phone")
def killed_with_a_place_held(r):
    one = held_phone(r)
    for _ in range(2):  # with the question open
        r.kill()
        same((r.server.percent(one), r.queue()), (60, [20]))
        r.start("one")
        r.until(r.question, "asked again")
        same(r.at(), 60)
    r.wifi(False)
    r("return T.press(false)")
    r.kill()
    same((r.server.percent(one), r.queue()), (60, [20]))
    r.network(True)
    (r.home / "radio").touch()
    r.start("one")
    r.until(lambda: r.server.percent(one) == 20 and not r.queue(), "Go back holds after the kill")
    quiet(r)
    same(r.at(), 20)


@scenario("phone")
def killed_with_a_place_held_and_read_on(r):
    """Reading on, past their place and later than it, doesn't answer the question."""
    one = held_phone(r)
    r.kill()
    r.network(False)
    r.start("one")
    r.go(65)
    r.sleep()
    same(r.queue(), [65])
    r.network(True)
    r.server.log.clear()
    r.wake()
    r.until(r.question, "asked")
    same((r.server.puts(), r.server.percent(one), r.queue()), ([], 60, [65]))
    r("return T.press(false)")
    r.until(lambda: r.server.percent(one) == 65 and not r.queue(), "answered")


@scenario()
def reading_on_while_asked(r):
    one = synced(r)
    r.elsewhere(one, 60)
    r.go(20)
    r.wake()
    r.until(r.question, "asked")
    r.go(65)
    r.sleep()
    time.sleep(2.5)
    same((r.server.percent(one), r.queue()), (60, [20]))  # the place from before
    r('T.event("Close")')  # as when powering off
    time.sleep(2.5)
    same((r.server.percent(one), r.queue()), (60, [20]))


@scenario()
def reading_on_before_the_answer(r):
    one = synced(r)
    r.elsewhere(one, 60)
    r.go(20)
    r.server.log.clear()
    r.server.mode = "slow"
    r.wake()
    r.until(lambda: r.server.log, "asking")
    r.go(65)
    r.sleep()  # queued before the server has answered for 20
    same(r.queue(), [65])
    time.sleep(6)
    same((r.server.puts(), r.server.percent(one), r.queue()), ([], 60, [65]))
    r.wake()
    r.until(r.question, "asked")
    r("return T.press(false)")
    r.until(lambda: r.server.percent(one) == 65 and not r.queue(), "answered")


@scenario()
def a_server_without_timestamps(r):
    """kosync then goes by the percentages, and ours may be further by the time of the answer."""
    kosync = r.home / "settings/kosync.lua"
    kosync.write_text(kosync.read_text().replace('["sync_backward"] = 1', '["sync_backward"] = 3'))
    one = synced(r)
    r.elsewhere(one, 60)
    del r.server.places[one]["timestamp"]
    r.go(55)
    r('T.settle() T.reader().kosync:getProgress(true, false) T.go(61)')
    r.until(r.question, "asked")
    same((r.server.percent(one), r.at()), (60, 60))
    r("return T.press(false)")
    same(r.at(), 61)
    r.until(lambda: r.server.percent(one) == 61 and not r.queue(), "ours")


@scenario()
def turned_down_once_isnt_for_ever(r):
    one = synced(r)
    r.elsewhere(one, 60)
    r.go(20)
    r.wake()
    r.until(r.question, "asked")
    r("return T.press(false)")
    r.until(lambda: r.server.percent(one) == 20 and not r.queue(), "ours counts")
    r.wifi(False)
    r.go(23)
    r.sleep()
    time.sleep(1.2)
    r.elsewhere(one, 60)  # there again, later
    r.wake()
    r.network(True)
    r.until(r.question, "asked again")
    same((r.server.percent(one), r.queue()), (60, [23]))


@scenario("phone")
def read_on_after_listening(r):
    """BookBridge gives its place a new time at every request. That isn't listening again."""
    one = synced_phone(r)
    r.listened(one, 60)
    r.wake()
    r.until(r.question, "asked")
    r("return T.press(true)")
    same(r.at(), 60)
    time.sleep(1.2)
    r.go(64)
    time.sleep(1.2)
    r.sleep()
    r.until(lambda: r.server.percent(one) == 64 and not r.queue(), "sent without a question")
    quiet(r)


def turned_down_listening(sources):
    def run(r):
        """Go back settles it, though BookBridge's place has a new time at the next request."""
        one = synced_phone(r)
        r.go(20)
        time.sleep(1.2)
        r.listened(one, 60, sources)
        r.wake()
        r.until(r.question, "asked")
        same((r.server.percent(one), r.queue()), (60, [20]))
        time.sleep(1.2)
        r("return T.press(false)")
        r.until(lambda: r.server.percent(one) == 20 and not r.queue(), "ours counts")
        quiet(r)

    run.__name__ = "turned_down_listening" + ("" if sources else "_without_sources")
    return run


scenario("phone")(turned_down_listening(True))
scenario("phone")(turned_down_listening(False))


@scenario("phone")
def listened_since(r):
    """Later than ours, and behind it: asked, also when the server can't say how late."""
    one = synced_phone(r)
    for sources, there in ((True, 30), (False, 25)):
        r.wifi(False)
        r.go(60)
        r.sleep()
        time.sleep(1.2)
        r.listened(one, there, sources)
        if not sources:
            r.server.sources = None
        r.wifi(True)
        r.wake()
        r.until(r.question, "asked")
        same((r.server.percent(one), r.queue()), (there, [60]))
        r("return T.press(true)")
        same(r.at(), there)


@scenario("phone")
def our_own_place_from_the_bridge(r):
    """BookBridge can put our place a little elsewhere and call it its own: no question."""
    one = synced_phone(r, 40)
    r.elsewhere(one, 41)
    r.server.places[one].update(device=BRIDGE, device_id=BRIDGE)
    r.source(41, "read:this")
    r.wake()
    quiet(r)
    time.sleep(1.2)
    r.go(45)
    time.sleep(1.2)
    r.sleep()
    r.until(lambda: r.server.percent(one) == 45 and not r.queue(), "sent")
    quiet(r)


@scenario()
def back_to_the_last_synced_place(r):
    """The other device returns, later, to where both were."""
    one = synced(r)
    r.offline()
    r.wifi(False)
    r.go(20)
    r.sleep()
    time.sleep(1.2)
    r.elsewhere(one, 10)
    r.wake()
    r("T.settle()")
    r.connect()
    r.until(r.question, "asked")
    same((r.server.percent(one), r.queue()), (10, [20]))


@scenario()
def lying_open(r):
    """The place was reached when its page was turned, not when the device went to sleep."""
    one = synced(r)
    r.go(60)
    time.sleep(1.2)
    r.elsewhere(one, 20)
    time.sleep(1.2)
    r.sleep()
    time.sleep(2.5)
    same((r.server.percent(one), r.queue()), (20, [60]))


@scenario(settings='["copt_view_mode"] = 1,')
def lying_open_in_the_continuous_view(r):
    r.network(True)
    r.start("one")
    one = r.digest()
    same(r("return T.reader().view.view_mode"), "scroll")
    r.go(10)
    r.sleep()
    r.until(lambda: r.server.percent(one) and not r.queue(), "synced")
    r.go(60)
    there = r.at()  # not to the percent in this view
    time.sleep(1.2)
    r.elsewhere(one, 20)
    time.sleep(1.2)
    r.sleep()
    time.sleep(2.5)
    same((r.server.percent(one), r.queue()), (20, [there]))


@scenario()
def reading_on_after_pushing_by_hand(r):
    one = synced(r)
    r.wifi(False)
    r.go(20)
    r("T.reader().kosync:onKOSyncPushProgress()")
    r.go(25)
    r.sleep()
    r.server.log.clear()
    r.network(True)
    r.until(lambda: r.server.percent(one) == 25 and not r.queue(), "sent")
    time.sleep(1.5)
    same(r.server.puts(), [(one, 25)])


@scenario()
def answered_during_a_sync(r):
    one = synced(r)
    r.elsewhere(one, 60)
    r.go(20)
    r.wake()
    r.until(r.question, "asked")
    r.server.mode = "slow"
    r.server.log.clear()
    r("T.settle() T.reader().kosync:getProgress(true, false)")
    r.until(lambda: r.server.log, "asking again")
    r("return T.press(false)")
    r.until(lambda: r.server.percent(one) == 20 and not r.queue(), "sent")
    quiet(r)


@scenario()
def closed_during_a_slow_sync(r):
    synced(r)
    r.server.mode = "slow"
    r.server.log.clear()
    r.wake()
    r.until(lambda: r.server.log, "a sync is running")
    r.open("two")
    two = r.digest()
    r.go(40)
    r.close()
    r.until(lambda: r.server.percent(two) == 40 and not r.queue(), "sent")


@scenario()
def a_page_turned_while_connecting_with_nothing_queued(r):
    """With kosync's default for older places."""
    kosync = r.home / "settings/kosync.lua"
    kosync.write_text(kosync.read_text().replace('["sync_backward"] = 1', '["sync_backward"] = 3'))
    one = synced(r, 20)
    time.sleep(1.2)
    r.elsewhere(one, 60)
    r.wifi(False)
    r.wake()
    time.sleep(1.5)
    r.go(21)
    r.network(True)
    r.until(r.question, "asked")


@scenario("phone")
def killed_after_keep(r):
    """KOReader hasn't saved the book by itself yet: it must not open at the old place and send that."""
    one = held_phone(r)
    r.server.log.clear()
    r("return T.press(true)")
    same(r.at(), 60)
    r.kill()
    same(r.queue(), [])
    r.start("one")
    same(r.at(), 60)
    r.sleep()
    time.sleep(3)
    same((r.server.puts(), r.server.percent(one)), ([], 60))


@scenario("phone")
def killed_and_the_book_is_older(r):
    """Its file couldn't be saved, say: the place that was kept isn't overwritten unasked."""
    one = held_phone(r)
    r("T.reader().saveSettings = function() end return T.press(true)")
    r.kill()
    r.start("one")
    r.until(r.question, "asked")
    r.sleep()
    time.sleep(2)
    same(r.server.percent(one), 60)


@scenario("phone")
def killed_after_sending(r):
    one = synced_phone(r)
    r.go(55)
    r.sleep()
    r.until(lambda: r.server.percent(one) == 55 and not r.queue(), "sent")
    r.server.log.clear()
    r.kill()
    r.start("one")
    same(r.at(), 55)
    r.sleep()
    time.sleep(3)
    same(r.server.puts(), [])


@scenario("phone")
def killed_before_the_server_has_it(r):
    one = synced_phone(r)
    r.server.mode = "killed before"
    r.go(20)
    r.sleep()
    r.until(lambda: ("reached",) in r.server.log, "sending")
    r.kill()
    same((r.server.percent(one), r.queue()), (10, [20]))
    r.server.mode = "ok"
    r.start("one")
    r.until(lambda: r.server.percent(one) == 20 and not r.queue(), "sent")
    quiet(r)


@scenario("phone")
def killed_before_the_answer(r):
    """The server has our place, but we don't know. Meanwhile the other device reads on from it."""
    one = synced_phone(r)
    r.server.mode = "killed after"
    r.go(20)
    r.sleep()
    r.until(lambda: r.server.percent(one) == 20, "sent")
    time.sleep(1.2)
    r.elsewhere(one, 15)  # or back
    r.kill()
    same(r.queue(), [20])
    r.server.mode = "ok"
    r.start("one")
    r.until(r.question, "asked")
    same((r.server.percent(one), r.queue()), (15, [20]))


def held_phone(r):
    """Both devices moved, and the question is open."""
    one = synced_phone(r)
    r.wifi(False)
    r.go(20)
    r.sleep()
    r.elsewhere(one, 60)
    r.wifi(True)
    r.wake()
    r.until(r.question, "asked")
    same((r.server.percent(one), r.queue()), (60, [20]))
    return one


def nothing_held(r):
    """Synced, then the other device read on; the sheet is open."""
    one = synced(r)
    r.elsewhere(one, 60)
    r.server.log.clear()
    r.wake()
    r.until(r.question, "asked")
    same((r.at(), r.queue()), (60, []))
    return one


@scenario()
def kept(r):
    one = nothing_held(r)
    r("T.tap()")  # beside it is Keep, as nothing is held
    same((r.question(), r.at()), (None, 60))
    r.sleep()
    r.wake()
    quiet(r)
    same((r.server.puts(), r.at()), ([], 60))
    r.go(62)
    r.sleep()
    r.until(lambda: r.server.percent(one) == 62 and not r.queue(), "reading on from there is sent")


@scenario()
def gone_back(r):
    """Nothing was read here, so nothing is sent; and it doesn't move there again and again."""
    one = nothing_held(r)
    r("return T.press(false)")
    same(r.at(), 10)
    for _ in range(2):
        r.sleep()
        r.wake()
        quiet(r)
    same((r.server.puts(), r.server.percent(one), r.at()), ([], 60, 10))
    r.server.places[one]["timestamp"] += 5
    r.wake()
    r.until(r.question, "there again, later")
    r("return T.press(false)")
    r.go(12)
    r.sleep()
    r.until(lambda: r.server.percent(one) == 12 and not r.queue(), "reading on here is sent")


@scenario()
def asleep_with_the_sheet_open(r):
    """Neither sleep nor a sync in between answers it."""
    one = nothing_held(r)
    r.sleep()
    time.sleep(1)
    r.wake()
    time.sleep(2.5)
    assert r.question()
    same((r.server.puts(), r.server.percent(one), r.queue()), ([], 60, []))
    r("return T.press(false)")
    same(r.at(), 10)


def closed_with_the_sheet_open(held, how):
    def run(r):
        """No answer: the book opens where it was before the move, and the move is offered again."""
        one = synced(r)
        if held:
            r.go(20)
        r.elsewhere(one, 60)
        r.server.log.clear()
        r.wake()
        r.until(r.question, "asked")
        place = 20 if held else 10
        if how == "closed":
            r.close()
            time.sleep(2)
            same(r.question(), None)
            r.wifi(False)
            r.open("one")
        else:
            r.quit() if how == "quit" else r.kill()
            r.network(False)
            r.start("one")
        time.sleep(1.5)
        same((r.at(), r.queue(), r.server.puts(), r.server.percent(one)), (place, [20] if held else [], [], 60))
        r.sleep()
        same(r.queue(), [20] if held else [])
        r.wifi(True)
        r.wake()
        r.until(r.question, "offered again")
        same(r.at(), 60)
        r("return T.press(false)")
        same(r.at(), place)

    run.__name__ = f"{how}_with_the_sheet_open" + ("_and_a_place_held" if held else "")
    return run


for _how in ("closed", "quit", "killed"):
    scenario()(closed_with_the_sheet_open(False, _how))
    scenario()(closed_with_the_sheet_open(True, _how))


@scenario()
def moved_on_while_the_sheet_is_open(r):
    """A newer place replaces the sheet; back is still where it all began."""
    one = synced(r)
    r.go(20)
    r.elsewhere(one, 60)
    r.wake()
    r.until(r.question, "asked")
    time.sleep(1.2)
    r.elsewhere(one, 70)
    r.wake()
    r.until(lambda: "70%" in (r.question() or ""), "the newer one")
    same((r.at(), r.server.percent(one), r.queue()), (70, 70, [20]))
    r("return T.press(false)")
    same(r.at(), 20)
    r.until(lambda: r.server.percent(one) == 20 and not r.queue(), "ours counts")


@scenario()
def never_means_never(r):
    """Nothing held: no move, no sheet."""
    kosync = r.home / "settings/kosync.lua"
    kosync.write_text(kosync.read_text().replace('["sync_forward"] = 1', '["sync_forward"] = 3'))
    one = synced(r)
    time.sleep(1.2)
    r.elsewhere(one, 60)  # later, so a newer place
    r.wake()
    quiet(r)
    same(r.at(), 10)


@scenario()
def by_hand_and_back(r):
    """Our place wasn't sent yet: it isn't sent while the sheet is open, but on Go back."""
    one = synced(r)
    r.elsewhere(one, 30)
    time.sleep(1.2)
    r.go(50)  # further and later: a sync by itself would send it
    r("T.reader().kosync:onKOSyncPullProgress()")
    r.until(r.question, "the sheet")
    same((r.at(), r.queue()), (30, [50]))
    r.server.log.clear()
    r.wake()
    time.sleep(2.5)
    same((r.server.puts(), r.server.percent(one)), ([], 30))
    r("return T.press(false)")
    same(r.at(), 50)
    r.until(lambda: r.server.percent(one) == 50 and not r.queue(), "sent")


# Behind Cloudflare Access, with the patch that adds its headers.


def through_access(r, *_):
    same(r.server.denied, [])
    assert r.server.log


@scenario(access=True)
def access_after_offline_mode(r):
    one = synced(r)
    r.offline()
    r.wifi(False)
    r.go(31)
    r.close()
    r.open("two")
    two = r.digest()
    r.go(40)
    r.close()
    time.sleep(1.5)
    same(r.queue(), [31, 40])
    r.network(True)
    r.offline()
    r.until(lambda: not r.queue(), "sent")
    same((r.server.percent(one), r.server.percent(two)), (31, 40))
    through_access(r)


def access_held(ok):
    def run(r):
        one = synced(r)
        r.server.sources = {
            "current": {"percent": 60, "source": "a"},
            "sources": [{"id": "a", "app": "KOReader", "device": "Phone", "deviceId": "other", "at": int(time.time()), "percent": 60}],
        }  # fmt: skip
        r.offline()
        r.wifi(False)
        r.go(20)
        r.elsewhere(one, 60)
        r.network(True)
        r.offline()
        r.until(r.question, "asked")
        text = r.question()
        assert "60%" in text and text.startswith("KOReader on phone moved you "), text
        same((r.server.percent(one), r.queue()), (60, [20]))
        r(f"return T.press({str(ok).lower()})")
        r.until(lambda: not r.queue(), "settled")
        same((r.server.percent(one), r.at()), (60, 60) if ok else (20, 20))
        through_access(r)

    run.__name__ = "access_held_" + ("ok" if ok else "cancel")
    return run


scenario(access=True)(access_held(True))
scenario(access=True)(access_held(False))


def access_expired(denial):
    def run(r):
        """Refused by Access: kept and never taken for sent, also a Go back. Then a new key."""
        one = synced(r)
        r.server.denial = denial
        r.go(20)
        r.elsewhere(one, 60)
        r.wake()
        r.until(r.question, "asked")
        r.server.key = {**KEY, "CF-Access-Client-Secret": "newer"}
        r.server.log.clear()
        r("return T.press(false)")
        r.until(lambda: r.server.denied, "refused")
        r.sleep()
        r.wake()
        r("T.reader().kosync:onKOSyncPushProgress()")
        r.until(lambda: any("Your place wasn't sent, but it is kept" in t for t in r.windows()), "said so")
        r("T.clear() T.reader().kosync:onKOSyncPullProgress()")
        r.until(lambda: any("Couldn't get the place" in t for t in r.windows()), "said so")
        r.close()
        time.sleep(2)
        same((r.server.log, r.server.percent(one), r.queue()), ([], 60, [20]))
        assert "/sign-in" not in r.server.denied, "followed the redirect"
        r.quit()
        r.token(r.server.key)
        r.start("one")
        r.until(lambda: r.server.percent(one) == 20 and not r.queue(), "sent with the new key")

    run.__name__ = f"access_expired_{denial}"
    return run


for _denial in ("redirect", 401, 403):
    scenario(access=True)(access_expired(_denial))


@scenario(access=True)
def access_without_a_key(r):
    (r.home / "settings/cloudflare-access.lua").unlink()
    r.network(True)
    r.start("one")
    r.go(20)
    r.sleep()
    r.until(lambda: len(r.server.denied) > 1, "refused")
    time.sleep(1)
    same((r.server.log, r.server.places, r.queue()), ([], {}, [20]))


def synced_phone(r, percent=10):
    r.network(True)
    (r.home / "radio").touch()
    r.start("one")
    digest = r.digest()
    r.go(percent)
    r.sleep()
    r.until(lambda: r.server.percent(digest) == percent and not r.queue(), "synced")
    return digest


@functools.cache
def _make_certificate():
    folder = tempfile.mkdtemp()
    atexit.register(shutil.rmtree, folder)
    pem = Path(folder) / "server.pem"
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "2",
         "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost", "-keyout", f"{folder}/key", "-out", f"{folder}/cert"],
        check=True, capture_output=True,
    )  # fmt: skip
    pem.write_text(Path(folder, "key").read_text() + Path(folder, "cert").read_text())
    return pem


def _certificate():
    with CERTIFICATE_LOCK:
        return _make_certificate()


def play(name):
    run, kind, settings, access = SCENARIOS[name]
    server = Server(_certificate() if access else None)
    with tempfile.TemporaryDirectory() as folder:
        reader = Reader(folder, server, kind, settings)
        if access:
            shutil.copy(ACCESS_PATCH, reader.home / "patches/2-cloudflare-access.lua")
            shutil.copy(_certificate(), reader.home / "ca.pem")
            reader.token(KEY)
        try:
            run(reader)
            log = reader.log()
            for bad in ("Patching failed", "WARN  offline-sync", "WARN  sync-sources", "error occurred while executing"):
                assert bad not in log, log[log.index(bad) - 500 :][:2000]
        finally:
            reader.kill()
            server.http.shutdown()
            server.http.server_close()


@unittest.skipUnless(KOREADER, "KOREADER isn't set")
class OfflineSync(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        only = os.environ.get("SCENARIO")
        names = [n for n in SCENARIOS if (not only or n in only.split(",")) and (ACCESS_PATCH or not SCENARIOS[n][3])]
        pool = ThreadPoolExecutor(min(8, max(2, (os.cpu_count() or 2) // 2)))
        cls.addClassCleanup(pool.shutdown)
        cls.runs = {name: pool.submit(play, name) for name in names}


def _test(name):
    def test(self):
        if name not in self.runs:
            self.skipTest("ACCESS_PATCH isn't set" if SCENARIOS[name][3] and not ACCESS_PATCH else "not asked for")
        self.runs[name].result()

    return test


for _name in SCENARIOS:
    setattr(OfflineSync, f"test_{_name}", _test(_name))


if __name__ == "__main__":
    unittest.main()
